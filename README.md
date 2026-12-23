

https://github.com/user-attachments/assets/c66bf452-de01-4e94-a8fd-c3c78569a981

# tern-delegate

Native multi-harness delegation and collaboration in Tern —
delegate across **Codex, OMP, Pi, and ACP** warm workers right from your main
session, send follow-ups by name, and track everything without leaving your
conversation.

![Picker — Personal & Work profiles, live model catalogs, and Snapshot context](docs/assets/picker.png)

- **Warm workers.** Keep a worker's session open between turns as a nested
  child tab under your main session. Click to jump between workers and main,
  queue a follow-up, answer a question, or retry a failed turn.
- **Picker and Live Panel.** Choose Personal or Work profiles, pick from live
  model catalogs, and pass an inline Snapshot without polluting your main
  thread. Dock the Live Panel Right or Bottom with independent size memory.
  Both UIs support English and Chinese.
- **Single-slot split, status widget, and subagent popouts.** Cycle any worker
  through one shared right split, control warm workers from the bottom-left
  status bar widget (`✦`), and opt into separate panes for subagent activity.
- **Agent-to-agent CLI and Carly integration.** A parent agent can dispatch a
  task and receive an automatic completion notice. Ask Carly in a side block
  to inspect live workers or send follow-ups via `tern.carly.export`.
- **Python standard library core.** The core has no external Python
  dependencies. Individual adapters and config formats have their own
  requirements.

## Screenshots

### Rail sub-tabs & Live Panel

Warm workers nest under your main session in the left Rail for one-click
switching while the Live Panel streams activity and remembers Right/Bottom
sizes independently.

![Rail sub-tabs and Live Panel](docs/assets/live.png)

### Single-slot split & automatic reply

Inspect any worker in one shared right split pane without cluttering your
layout, while finished turns post structured receipts back to your main thread.

![Single-slot right split and automatic reply](docs/assets/split.png)

### Status bar widget

Hover `✦` in the status bar to Jump, Split, Hide Live, or Stop any warm worker
on the spot.

![Status bar Warm Workers popover](docs/assets/widget.png)

### Carly side block integration

Ask Carly directly in a side block to inspect live warm workers or trigger
delegations through the same host policy via `tern.carly.export`.

![Carly side block reading live warm workers](docs/assets/carly.png)

