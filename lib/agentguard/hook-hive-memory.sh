# shellcheck shell=bash
# hook-hive-memory.sh — Hive Memory exchange and delivery tracking for hooks.
#
# hook-helpers.sh sources this file on first use through _hook_load_hive_memory
# (its entry points there are stubs that load it and call again). Bash parses
# a whole file on source, and most hook calls never talk to `hm`: guard hooks
# never do, and tool and Stop hooks only once Hive Memory is available. Only
# session-start, prompt-submit, and compact always load it, because their
# adapters keep session state even without `hm`. Keeping this out of
# hook-helpers.sh spares the other calls the parse.
# Requires hook-helpers.sh. Sourcing defines functions and constants only.

_hook_hm_project_hint_is_home() {
  local hint="${1%/}" home="${HOME:-}"
  home="${home%/}"
  [ -n "$home" ] && [ "$hint" = "$home" ]
}

_hook_hm_project_hint() {
  _hook_hm_read_input
  if [ -n "${_HOOK_INPUT+x}" ]; then
    local hint
    hint=$(printf '%s' "$_HOOK_INPUT" | jq -r '
      [
        .tool_input.file_path?,
        .tool_input.path?,
        .tool_input.cwd?,
        .toolInput.file_path?,
        .toolInput.path?,
        .toolInput.cwd?,
        .cwd?,
        .workspaceRoot?,
        .workspace.current_dir?,
        .project_dir?
      ] | map(select(type == "string" and . != "")) | .[0] // empty
    ' 2>/dev/null)
    [ -n "$hint" ] && {
      _hook_hm_project_hint_is_home "$hint" && return 0
      printf '%s\n' "$hint"
      return 0
    }
  fi
  local cwd
  cwd=$(pwd) || return 0
  _hook_hm_project_hint_is_home "$cwd" && return 0
  printf '%s\n' "$cwd"
}

_hook_hm_apply_response() {
  local response="$1"
  local warning action kind body

  # Most answers have nothing to say, and then two `jq` would only find that out
  # after every tool call. `hm` prints each field on a line of its own. A line
  # break within a text is written as `\n`, and deeper fields are indented more,
  # so these two lines are the fields themselves. A name that comes twice goes to
  # `jq`, which takes the last one or reads a second object. So does every other
  # format.
  if [[ "$response" == '{'* &&
    "$response" == *$'\n  "actions": [],\n'* && "$response" == *$'\n  "warnings": [],\n'* &&
    "$response" != *'"actions"'*'"actions"'* && "$response" != *'"warnings"'*'"warnings"'* ]]; then
    return 0
  fi

  while IFS= read -r warning; do
    [ -n "$warning" ] || continue
    _hook_warn "Hive Memory: $warning"
  done < <(printf '%s' "$response" | jq -r '.warnings[]? // empty' 2>/dev/null)

  while IFS= read -r action; do
    [ -n "$action" ] || continue
    kind=$(printf '%s' "$action" | jq -r '.kind // empty' 2>/dev/null)
    body=$(printf '%s' "$action" | jq -r '.body // empty' 2>/dev/null)
    [ -n "$body" ] || continue
    case "$kind" in
      inject_context)
        _HOOK_HM_CONTEXT_EMITTED=1
        if [ -n "$_HOOK_HM_TRACKED" ]; then
          # Remember exactly where the memory context lands so _hook_finish
          # can drop it again if the final output would exceed the host limit.
          _HOOK_HM_CTX_PREFIX="$_HOOK_CTX"
          _HOOK_HM_CTX_BODY="$body"
        fi
        _hook_context "$body"
        ;;
      remind)
        _hook_remind "$body"
        ;;
      *)
        _hook_warn "Hive Memory returned unknown hook action: $kind"
        ;;
    esac
  done < <(printf '%s' "$response" | jq -c '.actions[]?' 2>/dev/null)
}

_hook_hm_warn_once() {
  local key="$1" message="$2"
  # Hook failures should be visible, but not repeated after every tool call in
  # a long-lived session if a sync mount or config is temporarily unavailable.
  _hook_once_per_session "hm-warn-$key" && _hook_warn "$message"
}

