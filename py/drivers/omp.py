"""Inspect OMP routes and freeze the resolved model roles for this worker."""

from __future__ import annotations

from hashlib import sha256
import json
from pathlib import Path

from config_loader import MODEL, PolicyError, mapping, read_text, token, validate_project
from delegate_transport import private_runtime_dir
from drivers import (THINKING, Launch, Options, checked_model, model_catalog,
                     write_immutable_overlay)
from guards import classify, strict

READ_TOOLS = "read,grep,glob"
NO_AGENT_TOOLS = "read,edit,write,bash,grep,glob"
# OMP 19.1.1 discovers these MCP sources independently of the built-in --tools list.
OMP_MCP_PROVIDERS = [
    "native", "agent-plugins", "claude", "claude-plugins", "codex", "cursor", "gemini",
    "opencode", "mcp-json", "omp-plugins", "vscode", "windsurf",
]


def load_yaml(path: Path, *, trusted: bool = True) -> dict:
    try:
        import yaml
    except ImportError:
        raise PolicyError("OMP requires PyYAML. Install it in the selected Python environment.") from None

    class UniqueLoader(yaml.SafeLoader):
        def construct_mapping(self, node, deep=False):
            keys = [self.construct_object(key_node, deep=deep) for key_node, _ in node.value]
            if any(not isinstance(key, str) for key in keys) or len(set(keys)) != len(keys):
                raise PolicyError(f"Invalid or duplicate YAML mapping key in {path.name}")
            return super().construct_mapping(node, deep=deep)

    try:
        content = yaml.load(read_text(path, trusted=trusted), Loader=UniqueLoader)
    except yaml.YAMLError:
        raise PolicyError(f"Invalid YAML in {path}") from None
    return mapping(content if content is not None else {}, path.name)


def model_settings(config: dict) -> tuple[dict, dict]:
    roles = mapping(config.get("modelRoles", {}), "OMP modelRoles")
    retry = mapping(config.get("retry", {}), "OMP retry")
    fallback = mapping(retry.get("fallbackChains", {}), "OMP retry.fallbackChains")
    for role, route in roles.items():
        token(role, "OMP model role")
        token(route, "model route", MODEL)
    for role, chain in fallback.items():
        token(role, "OMP fallback role")
        if not isinstance(chain, list):
            raise PolicyError(f"Invalid OMP fallback chain for {role}")
        for route in chain:
            token(route, "fallback model route", MODEL)
    return roles, fallback


def immutable_overlay(runtime_dir: Path, overlay: dict) -> tuple[Path, str]:
    payload = (json.dumps(overlay, ensure_ascii=True, sort_keys=True, indent=2) + "\n").encode("utf-8")
    digest = sha256(payload).hexdigest()
    parent = private_runtime_dir(runtime_dir, create=True)
    directory = private_runtime_dir(parent / "omp-overlays", create=True)
    target = directory / f"{digest}.yml"
    write_immutable_overlay(target, payload)
    return target, digest


def presets(cfg: dict) -> dict:
    if not any(role["driver"] == "omp" for role in cfg["roles"].values()):
        return {}
    source = Path(cfg["adapters"]["omp"]["config_path"])
    return mapping(load_yaml(source).get("modelPresets", {}), "OMP modelPresets")


def route_id(route: str) -> str:
    model, separator, effort = route.partition(":")
    if separator and effort not in THINKING:
        raise PolicyError("Unsupported OMP route thinking level")
    return model


def preset_affinity(guards: dict, name: str, entry: dict) -> str | None:
    roles, chains = model_settings(entry)
    scope = classify(guards, name, "preset")
    routes = [*roles.values(), *(route for chain in chains.values() for route in chain)]
    scopes = {classify(guards, route_id(route)) for route in routes}
    if strict(guards) and scopes - {scope}:
        raise PolicyError("[SCOPE BLOCKED] Conflicting preset routes")
    if scope == "work" or "work" in scopes:
        return "work"
    return "personal" if scope == "personal" or "personal" in scopes else None


def preset_scope(guards: dict, name: str, entry: dict) -> str:
    return preset_affinity(guards, name, entry) or "personal"


def override_profile(cfg: dict, role: dict, name: str, preset: dict) -> tuple[str, str]:
    guards = cfg["guards"]
    scope = preset_affinity(guards, name, preset)
    if strict(guards) and scope != role["scope"]:
        raise PolicyError("[SCOPE BLOCKED] Conflicting OMP role and preset")
    candidates = [r for r in cfg["roles"].values()
                  if r["driver"] == "omp" and (scope is None or r["scope"] == scope)]
    exact = [r for r in candidates if r.get("omp_preset") == name]
    if not exact and scope in (None, role["scope"]):
        return role["omp_profile"], role["scope"]
    profiles = {(r["omp_profile"], r["scope"]) for r in exact or candidates}
    if len(profiles) != 1:
        raise PolicyError("[SCOPE BLOCKED] No unique OMP profile for the requested preset")
    return next(iter(profiles))


