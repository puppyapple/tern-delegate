#!/usr/bin/env python3
"""Serve one JSON-line request and response per local Tern delegation socket."""

from __future__ import annotations

from contextlib import ExitStack, contextmanager, suppress
from dataclasses import dataclass, field
import fcntl
import os
from pathlib import Path
import re
import selectors
import signal
import socket
import stat
import sys
import tempfile
import time
import uuid

from delegate_transport import (
    DEFAULT_WAIT_SECONDS,
    FRAME_TIMEOUT_SECONDS,
    MAX_FRAME_BYTES,
    READ_CHUNK_BYTES,
    TOKEN_32,
    append_frame,
    decode_message,
    encode_message,
    private_runtime_dir,
    read_frame,
    remaining,
    require_local_peer,
    runtime_dir,
    socket_path,
    wait_seconds,
)


MAX_CLIENTS = 32
CLOSED_RESPONSE = encode_message({"ok": False, "error": "Tern plugin bridge closed"})
BUSY_RESPONSE = encode_message({"ok": False, "error": "Tern plugin bridge is busy"})


@contextmanager
def socket_lock(path: Path):
    directory = private_runtime_dir(path.parent, create=True)
    path = directory / path.name
    lock_fd = os.open(
        str(path) + ".lock",
        os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK,
        0o600,
    )
    try:
        lock = os.fstat(lock_fd)
        if (
            not stat.S_ISREG(lock.st_mode)
            or lock.st_uid != os.geteuid()
            or lock.st_nlink != 1
            or stat.S_IMODE(lock.st_mode) != 0o600
        ):
            raise PermissionError(f"Tern bridge lock must be an owner-only file: {path}.lock")
        try:
            fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as error:
            raise RuntimeError(f"Tern bridge already owns socket: {path}") from error

        yield path
    finally:
        os.close(lock_fd)


@contextmanager
def listen(path: Path):
    with socket_lock(path) as path:
        remove_stale_socket(path)
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
            listener.bind(str(path))
            bound = path.lstat()
            try:
                path.chmod(0o600)
                listener.listen(MAX_CLIENTS)
                listener.setblocking(False)
                yield listener
            finally:
                unlink_owned_path(path, bound)


def unlink_owned_path(path: Path, owner: os.stat_result) -> None:
    with suppress(FileNotFoundError):
        if os.path.samestat(path.lstat(), owner):
            path.unlink()


def remove_stale_socket(path: Path) -> None:
    try:
        info = path.lstat()
    except FileNotFoundError:
        return
    if not stat.S_ISSOCK(info.st_mode) or info.st_uid != os.geteuid():
        raise PermissionError(f"Tern bridge endpoint is not an owned socket: {path}")
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as probe:
        probe.settimeout(FRAME_TIMEOUT_SECONDS)
        try:
            probe.connect(str(path))
        except ConnectionRefusedError:
            unlink_owned_path(path, info)
            return
        except FileNotFoundError:
            return
    raise RuntimeError(f"Tern bridge socket is already listening: {path}")


def publish_tunnel(staging: Path, path: Path) -> None:
    if staging.parent != path.parent or not re.fullmatch(r"forward-[a-f0-9]{32}\.sock", staging.name):
        raise ValueError("Invalid SSH forwarding socket path")
    private_runtime_dir(path.parent)
    owner = staging.lstat()
    if not stat.S_ISSOCK(owner.st_mode) or owner.st_uid != os.geteuid():
        raise PermissionError(f"Tern forwarding endpoint is not an owned socket: {staging}")
    try:
        with socket_lock(path) as path:
            remove_stale_socket(path)
            staging.chmod(0o600)
            os.link(staging, path, follow_symlinks=False)
            try:
                read_tunnel_frames(LiveFrames(path.parent))
            finally:
                unlink_owned_path(path, owner)
    finally:
        unlink_owned_path(staging, owner)


def log_live_frame_error(error: Exception) -> None:
    with suppress(OSError):
        print(f"tern-delegate live frame: {error}", file=sys.stderr, flush=True)


