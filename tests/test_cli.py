import json
import os
import runpy
import shutil
import subprocess
import sys
from unittest.mock import Mock

from support import Account, CLI, ROOT


class CliTests(Account):
    def setUp(self):
        super().setUp()
        self.write_config()

    def test_offline_roles_from_explicit_plugin(self):
        os.environ["TERN_DELEGATE_PLUGIN_DIR"] = str(ROOT)
        result = self.cli("roles", "--json")
        self.assertEqual(result.returncode, 0, result.stderr)
        payload = json.loads(result.stdout)
        self.assertEqual(payload["roles"][0]["driver"], "acp")
        self.assertEqual(payload["roles"][0]["id"], "editor")
        self.assertEqual(payload["omp_presets"], [])
        self.assertFalse((self.home / ".config/tern").exists())

    def test_pointer_discovery_from_detached_cli(self):
        detached = self.bin / "tern-delegate"
        shutil.copyfile(CLI, detached)
        plugins = self.home / "Tern Plugins"
        plugins.mkdir()
        self.tool("tern", 'test "$1 $2" = "plugin dir" || exit 12\nprintf "%s\\n" "$HOME/Tern Plugins"')
        pointer = plugins / "tern-delegate.path"
        pointer.write_text(str(ROOT) + "\n")
        def roles():
            return subprocess.run([sys.executable, "-B", str(detached), "roles", "--json"],
                                  capture_output=True, text=True, cwd=self.cwd, timeout=8)
        self.assertEqual(json.loads(roles().stdout)["roles"][0]["family"], "acp")
        pointer.write_text(str(self.home))
        self.assertNotEqual(roles().returncode, 0)
        (plugins / "tern-delegate").symlink_to(ROOT)
        self.assertEqual(roles().returncode, 0)
        self.assertFalse((ROOT / "py/__pycache__").exists())

    def test_default_plugin_path_and_no_tern(self):
        plugins = self.home / ".config/tern/plugins"
        plugins.mkdir(parents=True)
        (plugins / "tern-delegate.path").write_text(str(ROOT))
        self.assertEqual(self.cli("roles", "--scope", "work", "--json").returncode, 0)
        self.assertEqual(json.loads(self.cli("roles", "--scope", "work", "--json").stdout)["roles"], [])

    def test_via_main_passes_warm_identity_and_requested_restrictions(self):
        cli = runpy.run_path(str(CLI))
        endpoint = Mock()
        endpoint.call.return_value = {"ok": True, "workers": [
            {"name": "warm", "pane": 4, "role": "editor", "readonly": False, "no_subagents": False}
        ]}
        args = cli["parse_args"](["send", "warm", "review", "--via-main", "brief",
                                  "--on-busy", "reject", "--readonly", "--no-subagents"])
        request = cli["delegate_main_payload"](args, self.write_config(), endpoint)
        self.assertEqual(request["op"], "delegate_main")
        self.assertEqual(request["worker_pane"], 4)
        self.assertEqual(request["on_busy"], "reject")
        self.assertTrue(request["readonly"])
        self.assertTrue(request["no_subagents"])
        self.assertNotIn("via_main", request)

    def test_forwarded_send_pins_the_original_pane(self):
        cli = runpy.run_path(str(CLI))
        endpoint = Mock()
        endpoint.call.return_value = {"ok": True, "workers": [
            {"name": "warm", "pane": 10, "role": "editor"}
        ]}
        args = cli["parse_args"](["send", "editor", "review", "--name", "warm",
                                  "--worker-pane", "6", "--on-busy", "queue"])
        request = cli["send_payload"](args, self.write_config(), endpoint)
        self.assertEqual(request["worker_pane"], 6)
        self.assertEqual(request["op"], "send")
        self.assertEqual(request["on_busy"], "queue")

    def test_cli_command_grammar(self):
        result = self.cli("--help")
        self.assertEqual(result.returncode, 0, result.stderr)
        for op in ("roles", "ls", "send", "wait", "read", "answer", "retry", "show", "hide", "panel",
                   "popouts", "tree", "interrupt", "stop", "pick", "tray", "ping", "float", "park"):
            self.assertIn(op, result.stdout)
        for flags in (["--focus"], ["--fresh"], ["--name", "other"], ["--wait"]):
            invalid = self.cli("send", "editor", "hello", "--via-main", "brief", *flags)
            self.assertEqual(invalid.returncode, 2)
            self.assertIn("--via-main", invalid.stderr)
