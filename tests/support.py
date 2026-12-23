"""Isolated target accounts for the Python and CLI tests."""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
PY = ROOT / "py"
CLI = ROOT / "bin/tern-delegate"
sys.path.insert(0, str(PY))

import delegate_transport as transport  # noqa: E402
from config_loader import load_config  # noqa: E402
from policy import resolve  # noqa: E402


class Account(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(dir=ROOT / "tests")
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name)
        self.bin = self.home / "bin"
        self.bin.mkdir()
        self.cwd = self.home / "project"
        self.cwd.mkdir()
        self.config = self.home / ".config/tern-delegate/config.json"
        self.config.parent.mkdir(parents=True)
        self.runtime = self.home / "runtime"
        env = patch.dict(os.environ, {"HOME": str(self.home), "PATH": str(self.bin),
                                      "TMPDIR": str(self.home)}, clear=True)
        env.start()
        self.addCleanup(env.stop)
        fallback = patch.object(transport, "TEMP_ROOT", self.home)
        fallback.start()
        self.addCleanup(fallback.stop)
        self.data = {"schema_version": 1, "roles": {"editor": {
            "driver": "acp", "command": ["tern", "acp", "editor"],
            "backend_mode": "registered", "default_model": "local/main",
        }}}

    def write_config(self):
        self.config.write_text(json.dumps(self.data))
        return load_config()

    def request(self, op="send", role="editor", **fields):
        req = {"op": op, "cwd": str(self.cwd), **fields}
        if op == "send":
            req["role"] = role
        return resolve(req, self.write_config(), self.runtime)

    def tool(self, name, body="exit 0"):
        path = self.bin / name
        path.write_text("#!/bin/sh\n" + body + "\n")
        path.chmod(0o700)
        return path

    def run_script(self, script, *args, data=b""):
        # Keep even the fallback directory inside the isolated account.
        runner = (
            "import runpy, sys; sys.path.insert(0,sys.argv.pop(1)); "
            "import delegate_transport; from pathlib import Path; "
            "delegate_transport.TEMP_ROOT=Path.home(); sys.argv.pop(0); "
            "runpy.run_path(sys.argv[0], run_name='__main__')"
        )
        return subprocess.run([sys.executable, "-B", "-c", runner, str(PY), str(PY / script), *args],
                              input=data, capture_output=True, timeout=8, cwd=self.cwd)

    def cli(self, *args):
        return subprocess.run([sys.executable, "-B", str(CLI), *args], capture_output=True,
                              cwd=self.cwd, timeout=8, text=True)