# Run `hm hook <event> [args...]` and apply its response; the body of
# _hook_hm_event once Hive Memory is known to be available.
_hook_hm_exchange() {
  local event="$1"
  shift
  local project="" err rc project_infer=1 last ends
  local -a hm_args
  _hook_hm_read_input
  err=$(mktemp "${TMPDIR:-/tmp}/hm-hook.XXXXXX") || return 0

  # Keep hook scripts policy-light: they pass event facts, and `hm` resolves
  # agent identity, project/store affinity, context freshness, and refresh
  # coalescing from config and hook state.
  hm_args=(hook "$event")
  case "$event" in
    stop | tool-complete | context-reset)
      # Intentionally omit project context for these events. `session-start`
      # and `prompt-submit` are the project-aware context boundaries;
      # `tool-complete` only reports status, and passing a project hint here
      # forces `hm` through VCS discovery after every tool call.
      project_infer=0
      ;;
    *)
      project=$(_hook_hm_project_hint)
      if [ -n "$project" ]; then
        hm_args+=(--project "$project")
      else
        project_infer=0
      fi
      ;;
  esac
  hm_args+=(--json "$@")

  # `hm`'s canonical store for a given alias can be a network-backed mount
  # (e.g. an rclone/cloud-synced Google Drive path) with no latency bound of
  # its own. Guard the call with a short external timeout so a slow or
  # unreachable store degrades to "skip memory context this turn" well
  # inside the hook runner's own timeout budget, instead of risking the
  # whole hook process getting killed later and its output discarded.
  _hook_timeout_prefix "${AGENTGUARD_HIVE_MEMORY_TIMEOUT:-2}"

  local -x HIVE_MEMORY_REMINDER_LOST=''
  case "$event" in
    prompt-submit | stop) _hook_hm_reminder_begin ;;
  esac

  # Only tracked calls have delivery arguments.
  [ "${#_HOOK_HM_DELIVERY_ARGS[@]}" -eq 0 ] || _HOOK_HM_EXCHANGE_OPEN=1
  _hook_hm_run "$err" "$project_infer" "$project" "${hm_args[@]}" \
    ${_HOOK_HM_DELIVERY_ARGS[@]+"${_HOOK_HM_DELIVERY_ARGS[@]}"}
  rc=$?
  if [ "$rc" -eq 126 ] && [ "$event" = prompt-submit ]; then
    # Systems limit the size of an argument (Linux: 128 KiB each; macOS: 1 MiB
    # for all), and `hm` takes the prompt, the last one here, only that way.
    # 126: `hm` could not be started, so try again with both ends of the prompt.
    last=$((${#hm_args[@]} - 1))
    ends=$(_hook_hm_text_ends "${hm_args[last]}" 2>/dev/null)
    if [ -n "$ends" ]; then
      hm_args[last]="$ends"
      _hook_hm_run "$err" "$project_infer" "$project" "${hm_args[@]}" \
        ${_HOOK_HM_DELIVERY_ARGS[@]+"${_HOOK_HM_DELIVERY_ARGS[@]}"}
      rc=$?
    fi
  fi
  if [ "$rc" -eq 2 ] && [ "${#_HOOK_HM_DELIVERY_ARGS[@]}" -gt 0 ]; then
    # `hm` exits 2 only for command-line usage errors, so an installed `hm`
    # older than delivery tracking rejects the optional flags this way. Run
    # the untracked command it understands instead of losing memory context.
    _hook_hm_note_once "untracked" "Hive Memory predates delivery tracking; using untracked hooks"
    _HOOK_HM_DELIVERY_ARGS=()
    _HOOK_HM_TRACKED=''
    _HOOK_HM_EXCHANGE_OPEN=''
    _hook_hm_run "$err" "$project_infer" "$project" "${hm_args[@]}"
    rc=$?
  fi
  # Delivery arguments belong to this one event.
  _HOOK_HM_DELIVERY_ARGS=()
  _HOOK_HM_LAST_RC=$rc
  # The audit record's hm_exit: set only once `hm` really ran, so 125 from
  # the availability gate above is never mistaken for an hm failure.
  _HOOK_HM_RAN_RC=$rc
  # A tracked call can fail after `hm` recorded its output as delivered (the
  # timeout guard killing it, for example), and the output is discarded here:
  # leave a reset pending so the next prompt re-sends.
  [ "$rc" -eq 0 ] || [ -z "$_HOOK_HM_TRACKED" ] || _hook_hm_mark_dirty
  # Not for an extension's own question in between, which has no reminder.
  case "$event" in
    prompt-submit | stop) _hook_hm_reminder_received "$rc" ;;
  esac
  [ "$rc" -eq 0 ] || _HOOK_HM_EXCHANGE_OPEN=''
  if [ "$rc" -ne 0 ] && [ -n "$_HOOK_HM_QUIET" ]; then
    # Hooks whose response cannot carry context (PreCompact) report on stderr
    # and telemetry only, under their own once-keys, so they never use up the
    # once-per-session warnings a later prompt would show the model.
    if [ "$rc" -eq 2 ]; then
      _hook_hm_note_once "untracked-$event" "Hive Memory predates $event; context loss will be retried"
    else
      _hook_hm_note_once "failed-$event" "Hive Memory $event failed with status $rc"
    fi
    rm -f "$err"
    return 0
  fi
  if [ "$rc" -ne 0 ]; then
    if [ "$rc" -eq 124 ]; then
      _hook_hm_warn_once "timeout" "Hive Memory hook timed out after ${AGENTGUARD_HIVE_MEMORY_TIMEOUT:-2}s — skipping memory context this turn"
    elif [ -s "$err" ]; then
      _hook_hm_warn_once "failed" "Hive Memory hook failed: $(tr '\n' ' ' <"$err")"
    else
      _hook_hm_warn_once "failed" "Hive Memory hook failed with status $rc"
    fi
    rm -f "$err"
    return 0
  fi
  rm -f "$err"

  rc=0
  _hook_hm_apply_response "$_HOOK_HM_RESPONSE" || rc=$?
  _HOOK_HM_EXCHANGE_OPEN=''
  return "$rc"
}

# Print the beginning and the end of text $1, or nothing when it is short enough
# to be no problem as an argument. `hm` searches for the first words that say
# something, and people write what matters before or after what they paste.
_hook_hm_text_ends() {
  # Bytes, but characters on Android: at most 4 bytes each, so 2 * 16000 of
  # them stay below 128 KiB there too.
  local LC_ALL=C size=16000 whole="$1" newline=$'\n' head tail skip
  [ "${#whole}" -gt $((2 * size)) ] || return 0
  # `hm` does not search for a text with a secret in it. A cut can hide the
  # secret from `hm`, which would then save a part of it as search words.
  { _hook_load_record && _hook_telemetry_redact whole; } || return 0
  [ "${#whole}" -gt $((2 * size)) ] || {
    printf '%s' "$whole"
    return 0
  }
  # Whole lines, so that `password:` keeps its value, or else whole words. A
  # part of a word could be a wrong search word, or end inside a character.
  head="${whole:0:size}" tail="${whole:${#whole}-size}"
  case "$head" in
    *"$newline"*) head="${head%"$newline"*}" ;;
    *' '*) head="${head% *}" ;;
    *) head='' ;;
  esac
  # Not `${tail#*...}`: Bash takes seconds for it when the first match is far.
  case "$tail" in
    *"$newline"*) skip="${tail%%"$newline"*}" ;;
    *) skip="${tail%% *}" ;;
  esac
  # The dots stand for the gap; `hm` does not take them for a word.
  printf '%s\n...\n%s' "$head" "${tail:${#skip}+1}"
}

