#!/usr/bin/env bash
# runners.sh — programs that only run another command, named by the user.
#
# AgentGuard knows the common ones, such as `timeout` and `xargs`. A site can
# have its own, and a guard that does not know one sees its name instead of the
# command behind it. They are listed in ~/.config/agentguard/runners, one per
# line, each followed by those of its options that take a separate value:
#
#   # comment
#   limit-job --timeout --memory
#
# The command starts at the first word that is no option, or after `--`. An
# entry can only make guards see more: the runner's own call is still judged.
#
# Shared by the guards of shell commands and the command classifier. Each loads
# the list once, at its start: a subshell that asks for it then has it already.

declare -gA _AGENTGUARD_RUNNERS=()

_agentguard_load_runners() {
  local file="${HOME:-}/.config/agentguard/runners" content='' name options
  [ -r "$file" ] && [ -f "$file" ] || return 0
  # Up to the first NUL or 16384 characters, whatever the size of the file: a
  # guard that runs out of time does not stop a call in every harness.
  IFS= read -r -d '' -n 16384 content <"$file" || :
  while read -r name options || [ -n "$name" ]; do
    name="${name%$'\r'}"
    [[ "$name" =~ ^[A-Za-z0-9_][A-Za-z0-9._+-]*$ ]] || continue
    options="${options%$'\r'}"
    _AGENTGUARD_RUNNERS["$name"]=" ${options//$'\t'/ } "
  done <<<"$content"
}

# Whether $1, a command word with or without its folder, is a listed runner.
# Sets _AGENTGUARD_RUNNER_VALUES to its options that take a value.
_agentguard_is_runner() {
  [ "${#_AGENTGUARD_RUNNERS[@]}" -gt 0 ] || return 1
  local name="$1"
  [[ "$name" =~ ^.*/ ]] && name="${name:${#BASH_REMATCH[0]}}"
  [ -n "$name" ] && [ -n "${_AGENTGUARD_RUNNERS["$name"]+x}" ] || return 1
  _AGENTGUARD_RUNNER_VALUES="${_AGENTGUARD_RUNNERS["$name"]}"
}

_agentguard_load_runners
