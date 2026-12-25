#!/usr/bin/env bash
# guard-limit.sh — a time limit for a whole guard, or for a hook after a call.
#
# Most agents run the call when its guard takes longer than the time that they
# give it: 600 seconds for pre-bash and 10 for the other guards, as registered
# in share/agentguard/integrations. So a guard that is stuck, in a program that
# hangs or in one slow step, has to refuse before that. The limits inside the
# guards (AGENTGUARD_CLASSIFY_TIMEOUT) stop long loops earlier.
#
# A second process waits. It reads from a pipe that this guard holds open, so it
# ends with the guard, whatever ends that, and starts no program while it waits
# (after a call, without /proc, `ps` twice a second).
# It is no child of the guard: an extension's `wait` would wait for it.
#
# After a call there is nothing to refuse. A hook that is stuck there
# (`agent-hook-post-*`) hands over what it has found so far, says that it did not
# finish, and lets the agent go on. Not every agent ends such a hook itself, and
# one that does sends a signal that Bash ignores inside a slow expansion.
#
# A guard sources this first, so that the time counts from its start. A hook after
# a call does so after hook-helpers.sh; what hangs in there is left to the agent.

_HOOK_LIMIT_START=$SECONDS
_HOOK_LIMIT_FD=''
_HOOK_LIMIT_STDERR=''
_HOOK_LIMIT_SECONDS=''
_HOOK_LIMIT_OUT=''
_HOOK_LIMIT_PASSED_ON='' # Set when the second process passes the answer on.
# What is missing when the limit ends a hook after a call, for its message. An
# extension that starts steps of its own there can name them.
_HOOK_LIMIT_MISSING=''
_HOOK_LIMIT_AFTER=''
_HOOK_LIMIT_PS_HANGS=''

