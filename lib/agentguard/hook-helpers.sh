#!/usr/bin/env bash
# hook-helpers.sh — shared helpers for AI agent hook scripts.
# Source at the top of every hook. Provides accumulators for blocks,
# warnings, and context, plus work-variant sourcing and final emission.
# Agent-agnostic: works with Claude Code, Codex, Muse, Grok, or any
# agent that follows the same hook protocol (JSON on stdout, exit 2
# to block).
#
# Every base hook follows the same lifecycle:
#   source helpers → base logic → _hook_source_extensions → _hook_finish
# Order is most-general to most-specific: base (universal) → agent
# (Claude/Codex/Muse/Grok specific) → work (environment specific) → emit + exit.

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
# Set while a tracked `hm` call runs: `hm` may have counted memory as delivered
# that is not part of _HOOK_CTX yet.
_HOOK_HM_EXCHANGE_OPEN=''
# Set while an answer of `hm` that can hold a reminder is not out yet; see
# _hook_hm_reminder_begin.
_HOOK_HM_REMINDER_OPEN=''
_HOOK_HM_QUIET=''
# Set by agent-hook-session-start: _hook_finish still has to request memory.
_HOOK_HM_START_DUE=''
# Set by the same hook from its start until that request is done, for the exit
# trap: a hook stopped before then leaves the agent without startup memory.
_HOOK_HM_START_OWED=''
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
# Reason the most recent stdin read yielded no payload, for telemetry.
_HOOK_INPUT_STATUS=''
# Set when a parser found that the payload is not JSON it can read.
_HOOK_INPUT_INVALID=''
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
# Names of time budgets that ran out in this hook (`input`, `lint`), record-separator
# joined, for the audit record's `timeouts`.
_HOOK_TELEMETRY_TIMEOUTS=''
# Signal (`TERM`, `INT`, `HUP`) that ended this hook, set by _hook_signal;
# _HOOK_EXITING guards the exit trap against a second signal.
_HOOK_SIGNAL=''
_HOOK_EXITING=''
# Set by _hook_allow_permission.
_HOOK_PERMISSION_ALLOW=''
# Set by _hook_finish once it has written the response, so the exit trap only
# supplies one when a hook died before reaching it.
_HOOK_EMITTED=''
# Set by a hook that always ends with _hook_finish, and emptied there once the
# host has its answer. Still set in the exit trap, it means that the hook was
# stopped on the way, usually by the host at its time limit, which then drops
# everything collected so far. The status cannot tell: after a signal the exit
# trap sees that of the last command (see _hook_trap_signals).
_HOOK_UNFINISHED=''
# Set by _hook_finish for a hook after a call when its response is complete, so
# that the time limit (guard-limit.sh) does not send a second one.
_HOOK_ANSWERED=''
# Fail-closed state for guard hooks; see _hook_exit.
_HOOK_FAIL_CLOSED=''
_HOOK_STDERR_FILE=''
_HOOK_STDERR_FD=''
# Set when the host's stderr is gone, so that no reason can reach it.
_HOOK_STDERR_LOST=''
# The first captured line that says a step of this guard could not start.
_HOOK_FAILED_START=''
# Set once a text is known to reach the host's stderr: when the captured lines
# are replayed, or, without a capture, when _hook_block writes one.
_HOOK_REASON_SEEN=''
# Last captured stderr lines, and the copy _hook_exit keeps for the audit
# record (`error_tail`) when the hook failed internally.
_HOOK_STDERR_TAIL=''
_HOOK_ERROR_TAIL=''
# `true` when the first kept line is an earlier internal error rather than
# plain output, so the record writer gives it space before the lines after it.
_HOOK_STDERR_TAIL_FIRST=false
_HOOK_ERROR_TAIL_FIRST=false

# The agent process that runs this hook: the last-resort session key and the
# owner of pane marks. That is this shell's parent, except for a guard, whose
# registered command keeps a shell in between to refuse the call when the guard
# cannot start. That shell names its own parent in AGENTGUARD_HOST_PID. Taken
# once and dropped, so an agent that a hook starts cannot inherit it.
_HOOK_HOST_PID=$PPID
case "${AGENTGUARD_HOST_PID:-}" in
  '' | *[!0-9]*) ;;
  *) _HOOK_HOST_PID=$AGENTGUARD_HOST_PID ;;
esac
unset AGENTGUARD_HOST_PID

# Set by the registered guard commands: end an allowed call with status 10
# instead of 0. Bash ends an empty or cut-short script with 0, so to them 0
# means that no guard reached a verdict. Other callers keep the plain 0.
_HOOK_CONFIRM_ALLOW=${AGENTGUARD_CONFIRM_ALLOW:-}
unset AGENTGUARD_CONFIRM_ALLOW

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
      *"syntax error"* | "unexpected EOF while looking for matching"* | *"invalid arithmetic operator"* | *"division by 0"* | \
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
    # So does a missing file of our own library.
    */lib/agentguard/*.sh": No such file or directory")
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
  # Bash names a sourced file by the path it was sourced through
  # (`bin/../lib/...`). The hook itself and its library modules count;
  # `<hook>-<agent>` and `<hook>-work` extensions do not, even when one sits
  # in the same directory as the hook.
  [ "$base" = "${_HOOK_SELF##*/}" ] && return 0
  # An extension that does not parse is a policy that was not applied. Its other
  # errors stay its own business.
  case "$base:${BASH_REMATCH[2]}" in
    "${_HOOK_SELF##*/}"-*:"syntax error near unexpected token"* | \
      "${_HOOK_SELF##*/}"-*:"syntax error: unexpected end of file"* | \
      "${_HOOK_SELF##*/}"-*:"unexpected EOF while looking for matching"*) return 0 ;;
  esac
  # By directory, not by looking for the file: it may be what went missing.
  case "$source" in
    */lib/agentguard/*.sh) return 0 ;;
  esac
  return 1
}

# Whether captured line $1 says that Bash could not set up a step: start a
# process, open a pipe, or create the file of a here-document. What needed the
# step then ends or is skipped, and its caller takes that for "nothing found".
# An extension's script counts as well: a rule that did not run is no
# permission. Bash writes these lines as `<file>: <message>`, some with `line
# <n>: ` between. The file has to look like one, so that a line which only
# quotes such a message does not count: a path, a name with .sh or .bash, or
# one of these words. `_` is what `bash -c TEXT _` is called, and `environment`
# an exported function.
_hook_stderr_line_is_failed_start() {
  # An extension's readonly names must not collide with these.
  local _hook_start_file="${1:0:1024}" _hook_start_message
  _hook_start_file="${_hook_start_file%%: *}"
  case "$_hook_start_file" in
    /* | bash | sh | _ | environment | agent-hook-*) ;;
    *[[:space:]]*) return 1 ;;
    */* | *.sh | *.bash) ;;
    *) return 1 ;;
  esac
  # By length: a search for `: ` takes minutes in a long line without one.
  _hook_start_message="${1:${#_hook_start_file}+2:512}"
  case "$_hook_start_message" in
    "line "[0-9]*": "*) _hook_start_message="${_hook_start_message#*: }" ;;
  esac
  case "$_hook_start_message" in
    # Bash tries again, and says so in another line when it gives up.
    "fork: retry: "*) return 1 ;;
    "fork: "* | "pipe error: "* | "start_pipeline: "* | \
      "cannot make pipe for "* | "cannot make child for "* | \
      "command_substitute: cannot duplicate pipe"* | "cannot duplicate named pipe "* | \
      "cannot open named pipe "* | "redirection error: cannot duplicate fd"* | \
      "cannot create temp file for here-document"*) return 0 ;;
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
    # The time limit's copy of the real stderr (guard-limit.sh) would keep the
    # agent waiting for a program that an extension left running.
    if [ -n "${_HOOK_LIMIT_STDERR:-}" ]; then
      exec {_HOOK_LIMIT_STDERR}>&-
      _HOOK_LIMIT_STDERR=''
    fi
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
  # Bash closes descriptors that are not its own when it cannot open a pipe. Then
  # stderr is still the capture, and the lines replayed below would be read again
  # for ever.
  if exec 2>&"$_HOOK_STDERR_FD"; then
    exec {_HOOK_STDERR_FD}>&-
  else
    _HOOK_STDERR_LOST=1
    exec 2>/dev/null || exec 2>&-
  fi
  _HOOK_STDERR_FD=''
  if [ -f "$file" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      printf '%s\n' "$line" >&2
      [[ "${line#BLOCKED:}" != *[![:space:]]* ]] || _HOOK_REASON_SEEN=1
      count=$((count + 1))
      # The words come first because an extension can print a hundred thousand lines.
      case "$line" in
        *": fork: "* | *": pipe error: "* | *": start_pipeline: "* | *": command_substitute: "* | \
          *": cannot make "* | *": cannot duplicate "* | *": cannot open named pipe "* | \
          *": redirection error: "* | *": cannot create temp file "*)
          if [ -z "$_HOOK_FAILED_START" ] && _hook_stderr_line_is_failed_start "$line"; then
            _HOOK_FAILED_START="${line:0:1024}"
          fi
          ;;
      esac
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
  # After a failed start _hook_exit does it, because this needs a process too.
  [ -n "$_HOOK_FAILED_START" ] || rm -f -- "$file" 2>/dev/null
  return "$found"
}

# Succeed when this guard has read a payload that it could parse. Otherwise
# store the reason in the variable named by $1.
_hook_input_usable() {
  if [[ "${_HOOK_INPUT-}" != *[![:space:]]* ]]; then
    case "$_HOOK_INPUT_STATUS" in
      timeout) printf -v "$1" '%s' 'its input did not arrive in time' ;;
      error) printf -v "$1" '%s' 'its input could not be read' ;;
      *) printf -v "$1" '%s' 'it came without input' ;;
    esac
  elif [ -z "$_HOOK_INPUT_INVALID" ]; then
    return 0
  else
    if command -v jq >/dev/null 2>&1; then
      printf -v "$1" '%s' 'jq cannot read its input, which may have been cut short'
    else
      printf -v "$1" '%s' 'jq is not on PATH'
    fi
  fi
  return 1
}

