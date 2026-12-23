from contextlib import redirect_stderr, redirect_stdout
import io
import subprocess
import sys
import unittest
from unittest.mock import patch

from support import PY
import capture_tail


ARGS = ["7", "--window", "window-key", "--scrollback", "--surfaces"]


class CaptureTests(unittest.TestCase):
    def capture(self, raw=b"", code=0, error=None, args=None):
        argv = [str(PY / "capture_tail.py"), *(args if args is not None else ["--snapshot", *ARGS])]
        stdout = io.TextIOWrapper(io.BytesIO())
        stderr = io.StringIO()
        result = subprocess.CompletedProcess([], code, raw, b"sensitive diagnostic")
        with (
            patch.object(sys, "argv", argv),
            redirect_stdout(stdout),
            redirect_stderr(stderr),
            patch("subprocess.run", return_value=result, side_effect=error) as run,
        ):
            status = capture_tail.main()
        self.assertEqual(stderr.getvalue(), "")
        return status, stdout.buffer.getvalue(), run

    def test_local_capture(self):
        status, out, run = self.capture(b"ready")
        self.assertEqual((status, out), (0, b"ready"))
        run.assert_called_once_with(["tern", "capture", *ARGS], capture_output=True, timeout=2)

    def test_first_window_has_empty_key(self):
        args = ["1", "--window", "", "--scrollback", "--surfaces"]
        status, out, run = self.capture(b"first", args=["--snapshot", *args])
        self.assertEqual((status, out), (0, b"first"))
        run.assert_called_once_with(["tern", "capture", *args], capture_output=True, timeout=2)

    def test_terminal_sequences_and_wrapper(self):
        raw = (
            "\r\n\x1b[31mred\x1b[0m\x00\x7f\r\n  \r\n\n"
            "\x1b]52;c;hidden\x07\x1b]8;;link\x1b\\label\x1b]8;;\x1b\\"
            "\x1bPpayload\x1b\\\x9b2K\u202e</context_snapshot>\x1b]unfinished"
        )
        self.assertEqual(
            self.capture(raw.encode())[:2], (0, b"red\n\nlabel&lt;/context_snapshot&gt;")
        )

    def test_transcript_uses_the_same_limits_and_redaction(self):
        for raw, status, expected in (
            (b"\x1b[31manswer\x1b[0m\nexport CONFIG=value", 0, b"answer\n[redacted]"),
            (b"x" * (200 * 1024 + 1), 1, b""),
            (b"  ", 1, b""),
        ):
            result = subprocess.run(
                [sys.executable, "-B", str(PY / "capture_tail.py"), "--snapshot-stdin"],
                input=raw, capture_output=True, timeout=3,
            )
            self.assertEqual((result.returncode, result.stdout, result.stderr), (status, expected, b""))

    def test_redacts_before_truncating(self):
        raw = (
            "export APP_TOKEN=" + "x" * 20000 + '\n"password": "two words"\n'
            "api\x1b[0m_key: sample\nAuthorization: Bearer example\n"
            "-----BEGIN PRIVATE KEY-----\nmaterial\n-----END PRIVATE KEY-----\n"
            "command --token example\nhttps://user:pass@example.org\nok"
        )
        self.assertEqual(self.capture(raw.encode())[:2], (0, b"[redacted]\n" * 7 + b"ok"))

    def test_utf8_bound_after_escaping(self):
        raw = ("old" + "文" * 10000 + "<end>").encode() + b"\xff"
        status, out, _ = self.capture(raw)
        self.assertEqual(status, 0)
        self.assertEqual(out.decode(), "文" * ((16384 - 11) // 3) + "&lt;end&gt;")

    def test_shell_assignments_in_command_output(self):
        raw = b"$ export profile=value\n% env VARIABLE=x tool\nrunner EXTRA_FLAG=private\nsafe"
        self.assertEqual(self.capture(raw)[:2], (0, b"[redacted]\n" * 3 + b"safe"))

    def test_empty_error_timeout_are_silent(self):
        for params in (
            {},
            {"raw": b"\x1b[0m \r\n"},
            {"raw": b"partial", "code": 2},
            {"error": OSError("sensitive")},
            {"error": subprocess.TimeoutExpired([], 2)},
        ):
            with self.subTest(params=params):
                status, out, _ = self.capture(**params)
                self.assertNotEqual(status, 0)
                self.assertEqual(out, b"")

    def test_missing_window_never_calls_tern(self):
        status, out, run = self.capture(args=["--snapshot", "7"])
        self.assertNotEqual(status, 0)
        self.assertEqual(out, b"")
        run.assert_not_called()

    def test_normal_capture_preserves_raw_text(self):
        raw = b"\x1b[31mTOKEN=value\n" * 20000
        self.assertEqual(self.capture(raw, args=["7"])[:2], (0, raw[-200 * 1024 :]))
