# shellcheck shell=bash
# Search guard: the policy behind bin/agent-hook-pre-search. It is universal
# and enforces nothing itself: search tools differ per agent, so agent-specific
# extensions (agent-hook-pre-search-<agent>) carry the policy. Payload handling
# fails open: this is a quality guard, not a security boundary, and an
# uninspectable payload must never break a tool call. An AgentGuard internal
# error still blocks, like every guard hook (see _hook_exit), because it means
# the policy did not run at all.
#
# Sourced by its launcher in bin/, which picked the directory this file runs
# from (_HOOK_BIN_DIR) and defined _agentguard_cannot_start. The file ends the
# process itself: returning to the launcher refuses the call.

# shellcheck source=hook-helpers.sh
source "$_HOOK_BIN_DIR/../lib/agentguard/hook-helpers.sh" ||
  _agentguard_cannot_start 'cannot load AgentGuard hook helpers'

# Populate _HOOK_INPUT for extensions; ignore failure (fail open).
_hook_read_input || true

_hook_source_extensions
_hook_finish