# EXIT trap for every agent-hook-* entry point. The fail-closed verdict comes
# first and touches nothing that can fail fatally; telemetry then runs in a
# subshell because a fatal error inside an EXIT trap replaces the exit status,
# which would turn a block back into a non-blocking error.
_hook_exit() {
  local status=$? internal='' _hook_captured_file="$_HOOK_STDERR_FILE"
  _HOOK_EXITING=1
  if _hook_release_stderr; then
    internal="a Bash runtime error"
  fi
  if [ -n "$_HOOK_FAILED_START" ]; then
    if [ "$status" = 2 ] && [ -n "$_HOOK_REASON_SEEN" ] && [ -n "$_HOOK_CONFIRM_ALLOW" ]; then
      # A rule that refused has judged the call, so that stands, record included.
      # The registered commands refuse as well when one of the steps below fails
      # and Bash ends this shell with another status.
      rm -f -- "$_hook_captured_file" 2>/dev/null || :
    else
      # Nothing from here to the exit may start a process, the audit record
      # included: it could fail as well, and Bash would then end this shell with
      # another status. So the file stays, but empty.
      { command : >|"$_hook_captured_file"; } 2>/dev/null || :
      printf 'BLOCKED: AgentGuard could not check this call, because a step of the check could not start (%s), so it did not run. This machine or its user is short of processes, open files, memory, or space for temporary files. Wait a moment and try again; if that fails too, tell the user.\n' \
        "${_HOOK_FAILED_START##*: }" >&2
      [ -n "$_HOOK_EMITTED" ] || printf '{}\n'
      ! declare -F _hook_limit_end >/dev/null || _hook_limit_end
      # Codex and Muse run a call that is refused without a reason. When it cannot
      # be shown, the registered command gives one, and refuses, for any status
      # that is not a verdict.
      [ -z "$_HOOK_STDERR_LOST" ] || [ -z "$_HOOK_CONFIRM_ALLOW" ] || exit 1
      exit 2
    fi
  fi
  if [ -n "$_HOOK_FAIL_CLOSED" ]; then
    # Codex and Muse run the call when a refusal has no text on stderr. An
    # extension can refuse without a word, or after closing stderr.
    if [ "$status" = 2 ] && [ -z "$internal" ] && [ -z "$_HOOK_REASON_SEEN" ]; then
      _hook_block "a rule of ${_HOOK_SELF##*/} refused this call without giving a reason. Do not run it another way; tell the user."
    fi
    case "$status" in
      0 | 2) ;;
      *) internal="${internal:+$internal and }exit status $status" ;;
    esac
    # A guard finds nothing to refuse in a payload that it never saw, and that
    # is no permission.
    if [ "$status" = 0 ] && [ -z "$internal" ] && ! _hook_input_usable internal; then
      status=2
      _hook_block "AgentGuard cannot tell what this call does: $internal. So it was refused; try again."
      internal=''
      [ -n "$_HOOK_EMITTED" ] || printf '{}\n'
    fi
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
  # `hm` may have counted a reminder as given that this hook never got out.
  if [ -n "$_HOOK_HM_REMINDER_OPEN" ]; then
    (_hook_hm_reminder_unseen) >/dev/null 2>&1 || :
  fi
  # Before the record, because a host can kill the hook soon after its signal.
  # Subshell and `|| :` as below. An exit this early has no such function yet.
  if [ -n "$_HOOK_UNFINISHED" ] && declare -F _hook_hm_unfinished >/dev/null; then
    # A start that was stopped early does not know its session yet, because it
    # has not read the payload or not looked into it. Not in the subshell: the
    # record needs the payload as well.
    if [ -n "$_HOOK_HM_START_OWED" ] && { [ -n "${_HOOK_INPUT+x}" ] || [ -z "$_HOOK_INPUT_ATTEMPTED" ]; }; then
      # A host that stops a hook has long written the payload, so do not wait the
      # usual time for a pipe that it holds open.
      AGENTGUARD_HOOK_STDIN_TOTAL_TIMEOUT=3 _hook_read_input >/dev/null 2>&1 || :
    fi
    (_hook_hm_unfinished) >/dev/null 2>&1 || :
  fi
  # `|| :` keeps a subshell's failure from ending this trap early: an
  # extension can leave `set -e` on, and errexit would then exit with the
  # subshell's status instead of the verdict (it also turns errexit off
  # inside the subshell).
  if [ -n "$_HOOK_STOP_PENDING" ]; then
    # A Stop that died before settling (a crashed, exiting, or signalled
    # extension) still ends the turn unless _hook_finish emitted a block.
    # Subshell for the same reason as telemetry: never replace the status.
    (_hook_stop_settle_exit) >/dev/null 2>&1 || :
  fi
  # The enabled check runs here, a builtin test, so telemetry off forks no
  # subshell; its stderr is dropped, like the subshell's, should telemetry.sh
  # never have loaded.
  if declare -F _hook_load_record >/dev/null && _agentguard_telemetry_enabled 2>/dev/null; then
    (_hook_load_record && _hook_telemetry_exit "$status") 2>/dev/null || :
  fi
  # Last, because the steps above can hang as well.
  ! declare -F _hook_limit_end >/dev/null || _hook_limit_end
  if [ "$status" = 0 ] && [ -n "$_HOOK_FAIL_CLOSED" ] && [ -n "$_HOOK_CONFIRM_ALLOW" ]; then
    exit 10
  fi
  # As above: a refusal whose reason cannot be shown.
  if [ "$status" = 2 ] && [ -n "$_HOOK_STDERR_LOST" ] && [ -n "$_HOOK_CONFIRM_ALLOW" ]; then
    exit 1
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
#
# The registered commands append this list so that a hook is found whatever
# PATH the agent has (share/agentguard/integrations/README.md). That copy of
# ~/.local/bin must not count as the user's own choice of position below:
# left last, a system tool would hide the per-user one, and the guard could no
# longer recognize the protected bare-Git launcher.
_hook_path_system=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin
case "${PATH:-}" in
  *":${HOME:-}/.local/bin:$_hook_path_system")
    PATH="${PATH%":${HOME:-}/.local/bin:$_hook_path_system"}:$_hook_path_system"
    ;;
esac
unset _hook_path_system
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

# Extension counters are independent of the phase clock. Collect bounded
# [name, increment] pairs for the record's jq to sum at exit. Validate both
# fields before building JSON or treating decimal (possibly padded) input as
# arithmetic. Even 128 maximum increments sum exactly in jq.
_HOOK_COUNT_LOG=''
_HOOK_COUNT_ENTRIES=0
_hook_count() {
  (($# == 2 && _HOOK_COUNT_ENTRIES < 128)) || return 0
  ((${#1} <= 128 && ${#2} <= 12)) || return 0
  case "$1" in
    '' | *[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._:-]*) return 0 ;;
  esac
  case "$2" in
    '' | *[!0123456789]*) return 0 ;;
  esac
  _HOOK_COUNT_LOG+="${_HOOK_COUNT_LOG:+,}[\"$1\",$((10#$2))]"
  _HOOK_COUNT_ENTRIES=$((_HOOK_COUNT_ENTRIES + 1))
}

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

# Where Linux reports how long its tasks waited for memory, disk, and CPU, and
# those totals when this hook started. A slow record subtracts them to say
# whether the hook or the host was slow (_hook_slow_json). Empty elsewhere.
_HOOK_PRESSURE_DIR=/proc/pressure
_HOOK_PRESSURE_START=''

# Store the totals in the variable named by $1 as `memory io cpu` microseconds.
# Builtins only: this runs in every hook.
_hook_pressure_totals() {
  local _pressure_name _pressure_total _pressure_all=''
  for _pressure_name in memory io cpu; do
    { read -r _ _ _ _ _pressure_total <"$_HOOK_PRESSURE_DIR/$_pressure_name"; } 2>/dev/null || return 1
    _pressure_total="${_pressure_total#total=}"
    case "$_pressure_total" in
      '' | *[!0123456789]*) return 1 ;;
    esac
    _pressure_all+="$((10#$_pressure_total)) "
  done
  printf -v "$1" '%s' "$_pressure_all"
}

if [ -n "$_HOOK_PHASES_ON" ] && [ "${AGENTGUARD_TELEMETRY:-1}" != 0 ] && [ -r "$_HOOK_PRESSURE_DIR/memory" ]; then
  _hook_pressure_totals _HOOK_PRESSURE_START || :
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
    claude | grok | muse) return 1 ;;
    *)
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
    _HOOK_CODEX_KEY="codex-$_HOOK_HOST_PID"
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
# per-user 0700 directory, which is the canonical home for ephemeral runtime
# state. The system wipes it on logout, but an account that lingers never logs
# out, so _hook_state_prune clears it as well. Fall back to an absolute XDG_STATE_HOME, then ~/.local/state,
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
# Sets _HOOK_STATE_ROOT. Cached per session key and environment.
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
  for root in "$runtime" "$state_home" "${HOME:+$HOME/.local/state/agentguard/hook-state}"; do
    [ -n "$root" ] || continue
    _hook_state_tier_ok "$root" "$key" || continue
    _HOOK_STATE_ROOT="$root"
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

# Session state outlives its session, so session start removes the dirs of
# sessions with nothing written for AGENTGUARD_STATE_PRUNE_DAYS (default 30).
# There is deliberately no SessionEnd removal: Claude --resume, Codex resume,
# and Grok reuse the session key and expect their markers (such as the Hive
# Memory context marker) to survive. A session idle past the window loses them
# and starts over, also a live one that writes nothing for so long.
# Every tier is pruned, whichever this session uses: another agent, or a
# sandboxed one, can have filled it, and the system empties the runtime tier
# only at a logout, which an account that lingers never has.
# Runs once per session start, never on the per-tool hot path.
_hook_state_prune() {
  local days="${AGENTGUARD_STATE_PRUNE_DAYS:-30}" root
  # 0 (or anything non-numeric) disables pruning: `-mtime -0` matches nothing,
  # so every day-old dir would look stale however recently it was written.
  case "$days" in '' | *[!0-9]* | 0 | 0*) return 0 ;; esac
  while IFS= read -r root; do
    _hook_state_prune_root "$root" "$days"
    # What a killed guard left of its stderr (_hook_capture_stderr).
    if _hook_state_own_dir "$root-stderr"; then
      find "$root-stderr" -mindepth 1 -maxdepth 1 -type f -mtime +"$days" \
        -exec rm -f -- {} + 2>/dev/null || true
    fi
  done < <(_hook_state_roots)
}

# Whether $1 is a real directory of this user. The tmp tier has a name that
# anybody could take first, and a link could lead anywhere.
_hook_state_own_dir() {
  [ -d "$1" ] && [ ! -L "$1" ] && [ -O "$1" ]
}

# Remove from state root $1 up to 100 session dirs without a write in the last
# $2 days; the next start goes on. Two scans and one removal for all of them, as
# the host drops what the hook found once it takes too long.
# Counter rewrites do not bump a session dir's mtime, so a dir is stale only
# when nothing inside it is recent either.
_hook_state_prune_root() {
  local root="$1" days="$2" dir fresh
  local -a old=() stale=()
  _hook_state_own_dir "$root" || return 0
  while IFS= read -r dir; do
    # Exactly <root>/<name>: a name with a line break comes in pieces.
    [ "${dir%/*}" = "$root" ] && [ -d "$dir" ] && [ ! -L "$dir" ] || continue
    # This session's state, and that of the one it runs in, by name: they can
    # have a dir in a tier that they do not use now.
    case "${dir##*/}" in
      "${_HOOK_SESSION_KEY:-}" | "${_HOOK_PARENT_SESSION_KEY:-}") continue ;;
    esac
    old[${#old[@]}]="$dir"
    [ "${#old[@]}" -lt 500 ] || break
  done < <(find "$root" -mindepth 1 -maxdepth 1 -type d -mtime +"$days" -print 2>/dev/null)
  [ "${#old[@]}" -gt 0 ] || return 0
  # A sandbox can deny the removal. Trying it at every start would cost the
  # same each time.
  { : >>"$root/.writable"; } 2>/dev/null || return 0
  # Negated, as BSD find rounds an age up and `-mtime -1` would match nothing.
  fresh=$'\n'$(find "${old[@]}" ! -mtime +"$days" -print 2>/dev/null)$'\n'
  for dir in "${old[@]}"; do
    case "$fresh" in *$'\n'"$dir"[/$'\n']*) continue ;; esac
    stale[${#stale[@]}]="$dir"
    [ "${#stale[@]}" -lt 100 ] || break
  done
  [ "${#stale[@]}" -eq 0 ] || rm -rf -- "${stale[@]}" 2>/dev/null || true
}

# Set _HOOK_START_SOURCE to what began this SessionStart: the payload's source,
# nothing where the host names none, or `unknown` when it cannot be read. Grok sends no new SessionStart after a
# compaction, so its PostCompact, which names no source, runs that hook.
_hook_start_source() {
  _HOOK_START_SOURCE=''
  case "${_HOOK_INPUT:-}" in
    *'"source"'*)
      _HOOK_START_SOURCE=$(printf '%s' "$_HOOK_INPUT" | jq -r '.source // empty' 2>/dev/null) ||
        _HOOK_START_SOURCE=unknown
      ;;
  esac
  case "${_HOOK_INPUT_EVENT:-}" in PostCompact | post_compact) _HOOK_START_SOURCE=compact ;; esac
}

