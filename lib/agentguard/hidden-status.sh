# shellcheck shell=bash
# hidden-status.sh — advice about a call that hides a tool's exit status.
#
# An agent learns how a watcher (`git pr-watch --wait`) or a merge
# (`git pr-land`) ended from the call's exit status, which is the last
# command's: `git pr-watch --wait 12 | tail -5` reports tail's 0, and
# `; echo rc=$?` or `|| true` turn a failure into success. Agents then read a
# failed merge or a red check as green. This module finds such a launch before
# it runs and says how to launch the tool instead.
#
# Loaded by `_hook_load_hidden_status` in pre-bash only, after a match on the
# command text; it needs the command classifier (Bash 4). Hook extensions use
# it for their own tools and wrappers, see docs/watch-protocol.md.

# The tools whose exit status an agent acts on: ` name:trait,trait `, a git
# subcommand under its dashed name. Traits:
#   wait    a watcher; judged when it runs with `--wait` or `-w`
#   poll    a watcher that is judged without that option too: a one-shot look
#   block   a watcher whose hidden background launch in Claude Code is blocked
#           even without AGENTGUARD_WATCH_BLOCK=1
#   act     does something once, so the advice says not to run it again
#   result  an `act` tool that ends with a `result:` line, as every watcher does
_HOOK_STATUS_TOOLS=' git-pr-watch:wait git-pr-land:act git-pr-land-stack:act '

# _hook_status_add_tool NAME TRAITS
#   Judge the command NAME as well, with the comma-separated TRAITS above.
_hook_status_add_tool() {
  _HOOK_STATUS_TOOLS+="$1:$2 "
}

# What _hook_status_tool read last. A resolver may change the name.
_HOOK_STATUS_WORD=''   # the tool's name in the list
_HOOK_STATUS_NAME=''   # the tool as the agent would type it
_HOOK_STATUS_TRAITS='' # ,trait,trait,
_HOOK_STATUS_WAITS=0   # 1 for a watcher that waits

# The simple commands of the call in the order of the classifier, set by the
# caller of _hook_status_judge, and what that found.
_HOOK_STATUS_FRAGMENTS=()
_HOOK_STATUS_FOUND=()
_HOOK_STATUS_SAID='' # 1 once _hook_status_say warned that this run continues

# _hook_status_tool TEXT
#   Read simple command TEXT; succeed when it runs a tool of the list in a form
#   that is judged, and set the four variables above. `--help` only prints.
_hook_status_tool() {
  local text="$1" word index k flag=''
  local -a words=()
  _fragment_token_words "$text" words
  if _git_subcommand_resolve "$text"; then
    word=git-$_GIT_SUBCOMMAND_WORD
    index=$_GIT_SUBCOMMAND_INDEX
  else
    _fragment_command_index "$text" index || return 1
    _clean_command_word "${words[index]}" word
    word=${word##*/}
  fi
  case "$_HOOK_STATUS_TOOLS" in
    *" $word:"*) ;;
    *) return 1 ;;
  esac
  _HOOK_STATUS_TRAITS=${_HOOK_STATUS_TOOLS#*" $word:"}
  _HOOK_STATUS_TRAITS=",${_HOOK_STATUS_TRAITS%% *},"
  for ((k = index + 1; k < ${#words[@]}; k++)); do
    case "${words[k]%)}" in
      -h | --help) return 1 ;;
      -w | --wait) flag=' --wait' ;;
    esac
  done
  _HOOK_STATUS_WAITS=0
  case "$_HOOK_STATUS_TRAITS$flag" in
    *,wait,*' --wait') _HOOK_STATUS_WAITS=1 ;;
    *,poll,* | *,act,*) flag='' ;;
    *) return 1 ;;
  esac
  _HOOK_STATUS_WORD=$word
  case "$word" in
    git-*) _HOOK_STATUS_NAME="git ${word#git-}$flag" ;;
    *) _HOOK_STATUS_NAME=$word$flag ;;
  esac
}

