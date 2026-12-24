#!/usr/bin/env bash
# guard-limit.sh — a time limit for a whole guard.
#
# Most agents run the call when its guard takes longer than the time that they
# give it: 600 seconds for pre-bash and 10 for the other guards, as registered
# in share/agentguard/integrations. So a guard that is stuck, in a program that
# hangs or in one slow step, has to refuse before that. The limits inside the
# guards (AGENTGUARD_CLASSIFY_TIMEOUT) stop long loops earlier.
#
# A second process waits. It reads from a pipe that this guard holds open, so it
# ends with the guard, whatever ends that, and starts no program while it waits.
# It is no child of the guard: an extension's `wait` would wait for it.
#
# Sourced first, so that the time counts from the guard's start.

_HOOK_LIMIT_START=$SECONDS
_HOOK_LIMIT_FD=''
_HOOK_LIMIT_STDERR=''
_HOOK_LIMIT_SECONDS=''

# Refuse the call unless this guard ends within $1 seconds of its start. A later
# call replaces the limit. AGENTGUARD_GUARD_TIMEOUT, whole seconds up to 99, can
# only lower it. Bash before 4.1 has no named descriptors, so there is no limit
# there.
_hook_limit_time() {
  local seconds="$1" left
  ((BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 1))) || return 0
  case "${AGENTGUARD_GUARD_TIMEOUT:-}" in
    [1-9] | [1-9][0-9]) [ "$AGENTGUARD_GUARD_TIMEOUT" -ge "$seconds" ] || seconds="$AGENTGUARD_GUARD_TIMEOUT" ;;
  esac
  _HOOK_LIMIT_SECONDS="$seconds"
  left=$((seconds - (SECONDS - _HOOK_LIMIT_START)))
  [ "$left" -ge 1 ] || left=1
  if [ -n "$_HOOK_LIMIT_FD" ]; then
    _hook_limit_tell "$left"
    return 0
  fi
  # The step that the limit interrupts can have its error output redirected, so
  # keep the agent's. _hook_capture_stderr closes this copy once it has its own.
  exec {_HOOK_LIMIT_STDERR}>&2
  trap _hook_limit_reached USR2
  exec {_HOOK_LIMIT_FD}> >(_hook_limit_wait "$left" "$$" <&0 &)
}

# Take the limit away. Closing the pipe is not enough: a program that this guard
# left running can hold it open as well.
_hook_limit_end() {
  [ -n "$_HOOK_LIMIT_FD" ] || return 0
  _hook_limit_tell end
  exec {_HOOK_LIMIT_FD}>&-
  _HOOK_LIMIT_FD=''
}

# Send $1 to the process that waits. It may be gone, if something stopped it, and
# then the write must not end the guard.
_hook_limit_tell() {
  trap '' PIPE
  printf '%s\n' "$1" >&"$_HOOK_LIMIT_FD"
  trap - PIPE
} 2>/dev/null