# Whether this start brings back a session that had ended. A host that names no
# source (OpenCode) starts a session once per process, so state from before is
# that of an earlier one. A subagent's start is none, whatever it names.
_hook_start_resumes() {
  ! _hook_starts_subagent || return 1
  _hook_start_source
  case "$_HOOK_START_SOURCE" in '' | resume) return 0 ;; *) return 1 ;; esac
}

# Adjust the state of a session that had ended and was resumed: work that nobody
# watched gets a cutoff (_hook_watch_resume). Everything else goes on.
_hook_state_resume() {
  [ -d "${_HOOK_STATE_DIR:-}/watch" ] || return 0
  ! _hook_flag_disabled "${AGENTGUARD_WATCH:-}" || return 0
  _hook_load_watch && _hook_watch_resume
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
# runtime id, so its key is the bare agent pid; Codex and Grok namespace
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
    codex | grok) _HOOK_ANCESTOR_KEY="$_AGENT_CHAIN_NAME-$_AGENT_CHAIN_PID" ;;
    *) _HOOK_ANCESTOR_KEY="$_AGENT_CHAIN_PID" ;;
  esac
}

# _agent_chain_find matcher for _hook_resolve_ancestor_key: the executable
# names of the long-lived agents whose pid can key a session.
_hook_is_agent_ancestor() {
  case "$1" in
    muse.real | muse | muse-bin-* | codex | grok) return 0 ;;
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
# process. Grok injects GROK_SESSION_ID on hook processes. Other hook runners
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
  _HOOK_PARENT_SESSION_KEY=''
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
  # parent's id, so subagents keep the parent's key. Pi's payload wins for the
  # same reason; Pi also passes on every other id it inherited, so its branch
  # comes before theirs.
  if { [ "${AGENTGUARD_NAME:-}" = "codex" ] || [ "${AGENTGUARD_NAME:-}" = "claude" ] ||
    [ "${AGENTGUARD_NAME:-}" = "pi" ]; } && [ -n "$input_session" ]; then
    session_key="$input_session"
  elif [ -n "${AGENTGUARD_SESSION_ID:-}" ]; then
    session_key="$AGENTGUARD_SESSION_ID"
  elif [ "${AGENTGUARD_NAME:-}" = "grok" ] && [ -n "${GROK_SESSION_ID:-}" ]; then
    # Its payload can name a subagent; see below.
    session_key="$GROK_SESSION_ID"
  elif [ "${AGENTGUARD_NAME:-}" = "muse" ] && [ -n "${MUSE_SESSION_ID:-}" ]; then
    # Its payload can name a side session, which _hook_muse_side_session
    # recognizes by comparing the two.
    session_key="$MUSE_SESSION_ID"
  elif [ -n "${AGENTGUARD_NAME:-}" ] && [ -n "$input_session" ]; then
    # Any other runtime that its hook commands name can be started from an
    # agent's tool shell too, and the ids below may be that agent's.
    session_key="$input_session"
  elif _agent_is_pi; then
    # The payload comes first: a Pi started from Pi inherits PI_SESSION_ID.
    session_key="${input_session:-${PI_SESSION_ID:-pi-$_HOOK_HOST_PID}}"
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
      *) session_key="grok-$_HOOK_HOST_PID" ;;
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
      # The child's tool shell can only name this one (_hook_edit_churn_bypassed).
      _HOOK_PARENT_SESSION_KEY="$session_key"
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
  _hook_session_key_safe "$_HOOK_PARENT_SESSION_KEY" || _HOOK_PARENT_SESSION_KEY=''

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
  [ -n "$_HOOK_STDERR_FILE" ] || [[ "$1" != *[![:space:]]* ]] || _HOOK_REASON_SEEN=1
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
  term-notify-sound --owner "$_HOOK_HOST_PID" --kind "$1" >/dev/null 2>&1 || status=$?
  [ "$status" = 64 ] || return "$status"
  term-notify-sound --owner "$_HOOK_HOST_PID" >/dev/null 2>&1 || true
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
  term-pane-mark clear pending --if "$1" --owner "$_HOOK_HOST_PID" >/dev/null 2>&1 || true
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
# without a fingerprint (a question, OpenCode, a stale request) waits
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
# prevent recursive memory hooks, and claude-session-name marks the agent it
# asks. Those jobs can inherit the user's pane and session identity, but must
# neither ring nor change that session's attention.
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
    owner_map="$(_hook_team_parent_state_dir "muse-owner.$_HOOK_HOST_PID")/session" || return 1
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
    "$state_dir" "$session_key" "$_HOOK_HOST_PID" "$agent_name" "$actor" "$action" \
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
    mark_args=("$mark_action" busy --owner "$_HOOK_HOST_PID")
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
      term-pane-mark "$mark_action" busy --owner "$_HOOK_HOST_PID" >/dev/null 2>&1 || mark_status=$?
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

# Whether the payload names a subagent (agent_id). jq runs only for a payload
# that can have the field.
_hook_payload_has_agent_id() {
  case "${_HOOK_INPUT:-}" in
    *agent_id* | *agentId* | *\\u*)
      printf '%s' "$_HOOK_INPUT" |
        jq -e '(.agent_id // .agentId // "") | . != ""' >/dev/null 2>&1
      ;;
    *) return 1 ;;
  esac
}

