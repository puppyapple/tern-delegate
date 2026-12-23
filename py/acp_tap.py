#!/usr/bin/env python3
"""Relay an ACP worker's stdio and save a private snapshot of each settled reply."""

from __future__ import annotations

from dataclasses import dataclass, field
import json
import os
from pathlib import Path
from queue import SimpleQueue
import re
import signal
import stat
import subprocess
import sys
import tempfile
from threading import Thread
from typing import Callable, TextIO
import time

from delegate_transport import MAX_FRAME_BYTES, READ_CHUNK_BYTES, TOKEN_32, private_runtime_dir, runtime_dir

TAP_FILE_ENV = "TERN_DELEGATE_TAP_FILE"
CLIENT_CONFIG_ENV = "TERN_DELEGATE_TAP_PARENT_CONFIG"
TAP_NAME = re.compile(r"[0-9a-f]{32}\.json\Z")
RELAY_SIGNALS = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)


def tap_path(value: str | None) -> Path | None:
    if not value:
        return None
    path = Path(value)
    if path.parent != runtime_dir() / "turns" or not TAP_NAME.fullmatch(path.name):
        return None
    try:
        private_runtime_dir()
        private_runtime_dir(path.parent)
    except OSError:
        return None
    return path


@dataclass
class Prompt:
    seq: int
    session: str
    chunks: list[str] = field(default_factory=list)


class Recorder:
    def __init__(self, path: Path):
        self.path = path
        self.seq = 0
        self.published = 0
        self.requests: dict[int | str, Prompt] = {}
        self.sessions: dict[str, Prompt] = {}
        self.buffers = {True: bytearray(), False: bytearray()}

    def feed(self, incoming: bool, chunk: bytes | None) -> None:
        buffer = self.buffers[incoming]
        if chunk is None:
            if buffer:
                self.parse(incoming, bytes(buffer))
                buffer.clear()
            return
        parts = chunk.split(b"\n")
        buffer.extend(parts[0])
        if len(parts) == 1:
            return
        self.parse(incoming, bytes(buffer))
        for line in parts[1:-1]:
            self.parse(incoming, line)
        buffer[:] = parts[-1]

    def parse(self, incoming: bool, line: bytes) -> None:
        try:
            message = json.loads(line.decode("utf-8"))
            if not isinstance(message, dict) or message.get("jsonrpc") != "2.0":
                return
            params = message.get("params")
            request_id = message.get("id")
            if incoming:
                if message.get("method") == "session/prompt" and type(request_id) in (int, str):
                    session = params.get("sessionId") if isinstance(params, dict) else None
                    if isinstance(session, str):
                        self.seq += 1
                        prompt = Prompt(self.seq, session)
                        self.requests[request_id] = prompt
                        self.sessions[session] = prompt
            elif message.get("method") == "session/update" and isinstance(params, dict):
                self.update(params)
            elif "method" not in message and type(request_id) in (int, str) and ("result" in message or "error" in message):
                prompt = self.requests.pop(request_id, None)
                if prompt is not None:
                    if self.sessions.get(prompt.session) is prompt:
                        del self.sessions[prompt.session]
                    if prompt.seq > self.published:
                        self.publish(prompt, message)
        except (ValueError, TypeError, RecursionError, OSError):
            pass

    def update(self, params: dict) -> None:
        session = params.get("sessionId")
        prompt = self.sessions.get(session) if isinstance(session, str) else None
        update = params.get("update")
        if prompt is None or not isinstance(update, dict) or update.get("sessionUpdate") != "agent_message_chunk":
            return
        content = update.get("content")
        for part in content if isinstance(content, list) else [content]:
            if isinstance(part, dict) and part.get("type") == "text" and isinstance(part.get("text"), str):
                prompt.chunks.append(part["text"])

    def publish(self, prompt: Prompt, message: dict) -> None:
        result = message.get("result")
        reason = result.get("stopReason", result.get("stop_reason")) if isinstance(result, dict) else None
        error = message.get("error")
        if "error" in message and error is None:
            error = {"message": "Invalid ACP error response"}
        record = {
            "ok": error is None and reason == "end_turn",
            "seq": prompt.seq,
            "stop_reason": reason,
            "error": error,
            "text": "".join(prompt.chunks),
            "updated_at": time.time(),
        }
        write_private(self.path, lambda file: json.dump(record, file, ensure_ascii=False, separators=(",", ":")))
        self.published = prompt.seq


def write_private(path: Path, write: Callable[[TextIO], object]) -> None:
    with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=path.parent,
                                     prefix=f".{path.stem}-", delete=False) as temp:
        temporary = Path(temp.name)
        try:
            os.fchmod(temp.fileno(), 0o600)
            write(temp)
            temp.close()
            os.replace(temporary, path)
        finally:
            temporary.unlink(missing_ok=True)


