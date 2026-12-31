# shellcheck shell=bash
# hook-record.sh — write a hook invocation's audit telemetry record.
#
# hook-helpers.sh's EXIT trap (_hook_exit) sources this file through
# _hook_load_record only when telemetry is enabled, inside the subshell that
# writes the record. Bash parses a whole file on source, so a hook with
# AGENTGUARD_TELEMETRY=0 never parses the record writer.
# Requires hook-helpers.sh and telemetry.sh. Sourcing defines functions and
# constants only.

# Store the length of $2 in bytes into the variable named by $1, whatever the
# caller's locale (${#var} counts characters in a UTF-8 locale).
_hook_telemetry_bytes() {
  local LC_ALL=C
  printf -v "$1" '%s' "${#2}"
}

# A prefix of every credential telemetry-redact.sed knows, plus the same check
# with `sk-` only at the start of a word, because "task-list" and "disk-usage"
# are everywhere. agent-hook-post-bash warns about a narrower set of the same
# formats.
_HOOK_CREDENTIAL_LITERALS='gh[pousr]_|github_pat_|glpat-|xox[a-z]-|xapp-|A[KS]IA|AIza|[sr]k_live_|npm_|pypi-|hf_|eyJ|PRIVATE KEY'
_HOOK_CREDENTIAL_WORDS="$_HOOK_CREDENTIAL_LITERALS"'|(^|[^A-Za-z0-9]|\\[bfnrt]|\\u[0-9A-Fa-f]{4}|%[0-9A-Fa-f]{2}|\[[0-9;]*[mK])sk-'

# Replace credentials in the variable named by $1, in place. This runs for
# every record, so text without a credential prefix costs one builtin match
# (about 50 microseconds for a typical payload) and no process. Fails when the
# text may hold a credential that could not be removed; the caller must then
# not store it. Byte matching in the C locale: the prefixes are ASCII, and
# some regex engines refuse invalid UTF-8 in a multibyte one.
_hook_telemetry_redact() {
  local LC_ALL=C text
  [[ "${!1}" =~ $_HOOK_CREDENTIAL_LITERALS|sk- ]] || return 0
  [[ "${!1}" =~ $_HOOK_CREDENTIAL_WORDS ]] || return 0
  # The marker keeps trailing newlines, which `$(...)` would strip, and shows
  # that sed finished.
  text=$(printf '%s' "${!1}" |
    LC_ALL=C sed -E -f "$_AGENTGUARD_LIB_DIR/telemetry-redact.sed" 2>/dev/null &&
    printf '\x1d') || return 1
  # Substrings, not `${text%...}`: Bash takes seconds to match a suffix pattern
  # against a megabyte.
  [ "${text: -1}" = $'\x1d' ] || return 1
  text="${text:0:${#text}-1}"
  # BSD sed ends its output with a newline even when the input has none.
  if [ "${text: -1}" = $'\n' ] && [ "${!1: -1}" != $'\n' ]; then
    text="${text:0:${#text}-1}"
  fi
  printf -v "$1" '%s' "$text"
}