# Whether this hook runs for a subagent under its parent's session key, so that
# state in _HOOK_STATE_DIR is the parent's. A Grok child has a key of its own.
# Muse names no agent_id: its hooks run under the root's key while the payload
# names the child's session, which that child's start recorded there. Another
# session id alone proves nothing, since /clear gives the root a new one.
_hook_shares_parent_state() {
  [ -z "$_HOOK_PARENT_SESSION_KEY" ] || return 1
  _hook_payload_has_agent_id && return 0
  [ "${AGENTGUARD_NAME:-}" = muse ] && [ "$_HOOK_INPUT_SESSION" != "$_HOOK_SESSION_KEY" ] &&
    _hook_session_key_safe "$_HOOK_INPUT_SESSION" &&
    [ -e "$_HOOK_STATE_DIR/muse-child/child.$_HOOK_INPUT_SESSION" ]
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
  [ -f "$_HOOK_STATE_DIR/edit-churn-bypass" ] && return 0
  # A bypass covers a session with its subagents. Grok's have state of their
  # own, which their shell cannot name, so the marker is in the parent's. Only
  # their hooks pay for this lookup, whose root can differ from their own.
  [ -n "$_HOOK_PARENT_SESSION_KEY" ] &&
    [ -f "$(_hook_team_parent_state_dir "$_HOOK_PARENT_SESSION_KEY")/edit-churn-bypass" ]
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

# --- Who asks: the hook tells the command whose shell it runs in ---
#
# `agentguard-churn-bypass` and `agentguard-telemetry ... current` have to find
# the session of the agent that runs them. The ids in a shell do not always tell:
# an agent that was started from a Codex subagent has the same ids as a Codex
# subagent that was started from that agent. The hook that runs before a command
# knows its own session, so it leaves a note. An agent that sees that it runs
# inside another one leaves it for every command, because a script can ask, too,
# and its hook does not see that. So does one that cannot see it, while there is a
# note of an agent that it may run in. Others leave one only for a command that
# asks, and pay no process for the rest. A note stays until the same agent's next
# command, since one command can ask several times.

# Seconds that a note counts. A script can run for long before it asks.
_HOOK_ASK_SECONDS=86400
_HOOK_SHELL_ASKER=''

# Whether running command $1 starts one of the two commands. Quoted text does not
# count, because a prompt for another agent can mention them; nor does anything
# where that cannot be told apart cheaply. A miss only leaves the ids to decide.
_hook_command_asks() {
  local rest="$1" plain='' quoted="^([^'\"]*)('[^']*'|\"([^\"\\\\]|\\\\.)*\")"
  local start=$'(^|[;&|({\n])[[:space:]]*([A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*[[:space:]]+)*'
  local word='([^[:space:];&|(){}]*/)?' end=$'([[:space:];&|)]|$)' args=$'([^;&|<>\n]*[[:space:]])?'
  [ "${#rest}" -le 4000 ] || return 1
  while [[ "$rest" =~ $quoted ]]; do
    plain="$plain${BASH_REMATCH[1]}_"
    rest="${rest:${#BASH_REMATCH[0]}}"
  done
  plain="$plain$rest"
  case "$plain" in *[\'\"#]* | *'<<'*) return 1 ;; esac
  [[ "$plain" =~ ${start}${word}agentguard-churn-bypass[[:space:]]+(on|off|status)${end} ]] ||
    [[ "$plain" =~ ${start}${word}agentguard-telemetry[[:space:]]${args}current${end} ]]
}

# Store the directory of the notes in the variable named by $1. It is the same
# whichever XDG variables a hook or a shell has, since an agent that missed
# another's note would be mistaken for its owner. Fails without a home: in any
# other place, other users might be able to write. Tests set _AGENTGUARD_ASK_DIR.
_hook_ask_dir() {
  local _ask_dir="${_AGENTGUARD_ASK_DIR:-${HOME:-}/.local/state/agentguard/hook-state-asks}"
  case "$_ask_dir" in /.local/* | [!/]*) return 1 ;; esac
  printf -v "$1" '%s' "$_ask_dir"
}

# Read note $1 into the caller's stamp, session, agent, thread, name, seen and
# asked. Fails for anything that is not a note of the last _HOOK_ASK_SECONDS
# before time $2. One from after it stays valid: the clock can have been set back,
# and what the agent saw does not depend on that. But its time proves nothing then
# (_hook_ask_timely). The lengths bound the time that a damaged file can take.
_hook_read_ask() {
  stamp='' session='' agent='' thread='' name='' seen='' asked=''
  [ -f "$1" ] || return 1
  {
    IFS= read -r -n 20 stamp && IFS= read -r -n 1000 session &&
      IFS= read -r -n 1000 agent && IFS= read -r -n 1000 thread &&
      IFS= read -r -n 100 name && IFS= read -r -n 4000 seen && IFS= read -r -n 9 asked
  } 2>/dev/null <"$1" || return 1
  case "$stamp" in '' | 0* | *[!0-9]* | ??????????????????*) return 1 ;; esac
  [ $((stamp - $2)) -le $((_HOOK_ASK_SECONDS * 1000000)) ] && [ $(($2 - stamp)) -le $((_HOOK_ASK_SECONDS * 1000000)) ] &&
    _hook_session_key_safe "$session"
}

# Mark a session of an older Codex, for the notes of its subagents. Only its
# hooks have the session itself as CODEX_THREAD_ID. A newer one's have at most
# the thread of a Codex that it was started from.
_hook_mark_older_codex() {
  [ "${AGENTGUARD_NAME:-}" = codex ] && [ -n "${CODEX_THREAD_ID:-}" ] &&
    [ "$CODEX_THREAD_ID" = "$_HOOK_SESSION_KEY" ] && [ ! -e "$_HOOK_STATE_DIR/older-codex" ] || return 0
  _hook_mkstate "$_HOOK_STATE_DIR" && : >"$_HOOK_STATE_DIR/older-codex"
} 2>/dev/null

# The same at the start of a session, which another release may have resumed. A
# compaction starts none, and can be that of a subagent, which cannot mark it.
_hook_remark_older_codex() {
  case "${_HOOK_INPUT:-}" in *'"compact"'*) return 0 ;; esac
  [ ! -e "$_HOOK_STATE_DIR/older-codex" ] || rm -f -- "$_HOOK_STATE_DIR/older-codex" 2>/dev/null || true
  _hook_mark_older_codex
}

# Leave a note for shell command $1 where one is needed. A note is one file with
# a line each for the time in microseconds, the session whose state this hook
# uses, the subagent that the payload names, the Codex thread that this hook
# inherited or was given, the runtime, all ids that this hook sees, which are
# those of the agents that this one runs in, and "asks" if the command does and
# cannot start a Codex, for which it would be waiting while that one asks.
_hook_note_ask() {
  local dir='' asks='' direct='' now='' file own_name="${AGENTGUARD_NAME:-}" own_agent='' others='' id
  local stamp session agent thread name seen asked key="${_HOOK_PARENT_SESSION_KEY:-$_HOOK_SESSION_KEY}"
  local own_thread="${CODEX_THREAD_ID:-}"
  local -a mine=() old=()
  ! _hook_hm_backend && _hook_ask_dir dir || return 0
  # A tool can call the guard to check a command of its own. That names no event
  # and says nothing about whose shell this is, but its note would count as one of
  # an agent without an id, which decides that nothing is proven.
  if [ -z "${_HOOK_INPUT_EVENT:-}" ]; then
    # The event of a payload that names no session has not been read.
    case "${_HOOK_INPUT:-}" in *'"hook_event_name"'* | *'"hookEventName"'*) ;; *) return 0 ;; esac
  fi
  _hook_mark_older_codex
  for id in "${AGENTGUARD_OPENCODE_SESSION_ID:-}" "${MUSE_SESSION_ID:-}" "${GROK_SESSION_ID:-}" \
    "${PI_SESSION_ID:-}" "${CLAUDE_CODE_CURRENT_SESSION_ID:-}" "${CLAUDE_CODE_SESSION_ID:-}"; do
    [ -z "$id" ] || others="$others $id"
  done
  [ -n "$own_name" ] || _hook_agent_name own_name
  case "$1" in *agentguard-churn-bypass* | *agentguard-telemetry*)
    ! _hook_command_asks "$1" || asks=1 direct=asks
    case "$1" in *codex*) direct='' ;; esac
    ;;
  esac
  # Without any id, each hook would be another agent.
  [ "$key" != "$$" ] || key="$own_name"
  if [ "$own_name" != codex ]; then
    if [ -n "$own_thread" ]; then
      asks=1
    else
      # These would show it to their hooks. Outside Codex, their shells are clear.
      case "$own_name" in claude | opencode | pi) return 0 ;; esac
    fi
  elif [ -n "$own_thread" ] && [ "$own_thread" != "$key" ] && [ -e "$_HOOK_STATE_DIR/older-codex" ]; then
    own_name=codex-older asks=1
  elif [ -n "$others" ]; then
    asks=1
  fi
  for file in "$dir"/[1-9]*.*[0-9~]; do
    # Nothing but notes is read or removed here.
    case "${file##*/}" in *[!0-9.~]*) continue ;; esac
    [ -n "$now" ] || _hook_ask_clock now || return 0
    if ! _hook_read_ask "$file" "$now"; then
      # One that is being written has another name for a moment, with its time.
      stamp="${file##*/}" stamp="${stamp%%.*}"
      case "$file" in *'~') [ "${#stamp}" != 16 ] || [ $((now - stamp)) -gt 60000000 ] || continue ;; esac
      old+=("$file")
    elif [ "$session" = "$key" ]; then
      mine+=("$file")
    else
      # Of other runtimes than these five nobody knows what they show to their
      # hooks, and Muse hides the ids. Such an agent may run inside the one that
      # left this note, if Codex is involved there.
      case "$own_name:$name:$thread" in
        *:claude:?* | *:grok:?* | *:opencode:?* | *:pi:?* | *:codex:* | *:codex-older:*)
          case "$own_name" in claude | codex | codex-older | opencode | pi) ;; *) asks=1 ;; esac
          ;;
        *:muse:*) ;;
        # One of an unknown runtime may have been started from this agent, whose
        # hooks cannot see if it is also the one that this agent was started from.
        *:*:?*) asks=1 ;;
      esac
    fi
  done
  [ "${#old[@]}" -eq 0 ] || rm -f -- "${old[@]}" 2>/dev/null || true
  [ -n "$asks" ] || [ "${#mine[@]}" -gt 0 ] || return 0
  [ -n "$now" ] || _hook_ask_clock now || return 0
  case "${_HOOK_INPUT:-}" in *agent_id* | *agentId* | *\\u*)
    own_agent=$(printf '%s' "$_HOOK_INPUT" | jq -r '(.agent_id // .agentId // "") | strings' 2>/dev/null) || own_agent=''
    own_agent="${own_agent%%$'\n'*}"
    ;;
  esac
  if [ -n "$asks" ]; then
    others="$others ${CODEX_SESSION_ID:-} $own_thread"
    others="${others//$'\n'/}"
    [ -d "$dir" ] || _hook_mkstate "$dir" || return 0
    file="$dir/$now.$$"
    # Only when the new note is in place, the old one goes. A script of this agent
    # may ask meanwhile, and would find only the notes of others.
    # A size limit can kill the subshell, which Bash would report.
    if ! { (umask 077 && printf '%s\n' "$now" "$key" "$own_agent" "$own_thread" "$own_name" "${others:0:3999}" "$direct" >"$file~") &&
      mv -f -- "$file~" "$file"; } 2>/dev/null; then
      rm -f -- "$file~" 2>/dev/null || true
      return 0
    fi
  fi
  for file in ${mine[@]+"${mine[@]}"}; do
    _hook_read_ask "$file" "$now" && [ "$agent" = "$own_agent" ] && [ "$thread" = "$own_thread" ] || continue
    rm -f -- "$file" 2>/dev/null || true
  done
}

# Store the time in microseconds in the variable named by $1.
_hook_ask_clock() {
  local _ask_now=''
  # An older Bash can inherit the variable, which then stands still.
  ((BASH_VERSINFO[0] < 5)) || _ask_now="${EPOCHREALTIME/[.,]/}"
  if [ -z "$_ask_now" ]; then
    _hook_now _ask_now || return 1
    _ask_now="${_ask_now}000000"
  fi
  printf -v "$1" '%s' "$_ask_now"
}

# Set _HOOK_SHELL_ASKER to the session that the notes prove to be this shell's, if
# the shell has Codex's ids and may be Codex's own. Call it once, not in a
# subshell, before the helpers below.
#
# This shell is that of the innermost agent whose ids it has. Every agent that
# could be it and left a note is a candidate, and the ids that the notes saw show
# which one is the innermost (_hook_ask_inside). That proves nothing if this shell
# has the id of an agent whose note is missing (_hook_ask_complete).
_hook_take_ask() {
  local owner=0 now i j
  local own="${CODEX_THREAD_ID:-${CODEX_SESSION_ID:-}}"
  # Of each candidate its session, the id that shows it to others, what it saw,
  # the time of its note, whether it asked itself, and what can be missing in that
  # view: nothing, "hides" for everything, or "unknown" for an agent that others
  # may not see either.
  local -a sessions=() ids=() views=() stamps=() asks=() kinds=()
  _HOOK_SHELL_ASKER=''
  _AGENT_CHAIN_NAME=''
  _hook_agent_shell_is_codex || owner=$?
  [ "$owner" != 1 ] && _hook_ask_clock now || return 0
  # Without a process to see, 0 only says that no other runtime left its id.
  [ -n "$_AGENT_CHAIN_NAME" ] || owner=2
  # A note that disappears while they are read has been replaced.
  for i in 1 2 3 4 5 6; do
    [ "$i" != 6 ] || return 0
    ! _hook_read_asks || break
  done
  for ((i = 0; i < ${#ids[@]}; i++)); do
    for ((j = 0; j < ${#ids[@]}; j++)); do
      if [ "${ids[j]}" = "${ids[i]}" ]; then
        # Two sessions that would show the same id cannot both be here.
        [ "${sessions[j]}" = "${sessions[i]}" ] || return 0
      else
        _hook_ask_inside "$i" "$j" || continue 2
      fi
    done
    ! _hook_ask_complete "$i" || _HOOK_SHELL_ASKER="${sessions[i]}"
    return 0
  done
}

# Fill the candidates of _hook_take_ask. Fails if a note disappeared meanwhile.
_hook_read_asks() {
  local dir='' file stamp session agent thread name seen asked id kind
  local root="${CODEX_SESSION_ID:-}"
  sessions=() ids=() views=() stamps=() asks=() kinds=()
  _hook_ask_dir dir || return 0
  for file in "$dir"/[1-9]*.*[0-9]; do
    case "${file##*/}" in *[!0-9.]*) continue ;; esac
    if ! _hook_read_ask "$file" "$now"; then
      [ -e "$file" ] || return 1
      continue
    fi
    id="$session" kind=''
    if [ "$session" = "$own" ] || [ "$session" = "$root" ]; then
      # The main agent's thread is the session. A subagent has its own.
      [ "$agent" = "$own" ] || { [ -z "$agent" ] && [ "$session" = "$own" ]; } || continue
      id="$own"
    elif [ "$name:$thread" = "codex-older:$own" ]; then
      # A subagent of an older Codex names its session nowhere in its shell.
      id="$own"
    elif [ "$thread" = "$own" ]; then
      # It was started from this Codex agent.
      case "$name" in claude | codex | muse | grok | opencode | pi) ;; *) kind=unknown ;; esac
      if ! _hook_shell_names "$session"; then
        # Its own shell would name it. That of an unknown runtime may not.
        [ -n "$kind" ] || continue
        session=''
      fi
    elif [ "$owner" = 0 ]; then
      # The processes show that Codex asks.
      continue
    else
      # Not started from this Codex agent, unless it hides that.
      case "$name:$thread" in claude:* | codex:* | codex-older:* | opencode:* | pi:* | *:?*) continue ;; esac
      kind=hides
      if ! _hook_shell_names "$session"; then
        # The shell of a runtime that sets a variable for it would name it.
        case " $seen " in *" $session "*) continue ;; esac
        session=''
      fi
      [ "$name" = muse ] || session=''
    fi
    sessions+=("$session") ids+=("$id") views+=(" $seen ") stamps+=("$stamp") asks+=("$asked") kinds+=("$kind")
  done
}

# Whether the notes account for every agent whose id this shell has, if candidate
# $1 of _hook_take_ask is the innermost: it saw them. One that hides that needs
# the notes of the others. Without any of those, Codex is outside, as a subagent
# of it inside would have left one; but a note can be missing, so that this counts
# only if the candidate itself has just asked, and not in a main agent's shell,
# where the ids say more.
_hook_ask_complete() {
  local id i known=" ${ids[$1]} ${views[$1]} "
  if [ "${kinds[$1]}" = hides ]; then
    for ((i = 0; i < ${#ids[@]}; i++)); do known="$known ${ids[i]} ${views[i]} "; done
    case "$known" in *" $own "*) ;; *)
      [ -n "${asks[$1]}" ] && _hook_ask_timely "$1" && [ $((now - stamps[$1])) -lt 60000000 ] && [ "$own" != "${CODEX_SESSION_ID:-}" ] || return 1
      ;;
    esac
  fi
  # AGENTGUARD_SESSION_ID is not among them, as hooks get another value of it.
  for id in "${AGENTGUARD_OPENCODE_SESSION_ID:-}" "${MUSE_SESSION_ID:-}" "${GROK_SESSION_ID:-}" "${PI_SESSION_ID:-}" \
    "${CLAUDE_CODE_CURRENT_SESSION_ID:-}" "${CLAUDE_CODE_SESSION_ID:-}"; do
    case "$known" in *" $id "*) ;; *) [ -z "$id" ] || return 1 ;; esac
  done
}

