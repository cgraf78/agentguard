# shellcheck shell=bash
# hook-timeout.sh — time budgets for slow hook work: the external timeout
# guard, opt-in host-signal traps, and the phase rename for a run that hit
# its budget.
#
# hook-helpers.sh sources this file on first use through _hook_load_timeout
# (its _hook_timeout_prefix, _hook_trap_signals, and _hook_phase_rename are
# stubs that load it and call again). Only some paths need these (a Hive
# Memory call, post-edit's lint budget and signal traps, the Claude
# session-end namer), and Bash parses a whole file on source, so other hook
# calls skip it.
# Requires hook-helpers.sh. Sourcing defines functions and constants only.

# Inline `bash -c` script backing _hook_timeout_prefix's fallback when
# neither a GNU-compatible `timeout` nor `gtimeout` is on PATH. That includes
# stock macOS (no coreutils) and BusyBox: BusyBox reports a timed-out child as
# status 143 instead of GNU's 124, so callers cannot distinguish the timeout
# from an independently SIGTERM-terminated command. Takes an optional
# `-k GRACE` (seconds from TERM to KILL, default 0.1), then the budget in
# seconds, then the guarded command. A one-shot sleep measures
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
  # Optional `-k GRACE`, as GNU timeout: seconds between TERM and KILL.
  grace=0.1
  if [ "$1" = -k ]; then
    grace="$2"
    shift 2
  fi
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
    # Unlike GNU timeout -k, the full grace elapses even when the group has
    # already exited; only the timeout path pays it.
    sleep "$grace" || true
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
  run_target() {
    [ "$monitor_was_on" -eq 1 ] || set +m
    exec "$@"
  }
  set +m
  set -m
  # On macOS, Bash can report that a child could not set its process group
  # although its parent already had. It prints that before the redirections of
  # the child apply, and callers read stderr as output of the command. Silence
  # only the two launches, and give the command the real stderr through
  # FD 9, so a FD 9 of the caller does not reach the command.
  {
    (run_target "$@" 2>&9 9>&-) &
    target_pid=$!
  } 9>&2 2>/dev/null || true
  # Without a stderr to duplicate, Bash skips the block above.
  if [ -z "$target_pid" ]; then
    (run_target "$@") &
    target_pid=$!
  fi
  target_pgid=$target_pid
  wrapper_pid=$$

  {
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
  } 2>/dev/null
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
  # The command is done, so the timer has nothing left to say. Stopping it
  # can kill its sleep first, and it then reports that as a timer failure.
  trap "" USR1 USR2
  stop_watchdog
  trap - EXIT HUP INT QUIT TERM USR1 USR2

  [ "$timed_out" -eq 0 ] || exit 124
  [ "$timer_failed" -eq 0 ] || exit 125
  exit "$target_status"
'

# Adopt the session's cached timeout backend (written by _hook_timeout_prefix
# after a probe) when it was probed under the current PATH. Builtins only. A
# missing, foreign, or half-written file is ignored and the caller probes.
_hook_timeout_cached_backend() {
  local file="${_HOOK_STATE_DIR:-}/timeout-backend" backend='' cached_path=''
  [ -n "${_HOOK_STATE_DIR:-}" ] && [ -f "$file" ] && [ ! -L "$file" ] || return 0
  { IFS= read -r backend && IFS= read -r cached_path; } <"$file" 2>/dev/null || return 0
  [ "$cached_path" = "${PATH:-}" ] || return 0
  case "$backend" in
    gnu | gtimeout | portable)
      _HOOK_TIMEOUT_BACKEND="$backend"
      _HOOK_TIMEOUT_BACKEND_PATH="$cached_path"
      ;;
  esac
}

