# Pi Integration

`agentguard.js` is AgentGuard's extension for the
[Pi coding agent](https://github.com/earendil-works/pi). Pi has no table of hook
commands; it loads JavaScript extensions and calls them. The adapter turns those
calls into the payloads that the `agent-hook-*` commands expect.

It needs Pi 1.2.0 or later. Older versions ignore event names they do not know
without a word, so a configuration manager should check the version.

## Install

Copy the file into Pi's global extension directory under a name of your own, for
example `~/.pi/agent/extensions/dotfiles-agentguard.js`, by writing a sibling
file and renaming it. It is self-contained and imports only Node.js modules. Do
not link it: the adapter could not notice that the link is gone.

- The first line, `// agentguard-managed:pi-extension`, marks a copy that
  AgentGuard owns. Never overwrite or delete a file at that path without it.
- Do not remove the file while AgentGuard should guard Pi: a session that is
  already running then refuses to open another session and ends at `/reload`.
- Pi loads extensions at startup and at `/reload`. A running session keeps the
  version it loaded.
- `PI_CODING_AGENT_DIR` moves Pi's directory. A copy in the default place does
  not guard a Pi that was started with another one.

## What is guarded

| Pi tool | Guard | Judged as |
| --- | --- | --- |
| `bash` | `agent-hook-pre-bash` | `Bash` with the command |
| `edit`, `write` | `agent-hook-pre-edit` | `Edit`, `Write` with the resolved path |
| `mcp__<server>__<tool>` | `agent-hook-pre-mcp` | the same name, and the server's real name in `mcp_context` |
| `read_mcp_resource`, `list_mcp_resources`, `list_mcp_resource_templates` | `agent-hook-pre-mcp` | `mcp__<server>__read_resource` and so on; a list without a server once per known server |
| `powershell` | none | always refused |
| everything else | none | recorded only |

Calls that a `codemode` script makes are calls of their own and are judged like
any other. So is the RPC command `bash`, because a program sends it; Pi does not
tell how it ended, so its record has an outcome only if it was refused. A command
that the user types with `!` is the user's own and is not judged.

A guard has to reach a verdict. One that is missing, does not start, times out,
is killed, prints something unreadable, or ends without confirming that it
allows the call refuses it (see "When a guard cannot start" in `../README.md`).
A call that cannot be judged is refused as well: a command or path that is not
text, a file URL that names no local file, a directory that cannot be entered,
or extra parameters on `bash`, `edit`, or `write` when another extension has
replaced the tool.

Pi gives every extension the same input object that the tool runs with. The
adapter locks a guarded input before its guard starts, so an extension that
loads later and changes it gets the call refused.

## Not covered

- Pi started or reloaded with `--no-extensions`, or with an extension directory
  or settings that keep Pi from loading this file. Pi itself then has nothing
  that could refuse. An `index.js`, a `package.json` with `pi.extensions`, or a
  `.gitignore` in the extension directory can have that effect. Check that the
  extension loads, not that the file exists.
- Programs that embed Pi without its default resource loader.
- What another extension does by itself: processes it starts, tools it adds, and
  the commands that start MCP servers. Tools are recorded, not judged.
- An extension that loads earlier and shows this one another call than the one
  that runs. A changed tool name is refused if the adapter has seen the real one
  before. Otherwise it notices when the result arrives, tells the user and the
  model, and cannot undo what ran.
- A guard file that loads but fails when Pi calls it. Pi reports that at
  `/reload` and goes on without the guard; the adapter only tests that a changed
  file loads.
- The `shellCommandPrefix` setting: Pi puts it before the command after the
  verdict.
- A rule on the name of an MCP tool, if Pi has cut that name or made it unique:
  the guard then sees a name that ends in a hash. The server's name is whole.
- Servers that have resources but no tools, in a list without a server name: Pi
  does not name them to extensions.

## Sessions and turns

| Pi event | Hook | Recorded event |
| --- | --- | --- |
| `session_start` | `agent-hook-session-start` | `SessionStart` with source `startup`, `resume`, `clear` (`/new`), or `fork` |
| `before_agent_start`, `input` while Pi works | `agent-hook-prompt-submit` | `UserPromptSubmit` |
| `tool_call` | the guard above | `PreToolUse`, before the guard runs |
| `tool_result` | `agent-hook-post-bash`, `-edit`, or `-mcp` | `PostToolUse`; `PostToolUseFailure` for a tool that failed |
| `tool_execution_end` for a call that did not run | none | `PostToolUseFailure` |
| `session_before_compact`, `session_compact` | `agent-hook-compact`, `agent-hook-session-start` | `PreCompact`, `PostCompact`, `SessionStart` with source `compact` |
| `session_tree` (`/tree`) | `agent-hook-compact`; `agent-hook-session-start` if the memory lies after the new point | `SessionStart` with source `compact` for the latter |
| `ui_prompt_start`, `ui_prompt_end` | `agent-hook-notification` | `Notification` |
| `agent_before_settle` | `agent-hook-stop` | `Stop` |
| `agent_settled` | none | `Interrupt`, `StopFailure` |
| `session_shutdown` | `agent-hook-session-end` | `SessionEnd` |

- **Stop.** A Stop hook that exits 2 continues the turn with its message. After
  10 rounds for one prompt the turn ends anyway, and the hook is told so with
  `AGENTGUARD_STOP_BLOCK_ENDS_TURN=1`.
- **Context.** What hooks want the model to know arrives as a hidden message, or
  as text added to the result of a call. The system prompt never changes. A
  user's prompt waits up to three seconds for the session-start hook; later
  context goes with the next tool result or prompt. `pi -p` waits for the hook
  itself. Nothing is ever sent behind an answer, which `pi -p` would then not
  print.
- **Reload.** `/reload` is not a new session. If the installed file is gone or
  does not load by then, Pi would go on without a guard and cannot be stopped
  from reloading, so the adapter prints how to repair it and ends Pi. The session
  is saved. For the same reason such a file keeps Pi from opening another
  session. A file that has changed is tried by loading a copy of it.
- **Esc and the end.** Esc stops a running guard and the checks after a call. It
  does not stop a prompt or Stop hook, because Pi gives those events no signal;
  they end by themselves or at their time limit, and Pi ends a turn before it
  leaves. Then it waits up to four seconds for hooks and records. Ctrl+C on
  `pi -p` ends Pi at once: no `SessionEnd` record, and a hook that is running
  then goes on until it is done.
- **Failures** of hooks other than guards are shown and never stop Pi. A missing
  one is named once per session.

## Identity

Hooks run with `AGENTGUARD_NAME=pi` and Pi's session id. The adapter removes
`AGENTGUARD_NAME` and `AGENTGUARD_SESSION_ID` from Pi's own environment, so that
neither Pi nor an agent started from it is taken for the agent that started Pi.
Commands that Pi runs are recognized by `AI_AGENT=pi` and `PI_SESSION_ID`. A
program that embeds Pi loses the two variables as well.

## Tests

- `test/suites/pi-agentguard-test` drives the adapter with a scripted host and
  scripted hooks.
- `PI_TEST_CLI=/path/to/pi test/suites/pi-native-test` runs it in a real Pi with
  a scripted model and AgentGuard's own hooks. CI does so with the oldest
  supported and a current version.
- `AGENTGUARD_PI_TIMEOUT_SCALE` scales every time limit, for tests only.
