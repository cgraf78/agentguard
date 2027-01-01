# shellcheck shell=bash
# hook-playbooks.sh — give an agent back the playbooks that a compaction removed.
#
# A playbook is a Markdown file with instructions for one kind of work, which an
# agent opens when it needs them. It carries a line `<!-- agent-rule-id: ID -->`
# near its top. agent-hook-post-bash notes the ids in a command's output, and
# after a compaction agent-hook-playbooks adds the current text of those files.
# This file knows no playbook: the user names the folder or published manifest in
# ~/.config/agentguard/playbooks.conf, and without that file nothing happens.
#
# hook-helpers.sh loads this through _hook_load_playbooks only when there is
# something to do. A failure here must neither stop a hook nor show up in the
# conversation: callers drop the messages, giving back runs in a subshell, and
# what notes the ids does so in the hook's own shell and must never `exit`.
# Bash 3.2 has to read it (macOS).

# Characters in one answer. Claude Code shows a hook's text whole up to 10,000
# and otherwise only a short preview.
_HOOK_PLAYBOOKS_ROOM=9500
# Files looked at for one answer, the last opened first.
_HOOK_PLAYBOOKS_MOST=12

# Read the user's settings: `NAME=value` lines, with literal path prefixes
# expanded below. Choose either directory discovery or a published inventory.
_hook_playbooks_settings() {
  local content='' line value dir_set=0 manifest_set=0 state_home
  _HOOK_PLAYBOOKS_DIR='' _HOOK_PLAYBOOKS_MANIFEST='' _HOOK_PLAYBOOKS_SKIP=' ' _HOOK_PLAYBOOKS_EVERY=1
  IFS= read -r -d '' -n 16384 content <"$_HOOK_PLAYBOOKS_CONF" || :
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    value="${line#*=}"
    case "$line" in
      AGENTGUARD_PLAYBOOK_DIR=*)
        dir_set=1
        # shellcheck disable=SC2088 # The literal tilde of the file is expanded here.
        case "$value" in '~/'*) value="${HOME:-}/${value#??}" ;; esac
        _HOOK_PLAYBOOKS_DIR="${value%/}"
        ;;
      AGENTGUARD_PLAYBOOK_MANIFEST=*)
        [ "$manifest_set" -eq 0 ] || return 1
        manifest_set=1
        # Only these two literal prefixes expand; never evaluate settings.
        case "${XDG_STATE_HOME:-}" in
          /*) state_home="${XDG_STATE_HOME%/}" ;;
          *) state_home="${HOME:-}/.local/state" ;;
        esac
        # shellcheck disable=SC2088,SC2016 # Literal prefixes in the settings.
        case "$value" in
          '~/'*) value="${HOME:-}/${value#??}" ;;
          '$XDG_STATE_HOME/'*) value="$state_home/${value#*/}" ;;
        esac
        _HOOK_PLAYBOOKS_MANIFEST="$value"
        ;;
      AGENTGUARD_PLAYBOOK_SKIP=*) _HOOK_PLAYBOOKS_SKIP=" $value " ;;
      AGENTGUARD_PLAYBOOK_EVERY=*)
        case "$value" in [1-9] | [1-9][0-9]) _HOOK_PLAYBOOKS_EVERY=$value ;; *) return 1 ;; esac
        ;;
    esac
  done <<<"$content"
  if [ "$manifest_set" -eq 1 ]; then
    [ "$dir_set" -eq 0 ] && _hook_playbooks_absolute "$_HOOK_PLAYBOOKS_MANIFEST"
    return
  fi
  case "$_HOOK_PLAYBOOKS_DIR" in /*) [ -d "$_HOOK_PLAYBOOKS_DIR" ] ;; *) return 1 ;; esac
}

# Paths in an inventory must be normalized and free of record delimiters.
_hook_playbooks_absolute() {
  local LC_ALL=C
  case "$1" in
    /*) ;;
    *) return 1 ;;
  esac
  case "$1/" in
    *[[:cntrl:]]* | *//* | */../* | */./*) return 1 ;;
  esac
}

# Read the last published agent-rules-sync inventory once, so an update cannot
# mix generations. Only paths named by the manifest are considered; directory
# discovery must not add unselected files even if they carry a known ID. The
# publisher owns overlay trust. It can authorize a symlink at a selected route.
_hook_playbooks_manifest_files() {
  local LC_ALL=C manifest="$_HOOK_PLAYBOOKS_MANIFEST" mode content='' line key value route file
  local version=0 rule_root='' playbook_root='' seen=$'\n' i
  local -a routes=() sources=()
  [ -f "$manifest" ] && [ -r "$manifest" ] && [ -O "$manifest" ] && [ ! -L "$manifest" ] || return 1
  mode=$(stat -c %a -- "$manifest" 2>/dev/null || stat -f %Lp -- "$manifest" 2>/dev/null) || return 1
  case "$mode" in 600 | 0600) ;; *) return 1 ;; esac
  # Success means a NUL delimiter or the one MiB ceiling was reached. Neither
  # is a complete text manifest. The publisher ends every record with a LF.
  if IFS= read -r -d '' -n 1048577 content <"$manifest"; then return 1; fi
  [[ "$content" == *$'\n' ]] || return 1
  while IFS= read -r line; do
    case "$line" in '' | '# '*) continue ;; esac
    [[ "$line" == *$'\t'* && "$line" != *$'\r'* ]] || return 1
    key=${line%%$'\t'*}
    value=${line#*$'\t'}
    if [ "$version" -eq 0 ]; then
      [[ "$key" == version && "$value" == agent-rules-sync-manifest-v1 ]] || return 1
      version=1
      continue
    fi
    if [ "$key" != playbook ]; then
      [[ -n "$value" && "$value" != *$'\t'* ]] || return 1
    fi
    case "$key" in
      rule-root)
        [ -z "$rule_root" ] && _hook_playbooks_absolute "$value" || return 1
        rule_root="$value"
        ;;
      playbook-root)
        [ -z "$playbook_root" ] && _hook_playbooks_absolute "$value" || return 1
        playbook_root="$value"
        ;;
      rule | target-file) _hook_playbooks_absolute "$value" || return 1 ;;
      target) [[ "$value" != *[!A-Za-z0-9._-]* ]] || return 1 ;;
      playbook)
        [[ "$value" == *$'\t'* ]] || return 1
        route=${value%%$'\t'*}
        file=${value#*$'\t'}
        [[ "$route" == *.md && "$route" != *'`'* ]] &&
          _hook_playbooks_absolute "/$route" && _hook_playbooks_absolute "$file" || return 1
        case "$seen" in *$'\n'"$route"$'\n'*) return 1 ;; esac
        seen+="$route"$'\n'
        routes[${#routes[@]}]="$route"
        sources[${#sources[@]}]="$file"
        ;;
      *) return 1 ;;
    esac
  done <<<"$content"
  [ "$version" -eq 1 ] && [ -n "$rule_root" ] && [ -n "$playbook_root" ] || return 1
  # The opened path is the routed path presented to the agent. An inventory
  # whose sources differ from its installed routes cannot provide that path.
  for ((i = 0; i < ${#routes[@]}; i++)); do
    [ "${sources[i]}" = "$playbook_root/${routes[i]}" ] || return 1
  done
  candidates=("${sources[@]+"${sources[@]}"}")
}

# Set _HOOK_PLAYBOOKS_LIST to the file with the ids that this agent has seen, in
# the order in which it saw them. A subagent has a context, and a compaction, of
# its own under its parent's session key, so it gets its own list.
_hook_playbooks_list() {
  local LC_ALL=C who='' field='"agent_id"[[:space:]]*:[[:space:]]*"([^"\\]+)"'
  # Inside a string the quotes would be escaped, so only a payload with the field
  # itself starts `jq` or gets that far: this runs while the agent waits.
  case "${_HOOK_INPUT:-}" in
    *'"agent_id"'[:\ ]* | *'"agentId"'[:\ ]*)
      who="${_HOOK_INPUT:0:4096}"
      who="${who%%'"tool_input"'*}"
      if [[ "$who" =~ $field ]]; then
        who="${BASH_REMATCH[1]}"
      else
        who=$(printf '%s' "$_HOOK_INPUT" | jq -r '(.agent_id // .agentId // "") | tostring') || return 1
      fi
      ;;
  esac
  case "$who" in *[!A-Za-z0-9._@:-]*) return 1 ;; esac
  [ "${#who}" -le 100 ] || return 1
  _HOOK_PLAYBOOKS_LIST="$_HOOK_STATE_DIR/playbooks/${who:+agent-}${who:-main}"
}

# Append the ids of the playbooks that the text $1 shows to the variable
# _HOOK_PLAYBOOKS_IDS, one per line. Only a whole line counts, and only with more
# text after it: a search that prints such lines has not shown the playbooks.
_hook_playbooks_ids() {
  # Before the text is the start of a line, too.
  local LC_ALL=C IFS='<' text="$1"$'\n' part head waiting='' before=$'\n' first=1
  local mark=$'^\n!-- agent-rule-id: ([A-Za-z0-9._-]+) -->\r?\n'
  # Splitting at `<` reads the text once. A loop over its lines takes ten times
  # as long, and cutting it at each id even longer.
  set -f
  # shellcheck disable=SC2086 # split on purpose, without file name patterns.
  for part in $text; do
    head="$before${part:0:140}"
    # The comparison comes first, because Bash compiles the pattern each time.
    if [[ "$head" == $'\n!-- agent-rule-id: '* && "$head" =~ $mark ]]; then
      waiting+="${BASH_REMATCH[1]}"$'\n'
      part=$'\n'"${part:${#BASH_REMATCH[0]}-1}"
    fi
    if [[ "$part" == *[![:space:]]* ]]; then
      # Text follows, so the ids before it were the head of a playbook.
      _HOOK_PLAYBOOKS_IDS+="$waiting"
      waiting=''
    fi
    case "$first$part" in *$'\n' | 1) before=$'\n' ;; *) before='' ;; esac
    first=''
  done
  set +f
}

# Note the playbooks that the command output in _HOOK_PLAYBOOKS_TEXT showed.
_hook_playbooks_note() {
  # Claude Code saves a long output to a file and shows the agent only its first
  # 2 KB, while the hook still gets much more of it. Inside a JSON string these
  # quotes would be escaped, so this is the field itself.
  case "${_HOOK_INPUT:-}" in *'"persistedOutputPath":"'* | *'"persistedOutputPath": "'*) return 0 ;; esac
  _HOOK_PLAYBOOKS_IDS=''
  _hook_playbooks_ids "$_HOOK_PLAYBOOKS_TEXT"
  [ -n "$_HOOK_PLAYBOOKS_IDS" ] && _hook_playbooks_list || return 0
  [ -d "${_HOOK_PLAYBOOKS_LIST%/*}" ] || _hook_mkstate "${_HOOK_PLAYBOOKS_LIST%/*}" || return 1
  # One write, so that commands that end at the same time cannot mix their lines.
  printf '%s' "$_HOOK_PLAYBOOKS_IDS" >>"$_HOOK_PLAYBOOKS_LIST"
}

# Set found_ids and found_files, which the caller declares, to the noted
# playbooks that exist and are not skipped, the last opened first, each file once.
_hook_playbooks_find() {
  local file head line id i known=''
  local -a noted=() ids=() files=() candidates=()
  while IFS= read -r id; do
    noted[${#noted[@]}]="$id"
  done <"$_HOOK_PLAYBOOKS_LIST"
  for ((i = ${#noted[@]} - 1; i >= 0; i--)); do
    id="${noted[i]}"
    case "$known" in *" $id "*) continue ;; esac
    known+=" $id "
    ids[${#ids[@]}]="$id"
    files[${#files[@]}]=''
  done
  [ "${#ids[@]}" -gt 0 ] || return 1
  if [ -n "$_HOOK_PLAYBOOKS_MANIFEST" ]; then
    _hook_playbooks_manifest_files || return 2
  else
    candidates=("$_HOOK_PLAYBOOKS_DIR"/*.md "$_HOOK_PLAYBOOKS_DIR"/*/*.md)
  fi
  for file in ${candidates[@]+"${candidates[@]}"}; do
    [ -f "$file" ] && [ -r "$file" ] || continue
    # By lines: `read -n` would fetch every byte apart.
    head=''
    # One more than the 20 of the manual page, because text has to follow the id.
    for ((i = 0; i < 21; i++)); do
      IFS= read -r line || break
      head+="$line"$'\n'
    done <"$file"
    _HOOK_PLAYBOOKS_IDS=''
    _hook_playbooks_ids "$head"
    # One skipped id is enough, because a file can carry several.
    while IFS= read -r id; do
      case "$_HOOK_PLAYBOOKS_SKIP" in *" $id "*) continue 2 ;; esac
    done <<<"${_HOOK_PLAYBOOKS_IDS%$'\n'}"
    for ((i = 0; i < ${#ids[@]}; i++)); do
      case $'\n'"$_HOOK_PLAYBOOKS_IDS" in
        *$'\n'"${ids[i]}"$'\n'*)
          if [ -n "${files[i]}" ]; then
            # A duplicate in a published inventory is ambiguous. Directory
            # mode retains the first matching file, as before.
            [ -z "$_HOOK_PLAYBOOKS_MANIFEST" ] || return 2
          else
            files[i]="$file"
          fi
          ;;
      esac
    done
  done
  known=$'\n'
  for ((i = 0; i < ${#ids[@]} && ${#found_files[@]} < _HOOK_PLAYBOOKS_MOST; i++)); do
    [ -n "${files[i]}" ] || continue
    # A file can carry several ids.
    case "$known" in *$'\n'"${files[i]}"$'\n'*) continue ;; esac
    known+="${files[i]}"$'\n'
    found_ids[${#found_ids[@]}]="${ids[i]}"
    found_files[${#found_files[@]}]="${files[i]}"
  done
  [ "${#found_files[@]}" -gt 0 ]
}

# Whether this compaction is one that gets the text. With
# AGENTGUARD_PLAYBOOK_EVERY=N that is every Nth of a context, so a user can
# compare work with and without it. Which one comes first depends on the session:
# otherwise all contexts with one compaction would be in the same group.
_hook_playbooks_turn() {
  local LC_ALL=C count='' first=0 i code key="$_HOOK_SESSION_KEY${_HOOK_PLAYBOOKS_LIST##*/}"
  [ "$_HOOK_PLAYBOOKS_EVERY" -gt 1 ] || return 0
  # `~` cannot be in the name of a list.
  { IFS= read -r count <"$_HOOK_PLAYBOOKS_LIST~count"; } 2>/dev/null || :
  case "$count" in '' | *[!0-9]* | ???????*) count=0 ;; esac
  # Without the new count, every compaction would be the same one.
  _hook_write_atomic "$_HOOK_PLAYBOOKS_LIST~count" "$((10#$count + 1))" || exit 1
  for ((i = 0; i < ${#key}; i++)); do
    printf -v code '%d' "'${key:i:1}"
    first=$((first + code))
  done
  [ $(((10#$count + first) % _HOOK_PLAYBOOKS_EVERY)) -eq 0 ]
}

# Print what agent-hook-playbooks adds after a compaction: first counters for the
# audit record, one `NAME NUMBER` per line, then an empty line, then the text.
# There is no text when this compaction is only recorded, or when no noted
# playbook exists. The number of a playbook is its place in the order, and the
# selection is the same in both cases, so that the two can be compared.
_hook_playbooks_give() {
  local text name i size status paths=0 texts='' more='' counts=''
  local intro='A compaction removed these playbooks, which you had opened, from your context. Each text below is complete and current, so do not open it again.'
  local others='You had opened these playbooks as well. Their text is not repeated here, so open each one again, whole, before the next action that it covers:'
  local -a found_ids=() found_files=() names=()
  _hook_playbooks_settings && _hook_playbooks_list || return 1
  if [ ! -s "$_HOOK_PLAYBOOKS_LIST" ]; then
    printf 'playbooks.none 1\n'
    return 0
  fi
  if _hook_playbooks_find; then
    :
  else
    status=$?
    [ "$status" -ne 2 ] || return 1
    printf 'playbooks.none 1\n'
    return 0
  fi

  # Room for the path of each one, until its text is in.
  for ((i = 0; i < ${#found_files[@]}; i++)); do
    name="${found_files[i]}"
    # shellcheck disable=SC2088 # Shown to the agent, not expanded.
    [ -z "${HOME:-}" ] || case "$name" in "$HOME"/*) name="~/${name#"$HOME"/}" ;; esac
    names[i]="$name"
    paths=$((paths + ${#name} + 3))
  done
  size=$((${#intro} + ${#others} + 1))
  # Paths can be long as well. The first opened go first.
  while [ $((size + paths)) -gt "$_HOOK_PLAYBOOKS_ROOM" ]; do
    i=$((${#found_files[@]} - 1))
    paths=$((paths - ${#names[i]} - 3))
    unset "found_files[i]" "found_ids[i]" "names[i]"
  done
  for ((i = 0; i < ${#found_files[@]}; i++)); do
    text=''
    # Status 0 means that a NUL byte ended the text early.
    if IFS= read -r -d '' text <"${found_files[i]}"; then text=''; fi
    # A file that an update is just writing can be empty or cut short.
    case "$text" in *"<!-- agent-rule-id: ${found_ids[i]} -->"*$'\n') ;; *) text='' ;; esac
    text=$'\n\n'"=== ${names[i]} ==="$'\n'"$text"
    if [ "${#text}" -gt $((${#names[i]} + 12)) ] &&
      [ $((size + ${#text} + paths - ${#names[i]} - 3)) -le "$_HOOK_PLAYBOOKS_ROOM" ]; then
      texts+="$text"
      size=$((size + ${#text}))
      paths=$((paths - ${#names[i]} - 3))
      counts+="playbook.${found_ids[i]} $((i + 1))"$'\n'
    else
      more+=$'\n'"- ${names[i]}"
      counts+="playbook-path.${found_ids[i]} $((i + 1))"$'\n'
    fi
  done

  # `@` cannot be in the name of a counter.
  text="${_HOOK_PLAYBOOKS_LIST##*/}"
  counts+="playbooks.context.${text//@/_} 1"$'\n'
  if ! _hook_playbooks_turn; then
    printf 'playbooks.silent 1\n%s\n' "$counts"
    return 0
  fi
  printf 'playbooks.given 1\n%s\n' "$counts"
  [ -z "$texts" ] || printf '%s%s' "$intro" "$texts"
  [ -z "$texts" ] || [ -z "$more" ] || printf '\n'
  [ -z "$more" ] || printf '%s%s' "$others" "$more"
}

# Last line: the whole file was read (see _hook_load_playbooks).
_HOOK_PLAYBOOKS_READY=1
