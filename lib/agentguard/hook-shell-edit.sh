# shellcheck shell=bash
# hook-shell-edit.sh — find files a shell command rewrote in place.
#
# Agents often change files through the shell instead of their edit tools: a
# Python heredoc that writes a file, `sed -i`, or `perl -i`. Those writes skip
# the edit hooks' lint, so agent-hook-post-bash asks this module which files
# such a command wrote and lints them the way post-edit does
# (hook-edit-lint.sh).
#
# Detection reads the command text only and keeps to literal paths: it never
# runs, expands, or evaluates anything from the command. Paths built at run
# time (variables, globs, substitutions, f-strings, string arithmetic) are not
# found. A miss costs only the lint the edit tools would have given; a wrong
# hit lints a file the command did not change, which is harmless. Files under
# a temp directory are skipped (agents keep scratch there), as are paths that
# do not name an existing regular file once the command has run.
#
# hook-helpers.sh sources this file on first use through
# _hook_load_shell_edit, after post-bash's builtin prefilter matched, so other
# commands never parse it. It loads the command classifier for its fragment
# splitter and word scanner. Everything here must run under Bash 3.2 (macOS
# /bin/bash): no mapfile, associative arrays, or namerefs.
# Requires hook-helpers.sh. Sourcing defines functions and constants only.

# At most this many files are linted per command. A substitution across a
# tree can name hundreds of files, and lint shares one time budget per hook.
_HOOK_SHELL_EDIT_MAX=10

# Lines longer than this are not scanned for Python writes: the scan trims a
# matched prefix per hit, which is quadratic in the line length, and the
# writes it looks for sit on short source lines.
_HOOK_SHELL_EDIT_LINE_MAX=4096

# Seconds detection may take before it stops with what it found. Ordinary
# edit commands take milliseconds.
_HOOK_SHELL_EDIT_SECONDS=3

# Set by _hook_shell_edit_files: the newline-separated absolute paths of the
# existing regular files the command wrote, first-seen order, at most
# _HOOK_SHELL_EDIT_MAX of them.
_HOOK_SHELL_EDIT_FILES=''

# Python write patterns. A path is a plain string literal (optionally r/u/b
# prefixed); `{` excludes f-strings and format templates. A write mode is any
# mode with w, a, x, or +.
_shell_edit_q="[\"']"
_shell_edit_lit="[rRuUbB]?${_shell_edit_q}([^\"'{}]+)${_shell_edit_q}"
_shell_edit_name='[A-Za-z_][A-Za-z0-9_]*'
# `name = 'path'` or `name = Path('path')`, so `open(name, 'w')` and
# `name.write_text(...)` resolve to it.
_SHELL_EDIT_RE_ASSIGN="(^|[;[:space:]])(${_shell_edit_name})[[:space:]]*=[[:space:]]*((pathlib\\.)?Path\\([[:space:]]*)?${_shell_edit_lit}"
# open('path', 'w') or open(name, mode='w'), also io.open and codecs.open.
_SHELL_EDIT_RE_OPEN="open\\([[:space:]]*(${_shell_edit_lit}|${_shell_edit_name})[[:space:]]*,[[:space:]]*(mode[[:space:]]*=[[:space:]]*)?[rRbB]?${_shell_edit_q}([rwaxbtU+]+)${_shell_edit_q}"
# Path('path').write_text(...) / .write_bytes(...).
_SHELL_EDIT_RE_PATH_WRITE="Path\\([[:space:]]*${_shell_edit_lit}[[:space:]]*\\)\\.write_(text|bytes)[[:space:]]*\\("
# name.write_text(...) / name.write_bytes(...).
_SHELL_EDIT_RE_NAME_WRITE="(^|[^A-Za-z0-9_.])(${_shell_edit_name})\\.write_(text|bytes)[[:space:]]*\\("
unset _shell_edit_q _shell_edit_lit _shell_edit_name

