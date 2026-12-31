# AI Agent Hooks

`agentguard` owns shared helper code for `agent-hook-*` scripts. `shdeps`
installs the executable files in `bin/` as PATH-visible symlinks.
The hooks are agent-agnostic and work with Claude Code, Codex, Grok, Muse,
OpenCode, or another tool that follows the same hook protocol.
Muse validates hook output strictly, so it receives the Codex-style
`hookSpecificOutput.additionalContext` shape with no legacy `context` field
and no `suppressOutput` (see `_hook_strict_output_agent`).

## Public API

- `agentguard.sh` is the sourceable detection API for scripts outside the hook
  runtime. It exposes `agentguard_is_session`, `agentguard_agent_name`, and
  `agentguard_session_id`.
- `agentguard-classify-command` is the supported command-line API for non-hook
  consumers that need AgentGuard's command classifier output as structured JSON.
- `claude-session-name` is a PATH-visible helper used by
  `agent-hook-session-end-claude` to name Claude transcript sessions.
- `wait-until` is a PATH-visible, dependency-free command that waits for one
  concrete condition with a bounded deadline; `agent-hook-pre-bash` suggests
  it for long foreground sleeps and guards its `--cmd` payloads like
  `bash -c`.
- `agentguard-churn-bypass` is the PATH-visible mid-session API for the
  edit-churn guard: `on`/`off` manage a session-scoped bypass marker the
  agent itself can write (a tool-shell `export` cannot reach hook
  processes), and `status` reports bypass state and churn counts in the
  window.
- `hook-helpers.sh` is the hook-runtime API for `agent-hook-*` entry points and
  sourced extensions.
  Sourced extensions can read `AGENTGUARD_CMD_TRIMMED`,
  `AGENTGUARD_CMD_LINE1`, `AGENTGUARD_EDIT_FILES`, and
  `AGENTGUARD_EDIT_FILE` after the matching parser helper runs.
- `telemetry.sh` owns the audit-telemetry storage contract (root resolution,
  knobs, clock). `hook-helpers.sh` sources it and installs an `EXIT` trap
  in every `agent-hook-*` executable that writes one record per invocation;
  `agentguard-telemetry` sources it to read records. `telemetry-store.sh`
  keeps the store bounded (retention, size cap, keep-free, maintenance lock);
  only `agentguard-telemetry` and `agent-hook-telemetry`'s background
  maintenance job source it, so hooks never parse it on their hot path.
  `telemetry-due.sh` owns the due file that decides when that job runs;
  `agent-hook-telemetry` sources it only for a session start or turn end,
  and checks it with builtins before forking.
  `hook-record.sh` is the record writer; the `EXIT` trap sources it only
  when telemetry is enabled. `telemetry-trim.jq` holds the size bounds (field
  trim and payload cap) the writer applies to a large event record, and
  `telemetry-error-tail.jq` the `error_tail` of a hook record whose guard
  failed; the writer reads each only for such a record.
  `telemetry-redact.sed` replaces credentials in a record's text; it runs only
  when the writer's literal check finds a credential prefix. The layout and
  schema are documented in `docs/telemetry.md`.
