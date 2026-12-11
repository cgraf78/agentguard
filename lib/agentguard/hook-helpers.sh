#!/usr/bin/env bash
# hook-helpers.sh — shared helpers for AI agent hook scripts.
# Source at the top of every hook. Provides accumulators for blocks,
# warnings, and context, plus work-variant sourcing and final emission.
# Agent-agnostic: works with Claude Code, Codex, Gemini CLI, Muse, Grok, or any
# agent that follows the same hook protocol (JSON on stdout, exit 2
# to block).
#
# Every base hook follows the same lifecycle:
#   source helpers → base logic → _hook_source_extensions → _hook_finish
# Order is most-general to most-specific: base (universal) → agent
# (Claude/Codex/Gemini/Muse/Grok specific) → work (environment specific) → emit + exit.

# --- State (computed once at source time, no subshells) ---

_HOOK_BLOCKED=''
_HOOK_CTX=''
_HOOK_HM_CONFIG_PATH=''
# Hive Memory delivery tracking for this hook (see _hook_hm_delivery_policy):
# optional `hm hook` arguments, the host's context lifetime and size limit, the
# last hm status, and where the memory context sits in _HOOK_CTX so
# _hook_finish can verify it against the host limit.
_HOOK_HM_DELIVERY_ARGS=()
_HOOK_HM_TRACKED=''
_HOOK_HM_LIFETIME=''
_HOOK_HM_LIMIT_KIND=''
_HOOK_HM_LIMIT=''
_HOOK_HM_EVENT=''
_HOOK_HM_EVENT_NAME=''
_HOOK_HM_LAST_RC=0
_HOOK_HM_RAN_RC=''
_HOOK_HM_RESPONSE=''
_HOOK_HM_CTX_PREFIX=''
_HOOK_HM_CTX_BODY=''
_HOOK_HM_QUIET=''
_HOOK_HM_POLICY_AGENT=''
_HOOK_INPUT_STATE_REFRESHED=''
_HOOK_INPUT_SESSION=''
_HOOK_INPUT_EVENT=''
# A malformed or vanished native shell cwd cannot be used for repository
# bookkeeping after execution. Output scanners can still inspect the response.
_HOOK_COMMAND_CWD_VALID=1
# Set once this process has tried to read stdin, so the telemetry trap does not
# wait on an empty or held-open pipe a second time.
_HOOK_INPUT_ATTEMPTED=''
_HOOK_PROMPT_SUBMITTED=''
# Cached _hook_stop_is_foreground answer (1 or 0); a Stop hook asks twice.
_HOOK_STOP_FOREGROUND=''
_HOOK_ACTIVITY_FOREGROUND=''
_HOOK_TURN_KIND=''
_HOOK_TURN_TOKEN=''
# Set while a Stop hook has not yet settled whether its turn ends; see
# _hook_stop_arm.
_HOOK_STOP_PENDING=''
# Set by _hook_stop_settle while a root Claude Stop leaves background work
# running (see _hook_stop_background_live), so the turn's busy mark holds.
_HOOK_STOP_HOLD_BUSY=''
# Telemetry accumulators: block/warn/remind messages joined by ASCII record
# separators so multi-line messages survive intact into the audit record.
_HOOK_TELEMETRY_BLOCKS=''
_HOOK_TELEMETRY_WARNINGS=''
_HOOK_TELEMETRY_REMINDERS=''
# Permission decision a PermissionRequest hook answered with (`allow`), for
# the audit record; empty when it left the prompt to the user.
_HOOK_TELEMETRY_DECISION=''
# Set by _hook_allow_permission.
_HOOK_PERMISSION_ALLOW=''
# Set by _hook_finish once it has written the response, so the exit trap only
# supplies one when a hook died before reaching it.
_HOOK_EMITTED=''
# Fail-closed state for guard hooks; see _hook_exit.
_HOOK_FAIL_CLOSED=''
_HOOK_STDERR_FILE=''
_HOOK_STDERR_FD=''
# Last captured stderr lines, and the copy _hook_exit keeps for the audit
# record (`error_tail`) when the hook failed internally.
_HOOK_STDERR_TAIL=''
_HOOK_ERROR_TAIL=''
# `true` when the first kept line is an earlier internal error rather than
# plain output, so the record writer gives it space before the lines after it.
_HOOK_STDERR_TAIL_FIRST=false
_HOOK_ERROR_TAIL_FIRST=false

# --- Fail-closed exit handling ---
#
# Hosts block a tool call only when a PreToolUse hook exits 2 (OpenCode's
# adapter rejects any nonzero exit). Every other status, including Bash's 127
# for an unbound variable under `set -u` or 1 for a failed builtin, is a
# "non-blocking hook error": the tool runs with every guard skipped. Guard
# hooks therefore treat any unexpected exit, or any Bash runtime error that a
# command substitution swallowed, as a block.
#
# Advisory hooks (PostToolUse, lifecycle, prompt, Stop, notification) keep
# their status. They cannot undo a completed call, and turning their failures
# into exit 2 would block the user's prompt or re-enter the agent loop on
# Stop. This matches the OpenCode adapter's documented failure semantics.

# Bash runtime errors that mean AgentGuard's own code misbehaved. Bash prints
# `<file>: line <n>: <message>`; only files AgentGuard ships count (see
# _hook_stderr_line_is_internal_error), so a consumer extension's noise or a
# missing optional tool (`sl: command not found`) cannot block every command.
_hook_bash_error_is_internal() {
  case "$1" in
    *"unbound variable" | *"bad array subscript" | *"bad substitution" | \
      *"syntax error"* | *"invalid arithmetic operator"* | *"division by 0"* | \
      *"value too great for base"* | *"integer expression expected" | \
      *"unary operator expected" | *"binary operator expected" | \
      *"too many arguments" | *"not a valid identifier" | \
      *"invalid variable name" | *"maximum function nesting level exceeded"* | \
      *"readonly variable" | *"ambiguous redirect")
      return 0
      ;;
    # A missing private helper means a broken or partial install; external
    # tools never use the leading underscore.
    _*": command not found")
      return 0
      ;;
  esac
  return 1
}

_hook_stderr_line_is_internal_error() {
  local line="$1" source base
  [[ "$line" =~ ^(.*):\ line\ [0-9]+:\ (.*)$ ]] || return 1
  source="${BASH_REMATCH[1]}"
  _hook_bash_error_is_internal "${BASH_REMATCH[2]}" || return 1
  base="${source##*/}"
  [ -n "$base" ] || return 1
  # Match by basename: Bash names a sourced file by the path it was sourced
  # through (`bin/../lib/...`). The hook itself and its library modules count;
  # `<hook>-<agent>` and `<hook>-work` extensions do not, even when one sits
  # in the same directory as the hook.
  [ "$base" = "${_HOOK_SELF##*/}" ] && return 0
  case "$base" in
    *.sh) [ -e "${_AGENTGUARD_LIB_DIR:-/nonexistent}/$base" ] && return 0 ;;
  esac
  return 1
}

# Route this guard hook's stderr through a private file so _hook_exit can see
# Bash runtime errors raised inside command substitutions. Those subshells
# exit nonzero, their callers read that as "no match", and the guard would
# silently allow. Capture is best-effort: when the state root is unwritable
# the hook keeps its real stderr and still fails closed on its exit status.
_hook_capture_stderr() {
  local dir file
  [ -n "$_HOOK_FAIL_CLOSED" ] || return 0
  [ -z "$_HOOK_STDERR_FILE" ] || return 0
  dir="${_HOOK_STATE_DIR%/*}-stderr"
  [ -d "$dir" ] || _hook_mkstate "$dir" || return 0
  file="$dir/$$.${RANDOM}${RANDOM}"
  # Named descriptors (`exec {var}>&2`) are Bash 4.1+. The `env bash` hooks
  # can run under macOS /bin/bash 3.2, where that exec would fail and trip the
  # fail-closed trap on every call, and a fixed number would clobber a caller's
  # descriptor. Skip the best-effort capture there; the exit status still
  # fails closed.
  if ((BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 1))); then
    return 0
  fi
  exec {_HOOK_STDERR_FD}>&2 || return 0
  # Open the file on a spare descriptor first, then move stderr onto that
  # same open file, so it is never reopened by name. noclobber makes the
  # open exclusive: a planted file or symlink at this name is refused
  # instead of followed. The group silences only the open's diagnostic and
  # restores fd 2 afterwards; the spare descriptor stays open. A bare
  # `exec 2>"$file"` would print a failure on the real stderr, and a sandbox
  # that keeps the dir but denies creates in it (Grok's Landlock workspace
  # profile vs. $XDG_RUNTIME_DIR) would show that line ahead of the block
  # reason. A caller's own noclobber setting is kept.
  local capture_fd noclobber=''
  case $- in *C*) noclobber=1 ;; esac
  set -C
  if { exec {capture_fd}>"$file"; } 2>/dev/null; then
    exec 2>&"$capture_fd" {capture_fd}>&-
    _HOOK_STDERR_FILE="$file"
  else
    exec {_HOOK_STDERR_FD}>&-
    _HOOK_STDERR_FD=''
    # Near the descriptor limit Bash creates the file and then fails to
    # allocate the spare descriptor, so a failed open can still leave an
    # orphan. Unlinking never follows a planted symlink at this name.
    rm -f -- "$file" 2>/dev/null
  fi
  [ -n "$noclobber" ] || set +C
}

# Restore the real stderr, replay what the hook wrote, and report whether any
# line was an internal Bash error. Replay keeps block reasons and warnings
# reaching the host unchanged; they are only delayed until exit.
#
# Three lines are also kept in _HOOK_STDERR_TAIL for the audit record's
# error_tail: the last three, where a fatal Bash error lands because it ends
# the shell. A non-fatal internal error (inside a `$(...)`, the reason this
# capture exists) is followed by more output, so the first such line replaces
# the oldest of the three when it would otherwise scroll out. Block and
# warning lines are already in the record. The replay loop reads every line
# anyway, so keeping these costs nothing extra.
_hook_release_stderr() {
  local file="$_HOOK_STDERR_FILE" line found=1 tail1='' tail2='' tail3=''
  local count=0 error_line='' error_at=0
  [ -n "$file" ] || return 1
  _HOOK_STDERR_FILE=''
  exec 2>&"$_HOOK_STDERR_FD" {_HOOK_STDERR_FD}>&-
  _HOOK_STDERR_FD=''
  if [ -f "$file" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      printf '%s\n' "$line" >&2
      count=$((count + 1))
      if _hook_stderr_line_is_internal_error "$line"; then
        found=0
        if [ -z "$error_line" ]; then
          error_line="${line:0:1024}"
          error_at=$count
        fi
      fi
      # Per-line cap bounds memory; the writer caps the total at 1 KiB.
      tail1="$tail2" tail2="$tail3" tail3="${line:0:1024}"
    done <"$file"
    if [ -n "$error_line" ] && [ "$error_at" -le $((count - 3)) ]; then
      tail1="$error_line"
      _HOOK_STDERR_TAIL_FIRST=true
    fi
    _HOOK_STDERR_TAIL="$tail1"
    [ -z "$tail2" ] || _HOOK_STDERR_TAIL+="${_HOOK_STDERR_TAIL:+$'\n'}$tail2"
    [ -z "$tail3" ] || _HOOK_STDERR_TAIL+="${_HOOK_STDERR_TAIL:+$'\n'}$tail3"
  fi
  rm -f -- "$file" 2>/dev/null
  return "$found"
}

# EXIT trap for every agent-hook-* entry point. The fail-closed verdict comes
# first and touches nothing that can fail fatally; telemetry then runs in a
# subshell because a fatal error inside an EXIT trap replaces the exit status,
# which would turn a block back into a non-blocking error.
_hook_exit() {
  local status=$? internal=''
  if _hook_release_stderr; then
    internal="a Bash runtime error"
  fi
  if [ -n "$_HOOK_FAIL_CLOSED" ]; then
    case "$status" in
      0 | 2) ;;
      *) internal="${internal:+$internal and }exit status $status" ;;
    esac
    if [ -n "$internal" ]; then
      status=2
      _HOOK_BLOCKED=1
      _HOOK_ERROR_TAIL="$_HOOK_STDERR_TAIL"
      _HOOK_ERROR_TAIL_FIRST="$_HOOK_STDERR_TAIL_FIRST"
      printf 'BLOCKED: AgentGuard internal error in %s (%s); refusing to run the tool call unguarded. Report this as an AgentGuard bug.\n' \
        "${_HOOK_SELF##*/}" "$internal" >&2
      _HOOK_TELEMETRY_BLOCKS+="${_HOOK_TELEMETRY_BLOCKS:+$'\x1e'}AgentGuard internal error ($internal)"
      [ -n "$_HOOK_EMITTED" ] || printf '{}\n'
    fi
  fi
  if [ -n "$_HOOK_STOP_PENDING" ]; then
    # A Stop that died before settling (a crashed, exiting, or signalled
    # extension) still ends the turn unless _hook_finish emitted a block.
    # Subshell for the same reason as telemetry: never replace the status.
    (_hook_stop_settle_exit) >/dev/null 2>&1
  fi
  if declare -F _hook_telemetry_exit >/dev/null; then
    (_hook_telemetry_exit "$status") 2>/dev/null
  fi
  exit "$status"
}

# Single front door for "this guard cannot do its job": block with a clear
# reason and emit the response now.
_hook_fail_closed() {
  _hook_block "AgentGuard internal error: $1; refusing to run the tool call unguarded."
  _hook_finish
}

# The true spellings for a default-off knob.
_hook_flag_enabled() {
  case "${1:-}" in
    1 | true | TRUE | yes | YES | on | ON) return 0 ;;
    *) return 1 ;;
  esac
}

# The false spellings for a default-on knob. An unset or unrecognized value is
# not "disabled", so the default holds.
_hook_flag_disabled() {
  case "${1:-}" in
    0 | false | FALSE | no | NO | off | OFF) return 0 ;;
    *) return 1 ;;
  esac
}

# agent-hook-permission-request is opt-in as a whole, extensions included.
# Switched off, it must leave no trace: answer with no decision before the
# exit trap (and with it the audit record), stderr capture, or session state
# exist, and before the rest of this library is even read. Match the file
# name only: a `*/` pattern would also match a checkout directory named after
# the hook and silence every other hook run from it, guards included.
_hook_gate_name="${_HOOK_SELF:-$0}"
case "${_hook_gate_name##*/}" in
  agent-hook-permission-request*)
    if ! _hook_flag_enabled "${AGENTGUARD_PERMISSION_REQUEST_ALLOW:-}"; then
      printf '{}\n'
      exit 0
    fi
    ;;
esac
unset _hook_gate_name

case "${_HOOK_SELF:-$0}" in
  agent-hook-* | */agent-hook-*)
    # Installed before the rest of this library runs so a crash while it
    # initializes is still caught.
    case "${_HOOK_SELF:-$0}" in
      agent-hook-pre-* | */agent-hook-pre-*) _HOOK_FAIL_CLOSED=1 ;;
    esac
    trap _hook_exit EXIT
    ;;
esac

# General non-interactive shells get env.d through BASH_ENV/.zshenv. This is a
# hook-local fallback for launchers that invoke hook scripts by absolute path
# with a sparse environment. Avoid external commands until PATH is repaired;
# a trailing `:` would add the current directory to command lookup.
if [ -n "${PATH:-}" ]; then
  if [ -n "${HOME:-}" ] && [ -d "$HOME/.local/bin" ]; then
    case ":$PATH:" in
      *":$HOME/.local/bin:"*) ;;
      *) PATH="$HOME/.local/bin:$PATH" ;;
    esac
  fi
else
  PATH="/usr/local/bin:/usr/bin:/bin"
  if [ -n "${HOME:-}" ] && [ -d "$HOME/.local/bin" ]; then
    PATH="$HOME/.local/bin:$PATH"
  fi
fi
export PATH

_agentguard_lib_source="${BASH_SOURCE[0]}"
_AGENTGUARD_LIB_DIR="${_agentguard_lib_source%/*}"
if [ "$_AGENTGUARD_LIB_DIR" = "$_agentguard_lib_source" ]; then
  _AGENTGUARD_LIB_DIR='.'
fi
_AGENTGUARD_LIB_DIR="$(cd -- "$_AGENTGUARD_LIB_DIR" && pwd -P)"
unset _agentguard_lib_source

# Resolve sibling helpers from this dependency directory. Hook tests commonly
# mock HOME, but helper-to-helper dependencies should follow the library file
# that was actually sourced so partial test homes do not need a second copy.
# shellcheck source=detect.sh
# shellcheck disable=SC1091 # sibling module resolved from this file's dir.
source "$_AGENTGUARD_LIB_DIR/detect.sh"
# shellcheck source=telemetry.sh
# shellcheck disable=SC1091 # sibling module resolved from this file's dir.
source "$_AGENTGUARD_LIB_DIR/telemetry.sh"
# Captured as early as possible so a record's duration covers session
# resolution and payload parsing, not just the hook's policy logic.
_agentguard_telemetry_now_us _HOOK_TELEMETRY_START_US

# --- Phase timings ---
#
# Hook records carry `phases`: wall-clock milliseconds spent in each named
# phase of the hook (docs/telemetry.md lists the names), so a slow record
# shows whether its time went to policy, an extension, Hive Memory, or
# post-edit formatting and linting. Exactly one phase is open at a time:
# _hook_phase closes the open phase and opens the next, so phases never
# overlap, and everything after `launch` adds up to the record's duration_ms.
# Nested work is charged to the inner phase only (an `hm` call made by an
# extension counts as `hm`, not as the extension).
#
# Timing reads Bash 5's EPOCHREALTIME, so it adds no forks to the hot path.
# Older shells (macOS /usr/bin/env bash is 3.2) have no fork-free clock: they
# skip timing and the record says `phases_unavailable` rather than paying a
# `date` fork at every phase boundary. EPOCHREALTIME is the wall clock, not a
# monotonic one; a negative step (NTP) is clamped to zero.
_HOOK_PHASES_ON=''
_HOOK_PHASE_NAME=''
_HOOK_PHASE_START=0
_HOOK_PHASE_LOG=''
# Version check too: Bash 3.2 imports an exported EPOCHREALTIME as a plain,
# frozen string.
if ((BASH_VERSINFO[0] >= 5)) &&
  [[ "${EPOCHREALTIME:-}" == [1-9]*[.,][0-9][0-9][0-9][0-9][0-9][0-9] ]]; then
  _HOOK_PHASES_ON=1
fi

# Close the open phase and open phase $1 (empty opens nothing). $2, when set,
# is the boundary time in microseconds instead of now. Each closed phase is
# appended to _HOOK_PHASE_LOG as `name<US>microseconds<RS>`, and
# _hook_phases_json sums repeats once at exit. Appending keeps each boundary
# constant-time (tens of microseconds at most, a few function calls' worth);
# summing at every boundary needed an array search per call and measured more
# than twice as slow.
_hook_phase() {
  [[ -n "$_HOOK_PHASES_ON" ]] || return 0
  local now="${2:-${EPOCHREALTIME/[.,]/}}"
  [[ -z "$_HOOK_PHASE_NAME" ]] ||
    _HOOK_PHASE_LOG+="$_HOOK_PHASE_NAME"$'\x1f'"$((now - _HOOK_PHASE_START))"$'\x1e'
  _HOOK_PHASE_NAME="$1"
  _HOOK_PHASE_START="$now"
}

# Run "$@" in phase $1, then reopen the phase that was open before. Keeps the
# command's status.
_hook_timed() {
  local _hook_timed_prev="$_HOOK_PHASE_NAME" _hook_timed_status=0
  _hook_phase "$1"
  shift
  "$@" || _hook_timed_status=$?
  _hook_phase "$_hook_timed_prev"
  return "$_hook_timed_status"
}

# The first phase starts at the launcher's own stamp when it left one (the
# generated bootstrap captures EPOCHREALTIME before resolving its directory),
# which also times the launcher and this file's preamble ahead of the record
# clock. That `launch` phase is the only one outside duration_ms. `load` then
# runs until this file finishes loading.
if [ -n "$_HOOK_PHASES_ON" ]; then
  _HOOK_PHASE_NAME=load
  _HOOK_PHASE_START="$_HOOK_TELEMETRY_START_US"
  _hook_launch_us="${_AGENTGUARD_LAUNCH_TIME:-}"
  _hook_launch_us="${_hook_launch_us/[.,]/}"
  case "$_hook_launch_us" in
    '' | *[!0-9]* | 0*) ;;
    *)
      # Sanity bound: the launcher reaches this point within milliseconds,
      # so a stamp more than 60 s old is stale or was inherited (exported by
      # some parent), not this launcher's, and is dropped.
      if ((${#_hook_launch_us} == ${#_HOOK_TELEMETRY_START_US} && _hook_launch_us <= _HOOK_TELEMETRY_START_US &&
        _HOOK_TELEMETRY_START_US - _hook_launch_us <= 60000000)); then
        _HOOK_PHASE_NAME=launch
        _HOOK_PHASE_START="$_hook_launch_us"
        _hook_phase load "$_HOOK_TELEMETRY_START_US"
      fi
      ;;
  esac
  unset _hook_launch_us
fi

# Return a stable Codex session key when Codex does not hand hooks a runtime
# session id. Codex launches hook scripts as short-lived child processes, so $$
# changes on every hook and is not suitable for per-session state such as
# "already injected Hive Memory context". Managed Codex configs set
# AGENTGUARD_NAME=codex, which lets us use process ancestry intentionally; for
# unmanaged environments, keep process-name probing opt-out capable so a random
# parent command containing "codex" cannot silently claim the hook.
#
# Sets _HOOK_CODEX_KEY in the current shell (empty on failure) instead of
# printing, so the source-time state refresh resolves it without a fork.
_hook_resolve_codex_key() {
  _HOOK_CODEX_KEY=''
  case "${AGENTGUARD_NAME:-}" in
    codex) ;;
    claude | gemini | grok | muse) return 1 ;;
    *)
      [ -z "${GEMINI_PROJECT_DIR:-}" ] || return 1
      [ -n "${CODEX_THREAD_ID:-}" ] || [ "${CODEX_INTERNAL_ORIGINATOR_OVERRIDE:-}" = "codex" ] ||
        [ "${AGENTGUARD_PROCESS_DETECT:-1}" != "0" ] || return 1
      ;;
  esac

  if _agent_process_tree_find codex 2>/dev/null && [ -n "$_AGENT_CHAIN_PID" ]; then
    _HOOK_CODEX_KEY="codex-$_AGENT_CHAIN_PID"
  elif [ "${AGENTGUARD_NAME:-}" = "codex" ]; then
    # Explicitly managed Codex hooks are allowed to fall back to the immediate
    # parent if argv inspection cannot see a `codex` binary. This keeps tests,
    # packaged launchers, and future process names stable without forcing every
    # hook runner to expose a Codex-specific session variable.
    _HOOK_CODEX_KEY="codex-$PPID"
  else
    return 1
  fi
}

# Printing form of _hook_resolve_codex_key. Library code uses the resolver;
# this form exists for the test suites, which compare printed keys.
_hook_codex_process_key() {
  _hook_resolve_codex_key || return 1
  printf '%s\n' "$_HOOK_CODEX_KEY"
}

# Per-user root for hook session state. Session markers, counters, and edit
# churn tracking are ephemeral and per-user; they must never live under a
# shared, predictable /tmp path. A fixed name like /tmp/hook-state lets another
# user on a shared host pre-create it (as a dir they own, or a symlink) and then
# tamper with another session's guard state, deny writes, or redirect them into
# a victim's tree (CWE-377/CWE-59). Prefer an absolute XDG_RUNTIME_DIR: a
# per-user 0700 directory the system wipes on logout, which is the canonical
# home for ephemeral runtime state and keeps stale per-session dirs from
# accumulating. Fall back to an absolute XDG_STATE_HOME, then ~/.local/state,
# and only to a uid-scoped tmp path when neither an XDG root nor HOME is
# available, so hooks never hard-fail. Threat model: HOME-present
# deployments are supported; the tmp fallback has no ownership/symlink
# validation (pre-existing hardening follow-up).
#
# A tier is used only if this process can write it. A sandboxed runtime can
# deny writes to a tier that exists and looks writable: Grok's Landlock
# workspace profile denies $XDG_RUNTIME_DIR while hooks still see it set, and
# Landlock does not restrict access(2), so `test -w` passes there. Each
# candidate is therefore probed with a real write (see _hook_state_tier_ok),
# and the first writable tier in the fixed order wins. The sandbox is fixed
# for a session's lifetime, so every hook of a session lands on the same
# tier and counters never split; an unsandboxed session keeps the runtime
# tier exactly as before, so a stale same-key dir in a later tier (pid keys
# repeat after reboot) is never adopted. The tmp fallback is the last resort
# and is never probed.
#
# Cost: probes are builtin redirections. The one exception is a missing,
# denied runtime root (a sandboxed agent after reboot, before any
# unsandboxed hook has created it), which pays a failing mkdir per hook.
#
# Sets _HOOK_STATE_ROOT and _HOOK_STATE_DURABLE (1 for the XDG_STATE_HOME and
# ~/.local/state tiers, which nothing wipes at logout; never for the runtime
# tier or the unhardened tmp fallback). Cached per session key and
# environment.
_hook_resolve_state_root() {
  local key="$1" root runtime='' state_home='' cache
  # The answer depends on the env as well as the key, and refreshes can run
  # again after either changes.
  cache="$key|${XDG_RUNTIME_DIR-}|${XDG_STATE_HOME-}|${HOME-}|${TMPDIR-}"
  if [ -n "${_HOOK_STATE_ROOT:-}" ] && [ "${_HOOK_STATE_ROOT_KEY-}" = "$cache" ]; then
    return 0
  fi
  case "${XDG_RUNTIME_DIR:-}" in
    /*) runtime="$XDG_RUNTIME_DIR/agentguard/hook-state" ;;
  esac
  case "${XDG_STATE_HOME:-}" in
    /*) state_home="$XDG_STATE_HOME/agentguard/hook-state" ;;
  esac
  _HOOK_STATE_ROOT_KEY="$cache"
  _HOOK_STATE_DURABLE=''
  for root in "$runtime" "$state_home" "${HOME:+$HOME/.local/state/agentguard/hook-state}"; do
    [ -n "$root" ] || continue
    _hook_state_tier_ok "$root" "$key" || continue
    _HOOK_STATE_ROOT="$root"
    [ "$root" = "$runtime" ] || _HOOK_STATE_DURABLE=1
    return 0
  done
  _HOOK_STATE_ROOT="${TMPDIR:-/tmp}/agentguard-hook-state-$(id -u 2>/dev/null || echo 0)"
}

# Whether this process can write hook state under ROOT for KEY. Probes the
# nearest existing level with a zero-byte append: a builtin redirection, so
# no fork on the hot path, and it never changes file contents. Only a missing
# root is created, privately, as the first writer would create it anyway.
_hook_state_tier_ok() {
  local root="$1" key="$2" dir="$1/$2"
  if [ -d "$dir" ]; then
    { : >>"$dir/.writable"; } 2>/dev/null
  elif [ -d "$root" ]; then
    { : >>"$root/.writable"; } 2>/dev/null
  else
    _hook_mkstate "$root" && { : >>"$root/.writable"; } 2>/dev/null
  fi
}

# Durable-tier session state outlives logout, so session start removes
# session dirs with nothing written for AGENTGUARD_STATE_PRUNE_DAYS (default
# 30). There is deliberately no SessionEnd removal: Claude --resume, Codex
# resume, and Grok reuse the session key and expect their markers (such as
# the Hive Memory context marker) to survive. A session idle past the window
# loses them, as a runtime-tier session does at logout.
# Counter rewrites do not bump a session dir's mtime, so a dir is stale only
# when nothing inside it is recent either. A live session that writes
# nothing for the whole window is pruned too; it starts over, as a
# runtime-tier session does after logout. Runs once per session start, never
# on the per-tool hot path, and never under the tmp fallback, where the tree
# may be another user's.
_hook_state_prune() {
  local days="${AGENTGUARD_STATE_PRUNE_DAYS:-30}" dir
  [ -n "${_HOOK_STATE_DURABLE:-}" ] || return 0
  [ -d "${_HOOK_STATE_ROOT:-}" ] || return 0
  # 0 (or anything non-numeric) disables pruning: `-mtime -0` matches nothing,
  # so every day-old dir would look stale however recently it was written.
  case "$days" in '' | *[!0-9]* | 0 | 0*) return 0 ;; esac
  while IFS= read -r dir; do
    [ -n "$dir" ] || continue
    [ "$dir" != "${_HOOK_STATE_DIR:-}" ] || continue
    [ -z "$(find "$dir" -mtime -"$days" -print 2>/dev/null | head -n 1)" ] || continue
    rm -rf -- "$dir" 2>/dev/null || true
  done < <(find "$_HOOK_STATE_ROOT" -mindepth 1 -maxdepth 1 -type d \
    -mtime +"$days" -print 2>/dev/null)
}

# Create a hook state directory (and parents) privately. XDG_RUNTIME_DIR is
# already 0700, but the XDG_STATE_HOME/~/.local/state fallbacks inherit the
# caller's umask (typically 0755), which would let another user on a shared host
# read a session's activity metadata (which MCP servers failed, per-file edit
# churn). Creating under `umask 077` keeps every tier's state dirs 0700 to match
# the privacy the runtime tier gives for free. The subshell contains the umask.
_hook_mkstate() {
  (umask 077 && mkdir -p "$1") 2>/dev/null
}

# Whether a session key is safe to use as a single state-dir path component.
# Keys arrive from untrusted input (hook JSON, runtime env), and every state
# path is built as <root>/<key> for mkdir, write, and rm. Reject anything that
# could escape that component (`/`, `..`, `.`) or split the newline-delimited
# key streams (`\n`). Callers skip or fall back on rejection; this predicate is
# the structural layer every resolver and consumer also re-checks.
_hook_session_key_safe() {
  case "${1:-}" in
    '' | . | */* | *..*) return 1 ;;
  esac
  case "${1:-}" in
    *"
