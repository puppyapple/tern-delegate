#!/usr/bin/env python3
"""Resolve one delegation request on the host that will run the worker."""

from __future__ import annotations

from hashlib import sha256
import json
import os
from pathlib import Path
import select
import subprocess
import sys
import time

from config_loader import MODEL, PolicyError, executable, load_config, token
from delegate_transport import MAX_FRAME_BYTES, decode_message, encode_message, private_runtime_dir
from drivers import CODEX_EFFORT_ORDER, CODEX_EFFORTS, EFFORT_ORDER, EFFORTS, Options
from drivers import acp, codex, omp, pi
from guards import authorize, context, flag

SKIP_DIRS = {
    ".git", "node_modules", "target", ".venv", "venv", "__pycache__",
    "dist", "build", ".next", ".nuxt", ".cache", ".turbo", ".idea", ".vscode",
}
ALLOWED_DOT_DIRS = {".github", ".agents", ".omp", ".tern"}
MAX_WORKSPACE_FILES = 600
MAX_SCAN_ENTRIES = 12_000
MAX_GIT_BYTES = 1_048_576


def mention_path(cwd: Path, raw: bytes) -> str | None:
    try:
        rel = raw.decode("utf-8")
        parts = rel.split("/")
        if (
            not rel or any(ord(c) < 32 or ord(c) == 127 for c in rel)
            or any(part in {"", ".", ".."} for part in parts)
            or any(part in SKIP_DIRS or (part.startswith(".") and part not in ALLOWED_DOT_DIRS) for part in parts[:-1])
            or parts[-1].startswith(".")
        ):
            return None
        path = cwd / rel
        if path.resolve(strict=True) == path and path.is_file():
            return rel
    except (OSError, UnicodeError, RuntimeError):
        return None
    return None


def git_workspace_files(cwd: Path, limit: int) -> list[str] | None:
    command = ["git", "-C", str(cwd), "-c", "core.fsmonitor=false", "ls-files", "-z",
               "--cached", "--others", "--exclude-standard", "--", "."]
    env = {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}
    try:
        proc = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, env=env)
    except OSError:
        return None
    out: dict[str, None] = {}
    pending = b""
    remaining = MAX_GIT_BYTES
    deadline = time.monotonic() + 1.2
    with proc:
        assert proc.stdout is not None
        try:
            while remaining and len(out) < limit:
                timeout = deadline - time.monotonic()
                if timeout <= 0 or not select.select([proc.stdout], [], [], timeout)[0]:
                    break
                chunk = os.read(proc.stdout.fileno(), min(16_384, remaining))
                if not chunk:
                    try:
                        status = proc.wait(timeout=max(0, deadline - time.monotonic()))
                    except subprocess.TimeoutExpired:
                        break
                    return list(out) if status == 0 else None
                remaining -= len(chunk)
                *rows, pending = (pending + chunk).split(b"\0")
                for raw in rows:
                    if time.monotonic() >= deadline:
                        return list(out)
                    if (rel := mention_path(cwd, raw)) is not None:
                        out[rel] = None
                        if len(out) == limit:
                            break
        finally:
            if proc.poll() is None:
                proc.kill()
    return list(out)


def workspace_files(cwd: Path, limit: int = MAX_WORKSPACE_FILES) -> list[str]:
    limit = min(MAX_WORKSPACE_FILES, limit)
    if limit <= 0:
        return []
    if (tracked := git_workspace_files(cwd, limit)) is not None:
        return tracked
    results: list[str] = []
    dirs = [(cwd, 0)]
    budget = MAX_SCAN_ENTRIES
    deadline = time.monotonic() + 1.0
    while dirs:
        root, depth = dirs.pop()
        try:
            with os.scandir(root) as entries:
                for entry in entries:
                    if budget <= 0 or time.monotonic() >= deadline:
                        return sorted(results)
                    budget -= 1
                    if entry.name in SKIP_DIRS or (entry.name.startswith(".") and entry.name not in ALLOWED_DOT_DIRS):
                        continue
                    if depth < 5 and entry.is_dir(follow_symlinks=False):
                        dirs.append((Path(entry.path), depth + 1))
                    elif entry.is_file(follow_symlinks=False):
                        relative = Path(entry.path).relative_to(cwd).as_posix()
                        if (rel := mention_path(cwd, os.fsencode(relative))) is not None:
                            results.append(rel)
                            if len(results) >= limit:
                                return sorted(results)
        except OSError:
            continue
    return sorted(results)


def capabilities(role: dict) -> dict:
    driver = role["driver"]
    if driver == "acp":
        return acp.capabilities(role)
    restricted = driver in ("omp", "pi")
    return {"goal": True, "effort": True, "readonly": restricted,
            "no_subagents": restricted, "models": True}


