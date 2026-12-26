# Audit Telemetry

AgentGuard records an audit trail of what every agent session did: each
prompt, every tool call with its full input and output, each guard decision,
and session lifecycle events. Records are plain JSON files on local disk, kept
per session, readable with `jq`, `rg`, or the `agentguard-telemetry` command.

## Where the logs are

```text
${XDG_STATE_HOME:-~/.local/state}/agentguard/telemetry/
└── sessions/
    ├── .maintain.due               epoch second the next automatic maintenance pass is due
    ├── .maintain.log               what a pass deleted before its retention window ended
    ├── .maintain.lock/             present while a maintenance pass runs
    └── <agent>/                    claude, codex, grok, muse, opencode, pi, agent
        └── <session-key>/          the runtime's own session id (see below)
            ├── <epoch-us>-<pid>-telemetry.json   full event payload
            ├── <epoch-us>-<pid>-pre-bash.json    guard decision
            └── ...
```

`agentguard-telemetry dir` prints the root on the current machine. Set
`AGENTGUARD_TELEMETRY_DIR` to an absolute path to relocate it; an override is
exclusive, so the CLI then reads and prunes only that root. Without one, the
CLI merges the `XDG_STATE_HOME` and `~/.local/state` roots, because some
runtimes scrub `XDG_*` from hook environments.

The location follows the [XDG Base Directory specification][xdg], which
reserves `XDG_STATE_HOME` for "actions history (logs, history, recently used
files, ...)". It is deliberately not `XDG_RUNTIME_DIR` (where AgentGuard keeps
its ephemeral per-session guard state): the runtime directory is wiped at
logout, and an audit trail must survive that.

The session key is the runtime's durable session id, so a session reads as
one timeline and can be matched to the runtime's own transcript:

| Runtime | Session key | Transcript |
| --- | --- | --- |
| Claude Code | Session UUID | `~/.claude/projects/<project>/<session-id>.jsonl`; also `payload.transcript_path` |
| Codex | `session_id` from the payload (the root thread's id; subagent events stay under it) | `payload.transcript_path` (the rollout file) |
| Grok | `GROK_SESSION_ID`, which Grok exports to hooks; subagent events stay under the parent session | the runtime's session store |
| Muse | `MUSE_SESSION_ID` (the top-level chat id), else the payload's `session_id` | the runtime's session store |
| OpenCode | The plugin's top-level `sessionID`; subagent sessions stay under it with `agent_id` | the runtime's session store |
| Pi | Pi's session id, which `/new`, `/fork`, and `/clone` change | `~/.pi/agent/sessions/<project>/<time>_<session-id>.jsonl` |

AgentGuard's guard state is keyed per live process instead (Muse without an id
by its pid, Grok subagents by a per-child key), which is right for state wiped at
logout but would merge or split sessions over a 30-day retention window. Where
the two differ, each record carries the guard key as `state_key`, and a
launcher id that differs from both (a Codex subagent's thread id) as
`launcher_key`. A record only falls back to the guard key when the runtime
supplies no id at all (for example a Muse hook without
`MUSE_SESSION_ID` that received no payload).
Session ids are untrusted input, so characters outside `[A-Za-z0-9._:-]` (and
a leading dot) become `_` in directory names, which are capped at 128
characters; the record's `session_id` field keeps the original.

[xdg]: https://specifications.freedesktop.org/basedir-spec/latest/

## Quick start

```bash
agentguard-telemetry sessions               # recent sessions, newest first
agentguard-telemetry sessions --agent codex # one runtime only
agentguard-telemetry show                   # timeline of the latest session
agentguard-telemetry show 8a15fead          # a session by unique key prefix
agentguard-telemetry show current           # the session running this command (*)
agentguard-telemetry show <key> --json | jq # raw records (JSONL)
agentguard-telemetry show all --json        # every session, for cross-session audits
agentguard-telemetry du                     # disk use per agent, against the size cap
```

(*) `current` collects the session ids visible to the calling shell, the same
way AgentGuard's tool-shell helpers do (`AGENTGUARD_SESSION_ID`, then Muse,
Codex, Grok, and Claude ids, then the
nearest agent process for runtimes that export none; a Pi shell stops after
`AGENTGUARD_SESSION_ID` and `PI_SESSION_ID`, and a Codex shell after
`AGENTGUARD_SESSION_ID` and `CODEX_SESSION_ID`, or `CODEX_THREAD_ID` from
releases without it). In a Codex subagent's shell `CODEX_THREAD_ID` is the
subagent's own, while its records are filed under the session. A shell of an
agent that was started from Codex skips both. Where Codex's ids are visible and
may be the shell's own, the notes of the hooks can prove which session asks (see
`hook-state-asks/` in the README), and it is the answer. Without that, where the
process tree does not tell a Codex subagent from an agent started from it,
`current` shows the other agent's session and says on stderr that this is a
guess. `current` picks the most
recently active session whose key, or whose newest record's `state_key` or
`launcher_key`, matches any of them. Recency is what keeps a stale directory
from a recycled pid from winning, and what makes a nested agent (Codex run
from Claude) resolve to itself: its hook recorded the very tool call running
the command. A Grok tool shell that does not see `GROK_SESSION_ID` has no id
that any record carries; use `latest` or a key from `sessions` there.

