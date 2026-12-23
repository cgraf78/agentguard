# Hook Entrypoints

This directory contains the PATH-visible hook commands that agents call from
their configured lifecycle hooks. Keep these scripts small: they should parse
the hook payload, select the right shared library function, and exit with the
status the host agent expects.

The guards (`agent-hook-pre-*`) go further: their files only start
`lib/agentguard/guard-<name>.sh` and should almost never change (see
`AGENTS.md` and `support/live-copy`).

Shared policy belongs in `lib/agentguard/`. When adding a hook command, also add
or extend a focused suite under `test/suites/` so the host-facing payload and
exit-code contract are protected.

Claude-specific wrappers are intentionally separate from generic hook scripts
where the host runtime needs a distinct command name or payload shape.

`agentguard-classify-command` is the supported non-hook command for consumers
that need AgentGuard's conservative shell command-word model without reusing
hook internals. It emits JSON command facts for policy audits and wiring tests;
hook block/warn policy remains in the hook entry points. Use `--json-lines`
for audits that have already filtered down to plausible command-bearing
strings and need one JSON record per candidate.

`wait-until` is a standalone, dependency-free polling command (no hook
runtime, no generated launcher). It is the bounded replacement that
`agent-hook-pre-bash` suggests for long foreground `sleep` calls.
