import os
from unittest.mock import patch

from support import Account, ROOT
from config_loader import ConfigError, load_config


class ConfigTests(Account):
    def test_toml_priority_and_stable_digest(self):
        self.data["roles"] = {"coder": {"driver": "codex", "label": "Codex"}}
        cfg = self.write_config()
        self.config.write_text("invalid")
        toml = ROOT / "examples/config.minimal.toml"
        self.config.with_suffix(".toml").write_text(toml.read_text())
        self.assertEqual(load_config()["config_digest"], cfg["config_digest"])
        os.environ["TERN_DELEGATE_CONFIG"] = str(ROOT / "examples/config.full.toml")
        self.assertEqual(load_config()["remote_hosts"]["builder"]["python"], "python3")

    def test_no_downgrade(self):
        self.tool("pi")
        self.write_config()
        path = self.config.with_suffix(".toml")
        for value in ("", str(path), "relative.json"):
            os.environ["TERN_DELEGATE_CONFIG"] = value
            with self.assertRaises(ConfigError):
                load_config()
        del os.environ["TERN_DELEGATE_CONFIG"]
        path.write_text("invalid")
        with self.assertRaises(ConfigError):
            load_config()
        path.unlink()
        self.config.write_text('{"schema_version":1, "schema_version":1}')
        with self.assertRaises(ConfigError):
            load_config()

    def test_file_and_parent_modes(self):
        self.write_config()
        for mode in (0o620, 0o602):
            self.config.chmod(mode)
            with self.assertRaises(ConfigError):
                load_config()
        self.config.chmod(0o600)
        self.config.parent.chmod(0o707)
        with self.assertRaises(ConfigError):
            load_config()

    def test_foreign_owner(self):
        self.write_config()
        uid = os.geteuid()
        for values in ([uid + 1], [uid, uid + 1]):
            with patch("os.geteuid", side_effect=values), self.assertRaises(ConfigError):
                load_config()

    def test_no_symlink_fifo_or_directory(self):
        self.write_config()
        toml = self.config.with_suffix(".toml")
        for dest in (self.config, self.home / "missing"):
            toml.symlink_to(dest)
            with self.assertRaises(ConfigError):
                load_config()
            toml.unlink()
        self.config.unlink()
        os.mkfifo(self.config)
        with self.assertRaises(ConfigError):
            load_config()
        self.config.unlink()
        self.config.mkdir()
        with self.assertRaises(ConfigError):
            load_config()

    def test_zero_config(self):
        for program in ("codex", "pi", "omp", "unknown-acp", "tern"):
            self.tool(program)
        self.assertEqual(set(load_config()["roles"]), {"codex", "pi", "omp"})
        (self.bin / "omp").chmod(0o777)
        self.assertNotIn("omp", load_config()["roles"])
        self.assertFalse(self.config.exists())

    def test_invalid_role_settings(self):
        for fields in [
            {"command": "tern acp editor"}, {"command": ["tern", "acp", 1]},
            {"command": ["echo", "acp", "a"]}, {"command": ["tern", "acp", "a;rm"]},
            {"backend_mode": "stdio", "backend": ["relative"]},
            {"backend_mode": "stdio", "backend": ["/bin/tern", "acp", "other"]},
            {"backend_mode": "stdio", "backend": ["/usr/bin/env", "tern", "acp", "other"]},
            {"backend_mode": "stdio", "backend": ["/bin/sh", "-c", "tern acp editor"]},
            {"backend_mode": "stdio", "backend": "/bin/echo"},
            {"driver": "pi", "command": ["pi"]},
        ]:
            with self.subTest(fields=fields), self.assertRaises(ConfigError):
                self.data["roles"]["editor"] = {"driver": "acp", **fields}
                self.write_config()

    def test_reserved_environment_and_bad_regex(self):
        for key in ("DYLD_INSERT_LIBRARIES", "LD_PRELOAD", "TERN_CONFIG_DIR", "CODEX_HOME",
                    "PYTHONPATH", "PATH", "PI_CODING_AGENT_DIR", "NODE_OPTIONS", "bad=name"):
            self.data["roles"]["editor"]["env"] = {key: "value"}
            with self.subTest(key=key), self.assertRaises(ConfigError):
                self.write_config()
        self.data["roles"]["editor"].pop("env")
        self.data["guards"] = {"personal_route_patterns": ["("]}
        with self.assertRaises(ConfigError):
            self.write_config()