# Run one `hm` command with the hook environment and the timeout prefix from
# _hook_timeout_prefix. Stores stdout in _HOOK_HM_RESPONSE, stderr in file $1,
# and returns hm's status. $2 is 0 to disable project inference, $3 the project
# hint; the rest is the hm argument list.
_hook_hm_run() {
  local err="$1" project_infer="$2" project="$3"
  shift 3
  if [ "$project_infer" -eq 0 ]; then
    _HOOK_HM_RESPONSE=$(
      env -u HIVE_MEMORY_PROJECT \
        HIVE_MEMORY_CONFIG="$_HOOK_HM_CONFIG_PATH" \
        HIVE_MEMORY_AGENT_ID="$(_hook_agent_name)" \
        HIVE_MEMORY_SESSION_ID="$_HOOK_SESSION_KEY" \
        HIVE_MEMORY_PROJECT_INFER=0 \
        HIVE_MEMORY_HOOK_ACTIVE=1 \
        HIVE_MEMORY_BACKGROUND_REFRESH=1 \
        "${_HOOK_TIMEOUT_PREFIX[@]}" hm "$@" 2>"$err"
    )
  else
    _HOOK_HM_RESPONSE=$(
      HIVE_MEMORY_CONFIG="$_HOOK_HM_CONFIG_PATH" \
        HIVE_MEMORY_AGENT_ID="$(_hook_agent_name)" \
        HIVE_MEMORY_SESSION_ID="$_HOOK_SESSION_KEY" \
        HIVE_MEMORY_PROJECT="$project" \
        HIVE_MEMORY_PROJECT_INFER="$project_infer" \
        HIVE_MEMORY_HOOK_ACTIVE=1 \
        HIVE_MEMORY_BACKGROUND_REFRESH=1 \
        "${_HOOK_TIMEOUT_PREFIX[@]}" hm "$@" 2>"$err"
    )
  fi
}

# Stderr and telemetry only, once per session: operational notes the model
# does not need, unlike _hook_hm_warn_once, which also reaches hook context.
_hook_hm_note_once() {
  _hook_once_per_session "hm-note-$1" || return 0
  _hook_telemetry_note _HOOK_TELEMETRY_WARNINGS "$2"
  printf 'WARNING: %s\n' "$2" >&2
}

# --- Hive Memory delivery tracking ---
#
# With tracking, `hm` skips memories the model can still see: a memory counts
# as delivered once `hm` emits it within the host's size limit. That is safe
# only when every way the host can lose context is reported to `hm`, so
# tracking is enabled per runtime, for runtimes whose signals were verified
# live (2026-10-13; Claude Code 2.1.291, Codex 0.159.3, Muse 1.4.8):
#   - Claude Code keeps hook context in the transcript until compaction
#     (PreCompact, then SessionStart source=compact) or /clear (a new session
#     id, SessionStart source=clear). Hook additionalContext over 10,000
#     characters is replaced by a 2 KB preview, so it is not visible.
#   - Codex keeps context the same way; PreCompact fires at compaction and
#     SessionStart source=compact|clear|resume at the next prompt. Codex
#     0.165.0 spills additionalContext above 2,500 approximate tokens to a
#     file and shows only a preview (hooks/src/output_spill.rs). Its token
#     estimate is ceil(UTF-8 bytes / 4), so budget the complete context below
#     10,000 bytes, with 500 bytes of headroom. The saved full output is not
#     evidence that every memory reached the model.
#   - Muse replaces prompt-submit context on every turn (lifetime `turn`);
#     session-start context persists through compaction and resume, so
#     compaction needs no reset, and /clear starts a new session id. Hook
#     stdout over 16,384 bytes is dropped whole.
#   - Pi (1.10.0, 2026-12-23) keeps the adapter's messages in the session,
#     whole, until compaction. The adapter runs the compact hook then, and also
#     when the user moves to an earlier point of the session (/tree), which can
#     be before the memory was given. /new, /fork and /clone have new ids.
#   - Grok (1.0.116, 2026-12-23) keeps the context of a tool call or a subagent's
#     start in the conversation until compaction, and cuts it at 10,000
#     characters. It takes none from SessionStart and UserPromptSubmit, so
#     _hook_defer_context hands theirs over after a tool call.
# Other runtimes stay untracked.

# Whether this hook belongs to the context window the hm session key names.
# A subagent (payload agent_id), or a nested agent that inherited its parent's
# session variables (payload session id differs from the key), has a separate
# context window and must not share the parent's delivered set.
_hook_hm_owns_session() {
  [ -n "$_HOOK_INPUT_SESSION" ] && [ "$_HOOK_INPUT_SESSION" = "$_HOOK_SESSION_KEY" ] ||
    return 1
  ! _hook_payload_has_agent_id
}