def role_info(role_id: str, role: dict) -> dict:
    return {
        "id": role_id, "label": role.get("label") or role_id,
        "driver": role["driver"], "family": role["driver"], "scope": role["scope"],
        "omp_preset": role.get("omp_preset"), "pi_profile": role.get("pi_profile"),
        "default_model": role.get("default_model", ""), "pinned_models": role["pinned_models"],
        "notes": role.get("notes", ""), "capabilities": capabilities(role),
        "skill_syntax": role.get("skill_syntax", {"codex": "dollar", "pi": "pi_skill"}.get(role["driver"], "slash")),
    }


def catalog_info(cfg: dict, cwd: Path | None = None, *, include_files: bool = True) -> dict:
    roles = [role_info(name, role) for name, role in cfg["roles"].items()]
    pi_models, acp_models, errors = {}, {}, {}
    omp_presets = {"personal": [], "work": [], "all": []}
    codex_models = {"default": "", "default_effort": "", "models": [], "pinned": [],
                    "supported_efforts": {}, "default_efforts": {}, "efforts": CODEX_EFFORT_ORDER}
    by_driver = {}
    for name, role in cfg["roles"].items():
        by_driver.setdefault(role["driver"], []).append(role)
        if role["driver"] == "acp":
            acp_models[name] = acp.catalog(role)
    custom_codex = False
    try:
        if codex_roles := by_driver.get("codex"):
            home = Path(cfg["adapters"]["codex"]["dir"]).resolve()
            _, settings = codex.settings_at(home / "config.toml")
            codex_models = codex.catalog(home, codex_roles[0] if len(codex_roles) == 1 else {}, settings)
            if cfg["guards"]["enabled"] and cwd:
                custom_codex = codex.work_route(home, settings, cwd)
    except (ValueError, OSError, RuntimeError) as error:
        errors["codex"] = str(error)
        custom_codex = cfg["guards"]["enabled"]
    if custom_codex:
        for entry in roles:
            if entry["driver"] == "codex":
                entry["scope"] = "work"
    try:
        if "omp" in by_driver:
            omp_presets = omp.catalog(cfg)
    except (ValueError, OSError, RuntimeError) as error:
        errors["omp"] = str(error)
    if "pi" in by_driver:
        for profile, entry in cfg["adapters"]["pi"]["profiles"].items():
            members = [r for r in by_driver["pi"] if r["pi_profile"] == profile]
            role = {"pi_profile": profile, "scope": entry.get("scope", "personal"), "pinned_models": []}
            if len(members) == 1:
                role = members[0]
            elif members and all(r.get("default_model") for r in members):
                role["default_model"] = members[0]["default_model"]
            try:
                pi_models[profile] = pi.catalog(cfg, role)
            except (ValueError, OSError, RuntimeError) as error:
                errors[f"pi.{profile}"] = str(error)
                pi_models[profile] = {"default": "", "models": [], "pinned": [],
                                      "scope": entry.get("scope", role["scope"])}
        for scope in ("work", "personal"):
            matches = [p for p in pi_models.values() if p["scope"] == scope]
            if len(matches) == 1:
                pi_models.setdefault(scope, matches[0])
    return {
        "roles": roles, "efforts": EFFORT_ORDER, "codex_efforts": CODEX_EFFORT_ORDER,
        "omp_presets": omp_presets, "codex_models": codex_models,
        "pi_models": pi_models, "acp_models": acp_models, "adapter_errors": errors,
        "files": workspace_files(cwd) if cwd and include_files else [],
    }


def parse_options(req: dict, driver: str, caps: dict, goal: bool) -> Options:
    preset = token(req["preset"], "preset") if req.get("preset") is not None else None
    if preset and driver != "omp":
        raise PolicyError("A preset requires an OMP role")
    model = token(req["model"], "model", MODEL) if req.get("model") is not None else None
    effort = req.get("effort")
    if effort in (None, "", "default"):
        effort = None
    else:
        allowed = CODEX_EFFORTS if driver == "codex" else EFFORTS
        if driver == "acp":
            allowed = EFFORTS | CODEX_EFFORTS
        if token(effort, "effort") not in allowed:
            raise PolicyError(f"Unsupported {driver} effort")
    readonly = flag(req, "readonly")
    no_subagents = flag(req, "no_subagents")
    goal_capable = flag(req, "goal_capable") if "goal_capable" in req else goal
    if goal and not goal_capable:
        raise PolicyError("Worker launched without goal capability")
    for feature, requested in (("goal", goal_capable), ("effort", effort), ("no_subagents", no_subagents),
                               ("readonly", readonly and driver != "codex")):
        if requested and not caps[feature]:
            raise PolicyError(f"{driver} does not support --{feature.replace('_', '-')}")
    return Options(model, effort, preset, readonly, no_subagents, goal_capable)