# Whether the note of candidate $1 of _hook_take_ask is not from the future. Some
# versions of Bash have a clock that lacks the part of the second.
_hook_ask_timely() { [ $((stamps[$1] - now)) -lt 1000000 ]; }

# Whether candidate $1 of _hook_take_ask runs inside candidate $2. An agent sees
# the ids of all that it runs in, unless it hides them. Two that saw each other
# prove nothing: one was resumed inside the other. That can be so unnoticed where
# only one of them can be seen, but then the one that asks left the last note.
_hook_ask_inside() {
  local inner=1 outer=1
  case "${views[$1]}" in *" ${ids[$2]} "*) ;; *) inner='' ;; esac
  case "${views[$2]}" in *" ${ids[$1]} "*) ;; *) outer='' ;; esac
  case "${kinds[$1]}:${kinds[$2]}" in
    :) [ -n "$inner" ] && [ -z "$outer" ] ;;
    hides: | :unknown) [ -z "$outer" ] ;;
    :hides | unknown:) [ -n "$inner" ] && [ "${stamps[$1]}" -gt "${stamps[$2]}" ] && _hook_ask_timely "$1" ;;
    *) return 1 ;;
  esac
}

# Whether a variable of another runtime than Codex names session $1 here.
_hook_shell_names() {
  local id
  for id in "${AGENTGUARD_SESSION_ID:-}" "${MUSE_SESSION_ID:-}" "${GROK_SESSION_ID:-}" "${PI_SESSION_ID:-}" \
    "${CLAUDE_CODE_CURRENT_SESSION_ID:-}" "${CLAUDE_CODE_SESSION_ID:-}"; do
    [ "$id" != "$1" ] || return 0
  done
  return 1
}

# _agent_chain_find matcher. The release binary of Codex carries its platform in
# its name.
_hook_is_codex_process() {
  case "$1" in codex | codex-*) return 0 ;; esac
  return 1
}

# _agent_chain_find matcher: an agent whose tool shell this can be. Only this
# check knows the first two: `agent` can be Grok, but is no evidence for it.
_hook_is_shell_agent() {
  case "$1" in opencode | agent) return 0 ;; esac
  _hook_is_codex_process "$1" || _agent_is_pi_or_rival "$1"
}

# _agent_chain_find matcher: a process of runtime ARG above the nearest Codex.
# The caller declares above_codex, empty for each walk.
_hook_is_runtime_above_codex() {
  if [ -z "$above_codex" ]; then
    ! _hook_is_codex_process "$1" || above_codex=1
    return 1
  fi
  case "$2:$1" in
    muse:muse.real | muse:muse-bin-* | grok:agent) return 0 ;;
  esac
  [ "$1" = "$2" ]
}

# Whether this tool shell belongs to Codex: 0 yes, 1 no, 2 cannot tell. An agent
# that was started from a Codex shell inherits its ids, so they prove nothing
# alone, and a wrong yes would let that agent lift the guard of the Codex
# session. The nearest agent process decides. If it is Codex, every other
# runtime that left an id here must run further up, or it may be the nearest one
# under a name that is not known. If it is another agent, Codex must run further
# up, or it may be the nearest one. Where no agent process is visible, the ids
# count only while no other runtime left one.
#
# Known limits: an agent under an unknown name, in Codex, in the same agent
# under its usual name, reads as Codex. In a terminal server that was started
# from a Codex shell, the ids stay but Codex is not visible above, so another
# agent there reads as "cannot tell". Where the hook has said who asks
# (_hook_take_ask), callers do not need this answer.
_hook_agent_shell_is_codex() {
  local runtime others='' above_codex=''
  [ -n "${CODEX_SESSION_ID:-}${CODEX_THREAD_ID:-}" ] && ! _agent_is_pi || return 1
  [ -z "${CLAUDE_CODE_CURRENT_SESSION_ID:-}${CLAUDE_CODE_SESSION_ID:-}" ] || others="$others claude"
  [ -z "${GROK_SESSION_ID:-}" ] || others="$others grok"
  [ -z "${MUSE_SESSION_ID:-}" ] || others="$others muse"
  [ -z "${PI_SESSION_ID:-}" ] && [ "${AI_AGENT:-}" != pi ] || others="$others pi"
  # Another name comes from an adapter that names its shells, as OpenCode's does.
  case "${AGENTGUARD_NAME:-}" in
    '' | codex) ;;
    *[!A-Za-z0-9_-]*) return 2 ;;
    *) others="$others $AGENTGUARD_NAME" ;;
  esac
  if [ "${AGENTGUARD_PROCESS_DETECT:-1}" = "0" ] || ! _agent_process_snapshot ||
    ! _agent_chain_find _hook_is_shell_agent; then
    [ -z "$others" ] || return 2
    return 0
  fi
  if ! _hook_is_codex_process "$_AGENT_CHAIN_NAME"; then
    _agent_chain_find _hook_is_codex_process || return 2
    return 1
  fi
  for runtime in $others; do
    above_codex=''
    _agent_chain_find _hook_is_runtime_above_codex "$runtime" || return 2
  done
}

# Whether session key $1 has a state dir in any root tier.
_hook_session_has_state() {
  local root
  _hook_session_key_safe "$1" || return 1
  while IFS= read -r root; do
    [ ! -d "$root/$1" ] || return 0
  done < <(_hook_state_roots)
  return 1
}

# Set _HOOK_CODEX_SHELL_KEY to the session that the hooks of this Codex shell
# use. A subagent's CODEX_THREAD_ID is its own, while its hooks key state by the
# parent session, which CODEX_SESSION_ID names. Older releases do not set that,
# so one that was started from a newer release inherits a foreign one; its thread
# is a session of its own and has state, which a subagent's never has.
_hook_resolve_codex_shell_key() {
  local session="${CODEX_SESSION_ID:-}" thread="${CODEX_THREAD_ID:-}"
  _HOOK_CODEX_SHELL_KEY="${session:-$thread}"
  if [ -n "$session" ] && [ "$session" != "$thread" ] && _hook_session_has_state "$thread"; then
    _HOOK_CODEX_SHELL_KEY="$thread"
  fi
}

# Whether nobody can tell if this shell belongs to a Codex subagent or to an
# agent that was started from it. Says so in _HOOK_SHELL_UNKNOWN.
_hook_agent_shell_undecided() {
  local session="${CODEX_SESSION_ID:-}" thread="${CODEX_THREAD_ID:-}" owner=0
  _HOOK_SHELL_UNKNOWN=''
  [ -n "$session" ] && [ "$session" != "$thread" ] || return 1
  _hook_agent_shell_is_codex || owner=$?
  [ "$owner" = 2 ] && [ -z "$_HOOK_SHELL_ASKER" ] || return 1
  _HOOK_SHELL_UNKNOWN="cannot tell whether this shell belongs to Codex subagent $thread or to an agent started from it"
}

# Whether nothing may be written for this shell's session, with the reason in
# _HOOK_SHELL_UNKNOWN: it is undecided, or it is a Codex shell without
# CODEX_SESSION_ID whose thread has no state and so may be a subagent. No hook
# would read what a caller wrote for that thread, and the other ids here name
# other agents.
_hook_agent_shell_codex_unknown() {
  local thread="${CODEX_THREAD_ID:-}"
  _hook_agent_shell_undecided && return 0
  [ -z "$_HOOK_SHELL_ASKER" ] || return 1
  [ -z "${CODEX_SESSION_ID:-}" ] && _hook_session_key_safe "$thread" || return 1
  case "${AGENTGUARD_NAME:-}" in
    '' | codex) [ -z "${AGENTGUARD_SESSION_ID:-}" ] || return 1 ;;
  esac
  _hook_agent_shell_is_codex && ! _hook_session_has_state "$thread" || return 1
  _HOOK_SHELL_UNKNOWN="this shell sees no session state for Codex thread $thread; it may be a subagent, and this Codex release does not name the parent session (in the main agent, try again after its next command)"
}

# Candidate hook session keys visible from an agent tool shell, best first:
# explicit runtime ids (the env precedence _hook_refresh_state_dir uses when a
# hook has no payload session_id, since a tool shell never has one, plus
# MUSE_SESSION_ID, which launchers map to AGENTGUARD_SESSION_ID only in hook
# env), then the agent-ancestor fallback. Unsafe ids are skipped here, so
# every downstream consumer is safe by construction; consumers re-check
# anyway (defense in depth).
#
# A Pi shell lists the explicit id and Pi's own, then stops. The other ids and
# the ancestor can only name the agent that Pi was started from, and callers take
# the first key that has state, so listing them would let Pi manage that agent's
# session.
#
# A Codex shell does the same with the session its hooks use, and skips an
# AGENTGUARD_SESSION_ID that another runtime's adapter set for its own shells. A
# shell of an agent that was started from Codex skips Codex's ids. Where Codex's
# ids are here and may be the shell's own, the session that asked is the only
# one, if known. A shell that nobody can place skips the Codex session, as the
# other agent is then the better guess.
_hook_agent_shell_session_keys() {
  local key ancestor seen=' ' explicit="${AGENTGUARD_SESSION_ID:-}" codex=0
  local codex_session="${CODEX_SESSION_ID:-}" codex_thread="${CODEX_THREAD_ID:-}"
  local -a own=()
  _hook_agent_shell_is_codex || codex=$?
  if [ "$codex" != 1 ] && [ -n "$_HOOK_SHELL_ASKER" ]; then
    printf '%s\n' "$_HOOK_SHELL_ASKER"
    return 0
  fi
  if _agent_is_pi; then
    own=("${PI_SESSION_ID:-}")
  elif [ "$codex" = 0 ]; then
    _hook_resolve_codex_shell_key
    own=("$_HOOK_CODEX_SHELL_KEY")
    case "${AGENTGUARD_NAME:-}" in '' | codex) ;; *) explicit='' ;; esac
  elif [ "$codex" = 1 ]; then
    codex_session=''
    codex_thread=''
  elif [ "$codex_session" != "$codex_thread" ]; then
    codex_session=''
  fi
  if [ "${#own[@]}" -gt 0 ]; then
    for key in "$explicit" "${own[@]}"; do
      _hook_session_key_safe "$key" || continue
      case "$seen" in *" $key "*) continue ;; esac
      seen="$seen$key "
      printf '%s\n' "$key"
    done
    return 0
  fi
  for key in \
    "${AGENTGUARD_SESSION_ID:-}" \
    "${MUSE_SESSION_ID:-}" \
    "$codex_session" \
    "$codex_thread" \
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
  ! _hook_agent_shell_codex_unknown || return 1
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
  # Several parts of one hook ask for the payload. A host that let the wait run
  # out does not get another one.
  [ "$_HOOK_INPUT_STATUS" != timeout ] || return 1
  _HOOK_INPUT_ATTEMPTED=1
  _HOOK_INPUT_STATUS=''
  # Its own phase: the read waits on the host's pipe, bounded only by the
  # stdin timeouts, so a stalled producer shows up here and not as policy.
  _hook_timed input _hook_read_stdin
}