def write_all(fd: int, data: bytes) -> None:
    remaining = memoryview(data)
    while remaining:
        remaining = remaining[os.write(fd, remaining):]


def run(command: list[str], env: dict[str, str], target: Path | None) -> int:
    child: subprocess.Popen | None = None
    pending_signals: list[int] = []
    stopping = False
    disconnect = False

    def forward_signal(signum: int, _frame) -> None:
        nonlocal stopping
        if signum in (signal.SIGHUP, signal.SIGTERM):
            stopping = True
        if child is None:
            pending_signals.append(signum)
            return
        try:
            os.killpg(child.pid, signum)
        except ProcessLookupError:
            pass

    for sig in RELAY_SIGNALS:
        signal.signal(sig, forward_signal)
    child = subprocess.Popen(command, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                             bufsize=0, start_new_session=True)
    for sig in pending_signals:
        try:
            os.killpg(child.pid, sig)
        except ProcessLookupError:
            break
    assert child.stdin is not None and child.stdout is not None
    events: SimpleQueue[tuple[bool, bytes | None] | None] = SimpleQueue()
    observer = None
    if target is not None:
        recorder = Recorder(target)

        def observe() -> None:
            while (event := events.get()) is not None:
                recorder.feed(*event)

        observer = Thread(target=observe, name="acp-recorder")
        observer.start()

    def send_input(child_input) -> None:
        try:
            with child_input:
                while chunk := os.read(sys.stdin.fileno(), READ_CHUNK_BYTES):
                    if observer is not None:
                        events.put((True, chunk))
                    write_all(child_input.fileno(), chunk)
        except OSError:
            pass
        finally:
            if observer is not None:
                events.put((True, None))

    Thread(target=send_input, args=(child.stdin,), name="acp-stdin", daemon=True).start()
    try:
        with child.stdout:
            while chunk := os.read(child.stdout.fileno(), READ_CHUNK_BYTES):
                write_all(sys.stdout.fileno(), chunk)
                if observer is not None:
                    events.put((False, chunk))
    except OSError:
        disconnect = True
        forward_signal(signal.SIGHUP, None)
    status = child.wait()
    if observer is not None:
        events.put((False, None))
        events.put(None)
        observer.join()
    if target is not None and (disconnect or stopping):
        try:
            target.unlink(missing_ok=True)
        except OSError:
            pass
    return status


def write_result(scope: str, worker: str, turn_id: str, text: str) -> Path:
    if (scope not in ("personal", "work") or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,63}", worker)
            or not re.fullmatch(r"(?:[a-f0-9]{24}|[a-f0-9]{32})", turn_id)):
        raise ValueError("Invalid result scope, worker or turn ID")
    root = private_runtime_dir(create=True)
    results = private_runtime_dir(root / "results", create=True)
    directory = private_runtime_dir(results / scope, create=True)
    path = directory / f"{worker}-{turn_id[:10]}.md"
    write_private(path, lambda file: file.write(text))
    entries = []
    for entry in directory.glob("*.md"):
        try:
            info = entry.lstat()
            if stat.S_ISREG(info.st_mode):
                entries.append((info.st_mtime_ns, entry))
        except FileNotFoundError:
            continue
    for _, old in sorted(entries, reverse=True)[40:]:
        old.unlink(missing_ok=True)
    return path


def export_result(args: list[str]) -> int:
    if len(args) != 3:
        return 2
    try:
        print(write_result(*args, sys.stdin.read()))
    except (ValueError, OSError):
        return 1
    return 0


def load_snapshot(source: Path) -> dict:
    fd = os.open(source, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
    with os.fdopen(fd, "rb") as file:
        info = os.fstat(file.fileno())
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid()
                or stat.S_IMODE(info.st_mode) != 0o600 or info.st_nlink != 1):
            raise ValueError("Expected a private tap snapshot file")
        record = json.load(file)
    if not isinstance(record, dict) or type(record.get("seq")) is not int:
        raise ValueError("Invalid tap snapshot sequence")
    return record


def read_sequence(args: list[str]) -> int:
    if len(args) != 1:
        return 2
    source = tap_path(args[0])
    if source is None:
        return 1
    try:
        record = load_snapshot(source)
    except FileNotFoundError:
        print(0)
        return 0
    except (ValueError, OSError, RecursionError):
        return 1
    if record["seq"] <= 0 or not isinstance(record.get("text"), str):
        return 1
    print(record["seq"])
    return 0