# End this hook after a call $1 seconds after its start. AGENTGUARD_POST_HOOK_TIMEOUT
# replaces that; 0 is no limit. $2 is `lint` for a hook that lints: a budget for
# that which the user has set gets its time.
_hook_limit_after() {
  local seconds="$1" lint="${AGENTGUARD_POST_EDIT_LINT_TIMEOUT:-}" own="${AGENTGUARD_POST_HOOK_TIMEOUT:-}"
  local digits='^[0123456789]{1,5}$' # A range can hold more than these.
  # The same numbers as in hook-edit-lint.sh. 10# because of leading zeros.
  if [[ "$own" =~ $digits ]]; then
    seconds=$((10#$own))
  elif [[ "${2:-}" = lint && "$lint" =~ $digits ]]; then
    lint=$((10#$lint))
    if [ "$lint" -eq 0 ]; then
      seconds=0
    elif [ "$((lint + 15))" -gt "$seconds" ]; then
      seconds=$((lint + 15))
    fi
  fi
  [ "$seconds" -gt 0 ] || return 0
  _HOOK_LIMIT_AFTER=1
  _hook_limit_time "$seconds"
}

# Refuse the call unless this guard ends within $1 seconds of its start. A later
# call replaces the limit. AGENTGUARD_GUARD_TIMEOUT, whole seconds up to 99, can
# only lower it. Bash before 4.1 has no named descriptors, so there is no limit
# there.
_hook_limit_time() {
  local seconds="$1" left
  ((BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 1))) || return 0
  [ -n "$_HOOK_LIMIT_AFTER" ] || case "${AGENTGUARD_GUARD_TIMEOUT:-}" in
    [1-9] | [1-9][0-9]) [ "$AGENTGUARD_GUARD_TIMEOUT" -ge "$seconds" ] || seconds="$AGENTGUARD_GUARD_TIMEOUT" ;;
  esac
  _HOOK_LIMIT_SECONDS="$seconds"
  left=$((seconds - (SECONDS - _HOOK_LIMIT_START)))
  [ "$left" -ge 1 ] || left=1
  if [ -n "$_HOOK_LIMIT_FD" ]; then
    _hook_limit_tell "$left"
    return 0
  fi
  if [ -n "$_HOOK_LIMIT_AFTER" ]; then
    # Such a hook can leave a program running, which would inherit a copy of the
    # agent's output and keep the agent waiting. So only the second process,
    # which starts with that output, has one.
    trap _hook_limit_reached_after USR2
  else
    # The step that the limit interrupts can have its error output redirected, so
    # keep the agent's. _hook_capture_stderr closes this copy once it has its own.
    exec {_HOOK_LIMIT_STDERR}>&2
    trap _hook_limit_reached USR2
  fi
  exec {_HOOK_LIMIT_FD}> >(_hook_limit_wait "$left" "$$" <&0 &)
  # Bash takes the first free number from 10 on. An extension of a hook after a
  # call can use that itself, as it could before there was a limit. In POSIX mode
  # a redirection that fails ends the shell for `:` and `exec`, hence `true` and
  # `command`.
  if [ -n "$_HOOK_LIMIT_AFTER" ] && ! { true >&250; } 2>/dev/null &&
    { command exec 250>&"$_HOOK_LIMIT_FD"; } 2>/dev/null; then
    exec {_HOOK_LIMIT_FD}>&-
    _HOOK_LIMIT_FD=250
  fi
}

# Take the limit away. Closing the pipe is not enough: a program that this guard
# left running can hold it open as well.
_hook_limit_end() {
  [ -n "$_HOOK_LIMIT_FD" ] || return 0
  _hook_limit_tell end
  [ -z "$_HOOK_LIMIT_PASSED_ON" ] || _hook_limit_passed_on
  exec {_HOOK_LIMIT_FD}>&-
  _HOOK_LIMIT_FD=''
}

# Wait, two seconds at most, until the second process has passed the answer on:
# an agent may read only what is there when the hook ends. It reads no more then,
# so a write fails.
_hook_limit_passed_on() {
  local i
  trap '' PIPE
  for ((i = 0; i < 40; i++)); do
    printf 'end\n' >&"$_HOOK_LIMIT_FD" || break
    sleep 0.05
  done
  trap - PIPE
} 2>/dev/null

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
  local left="$1" guard="$2" next status signal=USR2 i rest=5 end note='' ticks pause last
  local -a pids=()
  # An agent that gives up can signal the whole process group, but Bash does not
  # answer within a slow step. Then this process is still needed, as it is when
  # nobody reads any more what it passes on.
  trap '' TERM HUP INT PIPE
  # Nothing here may keep the agent waiting for the end of its pipes. The copy
  # for a hook after a call is closed once the hook has answered or is gone.
  if [ -n "$_HOOK_LIMIT_AFTER" ]; then
    # Without an output, there is nobody to tell.
    exec 2>/dev/null
    { command exec {_HOOK_LIMIT_OUT}>&1; } || _HOOK_LIMIT_OUT=''
    exec >/dev/null
  else
    exec >/dev/null 2>&1 {_HOOK_LIMIT_STDERR}>&-
  fi
  end=$((SECONDS + left)) ticks=$((left * 2)) pause="$left"
  [ -z "$_HOOK_LIMIT_AFTER" ] || pause=0.5
  last=$SECONDS
  while :; do
    # A job that a hook has left running can hold the pipe open after its end, so
    # look for the hook itself twice a second.
    IFS= read -r -t "$pause" next
    status=$?
    # A computer that slept, or a stopped group: the hook has not worked either.
    [ "$((SECONDS - last))" -lt 3 ] || end=$((end + SECONDS - last))
    last=$SECONDS
    if [ "$status" -gt 128 ] && [ -n "$_HOOK_LIMIT_AFTER" ]; then
      ! _hook_limit_is_gone "$guard" || return 0
      # SECONDS is up to one too high for the time since `end` was set.
      ticks=$((ticks - 1))
      [ "$ticks" -le 0 ] || [ "$SECONDS" -gt "$end" ] || continue
    fi
    [ "$status" -eq 0 ] || break
    case "$next" in
      end) return 0 ;;
      # Where to say that a hook after a call was stopped. No new limit.
      note\ *) note="${next#note }" ;;
      # The agent has what the hook had to say. The hook can still get stuck.
      answered) _hook_limit_answered ;;
      *)
        left="$next"
        end=$((SECONDS + left)) ticks=$((left * 2))
        [ -n "$_HOOK_LIMIT_AFTER" ] || pause="$left"
        ;;
    esac
  done
  # Another process can have the number of a guard that is gone. After a call,
  # this process has seen it half a second ago.
  [ "$status" -gt 128 ] || return 0
  [ -n "$_HOOK_LIMIT_AFTER" ] || _hook_limit_is_guard "$guard" || return 0

  # Bash runs the trap only once the command in front of it has ended, so end
  # that as well. A program that writes gets a moment to do it cleanly. The list
  # comes first: the children of a process that ends get another parent.
  _hook_limit_children "$guard"
  # Bash cannot trap a signal that was ignored or blocked when it started. This
  # process has inherited that from the guard. Such a guard has to go before its
  # commands: it would take the failure of a stopped one for an answer.
  # With an EXIT trap around, Bash looks at the signal only after the `kill`.
  if (
    kill -USR2 "$BASHPID"
    :
  ); then signal=KILL; fi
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
  if [ -n "$_HOOK_LIMIT_AFTER" ]; then
    rest=0
    if [ "$signal" = USR2 ] && _hook_limit_pass_on; then
      _hook_limit_leave_note "$note"
      return 0
    fi
  fi
  # A guard that still does not answer is stopped, and its registered command,
  # which takes only the guard's own word for an allowed call, refuses.
  [ "$_HOOK_LIMIT_SECONDS" -lt 60 ] || [ -n "$_HOOK_LIMIT_AFTER" ] || rest=40
  for ((i = 0; i < rest; i++)); do
    ! _hook_limit_is_gone "$guard" || break
    sleep 0.1
  done
  if [ "$i" -ge "$rest" ] && ! _hook_limit_is_gone "$guard"; then
    # Its last words can have started a program that hangs as well.
    pids=()
    [ -z "$_HOOK_LIMIT_AFTER" ] || _hook_limit_children "$guard"
    kill -KILL "$guard" ${pids[@]+"${pids[@]}"}
  fi
  _hook_limit_leave_note "$note"
}