# The one stdin read behind _hook_read_input: cache the payload in _HOOK_INPUT,
# or fail when none arrives promptly.
_hook_read_stdin() {
  local input stdin_timeout stdin_drain_timeout stdin_total_timeout stdin_drain_timeout_int
  local chunk read_rc drain_deadline started=$SECONDS hook="${_HOOK_SELF:-$0}"
  # A host starts its hooks before it writes to them, and on a loaded machine
  # it can stall for seconds in between. Without its payload a guard refuses
  # the call and any other hook does nothing, so wait long, but well inside the
  # timeouts that the integrations register: 600 seconds for pre-bash, 60 and
  # more for post-bash and post-edit, 10 for other tool hooks, and as little
  # as 3 for the rest. A host that kills a guard at its timeout may run the
  # call. The total includes the first wait. Input that is there, a closed pipe, and a terminal never wait.
  stdin_total_timeout=30
  case "${hook##*/}" in
    agent-hook-pre-bash*) stdin_timeout=10 ;;
    agent-hook-pre-*)
      stdin_timeout=4
      stdin_total_timeout=7
      ;;
    agent-hook-post-*) stdin_timeout=4 ;;
    *) stdin_timeout=2 ;;
  esac
  stdin_timeout="${AGENTGUARD_HOOK_STDIN_TIMEOUT:-$stdin_timeout}"
  stdin_drain_timeout="${AGENTGUARD_HOOK_STDIN_DRAIN_TIMEOUT:-1}"
  stdin_total_timeout="${AGENTGUARD_HOOK_STDIN_TOTAL_TIMEOUT:-$stdin_total_timeout}"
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
  if [ "${BASH_VERSINFO[0]:-0}" -lt 4 ] && command -v perl >/dev/null 2>&1; then
    # Bash 3 reports a timeout like the end of the input, and takes no
    # fractions, so a pause would cut the payload there.
    input=$(
      perl -e '
        use strict;
        use warnings;
        use IO::Select;

        my $timeout = shift @ARGV;
        my $drain_timeout = shift @ARGV;
        my $total_timeout = shift @ARGV;
        $total_timeout = 30 unless defined($total_timeout) && $total_timeout =~ /^\d+$/;
        my $deadline = time + $total_timeout;
        my $select = IO::Select->new(*STDIN);
        my $input = "";
        if ($select->can_read($timeout)) {
          # The short timeout guards pipes with no payload. Once data starts,
          # an idle drain window is not EOF: the producer may be descheduled
          # on a loaded host, so keep waiting up to a bounded total instead
          # of truncating the payload at the first quiet window.
          $deadline = time + 1 if $deadline <= time;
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
        } else {
          exit 124;
        }
        print $input;
      ' "$stdin_timeout" "$stdin_drain_timeout" "$stdin_total_timeout"
    ) || {
      read_rc=$?
      _HOOK_INPUT_STATUS=error
      [ "$read_rc" -ne 124 ] || _HOOK_INPUT_STATUS='timeout'
      return 1
    }
  elif [ "${BASH_VERSINFO[0]:-0}" -lt 4 ] && [[ "$stdin_timeout" == *.* ]]; then
    # Bash 3, still shipped as /bin/bash on macOS, rejects fractional timeouts.
    # Without Perl's `select`, fall back to an integer timeout only if bytes
    # are already ready so open-empty pipes still return promptly.
    IFS= read -r -t 0 -d '' input || {
      _HOOK_INPUT_STATUS='timeout'
      return 1
    }
    drain_deadline=$((started + stdin_total_timeout))
    [ "$drain_deadline" -gt "$SECONDS" ] || drain_deadline=$((SECONDS + 1))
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
    IFS= read -r -t "$stdin_timeout" -d '' -n 1 input || {
      read_rc=$?
      # A timed read returns >128 on timeout. A zero-second readiness
      # probe instead returns 1 for no data and succeeds on EOF.
      if [ "$read_rc" -gt 128 ] || [[ "$stdin_timeout" =~ ^0*([.]0*)?$ ]]; then
        _HOOK_INPUT_STATUS='timeout'
      elif [ "$read_rc" -eq 1 ]; then
        _HOOK_INPUT_STATUS=eof
      else
        _HOOK_INPUT_STATUS=error
      fi
      return 1
    }
    drain_deadline=$((started + stdin_total_timeout))
    [ "$drain_deadline" -gt "$SECONDS" ] || drain_deadline=$((SECONDS + 1))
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
  [ -n "$input" ] || {
    _HOOK_INPUT_STATUS=eof
    return 1
  }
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
  local _cm_agent _cm_tool
  # The agent first: the substring tests walk the whole payload (about 30M
  # instructions for 200 KB), while the agent answer is cached and every hook
  # resolves it anyway.
  _hook_agent_name _cm_agent
  [ "$_cm_agent" = codex ] || return 1
  [[ "${_HOOK_INPUT:-}" == *'exec"'* ]] || return 1
  [[ "$_HOOK_INPUT" == *write_stdin* ]] && return 1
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
# Claude Code's Bash tool sets tool_input.run_in_background, Grok's shell tool
# sets is_background, and Grok's `monitor` tool always detaches. In a post-tool
# payload, a Muse result envelope reports a shell it backgrounded as
# execution_state `background_running` (terminal_status is accepted too, should a
# release report it there). Runners without such a signal (Codex, OpenCode)
# background only through shell syntax, which the command classifier sees. A
# payload without any of those names cannot carry them, so a builtin match skips
# the jq fork for the common foreground call; callers still ask only after a
# guard has already matched.
_hook_tool_runs_in_background() {
  _hook_read_input || return 1
  # No local C locale: restoring an uninstalled caller locale on return
  # makes bash print a setlocale warning, and this runs only after a match.
  local _background_agent _background_muse='empty'
  case "$_HOOK_INPUT" in
    *run_in_background* | *is_background* | *background_running* | *'"monitor"'*) ;;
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
      (.toolName? == "monitor"),
      '"$_background_muse"' ] | any
  ' >/dev/null 2>&1
}

# Parses edited file paths from hook JSON input. Edit/Write style tools pass a
# single file_path; Codex API apply_patch passes a patch body (in Codex hook
# payloads, as tool_input.command), so extract the file headers from that
# structured patch format. Grok's Cursor-style EditNotebook names its file in
# target_notebook.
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
      (tool_payload.target_notebook? // empty),
      (patch_text | strings | split("\n")[] |
        select(test("^\\*\\*\\* (Update|Add|Delete) File: |^\\*\\*\\* Move to: ")) |
        sub("^\\*\\*\\* (Update|Add|Delete) File: "; "") |
        sub("^\\*\\*\\* Move to: "; ""))
    ] | map(select(. != "")) | first_seen[]
  ' 2>/dev/null) || _HOOK_INPUT_INVALID=1
  # First path; `read` stays linear where `${FILES%%$'\n'*}` is quadratic in
  # the payload length.
  IFS= read -r AGENTGUARD_EDIT_FILE <<<"$AGENTGUARD_EDIT_FILES" || AGENTGUARD_EDIT_FILE=''
  _hook_export_if_fits AGENTGUARD_EDIT_FILES AGENTGUARD_EDIT_FILE
}

# Succeeds when the host shortened the text that names the edited files. Grok cuts
# long strings in a large tool input and says so: a patch then loses its last
# file names, and an absurdly long path its end.
_hook_edit_paths_cut() {
  case "${_HOOK_INPUT:-}" in
    *toolInputTruncated*) ;;
    *) return 1 ;;
  esac
  printf '%s' "$_HOOK_INPUT" | jq -e '
    .toolInputTruncated == true and
      (.toolInput | objects | has("patch") or has("input") or has("diff") or
        ([.file_path?, .path?, .target_notebook?] |
          any(strings | endswith(" [truncated]"))))
  ' >/dev/null 2>&1
}

