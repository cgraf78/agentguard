#!/usr/bin/env bash
# hook-command-classifier.sh — shallow Bash command classification helpers.
#
# This is intentionally not a full shell parser. Agent hooks need fast,
# conservative classification for guard policies such as nested shell payloads
# and protected bare-Git untracked scans.

# Word helpers below print their result, or with an optional output variable
# name store it there instead. The guards call them several times per word, and
# each `$(...)` capture forked a subshell: three nested forks per
# _clean_command_word were most of the classifier's latency. The stored result
# is exactly what the capture produced, trailing newlines stripped included, so
# both forms agree. Locals carry a per-helper prefix so a caller's output name
# (`word`, `value`) never resolves to the helper's own local. The word helpers
# never touch BASH_REMATCH; the scanners do, and since they now run in the
# caller's shell, callers must read BASH_REMATCH right after their own match
# (every current one does).

# The user's own command runners (runners.sh).
declare -F _agentguard_is_runner >/dev/null ||
  source "${BASH_SOURCE[0]%/*}/runners.sh" || return 1

# Store $2 in the variable named by $1 minus trailing newlines, as `$(...)`
# would have. One-character suffix removal and a trailing-literal match are
# linear, unlike a `%%` over a long run.
_store_captured() {
  local _stc_value="$2"
  while [[ "$_stc_value" == *$'\n' ]]; do
    _stc_value="${_stc_value%$'\n'}"
  done
  printf -v "$1" '%s' "$_stc_value"
}

# Store $2 in the variable named by $1 as above, or print it when $1 is empty.
_emit_result() {
  if [ -n "$1" ]; then
    _store_captured "$1" "$2"
  else
    printf '%s' "$2"
  fi
}

