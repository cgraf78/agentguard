# shellcheck shell=bash
# shellcheck disable=SC2016,SC2088,SC2178,SC2128 # Command text is compared as written; names of locals repeat.
# guard-recursive-rm.sh — which folders a recursive `rm` must not remove.
#
# guard-bash.sh sources this file through _hook_load_recursive_rm only for a
# command that has an `rm` with something like a recursive option: Bash parses a
# whole file on every source, and most commands never need this one. Requires
# hook-command-classifier.sh. Sourcing defines functions and constants only.
#
# There is no warning, only a refusal or silence. A warning reaches the agent
# together with the result of the command, when the folder is gone.
#
# The check asks what the command removes when something goes wrong:
#
# 1. The root, the home folder, what is above it, `.` and `..` are never removed.
# 2. "The current folder" ($PWD, `*`) and its repository data (`.git`) are not
#    where the command wanted to be when a `cd` before it failed.
# 3. A path that starts with a variable is another path when that is empty:
#    "$X/home" is /home then.
# 4. Some folders are never removed as a whole (_RR_PROTECTED and the user's own
#    list). What is inside them is free.
#
# It follows variables and `cd` through the command as far as text allows. Every
# command leaves two states, one for when it worked and one for when it failed, and
# what comes next starts from one of them or from both: `cd X && rm -rf *` only
# from the first, `cd X; rm -rf *` from both. The body of a function is followed at
# each call, and that of a loop for two rounds. It is a seat belt for mistakes, not
# a sandbox: it reads no script files, looks at no links, and lets a command pass
# when it cannot tell.

# A value is a text in which these stand for what is only known when the command
# runs: something that may be empty, and something that is not. A variable with
# several possible values holds them all, each with _RR_OR behind it. _RR_START
# stands on both sides of a folder in which the shell is only if no `cd` worked.
_RR_EMPTY=$'\1'
_RR_SOME=$'\2'
_RR_OR=$'\3'
_RR_START=$'\4'

# More values than this for one word are one unknown value.
_RR_MAX_VALUES=256
# Longer words are no paths that anyone wrote by hand.
_RR_MAX_WORD=4096
# Lists of `{a,b}` are written out up to this many words in one command.
_RR_MAX_BRACED=1024
# More folders than this in which the shell can be are not followed.
_RR_MAX_DIRS=16

# Folders that are not removed as a whole, and neither is a folder above one. `~`
# is the home folder and `*` stands for any one name.
_RR_PROTECTED='
/bin /boot /dev /etc /home /lib /lib32 /lib64 /media /mnt /opt /proc /root /run
/sbin /srv /sys /tmp /usr/bin /usr/include /usr/lib /usr/lib64 /usr/libexec
/usr/local/bin /usr/local/lib /usr/local/share /usr/sbin /usr/share
/var/cache /var/lib /var/log /var/spool /var/tmp
/Applications /Library /System /Users /Volumes/* /private/etc /private/tmp /private/var/tmp
~/.aws ~/.cache ~/.cargo ~/.claude/projects ~/.codex/sessions ~/.config ~/.docker ~/.dotfiles ~/.git
~/.gnupg ~/.kube ~/.local/bin ~/.local/lib ~/.local/share ~/.local/state ~/.mozilla
~/.password-store ~/.pi ~/.rustup ~/.ssh ~/.vscode ~/bin
~/Desktop ~/Documents ~/Downloads ~/Library ~/Movies ~/Music ~/Pictures
~/git/*
'

# Variables that a shell always sets, to something.
_RR_SHELL_SETS=' _ BASHPID BASH_VERSION EPOCHREALTIME EPOCHSECONDS EUID HOSTNAME HOSTTYPE LINENO MACHTYPE OSTYPE PPID RANDOM SECONDS SHLVL UID '

# Results of functions that not every way through them sets.
_RR_NONE=''
_RR_FALLIBLE=''
_RR_FAILED=''
_RR_NAME=''

# --- Text helpers ---

# Store absolute path $2 without `.`, `..` and double slashes in the variable
# named by $1, by its text alone.
_rr_normalize() {
  local _rrn_rest="$2/" _rrn_part _rrn_out=''
  [ "${#_rrn_rest}" -le "$_RR_MAX_WORD" ] || {
    printf -v "$1" '%s' "$2"
    return 0
  }
  while [ -n "$_rrn_rest" ]; do
    _rrn_part="${_rrn_rest%%/*}"
    _rrn_rest="${_rrn_rest#*/}"
    case "$_rrn_part" in
      '' | .) ;;
      ..) _rrn_out="${_rrn_out%/*}" ;;
      *) _rrn_out+="/$_rrn_part" ;;
    esac
  done
  printf -v "$1" '%s' "${_rrn_out:-/}"
}

# Set _RR_CLOSE to the index of the bracket that closes the one at index $2 of
# $1, or to the length of $1. $3 and $4 are the brackets.
_rr_close() {
  local text="$1" at="$2" open="$3" close="$4" depth=0 skip rest
  rest="${text:at}"
  while [[ "$rest" == *["$open$close"]* ]]; do
    skip="${rest%%["$open$close"]*}"
    at=$((at + ${#skip}))
    if [ "${text:at:1}" = "$open" ]; then
      depth=$((depth + 1))
    else
      depth=$((depth - 1))
      if [ "$depth" -eq 0 ]; then
        _RR_CLOSE="$at"
        return 0
      fi
    fi
    at=$((at + 1))
    rest="${text:at}"
  done
  _RR_CLOSE="${#text}"
}

# Set _RR_BRACED to the words that `{a,b}` makes of word $1.
_rr_braces() {
  local word before inside after part
  local -a queue=("$1")
  local re='^(.*)\{([^{}]*,[^{}]*)\}(.*)$'
  _RR_BRACED=()
  if [[ "$1" != *'{'*,*'}'* ]] || [ "${#1}" -gt 512 ]; then
    _RR_BRACED=("$1")
    return 0
  fi
  while [ "${#queue[@]}" -gt 0 ]; do
    word="${queue[0]}"
    queue=("${queue[@]:1}")
    if [[ "$word" =~ $re ]] && [[ "${BASH_REMATCH[1]}" != *'$' ]] &&
      [ $((${#queue[@]} + ${#_RR_BRACED[@]})) -lt "$_RR_MAX_VALUES" ]; then
      before="${BASH_REMATCH[1]}"
      inside="${BASH_REMATCH[2]},"
      after="${BASH_REMATCH[3]}"
      while [ -n "$inside" ]; do
        part="${inside%%,*}"
        inside="${inside#*,}"
        queue+=("$before$part$after")
      done
    else
      _RR_BRACED+=("$word")
    fi
  done
}

# --- States ---

# Everything below works on the state that _recursive_rm_check keeps in its own
# local variables, all named rr_*.
#
# rr_state is what is known at one point of the command. It is one text, so that a
# copy is an assignment: a line with the folders in which the shell can be, then a
# line `NAME=...` for each variable that the command set. An empty text is the
# state of a place that is never reached, such as what follows `exit`.

# Store the joined values of variable $1 in _RR_KNOWN; fail if it was not set.
_rr_known() {
  [[ "$rr_state" == *$'\n'"$1="* ]] || return 1
  if [ "${#rr_state}" -gt 300 ]; then
    # Taking the front off a long text one position after the other is slow.
    local IFS=$'\n' line
    for line in $rr_state; do
      [[ "$line" == "$1="* ]] || continue
      _RR_KNOWN="${line#*=}"
      return 0
    done
  fi
  _RR_KNOWN="${rr_state#*$'\n'"$1="}"
  _RR_KNOWN="${_RR_KNOWN%%$'\n'*}"
}

# Give variable $1 the joined values $2. Its line goes to the end: _rr_join is
# quick when two states differ only there.
_rr_put() {
  _rr_drop "$1"
  rr_state+="$1=$2"$'\n'
}

# Remember the values $2... of variable $1.
_rr_set() {
  local name="$1" joined
  shift
  # A long chain of assignments is quick when only those count that are used.
  case "$name" in
    HOME | PWD | OLDPWD | [0-9@] | -e | +*) ;;
    *) [[ "$rr_all" == *\$"$name"* || "$rr_all" == *\$\{"$name"* ]] || return 0 ;;
  esac
  [ "$#" -le "$_RR_MAX_VALUES" ] || set -- "$_RR_SOME"
  printf -v joined "%s$_RR_OR" "${@//$'\n'/ }"
  _rr_forget_made "$name"
  _rr_put "$name" "$joined"
}

# Forget variable $1 as if it was never set.
_rr_drop() {
  [[ "$rr_state" == *$'\n'"$1="* ]] || return 0
  local IFS=$'\n' line rest=''
  for line in $rr_state; do
    [[ "$line" == "$1="* ]] || rest+="$line"$'\n'
  done
  rr_state="$rest"
}

# Besides variables a state holds facts, as variables with names that no variable
# can have: `-e` (`set -e` counts) and `+FOLDER` (the command made that folder). A
# fact is true when its only value is 1, so one that is true on one way only is
# lost where two ways join.
_rr_note() {
  [[ "$1" == *=* ]] || _rr_put "$1" "1$_RR_OR"
}

# Whether fact $1 is true in state $2, or in rr_state.
_rr_holds() {
  [[ "${2-$rr_state}" == *$'\n'"$1=1$_RR_OR"$'\n'* ]]
}

# Forget the folders whose name holds variable $1, which changes.
_rr_forget_made() {
  local rest line
  [[ "$rr_state" == *$'\n+'*"\$$1"* ]] || return 0
  rest="${rr_state#*$'\n'}"
  rr_state="${rr_state%%$'\n'*}"$'\n'
  while [ -n "$rest" ]; do
    line="${rest%%$'\n'*}"
    rest="${rest#*$'\n'}"
    [[ "$line" == +*"\$$1"* ]] || rr_state+="$line"$'\n'
  done
}

# Split joined values $1 into _RR_PARTS.
_rr_split_values() {
  local joined="$1"
  _RR_PARTS=()
  while [ -n "$joined" ]; do
    _RR_PARTS+=("${joined%%"$_RR_OR"*}")
    joined="${joined#*"$_RR_OR"}"
  done
}

# Set _RR_UNION to the joined values $1 and those of $2 that are new.
_rr_union() {
  local part count
  _RR_UNION="$1"
  # Mostly one of them has all of the other.
  case "$1" in "$2"*) return 0 ;; esac
  case "$2" in
    "$1"*)
      _RR_UNION="$2"
      return 0
      ;;
  esac
  _rr_split_values "$2"
  for part in "${_RR_PARTS[@]}"; do
    [[ "$_RR_OR$_RR_UNION" == *"$_RR_OR$part$_RR_OR"* ]] || _RR_UNION+="$part$_RR_OR"
  done
  count="${_RR_UNION//[!"$_RR_OR"]/}"
  [ "${#count}" -le 64 ] || _RR_UNION="$_RR_SOME$_RR_OR"
}

# Set _RR_JOINED to what is known when either state $1 or state $2 is true.
_rr_join() {
  local mine other line name left right rest low high middle rr_state=''
  if [ -z "$1" ] || [ "$1" = "$2" ]; then
    _RR_JOINED="$2"
    return 0
  elif [ -z "$2" ]; then
    _RR_JOINED="$1"
    return 0
  fi
  _rr_union "${1%%$'\n'*}" "${2%%$'\n'*}"
  mine="$_RR_UNION"$'\n'
  left="${1#*$'\n'}"
  right="${2#*$'\n'}"
  if [ "$left" = "$right" ]; then
    _RR_JOINED="$mine$left"
    return 0
  fi
  # What both begin with is most of it when a command sets many variables.
  low=0
  high="${#left}"
  [ "$high" -le "${#right}" ] || high="${#right}"
  while [ "$low" -lt "$high" ]; do
    middle=$(((low + high + 1) / 2))
    if [ "${left:0:middle}" = "${right:0:middle}" ]; then low="$middle"; else high=$((middle - 1)); fi
  done
  line="${left:0:low}"
  rest="${line##*$'\n'}"
  low=$((low - ${#rest}))
  mine+="${left:0:low}"
  rest="${left:low}${right:low}"
  while [ -n "$rest" ]; do
    line="${rest%%$'\n'*}"
    rest="${rest#*$'\n'}"
    name="${line%%=*}"
    [[ "$mine" != *$'\n'"$name="* ]] || continue
    rr_state="$1"
    _rr_known "$name" || _rr_default "$name"
    line="$_RR_KNOWN"
    rr_state="$2"
    _rr_known "$name" || _rr_default "$name"
    other="$_RR_KNOWN"
    _rr_union "$line" "$other"
    mine+="$name=$_RR_UNION"$'\n'
  done
  _RR_JOINED="$mine"
}

# --- Values ---

# Set _RR_KNOWN to the joined values of variable $1, which the command did not set
# before this place.
_rr_default() {
  local value=''
  case "$1" in
    HOME) value="$rr_home" ;;
    OLDPWD) value="$_RR_SOME" ;;
    USER | LOGNAME) value="${USER:-$_RR_SOME}" ;;
    TMPDIR | XDG_CACHE_HOME | XDG_CONFIG_HOME | XDG_DATA_HOME | XDG_STATE_HOME | XDG_RUNTIME_DIR)
      value="${!1:-$_RR_EMPTY}"
      ;;
    -e | +*) ;;
    [0-9]*) value="${rr_loose:+$_RR_SOME}" && value="${value:-$_RR_EMPTY}" ;;
    @)
      _RR_KNOWN=''
      return 0
      ;;
    *)
      # Only what is exported is there for the command, too; a variable of the
      # guard itself with that name is not.
      if [ -n "$rr_loose" ] || [[ "$_RR_SHELL_SETS" == *" $1 "* ]] ||
        { [ -n "${!1:-}" ] && _rr_is_exported "$1"; }; then
        value="$_RR_SOME"
      else
        value="$_RR_EMPTY"
      fi
      ;;
  esac
  _RR_KNOWN="${value//$'\n'/ }$_RR_OR"
}

# Whether variable $1 is exported.
_rr_is_exported() {
  if [ $((BASH_VERSINFO[0] * 100 + BASH_VERSINFO[1])) -ge 404 ]; then
    [[ "${!1@a}" == *x* ]]
  else
    [[ "$(declare -p "$1" 2>/dev/null)" =~ ^declare\ -[A-Za-z]*x ]]
  fi
}

# Set _RR_PARTS to the folders in which the shell can be.
_rr_dirs() {
  _rr_split_values "${rr_state%%$'\n'*}"
  [ "${#_RR_PARTS[@]}" -gt 0 ] || _RR_PARTS=("$_RR_SOME")
}

# Set _RR_PARTS to the possible values of variable $1. _RR_NONE is set when it is an
# array or `$@` without elements.
_rr_value() {
  _RR_NONE=''
  if [ "$1" = PWD ] && ! _rr_known PWD; then
    _rr_dirs
    return 0
  fi
  _rr_known "$1" || _rr_default "$1"
  _rr_split_values "$_RR_KNOWN"
  if [ "${#_RR_PARTS[@]}" -eq 0 ]; then
    _RR_NONE=1
    _RR_PARTS=("$_RR_EMPTY")
  fi
}

