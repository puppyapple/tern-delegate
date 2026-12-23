import json
import os
from pathlib import Path
import shlex

from support import Account, transport
from config_loader import PolicyError


class ProtocolTests(Account):
    def test_single_request_entrypoint(self):
        self.write_config()
        for op in ("bootstrap", "context", "catalog", "send"):
            request = {"op": op}
            if op != "bootstrap":
                request["cwd"] = str(self.cwd)
            if op == "send":
                request["role"] = "editor"
            if op == "catalog":
                request["include_files"] = False
            result = self.run_script("policy.py", data=json.dumps(request).encode())
            self.assertEqual(result.returncode, 0, result.stderr)
            parsed = json.loads(result.stdout)
            self.assertTrue(parsed["ok"], parsed)
            self.assertEqual(len(parsed["config_digest"]), 64)
            self.assertTrue(Path(parsed["runtime_dir"]).is_dir())
            self.assertFalse(parsed["guards_enabled"])
            self.assertEqual(parsed["guards_mode"], "compat")
            if op == "bootstrap":
                self.assertEqual(parsed["locale"], "en")
                self.assertEqual(parsed["default_placement"], "child_tab")
                self.assertEqual(parsed["remote_hosts"], {})
                self.assertNotIn("files", parsed)
            if op == "catalog":
                self.assertEqual(parsed["files"], [])
                self.assertEqual(parsed["roles"][0]["family"], "acp")
                self.assertEqual(parsed["acp_models"]["editor"]["default"], "local/main")
                self.assertEqual(parsed["efforts"], ["default", "low", "medium", "high", "xhigh", "max"])
                self.assertEqual(parsed["codex_efforts"], [*parsed["efforts"], "ultra"])
            if op == "send":
                self.assertEqual(parsed["family"], parsed["driver"])
                self.assertTrue(parsed["work_allowed"])
                self.assertIn("goal_max_chars", parsed)

    def test_invalid_frames_fail_closed(self):
        self.write_config()
        for raw in (b"[]", b"{", b'{"op":"bootstrap","op":"send"}', b'{"op":"other"}',
                    b'{"op":"bootstrap"}' + b" " * transport.MAX_FRAME_BYTES):
            result = self.run_script("policy.py", data=raw)
            self.assertFalse(json.loads(result.stdout)["ok"])

    def test_file_scan_is_optional(self):
        (self.cwd / "visible").touch()
        (self.cwd / ".hidden").touch()
        (self.cwd / "link").symlink_to(self.config)
        self.assertEqual(self.request("catalog", include_files=False)["files"], [])
        self.assertEqual(self.request("catalog", include_files=True)["files"], ["visible"])

    def test_untrusted_fields_and_flags(self):
        for name in ("command", "backend", "env", "guards", "host", "driver", "profile", "launch_command",
                     "readonly", "goal", "tap_launch", "no_subagents", "work_confirmed"):
            with self.subTest(name=name), self.assertRaises(PolicyError):
                self.request(**{name: "true"})

    def test_digest_changes_on_role_edit(self):
        first = self.request()
        self.data["roles"]["editor"]["notes"] = "changed"
        second = self.request()
        self.assertNotEqual(first["config_digest"], second["config_digest"])
        self.assertNotEqual(first["fingerprint"], second["fingerprint"])


