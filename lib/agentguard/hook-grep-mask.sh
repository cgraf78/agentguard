# shellcheck shell=bash
# hook-grep-mask.sh — the `grep -r` guard's second look at a stop.
#
# agent-hook-pre-bash sources this file through _hook_load_grep_mask only when
# a grep fragment already looks recursive and has a form that the plain scan of
# its words can misread (the stubs _grep_mask_clears and _grep_stop_is_wrong
# load it and call again). Bash parses a whole file on every source, and nearly
# every hook call never needs this one.
# Requires hook-command-classifier.sh. Sourcing defines functions and
# constants only.

# Placeholder `_mask_substitutions` leaves for each substitution. `$_` keeps
# the word boundaries, marks the word as an unknown expansion, and cannot
# start an ANSI-C quote (`$'...'`) in front of a following quote.
# shellcheck disable=SC2016 # A literal placeholder, never expanded.
_MASKED_SUBSTITUTION='$_'

# Store fragment $1 in the variable named by $2 with every command,
# process, and arithmetic substitution (`$(...)`, `<(...)`, `>(...)`,
# backticks) replaced by _MASKED_SUBSTITUTION. Words inside a substitution
# belong to the command it runs, which the guards classify as its own fragment,
# so a per-command option scan (`grep -n X <(sl cat -r REV f)`) must not read
# them as options of the outer command. Quotes follow the shell: single quotes
# are inert, and inside double quotes only `$(...)` and backticks substitute.
# Fails, storing nothing, whenever the end of a substitution is in doubt: it
# never closes, or it holds a comment, a heredoc, a double-quoted nested
# substitution, backtick, or `${...}`, or a quote, backtick, or substitution
# inside `${...}`, any of which could hide a parenthesis. An unclosed quote
# fails too. Callers then scan the unmasked text, exactly as before masking
# existed.
_mask_substitutions() {
  local quote="" inner="" escaped=0 depth=0 tick=0 brace=0 _ms_out="" prev=" "
  # shellcheck disable=SC2034 # next2 scopes the scanner helper's output.
  local ch next next2 i
  local _sc_text="$1" _sc_start=-256 _sc_chunk="" _sc_block_start=-8192 _sc_block="" _sc_len _sc_run
  _sc_len=${#_sc_text}
  for ((i = 0; i < _sc_len; i++)); do
    _scan_char_at "$i"
    if [ "$escaped" -eq 1 ]; then
      escaped=0
      [ "$depth" -eq 0 ] && [ "$tick" -eq 0 ] && _ms_out+="$ch"
      prev="$ch"
      continue
    fi
    if [ "$depth" -gt 0 ]; then
      # Inside a parenthesized substitution: drop everything, tracking only
      # what can hide a parenthesis (quotes, escapes, nested backticks,
      # parameter expansions).
      if [ "$brace" -gt 0 ]; then
        # Bash closes `${` at the first `}`; only another `${` nests.
        if _scan_skip_inert "\$}\\\\'\"\`"; then
          continue
        fi
        case "$ch" in
          \\) escaped=1 ;;
          "'" | '"' | '`') return 1 ;;
          '$')
            case "$next" in
              "{")
                brace=$((brace + 1))
                ((i++))
                ;;
              "(") return 1 ;;
            esac
            ;;
          "}") brace=$((brace - 1)) ;;
        esac
        prev="$ch"
        continue
      fi
      case "$inner" in
        "'")
          if _scan_skip_inert "'"; then
            continue
          fi
          [ "$ch" = "'" ] && inner=""
          continue
          ;;
        ansi)
          if _scan_skip_inert "'\\"; then
            continue
          fi
          case "$ch" in
            \\) escaped=1 ;;
            "'") inner="" ;;
          esac
          continue
          ;;
        '"' | '`')
          if _scan_skip_inert "\\\\\"\`\$"; then
            continue
          fi
          case "$ch" in
            \\) escaped=1 ;;
            '$')
              case "$next" in
                "(" | "{") return 1 ;;
              esac
              ;;
            "$inner") inner="" ;;
            '`') return 1 ;;
          esac
          continue
          ;;
      esac
      if _scan_skip_inert "\\\\()'\"\`#<\$[:space:]"; then
        prev="${_sc_run: -1}"
        continue
      fi
      case "$ch" in
        \\) escaped=1 ;;
        "'" | '"' | '`') inner="$ch" ;;
        '$')
          if [ "$next" = "'" ]; then
            inner=ansi
            ((i++))
          elif [ "$next" = "{" ]; then
            brace=1
            ((i++))
          fi
          ;;
        "#")
          case "$prev" in
            [[:space:]] | "(" | ")" | ";" | "|" | "&") return 1 ;;
          esac
          ;;
        "<") [ "$next" = "<" ] && return 1 ;;
        "(") depth=$((depth + 1)) ;;
        ")")
          depth=$((depth - 1))
          [ "$depth" -eq 0 ] && _ms_out+="$_MASKED_SUBSTITUTION"
          ;;
      esac
      prev="$ch"
      continue
    fi
    if [ "$tick" -eq 1 ]; then
      if _scan_skip_inert "\\\\\`"; then
        continue
      fi
      case "$ch" in
        \\) escaped=1 ;;
        '`')
          tick=0
          _ms_out+="$_MASKED_SUBSTITUTION"
          ;;
      esac
      continue
    fi
    case "$quote" in
      "'")
        if _scan_skip_inert "'"; then
          _ms_out+="$_sc_run"
          continue
        fi
        _ms_out+="$ch"
        [ "$ch" = "'" ] && quote=""
        continue
        ;;
      ansi)
        if _scan_skip_inert "'\\"; then
          _ms_out+="$_sc_run"
          continue
        fi
        _ms_out+="$ch"
        case "$ch" in
          \\) escaped=1 ;;
          "'") quote="" ;;
        esac
        continue
        ;;
    esac
    if _scan_skip_inert "\\\\\$<>\`'\""; then
      _ms_out+="$_sc_run"
      continue
    fi
    case "$ch" in
      \\)
        _ms_out+="$ch"
        escaped=1
        ;;
      '$')
        if [ "$next" = "(" ]; then
          depth=1
          prev="("
          ((i++))
        elif [ "$next" = "'" ] && [ -z "$quote" ]; then
          _ms_out+="$ch$next"
          quote=ansi
          ((i++))
        else
          _ms_out+="$ch"
        fi
        ;;
      '<' | '>')
        if [ -z "$quote" ] && [ "$next" = "(" ]; then
          depth=1
          prev="("
          ((i++))
        else
          _ms_out+="$ch"
        fi
        ;;
      '`') tick=1 ;;
      "'")
        _ms_out+="$ch"
        [ -z "$quote" ] && quote="'"
        ;;
      '"')
        _ms_out+="$ch"
        if [ "$quote" = '"' ]; then
          quote=""
        else
          quote='"'
        fi
        ;;
      *) _ms_out+="$ch" ;;
    esac
  done
  # A scan cut short at the deadline would hide the rest of the fragment.
  _agentguard_deadline_ok || return 1
  [ "$depth" -eq 0 ] && [ "$tick" -eq 0 ] && [ -z "$quote" ] && [ "$escaped" -eq 0 ] || return 1
  printf -v "$2" '%s' "$_ms_out"
}