# Look for the quote before removing it: without one, Bash tries every position,
# which took 8 seconds for an assignment of 200 KB.
_strip_outer_quotes() {
  local _soq_value="$1"
  [[ "$_soq_value" != *\" ]] || _soq_value="${_soq_value%\"}"
  [[ "$_soq_value" != \"* ]] || _soq_value="${_soq_value#\"}"
  [[ "$_soq_value" != *\' ]] || _soq_value="${_soq_value%\'}"
  [[ "$_soq_value" != \'* ]] || _soq_value="${_soq_value#\'}"
  _emit_result "${2:-}" "$_soq_value"
}

# _strip_outer_quotes, then drop every quote and backslash. The quote strip is
# inlined, and so is the trailing-newline strip its capture used to apply,
# because this runs for nearly every word and each Bash function call costs
# about as much as the string work itself.
_shell_word_token() {
  local _swt_value="$1"
  [[ "$_swt_value" != *\" ]] || _swt_value="${_swt_value%\"}"
  [[ "$_swt_value" != \"* ]] || _swt_value="${_swt_value#\"}"
  [[ "$_swt_value" != *\' ]] || _swt_value="${_swt_value%\'}"
  [[ "$_swt_value" != \'* ]] || _swt_value="${_swt_value#\'}"
  while [[ "$_swt_value" == *$'\n' ]]; do
    _swt_value="${_swt_value%$'\n'}"
  done
  _swt_value="${_swt_value//\"/}"
  _swt_value="${_swt_value//\'/}"
  _swt_value="${_swt_value//\\/}"
  if [ -n "${2:-}" ]; then
    while [[ "$_swt_value" == *$'\n' ]]; do
      _swt_value="${_swt_value%$'\n'}"
    done
    printf -v "$2" '%s' "$_swt_value"
  else
    printf '%s' "$_swt_value"
  fi
}

_trim_hook_fragment() {
  local value="$1" out_name="${2:-}" _thf_tail
  # A `^` regex stays linear; `${value%%[![:space:]]*}`-style longest matches
  # are quadratic in the fragment length. So is a `+$` regex when a long run
  # sits inside the fragment: it retries from every blank of the run, and
  # `a`, 50000 spaces, `b` ran 24 seconds past the classification deadline.
  # Trailing blanks therefore come off in runs of up to 256. Keep the regex:
  # in a UTF-8 locale, a glob misses blanks after an invalid byte.
  [[ "$value" =~ ^[[:space:]]+ ]] && value="${value:${#BASH_REMATCH[0]}}"
  while :; do
    _thf_tail="$value"
    [ "${#_thf_tail}" -le 256 ] || _thf_tail="${_thf_tail: -256}"
    [[ "$_thf_tail" =~ [[:space:]]+$ ]] || break
    value="${value:0:${#value}-${#BASH_REMATCH[0]}}"
  done
  if [ -n "$out_name" ]; then
    printf -v "$out_name" '%s' "$value"
  else
    printf '%s' "$value"
  fi
}

# Classification deadline. The pre-bash hook sets `_AGENTGUARD_DEADLINE` to a
# `$SECONDS` value; long loops stop early once it passes and the hook then
# blocks instead of trusting a partial scan. A hook that simply ran until the
# host's timeout would be a non-blocking error, which runs the command
# unguarded. Unset (the public classifier, tests) means no deadline.
# `$SECONDS` is inherited by subshells, so checks inside `$(...)` agree.
_agentguard_deadline_ok() {
  [ -z "${_AGENTGUARD_DEADLINE:-}" ] || [ "$SECONDS" -lt "$_AGENTGUARD_DEADLINE" ]
}

# True for a plain shell variable/function name. Every attacker-controlled word
# must pass this before it becomes an associative-array key in `[[ -v A[k] ]]`
# or `unset "A[k]"`, or a `${!name}` indirection: Bash re-expands those
# subscripts, so a word like `$x` or `$(cmd)` would otherwise abort the hook
# under `set -u` or run `cmd` inside the guard itself. Case globs such as
# `[A-Za-z_][A-Za-z0-9_]*` are not a substitute because their trailing `*`
# matches any suffix.
_shell_name_is_valid() {
  [[ "$1" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]
}

# Linear stand-ins for `${word##*X}` and `${word#*X}`. Bash removes a prefix
# that starts with `*` by trying every candidate prefix, which is quadratic
# when X occurs late or not at all: one `${word##*/}` on a 100 KiB word took
# 13 seconds. Words come straight from command text, so the classifier uses
# these anchored regexes instead. Each writes the result to the variable named
# by the last argument; X must be a single character that is literal inside
# and outside a bracket expression.
_word_after_last() {
  if [[ "$1" =~ ^.*[$2] ]]; then
    printf -v "$3" '%s' "${1:${#BASH_REMATCH[0]}}"
  else
    printf -v "$3" '%s' "$1"
  fi
}

_word_after_first() {
  if [[ "$1" =~ ^[^$2]*[$2] ]]; then
    printf -v "$3" '%s' "${1:${#BASH_REMATCH[0]}}"
  else
    printf -v "$3" '%s' "$1"
  fi
}

# Chunked character access for the hand-written scanners. `${text:i:1}`
# copies the whole string, and in multibyte locales recounts it, on every
# call, so a per-character loop over it is quadratic: a 16 KiB command took
# tens of seconds, long enough to outlive host hook timeouts. Scanners copy the
# text into `_sc_text` once, with the locals
# `_sc_start=-256 _sc_chunk="" _sc_block_start=-8192 _sc_block=""`, and call this
# per index; it refills a 256-character window and sets `ch`, `next`, and `next2`
# in the caller's scope. The window is cut from a block of 8192 characters,
# because a cut from the whole text costs as much as the text is long, and every
# scanner made 800 of them for 200 KiB. A scanner that forgets the block's locals
# would read the text of the scanner that called it.
_scan_char_at() {
  local k
  if (($1 + 2 >= _sc_start + 256)); then
    if ! _agentguard_deadline_ok; then
      # Past the deadline the result is discarded, so end the caller's loop:
      # every scanner iterates `i` upward against a smaller bound.
      i=$((1 << 62))
      ch='' next='' next2=''
      return 0
    fi
    _sc_start=$1
    if (($1 + 256 > _sc_block_start + 8192)); then
      _sc_block_start=$1
      _sc_block="${_sc_text:$1:8192}"
    fi
    _sc_chunk="${_sc_block:$1-_sc_block_start:256}"
  fi
  k=$(($1 - _sc_start))
  ch="${_sc_chunk:k:1}"
  next="${_sc_chunk:k+1:1}"
  next2="${_sc_chunk:k+2:1}"
}

# Skip a scanner past a run of characters its current state treats as inert.
# Call right after `_scan_char_at "$i"`. $1 is a bracket-expression body
# naming the characters that are NOT inert in that state (Bash compiles
# regexes without REG_NEWLINE, so a significant newline must be listed). On
# success the run, which starts with the character at i and stays inside the
# loaded chunk, is in _sc_run and i is left on its last character so the
# caller's `i++` resumes right after it. Fails, changing nothing, when the
# character at i is significant or unreadable (past the deadline, an invalid
# byte), so callers fall back to their one-character handling. One regex
# replaces a loop iteration per character, the scanners' dominant cost on
# long commands.
_scan_skip_inert() {
  # A run of one gains nothing over the caller's own handling, so skip the
  # regex unless the next character is plainly inert in every state too:
  # dense quoting or operators then cost no more than before.
  case "$next" in
    [[:alnum:]_./-]) ;;
    *) return 1 ;;
  esac
  local re="^[^$1]+"
  [[ "${_sc_chunk:i-_sc_start}" =~ $re ]] || return 1
  _sc_run="${BASH_REMATCH[0]}"
  # An optional $2 bounds the run below that index for scanners that stop
  # short of the text's end (_lc_scan).
  if [ -n "${2:-}" ] && [ $((i + ${#_sc_run})) -gt "$2" ]; then
    _sc_run="${_sc_run:0:$2-i}"
  fi
  i=$((i + ${#_sc_run} - 1))
}

# _scan_skip_inert for the scanners' shared quote rules, reading the caller's
# $quote: inside single quotes only the closing quote matters; inside double
# quotes or $'...' a backslash escapes too.
_scan_skip_quoted_inert() {
  case "$quote" in
    "'") _scan_skip_inert "'" "${1:-}" ;;
    ansi) _scan_skip_inert "'\\" "${1:-}" ;;
    *) _scan_skip_inert "\"\\" "${1:-}" ;;
  esac
}

# Parse the heredoc operator `<<` at index $2 of line $1. Sets the delimiter
# after quote removal, whether `<<-` strips tabs, whether the body expands (an
# unquoted delimiter), and the index just past the delimiter.
_heredoc_operator() {
  local line="$1" ch j delim active strip_tabs marker_quote
  j=$(($2 + 2))
  strip_tabs=0
  if [ "${line:j:1}" = "-" ]; then
    strip_tabs=1
    ((j++))
  fi
  while [ "$j" -lt "${#line}" ] && [[ "${line:j:1}" == [[:space:]] ]]; do
    ((j++))
  done

  delim=""
  active=1
  marker_quote=""
  while [ "$j" -lt "${#line}" ]; do
    ch="${line:j:1}"
    if [ -n "$marker_quote" ]; then
      if [ "$marker_quote" = "ansi" ]; then
        if [ "$ch" = "'" ]; then
          marker_quote=""
        elif [ "$ch" = "\\" ]; then
          ((j++))
          [ "$j" -lt "${#line}" ] && delim+="${line:j:1}"
        else
          delim+="$ch"
        fi
      elif [ "$ch" = "$marker_quote" ]; then
        marker_quote=""
      elif [ "$ch" = "\\" ] && [ "$marker_quote" = '"' ]; then
        ((j++))
        [ "$j" -lt "${#line}" ] && delim+="${line:j:1}"
      else
        delim+="$ch"
      fi
      ((j++))
      continue
    fi

    case "$ch" in
      [[:space:]] | ';' | '|' | '&' | '<' | '>' | '(' | ')')
        break
        ;;
      "'" | '"')
        active=0
        marker_quote="$ch"
        ;;
      "$")
        # Bash treats `$'EOF'` as a quoted heredoc delimiter after quote
        # removal. If we keep the literal `$`, the scanner waits for `$EOF`
        # forever and incorrectly hides commands after the real `EOF`.
        if [ "${line:j+1:1}" = "'" ]; then
          active=0
          marker_quote="ansi"
          ((j++))
        else
          delim+="$ch"
        fi
        ;;
      "\\")
        active=0
        ((j++))
        [ "$j" -lt "${#line}" ] && delim+="${line:j:1}"
        ;;
      *)
        delim+="$ch"
        ;;
    esac
    ((j++))
  done

  _HD_DELIM="$delim"
  _HD_STRIP="$strip_tabs"
  _HD_ACTIVE="$active"
  _HD_END="$j"
}

# Heredoc delimiters decide whether the body is executable input or inert prose.
# Keep that parsing centralized so the line splitter, generic command guards,
# and protected bare-Git scan blocker agree on multiple heredocs, quoted delimiters, and
# `<<-` tab stripping.
_heredoc_specs() {
  local line="$1" quote="" ch next next2 escaped=0 in_arith=0 arith_depth=0
  local i
  local _HD_DELIM _HD_STRIP _HD_ACTIVE _HD_END

  local _sc_text="$line" _sc_start=-256 _sc_chunk="" _sc_block_start=-8192 _sc_block="" _sc_len next next2 _sc_run
  _sc_len=${#_sc_text}
  for ((i = 0; i < _sc_len; i++)); do
    _scan_char_at "$i"

    if [ "$escaped" -eq 1 ]; then
      escaped=0
      continue
    fi
    if [ "$ch" = "\\" ] && [ "$quote" != "'" ]; then
      escaped=1
      continue
    fi
    if [ -n "$quote" ]; then
      _scan_skip_quoted_inert && continue
      if [ "$quote" = "ansi" ]; then
        [ "$ch" = "'" ] && quote=""
      else
        [ "$ch" = "$quote" ] && quote=""
      fi
      continue
    fi
    # Inside arithmetic (`$(( … ))` or `(( … ))`) a `<<` is the left-shift
    # operator, not a heredoc. Track paren depth and suppress heredoc detection
    # until arithmetic closes, or `$((1 << 2))` would register a phantom heredoc
    # and swallow every following command (a guard bypass).
    if [ "$in_arith" -eq 1 ]; then
      case "$ch" in
        "(") arith_depth=$((arith_depth + 1)) ;;
        ")")
          if [ "$next" = ")" ] && [ "$arith_depth" -eq 0 ]; then
            in_arith=0
            ((i++))
          elif [ "$arith_depth" -gt 0 ]; then
            arith_depth=$((arith_depth - 1))
          fi
          ;;
      esac
      continue
    fi
    # Outside quotes and arithmetic only these characters can change state
    # or start a heredoc operator.
    _scan_skip_inert "\\\$'\"(<" && continue
    case "$ch" in
      "$")
        if [ "$next" = "'" ]; then
          quote="ansi"
          ((i++))
          continue
        fi
        ;;
      "'" | '"')
        quote="$ch"
        continue
        ;;
    esac

    # Adjacent `((` opens arithmetic (both `$((` — the `$` is a no-op above — and
    # the `((` arithmetic command). A space (`( (`) is nested subshells, which is
    # not arithmetic and where heredocs are still valid.
    if [ "$ch" = "(" ] && [ "$next" = "(" ]; then
      in_arith=1
      arith_depth=0
      ((i++))
      continue
    fi

    [ "$ch" = "<" ] || continue
    [ "$next" = "<" ] || continue
    # `<<<` is a here-string. Step over all of it, or its last two characters
    # read as a heredoc whose end never comes, hiding every later line.
    if [ "$next2" = "<" ]; then
      i=$((i + 2))
      continue
    fi

    _heredoc_operator "$line" "$i"
    [ -n "$_HD_DELIM" ] && printf '%s\t%s\t%s\n' "$_HD_DELIM" "$_HD_STRIP" "$_HD_ACTIVE"
    i=$((_HD_END - 1))
  done
}

# Text that Bash never runs as written but whose quotes and parentheses confuse
# the scanners below: comments, and heredoc bodies inside a substitution. Each
# scanner tracks quotes on its own, so an apostrophe in `# don't` or in a
# `$(cat <<'EOF' ... EOF)` message opened a quote that swallowed the following
# lines, and every guard skipped them. This pass removes that text once, so
# the scanners only see code. It keeps everything else byte for byte.
#
# - A comment goes, up to its newline (or the backtick that ends it).
# - A heredoc inside `$(`, `<(`, `>(`, or backticks goes, operator and body. If
#   its body expands, the substitutions in it stay behind as `$(...)` words,
#   because Bash runs them.
# - A top-level heredoc stays: the line loops skip its body themselves.
#
# This is not a full shell parser, so it can be wrong about what never runs.
# Every scan of command text, nested or not, therefore covers the original
# text too (see _scan_original_text): a mistake here can miss a hidden
# command, but never hides a visible one. When the nesting is unclear the
# whole text stays as it was. That covers constructs still open at the end, a
# heredoc in backticks or without an end, a `case` in a substitution, and
# quotes or braces inside `${...}`.
#
# The result is in _HOOK_CODE_TEXT (a global, so callers need no `$(...)`
# fork). $2 is the nesting depth of heredoc bodies, and $3 is `heredoc` if the
# text is itself a body, where only substitutions
# are code.
_HOOK_CODE_TEXT=''
_HOOK_CODE_TEXT_SOURCE=''
# Set while scanning the original text: nothing is removed then.
_HOOK_CODE_TEXT_OFF=''
# Set for a caller that wants the code alone (see _hook_load_code_fragments).
_HOOK_CODE_ONLY=''
_HOOK_CODE_TEXT_RESULT=''

_hook_code_text() {
  local text="$1" depth="${2:-0}" outer=top
  [ "${3:-}" = heredoc ] && outer=body

  # Nothing to remove in most commands.
  if [ -n "$_HOOK_CODE_TEXT_OFF" ] || { [[ "$text" != *'#'* ]] &&
    ! { [[ "$text" == *'<<'* ]] && _may_have_expansion_payloads "$text"; }; }; then
    _HOOK_CODE_TEXT="$text"
    return 0
  fi
  # Several guards ask about the same text, and a result is its own result.
  if [ -n "$_HOOK_CODE_TEXT_SOURCE" ]; then
    [ "$text" = "$_HOOK_CODE_TEXT" ] && return 0
    if [ "$text" = "$_HOOK_CODE_TEXT_SOURCE" ]; then
      _HOOK_CODE_TEXT="$_HOOK_CODE_TEXT_RESULT"
      return 0
    fi
  fi

  local line out="" kept separator="" ch next next2 i keep end run marker payload body=""
  # Open constructs, innermost last: `top` or `body` (a heredoc body), then
  # `sub` ($(, <(, >(), `tick`, `group` (a plain parenthesis), `arith`, `dq`,
  # `param` (${), and three in which a `#` is an ordinary character: `test`
  # ([[ ]]), `index` (a subscript or bracket pattern), and `glob` (a
  # parenthesis inside a word).
  local -a frames=("$outer") arith_depths=(0)
  local top=0 frame nested=0
  # A quote that nothing nests in: `'` or `ansi`.
  local quote="" escaped=0
  # Whether a `#` here starts a comment: 1 yes, 0 no (inside a word), 2 only
  # if it cannot be a Zsh glob flag such as `(#i)`.
  local word_start=1
  # Set when the nesting is unclear; ends the pass.
  local unclear=0
  # Heredocs whose body has not started, and the frame that opened each.
  local -a hd_delims=() hd_strips=() hd_actives=() hd_frames=() hd_nested=()
  local in_body=0
  local _HD_DELIM _HD_STRIP _HD_ACTIVE _HD_END
  local _sc_text _sc_start _sc_chunk _sc_block_start _sc_block _sc_len _sc_run

  while [ "$unclear" -eq 0 ] && { IFS= read -r line || [ -n "$line" ]; }; do
    _agentguard_deadline_ok || break

    if [ "$in_body" -eq 1 ]; then
      marker="$line"
      if [ "${hd_strips[0]}" -eq 1 ]; then
        while [[ "$marker" == $'\t'* ]]; do
          marker="${marker#$'\t'}"
        done
      fi
      end="${#hd_delims[0]}"
      if [ "$marker" != "${hd_delims[0]}" ] &&
        ! { [ "${hd_nested[0]}" -eq 1 ] && [ "${marker:0:end+1}" = "${hd_delims[0]})" ]; }; then
        if [ "${hd_nested[0]}" -eq 0 ]; then
          out+="$separator$line"
          separator=$'\n'
        elif [ "${hd_actives[0]}" -eq 1 ]; then
          body+="$line"$'\n'
        fi
        continue
      fi

      # The body ends here.
      run="${hd_nested[0]}"
      if [ "$run" -eq 1 ]; then
        [ "${hd_actives[0]}" -eq 1 ] && _keep_heredoc_expansions
        body=""
      fi
      hd_delims=("${hd_delims[@]:1}")
      hd_strips=("${hd_strips[@]:1}")
      hd_actives=("${hd_actives[@]:1}")
      hd_frames=("${hd_frames[@]:1}")
      hd_nested=("${hd_nested[@]:1}")
      _next_heredoc_body || in_body=0
      if [ "$run" -eq 0 ]; then
        out+="$separator$line"
        separator=$'\n'
        continue
      fi
      # Bash also ends a nested body at `EOF)`; what follows is code again.
      line="${marker:end}"
      [ -n "$line" ] || continue
      # Unless another body was due: where that one starts is unclear.
      [ "$in_body" -eq 0 ] || unclear=1
    fi

    kept=""
    keep=0
    _sc_text="$line" _sc_start=-256 _sc_chunk="" _sc_block_start=-8192 _sc_block="" _sc_len=${#line}
    for ((i = 0; i < _sc_len && unclear == 0; i++)); do
      _scan_char_at "$i"
      if [ "$escaped" -eq 1 ]; then
        escaped=0
        word_start=0
        continue
      fi
      if [ -n "$quote" ]; then
        _scan_skip_quoted_inert && continue
        if [ "$ch" = "'" ]; then
          quote=""
          word_start=0
        elif [ "$ch" = "\\" ] && [ "$quote" = ansi ]; then
          escaped=1
        fi
        continue
      fi
      if [ "$ch" = "\\" ]; then
        escaped=1
        continue
      fi

      frame="${frames[top]}"
      case "$frame" in
        dq | body) _scan_skip_inert "\\\"\$\`" && continue ;;
        param) _scan_skip_inert "\\\"'\$\`{}" && continue ;;
        arith) _scan_skip_inert "\\\"'\$\`()" && continue ;;
        *)
          # `[` and `]` come first and last: they are bracket syntax here.
          if _scan_skip_inert "][\\\"'\$\`()<>;&|# "$'\t'; then
            if [ "$word_start" -ne 0 ] && [ "$nested" -gt 0 ] && [ "$_sc_run" = case ]; then
              # The `)` of its arms would close the substitution.
              unclear=1
            fi
            word_start=0
            continue
          fi
          ;;
      esac

      # Substitutions open the same way in every frame.
      case "$ch" in
        "\`")
          # A backtick ends the innermost open one, whatever is still open
          # inside it, because Bash finds the end before it parses the
          # contents. Anything still open means this pass lost track.
          run=$top
          while [ "$run" -gt 0 ] && [ "${frames[run]}" != tick ]; do
            run=$((run - 1))
          done
          if [ "$run" -gt 0 ]; then
            [ "$run" -eq "$top" ] || unclear=1
            _pop_code_frame
            word_start=0
          else
            _push_code_frame tick
            word_start=1
          fi
          continue
          ;;
        "\$")
          word_start=0
          if [ "$next" = "(" ] && [ "$next2" = "(" ]; then
            _push_code_frame arith
            i=$((i + 2))
          elif [ "$next" = "(" ]; then
            _push_code_frame sub
            word_start=1
            i=$((i + 1))
          elif [ "$next" = "{" ]; then
            _push_code_frame param
            i=$((i + 1))
          elif [ "$next" = "[" ]; then
            _push_code_frame index
            i=$((i + 1))
          elif [ "$next" = "'" ]; then
            case "$frame" in
              dq | body) ;;
              *)
                quote=ansi
                i=$((i + 1))
                ;;
            esac
          fi
          continue
          ;;
        '"')
          case "$frame" in
            dq) _pop_code_frame ;;
            body) ;;
            param) unclear=1 ;;
            *) _push_code_frame dq ;;
          esac
          word_start=0
          continue
          ;;
      esac

      case "$frame" in
        dq | body) continue ;;
        param)
          # The shells disagree about quotes and braces in here.
          case "$ch" in
            "}") _pop_code_frame ;;
            "'" | "{") unclear=1 ;;
          esac
          word_start=0
          continue
          ;;
        index)
          case "$ch" in
            "]") _pop_code_frame ;;
            "[") _push_code_frame index ;;
            "'") quote="'" ;;
          esac
          word_start=0
          continue
          ;;
        glob)
          case "$ch" in
            ")") _pop_code_frame ;;
            "(") _push_code_frame glob ;;
            "'") quote="'" ;;
          esac
          word_start=0
          continue
          ;;
        test)
          case "$ch" in
            "'") quote="'" ;;
            "]")
              # Only the word `]]` ends it: `[[:digit:]]` does not.
              if [ "$word_start" -eq 1 ] && [ "$next" = "]" ] && [[ "$next2" == ["; "$'\t'"&|)"] || -z "$next2" ]]; then
                _pop_code_frame
                i=$((i + 1))
              fi
              ;;
          esac
          word_start=0
          [[ "$ch" == [[:blank:]] ]] && word_start=1
          continue
          ;;
        arith)
          case "$ch" in
            "'") quote="'" ;;
            "(") arith_depths[top]=$((arith_depths[top] + 1)) ;;
            ")")
              if [ "${arith_depths[top]}" -gt 0 ]; then
                arith_depths[top]=$((arith_depths[top] - 1))
              elif [ "$next" = ")" ]; then
                _pop_code_frame
                i=$((i + 1))
              fi
              ;;
          esac
          word_start=0
          continue
          ;;
      esac

      # Code: top, sub, tick, or group.
      case "$ch" in
        " " | $'\t' | ";" | "&") word_start=1 ;;
        # After `|`, `#` can be part of a pattern: `(a|#b)`.
        "|") word_start=0 ;;
        "'") quote="'" ;;
        "[")
          if [ "$word_start" -ne 0 ] && [ "$next" = "[" ] && [[ "$next2" == [[:blank:]] || -z "$next2" ]]; then
            _push_code_frame test
            i=$((i + 1))
          elif [ "$word_start" -eq 0 ] || [[ "$next" != [[:blank:]] && -n "$next" ]]; then
            _push_code_frame index
          fi
          word_start=0
          ;;
        "(")
          if [ "$next" = "(" ]; then
            _push_code_frame arith
            i=$((i + 1))
          elif [ "$word_start" -eq 0 ] && [[ "${line:0:i}" != *= ]]; then
            _push_code_frame glob
          else
            _push_code_frame group
            word_start=2
          fi
          ;;
        ")")
          case "$frame" in
            sub)
              _pop_code_frame
              word_start=0
              ;;
            group)
              _pop_code_frame
              word_start=0
              ;;
            # A case arm, or a stray parenthesis. A `#` right after it can
            # belong to a Zsh pattern.
            *) word_start=0 ;;
          esac
          ;;
        "<" | ">")
          word_start=0
          if [ "$next" = "(" ]; then
            _push_code_frame sub
            word_start=1
            i=$((i + 1))
          elif [ "$ch$next$next2" = "<<<" ]; then
            i=$((i + 2))
          elif [ "$ch$next" = "<<" ]; then
            _heredoc_operator "$line" "$i"
            # Which line ends a heredoc in backticks depends on the shell.
            for frame in "${frames[@]:0:top+1}"; do
              [ "$frame" != tick ] || unclear=1
            done
            if [ -n "$_HD_DELIM" ]; then
              hd_delims+=("$_HD_DELIM")
              hd_strips+=("$_HD_STRIP")
              hd_actives+=("$_HD_ACTIVE")
              hd_frames+=("$top")
              if [ "$nested" -gt 0 ]; then
                hd_nested+=(1)
                kept+="${line:keep:i-keep}"
                keep="$_HD_END"
              else
                hd_nested+=(0)
              fi
            fi
            i=$((_HD_END - 1))
          fi
          ;;
        "#")
          if [ "$word_start" -eq 0 ] ||
            { [ "$word_start" -eq 2 ] && [[ "$next" == [![:blank:]\#\!] ]]; }; then
            word_start=0
            continue
          fi
          kept+="${line:keep:i-keep}"
          keep=$_sc_len
          # Inside backticks, however deep, the comment ends with them.
          for run in "${frames[@]:0:top+1}"; do
            [ "$run" = tick ] || continue
            run="${line:i}"
            [[ "$run" =~ ^[^\`]* ]] && keep=$((i + ${#BASH_REMATCH[0]}))
            break
          done
          i=$((keep - 1))
          ;;
        *) word_start=0 ;;
      esac
    done
    out+="$separator$kept${line:keep}"
    separator=$'\n'

    if [ "$escaped" -eq 1 ]; then
      # A line continuation: the next line carries on this one, word included.
      escaped=0
      continue
    fi
    # An unclosed bracket or word pattern was not one after all.
    while [ "${frames[top]}" = index ] || [ "${frames[top]}" = glob ]; do
      _pop_code_frame
    done
    [ "${frames[top]}" != test ] || word_start=1
    case "${frames[top]}" in
      top | sub | tick | group)
        [ -n "$quote" ] || {
          word_start=1
          _next_heredoc_body && in_body=1
        }
        ;;
    esac
  done <<<"$text"

  # A top-level heredoc may end with the text; a removed one may not.
  if [ "$top" -ne 0 ] || [ -n "$quote" ] ||
    { [ "$in_body" -eq 1 ] && [ "${hd_nested[0]}" -eq 1 ]; }; then
    unclear=1
  fi
  [ "$unclear" -eq 0 ] || out="$text"

  _HOOK_CODE_TEXT_SOURCE="$text"
  _HOOK_CODE_TEXT_RESULT="$out"
  _HOOK_CODE_TEXT="$out"
}

# Run "$@", a scan of command text $1 at nesting depth $2, on the original text.
# Call it after the same scan of the code, if _hook_code_text removed anything.
# Whatever this scan finds in nested text is what it would find without the
# cleaning pass, so the two scans together cover at least that.
_scan_original_text() {
  local text="$1" _HOOK_ORIGINAL_DEPTH="$2" command count=0
  # Each command of the code, with its position there.
  local -A _HOOK_CODE_COMMANDS=()
  shift 2
  while IFS= read -r -d '' command; do
    _HOOK_CODE_COMMANDS["x$command"]=$((count++))
  done < <(_hook_command_lines "$text")
  local _HOOK_CODE_TEXT_OFF=1
  "$@"
}

# Whether command $1 at depth $2 reads the same in the original text as in the
# code. The scan of the code then covered it, nested text included. Only for
# scans that judge each command on its own.
_original_command_is_code() {
  [ -n "$_HOOK_CODE_TEXT_OFF" ] && [ "$2" -eq "$_HOOK_ORIGINAL_DEPTH" ] &&
    [ -n "${_HOOK_CODE_COMMANDS["x$1"]+x}" ]
}

# Whether text $1 needs a second scan because its code $2 differs.
_has_original_text() {
  [ "$1" != "$2" ] && [ -z "$_HOOK_CODE_ONLY" ]
}

# The helpers below share _hook_code_text's variables.

_push_code_frame() {
  top=$((top + 1))
  frames[top]="$1"
  arith_depths[top]=0
  case "$1" in
    sub | tick) nested=$((nested + 1)) ;;
  esac
}

_pop_code_frame() {
  local last
  case "${frames[top]}" in
    sub | tick)
      nested=$((nested - 1))
      # A substitution that closes on the operator's own line leaves its
      # heredoc without a body, so the next lines are code.
      while [ "${#hd_frames[@]}" -gt 0 ] && [ "${hd_frames[${#hd_frames[@]} - 1]}" -ge "$top" ]; do
        last=$((${#hd_frames[@]} - 1))
        unset "hd_delims[$last]" "hd_strips[$last]" "hd_actives[$last]" "hd_frames[$last]" "hd_nested[$last]"
      done
      ;;
  esac
  top=$((top - 1))
}

# Whether a newline in the current frame starts a waiting heredoc body.
_next_heredoc_body() {
  [ "${#hd_delims[@]}" -gt 0 ] && [ "$top" -le "${hd_frames[0]}" ]
}

# Append the substitutions in a removed heredoc body to the line before it.
_keep_heredoc_expansions() {
  _may_have_expansion_payloads "$body" || return 0
  while IFS= read -r -d '' payload; do
    out+=" \$($payload)"
  done < <(_heredoc_body_payloads "$body" $((depth + 1)))
}

# Print the substitutions that run in expanding heredoc body $1, each followed
# by a NUL. $2 is its nesting depth. Past three levels the body is scanned as
# it is, which bounds the work.
_heredoc_body_payloads() {
  local payloads_text="$1" depth="${2:-1}"
  local _HOOK_CODE_TEXT='' _HOOK_CODE_TEXT_SOURCE='' _HOOK_CODE_TEXT_RESULT=''
  if [ "$depth" -le 3 ]; then
    _hook_code_text "$payloads_text" "$depth" heredoc
    payloads_text="$_HOOK_CODE_TEXT"
  fi
  _executable_expansion_payloads "$payloads_text" heredoc
}

# Logical-command scanner. Command lines arrive one physical line at a time,
# and a logical command ends only when no quote, backtick, `$(`, or `$((` is
# still open. Rescanning the whole pending text after every appended line made
# multi-line commands cubic: a 150-line `python3 -c "..."` took minutes, and a
# hook that outlives its host timeout is a non-blocking error, so the command
# ran unguarded. The scanner therefore keeps its state in `_LC_*` variables and
# resumes where it stopped. Callers that track a pending command declare those
# variables `local` (see _lc_reset) so nested scans in the same shell cannot
# clobber each other.
_lc_reset() {
  _LC_QUOTE=''
  _LC_OUTER=''
  _LC_ESCAPED=0
  _LC_BACKTICK=0
  _LC_PAREN=0
  _LC_ARITH=0
  _LC_PDEPTH=0
  _LC_ADEPTH=0
  _LC_POS=0
}

# Advance the scanner over text[_LC_POS, end). The loop body is a plain
# left-to-right state machine whose lookahead reads at most two characters
# past `i`, so stopping two characters short of the text's end and resuming
# later produces exactly the state of one full scan.
_lc_scan() {
  local text="$1" end="$2" ch next next2 i
  local quote="$_LC_QUOTE" paren_outer_quote="$_LC_OUTER" escaped="$_LC_ESCAPED"
  local in_backtick="$_LC_BACKTICK" in_paren="$_LC_PAREN" in_arith="$_LC_ARITH"
  local paren_depth="$_LC_PDEPTH" arith_depth="$_LC_ADEPTH"

  local _sc_text="$text" _sc_start=-256 _sc_chunk="" _sc_block_start=-8192 _sc_block="" _sc_run
  for ((i = _LC_POS; i < end; i++)); do
    _scan_char_at "$i"

    if [ "$escaped" -eq 1 ]; then
      escaped=0
      continue
    fi
    if [ "$ch" = "\\" ] && [ "$quote" != "'" ]; then
      escaped=1
      continue
    fi

    if [ "$in_backtick" -eq 1 ]; then
      _scan_skip_inert "\\\`" "$end" && continue
      [ "$ch" = "\`" ] && in_backtick=0
      continue
    fi

    if [ "$in_arith" -eq 1 ]; then
      if [ -n "$quote" ]; then
        _scan_skip_quoted_inert "$end" && continue
        if [ "$quote" = "ansi" ]; then
          [ "$ch" = "'" ] && quote=""
        else
          [ "$ch" = "$quote" ] && quote=""
        fi
        continue
      fi
      _scan_skip_inert "\\\$'\"\`()" "$end" && continue
      case "$ch" in
        "$")
          if [ "$next" = "'" ]; then
            quote="ansi"
            ((i++))
          fi
          ;;
        "'" | '"')
          quote="$ch"
          ;;
        "\`")
          in_backtick=1
          ;;
        "(")
          arith_depth=$((arith_depth + 1))
          ;;
        ")")
          if [ "$next" = ")" ] && [ "$arith_depth" -eq 0 ]; then
            in_arith=0
            quote="$paren_outer_quote"
            paren_outer_quote=""
            ((i++))
          elif [ "$arith_depth" -gt 0 ]; then
            arith_depth=$((arith_depth - 1))
          fi
          ;;
      esac
      continue
    fi

    if [ "$in_paren" -eq 1 ]; then
      if [ -n "$quote" ]; then
        _scan_skip_quoted_inert "$end" && continue
        if [ "$quote" = "ansi" ]; then
          [ "$ch" = "'" ] && quote=""
        else
          [ "$ch" = "$quote" ] && quote=""
        fi
        continue
      fi
      _scan_skip_inert "\\\$'\"\`<>()" "$end" && continue
      case "$ch" in
        "'" | '"')
          quote="$ch"
          ;;
        "\`")
          in_backtick=1
          ;;
        "$")
          if [ "$next" = "'" ]; then
            quote="ansi"
            ((i++))
          elif [ "$next" = "(" ]; then
            paren_depth=$((paren_depth + 1))
            ((i++))
          fi
          ;;
        "<" | ">")
          if [ "$next" = "(" ]; then
            paren_depth=$((paren_depth + 1))
            ((i++))
          fi
          ;;
        "(")
          paren_depth=$((paren_depth + 1))
          ;;
        ")")
          if [ "$paren_depth" -eq 0 ]; then
            in_paren=0
            quote="$paren_outer_quote"
            paren_outer_quote=""
          else
            paren_depth=$((paren_depth - 1))
          fi
          ;;
      esac
      continue
    fi

    # Top level: skip runs of characters that cannot change the state.
    case "$quote" in
      "") _scan_skip_inert "\\\$'\"\`<>" "$end" && continue ;;
      '"') _scan_skip_inert "\\\$\"\`<>" "$end" && continue ;;
      *) _scan_skip_quoted_inert "$end" && continue ;;
    esac

    if [ "$quote" = "ansi" ]; then
      [ "$ch" = "'" ] && quote=""
      continue
    fi
    if [ "$quote" = "'" ]; then
      [ "$ch" = "'" ] && quote=""
      continue
    fi
    if [ "$quote" = '"' ]; then
      case "$ch" in
        '"')
          quote=""
          ;;
        "\`")
          in_backtick=1
          ;;
        "$")
          if [ "$next" = "(" ] && [ "$next2" = "(" ]; then
            in_arith=1
            paren_outer_quote="$quote"
            quote=""
            arith_depth=0
            i=$((i + 2))
          elif [ "$next" = "(" ]; then
            in_paren=1
            paren_outer_quote="$quote"
            quote=""
            paren_depth=0
            ((i++))
          fi
          ;;
        "<" | ">")
          if [ "$next" = "(" ]; then
            in_paren=1
            paren_outer_quote="$quote"
            quote=""
            paren_depth=0
            ((i++))
          fi
          ;;
      esac
      continue
    fi

    case "$ch" in
      "'" | '"')
        quote="$ch"
        ;;
      "\`")
        in_backtick=1
        ;;
      "$")
        if [ "$next" = "'" ]; then
          quote="ansi"
          ((i++))
        elif [ "$next" = "(" ] && [ "$next2" = "(" ]; then
          in_arith=1
          paren_outer_quote="$quote"
          quote=""
          arith_depth=0
          i=$((i + 2))
        elif [ "$next" = "(" ]; then
          in_paren=1
          paren_outer_quote="$quote"
          quote=""
          paren_depth=0
          ((i++))
        fi
        ;;
      "<" | ">")
        if [ "$next" = "(" ]; then
          in_paren=1
          paren_outer_quote="$quote"
          quote=""
          paren_depth=0
          ((i++))
        fi
        ;;
    esac
  done

  _LC_QUOTE="$quote"
  _LC_OUTER="$paren_outer_quote"
  _LC_ESCAPED="$escaped"
  _LC_BACKTICK="$in_backtick"
  _LC_PAREN="$in_paren"
  _LC_ARITH="$in_arith"
  _LC_PDEPTH="$paren_depth"
  _LC_ADEPTH="$arith_depth"
  _LC_POS="$i"
}

_lc_open() {
  [ -n "$_LC_QUOTE" ] || [ "$_LC_BACKTICK" -eq 1 ] || [ "$_LC_PAREN" -eq 1 ] || [ "$_LC_ARITH" -eq 1 ]
}

_logical_command_incomplete() {
  local text="$1"
  local _LC_QUOTE _LC_OUTER _LC_ESCAPED _LC_BACKTICK _LC_PAREN _LC_ARITH _LC_PDEPTH _LC_ADEPTH _LC_POS
  _lc_reset
  _lc_scan "$text" "${#text}"
  _lc_open
}

# Hook latency matters. This is a shallow scanner for command lines the agent
# sends us: join backslash continuations, skip heredoc bodies, and leave full
# Bash parsing to Bash. The protected bare-Git guard only needs executable
# fragments.
# Records are NUL-delimited because a single logical command can legally contain
# embedded newlines inside quotes or command substitutions; newline-delimited
# streams would turn inert prose into fake executable fragments.
_hook_command_lines() {
  # Empty text has no commands: only a missing argument means the whole command.
  local text="${1-$AGENTGUARD_CMD_TRIMMED}"
  local line pending="" marker delim strip_tabs _active
  local -a heredoc_delims=() heredoc_strips=()

  _hook_code_text "$text"
  text="$_HOOK_CODE_TEXT"

  # One physical line is one logical command whether or not it is complete,
  # and a heredoc it opens has no body lines to skip. Most agent commands are
  # single-line, so skip the scan entirely.
  if [[ "$text" != *$'\n'* ]]; then
    [ -n "$text" ] && printf '%s\0' "$text"
    return 0
  fi
  local _LC_QUOTE _LC_OUTER _LC_ESCAPED _LC_BACKTICK _LC_PAREN _LC_ARITH _LC_PDEPTH _LC_ADEPTH _LC_POS _pending_bs
  _pending_reset

  while IFS= read -r line || [ -n "$line" ]; do
    _agentguard_deadline_ok || break
    if [ "${#heredoc_delims[@]}" -gt 0 ]; then
      marker="$line"
      if [ "${heredoc_strips[0]}" -eq 1 ]; then
        while [[ "$marker" == $'\t'* ]]; do
          marker="${marker#$'\t'}"
        done
      fi
      if [ "$marker" = "${heredoc_delims[0]}" ]; then
        heredoc_delims=("${heredoc_delims[@]:1}")
        heredoc_strips=("${heredoc_strips[@]:1}")
      fi
      continue
    fi

    _pending_append "$line"

    if ! _pending_command_complete_incremental; then
      continue
    fi

    printf '%s\0' "$pending"
    while IFS=$'\t' read -r delim strip_tabs _active; do
      [ -n "$delim" ] || continue
      heredoc_delims+=("$delim")
      heredoc_strips+=("$strip_tabs")
    done < <(_heredoc_specs "$pending")
    _pending_reset
  done <<<"$text"

  if [ -n "$pending" ] || [ "$_pending_bs" -eq 1 ]; then
    _pending_text line
    printf '%s\0' "$line"
  fi
}

_pending_command_complete() {
  local pending="$1"
  [[ "$pending" != *\\ ]] && ! _logical_command_incomplete "$pending"
}

# Incremental form for the line loops, which keep the pending command in
# `pending` and `_pending_bs` (see _pending_append) and reset `_LC_*` whenever
# `pending` starts over.
_pending_command_complete_incremental() {
  local commit_end
  local s_quote s_outer s_escaped s_backtick s_paren s_arith s_pdepth s_adepth s_pos
  [ "$_pending_bs" -eq 0 ] || return 1
  commit_end=$((${#pending} - 2))
  _lc_scan "$pending" "$commit_end"
  # Only a quote, a backtick, or `)` closes what is open, and nearly every line
  # of a long quoted text ends in two other characters.
  if _lc_open && [[ "${pending:commit_end}" != *[\'\"\`\)]* ]]; then
    return 1
  fi
  # The last two characters are scanned on a copy: their lookahead runs off
  # the end of the text, which the next appended line may change.
  s_quote="$_LC_QUOTE" s_outer="$_LC_OUTER" s_escaped="$_LC_ESCAPED"
  s_backtick="$_LC_BACKTICK" s_paren="$_LC_PAREN" s_arith="$_LC_ARITH"
  s_pdepth="$_LC_PDEPTH" s_adepth="$_LC_ADEPTH" s_pos="$_LC_POS"
  _lc_scan "$pending" "${#pending}"
  if _lc_open; then
    _LC_QUOTE="$s_quote" _LC_OUTER="$s_outer" _LC_ESCAPED="$s_escaped"
    _LC_BACKTICK="$s_backtick" _LC_PAREN="$s_paren" _LC_ARITH="$s_arith"
    _LC_PDEPTH="$s_pdepth" _LC_ADEPTH="$s_adepth" _LC_POS="$s_pos"
    return 1
  fi
  return 0
}

# Append one physical line to the caller's `pending` in place. `+=` is
# amortized; rebuilding the string per line (`x="$(f "$x" ...)"` or
# `printf -v`) was quadratic in the command length. A trailing backslash is a
# line continuation: it is held back in `_pending_bs` instead of being
# appended and stripped later, which would also copy the whole command.
# _pending_text reproduces it when the command ends at EOF.
_pending_append() {
  local line="$1" continued="$_pending_bs"
  _pending_bs=0
  if [[ "$line" == *\\ ]]; then
    line="${line%\\}"
    _pending_bs=1
  fi
  if [ "$continued" -eq 1 ]; then
    pending+=" $line"
  elif [ -n "$pending" ]; then
    pending+=$'\n'"$line"
  else
    pending="$line"
  fi
}

_pending_reset() {
  pending=""
  _pending_bs=0
  _lc_reset
}

# The pending command as the historical joiner left it at EOF, with a
# held-back continuation backslash restored, in the variable named by $1.
_pending_text() {
  if [ "$_pending_bs" -eq 1 ]; then
    printf -v "$1" '%s%s' "$pending" "\\"
  else
    printf -v "$1" '%s' "$pending"
  fi
}

_append_pending_command_line() {
  local current="$1" line="$2"
  if [ -n "$current" ]; then
    if [[ "$current" == *\\ ]]; then
      current="${current%\\} $line"
    else
      current+=$'\n'"$line"
    fi
  else
    current="$line"
  fi
  printf '%s' "$current"
}

_append_heredoc_body_line() {
  local current="$1" line="$2"
  if [ -n "$current" ]; then
    current+=$'\n'"$line"
  else
    current="$line"
  fi
  printf '%s' "$current"
}

# Cheap text tests run before a generator's process substitution: a test
# fails only when the generator would print nothing, so a caller can skip the
# fork for ordinary text without changing what it scans.
#
# _executable_expansion_payloads emits only from a backtick, `$(`, `<(`, or
# `>(` (`$((` contains `$(`).
_may_have_expansion_payloads() {
  case "$1" in
    *\`* | *\$\(* | *\<\(* | *\>\(*) return 0 ;;
  esac
  return 1
}

# _structural_shell_payloads needs an unquoted `)` (a case arm) or `{` (a
# function body).
_may_have_structural_payloads() {
  [[ "$1" == *')'* || "$1" == *'{'* ]]
}

# _env_split_payloads needs a token that cleans to env or */env. Tokens only
# drop quotes, backslashes, and the `$` of `$'...'`, so the text must hold e,
# n, v with nothing else between them. (A regex, because deleting those
# characters with `${1//...}` is quadratic on long runs of them.)
_may_have_env_split_payloads() {
  local re="e[\\\\'\"\$]*n[\\\\'\"\$]*v"
  [[ "$1" =~ $re ]]
}

# Print the payloads of heredoc body $1, which expands if $2 is 1, each once.
_flush_active_heredoc_payloads() {
  local payload
  local -A seen=()
  while IFS= read -r -d '' payload; do
    [ -z "${seen["x$payload"]+x}" ] || continue
    seen["x$payload"]=1
    printf '%s\0' "$payload"
  done < <(_read_active_heredoc_payloads "$@")
}

_read_active_heredoc_payloads() {
  local body="$1" active="${2:-0}"
  # Bash accepts a heredoc that reaches EOF before its delimiter, emits a
  # warning, and still expands the body. Hooks see the pre-execution command
  # text, so EOF must be treated as a delimiter for classification purposes.
  [ "$active" -eq 1 ] || return 0
  _heredoc_body_payloads "$body"
  [ -z "$_HOOK_CODE_ONLY" ] || return 0
  # Quotes in a body are ordinary text, yet reading them as quotes can reach a
  # deeper heredoc that the reading above stops at. Keep what either finds.
  [[ "$body" != *[\'\"]* ]] || _executable_expansion_payloads "$body"
  [ -z "$_HOOK_CODE_TEXT_OFF" ] || return 0
  # The body was cleaned as well, so look at the original too.
  _hook_code_text "$body" 1 heredoc
  [ "$_HOOK_CODE_TEXT" = "$body" ] || _executable_expansion_payloads "$body" heredoc
}

# `$'...'` is data, not an executable expansion context. It still needs a
# distinct quote mode because `\'` is an escaped quote there, unlike normal
# single quotes; otherwise inert test/doc strings can look like live `$()`.
#
# A line break inside quotes can separate the commands of a nested script
# (`bash -c '...'`), but a fragment is one line. It is printed as \002, and any
# other line break as a space. _fragment_line and _payload_lines turn the mark
# back into a space or a line break.
_split_command_fragments() {
  local line="$1" buf="" quote="" ch next fragment escaped=0 multiline=''
  local i
  [[ "$line" != *$'\n'* ]] || multiline=1
  # The command's own \002 is no mark.
  [[ "$line" != *$'\2'* ]] || line="${line//$'\2'/$'\1'}"

  local _sc_text="$line" _sc_start=-256 _sc_chunk="" _sc_block_start=-8192 _sc_block="" _sc_len next next2 _sc_run
  _sc_len=${#_sc_text}
  for ((i = 0; i < _sc_len; i++)); do
    _scan_char_at "$i"
    if [ "$escaped" -eq 1 ]; then
      buf+="$ch"
      escaped=0
      continue
    fi
    if [ "$ch" = "\\" ] && [ "$quote" != "'" ]; then
      buf+="$ch"
      escaped=1
      continue
    fi
    if [ -n "$quote" ]; then
      if _scan_skip_quoted_inert; then
        [ -z "$multiline" ] || _sc_run="${_sc_run//$'\n'/$'\2'}"
        buf+="$_sc_run"
        continue
      fi
      if [ "$quote" = "ansi" ]; then
        [ "$ch" = "'" ] && quote=""
      else
        [ "$ch" = "$quote" ] && quote=""
      fi
      [ "$ch" != $'\n' ] || ch=$'\2'
      buf+="$ch"
      continue
    fi

    case "$ch" in
      "$")
        if [ "$next" = "'" ]; then
          quote="ansi"
          buf+="$ch$next"
          ((i++))
        else
          buf+="$ch"
        fi
        ;;
      "'" | '"')
        quote="$ch"
        buf+="$ch"
        ;;
      ';' | '&' | '|')
        [ -z "$multiline" ] || buf="${buf//$'\n'/ }"
        _trim_hook_fragment "$buf" fragment
        [ -n "$fragment" ] && printf '%s\n' "$fragment"
        buf=""
        if { [ "$ch" = "&" ] || [ "$ch" = "|" ]; } && [ "$next" = "$ch" ]; then
          ((i++))
        fi
        ;;
      *)
        if _scan_skip_inert "\\\$'\";&|"; then
          buf+="$_sc_run"
        else
          buf+="$ch"
        fi
        ;;
    esac
  done

  # Succeed when the text ends with a separator (`cmd;`, `cmd &`): callers
  # such as _hook_cd_to_target treat a failed split as unparsable.
  [ -z "$multiline" ] || buf="${buf//$'\n'/ }"
  _trim_hook_fragment "$buf" fragment
  [ -z "$fragment" ] || printf '%s\n' "$fragment"
}

# Fragment $1 of _split_command_fragments as one line of plain text, in the
# variable named by $2.
_fragment_line() {
  case "$1" in
    *$'\2'*) printf -v "$2" '%s' "${1//$'\2'/ }" ;;
    *) printf -v "$2" '%s' "$1" ;;
  esac
}

# Payload $1 of _nested_shell_payloads with its own lines, in the variable
# named by $2.
_payload_lines() {
  case "$1" in
    *$'\2'*) printf -v "$2" '%s' "${1//$'\2'/$'\n'}" ;;
    *) printf -v "$2" '%s' "$1" ;;
  esac
}

_hook_command_fragments() {
  local text="${1:-$AGENTGUARD_CMD_TRIMMED}" command
  # Without its line breaks, a command's fragments hold no marks for them.
  while IFS= read -r -d '' command; do
    _split_command_fragments "${command//$'\n'/ }"
  done < <(_hook_command_lines "$text")
}

# Index of the first unquoted, unescaped $2 in $1, stored in
# _UNQUOTED_CHAR_INDEX (a global so callers need no `$(...)` fork).
_UNQUOTED_CHAR_INDEX=''

_unquoted_char_index() {
  local text="$1" needle="$2" quote="" ch next escaped=0
  local i

  local _sc_text="$text" _sc_start=-256 _sc_chunk="" _sc_block_start=-8192 _sc_block="" _sc_len next next2 _sc_run
  _sc_len=${#_sc_text}
  for ((i = 0; i < _sc_len; i++)); do
    _scan_char_at "$i"

    if [ "$escaped" -eq 1 ]; then
      escaped=0
      continue
    fi
    if [ "$ch" = "\\" ] && [ "$quote" != "'" ]; then
      escaped=1
      continue
    fi
    if [ -n "$quote" ]; then
      _scan_skip_quoted_inert && continue
      if { [ "$quote" = "ansi" ] && [ "$ch" = "'" ]; } ||
        { [ "$quote" != "ansi" ] && [ "$ch" = "$quote" ]; }; then
        quote=""
      fi
      continue
    fi

    case "$ch" in
      "$")
        if [ "$next" = "'" ]; then
          quote="ansi"
          ((i++))
          continue
        fi
        ;;
      "'" | '"')
        quote="$ch"
        continue
        ;;
    esac

    # The needle joins a bracket expression, where `]`, `^`, `-`, and `[` are
    # syntax; callers pass `)` or `{`, and anything else keeps the slow path.
    case "$needle" in
      "]" | "^" | "-" | "[") ;;
      *) [ "$ch" != "$needle" ] && _scan_skip_inert "\\\$'\"$needle" && continue ;;
    esac
    if [ "$ch" = "$needle" ]; then
      _UNQUOTED_CHAR_INDEX="$i"
      return 0
    fi
  done

  return 1
}

_function_definition_name() {
  local fragment="$1" raw0 raw1 raw2 name
  local -a words=()

  _fragment_token_words "$fragment" words
  [ "${#words[@]}" -gt 0 ] || return 1

  raw0="${words[0]}"
  raw1="${words[1]:-}"
  raw2="${words[2]:-}"

  if [[ "$raw0" =~ ^[A-Za-z_][A-Za-z0-9_]*\(\)\{$ ]]; then
    name="${raw0%%()*}"
  elif [[ "$raw0" =~ ^[A-Za-z_][A-Za-z0-9_]*$ && "$raw1" = "()" && "$raw2" = "{" ]]; then
    name="$raw0"
  elif [ "$raw0" = "function" ] &&
    [[ "$raw1" =~ ^[A-Za-z_][A-Za-z0-9_]*$ && "$raw2" = "{" ]]; then
    name="$raw1"
  elif [ "$raw0" = "function" ] &&
    [[ "$raw1" =~ ^[A-Za-z_][A-Za-z0-9_]*\(\)$ && "$raw2" = "{" ]]; then
    name="${raw1%%()*}"
  elif [ "$raw0" = "function" ] &&
    [[ "$raw1" =~ ^[A-Za-z_][A-Za-z0-9_]*\(\)\{$ ]]; then
    name="${raw1%%()*}"
  else
    return 1
  fi

  printf '%s\n' "$name"
}

_function_body_payload() {
  local fragment="$1" index payload

  _function_definition_name "$fragment" >/dev/null || return 1
  _unquoted_char_index "$fragment" "{" || return 1
  index="$_UNQUOTED_CHAR_INDEX"
  _trim_hook_fragment "${fragment:$((index + 1))}" payload
  [ -n "$payload" ] || return 1
  printf '%s\n' "$payload"
}

_case_arm_payload() {
  local fragment="$1" word first index payload
  _fragment_command_word "$fragment" word || return 1
  if [ "$word" != "case" ]; then
    _first_shell_word "$fragment" || return 1
    first="$_FIRST_SHELL_WORD"
    # `_split_command_fragments` separates `;;`, so later case arms arrive as
    # `pattern) command`. Treat only a leading pattern terminator as a case body
    # to avoid interpreting arbitrary arguments containing `)` as shell code.
    case "$first" in
      *")") ;;
      *) return 1 ;;
    esac
  fi

  _unquoted_char_index "$fragment" ")" || return 1
  index="$_UNQUOTED_CHAR_INDEX"
  _trim_hook_fragment "${fragment:$((index + 1))}" payload
  [ -n "$payload" ] || return 1
  printf '%s\n' "$payload"
}

_structural_shell_payloads() {
  local fragment="$1"

  # These bodies are executable shell regions, but they are not command words
  # themselves. Extract them in one shared place so rm/find/grep/git policies
  # do not each learn their own partial model of shell structure.
  _case_arm_payload "$fragment" || true
  _function_body_payload "$fragment" || true
}

# Command and process substitutions are executable code even when the top-level
# command is harmless-looking (`echo $(rm -rf /)`, `cat <(git status -uall)`).
# Guard classifiers need to inspect those payloads without treating ordinary
# quoted prose as code, so this bounded scanner extracts only executable
# expansion bodies for recursive classification.
_executable_expansion_payloads() {
  local fragment="$1" ch next next2 quote="" paren_outer_quote="" payload="" arith_payload="" escaped=0 depth=0 arith_depth=0 in_paren=0 in_backtick=0 in_arith=0
  local i in_heredoc=0

  # A heredoc body ($2 is `heredoc`) expands like double-quoted text in which
  # quotes are ordinary characters: `Don't $(cmd)` runs cmd.
  if [ "${2:-}" = heredoc ]; then
    in_heredoc=1
    quote='"'
  fi

  local _sc_text="$fragment" _sc_start=-256 _sc_chunk="" _sc_block_start=-8192 _sc_block="" _sc_len next next2 _sc_run
  _sc_len=${#_sc_text}
  for ((i = 0; i < _sc_len; i++)); do
    _scan_char_at "$i"

    if [ "$escaped" -eq 1 ]; then
      if [ "$in_arith" -eq 1 ]; then
        arith_payload+="$ch"
      elif [ "$in_paren" -eq 1 ] || [ "$in_backtick" -eq 1 ]; then
        payload+="$ch"
      fi
      escaped=0
      continue
    fi

    if [ "$ch" = "\\" ] && [ "$quote" != "'" ]; then
      if [ "$in_arith" -eq 1 ]; then
        arith_payload+="$ch"
      elif [ "$in_paren" -eq 1 ] || [ "$in_backtick" -eq 1 ]; then
        payload+="$ch"
      fi
      escaped=1
      continue
    fi

    if [ "$in_backtick" -eq 1 ]; then
      if _scan_skip_inert "\\\`"; then
        payload+="$_sc_run"
        continue
      fi
      if [ "$ch" = "\`" ]; then
        [ -n "$payload" ] && printf '%s\0' "$payload"
        payload=""
        in_backtick=0
      else
        payload+="$ch"
      fi
      continue
    fi

    if [ "$in_arith" -eq 1 ]; then
      if [ -n "$quote" ]; then
        if { [ "$quote" = "ansi" ] && [ "$ch" = "'" ]; } ||
          { [ "$quote" != "ansi" ] && [ "$ch" = "$quote" ]; }; then
          quote=""
        fi
        arith_payload+="$ch"
        continue
      fi
      case "$ch" in
        "$")
          if [ "$next" = "'" ]; then
            quote="ansi"
            arith_payload+="$ch$next"
            ((i++))
          else
            arith_payload+="$ch"
          fi
          ;;
        "'" | '"')
          quote="$ch"
          arith_payload+="$ch"
          ;;
        "(")
          arith_depth=$((arith_depth + 1))
          arith_payload+="$ch"
          ;;
        ")")
          if [ "$next" = ")" ] && [ "$arith_depth" -eq 0 ]; then
            # Arithmetic expansion itself does not execute command words, but
            # command substitutions nested inside it still do. Re-scan only the
            # arithmetic body for executable expansions instead of classifying
            # the body as a command.
            [ -n "$arith_payload" ] && _executable_expansion_payloads "$arith_payload"
            arith_payload=""
            in_arith=0
            quote="$paren_outer_quote"
            paren_outer_quote=""
            ((i++))
          else
            [ "$arith_depth" -gt 0 ] && arith_depth=$((arith_depth - 1))
            arith_payload+="$ch"
          fi
          ;;
        *)
          arith_payload+="$ch"
          ;;
      esac
      continue
    fi

    if [ "$in_paren" -eq 1 ]; then
      if [ -n "$quote" ]; then
        if _scan_skip_quoted_inert; then
          payload+="$_sc_run"
          continue
        fi
        if { [ "$quote" = "ansi" ] && [ "$ch" = "'" ]; } ||
          { [ "$quote" != "ansi" ] && [ "$ch" = "$quote" ]; }; then
          quote=""
        fi
        payload+="$ch"
        continue
      fi
      case "$ch" in
        "$")
          if [ "$next" = "'" ]; then
            quote="ansi"
            payload+="$ch$next"
            ((i++))
          else
            payload+="$ch"
          fi
          ;;
        "'" | '"')
          quote="$ch"
          payload+="$ch"
          ;;
        "(")
          depth=$((depth + 1))
          payload+="$ch"
          ;;
        ")")
          if [ "$depth" -eq 0 ]; then
            [ -n "$payload" ] && printf '%s\0' "$payload"
            payload=""
            in_paren=0
            quote="$paren_outer_quote"
            paren_outer_quote=""
          else
            depth=$((depth - 1))
            payload+="$ch"
          fi
          ;;
        *)
          if _scan_skip_inert "\\\$'\"()"; then
            payload+="$_sc_run"
          else
            payload+="$ch"
          fi
          ;;
      esac
      continue
    fi

    # Top level: plain characters only matter inside a substitution.
    case "$quote" in
      "") _scan_skip_inert "\\\$'\"\`<>" && continue ;;
      '"') _scan_skip_inert "\\\$\"\`<>" && continue ;;
      *) _scan_skip_quoted_inert && continue ;;
    esac

    if [ "$quote" = "ansi" ]; then
      [ "$ch" = "'" ] && quote=""
      continue
    fi
    if [ "$quote" = "'" ]; then
      [ "$ch" = "'" ] && quote=""
      continue
    fi

    # Bash still runs command/process substitutions inside double quotes, and
    # single quotes are just literal characters there. Keep scanning executable
    # expansions while double-quoted so guards do not miss payloads.
    if [ "$quote" = '"' ]; then
      case "$ch" in
        '"')
          [ "$in_heredoc" -eq 1 ] || quote=""
          ;;
        "\`")
          in_backtick=1
          payload=""
          ;;
        "$")
          if [ "$next" = "(" ] && [ "$next2" = "(" ]; then
            in_arith=1
            paren_outer_quote="$quote"
            quote=""
            arith_payload=""
            arith_depth=0
            i=$((i + 2))
          elif [ "$next" = "(" ]; then
            in_paren=1
            paren_outer_quote="$quote"
            quote=""
            payload=""
            depth=0
            ((i++))
          fi
          ;;
        "<" | ">")
          if [ "$next" = "(" ]; then
            in_paren=1
            paren_outer_quote="$quote"
            quote=""
            payload=""
            depth=0
            ((i++))
          fi
          ;;
      esac
      continue
    fi

    case "$ch" in
      "'")
        quote="$ch"
        ;;
      '"')
        if [ "$quote" = '"' ]; then
          quote=""
        else
          quote="$ch"
        fi
        ;;
      "\`")
        in_backtick=1
        payload=""
        ;;
      "$")
        if [ "$next" = "'" ]; then
          quote="ansi"
          ((i++))
        elif [ "$next" = "(" ] && [ "$next2" = "(" ]; then
          in_arith=1
          paren_outer_quote="$quote"
          quote=""
          arith_payload=""
          arith_depth=0
          i=$((i + 2))
        elif [ "$next" = "(" ]; then
          in_paren=1
          paren_outer_quote="$quote"
          quote=""
          payload=""
          depth=0
          ((i++))
        fi
        ;;
      "<" | ">")
        if [ "$next" = "(" ]; then
          in_paren=1
          paren_outer_quote="$quote"
          quote=""
          payload=""
          depth=0
          ((i++))
        fi
        ;;
    esac
  done
}

