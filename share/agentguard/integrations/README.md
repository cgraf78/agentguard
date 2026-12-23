# Native Agent Integrations

This directory is AgentGuard's public integration surface for agent runtimes.
It owns the reusable knowledge required to connect each runtime to the shared
`agent-hook-*` protocol:

- native lifecycle and tool event names
- tool matchers and timeout budgets
- `AGENTGUARD_NAME` and stable session identity mapping
- translation from a runtime's payloads to AgentGuard's canonical payloads
- compatibility exceptions for events a runtime does not support

Configuration managers and dotfile repositories should not copy that knowledge.
They own whether an integration is enabled, how a native fragment is layered
into an existing user configuration, and any user or machine policy around it.
That boundary keeps one tested runtime adapter reusable by consumers with very
different configuration-management strategies.

## Assets

| Runtime | Public asset | Shape |
| --- | --- | --- |
| Shared JSON/TOML lifecycle | `_shared/reconcile-hooks.jq` | Provider-generation reconciliation filter |
| Claude Code | `claude/hooks.json` | Hook-only JSON settings fragment |
| Codex | `codex/hooks.toml` | Hook activation and hook-only TOML fragment |
| Gemini CLI | `gemini/hooks.json` | Hook-only JSON settings fragment |
| Grok | `grok/hooks.json` | Hook-only JSON settings fragment |
| Muse | `muse/hooks.json` | Supported hook-only JSON settings fragment |
| OpenCode | `opencode/agentguard.js` | Native plugin adapter |
| Pi | `pi/agentguard.js` | Native extension |
| Shared by the adapters | `_shared/hook-process.js` | Code generated into both; not an asset to install |

The declarative fragments deliberately contain no permissions, allowlists,
models, MCP servers, UI preferences, machine-specific paths, hostnames, or
environment-specific policy; a hook may answer permission prompts only behind an opt-in knob.
Keeping them policy-free is what makes the same assets safe to consume outside
the repository that first needed them.

The fragments remain native JSON or TOML instead of being generated from a
lowest-common-denominator schema. These runtimes differ in event vocabulary,
matcher syntax, timeout behavior, and supported lifecycle events. Committed
native assets make those differences visible in review and avoid hiding
runtime-specific compatibility behind generator conditionals.

Every command appends the usual install directories, `~/.local/bin` first, to
the `PATH` it was started with, so an agent started by a service, a scheduler,
or an editor with a minimal `PATH` finds the hooks too. The caller's own
entries stay first, so a hook that already resolves is still the one that runs.
Inside a hook, per-user tools in `~/.local/bin` come before system ones unless
the caller's `PATH` places that directory itself. A directory outside this list
(a custom `BIN_DIR`, Termux) must be on the `PATH` the agent starts with.

The commands name variables only in forms with a modifier, such as
`${HOME:-}`: Grok rejects a hook with a plain `$NAME` it cannot resolve.

### When a guard cannot start

Runtimes let a tool call run when its pre-tool hook ends with any status other
than 2, so a guard that is missing or broken would be no guard at all, and
nobody would notice. Therefore every `agent-hook-pre-*` command refuses the call
itself, with exit 2, unless the guard reached a verdict. It sets
`AGENTGUARD_CONFIRM_ALLOW=1`, and a guard that allows a call then ends with 10
instead of 0, because Bash ends an empty or cut-short script with 0. This covers
a missing program, a broken link, a file that is not executable, a missing
interpreter, an incomplete file, a killed guard, and any other exit status. The
guard runs once and is never tried again: it may have read its input already.
No other hook command does this. Telemetry,
notification, permission, prompt, post-tool, session, and Stop hooks never
block because they cannot start.

The refusal is one line: `AgentGuard could not start, so this call was refused.`
and how to repair it. The repair depends on how AgentGuard was installed, so
whoever installs it can put that text, one line, in
`~/.config/agentguard/repair-hint`. Only the first line of a regular file
counts, up to 300 characters. Without the file the line ends with a generic
text. The launchers in `bin/` and both adapters use the same file.

Three consequences follow. A host must not register these commands before
AgentGuard is installed, and must remove them before it removes AgentGuard; a
session that loaded them earlier has every guarded call refused. The same holds
for going back to an AgentGuard version that does not confirm an allowed call:
register that version's commands as well. Until then, and in sessions that keep
the commands they loaded at the start, every guarded call is refused. So look
at old commits in a linked worktree, not in the checkout that hosts run. And the
refusal is part of
the command, so a runtime that kills the whole command, for example at its hook
timeout, decides alone what happens to the call.

Because the refusal keeps a shell between the agent and the guard, the command
passes the agent's process ID in `AGENTGUARD_HOST_PID`. Guards use it where
other hooks use their parent process: the last-resort session key and the owner
of pane marks.

