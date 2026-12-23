"""Load the target user's trusted delegation settings without consulting the project."""

from __future__ import annotations

from hashlib import sha256
import json
import os
from pathlib import Path
import re
import shutil
import stat

from delegate_transport import decode_message

TOKEN = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,127}")
MODEL = re.compile(r"[A-Za-z0-9][A-Za-z0-9._+/@-]{0,254}(?::[a-zA-Z0-9_-]{1,32})?")
SCOPES = ("personal", "work")
FEATURES = ("goal", "effort", "readonly", "no_subagents")
RESERVED = {
    "PATH", "HOME", "SHELL", "BASH_ENV", "ENV", "ZDOTDIR", "NODE_OPTIONS", "NODE_PATH",
    "VIRTUAL_ENV", "RUBYOPT", "PERL5OPT", "GIT_EXEC_PATH", "GIT_CONFIG", "OPENAI_BASE_URL",
}
RESERVED_PREFIXES = ("LD_", "DYLD_", "TERN_", "CODEX_", "PYTHON", "PI_", "OMP_", "XDG_", "BASH_FUNC_")


class ConfigError(ValueError):
    pass


class PolicyError(ValueError):
    pass


def mapping(value: object, label: str) -> dict:
    if not isinstance(value, dict) or any(not isinstance(key, str) for key in value):
        raise PolicyError(f"{label} must be a mapping with string keys")
    return value


def token(value: object, label: str, pattern: re.Pattern = TOKEN) -> str:
    if not isinstance(value, str) or not pattern.fullmatch(value):
        raise PolicyError(f"Invalid {label}")
    return value


def absolute(value: object, label: str) -> Path:
    if not isinstance(value, str) or not value or not value.isprintable():
        raise ConfigError(f"Invalid {label}")
    path = Path(value).expanduser()
    if not path.is_absolute() or ".." in path.parts:
        raise ConfigError(f"{label} must be an absolute path without '..'")
    return path


def directory(value: object, label: str) -> Path:
    if not isinstance(value, str) or not value or not value.isprintable():
        raise PolicyError(f"Invalid {label}")
    path = Path(value).expanduser()
    if not path.is_absolute():
        raise PolicyError(f"{label} must be absolute")
    path = path.resolve(strict=True)
    if not path.is_dir():
        raise PolicyError(f"{label} is not a directory")
    return path


def validate_project(data: dict) -> None:
    pending = [data]
    seen = set()
    while pending:
        node = pending.pop()
        if id(node) in seen:
            continue
        seen.add(id(node))
        if isinstance(node, dict):
            if node.keys() & {"command", "backend", "env", "host", "guards"}:
                raise PolicyError("Project settings cannot supply execution options")
            pending.extend(node.values())
        elif isinstance(node, list):
            pending.extend(node)


def read_text(path: Path, *, trusted: bool = True) -> str:
    fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
    with os.fdopen(fd, encoding="utf-8") as file:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or (trusted and (
                info.st_uid != os.geteuid() or info.st_mode & 0o022)):
            raise PolicyError(f"Unsafe file: {path}")
        return file.read()


def load_json(path: Path) -> dict:
    return decode_message(read_text(path).encode("utf-8"))


def parse_toml(text: str) -> dict:
    try:
        import tomllib
    except ImportError:
        try:
            import tomli as tomllib
        except ImportError:
            raise ConfigError("TOML requires Python 3.11+ or tomli on Python 3.10") from None
    return tomllib.loads(text)


def read_config(path: Path) -> dict:
    parent = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        info = os.fstat(parent)
        if info.st_uid != os.geteuid() or info.st_mode & 0o002:
            raise ConfigError(f"Unsafe config directory: {path.parent}")
        fd = os.open(path.name, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW, dir_fd=parent)
        with os.fdopen(fd, "rb") as stream:
            info = os.fstat(fd)
            if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or info.st_mode & 0o022:
                raise ConfigError(f"Unsafe configuration file: {path}")
            data = stream.read()
    finally:
        os.close(parent)
    if path.suffix == ".json":
        return decode_message(data)
    if path.suffix == ".toml":
        return parse_toml(data.decode("utf-8"))
    raise ConfigError("Expected a .toml or .json configuration file")


def executable(name: str) -> Path | None:
    found = shutil.which(name)
    if not found or not os.path.isabs(found):
        return None
    try:
        path = Path(found)
        resolved = path.resolve(strict=True)
        for entry in (path.parent, resolved.parent, resolved):
            info = entry.stat()
            if info.st_uid not in {0, os.geteuid()} or info.st_mode & 0o022:
                return None
        if resolved.is_file() and os.access(resolved, os.X_OK):
            return path
    except (OSError, RuntimeError):
        pass
    return None


