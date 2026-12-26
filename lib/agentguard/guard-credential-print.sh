# shellcheck shell=bash
# guard-credential-print.sh — refuse commands that would print a credential.
#
# An agent that runs `env` to look for one setting copies every exported token
# into its transcript, its logs, and the model's context, and the token then
# has to be replaced. guard-bash.sh sources this file only for a command that
# passes its cheap text check (_pre_bash_may_print_credentials). Sourcing
# defines functions only; the entry point is _credential_print_block.
#
# It works in two steps. shell-pipelines.awk lists the command's pipelines,
# and a stage that reads a place known to hold credentials becomes a source:
# the environment, another process's environment, tmux's environment, or the
# GitHub CLI's token files. Then an invented credential goes through the rest of
# the pipeline: grep, cut, tr, head and tail really run on it, with bounded
# arguments, and the command is refused when the credential comes out at the
# end. That way `env | cut -d= -f1` and `env | grep '^PATH='` pass without a
# list of good patterns.
#
# The filters' arguments come from the agent, so nothing here may run a
# program, open a file, or take long because of them. Hence no sed or awk, and
# the limits below. An argument or pipeline past its limit counts as not
# understood. A command that takes too many steps or too long is refused: its
# rest was not read.
#
# This prevents accidents, not intent. A program that reads the environment
# itself (python, node), a remote shell, and anything not understood are
# allowed. The refusal and the audit record name variables, never values.

# Stands in for the secret part of a credential, repeated so that any longer
# piece of it (15 characters) shows a whole one. Letters only, so that a
# pattern written for a real token matches it.
_CREDENTIAL_MARKER=QZXJVKWY
_CREDENTIAL_SECRET=$_CREDENTIAL_MARKER$_CREDENTIAL_MARKER$_CREDENTIAL_MARKER$_CREDENTIAL_MARKER$_CREDENTIAL_MARKER

_CREDENTIAL_ARGUMENT_MAX=200
_CREDENTIAL_STAGES_MAX=12
# Texts parsed plus pipelines tried, and seconds, for one command.
_CREDENTIAL_STEPS_MAX=400
_CREDENTIAL_SECONDS_MAX=20

# Print a stand-in for credential value $1: its real first four characters,
# which only name the format (`ghp_`), then the marker.
_credential_sample() {
  case "$1" in
    # `cut -d= -f1` prints the later lines of a multi-line value unchanged.
    *$'\n'*) printf '%s\n%s' "${1%%$'\n'*}" "$_CREDENTIAL_SECRET" ;;
    *) printf '%s%s' "${1:0:4}" "$_CREDENTIAL_SECRET" ;;
  esac
}

# Set _CREDENTIAL_NAMES to the exported variables of this hook whose value has
# a known credential format, one per line. telemetry-redact.sed owns the
# formats: a value it would change is a credential.
_credential_load_names() {
  [ -z "${_CREDENTIAL_NAMES_READY-}" ] || return 0
  _CREDENTIAL_NAMES_READY=1 _CREDENTIAL_NAMES=''
  local name value
  _hook_load_record || return 0
  while IFS= read -r name; do
    value="${!name-}"
    [ "${#value}" -ge 16 ] || continue
    # A value that cannot be checked counts as a credential.
    if _hook_telemetry_redact value && [ "$value" = "${!name-}" ]; then continue; fi
    _CREDENTIAL_NAMES="$_CREDENTIAL_NAMES$name"$'\n'
  done < <(compgen -e)
}

# Whether variable name $1 holds a credential and the command has not removed it.
_credential_name_known() {
  case "$_CREDENTIAL_DROPPED" in '*' | *$'\n'"$1"$'\n'*) return 1 ;; esac
  case $'\n'"$_CREDENTIAL_NAMES" in *$'\n'"$1"$'\n'*) return 0 ;; esac
  return 1
}

# Print sample lines for the source in _CREDENTIAL_KIND.
_credential_samples() {
  local name nul='\n'
  case "$_CREDENTIAL_KIND" in
    env | names)
      for name in $_CREDENTIAL_SOURCE_NAMES; do
        case "$_CREDENTIAL_KIND" in env) printf '%s=' "$name" ;; esac
        _credential_sample "${!name-}"
        printf '\n'
      done
      ;;
    gh-file)
      # One account for each format, as a search may name only one.
      printf 'github.com:\n    users:\n'
      printf '        user:\n            oauth_token: %s\n' "gho_$_CREDENTIAL_SECRET" "ghp_$_CREDENTIAL_SECRET" "github_pat_$_CREDENTIAL_SECRET"
      printf '    git_protocol: https\n    oauth_token: gho_%s\n    user: user\n' "$_CREDENTIAL_SECRET"
      ;;
    gh-status)
      printf 'github.com\n  - Logged in to github.com account user\n  - Git operations protocol: https\n  - Token: gho_%s\n' \
        "$_CREDENTIAL_SECRET"
      ;;
    token) printf '%s\n' "ghp_$_CREDENTIAL_SECRET" "gho_$_CREDENTIAL_SECRET" "github_pat_$_CREDENTIAL_SECRET" ;;
    *)
      # Another process's or tmux's environment is unknown, so assume usual
      # names besides this hook's own.
      case "$_CREDENTIAL_KIND" in
        proc) nul='\0' ;;
        ps) nul=' ' && printf 'user 4242 0.0 0.0 1000 1000 ? S 10:00 0:00 program argument ' ;;
      esac
      # shellcheck disable=SC2059 # The separator is an escape on purpose.
      for name in PATH=/usr/bin HOME=/home/user $_CREDENTIAL_NAMES GH_TOKEN GITHUB_TOKEN \
        ANTHROPIC_API_KEY OPENAI_API_KEY AWS_SECRET_ACCESS_KEY DB_PASSWORD; do
        case "$name" in
          *=*) printf "%s$nul" "$name" ;;
          *) printf "%s=ghp_%s$nul" "$name" "$_CREDENTIAL_SECRET" ;;
        esac
      done
      ;;
  esac
}