# Set the delivery policy for hm event $1 (session-start, prompt-submit,
# context-reset): _HOOK_HM_LIFETIME, _HOOK_HM_LIMIT_KIND (`context`: bytes of
# additionalContext; `stdout`: bytes of the whole response; empty: no limit),
# and _HOOK_HM_LIMIT. Returns 1 when this hook must stay untracked.
_hook_hm_delivery_policy() {
  local event="$1"
  _HOOK_HM_LIFETIME=''
  _HOOK_HM_LIMIT_KIND=''
  _HOOK_HM_LIMIT=''
  _HOOK_HM_EVENT="$event"
  case "$event" in
    session-start) _HOOK_HM_EVENT_NAME=SessionStart ;;
    prompt-submit) _HOOK_HM_EVENT_NAME=UserPromptSubmit ;;
    *) _HOOK_HM_EVENT_NAME='' ;;
  esac
  case "${AGENTGUARD_HIVE_MEMORY_DELIVERY:-1}" in
    0 | false | no | off) return 1 ;;
  esac
  _hook_hm_owns_session || return 1
  [ -n "$_HOOK_HM_POLICY_AGENT" ] || _hook_agent_name _HOOK_HM_POLICY_AGENT
  case "$_HOOK_HM_POLICY_AGENT" in
    claude)
      _HOOK_HM_LIFETIME=persistent
      _HOOK_HM_LIMIT_KIND=context
      _HOOK_HM_LIMIT=10000
      ;;
    codex)
      _HOOK_HM_LIFETIME=persistent
      _HOOK_HM_LIMIT_KIND=context
      _HOOK_HM_LIMIT=9500
      ;;
    muse)
      case "$event" in
        prompt-submit) _HOOK_HM_LIFETIME=turn ;;
        # Compaction keeps Muse's session-start context and prompt context
        # never outlives its turn, so nothing visible is lost: a reset would
        # only re-send startup context on every later prompt.
        context-reset) return 1 ;;
        *) _HOOK_HM_LIFETIME=persistent ;;
      esac
      _HOOK_HM_LIMIT_KIND=stdout
      _HOOK_HM_LIMIT=16384
      ;;
    grok)
      _HOOK_HM_LIFETIME=persistent
      _HOOK_HM_LIMIT_KIND=context
      _HOOK_HM_LIMIT=10000
      ;;
    pi) _HOOK_HM_LIFETIME=persistent ;;
    *) return 1 ;;
  esac
}

# Store in the variable named by $2 the size of text $1 in the host limit's
# units: bytes for `context` limits, bytes once escaped as a JSON string for
# `stdout` limits (Muse counts the raw JSON response).
_hook_hm_size() {
  local LC_ALL=C units
  if [ "$_HOOK_HM_LIMIT_KIND" = stdout ] && [ -n "$1" ]; then
    units=$(printf '%s' "$1" | jq -n --rawfile text /dev/stdin '$text' | wc -c) || units=''
    units=${units//[!0-9]/}
    # jq adds two quotes and a newline.
    units=$((${units:-0} > 3 ? ${units:-0} - 3 : 0))
  else
    # Shell string lengths remain locale-sensitive on some runtimes, including
    # Termux. Count bytes explicitly so UTF-8 cannot bypass the delivery cap.
    units=$(printf '%s' "$1" | wc -c) || units=''
    units=${units//[!0-9]/}
    # An unreadable size must not count an uncertain delivery as visible.
    [ -n "$units" ] || units="${_HOOK_HM_LIMIT:-0}"
  fi
  printf -v "$2" '%s' "$units"
}

# Per-event file (in the session state dir, suffixed with the hm event) with
# three numbers: the tail, in limit units, recorded from the last response
# whose context after Hive Memory's block (extension reminders, for example)
# pushed it over the host limit; 1 if the last tracked response with a memory
# block overflowed, else 0; and the overflows since the file was last
# forgotten. An accepted reset (_hook_hm_session_start) forgets it; a Muse
# project-change block (_hook_hm_prompt_submit) forgets only the tail, so the
# overflow count still bounds drops on Muse, which has no reset event.
_HOOK_HM_TAIL_PREFIX=hm-context-tail-
# After this many overflows the event stays untracked until the file is
# forgotten. Each overflow costs a dropped memory block and a re-send, so this
# bounds the cost however the tail varies; untracked output is today's.
_HOOK_HM_MAX_OVERFLOWS=3
# Smallest useful budget, in limit units. Below it the prompt runs untracked:
# a tracked block would carry little or nothing, while untracked output at
# least behaves like today (Claude shows a preview of oversized context).
_HOOK_HM_BUDGET_FLOOR=2048

# Read the tail file for the current hm event into the caller's `tail`,
# `overflowed`, and `overflows` variables (0 when missing or malformed).
_hook_hm_read_tail() {
  local LC_ALL=C
  tail=0 overflowed=0 overflows=0
  { read -r tail overflowed overflows <"$_HOOK_STATE_DIR/$_HOOK_HM_TAIL_PREFIX$_HOOK_HM_EVENT"; } \
    2>/dev/null || true
  case "$tail" in '' | *[!0-9]* | ??????*) tail=0 ;; esac
  case "$overflowed" in 1) ;; *) overflowed=0 ;; esac
  case "$overflows" in '' | *[!0-9]* | ???*) overflows=0 ;; esac
}

