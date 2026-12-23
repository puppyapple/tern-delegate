"""Shared launch data and private, content-addressed driver settings."""

from __future__ import annotations

from dataclasses import dataclass, field
import fcntl
import os
from pathlib import Path
import stat
import tempfile

from config_loader import MODEL, PolicyError, mapping, token

EFFORT_ORDER = ["default", "low", "medium", "high", "xhigh", "max"]
CODEX_EFFORT_ORDER = [*EFFORT_ORDER, "ultra"]
CODEX_EFFORTS = set(CODEX_EFFORT_ORDER[1:])
EFFORTS = {"off", "minimal", *EFFORT_ORDER[1:]}
THINKING = EFFORTS | {"auto", "inherit"}


@dataclass(frozen=True)
class Options:
    model: str | None
    effort: str | None
    preset: str | None
    readonly: bool
    no_subagents: bool
    goal_capable: bool


@dataclass
class Launch:
    command: list[str]
    routes: list[str]
    model: str | None = None
    backend: list[str] | None = None
    profile: str | None = None
    profile_scope: str | None = None
    preset: str | None = None
    env: dict[str, str] = field(default_factory=dict)


def ordered_models(default: str, pins: list[str], models: list[str]) -> list[str]:
    known = set(models)
    return list(dict.fromkeys(m for m in (default, *pins, *models) if m and m in known))


def model_catalog(config: dict) -> set[str]:
    models = set()
    for provider, details in mapping(config.get("providers", {}), "model providers").items():
        token(provider, "model provider")
        details = mapping(details, f"provider {provider}")
        items = details.get("models", [])
        if not isinstance(items, list):
            raise PolicyError(f"Invalid model catalog for {provider}")
        for item in items:
            model_id = item if isinstance(item, str) else mapping(item, "catalog model").get("id")
            model_id = token(model_id, "catalog model ID", MODEL)
            models.add(token(f"{provider}/{model_id}", "model route", MODEL))
    return models


def checked_model(value: str, catalog: set[str], *, allow_effort: bool) -> str:
    stable_model, separator, effort = value.partition(":")
    if separator and (not allow_effort or effort not in THINKING):
        raise PolicyError("Unsupported model thinking level")
    if stable_model not in catalog:
        raise PolicyError(f"Model override must match a configured model route: {stable_model}")
    return value


def write_immutable_overlay(target: Path, payload: bytes) -> None:
    lock_fd = os.open(str(target) + ".lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
    with os.fdopen(lock_fd, "rb") as lock:
        info = os.fstat(lock.fileno())
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid()
                or info.st_nlink != 1 or stat.S_IMODE(info.st_mode) != 0o600):
            raise PolicyError(f"Invalid overlay lock: {target}")
        fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
        try:
            target.lstat()
        except FileNotFoundError:
            with tempfile.NamedTemporaryFile(dir=target.parent, prefix=".overlay-", delete=False) as temp:
                temporary = Path(temp.name)
                try:
                    temp.write(payload)
                    temp.flush()
                    os.fchmod(temp.fileno(), 0o400)
                    os.fsync(temp.fileno())
                    os.replace(temporary, target)
                finally:
                    temporary.unlink(missing_ok=True)
        with os.fdopen(os.open(target, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as stored:
            info = os.fstat(stored.fileno())
            if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or info.st_nlink != 1
                    or stat.S_IMODE(info.st_mode) != 0o400 or stored.read(len(payload) + 1) != payload):
                raise PolicyError(f"Invalid immutable overlay: {target}")