- `hook-hive-memory.sh` (the `hm` exchange and delivery tracking) and
  `hook-timeout.sh` (`_hook_timeout_prefix`, `_hook_trap_signals`,
  `_hook_phase_rename`) are loaded on first use through
  `_hook_load_hive_memory` and `_hook_load_timeout`; their entry points in
  `hook-helpers.sh` are stubs that load the module and call again. Bash parses
  a whole file on every source, so code most hook calls never run stays out
  of `hook-helpers.sh`. `hook-grep-mask.sh` (the `grep -r` guard's
  second look, which can only lift a stop) is likewise loaded by
  `agent-hook-pre-bash` only when a grep already looks recursive and has a form
  that the plain scan can misread; a module that fails to load blocks the call
  as an internal error. The same holds for `guard-recursive-rm.sh`, which judges
  the folders of a recursive `rm` and loads for an `rm` with something like that
  option, and for
  `guard-credential-print.sh`, which refuses commands that would print a
  credential; it loads for a command that names a place holding some, and
  reads its pipelines with `shell-pipelines.awk`. Extensions may call the stubbed
  entry points (`_hook_hm_session_start`, `_hook_hm_prompt_submit`,
  `_hook_hm_context_reset`, `_hook_hm_project_hint`, `_hook_timeout_prefix`,
  `_hook_trap_signals`, and `_hook_phase_rename`) and the Hive Memory helpers
  that stay in
  `hook-helpers.sh` (`_hook_hm_tool_complete`, `_hook_hm_tool_status`,
  `_hook_hm_prompt_text`, `_hook_hm_stop`). Every other function in these
  modules and in `hook-record.sh` (for example `_hook_hm_delivery_policy`,
  `_hook_hm_track`, `_hook_telemetry_key`) is internal and undefined until
  its module loads, and a load replaces any same-named function an
  extension defined before it, so extensions cannot override module
  functions.
- `hook-edit-lint.sh` (edit-time lint: `_hook_edit_group_dirs`,
  `_hook_edit_is_scratch`, `_hook_edit_lint_dir`, and its time budget) and
  `hook-shell-edit.sh` (`_hook_shell_edit_files`, which finds files a shell
  command rewrote in place) are internal modules loaded through
  `_hook_load_edit_lint` and `_hook_load_shell_edit` (which loads the lint
  module first). Post-edit loads the lint module for every edit;
  post-bash loads both only after a builtin match on the command text, so
  ordinary commands parse neither. `_hook_edit_lint_enabled` (the
  `AGENTGUARD_POST_EDIT_LINT` switch) and `_hook_shell_edit_prefilter` (that
  builtin match) stay in `hook-helpers.sh` so hooks check them before loading
  anything.
- `guard-limit.sh` (`_hook_limit_time`, which refuses the call when a guard is
  not done in time, and `_hook_limit_after`, which ends a hook after a call that
  is not) is internal to the
  `guard-*.sh` files and the `agent-hook-post-*` hooks. An extension of such a hook
  can set `_HOOK_LIMIT_MISSING` to a sentence that says which of its own steps did
  not happen when the limit ends it; the message then has that sentence.
- `runners.sh` (`_agentguard_is_runner`, which reads the user's list of
  commands that run other commands) is internal to
  `hook-command-classifier.sh` and `guard-bash.sh`.
- `hidden-status.sh` (advice about a pipe or a later command that hides the exit
  status of a watcher or a merge) is loaded lazily through
  `_hook_load_hidden_status`. Extensions add their own tools and wrappers to it;
  see `docs/watch-protocol.md`.
- `hook-playbooks.sh` (notes which playbooks an agent opened, and gives them back
  after a compaction) is internal and loaded through `_hook_load_playbooks`, only
  when a command's output shows a playbook or a compaction has ended, and only
  where the user turned it on (`_hook_playbooks_on`). A failure in it is
  silent. It works for Claude Code alone; before another host
  gets it, show that this host passes a second start answer on in full.
- `watch.sh` (the watch-obligation engine) and `watch-github.sh` (its
  pull-request vocabulary) are loaded lazily through `_hook_load_watch` and
  `_hook_load_watch_github`. Extensions use their documented helpers to record,
  re-arm, and forget work a watcher should follow; `docs/watch-protocol.md`
  documents the layout and rules.
- `detect.sh` is internal to those public entry points.
- Native hook fragments and runtime adapters are public assets under
  `share/agentguard/integrations/`. Consumers own activation and configuration
  merging; AgentGuard owns the reusable runtime protocol mapping.