# Store in the variable named by $1 the largest memory context to request
# from `hm` so the final response stays inside the host limit: the limit minus
# context already present, the recorded tail for this event, and the optional
# AGENTGUARD_HIVE_MEMORY_CONTEXT_RESERVE floor. Returns 1 when the host has no
# limit, and 2 when this event should run untracked (too many overflows, or a
# budget under _HOOK_HM_BUDGET_FLOOR).
#
# There is no tail allowance until a response actually overflows. Untracked
# hooks overflow then too whenever the tracked block is a subset of theirs:
# session start and Muse context-change prompts. Claude/Codex prompts that add
# recall and Muse recall can be larger and cost one drop. Each overflow
# (_hook_hm_finalize_delivery) records its tail, and the next budget leaves
# room for it. A first tail over half the limit is recorded as half, so a
# one-off huge reminder still leaves room for memory; only consecutive
# overflows record it whole. The last overflow replaces the recorded tail, so
# it can shrink again. Drops are bounded by _HOOK_HM_MAX_OVERFLOWS, after
# which the event runs untracked until the tail is forgotten.
_hook_hm_context_budget() {
  local LC_ALL=C used=0 tail overflowed overflows reserve allowance envelope
  reserve="${AGENTGUARD_HIVE_MEMORY_CONTEXT_RESERVE:-0}"
  case "$reserve" in
    '' | *[!0-9]* | ??????*) reserve=0 ;;
  esac
  reserve=$((10#$reserve))
  case "$_HOOK_HM_LIMIT_KIND" in
    context) envelope=0 ;;
    stdout)
      # The strict-agent response around additionalContext, plus jq's
      # trailing newline (_hook_finish).
      envelope='{"hookSpecificOutput":{"hookEventName":"","additionalContext":""}}'
      envelope=$((${#envelope} + ${#_HOOK_HM_EVENT_NAME} + 1))
      ;;
    *) return 1 ;;
  esac
  _hook_hm_read_tail
  [ "$overflows" -lt "$_HOOK_HM_MAX_OVERFLOWS" ] || return 2
  [ "$reserve" -gt "$tail" ] && tail=$reserve
  [ -n "$_HOOK_CTX" ] && _hook_hm_size "$_HOOK_CTX"$'\n' used
  # The host drops a response at the limit, so stay one unit below. `hm`
  # counts JSON escaping the way jq does, so no further margin is needed.
  allowance=$((_HOOK_HM_LIMIT - 1 - envelope - used - tail))
  [ "$allowance" -ge "$_HOOK_HM_BUDGET_FLOOR" ] || return 2
  # The caller names its own variable; no local here may share that name.
  printf -v "$1" '%s' "$allowance"
}

# Prepare tracked delivery from the policy _hook_hm_delivery_policy just set;
# arguments (--reset) are passed through to `hm`. Returns 1, leaving the call
# untracked, when _hook_hm_context_budget says this event should run untracked.
_hook_hm_track() {
  local budget status=0
  _hook_hm_context_budget budget || status=$?
  if [ "$status" -eq 2 ]; then
    _hook_telemetry_note _HOOK_TELEMETRY_WARNINGS \
      "Hive Memory context untracked: too little room under the host limit"
    return 1
  fi
  _HOOK_HM_TRACKED=1
  _HOOK_HM_DELIVERY_ARGS=(--delivery "$_HOOK_HM_LIFETIME" "$@")
  if [ "$status" -eq 0 ]; then
    _HOOK_HM_DELIVERY_ARGS+=(--max-context-bytes "$budget")
    [ "$_HOOK_HM_LIMIT_KIND" = stdout ] && _HOOK_HM_DELIVERY_ARGS+=(--context-size json)
  fi
  return 0
}

# Return 0 when the last tracked `hm` call succeeded and emitted memory
# context: memories, pointers, or a header-only block (all memories already
# visible). Callers reset _HOOK_HM_CONTEXT_EMITTED before the call.
_hook_hm_emitted_context() {
  [ -n "$_HOOK_HM_TRACKED" ] && [ "$_HOOK_HM_LAST_RC" -eq 0 ] &&
    [ "$_HOOK_HM_CONTEXT_EMITTED" -eq 1 ]
}

# Forget every recorded tail and overflow count (a new context epoch).
_hook_hm_forget_tail() {
  # An empty state dir would aim the glob at the filesystem root.
  [ -n "${_HOOK_STATE_DIR:-}" ] || return 0
  # shellcheck disable=SC2115 # Guarded non-empty just above.
  rm -f "$_HOOK_STATE_DIR/$_HOOK_HM_TAIL_PREFIX"* 2>/dev/null || true
}

# Marker (in the session state dir) for a context loss `hm` has not recorded
# yet: a reset that failed (timeout, lock contention) must still happen before
# anything is skipped as already visible.
_HOOK_HM_DIRTY_MARKER=hm-context-dirty

_hook_hm_mark_dirty() {
  # No marker where Hive Memory is off or not installed; a configured hm that
  # was briefly unreachable still gets one.
  [ "${AGENTGUARD_HIVE_MEMORY_HOOKS:-1}" != "0" ] || return 0
  command -v hm >/dev/null 2>&1 || return 0
  _hook_mkstate "$_HOOK_STATE_DIR" || return 0
  : >"$_HOOK_STATE_DIR/$_HOOK_HM_DIRTY_MARKER" 2>/dev/null || true
}

# Called from _hook_finish. Re-checks the host limit against the final
# context and keeps the tail file current. `hm` already counted the memory
# context as delivered, so if it would push the response over the limit (the
# host would hide or drop it) it is removed, the context after it is recorded
# as this event's tail, and a context reset is left pending: the next prompt
# re-sends.
_hook_hm_finalize_delivery() {
  [ -n "$_HOOK_HM_TRACKED" ] && [ -n "$_HOOK_HM_CTX_BODY" ] && [ -n "$_HOOK_HM_LIMIT" ] ||
    return 0
  local LC_ALL=C size=0 segment rest='' tail overflowed overflows measured=''
  local half tail_file="$_HOOK_STATE_DIR/$_HOOK_HM_TAIL_PREFIX$_HOOK_HM_EVENT"

  case "$_HOOK_HM_LIMIT_KIND" in
    context) _hook_hm_size "$_HOOK_CTX" size ;;
    stdout)
      # Muse counts the raw response, so measure the exact strict-agent JSON
      # (and jq's trailing newline) that _hook_finish prints.
      size=$(printf '%s' "$_HOOK_CTX" |
        jq -nc --rawfile ctx /dev/stdin --arg hook_event_name "$(_hook_event_name)" '$ctx | {
          hookSpecificOutput: {
            hookEventName: $hook_event_name,
            additionalContext: .
          }
        }' | wc -c) || size=''
      size=${size//[!0-9]/}
      [ -n "$size" ] || size=$_HOOK_HM_LIMIT
      ;;
  esac
  _hook_hm_read_tail
  if [ "$size" -lt "$_HOOK_HM_LIMIT" ]; then
    # Fits: only the consecutive-overflow flag changes.
    if [ "$overflowed" = 1 ] && _hook_mkstate "$_HOOK_STATE_DIR"; then
      printf '%s 0 %s\n' "$tail" "$overflows" >"$tail_file" 2>/dev/null || true
    fi
    return 0
  fi
  if [ -n "$_HOOK_HM_CTX_PREFIX" ]; then
    segment="$_HOOK_HM_CTX_PREFIX"$'\n'"$_HOOK_HM_CTX_BODY"
  else
    segment="$_HOOK_HM_CTX_BODY"
  fi
  case "$_HOOK_CTX" in
    "$segment"*)
      rest="${_HOOK_CTX#"$segment"}"
      # The context after the memory block, its leading separator included
      # (none when the block alone overflowed).
      tail=0
      [ -z "$rest" ] || _hook_hm_size "$rest" tail
      measured=1
      [ -n "$_HOOK_HM_CTX_PREFIX" ] || rest="${rest#$'\n'}"
      _HOOK_CTX="$_HOOK_HM_CTX_PREFIX$rest"
      _hook_telemetry_note _HOOK_TELEMETRY_WARNINGS \
        "Hive Memory context dropped: the response would exceed the host limit"
      ;;
  esac
  overflows=$((overflows + 1))
  if [ -z "$measured" ]; then
    # Something rewrote the context around the memory block, so the tail
    # cannot be measured and the next budget could not leave room for it.
    # Fail safe: this event stays untracked until the tail is forgotten.
    overflows=$_HOOK_HM_MAX_OVERFLOWS
  elif [ "$overflowed" != 1 ]; then
    half=$((_HOOK_HM_LIMIT / 2))
    [ "$tail" -le "$half" ] || tail=$half
  fi
  if _hook_mkstate "$_HOOK_STATE_DIR"; then
    printf '%s 1 %s\n' "$tail" "$overflows" >"$tail_file" 2>/dev/null || true
  fi
  _hook_hm_mark_dirty
}

