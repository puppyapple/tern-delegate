"""Shared limits and local Unix-socket checks for the delegation transport."""

from __future__ import annotations

import ctypes
import json
import os
from pathlib import Path
import re
import socket
import stat
import struct
import sys
import time


TEMP_ROOT = Path("/tmp")
TOKEN_32 = re.compile(r"[0-9a-f]{32}\Z")
MAX_FRAME_BYTES = 1_048_576
FRAME_TIMEOUT_SECONDS = 5
DEFAULT_WAIT_SECONDS = 60
MAX_WAIT_SECONDS = 3615
READ_CHUNK_BYTES = 65_536

WINDOW_KEY = re.compile(r"[A-Za-z0-9_.-]+")


def runtime_dir() -> Path:
    base = os.environ.get("XDG_RUNTIME_DIR", "")
    if os.path.isabs(base) and ".." not in Path(base).parts:
        root = Path(base)
        child = root / "tern-delegate"
        endpoints = ("ssh-" + "0" * 40, "forward-" + "0" * 32 + ".sock", "bridge-" + "0" * 32 + ".sock")
        if all(len(os.fsencode(child / name)) < 100 for name in endpoints):
            try:
                private_runtime_dir(root)
                try:
                    private_runtime_dir(child)
                except FileNotFoundError:
                    pass
                return child
            except OSError:
                pass
    return TEMP_ROOT / f"tern-delegate-{os.geteuid()}"


def private_runtime_dir(path: Path | None = None, *, create: bool = False) -> Path:
    path = Path(os.path.abspath(path if path is not None else runtime_dir()))
    if create:
        path.mkdir(mode=0o700, exist_ok=True)
    info = path.lstat()
    if (
        not stat.S_ISDIR(info.st_mode)
        or info.st_uid != os.geteuid()
        or stat.S_IMODE(info.st_mode) != 0o700
    ):
        raise PermissionError(f"Tern delegate runtime directory must be owned by you with mode 0700: {path}")
    return path


def socket_path(window_key: str, runtime_dir: Path | None = None) -> Path:
    if runtime_dir is None:
        runtime_dir = private_runtime_dir()
    if window_key == "":
        return runtime_dir / "bridge.sock"
    if not WINDOW_KEY.fullmatch(window_key):
        raise ValueError(f"Invalid Tern window key: {window_key!r}")
    path = runtime_dir / f"bridge-{window_key}.sock"
    if len(os.fsencode(path)) >= 100:
        raise ValueError("Tern window socket path too long")
    return path


def require_local_peer(conn: socket.socket) -> None:
    if hasattr(socket, "SO_PEERCRED"):
        credentials = conn.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, struct.calcsize("iII"))
        _, uid, _ = struct.unpack("iII", credentials)
    else:
        getpeereid = ctypes.CDLL(None, use_errno=True).getpeereid
        peer_uid = ctypes.c_uint()
        peer_gid = ctypes.c_uint()
        if getpeereid(conn.fileno(), ctypes.byref(peer_uid), ctypes.byref(peer_gid)) != 0:
            error = ctypes.get_errno()
            raise OSError(error, os.strerror(error))
        uid = peer_uid.value
    if uid != os.geteuid():
        raise PermissionError("Tern delegate socket peer must belong to the current user")


def remaining(deadline: float) -> float:
    seconds = deadline - time.monotonic()
    if seconds <= 0:
        raise TimeoutError("Tern delegate socket deadline expired")
    return seconds


def append_frame(buffer: bytearray, chunk: bytes) -> bytes | None:
    contents, boundary, _ = chunk.partition(b"\n")
    if len(buffer) + len(contents) >= MAX_FRAME_BYTES:
        raise ValueError(f"Tern delegate frame exceeds {MAX_FRAME_BYTES} bytes")
    buffer.extend(contents)
    return bytes(buffer) if boundary else None


def read_frame(conn: socket.socket, deadline: float) -> bytes:
    buffer = bytearray()
    while True:
        conn.settimeout(remaining(deadline))
        chunk = conn.recv(READ_CHUNK_BYTES)
        if not chunk:
            raise EOFError("Tern delegate socket closed before a complete frame")
        frame = append_frame(buffer, chunk)
        if frame is not None:
            return frame


def decode_message(frame: bytes) -> dict:
    def reject_constant(value: str) -> None:
        raise ValueError(f"Invalid JSON constant: {value}")

    def unique(pairs):
        fields = dict(pairs)
        if len(fields) != len(pairs):
            raise ValueError("Duplicate JSON key")
        return fields

    message = json.loads(frame.decode("utf-8"), parse_constant=reject_constant, object_pairs_hook=unique)
    if not isinstance(message, dict):
        raise ValueError("Tern delegate message must be a JSON object")
    return message


def encode_message(message: dict) -> bytes:
    frame = (json.dumps(message, ensure_ascii=False, allow_nan=False) + "\n").encode("utf-8")
    if len(frame) > MAX_FRAME_BYTES:
        raise ValueError(f"Tern delegate frame exceeds {MAX_FRAME_BYTES} bytes")
    return frame


def wait_seconds(value: object) -> float:
    if type(value) not in (int, float) or not 0 < value <= MAX_WAIT_SECONDS:
        raise ValueError(f"bridge_timeout_sec must be between 0 and {MAX_WAIT_SECONDS} seconds")
    return float(value)


if __name__ == "__main__":
    if sys.argv[1:] != ["--print-runtime-dir"]:
        sys.exit("usage: delegate_transport.py --print-runtime-dir")
    try:
        print(json.dumps({"ok": True, "runtime_dir": str(private_runtime_dir(create=True))}))
    except (OSError, ValueError) as error:
        print(json.dumps({"ok": False, "error": str(error)}))
        sys.exit(1)
