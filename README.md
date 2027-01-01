# agentguard

[![Tests](https://github.com/cgraf78/agentguard/actions/workflows/test.yml/badge.svg?branch=main)](https://github.com/cgraf78/agentguard/actions/workflows/test.yml?query=branch%3Amain)
[![License](https://img.shields.io/badge/license-MIT-67ac09)](LICENSE)
[![Bash](https://img.shields.io/badge/bash-%3E%3D4.0-blue)](#dependencies)
[![Platform](https://img.shields.io/badge/platform-Linux%20%7C%20macOS%20%7C%20WSL%20%7C%20Termux-lightgrey)](#dependencies)

**Guardrails and an audit trail for AI coding agents.**

AgentGuard is a set of hook scripts that sit between your coding agent and
your machine. One implementation covers Claude Code, Codex, Grok, Muse,
OpenCode, and Pi, so every agent you run gets the same policy.

- **Before a tool call runs**, it blocks the classic footguns: `rm -rf ~`,
  `git push --force`, `git reset --hard`, `sudo`, `chmod 777`, edits to `.env`
  files or SSH keys, and interactive commands that would hang the agent. Each
  block tells the agent why, and usually what to do instead.
- **After a tool call**, it warns when command output looks like a leaked
  credential, and it formats and lints edited files through
  [sley](https://github.com/cgraf78/sley), so the agent sees findings while it
  is still working on the file.
- **Throughout**, it records every prompt, tool call, and guard decision in a
  local, owner-only audit log that you can replay with
  `agentguard-telemetry show`.

AgentGuard never edits your agent's configuration. It ships hook fragments
that you merge yourself; the [quickstart](#quickstart-claude-code) shows how.

This is a personal project, tuned to its author's workflow. The default policy
is opinionated, so read it before you install.

## Default Policy

| Action | What triggers it |
| --- | --- |
| **Block** | a recursive `rm` on `/`, `~`, `$HOME`, what is above it, `.`, or `..`, and [other folders that it should not remove](#recursive-rm); `sudo` and `doas`; `git reset --hard`; `git clean -f`; `git push --force` (`--force-with-lease` stays allowed), `--mirror`, and `--prune`; `chmod 777`; `kill` of PID 1, 0, or -1; interactive commands such as editors, `man`, `top`-style monitors, debuggers, and `watch`; [commands that would print a credential](#printed-credentials), such as a bare `env`; edits to `.env`, SSH keys, `*.pem`, `.netrc`, and credential files |
| **Block (opinionated)** | `grep -r` (use `rg`), tree-walking `find` (use `fd`), and raw `git absorb` (use [`git absorb-and-rebase`](https://github.com/cgraf78/git-tools)) |
| **Warn** | `kill -9`, `killall`, `pkill`, world-writable `chmod`, a foreground `sleep` of 60 seconds or more (suggests `wait-until`, which ships with AgentGuard), credentials in command output, and repeated edits to one file (blocked after 10) |
| **Remind** | check for private details on `git commit`, in case the repository is public; after a push or `gh pr create`, the pull request is not done until its checks pass (suggests [`git pr-watch`](https://github.com/cgraf78/git-tools) when it is installed) |
| **After edits** | format and lint edited files with sley and return findings to the agent; lint (without formatting) files a shell command rewrote in place with `sed -i`, `perl -i`, or a Python write (`AGENTGUARD_POST_EDIT_LINT=0` turns lint off; `AGENTGUARD_POST_EDIT_LINT_TIMEOUT`, default 20 s, caps lint per edit) |
| **Record** | every hook event in the [audit log](#audit-telemetry) (`AGENTGUARD_TELEMETRY=0` turns it off) |
| **Approve (opt-in)** | Claude Code's Bash and Monitor permission prompts in a `bypassPermissions` session, such as one for an `rm` whose target Claude cannot rule out (`AGENTGUARD_PERMISSION_REQUEST_ALLOW=1` turns it on) |

[Base Hook Policy](#base-hook-policy) has the full rules. Your own policy goes
in hook extensions beside the installed hooks; see [`examples/`](examples/).

## Install

Requirements:

- Bash 4 or newer at a standard path (`/bin/bash`, `/usr/bin/bash`,
  `/usr/local/bin/bash`, `/opt/homebrew/bin/bash`, or Termux's). Without one,
  `agent-hook-pre-bash` blocks every shell command; macOS's `/bin/bash` 3.2 is
  too old, so install Homebrew Bash there. See [Dependencies](#dependencies)
  for why the path is fixed.
- `jq` 1.6 or newer.
- For post-edit formatting, which is always on, and lint, which is on by
  default: [sley](https://github.com/cgraf78/sley) and
  [checkrun](https://github.com/cgraf78/checkrun), plus checkrun's own
  requirements, [`yq`](https://github.com/mikefarah/yq) and Python 3.11 or
  newer. Without sley, every edit returns a blocking `sley command missing`
  error. Without `yq`, edit-time formatting and lint are skipped; the commit
  gate's lint check still reports the missing `yq`.

Install AgentGuard and its post-edit chain, then install `jq` and `yq` with
your package manager:

```bash
for repo in agentguard sley checkrun; do
  curl -fsSL "https://raw.githubusercontent.com/cgraf78/$repo/main/install.sh" | bash
done
```

### Quickstart: Claude Code

The installer puts the hooks on disk but wires them into no agent. This
merges AgentGuard's Claude Code fragment into `~/.claude/settings.json`,
keeping your existing settings and hooks and backing up the original file
the first time.
`AG` is the curl installer's checkout; point it at your own checkout if you
manage one:

```bash
AG=${XDG_DATA_HOME:-$HOME/.local/share}/cgraf78/checkouts/agentguard
INT=$AG/share/agentguard/integrations
mkdir -p ~/.claude
[ -f ~/.claude/settings.json ] || echo '{}' > ~/.claude/settings.json
[ -e ~/.claude/settings.json.bak ] || cp ~/.claude/settings.json ~/.claude/settings.json.bak
jq -n --arg agent claude \
  --slurpfile d ~/.claude/settings.json \
  --slurpfile s "$INT/claude/hooks.json" \
  -f "$INT/_shared/reconcile-hooks.jq" > ~/.claude/settings.json.new &&
  mv ~/.claude/settings.json.new ~/.claude/settings.json
```

Rerun the same commands after each update; reconciliation replaces the
previous AgentGuard hooks and leaves yours alone. The fragment looks for the
hooks on Claude Code's own `PATH` first and then in `~/.local/bin`, so they also
run when something else starts Claude Code with a minimal `PATH`. With another
`BIN_DIR`, that directory must be on the `PATH` every session starts with: a
hook that is not found does not block anything. Start a new session; when the
agent tries
`git push --force`, the hook refuses and tells it why:

```text
BLOCKED: git push --force rewrites remote history without a lease. Use --force-with-lease for reviewed restacks.
```

Other runtimes have their own fragments under
`share/agentguard/integrations/<runtime>/`, each with a README on how to
consume it; see [Native Agent Integrations](#native-agent-integrations).

### Installer details

The curl installer keeps a durable managed checkout under `$XDG_DATA_HOME`
when that path is absolute, or under `$HOME/.local/share` otherwise, and
publishes links to its commands and manual pages. Rerunning the curl command
safely updates the clean managed checkout before republishing the links.

To choose and manage the checkout yourself instead, keep it at a stable path
and run:

```bash
./install.sh
```

The installer creates checkout-backed symlinks for every public command under
`$HOME/.local/bin` and for each matching manual page under
`$HOME/.local/share/man/man1`. Set `PREFIX` to relocate both trees, or set
`BIN_DIR` and `MAN_DIR` independently. Re-running the installer is safe and
retargets existing symlinks, but it refuses to replace a non-symlink path.
Moving or deleting the checkout breaks the installed links.

The direct command links preserve AgentGuard's secure-launcher boundary and
allow consumer hook extensions to remain adjacent to the invoked links. The
installer deliberately leaves `lib/agentguard/` and `share/agentguard/` in the
checkout and creates no completion tree. Use their absolute paths in this
checkout, or resolve them through [shdeps](https://github.com/cgraf78/shdeps)
if you use it.

## Public API

- `bin/agent-hook-*` files are the PATH-visible hook entry points.
- `bin/agentguard-classify-command` emits JSON command facts for non-hook
  policy audits that need AgentGuard's conservative shell command-word model.
- `bin/agent-hook-telemetry` records each hook payload in the per-session
  audit trail, and `bin/agentguard-telemetry` lists, shows, and prunes those
  records. See [Audit Telemetry](#audit-telemetry).
- `bin/claude-session-name` names Claude transcript sessions for
  `agent-hook-session-end-claude` and for manual transcript backfills.
- `bin/wait-until` waits for one concrete condition with a bounded deadline,
  the replacement `agent-hook-pre-bash` suggests for long foreground sleeps.
  See [Script Notes](#script-notes).
- `lib/agentguard/agentguard.sh` is the sourceable detection API for non-hook
  callers. It exposes `agentguard_is_session`, `agentguard_agent_name`, and
  `agentguard_session_id` so launchers share one runtime-identity contract.
- `lib/agentguard/hook-helpers.sh` is the hook-runtime API used by hook entry
  points and hook extensions.
  Sourced extensions can read `AGENTGUARD_CMD_TRIMMED`,
  `AGENTGUARD_CMD_LINE1`, `AGENTGUARD_EDIT_FILES`, and
  `AGENTGUARD_EDIT_FILE` after the matching parser helper runs.
- `lib/agentguard/watch.sh` and `lib/agentguard/watch-github.sh` track watch
  obligations: work an agent started (pull-request checks, for one) that a
  watcher such as `git pr-watch --wait` should follow to the end. Hook
  extensions record and re-arm wrapped commands through their documented
  helpers; [`docs/watch-protocol.md`](docs/watch-protocol.md) describes the
  state layout, the rules, and the gaps.
- `share/agentguard/shell.sh` is a stable no-op shell loader for integration
  harnesses that source each dependency's shell API uniformly.
- `share/agentguard/integrations/` contains canonical native hook fragments for
  Claude Code, Codex, Grok, and Muse, plus the OpenCode and Pi runtime adapters.
- `agent-hook-pre-edit` warns after `AGENTGUARD_EDIT_CHURN_WARN` edits to a
  file and blocks after `AGENTGUARD_EDIT_CHURN_BLOCK` edits, counting only
  edits from the last `AGENTGUARD_EDIT_CHURN_WINDOW_MIN` minutes. Defaults are
  `5`, `10`, and `30`; a value that is not a positive whole number uses the
  default, and values above `999999` are capped there. Every session start,
  and context compaction where the runtime wires `agent-hook-compact`
  (PreCompact: Claude Code, Codex, Muse, and Pi), clears the session's counts,
  except in helper calls such as Hive Memory backend jobs and at a subagent's
  compaction, which share their parent's session.
  Older counter files from the lifetime-count format read as no recent edits
  and are rewritten on the next edit. Run
  `agentguard-churn-bypass on` for a deliberate mid-session edit
  pass (writes a session-scoped marker the agent itself can manage; it covers
  the session's subagents, and a subagent can set it too);
  `AGENTGUARD_EDIT_CHURN_BYPASS=1` in the hook/launcher environment bypasses
  the same guard at launch time. An `export` in an agent tool shell cannot
  reach hook processes, so it never bypasses the guard. Edits made under
  either bypass are not recorded, so turning it off does not block the next
  edit for the pass just finished. Each counter keeps at most the larger of
  the thresholds and 64 edits.
- Guard hooks (`agent-hook-pre-*`) fail closed. Hosts block a tool call only
  on exit status 2 (the OpenCode and Pi adapters on anything but an allow) and treat every
  other status as a non-blocking hook error that runs the tool unguarded, so
  an unexpected exit status, a Bash runtime error raised inside AgentGuard's
  own files (even one a command substitution swallowed), or a missing
  library becomes a block with an `AgentGuard internal error` reason. When Bash
  cannot start a process, open a pipe, or make a temporary file for a step of
  the check, the guard refuses the call, says so, and asks to try again. It
  learns that from Bash's error messages, so not with Bash before 4.1. Bash first
  tries for 15 seconds to start a process; that is longer than most agents wait
  for the edit, search and MCP guards. The registered commands add the case that
  a guard does not start at all. They set `AGENTGUARD_CONFIRM_ALLOW=1`, which
  makes a guard end an allowed call with status 10, and refuse unless it ends
  with 10 or 2. A guard also refuses a call whose payload is missing, empty, cut
  short, or not valid JSON. Advisory hooks (post-tool, lifecycle, prompt, Stop,
  notification) keep their status: they cannot undo a completed call, and
  blocking a prompt or a Stop would trap the session.
- Hooks wait for the first byte of input: `agent-hook-pre-bash` up to 10
  seconds, other tool hooks up to 4, all others up to 2. A closed pipe or a
  terminal ends the wait at once. Set
  `AGENTGUARD_HOOK_STDIN_TIMEOUT` in the hook environment to a nonnegative
  number of seconds, such as `0.5`. Bash 3 needs Perl for these waits; without it
  a pause ends the input, and a guard then refuses the call.
  If the host sends nothing before the deadline, a guard refuses the call and any
  other hook does nothing. The [audit record](docs/telemetry.md)
  distinguishes this timeout from EOF and invalid JSON.
- `agent-hook-pre-bash` bounds its own work, because a hook that outlives the
  host timeout is also a non-blocking error. Commands over 256 KiB, with more
  than 2048 commands, or with one command of more than 2048 words are
  blocked, as is any command whose classification does not finish within
  `AGENTGUARD_CLASSIFY_TIMEOUT` seconds (default 30, maximum 3600). Like the
  other `AGENTGUARD_*` settings, the timeout is read from the hook
  environment, which an agent's tool shell cannot change.
- Every guard refuses the call when it is stuck, for example because a program
  that it uses hangs: `agent-hook-pre-bash` 75 seconds after its start, or 540
  once its extensions run, the other guards after 8 seconds, since agents wait
  only 10 for them. `AGENTGUARD_GUARD_TIMEOUT` (whole seconds, 1 to 99) can lower
  this limit. It needs Bash 4.1, and an extension must not use the signal `USR2`.
  A process of its own keeps the time and ends just after its guard. In a
  container, run an init process (`docker run --init`), which collects it.
- The hooks after a call have a limit of their own, since not every agent ends
  one that is stuck: `agent-hook-post-bash` 105 seconds, `agent-hook-post-edit`
  55, and `agent-hook-post-mcp` 5. The call is done by then, so the agent goes on.
  It gets what the hook has found so far, and a note that it did not finish. If
  the hook does not react any more it is killed, and the next one in that session
  says so, if it had read its session by then. Programs that the hook has started end with it, unless they have
  another parent by then. An extension must not use `USR2` here either.
  `AGENTGUARD_POST_HOOK_TIMEOUT` (whole seconds up to 99999, `0` for no limit)
  replaces these numbers; the agent's own limit still applies. When `AGENTGUARD_POST_EDIT_LINT_TIMEOUT` leaves less than 15 of these
  seconds, the first two get more, and no limit when it is `0`.
- `agent-hook-pre-bash` can guard a broad bare-Git work tree when an integration
  sets `AGENTGUARD_PROTECTED_BARE_GIT_DIR`. Optional companion settings are
  `AGENTGUARD_PROTECTED_BARE_GIT_WORK_TREE` (defaults to `$HOME`),
  `AGENTGUARD_PROTECTED_BARE_GIT_ALIASES` (space-separated shell variable names
  that should resolve to the protected Git dir),
  `AGENTGUARD_PROTECTED_BARE_GIT_LAUNCHER` (the PATH-visible `git` wrapper to
  model), and the
  `AGENTGUARD_PROTECTED_BARE_GIT_{STATUS,LS_FILES,CLEAN,ADD}_MESSAGE`
  remediation strings. The guard covers unscoped `status`, `ls-files`, `clean`,
  and whole-tree `git add` (`-A`, `.`, `:/`, globs); `git add` accepts explicit
  paths without a `--` separator, and `git add -u` is allowed because it
  restages tracked files only. A command that starts with a plain
  `cd <path> &&` and changes directory nowhere else is judged from that path;
  any other is judged from the directory it starts in.
  Put the same settings in `~/.config/agentguard/protected-git.conf` (or under
  an absolute `XDG_CONFIG_HOME`) to cover agents that start without your shell
  environment. It holds `NAME=value` lines, where a leading `~/` means your
  home directory and nothing else is expanded. The environment wins as a whole
  when it sets `AGENTGUARD_PROTECTED_BARE_GIT_DIR`, and no other AgentGuard
  setting is read from the file.

Source non-binary assets by their path in the checkout. If you manage
AgentGuard with [shdeps](https://github.com/cgraf78/shdeps), resolve them
through it so install locations stay under its contract:

```bash
. "$(shdeps dep-file cgraf78/agentguard lib/agentguard/agentguard.sh)"
```

`agentguard_session_id [fallback_namespace]` prints a caller-supplied
`AGENTGUARD_SESSION_ID` first, then a native runtime id when one is available.
For detected runtimes without a native id it returns a namespaced
parent-process fallback, which is stable for the direct-call lifetime. The
optional namespace labels only a generic fallback; native ids and
runtime-specific fallbacks still win. With neither a detected runtime nor a
caller namespace, an ordinary human shell returns status 1 and prints nothing.
Hook entry points additionally have JSON payloads and therefore use their
JSON-aware session-state layer in `hook-helpers.sh`.

## Audit Telemetry

Every hook event is recorded, so you can audit exactly what an agent
session did: each prompt, every tool call with its full input and output,
every guard decision, and session lifecycle events. Records are owner-only
JSON files, one per recorded hook run, under:

```text
${XDG_STATE_HOME:-~/.local/state}/agentguard/telemetry/sessions/<agent>/<session-key>/
```

```bash
agentguard-telemetry sessions       # recent sessions across all agents
agentguard-telemetry show           # timeline of the latest session
agentguard-telemetry show current   # the session running this command
agentguard-telemetry show <key> --json | jq ...
```

`agent-hook-telemetry` is the passive recorder that the native integrations
register for every event and tool; the other hooks add decision records.
Set `AGENTGUARD_TELEMETRY=0` to disable recording. The store is bounded:
tool output, tool input, and prompt strings longer than 64 KiB keep their
head and tail, records older than 30 days are deleted, and the oldest records
go first once the store passes 5% of the disk, at least 8 GiB and at most
24 GiB (`AGENTGUARD_TELEMETRY_MAX_MB`; hook records keep a 25% share) or, for
records older than a day, while the disk runs short of free space.
`agentguard-telemetry du` shows disk use. Location, schema, retention and
size limits, runtime coverage, and audit recipes are in
[`docs/telemetry.md`](docs/telemetry.md).

## Native Agent Integrations

AgentGuard publishes native, policy-free integration assets:

| Runtime | Asset |
| --- | --- |
| Shared lifecycle | `share/agentguard/integrations/_shared/reconcile-hooks.jq` |
| Claude Code | `share/agentguard/integrations/claude/hooks.json` |
| Codex | `share/agentguard/integrations/codex/hooks.toml` |
| Grok | `share/agentguard/integrations/grok/hooks.json` |
| Muse | `share/agentguard/integrations/muse/hooks.json` |
| OpenCode | `share/agentguard/integrations/opencode/agentguard.js` |
| Pi | `share/agentguard/integrations/pi/agentguard.js` |

The declarative fragments contain only AgentGuard hook activation: native event
names and matchers, timeouts, runtime identity, session identity, and hook
commands. They intentionally exclude permissions, models, MCP servers, UI
settings, and machine policy; a hook may answer permission prompts only behind
an opt-in knob. Consumers choose whether to enable an integration and remain
responsible for merging or installing the asset without overwriting unmanaged
configuration. AgentGuard never mutates an agent's configuration.
Declarative consumers should apply the shared reconciler so the current
provider generation can replace changed commands and retire events while
preserving user hooks and runtime-owned state.

The OpenCode adapter translates OpenCode's plugin callbacks into AgentGuard's
shared hook schema. `AGENTGUARD_OPENCODE_NAME` can override the default
`opencode` identity for a compatible runtime, and
`AGENTGUARD_OPENCODE_TIMEOUT_SCALE` scales hook timeouts for tests. The adapter
sets `AGENTGUARD_STOP_BLOCK_ENDS_TURN=1` for the Stop hook because OpenCode
does not continue a turn when that hook exits 2. Hook
executables are invoked directly with shell startup controls removed so their
documented launcher boundary remains intact.

The Pi extension does the same for Pi 1.2.0 and later, and starts hooks with the
same code. A Stop hook that exits 2 does continue a Pi turn. Its
[README](share/agentguard/integrations/pi/README.md) lists what it guards and
what it cannot cover.

AgentGuard no longer supports the Gemini CLI. If you had merged its fragment,
remove the hooks whose command contains `AGENTGUARD_NAME=gemini` from
`~/.gemini/settings.json`.

## Examples

[`examples/`](examples/) contains a neutral environment-policy hook extension
and complete reconciliation fixtures with expected output. Repo tests load the
extension through the real pre-Bash hook, execute the provider-owned `jq`
filter, compare its output, and prove a second reconciliation is unchanged.

## Dependencies

- Bash 4 or newer for hook scripts that use the command classifier. On every
  platform, `agent-hook-pre-bash` and `agentguard-classify-command` validate
  and re-exec `/opt/homebrew/bin/bash`, `/usr/local/bin/bash`,
  `/data/data/com.termux/files/usr/bin/bash` (Termux), `/bin/bash`, or
  `/usr/bin/bash`, in that order, from a fixed privileged `/bin/bash -p`
  bootstrap. `HOME` and `PATH` never select the interpreter. Direct executable
  invocation through the privileged shebang is the supported security boundary,
  but it also requires a trusted or sanitized dynamic-loader environment. On
  Linux, this includes `LD_PRELOAD`, `LD_AUDIT`, and `LD_LIBRARY_PATH`; platform
  equivalents such as macOS `DYLD_INSERT_LIBRARIES`, `DYLD_LIBRARY_PATH`, and
  related `DYLD_*` controls must likewise be removed or trusted before process
  startup. The `-p` option changes Bash behavior only after the dynamic loader
  starts it; `-p` cannot protect before Bash loads. Explicit interpreter
  invocation such as `bash script-path` is outside this security boundary: Bash
  can run caller-controlled `BASH_ENV` code that changes or forges behavior
  before the script's first instruction, and no shell script can undo or reliably
  detect those earlier effects. Rejection of an otherwise ordinary, detectable
  explicit invocation is best-effort only, not a security guarantee. Before
  candidate discovery, the fixed platform awk (`/usr/bin/awk`, or Termux's
  `/data/data/com.termux/files/usr/bin/awk`) must return an exact
  clean or dirty environment sentinel. Raw exported-function entries trigger a
  clean fixed-Bash environment rebuild: valid ordinary exported names and
  values travel as NUL-delimited records over the clean process's initial stdin,
  never as command-line operands, while `BASH_ENV`, `ENV`, recursion, POSIX and
  compatibility controls, shell-internal state, legacy re-entry markers, and
  every `BASH_FUNC_*%%` entry are excluded. `BASH_XTRACEFD` is made
  non-exported instead of unset so Bash cannot close its caller-owned target.
  Collision-free private descriptors below Bash's reserved fd 255 preserve
  caller stdin and stdout, including a closed stdin, while pre-source stdout
  carries the handshake; those descriptors close before application code runs.
  Exhausting that portable descriptor range fails closed.
  Each candidate proves Bash 4 semantics and sources the launcher in that same
  process with the original stdin, stdout, argv, and exit status. Both directly
  executed entry points exit with status 2 rather than continuing
  unguarded when no compatible Bash is available or a fixed inspection or
  scrub tool fails.
- `jq` 1.6 or newer for hook payload parsing and JSON responses.
- OpenCode and Pi supply the Node.js runtime for their adapters. On POSIX systems, an
  adapter uses Python 3 and `ps` when available to sweep an entire timed-out
  process session. Python runs in isolated mode from a neutral directory;
  direct process-group cleanup remains the fallback.
- [`cgraf78/sley`](https://github.com/cgraf78/sley), which runs
  [`cgraf78/checkrun`](https://github.com/cgraf78/checkrun), is a hard runtime
  dependency for hooks that format files.
  `agent-hook-post-edit` invokes the PATH-visible `sley hook format --stdin`
  batch CLI (falling back to `sley hook format-file` per file on older
  sley installs without the batch entry), then `sley hook lint --stdin` on
  every edited file except temp scratch, the same checks the commit gate
  runs, and returns findings as agent context (`AGENTGUARD_POST_EDIT_LINT=0` turns that lint off;
  `AGENTGUARD_POST_EDIT_LINT_TIMEOUT` caps it per edit, default 20 s, after
  which the linter's process group is stopped and the agent is told lint was
  stopped). `agent-hook-post-bash` also runs `sley hook lint --stdin` on
  files a shell command rewrote in place, under the same switch and budget,
  and skips that lint when sley is missing.
  Commit readiness belongs in native VCS hooks so human and agent workflows
  share one path; edit-time lint only reports earlier, and also covers files
  that no commit checks.

Optional integrations are detected at runtime: `hm` enables Hive Memory hook
context when its config is available through `HIVE_MEMORY_CONFIG`, an absolute
`XDG_CONFIG_HOME`, or `~/.config`; `sl`, `git`, and `jj` enable repository
status context; `term-notify-sound` plays terminal notifications for attention
events, including a failed turn reported as `StopFailure`; `term-pane-mark`
marks the agent's tmux pane busy from a submitted prompt or the first tool
of a notification-started turn. Background child work keeps the pane busy
when the host exposes a reliable parent task snapshot or child turn identity.
Child lifecycle tracking and bells do not require a pane marker or audit
logging. AgentGuard does not set Herdr's native agent indicators.

Sessions an agent runs in the background of its own process mark nothing and
clear nothing: Codex's transcript-less sessions, and Muse side sessions (its
reminder judge), whose tool events name a session other than
`MUSE_SESSION_ID` with no `SubagentStart` before them. The
pane terminal's foreground agent owns the mark, so launched agents cannot
clear it independently (both commands come from
[tmux-tools](https://github.com/cgraf78/tmux-tools)).

Hive Memory's backend CLI jobs set `HIVE_MEMORY_HOOK_ACTIVE=1`, and so does
`claude-session-name` for the agent it asks. For every agent type, these helper
calls get no memories and no memory reminders, and they neither ring nor change
terminal attention, even when they inherit the user's pane or session ID. They
also leave the parent session's startup state intact. Safety guards, telemetry,
and extensions still run where the call loads hooks at all (the one that names a
session normally does not); ordinary interactive agents and their child
notifications retain their usual behavior when the marker is unset or differs
from `1`.

When the host supplies session and turn IDs, busy marks carry a length-prefixed
session/turn token so a delayed Stop cannot clear newer work. The foreground-terminal
ownership check remains mandatory. Codex's shared app-server executes hooks
in a detached backend, which cannot identify an attached TUI from process
ancestry; such hooks deliberately mark no pane. Interactive `codex --no-daemon`
keeps the hook parent in the foreground terminal and supports this integration
without guessing a session-to-terminal association.

Each notification also tells the terminal what kind of attention the pane
needs, as the value of tmux-tools' pending mark: `done` when a turn finished
(a ringing Stop, or a notification AgentGuard does not classify), `waiting`
when the agent needs an answer (a Notification of type `permission_prompt`,
`elicitation_dialog` or `elicitation_url_dialog`, either key spelling,
Muse's `question_prompt`, and the `PermissionRequest` that Codex and the
OpenCode adapter deliver), and
`blocked` when a root turn fails (`StopFailure`, if it wins the prompt cycle's
single bell). A glance acknowledges `done`; `waiting` and `blocked` stay until
the agent moves on. The next tool of the actor that raised `waiting` (the root
agent, or the child routed by `agent_id` or Muse's child session), or that
child's `SubagentStop` or `StopFailure`, clears it. A permission prompt
also clears on the `PostToolUse` or `PostToolUseFailure` of the tool it
asked about, since that tool returns only after the answer, but not on a
parallel sibling's result, which can arrive while the dialog is still open.
No `PermissionRequest` names a call id, so `agent-hook-telemetry` records
each one's actor and a fingerprint of its tool (the tool name and a hash of
`tool_input` without `description`, `answers` and `annotations`, which only
one side carries), and only the same actor's matching result clears the
prompt. A question, an OpenCode prompt, or a prompt whose
request is stale has no fingerprint and waits for the other clearers. An MCP
elicitation clears silently once Claude reports its answer (an
`elicitation_response` Notification for accept, decline or cancel, or
`elicitation_complete` when a URL elicitation's server confirms it), unless
a permission prompt or question was raised since; neither of those
notifications rings. Claude names no actor on its permission notifications, a
subagent's included, so a Claude `permission_prompt` within 60 seconds of
its recorded `PermissionRequest` (which raises nothing itself, since another
hook may resolve it before a prompt shows) takes that request's actor;
without such a record (an `elicitation_dialog`, for one), any actor's next
tool or child end clears its `waiting`. Two actors requesting permission
within that window can be confused: the newer request names both prompts.
The next prompt, a Stop that
does not ring, an interrupt, or session end clears either kind, and a ringing
Stop's `done` replaces it. Claude's `idle_prompt`, which Claude sends about a
minute after a turn ends or a prompt is dismissed with Esc (but not after Esc
interrupts a running tool), clears `waiting` (a dismissed prompt ends no turn)
and rings only as the backstop for a turn whose Stop did not ring: one with
no Stop, a last Stop that left a background task running, or a turn
that started without a prompt (a teammate message, a background task, a
scheduled wakeup), whose Stop finds the prompt cycle's bell already taken;
`auth_success` rings nothing. A permission prompt always rings and is always
tracked, even from a turn the hooks did not see start. A per-session
`attention-sticky` flag records the raised kind and actor, so a tool call
costs one builtin file test while nothing is sticky.
Marks are set before the flag and cleared after it is removed, and clears are
conditional (`term-pane-mark clear pending --if`), so a `done` or failed-command
mark is never erased. After you answer a prompt, `waiting` stays until the
prompted tool returns, the
agent's next tool, or the end of its turn, since no hook reports the answer
itself; approving a long-running command keeps it yellow while that command
runs. Muse runs no tool hooks for its question dialog, so an answered
question stays yellow until the agent's next tool or the end of its turn.
Agent-team teammates that
run in the lead's process share its pane but keep their own session flags, so
one session's clear can retire another session's newer `waiting` dot on that
pane early. With an older tmux-tools
that rejects `--kind`, notifications ring and mark plain pending as before;
one that rejects `--if` only loses the flag, never a mark.

Grok team completion relies on its next parent Stop reporting the current
background task list; the child Stop payload has no stable task ID to match
against that list.
Claude marks each subagent and teammate turn from its `SubagentStart` to its
`SubagentStop`. Claude's task snapshots list an idle teammate as running until
it shuts down, so they only retire children whose Stop never arrived, and
Claude's idle prompt, sent once the parent and every child agent are idle,
clears any that remain. The same state records each child's latest start, so
hook extensions can ask whether one child is still working through
`_hook_child_working` (see Shared Helpers). A busy mark clears only when a hook
reports the end:
Claude runs no hook when Esc interrupts a running tool, and sends no
`idle_prompt` afterwards, so that turn's mark stays until the next prompt or
turn replaces it. A Claude Stop whose `background_tasks` still lists a running
background shell (Monitor included) or subagent is an interim one: Claude wakes
the lead again when that task finishes, so the mark stays set and the Stop
neither rings nor marks done. The Stop that leaves no such task rings once, or,
for a task that outlives the last turn (a dev server, a persistent Monitor),
Claude's idle prompt about a minute later does.

The launcher trust boundary includes the fixed platform Bash, awk, and env
paths and the absolute Bash candidate files above. Termux uses its
corresponding fixed paths below `/data/data/com.termux/files/usr/bin`; other
platforms use `/bin/bash -p`, `/usr/bin/awk`, and `/usr/bin/env`. The selected
fixed Bash interpreter is the bootstrap trust anchor and must be a working
Bash. Candidate entry programs reject accidental non-Bash executables
and avoid a validate-then-reopen race, but they cannot authenticate a
deliberately malicious file already installed at a trusted path. The `HOME`
and `PATH` variables cannot add candidate paths. After bootstrap,
PATH-visible dependencies such as `jq` and optional integration CLIs remain
caller-trusted.

## Tests

Run `test/agentguard-test` to execute repo-owned hook suites. Behavioral
coverage for hook entry points lives here, including the protected bare-Git
guard that the command classifier exercises. Downstream consumers should keep
only install and wiring smoke tests. Consumers that need command detection
should call `agentguard-classify-command` rather than sourcing private
`_hook_*` classifier helpers. Independent suites use four workers by default;
set `AGENTGUARD_TEST_JOBS` to a positive integer to tune that bound for a
specific host. Hook latency budgets always run alone.

## Lifecycle

Base hooks follow the same shape:

```text
set -u
_HOOK_SELF="${AGENTGUARD_HOOK_SELF:-$0}"
_HOOK_BIN_DIR=$(_agentguard_script_dir "${BASH_SOURCE[0]}")
source "$_HOOK_BIN_DIR/../lib/agentguard/hook-helpers.sh"
# parse input and run base logic
_hook_source_extensions
_hook_finish
```

The guards (`agent-hook-pre-*`) are split in two. The file in `bin/` only starts
the guard; its text is generated and rarely changes. The policy is in
`lib/agentguard/guard-<name>.sh`, which the launcher sources, so `$0` stays the
public path. The launcher takes it from the copy that `support/live-copy`
published in the checkout's Git directory, or from the checkout when there is
none; a linked worktree always runs its own code. A guard uses `$0` alone as
`_HOOK_SELF` and ignores an inherited `AGENTGUARD_HOOK_SELF`, which could lead
the extension lookup astray.

The secure pre-Bash bootstrap is generated into its two entry points from
`support/secure-launcher.sh.template`. `_agentguard_script_dir` (and its
`_agentguard_script_parent` helper) is generated into every launcher from
`support/script-resolver.sh.template`. The resolver cannot be loaded from `lib/`
or a PATH-visible command because it is what *locates* `lib/`, and launchers
sometimes invoke hooks with a minimal PATH (the reason `agent-hook-pre-bash`
re-execs a modern Bash). Run `support/sync-hook-bootstrap` after editing the
templates; the test entrypoint runs `--check` against the authoritative launcher
manifest to prevent missing or stale copies.

The JavaScript adapters are installed as one file each, so the code that starts
a hook and judges its answer is generated into them the same way, from
`share/agentguard/integrations/_shared/hook-process.js`.

The split between `_HOOK_SELF` and `_HOOK_BIN_DIR` is intentional: `_HOOK_SELF`
keeps extension discovery adjacent to the invoked symlink in `~/.local/bin`,
while `_HOOK_BIN_DIR` resolves through that symlink to load dependency libraries
(for a guard, to the copy).

Extension scripts are sourced, not executed:

- `-<agent>` files (for example `-claude`, `-codex`, `-grok`,
  `-muse`, or `-opencode`) are selected by appending the detected agent name to
  the hook's filename, so any runtime identity can have its own extension.
- `-work` files are a second, site-local extension slot, for example for an
  employer's policy.

A guard refuses the call when an extension is there but cannot be used, such as
a link whose target is missing, an empty file, or one that Bash cannot parse,
because its policy would be lost silently. It waits up to a second first: an
update may be replacing the target. No file at all means that there is no such
extension. Other hooks skip a broken extension.

An extension refuses a call with `_hook_block 'reason'`. Codex and Muse run a call
whose refusal has no text, so a guard that ends with 2 without one adds a general
reason.

A guard's extension must not use an `EXIT` trap, because the guard sets its own
again once it has read the extension. It must not `exec` another program either:
the guard can then neither confirm that it allows a call, so the call is refused,
nor add a reason, so Codex and Muse run it if that program ends with 2 silently.
The same goes for an extension that sets or removes the trap and then ends the
guard itself.

Neither kind sees a Codex code-mode `exec` call, except one whose program
mentions `write_stdin`: the shell hooks allow the others before extensions
run, while those take the normal path, extensions included, because Codex
runs no hook for `write_stdin` (see
`share/agentguard/integrations/codex/README.md`).

Guards look at the command behind programs such as `timeout`, `xargs` or `env`.
For other programs that only run another command, list them in
`~/.config/agentguard/runners`, one per line: the name without a folder, then its
options that take a separate value. Only the first 16384 characters are read.

```text
# comment
limit-job --timeout --memory
```

The runner's own call is still judged as well.

### Recursive `rm`

`agent-hook-pre-bash` refuses an `rm` with `-r`, `-R` or `--recursive`, with or
without `-f`, when it removes, or would remove after a small mistake:

- `/`, the home folder, a folder above it, `.` or `..`, or everything in one of
  them.
- The folder in which the command started, by `$PWD`, `$(pwd)`, a variable set
  from them, or `*`. `cd /tmp/x; make; rm -rf *` empties that folder when the `cd`
  fails. A chain (`cd DIR && rm ...`), `cd DIR || exit`, or `set -e` is fine. So is
  a folder that the command made with `mkdir` or `mktemp`, and a start in a
  temporary folder or below `~/.cache`.
- The data of a repository: a `.git`, `.sl`, `.hg` or `.jj` folder outside such
  places. Commits that were never pushed are only there.
- What is left of a path when a variable in it is empty: `"$X/home"` is `/home`
  then, and `"$X"/*` is everything. `"${X:?}/home"` is fine, because the command
  stops. So is a variable that the command sets to a text or from `mktemp`, and one
  that it tested on the way (`[ -n "$X" ] && rm ...`, `[ -d "$X" ] || exit`).
- A protected folder as a whole, or a folder above one: system folders, and in the
  home folder places such as `~/.ssh`, `~/.config`, `~/.local/share`, `~/Documents`
  and each `~/git/NAME` that is there, except a linked worktree. What is inside
  them is free, such as `~/git/NAME/target`. `rm -rf /tmp/*` and
  `rm -rf ~/.cache/*` are allowed.

Some safe commands are refused as well, because the guard does not follow what makes
them safe: a test of `$?` after a `cd`, or `[ -d DIR ] || mkdir DIR` before
`cd DIR`. `cd DIR && rm ...` passes.

Each refusal names the folder and the safe form. There is no warning for any other
`rm`: it would reach the agent when the folder is gone.

Add your own protected folders in `~/.config/agentguard/protected-folders` (or
under an absolute `XDG_CONFIG_HOME`), one path per line. `~` is the home folder
and `*` stands for any one name. The file can only add. Only the first 16384
characters are read.

```text
# comment
~/work/*
/srv/data
```

The guard reads text and nothing else. It follows functions at each call and loops
for two rounds. It does not see:

- what `fd -x rm`, `find -exec`, `flock FILE rm`, a script file, a sourced file,
  `eval`, a Python program (`shutil.rmtree`), `ssh HOST 'rm ...'`, a `trap`, or a
  here-document for a shell removes, nor names that `xargs` or `read` get
- where a link leads
- an `rm` that stands in a variable (`$RM -rf ~`), behind a redirection
  (`>log rm ...`), or in a form of zsh alone (`repeat 2 rm ...`,
  `for d (a b) rm ...`)
- two variables of one path that are empty at once, and which element of an array
  an index names
- some unusual orders of commands, such as a loop that goes back and forth with
  `cd "$OLDPWD"`, or a function in the background that changes the folder. The
  check is for mistakes that someone could really make, not for every text that a
  shell accepts

Each hook emits one JSON response through `_hook_finish`, except that a
switched-off `agent-hook-permission-request` prints `{}` from the helpers'
knob gate before anything else runs.

## Shared Helpers

`hook-helpers.sh` provides:

- accumulators: `_hook_block`, `_hook_warn`, `_hook_remind`, `_hook_context`
  (`_hook_warn` and `_hook_remind` also add model-visible hook context; use
  `_hook_context` directly for context that should not appear as a warning or
  reminder in stderr)
- parsers: `_hook_parse_command`, `_hook_parse_edit_files`, `_hook_parse_mcp`
- tool payload adapters: `_hook_tool_stdout`, `_hook_tool_stderr`,
  `_hook_tool_response_is_string` (Claude-style objects, Codex's combined
  output string, and Muse's JSON envelope string, unwrapped only when the
  detected runtime is Muse)
- Hive Memory adapters: `_hook_hm_session_start`, `_hook_hm_prompt_submit`,
  `_hook_hm_tool_complete`, `_hook_hm_stop`, `_hook_hm_context_reset`
- once markers: `_hook_prompt_cycle_reset`, `_hook_once_per_prompt`,
  `_hook_once_per_session`
- state helpers: `_hook_edit_churn_file <path>`,
  `_hook_edit_churn_record <counter> <epoch> <window-minutes> <cap>`,
  `_hook_edit_churn_scan <counter> <epoch> <window-seconds> [keep-n]` (sets
  `_HOOK_EDIT_CHURN_COUNT`, and with `keep-n` the array
  `_HOOK_EDIT_CHURN_KEPT` of the newest stamps), `_hook_edit_churn_window
  <var>`, `_hook_edit_churn_thresholds <warn-var> <block-var>`,
  `_hook_edit_churn_cap <var>`, `_hook_edit_churn_number <var> <value>
  <default>`, `_hook_edit_churn_span <var> <minutes>`,
  `_hook_edit_churn_clear`, `_hook_counter_read`,
  `_hook_counter_increment`, `_hook_counter_reset`, `_hook_now` (current
  epoch), `_hook_write_atomic`
- child lifecycle: `_hook_child_working <agent-id>` succeeds while that child
  has a turn in progress in this session (a Claude child from its
  `SubagentStart` to its `SubagentStop`, even without a pane marker); missing,
  unreadable, or older team state, and a last start six hours old or more,
  read as not working
- target directory setup: `_hook_cd_to_target`
- extension loading: `_hook_source_agent`, `_hook_source_work`
- telemetry: `_hook_count ext:example:files 3` adds three to the current
  hook's [extension counters](docs/telemetry.md#extension-counters)
- final JSON emission: `_hook_finish`; `_hook_allow_permission` makes it
  answer a PermissionRequest with allow (unless the hook also blocked)

The per-session state directory is computed once at source time and refreshed
after hook JSON is read. A neutral `AGENTGUARD_SESSION_ID` wins when a launcher
supplies one. Managed Codex and Claude hooks prefer JSON `session_id` after
stdin is available, because nested launches (`codex exec` or `claude -p` from
a tool shell) inherit the outer session's ids, and Claude's hook command turns
the inherited id into `AGENTGUARD_SESSION_ID`. For any other runtime that
`AGENTGUARD_NAME` names, the JSON id comes after `AGENTGUARD_SESSION_ID` but
before the ids of other runtimes, which may be those of the agent that started
it. Grok and Muse still put their own `GROK_SESSION_ID` or `MUSE_SESSION_ID`
before the JSON id, which can name a subagent or side session. Without JSON,
Codex uses
`CODEX_THREAD_ID` or its parent process key; Grok uses `GROK_SESSION_ID`,
then its nearest `grok` ancestor key, then `grok-$PPID`; Muse uses
`MUSE_SESSION_ID`; and Claude uses `CLAUDE_CODE_CURRENT_SESSION_ID` or
`CLAUDE_CODE_SESSION_ID`. Any remaining hook uses
the pid of its nearest `muse` ancestor when that is the closest agent
process (covering id-less Muse), and otherwise falls back to `$$` (for
example id-less Claude or OpenCode).

Pi marks its children with `AI_AGENT=pi`, and its bash tool adds
`PI_SESSION_ID`, but it also passes on the ids of the agent it was started
from, and an agent started from Pi inherits the marker. So the marker makes a
process Pi's unless the nearest agent process is another agent that shows a
variable of its own or runs below a `pi` process. A process named `pi` without
the marker is never taken for Pi. A Pi hook uses the JSON `session_id` (an
unmanaged one only after `AGENTGUARD_SESSION_ID`), then `PI_SESSION_ID`, then
`pi-$PPID`, and never another agent's id. Known limits: where Pi's process has
another name (`node` on macOS), a Pi started from Codex, Grok, or Muse can be
attributed to that agent, and Grok started as `agent` from Pi is attributed to
Pi.

The state root itself is per-user, never a shared, predictable `/tmp`
directory: an absolute `$XDG_RUNTIME_DIR/agentguard/hook-state` when available
(a per-user directory the system clears on logout), falling back to an absolute
`$XDG_STATE_HOME`, then `~/.local/state`, and finally a uid-scoped tmp path only
when neither an absolute XDG root nor `HOME` is available. Relative XDG roots
are ignored as required by the XDG base-directory contract.

A tier is used only when the hook can actually write it. A sandboxed agent can
deny writes to a tier that exists and passes `test -w` (Grok's Landlock
`workspace` profile denies `$XDG_RUNTIME_DIR` while hooks still see it set), so
each hook probes with a real zero-byte append and takes the first tier that
accepts it, in the fixed order above. The sandbox is fixed for a session's
lifetime, so all of a session's hooks agree on the tier, and an unsandboxed
session keeps the runtime tier as before. SessionStart prunes the session
directories with nothing written for `AGENTGUARD_STATE_PRUNE_DAYS` (default 30;
`0` disables pruning), up to 100 per start and in every tier, because the
runtime directory of an account that lingers is never cleared. A tier that is a
link or belongs to another user is left alone. SessionEnd removes nothing,
because resumed sessions reuse their key and expect their markers.

An agent's tool shell cannot always tell its own session from the ids it
inherited. So the hook that runs before a command leaves a note with its session
in `~/.local/state/agentguard/hook-state-asks/`, for `agentguard-churn-bypass` and
`agentguard-telemetry ... current` to read. Codex leaves one for these two commands,
and for every command where it sees that it runs inside another kind of agent. Any
other agent that runs inside Codex leaves one for every command, and so do Muse, Grok, and
unknown runtimes while a Codex note is there, because they may not see where they
run. It is a small file for each agent, which its next command there removes or
replaces, and it counts for a day. Where the notes prove nothing, the ids and the
process tree decide.

Launchers should set `AGENTGUARD_NAME` with `AGENTGUARD_SESSION_ID` when they know
the concrete agent. `AGENTGUARD_SESSION_ID` alone falls back to the generic
`agent` identity.

## Adding an Agent

To add a new managed agent runtime:

- add a canonical, policy-free native fragment or runtime adapter under
  `share/agentguard/integrations/`
- make every managed hook command set `AGENTGUARD_NAME=<agent>` and
  `AGENTGUARD_SESSION_ID=<stable-id-or-empty>`
- map the agent's hook payload schema into the shared `agent-hook-*` scripts
  instead of adding policy directly to the agent config
- add `-<agent>` extension scripts only for behavior that is truly
  runtime-specific
- set `AGENTGUARD_STOP_BLOCK_ENDS_TURN=1` for `agent-hook-stop` when the agent
  logs a Stop hook's exit 2 and ends the turn anyway
- update `detect.sh` only when the runtime exposes reliable process or
  environment signals
- add tests that verify native event mapping, hook environment injection,
  session identity, payload parsing, and referenced hook executables
- if the agent supports skills or extensions, update the gstack registration
  helper or document why it is unsupported

## Base Hook Policy

- `agent-hook-pre-bash` and `agent-hook-post-bash` allow a Codex code-mode
  `exec` program without the shell parse or extensions, because each command
  or patch it runs is hooked as its own call. Codex runs no hook for
  `write_stdin`, in code mode or out, so a program that mentions it keeps the
  shell parse; a top-level `write_stdin` call stays unhooked (see
  `share/agentguard/integrations/codex/README.md`).

- `agent-hook-pre-bash` blocks a recursive `rm` on `/`, `~`, `$HOME`, what is
  above it, `.`, `..`, their `/*` globs, and the folders under
  [Recursive `rm`](#recursive-rm); any other `rm` passes without a word. It also
  blocks `grep -r`/`-R`/`--recursive` (use
  `rg`; a `-r` inside a substitution belongs to the command it runs),
  tree-walking `find` (use `fd`), raw `git absorb` (use
  `git absorb-and-rebase`), `sudo`/`doas`, `git reset --hard`,
  `git clean -f`, `git push --force`/`-f`/`+refspec` (`--force-with-lease`
  stays allowed), `git push --mirror`, `git push --prune`,
  interactive TTY commands (editors, `man`/`info`, `top`-style monitors,
  debuggers, `watch`; `vim`/`vi`/`view`/`nvim` are exempt with a batch
  flag such as `-es` or `--headless`; `nvim` also supports the explicit
  `--server VALUE --remote-expr VALUE` client form, and `gdb` supports
  `-batch`/`--batch` and `-batch-silent`/`--batch-silent`. Values and operands
  that merely spell these flags do not select those modes. `man` is exempt
  with an explicit `cat` pager
  such as `man -P cat`, `man --pager=cat`, or `MANPAGER=cat man`). A literal
  command-prefix `PAGER=cat` also works when `MANPAGER` does not override it;
  other pagers, nonempty `MANOPT`, and unsupported modes stay blocked.
  It also blocks `kill` targeting PID `1`, `0`, or `-1`,
  `chmod 777`, Git or Sapling commit-authoring commands inside command
  substitutions, and the protected bare-Git scans described above. It warns on
  `kill -9`/SIGKILL, `killall`, `pkill`, and world-writable `chmod` modes. On
  `git commit` it reminds agents to keep private details out of a public
  repository.
  It warns, never blocks, on a foreground `sleep` totalling 60 seconds or more
  (GNU operands such as `300`, `5m`, `1h`, or `1.5m`, summed), pointing at
  `wait-until` or the runtime's background execution: a fixed sleep holds the
  whole agent turn, and polling the agent's own background-task output is
  pointless when the host notifies on completion. A sleep backgrounded with
  `&` (alone or in a backgrounded list or pipeline), a tool call the host runs
  in the background (Claude Code `run_in_background`, Grok
  `is_background` or its `monitor` tool), and `sleep` text
  inside quotes, heredocs, or `echo` stay
  silent. The check is pure Bash string work on the fast path; the background
  flag costs one `jq` call, and only after a long sleep has matched.
  Background detection is a deliberate heuristic with known misses in both
  directions (for example, `timeout 30 sleep 300` still warns), acceptable
  because it only gates advice. `wait-until --cmd`
  payloads get the same guards as `bash -c` payloads, since `wait-until` runs
  them with `bash -c`. It warns when `git pr-watch --wait` is launched
  detached (`&`, nohup, setsid, disown), and on Claude Code when it runs in
  the foreground without `run_in_background`, because either way nobody
  receives the watcher's result; `AGENTGUARD_WATCH_BLOCK=1` blocks instead.
  It also warns when a pipe or a later command hides the exit status of
  `git pr-watch --wait`, as in `git pr-watch --wait 12; echo done`, or that of a
  `git pr-land` or `git pr-land-stack` in the background; in the foreground,
  where their output is seen, only a pipe such as `git pr-land 12 | tail`
  gets a note
  (see [watch obligations](docs/watch-protocol.md)).

- <a id="printed-credentials"></a>`agent-hook-pre-bash` also refuses a command that would print a credential,
  because whatever a command prints stays in transcripts and logs. It covers
  `env`, `set`, `printenv`, `export -p`, `declare -x`, and `echo "$NAME"` while an
  exported variable holds a value in a known token format; `/proc/PID/environ`, `ps` with the
  environment (`ps e`), and `tmux show-environment`; and the GitHub CLI's token
  (`gh auth token`, `gh auth status --show-token`, `hosts.yml` and token files
  in `~/.config/gh`). The hook sends an invented credential through the rest of
  the pipeline, so filters that drop it are fine: `env | cut -d= -f1`,
  `env | grep '^PATH='`, `gh auth token | wc -c`. Output captured in `$(...)` or
  piped into a program the hook does not know is allowed too. This prevents
  accidents only: a program that reads the environment itself, or a shell on
  another host, is not covered. The refusal names variables, never values. A
  command over 256 KiB whose text looks like one of these is refused unread. When
  a program that the check needs cannot start or is killed, the hook refuses the
  command and says so.

- `agent-hook-pre-search` dispatches file-search tool calls to agent-specific
  extensions and enforces nothing itself. `agent-hook-pre-search-muse` blocks
  Muse file searches that do not follow symlinks; uninspectable payloads fail
  open.

- `agent-hook-post-bash` scans command stdout for high-confidence credential
  patterns. After a successful `git push` or `gh pr create`, `ready`, `reopen`,
  or `update-branch`, or output showing a push summary or a new pull-request
  URL (pushes run through a script or terminal multiplexer), it reminds once
  per prompt that the pull request is not done until its checks pass on the
  pushed commit. `git pr-open`, `git pr-submit`, `git pr-restack`, and
  `git pr-sync-stack` count as pushes too, and so do pull-request URLs from any
  GitHub host. When `git pr-watch` is installed, creating a pull request
  records it as a watch obligation for the session, a later push or
  `gh pr ready|reopen|update-branch` re-arms it, a successful `gh pr close`
  or `gh pr merge` (with a merge method, without `--auto`) naming it
  forgets it (a reopen revives it; see the watch protocol's gaps), a re-arm
  that the same command line then merges or closes by the same URL or `-R`
  and number is not made when the exit status proves that merge or close
  (when it does not, the re-arm stays and the reminder adds a one-shot
  `git pr-watch <url>` check), and the reminder recommends
  `git pr-watch --wait <pull requests>`; with nothing recorded, the general
  reminder recommends `git pr-watch --wait <pr>` too, falling back to
  `gh pr checks --watch` only without `git pr-watch`
  (`AGENTGUARD_PR_WATCH_HINT` replaces that advice everywhere;
  `AGENTGUARD_WATCH=0` turns obligations off). `AGENTGUARD_PR_WATCH_UNCHECKED`
  was removed and is now ignored: git-tools' `git pr-watch` detects
  repositories without CI itself. Hook extensions that unwrap commands run
  the same pass through `_hook_gh_watch_pass`. See
  [`docs/watch-protocol.md`](docs/watch-protocol.md). Output extraction is
  centralized so agent-specific payload names do not leak into the base hook:
  it reads Claude-style output objects, Codex's combined output string, and
  Muse's JSON output envelope (unwrapped only when the detected runtime is
  Muse, whose `exit_code`, or without one a `failed` or `timed_out`
  `terminal_status`, also decides whether the command failed).
  Agents often rewrite files through the shell instead of their edit tools,
  which skips post-edit's lint, so after a command that did not report
  failure post-bash also lints (never formats) files it rewrote in place:
  `sed -i` (GNU and BSD forms), `perl -i`, and Python source run by the
  command that opens a literal path for writing or calls `write_text` /
  `write_bytes` on one. Findings reach the agent as they do from post-edit,
  under the same `AGENTGUARD_POST_EDIT_LINT` switch and
  `AGENTGUARD_POST_EDIT_LINT_TIMEOUT` budget. Only literal paths count
  (relative ones resolve through top-level `cd`s; Python source lines
  longer than 4096 characters are not scanned), only existing regular
  files that are not temp scratch (as for post-edit, below), at most 10 per
  command;
  detection stops after 3 s and keeps what it found. To recognize one more
  Python launcher, set `AGENTGUARD_EXTRA_PYTHON` in the hook environment
  to its exact executable basename (for example, `project-py`). A builtin
  check skips commands that mention none of the supported tools.

- `agent-hook-pre-edit` parses edited paths, blocks edits to secret and
  credential files (such as `.env`, SSH keys, `*.pem`, `credentials`, and
  `.netrc`), warns or blocks repeated edits to the same file within the churn
  window unless bypassed (`agentguard-churn-bypass on`, or
  `AGENTGUARD_EDIT_CHURN_BYPASS` in the hook environment), and leaves
  room for environment-specific generated-file or readonly-file guards.

- `agent-hook-post-edit` formats changed files through
  `sley hook format --stdin`, one batch per directory so repo detection
  matches the old per-file path. It then lints every edited file with
  `sley hook lint --stdin`, the same checks the commit gate runs, and returns
  findings as agent context, so a lint or schema error surfaces at edit time,
  including in generated or untracked files no commit checks. Lint covers
  whole files, so findings can predate the edit. Temp scratch is neither
  formatted nor linted: files under `/tmp`, `/var/tmp`, or `$TMPDIR` (and
  their macOS `/private` forms) that are not inside a Git, Sapling,
  Mercurial, or Jujutsu checkout there, where agents keep PR bodies and
  throwaway probes. A checkout under a temp directory is still checked, a
  path with a `..` segment is never scratch, and a temp directory that
  contains `$HOME` is ignored. Commit readiness and
  verification stay with the native commit hooks.
  **Edit-time lint is on by default.** It adds a lint run to every edit
  (about 0.2 s per batch, more for large shell scripts, where shellcheck
  dominates); set `AGENTGUARD_POST_EDIT_LINT=0` in the
  hook/launcher environment to turn it off for all file types. Formatting still
  runs, and the commit gate still lints. Lint past
  `AGENTGUARD_POST_EDIT_LINT_TIMEOUT` seconds per edit (default 20, `0` for
  no limit) is stopped, TERM then KILL to the linter's process group, so lint
  cannot run the hook into the host's 60 s hook timeout (formatting has no
  budget). Like the churn knobs, an `export` in an agent tool shell cannot
  reach hook processes.

- `agent-hook-pre-mcp` guards MCP calls: it blocks a server after three
  consecutive failures and warns on exact `search_files` leaf-tool calls without
  a path filter. An extension can add advice about other tools. The circuit breaker is
  half-open: 60 seconds after the last failure or probe, the next call goes
  through as a probe. The counter is per server and shared by every agent in
  the session. The block message says when that retry is allowed and quotes
  the last failing tool and the start of its error, since the blocked agent
  may never have seen it and repeated failures are often bad arguments
  rather than a down server. The expensive-call warnings are skipped for a
  blocked call.

- `agent-hook-post-mcp` tracks MCP failure streaks for that circuit breaker:
  a success resets it, a failure (including a failed probe) counts, records
  the tool and error, and restarts the cooldown.

- `agent-hook-session-start` detects repo type in `sl`, `git`, then `jj` order,
  reports uncommitted changes, warns on high disk usage, and injects Hive Memory
  startup context when `hm` is installed and configured. Outside helper calls
  such as Hive Memory backend jobs, it also clears the session's edit-churn
  bypass marker and churn counts.

- `agent-hook-context` gives Grok the context of the two hooks above and
  `agent-hook-prompt-submit` after the next tool call, because Grok reads none
  when a session starts or a prompt is sent.

- `agent-hook-session-end` parses session metadata for agent-specific naming or
  sync extensions.

- `agent-hook-compact` handles PreCompact: it tells Hive Memory the host is
  about to drop earlier context (see delivery tracking below) and clears the
  session's edit-churn counts, which no longer describe what the model sees.
  A subagent's compaction keeps its parent's counts.

- `agent-hook-playbooks` gives a Claude Code agent back the playbooks that a
  compaction removed from its context: the current text of the instruction files
  that its commands had printed before. It does nothing until
  `~/.config/agentguard/playbooks.conf` names their folder or a published
  agent-rules-sync playbook manifest; see
  `agent-hook-playbooks(1)`.

- `agent-hook-permission-request` (PermissionRequest) does nothing, not even
  an audit record, unless `AGENTGUARD_PERMISSION_REQUEST_ALLOW=1` is set in
  the hook/launcher environment. Then, in a Claude Code `bypassPermissions`
  session, it allows any Bash or Monitor prompt, such as one for an `rm`
  whose target Claude cannot rule out, which headless and nested sessions
  would otherwise deny. `agent-hook-pre-bash` still blocks the destructive
  `rm` targets listed under Default Policy (see agent-hook-pre-bash(1)).
  See `agent-hook-permission-request(1)` and
  `agent-hook-permission-request-claude(1)`.

- `agent-hook-prompt-submit` lets `hm hook prompt-submit` handle memory-intent
  reminders and context refresh decisions, then resets prompt-cycle state used
  by once-per-prompt guidance. The hook passes prompt text and path facts; it
  does not decide what should be written.

- `agent-hook-stop` asks Hive Memory for a pending-memory reminder and tells it
  whether this agent sees one at the end of a turn (only Claude Code does; the
  others get it with their next prompt), runs its
  extensions, checks the session's watch obligations (once per prompt, a
  stderr reminder naming recorded pull requests with no live watcher and no
  green, merged, or closed result from a check after their last push or
  submit; with
  `AGENTGUARD_WATCH_BLOCK=1` on Claude Code, one block per push, submit, or
  watcher exit instead, a stall exit never re-arming it; a session that
  recorded nothing pays only a directory test), and plays a terminal
  notification for the first Stop after a
  valid prompt that ends the foreground turn. When an ended session is resumed,
  Stop still asks for what it pushed within the last day; older pushes without a
  result are named once at the start instead. Two windows on one session count
  as a resume, too: once the second is open, the first is not asked for those
  older pushes either. A Stop an extension blocks to
  keep the agent working stays silent, so the Stop that later ends the turn
  rings although the host flags it as a continuation; other re-entrant and
  repeated callbacks stay silent until another valid prompt re-arms the shared
  AgentGuard state. A block ends the turn anyway on Codex and on hosts that set
  `AGENTGUARD_STOP_BLOCK_ENDS_TURN=1` (the OpenCode adapter does, and the Pi
  adapter once a turn was continued 10 times), so that Stop
  rings, and so does a Stop that dies first (a crashed extension or a host
  timeout's HUP or TERM) without a block. A SIGKILL timeout (OpenCode's)
  cannot ring. Codex Stop continuations are currently suppressed because
  affected Codex releases persist their synthetic messages with replay-invalid
  item IDs; prompt-submit still surfaces memory reminders before Stop. Grok
  Stop always emits empty JSON because Grok treats Stop context as
  keep-working feedback; an extension block still exits with status 2.
  When the host supplies a session and turn identity, completion notifications
  admit only the current foreground turn. Child/background prompts cannot
  rearm the parent's notification, and delayed Stops cannot consume a newer
  turn's bell. Prompt rearming and Stop publication share a bounded lock;
  a successful rearm finishes after the previous publisher. A timed-out or
  failed rearm suppresses subsequent claims until a later successful prompt;
  it cannot retract a notification already admitted and in flight. Legacy hosts
  without turn identities keep their existing prompt-cycle behavior.

  Tagged lifecycle notifications use Python 3's kernel file lock; Python 3 is
  required on hosts supplying turn identities. Without it those notifications
  fail silent. Kernel locks release after the final synchronous publisher exits,
  including forced termination; the private `attention-lock` file stays in place
  and must not be removed while the session is active.

  `agent-hook-notification` plays notifications for host attention events such
  as permission requests, marking the pane `waiting` until the agent moves on,
  and leaves Claude's recurring `idle_prompt` silent unless the turn's Stop did
  not ring (see the attention kinds above). The Stop bell marks the pane
  `done`.

[Hive Memory](https://github.com/cgraf78/hive-memory) integration is
deliberately centralized behind `hm hook <event>`.
The shell hooks pass only event facts: agent id, session id, and the best
available active path. Store affinity, project resolution, context freshness,
and refresh policy live in `hm`, so agent-specific or local extension files
do not need to duplicate memory policy. Clearing a pending-memory reminder
needs one more piece that AgentGuard does not ship: a launcher or wrapper that
exports `HIVE_MEMORY_AGENT_ID` and `HIVE_MEMORY_SESSION_ID` into the agent's
tool shell, matching the agent name and session key the hooks pass to
`hm hook`. With them, `hm remember` and `hm note` write receipts that clear the
reminder after the next successful tool event. Without them, the memory is
still written, but one reminder follows all the same.
When an agent session is launched from `$HOME`, AgentGuard treats that as "no
active project" rather than passing home as a project hint. Explicit file paths
under `$HOME` still pass through, so one long-lived session can work across many
projects without collapsing context onto the home directory itself.
`hm` gets the prompt as a command-line argument. When a prompt is too long for
that (128 KiB on Linux), the hook passes its beginning and its end.

For Claude Code, Codex, Grok, Muse, and Pi, AgentGuard also turns on Hive Memory
delivery tracking (`hm hook ... --delivery`). `hm` then skips memories the
model can still see, for example when a session moves back to a project it
already received context for. This is safe only because every way these hosts
lose context is reported:

- `agent-hook-compact` (PreCompact: Claude Code, Codex, Grok, Muse, and Pi) and
  SessionStart with `source` `compact`, `clear`, or `resume` start a new
  context epoch, and SessionStart re-injects. Muse compaction keeps
  session-start context and Muse prompt context never outlives its turn,
  so Muse keeps its epoch there.
- A reset that fails leaves a marker so the next prompt resets first. So does
  context that waited for a Grok tool call until the next prompt replaced it.
- AgentGuard passes each host's context lifetime (Muse drops prompt context
  every turn) and size limit (Claude and Grok show at most 10,000 characters of
  hook context; Codex previews context above 2,500 approximate tokens; Muse drops
  hook output over 16 KB; Pi has no limit). Codex's default threshold uses UTF-8 bytes divided
  by four, rounded up. Its complete tracked context is budgeted below 9,500 bytes,
  leaving 500 bytes of headroom, including any context before Hive Memory.
  Codex still preserves oversized output in its full saved artifact; the
  preview alone does not count as full memory delivery.
- At session start, memory is requested after every extension has run, so
  their text is part of the context already present.
- The size budget is exact: the host limit minus context already present,
  counted in the host's units (JSON-escaped response bytes on Muse), minus
  the tail recorded for that event. A tail is recorded only when context
  added after the memory block actually pushed a response over the limit; the
  last such overflow replaces it, capped at half the limit unless two
  overflows were consecutive. Compaction, clear, or resume forgets it, and
  so does a Muse project-change block.
- When less than 2 KB would be left, or after three overflows (counted until
  the next compaction, clear, or resume), the hook runs untracked, which
  behaves exactly as without tracking. A session start whose other context
  already took the room skips memory instead and leaves a reset pending. A
  rewritten context whose tail cannot be measured counts as three overflows.
- `hm` counts a memory as delivered once it emits it within that limit.
  When the host will not show it after all, AgentGuard leaves a reset pending
  so the next prompt re-sends: `_hook_finish` drops memory context that would
  exceed the limit and records the overflowing tail. A failed tracked `hm`
  call, a response the hook could not write, a prompt it blocks, or a hook
  that the host stops with a signal at its time limit get the same treatment.
  A blocked or stopped Muse prompt is the exception: Muse prompt context never counts as
  delivered, so it has nothing to re-send. A pending reset is cleared once a
  tracked response re-sent memory context under it (even a header-only block
  when everything is already visible).
- Accepted gap: when another plugin's hook blocks the prompt, or the host
  kills the hook outright (SIGKILL, as the Pi adapter does at its time limit),
  those memories wait for the next reset (compaction, clear, resume).
  Untracked prompt recall has the same gap.

Subagents, nested Muse sessions (Muse keys hook state by the inherited
launcher id, so a nested run shares its parent's key; nested Codex and Claude
runs get their own), other runtimes, and `AGENTGUARD_HIVE_MEMORY_DELIVERY=0`
stay untracked. So does an
`hm` that predates the flags; AgentGuard falls back automatically.

A Claude-specific extension auto-names untitled sessions.

## Script Notes

`wait-until` polls exactly one condition and returns as soon as it holds:

```text
wait-until [--timeout SECS] [--interval SECS] --file PATH
wait-until [...] --pattern REGEX --in FILE   # FILE may appear later
wait-until [...] --pid PID                   # process has exited
wait-until [...] --cmd 'COMMAND'             # bash -c COMMAND exits 0
```

`--timeout` defaults to 90 seconds, under Claude Code's default 120-second Bash
tool timeout, and `--interval` to 2. Longer waits need an explicit `--timeout`
and should run as a background tool call (`run_in_background`) so the agent's
tool timeout cannot kill them first. It exits 0 when the condition holds, 124
on timeout with a one-line diagnostic of the last observed state, and 2 on
usage errors. Each `--cmd` probe runs in its own process group, which is
stopped (TERM, then KILL after a short grace period) when the probe finishes or
its budget expires, so a hung probe cannot outlive the deadline by more than
that; a probe started at the deadline still gets two seconds to finish. `--pid`
decides existence from `kill -0` and its error (no such process versus not
permitted), so a hidepid `/proc` or a missing `ps` cannot hide an exit, and
spots zombies through `/proc` on Linux or `ps` elsewhere; it never reports an
exit it cannot confirm. Older Bash (macOS `/bin/bash` 3.2) measures the
deadline in whole seconds and can end up to a second early.

`claude-session-name` is a PATH-visible helper used by
`agent-hook-session-end-claude`. The agent it asks for a name runs without its
built-in tools, hooks, plugins, MCP servers, and Hive Memory. A session gets no
name from the hook when nobody would look for it by name: a headless run
(`claude -p`) without a terminal, or a session started in a temp folder. The
command can also name older transcripts in batch, those included:

```text
claude-session-name <transcript_path>
```

## License

MIT. See [`LICENSE`](LICENSE).