> Want the 56-second walkthrough video? Download `tern-delegate-demo.mp4` from
> the [v1.0.0 release](https://github.com/puppyapple/tern-delegate/releases/tag/v1.0.0).

## Quick start

Install the Tern CLI and Python 3.10 or later. Set up at least one agent on
the host where it will run. With no config file, the plugin looks for
trusted `codex`, `pi`, and `omp` executables on `PATH`. OMP needs PyYAML.
Use Python 3.11+ for built-in TOML support, or install `tomli` on Python 3.10.
JSON configuration uses the standard library.

Choose **one** install method. Review the source before installing. Tern loads
plugin code as your user.

### Install the plugin through Tern

```sh
tern plugin install github.com/puppyapple/tern-delegate
tern plugin list
```

Open **Delegate** in Tern's command palette to start a task. Open
**Delegate Live** to check its progress. This method installs the plugin
without adding a command to your shell's `PATH`.

### Install the plugin and CLI together

Run the installer from a checkout. It calls `tern plugin install` and links
the CLI under `~/.local/bin`. The optional skill goes under
`~/.agents/skills/tern-delegate`.

```sh
./install.sh --dry-run --with-skill
./install.sh --with-skill
export PATH="$HOME/.local/bin:$PATH"
```

Use `--source github.com/puppyapple/tern-delegate` for a GitHub source or
`--source /path/to/checkout` for another local directory. For development,
`./install.sh --link` runs `tern plugin link` on the checkout. Keep that
directory in place. Use `--prefix DIR` to select the CLI directory.

Back up conflicting files before using `--force`. It allows replacement of
an installed copy and conflicting CLI or skill files. Tern protects linked
plugins from copy replacement. The installer never writes your config.

### Send your first task

In a Tern terminal, change to the project directory. Run `tern-delegate roles`
and substitute one of the listed IDs for `ROLE`. The same name identifies
the worker in later turns.

```sh
tern-delegate roles
tern-delegate send ROLE "Explain how the tests are organized. Cite file paths. Do not edit." \
  --name test-map --title "Test layout" --cwd "$PWD" --wait
tern-delegate ls
tern-delegate show test-map
tern-delegate send test-map "Which test covers invalid input? Do not edit." --wait
tern-delegate hide test-map
```

Use `tern-delegate pick` to choose interactively or `tern-delegate panel toggle`
to open the Live Panel. See the [agent skill](skill/SKILL.md) for busy
workers, approvals, retries, and waiting from outside a Tern agent pane.

### Choose what to share

The picker separates **Context** from **On finish**.

| Context | What the worker receives |
| --- | --- |
| **Off** | Your instructions only. This is the default for follow-ups and when there is no main agent. A warm worker keeps its own history. |
| **Snapshot** | Your task plus up to 16 KiB of recent conversation. This is the default for a new worker with a main agent. You can also select it for a follow-up. |
| **Summarize** | The main agent spends one turn writing and sending a self-contained brief with constraints, decisions and rejected approaches. |

**Notify main** sends the result back automatically, including with Off and
Snapshot. It is selected when a main agent is available. Choose **Panel only**
to skip that message. Off and Snapshot dispatch directly without spending
a main-agent turn.

Snapshot reads recent user and assistant messages, falling back to the pane
surface if needed. It strips terminal controls and masks common credentials.
The excerpt travels in the worker prompt, so it works across hosts and in
read-only sessions without a shared file. It can remain in queued requests
or worker history. Choose Off if the conversation contains sensitive data.
If capture fails, the picker keeps your task for a retry.

Earlier favorites still work. Direct maps to Off, and Brief and Handoff
map to Summarize.

In the Live Panel, click **Right** or **Bottom** to leave **Auto** in one
step. The panel remembers sidebar width and tray height separately.

## Why `tern-delegate` vs asking Carly directly?

Ask Carly directly for a one-off task where the choice of worker and layout
can stay open. Use `tern-delegate` when you need to choose the same worker,
role, directory, and launch options on each turn.

Your main session keeps its full conversation. You choose which context to
include in each worker's brief. The host policy resolves launch settings and
uses immutable overlays for OMP and Codex overrides. Supported drivers can
capture the final response, errors, and stop reason from the Agent Client
Protocol (ACP) stream. The worker tabs, shared split, and Live Panel have
dedicated controls.

You can use both together. Carly can call the same worker controls through
`tern.carly.export`, with the same host policy.

## Architecture

```text
 Picker          Live Panel       Carly (optional)       CLI
    |                |                  |                 |
    |                |                  |          Unix socket bridge
    +----------------+------------------+-----------------+
                             Window service
                       worker names, turns, panes
                                  |
                         Per-host policy
                    trusted config, optional guards
                                  |
                     Drivers: Codex, OMP, Pi, ACP
                                  |
                   +--------------+--------------+
                   |                             |
              ACP tap (stdio)             Registered ACP agent
                   |                          (no tap)
              Agent process
```

The window service owns the visible worker state. The execution host
resolves its own runtime directory and validates each launch. The bridge
carries control messages. The ACP tap relays protocol traffic for supported
backends and records turn results.

## Configuration

Start with [the minimal example](examples/config.minimal.toml) or see
[the full example](examples/config.full.toml) for profiles and guards.
The first applicable entry wins.

1. `TERN_DELEGATE_CONFIG`, an explicit absolute path to TOML or JSON.
2. `~/.config/tern-delegate/config.toml`.
3. `~/.config/tern-delegate/config.json`.
4. Local discovery if none of the above is configured.

An invalid or untrusted config stops loading. Define all the roles you
want to keep when you create a file. This example adds a registered ACP
agent and selects the Chinese interface.

```toml
schema_version = 1

[defaults]
locale = "zh"
placement = "child_tab"

[roles.reviewer]
driver = "acp"
label = "Reviewer"
backend_mode = "registered"
command = ["tern", "acp", "claude"]
```

Use an agent ID registered in Tern. For a standalone ACP agent, replace
the role above with a direct executable and its arguments. Use the
absolute path and flags required by that agent.

```toml
[roles.reviewer]
driver = "acp"
backend_mode = "stdio"
backend = ["/opt/agents/reviewer", "--acp"]
supports_goal = false
supports_effort = false
```

The stdio driver places the ACP tap around the executable. Keep
`tern acp` in registered mode. Declare only capabilities the backend
implements. Custom ACP executables require explicit configuration.

- Set `locale = "en"` or `"zh"`. Choose `"child_tab"`, `"right_slot"`,
  or `"parked"` for the default placement.
- Codex and Pi read their model catalogs at runtime. Add
  `pinned_models = ["model-id"]` under a role to put known models near
  the top. The rest of the catalog stays available. A pin cannot
  authorize an unknown model. Generic ACP roles can list `models`.
- Use `omp_profile` and `omp_preset` for OMP. For Pi, set `pi_profile`
  to a key under `[adapters.pi.profiles]`. Give each profile its own
  directory.
- Optional `[guards]` are disabled by default. With `enabled = true`,
  `mode = "compat"` allows work roles across directories unless the caller
  requests personal scope. For `mode = "strict"`, configure absolute
  `work_roots` and route and preset patterns. Test all defaults and
  fallbacks. Strict checks reject ambiguous or unclassified routes.

## Carly integration

When Tern exposes the Carly API, a Carly script can list workers, send a
brief, and show a worker. Use a configured role ID in the active workspace.

```luau
local workers = await(plugins["tern-delegate"].list()).workers
local result = await(plugins["tern-delegate"].send(
    "reviewer",
    "Summarize the test layout without editing files.",
    { name = "test-map", title = "Test layout" }
))
await(plugins["tern-delegate"].show(result.worker, "slot"))
```

`send` returns acceptance and the worker name. Queued or interrupting
requests have no turn ID yet. Use `"tab"` in place of `"slot"` to open
the worker tab. Carly lists and shows active workers on the current host
and session that pass the workspace policy, even without a live parent pane.
Send a follow-up by worker name. Only the original live main agent can
request `notify_parent = true` on a follow-up. Carly accepts configured
roles and launch options only. It cannot override the command, backend,
host or permission grants.

## Remote hosts

Install the same plugin version and the required agents on each execution
host. Configure its profiles and permissions there. Use
`[remote_hosts.<alias>]` to override the Python executable or plugin
directory. Keep runtime directories and sockets separate even when hosts
share a home directory. See [remote host setup](examples/remote-hosts.md).

## Security model

- Keep the config in a directory you own. Use mode `0700` for the
  directory and `0600` for the file. Config files must be regular files
  owned by the effective user. Symlinks and group- or world-writable
  config files fail validation.
- Project files, CLI requests, and Carly calls cannot supply executable
  commands, backend paths, environment variables, or a target host to
  bypass policy. Execution checks stay active when guards are off.
- The bridge checks the peer user on its Unix socket. Each host uses a
  private `0700` runtime directory under a trusted `XDG_RUNTIME_DIR` or
  `/tmp/tern-delegate-<uid>`. Treat captured output as sensitive.
- Agents run with your account's access. Verify each driver's restrictions
  before assigning sensitive work. Codex treats `--readonly` as a prompt
  instruction. Review the proposed action before approving a request.

## Credits and license

Thanks to **ninthcj** for **tern-wingman**. The subagent panes and TSP
support adapt portions of that project. See the
[third-party notices](THIRD-PARTY-NOTICES.md) for the original MIT notice.

Released under the [MIT License](LICENSE).