_active_heredoc_payloads() {
  local text="$1" line pending="" marker body="" delim strip_tabs active
  local -a heredoc_delims=() heredoc_strips=() heredoc_actives=()

  # No `<<` means no heredoc, so there is no body to expand.
  [[ "$text" == *"<<"* ]] || return 0
  _hook_code_text "$text"
  text="$_HOOK_CODE_TEXT"
  local _LC_QUOTE _LC_OUTER _LC_ESCAPED _LC_BACKTICK _LC_PAREN _LC_ARITH _LC_PDEPTH _LC_ADEPTH _LC_POS _pending_bs
  _pending_reset

  while IFS= read -r line || [ -n "$line" ]; do
    _agentguard_deadline_ok || break
    if [ "${#heredoc_delims[@]}" -gt 0 ]; then
      marker="$line"
      if [ "${heredoc_strips[0]}" -eq 1 ]; then
        while [[ "$marker" == $'\t'* ]]; do
          marker="${marker#$'\t'}"
        done
      fi
      if [ "$marker" = "${heredoc_delims[0]}" ]; then
        # Heredoc expansion is scoped to the whole body, not one physical line.
        # Accumulating the body keeps multiline command substitutions visible
        # without treating inert body prose as top-level shell code.
        _flush_active_heredoc_payloads "$body" "${heredoc_actives[0]}"
        body=""
        heredoc_delims=("${heredoc_delims[@]:1}")
        heredoc_strips=("${heredoc_strips[@]:1}")
        heredoc_actives=("${heredoc_actives[@]:1}")
        continue
      fi
      if [ "${heredoc_actives[0]}" -eq 1 ]; then
        if [ -n "$body" ]; then
          body+=$'\n'"$line"
        else
          body="$line"
        fi
      fi
      continue
    fi

    _pending_append "$line"
    if ! _pending_command_complete_incremental; then
      continue
    fi

    while IFS=$'\t' read -r delim strip_tabs active; do
      [ -n "$delim" ] || continue
      heredoc_delims+=("$delim")
      heredoc_strips+=("$strip_tabs")
      heredoc_actives+=("$active")
    done < <(_heredoc_specs "$pending")
    _pending_reset
  done <<<"$text"

  [ "${#heredoc_delims[@]}" -gt 0 ] &&
    _flush_active_heredoc_payloads "$body" "${heredoc_actives[0]}"
}

# Print the executable fragments of command text $1 in the order they run, which
# extensions rely on: those of the original text, then any that only its code
# shows.
_hook_executable_fragments_uncached() {
  local text="$1" depth="${2:-0}" code fragments fragment count=0 _HOOK_MARK_DEPTH
  local -a blocks=('')
  local -A seen=()
  _hook_code_text "$text"
  code="$_HOOK_CODE_TEXT"
  if ! _has_original_text "$text" "$code"; then
    # Most commands: no second scan, and no process to capture the first.
    _hook_scan_fragments "$code" "$depth"
    return 0
  fi
  # The code is scanned first, one block of fragments per command. The scan of
  # the original skips the commands it shares with the code and prints a mark
  # with their position, where their block belongs. A command that looks like a
  # mark can only move fragments: every block is printed in the end.
  _HOOK_MARK_DEPTH="$depth"
  fragments="$(_hook_scan_fragments "$code" "$depth")"
  while IFS= read -r fragment; do
    if [ "$fragment" = $'\1' ]; then
      blocks[++count]=''
    elif [ -n "$fragment" ]; then
      blocks[count]+="$fragment"$'\n'
    fi
  done <<<"$fragments"
  while IFS= read -r fragment; do
    if [[ "$fragment" =~ ^$'\1'([0-9]+)$ ]]; then
      _hook_print_fragments "${blocks[10#${BASH_REMATCH[1]}]-}"
    elif [ "$fragment" != $'\1' ]; then
      _hook_print_fragments "$fragment"
    fi
  done < <(_scan_original_text "$text" "$depth" _hook_scan_fragments "$text" "$depth")
  while IFS= read -r fragment; do
    [ -n "${seen["x$fragment"]+x}" ] || printf '%s\n' "$fragment"
  done < <(printf '%s' "${blocks[@]}")
}

# Print each line of $1 and note it in the caller's `seen`.
_hook_print_fragments() {
  local fragment
  while IFS= read -r fragment; do
    [ -n "$fragment" ] || continue
    printf '%s\n' "$fragment"
    seen["x$fragment"]=1
  done <<<"$1"
}

_hook_scan_fragments() {
  local text="$1" depth="${2:-0}" command marked fragment payload

  while IFS= read -r -d '' command; do
    if _original_command_is_code "$command" "$depth"; then
      printf '\1%s\n' "${_HOOK_CODE_COMMANDS["x$command"]}"
      continue
    fi
    # Split a normalized parent fragment for command-word classifiers, but scan
    # executable expansions from the original command so nested heredocs keep
    # their newlines and can be classified accurately.
    while IFS= read -r marked; do
      _agentguard_deadline_ok || break
      _fragment_line "$marked" fragment
      printf '%s\n' "$fragment"
      if [ "$depth" -lt 2 ]; then
        # A plain fragment cannot carry structural, nested-shell, or env-split
        # payloads. Avoid three process substitutions per ordinary fragment;
        # wrappers and any shell syntax deliberately fall through to the full
        # scanners so conservative classification is unchanged.
        if _agentguard_direct_simple_fragment_command_word "$fragment" >/dev/null ||
          { _agentguard_command_text_is_plain_fragment "$fragment" &&
            _agentguard_plain_fragment_command_word "$fragment" >/dev/null; }; then
          continue
        fi
        if _may_have_structural_payloads "$fragment"; then
          while IFS= read -r payload; do
            _payload_lines "$payload" payload
            _hook_executable_fragments "$payload" $((depth + 1))
          done < <(_structural_shell_payloads "$marked")
        fi
        while IFS= read -r payload; do
          _payload_lines "$payload" payload
          _hook_executable_fragments "$payload" $((depth + 1))
        done < <(_nested_shell_payloads "$marked")
        # Per fragment, not per line: `env -S` must be decomposed wherever it
        # runs, not only as the first command. `true; env -S 'rm -rf /'` is one
        # line but the env invocation is the second fragment. (The protected
        # bare-Git scanner already calls this per fragment.)
        if _may_have_env_split_payloads "$fragment"; then
          while IFS= read -r payload; do
            _hook_executable_fragments "$payload" $((depth + 1))
          done < <(_env_split_payloads "$fragment")
        fi
      fi
    done < <(_split_command_fragments "$command")

    # Keep recursion bounded: hooks need conservative classification, not an
    # unbounded shell interpreter. Two levels catches normal agent-generated
    # wrappers while preventing pathological input from burning hook time.
    if [ "$depth" -lt 2 ]; then
      if _may_have_expansion_payloads "$command"; then
        while IFS= read -r -d '' payload; do
          _hook_executable_fragments "$payload" $((depth + 1))
        done < <(_executable_expansion_payloads "$command")
      fi
    fi
    # The end of this command's block (see _hook_executable_fragments_uncached).
    [ "${_HOOK_MARK_DEPTH-}" != "$depth" ] || printf '\1\n'
  done < <(_hook_command_lines "$text")

  # Unquoted heredoc bodies perform expansions before the command receives
  # stdin. Scan only those executable expansion payloads; the surrounding body
  # text remains prose so commit messages and generated files do not false-block.
  if [ "$depth" -lt 2 ]; then
    if [[ "$text" == *"<<"* ]]; then
      while IFS= read -r -d '' payload; do
        _hook_executable_fragments "$payload" $((depth + 1))
      done < <(_active_heredoc_payloads "$text")
    fi
  fi
}

_hook_executable_fragments() {
  local text="$1" depth="${2:-0}" fragments

  # The pre-bash hook asks many independent guards the same top-level question.
  # Cache only depth-0 scans so recursive payload scans keep their bounded,
  # freshly computed behavior.
  if [ "$depth" -eq 0 ] &&
    [ "${_HOOK_EXECUTABLE_FRAGMENTS_CACHE_TEXT+x}" = "x" ] &&
    [ "$_HOOK_EXECUTABLE_FRAGMENTS_CACHE_TEXT" = "$text" ]; then
    [ -n "$_HOOK_EXECUTABLE_FRAGMENTS_CACHE_VALUE" ] &&
      printf '%s\n' "$_HOOK_EXECUTABLE_FRAGMENTS_CACHE_VALUE"
    return 0
  fi

  if [ "$depth" -gt 0 ]; then
    _hook_executable_fragments_uncached "$text" "$depth"
    return 0
  fi
  fragments="$(_hook_executable_fragments_uncached "$text" 0)"
  _HOOK_EXECUTABLE_FRAGMENTS_CACHE_TEXT="$text"
  _HOOK_EXECUTABLE_FRAGMENTS_CACHE_VALUE="$fragments"
  [ -n "$fragments" ] && printf '%s\n' "$fragments"
}

_hook_cache_executable_fragments() {
  local text="$1"
  _HOOK_EXECUTABLE_FRAGMENTS_CACHE_TEXT="$text"
  _HOOK_EXECUTABLE_FRAGMENTS_CACHE_VALUE="$(_hook_executable_fragments_uncached "$text" 0)"
}

# Run "$@" with the fragments of command text $1 as its last argument, for
# bookkeeping that depends on their order: those of the code, then, if "$@"
# finds nothing (fails), those of the original text. The merged list that the
# guards read has all of them, but not in the order they run.
_hook_scan_code_first() {
  local text="$1"
  shift
  local original
  _hook_load_code_fragments "$text"
  "$@" "$_HOOK_CODE_FRAGMENTS" && return 0
  # Without either there is nothing to remove at any depth.
  [[ "$text" == *'#'* || "$text" == *'<<'* ]] || return 1
  # No depth matches -1, so no command counts as already covered by the code.
  original="$(_HOOK_CODE_TEXT_OFF=1 _HOOK_ORIGINAL_DEPTH=-1 && _hook_scan_fragments "$text" 0)"
  [ "$original" != "$_HOOK_CODE_FRAGMENTS" ] || return 1
  "$@" "$original"
}

_hook_load_all_fragments() {
  if [ "${_HOOK_EXECUTABLE_FRAGMENTS_CACHE_TEXT+x}" != x ] ||
    [ "$_HOOK_EXECUTABLE_FRAGMENTS_CACHE_TEXT" != "$1" ]; then
    _hook_cache_executable_fragments "$1"
  fi
}

# Put the fragments of the code of command text $1 in _HOOK_CODE_FRAGMENTS.
_HOOK_CODE_FRAGMENTS=''
unset _HOOK_CODE_FRAGMENTS_TEXT

_hook_load_code_fragments() {
  local text="$1"
  if [[ "$text" == *'#'* || "$text" == *'<<'* ]]; then
    [ "${_HOOK_CODE_FRAGMENTS_TEXT-}" != "$text" ] || return 0
    local _HOOK_CODE_ONLY=1
    _HOOK_CODE_FRAGMENTS="$(_hook_executable_fragments_uncached "$text" 0)"
  else
    # Nothing to remove at any depth, so both are the same.
    _hook_load_all_fragments "$text"
    _HOOK_CODE_FRAGMENTS="$_HOOK_EXECUTABLE_FRAGMENTS_CACHE_VALUE"
  fi
  _HOOK_CODE_FRAGMENTS_TEXT="$text"
}