Common audits with `jq` (each record file is one line, so `show --json`
prints valid JSONL). The top-level record fields (`event`, `tool_name`,
`tool_use_id`, `session_id`) are normalized from either key spelling, but
their values and the `payload` stay native to each runtime:

| Runtime | Pre/post tool events | Payload keys | Shell tool | Edit tools |
| --- | --- | --- | --- | --- |
| Claude Code, Muse | `PreToolUse` / `PostToolUse` | snake_case | `Bash` | `Edit`, `Write`, ... |
| Codex | `PreToolUse` / `PostToolUse` | snake_case | `Bash` | `apply_patch` (patch in `tool_input.command`) |
| Grok | `pre_tool_use` / `post_tool_use` | camelCase (`toolInput`) | `Bash`, `run_terminal_command`, `monitor` | `Edit`, `Write`, `search_replace`; by model preset also `hashline_edit`, `apply_patch`, `Delete` |
| OpenCode | `PreToolUse` / `PostToolUse` | snake_case (adapter envelope) | `Bash` | `Edit`, `Write`, `MultiEdit` (tools no guard inspects keep OpenCode's native names and arguments) |
| Pi | `PreToolUse` / `PostToolUse` | snake_case (adapter envelope) | `Bash` | `Edit`, `Write` (other tools keep Pi's names and arguments); a call made by a script has `parent_tool_use_id` |

The first two recipes read guard decision records, which carry the command
and edit files AgentGuard already parsed, so they work the same on every
runtime. The rest use Claude Code's names; substitute from the table.

```bash
s=<key>   # or: latest, current, a unique prefix

# Every shell command the agent attempted, with AgentGuard's verdict (any runtime)
agentguard-telemetry show "$s" --json |
  jq -r 'select(.kind=="hook" and .hook=="agent-hook-pre-bash" and .command)
    | "\(.outcome)\t\(.command)"'

# Every file the agent wrote or edited (any runtime)
agentguard-telemetry show "$s" --json |
  jq -r 'select(.kind=="hook" and .hook=="agent-hook-pre-edit") | .edit_files[]?' |
  sort -u

# Every tool call, including tools no guard inspects (Claude names)
agentguard-telemetry show "$s" --json |
  jq -r 'select(.kind=="event" and .event=="PreToolUse")
    | "\(.ts) \(.tool_name) \(.payload.tool_input | tostring | .[:120])"'

# The output of a specific tool call (payload_trimmed lists any string kept
# as head and tail only; see Size limits)
agentguard-telemetry show "$s" --json |
  jq 'select(.kind=="event" and .event=="PostToolUse" and .tool_use_id=="toolu_...")
    | {output: .payload.tool_response, trimmed: .payload_trimmed}'

# Every permission prompt AgentGuard answered (AGENTGUARD_PERMISSION_REQUEST_ALLOW).
# The PermissionRequest event record next to each one holds the command.
agentguard-telemetry show all --json |
  jq -c 'select(.kind=="hook" and .decision=="allow")
    | {ts, agent, session_key, tool_name}'

# Everything AgentGuard blocked or warned about, across all sessions
agentguard-telemetry show all --json |
  jq -c 'select(.kind=="hook" and (.blocked or .warnings))
    | {ts, agent, session_key, hook, blocked, warnings}'
```

`rg PATTERN "$(agentguard-telemetry dir)"` searches every session's records.
`agentguard-telemetry dir` prints the root this shell's environment selects;
if a runtime scrubs `XDG_STATE_HOME` from hook processes, its records land in
`~/.local/state` instead, which `sessions` and `show` also search.

## Record kinds

Two hook entry points write records, and both share one schema.

- **`event`** records come from `agent-hook-telemetry`, a passive recorder that
  the integrations register for every tool and for each event listed under
  [Coverage](#coverage).
  They carry the host's complete hook payload under `payload`: prompts, tool
  inputs, tool outputs, permission requests, subagent and compaction events.
- **`hook`** records come from every other `agent-hook-*` entry point. They
  carry that hook's decision: exit status, outcome, block/warning/reminder
  messages, the context it injected into the model, and the command or edit
  files it parsed. They omit the payload because the matching `event` record
  already holds it; join the two on `tool_use_id`. Lifecycle events have no
  call id; there, use order: both
  records for an event sit next to each other in the timeline, though
  parallel hooks finish in either order.

A hook records on every exit path, including no-op early exits and fail-closed
parse errors, because recording runs from an `EXIT` trap rather than from the
normal finish path. The one exception is a guard that refuses because a step of
its check could not start: writing the record needs a process as well, and if
that failed too, the refusal would be lost. Its call has an `event` record only.

## Schema `agentguard.telemetry.v1`

| Field | Kinds | Meaning |
| --- | --- | --- |
| `schema` | all | Always `agentguard.telemetry.v1`. |
| `kind` | all | `event` or `hook`. |
| `ts` | all | RFC 3339 UTC time the hook finished, microsecond precision. |
| `agent` | all | Runtime identity (`AGENTGUARD_NAME` or detection). |
| `session_key` | all | The durable session key; the directory name. |
| `state_key` | all | AgentGuard's guard-state key, only when it differs from `session_key` (Muse without an id, Grok subagents). |
| `launcher_key` | all | The launcher-provided id (`AGENTGUARD_SESSION_ID`), only when it differs from both keys (a Codex subagent's own thread id, or the outer session's id a nested `claude -p` inherited). |
| `session_id` | all | The payload's own session id (a string) when it has one; never a launcher fallback. |
| `event` | all | The payload's native event name (`PreToolUse`, `pre_tool_use`, ...); for a hook that received no payload, AgentGuard's canonical name for that hook. |
| `hook` | all | Executable that wrote the record. |
| `tool_name`, `tool_use_id` | all | From the payload when present (`tool_use_id` also reads `toolUseId`, `tool_call_id`, `toolCallId`, `call_id`, and `callId`). |
| `cwd` | all | Payload `cwd`, else the hook's working directory. |
| `host`, `pid`, `ppid` | all | Where the hook process ran; `ppid` is the agent's process. |
| `exit_status` | all | The status the host received (but see `unfinished_in`). |
| `outcome` | all | `ok` (0), `blocked` (2), `error` (anything else), or `killed` when a signal ended the hook (see `signal`). |
| `unfinished_in` | hook | Only when prompt-submit or session-start ended before it could answer: the [phase](#phase-timings) that was open, or `unknown` where there are no phases. Usually the host stopped the hook at its time limit and dropped what it had collected; an extension that exits or crashes looks the same. `exit_status` and `outcome` are then those of the last command, so `ok` does not mean that the agent got an answer. A host that kills the hook outright leaves no record. |
| `signal` | hook | `TERM`, `INT`, or `HUP` when that signal ended the hook, with `exit_status` 143, 130, or 129. Recorded by post-edit, the hook whose 60 s host timeout lint can approach; Claude Code sends TERM at its hook timeout, so `killed` with `TERM` there is usually a host timeout. A signal during formatting ends the hook at once. During lint, a signal to the hook's whole process group stops lint within the 2 s grace, but one to the hook's pid alone (as Claude Code sends it) takes effect when lint ends or its budget stops it. Other hooks keep Bash's default: the exit trap runs at once on a signal but sees a stale status, so their records cannot tell a kill from a normal exit; those of prompt-submit and session-start say at least that the hook did not finish (`unfinished_in`). A host that sends SIGKILL (OpenCode kills the process group) leaves no record at all. |
| `duration_ms` | all | Hook wall time, including session resolution. |
| `input_status` | all | `timeout` when the first byte missed the deadline, `eof` when stdin ended without a payload, `error` for other detected read errors, or `invalid_json` when the recorder could not parse the input as one JSON value. Omitted for valid input. Bash can also report `eof` for a malformed timeout setting. A missing payload can leave `outcome` at `ok` even when a guard could not inspect the call. |
| `blocked`, `warnings`, `reminders` | hook | Messages the hook emitted, in order. |
| `context` | hook | Model-visible context the hook injected. |
| `command` | hook | Shell command parsed by a Bash guard. For a Codex code-mode `exec` call, the JavaScript program: recorded unparsed, or as the parsed text when the program mentions `write_stdin` and takes the shell parse. |
| `edit_files` | hook | Files parsed by an edit guard. |
| `mcp_server` | hook | Server parsed by an MCP guard. |
| `decision` | hook | Permission decision a PermissionRequest hook answered with (`allow`); omitted when it left the prompt to the user. |
| `phases` | hook | Milliseconds (microsecond precision) per hook phase; see [Phase timings](#phase-timings). Bash 5 only. |
| `phases_unavailable` | hook | `true` when the hook's shell has no fork-free clock (Bash before 5, such as macOS `/bin/bash` 3.2), in place of `phases`. |
| `slow` | hook | Only when the hook took a second or more, on Linux with Bash 5: why it may have been slow. See [Slow hooks](#slow-hooks). |
| `counters` | hook | [Extension counters](#extension-counters) summed by name for this invocation. Omitted when unused. |
| `hm_exit` | hook | Exit status of the hook's last Hive Memory (`hm`) call; omitted when `hm` did not run. `124` is the `AGENTGUARD_HIVE_MEMORY_TIMEOUT` guard. |
| `timeouts` | all | Names of exhausted time budgets. `input` marks a first-byte timeout at `AGENTGUARD_HOOK_STDIN_TIMEOUT`. `lint` marks a lint run stopped at `AGENTGUARD_POST_EDIT_LINT_TIMEOUT` by post-edit or post-bash (the outcome stays `ok`, see agent-hook-post-edit(1)). `hook` marks a hook after a call that its own time limit ended (the outcome stays `ok`). |
| `error_tail` | hook | Last three stderr lines of a guard hook that failed internally (an unexpected exit status or a Bash runtime error, recorded as `blocked`), capped at 1024 UTF-8 bytes on a character boundary (bytes that are not UTF-8 count as U+FFFD). A fatal Bash error is the last line; a non-fatal one in a command substitution, followed by more output, replaces the oldest of the three. The byte budget goes to that kept error first, then the last line, then the rest newest first, so long earlier output is trimmed before an error is. Only guard (PreToolUse) hooks capture stderr, and only under Bash 4.1+. |
| `payload` | event | The host payload (parsed JSON, or `{"unparsed": "..."}`), with oversized tool output, tool input, and prompt strings trimmed (see [Size limits](#size-limits)). |
| `payload_trimmed` | event | One `{path, chars}` entry per trimmed tool output, tool input, or prompt string: its path within `payload` (a jq path array, usable with `getpath`) and its original length in characters. If the payload was then also cut to a prefix, the paths describe the parsed payload that prefix came from. |
| `payload_truncated_chars` | event | Original payload length when the payload was cut to a prefix. |

Empty and null fields are omitted, except that an `event` record always has
`payload` (null when the host sent none). Additive fields do not change the schema
version; a renamed or removed field will.

### Extension counters

A sourced extension can call `_hook_count ext:example:files 3` to record how
many files it checked. A second call with the same name and an increment of
two gives `"counters":{"ext:example:files":5}`. A zero increment records zero
even when no files were checked. Counters work with or without phase timings.

Use fixed names such as `ext:example:files` to avoid logging sensitive input.
Names accept 1–128 ASCII letters, digits, dots, underscores, colons or hyphens.
Increments accept 1–12 decimal digits, including leading zeros. The helper
silently ignores invalid calls and any additions after the first 128 valid
calls per hook invocation.

### Phase timings

`phases` splits a hook record's wall time into named phases, so a slow hook
shows where the time went. Exactly one phase is open at any moment and a
phase that repeats (two lint batches, two `hm` calls) accumulates, so the
phases never overlap and every phase except `launch` adds up to
`duration_ms`. Work nested in another phase is charged to the inner one only:
an `hm` call made by an extension counts as `hm`. Keys appear in the order the
hook first entered them.

Three costs fall outside both `duration_ms` and `phases`: Bash's own startup,
pre-bash's secure prologue (fixed-tool checks and any re-exec into a modern
Bash), and writing the record itself (one `jq` run, around 10 ms, after the
record's end time is taken). Compare `duration_ms` with the host's own hook
timing to see them.

| Phase | Hooks | Time spent |
| --- | --- | --- |
| `launch` | all | From the launcher's stamp until the record clock starts: resolving the launcher's directory and loading the start of the helper library. Starts before `duration_ms` does. The stamp is taken in the launcher's generated bootstrap, so Bash's own startup and, for pre-bash, the secure prologue before it (fixed-tool checks and any re-exec into a modern Bash) are in no phase. A stamp more than 60 s old (stale, or inherited from a parent) is ignored and the record starts at `load`. |
| `load` | all | Loading the rest of the helper library, including session resolution. |
| `input` | all that read a payload | Reading the hook payload from stdin and keying session state from it. A host that holds the pipe open shows up here. |
| `policy` | all | The hook's own logic outside every narrower phase. |
| `classify` | pre-bash | Loading the command classifier and splitting the command into fragments, for commands that need the full classifier. |
| `format`, `lint` | post-edit | Formatting and linting the edited files, summed over directories. |
| `lint` | post-bash | Linting files a shell command rewrote in place (`sed -i`, `perl -i`, a Python write), summed over directories. Finding those files is in `policy`. |
| `lint_timeout` | post-edit, post-bash | A lint run stopped at its time budget, in place of `lint` for that run; `timeouts` then lists `lint`. |
| `hm` | hooks that call Hive Memory | The whole Hive Memory exchange: the timeout-guarded `hm hook` call and applying its response. Its status is `hm_exit`. |
| `ext:<file>` | hooks with extensions | Each sourced extension, keyed by its file name (`ext:agent-hook-pre-bash-work`). Characters outside `[A-Za-z0-9._:-]` become `_`. An extension may add its own `ext:`-prefixed keys with `_hook_timed` (lib/agentguard/README.md); their time is not counted again under the extension's key. |
| `finish` | hooks that reach their normal finish | Writing the response, and the exit trap's work before the record is taken. A hook that exits early leaves that time in the phase that was open. |

### Slow hooks

A record of a hook that took a second or more on Linux also has `slow`:

- `cpu_ms`: CPU time of the hook and the children it waited for, in steps of
  10 ms. Omitted when a signal or a time budget (`signal`, `timeouts`,
  `unfinished_in`) ended the work, because a stopped child is not counted, and
  when the hook's parent has exited.
- `host_wait_ms`: how long at least one task on the host waited for `memory`,
  `io`, and `cpu` while the hook ran, from the kernel's pressure counters
  (`/proc/pressure`). Omitted where the kernel does not provide them.

A hook with a `duration_ms` far above `cpu_ms` was waiting, unless a busy child
was stopped: by the agent at the hook's time limit, which only
`agent-hook-post-edit` (`signal`) and the hooks with `unfinished_in` can tell,
or by an extension. If `memory` is close
to the duration, the host was short of memory and starting any process was
slow; look at the host, not at the phase that happened to be open.

### Phase clock

Timing reads Bash 5's `EPOCHREALTIME` and adds no processes. Shells without
it record `phases_unavailable: true` rather than starting a clock process at
every phase boundary. Most hooks run the first `bash` on `PATH` (through
`/usr/bin/env bash`), so on stock macOS they report `phases_unavailable`
unless a Bash 5 comes first. The pre-bash guard ignores `PATH` and runs the
first Bash 4 or newer from fixed locations (Homebrew, `/usr/local`, Termux,
`/bin`, `/usr/bin`), so it reports `phases_unavailable` only under Bash 4.
The clock is wall time; a backward clock step counts as zero.

```bash
# Slowest phases across all sessions (hook, phase, total ms)
agentguard-telemetry show all --json |
  jq -r 'select(.phases) | .hook as $h | .phases | to_entries[]
    | "\($h)\t\(.key)\t\(.value)"' |
  awk -F'\t' '{t[$1 "\t" $2] += $3} END {for (k in t) printf "%s\t%.0f\n", k, t[k]}' |
  sort -t "$(printf '\t')" -k3 -rn | head
```

## Configuration

| Variable | Default | Effect |
| --- | --- | --- |
| `AGENTGUARD_TELEMETRY` | `1` | `0`, `false`, `no`, or `off` disables recording. Lifecycle tracking and attention handling continue. |
| `AGENTGUARD_TELEMETRY_DIR` | XDG state path above | Absolute root override. Hooks ignore a relative value; the CLI rejects it (exit 2) rather than reading or pruning the default root. |
| `AGENTGUARD_TELEMETRY_RETENTION_DAYS` | `30` | Event records (`agent-hook-telemetry`'s payload records) older than this are deleted, one by one, even inside a session that is still active; `0` keeps events of any age. |
| `AGENTGUARD_TELEMETRY_HOOK_RETENTION_DAYS` | `30` | The same for hook records (guard decisions, timings); `0` keeps them. |
| `AGENTGUARD_TELEMETRY_MAX_MB` | 5% of the disk, at least `8192` and at most `24576` | Size cap for the store in MiB of disk use; above it, records are deleted oldest first in the tier order below. `0` turns the cap off. |
| `AGENTGUARD_TELEMETRY_HOOK_MAX_PCT` | `25` | Hook records' share of the size cap: beyond it they are deleted first, within it only after every event. `0` puts every hook record ahead of events; values above 100 fall back to the default. |
| `AGENTGUARD_TELEMETRY_AUTO_MAINTAIN` | `1` | `0`, `false`, `no`, or `off` stops hooks from starting background maintenance passes; `agentguard-telemetry prune` still runs one on demand. |
| `AGENTGUARD_TELEMETRY_KEEP_FREE_PCT` | `5`, at most 10 GiB | Also delete records older than a day while the filesystem holding the store has less free space than this percentage of its size (and at least 1 GiB), but never below half of `MAX_MB` or 1 GiB, whichever is smaller (1 GiB when the cap is off). A percentage you set has no upper limit in GiB. `0` turns it off; values above 50 fall back to the default. |
| `AGENTGUARD_TELEMETRY_MAX_FIELD_KB` | `64` | Tool output, tool input, and prompt strings longer than this many KiB are trimmed when the record is written. The cap counts characters, not bytes (64 means 65536 characters). `0` keeps them whole. |
| `AGENTGUARD_TELEMETRY_MAX_PAYLOAD_CHARS` | `1048576` | Payloads still longer after trimming keep a prefix and record their length. `0` keeps no payload at all, only its length. |

Values must be plain digits, at most 15 of them; anything else falls back to
the default. These are read from the hook process environment, which agents
inherit from the shell that launched them. Exporting one inside an agent's
tool shell does not reach hooks.

## Size limits

The store is bounded the way a journald journal is: by age, by total size,
and by free space on its filesystem, deleting the oldest records first.

- **Trimming at write time.** Under the event payload's tool output
  (`tool_response`/`toolResponse`, `tool_result`/`toolResult`,
  `tool_output`/`toolOutput`), tool input (`tool_input`/`toolInput`), and
  prompt (`prompt`, `userPrompt`) keys, every string longer than `AGENTGUARD_TELEMETRY_MAX_FIELD_KB` keeps its
  first three quarters and last quarter of that size (48 KiB and 16 KiB by
  default), joined directly. The record lists each one in `payload_trimmed`,
  so a reader can tell a trimmed string from a complete one. A few large
  tool outputs hold most of a store's bytes, and their start and end usually
  show what happened; trimming inputs and prompts too keeps a large `Write`
  or prompt a parseable record under the payload backstop. Other payload
  keys and guard records are never trimmed.
- **Payload backstop.** A payload still longer than
  `AGENTGUARD_TELEMETRY_MAX_PAYLOAD_CHARS` after trimming keeps a prefix of
  its JSON text as `payload.unparsed` and records the original length in
  `payload_truncated_chars`. Payloads above 8 MiB (or the payload cap, when
  that is larger) are cut to that prefix before any parsing, which bounds the
  recorder's work. A payload cap of `0` keeps no payload, only its length.
- **Retention.** Each kind of record ages on its own window, by file
  modification time: events (the payload records `agent-hook-telemetry`
  writes, most of the bytes) after `AGENTGUARD_TELEMETRY_RETENTION_DAYS`
  (30), hook records (the small guard-decision and timing records) after
  `AGENTGUARD_TELEMETRY_HOOK_RETENTION_DAYS` (30). A long-running session
  does not keep its old records alive. Session directories go once idle
  past both windows.
- **Size cap.** While the store uses more than
  `AGENTGUARD_TELEMETRY_MAX_MB`, records are deleted oldest first
  across all sessions, in three tiers: hook records beyond their
  `AGENTGUARD_TELEMETRY_HOOK_MAX_PCT` share of the cap (25%);
  then events; then hook records within their share. Hook records thus
  keep their share however many events arrive, and a flood of hook records
  cannot push events out beyond it. Age comes from the timestamp in each
  record's filename. Usage is allocated disk blocks, as `du` reports, not file
  length: small records on a filesystem with 4 KiB blocks use several times
  their size. Records younger than 10 minutes are never deleted (their
  session may still be writing), so a pass stops once only those, or
  non-record files, are left; temp files of records being written never
  match. Empty session directories are removed once untouched for 10
  minutes (a resuming session may have just created one), so a directory a
  pass empties goes on a later pass. Each root is capped
  on its own: when hooks and the CLI see different `XDG_STATE_HOME` and
  `~/.local/state` roots, each holds up to the cap.
  Without `AGENTGUARD_TELEMETRY_MAX_MB` the cap is 5% of the filesystem
  holding the store, at least 8 GiB and at most 24 GiB: a month of a host with
  many agents takes about 20 GiB, which a small disk cannot spare. While `df`
  gives no answer, the default is 24 GiB.
- **Keep-free.** While the filesystem holding the store has less free space
  than `AGENTGUARD_TELEMETRY_KEEP_FREE_PCT` of its size (and at least
  1 GiB; the default of 5% never asks for more than 10 GiB, so a large disk
  is not taken for a full one), records older than a day are deleted too, oldest first in the same
  tiers, but keep-free never shrinks the store below half the size cap or
  1 GiB, whichever is smaller (1 GiB with the cap off; with the cap off
  every hook record is in the last tier). A disk filled by something else
  therefore costs older history, never the sessions in use or the whole
  trail; deleting all of it would barely help, and on filesystems with
  snapshots deleting files may free nothing. Keep-free is skipped when
  `df` gives no answer or reports a zero-size filesystem.

The size cap and keep-free delete records before their retention window ends.
Each time one does, the pass adds a line to `sessions/.maintain.log`: the local
time, `size-cap` or `keep-free`, the number of records, how many of them were
hook records, and the KiB freed, separated by tabs. `agentguard-telemetry du`
shows the last five lines. The log keeps at most 1000. A pass that is killed
while it deletes logs nothing.

Retention, the size cap, keep-free, and the cleanup of stale temp files run
together as one maintenance pass. A session start or a turn end (a `Stop`
event; Bash 5 only, and only when the event name appears in the payload's
first 4096 characters) launches it in the background at low CPU and I/O priority
(`renice`, plus `ionice -c 3` where available), at most once an hour. The
hook first reads `sessions/.maintain.due`, the epoch second the next pass is
due, using shell builtins only, so a trigger that is not due costs no
process at all. (Bash before 5 has no `EPOCHSECONDS`: there a session start
always launches the background job, which checks the due file itself, and
turn ends start nothing.) Every pass that finishes, automatic or manual,
writes the next due time an hour ahead; a killed pass writes none, so the
next trigger retries. A due time more than two hours ahead counts as due,
so a clock stepped back cannot stall maintenance. No hook ever
walks the store on its own time. A lock directory,
`sessions/.maintain.lock`, keeps two passes from running at once; a lock
whose holder has exited, or that is more than an hour old or dated in the
future, is taken over. The due file and lock are only used when the root
and `sessions` are real directories the user owns, the root is not `$HOME`,
and the due file is a regular file. Each pass also removes temp files more
than a day old: those at record depth (`.<stem>.tmp`, left by a hook killed
before it renamed its record) and those of the due file and the log (`.maintain.*.tmp`). `AGENTGUARD_TELEMETRY_AUTO_MAINTAIN=0`
stops hooks from starting passes at all. `agentguard-telemetry prune
[--days N] [--hook-days N]` runs a pass on demand and says which phase deleted what; it
exits 1 if another pass holds the lock, the lock or due path is unusable,
or the root is refused. `agentguard-telemetry du` shows disk use per agent
against the cap and the keep-free target.

**Upgrading an existing store:** the first maintenance pass (a session start
or turn end) after upgrading deletes events and hook records older than 30
days, and the oldest records of a store above its size cap until it fits.
`AGENTGUARD_TELEMETRY_RETENTION_DAYS=0` keeps events of any age, but neither
old hook records nor what is above the cap. Raise the windows and
`AGENTGUARD_TELEMETRY_MAX_MB` (or set them to `0`, together with
`AGENTGUARD_TELEMETRY_KEEP_FREE_PCT=0`, to keep everything) beforehand, or
copy the store elsewhere, to keep more history. (Before, events were
kept for 90 days and the cap was 8 GiB on every disk.)

## Privacy

Records contain everything the agent saw and did, including file contents and
command output that may hold secrets. Directories AgentGuard creates are
`0700` and record files `0600`; records are never written through a
symlinked `sessions`, agent, or session directory, or into one owned by
another user, and temp files are opened exclusively. Records never leave the machine. Treat the tree
like shell history: do not commit, sync, or share it without review.

Well-known credential formats are replaced before a record is written, for
example `ghp_[redacted]`: GitHub, GitLab, Slack, Stripe, PyPI, npm, Hugging
Face, Google, AWS access key ids, Anthropic and OpenAI style `sk-` keys, signed
JSON Web Tokens, and private key blocks. If a record's text may hold one and
the replacement fails, the record is kept without its text. Passwords and
secrets without such a format cannot be recognized, and records written by
older versions are not rewritten, so the trail can still hold secrets.

The trail records what an agent did; it is not tamper-proof against that
agent. Records are ordinary files owned by the user the agent runs as, so an
agent that can run shell commands can delete them, and one that launches a
nested agent can disable recording for it.

## Coverage

| Runtime | `event` coverage | `hook` decisions |
| --- | --- | --- |
| Claude Code | All tools; prompts, permission requests/denials, tool failures, subagents, compaction, notifications, stop, stop failures, session start/end | yes |
| Codex | All tools; prompts, permission requests, subagents, compaction, interrupts, stop, session start/end | yes |
| Grok | All tools; prompts, tool failures, subagents, compaction, notifications, stop, turn failures (`StopFailure`), cancelled turns (`StopCancelled`), session start/end | yes |
| Muse | All tools; prompts, permission requests, tool failures, subagents, compaction, notifications, interrupts, stop, stop failures, session start/end | yes |
| OpenCode | All tools; prompts, permission requests, tool failures, subagents, compaction, interrupts, turn failures (`StopFailure`), stop, session start/end | yes |
| Pi | All tools; prompts, tool failures and refusals, compaction, notifications, interrupts, turn failures (`StopFailure`), stop, session start/end. Pi has no permission requests or subagents | yes |

Every runtime records the same core set wherever it exposes the event:
prompts, every tool call before and after (with failures), permission
requests, subagents, compaction, notifications, stop and stop failures,
interrupts, and session start/end. Events outside that set are not wired:

- Per-model-call events, which fire on every request or streamed chunk and
  carry the full conversation each time: Muse `PreLLMCall` and `PostLLMCall`.
  Use the runtime's own transcript for model traffic.
- Events with no equivalent elsewhere, or that describe configuration rather
  than agent actions: Claude `Setup`, `UserPromptExpansion`, `PostToolBatch`,
  `MessageDisplay`, `Elicitation`, `ElicitationResult` (an answered
  elicitation also arrives as an `elicitation_response` Notification, which
  is wired), `TaskCreated`,
  `TaskCompleted`, `TeammateIdle`, `InstructionsLoaded`, `ConfigChange`,
  `CwdChanged`, `DirectoryAdded`, `FileChanged`, `WorktreeCreate`,
  `WorktreeRemove`, `PreModelSwitch`, and `PostModelSwitch`; Muse
  `PostToolBatch`, `ToolUseStart`, and `SessionFork`.
- Grok events beyond those listed above: Grok's event list could not be
  verified against a runtime, so nothing further is wired.

Wiring one means adding it to the runtime's fragment after confirming the
runtime accepts it.

Codex only runs hooks whose trust hash has been approved, and an untrusted
handler is skipped without an error: `sessions --agent codex` simply stays
empty, including for headless `codex exec`. Approve the AgentGuard handlers
when Codex asks to review new hooks, or let the configuration manager that
installs the fragment record their trust. Every new or changed handler needs
approval once, including each event added to the fragment.

Shutdown budgets are runtime-owned: Codex caps `SessionEnd` and `Interrupt`
hooks at 3 s, and Muse gives all `SessionEnd` handlers one shared allowance of
at most 500 ms regardless of their declared timeouts. Handlers run
concurrently and the recorder needs a few tens of milliseconds, so session-end
records land within both.

Consumers that merge the integration fragments pick up the recorder
automatically. A consumer that wires hooks by hand should register
`agent-hook-telemetry` for every event with a match-all matcher.

## Design notes

- **One file per record.** Hosts run matching hooks in parallel, and a large
  record can need several `write(2)` calls, so concurrent appends to one shared
  log could interleave. Each record is written to a private temp file and
  renamed into place, which is atomic and lock-free. Fixed-width microsecond
  filename prefixes make a lexical glob chronological.
- **Payloads travel through stdin.** Linux limits a single argument or
  environment string to 128 KiB, which a tool output easily exceeds.
- **Recording never changes a decision.** Every telemetry failure is silent,
  and the recorder runs after the exit trap has settled the hook's final
  status, which is the status recorded. (Guard hooks turn internal errors
  into a block before recording; see the README.) `agent-hook-telemetry`
  always exits 0 with an empty response, even if an extension tries to block.