class LiveFrames:
    def __init__(self, runtime: Path):
        self.directory = runtime / "live-frames"
        self.owned: dict[Path, os.stat_result] = {}

    def close(self) -> None:
        for path in list(self.owned):
            try:
                self.remove(path)
            except OSError as error:
                log_live_frame_error(error)

    def publish(self, message: dict) -> None:
        try:
            token = message.get("live_frame")
            if not isinstance(token, str) or not TOKEN_32.fullmatch(token):
                raise ValueError("Invalid live frame token")
            path = self.directory / f"{token}.json"
            payload = message.get("payload")
            if payload is False:
                self.remove(path)
                return
            if (
                not isinstance(payload, dict)
                or not isinstance(payload.get("window"), str)
                or type(payload.get("pane")) is not int
                or payload["pane"] <= 0
                or not isinstance(payload.get("frame"), dict)
            ):
                raise ValueError("Invalid live frame payload")

            contents = encode_message(payload)
            directory = private_runtime_dir(self.directory, create=True)
            self.check_panel_binding(path, payload)
            staging = None
            try:
                with tempfile.NamedTemporaryFile(dir=directory, delete=False) as temporary:
                    staging = Path(temporary.name)
                    temporary.write(contents)
                    owner = os.fstat(temporary.fileno())
                os.replace(staging, path)
                self.owned[path] = owner
                staging = None
            finally:
                if staging is not None:
                    staging.unlink(missing_ok=True)
        except (OSError, ValueError, RecursionError) as error:
            log_live_frame_error(error)

    def check_panel_binding(self, path: Path, payload: dict) -> None:
        with suppress(FileNotFoundError):
            current = path.lstat()
            previous = self.owned.get(path)
            if previous is None or not os.path.samestat(current, previous):
                fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
                with os.fdopen(fd, "rb") as orphan:
                    info = os.fstat(orphan.fileno())
                    if (
                        previous is not None or not stat.S_ISREG(info.st_mode)
                        or info.st_uid != os.geteuid() or stat.S_IMODE(info.st_mode) != 0o600
                        or info.st_size > MAX_FRAME_BYTES
                    ):
                        raise FileExistsError(f"Live frame belongs to another publisher: {path}")
                    binding = decode_message(orphan.read(MAX_FRAME_BYTES))
                    if binding.get("window") != payload["window"] or binding.get("pane") != payload["pane"]:
                        raise FileExistsError(f"Live frame belongs to another panel: {path}")

    def remove(self, path: Path) -> None:
        owner = self.owned.get(path)
        if owner is not None:
            unlink_owned_path(path, owner)
            del self.owned[path]


def read_tunnel_frames(frames: LiveFrames) -> None:
    stream = sys.stdin.buffer
    try:
        while line := stream.readline(MAX_FRAME_BYTES):
            if not line.endswith(b"\n"):
                while line and not line.endswith(b"\n"):
                    line = stream.readline(MAX_FRAME_BYTES)
                continue
            try:
                frames.publish(decode_message(line))
            except (ValueError, RecursionError) as error:
                log_live_frame_error(error)
    finally:
        frames.close()


def validate_request(request: dict) -> None:
    if request.keys() & {"host", "_host", "command", "backend", "env", "guards", "launch_command", "via_main"}:
        raise ValueError("Execution settings cannot be supplied over the bridge")
    for key in ("nonce", "token"):
        if key in request and (not isinstance(request[key], str) or not TOKEN_32.fullmatch(request[key])):
            raise ValueError(f"Invalid {key}")


@dataclass
class Client:
    conn: socket.socket
    deadline: float
    host_tag: str = "local"
    input: bytearray = field(default_factory=bytearray)
    request_id: str | None = None
    response: memoryview | None = None