# Split stage $1 into _STAGE_WORDS (unquoted), _STAGE_OPAQUE (1 where the word
# holds an expansion), _STAGE_MARKED (the word with each dollar sign that is
# plain text still marked), _STAGE_SCRIPT (the word with its line breaks, which
# are spaces in the others), _STAGE_IN, and _STAGE_OUT.
_credential_stage_load() {
  local item plain script
  local -a items=()
  _STAGE_SCRIPT=() _STAGE_MARKED=() _STAGE_WORDS=() _STAGE_OPAQUE=() _STAGE_IN='' _STAGE_OUT=''
  # `read` splits in linear time; `${text%%...}` does not, and a word can hold
  # a whole script.
  IFS=$'\037' read -r -a items <<<"$1"
  for item in ${items[@]+"${items[@]}"}; do
    plain="${item:1}"
    [[ "$plain" != *$'\034'* ]] || plain="${plain//$'\034'/\$}"
    script="$plain"
    if [[ "$item" == *$'\2'* ]]; then
      _replace_char script "$plain" $'\2' $'\n'
      _replace_char plain "$plain" $'\2' ' '
      _replace_char item "$item" $'\2' ' '
    fi
    case "$item" in w* | v*) _STAGE_SCRIPT+=("$script") ;; esac
    case "$item" in
      w*) _STAGE_WORDS+=("$plain") _STAGE_OPAQUE+=(0) _STAGE_MARKED+=('') ;;
      v*) _STAGE_WORDS+=("$plain") _STAGE_OPAQUE+=(1) _STAGE_MARKED+=("${item:1}") ;;
      I*) _STAGE_IN="$plain" ;;
      O*) _STAGE_OUT="$plain" ;;
    esac
  done
}

# Set _STAGE_CMD to the stage's command name and _STAGE_AT to its index,
# behind assignments and wrappers such as `timeout 5`. Without a command, the
# name is the last of `env` and `xargs`, which then do the work themselves.
_credential_stage_command() {
  local i at runners=0
  _STAGE_CMD='' _STAGE_AT=0
  [ "${#_STAGE_WORDS[@]}" -gt 0 ] || return 1
  if _fragment_command_index_from_words "${_STAGE_WORDS[@]}"; then
    _STAGE_AT="$_FRAGMENT_COMMAND_INDEX"
    # Behind the user's own runners, which can stand before a wrapper again. A
    # few: each step copies the words, and a guard must not run out of time.
    while [ "$((runners += 1))" -le 8 ] && _agentguard_is_runner "${_STAGE_WORDS[_STAGE_AT]}" &&
      _runner_command_index "$_STAGE_AT" "${_STAGE_WORDS[@]}"; do
      at="$_RUNNER_COMMAND_INDEX"
      _fragment_command_index_from_words "${_STAGE_WORDS[@]:at}" || break
      _STAGE_AT=$((at + _FRAGMENT_COMMAND_INDEX))
    done
    _STAGE_CMD="${_STAGE_WORDS[_STAGE_AT]##*/}"
    return 0
  fi
  for ((i = ${#_STAGE_WORDS[@]} - 1; i >= 0; i--)); do
    # Not `${word##*/}`: Bash takes half a minute for it on a word of 250 KB.
    case "${_STAGE_WORDS[i]}" in
      env | xargs | */env | */xargs)
        _STAGE_AT="$i" _STAGE_CMD="${_STAGE_WORDS[i]##*/}"
        return 0
        ;;
    esac
  done
  return 1
}

# Remember the assignment $1 (`NAME=value`), so that a path which starts with
# the variable can be read. Newest first; past the limit the older value stays.
_credential_assign() {
  local name value
  [ "${#1}" -le "$_CREDENTIAL_ARGUMENT_MAX" ] && [ "${#_CREDENTIAL_VARS}" -le 4096 ] || return 0
  name="${1%%=*}" value="${1#*=}"
  case "$value$_CREDENTIAL_VARS" in
    [~/\$]* | *$'\n'"$name="*) ;;
    *) return 0 ;;
  esac
  _credential_expand "$value"
  _CREDENTIAL_VARS=$'\n'"$name=$_CREDENTIAL_PATH$_CREDENTIAL_VARS"
}

# Set _CREDENTIAL_PATH to path $1 with a variable at its start replaced by what
# the command assigned to it, and with single slashes.
_credential_expand() {
  # shellcheck disable=SC2016 # A pattern for literal text.
  local name value re='^\$(\{([A-Za-z_][A-Za-z0-9_]*)\}|([A-Za-z_][A-Za-z0-9_]*))'
  _CREDENTIAL_PATH="$1"
  [ "${#1}" -le 1024 ] || return 0
  if [ -n "$_CREDENTIAL_VARS" ] && [[ "$1" =~ $re ]]; then
    name="${BASH_REMATCH[2]}${BASH_REMATCH[3]}"
    case "$_CREDENTIAL_VARS" in
      *$'\n'"$name="*)
        value="${_CREDENTIAL_VARS#*$'\n'"$name="}"
        _CREDENTIAL_PATH="${value%%$'\n'*}${1#"${BASH_REMATCH[0]}"}"
        ;;
    esac
  fi
  while [[ "$_CREDENTIAL_PATH" == *//* ]]; do _CREDENTIAL_PATH="${_CREDENTIAL_PATH//\/\///}"; done
}

# Whether directory $1 is the GitHub CLI's own: below someone's home, or where
# its variables point. The same names below another directory, such as a test's
# scratch home (`$tmp/.config/gh`), hold nothing real.
_credential_is_gh_dir() {
  local home
  # shellcheck disable=SC2016 # Variables as the command spells them.
  case "$1" in
    '$GH_CONFIG_DIR' | '${GH_CONFIG_DIR}' | '${GH_CONFIG_DIR:'*'}') return 0 ;;
    '$XDG_CONFIG_HOME/gh' | '${XDG_CONFIG_HOME}/gh' | '${XDG_CONFIG_HOME:'*'}/gh') return 0 ;;
    .config/gh | */.config/gh) home="${1%.config/gh}" ;;
    *) return 1 ;;
  esac
  # shellcheck disable=SC2016
  case "$home" in
    '' | ./ | "${HOME:-/root}/" | /root/ | '$HOME/' | '${HOME}/' | '${HOME:'*'}/' | /data/data/com.termux/files/home/) return 0 ;;
    ../*) while [[ "$home" == ../* ]]; do home="${home#../}"; done && [ -z "$home" ] ;;
    '~'*/ | /home/*/ | /Users/*/ | /var/home/*/)
      home="${home#/var}" && home="${home#/home/}" && home="${home#/Users/}"
      [[ "${home%/}" != */* ]]
      ;;
    *) return 1 ;;
  esac
}