# _hook_fragment_place ARRAY INDEX
#   Find where the hook's command text holds fragment INDEX of the array named
#   ARRAY, a list of its executable fragments in order. Store the text before
#   it (from the previous match of the same text on, so read only its end) in
#   _HOOK_FRAGMENT_BEFORE and the text after it, leading blanks and line
#   continuations skipped, in _HOOK_FRAGMENT_AFTER; return 1 when there is none
#   or _AGENTGUARD_DEADLINE has passed.
#
#   A plain text check; quoting tricks can fool it, which only matters for
#   contrived commands. The classifier lists a command substitution's commands
#   both among the outer command's pieces and again on their own, so
#   `f=$(a | grep x | head)` lists `grep x` twice for its one occurrence; a
#   listing past the last occurrence on the line is judged by that last
#   occurrence. Text that runs on into another word is a longer command sharing
#   this prefix (`grep x file` for `grep x`, or `echo "grep x"`), not an
#   occurrence. Only when none is left does one that ends a quote count, for a
#   pipeline in `bash -c "cat f | grep x"`.
_hook_fragment_place() {
  # Prefixed locals: ARRAY names a variable in the caller's scope.
  local _hfp_item="$1[$2]" _hfp_index="$2" _hfp_fragment _hfp_rest _hfp_gap _hfp_after _hfp_k
  local _hfp_before='' _hfp_found='' _hfp_quoted='' _hfp_quoted_after='' _hfp_occurrence=0
  _hfp_fragment=${!_hfp_item}
  for ((_hfp_k = 0; _hfp_k < _hfp_index; _hfp_k++)); do
    _hfp_item="$1[$_hfp_k]"
    [ "${!_hfp_item}" = "$_hfp_fragment" ] && _hfp_occurrence=$((_hfp_occurrence + 1))
  done
  _hfp_rest=$AGENTGUARD_CMD_TRIMMED
  _hfp_k=-1
  while [ "$_hfp_k" -lt "$_hfp_occurrence" ] && [[ "$_hfp_rest" == *"$_hfp_fragment"* ]]; do
    _hfp_gap=${_hfp_rest%%"$_hfp_fragment"*}
    # By length: `${rest#*"$fragment"}` takes time by the square of the text, in
    # one step that the time limit cannot interrupt.
    _hfp_rest=${_hfp_rest:${#_hfp_gap}+${#_hfp_fragment}}
    _hfp_after=$_hfp_rest
    while :; do
      _agentguard_deadline_ok || return 1
      _hfp_after=${_hfp_after#"${_hfp_after%%[![:blank:]]*}"}
      [[ "$_hfp_after" == $'\\\n'* ]] || break
      _hfp_after=${_hfp_after:2}
    done
    # A line continuation is a blank; `#` starts a comment only after one.
    case "$_hfp_after" in
      '#'*) [ "$_hfp_after" != "$_hfp_rest" ] || continue ;;
      '' | [\|\&\;\)\`]* | $'\n'*) ;;
      [\"\']*)
        _hfp_quoted=$_hfp_gap
        _hfp_quoted_after=$_hfp_after
        continue
        ;;
      *) continue ;;
    esac
    _hfp_before=$_hfp_gap
    _hfp_found=$_hfp_after
    _hfp_k=$((_hfp_k + 1))
  done
  if [ "$_hfp_k" -lt 0 ]; then
    [ -n "$_hfp_quoted" ] || return 1
    _hfp_before=$_hfp_quoted
    _hfp_found=$_hfp_quoted_after
  fi
  _HOOK_FRAGMENT_BEFORE=$_hfp_before
  _HOOK_FRAGMENT_AFTER=$_hfp_found
}

_agentguard_command_fact_is_executable() {
  local command="$1"

  # Hook guards match the command names they care about, so harmless control
  # fragments like `fi` and `done` can flow through internally. Public consumers
  # need a cleaner fact stream that contains executable command words only.
  case "$command" in
    */*) return 0 ;;
  esac
  case "$command" in
    "" | "!" | "{" | "}" | "case" | "coproc" | "do" | "done" | "elif" | \
      "else" | "esac" | "fi" | "for" | "function" | "if" | "in" | \
      "select" | "then" | "time" | "until" | "while")
      return 1
      ;;
  esac
  return 0
}

_agentguard_json_string() {
  local value="$1" out="" ch ord escaped
  local i

  local _sc_text="$value" _sc_start=-256 _sc_chunk="" _sc_block_start=-8192 _sc_block="" _sc_len next next2
  _sc_len=${#_sc_text}
  for ((i = 0; i < _sc_len; i++)); do
    _scan_char_at "$i"
    case "$ch" in
      '"') out+="\\\"" ;;
      \\) out+="\\\\" ;;
      $'\b') out+='\\b' ;;
      $'\f') out+='\\f' ;;
      $'\n') out+='\\n' ;;
      $'\r') out+='\\r' ;;
      $'\t') out+='\\t' ;;
      *)
        printf -v ord '%d' "'$ch"
        if [ "$ord" -lt 32 ]; then
          printf -v escaped '\\u%04x' "$ord"
          out+="$escaped"
        else
          out+="$ch"
        fi
        ;;
    esac
  done

  printf '"%s"' "$out"
}

_agentguard_command_text_is_simple_fragment() {
  local text="$1"

  # Public JSONL callers often classify many already-filtered one-line command
  # candidates. Avoid the full recursive scanner when there is no syntax that
  # can introduce additional executable fragments.
  [[ "$text" == *$'\n'* ]] && return 1
  [[ "$text" == *";"* ]] && return 1
  [[ "$text" == *"|"* ]] && return 1
  [[ "$text" == *"&"* ]] && return 1
  [[ "$text" == *"<"* ]] && return 1
  [[ "$text" == *">"* ]] && return 1
  [[ "$text" == *"("* ]] && return 1
  [[ "$text" == *")"* ]] && return 1
  [[ "$text" == *"{"* ]] && return 1
  [[ "$text" == *"}"* ]] && return 1
  [[ "$text" == *"\`"* ]] && return 1
  [[ "$text" == *"\$("* ]] && return 1
  [[ "$text" == *\\* ]] && return 1
  return 0
}

_agentguard_command_text_is_plain_fragment() {
  local text="$1"

  _agentguard_command_text_is_simple_fragment "$text" || return 1
  [[ "$text" == *"'"* ]] && return 1
  [[ "$text" == *'"'* ]] && return 1
  return 0
}

# Extract an unquoted direct command word from a structurally simple fragment.
# Quote-only argv without executable expansions are inert for recursive command
# discovery, so calls such as `printf '%s\n' x` need not pay the nested-shell
# scanners. Keep assignments, command prefixes, and execution wrappers on the
# full path: their effective command can occur after argv that needs real
# tokenization.
_agentguard_direct_simple_fragment_command_word() {
  local text="$1" output_name="${2:-}" word rest base ch next quote=""
  local i

  read -r word rest <<<"$text"
  case "$word" in
    "" | *=* | *"'"* | *'"'* | *'$'* | *"["* | *"]"* | *"*"* | *"?"*)
      return 1
      ;;
  esac

  # Control syntax outside quotes and substitutions inside double quotes can
  # introduce another command. A backslash inside a single-quoted format string
  # is inert; double-quoted escapes remain on the conservative parser path.
  local _sc_text="$text" _sc_start=-256 _sc_chunk="" _sc_block_start=-8192 _sc_block="" _sc_len next next2 _sc_run
  _sc_len=${#_sc_text}
  for ((i = 0; i < _sc_len; i++)); do
    _scan_char_at "$i"
    if [ "$quote" = "'" ]; then
      _scan_skip_inert "'" && continue
      [ "$ch" = "'" ] && quote=""
      continue
    fi
    if [ "$quote" = '"' ]; then
      _scan_skip_inert "\"\\\`\$" && continue
      case "$ch" in
        '"') quote="" ;;
        \\ | \`) return 1 ;;
        '$') [ "$next" = "(" ] && return 1 ;;
      esac
      continue
    fi

    _scan_skip_inert "'\"\\\`\$;|&<>(){}"$'\n' && continue
    case "$ch" in
      "'") quote="'" ;;
      '"') quote='"' ;;
      \\ | \`) return 1 ;;
      '$') [ "$next" = "(" ] && return 1 ;;
      ';' | '|' | '&' | '<' | '>' | '(' | ')' | '{' | '}' | $'\n')
        return 1
        ;;
    esac
  done

  _word_after_last "$word" / base
  case "$base" in
    "!" | if | then | elif | while | until | do | else | coproc | \
      command | builtin | exec | time | noglob | nocorrect | \
      env | sudo | doas | nohup | nice | ionice | setsid | stdbuf | caffeinate | \
      timeout | xargs | \
      bash | dash | ksh | sh | zsh | fish | eval | wait-until)
      return 1
      ;;
  esac
  ! _agentguard_is_runner "$base" || return 1

  if [ -n "$output_name" ]; then
    printf -v "$output_name" '%s' "$word"
  else
    printf '%s' "$word"
  fi
}

_agentguard_plain_fragment_command_word() {
  local text="$1" output_name="${2:-}" i=0 word base
  local -a words=()

  read -r -a words <<<"$text"
  [ "${#words[@]}" -gt 0 ] || return 1

  while [ "$i" -lt "${#words[@]}" ]; do
    word="${words[$i]}"
    _word_after_last "$word" / base
    case "$word" in
      [A-Za-z_]=* | [A-Za-z_][A-Za-z0-9_]*=*)
        ((i++))
        continue
        ;;
    esac
    case "$base" in
      "" | "!" | if | then | elif | while | until | do | else | coproc | command | builtin | exec | time | \
        noglob | nocorrect)
        ((i++))
        continue
        ;;
      env | sudo | doas | nohup | nice | ionice | setsid | stdbuf | caffeinate | \
        timeout | xargs)
        return 1
        ;;
      -*)
        # An option of `command`, `exec` or `time`; the full walk knows those.
        return 1
        ;;
      bash | dash | ksh | sh | zsh | fish | eval | wait-until)
        return 1
        ;;
      *)
        ! _agentguard_is_runner "$base" || return 1
        if [ -n "$output_name" ]; then
          printf -v "$output_name" '%s' "$word"
        else
          printf '%s' "$word"
        fi
        return 0
        ;;
    esac
  done

  return 1
}

_agentguard_command_fact_json() {
  local fragment="$1" command="$2" basename
  _word_after_last "$command" / basename

  printf '{"fragment":'
  _agentguard_json_string "$fragment"
  printf ',"command":'
  _agentguard_json_string "$command"
  printf ',"basename":'
  _agentguard_json_string "$basename"
  printf '}'
}

_agentguard_command_facts_array_json() {
  local text="$1" fragment command first=1

  printf '['

  if _agentguard_command_text_is_plain_fragment "$text"; then
    command="$(_agentguard_plain_fragment_command_word "$text")" || command=""
    if [ -n "$command" ] && _agentguard_command_fact_is_executable "$command"; then
      _agentguard_command_fact_json "$text" "$command"
      printf ']'
      return 0
    fi
  fi

  while IFS= read -r fragment; do
    _fragment_command_word "$fragment" command || continue
    _agentguard_command_fact_is_executable "$command" || continue
    [ -n "$command" ] || continue
    if [ "$first" -eq 1 ]; then
      first=0
    else
      printf ','
    fi
    _agentguard_command_fact_json "$fragment" "$command"
  done < <(_hook_executable_fragments "$text")
  printf ']'
}

# Public classifier API for non-hook consumers. Keep this wrapper thin so
# AgentGuard's hook guards and policy-audit callers share one command-word
# model, while the hook-specific block/warn decisions stay owned by hooks.
agentguard_classify_command_json() {
  local text="$1"

  printf '{"commands":'
  _agentguard_command_facts_array_json "$text"
  printf '}\n'
}

agentguard_classify_command_record_json() {
  local text="$1"

  printf '{"input":'
  _agentguard_json_string "$text"
  printf ',"commands":'
  _agentguard_command_facts_array_json "$text"
  printf '}\n'
}

# Tokenize one command fragment into shell words, preserving quoted whitespace
# as part of the word. This is still a shallow lexer: it strips quotes and
# backslash escapes, but it does not evaluate expansions or substitutions.
# Single-entry token cache. Tokenizing is a pure function of the fragment,
# and guard bursts resolve several verdicts per fragment (git subcommand,
# options, bare-git untracked checks), each re-tokenizing today.
# `_fragment_prime_token_cache` must run in the current shell to persist;
# `_fragment_tokens` only READS the cache, so hits work even from subshells
# (whose own primes die with them but still collapse their internal
# re-tokenizations to one).
_FRAGMENT_TOKENS_CACHE_FRAG=''
_FRAGMENT_TOKENS_CACHE_LINES=''
_FRAGMENT_TOKENS_CACHE_SET=''
# Earlier primes in this shell, as parallel arrays (values carry the same `x`
# sentinel). Guards walk all fragments once per guard, so the single entry
# above alone missed about three times in four. Indexed arrays rather than an
# associative one: `_hook_load_command_classifier` sources this file inside a
# function, where `declare -A` would be local and a later lookup would
# arithmetic-evaluate the fragment text as an index. The cap bounds the linear
# lookup on commands with thousands of fragments.
_FRAGMENT_TOKENS_MEMO_KEYS=()
_FRAGMENT_TOKENS_MEMO_LINES=()
_FRAGMENT_TOKENS_MEMO_MAX=64

_fragment_prime_token_cache() {
  local fragment="$1" lines='' k
  if [ -n "$_FRAGMENT_TOKENS_CACHE_SET" ] && [ "$_FRAGMENT_TOKENS_CACHE_FRAG" = "$fragment" ]; then
    return 0
  fi
  for ((k = 0; k < ${#_FRAGMENT_TOKENS_MEMO_KEYS[@]}; k++)); do
    if [ "${_FRAGMENT_TOKENS_MEMO_KEYS[k]}" = "$fragment" ]; then
      lines="${_FRAGMENT_TOKENS_MEMO_LINES[k]}"
      break
    fi
  done
  if [ -z "$lines" ]; then
    # Scan in this shell: a `$(...)` capture here forked once per miss.
    _fragment_tokens_scan "$fragment" lines
    lines+=x
    if [ "${#_FRAGMENT_TOKENS_MEMO_KEYS[@]}" -lt "$_FRAGMENT_TOKENS_MEMO_MAX" ]; then
      _FRAGMENT_TOKENS_MEMO_KEYS+=("$fragment")
      _FRAGMENT_TOKENS_MEMO_LINES+=("$lines")
    fi
  fi
  _FRAGMENT_TOKENS_CACHE_FRAG="$fragment"
  _FRAGMENT_TOKENS_CACHE_LINES="$lines"
  _FRAGMENT_TOKENS_CACHE_SET=1
}

# Fill the array named by $2 with the tokens of fragment $1, exactly as
# `while IFS= read -r w; do arr+=("$w"); done < <(_fragment_tokens ...)` did
# into an empty array, without the process substitution's fork. That loop
# split the token stream on newlines and dropped an unterminated tail; a
# token holding a quoted newline therefore spans two elements, and that
# behavior is kept. A here-string adds the final newline the stream already
# had, and an empty stream must yield no elements rather than one empty one.
# Cut the last character by its position: `${text%x}` takes a second on Android
# for a text of 200 KiB, and guards call this dozens of times.
_fragment_token_words() {
  local _ftw_lines _ftw_length
  _fragment_prime_token_cache "$1"
  _ftw_length=$((${#_FRAGMENT_TOKENS_CACHE_LINES} - 1))
  _ftw_lines="${_FRAGMENT_TOKENS_CACHE_LINES:0:_ftw_length}"
  if ((_ftw_length > 0)) && [ "${_ftw_lines:_ftw_length-1}" = $'\n' ]; then
    mapfile -t "$2" <<<"${_ftw_lines:0:_ftw_length-1}"
  elif [[ "$_ftw_lines" == *$'\n'* ]]; then
    mapfile -t "$2" <<<"${_ftw_lines%$'\n'*}"
  else
    mapfile -t "$2" </dev/null
  fi
}

_fragment_tokens() {
  local tokens
  if [ -n "$_FRAGMENT_TOKENS_CACHE_SET" ] && [ "$_FRAGMENT_TOKENS_CACHE_FRAG" = "$1" ]; then
    printf '%s' "${_FRAGMENT_TOKENS_CACHE_LINES:0:${#_FRAGMENT_TOKENS_CACHE_LINES}-1}"
    return 0
  fi
  _fragment_tokens_scan "$1" tokens
  printf '%s' "$tokens"
}

# Store the newline-terminated token stream of fragment $1 in the variable
# named by $2 (the stream _fragment_tokens prints); $2 must not name one of
# this scanner's locals.
_fragment_tokens_scan() {
  local fragment="$1" ch quote="" word="" escaped=0 started=0 _fts_out=""
  local i

  local _sc_text="$fragment" _sc_start=-256 _sc_chunk="" _sc_block_start=-8192 _sc_block="" _sc_len next next2 _sc_run
  _sc_len=${#_sc_text}
  for ((i = 0; i < _sc_len; i++)); do
    _scan_char_at "$i"
    if [ "$escaped" -eq 1 ]; then
      word+="$ch"
      escaped=0
      started=1
      continue
    fi

    if [ "$ch" = "\\" ] && [ "$quote" != "'" ]; then
      escaped=1
      started=1
      continue
    fi

    if [ -n "$quote" ]; then
      if _scan_skip_quoted_inert; then
        word+="$_sc_run"
        started=1
        continue
      fi
      if { [ "$quote" = "ansi" ] && [ "$ch" = "'" ]; } ||
        { [ "$quote" != "ansi" ] && [ "$ch" = "$quote" ]; }; then
        quote=""
      else
        word+="$ch"
      fi
      started=1
      continue
    fi

    case "$ch" in
      "$")
        if [ "$next" = "'" ]; then
          quote="ansi"
          started=1
          ((i++))
        else
          word+="$ch"
          started=1
        fi
        ;;
      "'" | '"')
        quote="$ch"
        started=1
        ;;
      [[:space:]])
        if [ "$started" -eq 1 ]; then
          _fts_out+="$word"$'\n'
          word=""
          started=0
        fi
        ;;
      *)
        if _scan_skip_inert "\\\$'\"[:space:]"; then
          word+="$_sc_run"
        else
          word+="$ch"
        fi
        started=1
        ;;
    esac
  done

  if [ "$escaped" -eq 1 ]; then
    word+="\\"
  fi
  [ "$started" -eq 1 ] && _fts_out+="$word"$'\n'
  printf -v "$2" '%s' "$_fts_out"
}

# Find the end of the unquoted substitution whose `(` is character $2 of text
# $1, and store the index of its `)` in _SUBSTITUTION_END. Its spaces do not end
# a word: in `git -C $(dirname x) push` the subcommand is `push`. Fails when the
# text ends first, as in a fragment that was cut at a `|` within it.
_SUBSTITUTION_END=''
_substitution_end() {
  local ch next next2 quote='' depth=0 i
  local _sc_text="$1" _sc_start=-256 _sc_chunk="" _sc_block_start=-8192 _sc_block="" _sc_len _sc_run
  _sc_len=${#_sc_text}
  for ((i = $2; i < _sc_len; i++)); do
    _scan_char_at "$i"
    if [ "$ch" = "\\" ] && [ "$quote" != "'" ]; then
      ((i++))
      continue
    fi
    if [ -n "$quote" ]; then
      _scan_skip_quoted_inert && continue
      case "$quote" in
        ansi) [ "$ch" != "'" ] || quote='' ;;
        *) [ "$ch" != "$quote" ] || quote='' ;;
      esac
      continue
    fi
    case "$ch" in
      "$")
        if [ "$next" = "'" ]; then
          quote=ansi
          ((i++))
        fi
        ;;
      "'" | '"') quote="$ch" ;;
      "(") ((++depth)) ;;
      ")")
        if ((--depth == 0)); then
          _SUBSTITUTION_END="$i"
          return 0
        fi
        ;;
      *) _scan_skip_inert "\\\$'\"()" || : ;;
    esac
  done
  return 1
}

# Store in the variable named by $2 how fragment $1 reads when its words end
# where the shell ends them, and fail when that is no different. The tokenizer
# above knows only spaces, so it takes `~>/dev/null` for one word and
# `$(dirname x)` for two. Here a redirection right behind a word is left out,
# and a substitution with spaces is `$()`.
#
# `<` and `>` compare in `((top<n))`. The parts of a `for ((` are fragments of
# their own, so the first word of a fragment stays whole as well.
#
# Guards judge both readings: this one finds the command and its options, and
# the other one still sees the words within a substitution.
_fragment_joined() {
  local ch next next2 quote="" escaped=0 cut="" unclosed="" changed=1 out="" word="" run
  local first=1 arithmetic=""
  # What can stand in front of `<` and `>` and belong to them: the number or
  # {name} of a descriptor, and their own first characters.
  local own='^([0-9]*|\{[A-Za-z_][A-Za-z0-9_]*\})[<>]*$'
  local i
  local _sc_text="$1" _sc_start=-256 _sc_chunk="" _sc_block_start=-8192 _sc_block="" _sc_len _sc_run
  _sc_len=${#_sc_text}
  for ((i = 0; i < _sc_len; i++)); do
    _scan_char_at "$i"
    run="$ch"
    if [ "$escaped" -eq 1 ]; then
      escaped=0
    elif [ "$ch" = "\\" ] && [ "$quote" != "'" ]; then
      escaped=1
    elif [ -n "$quote" ]; then
      if _scan_skip_quoted_inert; then
        run="$_sc_run"
      elif { [ "$quote" = ansi ] && [ "$ch" = "'" ]; } || [ "$ch" = "$quote" ]; then
        quote=""
      fi
    else
      case "$ch" in
        "$")
          if [ "$next" = "'" ]; then
            quote=ansi
            run="$ch$next"
            ((i++))
          elif [ "$next" != "(" ] || [ -n "$unclosed" ]; then
            :
          elif _substitution_end "$_sc_text" "$((i + 1))"; then
            run="${_sc_text:i:_SUBSTITUTION_END-i+1}"
            i="$_SUBSTITUTION_END"
            if [[ "$run" == *[[:space:]]* ]]; then
              # shellcheck disable=SC2016 # Text of the command.
              run='$()'
              changed=0
            fi
          else
            # It holds all that follow, so there is no need to look again.
            unclosed=1
          fi
          ;;
        "'" | '"') quote="$ch" ;;
        "(") [ "$next" != "(" ] || arithmetic=1 ;;
        [[:space:]])
          [ -z "$word" ] || first=""
          cut=""
          word=""
          out+="$ch"
          continue
          ;;
        "<" | ">")
          # `<(` and `>(` stand for a file name and can be part of a word. By
          # length first: a match for each of many `>` would take minutes.
          if [ -z "$cut$first$arithmetic" ] && [ "$next" != "(" ] && { [ "${#word}" -gt 64 ] || [[ ! "$word" =~ $own ]]; }; then
            cut=1
            changed=0
          fi
          ;;
        *) ! _scan_skip_inert "\\\$'\"<>([:space:]" || run="$_sc_run" ;;
      esac
    fi
    if [ -z "$cut" ]; then
      word+="$run"
      out+="$run"
    fi
  done
  printf -v "$2" '%s' "$out"
  return "$changed"
}

# Fill the protected bare-Git settings from a file when the environment has
# none. An agent started by a service or a scheduler never loads the user's
# shell setup, while the shell it runs commands in may, so without this the
# launcher would be active and its guard would not.
#
# The settings are one unit: an environment that sets the Git dir, even to an
# empty value, wins as a whole. The file can only turn this protection on. No
# other AGENTGUARD_* setting is read from it, because an agent can write files
# and must not be able to relax its own guards with one. For the same reason
# reading it is bounded: this runs before the classification deadline is set,
# and a hook that outlives the host's timeout lets the command through.
_protected_bare_git_load_settings() {
  [ -z "${AGENTGUARD_PROTECTED_BARE_GIT_DIR+x}" ] || return 0
  local base content='' line name value
  case "${XDG_CONFIG_HOME:-}" in
    /*) base="${XDG_CONFIG_HOME%/}" ;;
    *)
      [ -n "${HOME:-}" ] || return 0
      base="$HOME/.config"
      ;;
  esac
  [ -f "$base/agentguard/protected-git.conf" ] &&
    [ -r "$base/agentguard/protected-git.conf" ] || return 0
  # Up to the first NUL or 16384 characters, whatever the size of the file.
  IFS= read -r -d '' -n 16384 content <"$base/agentguard/protected-git.conf" || :
  while IFS= read -r line || [ -n "$line" ]; do
    name="${line%%=*}"
    value="${line#*=}"
    case "$name" in
      AGENTGUARD_PROTECTED_BARE_GIT_DIR | AGENTGUARD_PROTECTED_BARE_GIT_WORK_TREE | \
        AGENTGUARD_PROTECTED_BARE_GIT_ALIASES | AGENTGUARD_PROTECTED_BARE_GIT_LAUNCHER | \
        AGENTGUARD_PROTECTED_BARE_GIT_STATUS_MESSAGE | AGENTGUARD_PROTECTED_BARE_GIT_LS_FILES_MESSAGE | \
        AGENTGUARD_PROTECTED_BARE_GIT_CLEAN_MESSAGE | AGENTGUARD_PROTECTED_BARE_GIT_ADD_MESSAGE) ;;
      *) continue ;;
    esac
    [ "$name" != "$line" ] || continue
    value="${value%$'\r'}"
    # shellcheck disable=SC2088 # The literal tilde of the file is expanded here.
    case "$value" in
      '~') value="${HOME:-}" ;;
      '~/'*) value="${HOME:-}/${value#??}" ;;
    esac
    # The alias list is split into words where it is used, which would also
    # expand a file name pattern. Only plain names are aliases.
    case "$name:$value" in
      *_ALIASES:*[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_\ ]*) continue ;;
    esac
    printf -v "$name" '%s' "$value"
    # shellcheck disable=SC2163 # Export the variable that $name names.
    export "$name"
  done <<<"$content"
  # A shared file may name a repository this machine does not have.
  if [ ! -d "${AGENTGUARD_PROTECTED_BARE_GIT_DIR:-}" ]; then
    unset AGENTGUARD_PROTECTED_BARE_GIT_DIR
  fi
}
_protected_bare_git_load_settings

_protected_bare_git_configured() {
  [ -n "${AGENTGUARD_PROTECTED_BARE_GIT_DIR:-}" ]
}

_protected_bare_git_dir() {
  _protected_bare_git_configured || return 1
  printf '%s\n' "$AGENTGUARD_PROTECTED_BARE_GIT_DIR"
}

_protected_bare_git_work_tree() {
  _protected_bare_git_configured || return 1
  printf '%s\n' "${AGENTGUARD_PROTECTED_BARE_GIT_WORK_TREE:-${HOME:-}}"
}

_protected_bare_git_alias_configured() {
  local wanted="$1" alias_name
  for alias_name in ${AGENTGUARD_PROTECTED_BARE_GIT_ALIASES:-}; do
    [ "$alias_name" = "$wanted" ] && return 0
  done
  return 1
}

_protected_bare_git_initial_path_vars() {
  local alias_name vars=""
  for alias_name in ${AGENTGUARD_PROTECTED_BARE_GIT_ALIASES:-}; do
    vars="${vars} $alias_name "
  done
  printf '%s' "$vars"
}

_protected_bare_git_launcher() {
  [ -n "${AGENTGUARD_PROTECTED_BARE_GIT_LAUNCHER:-}" ] || return 1
  printf '%s\n' "$AGENTGUARD_PROTECTED_BARE_GIT_LAUNCHER"
}

_protected_bare_git_message() {
  local kind="$1"
  case "$kind" in
    status)
      printf '%s\n' "${AGENTGUARD_PROTECTED_BARE_GIT_STATUS_MESSAGE:-do not run protected bare-Git status with untracked files enabled. Inspect a scoped path with git ls-files --others --exclude-standard -- <path>.}"
      ;;
    ls-files)
      printf '%s\n' "${AGENTGUARD_PROTECTED_BARE_GIT_LS_FILES_MESSAGE:-do not list every untracked file in the protected bare-Git work tree. Use git ls-files --others --exclude-standard -- <path> for a scoped check.}"
      ;;
    clean)
      printf '%s\n' "${AGENTGUARD_PROTECTED_BARE_GIT_CLEAN_MESSAGE:-do not run unscoped git clean in the protected bare-Git work tree. Inspect a scoped path with git clean --dry-run -- <path>.}"
      ;;
    add)
      printf '%s\n' "${AGENTGUARD_PROTECTED_BARE_GIT_ADD_MESSAGE:-do not stage the whole protected bare-Git work tree. Stage explicit paths with git add -- <path>.}"
      ;;
  esac
}

# Fast prefilter before paying for the fragment scanner. This intentionally
# accepts false positives: the expensive path is still cheap compared with a
# mistaken untracked walk of a protected bare-Git work tree.
_protected_bare_git_scan_candidate() {
  local text="$1" normalized git_dir git_base alias_name
  _protected_bare_git_configured || return 1

  normalized="${text//\\/}"
  normalized="${normalized//\"/}"
  normalized="${normalized//\'/}"
  git_dir="$(_protected_bare_git_dir)" || return 1
  git_base="${git_dir##*/}"

  if [[ "$text" == *"GIT_DIR="* ||
    "$text" == *"GIT_CONFIG_KEY_"* ||
    "$text" == *"$git_dir"* ||
    "$normalized" == *"GIT_DIR="* ||
    "$normalized" == *"GIT_CONFIG_KEY_"* ||
    "$normalized" == *"$git_dir"* ]]; then
    return 0
  fi
  if [ -n "$git_base" ] &&
    [[ "$text" == *"$git_base"* || "$normalized" == *"$git_base"* ]]; then
    return 0
  fi

  for alias_name in ${AGENTGUARD_PROTECTED_BARE_GIT_ALIASES:-}; do
    [[ "$text" == *"$alias_name"* || "$normalized" == *"$alias_name"* ]] &&
      return 0
  done

  # The hook process can inherit Git environment from the agent shell. If that
  # points at the protected bare repo, raw `git ...` commands need the same
  # guard even when command text does not spell out the repo path.
  if [[ "$normalized" == *git* ]] && [ -n "${GIT_DIR:-}" ] && _is_protected_bare_git_path "$GIT_DIR"; then
    return 0
  fi

  # A configured PATH-visible `git` launcher can make plain `git ...` operate
  # on the protected bare repo. Model that ambient context before the command
  # runs, otherwise `git status -uall` can still walk the whole work tree.
  if [[ "$normalized" == *git* ]] && _protected_bare_git_launcher_dir_context "$PWD"; then
    return 0
  fi

  # Nested shells can refer to exported aliases (`$repo`, `$GIT_DIR`) without
  # spelling the protected path in the child command text.
  [[ -n "${_PROTECTED_BARE_GIT_PATH_VARS:-}" && "$normalized" == *git* ]]
}

# Put the directory in which command text $1 runs in _LEADING_CD_DIR, if it
# starts with a plain `cd` and stays there. Fails for everything else.
#
# This decides where a guard looks, so a wrong answer is a bypass. Following
# `cd` through a command in general is not worth that: it may fail, not run, or
# run in another process. Only one form is read: a literal path right at the
# start, then `&&`, `;`, or a newline, and in the rest no word that could change
# or hide the directory, make or remove a repository, or leave the `cd` behind
# in a background job. Such a word in quoted text counts too.
_LEADING_CD_DIR=''

# shellcheck disable=SC2016 # `$HOME` is command text here, not an expansion.
_leading_cd_dir() {
  local text="$1" rest target
  local path='[A-Za-z0-9_./][A-Za-z0-9_./-]*' home='\$HOME|\$\{HOME\}'
  local lead="^[[:space:]]*cd([[:blank:]]+(~(/$path)?|($home)(/$path)?|$path|\"($home)(/$path)?\"|\"$path\"))?[[:blank:]]*(&&|;|"$'\n)'
  local moves='(^|[^[:alnum:]_-])(cd|pushd|popd|chdir|env|eval|source|init|clone|-C)([^[:alnum:]_-]|$)'
  local sources='(^|[;&|({'$'\n''])[[:space:]]*\.[[:space:]]'
  local removes='\.git([^[:alnum:]]|$)|(^|[^[:alnum:]_])(rm|mv)[[:space:]][^;&|]*(\{\.|\.g?[*?[{])' background='[^&<>]&([^&>]|$)'
  [[ "$text" =~ $lead ]] || return 1
  target="${BASH_REMATCH[2]//\"/}"
  rest="${text:${#BASH_REMATCH[0]}}"
  [[ ! "$rest" =~ $background ]] || return 1
  rest="${rest//\\$'\n'/}"
  rest="${rest//[\\\"\']/}"
  [[ ! "$rest" =~ $moves && ! "$rest" =~ $sources && ! "$rest" =~ $removes ]] || return 1
  case "$target" in
    '') target="~" ;;
    '$HOME'*) target="$HOME${target#'$HOME'}" ;;
    '${HOME}'*) target="$HOME${target#'${HOME}'}" ;;
    "~"* | /* | .*) ;;
    # A search path could send a relative name elsewhere.
    *) [ -z "${CDPATH-}" ] || return 1 ;;
  esac
  _LEADING_CD_DIR="$(_hook_resolve_dir "$PWD" "$target")"
}

# Block command text $1 if it would run a broad git command on the protected
# work tree.
_block_protected_bare_git_command() {
  local text="$1" start="$PWD"
  _protected_bare_git_configured || return 0
  # The scan judges every command by $PWD, so go where the command goes.
  if [[ "$text" == *git* ]] && _leading_cd_dir "$text"; then
    CDPATH='' cd -- "$_LEADING_CD_DIR" 2>/dev/null || :
  fi
  # Keep the common path cheap: most commands never enter the scanner.
  if _protected_bare_git_scan_candidate "$text"; then
    _block_protected_bare_git_untracked_scans "$text"
  fi
  [ "$PWD" = "$start" ] || CDPATH='' cd -- "$start" 2>/dev/null || :
}

# Track just enough assignment state to classify later fragments. Bash would be
# the only complete parser, but the hook must decide before the command runs, so
# this models the variable forms that affect protected bare-Git routing.
_PROTECTED_BARE_GIT_PATH_VARS="$(_protected_bare_git_initial_path_vars)"
declare -A _HOOK_ASSIGNMENTS=()
declare -A _HOOK_EXPORTED_ASSIGNMENTS=()
declare -A _HOOK_READONLY_ASSIGNMENTS=()
declare -A _HOOK_FUNCTION_BODIES=()
_HOOK_CASE_ACTIVE=0
_HOOK_CASE_WORD=""
_HOOK_CASE_MATCHED=0

# Normalize paths lexically only; resolving symlinks here would make the guard
# depend on filesystem state and could turn a cheap classification pass into I/O.
_normalize_path_lexically() {
  local path="$1" part result="" leading_slash=0
  local -a parts=() out=()

  [[ "$path" == /* ]] && leading_slash=1
  IFS=/ read -r -a parts <<<"$path"
  for part in "${parts[@]}"; do
    case "$part" in
      "" | .)
        ;;
      ..)
        if [ "${#out[@]}" -gt 0 ]; then
          unset "out[$((${#out[@]} - 1))]"
          out=("${out[@]}")
        elif [ "$leading_slash" -eq 0 ]; then
          out+=("..")
        fi
        ;;
      *)
        out+=("$part")
        ;;
    esac
  done

  if [ "$leading_slash" -eq 1 ]; then
    result="/"
  fi
  for part in "${out[@]}"; do
    if [ -z "$result" ] || [ "$result" = "/" ]; then
      result="${result}${part}"
    else
      result="${result}/${part}"
    fi
  done

  [ -n "$result" ] || result="."
  printf '%s' "$result"
}

# Alias expansion is deliberately shallow and bounded. Agent commands often use
# `repo=$ALIAS` or `GIT_DIR=$repo`; unbounded shell-like expansion would be both
# slower and riskier than the conservative cases the guard needs.
_expand_path_aliases() {
  local value="$1" name suffix replacement depth
  for ((depth = 0; depth < 6; depth++)); do
    name=""
    suffix=""
    replacement=""

    if [[ "$value" =~ ^\$([A-Za-z_][A-Za-z0-9_]*)(/.*)?$ ]]; then
      name="${BASH_REMATCH[1]}"
      suffix="${BASH_REMATCH[2]:-}"
    elif [[ "$value" =~ ^\$\{([A-Za-z_][A-Za-z0-9_]*)\}(/.*)?$ ]]; then
      name="${BASH_REMATCH[1]}"
      suffix="${BASH_REMATCH[2]:-}"
    else
      break
    fi

    case "$name" in
      HOME)
        replacement="$HOME"
        ;;
      *)
        if [ -n "${_HOOK_ASSIGNMENTS[$name]+x}" ]; then
          replacement="${_HOOK_ASSIGNMENTS[$name]}"
        elif [ -n "${!name+x}" ]; then
          replacement="${!name}"
        elif _protected_bare_git_alias_configured "$name"; then
          replacement="$(_protected_bare_git_dir)" || break
        else
          break
        fi
        ;;
    esac

    _strip_outer_quotes "$replacement" replacement
    replacement="${replacement//\"/}"
    replacement="${replacement//\'/}"
    replacement="${replacement//\\/}"
    value="${replacement}${suffix}"
  done

  printf '%s' "$value"
}

_expand_home_path_token() {
  local value="$1" tilde="~"
  case "$value" in
    "$tilde")
      value="$HOME"
      ;;
    "$tilde"/*)
      value="$HOME/${value#"$tilde"/}"
      ;;
    "\$HOME")
      value="$HOME"
      ;;
    "\$HOME"/*)
      value="$HOME/${value#"\$HOME"/}"
      ;;
    "\${HOME}")
      value="$HOME"
      ;;
    "\${HOME}"/*)
      value="$HOME/${value#"\${HOME}"/}"
      ;;
  esac
  printf '%s' "$value"
}

# The protected bare repo is configured by the integration layer. Agentguard
# only knows that an unscoped untracked scan against this bare work tree is too
# broad to run from an automated hook.
_is_protected_bare_git_path() {
  local value protected
  _protected_bare_git_configured || return 1
  _strip_outer_quotes "$1" value
  value="${value//\"/}"
  value="${value//\'/}"
  value="${value//\\/}"
  value="$(_expand_path_aliases "$value")"
  value="$(_expand_home_path_token "$value")"
  protected="$(_expand_path_aliases "$(_protected_bare_git_dir)")"
  protected="$(_expand_home_path_token "$protected")"

  while [[ "$value" == */ ]]; do
    value="${value%/}"
  done
  while [[ "$protected" == */ ]]; do
    protected="${protected%/}"
  done
  value="$(_normalize_path_lexically "$value")"
  protected="$(_normalize_path_lexically "$protected")"

  [ "$value" = "$protected" ]
}

_forget_assignment() {
  local name="$1"
  _shell_name_is_valid "$name" || return 0
  [ -n "${_HOOK_READONLY_ASSIGNMENTS[$name]+x}" ] && return 0
  unset "_HOOK_ASSIGNMENTS[$name]"
  unset "_HOOK_EXPORTED_ASSIGNMENTS[$name]"
  _PROTECTED_BARE_GIT_PATH_VARS="${_PROTECTED_BARE_GIT_PATH_VARS// $name / }"
}

_export_assignment() {
  local name="$1"
  _shell_name_is_valid "$name" || return 0
  if [ -n "${_HOOK_ASSIGNMENTS[$name]+x}" ]; then
    _HOOK_EXPORTED_ASSIGNMENTS[$name]="${_HOOK_ASSIGNMENTS[$name]}"
  fi
}

_unexport_assignment() {
  local name="$1"
  _shell_name_is_valid "$name" || return 0
  unset "_HOOK_EXPORTED_ASSIGNMENTS[$name]"
}

_remember_function_definition() {
  local fragment="$1" name payload

  name="$(_function_definition_name "$fragment")" || return 0
  payload="$(_function_body_payload "$fragment")" || return 0
  _HOOK_FUNCTION_BODIES[$name]="$payload"
}

# Remember assignment effects across fragments so chains like
# `repo=$BARE_HOME_GIT; git --git-dir "$repo" status -uall` are guarded. The
# implementation handles common assignment builtins rather than all Bash syntax;
# unknown forms fail open to normal command execution unless a later fragment is
# clearly a protected bare-Git command.
_remember_protected_bare_git_path_assignments() {
  local fragment="$1" word name value export_assignment=0 unexport_assignment=0 readonly_assignment=0 assignment_builtin=0 unset_builtin=0
  local export_functions=0 unset_variables=1
  local i=0
  local -a words=()

  read -r -a words <<<"$fragment"
  [ "${#words[@]}" -gt 0 ] || return 0

  _clean_command_word "${words[$i]}" word
  case "$word" in
    export)
      assignment_builtin=1
      export_assignment=1
      ((i++))
      while [ "$i" -lt "${#words[@]}" ]; do
        _strip_outer_quotes "${words[$i]}" word
        [[ "$word" == -* ]] || break
        [ "$word" = "--" ] && {
          ((i++))
          break
        }
        if [[ "$word" == *n* ]]; then
          export_assignment=0
          unexport_assignment=1
        fi
        if [[ "$word" == *f* ]]; then
          export_assignment=0
          unexport_assignment=0
          export_functions=1
        fi
        ((i++))
      done
      ;;
    readonly)
      assignment_builtin=1
      readonly_assignment=1
      ((i++))
      while [ "$i" -lt "${#words[@]}" ]; do
        _strip_outer_quotes "${words[$i]}" word
        [[ "$word" == -* ]] || break
        [ "$word" = "--" ] && {
          ((i++))
          break
        }
        ((i++))
      done
      ;;
    declare | typeset)
      assignment_builtin=1
      ((i++))
      while [ "$i" -lt "${#words[@]}" ]; do
        _strip_outer_quotes "${words[$i]}" word
        [[ "$word" == [-+]* ]] || break
        [ "$word" = "--" ] && {
          ((i++))
          break
        }
        if [[ "$word" == -* ]]; then
          [[ "$word" == *x* ]] && {
            export_assignment=1
            unexport_assignment=0
          }
          [[ "$word" == *r* ]] && readonly_assignment=1
        elif [[ "$word" == +* ]]; then
          [[ "$word" == *x* ]] && {
            export_assignment=0
            unexport_assignment=1
          }
        fi
        ((i++))
      done
      ;;
    unset)
      assignment_builtin=1
      unset_builtin=1
      ((i++))
      while [ "$i" -lt "${#words[@]}" ]; do
        _strip_outer_quotes "${words[$i]}" word
        [[ "$word" == -* ]] || break
        [ "$word" = "--" ] && {
          ((i++))
          break
        }
        if [[ "$word" == *f* ]]; then
          unset_variables=0
        elif [[ "$word" == *v* ]]; then
          unset_variables=1
        fi
        ((i++))
      done
      ;;
  esac

  while [ "$i" -lt "${#words[@]}" ]; do
    word="${words[$i]}"
    ((i++))
    _strip_outer_quotes "$word" word
    case "$word" in
      -*)
        [ "$assignment_builtin" -eq 1 ] && continue
        return 0
        ;;
      [A-Za-z_]=* | [A-Za-z_][A-Za-z0-9_]*=*)
        name="${word%%=*}"
        _word_after_first "$word" = value
        # Not a real assignment word (`a$(x)=y` is a command); Bash would
        # run it as a command name, so it ends the assignment prefix.
        _shell_name_is_valid "$name" || return 0
        if [ "$unset_builtin" -eq 1 ] || [ "$export_functions" -eq 1 ]; then
          continue
        fi
        _remember_assignment "$name" "$value" "$export_assignment" "$readonly_assignment"
        [ "$unexport_assignment" -eq 1 ] && _unexport_assignment "$name"
        ;;
      [A-Za-z_][A-Za-z0-9_]*)
        _shell_name_is_valid "$word" || return 0
        if [ "$unset_builtin" -eq 1 ]; then
          if [ "$unset_variables" -eq 1 ]; then
            _forget_assignment "$word"
          else
            unset "_HOOK_FUNCTION_BODIES[$word]"
          fi
        elif [ "$export_functions" -eq 1 ]; then
          :
        else
          [ "$export_assignment" -eq 1 ] && _export_assignment "$word"
          [ "$unexport_assignment" -eq 1 ] && _unexport_assignment "$word"
          if [ "$readonly_assignment" -eq 1 ] && [ -n "${_HOOK_ASSIGNMENTS[$word]+x}" ]; then
            _HOOK_READONLY_ASSIGNMENTS[$word]=1
          fi
        fi
        [ "$assignment_builtin" -eq 1 ] && continue
        return 0
        ;;
      *)
        return 0
        ;;
    esac
  done
}

_remember_assignment() {
  local name="$1" value="$2" export_assignment="${3:-0}" readonly_assignment="${4:-0}" protected_bare_path=0 expanded_value
  _shell_name_is_valid "$name" || return 0
  if [ -n "${_HOOK_READONLY_ASSIGNMENTS[$name]+x}" ] && [ "$readonly_assignment" -eq 0 ]; then
    return 0
  fi
  expanded_value="$(_expand_path_aliases "$value")"
  _is_protected_bare_git_path "$expanded_value" && protected_bare_path=1

  _HOOK_ASSIGNMENTS[$name]="$expanded_value"
  [ "$readonly_assignment" -eq 1 ] && _HOOK_READONLY_ASSIGNMENTS[$name]=1
  if [ "$export_assignment" -eq 1 ] || [ -n "${_HOOK_EXPORTED_ASSIGNMENTS[$name]+x}" ]; then
    _HOOK_EXPORTED_ASSIGNMENTS[$name]="$expanded_value"
  fi

  _PROTECTED_BARE_GIT_PATH_VARS="${_PROTECTED_BARE_GIT_PATH_VARS// $name / }"
  if [ "$protected_bare_path" -eq 1 ]; then
    _PROTECTED_BARE_GIT_PATH_VARS="${_PROTECTED_BARE_GIT_PATH_VARS} $name "
  fi
}

# The hottest word helper: the result store is inlined (see _shell_word_token).
#
# Brackets come off in runs of up to 256. Taking one per pass copied the rest of
# the word each time, so 50000 parentheses ran 25 seconds past the
# classification deadline, which nothing checks here. The window also bounds
# the longest-match expansions, which are quadratic over a whole word, as a
# `[)}]+$` regex is when a long run sits inside the word instead of ending it.
_clean_command_word() {
  local _ccw_word _ccw_run
  _shell_word_token "$1" _ccw_word
  while [[ "$_ccw_word" == "("* || "$_ccw_word" == "{"* ]]; do
    _ccw_run="${_ccw_word:0:256}"
    _ccw_run="${_ccw_run%%[!\(\{]*}"
    _ccw_word="${_ccw_word:${#_ccw_run}}"
  done
  while [[ "$_ccw_word" == *")" || "$_ccw_word" == *"}" ]]; do
    _ccw_run="$_ccw_word"
    [ "${#_ccw_run}" -le 256 ] || _ccw_run="${_ccw_run: -256}"
    _ccw_run="${_ccw_run##*[!\)\}]}"
    _ccw_word="${_ccw_word:0:${#_ccw_word}-${#_ccw_run}}"
  done
  if [ -n "${2:-}" ]; then
    while [[ "$_ccw_word" == *$'\n' ]]; do
      _ccw_word="${_ccw_word%$'\n'}"
    done
    printf -v "$2" '%s' "$_ccw_word"
  else
    printf '%s' "$_ccw_word"
  fi
}

_word_is_command_prefix() {
  local word
  _clean_command_word "$1" word
  case "$word" in
    "" | "(" | "{" | "!" | if | then | elif | while | until | do | else | coproc | builtin | \
      noglob | nocorrect)
      return 0
      ;;
  esac
  return 1
}

_word_is_git_executable() {
  local word
  _clean_command_word "$1" word
  case "$word" in
    git | */git)
      return 0
      ;;
  esac
  return 1
}

# Whether global git option $1 takes its value from the next word. Every parser
# that looks for the subcommand must step over that word, or it reads the value
# as the subcommand and no git guard matches.
_git_option_takes_word() {
  case "$1" in
    -C | -c | --git-dir | --work-tree | --namespace | --exec-path | --config-env | \
      --attr-source | --shallow-file)
      return 0
      ;;
  esac
  return 1
}

_word_is_env_executable() {
  local word
  _clean_command_word "$1" word
  case "$word" in
    env | */env)
      return 0
      ;;
  esac
  return 1
}

_word_is_shell_executable() {
  local word
  _clean_command_word "$1" word
  case "$word" in
    bash | dash | ksh | sh | zsh | */bash | */dash | */ksh | */sh | */zsh)
      return 0
      ;;
  esac
  return 1
}

# AgentGuard's own `wait-until --cmd X` runs `bash -c X` on every poll, and
# the pre-bash hook recommends it by name, so its payload must be classified
# like any other nested shell rather than becoming a guard bypass.
_word_is_wait_until_executable() {
  local word
  # Callers pass an already cleaned command word and this runs for nearly
  # every fragment on the classifier path; reject without forking first.
  case "$1" in
    *wait-until*) ;;
    *) return 1 ;;
  esac
  _clean_command_word "$1" word
  case "$word" in
    wait-until | */wait-until)
      return 0
      ;;
  esac
  return 1
}

# The three wrapper skippers below take a word index and the words, and on
# success store the index just past the wrapper and its options in
# _SKIP_WRAPPER_NEXT (a global, not a printed value, so callers need no
# `$(...)` fork; nothing runs between a skipper's return and that read).
_SKIP_WRAPPER_NEXT=''

_skip_env_wrapper() {
  local i="$1" word
  shift
  local -a words=("$@")

  _word_is_env_executable "${words[$i]:-}" || return 1
  ((i++))
  while [ "$i" -lt "${#words[@]}" ]; do
    _clean_command_word "${words[$i]}" word
    case "$word" in
      -u | --unset | -C | --chdir | -S | --split-string)
        i=$((i + 2))
        ;;
      --unset=* | --chdir=* | --split-string=*)
        ((i++))
        ;;
      --)
        ((i++))
        break
        ;;
      -*)
        ((i++))
        ;;
      *)
        break
        ;;
    esac
  done

  _SKIP_WRAPPER_NEXT="$i"
}

_word_is_privilege_wrapper() {
  local word
  _clean_command_word "$1" word
  case "$word" in
    sudo | */sudo | doas | */doas)
      return 0
      ;;
  esac
  return 1
}

_sudo_short_option_arg_state() {
  local word="$1" opts c rest
  local i

  opts="${word#-}"
  for ((i = 0; i < ${#opts}; i++)); do
    c="${opts:i:1}"
    case "$c" in
      a | C | c | D | g | h | p | R | r | T | t | U | u)
        rest="${opts:i+1}"
        if [ -n "$rest" ]; then
          printf 'attached'
        else
          printf 'next'
        fi
        return 0
        ;;
    esac
  done
  printf 'none'
}

# `sudo` and `doas` are transparent for blocker intent: `sudo rm -rf /` should
# classify exactly like `rm -rf /`. Skip their wrapper options and environment
# assignments so downstream classifiers see the real command word.
_skip_privilege_wrapper() {
  local i="$1" wrapper word state
  shift
  local -a words=("$@")

  _word_is_privilege_wrapper "${words[$i]:-}" || return 1
  _clean_command_word "${words[$i]}" wrapper
  wrapper="${wrapper##*/}"
  ((i++))

  while [ "$i" -lt "${#words[@]}" ]; do
    _clean_command_word "${words[$i]}" word
    case "$word" in
      --)
        ((i++))
        break
        ;;
      -*)
        case "$wrapper:$word" in
          sudo:-a | sudo:-C | sudo:-c | sudo:-D | sudo:-g | sudo:-h | sudo:-p | sudo:-R | sudo:-r | sudo:-T | sudo:-t | sudo:-U | sudo:-u)
            i=$((i + 2))
            ;;
          sudo:--askpass | sudo:--auth-type | sudo:--close-from | sudo:--chdir | sudo:--group | sudo:--host | sudo:--prompt | sudo:--role | sudo:--type | sudo:--command-timeout | sudo:--other-user | sudo:--user)
            i=$((i + 2))
            ;;
          sudo:--askpass=* | sudo:--auth-type=* | sudo:--close-from=* | sudo:--chdir=* | sudo:--group=* | sudo:--host=* | sudo:--prompt=* | sudo:--role=* | sudo:--type=* | sudo:--command-timeout=* | sudo:--other-user=* | sudo:--user=*)
            ((i++))
            ;;
          sudo:-?*)
            state="$(_sudo_short_option_arg_state "$word")"
            case "$state" in
              next)
                i=$((i + 2))
                ;;
              *)
                ((i++))
                ;;
            esac
            ;;
          doas:-u)
            i=$((i + 2))
            ;;
          doas:-u?*)
            ((i++))
            ;;
          *)
            ((i++))
            ;;
        esac
        ;;
      [A-Za-z_]=* | [A-Za-z_][A-Za-z0-9_]*=*)
        ((i++))
        ;;
      *)
        break
        ;;
    esac
  done

  _SKIP_WRAPPER_NEXT="$i"
}

# These are transparent execution wrappers: they modify scheduling, sessions,
# buffering, or signal behavior but the payload command is still the
# security-relevant part.  Without unwrapping, `nohup rm -rf /` would have
# command word `nohup` and the rm guard would never fire.
_word_is_execution_wrapper() {
  local word
  _clean_command_word "$1" word
  case "$word" in
    command | exec | time | nohup | */nohup | nice | */nice | timeout | */timeout | xargs | */xargs | \
      ionice | */ionice | setsid | */setsid | stdbuf | */stdbuf | caffeinate | */caffeinate)
      return 0
      ;;
  esac
  return 1
}

# Skip the execution wrapper and its own arguments to find the real command.
# Each wrapper has different option syntax:
#   command, exec, time — a few options before the command
#   nohup  — no options, next word IS the command
#   nice   — optional -n ADJUSTMENT or -N shorthand before the command
#   ionice, setsid, stdbuf, caffeinate — options before the command
#   timeout — options, then one positional DURATION arg, then the command
_skip_execution_wrapper() {
  local i="$1" wrapper word
  shift
  local -a words=("$@")

  _word_is_execution_wrapper "${words[$i]:-}" || return 1
  _clean_command_word "${words[$i]}" wrapper
  wrapper="${wrapper##*/}"
  ((i++))

  case "$wrapper" in
    command | time)
      # `command -v` and -V only look the command up, so they are left in place as the
      # command word and nothing after them counts as executed.
      while [[ ${words[$i]:-} == -p || ${words[$i]:-} == -- ]]; do ((i++)); done
      ;;
    exec)
      while :; do
        case "${words[$i]:-}" in
          -a) i=$((i + 2)) ;;
          -c | -l | -cl | -lc | -a?* | --) ((i++)) ;;
          *) break ;;
        esac
      done
      ;;
    nohup)
      # nohup takes no options; the next word is the command.
      [[ ${words[$i]:-} != -- ]] || ((i++))
      ;;
    nice)
      while [ "$i" -lt "${#words[@]}" ]; do
        _clean_command_word "${words[$i]}" word
        case "$word" in
          -n)
            i=$((i + 2))
            ;;
          --adjustment=*)
            ((i++))
            ;;
          --adjustment)
            i=$((i + 2))
            ;;
          # `nice -5 cmd` — bare numeric adjustment
          -[0-9]*)
            ((i++))
            ;;
          -*)
            ((i++))
            ;;
          *)
            break
            ;;
        esac
      done
      ;;
    ionice | setsid | stdbuf | caffeinate)
      # Only these options take the next word (GNU long options may be
      # shortened); a value may also be attached.
      local takes_value
      case "$wrapper" in
        ionice) takes_value='^(-[a-z]*[cn]|--cl[a-z]*)$' ;;
        setsid) takes_value='^$' ;;
        stdbuf) takes_value='^(-[ioe]|--[ioe][a-z]*)$' ;;
        caffeinate) takes_value='^-[a-z]*[tw]$' ;;
      esac
      while [ "$i" -lt "${#words[@]}" ]; do
        _clean_command_word "${words[$i]}" word
        [[ "$word" == -* ]] || break
        ((i++))
        [ "$word" != -- ] || break
        [[ "$word" =~ $takes_value ]] && ((i++))
      done
      ;;
    timeout)
      # Skip options first, then the mandatory DURATION positional arg.
      while [ "$i" -lt "${#words[@]}" ]; do
        _clean_command_word "${words[$i]}" word
        case "$word" in
          -k | --kill-after | -s | --signal)
            i=$((i + 2))
            ;;
          --kill-after=* | --signal=*)
            ((i++))
            ;;
          --foreground | --preserve-status | -v | --verbose)
            ((i++))
            ;;
          -*)
            ((i++))
            ;;
          *)
            # First non-option positional is the duration; skip it.
            ((i++))
            break
            ;;
        esac
      done
      ;;
    xargs)
      # xargs runs the trailing command (once even on empty input). Skip its
      # options — value-taking ones consume the next token; the first positional
      # is the command word.
      while [ "$i" -lt "${#words[@]}" ]; do
        _clean_command_word "${words[$i]}" word
        case "$word" in
          -i | --replace)
            # GNU xargs `-i[replstr]` / `--replace[=replstr]` take an OPTIONAL
            # attached argument and never consume the next token, so the command
            # word follows immediately. (The attached forms `-irepl` and
            # `--replace=repl` are handled by the `--*=*` / `-[Ii]?*` arms below.)
            ((i++))
            ;;
          -I | -n | -P | -a | -d | -E | -L | -s | \
            --max-args | --max-procs | --arg-file | --delimiter | \
            --eof | --max-lines | --max-chars | --process-slot-var)
            i=$((i + 2))
            ;;
          --*=* | -I?* | -i?* | -n?* | -P?* | -a?* | -d?* | -E?* | -L?* | -s?*)
            ((i++))
            ;;
          --)
            ((i++))
            break
            ;;
          -*)
            ((i++))
            ;;
          *)
            break
            ;;
        esac
      done
      ;;
  esac

  _SKIP_WRAPPER_NEXT="$i"
}

_word_is_protected_bare_git_launcher() {
  local word="$1" path dir base dir_phys launcher launcher_dir command_path
  _clean_command_word "$word" word
  launcher="$(_protected_bare_git_launcher)" || return 1

  if [ "$word" = "git" ]; then
    command_path=$(type -P git 2>/dev/null) || return 1
    [ -e "$command_path" ] && [ -e "$launcher" ] &&
      [ "$command_path" -ef "$launcher" ] && return 0
    [ "$command_path" = "$launcher" ]
    return
  fi
  case "$word" in
    */git) ;;
    *) return 1 ;;
  esac

  case "$word" in
    "~"/*)
      path="$HOME/${word#"~/"}"
      ;;
    /*)
      path="$word"
      ;;
    *)
      path="$PWD/$word"
      ;;
  esac

  dir="${path%/*}"
  _word_after_last "$path" / base
  [ "$base" = "git" ] || return 1
  dir_phys=$(_hook_resolve_dir "$PWD" "$dir") || return 1
  launcher_dir=$(_hook_resolve_dir "$PWD" "${launcher%/*}") || return 1
  if [ -e "$path" ] && [ -e "$launcher" ] && [ "$path" -ef "$launcher" ]; then
    return 0
  fi
  [ "$dir_phys/$base" = "$launcher_dir/${launcher##*/}" ]
}

_hook_resolve_dir() {
  local base="$1" path="$2"
  case "$path" in
    "~")
      path="$HOME"
      ;;
    "~"/*)
      path="$HOME/${path#"~/"}"
      ;;
    /*) ;;
    *)
      path="$base/$path"
      ;;
  esac
  (cd -- "$path" 2>/dev/null && pwd -P)
}

_hook_resolve_dir_lexically() {
  local base="$1" path="$2"
  case "$path" in
    "~")
      path="$HOME"
      ;;
    "~"/*)
      path="$HOME/${path#"~/"}"
      ;;
    /*) ;;
    *)
      path="$base/$path"
      ;;
  esac
  path="$(_normalize_path_lexically "$path")"
  [ -d "$path" ] || return 1
  printf '%s' "$path"
}

_protected_bare_nested_cache_file() {
  local work_tree="$1" base='' scope
  # A relative XDG base would make cache placement depend on hook cwd.
  case "${XDG_CACHE_HOME:-}" in
    /*) base="$XDG_CACHE_HOME" ;;
  esac
  if [ -z "$base" ]; then
    [ -n "${HOME:-}" ] || return 1
    base="$HOME/.cache"
  fi
  scope="${work_tree//\//%}"
  printf '%s/agentguard/protected-bare-nested-roots-%s\n' "$base" "$scope"
}

_PROTECTED_BARE_NESTED_CACHE_LIMIT=64

_protected_bare_nested_root_exists() {
  local root="$1"
  [ -e "$root/.git" ] || [ -d "$root/.sl" ] || [ -d "$root/.hg" ]
}

_protected_bare_closest_marker_root() {
  local dir="$1" stop="$2"
  while [ "$dir" != "/" ]; do
    if _protected_bare_nested_root_exists "$dir"; then
      printf '%s\n' "$dir"
      return 0
    fi
    [ "$dir" = "$stop" ] && break
    dir="${dir%/*}"
    [ -n "$dir" ] || dir="/"
  done
  return 1
}

_protected_bare_dir_under_root() {
  local dir="$1" root="$2"
  [ -n "$root" ] || return 1
  case "$dir" in
    "$root" | "$root"/*) return 0 ;;
    *) return 1 ;;
  esac
}

_protected_bare_cached_nested_worktree() {
  local dir="$1" work_tree="$2" cache line root type actual marker real_git tmp tmp_count=0 tmp_dir hit=0
  cache=$(_protected_bare_nested_cache_file "$work_tree") || return 1
  [ -r "$cache" ] || return 1
  tmp="${cache}.$$"

  while IFS= read -r line; do
    case "$line" in
      git$'\t'*)
        type="git"
        root="${line#*$'\t'}"
        ;;
      sl$'\t'*)
        type="sl"
        root="${line#*$'\t'}"
        ;;
      *)
        continue
        ;;
    esac
    _protected_bare_nested_root_exists "$root" || continue
    if [ "$tmp_count" -lt "$_PROTECTED_BARE_NESTED_CACHE_LIMIT" ]; then
      printf '%s\n' "$line" >>"$tmp" 2>/dev/null || true
      tmp_count=$((tmp_count + 1))
    fi
    _protected_bare_dir_under_root "$dir" "$root" || continue
    case "$type" in
      git)
        real_git="$(_protected_bare_real_git)" || continue
        actual=$("$real_git" -C "$dir" rev-parse --show-toplevel 2>/dev/null) ||
          continue
        actual=$(_hook_resolve_dir "$PWD" "$actual") || continue
        if [ "$actual" = "$root" ]; then
          hit=1
          break
        fi
        ;;
      sl)
        command -v sl >/dev/null 2>&1 || continue
        marker=$(_protected_bare_closest_marker_root "$dir" "$root") || continue
        if [ "$marker" = "$root" ]; then
          hit=1
          break
        fi
        ;;
    esac
  done <"$cache"

  tmp_dir="${cache%/*}"
  if [ -d "$tmp_dir" ] && [ -f "$tmp" ]; then
    mv -f -- "$tmp" "$cache" 2>/dev/null || rm -f -- "$tmp"
  else
    rm -f -- "$tmp"
  fi

  [ "$hit" -eq 1 ] && return 0
  return 1
}

_protected_bare_cache_nested_root() {
  local type="$1" root="$2" work_tree="$3" cache dir cached entry tmp tmp_count=1
  [ -n "$root" ] || return 0
  _protected_bare_nested_root_exists "$root" || return 0
  cache=$(_protected_bare_nested_cache_file "$work_tree") || return 0
  entry="${type}"$'\t'"$root"
  dir="${cache%/*}"
  mkdir -p -- "$dir" 2>/dev/null || return 0
  tmp="${cache}.$$"
  printf '%s\n' "$entry" >"$tmp" 2>/dev/null || return 0
  if [ -r "$cache" ]; then
    while IFS= read -r cached; do
      [ "$cached" = "$entry" ] && continue
      [ "$tmp_count" -ge "$_PROTECTED_BARE_NESTED_CACHE_LIMIT" ] && break
      printf '%s\n' "$cached" >>"$tmp" 2>/dev/null || true
      tmp_count=$((tmp_count + 1))
    done <"$cache"
  fi
  mv -f -- "$tmp" "$cache" 2>/dev/null || rm -f -- "$tmp"
}

_protected_bare_git_launcher_dir_context() {
  local dir="$1" dir_phys work_tree_phys root real_git
  _protected_bare_git_configured || return 1
  _protected_bare_git_launcher >/dev/null || return 1
  dir_phys=$(_hook_resolve_dir "$PWD" "$dir") || return 1
  work_tree_phys=$(_hook_resolve_dir "$PWD" "$(_protected_bare_git_work_tree)") || return 1
  case "$dir_phys" in
    "$work_tree_phys" | "$work_tree_phys"/*) ;;
    *) return 1 ;;
  esac

  # The protected work-tree root itself is ambient protected-bare context. Only
  # descendants can be owned by nested Git/Sapling repos that should override
  # the protected launcher, so avoid spawning repository probes for root-level
  # hook checks.
  [ "$dir_phys" = "$work_tree_phys" ] && return 0

  _protected_bare_cached_nested_worktree "$dir_phys" "$work_tree_phys" && return 1

  # Probe normal repos with a non-launcher Git. The launcher may report the
  # protected bare repo, but the question is whether plain `git` will be
  # intercepted because no normal repo owns the target directory.
  if real_git="$(_protected_bare_real_git)"; then
    root=$("$real_git" -C "$dir_phys" rev-parse --show-toplevel 2>/dev/null) || root=""
    if [ -n "$root" ]; then
      root=$(_hook_resolve_dir "$PWD" "$root") || return 1
      _protected_bare_cache_nested_root git "$root" "$work_tree_phys"
      return 1
    fi
  fi
  if command -v sl >/dev/null 2>&1; then
    root=$(cd -- "$dir_phys" 2>/dev/null && sl root --config ui.color=never 2>/dev/null) || root=""
    if [ -n "$root" ] && { [ -d "$root/.sl" ] || [ -d "$root/.hg" ]; }; then
      root=$(_hook_resolve_dir "$PWD" "$root") || return 1
      _protected_bare_cache_nested_root sl "$root" "$work_tree_phys"
      return 1
    fi
  fi
  return 0
}

_protected_bare_real_git() {
  local launcher candidate
  launcher="$(_protected_bare_git_launcher)" || launcher=""
  while IFS= read -r candidate; do
    [ -x "$candidate" ] || continue
    if [ -n "$launcher" ] && [ -e "$candidate" ] && [ -e "$launcher" ] &&
      [ "$candidate" -ef "$launcher" ]; then
      continue
    fi
    printf '%s\n' "$candidate"
    return 0
  done < <(type -P -a git 2>/dev/null)
  return 1
}

# Decide whether a fragment is operating on the protected bare-Git repo. This
# is narrower than "mentions git": it skips leading env/assignments/command
# wrappers, recognizes explicit protected `GIT_DIR`, and mirrors a configured
# plain `git` launcher for ambient work-tree paths.
_protected_bare_git_context() {
  local fragment="$1"
  local word value git_word="" seen_git_dir=0 explicit_context=0 effective_dir="$PWD" i=0
  local -a words=()

  read -r -a words <<<"$fragment"
  [ "${#words[@]}" -gt 0 ] || return 1

  while [ "$i" -lt "${#words[@]}" ]; do
    _clean_command_word "${words[$i]}" word
    case "$word" in
      GIT_DIR=*)
        _word_after_first "$word" = value
        _is_protected_bare_git_path "$value" && seen_git_dir=1
        explicit_context=1
        ((i++))
        continue
        ;;
      GIT_WORK_TREE=*)
        explicit_context=1
        ((i++))
        continue
        ;;
      [A-Za-z_]=* | [A-Za-z_][A-Za-z0-9_]*=*)
        ((i++))
        continue
        ;;
      *)
        if _word_is_command_prefix "$word"; then
          ((i++))
          continue
        fi
        if _skip_env_wrapper "$i" "${words[@]}"; then
          i="$_SKIP_WRAPPER_NEXT"
          continue
        fi
        if _skip_privilege_wrapper "$i" "${words[@]}"; then
          i="$_SKIP_WRAPPER_NEXT"
          continue
        fi
        if _skip_execution_wrapper "$i" "${words[@]}"; then
          i="$_SKIP_WRAPPER_NEXT"
          continue
        fi
        ;;
    esac

    _word_is_git_executable "$word" || return 1
    git_word="$word"
    break
  done

  [ "$i" -lt "${#words[@]}" ] || return 1
  _word_is_git_executable "${words[$i]}" || return 1
  git_word="${words[$i]}"
  if [ "$seen_git_dir" -eq 0 ] && value="$(_assignment_value "$fragment" "GIT_DIR")"; then
    explicit_context=1
    _is_protected_bare_git_path "$value" && seen_git_dir=1
  fi
  if value="$(_assignment_value "$fragment" "GIT_WORK_TREE")"; then
    explicit_context=1
  fi

  ((i++))
  while [ "$i" -lt "${#words[@]}" ]; do
    _shell_word_token "${words[$i]}" word
    case "$word" in
      -C)
        _shell_word_token "${words[$((i + 1))]:-}" value
        effective_dir=$(_hook_resolve_dir "$effective_dir" "$value") || return 1
        i=$((i + 2))
        continue
        ;;
      -C?*)
        effective_dir=$(_hook_resolve_dir "$effective_dir" "${word#-C}") || return 1
        ((i++))
        continue
        ;;
      --git-dir=*)
        _word_after_first "$word" = value
        _is_protected_bare_git_path "$value" && return 0
        explicit_context=1
        ;;
      --git-dir)
        _shell_word_token "${words[$((i + 1))]:-}" value
        _is_protected_bare_git_path "$value" && return 0
        explicit_context=1
        ((i++))
        ;;
      --work-tree)
        explicit_context=1
        i=$((i + 2))
        continue
        ;;
      --bare)
        explicit_context=1
        ;;
      --work-tree=*)
        explicit_context=1
        ;;
      --config-env=* | --namespace=* | --exec-path=*)
        ;;
      --literal-pathspecs | --glob-pathspecs | --noglob-pathspecs | --icase-pathspecs | --no-optional-locks | --no-pager | --paginate)
        ;;
      --)
        break
        ;;
      -*)
        if _git_option_takes_word "$word"; then
          ((i++))
        fi
        ;;
      *)
        break
        ;;
    esac
    ((i++))
  done

  [ "$seen_git_dir" -eq 1 ] && return 0
  if [ "$explicit_context" -eq 0 ] &&
    _word_is_protected_bare_git_launcher "$git_word" &&
    _protected_bare_git_launcher_dir_context "$effective_dir"; then
    return 0
  fi
  return 1
}

# Index of the command word in the words given as arguments, after
# assignments, command prefixes, and wrappers. Stores it in
# _FRAGMENT_COMMAND_INDEX on success (see _SKIP_WRAPPER_NEXT for why a global).
_FRAGMENT_COMMAND_INDEX=''

_fragment_command_index_from_words() {
  local i=0
  local word
  local -a words=("$@")

  while [ "$i" -lt "${#words[@]}" ]; do
    _clean_command_word "${words[$i]}" word
    case "$word" in
      [A-Za-z_]=* | [A-Za-z_][A-Za-z0-9_]*=*)
        ((i++))
        ;;
      *)
        if _word_is_command_prefix "$word"; then
          ((i++))
          continue
        fi
        if _skip_env_wrapper "$i" "${words[@]}"; then
          i="$_SKIP_WRAPPER_NEXT"
          continue
        fi
        if _skip_privilege_wrapper "$i" "${words[@]}"; then
          i="$_SKIP_WRAPPER_NEXT"
          continue
        fi
        if _skip_execution_wrapper "$i" "${words[@]}"; then
          i="$_SKIP_WRAPPER_NEXT"
          continue
        fi
        _FRAGMENT_COMMAND_INDEX="$i"
        return 0
        ;;
    esac
  done

  return 1
}

# Print the command word index of fragment $1, or store it in the variable
# named by $2. Locals carry a prefix so $2 never names one of them.
_fragment_command_index() {
  local -a _fci_words=()
  _fragment_token_words "$1" _fci_words
  if [ "${#_fci_words[@]}" -gt 0 ] && _fragment_command_index_from_words "${_fci_words[@]}"; then
    _emit_result "${2:-}" "$_FRAGMENT_COMMAND_INDEX"
    return 0
  fi
  _emit_result "${2:-}" ""
  return 1
}

# Match a command word by basename. This keeps `/bin/rm`, `./git`, and `sl`
# consistent across classifiers without giving hook scripts their own tests.
_word_matches_command() {
  local word="$1" name="$2"
  _clean_command_word "$word" word
  case "$word" in
    "$name" | */"$name")
      return 0
      ;;
  esac
  return 1
}

# Extract the command word after the same wrappers Bash users commonly reach
# for in hook payloads. Several classifiers share this so their definition of
# "the command" stays aligned.
#
# Prints the word, or stores it in the variable named by $2 (empty when there
# is none, as a capture of the printed form would be).
_fragment_command_word() {
  local _fcw_i
  local -a _fcw_words=()
  _fragment_token_words "$1" _fcw_words
  if _fragment_command_index "$1" _fcw_i && [ "$_fcw_i" -lt "${#_fcw_words[@]}" ]; then
    _clean_command_word "${_fcw_words[$_fcw_i]}" "${2:-}"
    return 0
  fi
  _emit_result "${2:-}" ""
  return 1
}

# Return the first argument after the command word in a fragment, with shell
# quoting and backslashes stripped.  Skips env, assignments, and command
# prefixes using the same walk as _fragment_command_word.
_fragment_first_arg() {
  local fragment="$1" i word
  local -a words=()
  _fragment_token_words "$fragment" words
  [ "${#words[@]}" -gt 0 ] || return 1
  _fragment_command_index "$fragment" i || return 1

  # Skip the command word itself
  [ "$i" -lt "${#words[@]}" ] || return 1
  ((i++))
  [ "$i" -lt "${#words[@]}" ] || return 1
  printf '%s' "${words[$i]}"
}

_fragment_initial_cd_target() {
  local fragment="$1" word
  local i=0
  local -a words=()
  _fragment_token_words "$fragment" words
  [ "${#words[@]}" -gt 0 ] || return 1

  while [ "$i" -lt "${#words[@]}" ]; do
    _clean_command_word "${words[$i]}" word
    case "$word" in
      [A-Za-z_]=* | [A-Za-z_][A-Za-z0-9_]*=*)
        ((i++))
        ;;
      command | builtin)
        ((i++))
        ;;
      *)
        break
        ;;
    esac
  done

  [ "$i" -lt "${#words[@]}" ] || return 1
  _clean_command_word "${words[$i]}" word
  [ "$word" = "cd" ] || return 1
  ((i++))

  while [ "$i" -lt "${#words[@]}" ]; do
    _clean_command_word "${words[$i]}" word
    case "$word" in
      --)
        ((i++))
        break
        ;;
      -L | -P | -e)
        ((i++))
        ;;
      -*)
        return 1
        ;;
      *)
        printf '%s' "$word"
        return 0
        ;;
    esac
  done

  [ "$i" -lt "${#words[@]}" ] || return 1
  _clean_command_word "${words[$i]}"
}

# Succeed when grep words $2... (de-quoted tokens of one fragment) turn on
# recursion: a `-r`/`-R` in a short-option cluster or `--recursive`, up to a
# `--`. With $1 = 1 the words come from _mask_substitutions, and an option
# word holding its placeholder also counts, since the substitution could
# spell anything there (`-$(printf r)n`).
_grep_words_recursive() {
  local masked="$1" word
  shift
  for word in "$@"; do
    [ "$word" = "--" ] && break
    [[ "$word" == -* ]] || continue
    if [ "$masked" = 1 ] && [[ "$word" == *"$_MASKED_SUBSTITUTION"* ]]; then
      return 0
    fi
    if [[ "$word" == --* ]]; then
      [ "$word" = "--recursive" ] && return 0
    else
      [[ "${word#-}" == *[rR]* ]] && return 0
    fi
  done
  return 1
}

_unescape_nested_shell_text() {
  local text="$1"
  text="${text//\\ / }"
  text="${text//\\;/;}"
  text="${text//\\&/&}"
  text="${text//\\|/|}"
  text="${text//\\(/(}"
  text="${text//\\)/)}"
  printf '%s' "$text"
}

_join_fragment_tokens_from() {
  local start="$1" word result=""
  shift
  local -a words=("$@")

  while [ "$start" -lt "${#words[@]}" ]; do
    word="${words[$start]}"
    if [ -n "$result" ]; then
      result+=" $word"
    else
      result="$word"
    fi
    ((start++))
  done

  [ -n "$result" ] || return 1
  printf '%s\n' "$result"
}

# First shell word of fragment $1, quotes removed, stored in _FIRST_SHELL_WORD
# with trailing newlines dropped, exactly as a `$(...)` capture of the old
# printed form would have held it.
_FIRST_SHELL_WORD=''

_first_shell_word() {
  local text ch quote="" buf="" escaped=0 started=0
  local i
  _trim_hook_fragment "$1" text

  local _sc_text="$text" _sc_start=-256 _sc_chunk="" _sc_block_start=-8192 _sc_block="" _sc_len next next2 _sc_run
  _sc_len=${#_sc_text}
  for ((i = 0; i < _sc_len; i++)); do
    _scan_char_at "$i"
    if [ "$escaped" -eq 1 ]; then
      buf+="$ch"
      escaped=0
      started=1
      continue
    fi
    if [ "$ch" = "\\" ] && [ "$quote" != "'" ]; then
      escaped=1
      started=1
      continue
    fi
    if [ -n "$quote" ]; then
      if _scan_skip_quoted_inert; then
        buf+="$_sc_run"
        started=1
        continue
      fi
      if { [ "$quote" = "ansi" ] && [ "$ch" = "'" ]; } ||
        { [ "$quote" != "ansi" ] && [ "$ch" = "$quote" ]; }; then
        quote=""
      else
        buf+="$ch"
      fi
      started=1
      continue
    fi

    case "$ch" in
      "$")
        if [ "$next" = "'" ]; then
          quote="ansi"
          started=1
          ((i++))
        else
          buf+="$ch"
          started=1
        fi
        ;;
      "'" | '"')
        quote="$ch"
        started=1
        ;;
      [[:space:]])
        [ "$started" -eq 1 ] && break
        ;;
      *)
        if _scan_skip_inert "\\\$'\"[:space:]"; then
          buf+="$_sc_run"
        else
          buf+="$ch"
        fi
        started=1
        ;;
    esac
  done

  [ -n "$buf" ] || return 1
  _store_captured _FIRST_SHELL_WORD "$buf"
}

_first_shell_word_with_remainder() {
  local text ch quote="" buf="" escaped=0 started=0 end_index="" tail
  local i j
  _trim_hook_fragment "$1" text

  local _sc_text="$text" _sc_start=-256 _sc_chunk="" _sc_block_start=-8192 _sc_block="" _sc_len next next2 _sc_run
  _sc_len=${#_sc_text}
  for ((i = 0; i < _sc_len; i++)); do
    _scan_char_at "$i"
    if [ "$escaped" -eq 1 ]; then
      buf+="$ch"
      escaped=0
      started=1
      continue
    fi
    if [ "$ch" = "\\" ] && [ "$quote" != "'" ]; then
      escaped=1
      started=1
      continue
    fi
    if [ -n "$quote" ]; then
      if _scan_skip_quoted_inert; then
        buf+="$_sc_run"
        started=1
        continue
      fi
      if { [ "$quote" = "ansi" ] && [ "$ch" = "'" ]; } ||
        { [ "$quote" != "ansi" ] && [ "$ch" = "$quote" ]; }; then
        quote=""
      else
        buf+="$ch"
      fi
      started=1
      continue
    fi

    case "$ch" in
      "$")
        if [ "$next" = "'" ]; then
          quote="ansi"
          started=1
          ((i++))
        else
          buf+="$ch"
          started=1
        fi
        ;;
      "'" | '"')
        quote="$ch"
        started=1
        ;;
      [[:space:]])
        if [ "$started" -eq 1 ]; then
          end_index="$i"
          break
        fi
        ;;
      *)
        if _scan_skip_inert "\\\$'\"[:space:]"; then
          buf+="$_sc_run"
        else
          buf+="$ch"
        fi
        started=1
        ;;
    esac
  done

  [ -n "$buf" ] || return 1
  if [ -n "$end_index" ]; then
    j="$end_index"
    while [ "$j" -lt "${#text}" ]; do
      ch="${text:j:1}"
      case "$ch" in
        [[:space:]])
          ((j++))
          ;;
        *)
          break
          ;;
      esac
    done
    tail="${text:j}"
  else
    tail=""
  fi

  if [ -n "$tail" ]; then
    printf '%s %s' "$buf" "$tail"
  else
    printf '%s' "$buf"
  fi
}

# Nested shells hide the dangerous Git operation one quoting layer deeper. We
# only peel the first `-c`/`-lc` payload or eval argument; deeper recursion is
# bounded by the caller so a malicious or accidental command cannot make the
# hook spend arbitrary time parsing.
#
# Each payload is one line; line breaks inside it are \002 when $1 has them as
# _split_command_fragments prints them (see _payload_lines).
_nested_shell_payloads() {
  local fragment="$1" command_word word
  local i
  local -a words=()

  _fragment_token_words "$fragment" words
  _fragment_command_index "$fragment" i || return 1
  [ "$i" -lt "${#words[@]}" ] || return 1
  _clean_command_word "${words[$i]}" command_word

  if [ "$command_word" = "eval" ]; then
    ((i++))
    [ "${words[$i]:-}" = "--" ] && ((i++))
    _join_fragment_tokens_from "$i" "${words[@]}"
  elif _word_is_wait_until_executable "$command_word"; then
    # Mirror wait-until's own parser: every value-taking option consumes the
    # next word, so `--pattern --cmd` is a pattern, not a probe. Emit every
    # --cmd payload; wait-until rejects a second one, but checking all of
    # them costs nothing and leaves no ordering trick to hide behind.
    local found=1
    ((i++))
    while [ "$i" -lt "${#words[@]}" ]; do
      _clean_command_word "${words[$i]}" word
      case "$word" in
        --cmd)
          ((i++))
          [ "$i" -lt "${#words[@]}" ] || break
          printf '%s\n' "${words[$i]}"
          found=0
          ;;
        --cmd=*)
          printf '%s\n' "${words[$i]#--cmd=}"
          found=0
          ;;
        --timeout | --interval | --file | --pattern | --in | --pid)
          ((i++))
          ;;
      esac
      ((i++))
    done
    return "$found"
  elif _word_is_shell_executable "$command_word"; then
    _shell_script_index "$i" "${words[@]}" || return 1
    printf '%s\n' "${words[$_SHELL_SCRIPT_INDEX]}"
  elif _agentguard_is_runner "$command_word"; then
    _runner_command_index "$i" "${words[@]}" || return 1
    _fragment_text_from "$_RUNNER_COMMAND_INDEX" "$fragment"
  fi
}

# How many words the redirection takes that starts with word $1, in
# _REDIRECTION_WORDS: 2 for `2> file`, 1 for `2>file`, 0 for any other word.
# The word comes without its quotes, so a script such as `'>log; make'` starts
# like a redirection too; no plain file name has what follows there.
_count_redirection_words() {
  local operator='^([0-9]*|\{[A-Za-z_][A-Za-z0-9_]*\})[<>]+' rest
  local script=$'[[:space:]\2;&|()]'
  _REDIRECTION_WORDS=0
  [[ "$1" =~ $operator ]] || return 0
  rest="${1:${#BASH_REMATCH[0]}}"
  [[ ! "$rest" =~ $script ]] || return 0
  _REDIRECTION_WORDS=1
  [ -n "$rest" ] || _REDIRECTION_WORDS=2
}

# Find the command that a listed runner (_agentguard_is_runner, called just
# before) starts. $1 is the runner's index in the words that follow; the result
# is stored in _RUNNER_COMMAND_INDEX. Returns 1 when there is no command.
_runner_command_index() {
  local i="$1" word
  shift
  local -a words=("$@")
  ((i++))
  while [ "$i" -lt "${#words[@]}" ]; do
    _count_redirection_words "${words[$i]}"
    if [ "$_REDIRECTION_WORDS" -gt 0 ]; then
      i=$((i + _REDIRECTION_WORDS))
      continue
    fi
    _clean_command_word "${words[$i]}" word
    case "$word" in
      --)
        ((i++))
        break
        ;;
      -*)
        [[ "$_AGENTGUARD_RUNNER_VALUES" != *" $word "* ]] || ((i++))
        ((i++))
        ;;
      *) break ;;
    esac
  done
  [ "$i" -lt "${#words[@]}" ] || return 1
  _RUNNER_COMMAND_INDEX="$i"
}

# Find the script among a shell's arguments: with -c it is the first word that
# is neither an option nor an option's value, wherever the -c stands
# (`-o pipefail -c`, `-ec`, `-c -e`). $1 is the shell's index in the words that
# follow; the result is stored in _SHELL_SCRIPT_INDEX. Returns 1 when the shell
# gets no script this way.
_shell_script_index() {
  local i="$1" word flags takes_script='' attached=''
  shift
  local -a words=("$@")
  _clean_command_word "${words[$i]}" word
  # Zsh and ksh take the rest of the word as the name (`-opipefail`), and their
  # -O takes none.
  case "${word##*/}" in zsh | ksh) attached=1 ;; esac
  ((i++))
  while [ "$i" -lt "${#words[@]}" ]; do
    _count_redirection_words "${words[$i]}"
    if [ "$_REDIRECTION_WORDS" -gt 0 ]; then
      i=$((i + _REDIRECTION_WORDS))
      continue
    fi
    _clean_command_word "${words[$i]}" word
    case "$word" in
      -- | -)
        ((i++))
        break
        ;;
      # Bash also takes its long options with one dash.
      --rcfile | --init-file | --emulate | -rcfile | -init-file) i=$((i + 2)) ;;
      --* | -norc | -noprofile | -noediting | -login | -posix | -restricted | -verbose) ((i++)) ;;
      -* | +*)
        flags="${word#?}"
        [[ "$flags" != *c* ]] || takes_script=1
        ((i++))
        if [ -n "$attached" ]; then
          [[ "$flags" != *o ]] || ((i++))
        elif [ "${#flags}" -le 64 ]; then
          # Each `o` takes a word: `-o NAME`, `-euo NAME`, `-oc NAME`.
          flags="${flags//[!oO]/}"
          i=$((i + ${#flags}))
        fi
        ;;
      *) break ;;
    esac
  done
  [ -n "$takes_script" ] && [ "$i" -lt "${#words[@]}" ] || return 1
  _SHELL_SCRIPT_INDEX="$i"
}

# Print fragment $2 from its word $1 (counted from 0) on, as written.
_fragment_text_from() {
  local count="$1" rest="$2" next_rest
  while [ "$count" -gt 0 ]; do
    _first_shell_word "$rest" || return 1
    next_rest=$(_first_shell_word_with_remainder "$rest") || return 1
    rest="${next_rest:${#_FIRST_SHELL_WORD}}"
    rest="${rest# }"
    ((count--))
  done
  [ -n "$rest" ] || return 1
  printf '%s\n' "$rest"
}

# `env -S` asks env to split and run a command string. Treat that string like a
# bounded nested payload so wrapper paths cannot hide protected bare-Git scans.
# Emit a split-string payload: an optional value attached to the -S option token
# (`-Scmd`, `--split-string=cmd`, clustered `-iScmd`) joined with the remaining
# argv tokens (env's -S splits its string and appends any following args, so the
# whole remainder is the command env runs and must be classified).
_env_split_emit() {
  local attached="$1" start="$2"
  shift 2
  local rest
  if rest="$(_join_fragment_tokens_from "$start" "$@")"; then
    if [ -n "$attached" ]; then
      printf '%s %s\n' "$attached" "$rest"
    else
      printf '%s\n' "$rest"
    fi
    return 0
  fi
  if [ -n "$attached" ]; then
    printf '%s\n' "$attached"
    return 0
  fi
  return 1
}

_env_split_payloads() {
  local fragment="$1" word attached
  local i=0
  local -a words=()

  # Quote-aware tokenization: a naive whitespace split breaks attached forms like
  # `-S'rm -rf /'` across words, hiding the payload from the recursive classifier.
  _fragment_token_words "$fragment" words
  [ "${#words[@]}" -gt 0 ] || return 1

  # Resolve the env that carries the split-string, transparently stepping over
  # anything in front of it. A single transparent layer otherwise defeats the
  # guard: `sudo env -S …`, `nice env -S …`, `xargs env -S …`, and `env env -S …`
  # (env is itself a command runner) all reduce to a plain `env -S`. The outer
  # loop re-resolves after each layer so wrappers stack; it always advances past
  # at least one env per iteration, so it cannot spin.
  while [ "$i" -lt "${#words[@]}" ]; do
    # Skip transparent prefixes (assignments, command prefixes, privilege and
    # execution wrappers) until the next env executable.
    while [ "$i" -lt "${#words[@]}" ]; do
      _clean_command_word "${words[$i]}" word
      case "$word" in
        [A-Za-z_]=* | [A-Za-z_][A-Za-z0-9_]*=*)
          ((i++))
          continue
          ;;
      esac

      if _word_is_command_prefix "$word"; then
        ((i++))
        continue
      fi
      if _word_is_privilege_wrapper "$word"; then
        _skip_privilege_wrapper "$i" "${words[@]}" || return 1
        i="$_SKIP_WRAPPER_NEXT"
        continue
      fi
      if _word_is_execution_wrapper "$word"; then
        _skip_execution_wrapper "$i" "${words[@]}" || return 1
        i="$_SKIP_WRAPPER_NEXT"
        continue
      fi

      _word_is_env_executable "$word" || return 1
      ((i++))
      break
    done
    [ "$i" -lt "${#words[@]}" ] || return 1

    # Parse this env's options. -S/--split-string yields the payload; option
    # values are consumed. Reaching env's command-position word (a bare word, or
    # the token after `--`) re-enters the outer loop so a nested env/wrapper
    # around the real `env -S` is still resolved rather than dismissed.
    while [ "$i" -lt "${#words[@]}" ]; do
      _clean_command_word "${words[$i]}" word
      case "$word" in
        -S | --split-string)
          # -S takes the next token (its string); env appends any following args.
          _join_fragment_tokens_from "$((i + 1))" "${words[@]}" && return 0
          return 1
          ;;
        --split-string=*)
          _env_split_emit "${word#--split-string=}" "$((i + 1))" "${words[@]}"
          return $?
          ;;
        -S?*)
          # Attached short option: -S<string>.
          _env_split_emit "${word#-S}" "$((i + 1))" "${words[@]}"
          return $?
          ;;
        -[!-]*S*)
          # Clustered short options ending in the split flag, e.g. -iS<string>.
          # Uppercase S is env's only such option, so any cluster containing it
          # is a split-string; treat the rest of the token (after S) as payload.
          case "$word" in
            *S?*)
              _word_after_first "$word" S attached
              _env_split_emit "$attached" "$((i + 1))" "${words[@]}"
              return $?
              ;;
            *)
              _join_fragment_tokens_from "$((i + 1))" "${words[@]}" && return 0
              return 1
              ;;
          esac
          ;;
        -u | --unset | -C | --chdir)
          i=$((i + 2))
          ;;
        --unset=* | --chdir=*)
          ((i++))
          ;;
        --)
          # End of this env's options; its command word follows. Advance and
          # re-resolve it in case it is another env/wrapper around the payload.
          ((i++))
          break
          ;;
        -*)
          ((i++))
          ;;
        [A-Za-z_]=* | [A-Za-z_][A-Za-z0-9_]*=*)
          ((i++))
          ;;
        *)
          # Command-position word: re-resolve via the outer loop without
          # advancing (the outer skip consumes it if env/wrapper, else bails).
          break
          ;;
      esac
    done
  done

  return 1
}

_fragment_runs_nested_shell() {
  local command_word
  _fragment_command_word "$1" command_word || return 1

  [ "$command_word" = "eval" ] && return 0
  _agentguard_is_runner "$command_word" && return 0
  _word_is_shell_executable "$command_word" && return 0
  _word_is_wait_until_executable "$command_word" && return 0

  return 1
}

# Return the index of the actual Git subcommand after wrappers and global Git
# options so path names like `status` or grep patterns like `ls-files` don't
# trigger policies by accident.
#
# Single-entry subcommand memo. Guard bursts ask absorb/reset/clean/push and
# the bare-git untracked checks about the same fragment in sequence; the walk
# below forks per word (nested `_clean_command_word` subshells), so it runs
# once per fragment and every verdict compares against the memoized
# subcommand. Like the token cache, the memo is read-only from subshells:
# hits skip the walk everywhere, misses cost exactly one walk as before.
_GIT_SUBCOMMAND_MEMO_FRAG=''
_GIT_SUBCOMMAND_MEMO_WORD=''
_GIT_SUBCOMMAND_MEMO_INDEX=''
_GIT_SUBCOMMAND_MEMO_STATUS=1
_GIT_SUBCOMMAND_MEMO_SET=''
# Resolve-result globals are read while publishing the memo even on the
# failure path, so they must exist before the first call (callers run with
# `set -u`, where an unset global is fatal, not empty).
_GIT_SUBCOMMAND_WORD=''
_GIT_SUBCOMMAND_INDEX=''

_git_subcommand_resolve_uncached() {
  local fragment="$1" word
  local i
  local -a words=()
  _fragment_token_words "$fragment" words
  [ "${#words[@]}" -gt 0 ] || return 1

  _fragment_command_index "$fragment" i || return 1
  [ "$i" -lt "${#words[@]}" ] || return 1
  _clean_command_word "${words[$i]}" word
  _word_is_git_executable "$word" || return 1
  ((i++))

  while [ "$i" -lt "${#words[@]}" ]; do
    _clean_command_word "${words[$i]}" word
    if _git_option_takes_word "$word"; then
      i=$((i + 2))
      continue
    fi
    case "$word" in
      --)
        return 1
        ;;
      -*)
        ((i++))
        ;;
      *)
        _GIT_SUBCOMMAND_WORD="$word"
        _GIT_SUBCOMMAND_INDEX="$i"
        return 0
        ;;
    esac
  done

  return 1
}

# Resolve the git subcommand of a fragment, memoized. Sets
# _GIT_SUBCOMMAND_WORD/_GIT_SUBCOMMAND_INDEX on success; returns 1 when the
# fragment is not a git invocation with a subcommand.
_git_subcommand_resolve() {
  local fragment="$1" status
  if [ -n "$_GIT_SUBCOMMAND_MEMO_SET" ] && [ "$_GIT_SUBCOMMAND_MEMO_FRAG" = "$fragment" ]; then
    [ "$_GIT_SUBCOMMAND_MEMO_STATUS" -eq 0 ] || return 1
    _GIT_SUBCOMMAND_WORD="$_GIT_SUBCOMMAND_MEMO_WORD"
    _GIT_SUBCOMMAND_INDEX="$_GIT_SUBCOMMAND_MEMO_INDEX"
    return 0
  fi
  if _git_subcommand_resolve_uncached "$fragment"; then
    status=0
  else
    status=1
  fi
  _GIT_SUBCOMMAND_MEMO_FRAG="$fragment"
  _GIT_SUBCOMMAND_MEMO_WORD="$_GIT_SUBCOMMAND_WORD"
  _GIT_SUBCOMMAND_MEMO_INDEX="$_GIT_SUBCOMMAND_INDEX"
  _GIT_SUBCOMMAND_MEMO_STATUS="$status"
  _GIT_SUBCOMMAND_MEMO_SET=1
  return "$status"
}

# Print the subcommand index of git fragment $1 when its subcommand is $2 (any
# when empty), or store it in the variable named by $3. No locals, so $3 can
# name any caller variable.
_git_subcommand_index() {
  if _git_subcommand_resolve "$1" &&
    { [ -z "${2:-}" ] || [ "$_GIT_SUBCOMMAND_WORD" = "$2" ]; }; then
    _emit_result "${3:-}" "$_GIT_SUBCOMMAND_INDEX"
    return 0
  fi
  _emit_result "${3:-}" ""
  return 1
}

# Identify the actual Git subcommand after wrappers and global Git options.
_git_subcommand_is() {
  _git_subcommand_index "$1" "$2" >/dev/null
}

_git_subcommand_effective_dir() {
  local fragment="$1" target="$2" word value effective_dir="$PWD"
  local i
  local -a words=()
  _fragment_token_words "$fragment" words
  [ "${#words[@]}" -gt 0 ] || return 1

  _fragment_command_index "$fragment" i || return 1
  [ "$i" -lt "${#words[@]}" ] || return 1
  _clean_command_word "${words[$i]}" word
  _word_is_git_executable "$word" || return 1
  ((i++))

  while [ "$i" -lt "${#words[@]}" ]; do
    _clean_command_word "${words[$i]}" word
    case "$word" in
      -C)
        value="${words[$((i + 1))]:-}"
        effective_dir=$(_hook_resolve_dir_lexically "$effective_dir" "$value") || return 1
        i=$((i + 2))
        ;;
      -C?*)
        value="${word#-C}"
        effective_dir=$(_hook_resolve_dir_lexically "$effective_dir" "$value") || return 1
        ((i++))
        ;;
      -c | --git-dir | --work-tree | --namespace | --exec-path)
        i=$((i + 2))
        ;;
      --git-dir=* | --work-tree=* | --namespace=* | --exec-path=*)
        ((i++))
        ;;
      --bare | --literal-pathspecs | --glob-pathspecs | --noglob-pathspecs | --icase-pathspecs | --no-optional-locks | --no-pager | --paginate)
        ((i++))
        ;;
      --)
        return 1
        ;;
      -*)
        ((i++))
        ;;
      *)
        [ "$word" = "$target" ] || return 1
        printf '%s' "$effective_dir"
        return 0
        ;;
    esac
  done

  return 1
}

_command_subcommand_effective_dir() {
  local fragment="$1" command="$2" target="$3" word value effective_dir="$PWD"
  local i
  local -a words=()
  _fragment_token_words "$fragment" words
  [ "${#words[@]}" -gt 0 ] || return 1

  _fragment_command_index "$fragment" i || return 1
  [ "$i" -lt "${#words[@]}" ] || return 1
  _word_matches_command "${words[$i]}" "$command" || return 1
  ((i++))

  while [ "$i" -lt "${#words[@]}" ]; do
    _clean_command_word "${words[$i]}" word
    case "$word" in
      --cwd | --repository | -R)
        value="${words[$((i + 1))]:-}"
        effective_dir=$(_hook_resolve_dir_lexically "$effective_dir" "$value") || return 1
        i=$((i + 2))
        ;;
      --cwd=* | --repository=*)
        value="${word#*=}"
        effective_dir=$(_hook_resolve_dir_lexically "$effective_dir" "$value") || return 1
        ((i++))
        ;;
      -R?*)
        value="${word#-R}"
        effective_dir=$(_hook_resolve_dir_lexically "$effective_dir" "$value") || return 1
        ((i++))
        ;;
      --config)
        i=$((i + 2))
        ;;
      --config=*)
        ((i++))
        ;;
      --color | --pager | --encoding)
        i=$((i + 2))
        ;;
      --color=* | --pager=* | --encoding=*)
        ((i++))
        ;;
      --debugger | --encodingmode | --profile | --quiet | --time | --traceback | --verbose | -q | -v)
        ((i++))
        ;;
      --)
        return 1
        ;;
      -*)
        ((i++))
        ;;
      *)
        [ "$word" = "$target" ] || return 1
        printf '%s' "$effective_dir"
        return 0
        ;;
    esac
  done

  return 1
}

_git_subcommand_has_option() {
  local fragment="$1" target="$2" option="$3" word index
  local -a words=()
  _fragment_token_words "$fragment" words
  _git_subcommand_index "$fragment" "$target" index || return 1
  index=$((index + 1))

  while [ "$index" -lt "${#words[@]}" ]; do
    _clean_command_word "${words[$index]}" word
    [ "$word" = "$option" ] && return 0
    ((index++))
  done

  return 1
}

# `git absorb` leaves fixup commits behind unless the caller remembers to run
# the matching autosquash rebase. Keep detection here, next to the other Git
# subcommand classifiers, so wrappers, nested shells, and executable expansion
# contexts all share the same command model.
_git_absorb_command() {
  local text="$1" fragment command_word

  while IFS= read -r fragment; do
    _git_subcommand_is "$fragment" "absorb" && return 0
    _fragment_command_word "$fragment" command_word || continue
    _word_matches_command "$command_word" "git-absorb" && return 0
  done < <(_hook_executable_fragments "$text")

  return 1
}

# Store the subcommand index of a `command [options] subcommand` fragment in
# _COMMAND_SUBCOMMAND_INDEX; see _command_subcommand_index.
_COMMAND_SUBCOMMAND_INDEX=''

_command_subcommand_resolve() {
  local fragment="$1" command="$2" target="${3:-}" word i
  local -a words=()
  _fragment_token_words "$fragment" words
  _fragment_command_index "$fragment" i || return 1
  [ "$i" -lt "${#words[@]}" ] || return 1
  _word_matches_command "${words[$i]}" "$command" || return 1
  ((i++))

  while [ "$i" -lt "${#words[@]}" ]; do
    _clean_command_word "${words[$i]}" word
    case "$word" in
      --config | --cwd | --repository | -R)
        i=$((i + 2))
        ;;
      --config=* | --cwd=* | --repository=* | -R?*)
        ((i++))
        ;;
      --color | --pager | --encoding)
        i=$((i + 2))
        ;;
      --color=* | --pager=* | --encoding=*)
        ((i++))
        ;;
      --debugger | --encodingmode | --profile | --quiet | --time | --traceback | --verbose | -q | -v)
        ((i++))
        ;;
      --)
        return 1
        ;;
      -*)
        ((i++))
        ;;
      *)
        [ -z "$target" ] || [ "$word" = "$target" ] || return 1
        _COMMAND_SUBCOMMAND_INDEX="$i"
        return 0
        ;;
    esac
  done
  return 1
}

# Print the index of subcommand $3 (any when empty) of command $2 in fragment
# $1, or store it in the variable named by $4. No locals, so $4 can name any
# caller variable.
_command_subcommand_index() {
  if _command_subcommand_resolve "$1" "$2" "${3:-}"; then
    _emit_result "${4:-}" "$_COMMAND_SUBCOMMAND_INDEX"
    return 0
  fi
  _emit_result "${4:-}" ""
  return 1
}

_command_subcommand_is() {
  local fragment="$1" command="$2" target
  shift 2

  for target in "$@"; do
    _command_subcommand_resolve "$fragment" "$command" "$target" && return 0
  done
  return 1
}

_command_subcommand_has_option() {
  local fragment="$1" command="$2" subcommand="$3" option="$4" word i
  local -a words=()
  _fragment_token_words "$fragment" words
  _command_subcommand_index "$fragment" "$command" "$subcommand" i || return 1
  i=$((i + 1))

  while [ "$i" -lt "${#words[@]}" ]; do
    _clean_command_word "${words[$i]}" word
    [ "$word" = "$option" ] && return 0
    # Many CLIs accept message options with attached values (`-mfoo`,
    # `--message=foo`). Treat those as the same semantic option so metadata-only
    # commit edits do not get mistaken for code-changing commits.
    if [[ "$option" == --* && "$word" == "$option="* ]]; then
      return 0
    fi
    if [[ "$option" == -? && "$word" == "$option"?* ]]; then
      return 0
    fi
    ((i++))
  done
  return 1
}

# Drop trailing group-close characters (`)` / `}`) that have no matching opener
# within the token. When a subshell or brace group wraps the command —
# `(rm -rf /)`, `( (rm -rf /) )` — the tokenizer glues the closer onto the final
# operand (`/)`, `~)`, `$HOME)`, `${HOME})`), which would otherwise hide a
# catastrophic target from the dangerous-path patterns below. Balanced groupers
# are preserved, so `${HOME}` (one `{`, one `}`) survives intact; this is why the
# rm target is passed in raw rather than through `_clean_command_word`, which
# would strip `${HOME}`'s closing brace unconditionally.
#
# Counts are taken once and decremented as closers are peeled, so this stays
# O(n) even for adversarial tokens with many trailing closers (a per-iteration
# rescan would be O(n^2) and could stall the pre-bash gate).
_strip_unbalanced_trailing_groupers() {
  local s="$1" ch tmp paren_open paren_close brace_open brace_close
  tmp="${s//[!(]/}"
  paren_open=${#tmp}
  tmp="${s//[!)]/}"
  paren_close=${#tmp}
  tmp="${s//[!{]/}"
  brace_open=${#tmp}
  tmp="${s//[!\}]/}"
  brace_close=${#tmp}
  while [ -n "$s" ]; do
    ch="${s: -1}"
    case "$ch" in
      ')')
        [ "$paren_close" -gt "$paren_open" ] || break
        paren_close=$((paren_close - 1))
        ;;
      '}')
        [ "$brace_close" -gt "$brace_open" ] || break
        brace_close=$((brace_close - 1))
        ;;
      *) break ;;
    esac
    s="${s%?}"
  done
  printf '%s' "$s"
}

_rm_target_is_dangerous() {
  local target="$1" home_var="\$HOME" home_brace="\${HOME}" tilde expanded norm home_parent
  local home_or_else='^\$\{HOME:?[-?=][^}]*\}(.*)$'
  tilde=$(printf '\176')
  _shell_word_token "$target" target
  target="$(_strip_unbalanced_trailing_groupers "$target")"
  # `${HOME:?}` is the home directory too; ShellCheck recommends that form for rm.
  if [[ "$target" =~ $home_or_else ]]; then target="$home_var${BASH_REMATCH[1]}"; fi

  # Literal catastrophic forms, including globs that wipe a whole tree (these
  # don't normalize to a bare dir, so keep matching them directly).
  case "$target" in
    / | '/*' | '//' | '//*' | \
      "$tilde" | "$tilde"/ | "$tilde"'/*' | \
      "$home_var" | "$home_var"/ | "$home_var"'/*' | \
      "$home_brace" | "$home_brace"/ | "$home_brace"'/*' | \
      . | ./ | './*' | .. | ../ | '../*')
      return 0
      ;;
  esac

  { [ "$target" = "$HOME" ] || [ "$target" = "$HOME/" ]; } && return 0

  # Lexically normalize (expanding ~ / $HOME / ${HOME}) and compare against /,
  # $HOME, and $HOME's parent — catches $HOME/., ~/.., trailing-slash and ..
  # forms that resolve to a catastrophic target without being literal matches.
  expanded="$(_expand_home_path_token "$target")"
  norm="$(_normalize_path_lexically "$expanded")"
  home_parent="$(_normalize_path_lexically "$HOME/..")"
  [ "$norm" = "/" ] && return 0
  [ "$norm" = "$HOME" ] && return 0
  [ -n "$home_parent" ] && [ "$norm" = "$home_parent" ] && return 0

  # A trailing `/*` glob wipes everything directly under its parent, so it is as
  # dangerous as the parent itself. Catch the normalized parent-of-home form
  # (`/home/*`, `${HOME}/../*`, `~/../*` → `/home/*`); the literal `/*` and
  # `$HOME/*` forms are already handled above.
  case "$norm" in
    */'*')
      local globdir="${norm%/'*'}"
      [ -z "$globdir" ] && globdir="/"
      [ "$globdir" = "/" ] && return 0
      [ "$globdir" = "$HOME" ] && return 0
      [ -n "$home_parent" ] && [ "$globdir" = "$home_parent" ] && return 0
      ;;
  esac
  return 1
}