# Only the operator right after the tool's own simple command counts (the
# classifier unwraps `bash -c` payloads): whatever runs before it, its
# redirections, `&&` after it (unless a later `||`, `;`, or line in that list
# follows), and wrappers such as `timeout N` leave the status alone. So do
# `|| exit [$?]`, `; exit [$?]`, `; rc=$?; ...; exit $rc`, a pipe that ends in
# `; exit ${PIPESTATUS[0]}`, and a pipe after an earlier `set -o pipefail` or
# `setopt pipefail`. A lone `&` is the business of the detach advice, and a
# closing keyword (`done`, `fi`, `}`) or `then` ends the judgment.
# Other options may stand before it in the same `set`, each on its own
# (`set -e -o pipefail`) or in one word (`set -euo pipefail`).
_HOOK_STATUS_PIPEFAIL_RE='^(set([[:space:]]+([-+][A-Za-z]*o[[:space:]]+[a-z]+|[-+][A-Za-z]+))*[[:space:]]+-[A-Za-z]*o[[:space:]]+pipefail|setopt[[:space:]]+pipefail)([[:space:]]|$)'
# shellcheck disable=SC2016 # Literal `$?` and `${PIPESTATUS[0]}` patterns.
_HOOK_STATUS_EXIT_RE='^exit([[:blank:]]+"?\$(\?|\{\?\}|\{PIPESTATUS\[0\]\})"?)?[[:blank:]]*([;&|)#'$'\n'']|$)'

_HOOK_STATUS_OP=''    # the operator that hands the exit status on
_HOOK_STATUS_DOLLAR=0 # 1 when a `$?` after a pipe reads the pipe's last command

