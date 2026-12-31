# shellcheck shell=bash
# Command guard: the policy behind bin/agent-hook-pre-bash.
#
# Sourced by its launcher in bin/, which picked the directory this file runs
# from (_HOOK_BIN_DIR) and defined _agentguard_cannot_start. The file ends the
# process itself: returning to the launcher refuses the call.

# The library caches the payload here; an inherited value is not this call's.
unset _HOOK_INPUT
# shellcheck source=guard-limit.sh
source "$_HOOK_BIN_DIR/../lib/agentguard/guard-limit.sh" ||
  _agentguard_cannot_start 'cannot load guard-limit.sh'
_hook_limit_time 75
# shellcheck source=hook-helpers.sh
source "$_HOOK_BIN_DIR/../lib/agentguard/hook-helpers.sh" ||
  _agentguard_cannot_start 'cannot load AgentGuard hook helpers'
# The fast path below asks for the user's own command runners.
# shellcheck source=runners.sh
source "$_HOOK_BIN_DIR/../lib/agentguard/runners.sh" ||
  _hook_fail_closed 'cannot load runners.sh'

_hook_parse_command
# Commands that ask for "this session" learn here whose shell they run in.
_hook_note_ask "$AGENTGUARD_CMD_TRIMMED"

_pre_bash_git_env_forces_classifier() {
  # Git env can redirect even a plain `git status --short` to a configured
  # protected bare repo or override untracked behavior, so keep those cases on
  # the full scanner that understands ambient Git state.
  [ -n "${GIT_DIR:-}" ] && return 0
  [ -n "${GIT_WORK_TREE:-}" ] && return 0

  local count="${GIT_CONFIG_COUNT:-}" key_name value_name key value i
  [[ "$count" =~ ^[0-9]+$ ]] || return 1

  for ((i = 0; i < count; i++)); do
    key_name="GIT_CONFIG_KEY_$i"
    value_name="GIT_CONFIG_VALUE_$i"
    key="${!key_name-}"
    value="${!value_name-}"
    [ "$key" = "status.showUntrackedFiles" ] || continue
    case "$value" in
      no | false | 0)
        ;;
      *)
        return 0
        ;;
    esac
  done

  return 1
}

_pre_bash_safe_git_status_command() {
  local text="$1" word status_seen=0 status_mode=0 i
  local -a words=()

  # Keep this parser intentionally narrower than Bash. Anything needing
  # quoting, globbing, pathspecs, or config/env interpretation stays on the
  # full classifier path.
  case "$text" in
    *"'"* | *\"* | *\\* | *"["* | *"]"* | *"*"* | *"?"*)
      return 1
      ;;
  esac
  _pre_bash_git_env_forces_classifier && return 1

  read -r -a words <<<"$text"
  [ "${#words[@]}" -ge 3 ] || return 1

  word="${words[0]}"
  [[ "$word" =~ ^.*/ ]] && word="${word:${#BASH_REMATCH[0]}}"
  [ "$word" = "git" ] || return 1

  i=1
  while [ "$i" -lt "${#words[@]}" ]; do
    word="${words[$i]}"
    case "$word" in
      --no-optional-locks | --no-pager)
        i=$((i + 1))
        ;;
      status)
        status_seen=1
        i=$((i + 1))
        break
        ;;
      *)
        return 1
        ;;
    esac
  done
  [ "$status_seen" -eq 1 ] || return 1

  while [ "$i" -lt "${#words[@]}" ]; do
    word="${words[$i]}"
    case "$word" in
      --short | -s | -sb | -bs | --porcelain | --porcelain=v1 | --porcelain=v2)
        # Require an explicit machine/short output mode so a bare `git status`
        # cannot inherit a config that performs an expensive untracked scan.
        status_mode=1
        ;;
      --branch | -b | --show-stash | --ahead-behind | --no-ahead-behind | \
        --renames | --no-renames | --find-renames | --find-renames=* | \
        --ignore-submodules | --ignore-submodules=*)
        ;;
      --untracked-files=no | --untracked-files=never | --untracked=no | \
        --untracked=never | -uno)
        ;;
      *)
        return 1
        ;;
    esac
    i=$((i + 1))
  done

  [ "$status_mode" -eq 1 ]
}

_pre_bash_needs_classifier() {
  local text="$1" word _rest

  # Keep the common "plain inspection command" path cheap. Shell control
  # syntax, nesting, heredocs, and escapes still go through the full classifier;
  # otherwise only the actual leading command word decides. This keeps commands
  # like `rg sley_hook_lint_file` or `sed ...agent-hook-pre-bash` fast without
  # weakening guarded top-level commands such as `sley`, `bash`, or `rm`.
  case "$text" in
    *\$\(* | *\`* | *\<\(* | *\>\(* | *\<\<* | *\&\&* | *\|\|* | \
      *";"* | *"|"* | *"!"* | *"{"* | *"}"* | *"("* | *")"* | *\\* | *$'\n'*)
      return 0
      ;;
  esac
  # A lone `&` ends a command just like `;`, so `true & git reset --hard`
  # must not be judged by its first word. Only the redirection forms `>&`,
  # `<&`, and `&>` keep the fast path, which keeps `2>&1` cheap.
  local lone_ampersand='(^|[^<>])&($|[^>])'
  [[ "$text" =~ $lone_ampersand ]] && return 0

  read -r word _rest <<<"$text"
  [ -n "$word" ] || return 1
  # Quoted or escaped words already went to the classifier above, so no
  # quote or backslash stripping is needed here.
  case "$word" in
    *=* | *"'"* | *\"* | *\\*)
      return 0
      ;;
  esac
  # Basename via an anchored regex: `${word##*/}` is quadratic in the word
  # length, and this runs on every command before any size limit.
  [[ "$word" =~ ^.*/ ]] && word="${word:${#BASH_REMATCH[0]}}"

  case "$word" in
    git)
      _pre_bash_safe_git_status_command "$text" && return 1
      return 0
      ;;
    grep | find | git-absorb | sl | sley | \
      rm | sudo | doas | kill | pkill | killall | chmod | \
      vim | vi | nvim | view | nano | pico | joe | micro | emacs | \
      man | info | top | htop | btop | atop | gdb | lldb | watch | \
      bash | dash | ksh | sh | zsh | fish | env | eval | exec | \
      coproc | time | command | builtin | noglob | nocorrect | \
      nohup | nice | ionice | setsid | stdbuf | caffeinate | timeout | xargs)
      return 0
      ;;
    *pr-watch)
      # A `git-pr-watch` launch needs the classifier to see how it runs
      # (`git pr-watch` already goes there as a git command).
      case "$text" in
        *pr-watch*-w*) return 0 ;;
      esac
      return 1
      ;;
    wait-until)
      # Only a --cmd probe runs a command. Any quote could spell the
      # option in pieces (`--c""md`), so quoted text goes to the full
      # classifier too; plain --file/--pattern/--pid waits stay cheap.
      case "$text" in
        *cmd* | *"'"* | *\"*) return 0 ;;
      esac
      return 1
      ;;
  esac
  _agentguard_is_runner "$word"
}