_rm_fragment_rf_state() {
  local fragment="$1" word i after_options=0 recursive=0 force=0 dangerous=0
  local -a words=()

  _fragment_token_words "$fragment" words
  _fragment_command_index "$fragment" i || return 1
  [ "$i" -lt "${#words[@]}" ] || return 1
  _word_matches_command "${words[$i]}" "rm" || return 1
  ((i++))

  while [ "$i" -lt "${#words[@]}" ]; do
    _clean_command_word "${words[$i]}" word
    if [ "$after_options" -eq 0 ]; then
      case "$word" in
        --)
          after_options=1
          ((i++))
          continue
          ;;
        --recursive)
          recursive=1
          ((i++))
          continue
          ;;
        --force)
          force=1
          ((i++))
          continue
          ;;
        --*)
          ((i++))
          continue
          ;;
        -?*)
          [[ "${word#-}" == *[rR]* ]] && recursive=1
          [[ "${word#-}" == *f* ]] && force=1
          ((i++))
          continue
          ;;
      esac
    fi

    # Pass the raw token, not the _clean_command_word form: cleaning strips a
    # trailing `}` (for `{ … }` groups), which would turn `${HOME}` into `${HOME`
    # and hide it from the dangerous-target check.
    _rm_target_is_dangerous "${words[$i]}" && dangerous=1
    ((i++))
  done

  [ "$recursive" -eq 1 ] && [ "$force" -eq 1 ] || return 1
  if [ "$dangerous" -eq 1 ]; then
    printf 'block'
  else
    printf 'warn'
  fi
}