class Bridge:
    def __init__(self, selector: selectors.BaseSelector, listeners: list[tuple[str, socket.socket]], wake: socket.socket):
        self.selector = selector
        self.listeners = listeners
        self.wake = wake
        self.stdin = sys.stdin.fileno()
        self.stdout = sys.stdout.fileno()
        self.clients: dict[socket.socket, Client] = {}
        self.pending: dict[str, Client] = {}
        self.outgoing: dict[str, bytes] = {}
        self.writing_request: str | None = None
        self.write_offset = 0
        self.write_deadline = 0.0
        self.plugin_input = bytearray()
        self.discard_plugin_frame = False
        self.live_frames = LiveFrames(Path(listeners[0][1].getsockname()).parent)

    def run(self) -> None:
        os.set_blocking(self.stdin, False)
        os.set_blocking(self.stdout, False)
        for host_tag, listener in self.listeners:
            self.selector.register(
                listener,
                selectors.EVENT_READ,
                lambda event, sock=listener, tag=host_tag: self.accept_client(sock, tag),
            )
        self.selector.register(self.stdin, selectors.EVENT_READ, self.read_plugin)
        self.selector.register(self.wake, selectors.EVENT_READ)
        try:
            while True:
                deadlines = [client.deadline for client in self.clients.values()]
                if self.writing_request is not None:
                    deadlines.append(self.write_deadline)
                timeout = max(0, min(deadlines) - time.monotonic()) if deadlines else None
                ready = self.selector.select(timeout)
                if any(key.fileobj is self.wake for key, _ in ready):
                    return
                self.expire_clients()
                for key, event in ready:
                    try:
                        current = self.selector.get_key(key.fileobj)
                    except KeyError:
                        continue
                    if current is key and key.data(event) is False:
                        return
        finally:
            self.live_frames.close()
            self.pending.clear()
            self.outgoing.clear()
            for client in list(self.clients.values()):
                with suppress(OSError):
                    client.conn.send(CLOSED_RESPONSE if client.response is None else client.response)
                self.close_client(client)

    def accept_client(self, listener: socket.socket, host_tag: str) -> None:
        try:
            conn, _ = listener.accept()
        except BlockingIOError:
            return
        conn.setblocking(False)
        try:
            require_local_peer(conn)
            if len(self.clients) == MAX_CLIENTS:
                conn.send(BUSY_RESPONSE)
                conn.close()
                return
        except OSError:
            conn.close()
            return
        client = Client(conn, time.monotonic() + FRAME_TIMEOUT_SECONDS, host_tag=host_tag)
        self.clients[conn] = client
        self.selector.register(conn, selectors.EVENT_READ, lambda event: self.read_client(client))

    def read_client(self, client: Client) -> None:
        try:
            chunk = client.conn.recv(READ_CHUNK_BYTES)
            if not chunk:
                self.close_client(client)
                return
            frame = append_frame(client.input, chunk)
            if frame is None:
                return
            request = decode_message(frame)
            validate_request(request)
            wait = wait_seconds(request.get("bridge_timeout_sec", DEFAULT_WAIT_SECONDS))
            request_id = str(uuid.uuid4())
            request["req_id"] = request_id
            request["_host"] = client.host_tag
            outgoing = encode_message(request)
        except BlockingIOError:
            return
        except OSError:
            self.close_client(client)
            return
        except (ValueError, RecursionError) as error:
            self.respond(client, encode_message({"ok": False, "error": str(error)}))
            return

        self.selector.unregister(client.conn)
        client.input.clear()
        client.request_id = request_id
        client.deadline = time.monotonic() + wait
        self.pending[request_id] = client
        if not self.outgoing:
            self.selector.register(self.stdout, selectors.EVENT_WRITE, self.write_plugin)
        self.outgoing[request_id] = outgoing

    def write_plugin(self, _event: int) -> None:
        if self.writing_request is None:
            self.writing_request = next(iter(self.outgoing))
            self.write_deadline = time.monotonic() + FRAME_TIMEOUT_SECONDS
        request_id = self.writing_request
        try:
            self.write_offset += os.write(self.stdout, memoryview(self.outgoing[request_id])[self.write_offset:])
        except BlockingIOError:
            return
        if self.write_offset == len(self.outgoing[request_id]):
            self.outgoing.pop(request_id)
            self.writing_request = None
            self.write_offset = 0
            if not self.outgoing:
                self.selector.unregister(self.stdout)

    def read_plugin(self, _event: int) -> bool:
        try:
            chunk = os.read(self.stdin, READ_CHUNK_BYTES)
        except BlockingIOError:
            return True
        if not chunk:
            return False
        lines = chunk.split(b"\n")
        for line in lines[:-1]:
            self.process_plugin_line(line + b"\n")
            self.plugin_input.clear()
            self.discard_plugin_frame = False
        self.process_plugin_line(lines[-1])
        return True

    def process_plugin_line(self, chunk: bytes) -> None:
        if self.discard_plugin_frame:
            return
        try:
            frame = append_frame(self.plugin_input, chunk)
            if frame is None:
                return
            response = decode_message(frame)
            request_id = response.get("req_id")
            if isinstance(request_id, str) and request_id in self.pending:
                self.respond(self.pending[request_id], frame + b"\n")
            elif "live_frame" in response:
                self.live_frames.publish(response)
        except (ValueError, RecursionError):
            self.plugin_input.clear()
            self.discard_plugin_frame = True

    def respond(self, client: Client, response: bytes) -> None:
        self.clear_request(client)
        client.input.clear()
        client.response = memoryview(response)
        client.deadline = time.monotonic() + FRAME_TIMEOUT_SECONDS
        try:
            self.selector.unregister(client.conn)
        except KeyError:
            pass
        self.selector.register(client.conn, selectors.EVENT_WRITE, lambda event: self.write_client(client))

    def write_client(self, client: Client) -> None:
        try:
            sent = client.conn.send(client.response)
        except BlockingIOError:
            return
        except OSError:
            self.close_client(client)
            return
        client.response = client.response[sent:]
        if not client.response:
            self.close_client(client)

    def clear_request(self, client: Client) -> None:
        request_id = client.request_id
        if request_id is None:
            return
        client.request_id = None
        self.pending.pop(request_id, None)
        if request_id == self.writing_request:
            return
        if self.outgoing.pop(request_id, None) is not None and not self.outgoing:
            self.selector.unregister(self.stdout)

    def expire_clients(self) -> None:
        now = time.monotonic()
        if self.writing_request is not None and self.write_deadline <= now:
            raise TimeoutError("Timed out writing to Tern window")
        for client in list(self.clients.values()):
            if client.deadline > now:
                continue
            if client.request_id is not None:
                self.respond(client, encode_message({"ok": False, "error": "timeout waiting for Tern window"}))
            else:
                self.close_client(client)

    def close_client(self, client: Client) -> None:
        self.clear_request(client)
        with suppress(KeyError):
            self.selector.unregister(client.conn)
        self.clients.pop(client.conn, None)
        client.conn.close()