# --- Classification bounds ---
# The classifier is a Bash scanner whose cost grows with the command. A
# hook that runs past the host's timeout is a non-blocking error there, so
# the command would run unguarded. Bound the work and block instead:
# oversized input is refused up front, and a deadline stops long loops and
# blocks when the scan cannot finish. The defaults leave ample headroom:
# a 400-line `python3 -c` script classifies in a few seconds. The limits
# are hook-environment settings; an agent's tool shell cannot reach them.
# Positive integer setting $1, clamped to $3, or the default $2; written to
# the variable named by $4 (no command-substitution fork on this path).
_pre_bash_limit() {
  local value="${1:-}" result="$2"
  case "$value" in
    "" | *[!0-9]* | 0*) ;;
    *)
      result="$3"
      [ "${#value}" -le "${#3}" ] && [ "$value" -le "$3" ] && result="$value"
      ;;
  esac
  printf -v "$4" '%s' "$result"
}
# Bytes, not characters. Some Bash string operations stay superlinear
# however they are written, so the cap bounds their worst case; it is far
# above any command a model emits in one tool call.
_PRE_BASH_MAX_BYTES=262144
_PRE_BASH_MAX_FRAGMENTS=2048
_PRE_BASH_MAX_FRAGMENT_WORDS=2048

_pre_bash_block_unbounded() {
  _hook_block "AgentGuard cannot inspect this command: $1. Split it into smaller commands, or write a long script to a file and run the file."
  _hook_finish
}

# The per-fragment word loops fork per word, so one enormous fragment
# could outlast the deadline between checks. Counting needs no forks.
_pre_bash_check_fragment_limits() {
  local fragment count=0
  local -a words=()
  while IFS= read -r fragment; do
    count=$((count + 1))
    [ "$count" -le "$_PRE_BASH_MAX_FRAGMENTS" ] ||
      _pre_bash_block_unbounded "it has more than $_PRE_BASH_MAX_FRAGMENTS commands"
    read -r -a words <<<"$fragment"
    [ "${#words[@]}" -le "$_PRE_BASH_MAX_FRAGMENT_WORDS" ] ||
      _pre_bash_block_unbounded "one command has more than $_PRE_BASH_MAX_FRAGMENT_WORDS words"
  done <<<"$_HOOK_EXECUTABLE_FRAGMENTS_CACHE_VALUE"
}

# Sets _PRE_BASH_BYTES; a C-locale length counts bytes.
_pre_bash_command_bytes() {
  local LC_ALL=C
  _PRE_BASH_BYTES=${#AGENTGUARD_CMD_TRIMMED}
}

# Refuse a command that is too long to be read in time.
_pre_bash_check_size() {
  _pre_bash_command_bytes 2>/dev/null
  [ "$_PRE_BASH_BYTES" -le "$_PRE_BASH_MAX_BYTES" ] ||
    _pre_bash_block_unbounded "it is larger than $_PRE_BASH_MAX_BYTES bytes"
}

_pre_bash_check_deadline() {
  _agentguard_deadline_ok ||
    _pre_bash_block_unbounded "classification did not finish within ${_PRE_BASH_CLASSIFY_TIMEOUT}s"
}

# --- Long foreground sleep warning ---
# A foreground `sleep N; cat log` holds the whole agent turn for N seconds
# even when the awaited state arrived early, and is the usual cause of tool
# timeouts. Polling the agent's own background-task output this way is
# pointless: the host already notifies when a background task completes.
# This is advice, never a block, and it stays on pure-Bash string work so
# the common path gains no forks.
_PRE_BASH_LONG_SLEEP_MS=60000

# Succeeds when the sleep(1) operands $@ add up to at least the threshold.
# Follows GNU sleep: each operand is a decimal number with an optional
# s/m/h/d suffix, and multiple operands are summed. Anything else (options,
# variables, substitutions) contributes nothing, so unknown input stays
# silent rather than guessing.
_pre_bash_sleep_is_long() {
  local arg int frac mult total=0
  local re='^0*([0-9]*)(\.([0-9]*))?([smhd]?)$'
  for arg in "$@"; do
    # No duration needs this many characters. The cap runs before any
    # string rewrite because the fast path has no command size limit and
    # pattern substitution over a huge operand is superlinear.
    [ "${#arg}" -le 32 ] || continue
    arg="${arg//[\'\"]/}"
    case "$arg" in
      inf | infinity | inf[smhd] | infinity[smhd]) return 0 ;;
    esac
    [[ "$arg" =~ $re ]] || continue
    int="${BASH_REMATCH[1]}"
    frac="${BASH_REMATCH[3]}"
    # Leading zeros are stripped by the regex, so `0` itself leaves an
    # empty integer part; only a bare `.` or suffix has no digits at all.
    [[ "$arg" == *[0-9]* ]] || continue
    # Over nine digits is far past the threshold in any unit; returning
    # early also keeps the millisecond arithmetic below from overflowing.
    [ "${#int}" -le 9 ] || return 0
    case "${BASH_REMATCH[4]}" in
      d) mult=86400 ;;
      h) mult=3600 ;;
      m) mult=60 ;;
      *) mult=1 ;;
    esac
    frac="${frac}000"
    total=$((total + (10#${int:-0} * 1000 + 10#${frac:0:3}) * mult))
    [ "$total" -lt "$_PRE_BASH_LONG_SLEEP_MS" ] || return 0
  done
  return 1
}

# Succeeds when classifier fragment $1 runs as a background job. Fragments
# drop their separators, so look at the rest of its list in the command
# text, up to the next `;` or newline: a lone `&` there (not `&&`, `>&`,
# or `&>`) backgrounds the whole and-or list or pipeline, sleep included.
# The splitter cuts `2>&1` at its `&`, leaving the fragment ending in `>`
# and the text resuming at `&1`; that remnant belongs to the redirection.
# A grouped fragment such as `(sleep 300` is judged after the group's
# close. Heuristic by design: it finds the fragment's first occurrence and
# ignores quoting after it, and either miss only changes advice. Only
# reached after a long sleep matched. `%%` with a trailing `*` is used for
# every search because `#*` prefix removal is quadratic in the offset.
_pre_bash_fragment_backgrounded() {
  local frag="$1" text="$AGENTGUARD_CMD_TRIMMED" before rest
  local dangling_re='^&[^[:space:];&|<>]*'
  local lone_re='(^|[^&<>])&($|[^&>])'
  before="${text%%"$frag"*}"
  [ "${#before}" -lt "${#text}" ] || return 1
  rest="${text:$((${#before} + ${#frag}))}"
  case "$frag" in
    *[\<\>])
      [[ "$rest" =~ $dangling_re ]] && rest="${rest:${#BASH_REMATCH[0]}}"
      ;;
    "("* | "{"*)
      before="${rest%%[\)\}]*}"
      rest="${rest:$((${#before} + 1))}"
      ;;
  esac
  rest="${rest%%[;$'\n']*}"
  [[ "$rest" =~ $lone_re ]]
}

_pre_bash_warn_long_sleep() {
  _hook_tool_runs_in_background && return 0
  local agent longer='use your runtime'"'"'s background execution if it has one (e.g. Claude Code run_in_background)'
  _hook_agent_name agent
  # shellcheck disable=SC2016 # Backticks are literal Markdown for the agent.
  [ "$agent" != pi ] || longer='give `wait-until` a larger --timeout, in the foreground,'
  # shellcheck disable=SC2016 # Backticks are literal Markdown for the agent.
  _hook_warn 'Long foreground sleep (60s or more) blocks this agent turn. To wait for a concrete condition, use `wait-until` (e.g. `wait-until --file PATH --timeout 90`, or --pattern/--in, --pid, --cmd). For a longer wait, '"$longer"' instead of a long foreground sleep or polling your own output files.'
}