- `agent-hook-pre-edit` warns after `AGENTGUARD_EDIT_CHURN_WARN` edits to a
  file and blocks after `AGENTGUARD_EDIT_CHURN_BLOCK` edits, counting only
  edits from the last `AGENTGUARD_EDIT_CHURN_WINDOW_MIN` minutes. Defaults are
  `5`, `10`, and `30`; a value that is not a positive whole number uses the
  default, and values above `999999` are capped there. Session start and
  `agent-hook-compact` clear the counts, except in Hive Memory backend jobs,
  which share their parent's session. Run
  `agentguard-churn-bypass on` for a deliberate mid-session edit
  pass, or set `AGENTGUARD_EDIT_CHURN_BYPASS=1` in the hook/launcher
  environment for a launch-time bypass. Edits made under either bypass are
  not recorded.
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
  restages tracked files only.
  Put the same settings in `~/.config/agentguard/protected-git.conf` (or under
  an absolute `XDG_CONFIG_HOME`) to cover agents that start without your shell
  environment. It holds `NAME=value` lines, where a leading `~/` means your
  home directory and nothing else is expanded. The environment wins as a whole
  when it sets `AGENTGUARD_PROTECTED_BARE_GIT_DIR`, and no other AgentGuard
  setting is read from the file.

Use shdeps to locate sourceable files instead of reconstructing install paths:

```bash
. "$(shdeps dep-file cgraf78/agentguard lib/agentguard/agentguard.sh)"
```

The three functions deliberately separate detection from policy:

- `agentguard_is_session` returns success when an agent runtime is present.
- `agentguard_agent_name` prints the explicit or detected runtime name, or
  `unknown`.
- `agentguard_session_id [fallback_namespace]` prints the neutral override or
  best runtime session id. Runtimes without a native id use a namespaced
  parent-process fallback. The optional namespace lets a caller label only a
  generic fallback without reimplementing runtime precedence; native ids and
  Codex, Claude, Grok, Muse, or Pi fallbacks remain runtime-owned. With neither a
  detected runtime nor a caller namespace, an ordinary human shell returns
  status 1 without output.

Non-hook callers should consume these functions instead of independently
interpreting runtime environment variables. Hook entry points can also inspect
their JSON payload, so their richer session-state precedence remains in
`hook-helpers.sh`.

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
- `cgraf78/sley` is a hard runtime dependency for hooks that format files.
  `agent-hook-post-edit` invokes the PATH-visible `sley hook format --stdin`
  batch CLI (falling back to `sley hook format-file` per file on older
  sley installs without the batch entry), then `sley hook lint --stdin` on
  every edited file except temp scratch (see `_hook_edit_is_scratch` in
  `hook-edit-lint.sh`), the same checks the commit gate runs, and returns findings
  as agent context (`AGENTGUARD_POST_EDIT_LINT=0` turns that lint off;
  `AGENTGUARD_POST_EDIT_LINT_TIMEOUT` caps it per edit, default 20 s, after
  which the linter's process group is stopped and the agent is told lint was
  stopped).
  Commit readiness belongs in native VCS hooks so human and agent workflows
  share one path; edit-time lint only reports earlier, and also covers files
  that no commit checks.

