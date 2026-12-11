# shellcheck shell=bash
# hook-timeout.sh — external timeout guard for slow hook subprocesses.
#
# hook-helpers.sh sources this file on first use through _hook_load_timeout
# (its _hook_timeout_prefix is a stub that loads it and calls again). Only
# rare paths need a timeout (a Hive Memory call, the Claude session-end
# namer), and Bash parses a whole file on source, so other hook calls skip it.
# Requires hook-helpers.sh. Sourcing defines functions and constants only.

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

# Last line: the whole file was read (see _hook_load_module).
_HOOK_TIMEOUT_MODULE_READY=1