# --- Printed credentials ---
# Cheap text check: whether command $1 could print a credential from the
# environment or a token file. guard-credential-print.sh decides; it runs only
# for the few commands that pass here.
_pre_bash_may_print_credentials() {
  local text="$1" re
  local start='(^|[^[:alnum:]_.$-])' end=$'[[:blank:]]*($|[;|&<>()}"\'`\n])'
  # Bytes for a long text: in UTF-8 the match below for `ps` takes a minute on a
  # megabyte. A letter beyond ASCII then ends a word, so more texts pass here.
  if [ "${#text}" -gt 65536 ]; then local LC_ALL=C; fi
  case "$text" in
    */environ* | *printenv* | *show-env* | *showenv* | *hosts.yml* | *.config/gh* | \
      *'auth token'* | *'auth status'*-*t*)
      return 0
      ;;
  esac
  case "$text" in
    *env*)
      re="${start}env($end|[[:blank:]]+(-|[0-9]>))"
      [[ "$text" =~ $re ]] && return 0
      ;;
  esac
  case "$text" in
    *export* | *declare* | *typeset* | *set*)
      re="${start}(export|set|declare|typeset)($end|[[:blank:]]+-[A-Za-z]*[px])"
      [[ "$text" =~ $re ]] && return 0
      ;;
  esac
  case "$text" in
    *echo*'$'* | *print*'$'*)
      # Which variables hold a credential is decided later; its name usually
      # says so.
      re='\$\{?[A-Za-z0-9_]*(TOKEN|KEY|SECRET|PASS|PAT|CRED|AUTH)[A-Za-z0-9_]*(\}|:?-|[^A-Za-z0-9_]|$)'
      [[ "$text" =~ $re ]] && return 0
      ;;
  esac
  case "$text" in
    *ps[[:blank:]]*)
      re="${start}ps([[:blank:]]+[^[:blank:]|;&]+){0,6}[[:blank:]]+([A-Za-z]*e[A-Za-z]*|-[A-Za-z]*E[A-Za-z]*)($end|[[:blank:]])"
      [[ "$text" =~ $re ]] && return 0
      ;;
  esac
  return 1
}

_HOOK_CREDENTIAL_PRINT_LOADED=''
if _pre_bash_may_print_credentials "$AGENTGUARD_CMD_TRIMMED"; then
  _pre_bash_check_size
  # The classifier finds a command behind its wrappers. Source it here and not
  # in a function, where its tables (`declare -A`) would be local.
  # shellcheck source=hook-command-classifier.sh
  source "$_HOOK_BIN_DIR/../lib/agentguard/hook-command-classifier.sh" ||
    _hook_fail_closed 'cannot load hook-command-classifier.sh'
  _hook_load_module _HOOK_CREDENTIAL_PRINT_LOADED guard-credential-print.sh _HOOK_CREDENTIAL_PRINT_MODULE_READY ||
    _hook_fail_closed 'cannot load guard-credential-print.sh'
  _credential_print_block "$AGENTGUARD_CMD_TRIMMED"
fi

if _pre_bash_needs_classifier "$AGENTGUARD_CMD_TRIMMED"; then
  _pre_bash_check_size
  # Loading the classifier and splitting the command is its own audit
  # phase, apart from the guards that then read the split fragments.
  _hook_phase classify
  # A failed source would leave every guard below calling missing
  # functions, which Bash reports and then continues past to an allow.
  # shellcheck source=hook-command-classifier.sh
  declare -F _fragment_command_index_from_words >/dev/null ||
    source "$_HOOK_BIN_DIR/../lib/agentguard/hook-command-classifier.sh" ||
    _hook_fail_closed 'cannot load hook-command-classifier.sh'
  _pre_bash_limit "${AGENTGUARD_CLASSIFY_TIMEOUT:-}" 30 3600 _PRE_BASH_CLASSIFY_TIMEOUT
  # A user who gives the classification more time gives it to the guard.
  [ "$_PRE_BASH_CLASSIFY_TIMEOUT" -le 30 ] ||
    _hook_limit_time "$((_PRE_BASH_CLASSIFY_TIMEOUT < 495 ? _PRE_BASH_CLASSIFY_TIMEOUT + 45 : 540))"
  _AGENTGUARD_DEADLINE=$((SECONDS + _PRE_BASH_CLASSIFY_TIMEOUT))
  _hook_cache_executable_fragments "$AGENTGUARD_CMD_TRIMMED"
  _pre_bash_check_deadline
  _pre_bash_check_fragment_limits
  _hook_phase policy
else
  # A fast-path command is one simple command with no separators, so a
  # leading `sleep` (bare or by absolute path; `./sleep` is some other
  # program) is in the foreground. The case match keeps every other
  # command free of the word split, and the length cap keeps a huge
  # fast-path command (no size limit applies here) from being split.
  case "$AGENTGUARD_CMD_TRIMMED" in
    sleep[[:space:]]* | /*/sleep[[:space:]]*)
      if [ "${#AGENTGUARD_CMD_TRIMMED}" -le 4096 ]; then
        read -r -a _pre_bash_words <<<"$AGENTGUARD_CMD_TRIMMED"
        [[ "${_pre_bash_words[0]}" =~ ^(/.*/)?sleep$ ]] &&
          _pre_bash_sleep_is_long "${_pre_bash_words[@]:1}" &&
          _pre_bash_warn_long_sleep
      fi
      ;;
  esac
  _hook_limit_time 540
  _hook_source_extensions
  _hook_finish
fi

# --- Commit-authoring helpers ---

_sl_amend_message_option_fragment() {
  local fragment="$1"
  _command_subcommand_has_option "$fragment" "sl" "amend" "-m" && return 0
  _command_subcommand_has_option "$fragment" "sl" "amend" "--message" && return 0
  _command_subcommand_has_option "$fragment" "sl" "amend" "-l" && return 0
  _command_subcommand_has_option "$fragment" "sl" "amend" "--logfile" && return 0
  _command_subcommand_has_option "$fragment" "sl" "amend" "-e" && return 0
  _command_subcommand_has_option "$fragment" "sl" "amend" "--edit" && return 0
  return 1
}

_sl_dir_has_pending_changes() {
  local run_dir="$1" status
  [ -d "$run_dir/.sl" ] || return 1
  status=$(sl --cwd "$run_dir" status 2>/dev/null) || return 0
  [ -n "$status" ]
}

_sl_fragment_effective_dir_for() {
  local fragment="$1" subcommand="$2"
  _command_subcommand_effective_dir "$fragment" "sl" "$subcommand" || printf '%s' "$PWD"
}

