from contextlib import redirect_stdout
import io
import json
import os
from pathlib import Path
import socket
import stat
import sys
import time
from unittest.mock import patch

from support import Account, transport
import acp_tap
import bridge


class TransportTests(Account):
    def test_fallback_and_private_directory(self):
        os.environ["XDG_RUNTIME_DIR"] = str(self.home / ("a" * 90))
        expected = self.home / f"tern-delegate-{os.geteuid()}"
        self.assertEqual(transport.private_runtime_dir(create=True), expected)
        self.assertEqual(expected.stat().st_mode & 0o777, 0o700)
        expected.chmod(0o755)
        with self.assertRaises(PermissionError):
            transport.private_runtime_dir(create=True)
        expected.rmdir()
        expected.symlink_to(self.home)
        with self.assertRaises(PermissionError):
            transport.private_runtime_dir(create=True)

    def test_xdg_validation_and_length(self):
        base = self.home / "xdg"
        base.mkdir(mode=0o700)
        os.environ["XDG_RUNTIME_DIR"] = str(base)
        fallback = self.home / f"tern-delegate-{os.geteuid()}"
        # Simulate a short mount while keeping the fixture inside this checkout.
        with patch("os.fsencode", return_value=b"/run/user/123/tern-delegate/ssh-" + b"a" * 40):
            self.assertEqual(transport.private_runtime_dir(create=True), base / "tern-delegate")
            base.chmod(0o750)
            self.assertEqual(transport.runtime_dir(), fallback)
            base.chmod(0o700)
            with patch("os.geteuid", return_value=os.geteuid() + 1):
                self.assertNotEqual(transport.runtime_dir(), base / "tern-delegate")
            (base / "tern-delegate").rmdir()
            (base / "tern-delegate").symlink_to(self.home)
            self.assertEqual(transport.runtime_dir(), fallback)
            alias = self.home / "alias"
            alias.symlink_to(base)
            os.environ["XDG_RUNTIME_DIR"] = str(alias)
            self.assertEqual(transport.runtime_dir(), fallback)
        with self.assertRaises(ValueError):
            transport.socket_path("x" * 100, self.home)

    def test_socket_permissions_and_inode(self):
        self.runtime.mkdir(mode=0o700)
        path = transport.socket_path("", self.runtime)
        with bridge.listen(path) as listener, socket.socket(socket.AF_UNIX) as client:
            self.assertEqual(stat.S_IMODE(path.lstat().st_mode), 0o600)
            client.connect(str(path))
            conn, _ = listener.accept()
            with conn:
                transport.require_local_peer(conn)
                transport.require_local_peer(client)
                with patch("os.geteuid", return_value=os.geteuid() + 1), self.assertRaises(PermissionError):
                    transport.require_local_peer(conn)
                payload = {"op": "ping"}
                conn.sendall(transport.encode_message(payload))
                frame = transport.read_frame(client, time.monotonic() + 2)
                self.assertEqual(transport.decode_message(frame), payload)
            path.unlink()
            path.write_text("replacement")
        self.assertEqual(path.read_text(), "replacement")

    def test_frames_and_nonce(self):
        with self.assertRaises(ValueError):
            transport.encode_message({"data": "x" * transport.MAX_FRAME_BYTES})
        with self.assertRaises(ValueError):
            transport.append_frame(bytearray(), b"x" * transport.MAX_FRAME_BYTES)
        with self.assertRaises(ValueError):
            transport.decode_message(b'{"value":NaN}')
        for bad in ("a" * 31, "b" * 33, "A" * 32, "a" * 32 + "\n", "../x", "z" * 32):
            with self.assertRaises(ValueError):
                acp_tap.modal_paths(bad, create=True)
            with self.assertRaises(ValueError):
                bridge.validate_request({"token": bad})
        ctx, _ = acp_tap.modal_paths("f" * 32, create=True)
        self.assertEqual(ctx.parent.stat().st_mode & 0o777, 0o700)
        for field, value in (("_host", "other"), ("via_main", True)):
            with self.assertRaises(ValueError):
                bridge.validate_request({"op": "send", field: value})