class GuardTests(Account):
    def setUp(self):
        super().setUp()
        self.guards = self.data["guards"] = {
            "enabled": True, "mode": "strict", "work_route_patterns": ["^team/"],
            "personal_route_patterns": ["^local/"], "work_roots": [str(self.cwd)],
        }

    def test_canonical_root_and_confirmation(self):
        other = self.home / "other"
        other.mkdir()
        (self.cwd / "escape").symlink_to(other)
        (other / "inside").symlink_to(self.cwd)
        self.assertTrue(self.request("context", cwd=str(other / "inside"))["work_allowed"])
        self.assertFalse(self.request("context", cwd=str(self.cwd / "escape"))["work_allowed"])
        self.assertTrue(self.request("context", cwd=str(other), work_confirmed=True)["work_allowed"])
        self.assertFalse(self.request("context", personal_only=True)["work_allowed"])
        with self.assertRaises(PolicyError):
            self.request("context", personal_only=True, work_confirmed=True)

    def test_live_routes_and_conflicts(self):
        self.assertEqual(self.request(live_model="local/new")["observed_model"], "local/new")
        for model in ("team/other", "unknown", "", "x" * 257, "local/a\n", 3):
            with self.subTest(model=model), self.assertRaises(PolicyError):
                self.request(live_model=model)
        self.guards["work_route_patterns"].append("main$")
        with self.assertRaises(PolicyError):
            self.request()

    def test_no_generic_suffix_bypass(self):
        self.guards["personal_route_patterns"] = ["^local/main$"]
        self.data["roles"]["editor"]["default_model"] = "local/main:other"
        with self.assertRaises(PolicyError):
            self.request()

    def test_strict_work_role(self):
        self.data["roles"]["editor"].update(scope="work", default_model="team/main")
        self.assertEqual(self.request()["scope"], "work")
        with self.assertRaises(PolicyError):
            self.request(personal_only=True)
        self.guards["work_roots"] = []
        with self.assertRaises(PolicyError):
            self.request()
        self.assertTrue(self.request(work_confirmed=True)["work_allowed"])

    def test_compat_and_disabled(self):
        self.guards.update(mode="compat", work_roots=[])
        self.assertTrue(self.request()["work_allowed"])
        self.assertEqual(self.request(live_model="Public Model · Fast")["scope"], "personal")
        self.assertEqual(self.request(live_model="team/model")["scope"], "work")
        with self.assertRaises(PolicyError):
            self.request(live_model="team/model", personal_only=True)
        self.guards.update(enabled=False, mode="strict")
        self.assertEqual(self.request(live_model="team/model")["scope"], "personal")


class AcpTests(Account):
    def test_registered_without_tap(self):
        result = self.request(tap_launch=True)
        self.assertEqual(shlex.split(result["command"]), ["tern", "acp", "editor", "--model", "local/main"])
        self.assertNotIn("tap_file", result)
        self.assertNotIn("launch_command", result)
        self.assertFalse((self.runtime / "acp-clients").exists())

    def test_rejected_features(self):
        for fields in ({"no_subagents": True}, {"readonly": True}, {"effort": "low"}, {"goal": True},
                       {"goal_capable": True}, {"model": "unknown"}, {"preset": "unsafe"}):
            with self.subTest(fields=fields), self.assertRaises(PolicyError):
                self.request(**fields)

    def test_registered_feature_contract(self):
        self.data["roles"]["editor"].update(supports_readonly=True, supports_no_subagents=True,
                                            supports_effort=True, supports_goal=True)
        result = self.request(readonly=True, no_subagents=True, effort="max", goal=True)
        self.assertTrue(result["readonly_enforced"])
        self.assertIn("TERN_DELEGATE_READONLY=1", result["command"])
        self.assertIn("TERN_DELEGATE_THINKING=max", result["command"])
        self.assertNotEqual(result["fingerprint"], self.request()["fingerprint"])

    def test_stdio_registry_and_fingerprint(self):
        tool = self.tool("bridge")
        os.environ["TERN_CONFIG_DIR"] = str(self.home / "user settings")
        self.data["roles"]["editor"] = {"driver": "acp", "backend_mode": "stdio",
                                        "backend": [str(tool), "a b"], "env": {"COLOR": "light blue"}}
        first = self.request(tap_launch=True)
        second = self.request(tap_launch=True)
        self.assertNotEqual(first["tap_file"], second["tap_file"])
        self.assertEqual(first["fingerprint"], second["fingerprint"])
        self.assertEqual(first["fingerprint"], self.request()["fingerprint"])
        self.assertNotIn(first["tap_file"], first["command"])
        args = shlex.split(first["launch_command"])
        self.assertEqual(args[-3:], ["tern", "acp", "tern-delegate-editor"])
        env = dict(item.split("=", 1) for item in args[1:-3])
        self.assertEqual(env["TERN_DELEGATE_TAP_PARENT_CONFIG"], os.environ["TERN_CONFIG_DIR"])
        self.assertEqual(env["COLOR"], "light blue")
        registry = Path(env["TERN_CONFIG_DIR"]) / "settings.json"
        self.assertEqual(registry.stat().st_mode & 0o777, 0o400)
        agent = json.loads(registry.read_text())["agents"]["custom"][0]
        self.assertEqual(agent["args"][0], "-B")
        self.assertEqual(agent["args"][-3:], ["--", str(tool), "a b"])
        self.assertNotIn("tern", agent["args"])
        self.assertRegex(Path(first["tap_file"]).name, r"^[a-f0-9]{32}\.json$")