# Succeed when grep fragment $1, whose plain scan flagged recursion, is not
# recursive once its substitutions are masked: every `-r` sat inside a
# substitution, whose command the guards classify as its own fragment. Fails
# (keeping the block) when the mask fails, or when a substitution holds a
# `grep`: the payload extractor stops at two nesting levels, so that grep
# might never be classified. `grep` is counted with quotes, backslashes, and
# `$` removed, so `gr\ep` or `gr$'e'p` still counts.
_grep_mask_clears() {
  local masked plain rest before prefix=''
  local -a words=()
  if ! _mask_substitutions "$1" masked; then
    # Splitting at pipes can leave `grep ok) <(sort -r b` between sibling
    # pipelines. Check the grep prefix on its own. A quoted, escaped, or
    # nested closer leaves that prefix incomplete, so masking still fails.
    local sibling='^(.*)\)[[:blank:]]+[<>]\([^()]*$'
    [[ "$1" =~ $sibling ]] || return 1
    _mask_substitutions "${BASH_REMATCH[1]}" masked || return 1
    # Include everything before the last occurrence in the grep count.
    # An enclosing grep could have a trailing -r in a later fragment.
    prefix=${AGENTGUARD_CMD_TRIMMED%"$1"*}
    [[ "$prefix" != "$AGENTGUARD_CMD_TRIMMED" && "$prefix" == *[\<\>]'('* ]] || return 1
  fi
  plain="$prefix$1"
  plain="${plain//[\'\"\\\$]/}"
  rest="${masked//[\'\"\\\$]/}"
  before=$((${#plain} - ${#rest}))
  plain="${plain//grep/}"
  rest="${rest//grep/}"
  [ $((${#plain} - ${#rest})) -eq "$before" ] || return 1
  _fragment_token_words "$masked" words
  ! _grep_words_recursive 1 "${words[@]}"
}

# Succeed when grep fragment $1, whose plain scan flagged recursion, has one of
# three exact forms in which the `-r` is not grep's:
#
#   v=$(git grep -r x | head)   git's own grep, in an assignment
#   xargs -r grep x             an option of xargs
#   grep "\-c x\|error" f       a pattern: within double quotes the shell keeps
#                               a backslash in front of a dash
#
# This is no shell parser. It knows these forms and nothing near them, and
# every doubt keeps the block: a form that is missing here costs an agent one
# more try, while a reading that is wrong lets a recursive grep through.
_grep_stop_is_wrong() {
  local text="$1"
  local keywords='((if|elif|then|else|while|until|do|!|\{) +)*'
  local assigned="^$keywords"'[A-Za-z_][A-Za-z0-9_]*=(\$\(|`)(git|sl|hg) grep ([^()`]*)$'
  local xargs='^xargs( +(-r|-0|-0r|-r0|--no-run-if-empty|-[nPL] ?[0-9]+))+ +((command +)?([A-Za-z0-9_./-]*/)?grep .*)$'
  # A line break in the first command of a substitution, also one that `$'...'`
  # or `env -S` makes of an escape. In a nested shell's text a backslash can
  # stand in front of either opener.
  local broken=$'=\\\\*(\\$\\(|`)[^)`]*(\n|\\\\[nxcuU0-7])'
  # `${x:-"..."}`, and `${ command; }`, which has no parenthesis.
  local expansion='\$\{[A-Za-z0-9_]*[^A-Za-z0-9_}]'
  # Where a quote may not be what it looks like, within a substitution or a
  # comment; `-d`, whose value can be `recurse`; and what can spell an option.
  local unclear='[(`#]|[ ]["'\'']?-(-d|[A-Za-z0-9]*d)|(^|[^$])\{|[ -]\$'\'
  local -a words=()

  # A long text takes long to match, and no time limit can interrupt that.
  [[ "${#text}" -le 4096 && "${#AGENTGUARD_CMD_TRIMMED}" -le 65536 ]] || return 1
  # Pieces that a nested shell puts together, or a line break that became a
  # blank, make a text that the command does not hold. The checks of the whole
  # command below are for one that holds it in another place as well.
  [[ "$AGENTGUARD_CMD_TRIMMED" == *"$text"* && ! "$text" =~ $expansion ]] || return 1
  # What closes the substitution around a pipeline.
  text="${text%"${text##*[!\)\`[:blank:]]}"}"

  # Nothing but git's arguments may follow: no second command that no other
  # fragment shows, neither behind a closing parenthesis nor within another
  # substitution, nor on a line of its own, since a fragment has no lines.
  if [[ "$text" =~ $assigned ]]; then
    [[ ! "$AGENTGUARD_CMD_TRIMMED" =~ $broken ]]
    return
  fi

  [[ ! "$text" =~ $unclear && "$AGENTGUARD_CMD_TRIMMED" != *$'\\\n"'* ]] || return 1
  [[ ! "$text" =~ $xargs ]] || text="${BASH_REMATCH[3]}"
  # After what was refused above, a blank, a double quote, a backslash and a dash
  # begin no option. The quote opens a word, which then starts with the
  # backslash; or it closes one, which then holds the blank. Put an `x` for the
  # backslash, which the tokenizer would drop, and scan the words again.
  text="${text// \"\\-/ \"x-}"
  _fragment_token_words "$text" words
  ! _grep_words_recursive 0 "${words[@]}"
}

# Last line: the whole file was read (see _hook_load_module).
_HOOK_GREP_MASK_MODULE_READY=1