# Whether $1 is a file that holds the GitHub CLI's token: its hosts.yml, a
# file next to or below it named for a token, or its whole directory.
_credential_is_gh_file() {
  local base="${1##*/}" dir="${1%/*}"
  if _credential_is_gh_dir "${1%/}"; then return 0; fi
  case "$1" in . | ./) base='*' ;; esac
  case "$base" in
    hosts.yml | '*' | '*.yml' | *token* | *-pat | *_pat | *.pat) ;;
    *) return 1 ;;
  esac
  case "${1#./}" in
    */*)
      [[ "$dir" != *.config/gh/* ]] || dir="${dir%%.config/gh/*}.config/gh"
      _credential_is_gh_dir "$dir"
      return
      ;;
  esac
  # A bare name counts after `cd ~/.config/gh`, and only then: the directory's
  # name elsewhere in the command says nothing about this word.
  [ "$_CREDENTIAL_IN_GH_DIR" = 1 ]
}

# Follow the loaded `cd`, `pushd` or `popd` into or out of the GitHub CLI's
# directory.
_credential_change_dir() {
  local i
  _CREDENTIAL_IN_GH_DIR=0
  for ((i = _STAGE_AT + 1; i < ${#_STAGE_WORDS[@]}; i++)); do
    _credential_expand "${_STAGE_WORDS[i]}"
    if _credential_is_gh_dir "${_CREDENTIAL_PATH%/}"; then _CREDENTIAL_IN_GH_DIR=1; fi
  done
}

# Set _CREDENTIAL_KIND when path $1 holds credentials.
_credential_path_kind() {
  _credential_expand "$1"
  if [[ "$_CREDENTIAL_PATH" =~ ^/proc/[^/]+/(task/[^/]+/)?environ$ ]]; then
    _CREDENTIAL_KIND=proc
  elif _credential_is_gh_file "$_CREDENTIAL_PATH"; then
    case "${_CREDENTIAL_PATH##*/}" in
      *token* | *pat) _CREDENTIAL_KIND=token ;;
      *) _CREDENTIAL_KIND=gh-file ;;
    esac
  else
    return 1
  fi
}

# The options of a source command, one function each. They read _STAGE_WORDS
# from _STAGE_AT + 1 and set _CREDENTIAL_KIND (with _CREDENTIAL_SOURCE_NAMES)
# when the command prints credentials.

_credential_source_env() {
  local i
  for ((i = _STAGE_AT + 1; i < ${#_STAGE_WORDS[@]}; i++)); do
    case "${_STAGE_WORDS[i]}" in
      # `env -S 'cmd args'` runs the command in its value.
      -*S* | --split-string* | --help | --version) return 0 ;;
    esac
  done
  local _CREDENTIAL_DROPPED="$_CREDENTIAL_DROPPED"
  _credential_drop_env "${#_STAGE_WORDS[@]}"
  _credential_all_names
}

# Every known name that is still set becomes the source.
_credential_all_names() {
  local name
  _credential_load_names
  _CREDENTIAL_SOURCE_NAMES=''
  for name in $_CREDENTIAL_NAMES; do
    _credential_name_known "$name" && _CREDENTIAL_SOURCE_NAMES="$_CREDENTIAL_SOURCE_NAMES$name "
  done
  [ -z "$_CREDENTIAL_SOURCE_NAMES" ] || _CREDENTIAL_KIND='env'
}

# Add to _CREDENTIAL_DROPPED what the stage's first $1 words take away, by an
# `env` option or a new plain value: `*` for everything, else names, each on
# its own line. Also remembers the values they assign.
_credential_drop_env() {
  local i word name seen=0
  for ((i = 0; i < $1; i++)); do
    word="${_STAGE_WORDS[i]}"
    if [[ "$word" == [A-Za-z_]*=* ]]; then
      if [ "${_STAGE_OPAQUE[i]}" != 1 ]; then
        # From the start of the word, if the name ends there: see
        # _fragment_token_words.
        name="${word:0:256}"
        [[ "$name" == *=* ]] || name="$word"
        _credential_drop "${name%%=*}"
      fi
      _credential_assign "$word"
      continue
    fi
    if [ "$seen" = 0 ]; then
      [ "${word##*/}" != env ] || seen=1
      continue
    fi
    case "$word" in
      - | -i | --ignore-environment) _CREDENTIAL_DROPPED='*' ;;
      -u | --unset) i=$((i + 1)) && _credential_drop "${_STAGE_WORDS[i]-}" ;;
      --unset=*) _credential_drop "${word#*=}" ;;
      -u*) _credential_drop "${word#-u}" ;;
    esac
  done
}

_credential_drop() { [ "$_CREDENTIAL_DROPPED" = '*' ] || _CREDENTIAL_DROPPED="$_CREDENTIAL_DROPPED"$'\n'"$1"$'\n'; }

# `printenv`, `export -p`, `declare -x` and their like: everything without a
# name, else the named variables. $1 is the kind for named variables.
_credential_source_listing() {
  local i word named=0
  _CREDENTIAL_SOURCE_NAMES=''
  _credential_load_names
  for ((i = _STAGE_AT + 1; i < ${#_STAGE_WORDS[@]}; i++)); do
    word="${_STAGE_WORDS[i]}"
    case "$word" in -*) continue ;; esac
    named=1
    _credential_name_known "$word" && _CREDENTIAL_SOURCE_NAMES="$_CREDENTIAL_SOURCE_NAMES$word "
  done
  if [ "$named" = 0 ]; then
    _credential_all_names
  elif [ -n "$_CREDENTIAL_SOURCE_NAMES" ]; then
    _CREDENTIAL_KIND="$1"
  fi
}

_credential_source_declare() {
  local i word print=0 exported=0 named=0
  for ((i = _STAGE_AT + 1; i < ${#_STAGE_WORDS[@]}; i++)); do
    word="${_STAGE_WORDS[i]}"
    case "$word" in
      # Function listings hold no variables.
      -*[fF]*) return 0 ;;
      -*)
        [[ "$word" != *p* ]] || print=1
        [[ "$word" != *x* ]] || exported=1
        ;;
      *) named=1 ;;
    esac
  done
  # With a name, only -p prints; without one, `export` lists by itself.
  if [ "$print" = 1 ] || { [ "$named" = 0 ] && { [ "$exported" = 1 ] || [ "$_STAGE_CMD" = export ]; }; }; then
    _credential_source_listing env
  fi
}

# `echo "$TOKEN"`. Forms that show no value (`${TOKEN:+set}`, `${#TOKEN}`) or
# fewer than ten characters of it do not count.
_credential_source_echo() {
  # shellcheck disable=SC2016 # A pattern for literal text.
  local i rest name re='\$([A-Za-z_][A-Za-z0-9_]*|\{[A-Za-z_][A-Za-z0-9_]*(:?-[^}]*|:[0-9]+(:[0-9]{2,})?)?\})'
  _CREDENTIAL_SOURCE_NAMES=''
  _credential_load_names
  [ -n "$_CREDENTIAL_NAMES" ] || return 0
  # `printf -v name` stores the text.
  [ "$_STAGE_CMD:${_STAGE_WORDS[_STAGE_AT + 1]-}" != printf:-v ] || return 0
  for ((i = _STAGE_AT + 1; i < ${#_STAGE_WORDS[@]}; i++)); do
    rest="${_STAGE_MARKED[i]}"
    [ "${#rest}" -le 4096 ] || continue
    while [[ "$rest" =~ $re ]]; do
      name="${BASH_REMATCH[1]#\{}"
      rest="${rest#*"${BASH_REMATCH[0]}"}"
      name="${name%%[!A-Za-z0-9_]*}"
      _credential_name_known "$name" && _CREDENTIAL_SOURCE_NAMES="$_CREDENTIAL_SOURCE_NAMES$name "
    done
  done
  [ -z "$_CREDENTIAL_SOURCE_NAMES" ] || _CREDENTIAL_KIND=names
}

# `ps e` (BSD style, without a dash) and macOS's `ps -E` add the environment;
# `ps -e` only selects every process.
_credential_source_ps() {
  local i word
  for ((i = _STAGE_AT + 1; i < ${#_STAGE_WORDS[@]}; i++)); do
    word="${_STAGE_WORDS[i]}"
    case "$word" in
      --sort | --format | --user | --User | --group | --Group | --pid | --ppid | --sid | --tty) i=$((i + 1)) ;;
      --*) ;;
      -*E*) _CREDENTIAL_KIND='ps' ;;
      # These take the next word when nothing is attached.
      -*[oOpuUtCGgqsN]) i=$((i + 1)) ;;
      -* | *[!a-zA-Z]*) ;;
      *)
        [[ "$word" != *e* ]] || _CREDENTIAL_KIND='ps'
        [[ "$word" != *[oOpUtkqN] ]] || i=$((i + 1))
        ;;
    esac
  done
}

_credential_source_tmux() {
  local i word seen=0
  for ((i = _STAGE_AT + 1; i < ${#_STAGE_WORDS[@]}; i++)); do
    word="${_STAGE_WORDS[i]}"
    if [ "$seen" = 0 ]; then
      case "$word" in
        -[LSfcT]) i=$((i + 1)) ;;
        -*) ;;
        show-env* | showenv) seen=1 ;;
        *) return 0 ;;
      esac
      continue
    fi
    case "$word" in
      -t) i=$((i + 1)) ;;
      -*) ;;
      # One variable: only a name that sounds like a credential counts.
      *[Tt][Oo][Kk][Ee][Nn]* | *SECRET* | *PASSW* | *_KEY | *_PAT)
        _CREDENTIAL_KIND=token
        return 0
        ;;
      *) return 0 ;;
    esac
  done
  [ "$seen" = 0 ] || _CREDENTIAL_KIND=tmux
}