# Recognize literal cat pager selections without executing command text. Unlike
# editor batch flags, a pager option takes a value and later options override it.
# Environment-derived selections need an explicit assignment in this fragment:
# hook and tool shells can inherit different pager settings. Unsupported wrapper
# options and MANOPT stay conservative rather than guessing their effects.
_man_noninteractive() {
  local fragment="$1" word i command_index pager="${PAGER-}" manpager="${MANPAGER-}"
  local manopt="${MANOPT-}" explicit_env=0 plain_prefix=1 explicit_pager=0
  local -a words=()

  _fragment_token_words "$fragment" words
  _fragment_command_index_from_words "${words[@]}" || return 1
  command_index="$_FRAGMENT_COMMAND_INDEX"

  for ((i = 0; i < command_index; i++)); do
    word="${words[$i]}"
    case "$word" in
      MANPAGER=*)
        manpager="${word#*=}"
        explicit_env=1
        ;;
      PAGER=*)
        pager="${word#*=}"
        explicit_env=1
        ;;
      MANOPT=*) manopt="${word#*=}" ;;
      env | */env | command | builtin | exec | time | '!' | '(' | '{') ;;
      [A-Za-z_]=* | [A-Za-z_][A-Za-z0-9_]*=*) ;;
      *) plain_prefix=0 ;;
    esac
  done

  for ((i = command_index + 1; i < ${#words[@]}; i++)); do
    word="${words[$i]}"
    case "$word" in
      --) break ;;
      -P | --pager)
        ((i++))
        [ "$i" -lt "${#words[@]}" ] || return 1
        pager="${words[$i]}"
        explicit_pager=1
        ;;
      -P?*)
        pager="${word#-P}"
        explicit_pager=1
        ;;
      --pager=*)
        pager="${word#*=}"
        explicit_pager=1
        ;;
      # Consume other option values so a prompt or path spelled -P cannot
      # manufacture a pager selection. Attached values remain one token.
      -C | -R | -L | -m | -M | -S | -s | -e | -r | -E | -p | \
        --config-file | --recode | --locale | --systems | --manpath | \
        --sections | --extension | --prompt | --encoding | --preprocessor)
        ((i++))
        [ "$i" -lt "${#words[@]}" ] || return 1
        ;;
      -C?* | -R?* | -L?* | -m?* | -M?* | -S?* | -s?* | -e?* | -r?* | -E?* | -p?* | \
        --config-file=* | --recode=* | --locale=* | --systems=* | --manpath=* | \
        --sections=* | --extension=* | --prompt=* | --encoding=* | --preprocessor=*) ;;
      -a | --all | -l | --local-file | -w | --where | --path | --location) ;;
      # Browser modes ignore the pager, and unknown modes may alter option
      # parsing. They earn no exemption merely because cat appears elsewhere.
      -*) return 1 ;;
    esac
  done

  [ -z "$manopt" ] || return 1
  if [ "$explicit_pager" -eq 0 ]; then
    [ "$explicit_env" -eq 1 ] && [ "$plain_prefix" -eq 1 ] || return 1
    pager="${manpager:-$pager}"
  fi
  case "$pager" in
    cat | /bin/cat | /usr/bin/cat) return 0 ;;
    *) return 1 ;;
  esac
}