# Called from _hook_finish after the response: memory context `hm` counted as
# delivered that the host will not show (this hook blocked the prompt, or
# writing the response failed) leaves a context reset pending. Turn-lifetime
# context never joins the delivered set, so a reset would recover nothing and
# only re-send context the host still keeps.
_hook_hm_undelivered() {
  [ -n "$_HOOK_HM_TRACKED" ] && [ -n "$_HOOK_HM_CTX_BODY" ] || return 0
  [ "$_HOOK_HM_LIFETIME" != turn ] || return 0
  _hook_hm_mark_dirty
}

# This hook was stopped before _hook_finish, so the host dropped its answer
# (_hook_exit). Leave a reset pending for what the agent did not get: memory
# that `hm` gave, or may have given in a call that is still open, and startup
# memory that is still owed. An answer without memory loses nothing.
_hook_hm_unfinished() {
  if [ -n "$_HOOK_HM_EXCHANGE_OPEN" ]; then
    [ "$_HOOK_HM_LIFETIME" = turn ] || _hook_hm_mark_dirty
  else
    _hook_hm_undelivered
  fi
  # Last, because it replaces the policy that the lines above use. A memory
  # backend's own start is not one of the session it belongs to.
  if [ -n "$_HOOK_HM_START_OWED" ] && ! _hook_hm_backend &&
    _hook_hm_delivery_policy session-start && _hook_hm_start_resets; then
    _hook_hm_mark_dirty
  fi
}

# Whether this SessionStart begins a new context epoch, so that startup memory
# is due. Compaction, clear, and resume can remove earlier context from the
# model's view, so they re-inject past the marker. The first SessionStart for a
# key resets too: a reused session key must not inherit another session's
# delivered set.
_hook_hm_start_resets() {
  _hook_start_source
  case "$_HOOK_START_SOURCE" in
    compact | clear | resume) return 0 ;;
    *) [ ! -e "$_HOOK_STATE_DIR/hm-session-start-context-emitted" ] ;;
  esac
}

