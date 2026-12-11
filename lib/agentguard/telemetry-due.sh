# shellcheck shell=bash
# telemetry-due.sh — when the next automatic telemetry maintenance pass runs.
#
# `<root>/sessions/.maintain.due` holds one epoch second: the time the next
# automatic pass is due. agent-hook-telemetry sources this file only when a
# payload looks like a session start or a turn end, and asks
# _agentguard_telemetry_due before it forks the background job. On Bash 5 the
# answer costs a few builtins and no fork, so a turn end that is not due costs
# almost nothing. The maintenance pass (telemetry-store.sh) reads and writes
# the same file, so one file decides for both. Sourcing defines functions
# and constants only.

# An automatic pass runs at most this often (seconds).
_AGENTGUARD_TELEMETRY_DUE_INTERVAL=3600
# A due time further ahead than this means the clock stepped back (or the
# file was copied from elsewhere); treat it as due rather than waiting.
_AGENTGUARD_TELEMETRY_DUE_SLACK=7200

# Store the current epoch second into the variable named by $1. Bash 5's
# EPOCHSECONDS costs no fork; the version check matters because Bash before
# 5 imports an exported EPOCHSECONDS as a plain, frozen string. Plain glob
# tests, not `=~`, which would compile a regex on every turn end. With
# $2 = nofork, fail instead of forking `date` (the hook's foreground path).
_agentguard_telemetry_epoch() {
  if ((BASH_VERSINFO[0] >= 5)); then
    case "${EPOCHSECONDS:-}" in
      '' | 0* | *[!0-9]*) ;;
      *)
        printf -v "$1" '%s' "$EPOCHSECONDS"
        return 0
        ;;
    esac
  fi
  [ "${2:-}" != nofork ] || return 1
  local _epoch_now
  _epoch_now=$(date +%s 2>/dev/null) || return 1
  case "$_epoch_now" in '' | *[!0-9]*) return 1 ;; esac
  printf -v "$1" '%s' "$_epoch_now"
}

# Whether an automatic pass for root $1 is due (status 0) or not (1). With
# $2 = nofork (the hook), only builtins run; on Bash before 5 (no
# EPOCHSECONDS) it answers due and lets the background job decide. A sessions
# directory that is missing, a symlink, or not this user's is never due:
# maintenance refuses such a store anyway, so forking for it is waste. Due
# also when the due file is missing, unreadable, malformed, in the past, or
# further ahead than the slack. A due path that is not a regular file (a
# FIFO would block the read) is not due; `agentguard-telemetry prune`
# reports it.
_agentguard_telemetry_due() {
  local _due_dir="$1/sessions" _due='' _due_now
  [ -d "$_due_dir" ] && [ ! -L "$_due_dir" ] && [ -O "$_due_dir" ] || return 1
  if [ -e "$_due_dir/.maintain.due" ] || [ -L "$_due_dir/.maintain.due" ]; then
    [ -f "$_due_dir/.maintain.due" ] && [ ! -L "$_due_dir/.maintain.due" ] || return 1
  else
    return 0
  fi
  _agentguard_telemetry_epoch _due_now "${2:-}" || return 0
  # The group's redirect also hides a failed open (a redirect on `read`
  # itself applies after the open has already failed and printed).
  { IFS= read -r _due <"$_due_dir/.maintain.due"; } 2>/dev/null
  # A leading zero is malformed (shell arithmetic would read it as octal);
  # more than 12 digits could overflow it.
  case "$_due" in '' | 0* | *[!0-9]* | ?????????????*) return 0 ;; esac
  [ "$_due_now" -lt "$_due" ] || return 0
  [ $((_due - _due_now)) -le "$_AGENTGUARD_TELEMETRY_DUE_SLACK" ] || return 0
  return 1
}

# Record that the next automatic pass for root $1 is due $2 seconds from now
# (temp file, then rename, so a reader never sees a partial value). $3 is the
# caller's own pid for the temp name: Bash 3.2 has no BASHPID, and $$ in a
# background subshell names the hook, whose pid may already be reused.
# Callers have already checked the due path is absent or a regular file.
_agentguard_telemetry_due_write() {
  local _due_dir="$1/sessions" _due_now _due_tmp
  _agentguard_telemetry_epoch _due_now || return 1
  _due_tmp="$_due_dir/.maintain.due.${3:-${BASHPID:-$$}}.tmp"
  { printf '%s\n' "$((_due_now + $2))" >"$_due_tmp" &&
    mv -f -- "$_due_tmp" "$_due_dir/.maintain.due"; } 2>/dev/null || {
      rm -f -- "$_due_tmp" 2>/dev/null
      return 1
    }
}

# Whether automatic maintenance is enabled. AGENTGUARD_TELEMETRY_AUTO_MAINTAIN
# set to a false value stops the hooks from starting background passes (the
# test suites do this so passes never race their fixtures); manual
# `agentguard-telemetry prune` still works.
_agentguard_telemetry_auto_maintain() {
  case "${AGENTGUARD_TELEMETRY_AUTO_MAINTAIN:-1}" in
    0 | false | FALSE | no | NO | off | OFF) return 1 ;;
    *) return 0 ;;
  esac
}
