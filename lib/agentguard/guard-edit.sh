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

_pre_edit_code_file() {
  local fp="$1" base
  # Strip one trailing slash first so `${fp##*/}` matches `basename`
  # (`.env/` → `.env`, not empty).
  base="${fp%/}"
  base="${base##*/}"
  case "$base" in
    AGENTS.md | CLAUDE.md | GEMINI.md | \
      Makefile | Dockerfile | Containerfile | Rakefile | Gemfile | Brewfile | justfile | Justfile)
      return 0
      ;;
  esac
  case "$fp" in
    */.config/agent-rules/*.md)
      return 0
      ;;
  esac
  # Keep this list as a cheap hook-side reminder trigger. Agent rule loading
  # owns the exact fragment set; the pre-edit hook only decides whether an edit
  # is likely to need the global/code/language policy reminder.
  case "$fp" in
    *.c | *.cc | *.cpp | *.cxx | *.h | *.hh | *.hpp | *.hxx | \
      *.m | *.mm | *.rs | *.go | *.zig | *.java | *.kt | *.kts | *.scala | \
      *.js | *.jsx | *.ts | *.tsx | *.mjs | *.cjs | *.vue | *.svelte | \
      *.py | *.rb | *.php | *.lua | *.vim | *.el | *.ex | *.exs | *.erl | *.hrl | \
      *.sh | *.bash | *.zsh | *.fish | *.ps1 | *.awk | *.pl | *.pm | \
      *.sql | *.tf | *.nix | *.yaml | *.yml | *.toml | *.jsonnet)
      return 0
      ;;
  esac
  return 1
}

_pre_edit_comment_reminder() {
  local fp reminder
  reminder="Code edit: apply AGENTS.md > Design Principles, Engineering Workflow, Code Style, and any loaded language-specific rule fragments before editing. Keep ownership clear, scope tight, and use small code/test/review/fix cycles. Add comments for why: invariants, tradeoffs, edge cases, and cross-system assumptions; avoid comments that restate obvious code."
  while IFS= read -r fp; do
    [ -n "$fp" ] || continue
    _pre_edit_code_file "$fp" || continue
    # This is deliberately a reminder, not a lint. The durable rule text lives
    # in the agent-agnostic AGENTS.md. Emit it once per user prompt so it stays
    # near the first code edit without becoming repetitive hook noise during a
    # multi-file refactor.
    _hook_once_per_prompt "code-edit-reminder" || return 0
    # _hook_remind handles both human-visible stderr and model-visible hook
    # context, so callers do not need to duplicate those channels.
    _hook_remind "$reminder"
    return 0
  done <<<"$AGENTGUARD_EDIT_FILES"
}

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
# Broad guidance should reinforce allowed code edits, not consume the
# once-per-prompt marker on an edit that another guard already blocked.
[ -z "$_HOOK_BLOCKED" ] && _pre_edit_comment_reminder
_hook_finish
