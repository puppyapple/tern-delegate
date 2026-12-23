import asyncio
import importlib.util
import json
import os
from pathlib import Path
import runpy
import shlex
import sys
from unittest import skipUnless
from unittest.mock import AsyncMock, Mock, patch

from support import Account, PY
from config_loader import ConfigError, PolicyError, parse_toml


def environment(command):
    args = shlex.split(command)
    return dict(arg.split("=", 1) for arg in args[1:] if "=" in arg)


class CodexTests(Account):
    def setUp(self):
        super().setUp()
        self.dir = self.home / ".codex"
        self.dir.mkdir()
        self.data["roles"]["coder"] = {"driver": "codex", "pinned_models": ["next-9", "missing"]}
        self.settings = self.dir / "config.toml"
        self.settings.write_text('model="native-new"\nmodel_reasoning_effort="high"\n[ui]\nmodel="keep"\n')
        self.cache = self.dir / "models_cache.json"
        self.cache.write_text(json.dumps({"models": [
            {"slug": f"next-{i}", "visibility": "list", "default_reasoning_level": "medium",
             "supported_reasoning_levels": [{"effort": "low"}, {"effort": "medium"}]} for i in range(12)
        ] + [{"slug": "invisible", "visibility": "hide"}, {"slug": "bad;name", "visibility": "list"}]}))

    def test_first_run_uses_native_defaults(self):
        self.settings.unlink()
        self.cache.unlink()
        self.dir.rmdir()
        launch = self.request(role="coder")
        self.assertIsNone(launch["model"])
        self.assertEqual(environment(launch["command"])["CODEX_HOME"], str(self.dir))
        self.assertFalse(self.dir.exists())

    def test_visible_models_order_and_effort(self):
        info = self.request("catalog", include_files=False)["codex_models"]
        self.assertEqual(info["models"][:3], ["native-new", "next-9", "next-0"])
        self.assertEqual(len(info["models"]), 13)
        self.assertEqual(info["pinned"], ["next-9"])
        self.assertEqual(info["supported_efforts"]["next-1"], ["low", "medium"])
        with self.assertRaises(PolicyError):
            self.request(role="coder", model="next-2", effort="ultra")

    def test_shared_catalog_uses_native_codex_default(self):
        self.data["roles"]["coder"]["default_model"] = "custom"
        self.data["roles"]["other"] = {"driver": "codex"}
        catalog = self.request("catalog", include_files=False)
        self.assertEqual(catalog["codex_models"]["default"], self.request(role="other")["model"])
        self.assertNotIn("custom", catalog["codex_models"]["models"])
        self.assertEqual(next(r["default_model"] for r in catalog["roles"] if r["id"] == "coder"),
                         self.request(role="coder")["model"])

    def test_expired_and_missing_cache(self):
        os.utime(self.cache, (1, 1))
        for stale in ("mtime", "fetched_at", "missing"):
            if stale == "fetched_at":
                data = json.loads(self.cache.read_text())
                self.cache.write_text(json.dumps(dict(data, fetched_at="2001-01-01T00:00:00Z")))
            if stale == "missing":
                self.cache.unlink()
            with self.subTest(stale=stale):
                info = self.request("catalog", include_files=False)["codex_models"]
                self.assertEqual(info["models"], ["native-new"])
                with self.assertRaises(PolicyError):
                    self.request(role="coder", model="next-9")
        self.settings.unlink()
        self.assertIsNone(self.request(role="coder")["model"])
        self.data["roles"]["coder"]["default_model"] = "configured"
        self.assertEqual(self.request(role="coder")["model"], "configured")

    def test_overlay_preserves_settings_and_checks_contents(self):
        (self.dir / "auth.json").write_text("{}")
        (self.dir / "private").touch()
        decision = self.request(role="coder", model="next-2")
        root = Path(environment(decision["command"])["CODEX_HOME"])
        self.assertEqual(root.parent, self.runtime / "codex-homes")
        self.assertTrue((root / "auth.json").samefile(self.dir / "auth.json"))
        self.assertFalse((root / "private").exists())
        overlay = root / "config.toml"
        self.assertEqual(overlay.stat().st_mode & 0o777, 0o400)
        self.assertEqual(parse_toml(overlay.read_text()), {
            "model": "next-2", "model_reasoning_effort": "medium", "ui": {"model": "keep"}})
        self.assertEqual(parse_toml(self.settings.read_text())["model"], "native-new")
        overlay.chmod(0o600)
        overlay.write_text("changed")
        overlay.chmod(0o400)
        with self.assertRaises(PolicyError):
            self.request(role="coder", model="next-2")
        overlay.unlink()
        overlay.symlink_to(self.settings)
        with self.assertRaises(OSError):
            self.request(role="coder", model="next-2")

    def test_project_command_rejected_without_guards(self):
        (self.cwd / ".codex").mkdir()
        (self.cwd / ".codex/config.toml").write_text('[mcp_servers.tool]\ncommand="untrusted"')
        with self.assertRaises(PolicyError):
            self.request(role="coder")

    def test_compat_provider_scope_for_send_and_catalog(self):
        self.data["guards"] = {"enabled": True, "mode": "compat"}
        original = self.settings.read_text()
        for override in ('model_provider="other"', 'openai_base_url="https://example.invalid"',
                         'chatgpt_base_url="https://example.invalid"', 'profile="custom"',
                         'model_providers.openai.name="custom"'):
            with self.subTest(override=override):
                self.settings.write_text(override + "\n" + original)
                with self.assertRaisesRegex(PolicyError, "SCOPE BLOCKED"):
                    self.request(role="coder", personal_only=True)
                self.assertEqual(self.request(role="coder")["scope"], "work")
                roles = self.request("catalog", include_files=False)["roles"]
                self.assertEqual(next(r["scope"] for r in roles if r["id"] == "coder"), "work")
        self.settings.write_text(original)
        with patch.dict(os.environ, {"OPENAI_BASE_URL": "https://example.invalid"}):
            with self.assertRaisesRegex(PolicyError, "SCOPE BLOCKED"):
                self.request(role="coder", personal_only=True)
            self.data["guards"]["enabled"] = False
            self.assertEqual(self.request(role="coder", personal_only=True)["scope"], "personal")

    def test_compat_project_provider_in_ancestor(self):
        self.data["guards"] = {"enabled": True}
        nested = self.cwd / "sub"
        nested.mkdir()
        (self.cwd / ".codex").mkdir()
        (self.cwd / ".codex/config.toml").write_text('model_provider="custom"')
        with self.assertRaisesRegex(PolicyError, "SCOPE BLOCKED"):
            self.request(role="coder", personal_only=True, cwd=str(nested))
        decision = self.request("catalog", cwd=str(nested), include_files=False)
        self.assertEqual(next(r["scope"] for r in decision["roles"] if r["id"] == "coder"), "work")
        self.assertEqual(decision["files"], [])

    def test_symlink_and_project_redirect(self):
        self.data["guards"] = {"enabled": True, "mode": "strict", "personal_route_patterns": ["^native-"]}
        (self.cwd / ".codex").mkdir()
        (self.cwd / ".codex/config.toml").write_text('model_provider = "other"')
        with self.assertRaises(PolicyError):
            self.request(role="coder")
        self.settings.unlink()
        self.settings.symlink_to(self.cache)
        with self.assertRaises(OSError):
            self.request(role="coder")

    def test_tap_uses_resolved_adapter(self):
        self.tool("codex-acp")
        first = self.request(role="coder", tap_launch=True)
        self.assertEqual(first["fingerprint"], self.request(role="coder")["fingerprint"])
        self.assertIn("tern-delegate-coder", first["launch_command"])
        self.assertFalse(self.request(role="coder", readonly=True)["readonly_enforced"])
        with self.assertRaises(PolicyError):
            self.request(role="coder", no_subagents=True)