def discover() -> dict:
    roles = {}
    for driver in ("codex", "pi", "omp"):
        if executable(driver) is not None:
            roles[driver] = {"driver": driver, "label": {"codex": "Codex", "pi": "Pi", "omp": "OMP"}[driver]}
    return {"schema_version": 1, "roles": roles}


def keys(table: dict, allowed: set[str], label: str) -> None:
    extra = table.keys() - allowed
    if extra:
        raise ConfigError(f"Unknown {label} field: {sorted(extra)[0]}")


def strings(value: object, label: str) -> list[str]:
    if not isinstance(value, list) or any(not isinstance(x, str) or not x.isprintable() for x in value):
        raise ConfigError(f"{label} must be an array of printable strings")
    return value


def validate_acp(role: dict) -> None:
    mode = role.get("backend_mode", "registered" if "command" in role else "stdio")
    role["backend_mode"] = mode
    if mode not in ("registered", "stdio") or ("command" in role) == ("backend" in role):
        raise ConfigError("Specify one ACP command or backend and its mode")
    if mode == "registered":
        command = strings(role.get("command"), "command")
        if len(command) != 3 or command[:2] != ["tern", "acp"]:
            raise ConfigError("Registered ACP command must be [tern, acp, ID]")
        token(command[2], "registered ACP ID")
    else:
        backend = strings(role.get("backend"), "backend")
        if not backend:
            raise ConfigError("Empty ACP backend")
        program = absolute(backend[0], "ACP backend")
        if program.name in {"sh", "bash", "zsh", "fish", "env", "dash", "ksh"}:
            raise ConfigError("Use a direct stdio ACP executable")
        if program.name == "tern" or program.resolve().name == "tern" or any(
                Path(arg).name == "tern" and backend[i + 1] == "acp" for i, arg in enumerate(backend[:-1])):
            raise ConfigError("Use registered mode for tern acp")
        backend[0] = str(program)
    for name in FEATURES:
        if type(role.get(f"supports_{name}", False)) is not bool:
            raise ConfigError(f"supports_{name} must be a boolean")
    for name, value in mapping(role.get("env", {}), "env").items():
        if (not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", name) or name.upper() in RESERVED
                or name.upper().startswith(RESERVED_PREFIXES)
                or not isinstance(value, str) or not value.isprintable()):
            raise ConfigError(f"Invalid or reserved environment setting: {name}")
    if role.get("skill_syntax", "slash") not in ("slash", "dollar", "pi_skill"):
        raise ConfigError("Invalid skill_syntax")
    for model in strings(role.get("models", []), "models"):
        token(model, "ACP model", MODEL)


def validate_adapters(cfg: dict) -> None:
    adapters = mapping(cfg.setdefault("adapters", {}), "adapters")
    keys(adapters, {"codex", "omp", "pi"}, "adapter")
    for driver, paths in {
        "codex": {"dir": "~/.codex"},
        "omp": {"config_path": "~/.omp/agent/config.yml", "profiles_dir": "~/.omp/profiles"},
    }.items():
        entry = mapping(adapters.setdefault(driver, {}), driver)
        keys(entry, set(paths), driver)
        for key, default in paths.items():
            entry[key] = str(absolute(entry.get(key, default), f"{driver}.{key}"))
    pi = mapping(adapters.setdefault("pi", {}), "pi")
    keys(pi, {"profiles", "goal_extension"}, "pi")
    profiles = mapping(pi.setdefault("profiles", {"default": {"dir": "~/.pi/agent"}}), "profiles")
    roots = []
    for name, profile in profiles.items():
        token(name, "Pi profile")
        keys(mapping(profile, name), {"dir", "scope", "goal_extension"}, name)
        if profile.get("scope", "personal") not in SCOPES:
            raise ConfigError("Invalid Pi scope")
        root = absolute(profile.get("dir"), "Pi profile directory").resolve()
        if root == Path("/") or any(root.is_relative_to(p) or p.is_relative_to(root) for p in roots):
            raise ConfigError("Pi profiles must use separate, non-nested directories")
        roots.append(root)
        profile["dir"] = str(root)
    for table in [pi, *profiles.values()]:
        if "goal_extension" in table:
            value = table["goal_extension"]
            if not isinstance(value, str) or not value or not value.isprintable() or ".." in Path(value).parts:
                raise ConfigError("Invalid Pi goal extension path")


