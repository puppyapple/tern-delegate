"""Pi profiles, model routes and trusted goal extensions."""

from __future__ import annotations

import os
from pathlib import Path
import stat
import sys

from config_loader import MODEL, PolicyError, directory, executable, load_json, token
from drivers import Launch, Options, checked_model, model_catalog, ordered_models

GOAL_EXTENSION = "npm/node_modules/@narumitw/pi-goal/dist/index.ts"


def resolve_pi_bin() -> str | None:
    for name in (os.environ.get("TERN_DELEGATE_PI_BIN"), "pi", str(Path.home() / "bin/pi"),
                 str(Path.home() / ".local/bin/pi"), "/usr/local/bin/pi"):
        if name and (path := executable(name)):
            return str(path)
    return None


def goal_extension(cfg: dict, profile: str) -> Path:
    adapter = cfg["adapters"]["pi"]
    entry = adapter["profiles"][profile]
    root = Path(entry["dir"])
    path = Path(entry.get("goal_extension", adapter.get("goal_extension", GOAL_EXTENSION))).expanduser()
    if not path.is_absolute():
        path = root / path
        if not path.resolve().is_relative_to(root):
            raise PolicyError("Pi goal extension leaves its profile")
    try:
        info = path.lstat()
        parent = path.parent.stat()
    except FileNotFoundError:
        raise PolicyError("Pi goal mode requires a trusted @narumitw/pi-goal extension") from None
    if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or info.st_mode & 0o022
            or parent.st_uid != os.geteuid() or parent.st_mode & 0o022):
        raise PolicyError("Unsafe Pi goal extension")
    return path


def profile_models(cfg: dict, profile: str, model: str | None = None) -> tuple[Path, str, set[str]]:
    profiles = cfg["adapters"]["pi"]["profiles"]
    if profile not in profiles:
        raise PolicyError(f"Unknown Pi profile: {profile}")
    root = directory(profiles[profile]["dir"], "Pi profile")
    models = model_catalog(load_json(root / "models.json"))
    if not model:
        settings = load_json(root / "settings.json")
        provider = token(settings.get("defaultProvider"), "Pi default provider")
        name = token(settings.get("defaultModel"), "Pi default model", MODEL)
        model = f"{provider}/{name}"
    return root, checked_model(model, models, allow_effort=False), models


def catalog(cfg: dict, role: dict) -> dict:
    profile = role["pi_profile"]
    _, default, models = profile_models(cfg, profile, role.get("default_model"))
    pins = [m for m in role["pinned_models"] if m in models]
    return {"default": default, "models": ordered_models(default, pins, sorted(models)),
            "pinned": pins, "scope": cfg["adapters"]["pi"]["profiles"][profile].get("scope", role["scope"])}


def launch(cfg: dict, role_id: str, role: dict, options: Options) -> Launch:
    profile = role["pi_profile"]
    _, model, models = profile_models(cfg, profile, options.model or role.get("default_model"))
    if options.goal_capable:
        goal_extension(cfg, profile)
    env = {"TERN_DELEGATE_ROLE": role_id, "TERN_DELEGATE_CONFIG_DIGEST": cfg["config_digest"]}
    if program := resolve_pi_bin():
        env["TERN_DELEGATE_PI_BIN"] = program
    if options.readonly:
        env["TERN_DELEGATE_READONLY"] = "1"
    if options.no_subagents:
        env["TERN_DELEGATE_NO_SUBAGENTS"] = "1"
    if options.effort:
        env["TERN_DELEGATE_THINKING"] = options.effort
    if options.goal_capable:
        env["TERN_DELEGATE_GOAL"] = "1"
    bridge = Path(__file__).resolve().parents[1] / "pi-acp-bridge.py"
    backend = [sys.executable, "-B", str(bridge), "--profile", profile, "--model", model]
    scope = cfg["adapters"]["pi"]["profiles"][profile].get("scope")
    return Launch(["tern", "acp", f"tern-delegate-{role_id}", "--model", model], sorted(models), model,
                  backend=backend, profile=profile, profile_scope=scope, env=env)