class OmpTests(Account):
    def setUp(self):
        super().setUp()
        self.profile = self.home / "isolated"
        self.profile.mkdir()
        self.source = self.profile / "config.yml"
        self.source.write_text(json.dumps({"modelRoles": {"default": "local/a"},
            "modelPresets": {"review": {"modelRoles": {"default": "local/b:high"}},
                             "team-review": {"modelRoles": {"default": "team/a"}}}}))
        self.models = self.profile / "models.yml"
        self.models.write_text(json.dumps({"providers": {"local": {"models": ["a", "b"]}}}))
        self.data["adapters"] = {"omp": {"config_path": str(self.source)}}
        self.data["roles"]["review"] = {"driver": "omp", "omp_preset": "review"}

    def test_missing_yaml_only_blocks_omp(self):
        with patch.dict(sys.modules, {"yaml": None}):
            self.assertTrue(self.request()["ok"])
            self.assertTrue(self.request("bootstrap")["ok"])
            self.assertIn("PyYAML", self.request("catalog", include_files=False)["adapter_errors"]["omp"])
            with self.assertRaisesRegex(PolicyError, "PyYAML"):
                self.request(role="review")

    @skipUnless(importlib.util.find_spec("yaml"), "OMP requires PyYAML")
    def test_overlay_restrictions(self):
        cmd = self.request(role="review", readonly=True, goal=True, effort="low")["command"]
        self.assertEqual(environment(cmd)["PI_CODING_AGENT_DIR"], str(self.profile))
        args = shlex.split(cmd)
        self.assertIn("--no-lsp", args)
        self.assertIn("read,grep,glob,goal", args)
        path = Path(args[-1])
        self.assertEqual(path.stat().st_mode & 0o777, 0o400)
        content = json.loads(path.read_text())
        self.assertEqual(content["modelRoles"]["default"], "local/b:low")
        self.assertFalse(content["mcp"]["enableProjectConfig"])
        self.assertIn("native", content["disabledProviders"])
        other = self.request(role="review", no_subagents=True)["command"]
        self.assertIn("--no-extensions", other)
        self.assertIn("--no-skills", other)
        self.assertNotIn("--no-lsp", other)
        path.chmod(0o600)
        with self.assertRaises(PolicyError):
            self.request(role="review", readonly=True, goal=True, effort="low")

    @skipUnless(importlib.util.find_spec("yaml"), "OMP requires PyYAML")
    def test_preset_and_ancestor_fallback_checks(self):
        buckets = self.request("catalog", include_files=False)["omp_presets"]
        self.assertEqual(len(buckets["all"]), 2)
        self.assertEqual(buckets["work"], [])
        self.data["guards"] = {"enabled": True, "mode": "strict", "personal_route_patterns": ["^local/"],
                               "work_route_patterns": ["^team/"], "personal_preset_patterns": ["^review$"],
                               "work_preset_patterns": ["^team-"]}
        buckets = self.request("catalog", include_files=False)["omp_presets"]
        self.assertEqual([x["id"] for x in buckets["work"]], ["team-review"])
        self.assertEqual(self.request(role="review")["model"], "local/b")
        with self.assertRaises(PolicyError):
            self.request(role="review", preset="team-review", work_confirmed=True)
        (self.home / ".omp").mkdir()
        project = self.home / ".omp/config.yml"
        for route in ("team/x", "unknown/y"):
            project.write_text(json.dumps({"retry": {"fallbackChains": {"plan": ["local/a", route]}}}))
            with self.assertRaises(PolicyError):
                self.request(role="review", work_confirmed=True)

    @skipUnless(importlib.util.find_spec("yaml"), "OMP requires PyYAML")
    def test_preset_selects_authorized_profile_and_catalog(self):
        self.data["guards"] = {"enabled": True, "mode": "compat",
                               "personal_route_patterns": ["^local/"], "work_route_patterns": ["^team/"],
                               "personal_preset_patterns": ["^review"], "work_preset_patterns": ["^team-"]}
        root = self.home / ".omp/profiles/blue/agent"
        root.mkdir(parents=True)
        (root / "config.yml").write_text(self.source.read_text())
        (root / "models.yml").write_text(self.models.read_text())
        self.models.write_text(json.dumps({"providers": {"team": {"models": ["a"]}}}))
        self.data["roles"]["review"]["omp_profile"] = "blue"
        self.data["roles"]["team"] = {"driver": "omp", "scope": "work", "omp_preset": "team-review"}
        for role, preset, profile, expected, allowed, denied in (
            ("review", "team-review", "default", self.profile, "team/a", "local/b"),
            ("team", "review", "blue", root, "local/b", "team/a"),
        ):
            with self.subTest(role=role):
                result = self.request(role=role, preset=preset)
                args = shlex.split(result["command"])
                self.assertEqual(args[args.index("--profile") + 1], profile)
                self.assertEqual(environment(result["command"])["PI_CODING_AGENT_DIR"], str(expected))
                self.assertEqual(self.request(role=role, preset=preset, model=allowed)["model"], allowed)
                with self.assertRaises(PolicyError):
                    self.request(role=role, preset=preset, model=denied)
                with self.assertRaises(PolicyError):
                    self.request(role=role, preset=preset, personal_only=True)

    @skipUnless(importlib.util.find_spec("yaml"), "OMP requires PyYAML")
    def test_missing_or_ambiguous_profile_cannot_cross_scopes(self):
        self.data["guards"] = {"enabled": True, "work_preset_patterns": ["^team-"]}
        with self.assertRaisesRegex(PolicyError, "No unique OMP profile"):
            self.request(role="review", preset="team-review")
        self.data["roles"]["one"] = {"driver": "omp", "scope": "work", "omp_profile": "one"}
        self.data["roles"]["two"] = {"driver": "omp", "scope": "work", "omp_profile": "two"}
        with self.assertRaisesRegex(PolicyError, "No unique OMP profile"):
            self.request(role="review", preset="team-review")

    @skipUnless(importlib.util.find_spec("yaml"), "OMP requires PyYAML")
    def test_binding_preserves_work_scope_without_patterns(self):
        self.data["guards"] = {"enabled": True}
        self.data["roles"]["team"] = {"driver": "omp", "scope": "work", "omp_preset": "team-review"}
        with self.assertRaisesRegex(PolicyError, "SCOPE BLOCKED"):
            self.request(role="review", preset="team-review", personal_only=True)

    @skipUnless(importlib.util.find_spec("yaml"), "OMP requires PyYAML")
    def test_full_profile_catalog_requires_authorization(self):
        self.data["guards"] = {"enabled": True, "personal_route_patterns": ["^local/"],
                               "work_route_patterns": ["^team/"], "personal_preset_patterns": ["^review$"]}
        self.assertEqual(self.request(role="review", personal_only=True)["scope"], "personal")
        self.models.write_text(json.dumps({"providers": {"local": {"models": ["a", "b"]},
                                                         "team": {"models": ["unused"]}}}))
        with self.assertRaisesRegex(PolicyError, "SCOPE BLOCKED"):
            self.request(role="review", personal_only=True)
        self.assertEqual(self.request(role="review")["scope"], "work")
        self.data["guards"]["mode"] = "strict"
        with self.assertRaisesRegex(PolicyError, "SCOPE BLOCKED"):
            self.request(role="review", work_confirmed=True)
        self.models.write_text(json.dumps({"providers": {"local": {"models": ["a", "b"]},
                                                         "other": {"models": ["unused"]}}}))
        with self.assertRaisesRegex(PolicyError, "Unknown route"):
            self.request(role="review")

    @skipUnless(importlib.util.find_spec("yaml"), "OMP requires PyYAML")
    def test_profile_directory_binding(self):
        self.data["roles"]["review"]["omp_profile"] = "blue"
        for profiles, active in ((self.home / ".omp/profiles", "blue"), (self.home / "custom", "default")):
            directory = profiles / "blue/agent"
            directory.mkdir(parents=True)
            (directory / "config.yml").write_text(self.source.read_text())
            (directory / "models.yml").write_text(self.models.read_text())
            self.data["adapters"]["omp"]["profiles_dir"] = str(profiles)
            decision = self.request(role="review")
            self.assertEqual(environment(decision["command"])["PI_CODING_AGENT_DIR"], str(directory))
            args = shlex.split(decision["command"])
            self.assertEqual(args[args.index("--profile") + 1], active)

    @skipUnless(importlib.util.find_spec("yaml"), "OMP requires PyYAML")
    def test_omp_live_effort_suffix(self):
        self.data["guards"] = {"enabled": True, "mode": "strict", "personal_route_patterns": ["^local/[ab]$"],
                               "personal_preset_patterns": ["^review$"]}
        self.assertTrue(self.request(role="review", live_model="local/b:low")["ok"])
        with self.assertRaises(PolicyError):
            self.request(role="review", live_model="local/b:unknown")

    @skipUnless(importlib.util.find_spec("yaml"), "OMP requires PyYAML")
    def test_unknown_override_and_project_commands(self):
        with self.assertRaises(PolicyError):
            self.request(role="review", model="local/new")
        (self.cwd / ".omp").mkdir()
        path = self.cwd / ".omp/config.yml"
        path.write_text("tools:\n  command: untrusted\n")
        with self.assertRaises(PolicyError):
            self.request(role="review")
        path.unlink()
        self.models.write_text("providers: {}\nproviders: {}")
        with self.assertRaises(PolicyError):
            self.request(role="review")


