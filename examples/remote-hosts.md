# Configure a remote host

1. Set up the SSH alias `builder` in your SSH configuration. Check that batch login works.
2. Install the plugin and the required drivers on the target host.
3. Add this entry to the local delegation configuration.

   ```toml
   [remote_hosts.builder]
   python = "python3"
   plugin_dir = ""
   ```

4. Leave `plugin_dir` empty for discovery. To select a specific installation, use an absolute path on the target host.
5. Configure roles and guards in the target account's `~/.config/tern-delegate/config.toml` or `config.json`. Keep the file private with mode `0600`.
6. Run `tern-delegate roles --json` on the target host to check the roles without a running Tern window.

Each host resolves its own runtime directory and interprets work roots against its own filesystem. Use the same SSH alias in Tern and the local configuration. Keep credentials out of role settings and command arguments.