_sl_rewrites_commit_fragment() {
  local fragment="$1"

  _command_subcommand_is "$fragment" "sl" "metaedit" && return 1

  if _command_subcommand_is "$fragment" "sl" "amend"; then
    local amend_dir
    amend_dir=$(_sl_fragment_effective_dir_for "$fragment" "amend")
    if _sl_amend_message_option_fragment "$fragment" &&
      ! _sl_dir_has_pending_changes "$amend_dir"; then
      return 1
    fi
    return 0
  fi

  _command_subcommand_is "$fragment" "sl" "commit" "absorb" "record" "continue" "fold" "split" &&
    return 0

  if _command_subcommand_is "$fragment" "sl" "backout"; then
    _command_subcommand_has_option "$fragment" "sl" "backout" "--no-commit" && return 1
    return 0
  fi

  if _command_subcommand_is "$fragment" "sl" "graft"; then
    _command_subcommand_has_option "$fragment" "sl" "graft" "--abort" && return 1
    _command_subcommand_has_option "$fragment" "sl" "graft" "-n" && return 1
    _command_subcommand_has_option "$fragment" "sl" "graft" "--dry-run" && return 1
    return 0
  fi

  if _command_subcommand_is "$fragment" "sl" "import"; then
    _command_subcommand_has_option "$fragment" "sl" "import" "--no-commit" && return 1
    return 0
  fi

  if _command_subcommand_is "$fragment" "sl" "rebase"; then
    _command_subcommand_has_option "$fragment" "sl" "rebase" "-a" && return 1
    _command_subcommand_has_option "$fragment" "sl" "rebase" "--abort" && return 1
    _command_subcommand_has_option "$fragment" "sl" "rebase" "--quit" && return 1
    return 0
  fi

  if _command_subcommand_is "$fragment" "sl" "histedit"; then
    _command_subcommand_has_option "$fragment" "sl" "histedit" "--abort" && return 1
    _command_subcommand_has_option "$fragment" "sl" "histedit" "--show-plan" && return 1
    _command_subcommand_has_option "$fragment" "sl" "histedit" "--edit-plan" && return 1
    return 0
  fi

  return 1
}

_vcs_authoring_fragment() {
  local fragment="$1" cw

  _fragment_command_word "$fragment" cw || return 1
  case "$cw" in
    git | */git)
      _git_subcommand_is "$fragment" "commit"
      ;;
    sl | */sl)
      _sl_rewrites_commit_fragment "$fragment"
      ;;
    *)
      return 1
      ;;
  esac
}

_vcs_authoring_in_executable_text() {
  local text="$1" depth="${2:-0}" fragment

  while IFS= read -r fragment; do
    _agentguard_deadline_ok || return 1
    _vcs_authoring_fragment "$fragment" && return 0
  done < <(_hook_executable_fragments "$text" "$depth")

  return 1
}

_vcs_authoring_in_shell_expansions() {
  local text="$1" depth="${2:-0}" code
  _hook_code_text "$text"
  code="$_HOOK_CODE_TEXT"
  _scan_vcs_authoring_expansions "$code" "$depth" && return 0
  _has_original_text "$text" "$code" &&
    _scan_original_text "$text" "$depth" _scan_vcs_authoring_expansions "$text" "$depth"
}

_scan_vcs_authoring_expansions() {
  local text="$1" depth="$2" command marked fragment payload

  [ "$depth" -lt 2 ] || return 1

  while IFS= read -r -d '' command; do
    _agentguard_deadline_ok || return 1
    ! _original_command_is_code "$command" "$depth" || continue
    if _may_have_expansion_payloads "$command"; then
      while IFS= read -r -d '' payload; do
        _vcs_authoring_in_executable_text "$payload" $((depth + 1)) &&
          return 0
      done < <(_executable_expansion_payloads "$command")
    fi

    while IFS= read -r marked; do
      _agentguard_deadline_ok || return 1
      _fragment_line "$marked" fragment
      if _may_have_structural_payloads "$fragment"; then
        while IFS= read -r payload; do
          _vcs_authoring_in_shell_expansions "$payload" $((depth + 1)) &&
            return 0
        done < <(_structural_shell_payloads "$fragment")
      fi
      while IFS= read -r payload; do
        _payload_lines "$payload" payload
        _vcs_authoring_in_shell_expansions "$payload" $((depth + 1)) &&
          return 0
      done < <(_nested_shell_payloads "$marked")
      if _may_have_env_split_payloads "$fragment"; then
        while IFS= read -r payload; do
          _vcs_authoring_in_shell_expansions "$payload" $((depth + 1)) &&
            return 0
        done < <(_env_split_payloads "$fragment")
      fi
    done < <(_split_command_fragments "$command")
  done < <(_hook_command_lines "$text")

  if [[ "$text" == *"<<"* ]]; then
    while IFS= read -r -d '' payload; do
      _vcs_authoring_in_executable_text "$payload" $((depth + 1)) &&
        return 0
    done < <(_active_heredoc_payloads "$text")
  fi

  return 1
}

# Whether the text can name a command that _vcs_authoring_fragment looks for. The
# scan for those walks the whole command again, which most commands need not pay
# for. "Yes" may be wrong, "no" never: before a word is compared it loses only
# quotes, backslashes, and the `$` of `$'...'`, so the letters of its name are in
# the text, in order, with nothing else between them.
_may_author_commits() {
  # Bytes: in a UTF-8 locale, some systems match nothing after an invalid one.
  local LC_ALL=C
  local q="[\\\\'\"\$]*"
  local sl="s${q}l" git="g${q}i${q}t" commit="c${q}o${q}m${q}m${q}i${q}t"
  # Letters may stand right before the name: `env -Ssl commit` runs sl.
  [[ "$1" =~ $sl($|[^A-Za-z0-9_]) ]] && return 0
  [[ "$1" =~ $git && "$1" =~ $commit ]]
}