# Parses MCP tool info from hook JSON input. Sets _HOOK_INPUT (full JSON for
# downstream field extraction), _HOOK_MCP_SERVER, _HOOK_MCP_TOOL_NAME, and
# _HOOK_MCP_FAIL_FILE. Exits early if the tool name or server can't be
# extracted.
_hook_parse_mcp() {
  _hook_read_input || exit 0
  local tool_name remainder context_server='' context_tool=''
  # One jq for the name and the structured MCP identity, keeping the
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
    IFS= read -r -d '' tool_name || _HOOK_INPUT_INVALID=1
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
    # The Pi adapter sends the real server and tool names alongside the
    # qualified name. Prefer them: either name may contain `__`, so a split of
    # the qualified name can cut in the wrong place.
    _HOOK_MCP_SERVER="$context_server"
    _HOOK_MCP_TOOL_NAME="$context_tool"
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
  # The server name names a state file, and the user chooses it, so a `/` must
  # not reach the path.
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

# The advice about a call that hides a tool's exit status (hidden-status.sh),
# for pre-bash and its extensions after a match on the command text. It is only
# advice: a file that is missing or damaged must not refuse the call, which an
# error message of Bash in a guard would do. Its last function shows that all of
# it was read.
_hook_load_hidden_status() {
  declare -F _hook_status_advice >/dev/null && return 0
  # shellcheck source=hidden-status.sh
  # shellcheck disable=SC1091 # sibling module resolved from this file's dir.
  source "$_AGENTGUARD_LIB_DIR/hidden-status.sh" 2>/dev/null
  declare -F _hook_status_advice >/dev/null
}

# Playbooks that an agent opened, given back after a compaction
# (hook-playbooks.sh). Only Claude Code: no other host is known to show a second
# answer to a session start in full.
#
# Whether the user has named a folder with playbooks and this hook runs for an
# agent that gets them back. Read each time, so that adding or removing the file
# takes effect in running sessions. Without it this costs one file test.
_hook_playbooks_on() {
  local agent
  case "${XDG_CONFIG_HOME:-}" in
    /*) _HOOK_PLAYBOOKS_CONF="${XDG_CONFIG_HOME%/}/agentguard/playbooks.conf" ;;
    *) _HOOK_PLAYBOOKS_CONF="${HOME:-}/.config/agentguard/playbooks.conf" ;;
  esac
  [ -f "$_HOOK_PLAYBOOKS_CONF" ] || return 1
  # A memory job inherits the key of the session that started it.
  ! _hook_hm_backend || return 1
  _hook_agent_name agent
  [ "$agent" = claude ]
}

# Set _HOOK_PLAYBOOKS_TEXT to the part of the command output in the variable named
# by $1 that can show playbooks, or fail when there is none in it. Byte matching,
# only the first 64 KB, and a name instead of the text, because this sees the
# output of every command.
_hook_playbooks_shown() {
  local LC_ALL=C
  _HOOK_PLAYBOOKS_TEXT="${!1:0:65536}"
  case "$_HOOK_PLAYBOOKS_TEXT" in *'<!-- agent-rule-id: '*) return 0 ;; *) return 1 ;; esac
}

# A module that is missing or damaged only means that nothing is given back.
_hook_load_playbooks() {
  _HOOK_PLAYBOOKS_READY=''
  # In POSIX mode a missing file would end the shell.
  [ -r "$_AGENTGUARD_LIB_DIR/hook-playbooks.sh" ] || return 1
  # shellcheck source=hook-playbooks.sh
  # shellcheck disable=SC1091 # sibling module resolved from this file's dir.
  source "$_AGENTGUARD_LIB_DIR/hook-playbooks.sh"
  [ -n "$_HOOK_PLAYBOOKS_READY" ]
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

# --- Lazy modules ---
#
# hook-hive-memory.sh, hook-timeout.sh, and hook-record.sh hold code most hook
# calls never run: Bash parses a whole file on every source, so it stays out
# of this one. Each module sets its ready variable on its last line, so a
# partial source (a syntax error, a file cut short mid-update) counts as not
# loaded. A load is recorded in a flag reset each time this file is sourced,
# not by testing for a module function: sourcing this file again, or a
# function imported from the environment, cannot make a load look done.
#
# Load sibling module $2 unless the flag variable named by $1 is set; the
# module must set the variable named by $3.
_hook_load_module() {
  [ -z "${!1}" ] || return 0
  printf -v "$3" '%s' ''
  # shellcheck disable=SC1090 # $2 is one of the fixed sibling modules above.
  source "$_AGENTGUARD_LIB_DIR/$2" || return 1
  [ -n "${!3}" ] || return 1
  printf -v "$1" '%s' 1
}

# Body of a stub: load through loader $1, then call function $2 (with the
# remaining arguments), which the load defined over the stub. A module that
# loaded without defining $2 leaves the stub in place; its second entry stops
# here instead of recursing until Bash crashes (a crash is a non-blocking
# exit, so a guard hook would let the call run unguarded). Either failure,
# an unloadable module or a missing function, is reported exactly as Bash
# reports a missing private helper, which guard hooks already block on
# (_hook_bash_error_is_internal), even from inside a `$(...)`.
_hook_lazy_call() {
  local _lazy_loader="$1" _lazy_fn="$2"
  shift 2
  if [ "${_HOOK_LAZY_CALL-}" = "$_lazy_fn" ] || ! "$_lazy_loader"; then
    printf '%s: line %s: %s: command not found\n' "${BASH_SOURCE[0]}" "$LINENO" "$_lazy_fn" >&2
    return 127
  fi
  local _HOOK_LAZY_CALL="$_lazy_fn"
  "$_lazy_fn" "$@"
}

# The exchange with `hm` and delivery tracking live in hook-hive-memory.sh,
# sourced on first use (see its header). Each entry point below loads it and
# calls again; loading defines the real function under the same name. An
# event only reaches the exchange once Hive Memory is available, and delivery
# state exists only once the module tracked something, so the finish-time
# helpers load it only then.
_HOOK_HM_LOADED=''
_hook_load_hive_memory() {
  _hook_load_module _HOOK_HM_LOADED hook-hive-memory.sh _HOOK_HM_MODULE_READY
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
_hook_hm_exchange() { _hook_lazy_call _hook_load_hive_memory _hook_hm_exchange "$@"; }
_hook_hm_project_hint() { _hook_lazy_call _hook_load_hive_memory _hook_hm_project_hint; }
_hook_hm_session_start() { _hook_lazy_call _hook_load_hive_memory _hook_hm_session_start; }
_hook_hm_prompt_submit() { _hook_lazy_call _hook_load_hive_memory _hook_hm_prompt_submit; }
_hook_hm_context_reset() { _hook_lazy_call _hook_load_hive_memory _hook_hm_context_reset; }
_hook_hm_mark_dirty() { _hook_lazy_call _hook_load_hive_memory _hook_hm_mark_dirty; }
_hook_hm_stop_reach() { _hook_lazy_call _hook_load_hive_memory _hook_hm_stop_reach "$@"; }
_hook_hm_reminder_unseen() { _hook_lazy_call _hook_load_hive_memory _hook_hm_reminder_unseen; }
_hook_hm_reminder_seen() { _hook_lazy_call _hook_load_hive_memory _hook_hm_reminder_seen; }
_hook_hm_finalize_delivery() {
  [ -n "$_HOOK_HM_TRACKED" ] || return 0
  _hook_lazy_call _hook_load_hive_memory _hook_hm_finalize_delivery
}
_hook_hm_undelivered() {
  [ -n "$_HOOK_HM_TRACKED" ] || return 0
  _hook_lazy_call _hook_load_hive_memory _hook_hm_undelivered
}
_hook_hm_unfinished() {
  [ -n "$_HOOK_HM_TRACKED$_HOOK_HM_START_OWED" ] || return 0
  _hook_lazy_call _hook_load_hive_memory _hook_hm_unfinished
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
# status 1 means "no match"). Other hosts without a status (Codex, a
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

# _hook_timeout_prefix, _hook_trap_signals, and _hook_phase_rename live in
# hook-timeout.sh, sourced on first use (see its header); loading defines the
# real functions under these names.
_HOOK_TIMEOUT_LOADED=''
_hook_load_timeout() {
  _hook_load_module _HOOK_TIMEOUT_LOADED hook-timeout.sh _HOOK_TIMEOUT_MODULE_READY
}
_hook_timeout_prefix() { _hook_lazy_call _hook_load_timeout _hook_timeout_prefix "$@"; }
_hook_trap_signals() { _hook_lazy_call _hook_load_timeout _hook_trap_signals; }
_hook_phase_rename() { _hook_lazy_call _hook_load_timeout _hook_phase_rename "$@"; }

# Edit-time lint (hook-edit-lint.sh) and shell-edit detection
# (hook-shell-edit.sh) are sourced on first use: post-edit lints every edit,
# but post-bash needs either only for a command that wrote files in place.
_HOOK_EDIT_LINT_LOADED=''
_hook_load_edit_lint() {
  _hook_load_module _HOOK_EDIT_LINT_LOADED hook-edit-lint.sh _HOOK_EDIT_LINT_MODULE_READY
}
_HOOK_SHELL_EDIT_LOADED=''
# hook-shell-edit.sh calls _hook_edit_is_scratch from hook-edit-lint.sh, so
# loading it alone must not leave that undefined (a missing helper would read
# as "not scratch" and print a command-not-found line).
_hook_load_shell_edit() {
  _hook_load_edit_lint &&
    _hook_load_module _HOOK_SHELL_EDIT_LOADED hook-shell-edit.sh _HOOK_SHELL_EDIT_MODULE_READY
}

# Whether command text $1 may rewrite files in place, a superset of what
# hook-shell-edit.sh accepts: a `sed`, `gsed`, or `perl` word followed
# somewhere by an `-i`-shaped option at a word start (`-i`, `-Ei`, `-0pi`,
# `--in-place`, a quoted `'-i'`), or a `python` mention with a write call.
# Path text such as `hook-install` or `-edit`, and an `-i` before the word
# (`rg -i sed lib/`), do not count: agents read files with `sed -n` all
# the time, and each false pass costs the jq status read and the module.
# Builtin only, so a command that does not match costs no fork and never
# loads the module. Long commands need care: Bash's regex matching with
# groups and `.*` went quadratic (minutes on 1 MiB), and so do `%%` and
# globs with two inner stars. Single-star globs are linear, so they decide
# first; the ordering check (the option after the word), which needs the
# quadratic `%%` cut, runs only on commands up to
# _HOOK_SHELL_EDIT_ORDER_MAX bytes (well under a millisecond there). A
# longer command that passes the globs goes to the detector, whose own
# deadline bounds it.
_HOOK_SHELL_EDIT_ORDER_MAX=8192

# Whether text $1 holds an in-place option at a word start: `-i`, `-Ei`,
# `-0pi` (up to two option letters before the i), `--in-place`, or one of
# them quoted.
_hook_shell_edit_in_place_option() {
  case "$1" in
    *[[:space:]\"\']-i* | *[[:space:]\"\']-[[:alnum:]]i* | \
      *[[:space:]\"\']-[[:alnum:]][[:alnum:]]i* | *[[:space:]\"\']--in-place*)
      return 0
      ;;
  esac
  return 1
}

# Set _HOOK_SHELL_EDIT_CUT to the offset in $1 of the earliest sed, gsed, or
# perl word (the separator before it, or 0 at the start). Callers keep $1
# short: `%%` scans quadratically.
_HOOK_SHELL_EDIT_CUT=0
_hook_shell_edit_word_start() {
  local _sep_word _sep_head
  _HOOK_SHELL_EDIT_CUT=${#1}
  for _sep_word in sed gsed perl; do
    case "$1" in
      "$_sep_word"[[:space:]]*)
        _HOOK_SHELL_EDIT_CUT=0
        return 0
        ;;
    esac
    _sep_head="${1%%[[:space:]/\;\&\|\(]"$_sep_word"[[:space:]]*}"
    [ "${#_sep_head}" -ge "$_HOOK_SHELL_EDIT_CUT" ] || _HOOK_SHELL_EDIT_CUT=${#_sep_head}
  done
}

_hook_shell_edit_prefilter() {
  case "$1" in
    sed[[:space:]]* | gsed[[:space:]]* | perl[[:space:]]* | \
      *[[:space:]/\;\&\|\(]sed[[:space:]]* | *[[:space:]/\;\&\|\(]gsed[[:space:]]* | \
      *[[:space:]/\;\&\|\(]perl[[:space:]]*)
      if _hook_shell_edit_in_place_option "$1"; then
        [ "${#1}" -le "$_HOOK_SHELL_EDIT_ORDER_MAX" ] || return 0
        _hook_shell_edit_word_start "$1"
        _hook_shell_edit_in_place_option "${1:_HOOK_SHELL_EDIT_CUT}" && return 0
      fi
      ;;
  esac
  # A site launcher can have a name that doesn't contain "python". The
  # detector checks the exact basename only after this cheap substring test.
  if [[ $1 == *python* || (-n ${AGENTGUARD_EXTRA_PYTHON:-} && $1 == *"$AGENTGUARD_EXTRA_PYTHON"*) ]]; then
    case "$1" in
      *open\(* | *open\ \(* | *.write_text* | *.write_bytes*) return 0 ;;
    esac
  fi
  return 1
}

# Edit-time lint is on unless AGENTGUARD_POST_EDIT_LINT is set to a false
# value. It costs a lint run per edit, so hosts where that latency matters can
# turn it off; the commit gate still lints every file either way. Like the
# churn knobs, it is read from the hook's environment (the agent launcher), not
# from an agent tool shell, which cannot reach hook processes. Builtin only,
# so callers check it before loading anything.
_hook_edit_lint_enabled() {
  ! _hook_flag_disabled "${AGENTGUARD_POST_EDIT_LINT:-}"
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
  # `hm` reminds of a wish once, so it has to know whether the agent sees that
  # reminder at the end of a turn. Empty: this Stop is not the one to ask.
  local -x HIVE_MEMORY_STOP_REACHES_AGENT=''
  ! _hook_hm_available || _hook_hm_stop_reach HIVE_MEMORY_STOP_REACHES_AGENT
  _hook_hm_event stop
}

# --- Telemetry ---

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

# The record writer lives in hook-record.sh, sourced only by the EXIT trap
# when telemetry is enabled (see its header). Defined where the writer used to
# be, so a crash while this file loads leaves the trap exactly as unable to
# write a record as before. Called once, in the record subshell, so the file's
# definitions win, as they did when they lived here.
_HOOK_RECORD_LOADED=''
_hook_load_record() {
  _hook_load_module _HOOK_RECORD_LOADED hook-record.sh _HOOK_RECORD_MODULE_READY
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
    GROK_SESSION_ID CLAUDE_CODE_CURRENT_SESSION_ID CLAUDE_CODE_SESSION_ID \
    MUSE_SESSION_ID AI_AGENT AGENT AGENTGUARD_SESSION_ID AGENTGUARD_PROCESS_DETECT; do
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

# Store how the user repairs this installation in the variable named by $1:
# the line their configuration manager wrote, or a generic text. The launchers,
# the registered commands, and the OpenCode adapter read the same file.
_hook_repair_hint() {
  local _repair_hint='' _repair_file="${HOME:-}/.config/agentguard/repair-hint"
  if [ -f "$_repair_file" ]; then
    { IFS= read -r -n 300 _repair_hint <"$_repair_file"; } 2>/dev/null || :
    _repair_hint=${_repair_hint//[[:cntrl:]]/}
  fi
  printf -v "$1" '%s' "${_repair_hint:-Reinstall or update AgentGuard from your own terminal.}"
}

# Succeed when extension file $1 should be sourced. No file means no such
# extension. In a guard, one that is there but empty or unreadable blocks the call:
# its policy would otherwise be lost without a word. Extensions are usually
# links into a Git checkout, and Git replaces a file by deleting it and writing
# it again, so give a target that is missing or still empty a moment to appear.
_hook_extension_present() {
  local waits=0 hint
  if [ -z "$_HOOK_FAIL_CLOSED" ]; then
    [ -f "$1" ]
    return
  fi
  while [ ! -s "$1" ]; do
    [ -e "$1" ] || [ -L "$1" ] || return 1
    [ "$waits" -lt 20 ] || break
    waits=$((waits + 1))
    sleep 0.05
  done
  [ -f "$1" ] && [ -r "$1" ] && [ -s "$1" ] && return 0
  _hook_repair_hint hint
  _hook_block "AgentGuard could not start its extension $1 (broken link, unreadable or empty file), so this call was refused. $hint"
  return 1
}

# Sources the `<hook>-<agent>` extension for the detected agent name.
# Auto-discovers by appending the agent name to the hook's own filename
# (e.g., agent-hook-pre-bash-grok), so any agent identity can have one.
_hook_source_agent() {
  local agent_file _source_agent_name
  _hook_agent_name _source_agent_name
  agent_file="${_HOOK_SELF:-$0}-$_source_agent_name"
  # "agent" is the fallback name and won't match a real file, so
  # the -f check below handles the no-match case cleanly.
  if _hook_extension_present "$agent_file"; then
    _hook_source_extension "$agent_file"
  fi
}

# Sources the -work variant from the same directory as the running hook.
# Uses _HOOK_SELF (set by each base hook before sourcing helpers) so the
# lookup works regardless of how the hook was invoked (PATH, absolute, etc).
_hook_source_work() {
  local work_file="${_HOOK_SELF:-$0}-work"
  if _hook_extension_present "$work_file"; then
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
  # An extension's own EXIT trap would replace the one that shows the reason of
  # a refusal and confirms an allowed call.
  [ -z "$_HOOK_FAIL_CLOSED" ] || trap _hook_exit EXIT
  # A guard notices an extension that Bash cannot parse by its error message.
  # Where that is not captured, such as on Bash 3.2, ask Bash.
  if [ "$_hook_extension_status" -ne 0 ] && [ -n "$_HOOK_FAIL_CLOSED" ] && [ -z "$_HOOK_STDERR_FILE" ] &&
    ! "$BASH" -n "$_hook_extension_file" 2>/dev/null; then
    _hook_block "AgentGuard cannot read its extension $_hook_extension_file (not valid Bash), so this call was refused."
  fi
  _hook_phase "$_hook_extension_prev"
  return "$_hook_extension_status"
}

# Sources all extensions in order: agent-specific, then environment-specific.
# Single call point enforces ordering and is easy to extend with new axes.
_hook_source_extensions() {
  _hook_source_agent
  _hook_source_work
}

# Whether this hook runs for a subagent that starts. Grok's own spelling comes
# alone when a payload lacks the Claude-compatible name.
_hook_starts_subagent() {
  case "$_HOOK_INPUT_EVENT" in SubagentStart | subagent_start) return 0 ;; *) return 1 ;; esac
}

# Prints the response event name, or stores it in the variable named by $1
# (no `$(...)` fork on the per-call path).
_hook_event_name() {
  # Basename without the fork: hook paths never carry a trailing slash, which
  # is the only input where ${var##*/} and basename(1) disagree.
  local _event_hook_name="${_HOOK_SELF:-$0}" _event_name
  _event_hook_name="${_event_hook_name##*/}"
  case "$_event_hook_name" in
    agent-hook-session-start*)
      # Grok starts a subagent with the same hook, and drops a reply that names
      # another event.
      _event_name="SessionStart"
      ! _hook_starts_subagent || _event_name="SubagentStart"
      ;;
    agent-hook-playbooks*) _event_name="SessionStart" ;;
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

