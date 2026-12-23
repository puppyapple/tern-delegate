---
name: tern-delegate
description: Delegate a task to a persistent worker in Tern, continue an existing worker conversation, answer a pending question, or manage worker panes and the Live Panel. Use when the user requests Tern delegation or worker control.
---

# Delegate in Tern

Use the same CLI from Codex, Claude Code, OMP, Pi, Antigravity, or another
parent agent with shell access.

Run `tern-delegate roles` to find available roles, `tern-delegate roles --json`
to inspect capabilities, and `tern-delegate ls` to find workers in the current
workspace. Use `tern-delegate pick` for the interactive picker.
If a non-login shell cannot find the CLI, try
`~/.local/bin/tern-delegate` or the configured install prefix.

## Start or continue a task

Choose a role that supports the requested restrictions. Give each new task a
unique ASCII `--name`, a short display `--title`, and an absolute `--cwd`.
Include the goal, relevant paths, permitted changes, and acceptance criteria.
For CLI sends, include any context the worker needs in your brief.

In the picker, **Context** defaults to **Snapshot** for a new worker with
a main agent. It adds up to 16 KiB of recent conversation to the prompt
without a main-agent turn. Choose **Off** for sensitive conversations.
It is the default for warm workers and when there is no main agent.
Use **Summarize** for a long discussion. The main agent spends one turn
writing a brief with the decisions, exclusions and constraints.

**On finish** defaults to **Notify main** when available. This also works
with Off and Snapshot. Choose **Panel only** to skip the return message.

```sh
tern-delegate send ROLE "Trace the login failure in src/auth. Report evidence and file locations. Do not edit files." \
  --name login-review --title "Review login" --cwd "$PWD" --readonly --wait
tern-delegate send login-review "Check logout against the same criteria." --wait
```

Replace `ROLE` with an available role ID. For follow-ups, target the existing
worker by name. Keep its working directory and launch settings. Use a new
name for a different task or different launch settings.

- Select a catalog model with `--model ID` and a supported reasoning level
  with `--effort LEVEL`. Use `--preset ID` for an OMP preset.
- Request read-only operation with `--readonly`. Codex treats this as a
  prompt instruction. For enforced tool restrictions, check the role's
  capabilities and `readonly_enforced` in the JSON result. OMP and Pi
  support `--no-subagents` when the worker must act alone. If a required
  restriction is unavailable, choose another role or stop.
- Use `--goal` for a supported goal-mode task. Give a concrete completion test.
- In a parent Tern agent pane, use `--notify-parent` for asynchronous results.
  Use `--wait` for synchronous output. Choose one per send.

Busy workers reject new turns by default. Queue an independent follow-up
with `--on-busy queue`. Use `--on-busy interrupt` only when authorized to
stop the current turn and replace pending work. Both return immediately.

```sh
tern-delegate send login-review "Check token expiry next." --on-busy queue --notify-parent
tern-delegate send login-review "Stop the old review. Check logout only." --on-busy interrupt --notify-parent
```

## Handle questions and failures

For an external caller without a parent Tern pane, run the wait in the
background if the caller must stay responsive. Track the turn ID.

```sh
tern-delegate send ROLE "Explain the failing test. Do not edit files." \
  --name test-review --title "Test review" --cwd "$PWD" --wait --return-on-waiting --json
```

`[WAITING_INPUT]` or JSON `waiting_input: true` means the turn needs input.
Read the prompt. Use the matching action below, then wait on the same turn.
Repeat until you receive a final result. Ask the user when a decision exceeds
your authority. Approve only an explicitly authorized action.

```sh
tern-delegate answer 2 NAME
tern-delegate answer 1 2 NAME
tern-delegate answer --question 2 --other "Use the existing fixture" NAME
tern-delegate answer --approve NAME
tern-delegate answer --deny NAME
tern-delegate answer --cancel NAME
tern-delegate wait NAME --turn-id TURN_ID --return-on-waiting --json
```

Numbered answers use one choice per question in order. Open the worker tab
for an unsupported prompt. Inspect failures with `tern-delegate read NAME`.
Check for partial changes before retrying a failed task.

```sh
tern-delegate retry NAME --wait --return-on-waiting --json
```

## Inspect and control workers

In Carly, use `await(plugins["tern-delegate"].list()).workers` to find
permitted active workers in the current session and host. Use `show(name,
"slot")` or `show(name, "tab")` and `send(name, prompt)` even when the
original parent pane is unavailable. Use `notify_parent = true` only from
the original live main agent. Carly cannot set commands, backends, hosts
or permission grants.

```sh
tern-delegate read NAME          # inspect recent output
tern-delegate show NAME          # use the shared right split
tern-delegate show NAME --tab    # focus the worker tab
tern-delegate hide NAME          # leave the split
tern-delegate panel toggle       # toggle the Live Panel
tern-delegate popouts on         # show subagent panes
tern-delegate popouts off
tern-delegate tree toggle        # expand or collapse the tree
tern-delegate interrupt NAME     # stop the current turn
tern-delegate stop NAME          # close the worker
```

Keep completed workers available for follow-ups. Interrupt or close a worker
only with authorization. Report the result, evidence, and outstanding checks
to the parent. Verify work before treating the task as complete.