Optional integrations are detected at runtime: `hm` enables Hive Memory hook
context when its config is available through `HIVE_MEMORY_CONFIG`, an absolute
`XDG_CONFIG_HOME`, or `~/.config`; `sl`, `git`, and `jj` enable repository
status context; `term-notify-sound` plays terminal notifications for attention
events, including a failed turn reported as `StopFailure`; `term-pane-mark`
marks the agent's tmux pane busy from a submitted prompt until the turn ends.
Only the pane terminal's foreground agent can change the mark, so agents it
launches cannot clear it early. Both commands come from
[tmux-tools](https://github.com/cgraf78/tmux-tools), but child lifecycle
tracking and bells do not require the pane marker or audit logging.
Herdr retains its native agent indicators.

Hive Memory's backend CLI jobs set `HIVE_MEMORY_HOOK_ACTIVE=1`, and so does
`claude-session-name` for the agent it asks. For every agent type, these helper
calls get no memories and no memory reminders, and they neither ring nor change
terminal attention, even when they inherit the user's pane or session ID. They
also leave the parent session's startup state intact. Safety guards, telemetry,
and extensions still run where the call loads hooks at all (the one that names a
session normally does not); ordinary interactive agents and their child
notifications retain their usual behavior when the marker is unset or differs
from `1`.

Notifications pass tmux-tools the kind of attention: `done` for a ringing Stop
and unclassified notifications, `waiting` for permission prompts and questions
(Notification `permission_prompt`, `elicitation_dialog` or
`elicitation_url_dialog`, Muse `question_prompt`, Codex and OpenCode
`PermissionRequest`), and
`blocked` for a root
`StopFailure` that wins the prompt cycle's bell. Waiting and blocked are
sticky: the session's `attention-sticky` flag (`<kind> <actor>`, the actor
being `root`, the routed child, `background` for an in-process background
session (a transcript-less Codex session, or a Muse side session whose
tool events name a session other than `MUSE_SESSION_ID` and that no
`SubagentStart` introduced), or `any` for a Claude notification that
names no agent) lets the raising actor's next tool or child end clear
`waiting`, and the next prompt, a
silent Stop, an interrupt, or session end clear both, always with a
conditional `term-pane-mark clear pending --if`. Claude's `idle_prompt` clears
`waiting` and rings only when it wins the claim a ringing Stop holds, or
once for a Stop that found that claim taken (a turn started without a
prompt). A permission request always rings and records its flag, even from a
turn the hooks did not see start. Every `PermissionRequest` wired to
`agent-hook-telemetry` (Claude, Codex, Muse) records
`<epoch> <actor> <tool>` in the session's `attention-request`, the tool
being `_HOOK_ATTENTION_TOOL_FP_JQ`'s fingerprint of its name and
`tool_input`. A Claude `permission_prompt` within
`_HOOK_ATTENTION_REQUEST_TTL` (60 s) of it takes that actor instead of
`any`, since Claude's notifications omit `agent_id`. A permission prompt
whose actor matches a fresh record, or a Codex `PermissionRequest` itself,
raises with that fingerprint in `attention-tool` (`<actor> <tool>`, which
every raise rewrites or drops), and the matching `PostToolUse` or
`PostToolUseFailure` of that actor clears `waiting`; a parallel sibling's
result does not. An MCP elicitation's raise records `<actor> elicitation`
there instead, and Claude's `elicitation_response` or `elicitation_complete`
Notification from that actor clears its `waiting` without ringing. Older
tmux-tools that reject `--kind` get the plain bell; a rejected `--if` only
drops the flag.

Busy marks use length-prefixed session/turn generation tokens when provided, preventing a late
Stop from clearing newer work. The same cached foreground/identity policy
protects prompt rearming and completion notifications. Tagged lifecycle hooks
serialize token publication, continuation markers, notification claims, and
notifier invocation; stale or malformed Stops fail silent. Older hosts retain
legacy prompt-cycle behavior. Foreground-terminal ownership remains required.
A detached shared Codex backend cannot claim an attached TUI's pane by process
ancestry; interactive `codex --no-daemon` retains the foreground hook contract.

The launcher trusts the fixed platform Bash, awk, and env paths and the
absolute Bash candidate files above. Termux uses its corresponding fixed
paths below `/data/data/com.termux/files/usr/bin`; other platforms use
`/bin/bash -p`, `/usr/bin/awk`, and `/usr/bin/env`. The selected fixed Bash
interpreter is the bootstrap trust anchor and must be a working Bash.
Candidate entry programs detect accidental non-Bash executables and
avoid a validate-then-reopen race, but cannot authenticate a deliberately
malicious file already installed at a trusted path. The `HOME` and `PATH`
variables cannot add candidate paths; normal PATH-visible hook dependencies
remain caller-trusted after bootstrap.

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
`support/secure-launcher.sh.template`; the resolver block is generated into all
launchers from `support/script-resolver.sh.template`. Run
`support/sync-hook-bootstrap` after changing either template. Its `--check`
mode rejects a stale or one-sided generated edit.

The resolver cannot be loaded from `lib/` or a PATH command because it locates
`lib/` itself, and launchers may use a minimal PATH.