Every event in each declarative fragment ends with `agent-hook-telemetry`,
registered with a match-all matcher so the audit trail covers every tool, not
only the guarded ones (see `docs/telemetry.md`). It never blocks or injects
context. The OpenCode and Pi adapters have no declarative fragment; they spawn
the recorder themselves for every tool call and lifecycle event.

Codex runs a hook only after its trust hash is approved. The interactive TUI
asks to review new or changed hooks at startup; headless runs skip untrusted
ones without a prompt. Any new or changed Codex handler, including a changed
matcher, needs approval once before it guards or records anything; consumers
that manage Codex trust must recognise every event label in the fragment.

## Consumption

When AgentGuard is managed by Shdeps, resolve assets through its public API
rather than reconstructing installation paths:

```bash
shdeps dep-file cgraf78/agentguard \
  share/agentguard/integrations/claude/hooks.json
```

A consumer should merge a declarative fragment as one provider-owned layer and
keep personal policy in separate local layers. The OpenCode adapter should be
copied or linked, and the Pi adapter copied, only into a target the consumer
explicitly owns; unmanaged plugin and extension files must never be overwritten.

Plain recursive merge is insufficient for a long-lived provider layer: it
cannot remove an event AgentGuard retired, and a changed command can remain
beside its replacement. JSON consumers—and TOML consumers that can convert a
document to JSON—should invoke `_shared/reconcile-hooks.jq` with the selected
agent name, the live document as `$d`, and the current provider fragment as
`$s`. The filter removes only historical commands carrying that AgentGuard
identity, preserves user hooks and runtime-owned metadata, and installs the
complete current generation. This keeps deletion and migration knowledge in
the same repository as the native mappings instead of distributing tombstone
lists across consumers.

Whatever updates an AgentGuard checkout should run `support/live-copy publish`
right after it. Git rewrites a checkout file by file, and a guard that starts
meanwhile could miss a file or mix two versions, which refuses the call. With a
published copy, guards keep running the previous version until the new one is
complete and then switch atomically. Publish after every update or not at all:
guards run the published version until the next one. `support/live-copy status`
tells whether the copy matches the checkout.

Every declarative command clears `BASH_ENV` and `ENV` before starting an
`agent-hook-*` executable. Those variables can execute shell code before a hook
launcher reaches its own safeguards, so they are part of the integration's
security boundary rather than ambient user policy.

If a dependency lookup fails during an update, absence is not an instruction to
disable AgentGuard. Preserve the last known-good generated configuration and
report the dependency problem. This matters because a transient package or
network failure must not silently remove security hooks from an otherwise valid
installation.

AgentGuard publishes assets but does not mutate `~/.claude`, `~/.codex`,
`~/.gemini`, `~/.grok`, `~/.config/muse`, or `~/.config/opencode`. Consumers
retain control over activation, merge ordering, ownership markers, and
rollback behavior.

## Compatibility Tests

`test/suites/integration-assets-test` parses every declarative asset, pins its
event mapping, matchers, timeouts, identity injection, and referenced hook
executables, and exercises provider upgrade/retirement while retaining user
hooks and mutable runtime state. `test/suites/agent-hook-start-test` runs every
registered command against a damaged installation, and
`test/suites/live-copy-test` runs guards while versions switch. `test/suites/opencode-agentguard-test`
exercises the executable adapter's complete callback surface and failure
behavior. Downstream consumers should test only their merge or installation
mechanics plus a small end-to-end wiring smoke test; duplicating AgentGuard's
protocol suite would let the copies drift independently.

## Adding a runtime

1. Add `integrations/<name>/` with a `README.md`, a row in the asset table above,
   and one native fragment (`hooks.json`, `hooks.toml`, or a plugin adapter).
   A JavaScript adapter defines `HOST`, holds the marker pair of the generated
   hook process code, and has an `adapter` row in
   `support/launcher-bootstrap.manifest`; run `support/sync-hook-bootstrap`.
2. End every `agent-hook-pre-*` command with the refusal that the other
   fragments use, and add the runtime to `agent-hook-start-test`.
3. Self-identify with `AGENTGUARD_NAME=<name>` in every hook command. Add
   `detect.sh` auto-detection when the runtime exports a stable env var or
   needs process-tree fallback for unmanaged child processes (Grok uses
   `GROK_SESSION_ID` plus the `grok` binary name).
4. Add an optional `$hook-<name>` extension only if a hook needs
   runtime-specific behavior (`_hook_source_agent` discovers it by filename).
5. If the runtime logs a Stop hook's exit 2 and ends the turn anyway, set
   `AGENTGUARD_STOP_BLOCK_ENDS_TURN=1` for `agent-hook-stop`; otherwise the hook
   waits for a continuation that never comes and the turn ends silently.
