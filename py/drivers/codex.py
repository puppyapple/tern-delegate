"""Codex model discovery and per-launch CODEX_HOME overlays."""

from __future__ import annotations

from datetime import datetime
from hashlib import sha256
import json
import os
from pathlib import Path
import re
import stat
import time

from config_loader import (MODEL, PolicyError, executable, load_json, mapping,
                           parse_toml, read_text, token, validate_project)
from delegate_transport import private_runtime_dir
from drivers import (CODEX_EFFORT_ORDER, CODEX_EFFORTS, Launch, Options, ordered_models,
                     write_immutable_overlay)
from guards import strict

CACHE_TTL = 24 * 60 * 60


def settings_at(path: Path, *, trusted: bool = True) -> tuple[str, dict]:
    try:
        text = read_text(path, trusted=trusted)
    except FileNotFoundError:
        return "", {}
    return text, parse_toml(text)


def custom_provider(settings: dict) -> bool:
    return (
        settings.get("model_provider", "openai") != "openai"
        or any(k in settings for k in ("openai_base_url", "chatgpt_base_url", "profile"))
        or "openai" in mapping(settings.get("model_providers", {}), "Codex model providers")
    )


def work_route(home: Path, settings: dict, cwd: Path, *,
               model: str | None = None, enforce_scope: bool = False) -> bool:
    work = bool(os.environ.get("OPENAI_BASE_URL")) or custom_provider(settings)
    for root in (cwd, *cwd.parents):
        project_dir = root / ".codex"
        if project_dir != home:
            _, project = settings_at(project_dir / "config.toml", trusted=False)
            if root != Path.home():
                validate_project(project)
            work = work or custom_provider(project)
            if enforce_scope and "model" in project and project["model"] != model:
                raise PolicyError("[SCOPE BLOCKED] Project overrides the Codex route")
        if root == Path.home():
            break
    if enforce_scope and work:
        raise PolicyError("[SCOPE BLOCKED] Cannot verify custom Codex provider")
    return work


def cached_models(path: Path) -> list:
    try:
        cache = load_json(path)
        timestamp = path.lstat().st_mtime
        if "fetched_at" in cache:
            value = cache["fetched_at"]
            fetched = (datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp()
                       if isinstance(value, str) else float(value))
            timestamp = min(timestamp, fetched)
        if not 0 <= time.time() - timestamp <= CACHE_TTL:
            return []
        models = cache.get("models")
        return models if isinstance(models, list) else []
    except (ValueError, OSError, TypeError, OverflowError):
        return []


def catalog(home: Path, role: dict, settings: dict | None = None) -> dict:
    if settings is None:
        _, settings = settings_at(home / "config.toml")
    native = token(settings["model"], "Codex model", MODEL) if "model" in settings else ""
    default = role.get("default_model") or native
    effort = settings.get("model_reasoning_effort", "")
    if not isinstance(effort, str) or effort not in CODEX_EFFORTS | {"", "none", "minimal"}:
        raise PolicyError("Invalid default Codex effort")
    supported = {}
    preferred = {}
    for item in cached_models(home / "models_cache.json"):
        if not isinstance(item, dict) or item.get("visibility") != "list":
            continue
        slug = item.get("slug")
        if not isinstance(slug, str) or not MODEL.fullmatch(slug):
            continue
        levels = item.get("supported_reasoning_levels")
        efforts = []
        for level in levels if isinstance(levels, list) else ():
            value = level.get("effort") if isinstance(level, dict) else level
            if isinstance(value, str) and value in CODEX_EFFORTS and value not in efforts:
                efforts.append(value)
        supported[slug] = efforts
        if efforts:
            suggested = item.get("default_reasoning_level")
            preferred[slug] = suggested if suggested in efforts else efforts[0]
    known = [default, native, *supported]
    pinned = [m for m in role.get("pinned_models", []) if m in known]
    return {
        "default": default, "default_effort": effort,
        "models": ordered_models(default, pinned, known), "pinned": pinned,
        "supported_efforts": supported, "default_efforts": preferred, "efforts": CODEX_EFFORT_ORDER,
    }