"*) return 1 ;;
  esac
  return 0
}

# Nearest long-lived agent ancestor formatted as a hook session key. This is
# the single shared pid-fallback resolver: the state-dir fallbacks below and
# the agent-shell session enumerator must produce identical keys, or a
# tool-shell command and its hooks resolve different state dirs. Defined up
# here because the source-time state refresh calls it. Muse has no stable
# runtime id, so its key is the bare agent pid; Codex/Grok/Gemini namespace
# theirs. Some Muse installs run a versioned binary (muse-bin-<version>)
# whose comm truncates to 15 characters, so the bare muse-bin- prefix
# matches every version. Match on the executable name only, never argv
# (see detect.sh for why argv lies). No `claude` branch: hooks never
# synthesize a claude-* key
# (Claude sessions always carry a session id), so emitting one would plant
# state no hook reads.
#
# Sets _HOOK_ANCESTOR_KEY in the current shell (empty on failure) instead of
# printing, so the state refresh resolves it without a fork. An incomplete
# chain is a plain failure here: every caller already falls back to a
# runtime-specific key or `$$`.
_hook_resolve_ancestor_key() {
  _HOOK_ANCESTOR_KEY=''
  [ "${AGENTGUARD_PROCESS_DETECT:-1}" != "0" ] || return 1
  # Share the one per-process snapshot from detect.sh: this resolver runs on
  # every state refresh, and a second fetch would re-read the same chain.
  _agent_process_snapshot || return 1
  _agent_chain_find _hook_is_agent_ancestor || return 1
  case "$_AGENT_CHAIN_NAME" in
    codex | grok | gemini) _HOOK_ANCESTOR_KEY="$_AGENT_CHAIN_NAME-$_AGENT_CHAIN_PID" ;;
    *) _HOOK_ANCESTOR_KEY="$_AGENT_CHAIN_PID" ;;
  esac
}

# _agent_chain_find matcher for _hook_resolve_ancestor_key: the executable
# names of the long-lived agents whose pid can key a session.
_hook_is_agent_ancestor() {
  case "$1" in
    muse.real | muse | muse-bin-* | codex | grok | gemini) return 0 ;;
  esac
  return 1
}

# Printing form of _hook_resolve_ancestor_key. Library code uses the
# resolver; this form exists for the test suites, which compare printed keys.
_hook_agent_ancestor_key() {
  _hook_resolve_ancestor_key || return 1
  printf '%s\n' "$_HOOK_ANCESTOR_KEY"
}

# Session key for state directory isolation. Prefer stable runtime ids. Codex
# and Claude hook commands can inherit an outer session's id when a user
# launches a nested run, so once their JSON has been read its session_id is
# the authoritative key. If Codex does not expose one, managed hooks fall back
# to the long-lived Codex parent process instead of each short-lived hook
# process. Grok injects GROK_SESSION_ID on hook processes. Gemini exports its
# durable GEMINI_SESSION_ID to hook processes only, which tool shells cannot
# rely on, so guard state keys on the parent CLI process both sides can
# resolve (durable telemetry records use the session id; see
# _hook_telemetry_key). Other hook runners
# may only provide a JSON session_id / sessionId on stdin; parsers refresh
# after reading it. Empty or session-less JSON must still fall through to the
# Codex process key; otherwise reading a closed stdin would downgrade an
# already-stable session to this one hook process.
#
# Grok SessionStart does not fire for subagent sessions, so children inherit
# the parent GROK_SESSION_ID (and AGENTGUARD_SESSION_ID copied from it) or fall
# back to grok-$PPID. Child events carry camelCase subagentType; when that is
# present, prefer a distinct JSON sessionId as Grok's child session, otherwise
# suffix the parent key with subagentType so overlapping children do not share
# circuit-breaker or Hive Memory markers with the parent. Parent SessionStart
# and Stop omit subagentType and keep the unsuffixed key.
_hook_refresh_state_dir() {
  local session_key='' input_session='' input_subagent='' input_prompt='' input_event='' ancestor=''
  if [ -n "${_HOOK_INPUT+x}" ]; then
    # Grok's hook envelope is camelCase (sessionId, subagentType); Claude/Codex
    # remain snake_case. Prefer snake_case so an existing runtime stays
    # authoritative if a payload ever contains both. One jq keeps the large
    # PostToolUse payload under the cached-parse jq budget.
    {
      IFS= read -r input_session || true
      IFS= read -r input_subagent || true
      IFS= read -r input_prompt || true
      IFS= read -r input_event || true
    } < <(printf '%s' "$_HOOK_INPUT" | jq -r '
      # One output line per field: strings (and numbers, as before) count, an
      # object or array would print as multi-line JSON so it does not, and
      # CR/LF are removed so a value can never shift the fields after it.
      # split/join rather than gsub: jq 1.6 regex costs ~1 ms on this hot path.
      def line:
        if type == "string" then split("\n") | join("") | split("\r") | join("")
        elif type == "number" then tostring
        else "" end;
      ((.session_id // .sessionId) | line),
      ((.subagent_type // .subagentType) | line),
      ((.prompt_id // .promptId) | line),
      ((.hook_event_name // .hookEventName) | line)
    ' 2>/dev/null)
  fi

  # Precedence note: these launcher ids are mutually exclusive in practice
  # (each launcher exports only its own), so their relative order only
  # matters for synthetic co-occurrence. MUSE ranks below GROK here while
  # `_hook_agent_shell_session_keys` ranks it second; both orders agree
  # whenever at most one launcher id is set, which is the only real case.
  # Codex and Claude both inherit an outer session's ids into a nested launch
  # (`codex exec` or `claude -p` from a tool shell), and Claude's hook command
  # turns the inherited id into AGENTGUARD_SESSION_ID. The payload names the
  # session that actually fired, so it wins: a nested run sharing the outer
  # key would clear the outer's attention flags, and a SessionEnd extension
  # could remove the outer's state. A Claude subagent's payload carries its
  # parent's id, so subagents keep the parent's key.
  if { [ "${AGENTGUARD_NAME:-}" = "codex" ] || [ "${AGENTGUARD_NAME:-}" = "claude" ]; } &&
    [ -n "$input_session" ]; then
    session_key="$input_session"
  elif [ -n "${AGENTGUARD_SESSION_ID:-}" ]; then
    session_key="$AGENTGUARD_SESSION_ID"
  elif [ -n "${CODEX_THREAD_ID:-}" ]; then
    session_key="$CODEX_THREAD_ID"
  elif [ -n "${GROK_SESSION_ID:-}" ]; then
    session_key="$GROK_SESSION_ID"
  elif [ -n "${MUSE_SESSION_ID:-}" ]; then
    session_key="$MUSE_SESSION_ID"
  elif [ "${AGENTGUARD_NAME:-}" != "codex" ] && [ -n "${CLAUDE_CODE_CURRENT_SESSION_ID:-}" ]; then
    session_key="$CLAUDE_CODE_CURRENT_SESSION_ID"
  elif [ "${AGENTGUARD_NAME:-}" != "codex" ] && [ -n "${CLAUDE_CODE_SESSION_ID:-}" ]; then
    session_key="$CLAUDE_CODE_SESSION_ID"
  elif [ -n "$input_session" ]; then
    session_key="$input_session"
  fi

  # The resolvers below run in this shell, so the first one to need the
  # ancestry snapshot caches it for the rest and for every later _agent_name
  # probe in this hook process, even those run inside $().
  if [ -z "$session_key" ] && _hook_resolve_codex_key; then
    session_key="$_HOOK_CODEX_KEY"
  elif [ -z "$session_key" ] && [ "${AGENTGUARD_NAME:-}" = "grok" ]; then
    # Nearest grok ancestor, so hooks spawned through a wrapper resolve the
    # same key as a tool shell in the same session (which cannot see this
    # hook's $PPID). A foreign-runtime ancestor belongs to another session's
    # state, so only a grok-shaped key is accepted here.
    _hook_resolve_ancestor_key 2>/dev/null || true
    ancestor="$_HOOK_ANCESTOR_KEY"
    case "$ancestor" in
      grok-*) session_key="$ancestor" ;;
      *) session_key="grok-$PPID" ;;
    esac
  elif [ -z "$session_key" ] && [ -n "${GEMINI_PROJECT_DIR:-}" ]; then
    _hook_resolve_ancestor_key 2>/dev/null || true
    ancestor="$_HOOK_ANCESTOR_KEY"
    case "$ancestor" in
      gemini-*) session_key="$ancestor" ;;
      *) session_key="gemini-$PPID" ;;
    esac
  fi

  if [ -z "$session_key" ]; then
    # No runtime id anywhere (notably id-less Muse): the stable key is the
    # agent ancestor pid, matching what a tool shell resolves. Only a bare
    # pid is accepted: a namespaced key belongs to another runtime's session.
    # Unreachable processes and disabled detection keep the historical `$$`.
    _hook_resolve_ancestor_key 2>/dev/null || true
    ancestor="$_HOOK_ANCESTOR_KEY"
    case "$ancestor" in
      '' | *-* | *[!0-9]*) session_key="$$" ;;
      *) session_key="$ancestor" ;;
    esac
  fi

  if [ -n "$input_subagent" ]; then
    if [ "${AGENTGUARD_NAME:-}" = "grok" ] ||
      { [ -z "${AGENTGUARD_NAME:-}" ] && [ -n "${GROK_SESSION_ID:-}" ]; }; then
      if [ -n "$input_session" ] &&
        [ "$input_session" != "$session_key" ] &&
        [ "$input_session" != "${GROK_SESSION_ID:-}" ] &&
        [ "$input_session" != "${AGENTGUARD_SESSION_ID:-}" ]; then
        session_key="$input_session"
      else
        # Two concurrent children of the same type share GROK_SESSION_ID
        # and subagentType. promptId is the remaining stable discriminator
        # when Grok does not mint a distinct child sessionId.
        session_key="$session_key:$input_subagent"
        [ -n "$input_prompt" ] && session_key="$session_key:$input_prompt"
      fi
    fi
  fi

  # Env and JSON ids are untrusted input for a path component: a key
  # containing `/` or `..` would escape the state tree for mkdir, counter
  # writes, and marker removal alike, so an unsafe key falls back to this
  # hook process instead of being trusted structurally anywhere downstream.
  _hook_session_key_safe "$session_key" || session_key="$$"

  # Kept for telemetry, which keys durable records by the payload's own id
  # where the state key is process-scoped (see _hook_telemetry_key).
  _HOOK_INPUT_SESSION="$input_session"
  _HOOK_INPUT_EVENT="$input_event"
  _HOOK_SESSION_KEY="$session_key"
  _hook_resolve_state_root "$_HOOK_SESSION_KEY"
  _HOOK_STATE_DIR="$_HOOK_STATE_ROOT/$_HOOK_SESSION_KEY"
  if [ -n "${_HOOK_INPUT+x}" ]; then
    _HOOK_INPUT_STATE_REFRESHED=1
  else
    _HOOK_INPUT_STATE_REFRESHED=''
  fi
}

# String prefilter: does this payload mention any field the state refresh
# reads (`session_id`/`sessionId`, `subagent_type`/`subagentType`,
# `prompt_id`/`promptId`), or a failure event whose name post hooks must echo
# (`_HOOK_INPUT_EVENT`)? A payload mentioning none of them re-resolves the
# exact key the source-time refresh already computed. False positives (a
# command containing the word "session") just take the slow path. Any
# `\uXXXX` escape also takes the slow path, so JSON-escaped key spellings
# (e.g. `ses\u0073ion_id`) cannot false-negative.
_hook_input_has_session_fields() {
  case "${1:-}" in
    *session* | *subagent* | *prompt* | *PostToolUseFailure* | *\\u*) return 0 ;;
    *) return 1 ;;
  esac
}

# Post-input refresh that skips payloads without session fields. Call only
# once hook JSON is available: without session fields the key is provably the
# source-time key, so this marks the input refreshed instead of re-running
# jq plus process probing for the same answer.
_hook_refresh_state_dir_for_input() {
  if _hook_input_has_session_fields "${_HOOK_INPUT:-}"; then
    _hook_refresh_state_dir
  else
    _HOOK_INPUT_STATE_REFRESHED=1
  fi
}

_hook_refresh_state_dir
_hook_capture_stderr

# --- Accumulators (stderr-only, never touch stdout) ---

_hook_block() {
  _HOOK_BLOCKED=1
  _hook_telemetry_note _HOOK_TELEMETRY_BLOCKS "$1"
  printf 'BLOCKED: %s\n' "$1" >&2
}

_hook_warn() {
  local message="$1"
  _hook_telemetry_note _HOOK_TELEMETRY_WARNINGS "$message"
  printf 'WARNING: %s\n' "$message" >&2
  # Successful hook stderr is not a reliable model-visible channel across
  # agents. Warnings are behavioral steer, so carry them through the protocol
  # context too while preserving stderr for logs and human debugging.
  _hook_context "$message"
}

# Ask _hook_finish to answer a PermissionRequest with an allow decision. An
# extension's _hook_block still withdraws it (see _hook_finish).
_hook_allow_permission() {
  _HOOK_PERMISSION_ALLOW=1
}

_hook_remind() {
  local message="$1"
  _hook_telemetry_note _HOOK_TELEMETRY_REMINDERS "$message"
  printf 'REMINDER: %s\n' "$message" >&2
  # Same rationale as _hook_warn: reminders should affect the next model turn,
  # not depend on whether a client happens to surface successful-hook stderr.
  _hook_context "$message"
}

# Parse lifecycle identity once per hook. Missing identities retain the legacy
# contract; explicitly malformed identities must never gain legacy admission.
_hook_turn_identity() {
  [ -z "$_HOOK_TURN_KIND" ] || return 0
  _HOOK_TURN_KIND=legacy
  _hook_hm_read_input
  case "${_HOOK_INPUT:-}" in
    *'"turn_id"'* | *'"turnId"'* | *\\u*)
      local identity
      identity=$(printf '%s' "$_HOOK_INPUT" | jq -er '
        if (has("turn_id") or has("turnId")) | not then "legacy"
        else
          (.session_id // .sessionId // .thread_id // .threadId) as $session |
          (.turn_id // .turnId) as $turn |
          select(($session | type) == "string" and ($turn | type) == "string") |
          select(($session | length) > 0 and ($turn | length) > 0) |
          (($session | length | tostring) + ":" + $session + ":" + $turn) |
          select(length <= 256 and test("^[A-Za-z0-9:._-]+$"))
        end
      ' 2>/dev/null) || identity=''
      case "$identity" in
        '') _HOOK_TURN_KIND=invalid ;;
        legacy) ;;
        *)
          _HOOK_TURN_KIND=tagged
          _HOOK_TURN_TOKEN="$identity"
          ;;
      esac
      ;;
  esac
}

# A failed first tagged rearm may leave a fence without a current-token file.
# Treat that session as managed too, so missing metadata cannot bypass failure
# admission or rearm it through the legacy path.
_hook_attention_managed() {
  local fence
  [ "$_HOOK_TURN_KIND" = legacy ] || return 0
  [ ! -e "$_HOOK_STATE_DIR/attention-turn" ] || return 0
  for fence in "$_HOOK_STATE_DIR"/attention-disabled.*; do
    [ ! -e "$fence" ] || return 0
  done
  return 1
}

# Serialize prompt rearming with the complete Stop publication. The private
# inode stays in place: unlinking it could let waiters lock different files.
# Python locks the inherited open-file description, which the shell and its
# synchronous notifier/writer children retain until publication has finished.
# The kernel releases it even after SIGKILL; no PID/age-based lock theft exists.
# Older hosts without turn identities never enter this path or require Python.
_hook_attention_locked() (
  local _attention_candidate=''
  command -v python3 >/dev/null 2>&1 || return 1
  _hook_mkstate "$_HOOK_STATE_DIR" || return 1
  umask 077
  exec 9>>"$_HOOK_STATE_DIR/attention-lock" || return 1
  python3 - <<'PYLOCK' || return 1
import fcntl
import time

deadline = time.monotonic() + 1
while True:
    try:
        fcntl.flock(9, fcntl.LOCK_EX | fcntl.LOCK_NB)
        break
    except BlockingIOError:
        if time.monotonic() >= deadline:
            raise SystemExit(1)
        time.sleep(0.01)
PYLOCK
  # Candidate ownership is invocation-local; a signal cannot remove another
  # prompt's replacement. FD 9 closes automatically on every exit path.
  trap '[ -z "$_attention_candidate" ] || rm -f -- "$_attention_candidate"' EXIT
  "$@"
)

# Failure fences have unique names because they can be published by a prompt
# that times out while another reset owns the lock. A successful reset clears
# only the fences it observed on entry, never a newer prompt's failure.
_hook_attention_disable() {
  mktemp "$_HOOK_STATE_DIR/attention-disabled.XXXXXX" >/dev/null 2>&1 || true
}

_hook_prompt_cycle_write() {
  local current="$_HOOK_STATE_DIR/attention-turn"
  local fences=("$_HOOK_STATE_DIR"/attention-disabled.*)
  _attention_candidate=$(mktemp "$_HOOK_STATE_DIR/.attention-turn.XXXXXX") || {
    _hook_attention_disable
    return 1
  }
  if ! printf '%s\n' "$_HOOK_TURN_KIND:$_HOOK_TURN_TOKEN" >"$_attention_candidate" ||
    ! mv -f -- "$_attention_candidate" "$current"; then
    rm -f -- "$_attention_candidate"
    _attention_candidate=''
    _hook_attention_disable
    return 1
  fi
  _attention_candidate=''
  rm -f -- "${fences[@]}"
  rm -rf "$_HOOK_STATE_DIR/prompt-cycle" 2>/dev/null || true
}

_hook_prompt_cycle_reset() {
  # Child/background prompts sharing the host process must not rearm the
  # foreground turn's bell or discard its continuation/deduplication markers.
  _hook_activity_is_foreground || return 0
  _hook_turn_identity
  if _hook_attention_managed; then
    _hook_attention_locked _hook_prompt_cycle_write || {
      # A timed-out reset must not leave the previous turn admitted while the
      # host proceeds with new work. Only a later successful reset clears this.
      _hook_attention_disable
    }
  else
    # UserPromptSubmit remains the historical request boundary on older hosts.
    rm -rf "$_HOOK_STATE_DIR/prompt-cycle" 2>/dev/null || true
  fi
}

# Called only under the attention lock, including continuation-marker writes.
_hook_attention_is_current() {
  local current='' fence
  for fence in "$_HOOK_STATE_DIR"/attention-disabled.*; do
    [ ! -e "$fence" ] || return 1
  done
  IFS= read -r current <"$_HOOK_STATE_DIR/attention-turn" 2>/dev/null || return 1
  [ "$_HOOK_TURN_KIND" != invalid ] &&
    [ "$current" = "$_HOOK_TURN_KIND:$_HOOK_TURN_TOKEN" ]
}

_hook_mark_once() {
  local dir="$1" key="$2" marker
  marker="$dir/$key"
  [ ! -e "$marker" ] || return 1

  # If state cannot be written, fail open and show the reminder or warning.
  # Missing a de-duplication marker is less harmful than silently dropping
  # behavioral steer. The directory test spares the subshell and mkdir once
  # the directory exists (a Stop marks one per unwatched key).
  [ -d "$dir" ] || _hook_mkstate "$dir" || return 0
  : >"$marker" 2>/dev/null || true
  return 0
}

_hook_once_per_prompt() {
  _hook_mark_once "$_HOOK_STATE_DIR/prompt-cycle" "$1"
}

_hook_once_per_session() {
  _hook_mark_once "$_HOOK_STATE_DIR" "$1"
}

# Return whether the current host identifies this Stop as a continuation. Keep
# raw payload vocabulary behind one predicate so launchers never grow
# agent-specific branches as compatible runtimes evolve.
_hook_stop_active() {
  [ -n "${_HOOK_INPUT:-}" ] || return 1
  command -v jq >/dev/null 2>&1 || return 1
  printf '%s' "$_HOOK_INPUT" |
    jq -e '.stop_hook_active == true or .stopHookActive == true' >/dev/null 2>&1
}

# Atomically claim the one audible notification in a prompt cycle. Unlike
# behavioral reminders, sound must fail silent when state cannot be persisted;
# failing open here would recreate the repeated-bell failure under concurrency
# or a temporarily unavailable state root.
#
# The claim is the shell's own exclusive create (noclobber opens with
# O_EXCL), not an external mkdir: a mkdir implementation that tests for the
# directory before creating it, or reports success when a racer created it
# first, lets several concurrent callbacks ring (seen on a CI image whose
# coreutils is a reimplementation). It also spares a fork. A claim left as a
# directory by an older release still counts: the redirect cannot open it.
_hook_stop_claim_notification() {
  local dir="$_HOOK_STATE_DIR/prompt-cycle" claimed=1 noclobber=''
  _hook_mkstate "$dir" || return 1
  case "$-" in *C*) noclobber=1 ;; esac
  set -C
  { : >"$dir/stop-notified"; } 2>/dev/null && claimed=0
  [ -n "$noclobber" ] || set +C
  return "$claimed"
}

# Return whether this Stop ends the user's foreground turn. SubagentStop does
# not: Grok still delivers it through agent-hook-stop because that launcher is
# the empty-JSON gate.
_hook_stop_is_foreground() {
  local child_type='' event_name=''
  if [ -z "$_HOOK_STOP_FOREGROUND" ]; then
    _HOOK_STOP_FOREGROUND=1
    _hook_hm_read_input
    if ! _hook_activity_is_foreground; then
      _HOOK_STOP_FOREGROUND=0
    elif [ -n "${_HOOK_INPUT+x}" ]; then
      child_type=$(printf '%s' "$_HOOK_INPUT" | jq -r '.subagent_type // .subagentType // empty' 2>/dev/null) || child_type=''
      if [ -n "$child_type" ]; then
        _HOOK_STOP_FOREGROUND=0
      else
        event_name=$(printf '%s' "$_HOOK_INPUT" | jq -r '.hookEventName // .hook_event_name // empty' 2>/dev/null) || event_name=''
        case "$event_name" in
          SubagentStop | subagent_stop | SubagentEnd | subagent_end) _HOOK_STOP_FOREGROUND=0 ;;
        esac
      fi
    fi
  fi
  [ "$_HOOK_STOP_FOREGROUND" = 1 ]
}

# Return success once per foreground prompt cycle so a completed response can
# notify without repeated Stop callbacks ringing for background continuations.
# AgentGuard state is canonical across runtimes; stop_hook_active is only an
# additional recursion guard when a host exposes that compatible field. It
# cannot guard a continuation AgentGuard's own Stop caused: that Stop stayed
# silent, so the flagged Stop that follows may be the turn's real end. Call
# this only for a Stop that does not continue (see _hook_stop_continues).
_hook_stop_should_notify() {
  _hook_stop_is_foreground || return 1
  if _hook_stop_active && ! _hook_stop_was_continued; then
    return 1
  fi
  _hook_stop_claim_notification && return 0
  # The cycle's bell was already taken: a turn that started without a prompt
  # (a teammate message, a background task, a scheduled wakeup) ends here.
  _HOOK_STOP_CLAIM_LOST=1
  return 1
}

# Record that this foreground Stop's response kept the turn going, so a later
# Stop in the same prompt cycle can still ring although the host flags it as a
# continuation. A failed write only costs that bell; it never adds one.
_hook_stop_mark_continued() {
  local dir="$_HOOK_STATE_DIR/prompt-cycle"
  _hook_mkstate "$dir" || return 0
  : >"$dir/stop-continued" 2>/dev/null || true
}

_hook_stop_was_continued() {
  [ -e "$_HOOK_STATE_DIR/prompt-cycle/stop-continued" ]
}

# Arm the Stop hook so it settles the turn on every exit, not just through the
# launcher's own decision: an extension can crash, call exit, or be signalled
# by a host timeout, and the old pre-extension bell covered those paths.
# Deliberately no HUP/TERM traps: once an EXIT trap exists, non-interactive
# Bash (3.2 included) runs it on those signals at once, even mid-command,
# while a trap of our own would wait for the running command to return.
# SIGKILL cannot be caught at all.
_hook_stop_arm() {
  _HOOK_STOP_PENDING=1
}

# Ring and clear the busy mark when this foreground Stop ends the turn, or mark
# it continued so its flagged follow-up can still ring. $1 is 1 when the Stop's
# response keeps the agent working. Pending clears last, so a signal midway
# lets _hook_exit finish the job; the bell claim and the idempotent clear make
# a repeat harmless.
_hook_stop_settle() {
  local settled=0
  if _hook_stop_is_foreground; then
    _hook_turn_identity
    if [ "$1" != 1 ] && _hook_stop_background_live; then
      _HOOK_STOP_HOLD_BUSY=1
    fi
    if _hook_attention_managed; then
      if _hook_attention_locked _hook_stop_settle_current "$1"; then
        settled=1
      fi
    else
      _hook_stop_settle_current "$1"
      settled=1
    fi
    # Modern markers can independently settle their exact busy token when the
    # notification transaction fails. Never retry an old provider's untagged
    # clear here: only successful locked/current settlement grants that proof.
    if [ "$1" != 1 ] && [ "$settled" != 1 ]; then
      _hook_stop_clear_busy
    fi
  fi
  _HOOK_STOP_PENDING=''
}

# Return whether this root Claude Stop leaves a background shell (Monitor
# included) or subagent running. Claude wakes the lead with a new turn when
# each one finishes, so this Stop is an interim one: the busy mark holds, and
# the bell waits for the Stop that leaves no such work, or for the idle
# prompt (which backstops unbounded shells). The snapshot lists only running
# tasks; teammates (listed while idle), workflows and unknown types never
# count. A builtin prefilter keeps a Stop without such tasks fork-free.
_hook_stop_background_live() {
  local agent=''
  case "${_HOOK_INPUT:-}" in
    *'"background_tasks"'*) ;;
    *) return 1 ;;
  esac
  case "$_HOOK_INPUT" in
    *'"shell"'* | *'"subagent"'*) ;;
    *) return 1 ;;
  esac
  _hook_agent_name agent
  [ "$agent" = claude ] || return 1
  command -v jq >/dev/null 2>&1 || return 1
  printf '%s' "$_HOOK_INPUT" | jq -e '
    (.hook_event_name // .hookEventName) == "Stop"
    and (.background_tasks | type == "array")
    and any(.background_tasks[]; type == "object"
      and (.type == "shell" or .type == "subagent")
      and .status != "completed" and .status != "failed" and .status != "killed")
  ' >/dev/null 2>&1
}

_hook_stop_clear_busy() {
  case "$_HOOK_TURN_KIND" in
    invalid) return 0 ;;
    legacy)
      # Missing identity cannot become an untagged clear against known tagged
      # work, including independently installed older marker implementations.
      if _hook_attention_managed; then
        _hook_attention_is_current || return 0
      fi
      ;;
  esac
  _hook_pane_busy clear token-only
}

_hook_stop_settle_current() {
  if _hook_attention_managed; then
    _hook_attention_is_current || return 1
  fi
  if [ "$1" = 1 ]; then
    _hook_stop_mark_continued
  elif [ -n "$_HOOK_STOP_HOLD_BUSY" ]; then
    # An interim Stop neither rings nor claims the cycle's bell, which the
    # Stop that leaves no background work or the idle prompt then rings once.
    # Only a cycle that already rang needs the idle prompt's ring for this
    # silent end, as after a lost claim; an unconditional marker would let a
    # later idle prompt ring a second time. A claim an older release left as
    # a directory counts too. Background children keep their own attention.
    [ ! -e "$_HOOK_STATE_DIR/prompt-cycle/stop-notified" ] ||
      : >"$_HOOK_STATE_DIR/prompt-cycle/stop-silent" 2>/dev/null || true
    _hook_attention_clear sticky root
    _hook_pane_busy clear
  else
    if _hook_stop_should_notify; then
      # Done replaces any sticky kind on the pane, so only the flag goes.
      [ ! -e "$_HOOK_STATE_DIR/attention-sticky" ] ||
        rm -f -- "$_HOOK_STATE_DIR/attention-sticky" 2>/dev/null || true
      _hook_attention_notify "done" || true
    else
      if [ -n "${_HOOK_STOP_CLAIM_LOST:-}" ]; then
        # Leave that silent end to Claude's idle prompt, which rings for it
        # once (see _hook_attention_claim_ring_current), as it did before the
        # idle prompt stopped ringing after every turn.
        : >"$_HOOK_STATE_DIR/prompt-cycle/stop-silent" 2>/dev/null || true
      fi
      _hook_attention_clear sticky
    fi
    _hook_pane_busy clear
  fi
}

# Settle a Stop that exits before the launcher decided. Only a block that
# _hook_finish emitted continues the turn; the exit status cannot tell: after
# a signal, the EXIT trap sees the last command's status while the host sees
# the signal. Anything else (a crash, a raw exit, a signal) ends the turn; an
# extension that exits 2 itself instead of calling _hook_block therefore gets
# the bell and busy clear although the host continues.
_hook_stop_settle_exit() {
  # An empty first read already waited on stdin; a payload-less Stop is
  # foreground, so do not wait again (as telemetry avoids).
  if [ -z "${_HOOK_INPUT+x}" ] && [ -n "$_HOOK_INPUT_ATTEMPTED" ]; then
    _HOOK_STOP_FOREGROUND=1
  fi
  if [ -n "$_HOOK_EMITTED" ] && _hook_stop_continues; then
    _hook_stop_settle 1
  else
    _hook_stop_settle 0
  fi
}