_hook_hm_session_start() {
  local marker reset='' used=0
  # Read hook stdin before checking the marker. Some runners only expose the
  # durable session id in JSON; checking the process-key marker first would miss
  # an existing session marker, and writing after _hook_hm_event could target a
  # stale path if reading stdin refreshes _HOOK_STATE_DIR.
  _hook_hm_read_input
  # Codex currently renders hook `additionalContext` visibly even when the hook
  # result also sets suppressOutput. Keep SessionStart useful as an initial
  # memory attach point, but do not inject the same stable-session context after
  # every hook process. PromptSubmit still has its own path for context changes
  # such as a project/store affinity switch.
  marker="$_HOOK_STATE_DIR/hm-session-start-context-emitted"
  if _hook_hm_delivery_policy session-start; then
    _hook_hm_start_resets || return 0
    reset=1
    # Untracked when there is too little room; the reset then stays pending.
    # Untracked output has no size bound, so when other context already took
    # the room, skip the request: it would push that context out of view too.
    if ! _hook_hm_track --reset; then
      _hook_hm_size "$_HOOK_CTX" used
      # The budget also subtracts the response envelope and a separator.
      if [ "$((_HOOK_HM_LIMIT - used))" -lt "$((_HOOK_HM_BUDGET_FLOOR + 128))" ]; then
        _hook_hm_mark_dirty
        return 0
      fi
    fi
  else
    [ ! -e "$marker" ] || return 0
  fi

  _HOOK_HM_CONTEXT_EMITTED=0
  _hook_hm_event session-start
  if [ -n "$reset" ]; then
    # Only a tracked call that `hm` accepted recorded the reset; an older
    # `hm` (retried untracked) or an unreachable one did not.
    # The new epoch also forgets recorded tails (see _hook_hm_context_budget).
    # A pending reset is cleared only once memory context went out under it.
    if [ "$_HOOK_HM_LAST_RC" -eq 0 ] && [ -n "$_HOOK_HM_TRACKED" ]; then
      _hook_hm_forget_tail
      if _hook_hm_emitted_context; then
        # Only when there is one: a hook that is stopped while `rm` starts
        # leaves a new one (_hook_hm_unfinished), which `rm` would then remove.
        [ ! -e "$_HOOK_STATE_DIR/$_HOOK_HM_DIRTY_MARKER" ] ||
          rm -f "$_HOOK_STATE_DIR/$_HOOK_HM_DIRTY_MARKER" 2>/dev/null || true
      else
        _hook_hm_mark_dirty
      fi
    else
      _hook_hm_mark_dirty
    fi
  fi
  if [ "$_HOOK_HM_CONTEXT_EMITTED" -eq 1 ]; then
    # Warnings also add hook context, but they do not deliver memory. Mark only
    # a real inject_context action so a timeout remains retryable after recovery.
    # _hook_hm_event also reads stdin for callers that did not already do so,
    # so derive the marker path from the post-event state as a final guard.
    marker="$_HOOK_STATE_DIR/hm-session-start-context-emitted"
    _hook_mkstate "$_HOOK_STATE_DIR" || return 0
    : >"$marker" 2>/dev/null || true
  fi
}

_hook_hm_prompt_submit() {
  local prompt dirty=''
  # Read stdin in this shell before extracting the prompt. Command substitution
  # runs helper calls in a subshell, so letting `_hook_hm_prompt_text` perform
  # the first read would consume hook JSON without preserving `_HOOK_INPUT` for
  # agent-specific and local extensions sourced later in this hook.
  _hook_hm_read_input
  prompt=$(_hook_hm_prompt_text)
  [ -n "$prompt" ] || return 0
  _HOOK_PROMPT_SUBMITTED=1
  if _hook_hm_available && _hook_hm_delivery_policy prompt-submit; then
    # Untracked when there is too little room (_hook_hm_track); a pending
    # reset then waits for a tracked prompt.
    if [ -e "$_HOOK_STATE_DIR/$_HOOK_HM_DIRTY_MARKER" ]; then
      dirty=1
      _hook_hm_track --reset || true
    else
      _hook_hm_track || true
    fi
  fi
  _HOOK_HM_CONTEXT_EMITTED=0
  # `hm` would take a prompt that starts with a dash, such as a list, for an
  # option. It ignores blanks around the words.
  case "$prompt" in -*) prompt=" $prompt" ;; esac
  _hook_hm_event prompt-submit --text "$prompt"
  # Clear a pending reset only once a tracked call accepted it and emitted
  # memory context under it (memories, pointers, or a header). An untracked
  # call (older `hm`, or too little room) never sent it, and a response with
  # no context re-sent nothing.
  if [ -n "$dirty" ] && _hook_hm_emitted_context; then
    rm -f "$_HOOK_STATE_DIR/$_HOOK_HM_DIRTY_MARKER" 2>/dev/null || true
  fi
  # A Muse project-change block forgets the recorded tail, so one overflow
  # cannot shrink Muse budgets for the rest of the session (Muse has no reset
  # event that would). The overflow count stays: it is what bounds drops.
  local tail overflowed overflows
  if [ "$_HOOK_HM_LIFETIME" = turn ] && [ -n "$_HOOK_HM_TRACKED" ] &&
    [ "$_HOOK_HM_LAST_RC" -eq 0 ] &&
    printf '%s' "$_HOOK_HM_RESPONSE" |
    jq -e '.context_emitted == true and .recall.reason == "context-selection-changed"' \
      >/dev/null 2>&1; then
    _hook_hm_read_tail
    if [ "$tail" -gt 0 ] || [ "$overflowed" = 1 ]; then
      printf '0 0 %s\n' "$overflows" \
        >"$_HOOK_STATE_DIR/$_HOOK_HM_TAIL_PREFIX$_HOOK_HM_EVENT" 2>/dev/null || true
    fi
  fi
}