# Set _RR_PARTS to what command substitution $1 can print. _RR_FALLIBLE is set when
# it prints something if it works, and nothing if it fails.
_rr_substitution() {
  local inner="$1" word state
  local -a names=()
  local made='^([A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*[[:space:]]+)*(/[^[:space:]]*/)?mktemp([[:space:]]|$)'
  local chain='^cd[[:space:]]+((--|-[LP])[[:space:]]+)?(.*[^[:space:]])[[:space:]]*&&[[:space:]]*pwd([[:space:]]+-[LP])?$'
  local quiet='^(.*[^0-9])[0-9]?>[[:space:]]*(/dev/null|&[0-9])(.*)$'
  _RR_FALLIBLE=''
  while [[ "$inner" =~ $quiet ]]; do inner="${BASH_REMATCH[1]}${BASH_REMATCH[3]}"; done
  _trim_hook_fragment "$inner" inner
  _RR_PARTS=("$_RR_SOME")
  if [[ "$inner" =~ $made && "${inner//||/}" != *'|'* ]]; then
    # It prints a name or fails, and a command that goes on without its scratch
    # folder is rare enough.
    return 0
  elif [[ "$inner" =~ $chain ]]; then
    word="${BASH_REMATCH[3]}"
    if [ -n "$rr_state" ]; then
      state="$rr_state"
      _rr_cd "$word"
      _rr_dirs
      rr_state="$state"
    fi
    _RR_FALLIBLE=1
    return 0
  fi
  word="${inner%%[[:space:]]*}"
  _word_after_last "$word" / word
  case "$inner" in
    pwd | 'pwd -P' | 'pwd -L' | 'realpath .' | 'readlink -f .') _rr_value PWD ;;
    'git rev-parse --show-toplevel')
      # The root of a repository is close enough: all of it, or something in it.
      _rr_value PWD
      _RR_FALLIBLE=1
      ;;
    'git rev-parse --git-dir' | 'git rev-parse --absolute-git-dir' | 'git rev-parse --git-common-dir')
      _rr_value PWD
      _RR_PARTS=("${_RR_PARTS[@]/%//.git}")
      _RR_FALLIBLE=1
      ;;
    *[\|\;\&]*) _RR_PARTS=("$_RR_EMPTY") ;;
    'ls -d '*)
      # `for r in $(ls -d ~/git/*)`
      read -r -a names <<<"${inner#ls -d }"
      _rr_expand_all ${names[@]+"${names[@]}"}
      _RR_PARTS=("${_RR_VALUES[@]:-$_RR_EMPTY}")
      _RR_FALLIBLE=1
      ;;
    *)
      case "$word" in
        dirname)
          case "$inner" in
            'dirname $0' | 'dirname ${BASH_SOURCE'*) _RR_PARTS=(.) ;;
            *)
              word="${inner#dirname }"
              _rr_expand "${word#-- }"
              _RR_PARTS=()
              _RR_FALLIBLE=''
              # Without quotes nothing is left of an empty variable, and `dirname`
              # without an operand prints nothing. The quotes are gone here: a variable
              # that had none stands like this in the command, and a substitution can
              # have some inside.
              if [[ "$rr_all" == *"dirname $word"* ]] ||
                [[ "$word" == *[\(\`]* && "$rr_all" =~ dirname[[:space:]]+(--[[:space:]]+)?(\$\(|\`) ]]; then
                quiet=''
              fi
              for word in "${_RR_VALUES[@]//"$_RR_START"/}"; do
                case "$quiet$word" in '' | "$_RR_EMPTY") _RR_FALLIBLE=1 ;; esac
                _rr_parent "$word"
                _RR_PARTS+=("$_RR_PARENT")
              done
              ;;
          esac
          ;;
        hostname | nproc | uname | uuidgen | whoami) ;;
        date | id) [[ "$inner" != *[[:space:]][!+-]* && "$inner" != *[[:space:]]-*[dfr]* ]] || _RR_PARTS=("$_RR_EMPTY") ;;
        readlink | realpath)
          case "$inner" in
            *'$0'* | *'${0}'* | *BASH_SOURCE*) ;;
            *' ..') _RR_PARTS=(..) ;;
            *) _RR_FALLIBLE=1 ;;
          esac
          ;;
        git)
          if [[ "$inner" == 'git rev-parse '* ]]; then _RR_FALLIBLE=1; else _RR_PARTS=("$_RR_EMPTY"); fi
          ;;
        *) _RR_PARTS=("$_RR_EMPTY") ;;
      esac
      ;;
  esac
}

# Set _RR_PARENT to what `dirname` prints for path $1. For a variable that may be
# empty that is `.` or some folder: `.` with _RR_EMPTY behind it.
_rr_parent() {
  local path_text="$1" last
  while [[ "$path_text" == ?*/ ]]; do path_text="${path_text%/}"; done
  last="${path_text##*/}"
  case "$path_text" in
    / | "$_RR_SOME") _RR_PARENT="$path_text" ;;
    */*)
      _RR_PARENT="${path_text%/*}"
      if [[ "$last$_RR_PARENT" == *"$_RR_SOME"* || "$last" == *"$_RR_EMPTY"* ]]; then
        _RR_PARENT="$_RR_SOME"
      elif [[ "$_RR_PARENT" != */* && "$_RR_PARENT" == *"$_RR_EMPTY"* ]]; then
        # Of `$X/z`: X, or the root.
        _RR_PARENT+=/
      fi
      _RR_PARENT="${_RR_PARENT:-/}"
      ;;
    *"$_RR_SOME"*) _RR_PARENT="$_RR_SOME" ;;
    *"$_RR_EMPTY"*) _RR_PARENT=".$_RR_EMPTY" ;;
    *) _RR_PARENT=. ;;
  esac
}

# Set _RR_PARTS to the possible values of `${$1}`; $2 is the depth.
_rr_parameter() {
  local inner="$1" depth="$2" name op part word before last unset=''
  local -a parts=() found=()
  # In a variable: `$!` would be expanded in the test itself.
  local form='^([A-Za-z_][A-Za-z0-9_]*|[0-9]+|[@*#?$!-])(.*)$'
  if [[ ! "$inner" =~ $form ]]; then
    # `${!name}` and what else there is.
    _RR_PARTS=("$_RR_EMPTY")
    return 0
  fi
  name="${BASH_REMATCH[1]}"
  op="${BASH_REMATCH[2]}"
  case "$name" in
    '#')
      _RR_PARTS=("$_RR_SOME")
      return 0
      ;;
    [A-Za-z0-9_@*]*)
      name="${name/\*/@}"
      _rr_known "$name" || unset=1
      _rr_value "$name"
      parts=("${_RR_PARTS[@]}")
      ;;
    *) parts=("$_RR_SOME") ;;
  esac
  # An element of an array.
  if [[ "$op" =~ ^\[[^]]*\](.*)$ ]]; then op="${BASH_REMATCH[1]}"; fi
  case "$op" in
    '')
      _RR_PARTS=("${parts[@]}")
      ;;
    ':?'* | '?'*)
      # Without the colon only a variable that was never set stops the command.
      for part in "${parts[@]}"; do
        case "$unset$op" in
          1* | :*) case "$part" in '' | "$_RR_EMPTY") part="$_RR_SOME" ;; esac ;;
        esac
        found+=("$part")
      done
      _RR_PARTS=("${found[@]}")
      ;;
    [-=]* | ':-'* | ':='*)
      word="${op#:}"
      _rr_expand "${word:1}" $((depth + 1))
      for part in "${parts[@]}"; do
        case "$unset$op:$part" in
          1*":$_RR_EMPTY" | :*":$_RR_EMPTY") found+=("$_RR_SOME" "${_RR_VALUES[@]}") ;;
          1*: | :*:) found+=("${_RR_VALUES[@]}") ;;
          *) found+=("$part") ;;
        esac
      done
      _RR_PARTS=("${found[@]}")
      ;;
    '+'* | ':+'*)
      word="${op#:}"
      _rr_expand "${word:1}" $((depth + 1))
      _RR_PARTS=('' "${_RR_VALUES[@]}")
      ;;
    [%#]*)
      # A pattern taken off a value that is known.
      word="${op#[%#]}"
      word="${word#[%#]}"
      for part in "${parts[@]}"; do
        if [[ "$word" == *[\$\`]* ]]; then
          [ "$part" = "$_RR_EMPTY" ] || part="$_RR_SOME"
        elif [[ "$part" != *["$_RR_SOME$_RR_EMPTY"]* ]]; then
          part="${part//"$_RR_START"/}"
          before="$part"
          # shellcheck disable=SC2295 # A pattern on purpose.
          case "$op" in
            '%%'*) part="${part%%$word}" ;;
            '%'*) part="${part%$word}" ;;
            '##'*) part="${part##$word}" ;;
            *) part="${part#$word}" ;;
          esac
          # `${z%.zip}` of `*.zip` is the name of each archive, not everything.
          # Where only a slash or the folder in front goes, all names stay.
          last="${part##*/}"
          if [ "$part" != "$before" ] && [[ "$word" != */* && "$last" == *'*'* ]] && _rr_is_everything "$last"; then
            part="${part%"$last"}$_RR_SOME"
          fi
        elif [ "$op" != %/ ] && [ "$part" != "$_RR_EMPTY" ]; then
          part="$_RR_SOME"
        fi
        found+=("$part")
      done
      _RR_PARTS=("${found[@]}")
      ;;
    *)
      # Some other change of the value: it can be anything, also nothing.
      _RR_PARTS=("$_RR_SOME")
      for part in "${parts[@]}"; do
        [ "$part" != "$_RR_EMPTY" ] || _RR_PARTS=("$_RR_EMPTY")
      done
      ;;
  esac
}

# Set _RR_VALUES to the texts that word $1, whose quotes are gone, can stand for.
_rr_expand() {
  local text="$1" depth="${2:-0}" head inner value part
  _RR_NONE=''
  local -a values=('') next=()
  if [ "$depth" -gt 4 ] || [ "${#text}" -gt "$_RR_MAX_WORD" ]; then
    _RR_VALUES=("$_RR_SOME")
    return 0
  fi
  case "$text" in
    '~' | '~/'*)
      _rr_value HOME
      values=("${_RR_PARTS[@]}")
      text="${text:1}"
      ;;
    '~+' | '~+/'*)
      _rr_value PWD
      values=("${_RR_PARTS[@]}")
      text="${text:2}"
      ;;
    '~-' | '~-/'*)
      _rr_value OLDPWD
      values=("${_RR_PARTS[@]}")
      text="${text:2}"
      ;;
    '~'[A-Za-z_]*)
      # Another user's home folder is next to this one.
      values=("${rr_home%/*}/")
      text="${text:1}"
      case "$text" in root | root/*) values=(/) ;; esac
      ;;
  esac
  while [[ "$text" == *[\$\`]* ]]; do
    _agentguard_deadline_ok || break
    head="${text%%[\$\`]*}"
    text="${text:${#head}}"
    case "$text" in
      '$(('*)
        _rr_close "$text" 1 '(' ')'
        _RR_PARTS=("$_RR_SOME")
        text="${text:_RR_CLOSE+1}"
        ;;
      '$('*)
        _rr_close "$text" 1 '(' ')'
        inner="${text:2:_RR_CLOSE-2}"
        text="${text:_RR_CLOSE+1}"
        _rr_substitution "$inner"
        [ -z "$_RR_FALLIBLE" ] || _RR_PARTS+=("$_RR_EMPTY")
        ;;
      '`'*)
        text="${text:1}"
        inner="${text%%\`*}"
        text="${text:${#inner}+1}"
        _rr_substitution "$inner"
        [ -z "$_RR_FALLIBLE" ] || _RR_PARTS+=("$_RR_EMPTY")
        ;;
      '${'*)
        _rr_close "$text" 1 '{' '}'
        inner="${text:2:_RR_CLOSE-2}"
        text="${text:_RR_CLOSE+1}"
        _rr_parameter "$inner" "$depth"
        ;;
      '$'[A-Za-z_]*)
        [[ "$text" =~ ^.([A-Za-z_][A-Za-z0-9_]*) ]]
        text="${text:${#BASH_REMATCH[0]}}"
        _rr_value "${BASH_REMATCH[1]}"
        ;;
      '$'[0-9]*)
        _rr_value "${text:1:1}"
        text="${text:2}"
        ;;
      '$'[@*]*)
        _rr_value @
        text="${text:2}"
        ;;
      '$'[\$!?#-]*)
        _RR_PARTS=("$_RR_SOME")
        text="${text:2}"
        ;;
      *)
        _RR_PARTS=("${text:0:1}")
        text="${text:1}"
        ;;
    esac
    if { [ "${#values[@]}" -gt 1 ] && [ $((${#values[@]} * ${#_RR_PARTS[@]})) -gt 32 ]; } || [ "${#values[0]}" -gt "$_RR_MAX_WORD" ]; then
      _RR_VALUES=("$_RR_SOME")
      return 0
    fi
    next=()
    for value in "${values[@]}"; do
      for part in "${_RR_PARTS[@]}"; do
        # The mark says something about the start of a path only.
        [ -z "$value$head" ] || part="${part//"$_RR_START"/}"
        next+=("$value$head$part")
      done
    done
    values=("${next[@]}")
  done
  _RR_VALUES=()
  for value in "${values[@]}"; do _RR_VALUES+=("$value$text"); done
}

# Take over assignment word $1 (`X=...`, `X+=...`); fail when it is none. The state
# for when it failed is in _RR_FAILED then.
_rr_assign() {
  local name value plus before part whole=''
  local -a both=() items=()
  [[ "$1" =~ ^([A-Za-z_][A-Za-z0-9_]*)(\[[^]]*\])?(\+?)= ]] || return 1
  name="${BASH_REMATCH[1]}"
  plus="${BASH_REMATCH[3]}"
  value="${1:${#BASH_REMATCH[0]}}"
  # Another element of the same array.
  [ -z "${BASH_REMATCH[2]}" ] || whole=1
  _RR_FALLIBLE=''
  case "$value" in
    '('*)
      # An array holds one value per word.
      whole=1
      value="${value:1}"
      read -r -a items <<<"${value%')'}"
      _RR_VALUES=()
      for part in ${items[@]+"${items[@]}"}; do
        [[ ! "$part" =~ ^\[[^]]*\]=(.*)$ ]] || part="${BASH_REMATCH[1]}"
        both+=("$part")
      done
      _rr_expand_all ${both[@]+"${both[@]}"}
      both=()
      ;;
    '$('*')')
      _rr_close "$value" 1 '(' ')'
      if [ "$_RR_CLOSE" -eq $((${#value} - 1)) ]; then
        _rr_substitution "${value:2:_RR_CLOSE-2}"
        _RR_VALUES=("${_RR_PARTS[@]}")
      else
        _rr_expand "$value"
        _RR_FALLIBLE=''
      fi
      ;;
    *)
      _rr_expand "$value"
      _RR_FALLIBLE=''
      ;;
  esac
  if [ -n "$plus$whole" ] && { [ -n "$plus" ] || [[ "$1" == *\]=* ]]; }; then
    both=(${_RR_VALUES[@]+"${_RR_VALUES[@]}"})
    _rr_value "$name"
    if [ -n "$whole" ]; then
      _RR_VALUES=(${both[@]+"${both[@]}"})
      [ -n "$_RR_NONE" ] || _RR_VALUES+=("${_RR_PARTS[@]}")
    elif [ $((${#both[@]} * ${#_RR_PARTS[@]})) -gt 32 ] || [ "${#_RR_PARTS[0]}" -gt "$_RR_MAX_WORD" ]; then
      _RR_VALUES=("$_RR_SOME")
    else
      _RR_VALUES=()
      for before in "${_RR_PARTS[@]}"; do
        for part in "${both[@]}"; do _RR_VALUES+=("$before$part"); done
      done
    fi
  fi
  _RR_FAILED="$rr_state"
  if [ "${#_RR_VALUES[@]}" -eq 0 ]; then
    # An array without elements.
    _rr_put "$name" ''
  else
    _rr_set "$name" "${_RR_VALUES[@]}"
  fi
  [[ "$value" != '$('*mktemp* || "${_RR_VALUES[*]}" != "$_RR_SOME" ]] || _rr_note "+\$$name"
  if [ -n "$_RR_FALLIBLE" ]; then
    before="$rr_state"
    rr_state="$_RR_FAILED"
    _rr_set "$name" "$_RR_EMPTY"
    _RR_FAILED="$rr_state"
    rr_state="$before"
  else
    _RR_FAILED="$rr_state"
  fi
}

# Set _RR_VALUES to the values of all the words $@.
_rr_expand_all() {
  local word one
  local -a all=()
  for word in "$@"; do
    _agentguard_deadline_ok || break
    _rr_braces "$word"
    for one in "${_RR_BRACED[@]}"; do
      _rr_expand "$one"
      all+=("${_RR_VALUES[@]}")
    done
    [ "${#all[@]}" -le "$_RR_MAX_VALUES" ] || break
  done
  _RR_VALUES=(${all[@]+"${all[@]}"})
}

# From here on variable $1 is not empty.
_rr_not_empty() {
  local part
  local -a found=()
  _rr_value "$1"
  for part in "${_RR_PARTS[@]}"; do
    case "$part" in '' | "$_RR_EMPTY") part="$_RR_SOME" ;; esac
    found+=("$part")
  done
  _rr_set "$1" "${found[@]}"
}

# --- Folders ---

# Whether path $1 is in a place for scratch folders. A place that holds the home
# folder is none: some test and container homes are below /tmp.
_rr_is_scratch() {
  local root
  for root in /tmp /var/tmp /dev/shm /private/tmp /private/var/tmp /var/folders /private/var/folders \
    "${TMPDIR:-}" "$rr_home/.cache" "${XDG_CACHE_HOME:-}"; do
    while [[ "$root" == */ ]]; do root="${root%/}"; done
    [ -n "$root" ] || continue
    [[ "$1" == "$root"/?* && "$rr_home/" != "$root"/* ]] && return 0
  done
  return 1
}

# Read the protected folders, once per command: all of them into rr_protected, one
# per line, and those with a wildcard into rr_wild. The user's file can only add
# to the list. Its first 16384 characters count.
_rr_load_protected() {
  [ -z "$rr_protected" ] || return 0
  local entry content='' base="$rr_home/.config"
  # One by one: how a replacement in `${X//a/b}` is quoted differs between versions
  # of Bash. Wildcards are not expanded here (_recursive_rm_check).
  rr_protected=$'\n'
  for entry in $_RR_PROTECTED; do
    case "$entry" in '~/'*) entry="${rr_home%/}/${entry:2}" ;; esac
    rr_protected+="$entry"$'\n'
  done
  rr_wild=('/Volumes/*' "${rr_home%/}/git/*")
  case "${XDG_CONFIG_HOME:-}" in /*) base="${XDG_CONFIG_HOME%/}" ;; esac
  [ -f "$base/agentguard/protected-folders" ] && [ -r "$base/agentguard/protected-folders" ] || return 0
  IFS= read -r -d '' -n 16384 content <"$base/agentguard/protected-folders" || :
  while IFS= read -r entry || [ -n "$entry" ]; do
    _trim_hook_fragment "$entry" entry
    case "$entry" in
      '~/'*) entry="$rr_home/${entry:2}" ;;
      '$HOME/'*) entry="$rr_home/${entry:6}" ;;
      /*) ;;
      *) continue ;;
    esac
    _rr_normalize entry "$entry"
    rr_protected+="$entry"$'\n'
    [[ "$entry" != *[*?[]* ]] || rr_wild+=("$entry")
  done <<<"$content"
}

# Whether $1, a path without `.` and `..`, is a protected folder or above one.
# Wildcards in it count for the folders they match, and _RR_SOME for any name.
_rr_is_protected() {
  local entry above parts
  local -a entries=()
  _rr_load_protected
  [[ "$rr_protected" == *$'\n'"$1"[/$'\n']* ]] && return 0
  entries=("${rr_wild[@]}")
  if [[ "$1" == *[*?[]* ]]; then mapfile -t entries <<<"$rr_protected"; fi
  parts="${1//[!\/]/}"
  for entry in "${entries[@]}"; do
    # Compare folders of the same depth.
    while above="${entry//[!\/]/}" && [ "${#above}" -gt "${#parts}" ]; do entry="${entry%/*}"; done
    [ "${#above}" -eq "${#parts}" ] || continue
    # shellcheck disable=SC2053 # Both sides can hold wildcards on purpose.
    if [[ "$1" == $entry ]]; then
      # A name that a wildcard covers counts when there is such a folder, and not
      # for a linked Git worktree, which is as good as scratch.
      [[ "$1" == *["$_RR_SOME*?["]* ]] || { [ -d "$1" ] && [ ! -f "$1/.git" ]; } || continue
      return 0
    fi
    # shellcheck disable=SC2053 # As above.
    if [[ "$1" != *"$_RR_SOME"* && "$entry" == $1 ]]; then return 0; fi
  done
  return 1
}

# Whether path $1 is the data of a repository: the only copy of what was not
# pushed. A linked worktree has a file of that name.
_rr_is_repository_data() {
  local name last="${1##*/}" above="${1%/*}"
  case "$last" in
    .git | .sl | .hg | .jj)
      if [[ "$above" == *["$_RR_SOME*?["]* ]]; then
        # Of every repository there.
        _rr_is_protected "$above"
        return
      fi
      ;;
  esac
  ! _rr_is_scratch "$1" || return 1
  for name in .git .sl .hg .jj; do
    # shellcheck disable=SC2053 # The name can hold a wildcard on purpose.
    if [[ "$name" == $last ]] && [ -d "$above/$name" ]; then return 0; fi
  done
  return 1
}

# Whether $1, a path from the current folder, means everything in it: `*`, `./*/`,
# `.//` and the like.
_rr_is_everything() {
  local text="${1//\//}"
  [ -n "$text$1" ] && [[ "$text" != *[!].^\!*?[]* ]]
}

# Refuse with text $1, unless something was refused before.
_rr_refuse() {
  [ -n "$_RECURSIVE_RM_REFUSAL" ] || _RECURSIVE_RM_REFUSAL="$1"
}

# Path $1 as it is shown: one line, not too long.
_rr_show() {
  _RR_SHOWN="${1//[[:cntrl:]]/?}"
  [ "${#_RR_SHOWN}" -le 200 ] || _RR_SHOWN="${_RR_SHOWN:0:200}..."
}

_RR_NEVER='rm -rf on / ~ $HOME . or .. is never allowed (nor is rm -r). Name the folders inside it that should go.'

# Judge the removal of path $1, a text without marks. $2 is the word it comes
# from and $3 says how it came about: `plain`, `empty` (a variable was taken as
# empty) or `failed` (a `cd` did not work). $4 is `whole` when it means all of a
# current folder. A path with _RR_SOME in it counts only when it is `plain`.
_rr_judge_path() {
  local spelled="$1" word="$2" how="$3" whole="${4:-}" target contents='' last
  _rr_normalize target "$spelled"
  # `/x/*` takes all of /x.
  last="${target##*/}"
  if [[ "$last" == *'*'* ]] && _rr_is_everything "$last"; then
    contents=1
    target="${target%/*}"
    target="${target:-/}"
  fi
  _rr_show "${target//"$_RR_SOME"/*}"
  if [ "$target" = / ] || [[ "$rr_home/" == "$target"/* ]]; then
    case "$how" in
      plain) _rr_refuse "$_RR_NEVER" ;;
    esac
  elif _rr_is_repository_data "$target"; then
    [ "$how" != plain ] ||
      _rr_refuse "a recursive rm of $_RR_SHOWN is not allowed: it holds the history of the repository, also what was never pushed. If it must go, move it away: mv \"$_RR_SHOWN\" \"\$(mktemp -d)\"."
  elif [ -n "$rr_comment" ] || ! _rr_is_protected "$target"; then
    if [ "$how" != failed ] || [ -z "$whole" ] || _rr_is_scratch "$target"; then return 0; fi
  elif [ "$how" = plain ]; then
    # Emptying a place for scratch files is fine when that is what it says.
    if [ -n "$contents" ] && _rr_is_scratch "$target/x"; then return 0; fi
    _rr_refuse "a recursive rm of all of $_RR_SHOWN is not allowed: it is a protected folder. Name the folders inside it that should go."
  fi
  local shown="$_RR_SHOWN"
  [ -z "$contents" ] || shown="everything in $shown"
  case "$how" in
    empty)
      _rr_show "$word"
      _rr_refuse "if the variable in $_RR_SHOWN, or one that it was set from, is empty, this rm removes $shown. Write \${NAME:?} for \$NAME there, so that the command stops instead."
      ;;
    failed)
      _rr_refuse "this rm removes $shown when it runs in the folder where the command started, for example after a cd that failed. Write the full path, or cd DIR && rm ... in one chain (with \${NAME:?} for a variable in DIR)."
      ;;
  esac
  return 0
}

# Judge operand $1 of a recursive `rm`.
_rr_judge_word() {
  local word="$1" value rest seen index
  local -a values=()
  # A wildcard with a list of qualifiers, as in zsh: `*(N)`.
  if [[ "$word" =~ ^(.*[]*?].*)\([]A-Za-z./@^=[-]+\)$ ]]; then word="${BASH_REMATCH[1]}"; fi
  _rr_expand "$word"
  values=("${_RR_VALUES[@]}")
  # An unquoted variable can hold several words.
  if [[ "$word" == '$'* ]]; then
    for value in "${_RR_VALUES[@]}"; do
      [[ "$value" == *[[:blank:]]* ]] || continue
      read -r -a values <<<"$value"
      values+=("${_RR_VALUES[@]}")
      break
    done
  fi
  for ((index = 0; index < ${#values[@]}; index++)); do
    [ -z "$_RECURSIVE_RM_REFUSAL" ] || return 0
    _agentguard_deadline_ok || return 0
    value="${values[index]}"
    case "$value" in
      *"$_RR_EMPTY"*"$_RR_EMPTY"*)
        # One at a time: that two are empty at once is rare.
        rest="$value"
        seen=''
        while [[ "$rest" == *"$_RR_EMPTY"* ]]; do
          seen+="${rest%%"$_RR_EMPTY"*}"
          rest="${rest#*"$_RR_EMPTY"}"
          # No quotes around the replacement: Bash before 4.3 would keep them.
          values+=("${seen//"$_RR_EMPTY"/$_RR_SOME}$_RR_EMPTY${rest//"$_RR_EMPTY"/$_RR_SOME}")
          seen+="$_RR_EMPTY"
        done
        continue
        ;;
      '' | "$_RR_SOME"* | "$_RR_EMPTY" | ".$_RR_EMPTY" | ".$_RR_EMPTY/") continue ;;
      ".$_RR_EMPTY/"*)
        # From `dirname` of a variable that may be empty: `.` then, which rm itself
        # refuses, but not what is in it.
        _rr_judge_relative "${value#*/}" "$word"
        continue
        ;;
      "$_RR_START"* | "$_RR_EMPTY"* | /*)
        _rr_judge_value "$value" "$word"
        continue
        ;;
      . | ./ | './*' | .. | ../ | '../*' | .//)
        _rr_refuse "$_RR_NEVER"
        continue
        ;;
    esac
    _rr_judge_relative "$value" "$word"
  done
}

# Judge $1, a name in the current folder that word $2 can stand for. That folder can
# be one of several.
_rr_judge_relative() {
  local value="$1" word="$2" folder rest
  local -a folders=()
  [ -z "$rr_loose" ] || return 0
  _rr_dirs
  folders=("${_RR_PARTS[@]}")
  for folder in "${folders[@]}"; do
    case "$folder" in
      *"$_RR_SOME"*) ;;
      "$_RR_START"*)
        rest="${folder//"$_RR_START"/}"
        if _rr_is_everything "$value"; then
          _rr_judge_path "$rest/$value" "$word" failed whole
        elif [ "${#folders[@]}" -eq 1 ]; then
          # Nothing says that the command wanted to be somewhere else.
          _rr_judge_value "$rest/$value" "$word"
        elif [[ "$value" != *["$_RR_SOME$_RR_EMPTY"]* ]]; then
          case "${value#./}" in
            .git | .git/ | '.git/*' | .sl | .sl/ | '.sl/*' | .hg | .hg/ | '.hg/*' | .jj | .jj/ | '.jj/*')
              # It is only at risk where there is one.
              [ ! -e "$rest/${value%"/*"}" ] || _rr_judge_path "$rest/$value" "$word" failed whole
              ;;
            *) _rr_judge_path "$rest/$value" "$word" failed ;;
          esac
        fi
        ;;
      *) _rr_judge_value "$folder/$value" "$word" ;;
    esac
  done
}

# Judge $1, one full path that word $2 can stand for.
_rr_judge_value() {
  local value="$1" word="$2" rest
  # The same path again, from another command or round. What is relative without a
  # variable depends on the folder.
  if [[ "$value" != "$_RR_EMPTY"[!/]* ]]; then
    [ -z "${rr_seen["$value"]+x}" ] || return 0
    rr_seen["$value"]=1
  fi
  case "$value" in
    "$_RR_START"*)
      # All of a folder in which the command may be by mistake, or something in it.
      value="${value:1}"
      rest="${value#*"$_RR_START"}"
      value="${value%%"$_RR_START"*}"
      if [[ "$rest" == *["$_RR_SOME$_RR_EMPTY"]* ]]; then
        _rr_judge_value "$value$rest" "$word"
      elif [ -z "$rest" ] || _rr_is_everything "$rest"; then
        _rr_judge_path "$value$rest" "$word" failed whole
      else
        _rr_judge_path "$value$rest" "$word" failed
      fi
      ;;
    *"$_RR_EMPTY"*)
      # Below a place for scratch files, which `rm -rf /tmp/*` may empty, too.
      ! _rr_is_scratch "${value%%"$_RR_EMPTY"*}x" || return 0
      [[ "$value" == "$_RR_EMPTY"* ]] || _rr_judge_value "${value//"$_RR_EMPTY"/$_RR_SOME}" "$word"
      value="${value//"$_RR_EMPTY"/}"
      [[ "$value" != *"$_RR_SOME"* ]] || return 0
      case "$value" in
        /*) _rr_judge_path "$value" "$word" empty ;;
        # `"$X"*` is everything in the current folder then.
        ?*) _rr_judge_relative "$value" "$word" ;;
      esac
      ;;
    *"$_RR_SOME"*)
      # `~/git/$name` is one of the protected folders whatever the name is.
      [[ "$value" == *..* ]] || _rr_judge_path "$value" "$word" plain
      ;;
    *) _rr_judge_path "$value" "$word" plain ;;
  esac
}

# Judge the words $2... of a command whose word $1 is `rm`.
_rr_judge_command() {
  local index="$1" word value after='' recursive=''
  shift
  local -a words=("$@") operands=() braced=()
  for word in "${words[@]:index+1}"; do
    if [ "${#braced[@]}" -lt "$_RR_MAX_BRACED" ]; then
      _rr_braces "$word"
      braced+=("${_RR_BRACED[@]}")
    else
      braced+=("$word")
    fi
  done
  for word in ${braced[@]+"${braced[@]}"}; do
    _agentguard_deadline_ok || return 0
    if [ -z "$after" ]; then
      value="$word"
      # Options can stand in a variable: `F=-rf; rm $F x`.
      if [[ "$word" == '$'* ]]; then
        _rr_expand "$word"
        [[ "${_RR_VALUES[0]}" != -* ]] || value="${_RR_VALUES[0]}"
      fi
      case "$value" in
        --)
          after=1
          continue
          ;;
        --r*)
          # GNU takes every beginning of a long option.
          [[ --recursive != "$value"* ]] || recursive=1
          continue
          ;;
        --*) continue ;;
        -?*)
          [[ "$value" != *[rR]* ]] || recursive=1
          continue
          ;;
      esac
    fi
    operands+=("$word")
  done
  [ -n "$recursive" ] || return 0
  for word in ${operands[@]+"${operands[@]}"}; do
    _agentguard_deadline_ok || return 0
    [ -z "$_RECURSIVE_RM_REFUSAL" ] || return 0
    _rr_judge_word "$word"
    # Also what stands there without what the shell would make of it: a folder
    # named within a substitution can be what it prints.
    if [[ "$word" == *[\(\`]* ]]; then
      read -r -a words <<<"$word"
      for value in ${words[@]+"${words[@]}"}; do
        # `$(fd -t d build .)` and `$(cd .. && pwd)/out` do not print these.
        case "$value" in . | ./ | './*' | .. | ../ | .\) | ..\)) ;; *) _rr_judge_plain_word "$value" ;; esac
      done
    else
      _rr_judge_plain_word "$word"
    fi
  done
}

# Judge word $1 by its text alone: with the closing brackets of a group removed,
# with ~ and $HOME as the home folder, and nothing else expanded.
_rr_judge_plain_word() {
  local word="$1" home_or_else='^\$\{HOME:?[-?=][^}]*\}(.*)$'
  case "$word" in *[\)\}]) word="$(_strip_unbalanced_trailing_groupers "$word")" ;; esac
  if [[ "$word" =~ $home_or_else ]]; then word="\$HOME${BASH_REMATCH[1]}"; fi
  case "$word" in
    '~' | '~/'*) word="$rr_home${word:1}" ;;
    '$HOME' | '$HOME/'*) word="$rr_home${word:5}" ;;
    '${HOME}' | '${HOME}/'*) word="$rr_home${word:7}" ;;
    . | ./ | './*' | .. | ../ | '../*') _rr_refuse "$_RR_NEVER" ;;
  esac
  [[ "$word" == /* && "$word" != *[\$\`]* ]] || return 0
  if [ "$word" != "$1" ] && _rr_known HOME; then
    # The command has another home folder now. Only the whole of it, and what is
    # above, is still refused: that it was changed before the `rm` ran is not
    # certain.
    _rr_normalize word "$word"
    [[ "$rr_home/" == "${word%"/*"}"/* ]] || return 0
  fi
  _rr_judge_path "$word" "$word" plain
}

# --- The command around it ---

# Set _RR_TOKENS to the words of text $1, one per line, without their quotes: what
# _fragment_tokens_scan gives, in a fraction of the time for the usual text.
_rr_tokens() {
  local rest="$1" word='' piece started=''
  _RR_TOKENS=''
  if [[ "$rest" == *\\* || "$rest" == *"\$'"* ]]; then
    _fragment_tokens_scan "$1" _RR_TOKENS
    return 0
  fi
  while [ -n "$rest" ]; do
    piece="${rest%%[[:space:]\"\']*}"
    if [ -n "$piece" ]; then
      word+="$piece"
      started=1
      rest="${rest:${#piece}}"
    fi
    case "$rest" in
      '') ;;
      [\"\']*)
        piece="${rest:0:1}"
        rest="${rest:1}"
        started=1
        word+="${rest%%"$piece"*}"
        [[ "$rest" == *"$piece"* ]] || break
        rest="${rest#*"$piece"}"
        ;;
      *)
        [ -z "$started" ] || _RR_TOKENS+="$word"$'\n'
        word=''
        started=''
        rest="${rest:1}"
        ;;
    esac
  done
  [ -z "$started" ] || _RR_TOKENS+="$word"$'\n'
}

# Set rr_words to the words of text $1, with a substitution as one word and without
# redirections that stand alone.
_rr_split_words() {
  local token word='' open='' opened closed skip='' rest
  rr_words=()
  _rr_tokens "$1"
  rest="$_RR_TOKENS"
  while [ -n "$rest" ]; do
    token="${rest%%$'\n'*}"
    rest="${rest#*$'\n'}"
    if [ -n "$open" ]; then
      word+=" $token"
    else
      if [ "$skip" = 1 ]; then
        skip=''
        # `> >(tee log)`
        [[ "$token" == [\<\>]'('* ]] || continue
        skip=words
      elif [[ "$token" =~ ^([0-9]*|\&|\{[A-Za-z_][A-Za-z0-9_]*\})[\<\>]+[\&\|]?(.*)$ && "$token" != [\<\>]'('* ]]; then
        [ -n "${BASH_REMATCH[2]}" ] || skip=1
        continue
      fi
      word="$token"
    fi
    open=''
    if [[ "$word" == *[\$\<\>]'('* || "$word" =~ ^[A-Za-z_][A-Za-z0-9_]*\+?=\( ]]; then
      opened="${word//[!(]/}"
      closed="${word//[!)]/}"
      [ "${#opened}" -le "${#closed}" ] || open=1
    elif [[ "$word" == *'`'* ]]; then
      opened="${word//[!\`]/}"
      [ $((${#opened} % 2)) -eq 0 ] || open=1
    fi
    [ -z "$open" ] || continue
    if [ "$skip" = words ]; then skip=''; else rr_words+=("$word"); fi
  done
  [ -z "$open" ] || rr_words+=("$word")
}

# Set _RR_MADE to folder $1 as rr_made lists it.
_rr_made_name() {
  _RR_MADE="$1"
  while [[ "$_RR_MADE" == ./?* ]]; do _RR_MADE="${_RR_MADE:2}"; done
  while [[ "$_RR_MADE" == ?*/ ]]; do _RR_MADE="${_RR_MADE%/}"; done
  while [[ "$_RR_MADE" =~ ^(.*)\$\{([A-Za-z_][A-Za-z0-9_]*)\}(.*)$ ]]; do
    _RR_MADE="${BASH_REMATCH[1]}\$${BASH_REMATCH[2]}${BASH_REMATCH[3]}"
  done
}

# Set _RR_MADE_AT to the names under which folder $1 is noted: its full path for
# each folder in which the shell can be, or its text when that is not known.
_rr_made_at() {
  local name="$1" value folder
  local -a folders=()
  _RR_MADE_AT=()
  _rr_made_name "$name"
  name="$_RR_MADE"
  _rr_expand "$name"
  value="${_RR_VALUES[0]}"
  if [ "${#_RR_VALUES[@]}" -gt 1 ] || [[ "$value" == *["$_RR_SOME$_RR_EMPTY$_RR_START"]* ]]; then
    _RR_MADE_AT=("$name")
  elif [[ "$value" == /* ]]; then
    _rr_normalize value "$value"
    _RR_MADE_AT=("$value")
  else
    _rr_dirs
    folders=("${_RR_PARTS[@]}")
    for folder in "${folders[@]}"; do
      folder="${folder//"$_RR_START"/}/$value"
      [[ "$folder" == *["$_RR_SOME$_RR_EMPTY"]* ]] || _rr_normalize folder "$folder"
      _RR_MADE_AT+=("$folder")
    done
  fi
}

# Note the folders that the `mkdir` of _rr_simple makes, with those above them.
_rr_make() {
  local run name
  local -a names=() at=()
  for run in ${words[@]+"${words[@]:1}"}; do
    [[ "$run" != -* ]] || continue
    _rr_braces "$run"
    names+=("${_RR_BRACED[@]}")
  done
  for run in ${names[@]+"${names[@]:0:64}"}; do
    _rr_made_at "$run"
    at=("${_RR_MADE_AT[@]}")
    for name in "${at[@]}"; do
      while [ -n "$name" ] && ! _rr_holds "+$name"; do
        _rr_note "+$name"
        [[ "$name" == *?/* && "$name" != *=* ]] || break
        name="${name%/*}"
      done
    done
  done
}

# Whether the command made folder $1, wherever it is now.
_rr_is_made() {
  local name
  [[ "$rr_state" == *$'\n+'* ]] || return 1
  _rr_made_at "$1"
  for name in "${_RR_MADE_AT[@]}"; do _rr_holds "+$name" || return 1; done
}

# Go to folder $1 in rr_state. _RR_FAILED is the state for when that fails, and
# empty when it cannot.
_rr_cd() {
  local target="$1" value folder mark sure=1 dirs='' path
  local -a before=() stay=() candidates=() found=()
  _rr_dirs
  before=("${_RR_PARTS[@]}")
  # Where the shell stays without that `cd`.
  for folder in "${before[@]}"; do
    case "$folder" in
      "$_RR_START"* | *["$_RR_SOME$_RR_EMPTY"]*) stay+=("$folder") ;;
      *) stay+=("$_RR_START$folder$_RR_START") ;;
    esac
  done
  case "$target" in
    -) target='$OLDPWD' ;;
    popd)
      # Which folder is next on the stack is not followed.
      target='$OLDPWD'
      found=("$rr_start")
      ;;
  esac
  _rr_expand "$target"
  candidates=("${_RR_VALUES[@]:0:$_RR_MAX_DIRS}")
  for value in "${candidates[@]}"; do
    case "$value" in
      # `cd ""` works and goes nowhere.
      '') found+=("${stay[@]}") ;;
      # From `dirname` of a variable that may be empty.
      ".$_RR_EMPTY")
        found+=("$_RR_SOME" "${stay[@]}")
        sure=''
        ;;
      "$_RR_EMPTY")
        found+=("$_RR_SOME")
        # When it is not empty, that folder can be missing.
        sure=''
        # Without quotes nothing is left of it, and `cd` goes home.
        if [[ "$text" == *\"* ]]; then found+=("${stay[@]}"); else found+=("$rr_home"); fi
        ;;
      "$_RR_SOME"*)
        found+=("$_RR_SOME")
        sure=''
        ;;
      "$_RR_EMPTY"*)
        found+=("$value")
        sure=''
        ;;
      "$_RR_START"*"$_RR_START")
        found+=("$value")
        ;;
      /* | "$_RR_START"*)
        path="${value//"$_RR_START"/}"
        [[ "$path" == *["$_RR_SOME$_RR_EMPTY"]* ]] || _rr_normalize path "$path"
        found+=("$path")
        [ "$path" = / ] || [ "$path" = "$rr_home" ] || sure=''
        ;;
      *)
        # Up is always possible.
        [[ "$value/" =~ ^(\.\./)+$ ]] || sure=''
        for folder in "${before[@]}"; do
          mark=''
          if [[ "$folder" == "$_RR_START"* ]]; then
            [ "${#before[@]}" -eq 1 ] || mark="$_RR_START"
            folder="${folder//"$_RR_START"/}"
          fi
          case "$folder" in
            "$_RR_SOME") path="$_RR_SOME" ;;
            *["$_RR_SOME$_RR_EMPTY"]*) path="$folder/$value" ;;
            *)
              path="$folder/$value"
              [[ "$value" == *["$_RR_SOME$_RR_EMPTY"]* ]] || _rr_normalize path "$path"
              ;;
          esac
          ! _rr_holds "+$path" || mark=''
          found+=("$mark$path$mark")
        done
        ;;
    esac
  done
  # A folder that the command made itself is there.
  if [ -z "$sure" ]; then
    if [[ "$target" == '$('*mktemp*')' || "$target" == '`'*mktemp*'`' ]] || _rr_is_made "$target"; then sure=1; fi
  fi
  for value in "${found[@]:0:$_RR_MAX_DIRS}"; do
    [[ "$_RR_OR$dirs" == *"$_RR_OR$value$_RR_OR"* ]] || dirs+="$value$_RR_OR"
  done
  _RR_FAILED=''
  if [ -z "$sure" ]; then
    printf -v _RR_FAILED "%s$_RR_OR" "${stay[@]}"
    _RR_FAILED+=$'\n'"${rr_state#*$'\n'}"
  fi
  rr_state="$dirs"$'\n'"${rr_state#*$'\n'}"
  _rr_set OLDPWD "${before[@]}"
}

# --- Tests ---

# Set _RR_NAME to the variable of which $1 is the whole value.
_rr_is_variable() {
  [[ "$1" =~ ^\$([A-Za-z_][A-Za-z0-9_]*|[0-9])$ || "$1" =~ ^\$\{([A-Za-z_][A-Za-z0-9_]*|[0-9]):?-?\}$ ]] || return 1
  _RR_NAME="${BASH_REMATCH[1]}"
}

# Judge the test $1... (`-n "$X"`) in rr_state: set rr_true and rr_false to the
# states in which it is true and false. `-d "$X/home"` can be true without $X, so
# only a variable that stands alone says something.
_rr_term() {
  local negated='' start="$rr_state" is='' other
  while [ "${1:-}" = '!' ]; do
    if [ -n "$negated" ]; then negated=''; else negated=1; fi
    shift
  done
  rr_true="$start"
  rr_false="$start"
  _RR_NAME=''
  case "$#" in
    1) ! _rr_is_variable "$1" || is=full ;;
    2)
      if _rr_is_variable "$2"; then
        case "$1" in
          -z) is=empty ;;
          -n) is=full ;;
          -[a-uw-y]*) is=true-full ;;
        esac
      fi
      ;;
    3)
      other="$3"
      if [[ "$1" =~ ^\$(#|\{#([A-Za-z_][A-Za-z0-9_]*)\})$ ]]; then
        # There are arguments, or the value has a length.
        case "$2$3" in
          -gt[0-9]* | -ne0 | -ge[1-9]* | -eq[1-9]*)
            _RR_NAME="${BASH_REMATCH[2]:-1}"
            _rr_not_empty "$_RR_NAME"
            rr_true="$rr_state"
            rr_state="$start"
            _RR_NAME=''
            ;;
        esac
      elif ! _rr_is_variable "$1"; then
        other="$1"
        _rr_is_variable "$3" || other=''
      fi
      if [ -n "$_RR_NAME" ]; then
        case "$2" in
          = | ==)
            if [ -z "$other" ]; then
              is=empty
            elif [[ "$other" == *[A-Za-z0-9_/.-]* && "$other" != *[\$\`\(]* ]]; then
              is=true-full
            fi
            ;;
          '!=') [ -n "$other" ] || is=full ;;
          '=~') [[ "$other" != ^[A-Za-z0-9_/]* || "$other" == ^?[*?]* || "$other" == *'|'* ]] || is=true-full ;;
          -ef | -nt) is=true-full ;;
        esac
      fi
      ;;
  esac
  # In `[ -d $X ]` nothing is left of an empty variable without quotes, and what
  # remains is true.
  if [ -n "$rr_plain_test" ] && [ -n "$is" ] && [[ "$text" != *\"\$"$_RR_NAME"* && "$text" != *\"\$\{"$_RR_NAME"* ]]; then
    case "$#:$1:$is" in
      2:-z:* | 1:* | 3:*full) ;;
      *) is='' ;;
    esac
  fi
  case "$is" in
    full | true-full)
      _rr_not_empty "$_RR_NAME"
      rr_true="$rr_state"
      ;;
    empty)
      _rr_not_empty "$_RR_NAME"
      rr_false="$rr_state"
      ;;
  esac
  case "$is" in
    full | empty)
      rr_state="$start"
      _rr_set "$_RR_NAME" ''
      if [ "$is" = full ]; then rr_false="$rr_state"; else rr_true="$rr_state"; fi
      ;;
  esac
  rr_state="$start"
  [ -z "$negated" ] || _rr_swap rr_true rr_false
}

# Exchange the values of the variables named $1 and $2.
_rr_swap() {
  local _rrs_one="${!1}"
  printf -v "$1" '%s' "${!2}"
  printf -v "$2" '%s' "$_rrs_one"
}

# Judge the words $@ of a `[`, `[[` or `test`, as _rr_term does.
_rr_test() {
  local word join='' next_join start="$rr_state" ok='' bad=''
  local -a term=()
  local rr_plain_test=1
  [ "$1" != '[[' ] || rr_plain_test=''
  rr_true="$start"
  rr_false="$start"
  shift
  case "${!#}" in ']' | ']]') set -- "${@:1:$#-1}" ;; esac
  # With both kinds of operators or with brackets it is not read from left to right.
  case " $* " in
    *' && '*' || '* | *' || '*' && '* | *' -a '*' -o '* | *' -o '*' -a '* | *' ( '* | *' ) '* | *' (('*) return 0 ;;
  esac
  for word in "$@" ''; do
    next_join=''
    case "$word" in '&&' | -a) next_join=and ;; '||' | -o) next_join=or ;; esac
    if [ -z "$next_join" ] && [ "$#" -gt 0 ]; then
      term+=("$word")
      shift
      continue
    fi
    [ "$#" -eq 0 ] || shift
    case "$join" in
      '') rr_state="$start" ;;
      and) rr_state="$ok" ;;
      or) rr_state="$bad" ;;
    esac
    _rr_term ${term[@]+"${term[@]}"}
    case "$join" in
      '')
        ok="$rr_true"
        bad="$rr_false"
        ;;
      and)
        ok="$rr_true"
        _rr_join "$bad" "$rr_false"
        bad="$_RR_JOINED"
        ;;
      or)
        bad="$rr_false"
        _rr_join "$ok" "$rr_true"
        ok="$_RR_JOINED"
        ;;
    esac
    join="$next_join"
    term=()
  done
  rr_true="$ok"
  rr_false="$bad"
  rr_state="$start"
}

# --- The order of commands ---

# rr_ok and rr_bad are the states after the last command of the present list, for
# when it worked and when it failed. rr_early is the part of rr_bad in which not
# the last command failed, and rr_last the state of that last one: `set -e` ends
# the shell only there. rr_in is the state in which the present pipeline started,
# rr_op the operator before it and rr_carry the state that this operator skips the
# pipeline with.
#
# Groups, conditions, loops, functions and calls are frames. The arrays rr_frame_*
# have an entry for each open one:
# - kind, op, in and carry: what it is, and the values above around it
# - piped, negated: it is part of a pipeline, `!` is in front of it
# - tested, outside: `set -e` does not count in it now, or around it
# - step, text: where its text starts, to follow it again (rr_step_*)
# - else: the state for `else`, for no more round of a loop, or for a function
#   that fails
# - left: the states that leave it by `break`, `return` or the end of a branch
# - next: the states that go to the next round by `continue`, or to the next arm of
#   a `case` by `;&`
# - skipped: the states in which `set -e` ended the shell in it
# - list: the state in which its present chain of commands started. All of
#   `cd X && make &` runs in a shell of its own, and this is what is left after it
# - note: a function's name, the locals of a call, the variable of a `case`, or the
#   state at the start of a round

# Start a pipeline after operator $1.
_rr_begin() {
  case "$1" in
    '|') ;;
    '&&')
      rr_op='&&'
      rr_in="$rr_ok"
      rr_carry="$rr_bad"
      ;;
    '||')
      rr_op='||'
      rr_in="$rr_bad"
      rr_carry="$rr_ok"
      ;;
    *)
      rr_op=';'
      rr_carry=''
      if [ -z "${rr_frame_tested[rr_depth]}" ] && _rr_holds -e "$rr_last"; then
        _rr_join "${rr_frame_skipped[rr_depth]}" "$rr_last"
        rr_frame_skipped[rr_depth]="$_RR_JOINED"
        _rr_join "$rr_ok" "$rr_early"
      else
        _rr_join "$rr_ok" "$rr_bad"
      fi
      rr_in="$_RR_JOINED"
      rr_frame_list[rr_depth]="$rr_in"
      [ -z "$rr_in" ] || rr_alive="$rr_in"
      ;;
  esac
  rr_state="$rr_in"
}

# End a command: $1 and $2 are the states for when it worked and failed. $3 is set
# when `!` is in front of it: `set -e` never ends the shell there.
_rr_end() {
  rr_last="$2"
  rr_early=''
  if [ -n "${3:-}" ]; then
    rr_last=''
    rr_early="$2"
  fi
  case "$rr_op" in
    '&&')
      rr_ok="$1"
      _rr_join "$rr_carry" "$rr_early"
      rr_early="$_RR_JOINED"
      _rr_join "$rr_carry" "$2"
      rr_bad="$_RR_JOINED"
      ;;
    '||')
      _rr_join "$rr_carry" "$1"
      rr_ok="$_RR_JOINED"
      rr_bad="$2"
      ;;
    *)
      rr_ok="$1"
      rr_bad="$2"
      ;;
  esac
}

# Go on with state $1 as if nothing was before it.
_rr_resume() {
  rr_ok="$1"
  rr_bad=''
  rr_early=''
  rr_last=''
}

# Open a frame of kind $1 after operator $2; $3 is set when `!` is in front of it,
# and $4 is the text from here to the end of the step.
_rr_open() {
  local tested="${rr_frame_tested[rr_depth]}"
  rr_depth=$((rr_depth + 1))
  rr_frame_kind[rr_depth]="$1"
  rr_frame_op[rr_depth]="$rr_op"
  rr_frame_in[rr_depth]="$rr_in"
  rr_frame_carry[rr_depth]="$rr_carry"
  rr_frame_piped[rr_depth]=''
  [ "$2" != '|' ] || rr_frame_piped[rr_depth]=1
  rr_frame_negated[rr_depth]="$3"
  rr_frame_tested[rr_depth]="$tested$3"
  rr_frame_outside[rr_depth]="$tested$3"
  rr_frame_step[rr_depth]="$rr_step"
  rr_frame_text[rr_depth]="${4:-}"
  rr_frame_else[rr_depth]=''
  rr_frame_left[rr_depth]=''
  rr_frame_next[rr_depth]=''
  rr_frame_skipped[rr_depth]=''
  rr_frame_note[rr_depth]=''
  _rr_resume "$rr_in"
}

# Close the innermost frame, with states $1 and $2; operator $3 follows it.
_rr_close_frame() {
  local ok="$1" bad="$2" skipped="${rr_frame_skipped[rr_depth]}" piped="${rr_frame_piped[rr_depth]}"
  local negated="${rr_frame_negated[rr_depth]}"
  if [ -n "$skipped" ]; then
    # In `{ cd X; make; } || ...` no `set -e` counts, which is known only now.
    case "$3" in
      '&&' | '||')
        _rr_join "$ok" "$skipped"
        ok="$_RR_JOINED"
        _rr_join "$bad" "$skipped"
        bad="$_RR_JOINED"
        _rr_replay_tested
        ;;
      *) _rr_skip "$((rr_depth - 1))" "$skipped" ;;
    esac
  fi
  rr_op="${rr_frame_op[rr_depth]}"
  rr_in="${rr_frame_in[rr_depth]}"
  rr_carry="${rr_frame_carry[rr_depth]}"
  rr_depth=$((rr_depth - 1))
  [ -z "$negated" ] || _rr_swap ok bad
  case "$piped$3" in
    1* | '|' | '&')
      # It runs in a shell of its own.
      ok="$rr_in"
      bad="$rr_in"
      ;;
  esac
  _rr_end "$ok" "$bad" "$negated"
  [ "$3" != '&' ] || _rr_resume "${rr_frame_list[rr_depth]}"
  # The body of a function ends with its first group.
  [ "${rr_frame_kind[rr_depth]}" != function ] || [ "$rr_depth" -le "$rr_base" ] || _rr_define
}

# Add state $2 to those in which `set -e` ended the shell in frame $1.
_rr_skip() {
  _rr_join "${rr_frame_skipped[$1]}" "$2"
  rr_frame_skipped[$1]="$_RR_JOINED"
}

# Set _RR_FRAME to the innermost frame of kind $1 in this shell; fail when there is
# none. A loop outside a function that is called does not count.
_rr_find_frame() {
  for ((_RR_FRAME = rr_depth; _RR_FRAME > rr_shell_base; _RR_FRAME--)); do
    # shellcheck disable=SC2053 # A pattern on purpose.
    [[ "${rr_frame_kind[_RR_FRAME]}" != $1 ]] || return 0
    [[ "$1" == '(' || "${rr_frame_kind[_RR_FRAME]}" != call ]] || return 1
  done
  return 1
}

# Add state $2 to those that leave frame $1.
_rr_leave() {
  _rr_join "${rr_frame_left[$1]}" "$2"
  rr_frame_left[$1]="$_RR_JOINED"
}

# --- Following a text again ---

# Every command that is followed is a step: rr_step_text, rr_step_before and
# rr_step_after hold them, and rr_step is the present one. So a part of the text can
# be followed again from another state.

# Follow command $1, with operator $2 before it and $3 behind it, as the next step.
_rr_follow_step() {
  rr_step="${#rr_step_text[@]}"
  rr_step_text+=("$1")
  rr_step_before+=("$2")
  rr_step_after+=("$3")
  _rr_follow "$1" "$2" "$3"
}

# Follow the steps from $1 to $3 again; the first of them starts with text $2.
# Frames below number $4 are out of reach for them.
_rr_replay() {
  local from="$1" first="$2" to="$3" rr_base="$4" rr_step="$1" text before after
  while [ "$rr_step" -le "$to" ]; do
    [ -z "$_RECURSIVE_RM_REFUSAL" ] && [ "$rr_budget" -gt 0 ] && _agentguard_deadline_ok || return 0
    rr_budget=$((rr_budget - 1))
    text="${rr_step_text[rr_step]}"
    before="${rr_step_before[rr_step]}"
    after="${rr_step_after[rr_step]}"
    if [ "$rr_step" -eq "$from" ]; then
      text="$first"
      before=';'
    fi
    [ "$rr_step" -lt "$to" ] || after=';'
    _rr_follow "$text" "$before" "$after"
    rr_step=$((rr_step + 1))
  done
}

# Follow the innermost frame once more, now that `set -e` is known not to count in
# it. Only what it removes on the way is new.
_rr_replay_tested() {
  local text="${rr_frame_text[rr_depth]}" step="${rr_frame_step[rr_depth]}" state="${rr_frame_in[rr_depth]}"
  local rr_ok='' rr_bad='' rr_early='' rr_last='' rr_op=';' rr_in="$state" rr_carry='' rr_alive="$rr_alive" rr_depth="$rr_depth"
  [ -n "$text" ] || return 0
  _rr_open again ';' ''
  rr_frame_tested[rr_depth]=1
  _rr_replay "$step" "$text" "$rr_step" "$rr_depth"
}

# Remember the body of the function whose frame is the innermost, and close that.
_rr_define() {
  local name="${rr_frame_note[rr_depth]}"
  rr_in="${rr_frame_in[rr_depth]}"
  if [ -n "$rr_in" ]; then
    rr_body_from["$name"]="${rr_frame_step[rr_depth]}"
    rr_body_text["$name"]="${rr_frame_text[rr_depth]}"
    rr_body_to["$name"]="$rr_step"
  fi
  rr_op="${rr_frame_op[rr_depth]}"
  rr_carry="${rr_frame_carry[rr_depth]}"
  rr_depth=$((rr_depth - 1))
  _rr_end "$rr_in" ''
}

# Call function $1 with the words $2... in rr_state, and set the caller's ok and bad
# to the states after it. The caller's variable tested is set when `set -e` does not
# count in the call.
_rr_call() {
  local name="$1" caller="$rr_state" number word word_values all='' rr_calling="$rr_calling" locals own
  local -a values=()
  shift
  rr_called["$name"]=1
  ok="$rr_state"
  bad="$rr_state"
  [ "$rr_calling" -lt 4 ] || return 0
  rr_calling=$((rr_calling + 1))
  for ((number = 1; number <= 9; number++)); do
    # Without an argument there is nothing for sure, unless nobody calls it by name.
    values[number]="${rr_uncalled:+$_RR_EMPTY}$_RR_OR"
    if [ "$number" -le "$#" ]; then
      word="${!number}"
      _rr_expand "$word"
      printf -v word_values "%s$_RR_OR" "${_RR_VALUES[@]//$'\n'/ }"
      values[number]="$word_values"
      # `"$@"` without elements.
      [[ "$word" != *@* || -z "$_RR_NONE" ]] || values[number]="$_RR_EMPTY$_RR_OR"
      _rr_union "$all" "${values[number]}"
      all="$_RR_UNION"
    fi
  done
  _rr_part_state "$rr_state" ''
  rr_state="$_RR_OTHERS"
  for ((number = 1; number <= 9; number++)); do rr_state+="$number=${values[number]}"$'\n'; done
  rr_state+="@=$all"$'\n'
  # What the frames around it hold stays as it is: only the depth grows.
  local rr_ok='' rr_bad='' rr_early='' rr_last='' rr_op=';' rr_in="$rr_state" rr_carry='' rr_depth="$rr_depth"
  _rr_open call ';' ''
  [ -z "$tested" ] || rr_frame_tested[rr_depth]=1
  _rr_replay "${rr_body_from["$name"]}" "${rr_body_text["$name"]}" "${rr_body_to["$name"]}" "$rr_depth"
  _rr_join "$rr_ok" "${rr_frame_left[rr_depth]}"
  ok="$_RR_JOINED"
  _rr_join "$rr_bad" "${rr_frame_else[rr_depth]}"
  bad="$_RR_JOINED"
  _rr_skip "$((rr_depth - 1))" "${rr_frame_skipped[rr_depth]}"
  # Its arguments and locals are gone, and the caller's are back.
  locals=" ${rr_frame_note[rr_depth]}"
  _rr_part_state "$caller" "$locals"
  own="$_RR_OWN"
  for word in ok bad; do
    [ -n "${!word}" ] || continue
    _rr_part_state "${!word}" "$locals"
    printf -v "$word" '%s' "$_RR_OTHERS$own"
  done
  rr_state="$caller"
}

# Set _RR_OWN to the lines of state $1 about the arguments of a function and the
# variables $2 (names between blanks), and _RR_OTHERS to the others.
_rr_part_state() {
  local IFS=$'\n' line
  _RR_OWN=''
  _RR_OTHERS=''
  for line in $1; do
    if [[ "$line" == [0-9@]=* || "$2" == *" ${line%%=*} "* ]]; then _RR_OWN+="$line"$'\n'; else _RR_OTHERS+="$line"$'\n'; fi
  done
}

# A function that nothing here calls by its name runs in some other way, for example
# by `trap`: follow it at the end.
_rr_follow_uncalled() {
  local name ok bad tested='' rr_uncalled=1
  _rr_join "$rr_ok" "$rr_bad"
  for name in ${rr_body_from[@]+"${!rr_body_from[@]}"}; do
    [ -z "${rr_called["$name"]+x}" ] || continue
    rr_state="${_RR_JOINED:-$rr_alive}"
    rr_in="$rr_state"
    _rr_call "$name"
    _RR_JOINED="$rr_state"
  done
}

# Take $1 arguments of the script or function away in rr_state.
_rr_shift() {
  local number
  for ((number = 1; number <= 9; number++)); do
    if [ $((number + $1)) -le 9 ] && _rr_known $((number + $1)); then
      _rr_put "$number" "$_RR_KNOWN"
    else
      _rr_put "$number" "$_RR_EMPTY$_RR_OR"
    fi
  done
}

# Take the end of a branch, loop or group: keyword $1, with operator $2 behind it.
# Fails when the frame it belongs to is not open, as in a part of a command.
_rr_keyword() {
  local kind="${rr_frame_kind[rr_depth]}" both state
  [ "$rr_depth" -gt "$rr_base" ] || return 1
  _rr_join "$rr_ok" "$rr_bad"
  both="$_RR_JOINED"
  case "$1:$kind" in
    then:if | do:while)
      rr_frame_else[rr_depth]="$rr_bad"
      rr_frame_tested[rr_depth]="${rr_frame_outside[rr_depth]}"
      rr_frame_note[rr_depth]="$rr_ok"
      _rr_resume "$rr_ok"
      ;;
    do:until)
      rr_frame_else[rr_depth]="$rr_ok"
      rr_frame_tested[rr_depth]="${rr_frame_outside[rr_depth]}"
      rr_frame_note[rr_depth]="$rr_bad"
      _rr_resume "$rr_bad"
      ;;
    do:for)
      rr_frame_note[rr_depth]="$both"
      _rr_resume "$both"
      ;;
    else:if | elif:if)
      _rr_leave "$rr_depth" "$both"
      state="${rr_frame_else[rr_depth]}"
      rr_frame_else[rr_depth]=''
      [ "$1" = else ] || rr_frame_tested[rr_depth]=1
      _rr_resume "$state"
      ;;
    done:while | done:until | done:for)
      _rr_next_round "$both"
      state="${rr_frame_left[rr_depth]}"
      _rr_close_frame "$state" "$state" "$2"
      ;;
    fi:if | esac:case)
      _rr_leave "$rr_depth" "$both"
      _rr_leave "$rr_depth" "${rr_frame_else[rr_depth]}"
      state="${rr_frame_left[rr_depth]}"
      _rr_close_frame "$state" "$state" "$2"
      ;;
    '}:{') _rr_close_frame "$rr_ok" "$rr_bad" "$2" ;;
    '):(')
      # A subshell: what it set ends with it, and it fails when it was left by
      # `exit 1` in every way.
      state="${rr_frame_in[rr_depth]}"
      if [ -n "$rr_ok" ] || [ -n "${rr_frame_left[rr_depth]}" ]; then
        _rr_close_frame "$state" "$state" "$2"
      else
        _rr_close_frame '' "$state" "$2"
      fi
      ;;
    *) return 1 ;;
  esac
}

# End a loop whose first round ended in state $1: follow a second round from there
# when the first one changed something, and collect the states that leave the loop.
_rr_next_round() {
  local both="$1" start="${rr_frame_note[rr_depth]}" kind="${rr_frame_kind[rr_depth]}" from="${rr_frame_step[rr_depth]}" text
  _rr_leave "$rr_depth" "${rr_frame_else[rr_depth]}"
  _rr_join "$both" "${rr_frame_next[rr_depth]}"
  both="$_RR_JOINED"
  [ "$kind" != for ] || _rr_leave "$rr_depth" "$both"
  [ -n "$both" ] && [ "$both" != "$start" ] || return 0
  if [ "$kind" = for ]; then
    from=$((from + 1))
    text="${rr_step_text[from]:-}"
  else
    text="${rr_frame_text[rr_depth]}"
    rr_frame_tested[rr_depth]=1
  fi
  rr_frame_else[rr_depth]=''
  rr_frame_next[rr_depth]=''
  _rr_resume "$both"
  _rr_replay "$from" "$text" "$((rr_step - 1))" "$((rr_depth - 1))"
  _rr_leave "$rr_depth" "${rr_frame_else[rr_depth]}"
  _rr_join "$rr_ok" "$rr_bad"
  _rr_join "$_RR_JOINED" "${rr_frame_next[rr_depth]}"
  # A `while` ends only with its condition, which is read again above.
  [ "$kind" != for ] && [ "$_RR_JOINED" = "$both" ] || _rr_leave "$rr_depth" "$_RR_JOINED"
}

# Set _RR_CLOSERS to the number of closing brackets in $1 that have no opening one
# there, and _RR_BEFORE_CLOSER to what is in front of the first.
_rr_closers() {
  local rest="$1" done='' open=0 piece
  _RR_CLOSERS=0
  _RR_BEFORE_CLOSER="$1"
  while [[ "$rest" == *[\(\)\\\'\"]* ]]; do
    piece="${rest%%[\(\)\\\'\"]*}"
    done+="$piece"
    rest="${rest:${#piece}}"
    piece="${rest:0:1}"
    case "$piece" in
      '(') open=$((open + 1)) ;;
      ')')
        if [ "$open" -gt 0 ]; then
          open=$((open - 1))
        else
          [ "$_RR_CLOSERS" -gt 0 ] || _RR_BEFORE_CLOSER="$done"
          _RR_CLOSERS=$((_RR_CLOSERS + 1))
        fi
        ;;
      \\) piece="${rest:0:2}" ;;
      "'")
        [[ "$rest" =~ ^\'[^\']*\' ]] || return 0
        piece="${BASH_REMATCH[0]}"
        ;;
      '"')
        [[ "$rest" =~ ^\"([^\"\\]|\\.)*\" ]] || return 0
        piece="${BASH_REMATCH[0]}"
        ;;
    esac
    done+="$piece"
    rest="${rest:${#piece}}"
  done
}

# Take the pattern of an arm of `case` off the front of the variable named text.
# $1 is the operator behind it. Fails when this is only the first of several
# patterns. The note of the frame is `+` while a pattern is expected, `~` after one
# that says nothing about the variable, and `-` within an arm.
_rr_arm() {
  local pattern mark="${rr_frame_note[rr_depth]:0:1}" subject="${rr_frame_note[rr_depth]#?}" state="${rr_frame_else[rr_depth]}"
  [[ "$text" != '('* ]] || text="${text:1}"
  _rr_closers "$text"
  pattern="$_RR_BEFORE_CLOSER"
  _trim_hook_fragment "$pattern" pattern
  # Only a pattern that starts with a text cannot be empty.
  [[ "$pattern" =~ ^[\"\']?[A-Za-z0-9_/.~-] || "$pattern" == "''" || "$pattern" == '""' ]] || mark='~'
  if [ "$_RR_CLOSERS" -eq 0 ]; then
    if [ "$1" = '|' ]; then
      [[ "$pattern" != \'\' && "$pattern" != '""' ]] || mark='~'
      rr_frame_note[rr_depth]="$mark$subject"
      return 1
    fi
    rr_frame_note[rr_depth]="-$subject"
    return 0
  fi
  text="${text:${#_RR_BEFORE_CLOSER}+1}"
  rr_frame_note[rr_depth]="-$subject"
  rr_state="$state"
  if [ -n "$state" ] && [ -n "$subject" ] && [ "$mark" = + ]; then
    case "$pattern" in
      "''" | '""')
        _rr_not_empty "$subject"
        rr_frame_else[rr_depth]="$rr_state"
        rr_state="$state"
        _rr_set "$subject" ''
        ;;
      *) _rr_not_empty "$subject" ;;
    esac
  fi
  _rr_join "$rr_state" "${rr_frame_next[rr_depth]}"
  rr_frame_next[rr_depth]=''
  _rr_resume "$_RR_JOINED"
  # Behind `*)` there is no other way.
  [ "$pattern" != '*' ] || rr_frame_else[rr_depth]=''
}

# Whether the command in the caller's variable text can change a state, remove
# something, or open or close a frame. Sets the caller's variable word to its first.
_rr_matters() {
  word="${text%%[[:space:]]*}"
  case "$word" in
    '' | *[!A-Za-z0-9_./:-]*) return 0 ;;
    cd | chdir | pushd | popd | export | local | declare | typeset | readonly | for | select | read | mapfile | readarray | \
      unset | set | shift | mkdir | env | test | fi | if | elif | while | until | then | do | 'done' | 'esac' | else | time | coproc | \
      builtin | command | function | case | exit | return | break | continue | exec | true | : | false | printf | \
      die | fail | fatal | abort | bail) return 0 ;;
  esac
  case "$text" in
    *'()'* | *r\\m*) return 0 ;;
    *rm*) [[ ! "$text" =~ (^|[^A-Za-z0-9_.-])rm([^A-Za-z0-9_.-]|$) ]] || return 0 ;;
  esac
  [ -z "${rr_body_from["$word"]+x}" ] || return 0
  [[ "$text" != *')'* || "$rr_depth" -le "$rr_base" ]] || return 0
  [[ "$text" != *'${'* || ! "$text" =~ \$\{[A-Za-z0-9_]+:?[?=] ]] || return 0
  [[ "$text" != *=*sh[[:space:]]*-*c* ]] || return 0
  [[ "${rr_frame_kind[rr_depth]}" == case && "${rr_frame_note[rr_depth]}" != -* ]]
}

# Follow one command: text $1, with operator $2 before it and $3 behind it.
_rr_follow() {
  local text="$1" before="$2" after="$3" last word index run reading kind='' negated='' closers=0 begun='' ok bad value tested=''
  local -a words=()
  rr_log_text+=("$1")
  if [[ "$before" == ';'[\;\&] && "${rr_frame_kind[rr_depth]}" == case ]]; then
    _rr_join "$rr_ok" "$rr_bad"
    _rr_leave "$rr_depth" "$_RR_JOINED"
    # `;&` goes on with the next arm.
    [ "$before" = ';;' ] || rr_frame_next[rr_depth]="$_RR_JOINED"
    _rr_resume "${rr_frame_else[rr_depth]}"
    rr_frame_note[rr_depth]="+${rr_frame_note[rr_depth]#?}"
  fi
  # Most commands do not matter, and are not worth a closer look.
  if ! _rr_matters; then
    _rr_begin "$before"
    rr_log_in+=("$rr_in")
    case "$word:$before:$after" in
      # It always works: `[ -z "$X" ] && echo no && exit`.
      echo:*[!\|]:*[!\|]) _rr_end "$rr_in" '' ;;
      *) _rr_end "$rr_in" "$rr_in" ;;
    esac
    [ "$after" != '&' ] || _rr_resume "${rr_frame_list[rr_depth]}"
    return 0
  fi
  # What can stand in front of a command.
  while :; do
    _trim_hook_fragment "$text" text
    [ -n "$text" ] || break
    if [[ "${rr_frame_kind[rr_depth]}" == case && "${rr_frame_note[rr_depth]}" != -* && "$text" != esac* ]]; then
      if ! _rr_arm "$after"; then
        rr_log_in+=("$rr_in")
        return 0
      fi
      before=';'
      continue
    fi
    if [[ "$text" =~ ^(then|do|else|elif|fi|done|esac|\})([[:space:]\<\>\)]|$) ]]; then
      word="${BASH_REMATCH[1]}"
      text="${text:${#word}}"
      last="$after"
      [[ "$text" != *')'* ]] || last=';'
      if _rr_keyword "$word" "$last"; then
        case "$word" in
          fi | 'done' | 'esac' | \})
            # Only redirections and closing brackets can follow.
            begun=closed
            break
            ;;
        esac
        before=';'
      fi
      continue
    fi
    if [[ "$text" =~ ^(function[[:space:]]+)?([A-Za-z_][A-Za-z0-9_:.-]*)[[:space:]]*\(\) ]] ||
      [[ "$text" =~ ^(function[[:space:]]+)([A-Za-z_][A-Za-z0-9_:.-]*)[[:space:]]*(\{|$) ]]; then
      word="${BASH_REMATCH[2]}"
      run="${BASH_REMATCH[0]%\{}"
      text="${text:${#run}}"
      _rr_begin "$before"
      _rr_open function "$before" '' "$text"
      if [[ "$text" != *[![:space:]]* ]]; then
        # The body starts on the next line.
        rr_frame_step[rr_depth]=$((rr_step + 1))
        rr_frame_text[rr_depth]=''
      fi
      rr_frame_note[rr_depth]="$word"
      # Here it is only read; each call follows it.
      _rr_resume ''
      before=';'
      continue
    fi
    case "$text" in
      '(('*)
        # `((cd X; make); ...)` opens two groups, `((i++))` is arithmetic.
        [[ "$text" =~ ^\(\([A-Za-z_./-]+([[:space:]]+([$\"\'A-Za-z0-9_.~]|[/-][A-Za-z])|\)([^\)]|$)|$) ]] || break
        ;;&
      '('* | '{'[[:blank:]]* | '{')
        _rr_begin "$before"
        _rr_open "${text:0:1}" "$before" "$negated" "$text"
        text="${text:1}"
        negated=''
        before=';'
        continue
        ;;
      '!'[[:blank:]]*)
        if [ -n "$negated" ]; then negated=''; else negated=1; fi
        text="${text:1}"
        continue
        ;;
    esac
    if [[ "$text" =~ ^(if|while|until)([[:space:]]+|$) ]]; then
      word="${BASH_REMATCH[1]}"
      text="${text:${#BASH_REMATCH[0]}}"
      _rr_begin "$before"
      _rr_open "$word" "$before" "$negated" "$text"
      rr_frame_tested[rr_depth]=1
      negated=''
      before=';'
      continue
    fi
    if [[ "$text" =~ ^case[[:space:]]+(.*)[[:space:]]+in([[:space:]]|$) ]]; then
      word="${text#case}"
      word="${word%%[[:space:]]in[[:space:]]*}"
      [ "$word" != "${text#case}" ] || word="${word%[[:space:]]in}"
      text="${text:${#word}+7}"
      _trim_hook_fragment "$word" word
      _rr_begin "$before"
      _rr_open case "$before" "$negated"
      rr_frame_else[rr_depth]="$rr_in"
      rr_frame_note[rr_depth]=+
      word="${word//\"/}"
      ! _rr_is_variable "$word" || rr_frame_note[rr_depth]="+$_RR_NAME"
      negated=''
      before=';'
      continue
    fi
    if [[ "$text" =~ ^(time|coproc|builtin)([[:space:]]+|$) ]] ||
      [[ "$text" =~ ^(command)[[:space:]]+(cd|test|\[|exit|read|export|set|unset)[[:space:]] ]]; then
      text="${text:${#BASH_REMATCH[1]}}"
      continue
    fi
    break
  done
  # The brackets at its end that close a group.
  if [[ "$text" == *')'* && "$rr_depth" -gt "$rr_base" ]]; then
    _rr_closers "$text"
    closers="$_RR_CLOSERS"
    [ "$closers" -eq 0 ] || text="$_RR_BEFORE_CLOSER"
  fi
  if [ -z "$begun" ] && [ -n "$text" ]; then
    _rr_begin "$before"
    rr_log_in+=("$rr_in")
    last="$after"
    [ "$closers" -eq 0 ] || last=';'
    case "$negated$last" in 1* | '&&' | '||') tested=1 ;; esac
    _rr_simple "$1"
    [ -z "$negated" ] || _rr_swap ok bad
    case "$before:$last" in
      '|:'* | *':|' | *':&')
        # It runs in a shell of its own.
        ok="$rr_in"
        bad="$rr_in"
        ;;
    esac
    _rr_end "$ok" "$bad" "$negated"
    [ "$last" != '&' ] || _rr_resume "${rr_frame_list[rr_depth]}"
  else
    rr_log_in+=("$rr_ok")
  fi
  while [ "$closers" -gt 0 ]; do
    closers=$((closers - 1))
    last="$after"
    [ "$closers" -eq 0 ] || last=';'
    _rr_keyword ')' "$last" || break
  done
}

# Set kind to what matters about the command whose first word is $1, or to nothing.
_rr_kind() {
  kind=''
  case "$1" in
    [A-Za-z_]*=*) kind=assign ;;
    export | local | declare | typeset | readonly) kind=declare ;;
    cd | chdir | pushd | popd) kind='cd' ;;
    for | select) kind=for ;;
    read | mapfile | readarray) kind='read' ;;
    unset | mkdir | set | shift | printf) kind="$1" ;;
    exec | exit | return | break | continue) kind="$1" ;;
    '[' | '[[' | test) kind='test' ;;
    die | fail | fatal | abort | bail)
      # Without a definition here it is a command that does not exist, unless a file
      # with functions was read.
      [[ ! "$rr_all" =~ (^|[\;\&\|\(\{[:space:]])(source|\.)[[:space:]] ]] || kind='exit'
      ;;
  esac
  [ -z "${rr_body_from["${1:-?}"]+x}" ] || kind=call
}

# Set _RR_OUTER to what of text $1 this shell expands itself: without `$(...)`,
# `<(...)`, single quotes and what a backslash protects.
_rr_outer() {
  local rest="$1" piece
  _RR_OUTER=''
  while [[ "$rest" == *[\\\'\`]* || "$rest" == *[\$\<\>]'('* ]]; do
    piece="${rest%%[\\\'\`\(]*}"
    _RR_OUTER+="$piece"
    rest="${rest:${#piece}}"
    case "$rest" in
      \\*) rest="${rest:2}" ;;
      \'*\'*)
        rest="${rest:1}"
        rest="${rest#*\'}"
        ;;
      \`*\`*)
        rest="${rest:1}"
        rest="${rest#*\`}"
        ;;
      '('*)
        if [[ "$piece" == *[\$\<\>] ]]; then
          _rr_close "$rest" 0 '(' ')'
          rest="${rest:_RR_CLOSE+1}"
          _RR_OUTER="${_RR_OUTER%?}$_RR_EMPTY"
        else
          rest="${rest:1}"
        fi
        ;;
      *) rest="${rest:1}" ;;
    esac
  done
  _RR_OUTER+="$rest"
}

# Follow the simple command in the caller's variable text: set its variables ok and
# bad to the states after it. $1 is the whole fragment.
_rr_simple() {
  # The commands that matter; the others are not worth splitting into words.
  word="${text%%[[:space:]]*}"
  case "$word" in
    \\*) word="${word:1}" ;;
  esac
  _rr_kind "$word"
  # `: "${X:?}"`, in whatever command.
  if [ -n "$rr_state" ] && [[ "$text" =~ \$\{[A-Za-z0-9_]+:?[?=] ]]; then
    _rr_outer "$text"
    run="$_RR_OUTER"
    while [[ "$run" =~ \$\{([A-Za-z_][A-Za-z0-9_]*|[0-9])(:?[?=])([^}]*)\} ]]; do
      reading="${BASH_REMATCH[0]}"
      value="${BASH_REMATCH[1]}"
      _rr_expand "${reading//[\"\']/}"
      _rr_set "$value" "${_RR_VALUES[@]}"
      run="${run#*"$reading"}"
    done
  fi
  if [ -n "$kind" ] || [[ "$text" == *rm* || "$text" == *r\\m* ]]; then
    local -a rr_words=()
    _rr_split_words "$text"
    words=(${rr_words[@]+"${rr_words[@]}"})
  fi
  _rr_judge_fragment "$1"
  _rr_inner_shell
  ok="$rr_state"
  bad="$rr_state"
  # Nothing happens in a place that is never reached.
  [ -n "$rr_state" ] || return 0
  if [ "$kind" = assign ]; then
    # `X=1 command`: X is for the command only.
    for ((index = 0; index < ${#words[@]}; index++)); do [[ "${words[index]}" == [A-Za-z_]*=* ]] || break; done
    if [ "$index" -lt "${#words[@]}" ]; then
      words=("${words[@]:index}")
      word="${words[0]}"
      _rr_kind "$word"
    fi
  fi
  case "$kind" in
    assign | declare)
      _rr_assign_words
      ok="$rr_state"
      ;;
    cd)
      index=1
      while [[ "${words[index]:-}" == -[LPeq@]* || "${words[index]:-}" == -- ]]; do index=$((index + 1)); done
      if [ "${words[0]}" = popd ]; then
        run=popd
      else
        run="${words[index]-~}"
      fi
      _rr_cd "$run"
      ok="$rr_state"
      bad="$_RR_FAILED"
      ;;
    for) _rr_for ;;
    read)
      for run in ${words[@]+"${words[@]:1}"}; do
        [[ ! "$run" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || _rr_set "$run" "$_RR_EMPTY"
      done
      ok="$rr_state"
      bad="$rr_state"
      ;;
    printf)
      [ "${words[1]:-}" != -v ] || [[ ! "${words[2]:-}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || _rr_printed "${words[2]}" "${words[@]:3}"
      ok="$rr_state"
      bad="$rr_state"
      ;;
    mkdir)
      # In both states: one that fails for another reason than that the folder is
      # there is rare enough.
      _rr_make
      ok="$rr_state"
      bad="$rr_state"
      ;;
    unset)
      for run in ${words[@]+"${words[@]:1}"}; do
        if [ "${words[1]}" = -f ] && [ -n "${rr_body_from["$run"]+x}" ]; then rr_body_to["$run"]=-1; fi
        [[ ! "$run" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || _rr_set "$run" ''
      done
      ok="$rr_state"
      bad="$rr_state"
      ;;
    shift | set) _rr_options ;;
    test)
      local rr_true rr_false
      _rr_test "${words[@]}"
      ok="$rr_true"
      bad="$rr_false"
      ;;
    call) _rr_call "$word" "${words[@]:1}" ;;
    exec)
      # With redirections alone it goes on.
      if [ "${#words[@]}" -gt 1 ] && [[ "${words[*]:1}" != -* || "${#words[@]}" -gt 2 ]]; then
        ok=''
        bad=''
      fi
      ;;
    exit)
      if _rr_find_frame '('; then
        # For a subshell only that it can end well.
        [[ "${words[1]:-0}" == [1-9]* ]] || _rr_leave "$_RR_FRAME" "$rr_state"
      fi
      ok=''
      bad=''
      ;;
    return)
      if _rr_find_frame call; then
        [[ "${words[1]:-\$}" == [1-9]* ]] || _rr_leave "$_RR_FRAME" "$rr_state"
        if [[ "${words[1]:-\$}" != 0 ]]; then
          _rr_join "${rr_frame_else[_RR_FRAME]}" "$rr_state"
          rr_frame_else[_RR_FRAME]="$_RR_JOINED"
        fi
        ok=''
        bad=''
      fi
      # Outside a function Bash only complains, and goes on.
      ;;
    break | continue)
      if _rr_find_frame '[fwu][ohn][rit]*'; then
        if [ "$kind" = break ]; then
          _rr_leave "$_RR_FRAME" "$rr_state"
        else
          _rr_join "${rr_frame_next[_RR_FRAME]}" "$rr_state"
          rr_frame_next[_RR_FRAME]="$_RR_JOINED"
        fi
        ok=''
        bad=''
      fi
      ;;
  esac
  case "$word" in
    true | : | echo) bad='' ;;
    false) ok='' ;;
  esac
}

# Note the state in which the shell of `X=1 bash -c '...'` or `env X=1 sh -c '...'`
# starts, if _rr_simple has one: with the variables set in front of it.
_rr_inner_shell() {
  local state="$rr_state" name front
  local shell='^(.*[[:space:]/(])?(bash|dash|ksh|zsh|sh)[[:space:]]+(-[^[:space:]]*[[:space:]]+)*-[A-Za-z]*c'
  local -a rr_words=()
  [ -n "$rr_state" ] && [[ "$text" == *=* && "$text" =~ $shell ]] || return 0
  # Only what is in front of that shell in the same command: it can stand within
  # `$(...)`.
  front="${BASH_REMATCH[1]}"
  front="${front##*[\(\`\;\&\|]}"
  _rr_split_words "$front"
  for name in ${rr_words[@]+"${rr_words[@]}"}; do
    [[ "$name" != [A-Za-z_]*=* ]] || _rr_assign "$name" || :
  done
  rr_log_in[${#rr_log_in[@]} - 1]="$rr_state"
  rr_state="$state"
}

# Give variable $1 what `printf -v` prints for format $2 and arguments $3...
_rr_printed() {
  local word text='' value
  local -a values=()
  for word in "${@:2}"; do text+="$word"; done
  if [[ "$text" == *[\$\`]* || "$text" != *[A-Za-z0-9_/.]* ]]; then value="$_RR_EMPTY"; else value="$_RR_SOME"; fi
  # Only a text of its own says that something is printed.
  [[ "${2:-}" != *[!%s\\n]* ]] || value="$_RR_SOME"
  _rr_set "$1" "$value"
}

# The assignments of _rr_simple.
_rr_assign_words() {
  bad="$rr_state"
  reading=''
  for ((index = 0; index < ${#words[@]}; index++)); do
    word="${words[index]}"
    if [ -n "$reading" ]; then
      # Only the last one of several gives the status.
      _rr_join "$rr_state" "$reading"
      rr_state="$_RR_JOINED"
      reading=''
    fi
    if [ "$kind" = declare ]; then
      [ "$index" -gt 0 ] || continue
      case "$word" in
        [-+]*) continue ;;
        *=*) ;;
        *)
          if [ "${words[0]}" = local ]; then _rr_set "$word" ''; fi
          _rr_note_local "$word"
          continue
          ;;
      esac
      _rr_note_local "${word%%[=+[]*}"
    fi
    _rr_assign "$word" || break
    reading="$_RR_FAILED"
  done
  # Only the status of `X=$(...)` alone is that of the substitution: `X=1` and
  # `export X=$(...)` always work.
  if [ "$index" -lt "${#words[@]}" ]; then
    bad="$rr_state"
  elif [[ "$text" != *[\$\<\>]'('* && "$text" != *'`'* ]]; then
    bad=''
  elif [ "$kind" = assign ]; then
    bad="$reading"
  elif [ -n "$reading" ]; then
    _rr_join "$rr_state" "$reading"
    rr_state="$_RR_JOINED"
    bad="$rr_state"
  fi
}

# Note that the function that is open has variable $1 for itself.
_rr_note_local() {
  [ "${words[0]}" != export ] && [ "${words[0]}" != readonly ] && _rr_find_frame call || return 0
  rr_frame_note[_RR_FRAME]+="$1 "
}

# The `for` of _rr_simple: open its frame.
_rr_for() {
  local reading run word literal=1 state="$rr_state"
  local -a found=() list=(${words[@]+"${words[@]:3}"})
  local quoted
  _rr_open for "$before" "$negated"
  negated=''
  before=';'
  if [[ "${words[1]:-}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
    # `for x;` takes the arguments.
    if [ "${words[2]:-}" != in ]; then
      list=('$@')
      text+=' "$@"'
    fi
    for run in ${list[@]+"${list[@]}"}; do
      _agentguard_deadline_ok || break
      [[ "$run" != *[\$\`*?[]* ]] || literal=''
      _rr_braces "$run"
      for word in "${_RR_BRACED[@]}"; do
        _rr_expand "$word"
        # An empty word is no word, so the loop does not run for it, unless it
        # stands in quotes. A list without elements has no round at all.
        quoted=''
        [[ "$text" != *"\"$word\""* && "$word" != *'""'* ]] || quoted=1
        [ -z "$_RR_NONE" ] || [[ "$word" != *@* ]] || continue
        for reading in "${_RR_VALUES[@]}"; do
          if [ -z "$quoted" ]; then
            [ -n "$reading" ] || continue
            [ "$reading" != "$_RR_EMPTY" ] || reading="$_RR_SOME"
          fi
          found+=("$reading")
        done
      done
      [ "${#found[@]}" -le "$_RR_MAX_VALUES" ] || break
    done
    if [ "${#found[@]}" -eq 0 ]; then
      found=("$_RR_SOME")
      literal=''
    fi
    _rr_set "${words[1]}" "${found[@]}"
  else
    literal=''
  fi
  # With names in the list it runs at least once.
  [ -n "$literal" ] || rr_frame_else[rr_depth]="$state"
  rr_op=';'
  rr_carry=''
  ok="$rr_state"
  bad=''
}

# The `set` and `shift` of _rr_simple.
_rr_options() {
  local sign=''
  if [ "$kind" = shift ]; then
    run="${words[1]:-1}"
    [[ "$run" == [1-9] ]] || run=9
    _rr_shift "$run"
  else
    for run in ${words[@]+"${words[@]:1}"}; do
      case "$sign$run" in
        --)
          # Other arguments.
          _rr_shift 9
          break
          ;;
        -errexit) _rr_note -e ;;
        +errexit) _rr_put -e "$_RR_OR" ;;
        [-+][a-z]*) ;;&
        -*e*) [ -n "$sign" ] || _rr_note -e ;;
        +*e*) [ -n "$sign" ] || _rr_put -e "$_RR_OR" ;;
      esac
      # The next word is the name of an option.
      case "$sign:$run" in :-*o) sign=- ;; :+*o) sign=+ ;; *) sign='' ;; esac
    done
  fi
  ok="$rr_state"
  bad=''
}

# Judge the `rm` in the words of _rr_simple, if there is one, in rr_state. $1 is
# the fragment as the guards list it.
_rr_judge_fragment() {
  local rr_loose="$rr_loose"
  [ "${#words[@]}" -gt 0 ] && [[ " ${words[*]}" =~ [[:space:]/\\]rm([[:space:]]|$) ]] || return 0
  _fragment_command_index_from_words "${words[@]}" || return 0
  index="$_FRAGMENT_COMMAND_INDEX"
  _word_matches_command "${words[index]:-}" rm || return 0
  # In a place that is never reached only the plain words count.
  [ -n "$rr_state" ] || rr_loose=1
  # Also as it was before its parts were joined again (_rr_is_glued).
  rr_judged+="$1"$'\n'"${1%%>&*}>"$'\n'"${1%% &>*}"$'\n'"${1%%>|*}>"$'\n'
  _rr_judge_command "$index" "${words[@]}"
  # The other reading: a redirection right behind a word.
  if [[ "$text" == *[\<\>]* ]] && _fragment_joined "$text" reading; then
    _rr_split_words "$reading"
    [ "${#rr_words[@]}" -le "$index" ] || _rr_judge_command "$index" "${rr_words[@]}"
  fi
}

# Set _RR_OPERATOR to the operator within $1, the text between two commands.
_rr_operator() {
  case "$1" in
    *';;'*) _RR_OPERATOR=';;' ;;
    *';&'*) _RR_OPERATOR=';&' ;;
    *'&&'*) _RR_OPERATOR='&&' ;;
    *'||'*) _RR_OPERATOR='||' ;;
    *'|'*) _RR_OPERATOR='|' ;;
    *'&'*) _RR_OPERATOR='&' ;;
    # `;`, a new line, or the end of the text.
    *) _RR_OPERATOR=';' ;;
  esac
}

# Whether text $1 is only a part of a command: the splitter also cuts at a `|`
# within `$(...)`, at the `&&` of `[[ ... ]]` and at a new line in an array.
_rr_is_cut() {
  local text="$1" opened closed
  if [[ "$text" == *'[[ '* && "$text" != *' ]]'* ]]; then
    [[ "$text" =~ (^|[[:space:]\(\!])\[\[[[:space:]] ]]
    return
  fi
  [[ "$text" == *[\$\<\>=]'('* ]] || return 1
  # Without the bracket of a subshell in front of it.
  text="(${text#*[\$\<\>=]\(}"
  opened="${text//[!(]/}"
  closed="${text//[!)]/}"
  [ "${#opened}" -gt "${#closed}" ]
}

# Whether text $2 goes on with the redirection at the end of text $1: the splitter
# also cuts at the `&` of `2>&1` and `&>log`, and at the `|` of `>|log`.
_rr_is_glued() {
  [[ "$1" == *[\<\>] && "$2" == [\&\|]* || "$2" =~ ^[[:space:]]*\&\> ]]
}

# Whether text $1 has one of the words $2 (between blanks each).
_rr_has_word() {
  local IFS=$' \t(){};' word
  for word in $1; do [[ "$2" != *" $word "* ]] || return 0; done
  return 1
}

# Follow the commands of rr_text in the order they run. The splitter lists each
# command where it stands, and after that what it holds: the commands of a
# `$(...)`, of `bash -c '...'`, or of a function's body. Those run in a shell of
# their own as far as this check is concerned, so what they set ends with them.
_rr_follow_fragments() {
  local index=0 count=${#fragments[@]} fragment pos=0 last=0 before=';' after=';' part text word plain=''
  local -a inside=() rr_log_text=() rr_log_in=()
  # What follows the last `rm` does not matter, unless something is followed again:
  # up to the end of a loop, the call of a function, or a group behind which it
  # turns out that `set -e` does not count.
  local called='' rest="$rr_text" loops=0
  while [[ "$rest" =~ (^|[[:space:]\;\&\|\(\{])([A-Za-z_][A-Za-z0-9_:.-]*)[[:space:]]*\(\)(.*)$ || "$rest" =~ (^|[[:space:]\;])function[[:space:]]+([A-Za-z_][A-Za-z0-9_:.-]*)(.*)$ ]]; do
    called+=" ${BASH_REMATCH[2]} "
    rest="${BASH_REMATCH[3]}"
  done
  for (( ; count > 0; count--)); do
    case "${fragments[count - 1]}" in *rm* | *r\\m*) break ;; esac
  done
  for ((index = count; index < ${#fragments[@]}; index++)); do
    fragment="${fragments[index]}"
    case "$fragment" in
      do | do[[:space:]]*) loops=$((loops + 1)) ;;
      'done'*) if [ "$loops" -gt 0 ]; then loops=$((loops - 1)); else count=$((index + 1)); fi ;;
      *[\)\}]*) [[ "$rr_text" != *[[:space:]]-*e* ]] || count=$((index + 1)) ;;
    esac
    [ -z "$called" ] || ! _rr_has_word "$fragment" "$called" || count=$((index + 1))
  done
  index=0
  _rr_skip_gap 0
  pos="$_RR_AT"
  while [ "$index" -lt "$count" ]; do
    fragment="${fragments[index]}"
    index=$((index + 1))
    # A lone mark ends the block of one command line.
    case "$fragment" in '' | $'\1') continue ;; esac
    if [ "${rr_text:pos:${#fragment}}" != "$fragment" ] || ! _rr_ends_at $((pos + ${#fragment})); then
      inside+=("$fragment")
      continue
    fi
    [ -z "$_RECURSIVE_RM_REFUSAL" ] || return 0
    _agentguard_deadline_ok || return 0
    last=$((pos + ${#fragment}))
    part="$fragment"
    _rr_skip_gap "$last"
    while [ "$index" -lt "${#fragments[@]}" ] && { _rr_is_glued "$part" "${rr_text:last:8}" || _rr_is_cut "$part"; } &&
      [ -n "${fragments[index]}" ] && [ "${rr_text:_RR_AT:${#fragments[index]}}" = "${fragments[index]}" ]; do
      last=$((_RR_AT + ${#fragments[index]}))
      index=$((index + 1))
      part="${rr_text:pos:last-pos}"
      _rr_skip_gap "$last"
    done
    after="$_RR_OPERATOR"
    pos="$_RR_AT"
    # One that stands alone, changes nothing and holds no other command is not worth
    # a step.
    text="$part"
    # Without a state a function is only being read, and there `make` decides whether
    # a call of it works. One such command in a row is enough for that.
    if [ "$before$after" = ';;' ] && [ "$rr_ok" = "$rr_bad" ] && [[ "$text" != *[\$\<\>]'('* && "$text" != *'`'* && "$text" != *sh[[:space:]]*-* ]] && ! _rr_matters; then
      [ -z "$rr_ok$plain" ] || continue
      [ "$word" = echo ] || plain=1
    else
      plain=''
    fi
    _rr_follow_step "$part" "$before" "$after"
    before="$after"
  done
  _rr_follow_uncalled
  [ "${#inside[@]}" -eq 0 ] || _rr_follow_inside
}

# Whether a command of rr_text can end at position $1: `git status` is no command of
# its own in `git status --short`.
_rr_ends_at() {
  case "${rr_lines:$1:1}" in '' | [\;\&\|\)] | $'\n') return 0 ;; esac
  [[ "${rr_lines:$1:200}" =~ ^[[:blank:]]*([\;\&\|]|$'\n'|$|[0-9]*[\<\>]) ]]
}

# Set _RR_AT to the first position from $1 on in rr_text that is no operator or
# blank, and _RR_OPERATOR to the operator before it.
_rr_skip_gap() {
  local gap=''
  _RR_AT="$1"
  while [[ "${rr_text:_RR_AT:64}" =~ ^[[:space:]\;\&\|]+ ]]; do
    gap+="${BASH_REMATCH[0]}"
    _RR_AT=$((_RR_AT + ${#BASH_REMATCH[0]}))
  done
  _rr_operator "$gap"
}

# Follow the commands `inside`, which the commands in rr_log_text hold, each from
# the state in which the command around it starts, and forget afterwards what they
# set. A command within another one can hold commands itself (`$(bash -c ...)`), so
# the levels are a stack: the text of the command around, what is left of it to
# read, and where the level began.
_rr_follow_inside() {
  local fragment gap after number index next=0 level=0 holder rest separator pass
  local ok="$rr_ok" bad="$rr_bad" early="$rr_early" rr_last="$rr_last" rr_op="$rr_op" rr_in="$rr_in" rr_carry="$rr_carry"
  local rr_base="$rr_base" rr_depth="$rr_depth" rr_shell_base="$rr_shell_base"
  local -a texts=(${rr_log_text[@]+"${rr_log_text[@]}"}) states=(${rr_log_in[@]+"${rr_log_in[@]}"}) rr_log_text=() rr_log_in=()
  local -a around=('') region=('') level_ok=() level_bad=() level_early=() level_depth=() level_base=() level_shell=()
  [[ "${inside[*]}" == *r*m* ]] || return 0
  for ((number = 0; number < ${#inside[@]}; number++)); do
    fragment="${inside[number]}"
    _agentguard_deadline_ok || break
    # In `(bash -c 'a')` the splitter lists `a)`, which stands nowhere in the text.
    if [[ "$fragment" == *')' && "${texts[*]-}" != *"$fragment"* ]]; then
      rr_judged+="$fragment"$'\n'
      while [[ "$fragment" == *')' ]]; do fragment="${fragment%')'}"; done
    fi
    while [ "$level" -gt 0 ] && [[ "${around[level]}" != *"$fragment"* ]]; do
      rr_depth="${level_depth[level]}"
      rr_base="${level_base[level]}"
      rr_shell_base="${level_shell[level]}"
      _rr_resume "${level_ok[level]}"
      rr_bad="${level_bad[level]}"
      rr_early="${level_early[level]}"
      level=$((level - 1))
    done
    if [[ "${region[level]}" != *"$fragment"* ]]; then
      # It is not the next one here. The command that holds it: one that was
      # followed on some level, or else the next one outside.
      holder=''
      for ((index = ${#rr_log_text[@]} - 1; index >= 0; index--)); do
        [[ "${rr_log_text[index]}" == *"$fragment"* && "${rr_log_text[index]}" == *[\(\`\'\"]* && "${rr_log_text[index]}" != "$fragment" ]] || continue
        holder="${rr_log_text[index]}"
        rest="${rr_log_in[index]}"
        break
      done
      if [ -z "$holder" ]; then
        # A function's body is there twice: as it was read, without a state, and as
        # it was called.
        for ((pass = 0; pass < 3; pass++)); do
          for ((index = pass == 0 ? next : 0; index < ${#texts[@]}; index++)); do
            [[ "${texts[index]}" == *"$fragment"* ]] || continue
            [ "$pass" -eq 2 ] || [ -n "${states[index]}" ] || continue
            [ "$pass" -gt 0 ] || next=$((index + 1))
            holder="${texts[index]}"
            rest="${states[index]}"
            break 2
          done
        done
      fi
      if [ -n "$holder" ]; then
        level=$((level + 1))
        around[level]="$holder"
        region[level]="$holder"
        level_ok[level]="$rr_ok"
        level_bad[level]="$rr_bad"
        level_early[level]="$rr_early"
        level_depth[level]="$rr_depth"
        level_base[level]="$rr_base"
        level_shell[level]="$rr_shell_base"
        # `set -e` does not go into another shell.
        rr_state="$rest"
        if [ -n "$rr_state" ]; then
          _rr_drop -e
          [[ ! "$holder" =~ (^|[[:space:]/])(bash|dash|ksh|zsh|sh)[[:space:]]+-[A-Za-z]*e ]] || _rr_note -e
        fi
        rr_in="$rr_state"
        _rr_open inside ';' ''
        rr_frame_tested[rr_depth]=''
        rr_base="$rr_depth"
        rr_shell_base="$rr_depth"
      fi
    fi
    gap=''
    after=''
    rest="${region[level]}"
    if [[ "$rest" == *"$fragment"* ]]; then
      gap="${rest%%"$fragment"*}"
      rest="${rest:${#gap}+${#fragment}}"
      [[ "$gap" =~ [[:space:]\;\&\|]*$ ]]
      gap="${BASH_REMATCH[0]}"
      while [ $((number + 1)) -lt "${#inside[@]}" ] && { _rr_is_glued "$fragment" "$rest" || _rr_is_cut "$fragment"; }; do
        [[ "$rest" =~ ^[[:space:]\;\&\|]+ ]] || break
        separator="${BASH_REMATCH[0]}"
        [ "${rest:${#separator}:${#inside[number + 1]}}" = "${inside[number + 1]}" ] || break
        number=$((number + 1))
        fragment+="$separator${inside[number]}"
        rest="${rest:${#separator}+${#inside[number]}}"
      done
      region[level]="$rest"
      [[ "$rest" =~ ^[[:space:]\;\&\|]* ]]
      after="${BASH_REMATCH[0]}"
    fi
    _rr_operator "$gap"
    gap="$_RR_OPERATOR"
    _rr_operator "$after"
    _rr_follow_step "$fragment" "$gap" "$_RR_OPERATOR"
  done
  rr_ok="$ok"
  rr_bad="$bad"
  rr_early="$early"
}

# Set fragments to the lines of text $1 that are not empty. A here-string for
# `mapfile` would write a file each time.
_rr_split_lines() {
  local IFS=$'\n'
  # shellcheck disable=SC2206 # Only new lines split it.
  fragments=($1)
}

# Set _RECURSIVE_RM_REFUSAL to why command text $1 is refused, or to nothing.
# $2... are its fragments whose command is `rm`, as the guards list them.
_recursive_rm_check() {
  # Texts are split into words here, and no word is a name of files.
  local glob=''
  [[ $- == *f* ]] || glob=1
  set -f
  _rr_check "$@"
  [ -z "$glob" ] || set +f
}

_rr_check() {
  local text="$1" fragment index
  shift
  local rr_all="$text" rr_home rr_text rr_lines rr_state rr_loose='' rr_comment='' rr_protected='' rr_judged=$'\n'
  local rr_ok rr_bad='' rr_early='' rr_last='' rr_op=';' rr_in rr_carry='' rr_alive rr_start rr_depth=0 rr_base=0 rr_shell_base=0
  # Steps that are followed again: a loop within a loop within a call multiplies them.
  local rr_step=0 rr_budget=1000 rr_calling=0 rr_uncalled=''
  local -A rr_seen=() rr_called=() rr_body_from=() rr_body_text=() rr_body_to=()
  local -a rr_wild=() rr_words=() fragments=() rr_step_text=() rr_step_before=() rr_step_after=()
  local -a rr_frame_kind=('') rr_frame_op=('') rr_frame_in=('') rr_frame_carry=('') rr_frame_piped=('') rr_frame_negated=('')
  local -a rr_frame_tested=('') rr_frame_outside=('') rr_frame_step=(0) rr_frame_text=('') rr_frame_else=('') rr_frame_left=('')
  local -a rr_frame_next=('') rr_frame_skipped=('') rr_frame_note=('') rr_frame_list=('')
  _RECURSIVE_RM_REFUSAL=''
  _rr_normalize rr_home "${HOME:-/}"
  _rr_normalize rr_state "$PWD"
  rr_start="$_RR_START${rr_state//$'\n'/ }$_RR_START"
  rr_state="$rr_start$_RR_OR"$'\n'
  rr_ok="$rr_state"
  rr_in="$rr_state"
  rr_alive="$rr_state"

  # A full path without a variable is the same wherever the command stands.
  local full='^([^[:space:]]+[[:space:]]+)*rm([[:space:]]+(-[A-Za-z-]+|"?/[^[:space:]]*|[0-9]?>(/dev/null|&[0-9])))+[[:space:]]*$'
  index="$#"
  for fragment in "$@"; do
    [[ "$fragment" != *[\$\`\\]* && "$fragment" =~ $full ]] || break
    index=$((index - 1))
  done
  if [ "$#" -eq 0 ] || [ "$index" -gt 0 ]; then
    _hook_load_all_fragments "$text"
    rr_lines="$_HOOK_CODE_SCAN_TEXT"
    rr_text="${rr_lines//$'\n'/ }"
    _rr_split_lines "$_HOOK_CODE_SCAN"
    # Bytes, so that a position in a long text costs nothing. Not with `local`:
    # Bash warns when it puts back a locale that is not installed, and hiding what
    # the whole function prints would hide an internal error, too.
    local locale="${LC_ALL-}" locale_set="${LC_ALL+1}"
    LC_ALL=C
    _rr_follow_fragments
    { if [ -n "$locale_set" ]; then LC_ALL="$locale"; else unset LC_ALL; fi; } 2>/dev/null
  fi

  # What the guards found besides that is judged by itself.
  rr_loose=1
  rr_state=''
  for fragment in "$@"; do
    [ -z "$_RECURSIVE_RM_REFUSAL" ] || return 0
    _agentguard_deadline_ok || return 0
    [[ "$rr_judged" != *$'\n'"$fragment"$'\n'* ]] || continue
    # What follows a `#` is most likely a comment.
    rr_comment=''
    [[ "$fragment" != *[[:space:]]'#'* ]] || rr_comment=1
    _rr_split_words "$fragment"
    [ "${#rr_words[@]}" -gt 0 ] || continue
    _fragment_command_index_from_words "${rr_words[@]}" || continue
    index="$_FRAGMENT_COMMAND_INDEX"
    _word_matches_command "${rr_words[index]:-}" rm || continue
    _rr_judge_command "$index" "${rr_words[@]}"
  done
}

_RECURSIVE_RM_MODULE_READY=1