# Return whether this Stop hook's response keeps the agent working. A block
# exits 2, which continues the turn, except on Codex, where _hook_finish keeps
# Stop fail-open, and on hosts whose adapter sets AGENTGUARD_STOP_BLOCK_ENDS_TURN
# because they log a Stop's exit 2 and end the turn anyway (OpenCode, under
# whatever runtime name it is configured with). A host that ignores exit 2
# without declaring it loses the bell when an extension blocks.
_hook_stop_continues() {
  [ -n "$_HOOK_BLOCKED" ] || return 1
  _hook_flag_enabled "${AGENTGUARD_STOP_BLOCK_ENDS_TURN:-}" && return 1
  local _stop_agent_name
  _hook_agent_name _stop_agent_name
  [ "$_stop_agent_name" != codex ]
}

# Return whether this event ends the foreground turn without a Stop callback:
# a failed request (StopFailure) or a user interrupt (Interrupt). A subagent's
# event (OpenCode reports one under the root session with agent_id) ends only
# the child, and OpenCode's "superseded" Interrupt arrives after the steering
# prompt that replaced the turn, so neither ends it. The telemetry hook runs on
# every tool call, so a substring prefilter skips jq for ordinary payloads.
_hook_turn_aborted() {
  case "${_HOOK_INPUT:-}" in
    *StopFailure* | *StopCancelled* | *Interrupt*) ;;
    *) return 1 ;;
  esac
  command -v jq >/dev/null 2>&1 || return 1
  printf '%s' "$_HOOK_INPUT" | jq -e '
    ((.hook_event_name // .hookEventName) |
      . == "StopFailure" or . == "StopCancelled" or . == "Interrupt")
    and (.agent_id // .agentId) == null
    and .reason != "superseded"
  ' >/dev/null 2>&1
}

# Attention kinds. term-notify-sound sets the pane's pending mark to a kind:
# done (a turn finished), waiting (the agent needs an answer) or blocked (the
# turn died). A glance acknowledges done; waiting and blocked are sticky, so
# the hooks clear them once the agent moves on. The per-session flag
# attention-sticky records "<kind> <actor>" for a sticky mark this session
# raised (actor: root, or the child agent_id), so the per-tool clear costs a
# single builtin test while nothing is sticky. Marks are set before the flag
# and the flag is removed before the mark is cleared: a race can leave a
# stale flag, which costs one harmless conditional clear, but never an
# untracked sticky mark.

# Ring with attention kind $1. Succeeds only when the provider accepted the
# kind. An older tmux-tools rejects --kind with 64 before ringing, so retry
# once without it: the bell and a plain pending mark still land, as before.
_hook_attention_notify() {
  _hook_hm_backend && return 1
  local status=0
  term-notify-sound --owner "$PPID" --kind "$1" >/dev/null 2>&1 || status=$?
  [ "$status" = 64 ] || return "$status"
  term-notify-sound --owner "$PPID" >/dev/null 2>&1 || true
  return 1
}

# Store the flag's actor for payload agent id $2 in the variable named by $1.
# Ids outside the flag's word charset collapse to one placeholder, which only
# costs a waiting clear by a different odd-named child.
_hook_attention_actor() {
  case "$2" in
    '') printf -v "$1" root ;;
    *[!A-Za-z0-9._:-]*) printf -v "$1" child ;;
    *) printf -v "$1" '%s' "$2" ;;
  esac
}

# Ring sticky kind $1 for actor $2, then record the flag when the provider
# accepted the kind. A legacy fallback marks plain pending, which a glance
# acknowledges, so it gets no flag. $3, when given, fingerprints the tool
# whose permission prompt this is (see _hook_attention_tool_done); every
# raise rewrites or drops that record, so it never outlives its prompt.
_hook_attention_raise() {
  _hook_attention_notify "$1" || return 0
  _hook_mkstate "$_HOOK_STATE_DIR" || return 0
  if [ -n "${3:-}" ]; then
    _hook_write_atomic "$_HOOK_STATE_DIR/attention-tool" "$2 $3" || true
  elif [ -e "$_HOOK_STATE_DIR/attention-tool" ]; then
    rm -f -- "$_HOOK_STATE_DIR/attention-tool" 2>/dev/null || true
  fi
  _hook_write_atomic "$_HOOK_STATE_DIR/attention-sticky" "$1 $2" || true
}

# Raise sticky kind $1 for actor $2 (tool fingerprint $3, optional) from a
# notification, never losing the
# bell or its flag. A permission request blocks its turn, so it is never
# stale: a turn the hooks did not see start (a Codex turn without a prompt
# submit, a steer) still raises normally, because a mark without its flag
# would outlive every clear. With turn identities, a root notification takes
# the attention lock only so its flag write cannot interleave with a prompt's
# rearm, after which the prompt's own clear retires it. Child activity is not
# serialized; neither is a notification whose lock is unavailable.
_hook_attention_raise_fenced() {
  if [ "$2" = root ] || [ "$2" = any ]; then
    _hook_turn_identity
    if [ "$_HOOK_TURN_KIND" = tagged ] && _hook_attention_managed; then
      _hook_attention_locked _hook_attention_raise "$1" "$2" "${3:-}" && return 0
    fi
  fi
  _hook_attention_raise "$1" "$2" "${3:-}"
}

# Store in the variable named by $1 the attention actor of this payload:
# root, a child id, or background (a transcript-less Codex session or a Muse
# side session, the in-process background agents _hook_activity_is_foreground
# excludes). $2, when given, is the child id the caller already routed
# (agent-hook-telemetry routes Muse children); otherwise the same detectors
# run here: agent_id or agentId, then Muse's child session routing
# (child_session_id names the child on its SubagentStop).
_hook_attention_payload_actor() {
  local _aa_child="${2-}" _aa_sid='' _aa_agent=''
  _hook_agent_name _aa_agent
  if [ $# -lt 2 ]; then
    case "${_HOOK_INPUT:-}" in
      *'"agent_id"'* | *'"agentId"'* | *\\u*)
        _aa_child=$(printf '%s' "$_HOOK_INPUT" |
          jq -r '(.agent_id // .agentId // empty) | strings' 2>/dev/null) || _aa_child=''
        ;;
    esac
    if [ -z "$_aa_child" ] && [ "$_aa_agent" = muse ] &&
      [ -e "$_HOOK_STATE_DIR/muse-child-session" ]; then
      _aa_sid=$(printf '%s' "${_HOOK_INPUT:-}" |
        jq -r '(.child_session_id | strings) // (.session_id | strings) // empty' 2>/dev/null) || _aa_sid=''
      if [ -n "$_aa_sid" ] && { [ "$_aa_sid" != "$_HOOK_SESSION_KEY" ] ||
        [ -e "$_HOOK_STATE_DIR/muse-child/child.$_HOOK_SESSION_KEY" ]; }; then
        _aa_child="$_aa_sid"
      fi
    fi
  fi
  if [ -n "$_aa_child" ]; then
    _hook_attention_actor "$1" "$_aa_child"
  elif [ "$_aa_agent" = codex ] && ! _hook_activity_is_foreground; then
    printf -v "$1" background
  elif [ "$_aa_agent" = muse ] && _hook_muse_side_session; then
    # Not the coarse foreground veto: while a Muse child runs it also vetoes
    # the root's own tools, which must still clear the root's marks.
    printf -v "$1" background
  else
    printf -v "$1" root
  fi
}

# Clear this session's sticky mark when its flag records kind $1 (waiting, or
# sticky for either) raised by actor $2 (any actor when omitted). A flag whose
# actor is "any" (a notification that cannot name its actor: a Claude
# elicitation, or a permission prompt with no recent PermissionRequest)
# matches every actor. The clear is
# conditional on the pane's current kind, so a newer done or failed mark
# survives. An older tmux-tools rejects --if with 64; a plain clear would
# erase those unseen marks, so the flag just goes and the mark waits for a
# glance.
_hook_attention_clear() {
  local flag="$_HOOK_STATE_DIR/attention-sticky" kind='' actor=''
  [ -e "$flag" ] || return 0
  IFS=' ' read -r kind actor <"$flag" 2>/dev/null || true
  if [ -n "${2:-}" ] && [ "$actor" != "$2" ] && [ "$actor" != any ]; then
    return 0
  fi
  if [ "$1" = waiting ] && [ "$kind" != waiting ]; then
    return 0
  fi
  rm -f -- "$flag" 2>/dev/null || true
  command -v term-pane-mark >/dev/null 2>&1 || return 0
  term-pane-mark clear pending --if "$1" --owner "$PPID" >/dev/null 2>&1 || true
}

# Claude's permission_prompt Notification names no agent_id, a subagent's
# included, but the PermissionRequest that precedes it does, about 6 s
# earlier. That request records "<epoch> <actor> <tool>" in
# attention-request (the tool fingerprint below, empty without a tool
# name); it raises nothing itself, since another hook may resolve the
# request before any prompt shows. The record is not consumed: a prompt can
# notify more than once, and with one sticky flag per session the newest
# request is the best guess for each later notification. Two actors
# requesting within the window can still be confused; the newer one wins.
_HOOK_ATTENTION_REQUEST_TTL=60

# jq definition of a tool call's fingerprint: its tool name and a hash of
# its tool_input, so the PostToolUse of the tool a permission prompt asked
# about can be told from a parallel sibling's. No payload carries a call id
# on PermissionRequest. Fields an agent adds on only one side are left out:
# Codex's request adds a description of its own, and Claude's answered
# question adds answers and annotations. The hash covers the length and the
# first and last 2048 characters, which keeps a large Write's request cheap;
# the modulus keeps jq 1.6's arithmetic exact. Empty without a tool name.
# shellcheck disable=SC2016 # jq variables, not shell expansions.
_HOOK_ATTENTION_TOOL_FP_JQ='
  def attention_tool_fp:
    (.tool_name // .toolName) as $n
    | if ($n | type) != "string" or $n == "" then ""
      else
        ($n + "\u0000" + ((.tool_input // .toolInput)
          | if type == "object" then del(.description, .answers, .annotations) else . end
          | tojson)) as $s
        | ($s[0:2048] + $s[-2048:] | explode
          | reduce .[] as $c (5381; (. * 33 + $c) % 16777213)) as $h
        | "\($s | length)-\($h)"
      end;
'

# Store in the variables named by $1 and $2 this tool payload's agent id
# (empty for none; a line break, which no actor word allows, becomes "/")
# and its tool fingerprint, with one jq.
_hook_attention_tool_identity() {
  local _ti_child='' _ti_fp=''
  {
    IFS= read -r _ti_child || true
    IFS= read -r _ti_fp || true
  } < <(printf '%s' "${_HOOK_INPUT:-}" | jq -r "$_HOOK_ATTENTION_TOOL_FP_JQ"'
    ((.agent_id // .agentId // "")
      | if type == "string" then split("\n") | join("/") | split("\r") | join("/") else "" end),
    attention_tool_fp
  ' 2>/dev/null)
  printf -v "$1" '%s' "$_ti_child"
  printf -v "$2" '%s' "$_ti_fp"
}

# Store in the variable named by $1 this tool payload's attention actor,
# given its agent id $2 from _hook_attention_tool_identity: the same answer
# as _hook_attention_payload_actor, without parsing agent_id again.
_hook_attention_tool_actor() {
  if [ -n "$2" ]; then
    _hook_attention_payload_actor "$1" "$2"
  else
    _hook_attention_payload_actor "$1"
  fi
}

# Record this PermissionRequest's actor and tool for the notification it
# may lead to. One jq and one small write, on an event that only fires for
# permission checks.
_hook_attention_note_request() {
  local _nr_child='' _nr_fp='' _nr_actor='' _nr_now=''
  _hook_attention_tool_identity _nr_child _nr_fp
  _hook_attention_tool_actor _nr_actor "$_nr_child"
  _hook_now _nr_now || return 0
  _hook_mkstate "$_HOOK_STATE_DIR" || return 0
  _hook_write_atomic "$_HOOK_STATE_DIR/attention-request" \
    "$_nr_now $_nr_actor${_nr_fp:+ $_nr_fp}" || true
}

# Store in the variable named by $1 the actor of this session's latest
# PermissionRequest when it was recorded within the last
# _HOOK_ATTENTION_REQUEST_TTL seconds, and its tool fingerprint (empty when
# it has none) in the variable named by $2 when given; fail when there is
# no such record.
_hook_attention_request_actor() {
  local _ra_file="$_HOOK_STATE_DIR/attention-request" _ra_at='' _ra_actor='' _ra_fp=''
  local _ra_now='' _ra_age
  [ -f "$_ra_file" ] || return 1
  IFS=' ' read -r _ra_at _ra_actor _ra_fp <"$_ra_file" 2>/dev/null || return 1
  case "$_ra_at" in
    '' | *[!0-9]* | ????????????????*) return 1 ;;
  esac
  case "$_ra_actor" in
    '' | any | *[!A-Za-z0-9._:-]*) return 1 ;;
  esac
  case "$_ra_fp" in
    *[!0-9-]*) _ra_fp='' ;;
  esac
  _hook_now _ra_now || return 1
  _ra_age=$((10#$_ra_now - 10#$_ra_at))
  [ "$_ra_age" -ge 0 ] && [ "$_ra_age" -le "$_HOOK_ATTENTION_REQUEST_TTL" ] || return 1
  printf -v "$1" '%s' "$_ra_actor"
  [ -z "${2:-}" ] || printf -v "$2" '%s' "$_ra_fp"
}

# The prompted tool returning: clear the waiting mark its actor raised. A
# permission prompt raised with a tool fingerprint (attention-tool) cannot
# be answered later than its own tool returns, so this retires the mark as
# soon as the approved tool finishes or the question's answer lands, instead
# of at the actor's next tool. Only that tool's result clears: a parallel
# sibling of the same actor returns while the dialog is still open. A prompt
# without a fingerprint (a question, OpenCode, Gemini, a stale request) waits
# for the other clearers, and an elicitation also for its answer
# notification (_hook_attention_elicitation_done). Callers test the flag
# first, so tools pay nothing while nothing is sticky, and a flag without a
# fingerprint costs no jq.
_hook_attention_tool_done() {
  local _td_event="${_HOOK_INPUT_EVENT:-}" _td_tool="$_HOOK_STATE_DIR/attention-tool"
  local _td_want_actor='' _td_want_fp='' _td_kind='' _td_flag_actor='' _td_child='' _td_fp=''
  local _td_actor=''
  if [ -z "$_td_event" ]; then
    _td_event=$(printf '%s' "${_HOOK_INPUT:-}" |
      jq -r '.hook_event_name // .hookEventName // empty' 2>/dev/null) || _td_event=''
  fi
  case "$_td_event" in
    PostToolUse | PostToolUseFailure) ;;
    *) return 0 ;;
  esac
  [ -f "$_td_tool" ] || return 0
  IFS=' ' read -r _td_want_actor _td_want_fp <"$_td_tool" 2>/dev/null || true
  # An elicitation's record is no tool's: its answer notification clears it.
  case "$_td_want_fp" in '' | *[!0-9-]*) return 0 ;; esac
  IFS=' ' read -r _td_kind _td_flag_actor <"$_HOOK_STATE_DIR/attention-sticky" 2>/dev/null || true
  [ "$_td_kind" = waiting ] && [ "$_td_flag_actor" = "$_td_want_actor" ] || return 0
  _hook_attention_tool_identity _td_child _td_fp
  [ "$_td_fp" = "$_td_want_fp" ] || return 0
  _hook_attention_tool_actor _td_actor "$_td_child"
  [ "$_td_actor" = "$_td_want_actor" ] || return 0
  _hook_attention_clear waiting "$_td_actor"
}

# The attention-tool record of a waiting mark an MCP elicitation raised, in
# place of a tool fingerprint (fingerprints are digits and a dash).
_HOOK_ATTENTION_ELICITATION=elicitation

# The answer to an MCP elicitation (Claude's elicitation_response or
# elicitation_complete notification) from actor $1: clear the waiting mark
# when an elicitation from that actor raised it. Every raise rewrites or
# drops attention-tool, so a permission prompt or question raised since
# keeps its mark, and an answer whose dialog never notified clears nothing.
# Builtins only.
_hook_attention_elicitation_done() {
  local _ed_actor='' _ed_what='' _ed_kind='' _ed_flag_actor=''
  [ -e "$_HOOK_STATE_DIR/attention-sticky" ] || return 0
  # A failed input redirection reports before 2>/dev/null applies.
  [ -f "$_HOOK_STATE_DIR/attention-tool" ] || return 0
  IFS=' ' read -r _ed_actor _ed_what <"$_HOOK_STATE_DIR/attention-tool" 2>/dev/null || true
  [ "$_ed_what" = "$_HOOK_ATTENTION_ELICITATION" ] && [ "$_ed_actor" = "$1" ] || return 0
  IFS=' ' read -r _ed_kind _ed_flag_actor <"$_HOOK_STATE_DIR/attention-sticky" 2>/dev/null || true
  [ "$_ed_kind" = waiting ] && [ "$_ed_flag_actor" = "$1" ] || return 0
  _hook_attention_clear waiting "$1"
}

# Clear kind $1 for foreground activity only (prompt, Stop, Interrupt,
# session end): a child or background session sharing the process has not
# moved the user's agent on. The flag test runs first, so sessions without a
# sticky mark keep their hook budget.
_hook_attention_clear_foreground() {
  [ -e "$_HOOK_STATE_DIR/attention-sticky" ] || return 0
  _hook_activity_is_foreground || return 0
  _hook_attention_clear "$1"
}

# Clear the waiting mark a child raised once that child's turn ends: its
# SubagentStop, or the StopFailure a failed child sends instead. Call it
# before the event retires the child's routing state.
_hook_attention_child_end() {
  local actor=''
  [ -e "$_HOOK_STATE_DIR/attention-sticky" ] || return 0
  _hook_attention_payload_actor actor
  case "$actor" in root | background) return 0 ;; esac
  _hook_attention_clear waiting "$actor"
}

# Ring kind $1 for the root agent only if it wins this prompt cycle's one
# bell, the claim a ringing Stop holds, under the same attention fence as a
# Stop. Succeeds when this call won the claim.
_hook_attention_claim_ring() {
  _hook_activity_is_foreground || return 1
  _hook_turn_identity
  if _hook_attention_managed; then
    _hook_attention_locked _hook_attention_claim_ring_current "$1"
  else
    _hook_attention_claim_ring_current "$1"
  fi
}

_hook_attention_claim_ring_current() {
  if _hook_attention_managed; then
    _hook_attention_is_current || return 1
  fi
  # A Stop that lost the cycle's bell left its silent end to the idle prompt;
  # unlinking the marker is atomic, so only one idle prompt rings for it.
  if [ "$1" = "done" ] && [ -e "$_HOOK_STATE_DIR/prompt-cycle/stop-silent" ] &&
    rm -- "$_HOOK_STATE_DIR/prompt-cycle/stop-silent" 2>/dev/null; then
    :
  else
    _hook_stop_claim_notification || return 1
  fi
  if [ "$1" = "done" ]; then
    # Done replaces any sticky kind on the pane, so only the flag goes.
    [ ! -e "$_HOOK_STATE_DIR/attention-sticky" ] ||
      rm -f -- "$_HOOK_STATE_DIR/attention-sticky" 2>/dev/null || true
    _hook_attention_notify "done" || true
  else
    _hook_attention_raise "$1" root
  fi
  return 0
}

# Settle attention for a root turn that ended without Stop (see
# _hook_turn_aborted, which the caller already checked). A failed request
# (StopFailure) rings blocked when it wins the prompt cycle's bell; any other
# end, or a failure that lost the claim, leaves no sticky kind behind.
_hook_attention_turn_aborted() {
  local event=''
  _hook_activity_is_foreground || return 0
  case "${_HOOK_INPUT:-}" in
    *StopFailure*)
      event=$(printf '%s' "$_HOOK_INPUT" |
        jq -r '.hook_event_name // .hookEventName // empty' 2>/dev/null) || event=''
      ;;
  esac
  if [ "$event" = StopFailure ] && command -v term-notify-sound >/dev/null 2>&1 &&
    _hook_attention_claim_ring blocked; then
    return 0
  fi
  _hook_attention_clear sticky
}

