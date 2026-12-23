#!/usr/bin/env python3
"""Serve ACP over stdio using one Pi RPC process per session."""

from __future__ import annotations

import argparse
import asyncio
from contextlib import suppress
from dataclasses import dataclass, field
import json
import math
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import uuid


from config_loader import PolicyError, load_config
from drivers import EFFORTS, checked_model
from drivers.pi import goal_extension, profile_models, resolve_pi_bin
from guards import authorize


RPC_TIMEOUT = 10.0
SHUTDOWN_GRACE = 1.0
LINE_LIMIT = 8 * 1024 * 1024
INVALID_PARAMS = -32602
PI_ERROR = -32603
SESSION_BUSY = -31001
SESSION_NOT_FOUND = -32002


class AcpError(Exception):
    def __init__(self, code: int, message: str, data: dict | None = None):
        super().__init__(message)
        self.code = code
        self.data = data


def canonical_directory(path: object) -> str:
    if not isinstance(path, str) or not os.path.isabs(path) or "\0" in path:
        raise AcpError(INVALID_PARAMS, "cwd must be an absolute path to an existing directory")
    try:
        resolved = Path(path).resolve(strict=True)
        if resolved.is_dir():
            return str(resolved)
    except (OSError, RuntimeError, ValueError):
        pass
    raise AcpError(INVALID_PARAMS, "cwd must be an absolute path to an existing directory")


async def reap_process(proc: asyncio.subprocess.Process) -> None:
    if proc.stdin:
        proc.stdin.close()
    for sig in (None, signal.SIGTERM, signal.SIGKILL):
        if sig is not None:
            with suppress(ProcessLookupError):
                os.killpg(proc.pid, sig)
        try:
            await asyncio.wait_for(proc.wait(), SHUTDOWN_GRACE)
            return
        except asyncio.TimeoutError:
            continue


def model_id(model: dict) -> str:
    provider, name = model.get("provider"), model.get("id")
    return f"{provider}/{name}" if provider and name else ""


GOAL_ACTIVE_STATES = frozenset({"active", "waiting"})
GOAL_RUN_COMMANDS = frozenset({"start", "resume"})
GOAL_CONTROL_SUBCOMMANDS = frozenset({"status", "pause", "clear", "stop"})
GOAL_CMD_RE = re.compile(r"^/goal(?:\s+(.*))?$", re.DOTALL)


def parse_goal_status(text: object) -> str:
    if not isinstance(text, str):
        return "none"
    cleaned = text.strip().lower()
    if not cleaned:
        return "none"
    if cleaned == "complete" or cleaned.startswith(("complete ", "complete ·")):
        return "complete"
    if cleaned == "waiting" or cleaned.startswith(("waiting ", "waiting ·")):
        return "waiting"
    for state in ("active", "paused", "blocked", "usage", "budget"):
        if cleaned.startswith(state):
            return state
    return "none"


def classify_goal_command(text: str) -> str:
    stripped = text.lstrip()
    match = GOAL_CMD_RE.match(stripped)
    if not match:
        return "none"
    rest = (match.group(1) or "").strip()
    if not rest:
        return "control"
    first = rest.split(None, 1)[0]
    if first in GOAL_CONTROL_SUBCOMMANDS:
        return "control"
    if first == "resume":
        return "resume"
    return "start"


@dataclass
class Prompt:
    request_id: str | int | None
    rpc_id: str = field(default_factory=lambda: str(uuid.uuid4()))
    deadline: asyncio.TimerHandle | None = None
    acknowledged: bool = False
    cancelled: bool = False
    abort_id: str | None = None
    settled: bool = False
    stop_reason: str = "end_turn"
    error: str | None = None
    early_events: list[dict] = field(default_factory=list)
    goal_cmd: str = "none"
    goal_managed: bool = False
    turn_count: int = 0
    wait_has_deadline: bool = False
    goal_idle_timer: asyncio.TimerHandle | None = None
    notify_messages: list[str] = field(default_factory=list)
    emitted_text: bool = False
    goal_outcome: str | None = None