# _hook_status_hidden INDEX
#   Store in _HOOK_STATUS_OP the operator after simple command INDEX that hands
#   the call's exit status to another command (`|`, `|&`, `||`, `;`, or
#   `newline`; see above), or nothing, and set _HOOK_STATUS_DOLLAR. Fails when
#   the command cannot be found in the text.
_hook_status_hidden() {
  local index="$1" prev after rest next k chained=0
  _HOOK_STATUS_OP=''
  _HOOK_STATUS_DOLLAR=0
  _hook_fragment_place _HOOK_STATUS_FRAGMENTS "$index" || return 1
  prev=${_HOOK_STATUS_FRAGMENTS[index]}
  after=$_HOOK_FRAGMENT_AFTER
  while :; do
    _agentguard_deadline_ok || return 1
    # The classifier keeps a trailing `# comment` in the fragment, but the
    # comment runs to the end of its line.
    if [[ $prev == *[[:blank:]]#* ]]; then
      [[ $after == *$'\n'* ]] && after=$'\n'${after#*$'\n'} || after=''
    fi
    # The classifier ends a fragment at the `&` of `2>&1` or `&>`; skip
    # such redirections up to the next operator, then a subshell's `)` or
    # a `bash -c` payload's closing quote.
    while [[ ($prev == *[\<\>] && $after == '&'*) || $after == '&>'* ]]; do
      _agentguard_deadline_ok || return 1
      prev=${after%%[[:space:];|()$'\n']*}
      after=${after:${#prev}}
      prev=${after%%[;|\&()$'\n']*}
      after=${after:${#prev}}
    done
    after=${after#"${after%%[![:blank:]\)\"\'\`]*}"}
    # `&&` keeps a failure's status, and so does a pipe behind it (`a &&
    # b | c` runs the pipe only after a success), but a later `||`, `;`,
    # or line in the same list hands it on. Skip the next simple command,
    # the first later fragment the text continues with, and judge again.
    case "$after" in
      '&&'*) ;;
      '||'*) break ;;
      '|'*) [ "$chained" = 1 ] || break ;;
      *) break ;;
    esac
    chained=1
    rest=${after#'&&'}
    rest=${rest#'|'}
    rest=${rest#'&'}
    rest=${rest#"${rest%%[![:space:]]*}"}
    for ((index++; index < ${#_HOOK_STATUS_FRAGMENTS[@]}; index++)); do
      prev=${_HOOK_STATUS_FRAGMENTS[index]}
      [[ $rest == "$prev"* ]] && break
    done
    ((index < ${#_HOOK_STATUS_FRAGMENTS[@]})) || return 0
    after=${rest:${#prev}}
    after=${after#"${after%%[![:blank:]]*}"}
  done
  case "$after" in
    '||'*)
      rest=${after:2}
      rest=${rest#"${rest%%[![:blank:]]*}"}
      [[ $rest =~ $_HOOK_STATUS_EXIT_RE ]] || _HOOK_STATUS_OP='||'
      ;;
    '|'*)
      for ((k = 0; k < index; k++)); do
        [[ ${_HOOK_STATUS_FRAGMENTS[k]} =~ $_HOOK_STATUS_PIPEFAIL_RE ]] && return 0
      done
      # shellcheck disable=SC2016 # Literal command text, not expansions.
      case "$after" in
        *'exit ${PIPESTATUS[0]}'* | *'exit "${PIPESTATUS[0]}"'*) return 0 ;;
        *'$?'*) _HOOK_STATUS_DOLLAR=1 ;;
      esac
      [ "${after:1:1}" = '&' ] && _HOOK_STATUS_OP='|&' || _HOOK_STATUS_OP='|'
      ;;
    ';'* | $'\n'*)
      rest=${after:1}
      rest=${rest#"${rest%%[![:space:];]*}"}
      next=${rest%%[[:space:];|&()]*}
      case "$next" in
        '' | '#'* | done | fi | 'esac' | '}' | then | do | else | elif) return 0 ;;
      esac
      [[ $rest =~ $_HOOK_STATUS_EXIT_RE ]] && return 0
      if [[ $rest =~ ^([A-Za-z_][A-Za-z0-9_]*)=\$\? ]]; then
        next=${BASH_REMATCH[1]}
        [[ $rest =~ (^|[[:space:]\;])exit[[:blank:]]+\"?\$\{?$next([^A-Za-z0-9_]|$) ]] &&
          return 0
      fi
      [ "${after:0:1}" = ';' ] && _HOOK_STATUS_OP=';' || _HOOK_STATUS_OP=newline
      ;;
  esac
  return 0
}

# The resolver of pre-bash itself: the simple command runs a `git pr-*` tool.
_hook_status_direct() {
  case "${_HOOK_STATUS_FRAGMENTS[$1]}" in
    *pr-watch* | *pr-land*) ;;
    *) return 1 ;;
  esac
  _hook_status_tool "${_HOOK_STATUS_FRAGMENTS[$1]}" && [[ $_HOOK_STATUS_WORD == git-pr-* ]] &&
    ! _hook_status_is_quoted "$1"
}

# _hook_status_is_quoted INDEX
#   Whether the text of simple command INDEX stands in the call more often than
#   the call runs it. The rest is data, such as a commit message or a
#   here-document about the tool, and _hook_fragment_place could take that for
#   the launch: `git commit -m "no git pr-land 1 | tail"; git pr-land 1`.
_hook_status_is_quoted() {
  local fragment="${_HOOK_STATUS_FRAGMENTS[$1]}" other before rest="$AGENTGUARD_CMD_TRIMMED" count=0
  for other in "${_HOOK_STATUS_FRAGMENTS[@]}"; do
    [ "$other" != "$fragment" ] || count=$((count + 1))
  done
  while [[ $rest == *"$fragment"* ]]; do
    _agentguard_deadline_ok || return 0
    before=${rest%%"$fragment"*}
    rest=${rest:${#before}+${#fragment}}
    # `git pr-land 1` is not `git pr-land 12`.
    [[ $rest == [A-Za-z0-9_/.-]* ]] || count=$((count - 1))
  done
  [ "$count" -lt 0 ]
}

# _hook_status_judge RESOLVER
#   Find the first simple command of _HOOK_STATUS_FRAGMENTS that runs a tool of
#   the list and hides its exit status, and store what _hook_status_say needs in
#   _HOOK_STATUS_FOUND; fail when there is none. RESOLVER INDEX says whether
#   command INDEX runs a tool: it calls _hook_status_tool, with the inner command
#   where a wrapper runs the tool, and may then set _HOOK_STATUS_NAME.
_hook_status_judge() {
  local i
  _HOOK_STATUS_FOUND=()
  _hook_flag_disabled "${AGENTGUARD_WATCH:-}" && return 1
  for ((i = 0; i < ${#_HOOK_STATUS_FRAGMENTS[@]}; i++)); do
    _agentguard_deadline_ok || return 1
    "$1" "$i" || continue
    if _hook_status_hidden "$i" && [ -n "$_HOOK_STATUS_OP" ]; then
      _HOOK_STATUS_FOUND=("$_HOOK_STATUS_NAME" "$_HOOK_STATUS_TRAITS" "$_HOOK_STATUS_WAITS" "$_HOOK_STATUS_OP" "$_HOOK_STATUS_DOLLAR")
      return 0
    fi
  done
  return 1
}

# _hook_status_say KEY FOUND...
#   Give the advice for what _hook_status_judge found.
#
#   A watcher that Claude Code runs in the background is blocked under
#   AGENTGUARD_WATCH_BLOCK=1 (always with the trait `block`): nothing has run
#   yet, and running it alone is trivial. Everything else is a warning, since
#   the payload of the other runtimes cannot say how the call runs, and since a
#   second launch to recover the status would start a second watcher or repeat
#   a merge. A one-shot look, or a merge in the foreground, returns at once with
#   its output in front of the agent, and agents batch such calls on purpose:
#   only a pipe, which may cut that output, draws a note, once per prompt under
#   KEY. pipefail can be set outside the command text, so a pipe is reported as
#   advice rather than a verdict.
#
#   Says nothing when a guard already blocked the call, or when this advice
#   warned about it already: a block could not follow "this run continues".
_hook_status_say() {
  local key="$1" name="$2" traits="$3" waits="$4" op="$5" dollar="$6" agent how note='' next message
  [ "${_HOOK_BLOCKED:-0}" = 1 ] || [ -n "$_HOOK_STATUS_SAID" ] && return 0
  # shellcheck disable=SC2016 # Backticks are literal Markdown for the agent.
  if [ "$waits" = 0 ] &&
    { [[ $traits == *,poll,* ]] || ! _hook_tool_runs_in_background; }; then
    case "$op" in '|' | '|&') ;; *) return 0 ;; esac
    _hook_once_per_prompt "$key" || return 0
    case "$traits" in
      *,poll,* | *,result,*) next='final `result:` line' ;;
      *) next='output' ;;
    esac
    _hook_warn "\`$name\` is piped (\`$op\`): the pipe may cut its $next, and the call's exit status is the pipe's. Fine for a quick look, but run it alone when the result decides what you do next."
    return 0
  fi
  _HOOK_STATUS_SAID=1
  # shellcheck disable=SC2016 # Backticks are literal Markdown for the agent.
  case "$op" in
    newline) how='is followed by another command on a later line, so the call'"'"'s exit status is that command'"'"'s' ;;
    '|' | '|&')
      how="is piped (\`$op\`), so the call's exit status is the pipe's last command's unless pipefail is set"
      [ "$dollar" = 0 ] ||
        note=' A `$?` after the pipe prints that last command'"'"'s status too, not the tool'"'"'s.'
      ;;
    *) how="is followed by \`$op\`, so the call's exit status is not the tool's" ;;
  esac
  _hook_agent_name agent
  if [ "$agent" = claude ] && [ "$waits" = 1 ] && _hook_tool_runs_in_background &&
    { [[ $traits == *,block,* ]] || _hook_flag_enabled "${AGENTGUARD_WATCH_BLOCK:-}"; }; then
    message="run \`$name\` alone: it $how, and that status is what the completion notification reports.$note Neither \`tail\` nor \`echo \$?\` is needed: the watcher's output is already short and ends with its own \`result:\` line, and, run alone, its completion notification carries its exit status. Rerun the tool alone with run_in_background: true, then act on its exit status and final \`result:\` line."
    _hook_block "$message"
    return 0
  fi
  # shellcheck disable=SC2016 # Backticks are literal Markdown for the agent.
  case "$traits" in
    *,act,*result,*) next='read its final `result:` line, launch the tool alone next time, and do not rerun it.' ;;
    *,act,*) next='read its output to see whether it merged, launch the tool alone next time, and do not rerun it.' ;;
    *) next='read its final `result:` line, launch the tool alone next time, and do not start a second watcher.' ;;
  esac
  _hook_warn "\`$name\` $how.$note This run continues; its exit status will not reach you: $next"
}

# _hook_status_advice RESOLVER KEY
#   Judge the call and say it, for an extension.
_hook_status_advice() {
  _hook_status_judge "$1" || return 0
  _hook_status_say "$2" "${_HOOK_STATUS_FOUND[@]}"
}