# Recognize GDB's batch modes without mistaking command text, filenames, or
# inferior arguments for an option. Unknown options stay conservative; add their
# argument shape here only when a real batch workflow needs them.
_gdb_noninteractive() {
  local fragment="$1" word i
  local -a words=()

  _fragment_token_words "$fragment" words
  _fragment_command_index_from_words "${words[@]}" || return 1
  for ((i = _FRAGMENT_COMMAND_INDEX + 1; i < ${#words[@]}; i++)); do
    _clean_command_word "${words[$i]}" word
    case "$word" in
      -batch | --batch | -batch-silent | --batch-silent) return 0 ;;
      -- | -args | --args) return 1 ;;
      # These options consume the next token even when it spells --batch.
      -ex | --eval-command | -iex | --init-eval-command | \
        -x | --command | -ix | --init-command | \
        -p | --pid | -c | --core | -s | --symbols | -e | --exec | \
        -se | --se | -d | --directory | -cd | --cd | -tty | --tty)
        ((i++))
        [ "$i" -lt "${#words[@]}" ] || return 1
        ;;
      --eval-command=* | --init-eval-command=* | --command=* | --init-command=* | \
        --pid=* | --core=* | --symbols=* | --exec=* | --se=* | \
        --directory=* | --cd=* | --tty=*) ;;
      -q | --quiet | --silent | -nx | --nx | -nh | --nh) ;;
      -*) return 1 ;;
      *) ;; # GDB permits executable/core operands before its batch option.
    esac
  done
  return 1
}

# A remote expression contacts an existing Neovim server and exits. Require
# both values explicitly: a bare --server does not select client-only mode,
# and an option mentioned inside an expression must stay expression data.
_nvim_remote_expr() {
  local fragment="$1" word value i server=0 expression=0
  local -a words=()

  _fragment_token_words "$fragment" words
  _fragment_command_index_from_words "${words[@]}" || return 1
  for ((i = _FRAGMENT_COMMAND_INDEX + 1; i < ${#words[@]}; i++)); do
    _clean_command_word "${words[$i]}" word
    case "$word" in
      --server | --remote-expr)
        ((i++))
        [ "$i" -lt "${#words[@]}" ] || return 1
        _clean_command_word "${words[$i]}" value
        [ -n "$value" ] || return 1
        if [ "$word" = --server ]; then
          [[ "$value" != -* ]] || return 1
          server=1
        else
          expression=1
        fi
        ;;
      *) return 1 ;;
    esac
  done
  [ "$server" -eq 1 ] && [ "$expression" -eq 1 ]
}

# Flags that switch a normally-interactive command into a non-interactive mode,
# keyed by command family. This is the extension point for the TTY guard: a
# family gains a batch mode by adding one row here. Value-taking pager selection
# and client modes use argument-aware helpers instead. Families with neither
# keep blocking.
#
# Absence of a row means "not implemented here", not "has no batch mode" —
# `emacs --batch` and `top -b -n 1` are real batch
# invocations that this table deliberately does not cover yet. Add a row when
# one of them is actually needed.
#
# Presence of a flag signals non-interactive *intent*; it does not prove the
# command terminates (`nvim --headless` with no `-c qall` still runs forever),
# and the scan is a shallow token match that quoting or command substitution can
# fool. Both are accepted tradeoffs: the guard exists to stop the common
# accidental hang, not to be a security boundary against a caller trying to
# defeat it. The caller remains responsible for making the invocation exit,
# exactly as the guard's own block message already advises.
#
# Keep the families here in sync with the TTY case arm in agent-hook-pre-bash;
# a command matched there but absent here simply keeps blocking.
_tty_noninteractive_flags() {
  case "$1" in
    # -l is Lua script mode for nvim only. In vim/vi/view it is Lisp mode,
    # which is fully interactive, so it must not appear in the shared row.
    nvim)
      printf '%s\n' '--headless' '-l' '-es' '-Es' '--version' '--help'
      ;;
    vim | vi | view)
      # -es/-Es is silent ex mode; --headless is nvim-only (vim rejects it).
      printf '%s\n' '-es' '-Es' '--version' '--help'
      ;;
    *) return 1 ;;
  esac
}

# True when a TTY-requiring fragment carries one of its family's non-interactive
# flags. Scanning stops at `--` because every family in the table treats later
# tokens as operands: `nvim -- --headless` opens a file named `--headless` and
# must stay blocked.
_fragment_has_noninteractive_flag() {
  local fragment="$1" command_word="$2" word flag i
  local -a words=() flags=()

  case "${command_word##*/}" in
    man)
      _man_noninteractive "$fragment"
      return $?
      ;;
    gdb)
      _gdb_noninteractive "$fragment"
      return $?
      ;;
    nvim)
      _nvim_remote_expr "$fragment" && return 0
      ;;
  esac

  while IFS= read -r flag; do
    flags+=("$flag")
  done < <(_tty_noninteractive_flags "${command_word##*/}")
  [ "${#flags[@]}" -gt 0 ] || return 1

  _fragment_token_words "$fragment" words
  _fragment_command_index "$fragment" i || return 1
  ((i++))

  while [ "$i" -lt "${#words[@]}" ]; do
    _clean_command_word "${words[$i]}" word
    [ "$word" = "--" ] && return 1
    for flag in "${flags[@]}"; do
      [ "$word" = "$flag" ] && return 0
    done
    ((i++))
  done

  return 1
}

