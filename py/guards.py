"""Optional target-host routing checks. Execution validation is independent of this mode."""

from __future__ import annotations

from pathlib import Path
import re

from config_loader import PolicyError, SCOPES, directory


def flag(request: dict, name: str) -> bool:
    value = request.get(name, False)
    if type(value) is not bool:
        raise PolicyError(f"{name} must be a boolean")
    return value


def strict(guards: dict) -> bool:
    return guards["enabled"] and guards["mode"] == "strict"


def context(request: dict, guards: dict) -> tuple[Path, bool]:
    cwd = directory(request.get("cwd"), "cwd")
    confirmed = flag(request, "work_confirmed")
    personal = flag(request, "personal_only")
    if confirmed and personal:
        raise PolicyError("Work confirmation conflicts with personal scope")
    if personal or not strict(guards):
        return cwd, not personal
    roots = [directory(path, "work root") for path in guards["work_roots"]]
    if Path("/") in roots:
        raise PolicyError("Filesystem root cannot be a work root")
    return cwd, confirmed or any(cwd.is_relative_to(root) for root in roots)


def classify(guards: dict, value: str, kind: str = "route") -> str | None:
    if not guards["enabled"]:
        return None
    matches = [scope for scope in SCOPES if any(
        re.search(pattern, value) for pattern in guards[f"{scope}_{kind}_patterns"]
    )]
    if strict(guards) and len(matches) != 1:
        issue = "Conflicting" if matches else "Unknown"
        raise PolicyError(f"[SCOPE BLOCKED] {issue} {kind}: {value}")
    return "work" if "work" in matches else next(iter(matches), None)


def authorize(guards: dict, scope: str, work_allowed: bool, routes: list[str], *,
              preset: str | None = None, profile_scope: str | None = None,
              live_model: str | None = None) -> str:
    if live_model is not None:
        if not isinstance(live_model, str) or not 0 < len(live_model) <= 256 or not live_model.isprintable():
            raise PolicyError("Invalid live worker model")
    scopes = {scope}
    if guards["enabled"]:
        if profile_scope:
            scopes.add(profile_scope)
        if preset:
            scopes.add(classify(guards, preset, "preset"))
        if strict(guards) and not routes:
            raise PolicyError("[SCOPE BLOCKED] Unknown default model route")
        for route in routes:
            scopes.add(classify(guards, route))
        if live_model is not None:
            scopes.add(classify(guards, live_model))
        if strict(guards) and len(scopes) != 1:
            raise PolicyError("[SCOPE BLOCKED] Conflicting role, profile, preset or model routes")
    if "work" in scopes:
        if not work_allowed:
            raise PolicyError("[SCOPE BLOCKED] Work route requires a work root or explicit work confirmation")
        return "work"
    return "personal"