# Muse-only child tracking for the foreground veto below. Production Muse runs
# every hook under one session key (MUSE_SESSION_ID), so a child's
# SubagentStart marker lands in the root's own state dir. Each active child
# therefore owns one entry under muse-child/, and the veto marker is lifted
# once the last visiting child stops; without the drain, the first subagent
# of a session would silence every later bell and freeze the busy mark on.
# A child that owns its state dir (its id is the session key) keeps the
# historical sticky marker: its follow-up tools arrive without a new
# SubagentStart and still need the veto to route as child work. A pre-fix
# bare marker (no entries dir) drains on the first visiting Stop, which
# heals single-child sessions exactly and may release one turn early while
# legacy siblings still run — strictly better than stuck forever.
_hook_muse_child_id() {
  local _muse_child_raw='' _muse_child_stripped=''
  [ "${AGENTGUARD_NAME:-}" = muse ] || return 1
  [ -n "${_HOOK_INPUT:-}" ] || return 1
  command -v jq >/dev/null 2>&1 || return 1
  _muse_child_raw=$(printf '%s' "$_HOOK_INPUT" |
    jq -r '(.child_session_id | strings) // (.session_id | strings) // empty' 2>/dev/null) || return 1
  # Reject rather than normalize: collapsing distinct payloads onto one entry
  # would undercount concurrent children.
  _muse_child_stripped=${_muse_child_raw//$'\r'/}
  _muse_child_stripped=${_muse_child_stripped//$'\n'/}
  [ "$_muse_child_stripped" = "$_muse_child_raw" ] || return 1
  _hook_session_key_safe "$_muse_child_raw" || return 1
  printf -v "$1" '%s' "$_muse_child_raw"
}

# Whether any Muse child entry is recorded. Entry names carry a fixed prefix,
# so no entry can be a dotfile the glob would miss.
_hook_muse_child_active() {
  local _muse_child_entry
  [ -d "$_HOOK_STATE_DIR/muse-child" ] || return 1
  for _muse_child_entry in "$_HOOK_STATE_DIR/muse-child"/*; do
    [ -e "$_muse_child_entry" ] || continue
    return 0
  done
  return 1
}

_hook_muse_child_begin() {
  local _muse_child_id=''
  [ "${AGENTGUARD_NAME:-}" = muse ] || return 0
  _hook_hm_read_input
  _hook_mkstate "$_HOOK_STATE_DIR" || return 1
  # Entry before veto: a concurrent last-Stop that scans between the two
  # still converges, because the veto touch below lands after its removal.
  if _hook_muse_child_id _muse_child_id; then
    if _hook_mkstate "$_HOOK_STATE_DIR/muse-child"; then
      : >"$_HOOK_STATE_DIR/muse-child/child.$_muse_child_id" 2>/dev/null || true
    fi
  fi
  # Untracked children (no jq, malformed id, unwritable entries) keep the
  # historical sticky veto: a Start was observed, so silence errs safe.
  : >"$_HOOK_STATE_DIR/muse-child-session" 2>/dev/null || true
}

_hook_muse_child_end() {
  local _muse_child_id=''
  [ "${AGENTGUARD_NAME:-}" = muse ] || return 0
  _hook_hm_read_input
  _hook_muse_child_id _muse_child_id || return 0
  # An owning child keeps its entry with its sticky marker: the entry both
  # preserves follow-up routing and marks the dir as child-owned, so later
  # prompts know not to reap tracking that is still live.
  [ "$_muse_child_id" != "$_HOOK_SESSION_KEY" ] || return 0
  rm -f -- "$_HOOK_STATE_DIR/muse-child/child.$_muse_child_id" 2>/dev/null || true
  if _hook_muse_child_active; then
    return 0
  fi
  rm -f -- "$_HOOK_STATE_DIR/muse-child-session" 2>/dev/null || true
  # A SubagentStart that landed between the scan and the removal restores
  # the veto itself when its entry is already visible; re-check so a win
  # there cannot leave a live child veto-less.
  if _hook_muse_child_active; then
    : >"$_HOOK_STATE_DIR/muse-child-session" 2>/dev/null || true
  fi
}

# SessionStart reaps Muse child tracking: no child can predate its session,
# so any entries or veto left here belong to a crashed or pre-fix run. Same
# rationale as the churn-bypass clear in agent-hook-session-start.
_hook_muse_child_reap() {
  [ "${AGENTGUARD_NAME:-}" = muse ] || return 0
  [ -d "$_HOOK_STATE_DIR" ] || return 0
  rm -rf -- "$_HOOK_STATE_DIR/muse-child" 2>/dev/null || true
  rm -f -- "$_HOOK_STATE_DIR/muse-child-session" 2>/dev/null || true
}

# A new root prompt retires the previous turn, and a turn abort retires
# the killed turn, whose children the host already resolved: Muse cancels
# turn-scoped children when the main run ends, and a cancelled child
# delivers no SubagentStop. Drop their tracking so one missed Stop cannot
# veto every later turn. Runs before the foreground admission check, since
# a stale veto is exactly what it clears; skipped for child prompts and
# for state dirs owned by a child (sticky owner entry present), where the
# marker still routes follow-ups.
_hook_muse_child_reap_turn() {
  _hook_hm_backend && return 0
  local _muse_child_prompt_session='' _muse_child_stale=''
  [ "${AGENTGUARD_NAME:-}" = muse ] || return 0
  _hook_hm_read_input
  [ -n "${_HOOK_INPUT:-}" ] || return 0
  command -v jq >/dev/null 2>&1 || return 0
  _muse_child_prompt_session=$(printf '%s' "$_HOOK_INPUT" |
    jq -r '(.session_id | strings) // empty' 2>/dev/null) || return 0
  [ -n "$_muse_child_prompt_session" ] || return 0
  [ "$_muse_child_prompt_session" = "$_HOOK_SESSION_KEY" ] || return 0
  [ -d "$_HOOK_STATE_DIR" ] || return 0
  if [ -e "$_HOOK_STATE_DIR/muse-child/child.$_HOOK_SESSION_KEY" ]; then
    # Child-owned dir: the owner tracking stays sticky for follow-up
    # routing; only visiting entries are retired.
    for _muse_child_stale in "$_HOOK_STATE_DIR/muse-child"/child.*; do
      if [ ! -e "$_muse_child_stale" ]; then
        continue
      fi
      if [ "$_muse_child_stale" = "$_HOOK_STATE_DIR/muse-child/child.$_HOOK_SESSION_KEY" ]; then
        continue
      fi
      rm -f -- "$_muse_child_stale" 2>/dev/null || true
    done
    return 0
  fi
  rm -rf -- "$_HOOK_STATE_DIR/muse-child" 2>/dev/null || true
  rm -f -- "$_HOOK_STATE_DIR/muse-child-session" 2>/dev/null || true
  rm -f -- "$_HOOK_STATE_DIR/muse-child-turn" 2>/dev/null || true
  # Hook-side first: the team close re-checks foreground admission, which
  # a stale veto would fail. Closing the team retires children the host
  # cancelled without a Stop; the prompt's own set below reopens it.
  _hook_team_busy root end || true
}

# Hive Memory marks every backend CLI, regardless of vendor or operation, to
# prevent recursive memory hooks. Those jobs can inherit the user's pane and
# session identity, but must neither ring nor change that session's attention.
# Do not skip safety hooks, telemetry, or extensions: this is display admission.
_hook_hm_backend() {
  [ "${HIVE_MEMORY_HOOK_ACTIVE:-0}" = 1 ]
}

# Return whether this lifecycle event belongs to foreground work. Busy marks,
# notification settlement, and prompt rearming must share this admission rule.
# Codex runs background agents (memory consolidation, task-title
# generation) as ephemeral sessions inside the user's Codex process: the same
# process and pane, their own prompts, Stops, and Interrupts, and no
# transcript. They must neither mark an idle pane nor clear the user's turn.
# The cost is that `codex exec --ephemeral` run directly in a pane, also
# transcript-less, is not marked either.
_hook_activity_is_foreground() {
  _hook_hm_backend && return 1
  case "$_HOOK_ACTIVITY_FOREGROUND" in 1) return 0 ;; 0) return 1 ;; esac
  _HOOK_ACTIVITY_FOREGROUND=0
  local _busy_agent_name
  _hook_agent_name _busy_agent_name
  _hook_hm_read_input
  if [ -z "${_HOOK_INPUT:-}" ]; then
    _HOOK_ACTIVITY_FOREGROUND=1
    return 0
  fi
  # A foreground host can execute child hooks in its own process. Explicit
  # child identity is stronger evidence than terminal ownership. Most hooks
  # lack these keys: keep their existing subprocess budget and parse JSON only
  # when the key prefilter (or an escaped key) could describe a child.
  case "$_HOOK_INPUT" in
    *'"agent_id"'* | *'"agentId"'* | *'"subagent_type"'* | *'"subagentType"'* | *\\u*)
      printf '%s' "$_HOOK_INPUT" | jq -e '
        (.agent_id // .agentId // "") == ""
        and (.subagent_type // .subagentType // "") == ""
      ' >/dev/null 2>&1 || return 1
      ;;
  esac
  if [ "$_busy_agent_name" = codex ] && printf '%s' "$_HOOK_INPUT" |
    jq -e 'has("transcript_path") and .transcript_path == null' >/dev/null 2>&1; then
    return 1
  fi
  # Muse child tools lack an agent_id. SubagentStart marks their own session
  # state before those tools run, so they cannot impersonate root activity.
  if [ "$_busy_agent_name" = muse ] && [ -e "$_HOOK_STATE_DIR/muse-child-session" ]; then
    return 1
  fi
  if [ "$_busy_agent_name" = muse ] && _hook_muse_side_session; then
    return 1
  fi
  _HOOK_ACTIVITY_FOREGROUND=1
}

# Return whether this Muse payload names a session other than the root whose
# key its hooks run under. Muse runs side agents (its reminder judge) as
# their own sessions inside the user's process, with no SubagentStart and no
# transcript, like the root: only the session id tells them apart. Their
# hooks carry the root's MUSE_SESSION_ID, so the state key is the root's
# session while the payload names the side session. Without MUSE_SESSION_ID
# the launcher keys on its parent pid, which no payload names, so the rule
# needs that key to be the session id itself. Side sessions send only tool
# events, so a prompt, Stop or notification is never one, whatever session
# it names. Builtins only: every Muse hook asks this.
_hook_muse_side_session() {
  _hook_hm_read_input
  case "$_HOOK_INPUT_EVENT" in
    PreToolUse | PostToolUse | PostToolUseFailure) ;;
    *) return 1 ;;
  esac
  [ -n "${MUSE_SESSION_ID:-}" ] && [ "$_HOOK_SESSION_KEY" = "$MUSE_SESSION_ID" ] &&
    [ -n "$_HOOK_INPUT_SESSION" ] && [ "$_HOOK_INPUT_SESSION" != "$_HOOK_SESSION_KEY" ]
}

# When child hooks use a different session key, route their lifecycle
# transitions to the parent's state without changing the caller's state.
_hook_team_parent_state_dir() (
  # A child's key can select a different writable tier from its parent.
  # Resolve the parent's tier without changing the caller's hook state.
  _hook_resolve_state_root "$1" || return 1
  printf '%s\n' "$_HOOK_STATE_ROOT/$1"
)

# Track observed child work independently of whether a pane can display it.
_hook_team_busy() {
  local actor="$1" action="$2" agent_name payload state_dir session_key owner_map parent_file mapped=''
  local root_key=''
  _hook_agent_name agent_name
  case "$agent_name" in codex | claude | grok | muse) ;; *) return 1 ;; esac
  if [ "$actor" = root ]; then
    _hook_activity_is_foreground || return 1
  fi
  _hook_hm_read_input
  state_dir="$_HOOK_STATE_DIR"
  session_key="$_HOOK_SESSION_KEY"
  if [ "$agent_name" = muse ]; then
    owner_map="$(_hook_team_parent_state_dir "muse-owner.$PPID")/session" || return 1
    if [ "$actor" = child ]; then
      parent_file="$_HOOK_STATE_DIR/muse-parent-session"
      if [ ! -f "$parent_file" ] && [ "$action" = set ] &&
        printf '%s' "${_HOOK_INPUT:-}" | jq -e '
          (.hook_event_name // .hookEventName) == "SubagentStart"
          and (.child_session_id == .session_id)
          and (.subagent_id | type == "string" and test("^[0-9A-Fa-f-]{36}$"))
        ' >/dev/null 2>&1; then
        IFS= read -r mapped <"$owner_map" 2>/dev/null || mapped=''
        if _hook_session_key_safe "$mapped"; then
          _hook_busy_cache_publish "$parent_file" "$mapped" || true
        fi
      fi
      IFS= read -r session_key <"$parent_file" 2>/dev/null || return 1
      _hook_session_key_safe "$session_key" || return 1
      state_dir=$(_hook_team_parent_state_dir "$session_key") || return 1
    fi
  fi
  # Teardown of an ordinary direct mark must still use the direct provider
  # path. Creating empty team state here would suppress that clear.
  if [ "$actor" = root ] && [ "$action" = end ] &&
    [ ! -e "$state_dir/busy-team/state.json" ]; then
    return 1
  fi
  # Claude and Grok already have safe per-turn marks, so turns without child
  # work keep their existing token and attention behavior. Claude enters
  # aggregate mode at a child's SubagentStart, because its task snapshots list
  # an idle teammate as running, and leaves it once the team is empty. Grok
  # enters it when a root Stop reports background work.
  if [ "$agent_name" = claude ] && [ ! -e "$state_dir/busy-team/state.json" ]; then
    [ "$actor" = child ] && [ "$action" = set ] || return 1
    # busy-team.py compares this with the parent's live turn key, so a team
    # created mid-turn inherits the parent's turn without a renderer too.
    _hook_busy_turn_key root_key
  elif [ "$agent_name" = grok ] && [ ! -e "$state_dir/busy-team/state.json" ]; then
    case "${_HOOK_INPUT:-}" in
      *'"background_tasks"'* | *'"backgroundTasks"'*) ;;
      *) return 1 ;;
    esac
    if [ "$actor" != root ] || [ "$action" != clear ] ||
      ! printf '%s' "${_HOOK_INPUT:-}" | jq -e '
        (.background_tasks // .backgroundTasks // []) | any(.type == "subagent")
      ' >/dev/null 2>&1; then
      return 1
    fi
  fi
  command -v python3 >/dev/null 2>&1 || {
    [ ! -e "$state_dir/busy-team/state.json" ] && return 1
    return 2
  }
  [ -r "$_HOOK_BIN_DIR/../lib/agentguard/busy-team.py" ] || {
    [ ! -e "$state_dir/busy-team/state.json" ] && return 1
    return 2
  }
  _hook_turn_identity
  if { [ "$agent_name" = codex ] || [ "$agent_name" = muse ]; } && [ "$action" != end ] &&
    [ "$_HOOK_TURN_KIND" != tagged ]; then
    return 1
  fi
  payload="${_HOOK_INPUT:-}"
  [ -n "$payload" ] || payload='{}'
  printf '%s' "$payload" | python3 "$_HOOK_BIN_DIR/../lib/agentguard/busy-team.py" \
    "$state_dir" "$session_key" "$PPID" "$agent_name" "$actor" "$action" \
    ${root_key:+"$root_key"} >/dev/null 2>&1 && {
      if [ "$agent_name" = muse ] && [ "$actor" = root ]; then
        if [ "$action" = set ]; then
          _hook_busy_cache_publish "$owner_map" "$session_key" || return 2
        elif [ "$action" = end ]; then
          IFS= read -r mapped <"$owner_map" 2>/dev/null || mapped=''
          [ "$mapped" != "$session_key" ] || rm -f -- "$owner_map" 2>/dev/null || true
        fi
      fi
      return 0
    }
  # A failed transition may already own the stable team token. Do not mix it
  # with a direct per-turn marker; the next hook can retry pending state. A
  # broken Python before first publication retains the original provider path.
  [ -e "$state_dir/busy-team/state.json" ] || return 1
  return 2
}

# Return whether child agent $1 (a payload agent_id) has a turn in progress in
# this session, per the team state above: a Claude child counts from its
# SubagentStart to its SubagentStop. Extensions use it to defer to a child
# that still owns some follow-up work. Every doubt reads as "not working":
# no team state, unreadable or malformed state, state from a release that
# recorded no start times, and a last start six hours old or more, so a child
# whose Stop never arrived cannot defer the parent forever.
_hook_child_working() {
  local child="${1:-}" file="${_HOOK_STATE_DIR:-}/busy-team/state.json" now=''
  [ -n "$child" ] && [ -n "${_HOOK_STATE_DIR:-}" ] && [ -f "$file" ] && [ -r "$file" ] || return 1
  command -v jq >/dev/null 2>&1 || return 1
  _hook_now now || return 1
  jq -e --arg child "$child" --argjson now "$now" '
    (.children | type == "object" and has($child))
    and (.child_started | type == "object")
    and (.child_started[$child] | type == "number" and . <= $now and $now - . < 21600)
  ' "$file" >/dev/null 2>&1 || return 1
}

_hook_busy_cache_publish() (
  local cache_file="$1" value="$2" candidate=''
  _hook_mkstate "${cache_file%/*}" || return 1
  candidate=$(mktemp "${cache_file%/*}/.busy-mark-turn.XXXXXX") || return 1
  trap '[ -z "$candidate" ] || rm -f -- "$candidate"' EXIT
  printf '%s\n' "$value" >"$candidate" || return 1
  mv -f -- "$candidate" "$cache_file" || return 1
  candidate=''
)

# Store this payload's direct busy-mark token in the variable named by $1, and
# leave the cache key (kind:token) in _HOOK_BUSY_TURN_KEY. Claude and Grok
# have no turn ID, so their prompt ID scopes the token to one request.
_hook_busy_turn_token() {
  local _busy_token _busy_agent='' _busy_prompt=''
  _hook_hm_read_input
  _hook_turn_identity
  _busy_token="$_HOOK_TURN_TOKEN"
  _hook_agent_name _busy_agent
  if [ "$_HOOK_TURN_KIND" = legacy ]; then
    case "$_busy_agent" in
      claude | grok)
        case "${_HOOK_INPUT:-}" in
          *'"prompt_id"'* | *'"promptId"'*)
            _busy_prompt=$(printf '%s' "${_HOOK_INPUT:-}" | jq -r \
              '.prompt_id // .promptId // empty' 2>/dev/null) || _busy_prompt=''
            ;;
        esac
        if [ -n "$_busy_prompt" ]; then
          _busy_token="p:${#_HOOK_SESSION_KEY}:$_HOOK_SESSION_KEY:$_busy_prompt"
          if [ "${#_busy_token}" -gt 256 ] || [[ ! "$_busy_token" =~ ^[A-Za-z0-9:._-]+$ ]]; then
            _busy_token=''
          fi
        fi
        ;;
    esac
  fi
  _HOOK_BUSY_TURN_KEY="$_HOOK_TURN_KIND:$_busy_token"
  printf -v "$1" '%s' "$_busy_token"
}

# Store the cache key that a live direct mark for this payload's turn leaves
# in busy-mark-turn, in the variable named by $1.
_hook_busy_turn_key() {
  local _busy_key_token
  _hook_busy_turn_token _busy_key_token
  printf -v "$1" '%s' "$_HOOK_BUSY_TURN_KEY"
}

# $1 is set, clear, or idle. Idle is Claude's report that the parent and every
# child agent are idle: it clears the direct mark like clear, and also retires
# team children whose Stop never arrived. Only the display calls need the
# tmux-tools provider. It checks that --owner is still in the terminal's
# foreground, so a reviewer launched by an agent cannot change its mark.
_hook_pane_busy() {
  local token='' mark_status=0 cached='' cache_file team_status=0 mark_action="$1" busy_agent=''
  local -a mark_args
  _hook_activity_is_foreground || return 0
  _hook_busy_turn_token token
  [ "$1" != idle ] || mark_action=clear
  cache_file="$_HOOK_STATE_DIR/busy-mark-turn"
  if [ -f "$cache_file" ]; then
    IFS= read -r cached <"$cache_file" || true
  fi
  # The cache skips repeated transitions and gives a new Claude team its
  # parent's live turn. Its content is the identity, not a boolean, so a
  # late Stop cannot disarm a newer turn.
  if [ "$1" = set ] && [ "$cached" = "$_HOOK_BUSY_TURN_KEY" ]; then
    return 0
  fi
  if _hook_team_busy root "$1"; then
    :
  else
    team_status=$?
  fi
  if [ "$team_status" = 2 ]; then
    if [ "$1" = set ] && [ "$cached" = "$_HOOK_BUSY_TURN_KEY" ]; then
      rm -f -- "$cache_file" 2>/dev/null || true
    fi
    return 0
  fi
  if [ "$team_status" = 1 ] && [ "$1" = clear ] && [ -n "$_HOOK_STOP_HOLD_BUSY" ]; then
    # An interim Claude Stop keeps the direct mark, and its cache, so a child
    # started in the woken turn still inherits this turn, and the idle prompt
    # or the final Stop, which share its prompt ID, clears the same token.
    # The race re-check below is skipped too: a child that creates a team at
    # this moment inherits the live turn as its root instead of the hold,
    # which still holds the mark until the next owned Stop or idle prompt.
    return 0
  fi
  if [ "$team_status" = 1 ] && command -v term-pane-mark >/dev/null 2>&1; then
    mark_args=("$mark_action" busy --owner "$PPID")
    [ -z "$token" ] || mark_args+=(--token "$token")
    term-pane-mark "${mark_args[@]}" >/dev/null 2>&1 || mark_status=$?
    # Providers update independently. An older marker rejects unknown flags
    # before changing state, so preserve its original foreground-only contract.
    if [ "$mark_status" = 64 ] && [ -n "$token" ] && [ "${2:-}" != token-only ]; then
      # The synchronous notifier may have stalled while a newer prompt failed
      # rearm and published a fence. Revalidate at the actual compatibility
      # boundary; only the modern token-aware clear remains safe after that.
      if [ "$mark_action" = clear ] && _hook_attention_managed && ! _hook_attention_is_current; then
        return 0
      fi
      mark_status=0
      term-pane-mark "$mark_action" busy --owner "$PPID" >/dev/null 2>&1 || mark_status=$?
    fi
  elif [ "$team_status" = 1 ]; then
    # There is nothing to render, but a new Claude child still needs the
    # active root key to fence a delayed Stop from a different turn.
    _hook_agent_name busy_agent
    [ "$busy_agent" = claude ] || return 0
    case "$_HOOK_BUSY_TURN_KEY" in *:) return 0 ;; esac
  fi
  if [ "$1" = set ] && [ "$mark_status" = 0 ]; then
    _hook_busy_cache_publish "$cache_file" "$_HOOK_BUSY_TURN_KEY" || true
  elif [ "$mark_action" = clear ] && [ "$mark_status" = 0 ] &&
    [ "$cached" = "$_HOOK_BUSY_TURN_KEY" ]; then
    rm -f -- "$cache_file" 2>/dev/null || true
  fi
  # A Claude child may have created a team while this direct mark changed.
  # The cache already reflects this turn, and the child reads it only after
  # publishing its team, so either the team saw this turn or it exists here:
  # applying the transition to it too keeps the team from losing a live turn
  # or holding a finished one.
  if [ "$team_status" = 1 ] && [ "$mark_status" = 0 ] &&
    [ -e "$_HOOK_STATE_DIR/busy-team/state.json" ]; then
    _hook_agent_name busy_agent
    [ "$busy_agent" != claude ] || _hook_team_busy root "$1" || true
  fi
}

_hook_edit_churn_file() {
  local path="$1" key
  key=$(printf '%s' "$path" | cksum | cut -d' ' -f1)
  printf '%s/edit-churn/%s\n' "$_HOOK_STATE_DIR" "$key"
}

# Store the current epoch in the variable named by $1. Bash 4.2+ formats it
# without a fork; Bash 3.2 asks date(1).
_hook_now() {
  local _hook_now_value=''
  if [ "${BASH_VERSINFO[0]:-0}" -gt 4 ] ||
    { [ "${BASH_VERSINFO[0]:-0}" -eq 4 ] && [ "${BASH_VERSINFO[1]:-0}" -ge 2 ]; }; then
    printf -v _hook_now_value '%(%s)T' -1
  else
    _hook_now_value=$(date +%s 2>/dev/null) || _hook_now_value=''
  fi
  case "$_hook_now_value" in
    '' | *[!0-9]*) return 1 ;;
  esac
  printf -v "$1" '%s' "$_hook_now_value"
}

# Replace file $1 with content $2 and a newline atomically, so a concurrent
# reader (a Stop hook, a parallel MCP call) sees the old record or the new
# one, never a torn one. The temporary name carries `~` like the watch
# producer's, and a failure leaves the previous record in place.
_hook_write_atomic() {
  local file="$1" tmp="$1~$$"
  [ ! -d "$file" ] || return 1
  if printf '%s\n' "$2" 2>/dev/null >"$tmp" && mv -f -- "$tmp" "$file" 2>/dev/null; then
    return 0
  fi
  rm -f -- "$tmp" 2>/dev/null
  return 1
}

_hook_counter_read() {
  local file="$1" count=''
  if [ -f "$file" ]; then
    IFS= read -r count <"$file" 2>/dev/null || count=''
  fi
  case "$count" in
    '' | *[!0-9]*) count=0 ;;
  esac
  printf '%s\n' "$count"
}

_hook_counter_increment() {
  local file="$1" dir count
  dir="${file%/*}"
  if [ "$dir" != "$file" ]; then
    _hook_mkstate "$dir" || return 0
  fi
  count=$(_hook_counter_read "$file")
  printf '%s\n' "$((count + 1))" >"$file" 2>/dev/null || true
}

_hook_counter_reset() {
  rm -f "$1" 2>/dev/null || true
}

# --- Edit churn: per-file edit stamps in a rolling window ---
#
# Each edited path has one counter file under <state>/edit-churn (named by
# _hook_edit_churn_file). Line one is the format tag; every later line is the
# epoch of one recorded edit, oldest first. Only stamps from the last
# AGENTGUARD_EDIT_CHURN_WINDOW_MIN minutes count. A lifetime count never
# recovered: orchestrator sessions run for days with subagents filing under
# the parent's key, so busy files stayed blocked and agents routed around the
# guard (and post-edit format/lint) with shell writes. The writer prunes on
# every record, so a file never holds more than one window of edits.
#
# A file whose first line is not the tag (the old bare lifetime count, or a
# truncated or corrupt record) reads as no recent edits, and the next record
# rewrites it in this format. Migration therefore needs no separate step.
_HOOK_EDIT_CHURN_TAG='agentguard-edit-churn-v2'

# Store $2 in the variable named by $1 when it is a positive whole number,
# capped at 999999, else default $3. The churn knobs (window, warn, block)
# share this so a typo can neither disable the guard nor raise a Bash error
# that fails the pre-edit hook closed on every edit. A huge value still means
# "practically never" (a hook-env way to loosen the guard), so it is capped,
# not reset; the cap keeps `minutes * 60` far from overflow. The digits are
# spelled out because a `[0-9]` range also matches non-ASCII digits in some
# UTF-8 locales, which `$((10#...))` then rejects. A value longer than six
# digits is capped only when a nonzero digit precedes its last six, so
# leading zeros never count; checking that prefix in one pattern match keeps
# the cost linear even for a pathological env value (stripping zeros one at
# a time copies the string per zero). Forced base 10 keeps `08` from
# reading as octal.
_hook_edit_churn_number() {
  local _hook_ecn_value="$2" _hook_ecn_len
  case "$_hook_ecn_value" in
    '' | *[!0123456789]*) _hook_ecn_value="$3" ;;
    *)
      _hook_ecn_len=${#_hook_ecn_value}
      if [ "$_hook_ecn_len" -gt 6 ]; then
        case "${_hook_ecn_value:0:_hook_ecn_len-6}" in
          *[123456789]*) _hook_ecn_value=999999 ;;
          *) _hook_ecn_value="${_hook_ecn_value:_hook_ecn_len-6}" ;;
        esac
      fi
      _hook_ecn_value=$((10#$_hook_ecn_value))
      [ "$_hook_ecn_value" -gt 0 ] || _hook_ecn_value="$3"
      ;;
  esac
  printf -v "$1" '%s' "$_hook_ecn_value"
}

# Store the churn window length in minutes (AGENTGUARD_EDIT_CHURN_WINDOW_MIN,
# default 30) in the variable named by $1.
_hook_edit_churn_window() {
  _hook_edit_churn_number "$1" "${AGENTGUARD_EDIT_CHURN_WINDOW_MIN:-}" 30
}

# Store the window as message text ("30 minutes", or "minute" for one) in the
# variable named by $1, for minutes $2, so every message reads the same.
_hook_edit_churn_span() {
  if [ "$2" = 1 ]; then
    printf -v "$1" 'minute'
  else
    printf -v "$1" '%s minutes' "$2"
  fi
}

# Store the warn and block thresholds (AGENTGUARD_EDIT_CHURN_WARN, default 5;
# AGENTGUARD_EDIT_CHURN_BLOCK, default 10) in the variables named by $1 and
# $2. The guard and the writer's cap both read them here.
_hook_edit_churn_thresholds() {
  _hook_edit_churn_number "$1" "${AGENTGUARD_EDIT_CHURN_WARN:-}" 5
  _hook_edit_churn_number "$2" "${AGENTGUARD_EDIT_CHURN_BLOCK:-}" 10
}

# The fewest stamps a counter file keeps, so reported counts stay
# informative when the thresholds are small.
_HOOK_EDIT_CHURN_MIN_KEEP=64

# Store in the variable named by $1 how many stamps a counter file keeps:
# the larger of the thresholds and _HOOK_EDIT_CHURN_MIN_KEEP. Counts past
# the block threshold change no verdict, and capping the file bounds every
# later read and rewrite (a bypassed pass, or many agents on one file, could
# otherwise grow it for a whole window).
_hook_edit_churn_cap() {
  local _hook_ecc_cap="$_HOOK_EDIT_CHURN_MIN_KEEP" _hook_ecc_warn _hook_ecc_block
  _hook_edit_churn_thresholds _hook_ecc_warn _hook_ecc_block
  [ "$_hook_ecc_warn" -le "$_hook_ecc_cap" ] || _hook_ecc_cap="$_hook_ecc_warn"
  [ "$_hook_ecc_block" -le "$_hook_ecc_cap" ] || _hook_ecc_cap="$_hook_ecc_block"
  printf -v "$1" '%s' "$_hook_ecc_cap"
}

# Count the stamps in counter file $1 inside the window that ends at epoch $2
# and spans $3 seconds: newer than $2 - $3 and not after $2. A future stamp can
# only come from a clock step backwards; counting it would hold the guard shut
# until the clock caught up, so it is dropped (fail open, like every churn
# read). Sets _HOOK_EDIT_CHURN_COUNT instead of printing, so the pre-edit hot
# path pays no `$(...)` fork. With $4 = N > 0 it also sets the array
# _HOOK_EDIT_CHURN_KEPT to the newest N counted stamps, oldest first, for the
# writer. They go through a ring of N slots, so a long file costs one pass
# and N slots of memory instead of a string that is copied on every append.
# Readers pass nothing and build no list. Builtins only; stderr is muted so
# an unreadable or binary file reads as empty rather than as noise.
_hook_edit_churn_scan() {
  local file="$1" now="$2" cutoff=$(($2 - $3)) keep="${4:-0}" stamp='' start
  _HOOK_EDIT_CHURN_COUNT=0
  _HOOK_EDIT_CHURN_KEPT=()
  [ -f "$file" ] || return 0
  {
    IFS= read -r stamp && [ "$stamp" = "$_HOOK_EDIT_CHURN_TAG" ] || return 0
    # `|| [ -n ... ]` keeps a final stamp written without its newline.
    while IFS= read -r stamp || [ -n "$stamp" ]; do
      # Spelled-out digits as in _hook_edit_churn_number; more than 15
      # digits would overflow the arithmetic below.
      case "$stamp" in '' | *[!0123456789]* | ????????????????*) continue ;; esac
      stamp=$((10#$stamp))
      [ "$stamp" -gt "$cutoff" ] && [ "$stamp" -le "$now" ] || continue
      [ "$keep" -le 0 ] ||
        _HOOK_EDIT_CHURN_KEPT[_HOOK_EDIT_CHURN_COUNT % keep]="$stamp"
      _HOOK_EDIT_CHURN_COUNT=$((_HOOK_EDIT_CHURN_COUNT + 1))
    done
  } 2>/dev/null <"$file"
  # Once the ring wrapped, its oldest slot follows the newest write.
  if [ "$keep" -gt 0 ] && [ "$_HOOK_EDIT_CHURN_COUNT" -gt "$keep" ]; then
    start=$((_HOOK_EDIT_CHURN_COUNT % keep))
    _HOOK_EDIT_CHURN_KEPT=("${_HOOK_EDIT_CHURN_KEPT[@]:start}" "${_HOOK_EDIT_CHURN_KEPT[@]:0:start}")
  fi
  return 0
}

# Record one edit at epoch $2 in counter file $1, for a window of $3 minutes,
# keeping at most $4 stamps (see _hook_edit_churn_cap): drop stamps that left
# the window or the cap, append $2, and replace the file atomically, so a
# concurrent pre-edit sees the old list or the new one, never a truncated
# one. The caller reads the clock and knobs once per hook, since on Bash
# before 4.2 every clock read is a date(1) fork. Two post-edits recording the
# same file at once can lose one stamp (last writer wins); that undercounts,
# which fails open, and needs no lock tool that macOS or BusyBox may lack.
_hook_edit_churn_record() {
  local file="$1" dir content=''
  dir="${file%/*}"
  if [ "$dir" != "$file" ] && [ ! -d "$dir" ]; then
    _hook_mkstate "$dir" || return 0
  fi
  _hook_edit_churn_scan "$file" "$2" "$(($3 * 60))" "$(($4 - 1))"
  # One printf builds the whole record; `+` keeps an empty list from
  # tripping `set -u` on Bash before 4.4.
  printf -v content '%s\n' "$_HOOK_EDIT_CHURN_TAG" \
    ${_HOOK_EDIT_CHURN_KEPT[@]+"${_HOOK_EDIT_CHURN_KEPT[@]}"} "$2"
  _hook_write_atomic "$file" "${content%?}" || true
}

# Forget every churn counter for this session. Compaction drops the edits
# from the model's context, so they should not keep warning or blocking it. A
# session start clears them too, matching the bypass-marker clear: a reused
# session key starts fresh, and a resume starts a new window. Counters live
# only in the tier hooks resolve (_HOOK_STATE_DIR). A tier change mid-session
# can strand counters in another tier, but they expire with the window.
_hook_edit_churn_clear() {
  [ -n "${_HOOK_STATE_DIR:-}" ] || return 0
  _hook_session_key_safe "${_HOOK_SESSION_KEY:-}" || return 0
  [ -d "$_HOOK_STATE_DIR/edit-churn" ] || return 0
  rm -rf -- "$_HOOK_STATE_DIR/edit-churn" 2>/dev/null || true
}

# --- Edit-churn bypass: hook predicate plus agent-shell resolver ---
#
# The churn guard counts per-file edits in the session state dir. The bypass
# used to live only in $AGENTGUARD_EDIT_CHURN_BYPASS, which a hook reads from
# its own environment — inherited from the agent process at spawn time. An
# `export` in an agent tool shell cannot reach that environment (a Unix child
# cannot change its parent's env), so a mid-session bypass needs a channel
# the agent itself can write: a marker file in the session state dir. The
# marker is session-scoped (one primary key per shell, cleared at every
# SessionStart so a reused key never inherits it) and opt-in (absent by
# default), so the guard's default behavior is unchanged.

_hook_edit_churn_bypass_file() {
  printf '%s/edit-churn-bypass\n' "$_HOOK_STATE_DIR"
}

_hook_edit_churn_bypassed() {
  _hook_flag_enabled "${AGENTGUARD_EDIT_CHURN_BYPASS:-}" && return 0
  # Same path as _hook_edit_churn_bypass_file, spelled inline: both edit
  # hooks ask on every edit, and a `$(...)` would fork each time.
  [ -f "$_HOOK_STATE_DIR/edit-churn-bypass" ]
}

# Remove this session's bypass marker from every root tier. Called from
# SessionStart (wired for every runtime, including Grok subagents via
# SubagentStart) so a new session always starts un-bypassed even when its key
# is reused: pid-derived keys repeat after logout/reboot while markers persist
# in the state-home tiers. This is the stale-marker mitigation; the predicate
# above stays a cheap file test. Mid-session `on` is unaffected: the CLI runs
# in a tool shell, which only exists after the session (and its SessionStart)
# has fired.
_hook_edit_churn_bypass_clear() {
  local root
  [ -n "${_HOOK_SESSION_KEY:-}" ] || return 0
  _hook_session_key_safe "${_HOOK_SESSION_KEY:-}" || return 0
  while IFS= read -r root; do
    [ -n "$root" ] || continue
    rm -f "$root/$_HOOK_SESSION_KEY/edit-churn-bypass" 2>/dev/null || true
  done < <(_hook_state_roots)
}

# Every plausible per-user hook state root, most-preferred first. Hook
# processes often run with XDG_* scrubbed from their environment, so an
# agent-shell helper must probe each root instead of trusting its own env
# (mirrors the _hook_resolve_state_root tiers without picking one).
_hook_state_roots() {
  local root seen=' '
  for root in \
    "${XDG_RUNTIME_DIR:+$XDG_RUNTIME_DIR/agentguard/hook-state}" \
    "${XDG_STATE_HOME:+$XDG_STATE_HOME/agentguard/hook-state}" \
    "${HOME:+$HOME/.local/state/agentguard/hook-state}" \
    "${TMPDIR:-/tmp}/agentguard-hook-state-$(id -u 2>/dev/null || echo 0)"; do
    [ -n "$root" ] || continue
    case "$root" in /*) ;; *) continue ;; esac
    case "$seen" in *" $root "*) continue ;; esac
    seen="$seen$root "
    printf '%s\n' "$root"
  done
}

# Candidate hook session keys visible from an agent tool shell, best first:
# explicit runtime ids (the env precedence _hook_refresh_state_dir uses when a
# hook has no payload session_id, since a tool shell never has one, plus
# MUSE_SESSION_ID, which launchers map to AGENTGUARD_SESSION_ID only in hook
# env), then the agent-ancestor fallback. Unsafe ids are skipped here, so
# every downstream consumer is safe by construction; consumers re-check
# anyway (defense in depth).
_hook_agent_shell_session_keys() {
  local key ancestor seen=' '
  for key in \
    "${AGENTGUARD_SESSION_ID:-}" \
    "${MUSE_SESSION_ID:-}" \
    "${CODEX_THREAD_ID:-}" \
    "${GROK_SESSION_ID:-}" \
    "${CLAUDE_CODE_CURRENT_SESSION_ID:-}" \
    "${CLAUDE_CODE_SESSION_ID:-}"; do
    [ -n "$key" ] || continue
    _hook_session_key_safe "$key" || continue
    case "$seen" in *" $key "*) continue ;; esac
    seen="$seen$key "
    printf '%s\n' "$key"
  done
  _hook_resolve_ancestor_key 2>/dev/null || true
  ancestor="$_HOOK_ANCESTOR_KEY"
  if [ -n "$ancestor" ]; then
    _hook_session_key_safe "$ancestor" || return 0
    case "$seen" in *" $ancestor "*) ;; *) printf '%s\n' "$ancestor" ;; esac
  fi
}

# The ONE session this tool shell manages: the first candidate key with an
# existing state dir in any root tier, else the first candidate key (for
# marker creation before any hook has run). Single-key scoping keeps a nested
# agent's bypass from disabling the outer session's guard; callers must never
# fan out across keys. Tiers still fan out across roots: hooks deterministically
# use one root tier, but a tool shell cannot know which (hook env often has
# XDG_* scrubbed while the shell does not).
_hook_agent_shell_primary_key() {
  local key root
  while IFS= read -r key; do
    [ -n "$key" ] || continue
    while IFS= read -r root; do
      [ -n "$root" ] || continue
      if [ -d "$root/$key" ]; then
        printf '%s\n' "$key"
        return 0
      fi
    done < <(_hook_state_roots)
  done < <(_hook_agent_shell_session_keys)
  while IFS= read -r key; do
    [ -n "$key" ] || continue
    printf '%s\n' "$key"
    return 0
  done < <(_hook_agent_shell_session_keys)
  return 1
}

# Every existing <root>/<key> session dir for this tool shell's primary
# session key, across plausible roots. Single key, many tiers: the key picks
# the session, the tiers cover the root the hooks actually read.
_hook_agent_shell_state_dirs() {
  local key root candidate found=0
  key=$(_hook_agent_shell_primary_key 2>/dev/null) || return 1
  _hook_session_key_safe "$key" || return 1
  while IFS= read -r root; do
    [ -n "$root" ] || continue
    candidate="$root/$key"
    [ -d "$candidate" ] || continue
    printf '%s\n' "$candidate"
    found=1
  done < <(_hook_state_roots)
  [ "$found" -eq 1 ]
}

# Newest write inside a session dir: the dir itself plus its churn counters
# and bypass marker. Counter rewrites do not bump the dir mtime, so comparing
# bare dir mtimes lets a freshly created tier beat a live one.
_hook_state_dir_newest() {
  local dir="$1" entry newest=''
  for entry in "$dir" "$dir"/edit-churn/* "$dir"/edit-churn-bypass; do
    [ -e "$entry" ] || continue
    if [ -z "$newest" ] || [ "$entry" -nt "$newest" ]; then
      newest="$entry"
    fi
  done
  printf '%s\n' "$newest"
}

# Resolve this tool shell's primary hook session dir: the primary key's
# existing tier with the most recent write inside. Newest-contents wins so a
# live tier beats a stale same-key dir left behind in another root tier. The
# key is fixed (never newest-across-keys) so a nested session cannot steal
# the outer session's summary — or its bypass.
_hook_agent_shell_state_dir() {
  local key root candidate best='' best_new='' new
  key=$(_hook_agent_shell_primary_key 2>/dev/null) || return 1
  _hook_session_key_safe "$key" || return 1
  while IFS= read -r root; do
    [ -n "$root" ] || continue
    candidate="$root/$key"
    [ -d "$candidate" ] || continue
    new=$(_hook_state_dir_newest "$candidate")
    if [ -z "$best" ]; then
      best="$candidate"
      best_new="$new"
    elif [ -n "$new" ] && { [ -z "$best_new" ] || [ "$new" -nt "$best_new" ]; }; then
      best="$candidate"
      best_new="$new"
    fi
  done < <(_hook_state_roots)
  [ -n "$best" ] || return 1
  printf '%s\n' "$best"
}

_hook_require_sley() {
  if ! command -v sley >/dev/null 2>&1; then
    _hook_block "sley command missing; install it: https://github.com/cgraf78/sley#installation"
    return 2
  fi
}

# Accumulates context lines for hooks that emit JSON (SessionStart,
# UserPromptSubmit). Avoids leading newline when first line is added.
_hook_context() {
  if [ -n "$_HOOK_CTX" ]; then
    _HOOK_CTX="${_HOOK_CTX}
$1"
  else
    _HOOK_CTX="$1"
  fi
}

# --- Input parsing ---

_hook_read_input() {
  if [ -n "${_HOOK_INPUT+x}" ]; then
    [ "$_HOOK_INPUT_STATE_REFRESHED" = 1 ] || _hook_refresh_state_dir_for_input
    return 0
  fi
  [ ! -t 0 ] || return 1
  _HOOK_INPUT_ATTEMPTED=1
  # Its own phase: the read waits on the host's pipe, bounded only by the
  # stdin timeouts, so a stalled producer shows up here and not as policy.
  _hook_timed input _hook_read_stdin
}

# The one stdin read behind _hook_read_input: cache the payload in _HOOK_INPUT,
# or fail when none arrives promptly.
_hook_read_stdin() {
  local input stdin_timeout stdin_drain_timeout stdin_total_timeout stdin_drain_timeout_int
  local chunk read_rc drain_deadline
  stdin_timeout="${AGENTGUARD_HOOK_STDIN_TIMEOUT:-0.05}"
  stdin_drain_timeout="${AGENTGUARD_HOOK_STDIN_DRAIN_TIMEOUT:-1}"
  stdin_total_timeout="${AGENTGUARD_HOOK_STDIN_TOTAL_TIMEOUT:-30}"
  case "$stdin_total_timeout" in
    # More than 15 digits would overflow the $((10#...)) conversion below.
    '' | *[!0-9]* | ????????????????*) stdin_total_timeout=30 ;;
  esac
  # Force base 10: without it, a value like 08 would be read as octal by
  # $((...)) below and kill the hook with an arithmetic error.
  stdin_total_timeout=$((10#$stdin_total_timeout))
  # Bash 3.2 (still /bin/bash on macOS) rejects fractional `read -t`
  # timeouts, so the bash-3-reachable branches below drain with an
  # integer-coerced timeout; bash 4+ and the perl branch keep fractions.
  stdin_drain_timeout_int="$stdin_drain_timeout"
  if [ "${BASH_VERSINFO[0]:-0}" -lt 4 ]; then
    case "$stdin_drain_timeout_int" in
      '' | *[!0-9]*) stdin_drain_timeout_int=1 ;;
    esac
    stdin_drain_timeout_int=$((10#$stdin_drain_timeout_int))
  fi
  # Some hook runners attach a non-tty stdin pipe before they have any payload
  # to send. A plain `cat` waits for EOF and can consume the runner's whole hook
  # timeout, so read at most the bytes that arrive promptly.
  #
  # Once the first byte arrives the producer is live, but on a loaded host it
  # can be descheduled mid-payload for longer than one drain window (sixteen
  # parallel 300 KB hook payloads did exactly this on macOS CI: one record
  # landed truncated and its printf died with a broken pipe). An idle drain
  # window is therefore not EOF: keep draining while bytes arrive, and stop
  # on a real EOF or when the total bound below expires, so a producer
  # stalled by the scheduler loses nothing and a dead one still cannot
  # hang the hook. (A stall outlasting the total bound still truncates:
  # the wait is bounded, not infinite.)
  if [ "${BASH_VERSINFO[0]:-0}" -lt 4 ] && [[ "$stdin_timeout" == *.* ]] &&
    command -v perl >/dev/null 2>&1; then
    input=$(
      perl -e '
        use strict;
        use warnings;
        use IO::Select;

        my $timeout = shift @ARGV;
        my $drain_timeout = shift @ARGV;
        my $total_timeout = shift @ARGV;
        $total_timeout = 30 unless defined($total_timeout) && $total_timeout =~ /^\d+$/;
        my $select = IO::Select->new(*STDIN);
        my $input = "";
        if ($select->can_read($timeout)) {
          # The short timeout guards pipes with no payload. Once data starts,
          # an idle drain window is not EOF: the producer may be descheduled
          # on a loaded host, so keep waiting up to a bounded total instead
          # of truncating the payload at the first quiet window.
          my $deadline = time + $total_timeout;
          while (1) {
            if ($select->can_read($drain_timeout)) {
              my $chunk = "";
              my $read = sysread(STDIN, $chunk, 65536);
              last if !defined($read) || $read == 0;
              $input .= $chunk;
              last if time >= $deadline;
            } elsif (time >= $deadline) {
              last;
            }
          }
        }
        print $input;
      ' "$stdin_timeout" "$stdin_drain_timeout" "$stdin_total_timeout"
    )
  elif [ "${BASH_VERSINFO[0]:-0}" -lt 4 ] && [[ "$stdin_timeout" == *.* ]]; then
    # Bash 3, still shipped as /bin/bash on macOS, rejects fractional timeouts.
    # Without Perl's `select`, fall back to an integer timeout only if bytes
    # are already ready so open-empty pipes still return promptly.
    IFS= read -r -t 0 -d '' input || return 1
    drain_deadline=$((SECONDS + stdin_total_timeout))
    while :; do
      chunk=''
      IFS= read -r -t "$stdin_drain_timeout_int" -d '' chunk
      read_rc=$?
      input+="$chunk"
      if [ "$read_rc" -eq 0 ]; then
        # Delimiter found: more may follow, inside the total bound
        # (matches the perl branch).
        [ "$SECONDS" -lt "$drain_deadline" ] || break
        continue
      elif [ "$read_rc" -eq 1 ]; then
        # EOF: the writer is gone, so nothing more is coming even if this
        # read delivered a partial final chunk. Break at once: on some
        # platforms a further read will not observe the already-consumed
        # EOF and would block until its timeout instead.
        break
      elif [ "$read_rc" -gt 128 ] && [ -n "$chunk" ]; then
        # Timeout cut a chunk short: no EOF was observed, so keep
        # draining, inside the total bound.
        [ "$SECONDS" -lt "$drain_deadline" ] || break
        continue
      elif [ "$read_rc" -gt 128 ]; then
        # Quiet window, no data: the producer may be descheduled. Wait on,
        # but only inside the total bound.
        [ "$SECONDS" -lt "$drain_deadline" ] && continue
        break
      else
        break # Other read error: nothing more is coming.
      fi
    done
  else
    # `read -t -d ''` applies one deadline to the entire payload. That can
    # truncate large command output on a loaded host even while bytes continue
    # to arrive. Keep the short first-byte timeout, then drain to EOF: a quiet
    # drain window ends the read only once the total bound below expires.
    # `-n` is supported by Bash 3.2; `-N` is not.
    IFS= read -r -t "$stdin_timeout" -d '' -n 1 input || return 1
    drain_deadline=$((SECONDS + stdin_total_timeout))
    while :; do
      chunk=''
      IFS= read -r -t "$stdin_drain_timeout_int" -d '' -n 4096 chunk
      read_rc=$?
      input+="$chunk"
      if [ "$read_rc" -eq 0 ]; then
        # Full chunk (or NUL delimiter): more may follow, inside the
        # total bound (matches the perl branch).
        [ "$SECONDS" -lt "$drain_deadline" ] || break
        continue
      elif [ "$read_rc" -eq 1 ]; then
        # EOF: the writer is gone, so nothing more is coming even if this
        # read delivered a partial final chunk. Break at once: on some
        # platforms a further read will not observe the already-consumed
        # EOF and would block until its timeout instead.
        break
      elif [ "$read_rc" -gt 128 ] && [ -n "$chunk" ]; then
        # Timeout cut a chunk short: no EOF was observed, so keep
        # draining, inside the total bound.
        [ "$SECONDS" -lt "$drain_deadline" ] || break
        continue
      elif [ "$read_rc" -gt 128 ]; then
        # Quiet window, no data: the producer may be descheduled on a loaded
        # host (the macOS CI truncation). Wait on, but only inside the total
        # bound, so a dead producer cannot hang the hook.
        [ "$SECONDS" -lt "$drain_deadline" ] && continue
        break
      else
        break # Other read error: nothing more is coming.
      fi
    done
  fi
  # Non-interactive test shells and some hook launchers can present an already
  # closed stdin. Treat that as "no hook JSON" instead of caching an empty input:
  # an empty _HOOK_INPUT would make the state refresh look for a missing
  # session_id and could downgrade a stable Codex process key to this short-lived
  # hook process.
  [ -n "$input" ] || return 1
  _HOOK_INPUT="$input"
  # Some hook runners provide the durable session id only in JSON stdin. Refresh
  # after reading that payload so per-session state is keyed by the actual
  # session instead of falling back to this one hook process id. The
  # session-field prefilter keeps id-less payloads on the source-time key.
  _hook_refresh_state_dir_for_input
}

# Export hook text for extensions' child processes only when it fits. Linux
# rejects an environment string over 128 KiB (MAX_ARG_STRLEN) with E2BIG, and
# one oversized export makes every external command this hook runs fail.
# Oversized values stay shell variables, which sourced extensions still see.
_hook_export_if_fits() {
  local name
  for name in "$@"; do
    # shellcheck disable=SC2163 # Exports the variable named by $name.
    if _hook_fits_environment "${!name}" 2>/dev/null; then
      export "$name"
    else
      export -n "$name"
    fi
  done
}

_hook_fits_environment() {
  # Byte length, not characters; 120000 leaves room for the name and `=`.
  local LC_ALL=C
  [ "${#1}" -le 120000 ]
}

# Succeeds when the cached payload is a Codex code-mode call: the `exec` tool
# (`functions.exec` in namespaced form), whose tool_input.command is a
# JavaScript program that calls `tools.exec_command(...)` and other tools, not
# shell text. Codex delivers it to the shell hooks even though their matcher
# does not name `exec`, so the matcher cannot drop it without dropping real
# shell calls. Shell guards would misread the program (a long one trips the
# classifier's word limits), and add no protection: every command or patch it
# runs reaches the hooks again as its own `Bash` or `apply_patch` call.
#
# The exception is `write_stdin`: Codex runs no hook for it, inside code mode
# or out, so typing into a shell session the program opened is never
# inspected on its own. A program that mentions it keeps the whole-program
# parse, as before code mode was recognized. A top-level `write_stdin` call
# is the same unhooked gap with or without code mode. The test is textual,
# an accepted low residual risk: dynamic property access
# (`tools["write_"+"stdin"]`, `tools[name]`, Unicode escapes) misses it, and
# the whole-program parse caught typed text only when it was literal.
#
# Only Codex and only these tool names: another runtime's `exec` and Codex's
# `Bash`, `shell`, and `exec_command` stay guarded. The substring tests keep
# every other call free of a jq fork: in JSON text, `exec` directly followed
# by an unescaped `"` ends a string token, so it is present whenever the tool
# name is spelled plainly. A name spelled with escapes misses the skip and is
# guarded as before. jq must see exactly one JSON value: the command parse
# reads every value in the stream, so a second one could carry a command past
# a skip decided by the first.
_hook_codex_code_mode_call() {
  [[ "${_HOOK_INPUT:-}" == *'exec"'* ]] || return 1
  [[ "$_HOOK_INPUT" == *write_stdin* ]] && return 1
  local _cm_agent _cm_tool
  _hook_agent_name _cm_agent
  [ "$_cm_agent" = codex ] || return 1
  _cm_tool=$(printf '%s' "$_HOOK_INPUT" |
    jq -rs 'select(length == 1) | .[0].tool_name? | strings' 2>/dev/null) || return 1
  case "$_cm_tool" in
    exec | functions.exec) return 0 ;;
  esac
  return 1
}

# Parses the shell command from hook JSON input. Caches the full JSON in
# _HOOK_INPUT (same contract as _hook_parse_mcp) so agent-specific and local
# extensions can read additional fields. Sets AGENTGUARD_CMD_TRIMMED (full command,
# exported for local `-work` variants) and AGENTGUARD_CMD_LINE1 (first line only, for
# command-detection guards that must ignore heredoc bodies). Exits early if no
# command, or for a Codex code-mode program (_hook_codex_code_mode_call).
_hook_parse_command() {
  _hook_read_input || exit 0
  # A payload is present (genuinely empty stdin already returned above). If we
  # cannot parse it, a PRE-execution hook must FAIL CLOSED: the agent harness
  # parses the payload with its own (non-jq) reader and can still run
  # .tool_input.command, so a guard that treated an unreadable payload as "empty
  # command" would let the command run completely uninspected. A PostToolUse
  # hook can't prevent anything (the command already ran), so it stays a no-op
  # on parse failure rather than emitting a misleading block.
  #
  # `_hook_event_name` is derived from the hook's own filename (no jq), and for
  # this no-context hook `_hook_finish` just emits `{}` and exits 2 — so the
  # fail-closed block works even when jq is the thing that's missing.
  local _can_block=0 _event
  _hook_event_name _event
  [ "$_event" = "PreToolUse" ] && _can_block=1
  if ! command -v jq >/dev/null 2>&1; then
    if [ "$_can_block" = 1 ]; then
      _hook_block 'cannot inspect the command: jq is not on PATH. Install jq; refusing to run the tool call unguarded.'
      _hook_finish
    fi
    exit 0
  fi
  # One jq pass serves as both the validity check and the extraction: jq
  # exits nonzero on unparsable input and prints nothing for valid JSON
  # without a command field, which are exactly the two old branches below.
  # The `?` operators suppress type errors only (indexing a string, array,
  # or number as an object): the old extractor ignored those errors and
  # treated the payload as command-less, so suppressing them preserves the
  # exit-0 contract for valid-but-non-object JSON while still failing
  # closed on unparsable input. (Declare cmd first: `local` would mask the
  # substitution's exit status.)
  local cmd _line
  if ! cmd=$(printf '%s' "$_HOOK_INPUT" | jq -r '.tool_input?.command? // .tool_input?.cmd? // .toolInput?.command? // .toolInput?.cmd? // empty' 2>/dev/null); then
    if [ "$_can_block" = 1 ]; then
      _hook_block 'cannot inspect the command: the tool payload is not valid JSON. Refusing to run it unguarded.'
      _hook_finish
    fi
    exit 0
  fi
  # Valid JSON but no command field (or one that is only a NUL, which Bash
  # drops): there is nothing to run, so nothing to guard. Still answer with the
  # normal allow response; jq 1.7 decodes a lone \u0000 to an empty string.
  # _hook_finish always exits.
  [ -n "$cmd" ] || _hook_finish
  # Allow a Codex code-mode program without the shell parse or extensions.
  # The program goes into this hook's record as its command, so the audit
  # text survives even when the recorder's event record is lost.
  if _hook_codex_code_mode_call; then
    AGENTGUARD_CMD_TRIMMED="$cmd"
    _hook_finish
  fi
  _hook_cd_to_command_cwd "$_can_block"
  # Strip leading whitespace exactly like the historical
  # `sed 's/^[[:space:]]*//'` (every line: sed is line-oriented, so a leading
  # newline survives into TRIMMED and empties the first line below). mapfile
  # keeps this linear; peeling one line at a time off the front copied the
  # rest of the command per line. The here-string's added newline yields the
  # final element that reproduces a trailing newline in the command.
  local -a _lines=()
  local _i
  # mapfile is Bash 4+; macOS /bin/bash 3.2 runs this hook too, so fall back
  # to a read loop there (also linear, just slower on huge inputs).
  if ((BASH_VERSINFO[0] >= 4)); then
    mapfile -t _lines <<<"$cmd"
  else
    while IFS= read -r _line; do _lines+=("$_line"); done <<<"$cmd"
  fi
  AGENTGUARD_CMD_TRIMMED=''
  for ((_i = 0; _i < ${#_lines[@]}; _i++)); do
    _line="${_lines[_i]}"
    # Anchored regex, not `${_line%%[![:space:]]*}`: Bash's longest-suffix
    # match is quadratic in the line length (a 1 MiB line took 30 seconds).
    [[ "$_line" =~ ^[[:space:]]+ ]] && _line="${_line:${#BASH_REMATCH[0]}}"
    if [ "$_i" -eq 0 ]; then
      # First line only — heredoc bodies (commit messages, etc.) start on
      # line 2 and must not trigger command-detection guards. Taken here
      # because `${TRIMMED%%$'\n'*}` is quadratic in the command length.
      # shellcheck disable=SC2034 # Exported by _hook_export_if_fits below.
      AGENTGUARD_CMD_LINE1="$_line"
    else
      AGENTGUARD_CMD_TRIMMED+=$'\n'
    fi
    AGENTGUARD_CMD_TRIMMED+="${_line}"
  done
  _hook_export_if_fits AGENTGUARD_CMD_TRIMMED AGENTGUARD_CMD_LINE1
}

# Codex reports a shell call's result as one plain string in tool_response
# (stdout and stderr combined). Muse also sends a string, but one holding a
# JSON envelope whose `output` is the combined text and whose `exit_code` /
# `terminal_status` carry the result; a command still running in the
# background has `execution_state: "background_running"` (and an empty
# `output`) instead of either. A Codex command can print text shaped
# like that envelope, so unwrapping needs both the detected runtime and the
# envelope's shape; anything else is taken as the raw string.
#
# These jq fragments are the one definition of the Muse envelope. The
# adapters splice them in only when the runtime is Muse: jq parses every
# definition it is handed, and every other runtime's post-bash would pay for
# it on each call.
_HOOK_MUSE_ENVELOPE_JQ='fromjson? | objects
  | select(has("output")
      and (has("exit_code") or has("terminal_status") or has("execution_state")))'
# A Muse call that ended without an exit code fails only on a known failure
# state. Anything else gives no status (so 0): a backgrounded shell (only an
# `execution_state` of `background_running`) is still running, and a
# cancelled command may already have done its work, so consumers gated on
# status fail open for it.
_HOOK_MUSE_STATUS_JQ='if .exit_code != null then .exit_code
  elif .terminal_status == "failed" or .terminal_status == "timed_out" then 1
  else empty end'

# Extracts shell stdout from PostToolUse-style payloads. Claude Code uses
# tool_response.stdout; other hook runners have used adjacent result/output
# object names, and Codex and Muse send one combined string (see
# _HOOK_MUSE_ENVELOPE_JQ), so keep the base post-bash scanner wired through
# this adapter instead of reading a Claude-shaped field directly.
#
# The runtime lookup is cached per process, so a caller running this inside
# `$(...)` should resolve _hook_agent_name in its own shell first; otherwise
# the lookup forks again and its answer dies with the subshell.
_hook_tool_stdout() {
  _hook_read_input || return 0
  local _tool_stdout_agent _tool_stdout_unwrap=''
  _hook_agent_name _tool_stdout_agent
  [ "$_tool_stdout_agent" != muse ] ||
    _tool_stdout_unwrap="| (($_HOOK_MUSE_ENVELOPE_JQ) | .output | strings) // ."
  printf '%s' "$_HOOK_INPUT" | jq -r '
    def text_value(v):
      if (v | type) == "string" then v else empty end;
    [
      text_value(.tool_response.stdout?),
      text_value(.tool_result.stdout?),
      text_value(.toolResult.stdout?),
      text_value(.tool_output.stdout?),
      text_value(.response.stdout?),
      text_value(.result.stdout?),
      text_value(.stdout?),
      (.tool_response? | strings '"$_tool_stdout_unwrap"')
    ] | map(select(. != "")) | .[0] // empty
  ' 2>/dev/null
}

# Succeeds when the payload's tool_response is a JSON string, the combined
# stdout+stderr shape Codex and Muse send, which _hook_tool_stdout already
# returns whole. Builtin, so a caller can skip _hook_tool_stderr's subshell
# and jq. An unescaped `"tool_response"` followed by `:` can only be an object
# key: inside a JSON string its quotes would be escaped.
_hook_tool_response_is_string() {
  _hook_read_input || return 1
  # C locale: byte matching, several times faster than multibyte on large
  # payloads.
  local LC_ALL=C
  [[ "$_HOOK_INPUT" =~ \"tool_response\"[[:space:]]*:[[:space:]]*\" ]]
}

# Extracts shell stderr from PostToolUse-style payloads, mirroring
# _hook_tool_stdout's runner-neutral field lookup.
_hook_tool_stderr() {
  _hook_read_input || return 0
  printf '%s' "$_HOOK_INPUT" | jq -r '
    def text_value(v):
      if (v | type) == "string" then v else empty end;
    [
      text_value(.tool_response.stderr?),
      text_value(.tool_result.stderr?),
      text_value(.toolResult.stderr?),
      text_value(.tool_output.stderr?),
      text_value(.response.stderr?),
      text_value(.result.stderr?),
      text_value(.stderr?)
    ] | map(select(. != "")) | .[0] // empty
  ' 2>/dev/null
}

# Succeeds when the shell tool call itself runs detached from the agent turn:
# Claude Code's Bash tool sets tool_input.run_in_background, and Gemini CLI's
# shell tool sets is_background (taken from the Gemini CLI tool schema, not
# verified against a local install; a wrong field name only fails to suppress
# advice). In a post-tool payload, a Muse result envelope reports a shell it
# backgrounded as execution_state `background_running` (terminal_status is
# accepted too, should a release report it there). Runners without such
# a signal (Codex, OpenCode) background only through shell syntax, which the
# command classifier sees. A payload without any of those names cannot carry
# them, so a builtin match skips the jq fork for the common foreground call;
# callers still ask only after a guard has already matched.
_hook_tool_runs_in_background() {
  _hook_read_input || return 1
  # No local C locale: restoring an uninstalled caller locale on return
  # makes bash print a setlocale warning, and this runs only after a match.
  local _background_agent _background_muse='empty'
  case "$_HOOK_INPUT" in
    *run_in_background* | *is_background* | *background_running*) ;;
    *) return 1 ;;
  esac
  # The envelope is spliced in only for Muse, as the other adapters do.
  _hook_agent_name _background_agent
  [ "$_background_agent" != muse ] ||
    _background_muse="(.tool_response? | strings | $_HOOK_MUSE_ENVELOPE_JQ
      | .execution_state == \"background_running\" or .terminal_status == \"background_running\")"
  printf '%s' "$_HOOK_INPUT" | jq -e '
    [ ((.tool_input? // .toolInput?) | objects |
        .run_in_background == true or .is_background == true),
      '"$_background_muse"' ] | any
  ' >/dev/null 2>&1
}

# Parses edited file paths from hook JSON input. Edit/Write style tools pass a
# single file_path; Codex API apply_patch passes a patch body (in Codex hook
# payloads, as tool_input.command), so extract the file headers from that
# structured patch format.
_hook_parse_edit_files() {
  if ! _hook_read_input; then
    AGENTGUARD_EDIT_FILES=''
    AGENTGUARD_EDIT_FILE=''
    export AGENTGUARD_EDIT_FILES AGENTGUARD_EDIT_FILE
    return 0
  fi
  AGENTGUARD_EDIT_FILES=$(printf '%s' "$_HOOK_INPUT" | jq -r '
    def tool_payload:
      .tool_input // .toolInput;
    def patch_text:
      if (tool_payload | type) == "string" then tool_payload
      elif (tool_payload | type) == "object" then
        (tool_payload.patch // tool_payload.input // tool_payload.diff // tool_payload.command // empty)
      else empty end;
    def first_seen:
      reduce .[] as $item ([]; if index($item) then . else . + [$item] end);
    [
      (tool_payload.file_path? // empty),
      (tool_payload.path? // empty),
      (patch_text | strings | split("\n")[] |
        select(test("^\\*\\*\\* (Update|Add|Delete) File: |^\\*\\*\\* Move to: ")) |
        sub("^\\*\\*\\* (Update|Add|Delete) File: "; "") |
        sub("^\\*\\*\\* Move to: "; ""))
    ] | map(select(. != "")) | first_seen[]
  ' 2>/dev/null)
  # First path; `read` stays linear where `${FILES%%$'\n'*}` is quadratic in
  # the payload length.
  IFS= read -r AGENTGUARD_EDIT_FILE <<<"$AGENTGUARD_EDIT_FILES" || AGENTGUARD_EDIT_FILE=''
  _hook_export_if_fits AGENTGUARD_EDIT_FILES AGENTGUARD_EDIT_FILE
}

# Parses MCP tool info from hook JSON input. Sets _HOOK_INPUT (full JSON for
# downstream field extraction), _HOOK_MCP_SERVER, _HOOK_MCP_TOOL_NAME, and
# _HOOK_MCP_FAIL_FILE. Exits early if the tool name or server can't be
# extracted.
_hook_parse_mcp() {
  _hook_read_input || exit 0
  local tool_name remainder context_server='' context_tool=''
  # One jq for the name and Gemini's structured MCP identity, keeping the
  # hook's parse budget. NUL-delimited: a tool name may contain a newline,
  # which would shift newline-delimited fields (tool_name truncated, the
  # context fields misassigned). NULs are stripped per field first: JSON
  # allows \u0000 escapes and jq would emit the raw byte, which would shift
  # NUL-delimited fields the same way (bash cannot hold NUL in a variable
  # anyway). split/join rather than gsub, matching the input-read path:
  # jq 1.6 regex costs ~1 ms on this hot path. Each slot always emits its
  # terminator, so a non-string value dropped by `strings` leaves an empty
  # field rather than shifting the rest.
  {
    IFS= read -r -d '' tool_name || true
    IFS= read -r -d '' context_server || true
    IFS= read -r -d '' context_tool || true
  } < <(printf '%s' "$_HOOK_INPUT" | jq -j '
    def nulstrip: split("\u0000") | join("");
    ((.tool_name // .toolName // "") | tostring | nulstrip), "\u0000",
    ((.mcp_context.server_name // "" | strings) | tostring | nulstrip), "\u0000",
    ((.mcp_context.tool_name // "" | strings) | tostring | nulstrip), "\u0000"
  ' 2>/dev/null)
  [ -z "$tool_name" ] && exit 0
  if [ -n "$context_server" ] && [ -n "$context_tool" ]; then
    # Gemini CLI sends the real server and tool names alongside its
    # mcp_<server>_<tool> spelling. Prefer them: a server name may itself
    # contain `_`, which no split of the qualified name can recover.
    _HOOK_MCP_SERVER="$context_server"
    _HOOK_MCP_TOOL_NAME="$context_tool"
  elif [[ "$tool_name" == mcp_[!_]*_?* ]] && [ "$(_hook_agent_name)" = "gemini" ]; then
    # Older Gemini payloads without mcp_context: split on the first `_`, as
    # Gemini's own parseMcpToolName does. Gated on the detected runtime
    # because elsewhere that spelling is just a tool name.
    remainder="${tool_name#mcp_}"
    _HOOK_MCP_SERVER="${remainder%%_*}"
    _HOOK_MCP_TOOL_NAME="${remainder#*_}"
  else
    case "$tool_name" in
      mcp__*__*)
        remainder="${tool_name#mcp__}"
        _HOOK_MCP_SERVER="${remainder%__*}"
        _HOOK_MCP_TOOL_NAME="${remainder##*__}"
        ;;
      *__*)
        # Grok (and Cursor-compat) MCP calls arrive as qualified server__tool
        # names, not Claude's mcp__server__tool prefix. Split on the first
        # separator so a tool name that itself contains __ stays intact.
        _HOOK_MCP_SERVER="${tool_name%%__*}"
        _HOOK_MCP_TOOL_NAME="${tool_name#*__}"
        ;;
      *) exit 0 ;;
    esac
  fi
  [ -z "$_HOOK_MCP_SERVER" ] && exit 0
  [ -z "$_HOOK_MCP_TOOL_NAME" ] && exit 0

  _HOOK_MCP_TOOL="$tool_name"
  # The server name names a state file. Gemini documents it as arbitrary
  # user-controlled text, so a `/` must not reach the path.
  _HOOK_MCP_FAIL_FILE="$_HOOK_STATE_DIR/mcp-failures-${_HOOK_MCP_SERVER//\//_}"
}

# The MCP circuit-breaker record in _HOOK_MCP_FAIL_FILE, one field per line:
# the consecutive failure count (first, where _hook_counter_read finds it),
# the epoch of the last failure or half-open probe, and the last failing
# tool and the start of its error text. Older AgentGuard wrote the count
# alone, so a missing or invalid epoch reads as empty. Sets _HOOK_MCP_FAILS,
# _HOOK_MCP_FAIL_EPOCH, _HOOK_MCP_FAIL_TOOL, and _HOOK_MCP_FAIL_ERROR.
_hook_mcp_failures_read() {
  local count='' epoch='' tool='' error=''
  if [ -f "$_HOOK_MCP_FAIL_FILE" ]; then
    {
      IFS= read -r count && IFS= read -r epoch && IFS= read -r tool &&
        IFS= read -r error
    } 2>/dev/null <"$_HOOK_MCP_FAIL_FILE"
  fi
  # Base 10 after a length check: a leading zero would otherwise be octal
  # (`08` an arithmetic error, which fails the hook closed on every later
  # call), and more than 15 digits would overflow.
  case "$count" in
    '' | *[!0-9]* | ????????????????*) count=0 ;;
  esac
  case "$epoch" in
    '' | *[!0-9]* | ????????????????*) epoch='' ;;
    *) epoch=$((10#$epoch)) ;;
  esac
  _HOOK_MCP_FAILS=$((10#$count))
  _HOOK_MCP_FAIL_EPOCH="$epoch"
  _HOOK_MCP_FAIL_TOOL="$tool"
  _HOOK_MCP_FAIL_ERROR="$error"
}

# Write the circuit-breaker record with failure count $1, last failing tool
# $2, and error text $3, stamped now. Line breaks would shift the fields.
_hook_mcp_failures_write() {
  # $'...' inside a quoted ${...//pattern} is literal text in Bash 3.2, so
  # the line breaks go through variables.
  local now='' tool="${2:-}" error="${3:-}" nl=$'\n' cr=$'\r'
  _hook_now now || now=''
  tool="${tool//[$nl$cr]/ }"
  error="${error//[$nl$cr]/ }"
  _hook_mkstate "${_HOOK_MCP_FAIL_FILE%/*}" || return 0
  _hook_write_atomic "$_HOOK_MCP_FAIL_FILE" "$1"$'\n'"$now"$'\n'"$tool"$'\n'"$error" || true
}

# Loads the command classifier on first use. Hooks that classify only some
# commands call this after a cheap text prefilter so ordinary commands never
# pay for sourcing it.
_hook_load_command_classifier() {
  declare -F _hook_command_fragments >/dev/null && return 0
  # shellcheck source=hook-command-classifier.sh
  # shellcheck disable=SC1091 # sibling module resolved from this file's dir.
  source "$_AGENTGUARD_LIB_DIR/hook-command-classifier.sh"
}

# Load the watch-obligation engine (watch.sh) and the GitHub recognizer
# helpers (watch-github.sh) on first use. Hooks call these only after a
# builtin prefilter matched, so other calls never pay for sourcing them.
_hook_load_watch() {
  declare -F _hook_watch_record >/dev/null && return 0
  # shellcheck source=watch.sh
  # shellcheck disable=SC1091 # sibling module resolved from this file's dir.
  source "$_AGENTGUARD_LIB_DIR/watch.sh"
}

_hook_load_watch_github() {
  _hook_load_watch && _hook_load_gh_helpers
}

# The GitHub helpers alone: post-bash's watch pass loads the engine itself
# only once a command really pushed or opened a pull request, so a
# prefilter match that turns out to be `gh pr view` parses less.
_hook_load_gh_helpers() {
  declare -F _hook_gh_pr_key_scope >/dev/null && return 0
  # shellcheck source=watch-github.sh
  # shellcheck disable=SC1091 # sibling module resolved from this file's dir.
  source "$_AGENTGUARD_LIB_DIR/watch-github.sh"
}

# Pull-request checks prefilters, shared by post-bash and the watch pass in
# watch-github.sh (_hook_gh_watch_pass). They live here, outside the lazily
# loaded library, so a command that matches none of them never loads it:
# only `git ... push`, `git ... pr-open|pr-submit|pr-restack|pr-sync-stack`
# (or its dashed `git-pr-*` form), or `gh ... pr` in command position (line
# start or after a shell separator or quote, optionally behind assignments
# or common wrappers) goes on to the command classifier, so long text that
# merely mentions the words stays cheap.
# A bare pull-request URL line from any GitHub host. Host, owner, and
# repository are limited to name characters: a recorded URL is echoed into a
# suggested command.
_HOOK_GH_PR_URL_RE='https://[A-Za-z0-9.-]+/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+/pull/[0-9]+[[:space:]]*$'
_hook_gh_prefilter_separators=$';&|(`"\'\n'
_hook_gh_prefilter_wrappers='[[:alpha:]_][[:alnum:]_]*=[^[:space:]]*|sudo|env|command|nohup|exec|xargs|timeout[[:blank:]]+[^[:space:]]+'
_hook_gh_prefilter_lead="(^|[${_hook_gh_prefilter_separators}]|\\\$\\()[[:blank:]]*((${_hook_gh_prefilter_wrappers})[[:blank:]]+)*"
_HOOK_GH_PREFILTER_GIT_PUSH="${_hook_gh_prefilter_lead}git([[:blank:]]+[^[:space:]]+)*[[:blank:]]+push([[:space:]]|$)"
_HOOK_GH_PREFILTER_GIT_PR="${_hook_gh_prefilter_lead}(git([[:blank:]]+[^[:space:]]+)*[[:blank:]]+|([^[:space:]]*/)?git-)pr-(open|submit|restack|sync-stack)([[:space:]]|$)"
_HOOK_GH_PREFILTER_GH_PR="${_hook_gh_prefilter_lead}gh([[:blank:]]+[^[:space:]]+)*[[:blank:]]+pr[[:space:]]"
unset _hook_gh_prefilter_separators _hook_gh_prefilter_wrappers _hook_gh_prefilter_lead
# Set once this hook process gave a PR checks reminder, or a watch pass
# skipped one as a repeat within the prompt (watch-github.sh), so neither a
# later pass nor post-bash's output-evidence reminder gives another.
_HOOK_GH_WATCH_REMINDED=''

# Whether command text $1 may run a command that starts pull-request checks
# or ends a pull request (builtin regexes only; the classifier
# decides). The `git pr-*` regex sits
# behind a substring match: it costs milliseconds on a long command, and
# almost no command names these.
_hook_gh_watch_prefilter() {
  [[ "$1" =~ $_HOOK_GH_PREFILTER_GIT_PUSH ]] && return 0
  case "$1" in
    *pr-open* | *pr-submit* | *pr-restack* | *pr-sync-stack*)
      [[ "$1" =~ $_HOOK_GH_PREFILTER_GIT_PR ]] && return 0
      ;;
  esac
  [[ "$1" =~ $_HOOK_GH_PREFILTER_GH_PR ]]
}

# Codex runs hooks in the host directory even when its native envelope names
# the shell's actual execution directory. Use that host-owned field, never an
# arbitrary tool_input.cwd/workdir that a Bash-compatible runtime may ignore.
# Older Codex releases report only the session directory; explicit `git -C`
# remains necessary there. Do not guess a directory from transcript contents.
_hook_cd_to_command_cwd() {
  local can_block="$1" agent target
  _hook_agent_name agent
  [ "$agent" = codex ] || return 0
  # Extensions are adjacent to the invoked launcher (including a symlink),
  # not to the command's repository. Freeze a relative invocation path before
  # changing cwd so repository contents cannot replace an extension.
  case "${_HOOK_SELF:-$0}" in
    /*) ;;
    *) _HOOK_SELF="${PWD%/}/${_HOOK_SELF:-$0}" ;;
  esac
  # Appending /. preserves trailing newlines in a valid pathname across the
  # command substitution; NUL cannot be represented in a shell pathname.
  if target=$(printf '%s' "$_HOOK_INPUT" | jq -r '
    if type != "object" or (has("cwd") | not) then empty
    elif (.cwd | type) == "string" then
      if (.cwd | startswith("/")) and (.cwd | contains("\u0000") | not)
      then .cwd + "/." else error("invalid cwd") end
    else error("invalid cwd") end
  ' 2>/dev/null) && { [ -z "$target" ] || cd -P -- "$target" 2>/dev/null; }; then
    return 0
  fi
  _HOOK_COMMAND_CWD_VALID=0
  if [ "$can_block" = 1 ]; then
    _hook_block 'cannot inspect the command directory: Codex supplied an invalid or inaccessible cwd. Refusing to classify the command in another directory.'
    _hook_finish
  fi
  _hook_warn 'Codex supplied an invalid or inaccessible command directory; repository watch bookkeeping is skipped, but command output is still inspected.'
}

# Uses the command classifier to change into a leading `cd` target. Used by
# pre-bash and post-bash local `-work` variants to resolve repo context when
# the agent's command starts with cd. No-op if the first top-level command
# fragment is not cd or the directory doesn't exist.
_hook_cd_to_target() {
  local fragment="" fragments target_dir

  _hook_load_command_classifier || return 0

  fragments="$(_hook_command_fragments "$AGENTGUARD_CMD_TRIMMED")" || return 0
  IFS= read -r fragment <<<"$fragments"
  [ -n "$fragment" ] || return 0

  target_dir=$(_fragment_initial_cd_target "$fragment") || return 0
  target_dir="$(_hook_resolve_dir "$PWD" "$target_dir")" || return 0
  cd "$target_dir" || return 0
}

# --- Hive Memory integration ---

_hook_hm_resolve_config() {
  local base

  # Match Hive Memory's own precedence exactly. An explicitly set override is
  # authoritative even when it is empty or relative, so availability must not
  # silently fall through to another config. XDG base directories, unlike
  # tool-specific path overrides, are valid only when absolute.
  if [ -n "${HIVE_MEMORY_CONFIG+x}" ]; then
    _HOOK_HM_CONFIG_PATH="$HIVE_MEMORY_CONFIG"
    return 0
  fi

  case "${XDG_CONFIG_HOME:-}" in
    /*) base="${XDG_CONFIG_HOME%/}" ;;
    *)
      [ -n "${HOME:-}" ] || return 1
      base="${HOME%/}/.config"
      ;;
  esac
  _HOOK_HM_CONFIG_PATH="$base/hive-memory/config.toml"
}

_hook_hm_available() {
  # Tests and emergency debugging can disable Hive Memory without changing the
  # installed hook config. Production defaults to enabled so memory context is
  # automatic once `hm` and its config are present.
  [ "${AGENTGUARD_HIVE_MEMORY_HOOKS:-1}" != "0" ] || return 1
  # `hm hook` may run lower-level `hm` maintenance commands. If those commands
  # themselves trigger agent hooks, skip here so a refresh/render cycle cannot
  # recursively call back into Hive Memory.
  _hook_hm_backend && return 1
  command -v hm >/dev/null 2>&1 || return 1
  _hook_hm_resolve_config || return 1
  [ -n "$_HOOK_HM_CONFIG_PATH" ] || return 1
  [ -f "$_HOOK_HM_CONFIG_PATH" ] || return 1
}

_hook_hm_read_input() {
  _hook_read_input || return 0
}

_hook_hm_project_hint_is_home() {
  local hint="${1%/}" home="${HOME:-}"
  home="${home%/}"
  [ -n "$home" ] && [ "$hint" = "$home" ]
}

_hook_hm_project_hint() {
  _hook_hm_read_input
  if [ -n "${_HOOK_INPUT+x}" ]; then
    local hint
    hint=$(printf '%s' "$_HOOK_INPUT" | jq -r '
      [
        .tool_input.file_path?,
        .tool_input.path?,
        .tool_input.cwd?,
        .toolInput.file_path?,
        .toolInput.path?,
        .toolInput.cwd?,
        .cwd?,
        .workspaceRoot?,
        .workspace.current_dir?,
        .project_dir?
      ] | map(select(type == "string" and . != "")) | .[0] // empty
    ' 2>/dev/null)
    [ -n "$hint" ] && {
      _hook_hm_project_hint_is_home "$hint" && return 0
      printf '%s\n' "$hint"
      return 0
    }
  fi
  local cwd
  cwd=$(pwd) || return 0
  _hook_hm_project_hint_is_home "$cwd" && return 0
  printf '%s\n' "$cwd"
}

_hook_hm_prompt_text() {
  _hook_hm_read_input
  printf '%s' "${_HOOK_INPUT:-}" | jq -r '
    [
      .prompt?,
      .user_prompt?,
      .message?,
      .input?,
      .tool_input.prompt?,
      .toolInput.prompt?
    ]
    | map(select(type == "string" and . != ""))
    | .[0] // empty
  ' 2>/dev/null
}

# Print the tool call's exit status as the payload reports it (Muse's
# envelope, then the usual exit-code and status fields), or nothing when it
# reports none, or none that reads as a status.
_hook_tool_status_field() {
  local _status_agent _status_muse=''
  _hook_hm_read_input
  _hook_agent_name _status_agent
  [ "$_status_agent" != muse ] ||
    _status_muse="(.tool_response? | strings | $_HOOK_MUSE_ENVELOPE_JQ | $_HOOK_MUSE_STATUS_JQ) //"
  printf '%s' "${_HOOK_INPUT:-}" | jq -r '
    # A negative code (a signal number reported as -N) is still a failure.
    def status_code(v):
      if v == null then empty
      elif (v | type) == "number" then (if v < 0 then 1 else v end)
      elif (v | type) == "string" then
        (v | ascii_downcase) as $s |
        if ($s | test("^[0-9]+$")) then ($s | tonumber)
        elif ($s | test("^-[0-9]+$")) then 1
        elif (["success", "succeeded", "ok", "pass", "passed"] | index($s)) then 0
        elif (["failure", "failed", "error", "errored", "fail"] | index($s)) then 1
        else empty end
      elif (v | type) == "boolean" then
        if v then 1 else 0 end
      else empty end;
    # `?` on the object lookups: a string tool_response (Codex, Muse) has no
    # fields, and an unguarded lookup would fail the whole program.
    '"$_status_muse"' .tool_response.exit_code?
    // .tool_response.status?
    // .tool_result.exit_code?
    // .tool_result.status?
    // .toolResult.exit_code?
    // .toolResult.status?
    // .tool_result_is_error
    // .status
    | status_code(.)
  ' 2>/dev/null
}

# Print the tool call's exit status, or 0 when the payload reports none
# (_hook_tool_status_known tells those apart).
_hook_hm_tool_status() {
  local status
  _hook_hm_read_input
  status=$(_hook_tool_status_field) || status=''
  case "$status" in
    '' | *[!0-9]*)
      printf '0\n'
      ;;
    *)
      printf '%s\n' "$status"
      ;;
  esac
}

# Store in the variable named by $1 the tool call's exit status when the
# hook knows it, or nothing when 0 would only be a guess: the payload's own
# status (_hook_tool_status_field), else 0 for a Claude Code PostToolUse,
# since Claude Code sends a failed shell command to PostToolUseFailure
# (which post-bash does not handle) and reports no status on success. Not
# when it marks the call interrupted or reinterpreted a non-zero exit as
# success (`returnCodeInterpretation`, given for commands such as grep whose
# status 1 means "no match"). Other hosts without a status (Codex, Gemini, a
# Muse call cancelled before its envelope) read as unknown. For decisions a
# failed command must never trigger.
_hook_tool_status_known() {
  local _sk_status _sk_agent _sk_flags=''
  _hook_hm_read_input
  _sk_status=$(_hook_tool_status_field) || _sk_status=''
  case "$_sk_status" in
    *[!0-9]*) _sk_status='' ;;
  esac
  if [ -z "$_sk_status" ] && [ "${_HOOK_INPUT_EVENT:-}" != PostToolUseFailure ]; then
    _hook_agent_name _sk_agent
    if [ "$_sk_agent" = claude ]; then
      # `plain` only when jq read the payload and found neither marker.
      _sk_flags=$(printf '%s' "${_HOOK_INPUT:-}" | jq -r '
        if (.tool_response.interrupted? == true)
          or ((.tool_response.returnCodeInterpretation? // "") != "")
        then "marked" else "plain" end' 2>/dev/null) || _sk_flags=''
      [ "$_sk_flags" != plain ] || _sk_status=0
    fi
  fi
  printf -v "$1" '%s' "$_sk_status"
}

_hook_hm_apply_response() {
  local response="$1"
  local warning action kind body

  while IFS= read -r warning; do
    [ -n "$warning" ] || continue
    _hook_warn "Hive Memory: $warning"
  done < <(printf '%s' "$response" | jq -r '.warnings[]? // empty' 2>/dev/null)

  while IFS= read -r action; do
    [ -n "$action" ] || continue
    kind=$(printf '%s' "$action" | jq -r '.kind // empty' 2>/dev/null)
    body=$(printf '%s' "$action" | jq -r '.body // empty' 2>/dev/null)
    [ -n "$body" ] || continue
    case "$kind" in
      inject_context)
        _HOOK_HM_CONTEXT_EMITTED=1
        if [ -n "$_HOOK_HM_TRACKED" ]; then
          # Remember exactly where the memory context lands so _hook_finish
          # can drop it again if the final output would exceed the host limit.
          _HOOK_HM_CTX_PREFIX="$_HOOK_CTX"
          _HOOK_HM_CTX_BODY="$body"
        fi
        _hook_context "$body"
        ;;
      remind)
        _hook_remind "$body"
        ;;
      *)
        _hook_warn "Hive Memory returned unknown hook action: $kind"
        ;;
    esac
  done < <(printf '%s' "$response" | jq -c '.actions[]?' 2>/dev/null)
}

_hook_hm_warn_once() {
  local key="$1" message="$2"
  # Hook failures should be visible, but not repeated after every tool call in
  # a long-lived session if a sync mount or config is temporarily unavailable.
  _hook_once_per_session "hm-warn-$key" && _hook_warn "$message"
}

# Inline `bash -c` script backing _hook_timeout_prefix's fallback when
# neither a GNU-compatible `timeout` nor `gtimeout` is on PATH. That includes
# stock macOS (no coreutils) and BusyBox: BusyBox reports a timed-out child as
# status 143 instead of GNU's 124, so callers cannot distinguish the timeout
# from an independently SIGTERM-terminated command. Takes the budget in
# seconds as $1 and the guarded command as the rest. A one-shot sleep measures
# wall time independently of scheduler delays; its watchdog signals this
# wrapper, which TERMs then KILLs the child and exits 124 to match GNU timeout's
# convention. Both child processes are reaped on every exit path so a completed
# command cannot leave its timer behind. Must be a
# real executable (not a shell function) so it works as a plain word in
# _HOOK_TIMEOUT_PREFIX even when a caller execs it via `env` (env can only
# exec real binaries, not the calling shell's functions) — `bash` itself is
# always present since this whole library requires it already, so this adds
# no new dependency.
# shellcheck disable=SC2016 # single-quoted on purpose: expands later, inside the bash -c it's passed to.
_HOOK_PORTABLE_TIMEOUT_SCRIPT='
  seconds="$1"; shift
  target_pid=""
  target_pgid=""
  watchdog_pid=""
  handles_ready=0
  interrupt_status=0
  timed_out=0
  timer_failed=0

  # GNU timeout treats a zero duration as disabling the timeout. Preserve that
  # contract before creating a process group or watchdog in the fallback.
  if [[ "$seconds" =~ ^0*([.]0*)?$ ]]; then
    exec "$@"
  fi

  stop_target() {
    [ -n "$target_pgid" ] || return 0
    kill -TERM -- "-$target_pgid" 2>/dev/null || return 0
    # The PATH sleep may be the failing timer backend; this grace is advisory.
    sleep 0.1 || true
    kill -KILL -- "-$target_pgid" 2>/dev/null || true
  }

  stop_watchdog() {
    [ -n "$watchdog_pid" ] || return 0
    kill -TERM -- "-$watchdog_pid" 2>/dev/null || true
    wait "$watchdog_pid" 2>/dev/null || true
    watchdog_pid=""
  }

  cleanup() {
    trap - EXIT
    # Cleanup is idempotent and owns both child lifecycles. Ignore repeated
    # signals until they are reaped; restoring defaults here lets a second
    # signal kill the wrapper between TERM and KILL and strand its children.
    trap "" HUP INT QUIT TERM USR1 USR2
    stop_watchdog
    stop_target
    [ -n "$target_pid" ] && wait "$target_pid" 2>/dev/null || true
  }

  expire() {
    timed_out=1
    stop_target
  }

  timer_error() {
    timer_failed=1
    stop_target
  }

  interrupt() {
    # Bash can deliver a signal after fork and before the following assignment.
    # Keep the first status and let launch publish both groups before exiting.
    ((interrupt_status == 0)) || return 0
    interrupt_status=$1
    ((handles_ready == 0)) || exit "$interrupt_status"
  }

  trap cleanup EXIT
  trap "interrupt 129" HUP
  trap "interrupt 130" INT
  trap "interrupt 131" QUIT
  trap "interrupt 143" TERM
  trap expire USR1
  trap timer_error USR2

  # Monitor mode gives this one asynchronous job a distinct process group on
  # Bash 3.2 and newer without requiring GNU `setsid`. Descendants inherit that
  # group, so timeout and interruption cleanup cannot strand grandchildren.
  # Restore the inherited monitor option inside the child before exec so an
  # exported SHELLOPTS value remains identical to direct execution.
  monitor_was_on=0
  case $- in
    *m*) monitor_was_on=1 ;;
  esac
  # A shell can inherit the monitor flag without active job control.
  set +m
  set -m
  (
    [ "$monitor_was_on" -eq 1 ] || set +m
    exec "$@"
  ) &
  target_pid=$!
  target_pgid=$target_pid
  wrapper_pid=$$

  (
    # The timer stays in the watchdog group. Waiting in the foreground lets
    # Bash reap sleep before running the trap after a group-wide stop.
    set +m
    trap "exit 0" HUP INT QUIT TERM
    if sleep "$seconds"; then
      kill -USR1 "$wrapper_pid" 2>/dev/null || true
    else
      kill -USR2 "$wrapper_pid" 2>/dev/null || true
    fi
  ) </dev/null >/dev/null 2>&1 &
  watchdog_pid=$!
  [ "$monitor_was_on" -eq 1 ] || set +m
  handles_ready=1
  ((interrupt_status == 0)) || exit "$interrupt_status"

  if wait "$target_pid"; then
    target_status=0
  else
    target_status=$?
  fi
  if [ "$timed_out" -eq 1 ] || [ "$timer_failed" -eq 1 ]; then
    wait "$target_pid" 2>/dev/null || true
  fi
  target_pid=""
  stop_watchdog
  trap - EXIT HUP INT QUIT TERM USR1 USR2

  [ "$timed_out" -eq 0 ] || exit 124
  [ "$timer_failed" -eq 0 ] || exit 125
  exit "$target_status"
'

# Best-effort external timeout guard for a slow subprocess, general-purpose
# (not Hive Memory-specific). Sets the _HOOK_TIMEOUT_PREFIX array to prepend
# to the guarded command, preferring a GNU-compatible `timeout`/`gtimeout`
# binary and falling back to the portable bash implementation above so every
# platform exposes the same status-124 timeout contract.
_hook_timeout_prefix() {
  local seconds="$1" timeout_help=''

  # Own the duration grammar before selecting a backend so GNU extensions do
  # not behave differently from stock macOS or BusyBox. The status-only prefix
  # ignores every appended target argument and therefore cannot execute it.
  if [[ ! "$seconds" =~ ^([0-9]+([.][0-9]*)?|[.][0-9]+)$ ]]; then
    _HOOK_TIMEOUT_PREFIX=(bash -c 'exit 125' _)
    return 0
  fi

  # Backend probing shells out (`timeout --help`); the answer depends only on
  # PATH, so cache it per process and re-probe only when PATH changes.
  if [ "${_HOOK_TIMEOUT_BACKEND_PATH:-}" != "${PATH:-}" ]; then
    _HOOK_TIMEOUT_BACKEND_PATH="${PATH:-}"
    if command -v timeout >/dev/null 2>&1; then
      timeout_help=$(timeout --help 2>&1 || true)
      if [[ "$timeout_help" == *BusyBox* ]]; then
        _HOOK_TIMEOUT_BACKEND=portable
      else
        _HOOK_TIMEOUT_BACKEND=gnu
      fi
    elif command -v gtimeout >/dev/null 2>&1; then
      _HOOK_TIMEOUT_BACKEND=gtimeout
    else
      _HOOK_TIMEOUT_BACKEND=portable
    fi
  fi

  case "$_HOOK_TIMEOUT_BACKEND" in
    gnu) _HOOK_TIMEOUT_PREFIX=(timeout "$seconds") ;;
    gtimeout) _HOOK_TIMEOUT_PREFIX=(gtimeout "$seconds") ;;
    *) _HOOK_TIMEOUT_PREFIX=(bash -c "$_HOOK_PORTABLE_TIMEOUT_SCRIPT" _ "$seconds") ;;
  esac
}

_hook_hm_event() {
  # 125 until hm actually ran: a context reset that could not reach `hm` must
  # not count as recorded.
  _HOOK_HM_LAST_RC=125
  _hook_hm_available || return 0
  # One `hm` phase for the whole exchange (temp file, project hint, the
  # timeout-guarded call, applying its response): that is the cost a memory
  # backend adds to the hook.
  _hook_timed hm _hook_hm_exchange "$@"
}

# Run `hm hook <event> [args...]` and apply its response; the body of
# _hook_hm_event once Hive Memory is known to be available.
_hook_hm_exchange() {
  local event="$1"
  shift
  local project="" err rc project_infer=1
  local -a hm_args
  _hook_hm_read_input
  err=$(mktemp "${TMPDIR:-/tmp}/hm-hook.XXXXXX") || return 0

  # Keep hook scripts policy-light: they pass event facts, and `hm` resolves
  # agent identity, project/store affinity, context freshness, and refresh
  # coalescing from config and hook state.
  hm_args=(hook "$event")
  case "$event" in
    stop | tool-complete | context-reset)
      # Intentionally omit project context for these events. `session-start`
      # and `prompt-submit` are the project-aware context boundaries;
      # `tool-complete` only reports status, and passing a project hint here
      # forces `hm` through VCS discovery after every tool call.
      project_infer=0
      ;;
    *)
      project=$(_hook_hm_project_hint)
      if [ -n "$project" ]; then
        hm_args+=(--project "$project")
      else
        project_infer=0
      fi
      ;;
  esac
  hm_args+=(--json "$@")

  # `hm`'s canonical store for a given alias can be a network-backed mount
  # (e.g. an rclone/cloud-synced Google Drive path) with no latency bound of
  # its own. Guard the call with a short external timeout so a slow or
  # unreachable store degrades to "skip memory context this turn" well
  # inside the hook runner's own timeout budget, instead of risking the
  # whole hook process getting killed later and its output discarded.
  _hook_timeout_prefix "${AGENTGUARD_HIVE_MEMORY_TIMEOUT:-2}"

  _hook_hm_run "$err" "$project_infer" "$project" "${hm_args[@]}" \
    ${_HOOK_HM_DELIVERY_ARGS[@]+"${_HOOK_HM_DELIVERY_ARGS[@]}"}
  rc=$?
  if [ "$rc" -eq 2 ] && [ "${#_HOOK_HM_DELIVERY_ARGS[@]}" -gt 0 ]; then
    # `hm` exits 2 only for command-line usage errors, so an installed `hm`
    # older than delivery tracking rejects the optional flags this way. Run
    # the untracked command it understands instead of losing memory context.
    _hook_hm_note_once "untracked" "Hive Memory predates delivery tracking; using untracked hooks"
    _HOOK_HM_DELIVERY_ARGS=()
    _HOOK_HM_TRACKED=''
    _hook_hm_run "$err" "$project_infer" "$project" "${hm_args[@]}"
    rc=$?
  fi
  # Delivery arguments belong to this one event.
  _HOOK_HM_DELIVERY_ARGS=()
  _HOOK_HM_LAST_RC=$rc
  # The audit record's hm_exit: set only once `hm` really ran, so 125 from
  # the availability gate above is never mistaken for an hm failure.
  _HOOK_HM_RAN_RC=$rc
  # A tracked call can fail after `hm` recorded its output as delivered (the
  # timeout guard killing it, for example), and the output is discarded here:
  # leave a reset pending so the next prompt re-sends.
  [ "$rc" -eq 0 ] || [ -z "$_HOOK_HM_TRACKED" ] || _hook_hm_mark_dirty
  if [ "$rc" -ne 0 ] && [ -n "$_HOOK_HM_QUIET" ]; then
    # Hooks whose response cannot carry context (PreCompact) report on stderr
    # and telemetry only, under their own once-keys, so they never use up the
    # once-per-session warnings a later prompt would show the model.
    if [ "$rc" -eq 2 ]; then
      _hook_hm_note_once "untracked-$event" "Hive Memory predates $event; context loss will be retried"
    else
      _hook_hm_note_once "failed-$event" "Hive Memory $event failed with status $rc"
    fi
    rm -f "$err"
    return 0
  fi
  if [ "$rc" -ne 0 ]; then
    if [ "$rc" -eq 124 ]; then
      _hook_hm_warn_once "timeout" "Hive Memory hook timed out after ${AGENTGUARD_HIVE_MEMORY_TIMEOUT:-2}s — skipping memory context this turn"
    elif [ -s "$err" ]; then
      _hook_hm_warn_once "failed" "Hive Memory hook failed: $(tr '\n' ' ' <"$err")"
    else
      _hook_hm_warn_once "failed" "Hive Memory hook failed with status $rc"
    fi
    rm -f "$err"
    return 0
  fi
  rm -f "$err"

  _hook_hm_apply_response "$_HOOK_HM_RESPONSE"
}

# Run one `hm` command with the hook environment and the timeout prefix from
# _hook_timeout_prefix. Stores stdout in _HOOK_HM_RESPONSE, stderr in file $1,
# and returns hm's status. $2 is 0 to disable project inference, $3 the project
# hint; the rest is the hm argument list.
_hook_hm_run() {
  local err="$1" project_infer="$2" project="$3"
  shift 3
  if [ "$project_infer" -eq 0 ]; then
    _HOOK_HM_RESPONSE=$(
      env -u HIVE_MEMORY_PROJECT \
        HIVE_MEMORY_CONFIG="$_HOOK_HM_CONFIG_PATH" \
        HIVE_MEMORY_AGENT_ID="$(_hook_agent_name)" \
        HIVE_MEMORY_SESSION_ID="$_HOOK_SESSION_KEY" \
        HIVE_MEMORY_PROJECT_INFER=0 \
        HIVE_MEMORY_HOOK_ACTIVE=1 \
        HIVE_MEMORY_BACKGROUND_REFRESH=1 \
        "${_HOOK_TIMEOUT_PREFIX[@]}" hm "$@" 2>"$err"
    )
  else
    _HOOK_HM_RESPONSE=$(
      HIVE_MEMORY_CONFIG="$_HOOK_HM_CONFIG_PATH" \
        HIVE_MEMORY_AGENT_ID="$(_hook_agent_name)" \
        HIVE_MEMORY_SESSION_ID="$_HOOK_SESSION_KEY" \
        HIVE_MEMORY_PROJECT="$project" \
        HIVE_MEMORY_PROJECT_INFER="$project_infer" \
        HIVE_MEMORY_HOOK_ACTIVE=1 \
        HIVE_MEMORY_BACKGROUND_REFRESH=1 \
        "${_HOOK_TIMEOUT_PREFIX[@]}" hm "$@" 2>"$err"
    )
  fi
}

# Stderr and telemetry only, once per session: operational notes the model
# does not need, unlike _hook_hm_warn_once, which also reaches hook context.
_hook_hm_note_once() {
  _hook_once_per_session "hm-note-$1" || return 0
  _hook_telemetry_note _HOOK_TELEMETRY_WARNINGS "$2"
  printf 'WARNING: %s\n' "$2" >&2
}

# --- Hive Memory delivery tracking ---
#
# With tracking, `hm` skips memories the model can still see: a memory counts
# as delivered once `hm` emits it within the host's size limit. That is safe
# only when every way the host can lose context is reported to `hm`, so
# tracking is enabled per runtime, for runtimes whose signals were verified
# live (2026-10-13; Claude Code 2.1.291, Codex 0.159.3, Muse 1.4.8):
#   - Claude Code keeps hook context in the transcript until compaction
#     (PreCompact, then SessionStart source=compact) or /clear (a new session
#     id, SessionStart source=clear). Hook additionalContext over 10,000
#     characters is replaced by a 2 KB preview, so it is not visible.
#   - Codex keeps context the same way; PreCompact fires at compaction and
#     SessionStart source=compact|clear|resume at the next prompt. Codex
#     0.165.0 spills additionalContext above 2,500 approximate tokens to a
#     file and shows only a preview (hooks/src/output_spill.rs). Its token
#     estimate is ceil(UTF-8 bytes / 4), so budget the complete context below
#     10,000 bytes, with 500 bytes of headroom. The saved full output is not
#     evidence that every memory reached the model.
#   - Muse replaces prompt-submit context on every turn (lifetime `turn`);
#     session-start context persists through compaction and resume, so
#     compaction needs no reset, and /clear starts a new session id. Hook
#     stdout over 16,384 bytes is dropped whole.
# Other runtimes stay untracked.

# Whether this hook belongs to the context window the hm session key names.
# A subagent (payload agent_id), or a nested agent that inherited its parent's
# session variables (payload session id differs from the key), has a separate
# context window and must not share the parent's delivered set.
_hook_hm_owns_session() {
  [ -n "$_HOOK_INPUT_SESSION" ] && [ "$_HOOK_INPUT_SESSION" = "$_HOOK_SESSION_KEY" ] ||
    return 1
  case "${_HOOK_INPUT:-}" in
    *'"agent_id"'* | *'"agentId"'*)
      if printf '%s' "$_HOOK_INPUT" |
        jq -e '(.agent_id // .agentId // "") | . != ""' >/dev/null 2>&1; then
        return 1
      fi
      ;;
  esac
}

# Set the delivery policy for hm event $1 (session-start, prompt-submit,
# context-reset): _HOOK_HM_LIFETIME, _HOOK_HM_LIMIT_KIND (`context`: bytes of
# additionalContext; `stdout`: bytes of the whole response; empty: no limit),
# and _HOOK_HM_LIMIT. Returns 1 when this hook must stay untracked.
_hook_hm_delivery_policy() {
  local event="$1"
  _HOOK_HM_LIFETIME=''
  _HOOK_HM_LIMIT_KIND=''
  _HOOK_HM_LIMIT=''
  _HOOK_HM_EVENT="$event"
  case "$event" in
    session-start) _HOOK_HM_EVENT_NAME=SessionStart ;;
    prompt-submit) _HOOK_HM_EVENT_NAME=UserPromptSubmit ;;
    *) _HOOK_HM_EVENT_NAME='' ;;
  esac
  case "${AGENTGUARD_HIVE_MEMORY_DELIVERY:-1}" in
    0 | false | no | off) return 1 ;;
  esac
  _hook_hm_owns_session || return 1
  [ -n "$_HOOK_HM_POLICY_AGENT" ] || _hook_agent_name _HOOK_HM_POLICY_AGENT
  case "$_HOOK_HM_POLICY_AGENT" in
    claude)
      _HOOK_HM_LIFETIME=persistent
      _HOOK_HM_LIMIT_KIND=context
      _HOOK_HM_LIMIT=10000
      ;;
    codex)
      _HOOK_HM_LIFETIME=persistent
      _HOOK_HM_LIMIT_KIND=context
      _HOOK_HM_LIMIT=9500
      ;;
    muse)
      case "$event" in
        prompt-submit) _HOOK_HM_LIFETIME=turn ;;
        # Compaction keeps Muse's session-start context and prompt context
        # never outlives its turn, so nothing visible is lost: a reset would
        # only re-send startup context on every later prompt.
        context-reset) return 1 ;;
        *) _HOOK_HM_LIFETIME=persistent ;;
      esac
      _HOOK_HM_LIMIT_KIND=stdout
      _HOOK_HM_LIMIT=16384
      ;;
    *) return 1 ;;
  esac
}

# Store in the variable named by $2 the size of text $1 in the host limit's
# units: bytes for `context` limits, bytes once escaped as a JSON string for
# `stdout` limits (Muse counts the raw JSON response).
_hook_hm_size() {
  local LC_ALL=C units
  if [ "$_HOOK_HM_LIMIT_KIND" = stdout ] && [ -n "$1" ]; then
    units=$(printf '%s' "$1" | jq -Rs . | wc -c) || units=''
    units=${units//[!0-9]/}
    # jq adds two quotes and a newline.
    units=$((${units:-0} > 3 ? ${units:-0} - 3 : 0))
  else
    # Shell string lengths remain locale-sensitive on some runtimes, including
    # Termux. Count bytes explicitly so UTF-8 cannot bypass the delivery cap.
    units=$(printf '%s' "$1" | wc -c) || units=''
    units=${units//[!0-9]/}
    # An unreadable size must not count an uncertain delivery as visible.
    [ -n "$units" ] || units="${_HOOK_HM_LIMIT:-0}"
  fi
  printf -v "$2" '%s' "$units"
}

# Per-event file (in the session state dir, suffixed with the hm event) with
# three numbers: the tail, in limit units, recorded from the last response
# whose context after Hive Memory's block (extension reminders, for example)
# pushed it over the host limit; 1 if the last tracked response with a memory
# block overflowed, else 0; and the overflows since the file was last
# forgotten. An accepted reset (_hook_hm_session_start) forgets it; a Muse
# project-change block (_hook_hm_prompt_submit) forgets only the tail, so the
# overflow count still bounds drops on Muse, which has no reset event.
_HOOK_HM_TAIL_PREFIX=hm-context-tail-
# After this many overflows the event stays untracked until the file is
# forgotten. Each overflow costs a dropped memory block and a re-send, so this
# bounds the cost however the tail varies; untracked output is today's.
_HOOK_HM_MAX_OVERFLOWS=3
# Smallest useful budget, in limit units. Below it the prompt runs untracked:
# a tracked block would carry little or nothing, while untracked output at
# least behaves like today (Claude shows a preview of oversized context).
_HOOK_HM_BUDGET_FLOOR=2048

# Read the tail file for the current hm event into the caller's `tail`,
# `overflowed`, and `overflows` variables (0 when missing or malformed).
_hook_hm_read_tail() {
  local LC_ALL=C
  tail=0 overflowed=0 overflows=0
  { read -r tail overflowed overflows <"$_HOOK_STATE_DIR/$_HOOK_HM_TAIL_PREFIX$_HOOK_HM_EVENT"; } \
    2>/dev/null || true
  case "$tail" in '' | *[!0-9]* | ??????*) tail=0 ;; esac
  case "$overflowed" in 1) ;; *) overflowed=0 ;; esac
  case "$overflows" in '' | *[!0-9]* | ???*) overflows=0 ;; esac
}

# Store in the variable named by $1 the largest memory context to request
# from `hm` so the final response stays inside the host limit: the limit minus
# context already present, the recorded tail for this event, and the optional
# AGENTGUARD_HIVE_MEMORY_CONTEXT_RESERVE floor. Returns 1 when the host has no
# limit, and 2 when this event should run untracked (too many overflows, or a
# budget under _HOOK_HM_BUDGET_FLOOR).
#
# There is no tail allowance until a response actually overflows. Untracked
# hooks overflow then too whenever the tracked block is a subset of theirs:
# session start and Muse context-change prompts. Claude/Codex prompts that add
# recall and Muse recall can be larger and cost one drop. Each overflow
# (_hook_hm_finalize_delivery) records its tail, and the next budget leaves
# room for it. A first tail over half the limit is recorded as half, so a
# one-off huge reminder still leaves room for memory; only consecutive
# overflows record it whole. The last overflow replaces the recorded tail, so
# it can shrink again. Drops are bounded by _HOOK_HM_MAX_OVERFLOWS, after
# which the event runs untracked until the tail is forgotten.
_hook_hm_context_budget() {
  local LC_ALL=C used=0 tail overflowed overflows reserve allowance envelope
  reserve="${AGENTGUARD_HIVE_MEMORY_CONTEXT_RESERVE:-0}"
  case "$reserve" in
    '' | *[!0-9]* | ??????*) reserve=0 ;;
  esac
  reserve=$((10#$reserve))
  case "$_HOOK_HM_LIMIT_KIND" in
    context) envelope=0 ;;
    stdout)
      # The strict-agent response around additionalContext, plus jq's
      # trailing newline (_hook_finish).
      envelope='{"hookSpecificOutput":{"hookEventName":"","additionalContext":""}}'
      envelope=$((${#envelope} + ${#_HOOK_HM_EVENT_NAME} + 1))
      ;;
    *) return 1 ;;
  esac
  _hook_hm_read_tail
  [ "$overflows" -lt "$_HOOK_HM_MAX_OVERFLOWS" ] || return 2
  [ "$reserve" -gt "$tail" ] && tail=$reserve
  [ -n "$_HOOK_CTX" ] && _hook_hm_size "$_HOOK_CTX"$'\n' used
  # The host drops a response at the limit, so stay one unit below. `hm`
  # counts JSON escaping the way jq does, so no further margin is needed.
  allowance=$((_HOOK_HM_LIMIT - 1 - envelope - used - tail))
  [ "$allowance" -ge "$_HOOK_HM_BUDGET_FLOOR" ] || return 2
  # The caller names its own variable; no local here may share that name.
  printf -v "$1" '%s' "$allowance"
}

# Prepare tracked delivery from the policy _hook_hm_delivery_policy just set;
# arguments (--reset) are passed through to `hm`. Returns 1, leaving the call
# untracked, when _hook_hm_context_budget says this event should run untracked.
_hook_hm_track() {
  local budget status=0
  _hook_hm_context_budget budget || status=$?
  if [ "$status" -eq 2 ]; then
    _hook_telemetry_note _HOOK_TELEMETRY_WARNINGS \
      "Hive Memory context untracked: too little room under the host limit"
    return 1
  fi
  _HOOK_HM_TRACKED=1
  _HOOK_HM_DELIVERY_ARGS=(--delivery "$_HOOK_HM_LIFETIME" "$@")
  if [ "$status" -eq 0 ]; then
    _HOOK_HM_DELIVERY_ARGS+=(--max-context-bytes "$budget")
    [ "$_HOOK_HM_LIMIT_KIND" = stdout ] && _HOOK_HM_DELIVERY_ARGS+=(--context-size json)
  fi
  return 0
}

# Return 0 when the last tracked `hm` call succeeded and emitted memory
# context: memories, pointers, or a header-only block (all memories already
# visible). Callers reset _HOOK_HM_CONTEXT_EMITTED before the call.
_hook_hm_emitted_context() {
  [ -n "$_HOOK_HM_TRACKED" ] && [ "$_HOOK_HM_LAST_RC" -eq 0 ] &&
    [ "$_HOOK_HM_CONTEXT_EMITTED" -eq 1 ]
}

# Forget every recorded tail and overflow count (a new context epoch).
_hook_hm_forget_tail() {
  # An empty state dir would aim the glob at the filesystem root.
  [ -n "${_HOOK_STATE_DIR:-}" ] || return 0
  # shellcheck disable=SC2115 # Guarded non-empty just above.
  rm -f "$_HOOK_STATE_DIR/$_HOOK_HM_TAIL_PREFIX"* 2>/dev/null || true
}

# Marker (in the session state dir) for a context loss `hm` has not recorded
# yet: a reset that failed (timeout, lock contention) must still happen before
# anything is skipped as already visible.
_HOOK_HM_DIRTY_MARKER=hm-context-dirty

_hook_hm_mark_dirty() {
  # No marker where Hive Memory is off or not installed; a configured hm that
  # was briefly unreachable still gets one.
  [ "${AGENTGUARD_HIVE_MEMORY_HOOKS:-1}" != "0" ] || return 0
  command -v hm >/dev/null 2>&1 || return 0
  _hook_mkstate "$_HOOK_STATE_DIR" || return 0
  : >"$_HOOK_STATE_DIR/$_HOOK_HM_DIRTY_MARKER" 2>/dev/null || true
}

# Called from _hook_finish. Re-checks the host limit against the final
# context and keeps the tail file current. `hm` already counted the memory
# context as delivered, so if it would push the response over the limit (the
# host would hide or drop it) it is removed, the context after it is recorded
# as this event's tail, and a context reset is left pending: the next prompt
# re-sends.
_hook_hm_finalize_delivery() {
  [ -n "$_HOOK_HM_TRACKED" ] && [ -n "$_HOOK_HM_CTX_BODY" ] && [ -n "$_HOOK_HM_LIMIT" ] ||
    return 0
  local LC_ALL=C size=0 segment rest='' tail overflowed overflows measured=''
  local half tail_file="$_HOOK_STATE_DIR/$_HOOK_HM_TAIL_PREFIX$_HOOK_HM_EVENT"

  case "$_HOOK_HM_LIMIT_KIND" in
    context) _hook_hm_size "$_HOOK_CTX" size ;;
    stdout)
      # Muse counts the raw response, so measure the exact strict-agent JSON
      # (and jq's trailing newline) that _hook_finish prints.
      size=$(printf '%s' "$_HOOK_CTX" |
        jq -Rsc --arg hook_event_name "$(_hook_event_name)" '{
          hookSpecificOutput: {
            hookEventName: $hook_event_name,
            additionalContext: .
          }
        }' | wc -c) || size=''
      size=${size//[!0-9]/}
      [ -n "$size" ] || size=$_HOOK_HM_LIMIT
      ;;
  esac
  _hook_hm_read_tail
  if [ "$size" -lt "$_HOOK_HM_LIMIT" ]; then
    # Fits: only the consecutive-overflow flag changes.
    if [ "$overflowed" = 1 ] && _hook_mkstate "$_HOOK_STATE_DIR"; then
      printf '%s 0 %s\n' "$tail" "$overflows" >"$tail_file" 2>/dev/null || true
    fi
    return 0
  fi
  if [ -n "$_HOOK_HM_CTX_PREFIX" ]; then
    segment="$_HOOK_HM_CTX_PREFIX"$'\n'"$_HOOK_HM_CTX_BODY"
  else
    segment="$_HOOK_HM_CTX_BODY"
  fi
  case "$_HOOK_CTX" in
    "$segment"*)
      rest="${_HOOK_CTX#"$segment"}"
      # The context after the memory block, its leading separator included
      # (none when the block alone overflowed).
      tail=0
      [ -z "$rest" ] || _hook_hm_size "$rest" tail
      measured=1
      [ -n "$_HOOK_HM_CTX_PREFIX" ] || rest="${rest#$'\n'}"
      _HOOK_CTX="$_HOOK_HM_CTX_PREFIX$rest"
      _hook_telemetry_note _HOOK_TELEMETRY_WARNINGS \
        "Hive Memory context dropped: the response would exceed the host limit"
      ;;
  esac
  overflows=$((overflows + 1))
  if [ -z "$measured" ]; then
    # Something rewrote the context around the memory block, so the tail
    # cannot be measured and the next budget could not leave room for it.
    # Fail safe: this event stays untracked until the tail is forgotten.
    overflows=$_HOOK_HM_MAX_OVERFLOWS
  elif [ "$overflowed" != 1 ]; then
    half=$((_HOOK_HM_LIMIT / 2))
    [ "$tail" -le "$half" ] || tail=$half
  fi
  if _hook_mkstate "$_HOOK_STATE_DIR"; then
    printf '%s 1 %s\n' "$tail" "$overflows" >"$tail_file" 2>/dev/null || true
  fi
  _hook_hm_mark_dirty
}

# Called from _hook_finish after the response: memory context `hm` counted as
# delivered that the host will not show (this hook blocked the prompt, or
# writing the response failed) leaves a context reset pending. Turn-lifetime
# context never joins the delivered set, so a reset would recover nothing and
# only re-send context the host still keeps.
_hook_hm_undelivered() {
  [ -n "$_HOOK_HM_TRACKED" ] && [ -n "$_HOOK_HM_CTX_BODY" ] || return 0
  [ "$_HOOK_HM_LIFETIME" != turn ] || return 0
  _hook_hm_mark_dirty
}

_hook_hm_session_start() {
  local marker source='' reset=''
  # Read hook stdin before checking the marker. Some runners only expose the
  # durable session id in JSON; checking the process-key marker first would miss
  # an existing session marker, and writing after _hook_hm_event could target a
  # stale path if reading stdin refreshes _HOOK_STATE_DIR.
  _hook_hm_read_input
  # Codex currently renders hook `additionalContext` visibly even when the hook
  # result also sets suppressOutput. Keep SessionStart useful as an initial
  # memory attach point, but do not inject the same stable-session context after
  # every hook process. PromptSubmit still has its own path for context changes
  # such as a project/store affinity switch.
  marker="$_HOOK_STATE_DIR/hm-session-start-context-emitted"
  if _hook_hm_delivery_policy session-start; then
    case "${_HOOK_INPUT:-}" in
      *'"source"'*)
        source=$(printf '%s' "$_HOOK_INPUT" | jq -r '.source // empty' 2>/dev/null) ||
          source=''
        ;;
    esac
    # Compaction, clear, and resume can remove earlier context from the
    # model's view, so they start a new epoch and re-inject past the marker.
    # The first SessionStart for a key resets too: a reused session key must
    # not inherit another session's delivered set.
    case "$source" in
      compact | clear | resume) reset=1 ;;
      *) [ -e "$marker" ] || reset=1 ;;
    esac
    [ -n "$reset" ] || return 0
    # Untracked when there is too little room; the reset then stays pending.
    _hook_hm_track --reset || true
  else
    [ ! -e "$marker" ] || return 0
  fi

  _HOOK_HM_CONTEXT_EMITTED=0
  _hook_hm_event session-start
  if [ -n "$reset" ]; then
    # Only a tracked call that `hm` accepted recorded the reset; an older
    # `hm` (retried untracked) or an unreachable one did not.
    # The new epoch also forgets recorded tails (see _hook_hm_context_budget).
    # A pending reset is cleared only once memory context went out under it.
    if [ "$_HOOK_HM_LAST_RC" -eq 0 ] && [ -n "$_HOOK_HM_TRACKED" ]; then
      _hook_hm_forget_tail
      if _hook_hm_emitted_context; then
        rm -f "$_HOOK_STATE_DIR/$_HOOK_HM_DIRTY_MARKER" 2>/dev/null || true
      else
        _hook_hm_mark_dirty
      fi
    else
      _hook_hm_mark_dirty
    fi
  fi
  if [ "$_HOOK_HM_CONTEXT_EMITTED" -eq 1 ]; then
    # Warnings also add hook context, but they do not deliver memory. Mark only
    # a real inject_context action so a timeout remains retryable after recovery.
    # _hook_hm_event also reads stdin for callers that did not already do so,
    # so derive the marker path from the post-event state as a final guard.
    marker="$_HOOK_STATE_DIR/hm-session-start-context-emitted"
    _hook_mkstate "$_HOOK_STATE_DIR" || return 0
    : >"$marker" 2>/dev/null || true
  fi
}

_hook_hm_prompt_submit() {
  local prompt dirty=''
  # Read stdin in this shell before extracting the prompt. Command substitution
  # runs helper calls in a subshell, so letting `_hook_hm_prompt_text` perform
  # the first read would consume hook JSON without preserving `_HOOK_INPUT` for
  # agent-specific and local extensions sourced later in this hook.
  _hook_hm_read_input
  prompt=$(_hook_hm_prompt_text)
  [ -n "$prompt" ] || return 0
  _HOOK_PROMPT_SUBMITTED=1
  if _hook_hm_available && _hook_hm_delivery_policy prompt-submit; then
    # Untracked when there is too little room (_hook_hm_track); a pending
    # reset then waits for a tracked prompt.
    if [ -e "$_HOOK_STATE_DIR/$_HOOK_HM_DIRTY_MARKER" ]; then
      dirty=1
      _hook_hm_track --reset || true
    else
      _hook_hm_track || true
    fi
  fi
  _HOOK_HM_CONTEXT_EMITTED=0
  _hook_hm_event prompt-submit --text "$prompt"
  # Clear a pending reset only once a tracked call accepted it and emitted
  # memory context under it (memories, pointers, or a header). An untracked
  # call (older `hm`, or too little room) never sent it, and a response with
  # no context re-sent nothing.
  if [ -n "$dirty" ] && _hook_hm_emitted_context; then
    rm -f "$_HOOK_STATE_DIR/$_HOOK_HM_DIRTY_MARKER" 2>/dev/null || true
  fi
  # A Muse project-change block forgets the recorded tail, so one overflow
  # cannot shrink Muse budgets for the rest of the session (Muse has no reset
  # event that would). The overflow count stays: it is what bounds drops.
  local tail overflowed overflows
  if [ "$_HOOK_HM_LIFETIME" = turn ] && [ -n "$_HOOK_HM_TRACKED" ] &&
    [ "$_HOOK_HM_LAST_RC" -eq 0 ] &&
    printf '%s' "$_HOOK_HM_RESPONSE" |
    jq -e '.context_emitted == true and .recall.reason == "context-selection-changed"' \
      >/dev/null 2>&1; then
    _hook_hm_read_tail
    if [ "$tail" -gt 0 ] || [ "$overflowed" = 1 ]; then
      printf '0 0 %s\n' "$overflows" \
        >"$_HOOK_STATE_DIR/$_HOOK_HM_TAIL_PREFIX$_HOOK_HM_EVENT" 2>/dev/null || true
    fi
  fi
}

# PreCompact: the host is about to drop earlier context. Record the loss so
# no memory is skipped as already visible afterwards. A failed reset leaves
# the dirty marker, which makes the next tracked prompt reset first.
_hook_hm_context_reset() {
  _hook_hm_read_input
  _hook_hm_delivery_policy context-reset || return 0
  _HOOK_HM_QUIET=1
  _hook_hm_event context-reset
  _HOOK_HM_QUIET=''
  [ "$_HOOK_HM_LAST_RC" -eq 0 ] || _hook_hm_mark_dirty
}

# Optional $1 overrides the derived status, for hooks that already know
# whether the tool call failed in a runtime-specific shape.
_hook_hm_tool_complete() {
  local _complete_agent
  # Checked here as well as in _hook_hm_event (both builtin): the status
  # argument below is a `$(...)` jq run, which would otherwise fork on every
  # tool call with Hive Memory off just to be thrown away.
  if ! _hook_hm_available; then
    _HOOK_HM_LAST_RC=125
    return 0
  fi
  # _hook_hm_tool_status reads the runtime inside the `$(...)` below, where a
  # cache miss would fork and its answer would die with the subshell. Every
  # hook resolves the runtime in this shell anyway (_hook_source_extensions),
  # so resolving it here first costs nothing.
  [ -n "${1:-}" ] || _hook_agent_name _complete_agent
  _hook_hm_event tool-complete --status "${1:-$(_hook_hm_tool_status)}"
}

_hook_hm_stop() {
  _hook_hm_event stop
}

# --- Telemetry ---

# Append message $2 to the accumulator named by $1 (record-separator joined).
_hook_telemetry_note() {
  local current="${!1}" message
  _hook_telemetry_field message "$2"
  if [ -n "$current" ]; then
    printf -v "$1" '%s\x1e%s' "$current" "$message"
  else
    printf -v "$1" '%s' "$message"
  fi
}

# Store $2 into the variable named by $1 with the record's ASCII separators
# (unit \x1f between fields, record \x1e between list items) replaced by their
# visible Unicode symbols. Messages, commands, and file names can carry
# agent-controlled bytes; a raw separator would shift every later field and
# let the model forge or hide parts of the audit record.
_hook_telemetry_field() {
  local value="$2"
  value="${value//$'\x1f'/␟}"
  value="${value//$'\x1e'/␞}"
  printf -v "$1" '%s' "$value"
}

# Store the length of $2 in bytes into the variable named by $1, whatever the
# caller's locale (${#var} counts characters in a UTF-8 locale).
_hook_telemetry_bytes() {
  local LC_ALL=C
  printf -v "$1" '%s' "${#2}"
}

# jq program that turns the unit-separated field stream written by
# _hook_telemetry_exit into one schema v1 record. The payload is the last
# field and is re-joined, so a stray separator inside it cannot shift columns.
# Raw payload text travels through stdin, never argv or the environment:
# Linux caps a single argument or variable at 128 KiB, which a PostToolUse
# payload carrying full command output easily exceeds.
# shellcheck disable=SC2016 # jq variables, not shell expansions.
_HOOK_TELEMETRY_JQ='
  def nonempty: select(. != null and . != "" and . != []);
  def list: if . == "" then [] else split("\u001e") end;
  split("\u001f") as $f
  | ($f[7:] | join("\u001f")) as $raw
  | (if $raw == "" then null
     else ($raw | try fromjson catch {unparsed: $raw}) end) as $payload
  | ($payload | if type == "object" then . else {} end) as $p
  | ($sec | tonumber | todate | sub("Z$"; ".\($frac)Z")) as $ts
  | {
      schema: $schema,
      kind: $kind,
      ts: $ts,
      agent: $agent,
      session_key: $key,
      state_key: (if $state_key == $key then null else $state_key end),
      launcher_key: (if $launcher == "" or $launcher == $key or $launcher == $state_key then null else $launcher end),
      session_id: (($p.session_id // $p.sessionId) | if type == "string" then . else null end),
      event: ($p.hook_event_name // $p.hookEventName // (if $event == "" then null else $event end)),
      hook: $hook,
      tool_name: ($p.tool_name // $p.toolName),
      tool_use_id: ($p.tool_use_id // $p.toolUseId // $p.tool_call_id // $p.toolCallId // $p.call_id // $p.callId),
      cwd: ($p.cwd // $pwd),
      host: $host,
      pid: ($pid | tonumber),
      ppid: ($ppid | tonumber),
      exit_status: ($status | tonumber),
      outcome: (if $status == "0" then "ok" elif $status == "2" then "blocked" else "error" end),
      duration_ms: ($duration | tonumber),
      blocked: ($f[0] | list),
      warnings: ($f[1] | list),
      reminders: ($f[2] | list),
      context: $f[3],
      command: $f[4],
      edit_files: ($f[5] | split("\n") | map(select(. != ""))),
      mcp_server: $f[6],
      decision: $decision,
      payload_truncated_chars: (if $truncated == "" or $kind != "event" then null else ($truncated | tonumber) end),
      phases: $phases,
      phases_unavailable: $phases_off,
      hm_exit: $hm_exit
    }
  | with_entries(select(.value | nonempty))
  | if $kind == "event" then . + {payload: $payload} else . end
'

# Definitions prepended to _HOOK_TELEMETRY_JQ, and the step appended to it,
# only for a record that has an error_tail, so every other record's jq parses
# none of it.
#   capbytes($n): at most $n UTF-8 bytes, cut on a character boundary. jq
#     counts bytes on every platform; Bash cannot, because Android libc treats
#     even the C locale as UTF-8. A string of $n characters has at least $n
#     bytes, and dropping ceil(excess / 4) characters per pass never
#     overshoots by more than three.
#   captail($n; $first): fit the lines into $n bytes in priority order: the
#     first line when it holds the kept internal error ($first), then the
#     last line (where a fatal Bash error lands), then the rest newest first.
#     Other lines are trimmed before an error is.
# shellcheck disable=SC2016 # jq variables, not shell expansions.
_HOOK_TELEMETRY_JQ_TAIL_DEFS='
  def capbytes($n):
    .[:$n] | until(utf8bytelength <= $n; .[:length - (((utf8bytelength - $n) + 3) / 4 | floor)]);
  def captail($n; $first):
    split("\n") as $l | ($l | length) as $k
    | ((if $first and $k > 1 then [0] else [] end) + [$k - 1] + [range($k - 2; 0; -1)]
       + (if ($first | not) and $k > 1 then [0] else [] end)) as $order
    | reduce $order[] as $i ({b: ($n - $k + 1), o: []};
        .b as $b | ($l[$i] | capbytes([$b, 0] | max)) as $s
        | .o[$i] = $s | .b = $b - ($s | utf8bytelength))
    | .o | join("\n");
'
# shellcheck disable=SC2016 # jq variables, not shell expansions.
_HOOK_TELEMETRY_JQ_TAIL_STEP='
  | . + {error_tail: ($error_tail | captail(1024; $tail_first))}
'

# Reduce the value of the variable named by $1, in place, to a portable path
# component for the telemetry tree: anything outside [[:alnum:]._:-] becomes
# `_`, a leading dot is replaced (dot-directories are invisible to listing
# globs, and `.`/`..` would escape), and the result is capped well below
# NAME_MAX. Session ids are untrusted input (payload JSON, runtime env), and
# the read-side CLI parses tab-separated rows and prints keys to terminals, so
# control characters must never reach a directory name. Real runtime ids
# (UUIDs, `ses_...`, `gemini-<pid>`) already fit and pass through unchanged.
_hook_telemetry_component() {
  # C locale: [[:alnum:]] is ASCII-only and the length cap counts bytes, so
  # the result is the same everywhere and always fits NAME_MAX (a UTF-8
  # locale would keep multibyte letters and could exceed 255 bytes).
  local LC_ALL=C
  local value="${!1}"
  value="${value//[![:alnum:]._:-]/_}"
  case "$value" in
    .*) value="_${value#.}" ;;
  esac
  value="${value:0:128}"
  [ -n "$value" ] || return 1
  printf -v "$1" '%s' "$value"
}

# Store the directory key for this hook's audit records into the variable
# named by $1, for detected agent $2 (no subshell: this runs on every hook
# exit). Guard state keys are tuned so a tool shell and its hooks agree inside
# one live process, which is the wrong trade-off for records kept for months:
#   - Gemini's state key is its CLI pid. Pids recycle within the retention
#     window, and every session `/clear` starts in one process shares it, so
#     unrelated sessions would merge. Gemini puts its real session id in every
#     payload (and in GEMINI_SESSION_ID), so records use that.
#   - Muse's launcher falls back to its pid when MUSE_SESSION_ID is unset, so
#     the payload's session id is preferred there too.
#   - Grok suffixes subagent state keys so concurrent children keep separate
#     circuit breakers. Claude and Muse subagent events carry the parent
#     session id, so Grok records file under the parent too; the child key
#     stays visible as the record's `state_key`.
# The branch follows the detected agent rather than AGENTGUARD_NAME so a
# hand-wired runtime (no identity prefix) is keyed the same way. Every other
# runtime's state key already is its durable session id.
_hook_telemetry_key() {
  local candidate=''
  case "${2:-}" in
    gemini) candidate="${_HOOK_INPUT_SESSION:-${GEMINI_SESSION_ID:-}}" ;;
    muse) candidate="${MUSE_SESSION_ID:-$_HOOK_INPUT_SESSION}" ;;
    grok)
      candidate="${GROK_SESSION_ID:-${AGENTGUARD_SESSION_ID:-}}"
      [ -n "$candidate" ] || candidate="${_HOOK_SESSION_KEY%%:*}"
      ;;
  esac
  [ -n "$candidate" ] || candidate="${_HOOK_SESSION_KEY:-}"
  _hook_telemetry_component candidate || return 1
  printf -v "$1" '%s' "$candidate"
}

# Close the open phase at microsecond time $2 and store the phases as a JSON
# object of milliseconds with microsecond precision (`{"load":1.234,...}`)
# into the variable named by $1: repeats summed in first-seen order, clock
# steps back clamped to zero. Summing here once at exit (builtins, a few
# hundred microseconds) is cheaper than doing it in the record's jq, which
# measurably slowed every record. Keys are reduced to the path-component set,
# spelled out because ranges and classes follow the locale, so the object is
# always valid for `--argjson` whatever names extensions pass to
# _hook_timed. Bash 5 only (the caller checks _HOOK_PHASES_ON).
_hook_phases_json() {
  local - entry raw name us total json='' IFS=$'\x1e'
  # Associative arrays (Bash 4+, fine here) keep each step constant-time: a
  # linear key search per entry measured three times slower. `keys` keeps
  # the first-seen order; `safe` caches each raw name's reduced key.
  local -A sums=() safe=()
  local -a keys=()
  set -f
  _hook_phase '' "$2"
  for entry in $_HOOK_PHASE_LOG; do
    raw="${entry%%$'\x1f'*}"
    us="${entry#*$'\x1f'}"
    case "$us" in
      '' | *[!0-9]* | ????????????????*) us=0 ;;
    esac
    # An empty subscript is an error for associative arrays.
    [ -n "$raw" ] || continue
    name="${safe[$raw]-}"
    if [ -z "$name" ]; then
      name="${raw//[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._:-]/_}"
      safe[$raw]="$name"
    fi
    total="${sums[$name]-}"
    [ -n "$total" ] || keys+=("$name")
    sums[$name]=$((${total:-0} + 10#$us))
  done
  for name in "${keys[@]}"; do
    total="${sums[$name]}"
    printf -v json '%s%s"%s":%d.%03d' "$json" "${json:+,}" "$name" \
      "$((total / 1000))" "$((total % 1000))"
  done
  printf -v "$1" '{%s}' "$json"
}

# Called from the EXIT trap (_hook_exit): write one audit record for this hook
# invocation. Running from the trap rather than _hook_finish covers every exit
# path, including early no-op exits and fail-closed parse errors, and observes
# the real exit status the host receives.
#
# Record kinds:
#   event — written by agent-hook-telemetry; carries the full host payload.
#   hook  — written by every other hook; carries the decision (exit status,
#           block/warn/remind messages, injected context, parsed command or
#           edit files) but not the payload, which the matching event record
#           already holds. Storing it twice would double the disk cost of
#           large tool outputs.
#
# Telemetry must never change hook behavior: every failure is silent, and the
# caller (_hook_exit) passes the final status and runs this in a subshell.
_hook_telemetry_exit() {
  local status="${1:-$?}" hook kind root agent key dir end_us elapsed duration
  local stem tmp event='' raw='' truncated='' max ctx cmd files server
  local phases=null phases_off=null program="$_HOOK_TELEMETRY_JQ"
  local -a tail_args=()
  local field_kb bound rawlen rawbytes limit trim_def
  _agentguard_telemetry_enabled || return 0
  _agentguard_telemetry_root root 2>/dev/null || return 0
  # Lifecycle hooks may never read stdin (their Hive Memory path skips the
  # read when `hm` is absent). Read it now so the session key comes from the
  # payload, exactly as agent-hook-telemetry's key does; otherwise runtimes
  # whose session id lives only in JSON would file this hook's record under
  # a fallback pid directory. The read is idempotent and bounded.
  if [ -n "${_HOOK_INPUT+x}" ] || [ -z "$_HOOK_INPUT_ATTEMPTED" ]; then
    _hook_read_input >/dev/null 2>&1 || true
  fi
  hook="${_HOOK_SELF:-$0}"
  hook="${hook##*/}"
  if [ "$hook" = "agent-hook-telemetry" ]; then
    kind=event
  else
    kind=hook
    # Fallback only, for hooks that received no payload (the payload's own
    # event name wins in the jq program). _hook_event_name maps to response
    # schema names and defaults unknown hooks to UserPromptSubmit, which would
    # mislabel session-end and notification records, so map explicitly and
    # leave anything unrecognized unnamed.
    case "${hook#agent-hook-}" in
      pre-*) event=PreToolUse ;;
      post-*) event=PostToolUse ;;
      session-start*) event=SessionStart ;;
      session-end*) event=SessionEnd ;;
      prompt-submit*) event=UserPromptSubmit ;;
      compact*) event=PreCompact ;;
      permission-request*) event=PermissionRequest ;;
      stop*) event=Stop ;;
      notification*) event=Notification ;;
    esac
  fi
  _hook_agent_name agent 2>/dev/null
  # stderr: restoring an uninstalled caller LC_ALL after the helpers' local
  # C locale makes bash print setlocale warnings.
  _hook_telemetry_component agent 2>/dev/null || agent=agent
  _hook_telemetry_key key "$agent" 2>/dev/null || return 0
  dir="$root/sessions/$agent/$key"

  _agentguard_telemetry_now_us end_us
  elapsed=$((end_us - ${_HOOK_TELEMETRY_START_US:-$end_us}))
  [ "$elapsed" -ge 0 ] || elapsed=0
  printf -v duration '%d.%03d' "$((elapsed / 1000))" "$((elapsed % 1000))"
  # Event records time agent-hook-telemetry itself, which nobody tunes.
  if [ "$kind" = hook ]; then
    if [ -n "$_HOOK_PHASES_ON" ]; then
      _hook_phases_json phases "$end_us"
    else
      phases_off=true
    fi
    if [ -n "$_HOOK_ERROR_TAIL" ]; then
      program="$_HOOK_TELEMETRY_JQ_TAIL_DEFS$_HOOK_TELEMETRY_JQ$_HOOK_TELEMETRY_JQ_TAIL_STEP"
      tail_args=(--arg error_tail "$_HOOK_ERROR_TAIL"
        --argjson tail_first "${_HOOK_ERROR_TAIL_FIRST:-false}")
    fi
  fi

  raw="${_HOOK_INPUT:-}"
  _agentguard_telemetry_knob max AGENTGUARD_TELEMETRY_MAX_PAYLOAD_CHARS 1048576
  _agentguard_telemetry_knob field_kb AGENTGUARD_TELEMETRY_MAX_FIELD_KB 64
  # The jq program trims oversized tool output fields and then applies the
  # payload cap to what remains, so it must see the whole payload to keep it
  # parseable. The shell only cuts input past a hard bound that limits jq's
  # work: 8 MiB, or the payload cap when that is larger.
  bound=8388608
  [ "$max" -le "$bound" ] || bound=$max
  rawlen="${#raw}"
  if [ "$rawlen" -gt "$bound" ]; then
    # Keep a bounded prefix instead of nothing: the record still shows what
    # the call was, and the original length documents the truncation. Hook
    # records only read identity fields from the payload; a truncated payload
    # no longer parses, which leaves those fields to the event record.
    truncated="$rawlen"
    raw="${raw:0:max}"
  elif [ "$kind" = event ]; then
    # Only an event payload longer than the smaller of the two caps can need
    # the size bounds. Decide on bytes: a locale's character count can be
    # lower than the characters jq sees (jq turns each invalid byte into
    # U+FFFD), but bytes never are. No locale encodes a character in more
    # than 6 bytes, so a payload under a sixth of the cap in characters (most
    # records) skips the byte count.
    limit=$max
    [ "$field_kb" -eq 0 ] || [ $((field_kb * 1024)) -ge "$limit" ] || limit=$((field_kb * 1024))
    if [ $((rawlen * 6)) -gt "$limit" ]; then
      _hook_telemetry_bytes rawbytes "$raw"
      if [ "$rawbytes" -gt "$limit" ]; then
        # Wrap the record program, unchanged, in the bounds stage, read from
        # its own file only here so no other hook parses it (see the file's
        # header). The raw payload is re-joined from the same field stream
        # the record program reads. Should the file be unreadable, the record
        # is still written, untrimmed. Only event records get here, and the
        # error-tail step above only extends hook records, so the two
        # wrappers never stack.
        trim_def=''
        IFS= read -r -d '' trim_def <"$_AGENTGUARD_LIB_DIR/telemetry-trim.jq" 2>/dev/null
        if [ -n "$trim_def" ]; then
          # shellcheck disable=SC2016 # jq variables, not shell expansions.
          program="$trim_def"'(split("\u001f")[7:] | join("\u001f")) as $raw
            | ('"$program"') | trim_record($raw)'
        fi
      fi
    fi
  fi

  # Exiting anyway, so neither the restrictive umask nor noclobber can leak
  # into caller state. The umask keeps records (which can hold secrets from
  # tool output) owner-only. A root on a shared path (an override under /tmp,
  # a shared XDG_STATE_HOME) could hold a session directory or temp file that
  # another user pre-planted, so records are only written into a real
  # directory this user owns, and noclobber opens the temp file O_EXCL rather
  # than following a symlink planted at its name.
  umask 077
  set -C
  # Check every directory AgentGuard owns below the root before creating
  # anything inside it (the root itself may legitimately be reached through a
  # user's own symlinked state dir).
  [ -d "$root/sessions" ] || mkdir -p "$root/sessions" 2>/dev/null || [ -d "$root/sessions" ] || return 0
  [ ! -L "$root/sessions" ] && [ -O "$root/sessions" ] || return 0
  [ -d "$root/sessions/$agent" ] || mkdir "$root/sessions/$agent" 2>/dev/null || [ -d "$root/sessions/$agent" ] || return 0
  [ ! -L "$root/sessions/$agent" ] && [ -O "$root/sessions/$agent" ] || return 0
  [ -d "$dir" ] || mkdir "$dir" 2>/dev/null || [ -d "$dir" ] || return 0
  [ ! -L "$dir" ] && [ -O "$dir" ] || return 0
  stem="$end_us-$$-${hook#agent-hook-}"
  tmp="$dir/.$stem.tmp"
  _hook_telemetry_field ctx "$_HOOK_CTX"
  _hook_telemetry_field cmd "${AGENTGUARD_CMD_TRIMMED:-}"
  _hook_telemetry_field files "${AGENTGUARD_EDIT_FILES:-}"
  _hook_telemetry_field server "${_HOOK_MCP_SERVER:-}"
  # The group's stderr redirect also covers a failed `>"$tmp"` open (an
  # unwritable or read-only tree), whose message would otherwise reach the
  # host beside a block reason.
  {
    printf '%s\x1f%s\x1f%s\x1f%s\x1f%s\x1f%s\x1f%s\x1f%s' \
      "$_HOOK_TELEMETRY_BLOCKS" \
      "$_HOOK_TELEMETRY_WARNINGS" \
      "$_HOOK_TELEMETRY_REMINDERS" \
      "$ctx" \
      "$cmd" \
      "$files" \
      "$server" \
      "$raw" |
      jq -Rsc \
        --arg schema "$_AGENTGUARD_TELEMETRY_SCHEMA" \
        --arg kind "$kind" \
        --arg sec "${end_us:0:${#end_us}-6}" \
        --arg frac "${end_us: -6}" \
        --arg agent "$agent" \
        --arg key "$key" \
        --arg state_key "$_HOOK_SESSION_KEY" \
        --arg launcher "${AGENTGUARD_SESSION_ID:-}" \
        --arg event "$event" \
        --arg hook "$hook" \
        --arg pwd "${PWD:-}" \
        --arg host "${HOSTNAME:-}" \
        --arg pid "$$" \
        --arg ppid "$PPID" \
        --arg status "$status" \
        --arg duration "$duration" \
        --arg truncated "$truncated" \
        --arg max "$max" \
        --arg field_max "$((field_kb * 1024))" \
        --arg decision "$_HOOK_TELEMETRY_DECISION" \
        --argjson phases "$phases" \
        --argjson phases_off "$phases_off" \
        --argjson hm_exit "${_HOOK_HM_RAN_RC:-null}" \
        ${tail_args[@]+"${tail_args[@]}"} \
        "$program" >"$tmp" &&
      mv -f "$tmp" "$dir/$stem.json"
  } 2>/dev/null
  [ -e "$tmp" ] && rm -f "$tmp" 2>/dev/null
  return 0
}

# --- Agent identification ---

# Returns the name of the running agent. Delegates to the shared
# `_agent_name` detection and falls back to "agent" (not "unknown")
# because in a hook context _something_ is always driving.
#
# Prints the name, or stores it in the variable named by $1. A hook asks
# several times and each `$(...)` ask forked twice, so the answer is cached
# per process, keyed on every variable _agent_name reads; its process-tree
# fallback walks from this shell's own ancestors, which cannot change while
# the hook runs.
_HOOK_AGENT_NAME_KEY=''
_HOOK_AGENT_NAME_VALUE=''

_hook_agent_name() {
  local _agent_name_key='' _agent_name_var _agent_name_value
  # Length-prefixed so no two sets of values can spell the same key.
  for _agent_name_var in AGENTGUARD_NAME CODEX_THREAD_ID CODEX_INTERNAL_ORIGINATOR_OVERRIDE \
    GEMINI_PROJECT_DIR GROK_SESSION_ID CLAUDE_CODE_CURRENT_SESSION_ID CLAUDE_CODE_SESSION_ID \
    AGENT AGENTGUARD_SESSION_ID AGENTGUARD_PROCESS_DETECT; do
    _agent_name_value="${!_agent_name_var-}"
    _agent_name_key+="${#_agent_name_value}:$_agent_name_value"
  done
  if [ -z "$_HOOK_AGENT_NAME_VALUE" ] || [ "$_HOOK_AGENT_NAME_KEY" != "$_agent_name_key" ]; then
    _HOOK_AGENT_NAME_VALUE=$(_agent_name)
    [ "$_HOOK_AGENT_NAME_VALUE" != "unknown" ] || _HOOK_AGENT_NAME_VALUE=agent
    _HOOK_AGENT_NAME_KEY="$_agent_name_key"
  fi
  if [ -n "${1:-}" ]; then
    printf -v "$1" '%s' "$_HOOK_AGENT_NAME_VALUE"
  else
    printf '%s\n' "$_HOOK_AGENT_NAME_VALUE"
  fi
}

# --- Delegation ---

# Sources the `<hook>-<agent>` extension for the detected agent name.
# Auto-discovers by appending the agent name to the hook's own filename
# (e.g., agent-hook-pre-bash-gemini), so any agent identity can have one.
_hook_source_agent() {
  local agent_file _source_agent_name
  _hook_agent_name _source_agent_name
  agent_file="${_HOOK_SELF:-$0}-$_source_agent_name"
  # "agent" is the fallback name and won't match a real file, so
  # the -f check below handles the no-match case cleanly.
  if [ -f "$agent_file" ]; then
    _hook_source_extension "$agent_file"
  fi
}

# Sources the -work variant from the same directory as the running hook.
# Uses _HOOK_SELF (set by each base hook before sourcing helpers) so the
# lookup works regardless of how the hook was invoked (PATH, absolute, etc).
_hook_source_work() {
  local work_file="${_HOOK_SELF:-$0}-work"
  if [ -f "$work_file" ]; then
    _hook_source_extension "$work_file"
  fi
}

# Source extension file $1 in its own `ext:<file name>` phase. Extensions are
# whatever files exist beside the hook at runtime, so the phase is keyed by
# the file name, never a fixed list. The positional parameters are cleared
# first so the extension sees none, as when it was sourced from an argument-
# less function. An extension that ends the hook through _hook_finish hands
# over to `finish`; one that crashes or exits directly leaves its own phase
# open, and the telemetry writer closes it at exit.
_hook_source_extension() {
  local _hook_extension_file="$1" _hook_extension_prev="$_HOOK_PHASE_NAME" _hook_extension_status=0
  local _hook_extension_phase="ext:${_hook_extension_file##*/}"
  # Reduce the file name to the path-component character set, which also
  # keeps the phase log's separators out (_hook_phases_json reduces every key
  # again at exit). Spelled out rather than as ranges or classes, which
  # follow the locale.
  _hook_phase "${_hook_extension_phase//[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._:-]/_}"
  set --
  # shellcheck disable=SC1090
  source "$_hook_extension_file" || _hook_extension_status=$?
  _hook_phase "$_hook_extension_prev"
  return "$_hook_extension_status"
}

# Sources all extensions in order: agent-specific, then environment-specific.
# Single call point enforces ordering and is easy to extend with new axes.
_hook_source_extensions() {
  _hook_source_agent
  _hook_source_work
}

# Prints the response event name, or stores it in the variable named by $1
# (no `$(...)` fork on the per-call path).
_hook_event_name() {
  # Basename without the fork: hook paths never carry a trailing slash, which
  # is the only input where ${var##*/} and basename(1) disagree.
  local _event_hook_name="${_HOOK_SELF:-$0}" _event_name
  _event_hook_name="${_event_hook_name##*/}"
  case "$_event_hook_name" in
    agent-hook-session-start*) _event_name="SessionStart" ;;
    agent-hook-prompt-submit*) _event_name="UserPromptSubmit" ;;
    agent-hook-pre-*) _event_name="PreToolUse" ;;
    agent-hook-post-*)
      # Post hooks also serve failed tool calls (PostToolUseFailure), and a
      # strict runner rejects a response naming a different event. The
      # payload's top-level event name is cached by the state refresh's jq
      # (a string match could hit a nested object in tool input).
      if [ "$_HOOK_INPUT_EVENT" = "PostToolUseFailure" ]; then
        _event_name="PostToolUseFailure"
      else
        _event_name="PostToolUse"
      fi
      ;;
    agent-hook-stop*) _event_name="Stop" ;;
    agent-hook-compact*) _event_name="PreCompact" ;;
    agent-hook-notification*) _event_name="PermissionRequest" ;;
    agent-hook-permission-request*) _event_name="PermissionRequest" ;;
    *) _event_name="UserPromptSubmit" ;;
  esac
  if [ -n "${1:-}" ]; then
    printf -v "$1" '%s' "$_event_name"
  else
    printf '%s\n' "$_event_name"
  fi
}