class PiSession:
    def __init__(self, bridge: PiAcpBridge, proc: asyncio.subprocess.Process, legacy_end: bool,
                 model_catalog: set[str]):
        self.bridge = bridge
        self.proc = proc
        self.id = str(uuid.uuid4())
        self.legacy_end = legacy_end
        self.model_catalog = model_catalog
        self.pending: dict[str, asyncio.Future] = {}
        self.active: Prompt | None = None
        self.closing: asyncio.Task | None = None
        self.model_changing = False
        self.current_model: dict = {}
        self.available: dict[str, dict] = {}
        self.cost = 0.0
        self.last_usage: dict | None = None
        self.goal_state: str = "none"
        self.goal_idle_grace: float = 5.0
        self.in_agent_run: bool = False
        self.reader = asyncio.create_task(self.read())

    def send(self, payload: dict) -> None:
        if self.closing or self.proc.returncode is not None or self.proc.stdin.is_closing():
            raise AcpError(PI_ERROR, "Pi session is closed")
        self.proc.stdin.write((json.dumps(payload) + "\n").encode())

    async def rpc(self, command: str, **params) -> object:
        rpc_id = str(uuid.uuid4())
        response = asyncio.get_running_loop().create_future()
        self.pending[rpc_id] = response
        try:
            self.send({"type": command, "id": rpc_id, **params})
            record = await asyncio.wait_for(response, RPC_TIMEOUT)
            if record.get("command") != command:
                self.close(f"Pi returned an invalid {command} response")
                raise AcpError(PI_ERROR, f"Pi returned an invalid {command} response")
            if record.get("success") is not True:
                raise AcpError(INVALID_PARAMS if command == "set_model" else PI_ERROR,
                               record.get("error") or f"Pi rejected {command}")
            return record.get("data")
        except asyncio.TimeoutError as exc:
            self.close(f"Pi did not respond to {command}")
            raise AcpError(PI_ERROR, f"Pi did not respond to {command}") from exc
        finally:
            self.pending.pop(rpc_id, None)
            if not response.done():
                response.cancel()

    def new_prompt(self, request_id: str | int | None, text: str) -> None:
        if self.active or self.model_changing:
            raise AcpError(SESSION_BUSY, "Pi session already has an active operation")
        turn = Prompt(request_id, goal_cmd=classify_goal_command(text))
        turn.goal_managed = turn.goal_cmd == "none" and self.goal_state == "waiting"
        self.active = turn
        try:
            self.send({"id": turn.rpc_id, "type": "prompt", "message": text})
        except Exception:
            self.active = None
            raise
        self.arm_deadline(turn, "Pi did not acknowledge the prompt")

    def arm_deadline(self, turn: Prompt, message: str) -> None:
        if turn.deadline:
            turn.deadline.cancel()
        turn.deadline = asyncio.get_running_loop().call_later(RPC_TIMEOUT, self.close, message)

    def cancel_goal_idle_timer(self, turn: Prompt) -> None:
        if turn.goal_idle_timer:
            turn.goal_idle_timer.cancel()
            turn.goal_idle_timer = None

    def arm_goal_idle_timer(self, turn: Prompt) -> None:
        self.cancel_goal_idle_timer(turn)

        def on_idle() -> None:
            turn.goal_idle_timer = None
            if self.active is turn and turn.goal_managed and self.goal_state == "active":
                turn.settled = True
                self.finish_if_settled(turn)

        turn.goal_idle_timer = asyncio.get_running_loop().call_later(self.goal_idle_grace, on_idle)

    def cancel_idle_goal(self, turn: Prompt) -> None:
        self.cancel_goal_idle_timer(turn)
        with suppress(AcpError):
            self.send({"id": str(uuid.uuid4()), "type": "prompt", "message": "/goal pause"})
        turn.settled = True
        if not turn.acknowledged:
            self.arm_deadline(turn, "Pi did not finish cancelling the prompt")
        self.finish_if_settled(turn)

    def cancel(self) -> None:
        turn = self.active
        if not turn or turn.cancelled:
            return
        turn.cancelled = True
        self.abort_if_running(turn)

    def abort_if_running(self, turn: Prompt) -> None:
        # Preflight can still start a run after an early abort. Acknowledge it or observe the run first.
        if turn.cancelled and (turn.acknowledged or turn.turn_count) and not turn.settled and turn.abort_id is None:
            if turn.goal_managed and not self.in_agent_run:
                self.cancel_idle_goal(turn)
                return
            turn.abort_id = str(uuid.uuid4())
            try:
                self.send({"id": turn.abort_id, "type": "abort"})
            except AcpError as err:
                self.close(str(err))
                return
            self.arm_deadline(turn, "Pi did not finish cancelling the prompt")

    def finish_prompt(self, turn: Prompt, error: str | None = None) -> None:
        self.active = None
        if turn.deadline:
            turn.deadline.cancel()
        self.cancel_goal_idle_timer(turn)
        if error:
            self.bridge.send_error(turn.request_id, PI_ERROR, error)
        elif turn.cancelled or turn.stop_reason == "cancelled":
            self.bridge.send_result(turn.request_id, {"stopReason": "cancelled"})
        elif turn.error:
            self.bridge.send_error(turn.request_id, PI_ERROR, turn.error)
        else:
            if turn.goal_managed and not turn.emitted_text:
                summary = turn.goal_outcome or (turn.notify_messages[-1] if turn.notify_messages else None)
                if summary:
                    self.update({"sessionUpdate": "agent_message_chunk",
                                 "content": {"type": "text", "text": summary}})
            self.bridge.send_result(turn.request_id, {"stopReason": turn.stop_reason})

    def finish_if_settled(self, turn: Prompt) -> None:
        if self.active is not turn or not turn.settled:
            return
        if turn.acknowledged and turn.abort_id is None:
            self.finish_prompt(turn)
        elif not turn.acknowledged and turn.deadline is None:
            self.arm_deadline(turn, "Pi did not acknowledge the settled prompt")

    def handle_response(self, record: dict) -> None:
        rpc_id = record.get("id")
        if not isinstance(rpc_id, str):
            return
        pending = self.pending.get(rpc_id)
        if pending and not pending.done():
            pending.set_result(record)
            return
        turn = self.active
        if not turn:
            return
        if rpc_id == turn.rpc_id and not turn.acknowledged:
            if record.get("command") != "prompt":
                self.close("Pi returned an invalid prompt response")
                return
            if record.get("success") is not True:
                if turn.cancelled and turn.turn_count:
                    turn.acknowledged = True
                    self.finish_if_settled(turn)
                    return
                self.finish_prompt(turn, record.get("error") or "Pi rejected the prompt")
                return
            disposition = (record.get("data") or {}).get("disposition")
            if disposition == "handled":
                if turn.goal_cmd == "control":
                    if turn.notify_messages:
                        self.update({
                            "sessionUpdate": "agent_message_chunk",
                            "content": {"type": "text", "text": "\n".join(turn.notify_messages)},
                        })
                    self.finish_prompt(turn)
                    return
                if turn.goal_cmd in GOAL_RUN_COMMANDS:
                    if self.goal_state in GOAL_ACTIVE_STATES or turn.turn_count:
                        turn.goal_managed = True
                    else:
                        err = (
                            "\n".join(turn.notify_messages)
                            if turn.notify_messages
                            else "Pi did not activate goal mode (ensure @narumitw/pi-goal is installed)"
                        )
                        self.finish_prompt(turn, err)
                        return
                else:
                    self.finish_prompt(turn, "Pi handled the input without starting an agent turn")
                    return
            elif disposition not in (None, "started", "queued"):
                self.close("Pi returned an unknown prompt disposition")
                return
            if turn.deadline and (not turn.cancelled or not turn.turn_count):
                turn.deadline.cancel()
                turn.deadline = None
            turn.acknowledged = True
            self.replay_prompt_events(turn)
            if disposition == "handled" and not turn.turn_count and not turn.settled:
                self.settle_run(turn, aborted=False)
            self.abort_if_running(turn)
            self.finish_if_settled(turn)
        elif rpc_id == turn.abort_id:
            if record.get("command") != "abort" or record.get("success") is not True:
                self.close(record.get("error") or "Pi rejected cancellation")
                return
            turn.abort_id = None
            self.finish_if_settled(turn)

    def update(self, update: dict) -> None:
        self.bridge.send_acp({"jsonrpc": "2.0", "method": "session/update",
                              "params": {"sessionId": self.id, "update": update}})

    def update_usage(self, usage: dict, *, final: bool, used: int | None = None) -> None:
        amount = (usage.get("cost") or {}).get("total")
        if type(amount) not in (int, float) or not math.isfinite(amount) or amount < 0:
            amount = None
        total_cost = self.cost + (amount or 0)
        if final:
            self.cost = total_cost
        if used is None:
            used = usage.get("totalTokens")
            if not used:
                return  # Pi reports all-zero streaming snapshots before some providers send usage.
        size = self.current_model.get("contextWindow")
        if type(size) is not int or size <= 0 or type(used) is not int or used < 0:
            return
        update = {"sessionUpdate": "usage_update", "used": used, "size": size}
        if amount is not None or self.cost:
            update["cost"] = {"amount": total_cost, "currency": "USD"}
        if update != self.last_usage:
            self.last_usage = update
            self.update(update)

    def track_stop_reason(self, turn: Prompt, assistant: dict) -> None:
        reason = assistant.get("stopReason")
        turn.stop_reason = {
            "aborted": "cancelled",
            "length": "max_tokens",
        }.get(reason, "end_turn")
        turn.error = (assistant.get("errorMessage") or "Pi model request failed") if reason == "error" else None

    def handle_event(self, event: dict) -> None:
        kind = event.get("type")
        if kind == "response":
            self.handle_response(event)
            return
        if kind == "extension_ui_request":
            method = event.get("method")
            if method == "setStatus" and event.get("statusKey") == "goal":
                self.goal_state = parse_goal_status(event.get("statusText"))
                turn = self.active
                if (
                    turn
                    and turn.goal_managed
                    and self.goal_state not in GOAL_ACTIVE_STATES
                    and not self.in_agent_run
                    and turn.turn_count > 0
                ):
                    self.settle_run(turn, aborted=False)
            elif method == "notify":
                if self.active and (self.active.goal_cmd != "none" or self.active.goal_managed):
                    message = event.get("message")
                    if isinstance(message, str) and message.strip():
                        self.active.notify_messages.append(message)
            elif method in ("confirm", "select", "input", "editor"):
                self.send({"type": "extension_ui_response", "id": event.get("id"), "cancelled": True})
            return
        turn = self.active
        if not turn:
            return
        if not turn.acknowledged and not turn.turn_count:
            if kind == "agent_start" and turn.goal_cmd in GOAL_RUN_COMMANDS:
                # Pi acknowledges handled extension commands after their kickoff run settles.
                turn.goal_managed = True
                self.replay_prompt_events(turn)
            elif len(turn.early_events) < 128:
                turn.early_events.append(event)
                return
            else:
                self.close("Pi emitted too many events before acknowledging the prompt")
                return
        self.handle_prompt_event(turn, event)

    def replay_prompt_events(self, turn: Prompt) -> None:
        for event in turn.early_events:
            if self.active is not turn:
                break
            self.handle_prompt_event(turn, event)
        turn.early_events.clear()

    def settle_run(self, turn: Prompt, *, aborted: bool) -> None:
        self.in_agent_run = False
        self.cancel_goal_idle_timer(turn)
        if turn.goal_managed and not (aborted or turn.cancelled):
            if self.goal_state == "active":
                self.arm_goal_idle_timer(turn)
                return
            if self.goal_state == "waiting" and turn.wait_has_deadline:
                return
        turn.settled = True
        if aborted:
            turn.stop_reason = "cancelled"
        self.finish_if_settled(turn)

    def handle_prompt_event(self, turn: Prompt, event: dict) -> None:
        kind = event.get("type")
        if kind == "agent_start":
            self.in_agent_run = True
            self.cancel_goal_idle_timer(turn)
            if not turn.acknowledged and turn.deadline and turn.abort_id is None:
                turn.deadline.cancel()
                turn.deadline = None
            if turn.goal_managed and turn.turn_count > 0:
                self.update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "\n\n"}})
            turn.turn_count += 1
            turn.settled = False
            turn.wait_has_deadline = False
            turn.error = None
            turn.stop_reason = "end_turn"
            if not turn.acknowledged:
                self.abort_if_running(turn)
        elif kind == "agent_settled":
            self.settle_run(turn, aborted=bool(event.get("aborted")))
        elif kind == "agent_end":
            assistants = [msg for msg in event.get("messages", []) if msg.get("role") == "assistant"]
            if assistants:
                self.track_stop_reason(turn, assistants[-1])
            if self.legacy_end and not event.get("willRetry"):
                self.in_agent_run = False
                turn.settled = True
                self.finish_if_settled(turn)
        elif kind == "message_update":
            update = event.get("assistantMessageEvent") or {}
            chunk_kind = {"text_delta": "agent_message_chunk", "thinking_delta": "agent_thought_chunk"}.get(update.get("type"))
            if chunk_kind and update.get("delta"):
                if chunk_kind == "agent_message_chunk" and isinstance(update["delta"], str) and update["delta"].strip():
                    turn.emitted_text = True
                self.update({"sessionUpdate": chunk_kind, "content": {"type": "text", "text": update["delta"]}})
            if isinstance(event.get("usage"), dict):
                self.update_usage(event["usage"], final=False)
        elif kind == "message_end":
            message = event.get("message") or {}
            if message.get("role") == "assistant":
                self.track_stop_reason(turn, message)
                if isinstance(message.get("usage"), dict):
                    self.update_usage(message["usage"], final=True)
        elif kind == "compaction_end":
            result = event.get("result") or {}
            if isinstance(result.get("estimatedTokensAfter"), int):
                self.update_usage(result.get("usage") or {}, final=True, used=result["estimatedTokensAfter"])
        elif kind == "tool_execution_start":
            tool_name, tool_id = event.get("toolName", "tool"), event.get("toolCallId")
            if tool_id:
                self.update({"sessionUpdate": "tool_call", "toolCallId": tool_id, "title": tool_name,
                             "kind": "other", "status": "in_progress", "rawInput": event.get("args")})
        elif kind == "tool_execution_end":
            self.update_tool_result(event)

    def update_tool_result(self, event: dict) -> None:
        if not event.get("toolCallId"):
            return
        update = {"sessionUpdate": "tool_call_update", "toolCallId": event["toolCallId"],
                  "status": "failed" if event.get("isError") else "completed"}
        result = event.get("result")
        content = result.get("content") if isinstance(result, dict) else result
        if isinstance(content, list):
            content = "\n".join(block["text"] for block in content if isinstance(block, dict) and isinstance(block.get("text"), str))
        if isinstance(content, str) and content:
            update["content"] = [{"type": "content", "content": {"type": "text", "text": content[:4000]}}]
            turn = self.active
            if turn and not event.get("isError"):
                if event.get("toolName") in ("goal_complete", "goal_blocked"):
                    turn.goal_outcome = content.strip()
                elif event.get("toolName") == "goal_wait" and self.goal_state == "waiting":
                    details = result.get("details") if isinstance(result, dict) else None
                    if isinstance(details, dict) and type(details.get("resume_at")) is int:
                        turn.wait_has_deadline = True
        self.update(update)

    async def read(self) -> None:
        try:
            while raw := await self.proc.stdout.readline():
                try:
                    record = json.loads(raw)
                except (UnicodeError, ValueError):
                    continue
                if isinstance(record, dict):
                    self.handle_event(record)
        except (AcpError, AttributeError, OSError, TypeError, ValueError):
            self.close("Pi RPC stream failed")
        finally:
            self.close("Pi exited before completing the operation")

    def close(self, reason: str) -> asyncio.Task:
        if self.closing:
            return self.closing
        self.closing = asyncio.create_task(self.reap())
        if self.active:
            self.finish_prompt(self.active, reason)
        for response in self.pending.values():
            if not response.done():
                response.set_exception(AcpError(PI_ERROR, reason))
        return self.closing

    async def reap(self) -> None:
        await reap_process(self.proc)
        self.reader.cancel()

    def models(self) -> dict:
        current = model_id(self.current_model)
        return {
            "currentModelId": current,
            "availableModels": [{"modelId": key, "name": model.get("name") or key}
                                for key, model in self.available.items()],
        }

    def config_options(self) -> list[dict]:
        current = model_id(self.current_model)
        if not current:
            return []
        return [{"id": "model", "name": "Model", "category": "model", "type": "select",
                 "currentValue": current,
                 "options": [{"value": key, "name": model.get("name") or key}
                             for key, model in self.available.items()]}]


