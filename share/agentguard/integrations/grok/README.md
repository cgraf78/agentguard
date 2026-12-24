# Grok Integration

`hooks.json` is AgentGuard's complete hook-only Grok settings fragment. Grok
discovers global hooks from `~/.grok/hooks/*.json` and uses Claude-compatible
lifecycle names, with camelCase stdin envelopes (`sessionId`, `toolName`,
`toolInput`) and Grok-native tool names (`run_terminal_command`,
`search_replace`, qualified `server__tool` MCP calls).

This fragment owns Grok's lifecycle events, tool matchers, timeout budgets,
hook commands, and session-identity wiring. Matchers include both Claude-style
aliases (Grok maps `Bash` to `run_terminal_command` and `Edit`/`Write` to
`search_replace`) and Grok-native names so a matcher still fires if alias
expansion is disabled. The shell matcher also names `monitor`, which runs a
command in the background, and the edit matcher names the tools of Grok's other
model presets (`hashline_edit`, `apply_patch`, `Delete`). MCP uses `mcp__|.+__`
because Grok's real tool name is the qualified `server__tool` id, not Claude's
`mcp__` prefix. When Grok gains a tool that runs commands or changes files, add
it here: a tool that no matcher selects runs unguarded. Grok shortens long
strings in a large tool input, so the edit guard refuses a shortened patch, whose
last file names it cannot see.

Grok runs the call when a hook times out or is killed, so each guard sets
`failClosed`, which refuses it instead. Grok also runs an event's hooks in turn
and stops at the first refusal, so the `PreToolUse` recorder comes before the
guards; otherwise a refused call would leave no event record. The recorder after
a call has nothing to decide, so it runs in the background. Grok waits only until
it has read the payload; its record can land a moment after the next call starts.

Grok ignores context from `SessionStart` and `UserPromptSubmit`. Their hooks
therefore leave it for `agent-hook-context`, which runs after every tool call,
failed ones included, and returns what waits, so the model gets it with its first
tool result. It is registered twice, for each of the two sources, because Grok
cuts a hook's context at 10,000 characters. A refused call never reaches it, so
nothing is lost with it. What no call picked up before the next prompt or the
session's end is dropped, and Hive Memory sends its part again. `SubagentStart`
does take context. Grok starts no new session after a compaction, so `PostCompact`
runs `agent-hook-session-start` again.

The context waits in `${XDG_STATE_HOME:-~/.local/state}/agentguard/pending-context`.
A Grok sandbox profile that makes this folder read-only keeps it from the model;
the hook's telemetry record then says so.

Grok reports failed tool calls on `PostToolUseFailure` rather than
`PostToolUse`, so MCP circuit-breaker tracking is wired to that event as well
as successful post-tool MCP calls. Grok SessionStart does not fire for
subagent sessions, so `SubagentStart` runs the same `agent-hook-session-start`
command and `SubagentStop` reuses `agent-hook-stop`. Grok Stop and
SubagentStop `additionalContext` keep the agent working, so both stay
fail-open empty JSON instead of injecting Hive Memory context.
`StopFailure` and `StopCancelled` run passive telemetry so a failed or
cancelled foreground turn also clears its busy pane mark; a failed turn also
marks the pane `blocked` until the next prompt.

Child events carry camelCase `subagentType` (and sometimes a distinct JSON
`sessionId`). Hook state is then keyed as that child session id when it
differs from the parent, otherwise
`${GROK_SESSION_ID}:${subagentType}` plus `:${promptId}` when Grok supplies
one so two concurrent children of the same type do not share circuit-breaker
or Hive Memory markers. Parent SessionStart/Stop omit `subagentType` and keep
the unsuffixed `GROK_SESSION_ID` key. SubagentStop reuses `agent-hook-stop`
for the empty-JSON gate but does not ring the foreground completion bell.

The fragment contains no permission rules, models, MCP servers, or other user
settings. Consume it with `../_shared/reconcile-hooks.jq` as one
provider-owned generation, then put personal or machine policy in a separate
later layer or a sibling `~/.grok/hooks/*.json` file. If either asset cannot
be refreshed, preserve the complete last valid settings target rather than
treating dependency failure as an explicit opt-out.

`GROK_SESSION_ID` is injected on every Grok hook process. Direct child
processes without that variable fall back to process-tree detection of the
`grok` binary (not the installer-linked `agent` name) and to `grok-$PPID`.

The exact native contract is validated by
`test/suites/integration-assets-test`. Change event mappings here and in that
test together; downstream consumers should test only their merge mechanics.