_credential_source_gh() {
  local i word args=''
  for ((i = _STAGE_AT + 1; i < ${#_STAGE_WORDS[@]}; i++)); do
    word="${_STAGE_WORDS[i]}"
    args="$args $word"
  done
  case "$args " in
    *' --help '*) ;;
    ' auth token '*) _CREDENTIAL_KIND=token ;;
    ' auth status'*' --show-token'[=\ ]* | ' auth status'*' -t '*) _CREDENTIAL_KIND=gh-status ;;
  esac
}

# Say in _STAGE_FILES what each word of the loaded stage is to its command:
#   1  a file it opens
#   2  an option (with its value) that only selects files or limits the output;
#      the filters below do not know these
#   0  anything else. A search pattern, a sed or awk script, and an option's
#      value can look like a token file: `rg "gh-token|failed"`.
_credential_stage_files() {
  # script: the first operand is no file, unless one of the options in
  # `scripts` takes its place, also behind it (`rg FILE -e PATTERN`).
  # values: the short options that take a value. selects: those marked 2.
  local i word cluster ch kind ended=0 script=0 values='' scripts='' selects=''
  local -a operands=()
  case "$_STAGE_CMD" in
    grep | egrep | fgrep | zgrep) script=1 values=efmABCdD scripts=ef selects=dD ;;
    rg) script=1 values=efmABCdgtTrjME scripts=ef selects=dgtTjME ;;
    sed) script=1 values=ef scripts=ef ;;
    awk | gawk | mawk) script=1 values=Fvfe scripts=fe ;;
    cut) values=bcdf ;;
    head | tail) values=cn ;;
  esac
  _STAGE_FILES=()
  for ((i = 0; i < ${#_STAGE_WORDS[@]}; i++)); do
    _STAGE_FILES[i]=0
    [ "$i" -gt "$_STAGE_AT" ] || continue
    word="${_STAGE_WORDS[i]}"
    if [ "$ended" = 1 ]; then
      operands+=("$i")
      continue
    fi
    case "$word" in
      --) ended=1 ;;
      --regexp | --expression | --file | --source)
        script=0 i=$((i + 1))
        _STAGE_FILES[i]=0
        ;;
      # `rg --files` lists names and takes no pattern.
      --regexp=* | --expression=* | --file=* | --source=* | --files) script=0 ;;
      --glob | --iglob | --type | --type-not | --max-depth | --max-columns | --threads | --encoding | \
        --include | --exclude | --exclude-dir | --max-count)
        _STAGE_FILES[i]=2 i=$((i + 1))
        _STAGE_FILES[i]=2
        ;;
      --replace | --context | --after-context | --before-context)
        i=$((i + 1))
        _STAGE_FILES[i]=0
        ;;
      --*) ;;
      -?*)
        # Reading it letter by letter would take too long.
        [ "${#word}" -le "$_CREDENTIAL_ARGUMENT_MAX" ] || continue
        cluster="${word:1}"
        while [ -n "$cluster" ]; do
          ch="${cluster:0:1}" cluster="${cluster:1}"
          [[ "$values" == *"$ch"* ]] || continue
          [[ "$scripts" != *"$ch"* ]] || script=0
          kind=0
          if [[ "$selects" == *"$ch"* ]]; then
            # Keep the letters before it: `-lg GLOB` still means `-l`.
            kind=2 word="${word%"$ch$cluster"}"
            if [ "$word" = - ]; then _STAGE_FILES[i]=2; else _STAGE_WORDS[i]="$word"; fi
          fi
          # The value is the rest of the word, or else the next word.
          [ -n "$cluster" ] || { i=$((i + 1)) && _STAGE_FILES[i]="$kind"; }
          break
        done
        ;;
      *) operands+=("$i") ;;
    esac
  done
  # It reads only its input.
  [ "$_STAGE_CMD" != tr ] || return 0
  for i in ${operands[@]+"${operands[@]:script}"}; do _STAGE_FILES[i]=1; done
}

# Whether the loaded search without a file reads the current directory.
_credential_searches_dir() {
  local word
  case "$_STAGE_CMD" in
    rg) return 0 ;;
    grep | egrep | fgrep)
      for word in "${_STAGE_WORDS[@]:_STAGE_AT+1}"; do
        case "$word" in --recursive | --dereference-recursive) return 0 ;; --*) ;; -*[rR]*) return 0 ;; esac
      done
      ;;
  esac
  return 1
}