def validate_role(name: str, role: dict, profiles: dict) -> None:
    token(name, "role")
    driver = role.get("driver")
    specific = {
        "codex": set(), "omp": {"omp_profile", "omp_preset"}, "pi": {"pi_profile"},
        "acp": {"command", "backend", "backend_mode", "env", "models", "skill_syntax",
                *(f"supports_{feature}" for feature in FEATURES)},
    }
    if not isinstance(driver, str) or driver not in specific:
        raise ConfigError(f"Unknown driver for role {name}")
    keys(role, {"driver", "scope", "default_model", "pinned_models", "label", "notes"} | specific[driver], name)
    for key in ("label", "notes"):
        if not isinstance(role.get(key, ""), str):
            raise ConfigError(f"Invalid {key}")
    if role.get("default_model", "") != "":
        token(role["default_model"], "default model", MODEL)
    for model in strings(role.setdefault("pinned_models", []), "pinned_models"):
        token(model, "pinned model", MODEL)
    if driver == "pi":
        profile = token(role.setdefault("pi_profile", "default"), "Pi profile")
        if profile not in profiles:
            raise ConfigError(f"Unknown Pi profile: {profile}")
        role.setdefault("scope", profiles[profile].get("scope", "personal"))
    elif driver == "omp":
        token(role.setdefault("omp_profile", "default"), "OMP profile")
        if "omp_preset" in role:
            token(role["omp_preset"], "OMP preset")
    elif driver == "acp":
        validate_acp(role)
    if role.setdefault("scope", "personal") not in SCOPES:
        raise ConfigError(f"Invalid scope for {name}")


def validate_config(cfg: dict) -> dict:
    keys(cfg, {"schema_version", "defaults", "adapters", "roles", "guards", "remote_hosts"}, "config")
    if type(cfg.get("schema_version")) is not int or cfg["schema_version"] != 1:
        raise ConfigError("Expected schema_version = 1")
    defaults = mapping(cfg.setdefault("defaults", {}), "defaults")
    keys(defaults, {"placement", "locale", "python"}, "defaults")
    if defaults.setdefault("placement", "child_tab") not in ("child_tab", "right_slot", "parked"):
        raise ConfigError("Unknown placement")
    if defaults.setdefault("locale", "en") not in ("en", "zh"):
        raise ConfigError("Unknown locale")
    if defaults.setdefault("python", "auto") != "auto":
        defaults["python"] = str(absolute(defaults["python"], "Python path"))
    validate_adapters(cfg)
    for name, role in mapping(cfg.setdefault("roles", {}), "roles").items():
        validate_role(name, mapping(role, name), cfg["adapters"]["pi"]["profiles"])
    guards = mapping(cfg.setdefault("guards", {}), "guards")
    patterns = {f"{scope}_{kind}_patterns" for scope in SCOPES for kind in ("route", "preset")}
    keys(guards, {"enabled", "mode", "work_roots"} | patterns, "guards")
    if type(guards.setdefault("enabled", False)) is not bool or guards.setdefault("mode", "compat") not in ("compat", "strict"):
        raise ConfigError("Invalid guards settings")
    for root in strings(guards.setdefault("work_roots", []), "work_roots"):
        if absolute(root, "work root").resolve() == Path("/"):
            raise ConfigError("Filesystem root cannot be a work root")
    for key in patterns:
        for pattern in strings(guards.setdefault(key, []), key):
            if not pattern:
                raise ConfigError("Empty routing pattern")
            re.compile(pattern)
    for name, host in mapping(cfg.setdefault("remote_hosts", {}), "remote_hosts").items():
        token(name, "remote host")
        if len(name) > 64 or name == "local":
            raise ConfigError("Invalid remote alias")
        keys(mapping(host, name), {"python", "plugin_dir"}, "remote host")
        python = host.setdefault("python", "python3")
        if isinstance(python, str) and python.startswith("/"):
            absolute(python, "remote Python")
        else:
            token(python, "remote Python")
        if host.setdefault("plugin_dir", "") != "":
            if not isinstance(host["plugin_dir"], str) or not host["plugin_dir"].startswith("/"):
                raise ConfigError("Remote plugin directory must be absolute")
            absolute(host["plugin_dir"], "remote plugin directory")
    cfg["config_digest"] = sha256(json.dumps(cfg, sort_keys=True, allow_nan=False).encode()).hexdigest()
    return cfg


def load_config(path: Path | None = None) -> dict:
    try:
        if path is not None or "TERN_DELEGATE_CONFIG" in os.environ:
            explicit = str(path) if path is not None else os.environ["TERN_DELEGATE_CONFIG"]
            return validate_config(read_config(absolute(explicit, "configuration file")))
        root = Path.home() / ".config/tern-delegate"
        for filename in ("config.toml", "config.json"):
            candidate = root / filename
            try:
                candidate.lstat()
            except FileNotFoundError:
                continue
            return validate_config(read_config(candidate))
        return validate_config(discover())
    except ConfigError:
        raise
    except (OSError, ValueError, RuntimeError, TypeError, re.error, OverflowError) as error:
        raise ConfigError(f"Invalid delegation configuration: {error}") from error