_command_text_has_shell_expansion() {
  case "$1" in
    *\$\(* | *\`* | *\<\(* | *\>\(* | *\<\<*)
      return 0
      ;;
  esac
  return 1
}

# --- Bulk guard classification ---
# Performance optimization: the original code ran 13+ independent guard
# functions, each iterating all cached fragments and calling
# _fragment_command_word (~20ms per call due to tokenizer subshells).
# For a simple `ls -la`, that was 13 × 20ms = ~260ms just for command
# word extraction, plus process substitution overhead per guard.
#
# This single-pass approach iterates fragments once, extracts the command
# word once per fragment, and dispatches all guards from a case statement.
# Guards that need deeper analysis (git subcommands, rm flags, kill signals)
# only fire when the command word matches their target — which is rare for
# the vast majority of agent commands. Non-matching commands (ls, echo, cat,
# etc.) fall through the case statement in ~0ms after the single
# _fragment_command_word call.
#
# Results are stored in _GUARD_* variables (0/1 for boolean guards, ""
# or "block"/"warn" for classification guards) and applied after the
# function returns so block/warn messages maintain the same order as the
# original sequential checks.
#
# The plain-command prefilter above means commands like fd/rg/sed/cat/ls skip
# this classifier entirely. This dispatcher is still worth keeping for the
# conservative path, but it intentionally duplicates some policy parsing from
# hook-command-classifier.sh to avoid re-tokenizing each fragment per guard.
# If future changes add or move guard logic, keep that single-pass constraint
# in mind and run the broad pre-bash guard suites; otherwise it is easy to
# regain latency or leave the fast dispatcher out of sync with the helpers.

# The grep guard's second look (hook-grep-mask.sh) is sourced only when a grep
# already looks recursive and has a form that the scan can get wrong. A module that
# fails to load or define the function makes _hook_lazy_call report an
# internal error and fail: the block stays and the hook fails closed.
_HOOK_GREP_MASK_LOADED=''
# shellcheck disable=SC2329 # Called by name through _hook_lazy_call.
_hook_load_grep_mask() {
  _hook_load_module _HOOK_GREP_MASK_LOADED hook-grep-mask.sh _HOOK_GREP_MASK_MODULE_READY
}
_grep_mask_clears() { _hook_lazy_call _hook_load_grep_mask _grep_mask_clears "$@"; }
_grep_stop_is_wrong() { _hook_lazy_call _hook_load_grep_mask _grep_stop_is_wrong "$@"; }

# The check of recursive `rm` commands (guard-recursive-rm.sh), sourced and called
# the same way.
_HOOK_RECURSIVE_RM_LOADED=''
# shellcheck disable=SC2329 # Called by name through _hook_lazy_call.
_hook_load_recursive_rm() {
  _hook_load_module _HOOK_RECURSIVE_RM_LOADED guard-recursive-rm.sh _RECURSIVE_RM_MODULE_READY
}
_recursive_rm_check() { _hook_lazy_call _hook_load_recursive_rm _recursive_rm_check "$@"; }

# Whether text $1 holds the name of a command whose use can be refused for the
# harm it does, in any place.
_pre_bash_names_guarded() {
  case "$1" in
    *git* | *rm* | *sudo* | *doas* | *kill* | *find* | *grep* | *chmod*) return 0 ;;
  esac
  return 1
}

# Set _PRE_BASH_JOINED to the fragments that read differently when their words end
# where the shell ends them (see _fragment_joined), each behind a line break. The
# guards judge them besides the others, so they can only add to what is found.
#
# Not for a command that holds `#` or `<<`: with a comment or a here-document its
# fragments can hold lines of that text, and a `)` in one would make a command of
# what follows. The guards judge these as they stand: line breaks within quotes are
# spaces by now, so splitting again would find commands in plain text.
_PRE_BASH_JOINED=''
_pre_bash_join_fragments() {
  local fragment joined glued='[^[:space:]<>&0-9][0-9]*[<>]|\$\('
  _PRE_BASH_JOINED=''
  case "$AGENTGUARD_CMD_TRIMMED" in *'#'* | *'<<'*) return 0 ;; esac
  while IFS= read -r fragment; do
    _agentguard_deadline_ok || break
    # The second look at the names: one within a substitution was judged before.
    if [[ "$fragment" =~ $glued ]] && _pre_bash_names_guarded "$fragment" &&
      _fragment_joined "$fragment" joined && _pre_bash_names_guarded "$joined"; then
      _PRE_BASH_JOINED+=$'\n'"$joined"
    fi
  done <<<"$_HOOK_EXECUTABLE_FRAGMENTS_CACHE_VALUE"
}

_hook_run_guards() {
  _GUARD_GREP_RECURSIVE=0
  _GUARD_FIND_BLOCK=0
  _GUARD_GIT_ABSORB=0
  _GUARD_SUDO=0
  _GUARD_GIT_RESET_HARD=0
  _GUARD_GIT_CLEAN_FORCE=0
  _GUARD_GIT_PUSH_FORCE=0
  _GUARD_GIT_PUSH_MIRROR=0
  _GUARD_GIT_PUSH_PRUNE=0
  _GUARD_TTY_REQUIRED=0
  _GUARD_GIT_COMMIT=0
  _GUARD_VCS_AUTHORING_IN_EXPANSION=0
  _GUARD_RM_FRAGMENTS=()
  _GUARD_KILL=""
  _GUARD_CHMOD=""
  _GUARD_LONG_SLEEP=0

  [ -n "${_HOOK_EXECUTABLE_FRAGMENTS_CACHE_VALUE:-}" ] || return 0

  local frag cw word i grep_recursive fragments="$_HOOK_EXECUTABLE_FRAGMENTS_CACHE_VALUE"
  local -a words=()

  _pre_bash_join_fragments
  fragments+="$_PRE_BASH_JOINED"

  while IFS= read -r frag; do
    [ -n "$frag" ] || continue
    _agentguard_deadline_ok || break
    # The first command of `case $(uname) in Linux) rm ...` is not at the start of its
    # fragment.
    case "$frag" in 'case '*rm*) _GUARD_RM_FRAGMENTS+=("$frag") ;; esac

    # Most fragments in compound inspection commands are plain words. Keep
    # those in the current shell: command substitution plus the recursive
    # tokenizer once per fragment otherwise makes hook latency scale in
    # process startups. Direct commands with inert quoted argv stay cheap;
    # wrappers and executable shell syntax use the conservative parser.
    if _agentguard_direct_simple_fragment_command_word "$frag" cw ||
      { _agentguard_command_text_is_plain_fragment "$frag" &&
        _agentguard_plain_fragment_command_word "$frag" cw; }; then
      :
    else
      _fragment_command_word "$frag" cw || continue
    fi

    # Sudo/doas: agents have no legitimate need for root privilege escalation.
    # _fragment_command_word skips privilege wrappers transparently, so we
    # check the token preamble (everything before the real command index)
    # directly. String prefilter avoids paying for tokenization on fragments
    # that don't contain sudo/doas at all.
    if [ "$_GUARD_SUDO" -eq 0 ]; then
      case "$frag" in
        *sudo* | *doas*)
          words=()
          _fragment_token_words "$frag" words
          local ci
          _fragment_command_index "$frag" ci || ci=${#words[@]}
          for ((i = 0; i < ci; i++)); do
            _word_is_privilege_wrapper "${words[$i]:-}" && {
              _GUARD_SUDO=1
              break
            }
          done
          ;;
      esac
    fi

    case "$cw" in
      # Block grep -r/grep -R — they don't respect .ignore rules and will
      # crawl into large repos. Use rg instead.
      grep | */grep)
        if [ "$_GUARD_GREP_RECURSIVE" -eq 0 ]; then
          # Tokenize quote-aware like the sibling guards: naive
          # word-splitting flags `grep "foo -r" file` (the `"foo` / `-r"`
          # fragments trip the recursive test) while the shell passes
          # `foo -r` as one inert operand. Tokens arrive de-quoted, so a
          # bare `grep "-r"` still matches (the shell strips those quotes
          # too, and grep really receives `-r`).
          words=()
          _fragment_token_words "$frag" words
          grep_recursive=0
          _grep_words_recursive 0 "${words[@]}" && grep_recursive=1
          # A `-r` inside a substitution belongs to the command it runs
          # (`grep X <(sl cat -r REV f)`), which is classified as its own
          # fragment. When the scan above flags one, rescan with the
          # substitutions masked out (_grep_mask_clears); the builtin match
          # keeps every other fragment off the mask. The rescan can only
          # clear a block, never add one.
          # shellcheck disable=SC2016 # Literal substitution openers.
          if [ "$grep_recursive" -eq 1 ]; then
            case "$frag" in
              *'$('* | *'<('* | *'>('* | *'`'*)
                _grep_mask_clears "$frag" && grep_recursive=0
                ;;
            esac
          fi
          # Three more forms that the scan misreads; see _grep_stop_is_wrong,
          # which can only clear a block, too.
          # shellcheck disable=SC2016 # Literal substitution openers.
          if [ "$grep_recursive" -eq 1 ]; then
            case "$frag" in
              *' "\-'* | 'xargs -'* | *'=$('*' grep '* | *'=`'*' grep '*)
                _grep_stop_is_wrong "$frag" && grep_recursive=0
                ;;
            esac
          fi
          [ "$grep_recursive" -eq 0 ] || _GUARD_GREP_RECURSIVE=1
        fi
        ;;

      # Block `find` invocations. Bare `find` recursively lists CWD;
      # `find <path>` with a path-like first argument crawls that tree.
      # _fragment_first_arg strips quotes and backslashes, so this catches
      # quoted targets, escaped paths, and variable-based starts like
      # `$HOME`/`${repo}` without tripping on prose such as "find next/prev".
      find | */find)
        if [ "$_GUARD_FIND_BLOCK" -eq 0 ]; then
          local fnext
          fnext=$(_fragment_first_arg "$frag") || {
            _GUARD_FIND_BLOCK=1
            continue
          }
          [[ "$fnext" == [./~*-]* || "$fnext" == \$* ]] && _GUARD_FIND_BLOCK=1
        fi
        ;;

      # Git subcommand guards. Only tokenize for subcommands that need
      # option parsing (clean -f, push --force); absorb, reset, and commit
      # use the classifier's existing subcommand matchers directly.
      git | */git)
        # One tokenization serves every verdict below (absorb, reset,
        # clean, push): the subcommand helpers share this fragment's
        # primed token cache instead of re-tokenizing per check.
        _fragment_prime_token_cache "$frag"
        # `git absorb` leaves fixup commits behind unless the caller runs
        # the matching autosquash rebase; use absorb-and-rebase instead.
        [ "$_GUARD_GIT_ABSORB" -eq 0 ] &&
          _git_subcommand_is "$frag" "absorb" && _GUARD_GIT_ABSORB=1
        # `git reset --hard` discards all uncommitted changes without recovery.
        [ "$_GUARD_GIT_RESET_HARD" -eq 0 ] &&
          _git_subcommand_has_option "$frag" "reset" "--hard" && _GUARD_GIT_RESET_HARD=1
        # `git clean -f` and combined forms (-fd, -df, -fdx, etc.) — deletes
        # untracked files. Dry-run (-n/--dry-run) is never matched.
        if [ "$_GUARD_GIT_CLEAN_FORCE" -eq 0 ] && _git_subcommand_is "$frag" "clean"; then
          words=()
          _fragment_token_words "$frag" words
          _git_subcommand_index "$frag" "clean" i || i=${#words[@]}
          i=$((i + 1))
          while [ "$i" -lt "${#words[@]}" ]; do
            _clean_command_word "${words[$i]}" word
            case "$word" in
              --) break ;;
              --force)
                _GUARD_GIT_CLEAN_FORCE=1
                break
                ;;
              -?*) [[ "${word#-}" == *f* ]] && {
                _GUARD_GIT_CLEAN_FORCE=1
                break
              } ;;
            esac
            ((i++))
          done
        fi
        # `git push --force` / `-f` rewrites remote history without a lease.
        if [ "$_GUARD_GIT_PUSH_FORCE" -eq 0 ] && _git_subcommand_is "$frag" "push"; then
          words=()
          _fragment_token_words "$frag" words
          _git_subcommand_index "$frag" "push" i || i=${#words[@]}
          i=$((i + 1))
          while [ "$i" -lt "${#words[@]}" ]; do
            _clean_command_word "${words[$i]}" word
            case "$word" in
              --) break ;;
              --force)
                _GUARD_GIT_PUSH_FORCE=1
                break
                ;;
              --mirror)
                # --mirror force-overwrites AND prunes every remote ref, so it is
                # remote-destructive even without --force.
                _GUARD_GIT_PUSH_MIRROR=1
                break
                ;;
              --prune)
                # --prune deletes remote refs that have no local counterpart.
                # (Bare --all is NOT guarded: it only pushes branches and is
                # destructive only with --force, which is already caught above.)
                _GUARD_GIT_PUSH_PRUNE=1
                break
                ;;
              --*) ;;
              -?*) [[ "${word#-}" == *f* ]] && {
                _GUARD_GIT_PUSH_FORCE=1
                break
              } ;;
              +?*)
                # A refspec that leads with `+` (e.g. `+main`, `+HEAD:main`,
                # `+refs/heads/x:y`) forces the push without `--force`/`-f`, so it
                # must be caught too. --force-with-lease stays allowed above.
                _GUARD_GIT_PUSH_FORCE=1
                break
                ;;
            esac
            ((i++))
          done
        fi
        # Detect git commit for the public-repo reminder.
        [ "$_GUARD_GIT_COMMIT" -eq 0 ] &&
          _git_subcommand_is "$frag" "commit" && _GUARD_GIT_COMMIT=1
        ;;

      # Standalone git-absorb binary (same policy as `git absorb` subcommand).
      git-absorb | */git-absorb)
        _GUARD_GIT_ABSORB=1
        ;;

      # A recursive `rm` is refused or passes, and never warned about: a warning
      # reaches the agent when the folder is gone. The folders are judged once for
      # the whole command, after this loop. The option can stand anywhere, also in
      # a variable or a brace list.
      rm | */rm)
        case "$frag" in
          *-*[rR]* | *'$'* | *'{'*) _GUARD_RM_FRAGMENTS+=("$frag") ;;
        esac
        ;;

      # Broad process-kill classifier:
      #   block — kill PID 1 (init/launchd)
      #   warn  — kill -9 / SIGKILL (hard kill with no cleanup)
      # Accumulates warn across fragments so a later block is never masked.
      kill | */kill)
        if [ "$_GUARD_KILL" != "block" ]; then
          words=()
          _fragment_token_words "$frag" words
          _fragment_command_index "$frag" i || continue
          i=$((i + 1))
          local has_sigkill=0 first_token=1 operand
          while [ "$i" -lt "${#words[@]}" ]; do
            _clean_command_word "${words[$i]}" word
            case "$word" in
              --)
                # End of options: the rest are PID/target operands. Keep scanning
                # them for catastrophic targets instead of breaking — `kill -- 1`
                # (init), `kill -- -1` (every process / process group), and
                # `kill -- 0` (the caller's whole process group) must all block.
                ((i++))
                while [ "$i" -lt "${#words[@]}" ]; do
                  _clean_command_word "${words[$i]}" operand
                  case "$operand" in
                    0 | 1 | -1) _GUARD_KILL="block" ;;
                  esac
                  ((i++))
                done
                break
                ;;
              -9 | -KILL | -SIGKILL) has_sigkill=1 ;;
              -s | --signal | -n)
                # All take the signal as the NEXT token (bash's `-n` is by
                # number). Consume it so a signal value of 0/1/-1 is not misread
                # as a catastrophic target operand (`kill -n 0 1234`).
                ((i++))
                [ "$i" -lt "${#words[@]}" ] || break
                _clean_command_word "${words[$i]}" word
                case "$word" in KILL | SIGKILL | 9) has_sigkill=1 ;; esac
                ;;
              --signal=KILL | --signal=SIGKILL | --signal=9) has_sigkill=1 ;;
              -1)
                # Target `-1` means "every process the user can signal" (and as
                # root, literally everything) — strictly worse than killing init.
                # It is catastrophic only in operand position; as the FIRST token
                # it is the signal spec (SIGHUP), e.g. `kill -1 1234`, which is
                # harmless, so skip that case.
                [ "$first_token" -eq 0 ] && _GUARD_KILL="block"
                ;;
              -*) ;;
              0 | 1)
                # Target `0` is the caller's entire process group (PID 1 is init).
                # A bare operand is never a signal (signals carry a dash), so both
                # are catastrophic targets regardless of position.
                _GUARD_KILL="block"
                ;;
            esac
            first_token=0
            ((i++))
          done
          [ "$has_sigkill" -eq 1 ] && [ "$_GUARD_KILL" != "block" ] && _GUARD_KILL="warn"
        fi
        ;;

      # killall/pkill affect all matching processes — always warn.
      killall | */killall | pkill | */pkill)
        [ "$_GUARD_KILL" != "block" ] && [ -z "$_GUARD_KILL" ] && _GUARD_KILL="warn"
        ;;

      # World-writable chmod modes:
      #   block — 777/0777 (world read+write+execute)
      #   warn  — 666/0666 or symbolic modes granting world write (o+w, a+w)
      # Accumulates warn across fragments so a later block is never masked.
      chmod | */chmod)
        if [ "$_GUARD_CHMOD" != "block" ]; then
          words=()
          _fragment_token_words "$frag" words
          _fragment_command_index "$frag" i || continue
          i=$((i + 1))
          local found_mode=0
          while [ "$i" -lt "${#words[@]}" ]; do
            _clean_command_word "${words[$i]}" word
            case "$word" in
              --) break ;;
              -*) ;;
              *)
                if [ "$found_mode" -eq 0 ]; then
                  found_mode=1
                  case "$word" in
                    777 | 0777) _GUARD_CHMOD="block" ;;
                    666 | 0666) [ -z "$_GUARD_CHMOD" ] && _GUARD_CHMOD="warn" ;;
                    *o+w* | *a+w* | *o=rw* | *a=rw*) [ -z "$_GUARD_CHMOD" ] && _GUARD_CHMOD="warn" ;;
                  esac
                fi
                ;;
            esac
            ((i++))
          done
        fi
        ;;

      # Block interactive TTY commands — they will silently hang the agent turn.
      # The classifier owns batch-flag exemptions and argument-aware man
      # pager selection. Families without a supported mode still block.
      vim | vi | nvim | view | */vim | */vi | */nvim | */view | \
        nano | pico | joe | micro | */nano | */pico | */joe | */micro | \
        emacs | */emacs | \
        man | info | */man | */info | \
        top | htop | btop | atop | */top | */htop | */btop | */atop | \
        gdb | lldb | */gdb | */lldb | \
        watch | */watch)
        [ "$_GUARD_TTY_REQUIRED" -eq 0 ] &&
          ! _fragment_has_noninteractive_flag "$frag" "$cw" &&
          _GUARD_TTY_REQUIRED=1
        ;;

      # Warn on a long foreground sleep. Operands start after the command
      # index, so wrappers such as `nohup` or `timeout 900` are skipped.
      # A relative path such as `./sleep` names some other program.
      sleep | /*/sleep)
        # The raw word split is a superset of the real operands (wrapper
        # words included), so a short raw total rules the fragment out
        # before paying for tokenization; `sleep 1` loops stay cheap.
        [ "$_GUARD_LONG_SLEEP" -eq 0 ] || continue
        read -r -a words <<<"$frag"
        _pre_bash_sleep_is_long "${words[@]:1}" || continue
        words=()
        _fragment_token_words "$frag" words
        _fragment_command_index "$frag" i || continue
        _pre_bash_sleep_is_long "${words[@]:$((i + 1))}" &&
          ! _pre_bash_fragment_backgrounded "$frag" &&
          _GUARD_LONG_SLEEP=1
        ;;
    esac
  done <<<"$fragments"

  if _command_text_has_shell_expansion "$AGENTGUARD_CMD_TRIMMED" &&
    _may_author_commits "$AGENTGUARD_CMD_TRIMMED" &&
    _vcs_authoring_in_shell_expansions "$AGENTGUARD_CMD_TRIMMED"; then
    _GUARD_VCS_AUTHORING_IN_EXPANSION=1
  fi
}

_hook_run_guards

# --- Apply guard results ---
# Command-detection guards use the classifier's heredoc-aware full-command
# view: prose heredoc bodies stay inert, but executable expansions in active
# heredocs and substitutions still get inspected before the shell can run them.

# Block grep -r/grep -R.
[ "$_GUARD_GREP_RECURSIVE" -eq 1 ] &&
  _hook_block 'use rg instead of grep -r. rg respects .ignore rules and skips large repos automatically.'

# Block find.
[ "$_GUARD_FIND_BLOCK" -eq 1 ] &&
  _hook_block 'use fd instead of find. fd respects .ignore rules and skips large repos automatically.'

# `git absorb-and-rebase` is the safe workflow: it creates the fixups
# and immediately folds them with a non-interactive autosquash rebase. Blocking
# raw absorb prevents agents from leaving loose fixup commits for the user to
# clean up later.
[ "$_GUARD_GIT_ABSORB" -eq 1 ] &&
  _hook_block 'use git absorb-and-rebase instead of git absorb so fixups are autosquashed immediately.'

# A configured protected bare repo can use a broad work tree such as $HOME.
# Any raw untracked scan there asks Git to walk the whole tree, which is slow
# enough to wedge agent turns. Integrations can expose safer front doors; raw
# inspection must be scoped to a pathspec.
_block_protected_bare_git_command "$AGENTGUARD_CMD_TRIMMED"

# Block a recursive rm on dangerous paths.
if [ "${#_GUARD_RM_FRAGMENTS[@]}" -gt 0 ]; then
  _RECURSIVE_RM_REFUSAL=''
  _recursive_rm_check "$AGENTGUARD_CMD_TRIMMED" "${_GUARD_RM_FRAGMENTS[@]}"
  _pre_bash_check_deadline
  [ -z "$_RECURSIVE_RM_REFUSAL" ] || _hook_block "$_RECURSIVE_RM_REFUSAL"
fi

if [ "$_GUARD_VCS_AUTHORING_IN_EXPANSION" -eq 1 ]; then
  _hook_block 'VCS commit-authoring commands inside command substitutions are not allowed. Put literal backticks in single-quoted data, or assign the title/body in a safely quoted script variable before invoking the outer command.'
fi

# Published private details cannot be taken back, so this reminder stays here.
# General guidance on reviews, commit messages, and code style belongs to the
# agent's own rules, and readiness checks to the native Git and Sapling hooks.
if [ "$_GUARD_GIT_COMMIT" -eq 1 ]; then
  _hook_remind 'If this commit targets a public repo, verify no private or environment-specific details leak into staged code, comments, tests, generated files, docs, or the commit message.'
fi

# Block sudo — agents have no legitimate need for root privilege escalation.
[ "$_GUARD_SUDO" -eq 1 ] &&
  _hook_block 'sudo is not allowed. Run privileged commands manually.'

# Block git reset --hard — discards uncommitted changes with no recovery path.
[ "$_GUARD_GIT_RESET_HARD" -eq 1 ] &&
  _hook_block 'git reset --hard discards uncommitted changes permanently. Use git stash or commit first, then reset.'

# Block git clean -f — deletes untracked files permanently.
[ "$_GUARD_GIT_CLEAN_FORCE" -eq 1 ] &&
  _hook_block 'git clean -f deletes untracked files permanently. Review with git clean -n first, then run manually.'

# Block git push --force — rewrites remote history without a lease.
[ "$_GUARD_GIT_PUSH_FORCE" -eq 1 ] &&
  _hook_block 'git push --force rewrites remote history without a lease. Use --force-with-lease for reviewed restacks.'

# Block git push --mirror — force-overwrites and prunes every remote ref.
[ "$_GUARD_GIT_PUSH_MIRROR" -eq 1 ] &&
  _hook_block 'git push --mirror force-overwrites and prunes every remote ref. Run it manually if a full mirror is truly intended.'

# Block git push --prune — deletes remote refs with no local counterpart.
[ "$_GUARD_GIT_PUSH_PRUNE" -eq 1 ] &&
  _hook_block 'git push --prune deletes remote refs that have no local branch. Run it manually if the remote deletion is intended.'

# Block interactive TTY commands — they will silently hang the agent turn.
[ "$_GUARD_TTY_REQUIRED" -eq 1 ] &&
  _hook_block 'This command requires an interactive TTY and will hang. Use a non-interactive alternative (e.g. PAGER=cat, --no-pager, -batch).'

# Broad process kills.
case "$_GUARD_KILL" in
  block)
    _hook_block 'Killing PID 1 (init/launchd) is not allowed.'
    ;;
  warn)
    _hook_warn 'This kill command affects all matching processes. Verify the target is correct before proceeding.'
    ;;
esac

[ "$_GUARD_LONG_SLEEP" -eq 1 ] && _pre_bash_warn_long_sleep

# chmod overreach.
case "$_GUARD_CHMOD" in
  block)
    _hook_block 'chmod 777 grants world read+write+execute access. Use a restrictive mode (e.g. 755, 644).'
    ;;
  warn)
    _hook_warn 'This chmod grants world-write access. Verify the mode and path are intentional.'
    ;;
esac

# --- Watcher launches ---
# `git pr-watch --wait` follows pull-request checks until they finish, and
# the Stop hook counts a live watcher as watching (lib/agentguard/watch.sh).
# That only helps while someone receives its result: a foreground Bash call
# is killed at the host's tool timeout long before the wait ends, and a
# detached run keeps a watcher alive whose exit status nobody receives.
# Only Claude's payload says whether a call runs in the background
# (tool_input.run_in_background), so the foreground warning is Claude's;
# Codex keeps long processes as polled sessions. A detached run is wrong
# everywhere. Advice by default; AGENTGUARD_WATCH_BLOCK=1 blocks instead.
_PRE_BASH_WATCH_ADVISED=''
_pre_bash_watch_advice() {
  local agent how message='' chain='' block=1
  _hook_flag_disabled "${AGENTGUARD_WATCH:-}" && return 0
  _hook_load_watch_github || return 0
  _hook_watch_launch '--wait|-w' git pr-watch || return 0
  _hook_agent_name agent
  case "$agent" in
    # No background mode and no default timeout: the call itself waits.
    pi) how='alone in the foreground and without a timeout' ;;
    *) how="using your shell tool's background or yield option (a long command keeps running as a session you can poll)" ;;
  esac
  # A push or pull-request creation chained with the watcher in one call
  # is checked first: in the foreground the watcher dies at the tool
  # timeout, and in the background post-bash sees the call before the
  # push lands, so nothing is recorded or re-armed. Blocks only on
  # Claude Code, whose payload says how the call runs.
  if _hook_gh_watch_chain chain; then
    # shellcheck disable=SC2016 # Backticks are literal Markdown for the agent.
    if [ "$agent" = claude ]; then
      message="run \`$chain\` in the foreground first, then \`git pr-watch --wait\` as its own Bash call with run_in_background: true. In the foreground the watcher is killed at the tool timeout, and in the background the command runs after this hook has already checked it, so it is neither recorded nor re-armed."
    else
      block=0
      message="run \`$chain\` first, then \`git pr-watch --wait\` as its own call, $how. Chained into one call, the watcher holds the call open, so the push or new pull request is seen only when the watcher ends, too late to be recorded or re-armed."
    fi
  elif [ "$_HOOK_WATCH_DETACHED" = 1 ]; then
    # The remedy is the runtime's own background execution. Muse refuses
    # a bare `&` and suggests `setsid -f`, which detaches just the same.
    # shellcheck disable=SC2016 # Backticks are literal Markdown for the agent.
    if [ "$agent" = claude ]; then
      message='run `git pr-watch --wait` attached, without `&`, nohup, setsid, or disown, as its own Bash call with run_in_background: true.'
    else
      message="run \`git pr-watch --wait\` attached, without \`&\`, nohup, setsid, or disown, $how."
    fi
    message="$message A detached watcher keeps running with nobody receiving its result, yet the Stop hook counts it as watching."
  else
    if [ "$agent" = claude ] && ! _hook_tool_runs_in_background; then
      # shellcheck disable=SC2016 # Backticks are literal Markdown for the agent.
      message='run `git pr-watch --wait` with run_in_background: true. A foreground Bash call is killed at its timeout long before the watch ends, so watching would silently stop. Rerun the watcher alone in the background, then act on its result when the completion notification arrives.'
    fi
  fi
  [ -n "$message" ] || return 0
  _PRE_BASH_WATCH_ADVISED=1
  if [ "$block" = 1 ] && _hook_flag_enabled "${AGENTGUARD_WATCH_BLOCK:-}"; then
    _hook_block "$message"
  else
    _hook_warn "$message"
  fi
}
# Only a command naming the watcher and a `-w`/`--wait` option loads
# watch.sh; a plain mention (`cat pr-watch.log`) costs nothing.
case "$AGENTGUARD_CMD_TRIMMED" in
  *pr-watch*-w*) _pre_bash_watch_advice ;;
esac

# Every guard above may have stopped early at the deadline; a partial scan
# must not allow. Extensions own their latency budget, so they run without
# the deadline.
_pre_bash_check_deadline
unset _AGENTGUARD_DEADLINE

# --- Exit status hidden from the agent ---
# A pipe, `;`, `|| true`, or a later line after a watcher or a merge gives the
# agent another command's exit status (lib/agentguard/hidden-status.sh). Judged
# here, but said after the extensions, so that nothing they say about the call
# is lost: this advice is silent once the call is blocked. It is silent as well
# when the launch advice above already told the agent to run the watcher alone.
#
# It is advice and must never be the reason that a call takes too long. So it
# comes after the last look at the deadline, and gives up after two seconds of
# its own. A command over 8 KiB gets none: some of the text searches take time by
# the square of the length, in steps that no deadline can interrupt.
_pre_bash_judge_hidden_status() {
  local fragment _AGENTGUARD_DEADLINE=$((SECONDS + 2))
  # The size check above counted the bytes.
  [ "$_PRE_BASH_BYTES" -le 8192 ] && _hook_load_hidden_status || return 0
  _HOOK_STATUS_FRAGMENTS=()
  while IFS= read -r fragment; do
    [ -z "$fragment" ] || _HOOK_STATUS_FRAGMENTS+=("$fragment")
  done <<<"${_HOOK_EXECUTABLE_FRAGMENTS_CACHE_VALUE:-}"
  # An extension that judges its own tools replaces what is found here.
  _hook_status_judge _hook_status_direct && _PRE_BASH_HIDDEN_STATUS=("${_HOOK_STATUS_FOUND[@]}")
}
# Builtin matches keep every command without a tool name and an operator free
# of it.
_PRE_BASH_HIDDEN_STATUS=()
case "$AGENTGUARD_CMD_TRIMMED" in
  *pr-watch*-w* | *pr-land*)
    case "$AGENTGUARD_CMD_TRIMMED" in
      *'|'* | *';'* | *$'\n'*) [ -n "$_PRE_BASH_WATCH_ADVISED" ] || _pre_bash_judge_hidden_status ;;
    esac
    ;;
esac

# Agents give this guard 600 seconds.
_hook_limit_time 540
_hook_source_extensions
[ "${#_PRE_BASH_HIDDEN_STATUS[@]}" -eq 0 ] ||
  _hook_status_say hidden-status-note "${_PRE_BASH_HIDDEN_STATUS[@]}"
_hook_finish