def read_snapshot(args: list[str]) -> int:
    if len(args) not in (2, 5):
        return 2
    source = tap_path(args[0])
    if source is None:
        return 1
    try:
        previous = int(args[1])
        record = load_snapshot(source)
        if record["seq"] <= previous:
            return 1
        text = record.get("text")
        ok = (record.get("ok") is True and record.get("error") is None
              and record.get("stop_reason") == "end_turn")
        if not isinstance(text, str) or (ok and not text):
            return 1
        payload = text.encode("utf-8")
        result_path = None
        if ok and len(args) == 5:
            result_path = str(write_result(*args[2:], text))
        limit = 150_000
        print(json.dumps({
            "ok": ok,
            "error": record.get("error"),
            "stop_reason": record.get("stop_reason"),
            "seq": record["seq"],
            "text": payload[-limit:].decode("utf-8", errors="ignore"),
            "truncated": len(payload) > limit,
            "result_path": result_path,
        }, ensure_ascii=False, separators=(",", ":")))
    except (ValueError, OSError, RecursionError):
        return 1
    return 0


def modal_paths(nonce: str, *, create: bool = False) -> tuple[Path, Path]:
    if not TOKEN_32.fullmatch(nonce):
        raise ValueError("Invalid modal nonce")
    root = private_runtime_dir(create=create)
    modal_dir = private_runtime_dir(root / "modal", create=create)
    return modal_dir / f"{nonce}.ctx.json", modal_dir / f"{nonce}.res.json"


def remove_tap_file(args: list[str]) -> int:
    if len(args) != 1:
        return 2
    target = tap_path(args[0])
    if target is None:
        return 1
    try:
        target.unlink(missing_ok=True)
    except OSError:
        return 1
    return 0


def write_modal_ctx(args: list[str]) -> int:
    if len(args) != 1:
        return 2
    try:
        ctx_path, res_path = modal_paths(args[0], create=True)
        payload = sys.stdin.buffer.read(MAX_FRAME_BYTES + 1)
        if len(payload) > MAX_FRAME_BYTES:
            return 1
        raw = payload.decode("utf-8")
        data = json.loads(raw)
        if not isinstance(data, dict):
            return 1
        res_path.unlink(missing_ok=True)
        write_private(ctx_path, lambda file: file.write(raw))
    except (ValueError, OSError):
        return 1
    return 0


def read_modal_res(args: list[str]) -> int:
    if len(args) != 1:
        return 2
    try:
        _, res_path = modal_paths(args[0], create=False)
        fd = os.open(res_path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
        with os.fdopen(fd, "rb") as file:
            info = os.fstat(file.fileno())
            if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or info.st_size > MAX_FRAME_BYTES:
                return 1
            raw = file.read(MAX_FRAME_BYTES).decode("utf-8")
        json.loads(raw)
        res_path.unlink(missing_ok=True)
        sys.stdout.write(raw)
    except (ValueError, OSError):
        return 1
    return 0


def clean_modal_files(args: list[str]) -> int:
    if len(args) != 1:
        return 2
    try:
        ctx_path, res_path = modal_paths(args[0], create=False)
        ctx_path.unlink(missing_ok=True)
        res_path.unlink(missing_ok=True)
    except (ValueError, OSError):
        return 0
    return 0


def main() -> int:
    if sys.argv[1:2] == ["--write-result"]:
        return export_result(sys.argv[2:])
    if sys.argv[1:2] == ["--read"]:
        return read_snapshot(sys.argv[2:])
    if sys.argv[1:2] == ["--sequence"]:
        return read_sequence(sys.argv[2:])
    if sys.argv[1:2] == ["--remove"]:
        return remove_tap_file(sys.argv[2:])
    if sys.argv[1:2] == ["--modal-write"]:
        return write_modal_ctx(sys.argv[2:])
    if sys.argv[1:2] == ["--modal-read"]:
        return read_modal_res(sys.argv[2:])
    if sys.argv[1:2] == ["--modal-clean"]:
        return clean_modal_files(sys.argv[2:])
    if len(sys.argv) < 3 or sys.argv[1] != "--":
        sys.exit("usage: acp_tap.py -- command [args ...]")
    env = os.environ.copy()
    target = tap_path(env.pop(TAP_FILE_ENV, None))
    parent_config = env.pop(CLIENT_CONFIG_ENV, None)
    if parent_config is not None:
        if parent_config:
            env["TERN_CONFIG_DIR"] = parent_config
        else:
            env.pop("TERN_CONFIG_DIR", None)
    try:
        status = run(sys.argv[2:], env, target)
    except FileNotFoundError as error:
        print(f"acp_tap: {error}", file=sys.stderr)
        return 127
    except OSError as error:
        print(f"acp_tap: {error}", file=sys.stderr)
        return 126
    if status < 0:
        sig = -status
        if sig not in (signal.SIGKILL, signal.SIGSTOP):
            signal.signal(sig, signal.SIG_DFL)
        os.kill(os.getpid(), sig)
        return 128 + sig
    return status


if __name__ == "__main__":
    sys.exit(main())