_hook_codex_supports_suppress_output() {
  local hook_event_name="$1"

  # Codex validates hook response fields per event. Tool hooks accept
  # additionalContext but currently reject suppressOutput, so keep the
  # suppression knob scoped to quiet lifecycle/context hooks.
  case "$hook_event_name" in
    PreToolUse | PostToolUse) return 1 ;;
    *) return 0 ;;
  esac
}

_hook_finish_codex_stop() {
  # Affected Codex releases assign a local UUID to the synthetic user message
  # created by a Stop continuation, then replay that UUID to the Responses API
  # where message ids must use the `msg_` prefix. The poisoned rollout cannot
  # accept another turn. Prompt hooks already surface reminders before Stop,
  # so keep Stop fail-open until Codex exposes a replay-safe contract.
  printf '{}\n'
}

# Agents whose runners validate hook output strictly. They reject unknown
# top-level fields such as the legacy `context` key and enforce a per-event
# hookSpecificOutput schema, so they receive additionalContext only.
_hook_strict_output_agent() {
  local _strict_agent_name
  _hook_agent_name _strict_agent_name
  case "$_strict_agent_name" in
    codex | muse) return 0 ;;
    *) return 1 ;;
  esac
}

# Emits one JSON response and exits. Must be the last call in every hook.
# Emits legacy "context" for Claude plus Gemini-compatible additionalContext.
# Strict agents (Codex, Muse) use per-event hookSpecificOutput schemas with
# no legacy fields. Only Codex requests suppressOutput; Muse managed hooks
# emit additionalContext alone, and Muse has no documented suppressOutput
# contract, so Muse output stays minimal.
_hook_finish() {
  local _finish_agent_name
  _hook_phase finish
  _HOOK_EMITTED=1
  # Handle Codex Stop before the generic context/block branches. A Stop
  # extension can call _hook_block without adding _HOOK_CTX; falling through
  # would still exit 2 and turn stderr into the same replay-unsafe prompt.
  case "${_HOOK_SELF##*/}" in
    agent-hook-stop*)
      _hook_agent_name _finish_agent_name
      if [ "$_finish_agent_name" = "codex" ]; then
        _hook_finish_codex_stop
        exit 0
      fi
      if [ "$_finish_agent_name" = "grok" ]; then
        # Grok Stop additionalContext is non-error keep-working feedback, not
        # a silent annotation. Hive Memory or git context must not retrigger
        # the turn the way a Claude-shaped dual payload would. SubagentStop
        # reuses this launcher (`agent-hook-stop*`), so it stays fail-open
        # empty JSON too.
        printf '{}\n'
        [ -n "$_HOOK_BLOCKED" ] && exit 2
        exit 0
      fi
      ;;
    agent-hook-compact*)
      # PreCompact only records the context loss. Its response schema differs
      # across runtimes and strict runners reject unexpected fields, so a
      # warning stays on stderr and telemetry and the response is empty.
      printf '{}\n'
      exit 0
      ;;
    agent-hook-permission-request*)
      # Claude ignores exit 2 on PermissionRequest (only a decision object
      # decides), and the response carries no additionalContext. A block
      # (from an extension) therefore withdraws the allow: the response
      # carries no decision and the user still sees the prompt.
      if [ -n "$_HOOK_PERMISSION_ALLOW" ] && [ -z "$_HOOK_BLOCKED" ]; then
        _HOOK_TELEMETRY_DECISION=allow
        printf '%s\n' '{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}'
      else
        printf '{}\n'
      fi
      exit 0
      ;;
  esac

  _hook_hm_finalize_delivery

  if [ -n "$_HOOK_CTX" ]; then
    if _hook_strict_output_agent; then
      local hook_event_name
      _hook_event_name hook_event_name
      if [ -n "$_HOOK_BLOCKED" ]; then
        printf '%s' "$_HOOK_CTX" | jq -Rsc --arg hook_event_name "$hook_event_name" '{
          hookSpecificOutput: {
            hookEventName: $hook_event_name,
            additionalContext: .
          }
        }'
      else
        # Successful context-injection hooks are intentionally quiet. Codex
        # still receives additionalContext, but the transcript does not get a
        # repetitive "hook context" status block after every prompt.
        _hook_agent_name _finish_agent_name
        if [ "$_finish_agent_name" = "codex" ] && _hook_codex_supports_suppress_output "$hook_event_name"; then
          printf '%s' "$_HOOK_CTX" | jq -Rsc --arg hook_event_name "$hook_event_name" '{
            suppressOutput: true,
            hookSpecificOutput: {
              hookEventName: $hook_event_name,
              additionalContext: .
            }
          }'
        else
          printf '%s' "$_HOOK_CTX" | jq -Rsc --arg hook_event_name "$hook_event_name" '{
            hookSpecificOutput: {
              hookEventName: $hook_event_name,
              additionalContext: .
            }
          }'
        fi
      fi
    else
      local hook_event_name
      _hook_event_name hook_event_name
      printf '%s' "$_HOOK_CTX" | jq -Rsc --arg hook_event_name "$hook_event_name" '{
        context: .,
        hookSpecificOutput: { hookEventName: $hook_event_name, additionalContext: . }
      }'
    fi
  else
    printf '{}\n'
  fi
  # Status of the branch's last command: the jq (or printf) that wrote stdout.
  local emit_status=$?
  if [ -n "$_HOOK_BLOCKED" ] || [ "$emit_status" -ne 0 ]; then
    _hook_hm_undelivered
  fi
  [ -n "$_HOOK_BLOCKED" ] && exit 2
  exit 0
}

# Only executables named agent-hook-* install the exit trap (top of this file):
# non-hook launchers (agentguard-churn-bypass) and test harnesses also source
# this library, and their exits are not hook events. Extensions run inside the
# hook process and share its single record. Parsed-command and edit-file
# variables are exported for extensions, so a hook can inherit them from a
# parent hook's children (a nested agent). Clear them here: every hook parses
# its own before use, and a record must never attribute a parent's command to
# this hook.
case "${_HOOK_SELF:-$0}" in
  agent-hook-* | */agent-hook-*)
    unset AGENTGUARD_CMD_TRIMMED AGENTGUARD_CMD_LINE1 AGENTGUARD_EDIT_FILES AGENTGUARD_EDIT_FILE
    ;;
esac

# The library is loaded; everything the hook does from here on is its own
# policy until it switches to a narrower phase.
_hook_phase policy
