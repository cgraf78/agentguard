# Codex Integration

`hooks.toml` is AgentGuard's native Codex hook fragment. It enables the Codex
hook feature and declares the lifecycle/tool hook tables, matchers, timeouts,
commands, and session identity needed by AgentGuard. Models, approval policy,
profiles, MCP servers, UI settings, and project trust are deliberately absent.

Convert the live TOML and this fragment to JSON, apply
`../_shared/reconcile-hooks.jq`, render the result back to TOML, and only then
merge consumer-owned Codex settings. The shared filter deliberately preserves
non-array `hooks` children such as Codex's mutable trust records while replacing
AgentGuard's complete event generation. Consumers remain responsible for native
serialization, cache invalidation, and trust refresh; those are
configuration-management concerns, while this directory owns the reusable
runtime mapping and ownership predicate.

Treat lookup failure for either asset as a failed refresh, not as permission to
erase or partially update the live config. The canonical mapping is validated by
`test/suites/integration-assets-test`, so downstream tests can use neutral TOML
fixtures for their merge engines instead of duplicating these tables.

## Shell execution metadata

Codex may run a hook in its host directory while reporting the command's
execution directory in the native top-level `cwd`. AgentGuard validates that
field and uses it for shell guards and repository bookkeeping. An invalid or
inaccessible directory blocks pre-execution inspection; after execution it
skips repository bookkeeping while retaining output inspection. Fields inside
`tool_input` cannot override it: Codex's Bash-compatible input contains only
`command`, and an ignored input field must not bypass protections.

Codex 0.165.0 still reports its session directory instead of the shell's
`workdir`. AgentGuard cannot recover information the host omitted. Use explicit
`git -C /absolute/repository ...` commands on these releases; session-start
context includes this guidance. The protected-home guards remain enabled.
Runtimes that report the corrected native `cwd` need no configuration change.

Codex code mode runs a JavaScript program through a tool named `exec`
(`functions.exec` in namespaced form); the program calls
`tools.exec_command(...)`, `tools.apply_patch(...)`, and other tools. Codex
delivers that call's `PreToolUse` to the shell hooks with the program in
`tool_input.command`, even though their matcher does not name `exec`, so the
matcher cannot exclude it without dropping real shell calls. Except for
programs that mention `write_stdin` (below), the shell hooks allow it without
the shell parse or hook extensions (so `-codex` and `-work` extensions never
see it), for Codex and those tool names only, and record the unparsed program
as their decision record's `command`. Each command or patch
the program runs reaches the hooks again as its own `Bash` or `apply_patch`
call, where every guard and extension applies. A guard therefore refuses the
offending nested call rather than the whole program, so statements before it
have already run.

`write_stdin` is the exception: Codex runs no hook for it, so text typed into
a shell session is never inspected on its own. A program that mentions
`write_stdin` keeps the whole-program shell parse, extensions included. A
top-level `write_stdin` call is the same unhooked gap, with or without code
mode.

The `write_stdin` check is textual, an accepted low residual risk: a program
that reaches the tool through dynamic property access
(`tools["write_" + "stdin"]`, `tools[name]`, or a JavaScript Unicode escape
in the name) is skipped like any other. The whole-program parse caught typed
text only when it was a literal in the program text anyway, so such programs
evaded it before too.

Codex also sends shell output as a string without an exit status. AgentGuard
keeps that status unknown; output text cannot establish success. Watch
obligations remain conservative, and an unknown-status merge or close prompts
one-shot reconciliation through the existing `git pr-watch` producer. See
`../../../../docs/watch-protocol.md` for the status and completion contract.