# Commands that print, whole or in part, the file they are given.
_credential_source_reader() {
  local i files=0
  local -a words=() opaque=()
  if [ -n "$_STAGE_IN" ]; then
    _credential_path_kind "$_STAGE_IN"
    return 0
  fi
  _credential_stage_files
  # Without the file operand the stage is an ordinary filter.
  for ((i = 0; i < ${#_STAGE_WORDS[@]}; i++)); do
    case "${_STAGE_FILES[i]}" in
      1)
        files=1
        if _credential_path_kind "${_STAGE_WORDS[i]}"; then continue; fi
        ;;
      2) continue ;;
    esac
    words+=("${_STAGE_WORDS[i]}") opaque+=("${_STAGE_OPAQUE[i]}")
  done
  if [ "$files$_CREDENTIAL_IN_GH_DIR$_STAGE_FIRST" = 011 ] && _credential_searches_dir; then _CREDENTIAL_KIND=gh-file; fi
  [ -n "$_CREDENTIAL_KIND" ] || return 0
  _STAGE_WORDS=("${words[@]}") _STAGE_OPAQUE=("${opaque[@]}")
}

# Set _CREDENTIAL_KIND when the loaded stage prints credentials. Sets
# _CREDENTIAL_FILTERS=1 when its command also filters what it reads.
_credential_stage_source() {
  _CREDENTIAL_KIND='' _CREDENTIAL_FILTERS=0
  case "$_STAGE_CMD" in
    env) _credential_source_env ;;
    printenv) _credential_source_listing names ;;
    export | declare | typeset) _credential_source_declare ;;
    set) [ "${#_STAGE_WORDS[@]}" -gt "$((_STAGE_AT + 1))" ] || _credential_all_names ;;
    echo | printf | print) _credential_source_echo ;;
    ps) _credential_source_ps ;;
    tmux) _credential_source_tmux ;;
    gh) _credential_source_gh ;;
    cat | tac | nl | head | tail | less | more | bat | strings | cut | tr | grep | egrep | fgrep | zgrep | rg | sed | \
      awk | gawk | mawk | xargs | sort | fold | column | paste | tee | xxd | od | hexdump)
      _CREDENTIAL_FILTERS=1
      _credential_source_reader
      ;;
  esac
  [ -n "$_CREDENTIAL_KIND" ]
}

# --- Filters ---
# Each sets _FILTER, the command line that stands in for the stage:
#   empty       passes everything on
#   `:`         nothing of the credential gets through, or not understood
#   otherwise   run it on the sample
# Only options listed here reach a filter that runs.

_credential_filter_grep() {
  local i word flags='' repeats cluster ch pattern='' have=0 value
  local costly='\\[1-9]|\{[0-9,]*[0-9]{3}'
  _FILTER=(grep)
  case "$_STAGE_CMD" in egrep | rg) flags=E ;; fgrep) flags=F ;; esac
  for ((i = _STAGE_AT + 1; i < ${#_STAGE_WORDS[@]}; i++)); do
    word="${_STAGE_WORDS[i]}"
    [ "${_STAGE_OPAQUE[i]}" = 0 ] || { _FILTER=(:) && return; }
    case "$word" in
      --count | --quiet | --silent | --files-with-matches | --files-without-match | --files) _FILTER=(:) && return ;;
      --context | --context=* | --after-context | --after-context=* | --before-context | --before-context=*) _FILTER=() && return ;;
      --only-matching) flags="${flags}o" ;;
      --ignore-case) flags="${flags}i" ;;
      --invert-match) flags="${flags}v" ;;
      --extended-regexp) flags="${flags}E" ;;
      --perl-regexp) flags="${flags}P" ;;
      --fixed-strings) flags="${flags}F" ;;
      --text) flags="${flags}a" ;;
      --null-data) flags="${flags}z" ;;
      --word-regexp) flags="${flags}w" ;;
      --line-regexp) flags="${flags}x" ;;
      --regexp=*) pattern="$pattern${pattern:+$'\n'}${word#*=}" have=1 ;;
      --) ;;
      --*) ;;
      -?*)
        cluster="${word:1}"
        while [ -n "$cluster" ]; do
          ch="${cluster:0:1}" cluster="${cluster:1}"
          case "$ch" in
            c | q | l | L) _FILTER=(:) && return ;;
            [aiFEGPwxvoz]) [[ "$flags" == *"$ch"* ]] || flags="$flags$ch" ;;
            e | m | A | B | C | f)
              value="$cluster" cluster=''
              [ -n "$value" ] || { i=$((i + 1)) && value="${_STAGE_WORDS[i]-}"; }
              case "$ch" in
                e) pattern="$pattern${pattern:+$'\n'}$value" have=1 ;;
                f) _FILTER=(:) && return ;;
                # Context lines can show a neighbor of the match.
                A | B | C) _FILTER=() && return ;;
              esac
              ;;
          esac
        done
        ;;
      *)
        # An operand after the pattern is a file, so the pipe is not read.
        if [ "$have" = 1 ]; then
          [ "$word" = - ] || { _FILTER=(:) && return; }
        else
          pattern="$word" have=1
        fi
        ;;
    esac
  done
  # Where one line holds a whole environment, a match on anything prints all
  # of it. Without -a, grep prints no text that contains a NUL.
  case "$_CREDENTIAL_KIND:$_CREDENTIAL_BLOB:$flags" in
    *:1:*[oz]*) ;;
    ps:1:* | proc:1:*a*) _FILTER=() && return ;;
  esac
  # Nested or large repeat counts can need gigabytes, and references back to
  # a group (`\1`) any amount of time.
  repeats="${pattern//[!\{]/}"
  if [ "${#repeats}" -gt 1 ] || [[ "$pattern" =~ $costly ]]; then _FILTER=(:) && return; fi
  # Not every grep has -z and -P. Splitting the lines beforehand does the
  # same, and most Perl patterns mean the same with -E.
  if [[ "$flags" == *z* ]]; then flags="${flags//z/}" _CREDENTIAL_SPLIT=1 _CREDENTIAL_BLOB=0; fi
  [[ "$flags" != *P* ]] || flags="${flags//[PEF]/}E"
  _FILTER=(grep ${flags:+"-$flags"} -e "$pattern")
}

_credential_filter_cut() {
  local i word
  _FILTER=(cut)
  for ((i = _STAGE_AT + 1; i < ${#_STAGE_WORDS[@]}; i++)); do
    word="${_STAGE_WORDS[i]}"
    case "$word" in
      -[dfcb]) _FILTER+=("$word" "${_STAGE_WORDS[i + 1]-}") && i=$((i + 1)) ;;
      -[dfcb]?* | -s | --complement | --delimiter=* | --fields=* | --characters=* | --bytes=*) _FILTER+=("$word") ;;
      -*) _FILTER=() && return ;;
      *) _FILTER=(:) && return ;;
    esac
  done
}