def ignore_signal(_signum, _frame) -> None:
    pass


HOST_TAG_RE = re.compile(r"[A-Za-z0-9._-]{1,64}\Z")


def validate_endpoint(path: Path) -> None:
    if path.parent != runtime_dir() or not path.name.endswith(".sock") or len(os.fsencode(path)) >= 100:
        raise ValueError("Invalid socket path for this host")


def parse_endpoints(argv: list[str]) -> list[tuple[str, Path]]:
    if not argv:
        raise ValueError("Usage: bridge.py SOCKET [--host-socket HOST=PATH ...]")
    endpoints: list[tuple[str, Path]] = [("local", Path(argv[0]))]
    index = 1
    while index < len(argv):
        if argv[index] != "--host-socket" or index + 1 >= len(argv):
            raise ValueError("Usage: bridge.py SOCKET [--host-socket HOST=PATH ...]")
        spec = argv[index + 1]
        host_tag, sep, path_str = spec.partition("=")
        if not sep or not HOST_TAG_RE.fullmatch(host_tag) or host_tag == "local" or not path_str:
            raise ValueError(f"Invalid --host-socket spec: {spec!r}")
        endpoints.append((host_tag, Path(path_str)))
        index += 2
    for _, path in endpoints:
        validate_endpoint(path)
    return endpoints


