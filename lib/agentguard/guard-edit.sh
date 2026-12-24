# shellcheck shell=bash
# Edit guard: the policy behind bin/agent-hook-pre-edit.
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

_hook_parse_edit_files
if _hook_edit_paths_cut; then
  _hook_block "This edit is too large to check: the host cut its patch or path before the hook saw every file name. Use smaller patches or a shorter path."
fi
[ -z "$AGENTGUARD_EDIT_FILES" ] && [ -z "$_HOOK_BLOCKED" ] && exit 0

# Edit churn guard: counts each file's edits in the last
# AGENTGUARD_EDIT_CHURN_WINDOW_MIN minutes (see _hook_edit_churn_scan). The
# bypass is a session marker file (see agentguard-churn-bypass) or the
# launch-time env var. A tool-shell `export` cannot reach hook processes, so
# the remediation names the command, not the variable.
if ! _hook_edit_churn_bypassed; then
  _churn_now='' _churn_min=30 _churn_span='' _churn_warn=5 _churn_block=10
  while IFS= read -r _fp; do
    [ -n "$_fp" ] || continue
    _churn_file=$(_hook_edit_churn_file "$_fp")
    [ -f "$_churn_file" ] || continue
    # Read the clock and knobs once, and only once some counter exists: on
    # Bash before 4.2 the clock is a date(1) fork. No clock, no verdict.
    if [ -z "$_churn_now" ]; then
      _hook_now _churn_now || break
      _hook_edit_churn_window _churn_min
      _hook_edit_churn_span _churn_span "$_churn_min"
      _hook_edit_churn_thresholds _churn_warn _churn_block
    fi
    _hook_edit_churn_scan "$_churn_file" "$_churn_now" "$((_churn_min * 60))"
    _count=$_HOOK_EDIT_CHURN_COUNT
    # Display basename matches `basename` for trailing-slash paths.
    _fp_base="${_fp%/}"
    _fp_base="${_fp_base##*/}"
    if [ "$_count" -ge "$_churn_block" ]; then
      _hook_block "'$_fp_base' has been edited $_count times in the last $_churn_span. Step back and rethink the approach, or run \`agentguard-churn-bypass on\` for a deliberate edit pass."
    elif [ "$_count" -ge "$_churn_warn" ]; then
      _hook_warn "'$_fp_base' has been edited $_count times in the last $_churn_span. Consider whether you're making progress; run \`agentguard-churn-bypass on\` for a deliberate edit pass."
    fi
  done <<<"$AGENTGUARD_EDIT_FILES"
fi

# Block edits to secrets files — credentials, keys, and env files must not be
# modified by an agent without explicit human review.
_secrets_file_pattern() {
  local fp="$1" base
  # Strip one trailing slash first so `${fp##*/}` matches `basename`
  # (`.env/` → `.env`, not empty) — a secrets path must not bypass
  # the block on a trailing slash.
  base="${fp%/}"
  base="${base##*/}"
  # Match on filename alone
  case "$base" in
    .env | .env.* | *.env | \
      id_rsa | id_dsa | id_ecdsa | id_ed25519 | \
      id_rsa.pub | id_dsa.pub | id_ecdsa.pub | id_ed25519.pub | \
      *.pem | *.p12 | *.pfx | *.p8 | *.key | *.keystore | *.jks | \
      credentials | credentials.json | credentials.yaml | credentials.yml | \
      secrets | secrets.json | secrets.yaml | secrets.yml | secrets.toml | \
      .netrc | .pgpass | .npmrc | .pypirc)
      return 0
      ;;
  esac
  # Match on path suffix for directory-qualified names
  case "$fp" in
    */.aws/credentials | */.ssh/config | */.ssh/id_* | */.ssh/authorized_keys | */.ssh/known_hosts)
      return 0
      ;;
  esac
  return 1
}

while IFS= read -r _fp; do
  [ -n "$_fp" ] || continue
  if _secrets_file_pattern "$_fp"; then
    _hook_block "Editing '$_fp' is not allowed — secrets and credential files must be modified manually."
  fi
done <<<"$AGENTGUARD_EDIT_FILES"

_hook_source_extensions
_hook_finish