def launch(cfg: dict, role: dict, cwd: Path, options: Options, runtime: Path) -> Launch:
    home = Path(cfg["adapters"]["codex"]["dir"]).resolve()
    if not home.is_dir() and home != Path.home() / ".codex":
        raise PolicyError("Missing configured Codex directory")
    original, settings = settings_at(home / "config.toml")
    info = catalog(home, role, settings)
    model = options.model or info["default"] or None
    if model and model not in info["models"]:
        raise PolicyError(f"Unknown Codex model: {model}")
    effort = options.effort or info["default_effort"]
    supported = info["supported_efforts"].get(model)
    if supported and effort not in supported:
        if options.effort:
            raise PolicyError(f"Codex model {model} does not support effort {effort}")
        effort = info["default_efforts"][model]
    routes = [model] if model else []
    work = work_route(home, settings, cwd, model=model, enforce_scope=strict(cfg["guards"]))
    if options.model or role.get("default_model") or options.effort:
        home, _ = codex_home_overlay(home, runtime, original, settings, model, effort)
    adapter = find_codex_acp_adapter(os.environ.get("TERN_CONFIG_DIR", ""))
    return Launch(["tern", "acp", "codex"], routes, model, backend=[str(adapter)] if adapter else None,
                  profile_scope="work" if work else None, env={"CODEX_HOME": str(home)})


CODEX_SHARED_RESOURCES = ("auth.json", "AGENTS.md", "AGENTS.override.md", "agents", "hooks.json", "plugins", "rules", "skills")
CODEX_OVERRIDE_KEY = re.compile(r'''^(?:model|model_reasoning_effort|"model"|"model_reasoning_effort"|'model'|'model_reasoning_effort')\s*=''')


def codex_home_overlay(cdir: Path, runtime_dir: Path, orig_text: str,
                       settings: dict, model: str | None, effort: str) -> tuple[Path, str]:

    out_lines: list[str] = []
    in_table = False
    for line in orig_text.splitlines():
        stripped = line.strip()
        if stripped.startswith("["):
            in_table = True
        if not in_table and CODEX_OVERRIDE_KEY.match(stripped):
            continue
        out_lines.append(line)
    overrides = {k: v for k, v in (("model", model), ("model_reasoning_effort", effort)) if v}
    header = [f"{key} = {json.dumps(value)}" for key, value in overrides.items()]
    text = "\n".join(header + out_lines) + "\n"
    if parse_toml(text) != {**settings, **overrides}:
        raise PolicyError("Codex overlay would change settings outside the model and effort")
    payload = text.encode("utf-8")
    digest = sha256(b"codex-home-v2\0" + os.fsencode(cdir) + b"\0" + payload).hexdigest()

    parent = private_runtime_dir(runtime_dir, create=True)
    homes_root = private_runtime_dir(parent / "codex-homes", create=True)
    home_dir = private_runtime_dir(homes_root / digest[:32], create=True)

    for name in CODEX_SHARED_RESOURCES:
        entry = cdir / name
        try:
            info = entry.lstat()
        except FileNotFoundError:
            continue
        kind = stat.S_ISREG if name.endswith((".json", ".md")) else stat.S_ISDIR
        if not kind(info.st_mode) or info.st_uid != os.geteuid() or (stat.S_ISREG(info.st_mode) and info.st_nlink != 1):
            raise PolicyError(f"Unexpected Codex source resource: {name}")
        link_path = home_dir / name
        try:
            link_path.symlink_to(entry)
        except FileExistsError:
            if not link_path.is_symlink() or os.readlink(link_path) != str(entry):
                raise PolicyError(f"Unexpected Codex overlay resource: {name}") from None

    write_immutable_overlay(home_dir / "config.toml", payload)
    return home_dir, digest


def find_codex_acp_adapter(original_config: str) -> Path | None:
    roots: list[Path] = []
    if original_config:
        roots.append(Path(original_config))
    home = Path.home()
    xdg_config = os.environ.get("XDG_CONFIG_HOME")
    xdg_data = os.environ.get("XDG_DATA_HOME")
    xdg_state = os.environ.get("XDG_STATE_HOME")
    roots.extend([
        home / "Library/Application Support/Tern",
        (Path(xdg_config) if xdg_config else home / ".config") / "tern",
        (Path(xdg_data) if xdg_data else home / ".local/share") / "tern",
        (Path(xdg_state) if xdg_state else home / ".local/state") / "tern",
    ])
    for root in roots:
        adapter = root / "agents/codex/node_modules/.bin/codex-acp"
        if adapter.is_absolute() and executable(str(adapter)):
            return adapter
    return executable("codex-acp")