_credential_filter_tr() {
  _FILTER=(tr "${_STAGE_WORDS[@]:_STAGE_AT+1}")
  [ "${#_FILTER[@]}" -le 5 ] || _FILTER=(:)
  _CREDENTIAL_BLOB=0
}

_credential_filter_ends() {
  local i word
  _FILTER=("$_STAGE_CMD")
  for ((i = _STAGE_AT + 1; i < ${#_STAGE_WORDS[@]}; i++)); do
    word="${_STAGE_WORDS[i]}"
    case "$word" in
      -[nc]) _FILTER+=("$word" "${_STAGE_WORDS[i + 1]-}") && i=$((i + 1)) ;;
      -[nc]?* | -[0-9]* | --lines=* | --bytes=* | -z | -q) _FILTER+=("$word") ;;
      # `tail -f` would never end.
      -*) _FILTER=() && return ;;
      *) _FILTER=(:) && return ;;
    esac
  done
}

# sed and awk scripts can run programs and write files, so they never run here.
# Only forms that plainly show the value count; any other script is allowed.

_credential_filter_sed() {
  local i word script='' step have=0 quiet=0 shown='' lhs rest regex=e
  local -a steps=() matches=() deleted=()
  _FILTER=(:)
  for ((i = _STAGE_AT + 1; i < ${#_STAGE_WORDS[@]}; i++)); do
    word="${_STAGE_WORDS[i]}"
    [ "${_STAGE_OPAQUE[i]}" = 0 ] || return
    case "$word" in
      -e | --expression) i=$((i + 1)) && script="$script${script:+;}${_STAGE_WORDS[i]-}" have=1 ;;
      -n | -E | -r | -u | -z | -nE | -En | -nr | -rn)
        [[ "$word" != *n* ]] || quiet=1
        [[ "$word" != *[Er]* ]] || regex=Ee
        ;;
      -*) return ;;
      *)
        [ "$have" = 0 ] || return
        script="$word" have=1
        ;;
    esac
  done
  _CREDENTIAL_BLOB=0
  local lines='^[0-9$,]+p$' show='^/([^/\\]+)/p$' delete='^/([^/\\]+)/d$'
  local wildcard='(\.|\]|\)|\\[SwW])\\?[*+{]|^\.$'
  IFS=';' read -r -a steps <<<"$script"
  for step in ${steps[@]+"${steps[@]}"}; do
    step="${step#"${step%%[! ]*}"}"
    if [ "$quiet" = 1 ] && [[ "$step" =~ $lines ]]; then
      shown=all
    elif [ "$quiet" = 1 ] && [[ "$step" =~ $show ]]; then
      matches+=("-$regex" "${BASH_REMATCH[1]}")
    elif [ "$quiet" = 0 ] && [[ "$step" =~ $delete ]]; then
      deleted+=("-$regex" "${BASH_REMATCH[1]}")
    elif [[ "$step" == s[/\|#,]* ]]; then
      lhs="${step:2}" && lhs="${lhs%%"${step:1:1}"*}"
      # `s/^[^=]*=//` takes away the name; `s/=.*//` the value. So a wildcard
      # hides the value only behind the last separator.
      rest="${lhs//\[^=\]/N}" && rest="${rest//\[^:\]/N}"
      rest="${rest##*[=:]}"
      ! [[ "$rest" =~ $wildcard ]] || return
      if [ "$quiet" = 0 ]; then shown=all; elif [[ "$step" == *p ]]; then matches+=("-$regex" "$lhs"); fi
    else
      return
    fi
  done
  if [ "${#deleted[@]}" -gt 0 ]; then
    _FILTER=(grep -v "${deleted[@]}")
  elif [ "$shown" = all ]; then
    _FILTER=()
  elif [ "${#matches[@]}" -gt 0 ]; then
    _FILTER=(grep "${matches[@]}")
  fi
}

_credential_filter_awk() {
  local i word program='' separator='' have=0 match invert fields
  _FILTER=(:)
  for ((i = _STAGE_AT + 1; i < ${#_STAGE_WORDS[@]}; i++)); do
    word="${_STAGE_WORDS[i]}"
    [ "${_STAGE_OPAQUE[i]}" = 0 ] || return
    case "$have:$word" in
      0:-F) i=$((i + 1)) && separator="${_STAGE_WORDS[i]-}" ;;
      0:-F*) separator="${word#-F}" ;;
      0:-*) return ;;
      0:*) program="$word" have=1 ;;
      *) return ;;
    esac
  done
  _CREDENTIAL_BLOB=0
  # [!][/regex/] [{ print [$N, ...] }], or the pattern `1`.
  local form='^[[:space:]]*(!?)(/[^/\\]+/)?[[:space:]]*(1|\{[[:space:]]*print[[:space:]]*(\$[0-9NF]+([[:space:]]*,?[[:space:]]*\$[0-9NF]+)*)?[[:space:]]*;?[[:space:]]*\})?[[:space:]]*$'
  [[ "$program" =~ $form ]] || return
  invert="${BASH_REMATCH[1]:+v}" match="${BASH_REMATCH[2]}" fields="${BASH_REMATCH[4]}"
  [ -n "$match${BASH_REMATCH[3]}" ] || return
  # shellcheck disable=SC2016 # awk's fields.
  if [ -n "$fields" ] && [[ "$fields" != *'$0'* ]]; then
    # The environment comes after the columns of ps, and `-F=` leaves the
    # name in the first field.
    [ "$_CREDENTIAL_KIND" != ps ] || return
    [[ ! "$separator" == *[=:]* || "$fields" =~ \$([2-9N]|1[0-9]) ]] || return
  fi
  _FILTER=()
  [ -z "$match" ] || _FILTER=(grep "-${invert}Ee" "${match:1:${#match}-2}")
}