# Best-effort external timeout guard for a slow subprocess, general-purpose
# (not Hive Memory-specific). Sets the _HOOK_TIMEOUT_PREFIX array to prepend
# to the guarded command, preferring a GNU-compatible `timeout`/`gtimeout`
# binary and falling back to the portable bash implementation above so every
# platform exposes the same status-124 timeout contract (137 from GNU timeout
# when a grace's KILL was needed). An optional second
# argument is a grace in seconds between TERM and KILL (GNU `-k`), for
# commands such as linters that should get to clean up (lock files, temp
# state) before they are killed; without it GNU timeout only sends TERM and
# the portable script waits 0.1 s before KILL.
_hook_timeout_prefix() {
  local seconds="$1" grace="${2:-}" timeout_help=''
  local duration_re='^([0-9]+([.][0-9]*)?|[.][0-9]+)$'
  local -a kill_after=()

  # Own the duration grammar before selecting a backend so GNU extensions do
  # not behave differently from stock macOS or BusyBox. The status-only prefix
  # ignores every appended target argument and therefore cannot execute it.
  if [[ ! "$seconds" =~ $duration_re ]] || { [ -n "$grace" ] && [[ ! "$grace" =~ $duration_re ]]; }; then
    _HOOK_TIMEOUT_PREFIX=(bash -c 'exit 125' _)
    return 0
  fi
  [ -z "$grace" ] || kill_after=(-k "$grace")

  # Backend probing shells out (`timeout --help`); the answer depends only on
  # PATH, so cache it per process and re-probe only when PATH changes. Hook
  # processes are short-lived and post-edit's lint budget asks on every edit,
  # so the answer is also kept per session in the hook state dir, read with
  # builtins: only a session's first ask (or a new PATH) pays the probe.
  [ "${_HOOK_TIMEOUT_BACKEND_PATH:-}" = "${PATH:-}" ] || _hook_timeout_cached_backend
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
    # The session dir may not exist yet this early in a session's first hook.
    if [ -n "${_HOOK_STATE_DIR:-}" ] && { [ -d "$_HOOK_STATE_DIR" ] || _hook_mkstate "$_HOOK_STATE_DIR"; }; then
      _hook_write_atomic "$_HOOK_STATE_DIR/timeout-backend" "$_HOOK_TIMEOUT_BACKEND"$'\n'"${PATH:-}" || true
    fi
  fi

  case "$_HOOK_TIMEOUT_BACKEND" in
    gnu) _HOOK_TIMEOUT_PREFIX=(timeout ${kill_after[@]+"${kill_after[@]}"} "$seconds") ;;
    gtimeout) _HOOK_TIMEOUT_PREFIX=(gtimeout ${kill_after[@]+"${kill_after[@]}"} "$seconds") ;;
    *) _HOOK_TIMEOUT_PREFIX=(bash -c "$_HOOK_PORTABLE_TIMEOUT_SCRIPT" _ ${kill_after[@]+"${kill_after[@]}"} "$seconds") ;;
  esac
}

# Handler behind _hook_trap_signals: remember the signal ($1) and exit with
# its conventional status ($2), so the exit trap records the hook as killed.
# A signal during the exit trap is ignored so it cannot replace a verdict
# already decided.
_hook_signal() {
  [ -z "$_HOOK_EXITING" ] || return 0
  _HOOK_SIGNAL="$1"
  exit "$2"
}

# Opt-in TERM/INT/HUP traps for a hook whose host timeout matters. Without
# them Bash still runs the EXIT trap on a fatal signal, at once, but with `$?`
# left at the last command's status, so a hook the host killed at its timeout
# is recorded `ok` (and post-edit's 60 s records were). With them, the record
# says `killed` and carries the signal; the price is that Bash runs a trap
# only once the current foreground command returns, so the hook should wait
# on its long children with an interruptible `wait` or bound them in time.
# That is why this is opt-in: the Stop hook relies on the immediate EXIT trap
# to settle the turn (_hook_stop_arm).
_hook_trap_signals() {
  trap '_hook_signal TERM 143' TERM
  trap '_hook_signal INT 130' INT
  trap '_hook_signal HUP 129' HUP
}

# Rename the open phase to $1: the time since it opened is charged to the new
# name. A step that learns its outcome only at the end (a lint run that hit
# its budget) can record that outcome as its own phase.
_hook_phase_rename() {
  [[ -n "$_HOOK_PHASES_ON" && -n "$_HOOK_PHASE_NAME" ]] || return 0
  _HOOK_PHASE_NAME="$1"
}

# Last line: the whole file was read (see _hook_load_module).
_HOOK_TIMEOUT_MODULE_READY=1