# jq program that turns the unit-separated field stream written by
# _hook_telemetry_exit into one schema v1 record. The payload is the last
# field and is re-joined, so a stray separator inside it cannot shift columns.
# Raw payload text travels through stdin, never argv or the environment:
# Linux caps a single argument or variable at 128 KiB, which a PostToolUse
# payload carrying full command output easily exceeds. It runs as
# `$fields | <program>`. `todate` always ends in "Z"; trimming it beats a
# regex, which costs jq about 12M instructions per record.
# shellcheck disable=SC2016 # jq variables, not shell expansions.
_HOOK_TELEMETRY_JQ='
  def nonempty: select(. != null and . != "" and . != []);
  def list: if . == "" then [] else split("\u001e") end;
  split("\u001f") as $f
  | ($f[7:] | join("\u001f")) as $raw
  | (if $raw == "" then [null, $input_status]
     else ($raw | try [fromjson, null]
           catch [{unparsed: $raw}, (if $truncated == "" then "invalid_json" else null end)]) end)
    as [$payload, $input_state]
  | ($payload | if type == "object" then . else {} end) as $p
  | ($sec | tonumber | todate | rtrimstr("Z") + ".\($frac)Z") as $ts
  | {
      schema: $schema,
      kind: $kind,
      ts: $ts,
      agent: $agent,
      session_key: $key,
      state_key: (if $state_key == $key then null else $state_key end),
      launcher_key: (if $launcher == "" or $launcher == $key or $launcher == $state_key then null else $launcher end),
      session_id: (($p.session_id // $p.sessionId) | if type == "string" then . else null end),
      event: ($p.hook_event_name // $p.hookEventName // (if $event == "" then null else $event end)),
      hook: $hook,
      tool_name: ($p.tool_name // $p.toolName),
      tool_use_id: ($p.tool_use_id // $p.toolUseId // $p.tool_call_id // $p.toolCallId // $p.call_id // $p.callId),
      cwd: ($p.cwd // $pwd),
      host: $host,
      pid: ($pid | tonumber),
      ppid: ($ppid | tonumber),
      exit_status: ($status | tonumber),
      outcome: (if $status == "0" then "ok" elif $status == "2" then "blocked" else "error" end),
      duration_ms: ($duration | tonumber),
      input_status: $input_state,
      blocked: ($f[0] | list),
      warnings: ($f[1] | list),
      reminders: ($f[2] | list),
      context: $f[3],
      command: $f[4],
      edit_files: ($f[5] | split("\n") | map(select(. != ""))),
      mcp_server: $f[6],
      decision: $decision,
      payload_truncated_chars: (if $truncated == "" or $kind != "event" then null else ($truncated | tonumber) end),
      phases: $phases,
      phases_unavailable: $phases_off,
      hm_exit: $hm_exit
    }
  | with_entries(select(.value | nonempty))
  | if $kind == "event" then . + {payload: $payload} else . end
'

# Step appended to _HOOK_TELEMETRY_JQ only for a record of a hook a host
# signal ended or whose time budget ran out, so no other record's jq compiles
# it (about 1.2M instructions each). It keeps the keys where they belong:
# `signal` right after `outcome` (now `killed`), and `timeouts` after every
# other field, ahead of an event's `payload`.
# shellcheck disable=SC2016 # jq variables, not shell expansions.
_HOOK_TELEMETRY_JQ_ENDED='
  | def insert($i; $k; $v): to_entries | .[:$i] + [{key: $k, value: $v}] + .[$i:] | from_entries;
    (if $signal == "" then . else
       .outcome = "killed" | insert(keys_unsorted | index("outcome") + 1; "signal"; $signal) end)
  | ($timeouts | list) as $t
  | if $t == [] then . else insert(keys_unsorted | index("payload") // length; "timeouts"; $t) end
'

# Reduce the value of the variable named by $1, in place, to a portable path
# component for the telemetry tree: anything outside [[:alnum:]._:-] becomes
# `_`, a leading dot is replaced (dot-directories are invisible to listing
# globs, and `.`/`..` would escape), and the result is capped well below
# NAME_MAX. Session ids are untrusted input (payload JSON, runtime env), and
# the read-side CLI parses tab-separated rows and prints keys to terminals, so
# control characters must never reach a directory name. Real runtime ids
# (UUIDs, `ses_...`, `codex-<pid>`) already fit and pass through unchanged.
_hook_telemetry_component() {
  # C locale: [[:alnum:]] is ASCII-only and the length cap counts bytes, so
  # the result is the same everywhere and always fits NAME_MAX (a UTF-8
  # locale would keep multibyte letters and could exceed 255 bytes).
  local LC_ALL=C
  local value="${!1}"
  value="${value//[![:alnum:]._:-]/_}"
  case "$value" in
    .*) value="_${value#.}" ;;
  esac
  value="${value:0:128}"
  [ -n "$value" ] || return 1
  printf -v "$1" '%s' "$value"
}

# Store the directory key for this hook's audit records into the variable
# named by $1, for detected agent $2 (no subshell: this runs on every hook
# exit). Guard state keys are tuned so a tool shell and its hooks agree inside
# one live process, which is the wrong trade-off for records kept for months:
#   - Muse's launcher falls back to its pid when MUSE_SESSION_ID is unset. Pids
#     recycle within the retention window, and every session started in one
#     process shares it, so unrelated sessions would merge. The payload's
#     session id is preferred there.
#   - Grok suffixes subagent state keys so concurrent children keep separate
#     circuit breakers. Claude and Muse subagent events carry the parent
#     session id, so Grok records file under the parent too; the child key
#     stays visible as the record's `state_key`.
# The branch follows the detected agent rather than AGENTGUARD_NAME so a
# hand-wired runtime (no identity prefix) is keyed the same way. Every other
# runtime's state key already is its durable session id.
_hook_telemetry_key() {
  local candidate=''
  case "${2:-}" in
    muse) candidate="${MUSE_SESSION_ID:-$_HOOK_INPUT_SESSION}" ;;
    grok)
      candidate="${GROK_SESSION_ID:-${AGENTGUARD_SESSION_ID:-}}"
      [ -n "$candidate" ] || candidate="${_HOOK_SESSION_KEY%%:*}"
      ;;
  esac
  [ -n "$candidate" ] || candidate="${_HOOK_SESSION_KEY:-}"
  _hook_telemetry_component candidate || return 1
  printf -v "$1" '%s' "$candidate"
}

# Close the open phase at microsecond time $2 and store the phases as a JSON
# object of milliseconds with microsecond precision (`{"load":1.234,...}`)
# into the variable named by $1: repeats summed in first-seen order, clock
# steps back clamped to zero. Summing here once at exit (builtins, a few
# hundred microseconds) is cheaper than doing it in the record's jq, which
# measurably slowed every record. Keys are reduced to the path-component set,
# spelled out because ranges and classes follow the locale, so the object is
# always valid for `--argjson` whatever names extensions pass to
# _hook_timed. Bash 5 only (the caller checks _HOOK_PHASES_ON).
_hook_phases_json() {
  local - entry raw name us total json='' IFS=$'\x1e'
  # Associative arrays (Bash 4+, fine here) keep each step constant-time: a
  # linear key search per entry measured three times slower. `keys` keeps
  # the first-seen order; `safe` caches each raw name's reduced key.
  local -A sums=() safe=()
  local -a keys=()
  set -f
  _hook_phase '' "$2"
  for entry in $_HOOK_PHASE_LOG; do
    raw="${entry%%$'\x1f'*}"
    us="${entry#*$'\x1f'}"
    case "$us" in
      '' | *[!0-9]* | ????????????????*) us=0 ;;
    esac
    # An empty subscript is an error for associative arrays.
    [ -n "$raw" ] || continue
    name="${safe[$raw]-}"
    if [ -z "$name" ]; then
      name="${raw//[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._:-]/_}"
      safe[$raw]="$name"
    fi
    total="${sums[$name]-}"
    [ -n "$total" ] || keys+=("$name")
    sums[$name]=$((${total:-0} + 10#$us))
  done
  for name in "${keys[@]}"; do
    total="${sums[$name]}"
    printf -v json '%s%s"%s":%d.%03d' "$json" "${json:+,}" "$name" \
      "$((total / 1000))" "$((total % 1000))"
  done
  printf -v "$1" '{%s}' "$json"
}

# Store why this hook may have been slow, as JSON, in the variable named by $1:
# the CPU time it and its finished children used, and how long tasks on the
# host waited for memory, disk, and CPU while it ran. Little CPU time and a long
# wait mean the host was slow, not the hook. Linux only; builtins only.
_hook_slow_json() {
  # An extension may have left any IFS behind.
  local stat='' now='' json='' IFS=$' \t\n'
  local -a fields=() before=() after=()
  # A child that was stopped, or was still running when the hook was, is not
  # counted, so CPU time would make a busy hook look like a waiting one.
  if [ -z "$_HOOK_SIGNAL$_HOOK_TELEMETRY_TIMEOUTS$_HOOK_UNFINISHED" ] && { read -r stat </proc/$$/stat; } 2>/dev/null; then
    # The command name may hold spaces and parentheses, so split after the last.
    read -r -a fields <<<"${stat##*) }"
    # utime, stime, cutime, and cstime, in ticks of 10 ms on every Linux. In a
    # PID namespace that sees the outer /proc this is another process, so check
    # the parent. The namespace's first process has none (0), like the host's.
    [ "${#fields[@]}" -lt 15 ] || [ "$PPID" = 0 ] || [ "${fields[1]}" != "$PPID" ] ||
      json="\"cpu_ms\":$(((fields[11] + fields[12] + fields[13] + fields[14]) * 10))"
  fi
  if [ -n "${_HOOK_PRESSURE_START:-}" ] && _hook_pressure_totals now; then
    read -r -a before <<<"$_HOOK_PRESSURE_START"
    read -r -a after <<<"$now"
    json+="${json:+,}\"host_wait_ms\":{\"memory\":$(((after[0] - before[0]) / 1000)),\"io\":$(((after[1] - before[1]) / 1000)),\"cpu\":$(((after[2] - before[2]) / 1000))}"
  fi
  [ -n "$json" ] || return 1
  printf -v "$1" '{%s}' "$json"
}

# Called from the EXIT trap (_hook_exit): write one audit record for this hook
# invocation. Running from the trap rather than _hook_finish covers every exit
# path, including early no-op exits and fail-closed parse errors, and observes
# the real exit status the host receives.
#
# Record kinds:
#   event — written by agent-hook-telemetry; carries the full host payload.
#   hook  — written by every other hook; carries the decision (exit status,
#           block/warn/remind messages, injected context, parsed command or
#           edit files) but not the payload, which the matching event record
#           already holds. Storing it twice would double the disk cost of
#           large tool outputs.
#
# Telemetry must never change hook behavior: every failure is silent, and the
# caller (_hook_exit) passes the final status and runs this in a subshell.
_hook_telemetry_exit() {
  local status="${1:-$?}" hook kind root agent key dir end_us elapsed duration
  local stem tmp event='' raw='' truncated='' max ctx cmd files server fields
  local pwd="${PWD:-}"
  local phases=null phases_off=null program="$_HOOK_TELEMETRY_JQ" slow=''
  local -a extra_args=()
  local field_kb bound rawlen rawbytes limit trim_def tail_def
  _agentguard_telemetry_enabled || return 0
  _agentguard_telemetry_root root 2>/dev/null || return 0
  # Lifecycle hooks may never read stdin (their Hive Memory path skips the
  # read when `hm` is absent). Read it now so the session key comes from the
  # payload, exactly as agent-hook-telemetry's key does; otherwise runtimes
  # whose session id lives only in JSON would file this hook's record under
  # a fallback pid directory. The read is idempotent and bounded.
  if [ -n "${_HOOK_INPUT+x}" ] || [ -z "$_HOOK_INPUT_ATTEMPTED" ]; then
    _hook_read_input >/dev/null 2>&1 || true
  fi
  hook="${_HOOK_SELF:-$0}"
  hook="${hook##*/}"
  if [ "$hook" = "agent-hook-telemetry" ]; then
    kind=event
  else
    kind=hook
    # Fallback only, for hooks that received no payload (the payload's own
    # event name wins in the jq program). _hook_event_name maps to response
    # schema names and defaults unknown hooks to UserPromptSubmit, which would
    # mislabel session-end and notification records, so map explicitly and
    # leave anything unrecognized unnamed.
    case "${hook#agent-hook-}" in
      pre-*) event=PreToolUse ;;
      post-*) event=PostToolUse ;;
      session-start* | playbooks*) event=SessionStart ;;
      session-end*) event=SessionEnd ;;
      prompt-submit*) event=UserPromptSubmit ;;
      compact*) event=PreCompact ;;
      permission-request*) event=PermissionRequest ;;
      stop*) event=Stop ;;
      notification*) event=Notification ;;
    esac
  fi
  _hook_agent_name agent 2>/dev/null
  # stderr: restoring an uninstalled caller LC_ALL after the helpers' local
  # C locale makes bash print setlocale warnings.
  _hook_telemetry_component agent 2>/dev/null || agent=agent
  _hook_telemetry_key key "$agent" 2>/dev/null || return 0
  dir="$root/sessions/$agent/$key"

  _agentguard_telemetry_now_us end_us
  elapsed=$((end_us - ${_HOOK_TELEMETRY_START_US:-$end_us}))
  [ "$elapsed" -ge 0 ] || elapsed=0
  printf -v duration '%d.%03d' "$((elapsed / 1000))" "$((elapsed % 1000))"
  # Before the error-tail and trim wrappers, which extend the record program.
  if [ "$_HOOK_INPUT_STATUS" = timeout ]; then
    _hook_telemetry_note _HOOK_TELEMETRY_TIMEOUTS input
  fi
  [ -z "$_HOOK_SIGNAL$_HOOK_TELEMETRY_TIMEOUTS" ] || program+="$_HOOK_TELEMETRY_JQ_ENDED"
  # Event records time agent-hook-telemetry itself, which nobody tunes.
  if [ "$kind" = hook ]; then
    if [ -n "$_HOOK_UNFINISHED" ]; then
      # The step that was open. Read here, because the next one closes it.
      extra_args+=(--arg unfinished "${_HOOK_PHASE_NAME:-unknown}")
      # shellcheck disable=SC2016 # a jq variable, not a shell expansion.
      program+=' | .unfinished_in = $unfinished'
    fi
    if [ -n "$_HOOK_PHASES_ON" ]; then
      _hook_phases_json phases "$end_us"
      if [ "$elapsed" -ge 1000000 ] && _hook_slow_json slow; then
        extra_args+=(--argjson slow "$slow")
        # shellcheck disable=SC2016 # a jq variable, not a shell expansion.
        program+=' | .slow = $slow'
      fi
    else
      phases_off=true
    fi
    _hook_telemetry_redact _HOOK_ERROR_TAIL 2>/dev/null || _HOOK_ERROR_TAIL='[unredacted text dropped]'
    if [ -n "$_HOOK_ERROR_TAIL" ]; then
      # Read from its own file only here, like the trim stage below; should
      # it be unreadable, the record is still written, without error_tail.
      tail_def=''
      IFS= read -r -d '' tail_def <"$_AGENTGUARD_LIB_DIR/telemetry-error-tail.jq" 2>/dev/null
      if [ -n "$tail_def" ]; then
        program="$tail_def$program | add_error_tail"
        extra_args+=(--arg error_tail "$_HOOK_ERROR_TAIL"
          --argjson tail_first "${_HOOK_ERROR_TAIL_FIRST:-false}")
      fi
    fi
    if [ -n "$_HOOK_COUNT_LOG" ]; then
      extra_args+=(--argjson counts "[$_HOOK_COUNT_LOG]")
      # shellcheck disable=SC2016 # jq variables, not shell expansions.
      program+=' | .counters = (reduce $counts[] as $c ({}; .[$c[0]] += $c[1]))'
    fi
  fi

  raw="${_HOOK_INPUT:-}"
  _agentguard_telemetry_knob max AGENTGUARD_TELEMETRY_MAX_PAYLOAD_CHARS 1048576
  _agentguard_telemetry_knob field_kb AGENTGUARD_TELEMETRY_MAX_FIELD_KB 64
  # The jq program trims oversized tool output fields and then applies the
  # payload cap to what remains, so it must see the whole payload to keep it
  # parseable. The shell only cuts input past a hard bound that limits jq's
  # work: 8 MiB, or the payload cap when that is larger.
  bound=8388608
  [ "$max" -le "$bound" ] || bound=$max
  rawlen="${#raw}"
  if [ "$rawlen" -gt "$bound" ]; then
    # Keep a bounded prefix instead of nothing: the record still shows what
    # the call was, and the original length documents the truncation. Hook
    # records only read identity fields from the payload; a truncated payload
    # no longer parses, which leaves those fields to the event record.
    truncated="$rawlen"
    raw="${raw:0:max}"
  elif [ "$kind" = event ]; then
    # Only an event payload longer than the smaller of the two caps can need
    # the size bounds. Decide on bytes: a locale's character count can be
    # lower than the characters jq sees (jq turns each invalid byte into
    # U+FFFD), but bytes never are. No locale encodes a character in more
    # than 6 bytes, so a payload under a sixth of the cap in characters (most
    # records) skips the byte count.
    limit=$max
    [ "$field_kb" -eq 0 ] || [ $((field_kb * 1024)) -ge "$limit" ] || limit=$((field_kb * 1024))
    if [ $((rawlen * 6)) -gt "$limit" ]; then
      _hook_telemetry_bytes rawbytes "$raw"
      if [ "$rawbytes" -gt "$limit" ]; then
        # Wrap the record program, unchanged, in the bounds stage, read from
        # its own file only here so no other hook parses it (see the file's
        # header). The raw payload is re-joined from the same field stream
        # the record program reads. Should the file be unreadable, the record
        # is still written, untrimmed. Only event records get here, and the
        # error-tail step above only extends hook records, so the two
        # wrappers never stack.
        trim_def=''
        IFS= read -r -d '' trim_def <"$_AGENTGUARD_LIB_DIR/telemetry-trim.jq" 2>/dev/null
        if [ -n "$trim_def" ]; then
          # shellcheck disable=SC2016 # jq variables, not shell expansions.
          program="$trim_def"'(split("\u001f")[7:] | join("\u001f")) as $raw
            | ('"$program"') | trim_record($raw)'
        fi
      fi
    fi
  fi

  # Exiting anyway, so neither the restrictive umask nor noclobber can leak
  # into caller state. The umask keeps records (which can hold secrets from
  # tool output) owner-only. A root on a shared path (an override under /tmp,
  # a shared XDG_STATE_HOME) could hold a session directory or temp file that
  # another user pre-planted, so records are only written into a real
  # directory this user owns, and noclobber opens the temp file O_EXCL rather
  # than following a symlink planted at its name.
  umask 077
  set -C
  # Check every directory AgentGuard owns below the root before creating
  # anything inside it (the root itself may legitimately be reached through a
  # user's own symlinked state dir).
  [ -d "$root/sessions" ] || mkdir -p "$root/sessions" 2>/dev/null || [ -d "$root/sessions" ] || return 0
  [ ! -L "$root/sessions" ] && [ -O "$root/sessions" ] || return 0
  [ -d "$root/sessions/$agent" ] || mkdir "$root/sessions/$agent" 2>/dev/null || [ -d "$root/sessions/$agent" ] || return 0
  [ ! -L "$root/sessions/$agent" ] && [ -O "$root/sessions/$agent" ] || return 0
  [ -d "$dir" ] || mkdir "$dir" 2>/dev/null || [ -d "$dir" ] || return 0
  [ ! -L "$dir" ] && [ -O "$dir" ] || return 0
  stem="$end_us-$$-${hook#agent-hook-}"
  tmp="$dir/.$stem.tmp"
  _hook_telemetry_field ctx "$_HOOK_CTX"
  _hook_telemetry_field cmd "${AGENTGUARD_CMD_TRIMMED:-}"
  _hook_telemetry_field files "${AGENTGUARD_EDIT_FILES:-}"
  _hook_telemetry_field server "${_HOOK_MCP_SERVER:-}"
  printf -v fields '%s\x1f%s\x1f%s\x1f%s\x1f%s\x1f%s\x1f%s\x1f%s' \
    "$_HOOK_TELEMETRY_BLOCKS" \
    "$_HOOK_TELEMETRY_WARNINGS" \
    "$_HOOK_TELEMETRY_REMINDERS" \
    "$ctx" \
    "$cmd" \
    "$files" \
    "$server" \
    "$raw"
  # stderr: restoring an uninstalled caller LC_ALL makes bash print a
  # setlocale warning. On failure, keep what is not text (tool, times,
  # outcome) rather than store a credential or lose the record.
  _hook_telemetry_redact pwd 2>/dev/null || pwd=''
  _hook_telemetry_redact fields 2>/dev/null ||
    fields=$'\x1f\x1f\x1f\x1f[unredacted text dropped]\x1f\x1f\x1f'
  # The group's stderr redirect also covers a failed `>"$tmp"` open (an
  # unwritable or read-only tree), whose message would otherwise reach the
  # host beside a block reason. `--rawfile`, not -R: jq's -R checks UTF-8 per
  # ~4 KiB read and turns a character split across two reads into U+FFFD.
  {
    printf '%s' "$fields" |
      jq -nc --rawfile fields /dev/stdin \
        --arg schema "$_AGENTGUARD_TELEMETRY_SCHEMA" \
        --arg kind "$kind" \
        --arg sec "${end_us:0:${#end_us}-6}" \
        --arg frac "${end_us: -6}" \
        --arg agent "$agent" \
        --arg key "$key" \
        --arg state_key "$_HOOK_SESSION_KEY" \
        --arg launcher "${AGENTGUARD_SESSION_ID:-}" \
        --arg event "$event" \
        --arg hook "$hook" \
        --arg pwd "$pwd" \
        --arg host "${HOSTNAME:-}" \
        --arg pid "$$" \
        --arg ppid "$_HOOK_HOST_PID" \
        --arg status "$status" \
        --arg duration "$duration" \
        --arg input_status "$_HOOK_INPUT_STATUS" \
        --arg signal "$_HOOK_SIGNAL" \
        --arg timeouts "$_HOOK_TELEMETRY_TIMEOUTS" \
        --arg truncated "$truncated" \
        --arg max "$max" \
        --arg field_max "$((field_kb * 1024))" \
        --arg decision "$_HOOK_TELEMETRY_DECISION" \
        --argjson phases "$phases" \
        --argjson phases_off "$phases_off" \
        --argjson hm_exit "${_HOOK_HM_RAN_RC:-null}" \
        ${extra_args[@]+"${extra_args[@]}"} \
        "\$fields | $program" >"$tmp" &&
      mv -f "$tmp" "$dir/$stem.json"
  } 2>/dev/null
  [ -e "$tmp" ] && rm -f "$tmp" 2>/dev/null
  return 0
}

# Last line: the whole file was read (see _hook_load_module).
_HOOK_RECORD_MODULE_READY=1