def catalog(cfg: dict) -> dict:
    buckets = {"personal": [], "work": [], "all": []}
    for name, entry in sorted(presets(cfg).items()):
        try:
            token(name, "OMP preset")
            scope = preset_scope(cfg["guards"], name, mapping(entry, "OMP preset"))
        except PolicyError:
            continue
        roles = entry.get("modelRoles", {})
        item = {"id": name, "thinking": entry.get("defaultThinkingLevel", ""),
                **{f"{key}_model": roles.get(key, "").partition(":")[0] for key in ("default", "plan", "task")}}
        buckets[scope].append(item)
        buckets["all"].append(item)
    return buckets


def project_settings(path: Path) -> dict:
    if path.parent.is_symlink():
        raise PolicyError("Refusing a symlinked project OMP directory")
    try:
        data = load_yaml(path, trusted=False)
    except FileNotFoundError:
        return {}
    validate_project(data)
    return data


def launch(cfg: dict, role: dict, cwd: Path, options: Options, runtime: Path) -> Launch:
    adapter = cfg["adapters"]["omp"]
    source = Path(adapter["config_path"])
    base = load_yaml(source)
    name = options.preset or role.get("omp_preset")
    profile, profile_scope = role["omp_profile"], role["scope"]
    chosen = {}
    if name:
        choices = mapping(base.get("modelPresets", {}), "OMP modelPresets")
        if name not in choices:
            raise PolicyError(f"Unknown OMP preset: {name}")
        chosen = mapping(choices[name], f"OMP preset {name}")
        if chosen.keys() - {"defaultThinkingLevel", "modelRoles", "retry"}:
            raise PolicyError(f"Unsupported settings in OMP preset {name}")
    if options.preset:
        profile, profile_scope = override_profile(cfg, role, options.preset, chosen)
    profile_path = source if profile == "default" else Path(adapter["profiles_dir"]) / profile / "agent/config.yml"
    roles, fallback = model_settings(base if profile == "default" else load_yaml(profile_path))
    roles, fallback = dict(roles), dict(fallback)
    for ancestor in (*reversed(cwd.parents), cwd):
        project_dir = ancestor / ".omp"
        path = project_dir / "config.yml"
        if not path.is_symlink() and not path.exists():
            path = project_dir / "config.yaml"
        project = project_settings(path)
        project_roles, project_fallback = model_settings(project)
        roles.update(project_roles)
        fallback.update(project_fallback)
    preset_roles, preset_fallback = model_settings(chosen)
    roles.update(preset_roles)
    fallback.update(preset_fallback)
    models = model_catalog(load_yaml(profile_path.with_name("models.yml")))
    model = options.model or role.get("default_model")
    if model:
        roles["default"] = checked_model(model, models, allow_effort=True)
    if "default" not in roles:
        raise PolicyError("OMP has no resolved default model")
    if options.effort:
        roles["default"] = roles["default"].partition(":")[0] + ":" + options.effort
    routes = [*roles.values(), *(route for chain in fallback.values() for route in chain)]
    overlay = {"modelRoles": roles, "retry": {"fallbackChains": fallback}, "modelRoleStorage": "global"}
    if options.effort or "defaultThinkingLevel" in chosen:
        level = options.effort or chosen["defaultThinkingLevel"]
        if not isinstance(level, str) or level not in THINKING:
            raise PolicyError("Invalid OMP thinking level")
        overlay["defaultThinkingLevel"] = level
    if options.goal_capable:
        overlay["goal"] = {"enabled": True}
    native_profile = Path.home() / ".omp/profiles" / profile / "agent"
    selected = profile if profile_path.parent == native_profile else "default"
    env = {"PI_CODING_AGENT_DIR": str(profile_path.parent), "PI_CONFIG_FILES": "",
           "PI_CONFIG_DIR": ".omp", "OMP_PROFILE": selected, "PI_PROFILE": selected}
    command = ["omp", "--profile", selected]
    if profile_path.name != "config.yml":
        command += ["--config", str(profile_path)]
    if options.readonly or options.no_subagents:
        tools = READ_TOOLS if options.readonly else NO_AGENT_TOOLS
        if options.goal_capable:
            tools += ",goal"
        command += ["--tools", tools, "--no-extensions", "--no-skills"]
        overlay["mcp"] = {"enableProjectConfig": False}
        overlay["dev"] = {"autoqa": False}
        overlay["disabledProviders"] = OMP_MCP_PROVIDERS
    if options.readonly:
        command += ["--no-lsp"]
    path, _ = immutable_overlay(runtime, overlay)
    command += ["--config", str(path)]
    return Launch(command, [*map(route_id, routes), *sorted(models)], route_id(roles["default"]),
                  profile=profile, profile_scope=profile_scope, preset=name, env=env)
