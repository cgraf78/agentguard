# shellcheck shell=bash
# Search guard: the policy behind bin/agent-hook-pre-search. It is universal
# and enforces nothing itself: search tools differ per agent, so agent-specific
# extensions (agent-hook-pre-search-<agent>) carry the policy, and they allow a
# payload that they do not recognize. One that is missing or not JSON blocks,
# like every AgentGuard internal error (see _hook_exit), because then the policy
# did not run at all.
#
# Sourced by its launcher in bin/, which picked the directory this file runs
# from (_HOOK_BIN_DIR) and defined _agentguard_cannot_start. The file ends the
# process itself: returning to the launcher refuses the call.

# The library caches the payload here; an inherited value is not this call's.
unset _HOOK_INPUT
# shellcheck source=guard-limit.sh
source "$_HOOK_BIN_DIR/../lib/agentguard/guard-limit.sh" ||
  _agentguard_cannot_start 'cannot load guard-limit.sh'
# Agents give this guard 10 seconds.
_hook_limit_time 8
# shellcheck source=hook-helpers.sh
source "$_HOOK_BIN_DIR/../lib/agentguard/hook-helpers.sh" ||
  _agentguard_cannot_start 'cannot load AgentGuard hook helpers'

# Populate _HOOK_INPUT for extensions. _hook_exit refuses what is unusable.
if _hook_read_input && ! printf '%s' "$_HOOK_INPUT" | jq empty >/dev/null 2>&1; then
  # shellcheck disable=SC2034 # Read by _hook_exit.
  _HOOK_INPUT_INVALID=1
fi

_hook_source_extensions
_hook_finish