def resolve(req: dict, cfg: dict, runtime_dir: Path | None = None) -> dict:
    op = req.get("op")
    if op not in ("bootstrap", "context", "catalog", "send"):
        raise PolicyError("Unknown policy operation")
    if req.keys() - {"op", "cwd", "work_confirmed", "personal_only", "include_files", "role", "model",
                     "preset", "effort", "readonly", "no_subagents", "goal", "goal_capable", "live_model", "tap_launch"}:
        raise PolicyError("Unsupported policy request field")
    runtime = private_runtime_dir(runtime_dir, create=True)
    guards = cfg["guards"]
    result = {"ok": True, "runtime_dir": str(runtime), "locale": cfg["defaults"]["locale"],
              "default_placement": cfg["defaults"]["placement"], "config_digest": cfg["config_digest"],
              "guards_enabled": guards["enabled"], "guards_mode": guards["mode"]}
    if op == "bootstrap":
        return dict(result, remote_hosts=cfg["remote_hosts"], python=cfg["defaults"]["python"])
    cwd, work_allowed = context(req, guards)
    result.update(cwd=str(cwd), work_allowed=work_allowed)
    if op == "context":
        return result
    if op == "catalog":
        files = "include_files" not in req or flag(req, "include_files")
        return dict(result, **catalog_info(cfg, cwd, include_files=files))

    role_id = token(req.get("role"), "role")
    role = cfg["roles"].get(role_id)
    if role is None:
        raise PolicyError(f"Unknown worker role: {role_id}")
    driver = role["driver"]
    caps = capabilities(role)
    goal = flag(req, "goal")
    capture = flag(req, "tap_launch")
    options = parse_options(req, driver, caps, goal)
    if driver == "omp":
        plan = omp.launch(cfg, role, cwd, options, runtime)
    elif driver == "pi":
        plan = pi.launch(cfg, role_id, role, options)
    elif driver == "codex":
        plan = codex.launch(cfg, role, cwd, options, runtime)
        if capture and not plan.backend:
            raise PolicyError("Tern's Codex ACP adapter is unavailable")
    else:
        plan = acp.launch(role_id, role, options)

    live = req.get("live_model")
    live_route = live
    if driver == "omp" and guards["enabled"] and isinstance(live, str) and ":" in live:
        live_route = omp.route_id(live)
    scope = authorize(guards, role["scope"], work_allowed, plan.routes,
                      preset=plan.preset, profile_scope=plan.profile_scope, live_model=live_route)
    if scope == "work" and driver != "omp":
        plan.env["TERN_DELEGATE_WORK_CWD"] = str(cwd)
    if plan.backend and driver != "codex":
        command, _ = acp.registry_command(plan, runtime, role_id, role.get("label") or role_id, False)
    else:
        command = acp.client_command(plan)
    argv = plan.backend or plan.command
    program = executable(argv[0])
    backend = [str(program.resolve()) if program else argv[0], *argv[1:]]
    if driver == "pi" and "TERN_DELEGATE_PI_BIN" in plan.env:
        backend.append(str(Path(plan.env["TERN_DELEGATE_PI_BIN"]).resolve()))
    if driver == "acp" and not plan.backend:
        backend.append(os.environ.get("TERN_CONFIG_DIR", ""))
    identity = [role_id, driver, scope, str(cwd), backend, plan.profile, command,
                options.readonly, options.no_subagents, options.effort, options.goal_capable,
                cfg["config_digest"]]
    result.update(role=role_id, family=driver, driver=driver, scope=scope, command=command,
                  fingerprint=sha256(json.dumps(identity, sort_keys=True).encode()).hexdigest(),
                  observed_model=live, model=plan.model, effort=options.effort, goal=goal,
                  goal_capable=options.goal_capable, goal_max_chars=4000 if driver in ("codex", "pi") else None,
                  readonly_enforced=options.readonly and caps["readonly"], capabilities=caps,
                  skill_syntax=role_info(role_id, role)["skill_syntax"])
    if capture and plan.backend:
        result["launch_command"], result["tap_file"] = acp.registry_command(
            plan, runtime, role_id, role.get("label") or role_id, True)
    return result


def main() -> None:
    try:
        raw = sys.stdin.buffer.read(MAX_FRAME_BYTES + 1)
        if len(raw) > MAX_FRAME_BYTES:
            raise PolicyError("Policy request exceeds the frame limit")
        frame = encode_message(resolve(decode_message(raw), load_config()))
    except (ValueError, TypeError, RuntimeError, OSError, OverflowError) as error:
        frame = encode_message({"ok": False, "error": str(error)[:4096].encode("utf-8", "replace").decode()})
    sys.stdout.buffer.write(frame)


if __name__ == "__main__":
    main()