# Set _FILTER for the loaded stage. $1 is 1 for the source's own stage, whose
# file operand is already gone.
_credential_stage_filter() {
  local i own="$1"
  _FILTER=(:) _CREDENTIAL_SPLIT=0
  if [ -z "$_STAGE_CMD" ]; then
    # Only a redirection, after a group.
    [ "${#_STAGE_WORDS[@]}" -gt 0 ] || _FILTER=()
    return 0
  fi
  for ((i = _STAGE_AT + 1; i < ${#_STAGE_WORDS[@]}; i++)); do
    [ "${#_STAGE_WORDS[i]}" -le "$_CREDENTIAL_ARGUMENT_MAX" ] || return 0
  done
  case "$_STAGE_CMD" in
    grep | egrep | fgrep | zgrep | rg) _credential_filter_grep ;;
    cut) _credential_filter_cut ;;
    tr) _credential_filter_tr ;;
    head | tail) _credential_filter_ends ;;
    sed) _credential_filter_sed ;;
    awk | gawk | mawk) _credential_filter_awk ;;
    echo | printf | print) _FILTER=() ;;
    strings)
      _FILTER=(tr '\0' '\n') _CREDENTIAL_BLOB=0
      ;;
    xargs)
      # Without a command it echoes; `-0` splits an environment into lines.
      _FILTER=(tr '\0' '\n') _CREDENTIAL_BLOB=0
      ;;
    sort | uniq | diff | comm | tee | fold | column | paste | xxd | od | hexdump) _FILTER=() ;;
    cat | tac | nl | less | more | bat)
      _FILTER=()
      [ "$own" = 0 ] || return 0
      for ((i = _STAGE_AT + 1; i < ${#_STAGE_WORDS[@]}; i++)); do
        # Reading a file instead of the pipe.
        case "${_STAGE_WORDS[i]}" in -*) ;; *) _FILTER=(:) ;; esac
      done
      ;;
  esac
}

# Whether a program that ended with SIGKILL reached the time limit of a filter, one
# second of processor time, by what the programs that this process has waited for
# used. Linux sends SIGKILL at that limit, like a kill from outside, and macOS
# sends SIGXCPU. On a busy machine Linux charges a program for time that others
# used, so it can end after little more than half a second. A filter that is
# killed from outside has mostly used next to nothing. Where nobody can tell, it
# counts as the limit.
_credential_limit_reached() {
  local IFS=' ' usage
  local -a fields
  [[ "${BASH_VERSINFO[5]}" != *darwin* ]] || return 1
  { read -r usage </proc/self/stat; } 2>/dev/null || return 0
  # The name in parentheses can hold anything. After it, fields 13 and 14 are the
  # times of the children, in hundredths of a second.
  # shellcheck disable=SC2206 # Numbers and one letter.
  fields=(${usage##*) })
  [ "$((${fields[13]:-100} + ${fields[14]:-0}))" -ge 25 ]
}

# Whether status $1 of program $2 is an answer. It is none when the program could
# not start or was ended from outside. A pipe closed by its reader (SIGPIPE) and,
# for a filter ($3 is `limited`), its time limit are answers: nothing more comes
# through. SIGXCPU is signal 24 on Linux, Android, and macOS. A program that this
# machine does not have is no failure.
_credential_program_ran() {
  case "$1" in
    141 | 152) ;;
    137) [ "${3-}" = limited ] && _credential_limit_reached ;;
    127) ! command -v "$2" >/dev/null 2>&1 ;;
    *) [ "$1" -lt 126 ] ;;
  esac
}

# Whether the credential survives stages $@, read from standard input. 1 says that
# it did not arrive at the end, 4 that no stage can let it through, whatever comes
# in. Any other failure means that a program did not run, so that nobody knows.
_credential_survives() {
  local -a ran=()
  if [ "$#" -eq 0 ]; then
    LC_ALL=C grep -aqi "$_CREDENTIAL_MARKER"
    ran=("$?")
    # Without a grep nothing is found, as with every check that needs it.
    [ "${ran[0]}" != 127 ] || ! _credential_program_ran 127 grep || return 1
    return "${ran[0]}"
  fi
  local stage="$1" own=0 reader='cat'
  [ "$#" -le "$_CREDENTIAL_STAGES_MAX" ] || return 4
  shift
  if [ "$stage" = own ]; then own=1; else
    _credential_stage_load "$stage"
    _credential_stage_command || :
  fi
  # Nobody sees what goes to /dev/null. A token written to a file is a
  # deliberate step; a whole environment in one is an accident.
  case "$_STAGE_OUT" in
    '') ;;
    /dev/null) return 4 ;;
    *) case "$_CREDENTIAL_KIND" in token | gh-file | gh-status | names) return 4 ;; esac ;;
  esac
  if [ "$own" = 1 ] && [ "$_CREDENTIAL_FILTERS" = 0 ]; then
    _FILTER=()
  else
    _credential_stage_filter "$own"
  fi
  if [ "${#_FILTER[@]}" -eq 0 ]; then
    _credential_survives "$@"
  elif [ "${_FILTER[0]}" = : ]; then
    return 4
  else
    {
      # This side of the pipe is its own process, so the limit ends with it.
      # No limit on memory: Android's programs abort under one, and the
      # arguments are too short to need much.
      ulimit -t 1
      [ "$_CREDENTIAL_SPLIT" = 0 ] || reader='tr'
      if [ "$reader" = tr ]; then tr '\0' '\n'; else cat; fi | LC_ALL=C "${_FILTER[@]}"
      ran=("${PIPESTATUS[@]}")
      _credential_program_ran "${ran[0]}" "$reader" limited && _credential_program_ran "${ran[1]}" "${_FILTER[0]}" limited
    } 2>/dev/null | _credential_survives "$@"
    ran=("${PIPESTATUS[@]}")
    # That nothing arrived is no answer when this filter did not run.
    [ "${ran[1]}" != 1 ] || [ "${ran[0]}" = 0 ] || return 2
    return "${ran[1]}"
  fi
}

_credential_in_time() { [ "$((SECONDS - _CREDENTIAL_START))" -le "$_CREDENTIAL_SECONDS_MAX" ]; }

# Whether there is time and are steps left. If not, _credential_print_block
# finds that out again and refuses.
_credential_step() {
  _CREDENTIAL_STEPS=$((_CREDENTIAL_STEPS + 1))
  [ "$_CREDENTIAL_STEPS" -le "$_CREDENTIAL_STEPS_MAX" ] && _credential_in_time
}

# Scan the command text a stage's shell runs. What the stage or that text
# changes (environment, directory, variables) comes back afterwards.
_credential_scan_nested() {
  local _CREDENTIAL_DROPPED="$_CREDENTIAL_DROPPED" _CREDENTIAL_IN_GH_DIR="$_CREDENTIAL_IN_GH_DIR" _CREDENTIAL_VARS="$_CREDENTIAL_VARS"
  _credential_drop_env "$_STAGE_AT"
  _credential_scan "$1" "$2"
}