The split between `_HOOK_SELF` and `_HOOK_BIN_DIR` is intentional: `_HOOK_SELF`
keeps extension discovery adjacent to the invoked symlink in `~/.local/bin`,
while `_HOOK_BIN_DIR` resolves through that symlink to load dependency libraries
(for a guard, to the copy).

Extension scripts are sourced, not executed:

- `-<agent>` files (for example `-claude`, `-codex`, `-grok`,
  `-muse`, or `-opencode`) are selected by appending the detected agent name to
  the hook's filename, so any runtime identity can have its own extension.
- `-work` files are environment-specific overlays.

A guard refuses the call when an extension is there but cannot be used, such as
a broken link, an empty file, or one that Bash cannot parse (after waiting up to
a second for an update to replace it); other hooks skip a broken link.

Neither kind sees a Codex code-mode `exec` call, except one whose program
mentions `write_stdin`: the shell hooks allow the others before extensions
run, while those take the normal path, extensions included, because Codex
runs no hook for `write_stdin` (see
`share/agentguard/integrations/codex/README.md`).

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
  `_hook_hm_tool_complete`, `_hook_hm_stop`, `_hook_hm_context_reset`; the
  delivery-tracking policy per runtime is internal to `hook-hive-memory.sh`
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
- extension loading: `_hook_source_agent`, `_hook_source_work`, both through
  `_hook_source_extension <file>`, which sources the file with no positional
  parameters inside its own `ext:<file name>` telemetry phase
- phase timings (docs/telemetry.md, "Phase timings"): `_hook_phase <name>`
  closes the open phase and opens `<name>`; `_hook_timed <name> <cmd...>` runs
  a command in phase `<name>`, then reopens the previous phase, keeping the
  command's status; `_hook_phase_rename <name>` renames the open phase (a
  lint run that hit its budget becomes `lint_timeout`). All are no-ops
  without Bash 5's `EPOCHREALTIME`.
- time budgets: `_hook_timeout_prefix <seconds> [<grace>]` sets
  `_HOOK_TIMEOUT_PREFIX` to a guard that stops the command's process group
  with status 124 (GNU `timeout`/`gtimeout`, else a Bash fallback);
  `<grace>` is the TERM-to-KILL delay, after which GNU timeout exits 137.
  GNU timeout sends that KILL only while its direct child lives, so a caller
  that must outlast a surviving helper KILLs the group itself
  (`_post_edit_lint_reap` in agent-hook-post-edit). The backend probe runs once per
  session and PATH (cached as `timeout-backend` in the session state dir).
  Record a budget that ran out with
  `_hook_telemetry_note _HOOK_TELEMETRY_TIMEOUTS <name>` (the record's
  `timeouts`).
- host signals: `_hook_trap_signals` (opt-in) records a TERM, INT, or HUP
  as outcome `killed` with `signal`; a hook that uses it should wait on long
  children with `cmd & wait $!`, since Bash runs a trap only after the
  foreground command returns. Hooks without it keep Bash's immediate exit
  trap, which the Stop hook relies on.
  Extensions may add their own phase keys with `_hook_timed`; prefix them
  `ext:` and keep to `[A-Za-z0-9._:-]` (other characters become `_`). A key
  an extension adds is charged instead of the extension's own `ext:` phase,
  so the extension's total is the sum of both.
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

## Policy Reference

The root [README](../../README.md) is the canonical policy reference for adding
agents and for base hook behavior. Keep this library README focused on
sourceable APIs and lifecycle details so hook policy does not drift across two
documents.

## Script Notes

`claude-session-name` is a PATH-visible helper used by
`agent-hook-session-end-claude`. The agent it asks for a name runs without its
built-in tools, hooks, plugins, MCP servers, and Hive Memory. A session gets no
name from the hook when nobody would look for it by name: a headless run
(`claude -p`) without a terminal, or a session started in a temp folder. The
command can also name older transcripts in batch, those included:

```text
claude-session-name <transcript_path>
```