class TapTests(Account):
    def setUp(self):
        super().setUp()
        root = transport.private_runtime_dir(create=True)
        turns = transport.private_runtime_dir(root / "turns", create=True)
        self.path = turns / ("a" * 32 + ".json")
        self.recorder = acp_tap.Recorder(self.path)

    def settle(self, final, text="partial reply"):
        prompt = {"jsonrpc": "2.0", "method": "session/prompt", "id": 7, "params": {"sessionId": "s"}}
        update = {"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "s", "update": {
            "sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}}}}
        self.recorder.feed(True, transport.encode_message(prompt))
        replies = transport.encode_message(update) + transport.encode_message({"jsonrpc": "2.0", "id": 7, **final})
        self.recorder.feed(False, replies[:12])
        self.recorder.feed(False, replies[12:])
        result = io.StringIO()
        with redirect_stdout(result):
            status = acp_tap.read_snapshot([str(self.path), "0", "personal", "editor", "b" * 24])
        self.assertEqual(status, 0)
        return json.loads(result.getvalue())

    def test_error_and_abnormal_stop_are_not_success(self):
        error = {"code": -32603, "message": "failed"}
        record = self.settle({"error": error})
        self.assertFalse(record["ok"])
        self.assertEqual(record["error"], error)
        self.assertEqual(record["text"], "partial reply")
        self.assertIsNone(record["result_path"])
        for reason in ("cancelled", "max_tokens", "refusal", None):
            record = self.settle({"result": {"stopReason": reason}})
            self.assertFalse(record["ok"])
            self.assertEqual(record["stop_reason"], reason)
            self.assertIsNone(record["result_path"])
        self.assertFalse(self.settle({"error": error}, text="")["ok"])

    def test_snapshot_requires_explicit_success(self):
        self.settle({"result": {"stopReason": "end_turn"}})
        record = json.loads(self.path.read_text())
        del record["ok"]
        self.path.write_text(json.dumps(record))
        result = self.run_script("acp_tap.py", "--read", str(self.path), "0")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(json.loads(result.stdout)["ok"])

    def test_sequence_and_complete_result(self):
        record = self.settle({"result": {"stopReason": "end_turn"}}, "full text")
        self.assertTrue(record["ok"])
        self.assertEqual(Path(record["result_path"]).read_text(), "full text")
        self.assertEqual(self.path.stat().st_mode & 0o777, 0o600)
        self.assertEqual(acp_tap.read_snapshot([str(self.path), "1"]), 1)
        result = self.run_script("acp_tap.py", "--read", str(self.path), "0")
        self.assertEqual(json.loads(result.stdout)["stop_reason"], "end_turn")

    def test_tap_paths(self):
        self.assertIsNone(acp_tap.tap_path(str(self.home / self.path.name)))
        self.assertIsNone(acp_tap.tap_path(str(self.path.parent / ("z" * 32 + ".json"))))
        self.assertEqual(acp_tap.tap_path(str(self.path)), self.path)

    def test_capture_tail_utf8(self):
        self.tool("tern", 'printf "%s" "$LINES_TO_PRINT"\nprintf "%s" "$LINES_TO_PRINT"\nprintf "%s" "$LINES_TO_PRINT"')
        os.environ["LINES_TO_PRINT"] = "文" * 24000
        result = self.run_script("capture_tail.py", "1")
        self.assertEqual(result.returncode, 0)
        self.assertEqual(result.stdout.decode(), "文" * ((200 * 1024) // 3))

    def test_relay_restores_parent_and_preserves_rpc_error(self):
        os.environ.update(TERN_CONFIG_DIR="private", TERN_DELEGATE_TAP_FILE=str(self.path),
                          TERN_DELEGATE_TAP_PARENT_CONFIG="original")
        backend = """
import os, json, sys
assert os.environ["TERN_CONFIG_DIR"] == "original"
assert "TERN_DELEGATE_TAP_FILE" not in os.environ
prompt = json.loads(sys.stdin.readline())
print(json.dumps({"jsonrpc": "2.0", "method": "session/update",
    "params": {"sessionId": "s", "update": {"sessionUpdate": "agent_message_chunk",
    "content": {"type": "text", "text": "unfinished"}}}}))
print(json.dumps({"jsonrpc": "2.0", "id": prompt["id"], "error": {"code": 1, "message": "failed"}}))
"""
        request = {"jsonrpc": "2.0", "id": 4, "method": "session/prompt", "params": {"sessionId": "s"}}
        result = self.run_script("acp_tap.py", "--", sys.executable, "-B", "-c", backend,
                                 data=transport.encode_message(request))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(len(result.stdout.splitlines()), 2)
        record = json.loads(self.path.read_bytes())
        self.assertFalse(record["ok"])
        self.assertEqual(record["error"]["message"], "failed")
        self.assertEqual(record["text"], "unfinished")