# Whether absolute path $1 is under a temp directory: /tmp, /var/tmp (and
# their macOS /private forms), or $TMPDIR.
_shell_edit_is_temp() {
  local dir tmpdir="${TMPDIR:-}"
  while [[ "$tmpdir" == */ ]]; do tmpdir="${tmpdir%/}"; done
  for dir in /tmp /var/tmp /private/tmp /private/var/tmp "$tmpdir"; do
    [ -n "$dir" ] || continue
    case "$1" in
      "$dir"/*) return 0 ;;
    esac
  done
  return 1
}

# Keep path word $1, resolved against directory $2 (empty when the command
# changed into a directory this module could not resolve), when it names an
# existing regular file outside the temp directories. Words that would need
# shell expansion are not literal paths and are dropped. Returns 1 once the
# cap is reached, so callers stop scanning.
_shell_edit_add() {
  local word="$1" base="$2" target
  [ "$_shell_edit_count" -lt "$_HOOK_SHELL_EDIT_MAX" ] || return 1
  # Every literal candidate forks a normalization below, so thousands of
  # operands (`sed -i ... f1 ... f20000`) must also stop at the deadline.
  _agentguard_deadline_ok || return 1
  case "$word" in
    '' | - | *'$'* | *'`'* | *'*'* | *'?'* | *'['* | *$'\n'*) return 0 ;;
    "~") return 0 ;;
    "~"/*) target="$HOME/${word#"~/"}" ;;
    "~"*) return 0 ;;
    /*) target="$word" ;;
    *)
      [ -n "$base" ] || return 0
      target="$base/$word"
      ;;
  esac
  target=$(_normalize_path_lexically "$target")
  [ -f "$target" ] || return 0
  ! _shell_edit_is_temp "$target" || return 0
  case $'\n'"$_HOOK_SHELL_EDIT_FILES"$'\n' in
    *$'\n'"$target"$'\n'*) return 0 ;;
  esac
  _HOOK_SHELL_EDIT_FILES+="${_HOOK_SHELL_EDIT_FILES:+$'\n'}$target"
  _shell_edit_count=$((_shell_edit_count + 1))
  [ "$_shell_edit_count" -lt "$_HOOK_SHELL_EDIT_MAX" ]
}

# Fill _shell_edit_words with the de-quoted words of fragment $1, using the
# classifier's scanner. A read loop rather than mapfile, for Bash 3.2.
_shell_edit_split() {
  local stream word
  _shell_edit_words=()
  _fragment_tokens_scan "$1" stream
  while IFS= read -r word; do
    _shell_edit_words+=("$word")
  done <<<"${stream%$'\n'}"
  # An empty stream reads as one empty word.
  [ -n "$stream" ] || _shell_edit_words=()
}

# Index in _shell_edit_words of the command word, past assignments and the
# wrappers agents put in front of an edit, or -1.
_shell_edit_command_index() {
  local i=0 word n=${#_shell_edit_words[@]}
  _shell_edit_cmd=-1
  while [ "$i" -lt "$n" ]; do
    word="${_shell_edit_words[i]}"
    case "$word" in
      [A-Za-z_]*=*)
        [[ "$word" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]] || break
        ;;
      command | builtin | nohup | exec | time) ;;
      env)
        # env's own options; -u and -C take a value.
        while [ $((i + 1)) -lt "$n" ]; do
          case "${_shell_edit_words[i + 1]}" in
            -u | -C | --unset | --chdir) i=$((i + 2)) ;;
            -*) i=$((i + 1)) ;;
            *) break ;;
          esac
        done
        ;;
      *) break ;;
    esac
    i=$((i + 1))
  done
  [ "$i" -lt "$n" ] && _shell_edit_cmd=$i
}

# Whether word $1 is a redirection. Sets _shell_edit_redir_arg when the
# operator stands alone, so its target is the next word.
_shell_edit_redirection() {
  _shell_edit_redir_arg=''
  [[ "$1" =~ ^[0-9]*(\>\>|\>\||\>\&|\<\<\<|\<\<-|\<\<|\<\>|\<\&|\>|\<)|^\&\>\>? ]] || return 1
  [ "${#BASH_REMATCH[0]}" -lt "${#1}" ] || _shell_edit_redir_arg=1
  return 0
}

# Paths a `sed` command edits in place, from _shell_edit_words starting after
# the command word at $1, resolved against $2. Both GNU and BSD spellings:
# `-i`, `-i.bak`, `-Ei`, `--in-place[=SUF]`, and BSD's separate suffix
# (`-i ''`, `-i .bak`). After a bare `-i`, an empty word or one shaped like a
# backup suffix is taken as BSD's suffix; anything else is GNU's script.
# The first operand is the script unless -e, -f, or their long forms gave one.
_shell_edit_sed() {
  local i="$1" base="$2" n=${#_shell_edit_words[@]} word in_place='' script='' rest ch k
  local -a operands=()
  while [ "$i" -lt "$n" ]; do
    word="${_shell_edit_words[i]}"
    i=$((i + 1))
    if _shell_edit_redirection "$word"; then
      [ -z "$_shell_edit_redir_arg" ] || i=$((i + 1))
      continue
    fi
    case "$word" in
      --)
        while [ "$i" -lt "$n" ]; do
          operands+=("${_shell_edit_words[i]}")
          i=$((i + 1))
        done
        ;;
      --in-place | --in-place=*) in_place=1 ;;
      --expression=* | --file=*) script=1 ;;
      --expression | --file)
        script=1
        i=$((i + 1))
        ;;
      --line-length) i=$((i + 1)) ;;
      --*) ;;
      -?*)
        rest="${word#-}"
        k=0
        while [ "$k" -lt "${#rest}" ]; do
          ch="${rest:k:1}"
          k=$((k + 1))
          case "$ch" in
            i)
              in_place=1
              # GNU: the rest of the cluster is the suffix. BSD: a bare
              # trailing `i` takes the next word as the suffix.
              if [ "$k" -ge "${#rest}" ] && [ "$i" -lt "$n" ]; then
                case "${_shell_edit_words[i]}" in
                  '') i=$((i + 1)) ;;
                  .*[!A-Za-z0-9_.~-]*) ;;
                  .*) i=$((i + 1)) ;;
                esac
              fi
              break
              ;;
            e | f)
              script=1
              [ "$k" -lt "${#rest}" ] || i=$((i + 1))
              break
              ;;
            l)
              [ "$k" -lt "${#rest}" ] || i=$((i + 1))
              break
              ;;
          esac
        done
        ;;
      *) operands+=("$word") ;;
    esac
  done
  [ -n "$in_place" ] || return 0
  k=0
  [ -n "$script" ] || k=1
  while [ "$k" -lt "${#operands[@]}" ]; do
    _shell_edit_add "${operands[k]}" "$base" || return 1
    k=$((k + 1))
  done
}

# Paths a `perl -i` command edits in place, from _shell_edit_words starting
# after the command word at $1, resolved against $2. `-i` may sit in a
# cluster (`-pi`, `-0pi`, `-i.bak`); the rest of its cluster is the backup
# suffix. Without -e or -E the first operand is the script file.
_shell_edit_perl() {
  local i="$1" base="$2" n=${#_shell_edit_words[@]} word in_place='' script='' rest ch k
  local -a operands=()
  while [ "$i" -lt "$n" ]; do
    word="${_shell_edit_words[i]}"
    i=$((i + 1))
    if _shell_edit_redirection "$word"; then
      [ -z "$_shell_edit_redir_arg" ] || i=$((i + 1))
      continue
    fi
    case "$word" in
      --)
        while [ "$i" -lt "$n" ]; do
          operands+=("${_shell_edit_words[i]}")
          i=$((i + 1))
        done
        ;;
      -?*)
        rest="${word#-}"
        k=0
        while [ "$k" -lt "${#rest}" ]; do
          ch="${rest:k:1}"
          k=$((k + 1))
          case "$ch" in
            i)
              in_place=1
              break
              ;;
            e | E)
              script=1
              [ "$k" -lt "${#rest}" ] || i=$((i + 1))
              break
              ;;
            # Options whose value is the rest of the cluster, or the next
            # word when the cluster ends.
            I | M | m)
              [ "$k" -lt "${#rest}" ] || i=$((i + 1))
              break
              ;;
            # Options whose value can only be the rest of the cluster.
            x | F | C | d | D) break ;;
          esac
        done
        ;;
      *) operands+=("$word") ;;
    esac
  done
  [ -n "$in_place" ] || return 0
  k=0
  [ -n "$script" ] || k=1
  while [ "$k" -lt "${#operands[@]}" ]; do
    _shell_edit_add "${operands[k]}" "$base" || return 1
    k=$((k + 1))
  done
}

# Look up the literal path last assigned to Python name $1 by the current
# scan; sets _shell_edit_value, or fails.
_shell_edit_lookup() {
  local k=$((${#_shell_edit_names[@]} - 1))
  while [ "$k" -ge 0 ]; do
    if [ "${_shell_edit_names[k]}" = "$1" ]; then
      _shell_edit_value="${_shell_edit_values[k]}"
      return 0
    fi
    k=$((k - 1))
  done
  return 1
}

# Paths Python source in text $1 writes, resolved against $2. Scans every
# line of the command (a heredoc body or a `-c` string alike), in order, so a
# name is resolved from the assignment before its use.
_shell_edit_python() {
  local text="$1" base="$2" line rest match lit name mode
  local -a _shell_edit_names=() _shell_edit_values=()
  local _shell_edit_value
  while IFS= read -r line; do
    _agentguard_deadline_ok || return 0
    [ "${#line}" -le "$_HOOK_SHELL_EDIT_LINE_MAX" ] || continue
    case "$line" in
      *=* | *open* | *write_*) ;;
      *) continue ;;
    esac
    # A `python -c "open(\"f\", 'w')"` reads like the source once its
    # backslash-escaped quotes are plain. Per line, after the deadline and
    # length checks: over the whole command, each replacement costs its
    # length times its matches (seconds on a long heredoc).
    line="${line//\\\"/\"}"
    line="${line//\\\'/\'}"
    rest="$line"
    while [[ "$rest" =~ $_SHELL_EDIT_RE_ASSIGN ]]; do
      match="${BASH_REMATCH[0]}"
      _shell_edit_names+=("${BASH_REMATCH[2]}")
      _shell_edit_values+=("${BASH_REMATCH[5]}")
      rest="${rest#*"$match"}"
    done
    rest="$line"
    while [[ "$rest" =~ $_SHELL_EDIT_RE_OPEN ]]; do
      match="${BASH_REMATCH[0]}"
      lit="${BASH_REMATCH[2]}"
      name="${BASH_REMATCH[1]}"
      mode="${BASH_REMATCH[4]}"
      rest="${rest#*"$match"}"
      case "$mode" in
        *[wax+]*) ;;
        *) continue ;;
      esac
      if [ -z "$lit" ]; then
        _shell_edit_lookup "$name" || continue
        lit="$_shell_edit_value"
      fi
      _shell_edit_add "$lit" "$base" || return 1
    done
    rest="$line"
    while [[ "$rest" =~ $_SHELL_EDIT_RE_PATH_WRITE ]]; do
      match="${BASH_REMATCH[0]}"
      lit="${BASH_REMATCH[1]}"
      rest="${rest#*"$match"}"
      _shell_edit_add "$lit" "$base" || return 1
    done
    rest="$line"
    while [[ "$rest" =~ $_SHELL_EDIT_RE_NAME_WRITE ]]; do
      match="${BASH_REMATCH[0]}"
      name="${BASH_REMATCH[2]}"
      rest="${rest#*"$match"}"
      _shell_edit_lookup "$name" || continue
      _shell_edit_add "$_shell_edit_value" "$base" || return 1
    done
  done <<<"$text"
}

# Set _HOOK_SHELL_EDIT_FILES to the files command text $1 rewrote in place
# (see the header), resolving relative paths against the hook's directory
# and every top-level `cd DIR` before the edit (`cd sub && sed -i ... f`).
# The command's Python source is scanned once, against the directory of its
# first `python` fragment.
_hook_shell_edit_files() {
  local cmd="$1" fragment base="$PWD" python_base='' python_seen='' word target k
  local -a _shell_edit_words=()
  local _shell_edit_cmd _shell_edit_count=0 _shell_edit_redir_arg
  # The classifier's scanners and the Python scan below stop at this
  # deadline, so a huge command that passed the prefilter (a long heredoc
  # that mentions python and open) cannot hold the hook. Lint is advisory:
  # files found by then are still linted.
  local _AGENTGUARD_DEADLINE=$((SECONDS + _HOOK_SHELL_EDIT_SECONDS))
  _HOOK_SHELL_EDIT_FILES=''
  _hook_load_command_classifier || return 0
  while IFS= read -r fragment; do
    _agentguard_deadline_ok || break
    _shell_edit_split "$fragment"
    _shell_edit_command_index
    [ "$_shell_edit_cmd" -ge 0 ] || continue
    word="${_shell_edit_words[_shell_edit_cmd]}"
    case "${word##*/}" in
      cd)
        k=$((_shell_edit_cmd + 1))
        target=''
        while [ "$k" -lt "${#_shell_edit_words[@]}" ]; do
          case "${_shell_edit_words[k]}" in
            -L | -P | -e | -@) ;;
            --)
              target="${_shell_edit_words[k + 1]-}"
              break
              ;;
            *)
              target="${_shell_edit_words[k]}"
              break
              ;;
          esac
          k=$((k + 1))
        done
        [ -n "$target" ] || target="$HOME"
        case "$target" in
          - | *'$'* | *'`'*) base='' ;;
          /* | "~" | "~"/*) base=$(_hook_resolve_dir / "$target") || base='' ;;
          *)
            if [ -n "$base" ]; then
              base=$(_hook_resolve_dir "$base" "$target") || base=''
            fi
            ;;
        esac
        ;;
      sed | gsed)
        _shell_edit_sed $((_shell_edit_cmd + 1)) "$base" || break
        ;;
      perl)
        _shell_edit_perl $((_shell_edit_cmd + 1)) "$base" || break
        ;;
      *)
        # `python3 - <<EOF`, `uv run python -c ...`: any python word in the
        # fragment marks the command's Python source for scanning.
        if [ -z "$python_seen" ]; then
          for word in "${_shell_edit_words[@]}"; do
            case "${word##*/}" in
              python | python[0-9]* | "${AGENTGUARD_EXTRA_PYTHON:-python}")
                python_seen=1
                python_base="$base"
                break
                ;;
            esac
          done
        fi
        ;;
    esac
  done < <(_hook_command_fragments "$cmd")
  [ -z "$python_seen" ] || _shell_edit_python "$cmd" "$python_base" || :
}

# Last line: the whole file was read (see _hook_load_module).
_HOOK_SHELL_EDIT_MODULE_READY=1
