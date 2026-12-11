# shellcheck shell=bash
# telemetry.sh — durable per-session audit records for AgentGuard hooks.
#
# Storage contract (schema `agentguard.telemetry.v1`, documented in
# docs/telemetry.md):
#
#   <root>/sessions/<agent>/<session-key>/<epoch-us>-<pid>-<hook>.json
#
# Each file holds exactly one compact JSON record. One file per hook
# invocation (rather than one shared JSONL log) is deliberate: hosts run
# matching hooks in parallel, and a large record (a PostToolUse payload with
# full command output) can be split across several write(2) calls, so
# concurrent appends to one log could interleave. Writing a private temp file
# and renaming it into place is atomic on every supported platform and needs no
# lock. Filenames start with a fixed-width microsecond timestamp, so a plain
# lexical glob is chronological and `cat <session>/*.json` is valid JSONL.
#
# The root is durable user state, not runtime state: XDG_RUNTIME_DIR is wiped
# at logout, which would destroy the audit trail. The XDG Base Directory spec
# names XDG_STATE_HOME (default ~/.local/state) as the home for "actions
# history (logs, history, ...)", which is exactly this data.
#
# This file has no dependency on hook-helpers.sh so the read-side CLI can source
# it without paying for hook session resolution. Sourcing defines functions
# only; it changes no shell options or traps.

_AGENTGUARD_TELEMETRY_SCHEMA='agentguard.telemetry.v1'

# Whether telemetry recording is enabled. Opt-out rather than opt-in: the
# audit trail is only useful if it already exists when someone needs it.
_agentguard_telemetry_enabled() {
  case "${AGENTGUARD_TELEMETRY:-1}" in
    0 | false | FALSE | no | NO | off | OFF) return 1 ;;
    *) return 0 ;;
  esac
}

# Primary telemetry root. Only absolute overrides are honored: hook processes
# run from arbitrary working directories, so a relative path would scatter one
# session's records across projects. Prints the root, or stores it in the
# variable named by $1 (the hook exit path calls this on every hook).
# shellcheck disable=SC2120 # hook-helpers.sh passes the output variable name.
_agentguard_telemetry_root() {
  local _resolved_telemetry_root
  case "${AGENTGUARD_TELEMETRY_DIR:-}" in
    /*) _resolved_telemetry_root="${AGENTGUARD_TELEMETRY_DIR%/}" ;;
    *)
      case "${XDG_STATE_HOME:-}" in
        /*) _resolved_telemetry_root="${XDG_STATE_HOME%/}/agentguard/telemetry" ;;
        *)
          # Same reason as the override: a relative HOME would scatter
          # records (and the secrets they hold) into whatever directory a
          # hook runs in.
          case "${HOME:-}" in
            /*) _resolved_telemetry_root="$HOME/.local/state/agentguard/telemetry" ;;
            *)
              # A failed capture still assigned empty; so does the stored form.
              [ -z "${1:-}" ] || printf -v "$1" '%s' ''
              return 1
              ;;
          esac
          ;;
      esac
      ;;
  esac
  if [ -n "${1:-}" ]; then
    # Match the `$(...)` capture of the printed form, newline strip included.
    while [[ "$_resolved_telemetry_root" == *$'\n' ]]; do
      _resolved_telemetry_root="${_resolved_telemetry_root%$'\n'}"
    done
    printf -v "$1" '%s' "$_resolved_telemetry_root"
  else
    printf '%s\n' "$_resolved_telemetry_root"
  fi
}

# Every root a reader should search, primary first, without duplicates. Some
# runtimes scrub XDG_* from hook environments while an interactive shell keeps
# it, so hooks and the CLI can disagree about the primary root; readers merge
# the plausible tiers instead of silently missing sessions. An explicit
# absolute override is exclusive: it is how tests and sandboxes isolate
# themselves, and `prune` must never reach past it into the real state home.
_agentguard_telemetry_roots() {
  local candidate seen=''
  case "${AGENTGUARD_TELEMETRY_DIR:-}" in
    /*)
      printf '%s\n' "${AGENTGUARD_TELEMETRY_DIR%/}"
      return 0
      ;;
  esac
  for candidate in \
    "$(_agentguard_telemetry_root 2>/dev/null)" \
    "${XDG_STATE_HOME:+${XDG_STATE_HOME%/}/agentguard/telemetry}" \
    "${HOME:+$HOME/.local/state/agentguard/telemetry}"; do
    case "$candidate" in
      /*) ;;
      *) continue ;;
    esac
    case "
$seen
" in
      *"
$candidate
"*) continue ;;
    esac
    seen="$seen
$candidate"
    printf '%s\n' "$candidate"
  done
}

# Store the current time in microseconds since the epoch into the variable
# named by $1. Bash 5's EPOCHREALTIME needs no fork, which matters because
# every hook calls this twice; its decimal separator follows LC_NUMERIC, hence
# the `[.,]`. Older shells fall back to whole seconds, which keeps filenames
# fixed-width and sortable, but records within one second then order by pid
# rather than by time.
_agentguard_telemetry_now_us() {
  local now="${EPOCHREALTIME:-}" seconds
  if [[ "$now" =~ ^([0-9]+)[.,]([0-9]{6})$ ]]; then
    printf -v "$1" '%s%s' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
    return 0
  fi
  seconds=$(date +%s 2>/dev/null) || seconds=0
  printf -v "$1" '%s000000' "$seconds"
}

# Store the non-negative integer knob named by $2 into the variable named by
# $1, or default $3 when it is unset or invalid. Invalid values fall back
# rather than disabling a bound by accident; more than 15 digits could
# overflow shell arithmetic, and `10#` keeps a leading zero decimal instead
# of octal. No subshell: the hook writer reads two knobs on every exit.
_agentguard_telemetry_knob() {
  local _knob_value="${!2:-}"
  case "$_knob_value" in
    '' | *[!0-9]* | ????????????????*) _knob_value="$3" ;;
  esac
  printf -v "$1" '%s' "$((10#$_knob_value))"
}