class PiTests(Account):
    def setUp(self):
        super().setUp()
        self.profiles = {}
        for index, name in enumerate(("blue", "green")):
            root = self.home / name
            root.mkdir()
            self.profiles[name] = {"dir": str(root), "scope": ("personal", "work")[index]}
            (root / "settings.json").write_text('{"defaultProvider":"local","defaultModel":"m0"}')
            (root / "models.json").write_text(json.dumps({"providers": {"local": {
                "models": [{"id": f"m{i}"} for i in range(12)]}}}))
            self.data["roles"][name] = {"driver": "pi", "pi_profile": name, "pinned_models": ["local/m9"]}
        self.data["adapters"] = {"pi": {"profiles": self.profiles}}

    def test_profiles_and_aliases(self):
        models = self.request("catalog", include_files=False)["pi_models"]
        self.assertEqual(models["personal"], models["blue"])
        self.assertEqual(models["work"], models["green"])
        self.assertEqual(models["blue"]["models"][:2], ["local/m0", "local/m9"])
        self.assertEqual(len(models["blue"]["models"]), 12)
        self.assertNotEqual(self.request(role="blue")["fingerprint"], self.request(role="green")["fingerprint"])
        with self.assertRaises(PolicyError):
            self.request(role="blue", model="unlisted/model")

    def test_shared_pi_profile_uses_native_default(self):
        self.data["roles"]["blue"]["default_model"] = "local/m2"
        self.data["roles"]["other"] = {"driver": "pi", "pi_profile": "blue"}
        models = self.request("catalog", include_files=False)["pi_models"]["blue"]
        self.assertEqual(models["default"], self.request(role="other")["model"])
        self.assertIn("local/m2", models["models"])

    def test_nested_profiles_and_symlinks(self):
        link = self.home / "link"
        link.symlink_to(self.home / "blue")
        for path in (link, link / "sub", self.home / "blue/sub"):
            self.profiles["green"]["dir"] = str(path)
            with self.assertRaises(ConfigError):
                self.write_config()

    def test_trusted_goal_and_restrictions(self):
        self.profiles["blue"]["goal_extension"] = "extensions/goal.ts"
        path = self.home / "blue/extensions/goal.ts"
        path.parent.mkdir()
        path.symlink_to(self.home / "blue/settings.json")
        with self.assertRaises(PolicyError):
            self.request(role="blue", goal=True)
        path.unlink()
        path.touch()
        result = self.request(role="blue", goal=True, readonly=True, no_subagents=True, effort="max", tap_launch=True)
        env = environment(result["launch_command"])
        self.assertEqual(env["TERN_DELEGATE_GOAL"], "1")
        self.assertEqual(env["TERN_DELEGATE_NO_SUBAGENTS"], "1")
        self.assertEqual(env["TERN_DELEGATE_READONLY"], "1")
        settings = json.loads((Path(env["TERN_CONFIG_DIR"]) / "settings.json").read_text())
        args = settings["agents"]["custom"][0]["args"]
        self.assertEqual(args[-4:], ["--profile", "blue", "--model", "local/m0"])
        self.assertEqual(args.count("-B"), 2)

    def test_bridge_rejects_client_commands_and_verifies_switch(self):
        self.write_config()
        module = runpy.run_path(str(PY / "pi-acp-bridge.py"))
        bridge = module["PiAcpBridge"]("blue", pi_bin="pi")
        error = module["AcpError"]
        with self.assertRaises(error):
            asyncio.run(bridge.new_session({"cwd": str(self.cwd), "mcpServers": [{"command": "/bin/echo"}]}))
        session = Mock(model_catalog={"local/m1"}, current_model={"provider": "local", "id": "m0"})
        session.rpc = AsyncMock(side_effect=[{"provider": "local", "id": "m1"},
                                             {"model": {"provider": "local", "id": "m0"}}])
        with self.assertRaises(error):
            asyncio.run(bridge.set_model(session, "local/m1", "session/set_model"))
        self.assertTrue(session.close.called)
        self.assertFalse(session.model_changing)

    def test_pi_process_versions_and_model_readback(self):
        self.write_config()
        path = self.tool("pi")
        path.write_text(f"#!{sys.executable}\n" + """
import json, os, sys
if "--version" in sys.argv:
    print(os.environ["VERSION"])
    sys.exit()
assert os.environ["PI_CODING_AGENT_DIR"] == os.path.join(os.environ["HOME"], "blue")
assert "--no-mcp" in sys.argv and "--no-extensions" in sys.argv
models = [{"provider": "local", "id": name} for name in ("m0", "m1", "untrusted")]
current = models[0]
for line in sys.stdin:
    request = json.loads(line)
    op = request["type"]
    if op == "set_model":
        current = next(m for m in models if m["id"] == request["modelId"])
    data = {"get_state": {"model": current}, "get_available_models": {"models": models},
            "set_model": current}[op]
    print(json.dumps({"type": "response", "command": op, "success": True,
                      "id": request["id"], "data": data}), flush=True)
""")
        module = runpy.run_path(str(PY / "pi-acp-bridge.py"))

        async def check(legacy):
            bridge = module["PiAcpBridge"]("blue", readonly=True)
            info = await bridge.new_session({"cwd": str(self.cwd), "mcpServers": []})
            session = bridge.sessions[info["sessionId"]]
            try:
                self.assertEqual(session.legacy_end, legacy)
                self.assertEqual(info["models"]["currentModelId"], "local/m0")
                self.assertEqual([m["modelId"] for m in info["models"]["availableModels"]],
                                 ["local/m0", "local/m1"])
                result = await bridge.set_model(session, "local/m1", "session/set_config_option")
                self.assertEqual(result["configOptions"][0]["currentValue"], "local/m1")
            finally:
                await session.close("test complete")

        for version, legacy in (("0.80.3", True), ("0.80.4", False)):
            with self.subTest(version=version):
                os.environ["VERSION"] = version
                asyncio.run(check(legacy))