_untracked_status_config_value_is_safe() {
  local value
  _shell_word_token "$1" value
  case "$value" in
    no | false | 0)
      return 0
      ;;
  esac
  return 1
}

# Assignment lookup prefers values in the current fragment, then values learned
# from earlier fragments, then the hook process environment. That order mirrors
# how a shell command line can override inherited state for a single command.
_assignment_value() {
  local fragment="$1" name="$2" word value
  local -a words=()

  read -r -a words <<<"$fragment"
  for word in "${words[@]}"; do
    # Cleaning a word only removes characters, so it cannot add the `=`.
    [[ "$word" == *=* ]] || continue
    _shell_word_token "$word" word
    if [[ "$word" == "$name="* ]]; then
      value="${word#*=}"
      _strip_outer_quotes "$value"
      return 0
    fi
  done

  # The name can come from command text (`--config-env=key=NAME`), and both
  # lookups below would re-expand a non-identifier.
  _shell_name_is_valid "$name" || return 1
  if [ -n "${_HOOK_ASSIGNMENTS[$name]+x}" ]; then
    printf '%s' "${_HOOK_ASSIGNMENTS[$name]}"
    return 0
  fi

  value="${!name-}"
  [ -n "$value" ] || return 1
  printf '%s' "$value"
}

# Git's in-memory config environment can turn untracked status on or off
# without an obvious command-line flag. Treat incomplete config pairs as unsafe:
# a missing value could still mean the real Git invocation lists all untracked
# home-directory files.
_git_config_env_untracked_status_state() {
  local fragment="$1" word value index config_count config_key config_value found=0 state=""
  local -a words=()

  if config_count="$(_assignment_value "$fragment" "GIT_CONFIG_COUNT")" && [[ "$config_count" =~ ^[0-9]+$ ]]; then
    # Git refuses to run when any GIT_CONFIG_KEY_<n> below the count is
    # missing, so stopping at the first gap loses nothing and bounds the walk
    # by the keys that actually exist. A hostile count such as 999999999
    # would otherwise keep the hook busy past its host timeout, which hosts
    # treat as a non-blocking hook error.
    [ "${#config_count}" -le 4 ] || config_count=9999
    for ((index = 0; index < config_count; index++)); do
      config_key="$(_assignment_value "$fragment" "GIT_CONFIG_KEY_$index")" || break
      [ "$config_key" = "status.showUntrackedFiles" ] || continue
      found=1
      if config_value="$(_assignment_value "$fragment" "GIT_CONFIG_VALUE_$index")"; then
        if _untracked_status_config_value_is_safe "$config_value"; then
          state="off"
        else
          state="on"
        fi
      else
        state="on"
      fi
    done
    [ "$found" -eq 1 ] || return 1
    printf '%s' "$state"
    return 0
  fi

  read -r -a words <<<"$fragment"
  for word in "${words[@]}"; do
    _shell_word_token "$word" word
    case "$word" in
      GIT_CONFIG_KEY_*=status.showUntrackedFiles)
        found=1
        value="${word%%=*}"
        index="${value#GIT_CONFIG_KEY_}"
        [[ "$index" =~ ^[A-Za-z0-9_]+$ ]] || {
          state="on"
          continue
        }
        if config_value="$(_assignment_value "$fragment" "GIT_CONFIG_VALUE_$index")"; then
          if _untracked_status_config_value_is_safe "$config_value"; then
            state="off"
          else
            state="on"
          fi
          continue
        fi
        state="on"
        ;;
    esac
  done

  [ "$found" -eq 1 ] || return 1
  printf '%s' "$state"
}

# `git status` has several spellings for untracked behavior (`-uall`,
# `--untracked-files=all`, config overrides, etc.). Return a tri-state as text
# only when a token actually says something about untracked files.
_git_option_untracked_status_state() {
  local fragment="$1" word="$2" value short suffix config_value
  _shell_word_token "$word" word

  case "$word" in
    status.showUntrackedFiles=*)
      value="${word#*=}"
      _shell_word_token "$value" value
      if _untracked_status_config_value_is_safe "$value"; then
        printf 'off'
      else
        printf 'on'
      fi
      return 0
      ;;
    --config-env=status.showUntrackedFiles=*)
      _word_after_last "$word" = value
      if config_value="$(_assignment_value "$fragment" "$value")"; then
        if _untracked_status_config_value_is_safe "$config_value"; then
          printf 'off'
        else
          printf 'on'
        fi
      else
        printf 'on'
      fi
      return 0
      ;;
    --u*)
      # git accepts any unambiguous prefix of a long option, and for `status`
      # --u… is unambiguously --untracked-files. Match any prefix (e.g. --u=all,
      # --untr=all) so abbreviations can't slip an untracked walk past the guard.
      local optname="${word#--}"
      optname="${optname%%=*}"
      # Constant subject on purpose: testing whether $optname is a PREFIX of the
      # full option name (git abbreviation rules), not matching a literal.
      # shellcheck disable=SC2194
      case "untracked-files" in
        "$optname"*)
          case "$word" in
            *=*)
              value="${word#*=}"
              _shell_word_token "$value" value
              [ "$value" = "no" ] && {
                printf 'off'
                return 0
              }
              ;;
          esac
          printf 'on'
          return 0
          ;;
      esac
      ;;
  esac
  if [[ "$word" == -* && "$word" != --* ]]; then
    short="${word#-}"
    if [[ "$short" == *u* ]]; then
      _word_after_first "$short" u suffix
      [ "$suffix" = "no" ] && {
        printf 'off'
        return 0
      }
      printf 'on'
      return 0
    fi
  fi

  return 1
}

_git_option_ignored_status_state() {
  local word value
  _shell_word_token "$1" word

  case "$word" in
    --ignored=*)
      value="${word#*=}"
      _shell_word_token "$value" value
      [ "$value" = "no" ] && {
        printf 'off'
        return 0
      }
      printf 'on'
      return 0
      ;;
    --ignored*)
      printf 'on'
      return 0
      ;;
  esac

  return 1
}

_git_option_lists_others() {
  local word
  _shell_word_token "$1" word

  case "$word" in
    # Git accepts unique long-option prefixes, so these all mean `--others`.
    # The bracketed spelling preserves the accepted prefix while avoiding a
    # typo-checker false positive on the bare token.
    --o | --ot | --oth | --oth[e] | --other | --others)
      return 0
      ;;
  esac
  [[ "$word" == -* && "$word" != --* && "${word#-}" == *o* ]] && return 0

  return 1
}

# A safe `ls-files --others` check must name real pathspecs after `--`. Root,
# top-level magic, globs, and work-tree aliases are deliberately rejected
# because they can still expand into a full protected bare-Git work-tree walk.
_pathspec_is_specific() {
  local pathspec="$1" tilde="~" home_var="\$HOME"

  case "$pathspec" in
    . | ./ | :*)
      return 1
      ;;
  esac
  [[ "$pathspec" == "$tilde" || "$pathspec" == "$tilde/" ]] && return 1
  [[ "$pathspec" == "$home_var" || "$pathspec" == "$home_var/" ]] && return 1
  [[ "$pathspec" == "$HOME" || "$pathspec" == "$HOME/" ]] && return 1
  [[ "$pathspec" == *"*"* || "$pathspec" == *"?"* || "$pathspec" == *"["* ]] && return 1

  return 0
}

_pathspecs_are_specific() {
  local found=0 pathspec
  while [ "$#" -gt 0 ]; do
    _shell_word_token "$1" pathspec
    shift
    [ -n "$pathspec" ] || continue
    found=1
    _pathspec_is_specific "$pathspec" || return 1
  done

  [ "$found" -eq 1 ]
}

_git_ls_files_has_scoped_pathspecs() {
  local word
  local -a words=()
  read -r -a words <<<"$1"

  while [ "${#words[@]}" -gt 0 ]; do
    _shell_word_token "${words[0]}" word
    if [ "$word" = "--" ]; then
      words=("${words[@]:1}")
      _pathspecs_are_specific "${words[@]}"
      return
    fi
    words=("${words[@]:1}")
  done

  return 1
}

_git_status_lists_untracked() {
  local fragment="$1" word option_state untracked_state=0 ignored_state=0
  local -a words=()
  _fragment_prime_token_cache "$fragment"
  _git_subcommand_is "$fragment" "status" || return 1

  if option_state="$(_git_config_env_untracked_status_state "$fragment")"; then
    [ "$option_state" = "on" ] && untracked_state=1
    [ "$option_state" = "off" ] && untracked_state=0
  fi

  read -r -a words <<<"$fragment"
  for word in "${words[@]}"; do
    if option_state="$(_git_option_untracked_status_state "$fragment" "$word")"; then
      [ "$option_state" = "on" ] && untracked_state=1
      [ "$option_state" = "off" ] && untracked_state=0
    fi
    if option_state="$(_git_option_ignored_status_state "$word")"; then
      [ "$option_state" = "on" ] && ignored_state=1
      [ "$option_state" = "off" ] && ignored_state=0
    fi
  done

  [ "$untracked_state" -eq 1 ] || [ "$ignored_state" -eq 1 ]
}

_git_ls_files_lists_untracked() {
  local fragment="$1" word lists_others=0
  local -a words=()
  _fragment_prime_token_cache "$fragment"
  _git_subcommand_is "$fragment" "ls-files" || return 1

  read -r -a words <<<"$fragment"
  for word in "${words[@]}"; do
    if _git_option_lists_others "$word"; then
      lists_others=1
      break
    fi
  done

  [ "$lists_others" -eq 1 ] || return 1
  _git_ls_files_has_scoped_pathspecs "$fragment" && return 1
  return 0
}

_git_clean_lists_untracked() {
  local fragment="$1" word
  local -a words=()
  _fragment_prime_token_cache "$fragment"
  _git_subcommand_is "$fragment" "clean" || return 1

  read -r -a words <<<"$fragment"
  for word in "${words[@]}"; do
    _shell_word_token "$word" word
    case "$word" in
      -h | --help)
        return 1
        ;;
    esac
  done

  _git_ls_files_has_scoped_pathspecs "$fragment" && return 1
  return 0
}

# Git accepts unique long-option prefixes, so every spelling from `--a` to
# `--all` means the same thing. `-A` may also arrive bundled (`-An`).
_git_option_stages_all() {
  local word
  _shell_word_token "$1" word

  case "$word" in
    --a | --al | --all | --no-ignore-removal)
      return 0
      ;;
  esac
  [[ "$word" == -* && "$word" != --* && "${word#-}" == *A* ]] && return 0

  return 1
}

# `git add -A` walks the entire work tree and stages whatever it finds. In a
# protected bare repo whose work tree is $HOME that sweeps in unrelated dotfiles
# and caches, and unlike a stray `status` the result is staged and one commit
# away from being published.
#
# Unlike the status/ls-files/clean guards this does not demand a `--` separator,
# because `git add path/file` is the normal safe spelling and requiring `--`
# would block ordinary staging. Any specific pathspec is enough; the block is
# for whole-tree targets (`-A`, `.`, `:/`, `~`, globs) with nothing narrowing
# them. `-u` is deliberately not treated as whole-tree: it restages tracked
# files only, so it cannot pull in untracked content.
_git_add_stages_everything() {
  local fragment="$1" word index
  local all_flag=0 specific_pathspec=0 broad_pathspec=0 saw_separator=0
  local -a words=()
  _fragment_prime_token_cache "$fragment"
  _git_subcommand_index "$fragment" "add" index || return 1

  _fragment_token_words "$fragment" words

  # Start after the subcommand token itself.
  index=$((index + 1))
  while [ "$index" -lt "${#words[@]}" ]; do
    _shell_word_token "${words[$index]}" word
    index=$((index + 1))
    [ -n "$word" ] || continue

    if [ "$saw_separator" -eq 0 ]; then
      case "$word" in
        --)
          saw_separator=1
          continue
          ;;
        -h | --help)
          return 1
          ;;
      esac
      if [[ "$word" == -* ]]; then
        _git_option_stages_all "$word" && all_flag=1
        continue
      fi
    fi

    if _pathspec_is_specific "$word"; then
      specific_pathspec=1
    else
      broad_pathspec=1
    fi
  done

  # A whole-tree pathspec (`.`, `:/`, `~`, a glob) is unsafe no matter what
  # else narrows it, because it still resolves against the whole work tree.
  [ "$broad_pathspec" -eq 1 ] && return 0
  # `-A` alone sweeps everything, but `git add -A -- src/` is properly scoped.
  [ "$all_flag" -eq 1 ] && [ "$specific_pathspec" -eq 0 ] && return 0
  return 1
}

# Nested executable payloads must be classified with the variable visibility the
# shell would give them, then restored afterward. `bash -c` sees only exported
# variables; command substitutions run in a subshell copy that sees shell-local
# variables too, but neither payload may leak assignments back to the outer
# command sequence. $4 is the scan to run, by default the full one.
_block_isolated_protected_bare_git_untracked_scans() {
  local text="$1" depth="$2" inheritance="$3" scan="${4:-_block_protected_bare_git_untracked_scans}"
  local name saved_paths saved_case_active saved_case_word saved_case_matched
  local -A saved_assignments=() saved_exports=() saved_readonly=() saved_functions=()

  saved_paths="$_PROTECTED_BARE_GIT_PATH_VARS"
  saved_case_active="$_HOOK_CASE_ACTIVE"
  saved_case_word="$_HOOK_CASE_WORD"
  saved_case_matched="$_HOOK_CASE_MATCHED"
  for name in "${!_HOOK_ASSIGNMENTS[@]}"; do
    saved_assignments[$name]="${_HOOK_ASSIGNMENTS[$name]}"
  done
  for name in "${!_HOOK_EXPORTED_ASSIGNMENTS[@]}"; do
    saved_exports[$name]="${_HOOK_EXPORTED_ASSIGNMENTS[$name]}"
  done
  for name in "${!_HOOK_READONLY_ASSIGNMENTS[@]}"; do
    saved_readonly[$name]="${_HOOK_READONLY_ASSIGNMENTS[$name]}"
  done
  for name in "${!_HOOK_FUNCTION_BODIES[@]}"; do
    saved_functions[$name]="${_HOOK_FUNCTION_BODIES[$name]}"
  done

  # Isolated payloads are parsed as their own command stream. Assignment and
  # function state may be inherited, but partial `case` syntax cannot span into
  # command substitutions, nested shells, or structural body scans.
  _HOOK_CASE_ACTIVE=0
  _HOOK_CASE_WORD=""
  _HOOK_CASE_MATCHED=0

  if [ "$inheritance" = "exports" ]; then
    _HOOK_ASSIGNMENTS=()
    _HOOK_READONLY_ASSIGNMENTS=()
    _HOOK_FUNCTION_BODIES=()
    _PROTECTED_BARE_GIT_PATH_VARS="$(_protected_bare_git_initial_path_vars)"
    for name in "${!_HOOK_EXPORTED_ASSIGNMENTS[@]}"; do
      _HOOK_ASSIGNMENTS[$name]="${_HOOK_EXPORTED_ASSIGNMENTS[$name]}"
      _PROTECTED_BARE_GIT_PATH_VARS="${_PROTECTED_BARE_GIT_PATH_VARS// $name / }"
      if _is_protected_bare_git_path "${_HOOK_EXPORTED_ASSIGNMENTS[$name]}"; then
        _PROTECTED_BARE_GIT_PATH_VARS="${_PROTECTED_BARE_GIT_PATH_VARS} $name "
      fi
    done
  fi

  "$scan" "$text" "$depth"

  _HOOK_ASSIGNMENTS=()
  _HOOK_EXPORTED_ASSIGNMENTS=()
  _HOOK_READONLY_ASSIGNMENTS=()
  _HOOK_FUNCTION_BODIES=()
  for name in "${!saved_assignments[@]}"; do
    _HOOK_ASSIGNMENTS[$name]="${saved_assignments[$name]}"
  done
  for name in "${!saved_exports[@]}"; do
    _HOOK_EXPORTED_ASSIGNMENTS[$name]="${saved_exports[$name]}"
  done
  for name in "${!saved_readonly[@]}"; do
    _HOOK_READONLY_ASSIGNMENTS[$name]="${saved_readonly[$name]}"
  done
  for name in "${!saved_functions[@]}"; do
    _HOOK_FUNCTION_BODIES[$name]="${saved_functions[$name]}"
  done
  _PROTECTED_BARE_GIT_PATH_VARS="$saved_paths"
  _HOOK_CASE_ACTIVE="$saved_case_active"
  _HOOK_CASE_WORD="$saved_case_word"
  _HOOK_CASE_MATCHED="$saved_case_matched"
}

_block_nested_protected_bare_git_untracked_scans() {
  _block_isolated_protected_bare_git_untracked_scans "$1" "$2" "exports"
}

_block_subshell_protected_bare_git_untracked_scans() {
  _block_isolated_protected_bare_git_untracked_scans "$1" "$2" "subshell"
}

_block_structural_protected_bare_git_untracked_scans() {
  # Function definitions and case arms are executable regions worth scanning,
  # but assignments inside them do not unconditionally happen before later
  # fragments. Restore the parent assignment model after checking their bodies.
  _block_isolated_protected_bare_git_untracked_scans "$1" "$2" "subshell"
}

_case_pattern_matches_word() {
  local pattern="$1" word="$2"

  case "$pattern" in
    "*")
      return 0
      ;;
    *"|"* | *"["* | *"]"* | *"?"* | *"!"*)
      return 1
      ;;
  esac
  [ "$pattern" = "$word" ]
}

_block_selected_case_arm_protected_bare_git_assignments() {
  local fragment="$1" depth="$2" word pattern payload selected=0
  local -a words=()

  _fragment_token_words "$fragment" words
  [ "${#words[@]}" -gt 0 ] || return 0

  _clean_command_word "${words[0]}" word
  if [ "$word" = "esac" ]; then
    _HOOK_CASE_ACTIVE=0
    _HOOK_CASE_WORD=""
    _HOOK_CASE_MATCHED=0
    return 0
  fi

  if [ "$word" = "case" ]; then
    _HOOK_CASE_ACTIVE=0
    _HOOK_CASE_WORD=""
    _HOOK_CASE_MATCHED=0
    [ "${#words[@]}" -ge 4 ] || return 0
    _clean_command_word "${words[2]}" word
    [ "$word" = "in" ] || return 0
    _HOOK_CASE_ACTIVE=1
    _shell_word_token "${words[1]}" _HOOK_CASE_WORD
    word="${words[3]}"
  elif [ "$_HOOK_CASE_ACTIVE" -eq 1 ]; then
    word="${words[0]}"
  else
    return 0
  fi

  [[ "$word" == *")" ]] || return 0
  pattern="${word%)}"
  _shell_word_token "$pattern" pattern
  if [ "$_HOOK_CASE_MATCHED" -eq 0 ] &&
    _case_pattern_matches_word "$pattern" "$_HOOK_CASE_WORD"; then
    selected=1
    _HOOK_CASE_MATCHED=1
  fi

  [ "$selected" -eq 1 ] || return 0
  payload="$(_case_arm_payload "$fragment")" || return 0
  [ "$depth" -lt 2 ] || return 0
  # Only the selected arm mutates the surrounding shell. Other arms still get
  # isolated structural scanning for direct dangerous commands, but their
  # assignments must not poison later fragments.
  _block_protected_bare_git_untracked_scans "$payload" $((depth + 1))
}

_block_called_function_protected_bare_git_body() {
  local fragment="$1" depth="$2" command_word payload

  _fragment_command_word "$fragment" command_word || return 0
  # Command words are raw command text (`$g`, `$(cmd)`); only names that
  # `_remember_function_definition` could have recorded can match.
  _shell_name_is_valid "$command_word" || return 0
  [ -n "${_HOOK_FUNCTION_BODIES[$command_word]+x}" ] || return 0
  payload="${_HOOK_FUNCTION_BODIES[$command_word]}"
  [ "$depth" -lt 2 ] || return 0
  # Function bodies execute in the current shell when called. Scan them without
  # restoring assignment state so `f(){ repo=...; }; f; git ...` is modeled like
  # Bash, while mere definitions remain inert until a real call appears.
  _block_protected_bare_git_untracked_scans "$payload" $((depth + 1))
}

# $3 is the fragment with marks for its quoted line breaks, as
# _split_command_fragments prints it.
_block_protected_bare_git_fragment() {
  local fragment="$1" depth="$2" marked="${3:-$1}" payload

  _remember_function_definition "$fragment"
  _block_selected_case_arm_protected_bare_git_assignments "$fragment" "$depth"

  # Executable expansions run before the enclosing simple command. Scan them
  # regardless of whether the parent command is itself a protected bare-Git
  # invocation so wrappers like `git --version $(git status -uall)` cannot hide
  # an untracked walk behind an otherwise harmless parent command.
  if [ "$depth" -lt 2 ]; then
    if _may_have_expansion_payloads "$fragment"; then
      while IFS= read -r -d '' payload; do
        _protected_bare_git_scan_candidate "$payload" && _block_subshell_protected_bare_git_untracked_scans "$payload" $((depth + 1))
      done < <(_executable_expansion_payloads "$fragment")
    fi
    if _may_have_structural_payloads "$fragment"; then
      while IFS= read -r payload; do
        _protected_bare_git_scan_candidate "$payload" && _block_structural_protected_bare_git_untracked_scans "$payload" $((depth + 1))
      done < <(_structural_shell_payloads "$fragment")
    fi
  fi

  if ! _protected_bare_git_context "$fragment"; then
    _block_called_function_protected_bare_git_body "$fragment" "$depth"
    if [ "$depth" -lt 2 ] && _fragment_runs_nested_shell "$fragment"; then
      while IFS= read -r payload; do
        _payload_lines "$payload" payload
        _protected_bare_git_scan_candidate "$payload" && _block_nested_protected_bare_git_untracked_scans "$payload" $((depth + 1))
      done < <(_nested_shell_payloads "$marked")
    fi
    if [ "$depth" -lt 2 ]; then
      if _may_have_env_split_payloads "$fragment"; then
        while IFS= read -r payload; do
          _protected_bare_git_scan_candidate "$payload" && _block_nested_protected_bare_git_untracked_scans "$payload" $((depth + 1))
        done < <(_env_split_payloads "$fragment")
      fi
    fi
    _remember_protected_bare_git_path_assignments "$fragment"
    return 0
  fi

  if _git_status_lists_untracked "$fragment"; then
    _hook_block "$(_protected_bare_git_message status)"
  elif _git_ls_files_lists_untracked "$fragment"; then
    _hook_block "$(_protected_bare_git_message ls-files)"
  elif _git_clean_lists_untracked "$fragment"; then
    _hook_block "$(_protected_bare_git_message clean)"
  elif _git_add_stages_everything "$fragment"; then
    _hook_block "$(_protected_bare_git_message add)"
  fi
  _remember_protected_bare_git_path_assignments "$fragment"
}

_block_protected_bare_git_line() {
  local line="$1" depth="$2" marked fragment
  while IFS= read -r marked; do
    _agentguard_deadline_ok || break
    _fragment_line "$marked" fragment
    _block_protected_bare_git_fragment "$fragment" "$depth" "$marked"
  done < <(_split_command_fragments "$line")
}

# Main classifier entry point used by the pre-bash hook.
#
# Contract: this is a bounded, conservative classifier for common executable
# shell forms produced by humans and coding agents. It models enough sequencing,
# assignment/export visibility, nested payloads, functions, case arms, and
# heredoc expansion timing to prevent accidental full-work-tree untracked scans
# against a protected bare-Git repo before they run. It is intentionally not a
# full Bash evaluator: aliases, sourced files, dynamically constructed commands,
# traps, and exotic pattern semantics are outside this hook's scope unless a
# real agent workflow starts producing them.
#
# The scanner walks fragments in order so assignment tracking matches shell
# sequencing. Active heredoc expansions are scanned at their position in the
# command stream: assignments before the heredoc are visible, while assignments
# after it cannot leak backward into the heredoc's command substitutions.
_block_protected_bare_git_untracked_scans() {
  local text="${1:-$AGENTGUARD_CMD_TRIMMED}" depth="${2:-0}" code
  _hook_code_text "$text"
  code="$_HOOK_CODE_TEXT"
  if ! _has_original_text "$text" "$code"; then
    _scan_protected_bare_git_text "$code" "$depth"
    return 0
  fi
  # Isolated, so that both scans start with the same variables and functions.
  _block_isolated_protected_bare_git_untracked_scans "$code" "$depth" subshell _scan_protected_bare_git_text
  [ -n "$_HOOK_BLOCKED" ] ||
    _scan_original_text "$text" "$depth" _scan_protected_bare_git_text "$text" "$depth"
}

_scan_protected_bare_git_text() {
  local text="$1" depth="$2" line pending="" marker body="" payload delim strip_tabs active
  local -a heredoc_delims=() heredoc_strips=() heredoc_actives=()

  # A single physical line has no heredoc body to expand (see
  # _hook_command_lines).
  if [[ "$text" != *$'\n'* ]]; then
    [ -n "$text" ] && _block_protected_bare_git_line "$text" "$depth"
    return 0
  fi
  local _LC_QUOTE _LC_OUTER _LC_ESCAPED _LC_BACKTICK _LC_PAREN _LC_ARITH _LC_PDEPTH _LC_ADEPTH _LC_POS _pending_bs
  _pending_reset

  while IFS= read -r line || [ -n "$line" ]; do
    _agentguard_deadline_ok || break
    if [ "${#heredoc_delims[@]}" -gt 0 ]; then
      marker="$line"
      if [ "${heredoc_strips[0]}" -eq 1 ]; then
        while [[ "$marker" == $'\t'* ]]; do
          marker="${marker#$'\t'}"
        done
      fi
      if [ "$marker" = "${heredoc_delims[0]}" ]; then
        if [ "${heredoc_actives[0]}" -eq 1 ] && [ "$depth" -lt 2 ]; then
          # Active heredocs expand as one body just before the receiving command
          # runs. Scanning line-by-line misses `$(` opened on one line and closed
          # on a later one, which is enough to hide a protected bare-Git scan.
          if _may_have_expansion_payloads "$body"; then
            while IFS= read -r -d '' payload; do
              _protected_bare_git_scan_candidate "$payload" && _block_subshell_protected_bare_git_untracked_scans "$payload" $((depth + 1))
            done < <(_flush_active_heredoc_payloads "$body" "${heredoc_actives[0]}")
          fi
        fi
        body=""
        heredoc_delims=("${heredoc_delims[@]:1}")
        heredoc_strips=("${heredoc_strips[@]:1}")
        heredoc_actives=("${heredoc_actives[@]:1}")
        continue
      fi
      if [ "${heredoc_actives[0]}" -eq 1 ] && [ "$depth" -lt 2 ]; then
        if [ -n "$body" ]; then
          body+=$'\n'"$line"
        else
          body="$line"
        fi
      fi
      continue
    fi

    _pending_append "$line"
    if ! _pending_command_complete_incremental; then
      continue
    fi

    _block_protected_bare_git_line "$pending" "$depth"
    while IFS=$'\t' read -r delim strip_tabs active; do
      [ -n "$delim" ] || continue
      heredoc_delims+=("$delim")
      heredoc_strips+=("$strip_tabs")
      heredoc_actives+=("$active")
    done < <(_heredoc_specs "$pending")
    _pending_reset
  done <<<"$text"

  if [ "${#heredoc_delims[@]}" -gt 0 ] && [ "$depth" -lt 2 ]; then
    if _may_have_expansion_payloads "$body"; then
      while IFS= read -r -d '' payload; do
        _protected_bare_git_scan_candidate "$payload" && _block_subshell_protected_bare_git_untracked_scans "$payload" $((depth + 1))
      done < <(_flush_active_heredoc_payloads "$body" "${heredoc_actives[0]}")
    fi
  fi
  if [ -n "$pending" ] || [ "$_pending_bs" -eq 1 ]; then
    _pending_text line
    _block_protected_bare_git_line "$line" "$depth"
  fi
}