class PiAcpBridge:
    def __init__(self, profile: str, default_model: str | None = None, *, readonly: bool = False,
                 no_subagents: bool = False, thinking: str | None = None, pi_bin: str | None = None):
        self.profile = profile
        self.default_model = default_model
        self.readonly = readonly
        self.no_subagents = no_subagents
        if thinking is not None and thinking not in EFFORTS:
            raise PolicyError(f"Unsupported Pi thinking level: {thinking}")
        self.thinking = thinking
        self.goal = os.environ.get("TERN_DELEGATE_GOAL") == "1"
        self.pi_bin = pi_bin or resolve_pi_bin()
        if not self.pi_bin:
            raise PolicyError("No trusted Pi executable found")
        self.work_cwd = None
        with suppress(AcpError):
            self.work_cwd = canonical_directory(os.environ.get("TERN_DELEGATE_WORK_CWD"))
        self.sessions: dict[str, PiSession] = {}
        self.tasks: set[asyncio.Task] = set()
        self.legacy_end: asyncio.Task | None = None
        self.output_closed = False

    def send_acp(self, record: dict) -> None:
        if self.output_closed:
            return
        try:
            print(json.dumps(record), flush=True)
        except BrokenPipeError:
            self.output_closed = True

    def send_result(self, request_id, result: dict) -> None:
        self.send_acp({"jsonrpc": "2.0", "id": request_id, "result": result})

    def send_error(self, request_id, code: int, message: str, data: dict | None = None) -> None:
        error = {"code": code, "message": message}
        if data is not None:
            error["data"] = data
        self.send_acp({"jsonrpc": "2.0", "id": request_id, "error": error})

    async def detect_legacy_end(self) -> bool:
        probe = await asyncio.create_subprocess_exec(self.pi_bin, "--version", stdin=subprocess.DEVNULL,
                                                      stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                                      start_new_session=True)
        try:
            output, _ = await asyncio.wait_for(probe.communicate(), RPC_TIMEOUT)
            versions = re.findall(rb"(?m)^(?:pi )?v?(\d+)\.(\d+)\.(\d+)(?:[-+][^\s]+)?\s*$", output)
            if probe.returncode or not versions:
                raise AcpError(PI_ERROR, "Could not determine the Pi RPC version")
            # agent_settled was introduced in Pi 0.80.4, before prompt dispositions.
            return tuple(int(part) for part in versions[-1]) < (0, 80, 4)
        except asyncio.TimeoutError as exc:
            raise AcpError(PI_ERROR, "Pi version check timed out") from exc
        finally:
            await reap_process(probe)

    async def spawn_session(self, cwd: str, extension: Path | None,
                            profile_dir: Path, model: str, catalog: set[str]) -> PiSession:
        if self.legacy_end is None:
            self.legacy_end = asyncio.create_task(self.detect_legacy_end())
        legacy_end = await asyncio.shield(self.legacy_end)
        env = dict(os.environ)
        for key in (
            "TERN_DELEGATE_WORK_CWD",
            "TERN_DELEGATE_READONLY",
            "TERN_DELEGATE_NO_SUBAGENTS",
            "TERN_DELEGATE_THINKING",
            "TERN_DELEGATE_GOAL",
            "TERN_DELEGATE_ROLE",
            "TERN_DELEGATE_PI_BIN",
            "TERN_DELEGATE_CONFIG_DIGEST",
        ):
            env.pop(key, None)
        env["PI_CODING_AGENT_DIR"] = str(profile_dir)

        cmd = [self.pi_bin, "--mode", "rpc", "--model", model]
        if self.thinking:
            cmd += ["--thinking", self.thinking]
        tools = "read,grep,find,ls"
        if self.readonly or self.no_subagents:
            cmd += ["--no-extensions", "--no-skills", "--no-mcp"]
        if extension:
            cmd += ["--extension", str(extension)]
            tools += ",goal_complete,goal_blocked,goal_wait"
        if self.readonly:
            cmd += ["--tools", tools, "--no-prompt-templates"]
        proc = await asyncio.create_subprocess_exec(
            *cmd, cwd=cwd, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL, start_new_session=True, limit=LINE_LIMIT,
        )
        return PiSession(self, proc, legacy_end, catalog)

    async def new_session(self, params: dict) -> dict:
        cwd = canonical_directory(params.get("cwd"))
        if params.get("mcpServers", []) != []:
            raise AcpError(INVALID_PARAMS, "Delegated sessions cannot run client MCP commands")
        try:
            cfg = load_config()
            digest = os.environ.get("TERN_DELEGATE_CONFIG_DIGEST")
            if digest is not None and digest != cfg["config_digest"]:
                raise PolicyError("Delegate configuration changed since launch")
            profile_dir, launch_model, catalog = profile_models(cfg, self.profile, self.default_model)
            entry = cfg["adapters"]["pi"]["profiles"][self.profile]
            role_id = os.environ.get("TERN_DELEGATE_ROLE")
            role = cfg["roles"].get(role_id, {})
            if role_id and role.get("pi_profile") != self.profile:
                raise PolicyError("Pi profile no longer matches the requested role")
            scope = role.get("scope", entry.get("scope", "personal"))
            authorize(cfg["guards"], scope, self.work_cwd == cwd, sorted(catalog),
                      profile_scope=entry.get("scope"))
            extension = goal_extension(cfg, self.profile) if self.goal else None
        except PolicyError as exc:
            raise AcpError(INVALID_PARAMS, str(exc)) from exc
        except (OSError, ValueError) as exc:
            raise AcpError(PI_ERROR, "Could not read the trusted Pi model configuration") from exc
        session = await self.spawn_session(cwd, extension, profile_dir, launch_model, catalog)
        self.sessions[session.id] = session
        try:
            state = await session.rpc("get_state")
            session.current_model = state.get("model") or {}
            current = model_id(session.current_model)
            if current != launch_model:
                raise AcpError(INVALID_PARAMS, f"Pi could not select configured model {launch_model}")
            available = await session.rpc("get_available_models")
            session.available = {
                model_id(model): model for model in available["models"] if model_id(model) in catalog
            }
            session.available[current] = session.current_model
        except (Exception, asyncio.CancelledError):
            session.close("Pi session setup failed")
            raise
        mode = self.mode()
        return {
            "sessionId": session.id,
            "configOptions": session.config_options(),
            "models": session.models(),
            "modes": {"currentModeId": mode["id"], "availableModes": [mode]},
        }

    def mode(self) -> dict:
        return {"id": "read-only", "name": "Read only"} if self.readonly else {"id": "default", "name": "Default"}

    def find_session(self, params: dict) -> PiSession:
        session_id = params.get("sessionId")
        if not isinstance(session_id, str):
            raise AcpError(INVALID_PARAMS, "sessionId must be a string")
        session = self.sessions.get(session_id)
        if not session or session.closing:
            raise AcpError(SESSION_NOT_FOUND, "No active Pi session", {"sessionId": session_id})
        return session

    async def set_model(self, session: PiSession, value: str, method: str) -> dict:
        try:
            route = value if "/" in value else f"{session.current_model['provider']}/{value}"
            try:
                checked_model(route, session.model_catalog, allow_effort=False)
            except PolicyError as exc:
                raise AcpError(INVALID_PARAMS, str(exc)) from exc
            provider, name = route.split("/", 1)
            selected = await session.rpc("set_model", provider=provider, modelId=name)
            if not isinstance(selected, dict) or model_id(selected) != route:
                message = "Pi selected a different model than the approved route"
                session.close(message)
                raise AcpError(PI_ERROR, message)
            try:
                state = await session.rpc("get_state")
                actual = state.get("model") if isinstance(state, dict) else None
                if not isinstance(actual, dict) or model_id(actual) != route:
                    raise AcpError(PI_ERROR, "Pi is using a different model than the approved route")
            except AcpError:
                session.close("Pi model selection could not be verified")
                raise
            session.current_model = actual
            session.available[route] = actual
            session.last_usage = None
            options = session.config_options()
            if method == "session/set_config_option":
                return {"configOptions": options}
            session.update({"sessionUpdate": "config_option_update", "configOptions": options})
            return {}
        finally:
            session.model_changing = False

    def start_request(self, request_id, request) -> None:
        async def respond() -> None:
            try:
                result = await request()
                self.send_result(request_id, result)
            except AcpError as error:
                self.send_error(request_id, error.code, str(error), error.data)
            except (OSError, AttributeError, KeyError, TypeError, ValueError):
                self.send_error(request_id, PI_ERROR, "Pi RPC operation failed")

        task = asyncio.create_task(respond())
        self.tasks.add(task)
        task.add_done_callback(self.tasks.discard)

    def handle(self, request: object) -> None:
        if not isinstance(request, dict) or request.get("jsonrpc") != "2.0" or not isinstance(request.get("method"), str):
            self.send_error(None, -32600, "Invalid JSON-RPC request")
            return
        method = request["method"]
        request_id = request.get("id")
        is_request = "id" in request
        if request_id is not None and type(request_id) not in (str, int):
            self.send_error(None, -32600, "Invalid JSON-RPC request id")
            return
        if not is_request and method != "session/cancel":
            return
        params = request.get("params", {})
        try:
            if not isinstance(params, dict):
                raise AcpError(INVALID_PARAMS, "params must be an object")
            if method == "initialize":
                self.send_result(request_id, {
                    "protocolVersion": 1,
                    "agentInfo": {"name": f"pi-{self.profile}", "title": f"Pi ({self.profile.title()})", "version": "1.0.0"},
                    "agentCapabilities": {"promptCapabilities": {"image": False, "audio": False, "embeddedContext": False}},
                    "authMethods": [],
                })
            elif method == "session/new":
                self.start_request(request_id, lambda: self.new_session(params))
            elif method == "session/set_mode":
                self.find_session(params)
                if params.get("modeId") != self.mode()["id"]:
                    raise AcpError(INVALID_PARAMS, "Unknown modeId")
                self.send_result(request_id, {})
            elif method == "session/prompt":
                session = self.find_session(params)
                prompt = params.get("prompt")
                if not isinstance(prompt, list) or any(
                    not isinstance(block, dict) or block.get("type") != "text" or not isinstance(block.get("text"), str)
                    for block in prompt
                ):
                    raise AcpError(INVALID_PARAMS, "prompt must be an array of text blocks")
                text = "\n".join(block["text"] for block in prompt)
                if not text.strip():
                    raise AcpError(INVALID_PARAMS, "prompt must include nonempty text")
                session.new_prompt(request_id, text)
            elif method == "session/cancel":
                self.find_session(params).cancel()
                if is_request:
                    self.send_result(request_id, {})
            elif method in ("session/set_model", "session/set_config_option"):
                session = self.find_session(params)
                if method == "session/set_config_option" and params.get("configId") != "model":
                    raise AcpError(INVALID_PARAMS, "Unknown configId")
                key = "modelId" if method == "session/set_model" else "value"
                value = params.get(key)
                if not isinstance(value, str) or not value or not all(value.split("/", 1)):
                    raise AcpError(INVALID_PARAMS, f"{key} must be a model ID")
                if session.active or session.model_changing:
                    raise AcpError(SESSION_BUSY, "Pi session already has an active operation")
                session.model_changing = True
                self.start_request(request_id, lambda: self.set_model(session, value, method))
            else:
                raise AcpError(-32601, f"Method not found: {method}")
        except AcpError as error:
            if is_request:
                self.send_error(request_id, error.code, str(error), error.data)

    async def run(self) -> None:
        loop = asyncio.get_running_loop()
        reader = asyncio.StreamReader(limit=LINE_LIMIT)
        transport, _ = await loop.connect_read_pipe(lambda: asyncio.StreamReaderProtocol(reader), sys.stdin.buffer)
        for sig in (signal.SIGTERM, signal.SIGINT):
            loop.add_signal_handler(sig, transport.close)
        try:
            while raw := await reader.readline():
                try:
                    request = json.loads(raw)
                except (UnicodeError, ValueError):
                    self.send_error(None, -32700, "Invalid JSON")
                else:
                    self.handle(request)
        finally:
            transport.close()
            if self.legacy_end and not self.legacy_end.done():
                self.legacy_end.cancel()
            for task in self.tasks:
                task.cancel()
            await asyncio.gather(*self.tasks, return_exceptions=True)
            if self.legacy_end:
                await asyncio.gather(self.legacy_end, return_exceptions=True)
            await asyncio.gather(*(session.close("ACP input closed") for session in self.sessions.values()))


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--profile", default="default")
    parser.add_argument("--model")
    parser.add_argument("--thinking", choices=sorted(EFFORTS))
    parser.add_argument("--readonly", action="store_true", default=os.environ.get("TERN_DELEGATE_READONLY") == "1")
    parser.add_argument("--no-subagents", action="store_true", default=os.environ.get("TERN_DELEGATE_NO_SUBAGENTS") == "1")
    args = parser.parse_args()
    thinking = args.thinking or os.environ.get("TERN_DELEGATE_THINKING") or None
    if thinking is not None and thinking not in EFFORTS:
        parser.error("invalid TERN_DELEGATE_THINKING value")
    asyncio.run(PiAcpBridge(args.profile, args.model, readonly=args.readonly,
                            no_subagents=args.no_subagents, thinking=thinking).run())


if __name__ == "__main__":
    main()