# The second process: wait $1 seconds, or what the guard says later, for the end
# of guard $2, then stop it.
_hook_limit_wait() {
  local left="$1" guard="$2" next status signal=USR2 i rest=5
  local -a pids=()
  # Nothing here may keep the agent waiting for the end of its pipes.
  exec >/dev/null 2>&1 {_HOOK_LIMIT_STDERR}>&-
  while :; do
    IFS= read -r -t "$left" next
    status=$?
    [ "$status" -eq 0 ] || break
    [ "$next" != end ] || return 0
    left="$next"
  done
  # Another process can have the number of a guard that is gone.
  [ "$status" -gt 128 ] && _hook_limit_is_guard "$guard" || return 0

  # Bash runs the trap only once the command in front of it has ended, so end
  # that as well. A program that writes gets a moment to do it cleanly. The list
  # comes first: the children of a process that ends get another parent.
  _hook_limit_children "$guard"
  # Bash cannot trap a signal that was ignored or blocked when it started. This
  # process has inherited that from the guard. Such a guard has to go before its
  # commands: it would take the failure of a stopped one for an answer.
  if (kill -USR2 "$BASHPID"); then signal=KILL; fi
  kill -"$signal" "$guard"
  if [ "${#pids[@]}" -gt 0 ]; then
    kill -TERM "${pids[@]}"
    for i in 1 2 3 4 5; do
      kill -0 "${pids[@]}" || break
      sleep 0.1
    done
    # One that was cleaning up can have started another. None may stay, also
    # when the guard has ended: it could hold the agent's pipes open.
    _hook_limit_children "${pids[@]}"
    kill -KILL "${pids[@]}"
  fi
  # A guard that still does not answer is stopped, and its registered command,
  # which takes only the guard's own word for an allowed call, refuses.
  [ "$_HOOK_LIMIT_SECONDS" -lt 60 ] || rest=40
  for ((i = 0; i < rest; i++)); do
    kill -0 "$guard" || return 0
    sleep 0.1
  done
  kill -KILL "$guard"
}

# Whether process $1 is still a guard.
_hook_limit_is_guard() {
  local line=''
  if [ -r "/proc/$1/cmdline" ]; then
    # The arguments end with a NUL each.
    while IFS= read -r -d '' next; do line+=" $next"; done <"/proc/$1/cmdline"
  else
    line=$(ps -o args= -p "$1")
  fi
  [[ "$line" == *agent-hook-pre-* ]]
}

# Append every process below the given ones to the caller's `pids`. One list of
# all processes serves for that: a program for each process would take seconds
# when there are many, and that time is not there.
_hook_limit_children() {
  local pid parent file line
  local -a next=("$@")
  local -A below=()
  # Without a limit of its own, a `ps` that hangs would take this one away.
  while read -r -t 1 pid parent; do
    [[ "$parent" != *[!0-9]* && -n "$parent" ]] && below[$parent]+=" $pid"
  done < <(ps -A -o pid= -o ppid=)
  # Small Linux images have no `ps`, or one without these options. Reading the
  # files here takes four times as long, so that comes second.
  if [ "${#below[@]}" -eq 0 ]; then
    for file in /proc/[0-9]*/stat; do
      line='' # A process can have ended since the list of files was made.
      IFS= read -r -d '' line <"$file"
      # PID (NAME) STATE PARENT ...; the name can hold anything.
      [[ "$line" == *') '* ]] || continue
      pid="${line%% *}"
      line="${line##*') '}"
      line="${line#* }"
      below[${line%% *}]+=" $pid"
    done
  fi
  while [ "${#next[@]}" -gt 0 ]; do
    parent="${next[0]}"
    next=("${next[@]:1}")
    # shellcheck disable=SC2086 # one word for each process
    for pid in ${below[$parent]:-}; do
      pids+=("$pid")
      next+=("$pid")
    done
    unset "below[$parent]"
  done
}

_hook_limit_reached() {
  # At its end a guard has its verdict, but no agent has seen it yet. The second
  # process stops a guard that hangs there.
  [ -z "${_HOOK_EXITING:-}" ] || return 0
  exec 2>&"${_HOOK_STDERR_FD:-$_HOOK_LIMIT_STDERR}"
  declare -F _hook_exit _hook_block >/dev/null || _agentguard_cannot_start 'it took too long'
  local advice='if that fails too, tell the user: a program that the checks use may hang'
  case "${_HOOK_SELF##*/}" in
    agent-hook-pre-bash*) advice='if that fails too, split it into smaller commands, or write a long text or script to a file and use the file' ;;
  esac
  # An extension can have replaced this one.
  trap _hook_exit EXIT
  _hook_block "AgentGuard could not check this call within $_HOOK_LIMIT_SECONDS seconds, so it did not run. Try it again; $advice."
  _HOOK_REASON_SEEN=1
  exit 2
}