# PreCompact: the host is about to drop earlier context. Record the loss so
# no memory is skipped as already visible afterwards. A failed reset leaves
# the dirty marker, which makes the next tracked prompt reset first.
_hook_hm_context_reset() {
  _hook_hm_read_input
  _hook_hm_delivery_policy context-reset || return 0
  _HOOK_HM_QUIET=1
  _hook_hm_event context-reset
  _HOOK_HM_QUIET=''
  [ "$_HOOK_HM_LAST_RC" -eq 0 ] || _hook_hm_mark_dirty
}

# --- Reminders that `hm` gives once ---
#
# `hm` counts a reminder as given when it answers. Until this hook's answer is
# out, a marker in the session's state says that the agent has not seen it, and
# the next prompt or Stop tells `hm` so with HIVE_MEMORY_REMINDER_LOST=1. It is
# not the dirty marker: that one is about memory, outlives many prompts, and
# would send all of it again. It holds the id of the hook that left it, so that
# of two hooks at once neither removes the other's. Not covered: SIGKILL while
# `hm` works.
_HOOK_HM_REMINDER_MARKER=hm-reminder-unseen
# What the marker held when this hook reported the loss.
_HOOK_HM_REMINDER_REPORTED=''

# Before `hm` is asked: report an earlier loss, unless another agent asks under
# this session's key, or the marker could not be removed afterwards, which would
# bring the reminder at every Stop. The answer is open from here on, so a hook
# that is stopped leaves the marker (_hook_exit).
_hook_hm_reminder_begin() {
  _HOOK_HM_REMINDER_REPORTED=''
  if [ -e "$_HOOK_STATE_DIR/$_HOOK_HM_REMINDER_MARKER" ] && [ -w "$_HOOK_STATE_DIR" ] &&
    _hook_hm_owns_session; then
    IFS= read -r _HOOK_HM_REMINDER_REPORTED \
      <"$_HOOK_STATE_DIR/$_HOOK_HM_REMINDER_MARKER" 2>/dev/null || true
    HIVE_MEMORY_REMINDER_LOST=1
  fi
  _HOOK_HM_REMINDER_OPEN=1
}

_hook_hm_reminder_unseen() {
  _hook_mkstate "$_HOOK_STATE_DIR" || return 0
  printf '%s\n' "$$" >"$_HOOK_STATE_DIR/$_HOOK_HM_REMINDER_MARKER" 2>/dev/null || true
}

# Remove the marker if it holds $1, or nothing: on a full file system it can be
# created, but the id not be written.
_hook_hm_reminder_remove() {
  local holds=''
  [ -e "$_HOOK_STATE_DIR/$_HOOK_HM_REMINDER_MARKER" ] || return 0
  IFS= read -r holds <"$_HOOK_STATE_DIR/$_HOOK_HM_REMINDER_MARKER" 2>/dev/null || true
  [ -n "$holds" ] && [ "$holds" != "$1" ] ||
    rm -f "$_HOOK_STATE_DIR/$_HOOK_HM_REMINDER_MARKER" 2>/dev/null || true
}

# After `hm` ended with status $1. A failed call may have counted a reminder
# before it failed. An answer without one has nothing to lose. It settles the
# reported loss too, unless the wish is still open: `hm` may not have been able to
# record the loss, or has left the reminder to the next prompt.
_hook_hm_reminder_received() {
  case "$1:$_HOOK_HM_RESPONSE" in
    0:*'"remind"'*) _hook_hm_reminder_unseen ;;
    0:*'"memory_pending": true'* | 0:*'"memory_pending":true'*) _HOOK_HM_REMINDER_OPEN='' ;;
    0:*)
      _HOOK_HM_REMINDER_OPEN=''
      [ -z "$HIVE_MEMORY_REMINDER_LOST" ] || _hook_hm_reminder_remove "$_HOOK_HM_REMINDER_REPORTED"
      ;;
    *)
      _HOOK_HM_REMINDER_OPEN=''
      _hook_hm_reminder_unseen
      ;;
  esac
}

# From _hook_finish, when the answer is out. The marker stays when the agent of
# this session does not get it: another agent under the same key asked, or the
# hook blocked the prompt. A blocked Stop shows the text on stderr.
_hook_hm_reminder_seen() {
  _HOOK_HM_REMINDER_OPEN=''
  _hook_hm_owns_session || return 0
  case "${_HOOK_BLOCKED:+blocked}:${_HOOK_SELF##*/}" in
    :* | blocked:agent-hook-stop*) _hook_hm_reminder_remove "$$" ;;
  esac
}

# Store in the variable named by $1 whether the agent sees what this Stop hook
# returns: 1 when the host shows it and goes on working, 0 when the text is
# dropped or waits for the next prompt, which has a reminder of its own. Checked
# on 2026-12-31: Claude Code shows it, Muse does not. Codex and Grok get `{}` from
# _hook_finish, and the Pi and OpenCode adapters keep it for the next prompt.
#
# Left as it is when this Stop says nothing about the session's own agent: it is
# another agent's, or Grok's last prompt still waits for a tool call to take its
# text along, which the next prompt gives up on (_hook_drop_pending_context).
_hook_hm_stop_reach() {
  local _reach_agent _reach_waiting=''
  _hook_hm_owns_session || return 0
  if _hook_pending_context _reach_waiting && [ -e "$_reach_waiting.prompt" ]; then
    return 0
  fi
  _hook_agent_name _reach_agent
  case "$_reach_agent" in
    claude) printf -v "$1" 1 ;;
    *) printf -v "$1" 0 ;;
  esac
}

# Last line: the whole file was read (see _hook_load_module).
_HOOK_HM_MODULE_READY=1