def live_call(window_key: str) -> bytes:
    frame = sys.stdin.buffer.readline(MAX_FRAME_BYTES)
    if len(frame) == MAX_FRAME_BYTES and not frame.endswith(b"\n"):
        raise ValueError(f"Tern delegate frame exceeds {MAX_FRAME_BYTES} bytes")
    request = decode_message(frame)
    if request.get("op") not in ("panel.action", "panel.bind"):
        raise ValueError("Tern live call only accepts panel.action and panel.bind")
    validate_request(request)
    wait = wait_seconds(request.setdefault("bridge_timeout_sec", FRAME_TIMEOUT_SECONDS))
    outgoing = encode_message(request)

    path = socket_path(window_key, private_runtime_dir())
    endpoint = path.lstat()
    if (
        not stat.S_ISSOCK(endpoint.st_mode)
        or endpoint.st_uid != os.geteuid()
        or stat.S_IMODE(endpoint.st_mode) != 0o600
    ):
        raise PermissionError(f"Tern live endpoint must be an owner-only socket: {path}")
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
        deadline = time.monotonic() + FRAME_TIMEOUT_SECONDS
        conn.settimeout(remaining(deadline))
        conn.connect(str(path))
        require_local_peer(conn)
        if not os.path.samestat(endpoint, path.lstat()):
            raise PermissionError("Tern live socket changed")
        conn.settimeout(remaining(deadline))
        conn.sendall(outgoing)
        response = read_frame(conn, time.monotonic() + wait + FRAME_TIMEOUT_SECONDS)
    decode_message(response)
    return response + b"\n"


def main() -> int:
    args = sys.argv[1:]
    os.umask(0o077)
    if args[:1] == ["--live-call"]:
        try:
            if len(args) != 2:
                raise ValueError("Usage: bridge.py --live-call WINDOW_KEY")
            response = live_call(args[1])
        except (OSError, EOFError, ValueError, RecursionError) as error:
            sys.stdout.buffer.write(encode_message({"ok": False, "error": str(error)}))
            return 1
        sys.stdout.buffer.write(response)
        return 0
    if args[:1] in (["--prepare-tunnel"], ["--publish-tunnel"]):
        try:
            if len(args) == 2 and args[0] == "--prepare-tunnel":
                if Path(args[1]) != runtime_dir():
                    raise ValueError("Unexpected runtime directory")
                private_runtime_dir(create=True)
            elif len(args) == 3 and args[0] == "--publish-tunnel":
                validate_endpoint(Path(args[1]))
                validate_endpoint(Path(args[2]))
                publish_tunnel(Path(args[1]), Path(args[2]))
            else:
                raise ValueError("Invalid SSH tunnel arguments")
        except (OSError, ValueError, RuntimeError) as error:
            print(f"tern-delegate: {error}", file=sys.stderr)
            return 1
        return 0
    try:
        endpoints = parse_endpoints(args)
    except ValueError as error:
        print(str(error), file=sys.stderr)
        return 2

    try:
        wake, notify = socket.socketpair()
        with wake, notify:
            notify.setblocking(False)
            signal.set_wakeup_fd(notify.fileno())
            signal.signal(signal.SIGTERM, ignore_signal)
            signal.signal(signal.SIGINT, ignore_signal)
            try:
                with ExitStack() as stack, selectors.PollSelector() as selector:
                    listeners = [(tag, stack.enter_context(listen(path))) for tag, path in endpoints]
                    Bridge(selector, listeners, wake).run()
            finally:
                signal.set_wakeup_fd(-1)
    except (OSError, RuntimeError) as error:
        print(f"tern-delegate: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