# In the second process: a hook after a call could not say itself that it was
# stopped, so leave file $1, and the next one says it. Nothing is missing when
# the agent had the answer already.
_hook_limit_leave_note() {
  [ -n "$_HOOK_LIMIT_OUT" ] && [ -n "$1" ] && _hook_mkstate "${1%/*}" || return 0
  set -C # Never write through a link.
  : >"$1"
}

# In the second process: the agent has the answer of a hook after a call.
_hook_limit_answered() {
  [ -z "$_HOOK_LIMIT_OUT" ] || exec {_HOOK_LIMIT_OUT}>&-
  _HOOK_LIMIT_OUT=''
}

# For a hook after a call that knows its session: say what the one before it could
# not say, and tell the second process where to leave the same about this one.
_hook_limit_note() {
  local note="${_HOOK_STATE_DIR:-}/stopped-after-call"
  [ -n "$_HOOK_LIMIT_FD" ] && [[ "$note" == /*/* && "$note" != *$'\n'* ]] || return 0
  # Without -f, only one of two hooks at the same time succeeds, and says it.
  if [ -f "$note" ] && rm -- "$note" 2>/dev/null; then
    _hook_warn "AgentGuard's work after an earlier call did not finish in time and was stopped without a message. That call itself was done. Lint findings, warnings about its output, and reminders can be missing."
  fi
  _hook_limit_tell "note $note"
}

# Pass on what a hook after a call says once its time is over: its own output can
# be redirected in the step that was interrupted. Succeeds when the hook is done,
# and fails when it does not answer. The time for each line, and for the steps
# around this, has to fit between the limit and the time that the agents give.
_hook_limit_pass_on() {
  local line status wait=2.5
  [ "$_HOOK_LIMIT_SECONDS" -lt 100 ] || wait=6
  while :; do
    IFS= read -r -t "$wait" line
    status=$?
    # Without a line: the pipe has ended with the hook, or the time is over.
    [ "$status" -eq 0 ] || break
    case "$line" in
      end) return 0 ;;
      answered) _hook_limit_answered ;;
      *) [ -z "$_HOOK_LIMIT_OUT" ] || printf '%s\n' "$line" >&"$_HOOK_LIMIT_OUT" ;;
    esac
  done
  [ "$status" -le 128 ]
}

# Whether process $1 has ended. An agent may collect it only after it has read
# the output to its end, which this process keeps open; until then `kill -0`
# succeeds.
_hook_limit_is_gone() {
  local state='' status
  kill -0 "$1" || return 0
  if [ -r "/proc/$1/stat" ]; then
    IFS= read -r -d '' state <"/proc/$1/stat"
    state="${state##*') '}"
  elif [ -z "$_HOOK_LIMIT_PS_HANGS" ]; then
    # A `ps` that hangs must not take the limit away, nor be started again.
    IFS= read -r -t 1 state < <(_hook_limit_ps -o stat= -p "$1")
    status=$?
    [ "$status" -le 128 ] || _HOOK_LIMIT_PS_HANGS=1
  fi
  [[ "$state" == Z* ]]
}

# Run `ps` without the agent's output, which one that hangs would keep open.
_hook_limit_ps() {
  [ -z "$_HOOK_LIMIT_OUT" ] || exec {_HOOK_LIMIT_OUT}>&-
  exec ps "$@"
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
  [[ "$line" == *agent-hook-pre-* || "$line" == *agent-hook-post-* ]]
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
  done < <(_hook_limit_ps -A -o pid= -o ppid=)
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

# The same for a hook after a call: give the agent what there is.
_hook_limit_reached_after() {
  # The answer is out. A hook that hangs after that is stopped.
  [ -z "${_HOOK_EXITING:-}${_HOOK_ANSWERED:-}" ] || return 0
  exec 1>&"$_HOOK_LIMIT_FD" 2>/dev/null
  _HOOK_LIMIT_PASSED_ON=1
  declare -F _hook_warn _hook_finish >/dev/null || {
    printf '{}\n'
    exit 0
  }
  _hook_telemetry_note _HOOK_TELEMETRY_TIMEOUTS hook
  _hook_warn "AgentGuard's work after this call did not finish within $_HOOK_LIMIT_SECONDS seconds and was stopped. The call itself is done. ${_HOOK_LIMIT_MISSING:-Lint findings, warnings about its output, and reminders can be missing.}"
  _hook_finish
}
