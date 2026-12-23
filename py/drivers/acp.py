"""Launch registered Tern agents directly or wrap a trusted stdio backend once."""

from __future__ import annotations

from hashlib import sha256
import json
import os
from pathlib import Path
import shlex
import sys

from config_loader import FEATURES, PolicyError, executable
from delegate_transport import private_runtime_dir
from drivers import Launch, Options, ordered_models, write_immutable_overlay

PY_DIR = Path(__file__).resolve().parents[1]


def capabilities(role: dict) -> dict:
    return {**{name: role.get(f"supports_{name}", False) for name in FEATURES},
            "models": bool(role.get("models") or role.get("default_model"))}


def catalog(role: dict) -> dict:
    default = role.get("default_model", "")
    models = [default, *role.get("models", [])]
    return {"default": default, "models": ordered_models(default, role["pinned_models"], models)}


def launch(role_id: str, role: dict, options: Options) -> Launch:
    info = catalog(role)
    model = options.model or info["default"] or None
    if model and model not in info["models"]:
        raise PolicyError(f"Unknown ACP model: {model}")
    if role["backend_mode"] == "registered":
        command = role["command"].copy()
        backend = None
    else:
        backend = role["backend"]
        if executable(backend[0]) is None:
            raise PolicyError("ACP backend must be a trusted executable")
        command = ["tern", "acp", f"tern-delegate-{role_id}"]
    if model:
        command += ["--model", model]
    env = dict(role.get("env", {}))
    for key, value in (("READONLY", options.readonly), ("NO_SUBAGENTS", options.no_subagents),
                       ("GOAL", options.goal_capable), ("THINKING", options.effort)):
        if value:
            env[f"TERN_DELEGATE_{key}"] = "1" if value is True else value
    return Launch(command, [model] if model else [], model, backend=backend, env=env)


def client_command(plan: Launch) -> str:
    if not plan.env:
        return shlex.join(plan.command)
    return shlex.join(["env", *(f"{k}={v}" for k, v in sorted(plan.env.items())), *plan.command])


def registry_command(plan: Launch, runtime: Path, role_id: str, label: str,
                     capture: bool) -> tuple[str, str | None]:
    if not plan.backend or plan.command[:2] != ["tern", "acp"]:
        raise PolicyError("Missing stdio ACP backend")
    alias = f"tern-delegate-{role_id}"
    settings = {"agents": {"custom": [{
        "id": alias, "name": label, "command": sys.executable,
        "args": ["-B", str(PY_DIR / "acp_tap.py"), "--", *plan.backend], "env": {},
    }]}}
    payload = (json.dumps(settings, sort_keys=True) + "\n").encode()
    root = private_runtime_dir(runtime, create=True)
    clients = private_runtime_dir(root / "acp-clients", create=True)
    registry = private_runtime_dir(clients / sha256(payload).hexdigest()[:32], create=True)
    write_immutable_overlay(registry / "settings.json", payload)
    env = dict(plan.env, TERN_CONFIG_DIR=str(registry),
               TERN_DELEGATE_TAP_PARENT_CONFIG=os.environ.get("TERN_CONFIG_DIR", ""))
    target = None
    if capture:
        turns = private_runtime_dir(root / "turns", create=True)
        target = str(turns / f"{os.urandom(16).hex()}.json")
    env["TERN_DELEGATE_TAP_FILE"] = target or ""
    command = ["tern", "acp", alias, *plan.command[3:]]
    return shlex.join(["env", *(f"{k}={v}" for k, v in sorted(env.items())), *command]), target