# Enter ($1 is `(`) or leave (`)`) a subshell: what it changes ends with it.
_credential_subshell() {
  local n="${#_SUBSHELL_DIR[@]}"
  if [ "$1" = '(' ]; then
    _SUBSHELL_DIR[n]="$_CREDENTIAL_IN_GH_DIR" _SUBSHELL_VARS[n]="$_CREDENTIAL_VARS" _SUBSHELL_DROPPED[n]="$_CREDENTIAL_DROPPED"
  elif [ "$n" -gt 0 ]; then
    n=$((n - 1))
    _CREDENTIAL_IN_GH_DIR="${_SUBSHELL_DIR[n]}" _CREDENTIAL_VARS="${_SUBSHELL_VARS[n]}" _CREDENTIAL_DROPPED="${_SUBSHELL_DROPPED[n]}"
    unset "_SUBSHELL_DIR[n]"
  fi
}

# Find the first pipeline of command text $1 that prints a credential; $2 is
# the text's nesting depth. Leaves the source in _CREDENTIAL_KIND, and sets
# _CREDENTIAL_UNKNOWN when a program that it needs did not run.
_credential_scan() {
  local text="$1" depth="$2" line i j nested complete=0
  local -a ran=() stages=() _SUBSHELL_DIR=() _SUBSHELL_VARS=() _SUBSHELL_DROPPED=()
  _credential_step || return 1
  while IFS= read -r line; do
    [ "$line" != . ] || complete=1
    # Captured output is used, not shown.
    [ "${line:0:1}" = 0 ] || continue
    _credential_in_time || return 1
    # The first field is the flag, not a stage.
    IFS=$'\036' read -r -a stages <<<"$line"
    case "${stages[1]-}" in
      $'w(\037' | $'w)\037')
        _credential_subshell "${stages[1]:1:1}"
        continue
        ;;
    esac
    for ((i = 1; i < ${#stages[@]}; i++)); do
      _credential_stage_load "${stages[i]}"
      if ! _credential_stage_command; then
        # `NAME=value` on its own.
        _credential_drop_env "${#_STAGE_WORDS[@]}"
        continue
      fi
      nested=''
      case "$_STAGE_CMD" in
        cd | pushd | popd)
          _credential_change_dir
          continue
          ;;
        export | declare | typeset | local | readonly) _credential_drop_env "${#_STAGE_WORDS[@]}" ;;
        unset)
          for ((j = _STAGE_AT + 1; j < ${#_STAGE_WORDS[@]}; j++)); do _credential_drop "${_STAGE_WORDS[j]}"; done
          continue
          ;;
        eval) nested="${_STAGE_SCRIPT[*]:_STAGE_AT+1}" ;;
        bash | sh | zsh | dash | ksh)
          ! _shell_script_index "$_STAGE_AT" "${_STAGE_WORDS[@]}" || nested="${_STAGE_SCRIPT[_SHELL_SCRIPT_INDEX]}"
          ;;
      esac
      if [ -n "$nested" ]; then
        [ "$depth" -lt 3 ] && _credential_scan_nested "$nested" "$((depth + 1))" && return 0
        continue
      fi
      _STAGE_FIRST=$((i == 1))
      _credential_stage_source || continue
      _credential_step || return 1
      _CREDENTIAL_BLOB=0
      case "$_CREDENTIAL_KIND" in proc | ps) _CREDENTIAL_BLOB=1 ;; esac
      _credential_samples | _credential_survives own ${stages[@]+"${stages[@]:i+1}"}
      ran=("${PIPESTATUS[@]}")
      case "${ran[1]}" in
        0) return 0 ;;
        1) _credential_program_ran "${ran[0]}" printf || _CREDENTIAL_UNKNOWN=1 ;;
        4) ;;
        *) _CREDENTIAL_UNKNOWN=1 ;;
      esac
    done
  done < <(printf '%s\n' "$text" | LC_ALL=C awk -f "$_AGENTGUARD_LIB_DIR/shell-pipelines.awk" 2>/dev/null)
  # An awk that stopped early looks like one that found nothing.
  [ "$complete" = 1 ] || ! command -v awk >/dev/null 2>&1 || _CREDENTIAL_UNKNOWN=1
  return 1
}

# Block when command text $1 would print a credential.
_credential_print_block() {
  local why instead names
  _CREDENTIAL_IN_GH_DIR=0 _CREDENTIAL_VARS='' _STAGE_FIRST=0 _CREDENTIAL_NAMES='' _CREDENTIAL_DROPPED='' _CREDENTIAL_STEPS=0 _CREDENTIAL_UNKNOWN=0 _CREDENTIAL_START=$SECONDS
  if ! _credential_scan "$1" 0; then
    if [ "$_CREDENTIAL_STEPS" -gt "$_CREDENTIAL_STEPS_MAX" ] || ! _credential_in_time; then
      # Ends the guard: the other checks would only take more time.
      _pre_bash_block_unbounded 'whether it prints a credential could not be found out in time'
    fi
    [ "$_CREDENTIAL_UNKNOWN" = 1 ] || return 0
    # Where Bash has said what failed, _hook_exit refuses with that.
    if [ -n "$_HOOK_STDERR_FILE" ]; then
      while IFS= read -r why; do
        if _hook_stderr_line_is_failed_start "$why"; then
          _HOOK_FAILED_START="${why:0:1024}"
          return
        fi
      done <"$_HOOK_STDERR_FILE"
    fi
    _hook_block 'AgentGuard could not find out whether this command prints a credential, because a program that it needs for that did not run. Try again. If that does not help, check that awk, cat, cut, grep, head, tail, and tr work, and that the machine has memory and processes left.'
    return
  fi
  # shellcheck disable=SC2016 # The examples are literal.
  case "$_CREDENTIAL_KIND" in
    env | names)
      names="${_CREDENTIAL_SOURCE_NAMES% }"
      why="the value of ${names// /, }"
      instead='List names only with `awk '\''BEGIN{for (n in ENVIRON) print n}'\''`, or read one harmless variable with `printenv NAME`.'
      ;;
    proc)
      why="another process's environment, which often holds tokens"
      instead='List names only with `tr '\''\0'\'' '\''\n'\'' </proc/PID/environ | cut -d= -f1`, or pick a harmless variable with `| grep '\''^NAME='\''`.'
      ;;
    ps)
      why="the environment of other processes, which often holds tokens"
      instead='Use `ps` without `e` or `-E`, for example `ps -eo pid,args`.'
      ;;
    tmux)
      why="tmux's environment, which often holds tokens"
      instead='Name one harmless variable (`tmux show-environment NAME`), or list names with `| cut -d= -f1`.'
      ;;
    *)
      why="a GitHub token"
      instead='Pass it on without showing it (`$(gh auth token)` inside the command that needs it, or a pipe), and check a login with `gh auth status`.'
      ;;
  esac
  _hook_block "this command would print $why. Whatever a command prints is kept in transcripts and logs, and a credential seen there has to be replaced. $instead"
}

# Last line: the whole file was read (see _hook_load_module).
_HOOK_CREDENTIAL_PRINT_MODULE_READY=1