# Store in the variable named by $1 where this session's context waits for
# agent-hook-context, without the part's suffix. Fails for every host but Grok.
# The path must match that program's.
_hook_pending_context() {
  local _pending_agent
  _hook_agent_name _pending_agent
  [ "$_pending_agent" = grok ] || return 1
  case "${AGENTGUARD_SESSION_ID:-}" in .*) return 1 ;; esac
  _hook_session_key_safe "${AGENTGUARD_SESSION_ID:-}" || return 1
  local _pending_state="${HOME:-}/.local/state"
  case "${XDG_STATE_HOME:-}" in /*) _pending_state="$XDG_STATE_HOME" ;; esac
  printf -v "$1" '%s' "$_pending_state/agentguard/pending-context/$AGENTGUARD_SESSION_ID"
}

# Drop the parts "$@" (start, prompt) of this session's context that no tool call
# picked up. `hm` counted their memory as seen, so call this before it is asked
# for more: it then sends that memory again.
_hook_drop_pending_context() {
  local pending part
  # A subagent's start has nothing to do with what waits for its parent.
  ! _hook_starts_subagent || return 0
  _hook_pending_context pending || return 0
  for part in "$@"; do
    [ -e "$pending.$part" ] || continue
    rm -f "$pending.$part" 2>/dev/null
    _hook_hm_mark_dirty
    [ "$part" != prompt ] || _hook_hm_reminder_unseen
    [ "$part" != start ] ||
      rm -f "$_HOOK_STATE_DIR/hm-session-start-context-emitted" 2>/dev/null
  done
}

# Grok reads no context from SessionStart and UserPromptSubmit. Leave it for
# agent-hook-context, which returns it after the session's next tool call. Fails
# when this response is to carry the context itself.
_hook_defer_context() {
  local pending file days="${AGENTGUARD_STATE_PRUNE_DAYS:-30}"
  case "${_HOOK_SELF##*/}" in
    agent-hook-session-start* | agent-hook-prompt-submit*) ;;
    *) return 1 ;;
  esac
  # A subagent's start does carry it.
  ! _hook_starts_subagent || return 1
  _hook_pending_context pending || return 1
  case "${_HOOK_SELF##*/}" in
    agent-hook-session-start*) file="$pending.start" ;;
    *) file="$pending.prompt" ;;
  esac
  [ -n "$_HOOK_CTX" ] || return 1
  if [ "$file" = "$pending.start" ] && [ -d "${pending%/*}" ]; then
    # A session that was killed leaves its files behind.
    case "$days" in
      '' | *[!0-9]* | 0*) ;;
      *) find "${pending%/*}" -type f -mtime +"$days" -exec rm -f {} + 2>/dev/null ;;
    esac
  fi
  if ! (
    umask 077
    mkdir -p "${pending%/*}" &&
      printf '%s' "$_HOOK_CTX" | jq -nc --rawfile ctx /dev/stdin '$ctx' >"$file.$$" &&
      mv -f "$file.$$" "$file"
  ) 2>/dev/null; then
    rm -f "$file.$$" 2>/dev/null
    _hook_hm_mark_dirty
    # Grok does not read what this answer holds, so its marker stays.
    _HOOK_HM_REMINDER_OPEN=''
    _hook_telemetry_note _HOOK_TELEMETRY_WARNINGS \
      "Context dropped: ${pending%/*} cannot be written"
    return 1
  fi
}

# Print the response that carries _HOOK_CTX, for event $1 in shape $2 (`strict`,
# `quiet`, or `legacy`; see _hook_finish).
_hook_context_answer() {
  # `--rawfile`, not -R: see _hook_telemetry_exit.
  printf '%s' "$_HOOK_CTX" | jq -nc --rawfile ctx /dev/stdin --arg hook_event_name "$1" --arg shape "$2" '
    {hookSpecificOutput: {hookEventName: $hook_event_name, additionalContext: $ctx}}
    | if $shape == "quiet" then {suppressOutput: true} + .
      elif $shape == "legacy" then {context: $ctx} + . else . end'
}

# The same for a hook after a call. Its time limit can end it at any moment, and
# then the host has to get all or nothing. Returns what `jq` returned.
_hook_answer_whole() {
  local answer status=0
  answer=$(_hook_context_answer "$1" "$2") || status=$?
  [ -n "$answer" ] || return "$status"
  _HOOK_ANSWERED=1
  # A host that has closed the pipe must not end this shell, as it did not when
  # `jq` wrote there.
  trap '' PIPE
  printf '%s\n' "$answer" 2>/dev/null || status=141
  trap - PIPE
  return "$status"
}

# Emits one JSON response and exits. Must be the last call in every hook.
# Emits legacy "context" for Claude plus the additionalContext that other hosts
# and the OpenCode adapter read.
# Strict agents (Codex, Muse) use per-event hookSpecificOutput schemas with
# no legacy fields. Only Codex requests suppressOutput; Muse managed hooks
# emit additionalContext alone, and Muse has no documented suppressOutput
# contract, so Muse output stays minimal.
_hook_finish() {
  local _finish_agent_name
  if [ -n "$_HOOK_HM_START_DUE" ]; then
    _HOOK_HM_START_DUE=''
    _hook_hm_session_start
    _HOOK_HM_START_OWED=''
  fi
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

  if [ -z "$_HOOK_BLOCKED" ] && _hook_defer_context; then
    # Kept for a later answer, so nothing is lost if this hook is stopped now.
    _HOOK_UNFINISHED=''
    printf '{}\n'
  elif [ -n "$_HOOK_CTX" ]; then
    # Strict agents get hookSpecificOutput only; others also the legacy
    # `context`. Successful context-injection hooks are intentionally quiet:
    # Codex still receives additionalContext, but the transcript does not get
    # a repetitive "hook context" status block after every prompt.
    local hook_event_name shape=legacy
    _hook_strict_output_agent && shape=strict
    _hook_event_name hook_event_name
    if [ "$shape" = strict ] && [ -z "$_HOOK_BLOCKED" ]; then
      _hook_agent_name _finish_agent_name
      if [ "$_finish_agent_name" = "codex" ] && _hook_codex_supports_suppress_output "$hook_event_name"; then
        shape=quiet
      fi
    fi
    if [ -n "${_HOOK_LIMIT_AFTER:-}" ]; then
      _hook_answer_whole "$hook_event_name" "$shape"
    else
      _hook_context_answer "$hook_event_name" "$shape"
    fi
  elif [ -n "${_HOOK_LIMIT_AFTER:-}" ]; then
    _HOOK_ANSWERED=1
    printf '{}\n'
  else
    # Nothing in front of this one: when the host has closed the pipe, it ends a
    # guard, and the exit trap refuses because of the status before it.
    printf '{}\n'
  fi
  # Status of the branch's last command: the jq (or printf) that wrote stdout.
  local emit_status=$?
  if [ -n "$_HOOK_BLOCKED" ] || [ "$emit_status" -ne 0 ]; then
    _hook_hm_undelivered
  fi
  [ -z "$_HOOK_HM_REMINDER_OPEN" ] || [ "$emit_status" -ne 0 ] || _hook_hm_reminder_seen
  _HOOK_UNFINISHED=''
  if [ -n "${_HOOK_LIMIT_AFTER:-}" ] && [ -n "$_HOOK_LIMIT_FD" ] && [ -n "$_HOOK_ANSWERED" ]; then
    _hook_limit_tell answered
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
