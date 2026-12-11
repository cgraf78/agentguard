#!/usr/bin/env bash
# shellcheck shell=bash
# watch-github.sh — GitHub pull-request vocabulary for the watch engine.
#
# The one place AgentGuard maps GitHub URLs and `git push` output onto the
# keys and scopes `git pr-watch` (git-tools) publishes. git-pr-watch(1),
# section STATE FILES, is the normative contract: a pull request's key is
# <owner>_<repository>_<number> and its repository's scope is
# <owner>_<repository>, both taken from the URL path and lowercased. Keys and
# scopes are compared whole, never split; the push re-arm's same-repository
# fallback below is the one documented exception.
#
# A documented API: post-bash calls it for commands it recognizes, and hook
# extensions call it for wrapped commands that create, push, merge, or close
# pull requests (then _hook_watch_record / _hook_watch_rearm /
# _hook_watch_forget from watch.sh). Loaded lazily
# (_hook_load_watch_github); Bash 3.2 compatible, `set -u` clean, never exits.

# The producer's state dir relative to a state root, its watcher program, and
# the variable that turns its state files off. Owned by git-tools; kept here
# so every AgentGuard caller shares one spelling.
_HOOK_GH_PR_TOOL_DIR='git-tools/pr-watch'
_HOOK_GH_PR_WATCH_ARGV='git-pr-watch'
_HOOK_GH_PR_STATE_VAR='GIT_PR_WATCH_STATE'

# Lowercase ASCII $2 into the variable named by $1 without a fork, as the
# producer does (`LC_ALL=C tr`). Bash 4 lowercases in one expansion, but by
# the caller's locale (Turkish maps `I` to a dotless `ı`), so a result that
# is not plain ASCII falls back to the walk Bash 3.2 always uses, a
# character at a time over the (length-capped, see _hook_gh_owner_repo_ok)
# name.
_hook_gh_lower() {
  # Prefixed locals: $1 names a variable in the caller's scope.
  local _lc_in="$2" _lc_out='' _lc_c _lc_i _lc_upper='ABCDEFGHIJKLMNOPQRSTUVWXYZ'
  local _lc_lower='abcdefghijklmnopqrstuvwxyz' _lc_prefix
  if [ "${BASH_VERSINFO[0]:-0}" -ge 4 ]; then
    _lc_out="${_lc_in,,}"
    case "$_lc_out" in
      *[!abcdefghijklmnopqrstuvwxyz0123456789._-]*) _lc_out='' ;;
      *)
        printf -v "$1" '%s' "$_lc_out"
        return 0
        ;;
    esac
  fi
  for ((_lc_i = 0; _lc_i < ${#_lc_in}; _lc_i++)); do
    _lc_c="${_lc_in:_lc_i:1}"
    case "$_lc_c" in
      [ABCDEFGHIJKLMNOPQRSTUVWXYZ])
        _lc_prefix="${_lc_upper%%"$_lc_c"*}"
        _lc_c="${_lc_lower:${#_lc_prefix}:1}"
        ;;
    esac
    _lc_out="$_lc_out$_lc_c"
  done
  printf -v "$1" '%s' "$_lc_out"
}

# Whether $1 is a GitHub owner or repository name as the producer accepts it.
_hook_gh_name_ok() {
  case "${1:-}" in
    '' | . | .. | *[!A-Za-z0-9._-]*) return 1 ;;
  esac
  return 0
}

# Whether $1 and $2 are a valid owner and repository name, within GitHub's
# own length limits (39 and 100). The cap also bounds the work every later
# string operation does on a hostile name.
_hook_gh_owner_repo_ok() {
  [ "${#1}" -le 39 ] && [ "${#2}" -le 100 ] &&
    _hook_gh_name_ok "$1" && _hook_gh_name_ok "$2"
}

# Whether scope $1 belongs to a repository AGENTGUARD_PR_WATCH_UNCHECKED
# names: space-separated `owner/repo` entries of repositories that run no
# checks, compared whole and case-insensitively as GitHub compares names
# (no globs). A watcher there could only report "no checks" after its grace
# period, so their pull requests are not recorded or re-armed. Unset or
# empty matches nothing. Builtins only. The list is the operator's: a
# repository that gains checks must leave it, or its pull requests go
# unwatched.
_hook_gh_scope_unchecked() {
  local entry owner repo scope
  local -a entries=()
  [ -n "${AGENTGUARD_PR_WATCH_UNCHECKED:-}" ] || return 1
  # `read -a` splits without pathname expansion; it stops at a newline, so
  # newlines count as spaces first.
  read -r -a entries <<<"${AGENTGUARD_PR_WATCH_UNCHECKED//$'\n'/ }"
  for entry in ${entries[@]+"${entries[@]}"}; do
    case "$entry" in */*/* | /* | */) continue ;; */*) ;; *) continue ;; esac
    owner="${entry%/*}"
    repo="${entry#*/}"
    _hook_gh_owner_repo_ok "$owner" "$repo" || continue
    _hook_gh_lower scope "${owner}_$repo"
    [ "$scope" != "$1" ] || return 0
  done
  return 1
}

# _hook_gh_pr_key_scope <url>
#
# Map a pull-request URL (`https://<any host>/<owner>/<repo>/pull/<number>`,
# optionally followed by `/...`, `?...`, or `#...`) to its key and scope.
# Sets _HOOK_GH_PR_KEY, _HOOK_GH_PR_SCOPE, and _HOOK_GH_PR_NUMBER and prints
# "<key> <scope>"; fails for anything else. The host is not part of either,
# as the producer contract documents.
_hook_gh_pr_key_scope() {
  local url="${1:-}" rest owner repo marker number scope
  _HOOK_GH_PR_KEY=''
  _HOOK_GH_PR_SCOPE=''
  _HOOK_GH_PR_NUMBER=''
  case "$url" in
    https://* | http://*) rest="${url#*://}" ;;
    *) return 1 ;;
  esac
  # Host, then the path. Only host-name characters: a label is echoed into a
  # suggested command, so shell syntax must never get through.
  case "${rest%%/*}" in
    '' | *[!A-Za-z0-9.-]*) return 1 ;;
  esac
  case "$rest" in */*) ;; *) return 1 ;; esac
  rest="${rest#*/}"
  owner="${rest%%/*}"
  rest="${rest#*/}"
  repo="${rest%%/*}"
  rest="${rest#*/}"
  marker="${rest%%/*}"
  rest="${rest#"$marker"}"
  number="${rest#/}"
  number="${number%%[/?#]*}"
  [ "$marker" = pull ] || return 1
  case "$number" in
    '' | 0* | *[!0-9]*) return 1 ;;
  esac
  if ! _hook_gh_owner_repo_ok "$owner" "$repo"; then
    return 1
  fi
  _hook_gh_lower scope "${owner}_$repo"
  _HOOK_GH_PR_KEY="${scope}_$number"
  _HOOK_GH_PR_SCOPE="$scope"
  _HOOK_GH_PR_NUMBER="$number"
  printf '%s %s\n' "$_HOOK_GH_PR_KEY" "$_HOOK_GH_PR_SCOPE"
}

# Store in the variable named by $1 the scope of a push URL $2: its path's
# last two components, split on `/` or `:` so scp-style `git@alias:o/r.git`
# works, with a trailing `/` and `.git` removed, lowercased. Also stores the
# lowercased repository part in _HOOK_GH_PUSH_REPO. Fails when the URL has no
# owner component or a component is not a valid name.
_hook_gh_push_url_scope() {
  local url="$2" repo rest owner
  while :; do
    case "$url" in
      */) url="${url%/}" ;;
      *) break ;;
    esac
  done
  url="${url%.git}"
  repo="${url##*[:/]}"
  [ "$repo" != "$url" ] || return 1
  rest="${url%[:/]*}"
  owner="${rest##*[:/]}"
  if ! _hook_gh_owner_repo_ok "$owner" "$repo"; then
    return 1
  fi
  _hook_gh_lower _HOOK_GH_PUSH_REPO "$repo"
  _hook_gh_lower "$1" "${owner}_$repo"
}

# Whether push output line $1 reports a successful update of a non-tag ref.
# Human format: ` <flag> <summary> <from> -> <to>` with flag ` ` (fast
# forward), `+` (forced), or `*` (new ref). Porcelain format:
# `<flag>\t<from>:<to>\t<summary>`. Rejected (`!`), up-to-date (`=`), and
# deleted (`-`) refs never count, nor do tags.
_hook_gh_push_line_updates() {
  local line="$1" tab=$'\t' refs
  case "$line" in
    [\ +*]"$tab"*"$tab"*)
      refs="${line#?"$tab"}"
      refs="${refs%%"$tab"*}"
      case "${refs#*:}" in refs/tags/*) return 1 ;; esac
      return 0
      ;;
    \ [\ +*]\ *' -> '*)
      case "$line" in *'[new tag]'* | *' -> refs/tags/'*) return 1 ;; esac
      return 0
      ;;
  esac
  return 1
}

# Whether push command $1 cannot update refs or does not push at all: a dry
# run, a deletion, `--no-push` (stack tools), or a usage request. Sets
# _HOOK_GH_PUSH_WORD=1 when the command has a `push` word (`git push`, or a
# wrapper's push subcommand). A plain word check; post-bash already judges
# `git push` with the command classifier.
_hook_gh_push_command_inert() {
  local word
  local -a words=()
  _HOOK_GH_PUSH_WORD=0
  read -r -a words <<<"${1:-}"
  for word in ${words[@]+"${words[@]}"}; do
    word="${word#[\"\']}"
    word="${word%[\"\']}"
    case "$word" in
      --dry-run | -n | --no-push | --delete | -d | -h | --help) return 0 ;;
      push | */git-push | git-push) _HOOK_GH_PUSH_WORD=1 ;;
    esac
  done
  return 1
}

# Add the scope of push block URL $1 to the caller's `pushed` list when the
# block counted, once per URL and once per scope. A push has a handful of
# remotes, so collection stops at 64 distinct URLs and sets `overflow`
# instead (the caller then re-arms everything): the membership tests scan
# the growing lists, which would turn quadratic on output with thousands of
# blocks. Uses the caller's counted, urls, nurls, overflow, and pushed
# (dynamic scope; _hook_gh_push_blocks only).
_hook_gh_push_count_block() {
  local _cb_scope
  [ "$counted" = 1 ] || return 0
  [ "$overflow" = 0 ] || return 0
  case "$urls" in *" $1 "*) return 0 ;; esac
  if [ "$nurls" -ge 64 ]; then
    overflow=1
    return 0
  fi
  nurls=$((nurls + 1))
  urls="$urls$1 "
  _hook_gh_push_url_scope _cb_scope "$1" || return 0
  case "$pushed" in *" $_cb_scope/"*) return 0 ;; esac
  pushed="$pushed $_cb_scope/$_HOOK_GH_PUSH_REPO "
}

# Parse push output $1 (stdout and stderr) into _HOOK_GH_PUSHED, the counted
# `To <url>` blocks as " <scope>/<repo> " pairs (neither holds `/`; see
# _hook_gh_push_count_block), plus _HOOK_GH_PUSH_BLOCKS (1 when any `To`
# block was seen, counted or not), _HOOK_GH_PUSH_UPTODATE (1 on `Everything
# up-to-date`), and _HOOK_GH_PUSH_OVERFLOW (1 past 64 distinct URLs).
_hook_gh_push_blocks() {
  local line url='' counted=0 blocks=0 uptodate=0 pushed='' urls=' ' nurls=0 overflow=0
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line//$'\r'/}"
    case "$line" in
      'To '*)
        _hook_gh_push_count_block "$url"
        url="${line#To }"
        url="${url%%[[:space:]]*}"
        counted=0
        blocks=1
        ;;
      'Everything up-to-date'*) uptodate=1 ;;
      *)
        if [ -n "$url" ] && [ "$counted" = 0 ] && _hook_gh_push_line_updates "$line"; then
          counted=1
        fi
        ;;
    esac
  done <<<"$1"
  _hook_gh_push_count_block "$url"
  _HOOK_GH_PUSHED="$pushed"
  _HOOK_GH_PUSH_BLOCKS="$blocks"
  _HOOK_GH_PUSH_UPTODATE="$uptodate"
  _HOOK_GH_PUSH_OVERFLOW="$overflow"
}

# _hook_gh_push_scopes <output> <command>
#
# Print the recorded scopes a successful push re-arms, one per line, `ALL`,
# or nothing. <output> is the push's stdout and stderr; <command> is the
# command that pushed. Rules:
#   - an inert command (see _hook_gh_push_command_inert) re-arms nothing;
#   - each `To <url>` block counts only with at least one successful non-tag
#     update line; its scope comes from the URL (_hook_gh_push_url_scope);
#   - counted scopes this session recorded re-arm exactly those;
#   - a counted block matching no recorded scope re-arms recorded scopes
#     ending in `_<repository>` (a fork keeps the repository name); this is
#     the one place a scope is compared by part, so it can also re-arm a
#     recorded scope whose repository name merely ends that way, and a
#     renamed repository is a documented gap;
#   - with no `To` block and no `Everything up-to-date`, blank output (a
#     quiet or redirected push, from any command) re-arms ALL, and so does
#     other output from a command with a `push` word; other output from any
#     other command (a stack tool saying it had nothing to push) re-arms
#     nothing;
#   - an up-to-date, rejected-only, or tag-only push re-arms nothing;
#   - more than 64 distinct counted `To` URLs re-arm ALL (no push has that
#     many remotes; the cap bounds the work on hostile output).
# The caller checks the push succeeded; a failed push never re-arms.
_hook_gh_push_scopes() {
  local output="$1" command="${2:-}" recorded='' pair scope repo rscope pushed
  _hook_gh_push_command_inert "$command" && return 0
  _hook_gh_push_blocks "$output"
  if [ "$_HOOK_GH_PUSH_OVERFLOW" = 1 ]; then
    printf 'ALL\n'
    return 0
  fi
  if [ "$_HOOK_GH_PUSH_BLOCKS" = 0 ]; then
    [ "$_HOOK_GH_PUSH_UPTODATE" = 0 ] || return 0
    case "$output" in
      *[![:space:]]*) [ "$_HOOK_GH_PUSH_WORD" = 0 ] || printf 'ALL\n' ;;
      *) printf 'ALL\n' ;;
    esac
    return 0
  fi
  pushed="$_HOOK_GH_PUSHED"
  [ -n "$pushed" ] || return 0
  # Recorded scopes, each once. A forgotten key's scope counts too: it is
  # still this session's repository, so a push to it must not fall back to
  # re-arming another repository of the same name (it re-arms nothing
  # forgotten, as _hook_watch_rearm reads only recorded keys).
  while read -r _ rscope _; do
    [ -n "$rscope" ] && [ "$rscope" != - ] || continue
    case "$recorded" in *" $rscope "*) ;; *) recorded="$recorded $rscope " ;; esac
  done < <(_hook_watch_list "$_HOOK_GH_PR_TOOL_DIR" forgotten)
  for rscope in $recorded; do
    # A repository without checks (AGENTGUARD_PR_WATCH_UNCHECKED) has
    # nothing to watch, so no push re-arms its keys. The filter applies to
    # the recorded scope, not the pushed one: a push to an unchecked fork
    # still re-arms the upstream pull request, whose checks do run.
    ! _hook_gh_scope_unchecked "$rscope" || continue
    for pair in $pushed; do
      scope="${pair%/*}"
      repo="${pair#*/}"
      # An exact match, or a pushed scope nobody recorded (a fork) whose
      # repository part matches the recorded scope's tail.
      if [ "$scope" = "$rscope" ]; then
        printf '%s\n' "$rscope"
        continue 2
      fi
      case "$recorded" in *" $scope "*) continue ;; esac
      case "$rscope" in
        *"_$repo")
          printf '%s\n' "$rscope"
          continue 2
          ;;
      esac
    done
  done
  return 0
}

# _hook_gh_watch_chain <variable>
#
# pre-bash only (needs the command classifier). Store in the variable named
# by $1 the first command in the hook's command that records or re-arms a
# pull request (`git push`, `git pr-open|pr-submit|pr-restack|pr-sync-stack`
# or their dashed forms, `gh pr create|new|ready|reopen|update-branch`), as a
# short display form, and succeed; fail when there is none. A watcher chained
# behind one of those in one tool call is killed with it in the foreground,
# and in the background post-bash sees the call before the push or the new
# pull request exists.
_hook_gh_watch_chain() {
  local fragment word sub index
  local -a words=()
  case "${AGENTGUARD_CMD_TRIMMED:-}" in
    *push* | *pr-open* | *pr-submit* | *pr-restack* | *pr-sync-stack* | *gh*) ;;
    *) return 1 ;;
  esac
  if [ "${_HOOK_EXECUTABLE_FRAGMENTS_CACHE_TEXT+x}" != x ] ||
    [ "$_HOOK_EXECUTABLE_FRAGMENTS_CACHE_TEXT" != "$AGENTGUARD_CMD_TRIMMED" ]; then
    _hook_cache_executable_fragments "$AGENTGUARD_CMD_TRIMMED"
  fi
  while IFS= read -r fragment; do
    case "$fragment" in
      *push* | *pr-open* | *pr-submit* | *pr-restack* | *pr-sync-stack*)
        for sub in push pr-open pr-submit pr-restack pr-sync-stack; do
          if _git_subcommand_is "$fragment" "$sub"; then
            printf -v "$1" '%s' "git $sub"
            return 0
          fi
        done
        _fragment_command_word "$fragment" word || continue
        word="${word##*/}"
        case "$word" in
          git-pr-open | git-pr-submit | git-pr-restack | git-pr-sync-stack)
            printf -v "$1" '%s' "git ${word#git-}"
            return 0
            ;;
        esac
        ;;
    esac
    case "$fragment" in *gh*pr*) ;; *) continue ;; esac
    _command_subcommand_index "$fragment" gh pr index || continue
    words=()
    _fragment_token_words "$fragment" words
    for ((index++; index < ${#words[@]}; index++)); do
      _clean_command_word "${words[index]}" word
      case "$word" in
        -R | --repo) index=$((index + 1)) ;;
        -*) ;;
        create | new | ready | reopen | update-branch)
          printf -v "$1" '%s' "gh pr $word"
          return 0
          ;;
        *) break ;;
      esac
    done
  done <<<"$_HOOK_EXECUTABLE_FRAGMENTS_CACHE_VALUE"
  return 1
}

# --- The post-bash watch pass ---
#
# One implementation of what post-bash does for a command that pushes or
# opens a pull request, shared with hook extensions that unwrap commands the
# base pass cannot see (a wrapper that runs `git push` for the agent). The
# classifier-based helpers below need Bash 4, like post-bash's classifier.

# Whether git push fragment $1 updates remote refs: dry runs, deletions
# (`--delete`, `-d`, clustered short flags, `:ref` refspecs), and usage
# requests do not.
_hook_gh_push_updates() {
  local fragment="$1" word index
  local -a words=()
  _fragment_token_words "$fragment" words
  _git_subcommand_index "$fragment" push index || return 1
  for ((index++; index < ${#words[@]}; index++)); do
    _clean_command_word "${words[$index]}" word
    case "$word" in
      --) break ;;
      --dry-run | --delete | --help | -h | :?*) return 1 ;;
      --*) ;;
      -*n* | -*d*) return 1 ;;
    esac
  done
  return 0
}

# Whether gh fragment $1 runs a pull-request subcommand the watch pass
# reads, judged by the word in subcommand position rather than anywhere in
# the text: create (or its alias new), ready, reopen, or update-branch, which
# push or open a pull request for review, or merge or close, which may end
# one. Stores that subcommand (`create` for new) in _HOOK_GH_W_SUB; options
# such as `--dry-run` are judged later, from _hook_gh_pr_target.
_hook_gh_pr_watch_sub() {
  local fragment="$1" word index
  local -a words=()
  _HOOK_GH_W_SUB=''
  _fragment_token_words "$fragment" words
  _command_subcommand_index "$fragment" gh pr index || return 1
  for ((index++; index < ${#words[@]}; index++)); do
    _clean_command_word "${words[$index]}" word
    case "$word" in
      -R | --repo) ((index++)) ;;
      -*) ;;
      create | new)
        _HOOK_GH_W_SUB=create
        return 0
        ;;
      ready | reopen | update-branch | merge | close)
        _HOOK_GH_W_SUB="$word"
        return 0
        ;;
      *) return 1 ;;
    esac
  done
  return 1
}

# Store in _HOOK_GH_W_SHORT_VALUES and _HOOK_GH_W_LONG_VALUES (space-led and
# space-separated) the short letters and long names of the options of `gh pr
# <subcommand>` $1 that take a value (gh 2.x), `-R`/`--repo` aside.
_hook_gh_pr_value_options() {
  case "$1" in
    merge)
      _HOOK_GH_W_SHORT_VALUES='bFtA'
      _HOOK_GH_W_LONG_VALUES=' body body-file subject author-email match-head-commit '
      ;;
    close | reopen)
      _HOOK_GH_W_SHORT_VALUES='c'
      _HOOK_GH_W_LONG_VALUES=' comment '
      ;;
    create | new)
      _HOOK_GH_W_SHORT_VALUES='tbFBHlarmpT'
      _HOOK_GH_W_LONG_VALUES=' title body body-file base head label assignee reviewer milestone project template recover '
      ;;
    *)
      _HOOK_GH_W_SHORT_VALUES=''
      _HOOK_GH_W_LONG_VALUES=' '
      ;;
  esac
}

# A redirection word (`2>&1`, `>log`, `&>log`), and one that is only its
# operator, whose file is the next word (`2>`, `>>`). In variables so Bash
# 3.2 and later read the same regular expression.
_HOOK_GH_REDIR_RE='^([0-9]*[<>]|&>)'
_HOOK_GH_REDIR_BARE_RE='^[0-9]*&?[<>]+$'

# Store the target of `gh pr <subcommand>` fragment $1 as "<repo> <arg>" in
# _HOOK_GH_W_TARGET: the `-R`/`--repo` value anywhere after gh (or `-`) and
# the first positional after the subcommand (or `-`; after `--`, the next
# word). Also stores in _HOOK_GH_W_OPTS the other options given, space-led
# and space-separated: long names without their dashes or value, short
# letters from any cluster as the long names the watch pass reads (`-sd`
# gives ` squash delete-branch `) and as `-<letter>` otherwise. An option
# that takes a value (_hook_gh_pr_value_options) skips it, separate or
# attached, so a body or title is never read as the target or an option.
_hook_gh_pr_target() {
  local fragment="$1" word index sub_seen=0 repo=- arg=- opts=' ' letters letter
  local -a words=()
  _hook_gh_pr_value_options ''
  _fragment_token_words "$fragment" words
  _fragment_command_index "$fragment" index || return 1
  for ((index++; index < ${#words[@]}; index++)); do
    _clean_command_word "${words[$index]}" word
    if [ "$sub_seen" = 3 ]; then
      arg="$word"
      break
    fi
    # A redirection (`2>&1`, `>/dev/null`, `&>log`) is neither the target
    # nor an option; one that is only its operator (`2>`, `>>`) takes the
    # next word as its file. Shape-matched, so an option value that merely
    # contains `>` (`-b'a ->'`) is left to the option parsing below.
    if [[ "$word" =~ $_HOOK_GH_REDIR_RE ]]; then
      if [[ "$word" =~ $_HOOK_GH_REDIR_BARE_RE ]]; then
        index=$((index + 1))
      fi
      continue
    fi
    case "$word" in
      --)
        [ "$sub_seen" = 2 ] && [ "$arg" = - ] || break
        sub_seen=3
        ;;
      -R | --repo)
        ((index++))
        _clean_command_word "${words[$index]:-}" repo
        ;;
      --repo=*) repo="${word#--repo=}" ;;
      --?*)
        word="${word#--}"
        case "$word" in
          # `--auto=false` turns the option off (any false spelling gh's
          # flag parser accepts).
          *=false | *=0 | *=f | *=F | *=FALSE | *=False) ;;
          *=*) opts="$opts${word%%=*} " ;;
          *)
            case "$_HOOK_GH_W_LONG_VALUES" in
              # `head` is listed too: a create for another branch.
              *" $word "*)
                ((index++))
                [ "$word" != head ] || opts="${opts}head "
                ;;
              *) opts="$opts$word " ;;
            esac
            ;;
        esac
        ;;
      -?*)
        letters="${word#-}"
        while [ -n "$letters" ]; do
          letter="${letters:0:1}"
          letters="${letters:1}"
          if [ "$letter" = R ]; then
            if [ -n "$letters" ]; then
              repo="$letters"
            else
              ((index++))
              _clean_command_word "${words[$index]:-}" repo
            fi
            break
          fi
          case "$_HOOK_GH_W_SHORT_VALUES" in
            *"$letter"*)
              # The rest of the cluster is the value, or else the next word.
              [ -n "$letters" ] || ((index++))
              [ "$letter" != H ] || opts="${opts}head "
              break
              ;;
          esac
          case "$letter" in
            d) opts="${opts}delete-branch " ;;
            h) opts="${opts}help " ;;
            m) opts="${opts}merge " ;;
            r) opts="${opts}rebase " ;;
            s) opts="${opts}squash " ;;
            *) opts="$opts-$letter " ;;
          esac
        done
        ;;
      *)
        if [ "$sub_seen" = 0 ] && [ "$word" = pr ]; then
          sub_seen=1
        elif [ "$sub_seen" = 1 ]; then
          sub_seen=2
          _hook_gh_pr_value_options "$word"
        elif [ "$sub_seen" = 2 ] && [ "$arg" = - ]; then
          arg="$word"
        fi
        ;;
    esac
  done
  _HOOK_GH_W_TARGET="${repo:--} ${arg:--}"
  _HOOK_GH_W_OPTS="$opts"
}

# Whether `gh pr merge|close` fragment $1 (its subcommand in _HOOK_GH_W_SUB)
# would end the pull request it targets once it exits 0, judged by its
# options alone: not `--help`, and a merge needs a merge method and neither
# `--auto` nor `--disable-auto` (see _hook_gh_pr_ends). Sets
# _HOOK_GH_W_TARGET and _HOOK_GH_W_OPTS (_hook_gh_pr_target) for any target
# shape, a branch or none included.
_hook_gh_pr_ending() {
  _hook_gh_pr_target "$1" || return 1
  case "$_HOOK_GH_W_OPTS" in *" help "*) return 1 ;; esac
  [ "$_HOOK_GH_W_SUB" = merge ] || return 0
  case "$_HOOK_GH_W_OPTS" in *" auto "* | *" disable-auto "*) return 1 ;; esac
  case "$_HOOK_GH_W_OPTS" in
    *" merge "* | *" squash "* | *" rebase "*) return 0 ;;
  esac
  return 1
}

# Whether targets $1 and $2 ("<repo|-> <arg|->", as _hook_gh_pr_target
# stores them) name the same pull request as far as one command line can
# tell: the same key when both resolve to one (a URL, or a repository plus a
# number), the same number when either is a bare number, and otherwise the
# same words (one branch, or no argument: the current branch's).
_hook_gh_same_target() {
  local i repo arg key1='' key2='' num1='' num2='' word1='' word2='' scope1='' scope2='' t
  for i in 1 2; do
    t="${!i}"
    repo="${t%% *}"
    arg="${t#* }"
    arg="${arg#\#}"
    printf -v "word$i" '%s' "$arg"
    # The `-R` repository as a scope (its last two path parts), if valid.
    if [ "$repo" != - ]; then
      t="${repo##*/}"
      repo="${repo%/*}"
      repo="${repo##*/}"
      ! _hook_gh_owner_repo_ok "$repo" "$t" || _hook_gh_lower "scope$i" "${repo}_$t"
    fi
    if _hook_gh_pr_key_scope "$arg" >/dev/null; then
      printf -v "key$i" '%s' "$_HOOK_GH_PR_KEY"
      printf -v "num$i" '%s' "$_HOOK_GH_PR_NUMBER"
    elif [[ "$arg" =~ ^[1-9][0-9]*$ ]]; then
      printf -v "num$i" '%s' "$arg"
      t="scope$i"
      [ -z "${!t}" ] || printf -v "key$i" '%s' "${!t}_$arg"
    fi
  done
  if [ -n "$key1" ] && [ -n "$key2" ]; then
    [ "$key1" = "$key2" ]
  elif [ -n "$num1" ] || [ -n "$num2" ]; then
    [ "$num1" = "$num2" ]
  else
    # A branch, or none: the same words, and the same repository when both
    # name one.
    [ "$word1" = "$word2" ] &&
      { [ -z "$scope1" ] || [ -z "$scope2" ] || [ "$scope1" = "$scope2" ]; }
  fi
}

# Whether `gh pr merge|close` fragment $1 (its subcommand in _HOOK_GH_W_SUB)
# ends a pull request it names by URL or number (_HOOK_GH_W_TARGET) for sure
# once it exits 0. Not with `--help`. A merge needs a merge method
# (`--merge`, `--squash`, `--rebase`) and neither `--auto` nor
# `--disable-auto`: with auto-merge it only queues, and without a terminal
# gh refuses a merge that names no method (`--admin` included) unless it
# merely adds the pull request to a merge queue or finds it queued or merged
# already. A merge method on a merge-queue branch, or a pull request already
# in a queue, still exits 0 unmerged: a documented gap. A branch or no
# argument names no recorded pull request this can tell apart, so neither
# counts.
_hook_gh_pr_ends() {
  _hook_gh_pr_ending "$1" && _hook_gh_pr_target_named
}

# Whether the target _hook_gh_pr_target last stored names a pull request
# by URL or number (not a branch or nothing).
_hook_gh_pr_target_named() {
  local arg="${_HOOK_GH_W_TARGET#* }"
  arg="${arg#\#}"
  [[ "$arg" =~ ^[1-9][0-9]*$ ]] || _hook_gh_pr_key_scope "$arg" >/dev/null
}

# Whether the exit status of command text $1 is that of every command in it,
# so that 0 proves each succeeded: commands joined only by `&&`, with no
# pipe, `;`, `||`, `&`, newline, negation, subshell, or command substitution
# anywhere in the text, quoted or not (a quoted `;` may be a `bash -c`
# script). Redirections such as `2>&1` stay. Conservative by design: what
# fails this keeps a key a forget would drop.
_hook_gh_status_attributable() {
  local text="$1"
  text="${text//'&&'/}"
  text="${text//'>&'/}"
  text="${text//'<&'/}"
  text="${text//'&>'/}"
  case "$text" in
    *[\|\;\&\`\(\)]* | *$'\n'* | '!'* | *[[:space:]]'!'[[:space:]]*) return 1 ;;
  esac
  return 0
}

# Whether git fragment $1 runs subcommand $2 (or its dashed `git-$2` form)
# for real: not a dry run, not `--no-push`, and not a usage request.
_hook_gh_git_runs() {
  local fragment="$1" sub="$2" word index
  local -a words=()
  _fragment_token_words "$fragment" words
  if ! _git_subcommand_index "$fragment" "$sub" index; then
    _fragment_command_index "$fragment" index || return 1
    _clean_command_word "${words[$index]}" word
    [ "${word##*/}" = "git-$sub" ] || return 1
  fi
  for ((index++; index < ${#words[@]}; index++)); do
    _clean_command_word "${words[$index]}" word
    case "$word" in
      --) break ;;
      -n | --dry-run | --no-push | -h | --help) return 1 ;;
    esac
  done
  return 0
}

# Classify the executable fragments of command text $1. Sets
# _HOOK_GH_W_CREATES (a pull request was created: `gh pr create|new`, `git
# pr-open`, `git pr-submit`), _HOOK_GH_W_PUSH (a push: `git push`, `git
# pr-restack`, `git pr-sync-stack`, its fragment in _HOOK_GH_W_PUSH_FRAGMENT),
# _HOOK_GH_W_TARGETS (in command order, "rearm <repo> <arg>" per `gh pr
# ready|update-branch`, "revive <repo> <arg>" per `gh pr reopen`, and
# "forget <repo> <arg>" per `gh pr merge|close` that ends a pull request,
# see _hook_gh_pr_ends), _HOOK_GH_W_ENDS when a forget was found, and
# _HOOK_GH_W_STARTS when anything else was. A re-arm that a later merge or
# close of the same pull request may end is marked
# (_hook_gh_mark_ended_arms) for the watch pass to drop, and
# _HOOK_GH_W_CREATE_ENDS lists the targets of merges and closes after a
# create (_hook_gh_record_output). Succeeds when any of them was.
_hook_gh_classify() {
  local fragment found=1
  local -a ends=()
  _HOOK_GH_W_CREATES='' _HOOK_GH_W_PUSH='' _HOOK_GH_W_PUSH_FRAGMENT=''
  _HOOK_GH_W_STARTS='' _HOOK_GH_W_ENDS=''
  _HOOK_GH_W_TARGETS=()
  _HOOK_GH_W_CREATE_ENDS=()
  _HOOK_GH_W_ENDED_ARMS=' '
  _HOOK_GH_W_CREATE_HEAD=''
  _hook_load_command_classifier || return 1
  while IFS= read -r fragment; do
    if _git_subcommand_is "$fragment" push; then
      if _hook_gh_push_updates "$fragment"; then
        _HOOK_GH_W_PUSH=1
        _HOOK_GH_W_STARTS=1
        _HOOK_GH_W_PUSH_FRAGMENT="${_HOOK_GH_W_PUSH_FRAGMENT:-$fragment}"
        found=0
      fi
    elif _command_subcommand_is "$fragment" gh pr; then
      _hook_gh_pr_watch_sub "$fragment" || continue
      case "$_HOOK_GH_W_SUB" in
        merge | close)
          _hook_gh_pr_ending "$fragment" || continue
          ends+=("${#_HOOK_GH_W_TARGETS[@]} $_HOOK_GH_W_TARGET")
          [ -z "$_HOOK_GH_W_CREATES" ] ||
            _HOOK_GH_W_CREATE_ENDS+=("$_HOOK_GH_W_TARGET")
          _hook_gh_pr_target_named || continue
          _HOOK_GH_W_TARGETS+=("forget $_HOOK_GH_W_TARGET")
          _HOOK_GH_W_ENDS=1
          found=0
          continue
          ;;
      esac
      _hook_gh_pr_target "$fragment" || continue
      # Usage, a dry run, and `ready --undo` change nothing.
      case "$_HOOK_GH_W_OPTS" in *" help "*) continue ;; esac
      case "$_HOOK_GH_W_SUB:$_HOOK_GH_W_OPTS" in
        create:*" dry-run "* | ready:*" undo "*) continue ;;
      esac
      found=0
      _HOOK_GH_W_STARTS=1
      case "$_HOOK_GH_W_SUB" in
        create)
          _HOOK_GH_W_CREATES=1
          # `--head`/`-H` opens a pull request for another branch, so a
          # later merge with no argument (the current branch's) is not it.
          case "$_HOOK_GH_W_OPTS" in *" head "*) _HOOK_GH_W_CREATE_HEAD=1 ;; esac
          ;;
        reopen) _HOOK_GH_W_TARGETS+=("revive $_HOOK_GH_W_TARGET") ;;
        *) _HOOK_GH_W_TARGETS+=("rearm $_HOOK_GH_W_TARGET") ;;
      esac
    else
      # A builtin match first: tokenizing every other fragment four more
      # times would slow long scripts that end in a push.
      case "$fragment" in
        *pr-open* | *pr-submit*)
          if _hook_gh_git_runs "$fragment" pr-open || _hook_gh_git_runs "$fragment" pr-submit; then
            _HOOK_GH_W_CREATES=1
            _HOOK_GH_W_STARTS=1
            found=0
          fi
          ;;
        *pr-restack* | *pr-sync-stack*)
          if _hook_gh_git_runs "$fragment" pr-restack || _hook_gh_git_runs "$fragment" pr-sync-stack; then
            _HOOK_GH_W_PUSH=1
            _HOOK_GH_W_STARTS=1
            _HOOK_GH_W_PUSH_FRAGMENT="${_HOOK_GH_W_PUSH_FRAGMENT:-$fragment}"
            found=0
          fi
          ;;
      esac
    fi
  done < <(_hook_executable_fragments "$1")
  [ "${#ends[@]}" -eq 0 ] || _hook_gh_mark_ended_arms ${ends[@]+"${ends[@]}"}
  return "$found"
}

# Mark in _HOOK_GH_W_ENDED_ARMS (" <index> ...") each `rearm` or `revive` in
# _HOOK_GH_W_TARGETS that a later merge or close of the same pull request in
# the same command ends: `gh pr ready 12 | tail -1; gh pr merge 12 --squash`
# would otherwise arm a Stop block for a pull request the agent just
# merged. Each argument is "<position> <repo> <arg>": the merge or close
# came after the first <position> targets. Marking changes nothing yet; the
# watch pass decides once it knows whether the status proves the merge
# (_hook_gh_drop_ended_arms).
_hook_gh_mark_ended_arms() {
  local i end target op
  _HOOK_GH_W_ENDED_ARMS=' '
  _HOOK_GH_W_ENDED_BY=()
  for ((i = 0; i < ${#_HOOK_GH_W_TARGETS[@]}; i++)); do
    target="${_HOOK_GH_W_TARGETS[i]}"
    op="${target%% *}"
    [ "$op" = rearm ] || [ "$op" = revive ] || continue
    for end in "$@"; do
      [ "$i" -lt "${end%% *}" ] || continue
      if _hook_gh_same_target "${target#* }" "${end#* }"; then
        _HOOK_GH_W_ENDED_ARMS="$_HOOK_GH_W_ENDED_ARMS$i "
        _HOOK_GH_W_ENDED_BY[i]="${end#* }"
        break
      fi
    done
  done
}

# Store in the variable named by $1 the kind of target $2 ("<repo|-> <arg>"):
# `key` (a URL, or a repository plus a number), `bare` (a number alone), or
# `word` (a branch, or no argument).
_hook_gh_target_kind() {
  local _tk_repo="${2%% *}" _tk_arg="${2#* }"
  _tk_arg="${_tk_arg#\#}"
  if _hook_gh_pr_key_scope "$_tk_arg" >/dev/null; then
    printf -v "$1" key
  elif [[ "$_tk_arg" =~ ^[1-9][0-9]*$ ]]; then
    if [ "$_tk_repo" != - ]; then printf -v "$1" key; else printf -v "$1" bare; fi
  else
    printf -v "$1" word
  fi
}

# Whether targets $1 and $2 surely name the same pull request once a merge
# or close is proven at forget level $3: two keys that match, two bare
# numbers that match at level 2 (both resolved in the same repository, with
# no GH_REPO), or the same branch or none (same repository when both give
# one). A bare number against a key is only a likely match: gh resolves the
# number wherever it runs.
_hook_gh_surely_same() {
  local kind1 kind2
  _hook_gh_target_kind kind1 "$1"
  _hook_gh_target_kind kind2 "$2"
  [ "$kind1" = "$kind2" ] || return 1
  [ "$kind1" != bare ] || [ "$3" -ge 2 ] || return 1
  _hook_gh_same_target "$1" "$2"
}

# Drop the marked re-arms (_hook_gh_mark_ended_arms) from
# _HOOK_GH_W_TARGETS. With forget level $1 of 1 or more the status proves
# the merge or close succeeded, so a re-arm it surely ended
# (_hook_gh_surely_same) simply goes. Otherwise (a pipe, `;`, or `||` hides
# a refused merge's failure, the runtime reports no status, or the match is
# only likely) only a re-arm naming one recorded, open pull request
# unambiguously at reconcile level $2 goes, with that pull request's label
# added to _HOOK_GH_W_RECONCILE_LABELS for a one-shot check of its final
# state (see _hook_gh_dropped_label); any other stays, so the command keeps
# today's re-arm and reminder. Records the dropped indexes in
# _HOOK_GH_W_DROPPED_IDX and recomputes _HOOK_GH_W_STARTS when anything
# went.
_hook_gh_drop_ended_arms() {
  local forget="$1" level="$2" i target keep=() dropped=0
  _HOOK_GH_W_DROPPED_IDX=' '
  [ "${_HOOK_GH_W_ENDED_ARMS:- }" != ' ' ] || return 0
  for ((i = 0; i < ${#_HOOK_GH_W_TARGETS[@]}; i++)); do
    target="${_HOOK_GH_W_TARGETS[i]}"
    _HOOK_GH_W_DROP_LABEL=''
    case "$_HOOK_GH_W_ENDED_ARMS" in
      *" $i "*)
        if { [ "$forget" -ge 1 ] &&
          _hook_gh_surely_same "${target#* }" "${_HOOK_GH_W_ENDED_BY[i]}" "$forget"; } ||
          _hook_gh_dropped_label "${target#* }" "$level" "${target%% *}"; then
          dropped=1
          _HOOK_GH_W_DROPPED_IDX="$_HOOK_GH_W_DROPPED_IDX$i "
          if [ -n "$_HOOK_GH_W_DROP_LABEL" ]; then
            case " $_HOOK_GH_W_RECONCILE_LABELS " in
              *" $_HOOK_GH_W_DROP_LABEL "*) ;;
              *) _HOOK_GH_W_RECONCILE_LABELS="$_HOOK_GH_W_RECONCILE_LABELS $_HOOK_GH_W_DROP_LABEL" ;;
            esac
          fi
          continue
        fi
        ;;
    esac
    keep+=("$target")
  done
  [ "$dropped" = 1 ] || return 0
  _HOOK_GH_W_TARGETS=(${keep[@]+"${keep[@]}"})
  # A dropped re-arm may have been the only thing the command started.
  if [ -z "$_HOOK_GH_W_CREATES" ] && [ -z "$_HOOK_GH_W_PUSH" ]; then
    _HOOK_GH_W_STARTS=''
    for target in ${_HOOK_GH_W_TARGETS[@]+"${_HOOK_GH_W_TARGETS[@]}"}; do
      [ "${target%% *}" = forget ] || _HOOK_GH_W_STARTS=1
    done
  fi
}

# Whether target $1 ("<repo|-> <arg>") names exactly one recorded, open
# pull request at reconcile level $2 (1: a URL, or a repository plus a
# number; 2: also a bare number that matches one key of the session, open
# or not, and that one open). Sets _HOOK_GH_W_DROP_LABEL to its URL label,
# or empty when no check is due: the producer already reports it ended
# after it was recorded (not for op $3 `revive`: a reopen makes that report
# stale), or its repository runs no checks.
_hook_gh_dropped_label() {
  local level="$2" op="${3:-rearm}" repo arg key='' name owner count=0 open='' state base id
  _HOOK_GH_W_DROP_LABEL=''
  repo="${1%% *}"
  arg="${1#* }"
  arg="${arg#\#}"
  if _hook_gh_pr_key_scope "$arg" >/dev/null; then
    key="$_HOOK_GH_PR_KEY"
  elif [[ "$arg" =~ ^[1-9][0-9]*$ ]]; then
    if [ "$repo" != - ]; then
      name="${repo##*/}"
      owner="${repo%/*}"
      owner="${owner##*/}"
      _hook_gh_owner_repo_ok "$owner" "$name" || return 1
      _hook_gh_lower key "${owner}_${name}_$arg"
    else
      [ "$level" -ge 2 ] || return 1
      while read -r name _ state; do
        [[ "$name" == *"_$arg" ]] || continue
        count=$((count + 1))
        [ "$state" != open ] || open="$name"
      done < <(_hook_watch_list "$_HOOK_GH_PR_TOOL_DIR" forgotten)
      [ "$count" = 1 ] && [ -n "$open" ] || return 1
      key="$open"
    fi
  else
    return 1
  fi
  _hook_watch_session_dir base || return 1
  _hook_watch_tool_id "$_HOOK_GH_PR_TOOL_DIR" id || return 1
  _hook_watch_read_key "$base/$id/keys/$key" || return 1
  ! _hook_gh_scope_unchecked "$_HOOK_WATCH_KEY_SCOPE" || return 0
  if [ "$op" != revive ] && _hook_watch_roots "$_HOOK_GH_PR_TOOL_DIR" &&
    _hook_watch_terminal "$key" &&
    [ "$_HOOK_WATCH_DONE_EPOCH" -gt "$_HOOK_WATCH_KEY_EPOCH" ]; then
    return 0
  fi
  _hook_gh_pr_key_scope "$_HOOK_WATCH_KEY_LABEL" >/dev/null || return 1
  _HOOK_GH_W_DROP_LABEL="$_HOOK_WATCH_KEY_LABEL"
}

# Append the labels a record or re-arm printed (one per line) to
# _HOOK_GH_W_LABELS, each once.
_hook_gh_add_labels() {
  local label
  while IFS= read -r label; do
    [ -n "$label" ] || continue
    case " $_HOOK_GH_W_LABELS " in
      *" $label "*) ;;
      *) _HOOK_GH_W_LABELS="$_HOOK_GH_W_LABELS $label" ;;
    esac
  done <<<"$1"
}

# Record each pull request whose bare URL line output $1 holds, with hint
# $2. Only with `git pr-watch` installed: without the producer the
# obligation could never be met. A repository without checks
# (_hook_gh_scope_unchecked) records nothing. Neither does a pull request a
# later merge or close in the same command ended (_HOOK_GH_W_CREATE_ENDS),
# but only when $3, the watch pass's forget level, proves that merge or
# close succeeded: 1 or more for one naming the pull request's URL or
# repository and number, 2 for a bare number or no argument. No argument
# names the current branch's pull request, taken to be the one created only
# when the output holds exactly one pull-request URL and the create did not
# use `--head`. An unproven end records as usual.
_hook_gh_record_output() {
  local line end level="${3:-0}" urls=0 ended=0 arg
  local -a ends=()
  _HOOK_GH_W_ENDED_ONLY=''
  command -v "$_HOOK_GH_PR_WATCH_ARGV" >/dev/null 2>&1 || return 0
  if [ "$level" -ge 1 ]; then
    ends=(${_HOOK_GH_W_CREATE_ENDS[@]+"${_HOOK_GH_W_CREATE_ENDS[@]}"})
  fi
  if [ "${#ends[@]}" -gt 0 ]; then
    while IFS= read -r line; do
      [[ "$line" =~ ^$_HOOK_GH_PR_URL_RE ]] && urls=$((urls + 1))
    done <<<"$1"
  fi
  while IFS= read -r line; do
    [[ "$line" =~ ^$_HOOK_GH_PR_URL_RE ]] || continue
    line="${line%%[[:space:]]*}"
    for end in ${ends[@]+"${ends[@]}"}; do
      arg="${end#* }"
      arg="${arg#\#}"
      if [ "$arg" = - ]; then
        { [ "$level" -ge 2 ] && [ "$urls" = 1 ] && [ -z "$_HOOK_GH_W_CREATE_HEAD" ]; } || continue
        # With `-R`, only that repository's current branch.
        [ "${end%% *}" = - ] || _hook_gh_same_target "- $line" "${end%% *} ${line##*/}" || continue
      elif [[ "$arg" =~ ^[1-9][0-9]*$ ]] && [ "${end%% *}" = - ]; then
        { [ "$level" -ge 2 ] && _hook_gh_same_target "- $line" "$end"; } || continue
      else
        _hook_gh_same_target "- $line" "$end" || continue
      fi
      ended=$((ended + 1))
      continue 2
    done
    _hook_gh_pr_key_scope "$line" >/dev/null || continue
    ! _hook_gh_scope_unchecked "$_HOOK_GH_PR_SCOPE" || continue
    _hook_watch_record "$_HOOK_GH_PR_TOOL_DIR" "$_HOOK_GH_PR_KEY" "$_HOOK_GH_PR_SCOPE" \
      "$_HOOK_GH_PR_WATCH_ARGV" "$line" "$2" &&
      _HOOK_GH_W_LABELS="$_HOOK_GH_W_LABELS $line"
  done <<<"$1"
  # Every created pull request was ended in the same command: the watch
  # pass gives no checks reminder for such a create.
  [ "$ended" = 0 ] || [ "$ended" != "$urls" ] || _HOOK_GH_W_ENDED_ONLY=1
}

# Whether everything the classified command started checks for belongs to a
# repository without checks (_hook_gh_scope_unchecked), so no reminder is
# due: every created pull request's URL in output $1 (at least one), every
# counted push block (at least one; the hook payload's stderr is read too,
# as _hook_gh_rearm_pushed does), and every re-arm target named by URL or by
# `-R` plus a number. Anything it cannot place (a bare number, a branch, a
# quiet push) counts as checked, so the reminder stays.
_hook_gh_starts_unchecked_only() {
  local output="$1" line target arg repo owner name pair any
  [ -n "${AGENTGUARD_PR_WATCH_UNCHECKED:-}" ] && [ -n "$_HOOK_GH_W_STARTS" ] || return 1
  if [ -n "$_HOOK_GH_W_CREATES" ]; then
    any=0
    while IFS= read -r line; do
      [[ "$line" =~ ^$_HOOK_GH_PR_URL_RE ]] || continue
      _hook_gh_pr_key_scope "${line%%[[:space:]]*}" >/dev/null || return 1
      _hook_gh_scope_unchecked "$_HOOK_GH_PR_SCOPE" || return 1
      any=1
    done <<<"$output"
    [ "$any" = 1 ] || return 1
  fi
  if [ -n "$_HOOK_GH_W_PUSH" ]; then
    # The re-arm already read the payload's stderr when it ran; else read
    # it here (stderr: the setlocale warning a local C locale prints).
    line="${_HOOK_GH_W_PUSH_TEXT:-}"
    if [ -z "$line" ]; then
      line="$output"
      _hook_tool_response_is_string 2>/dev/null || line="$line"$'\n'"$(_hook_tool_stderr)"
    fi
    _hook_gh_push_blocks "$line"
    [ "$_HOOK_GH_PUSH_OVERFLOW" = 0 ] && [ -n "$_HOOK_GH_PUSHED" ] || return 1
    for pair in $_HOOK_GH_PUSHED; do
      _hook_gh_scope_unchecked "${pair%/*}" || return 1
    done
  fi
  for target in ${_HOOK_GH_W_TARGETS[@]+"${_HOOK_GH_W_TARGETS[@]}"}; do
    [ "${target%% *}" != forget ] || continue
    target="${target#* }"
    repo="${target%% *}"
    arg="${target#* }"
    arg="${arg#\#}"
    if _hook_gh_pr_key_scope "$arg" >/dev/null; then
      _hook_gh_scope_unchecked "$_HOOK_GH_PR_SCOPE" || return 1
    elif [ "$repo" != - ] && [[ "$arg" =~ ^[1-9][0-9]*$ ]]; then
      name="${repo##*/}"
      owner="${repo%/*}"
      owner="${owner##*/}"
      _hook_gh_owner_repo_ok "$owner" "$name" || return 1
      _hook_gh_lower line "${owner}_$name"
      _hook_gh_scope_unchecked "$line" || return 1
    else
      return 1
    fi
  done
  return 0
}

# Remove label $1 from _HOOK_GH_W_LABELS (space-led, space-separated),
# keeping that shape. `read -a` splits without pathname expansion: labels are
# URLs, which may hold `?`.
_hook_gh_drop_label() {
  local label out=''
  local -a labels=()
  read -r -a labels <<<"$_HOOK_GH_W_LABELS"
  for label in ${labels[@]+"${labels[@]}"}; do
    [ "$label" = "$1" ] || out="$out $label"
  done
  _HOOK_GH_W_LABELS="$out"
}

# Apply _HOOK_GH_W_TARGETS in command order.
#   rearm   re-arms the recorded pull requests `gh pr ready|update-branch`
#           named: a URL, or `-R owner/repo` (or host/owner/repo) plus a
#           number, names one key; a bare number (a leading `#` ignored)
#           names every recorded key of that number; a branch or no argument
#           re-arms all.
#   revive  the same for `gh pr reopen`, which also revives forgotten keys
#           (_hook_watch_rearm_key revives the one key a URL or `-R` names;
#           a bare number revives every forgotten key of that number, and a
#           branch or no argument every forgotten key): a reopened pull
#           request runs its checks again.
#   forget  forgets the one key a merge or close named, when $1 allows it:
#           1 for a URL or `-R` plus a number, 2 also for a bare number,
#           which counts only when exactly one key of the session, recorded
#           (open or terminal) or forgotten, has that number and it is open.
#           gh merges the number in whatever repository it runs in, so a
#           forget by number is a guess, and one that guessed wrong would
#           hide another pull request's checks: an ambiguous number forgets
#           nothing. Its label leaves _HOOK_GH_W_LABELS, so no labelled
#           reminder names a pull request the command ended (`create &&
#           merge` can still get the general one), while a later re-arm in
#           the same command (`close && reopen`) adds it back.
# With $2 set to 1 or 2, unresolved forgets collect their recorded URL labels
# in _HOOK_GH_W_RECONCILE_LABELS instead. The levels use the same target rules
# as $1, but never change obligations: a producer must confirm the result.
_hook_gh_apply_targets() {
  local forget="$1" reconcile="${2:-0}" target op repo arg key owner name state count open
  local base id label scope
  for target in ${_HOOK_GH_W_TARGETS[@]+"${_HOOK_GH_W_TARGETS[@]}"}; do
    op="${target%% *}"
    target="${target#* }"
    repo="${target%% *}"
    arg="${target#* }"
    arg="${arg#\#}"
    [ "$op" != forget ] || [ "$forget" -ge 1 ] || [ "$reconcile" -ge 1 ] || continue
    key=''
    if _hook_gh_pr_key_scope "$arg" >/dev/null; then
      key="$_HOOK_GH_PR_KEY"
    elif [[ "$arg" =~ ^[1-9][0-9]*$ ]]; then
      if [ "$repo" != - ]; then
        name="${repo##*/}"
        owner="${repo%/*}"
        owner="${owner##*/}"
        if ! _hook_gh_owner_repo_ok "$owner" "$name"; then
          continue
        fi
        _hook_gh_lower key "${owner}_${name}_$arg"
      elif [ "$op" = forget ]; then
        [ "$forget" -ge 2 ] || [ "$reconcile" -ge 2 ] || continue
        count=0 open=''
        while read -r name _ state; do
          [[ "$name" == *"_$arg" ]] || continue
          count=$((count + 1))
          [ "$state" != open ] || open="$name"
        done < <(_hook_watch_list "$_HOOK_GH_PR_TOOL_DIR" forgotten)
        [ "$count" = 1 ] && [ -n "$open" ] || continue
        key="$open"
      else
        while read -r key scope state; do
          [[ "$key" == *"_$arg" ]] || continue
          [ "$state" != forgotten ] || [ "$op" = revive ] || continue
          ! _hook_gh_scope_unchecked "$scope" || continue
          _hook_gh_add_labels "$(_hook_watch_rearm_key "$_HOOK_GH_PR_TOOL_DIR" "$key")"
        done < <(_hook_watch_list "$_HOOK_GH_PR_TOOL_DIR" forgotten)
        continue
      fi
    elif [ "$op" = forget ]; then
      continue
    fi
    if [ "$op" = forget ]; then
      if [ "$forget" -ge 1 ]; then
        _hook_watch_forget "$_HOOK_GH_PR_TOOL_DIR" "$key" &&
          _hook_gh_drop_label "$_HOOK_WATCH_KEY_LABEL"
      else
        _hook_watch_session_dir base || continue
        _hook_watch_tool_id "$_HOOK_GH_PR_TOOL_DIR" id || continue
        _hook_watch_read_key "$base/$id/keys/$key" || continue
        # Do not ask for another query once a newer producer result already
        # confirms completion. An old terminal record may predate a reopen.
        if _hook_watch_roots "$_HOOK_GH_PR_TOOL_DIR" &&
          _hook_watch_terminal "$key" &&
          [ "$_HOOK_WATCH_DONE_EPOCH" -gt "$_HOOK_WATCH_KEY_EPOCH" ]; then
          continue
        fi
        label="$_HOOK_WATCH_KEY_LABEL"
        _hook_gh_pr_key_scope "$label" >/dev/null || continue
        case " $_HOOK_GH_W_RECONCILE_LABELS " in
          *" $label "*) ;;
          *) _HOOK_GH_W_RECONCILE_LABELS="$_HOOK_GH_W_RECONCILE_LABELS $label" ;;
        esac
      fi
    elif [ -n "$key" ]; then
      # A key is "<scope>_<number>"; an unchecked repository's key stays as
      # it was (one recorded before the setting named it).
      _hook_gh_scope_unchecked "${key%_*}" && continue
      _hook_gh_add_labels "$(_hook_watch_rearm_key "$_HOOK_GH_PR_TOOL_DIR" "$key")"
    else
      _hook_gh_add_labels "$(_hook_gh_rearm_all)"
      [ "$op" = revive ] || continue
      while read -r key scope state; do
        [ "$state" = forgotten ] || continue
        ! _hook_gh_scope_unchecked "$scope" || continue
        _hook_gh_add_labels "$(_hook_watch_rearm_key "$_HOOK_GH_PR_TOOL_DIR" "$key")"
      done < <(_hook_watch_list "$_HOOK_GH_PR_TOOL_DIR" forgotten)
    fi
  done
}

# Re-arm recorded pull requests a successful push updated (see
# _hook_gh_push_scopes), from output $1. Push summaries go to stderr, so the
# hook payload's stderr is read as well unless the payload already holds a
# combined Codex or Muse string.
_hook_gh_rearm_pushed() {
  local text="$1" scope scopes=()
  # stderr: the setlocale warning a local C locale prints on restore.
  _hook_tool_response_is_string 2>/dev/null || text="$text"$'\n'"$(_hook_tool_stderr)"
  # For the watch pass's unchecked-repository judgment, which reads the same.
  _HOOK_GH_W_PUSH_TEXT="$text"
  while IFS= read -r scope; do
    [ -n "$scope" ] && scopes+=("$scope")
  done < <(_hook_gh_push_scopes "$text" "$_HOOK_GH_W_PUSH_FRAGMENT")
  [ "${#scopes[@]}" -gt 0 ] || return 0
  if [ "${scopes[0]}" = ALL ]; then
    _hook_gh_add_labels "$(_hook_gh_rearm_all)"
    return 0
  fi
  _hook_gh_add_labels "$(_hook_watch_rearm "$_HOOK_GH_PR_TOOL_DIR" "${scopes[@]}")"
}

# Re-arm every recorded pull request, printing their labels, except those of
# repositories without checks (_hook_gh_scope_unchecked): with that list
# set, the recorded scopes are re-armed one by one instead of with `ALL`.
_hook_gh_rearm_all() {
  local key scope seen=' '
  local -a keep=()
  if [ -z "${AGENTGUARD_PR_WATCH_UNCHECKED:-}" ]; then
    _hook_watch_rearm "$_HOOK_GH_PR_TOOL_DIR" ALL
    return
  fi
  while read -r key scope _; do
    [ -n "$key" ] || continue
    case "$seen" in *" $scope "*) continue ;; esac
    seen="$seen$scope "
    _hook_gh_scope_unchecked "$scope" || keep+=("$scope")
  done < <(_hook_watch_list "$_HOOK_GH_PR_TOOL_DIR")
  [ "${#keep[@]}" -eq 0 ] || _hook_watch_rearm "$_HOOK_GH_PR_TOOL_DIR" "${keep[@]}"
}

# Store in the variable named by $1 how to run a watcher in the background
# on this runtime: Claude Code's Bash tool option, or the shell tool's
# background or yield option elsewhere.
_hook_gh_background_advice() {
  local _bga_agent=''
  _hook_agent_name _bga_agent
  if [ "$_bga_agent" = claude ]; then
    printf -v "$1" '%s' 'Claude Code: run_in_background: true'
  else
    printf -v "$1" '%s' "your shell tool's background or yield option"
  fi
}

# Store in the variable named by $1 one `$2 <labels>` command per repository
# for the labels in $3: `git pr-watch` accepts only pull requests of the
# checkout it runs in, so labels from two repositories need two commands. One
# pass: each label's scope is computed once, and " <scope>=<index> " entries
# find its group by a builtin match.
_hook_gh_watch_commands() {
  local _wc_label _wc_scope _wc_index _wc_map=' ' _wc_out='' _wc_i
  local -a _wc_labels=() _wc_groups=()
  read -r -a _wc_labels <<<"$3"
  for _wc_label in ${_wc_labels[@]+"${_wc_labels[@]}"}; do
    _wc_scope=-
    _hook_gh_pr_key_scope "$_wc_label" >/dev/null && _wc_scope="$_HOOK_GH_PR_SCOPE"
    case "$_wc_map" in
      *" $_wc_scope="*)
        _wc_index="${_wc_map#* "$_wc_scope"=}"
        _wc_index="${_wc_index%% *}"
        _wc_groups[_wc_index]="${_wc_groups[_wc_index]} $_wc_label"
        ;;
      *)
        _wc_index="${#_wc_groups[@]}"
        _wc_groups[_wc_index]=" $_wc_label"
        _wc_map="$_wc_map$_wc_scope=$_wc_index "
        ;;
    esac
  done
  for ((_wc_i = 0; _wc_i < ${#_wc_groups[@]}; _wc_i++)); do
    _wc_out="$_wc_out${_wc_out:+ and }\`$2${_wc_groups[_wc_i]}\`"
  done
  [ "${#_wc_groups[@]}" -le 1 ] || _wc_out="$_wc_out, each from a checkout of its repository"
  printf -v "$1" '%s' "$_wc_out"
}

# Store in the variable named by $1 hint $2 with every `<labels>` token
# replaced by $3. Prefix and suffix expansion: a pattern replacement would
# treat `&` in the replacement specially in newer Bash.
_hook_gh_fill_hint() {
  local _fh_in="$2" _fh_out=''
  while :; do
    case "$_fh_in" in
      *'<labels>'*)
        _fh_out="$_fh_out${_fh_in%%<labels>*}$3"
        _fh_in="${_fh_in#*<labels>}"
        ;;
      *) break ;;
    esac
  done
  printf -v "$1" '%s' "$_fh_out$_fh_in"
}

# _hook_gh_checks_reminder [<watch-command>]
#
# Emit the general pull-request checks reminder, for output or commands that
# started checks nothing was recorded or re-armed for. It recommends
# AGENTGUARD_PR_WATCH_HINT when set; otherwise <watch-command> (default `git
# pr-watch --wait`) when it can run here (any given command, or `git-pr-watch`
# on PATH), with this runtime's background advice; otherwise `gh pr checks
# --watch`. A `<labels>` token in the hint becomes `<pr>`: no pull request
# is known here. Sets _HOOK_GH_WATCH_REMINDED. Callers de-duplicate.
_hook_gh_checks_reminder() {
  local watch="${1:-}" advice lead hint
  lead='PR checks gate: if this pushed or opened a GitHub pull request, it is not done or green until its checks pass on the pushed commit.'
  _HOOK_GH_WATCH_REMINDED=1
  if [ -n "${AGENTGUARD_PR_WATCH_HINT:-}" ]; then
    _hook_gh_fill_hint hint "$AGENTGUARD_PR_WATCH_HINT" '<pr>'
    _hook_remind "$lead $hint"
    return 0
  fi
  if [ -z "$watch" ] && command -v "$_HOOK_GH_PR_WATCH_ARGV" >/dev/null 2>&1; then
    watch='git pr-watch --wait'
  fi
  if [ -n "$watch" ]; then
    _hook_gh_background_advice advice
    _hook_remind "$lead Watch them in the background with \`$watch <pr>\` ($advice; never \`&\`, nohup, setsid, or disown) and report pending or failing checks instead of calling it green."
    return 0
  fi
  # shellcheck disable=SC2016 # Backticks are literal Markdown for the agent.
  _hook_remind "$lead"' Watch them in the background (`gh pr checks <pr> --repo <owner/repo> --watch --fail-fast`) and report pending or failing checks instead of calling it green.'
}

# _hook_gh_watch_pass <command-text> <output> <status|-> <background|-> [<watch-command>]
#
# The post-bash watch pass for one command, as post-bash runs it on the
# agent's own command and as a hook extension runs it on a command it
# unwrapped (a wrapper that runs `git push` for the agent):
#   <command-text>   the commands to judge, one or more lines of shell;
#   <output>         what they printed (stdout, or stdout and stderr); a push
#                    is also parsed with the hook payload's stderr, as
#                    post-bash does;
#   <status|->       their exit status, or `-` to read it from the payload;
#   <background|->   1 when the host ran the call in the background, 0 when
#                    not, or `-` to read it from the payload;
#   <watch-command>  the watcher to recommend, default `git pr-watch --wait`
#                    (a wrapper may name its own; recording still needs
#                    `git-pr-watch` on PATH).
# Fails, doing nothing, when the text runs no command that starts checks
# and none that merges or closes a pull request (a caller may then fall
# back to output evidence). Otherwise it succeeds, and for a successful
# command it records created pull requests, re-arms after `gh pr
# ready|reopen|update-branch` and pushes (a background call records nothing
# and a pushing one re-arms all), forgets pull requests `gh pr merge|close`
# ended (_hook_gh_pr_ends; only in a foreground call whose status the
# payload proves, _hook_tool_status_known, and is that of every command in
# it, _hook_gh_status_attributable, since a forget in error hides checks
# nobody watches), and reminds: after a record or re-arm, every time, with
# the watch commands; otherwise once per prompt per command text, with
# _hook_gh_checks_reminder, and not at all when this hook process already
# gave a PR checks reminder (_HOOK_GH_WATCH_REMINDED, say post-bash's own
# for a wrapped push's printed summary), so a wrapped command gets one
# general reminder, not two. A merge/close with unknown status instead
# recommends one-shot producer reconciliation for unambiguous recorded keys,
# and so does a re-arm the command then merged or closed without a status
# that proves it (_hook_gh_drop_ended_arms). A create or re-arm a proven
# merge or close ended, and checks started only in repositories without
# checks (AGENTGUARD_PR_WATCH_UNCHECKED), get no reminder.
# AGENTGUARD_WATCH=0 turns recording, re-arming, and forgetting
# off; AGENTGUARD_PR_WATCH_HINT replaces the advice,
# its `<labels>` token filled in. Needs Bash 4 (the command classifier).
# Sets _HOOK_GH_WATCH_LABELS (the labels recorded or re-armed),
# _HOOK_GH_WATCH_PASS_REMINDED (1 when this call reminded, reset at entry),
# and _HOOK_GH_WATCH_REMINDED once the command's reminder is handled: given,
# skipped as a repeat within the prompt, or found not due.
_hook_gh_watch_pass() {
  local text="$1" output="$2" status="$3" background="$4" watch="${5:-}"
  local hint command advice key known lead reconcile=0 forget=0 level=2
  _HOOK_GH_W_LABELS=''
  _HOOK_GH_W_RECONCILE_LABELS=''
  _HOOK_GH_WATCH_LABELS=''
  _HOOK_GH_WATCH_PASS_REMINDED=''
  # Post hooks still scan output when native execution cwd is unusable, but
  # repository bookkeeping must never run in the hook host's fallback cwd.
  [ "${_HOOK_COMMAND_CWD_VALID:-1}" = 1 ] || return 0
  _hook_gh_watch_prefilter "$text" || return 1
  _hook_gh_classify "$text" || return 1
  # The bookkeeping below can empty or extend the targets; the unchecked
  # judgment at the reminder reads them as classified.
  local -a classified=(${_HOOK_GH_W_TARGETS[@]+"${_HOOK_GH_W_TARGETS[@]}"})
  local classified_creates="$_HOOK_GH_W_CREATES"
  _HOOK_GH_W_PUSH_TEXT=''
  _HOOK_GH_W_ENDED_ONLY=''
  _HOOK_GH_W_DROPPED_IDX=' '
  # Merge/close-only calls do not start checks. Without existing obligations
  # there is nothing to forget or reconcile, so no reason to read the status.
  if [ -z "$_HOOK_GH_W_STARTS" ]; then
    ! _hook_flag_disabled "${AGENTGUARD_WATCH:-}" && [ -d "$_HOOK_STATE_DIR/watch" ] || return 0
  fi
  # Missing status still conservatively records/re-arms obligations, but
  # cannot prove a command succeeded or justify forgetting its target.
  if [ "$status" != - ]; then
    known="$status"
  else
    _hook_tool_status_known known
  fi
  status="${known:-0}"
  [ "$status" = 0 ] || return 0
  # Only a successful create, push, gh re-arm, or forget feeds the
  # obligations, and push parsing runs only once this session recorded
  # something to re-arm.
  if ! _hook_flag_disabled "${AGENTGUARD_WATCH:-}" &&
    { [ -n "$_HOOK_GH_W_CREATES" ] || [ "${#_HOOK_GH_W_TARGETS[@]}" -gt 0 ] ||
      { [ -n "$_HOOK_GH_W_PUSH" ] && [ -d "$_HOOK_STATE_DIR/watch" ]; }; } &&
    _hook_load_watch; then
    # A call the host runs in the background (Claude Code run_in_background,
    # a Muse background shell) reports before the command has done anything:
    # it records nothing (no URL yet), and a push re-arms every recorded pull
    # request rather than none, since a nuisance re-arm beats a missed one
    # and the producer's push-race guard covers an early check.
    if [ "$background" = - ]; then
      background=0
      _hook_tool_runs_in_background && background=1
    fi
    if [ "$background" = 1 ]; then
      _HOOK_GH_W_CREATES=''
      _HOOK_GH_W_TARGETS=()
    fi
    # The hint is free text the Stop hook repeats: how to start a watcher.
    # A `<labels>` token in it is replaced by the pull requests a message
    # names.
    hint="${AGENTGUARD_PR_WATCH_HINT:-Run \`${watch:-git pr-watch --wait} <labels>\` in the background (one run per repository, from its checkout) and act on its result when it exits.}"
    if [ -n "$known" ] && _hook_gh_status_attributable "$text" &&
      _hook_gh_status_attributable "${AGENTGUARD_CMD_TRIMMED:-$text}"; then
      forget=2
      # GH_REPO (set in the command or inherited) points gh at another
      # repository than the checkout's, so a bare number says even less
      # about which pull request ended.
      [ -z "${GH_REPO:-}" ] || forget=1
      case "$text ${AGENTGUARD_CMD_TRIMMED:-}" in *GH_REPO*) forget=1 ;; esac
    fi
    [ -z "$_HOOK_GH_W_CREATES" ] || _hook_gh_record_output "$output" "$hint" "$forget"
    [ -d "$_HOOK_STATE_DIR/watch" ] || _HOOK_GH_W_TARGETS=()
    # How far a target may be resolved without a proven status: GH_REPO
    # (set in the command or inherited) points gh at another repository
    # than the checkout's, so a bare number names nothing for sure.
    level=2
    [ -z "${GH_REPO:-}" ] || level=1
    case "$text ${AGENTGUARD_CMD_TRIMMED:-}" in *GH_REPO*) level=1 ;; esac
    # Re-arms the command then merged or closed; an unproven merge turns
    # them into one-shot checks where it can.
    _hook_gh_drop_ended_arms "$forget" "$level"
    # A standalone merge/close with no status needs the producer's final
    # state instead. Reuse exactly the conservative target resolver above;
    # never guess a repository from an ambiguous bare number.
    if [ "$background" = 0 ] && [ -z "$known" ] && [ -z "$_HOOK_GH_W_STARTS" ]; then
      reconcile="$level"
    fi
    _hook_gh_apply_targets "$forget" "$reconcile"
    if [ -n "$_HOOK_GH_W_PUSH" ] && [ -d "$_HOOK_STATE_DIR/watch" ]; then
      if [ "$background" = 1 ]; then
        _hook_gh_add_labels "$(_hook_gh_rearm_all)"
      else
        _hook_gh_rearm_pushed "$output"
      fi
    fi
  fi
  _HOOK_GH_WATCH_LABELS="${_HOOK_GH_W_LABELS# }"
  # One-shot final-state checks: for a merge or close with no status, and
  # for re-arms dropped behind a merge or close the status does not prove,
  # even when the command also started other checks.
  if [ -n "$_HOOK_GH_W_RECONCILE_LABELS" ] &&
    command -v "$_HOOK_GH_PR_WATCH_ARGV" >/dev/null 2>&1; then
    key="pr-reconcile-$(printf '%s' "$_HOOK_GH_W_RECONCILE_LABELS" | cksum | tr -d ' ')"
    if _hook_once_per_prompt "$key"; then
      if [ -n "${AGENTGUARD_PR_WATCH_HINT:-}" ]; then
        _hook_gh_fill_hint hint "$AGENTGUARD_PR_WATCH_HINT" "${_HOOK_GH_W_RECONCILE_LABELS# }"
      else
        _hook_gh_watch_commands command 'git pr-watch' "$_HOOK_GH_W_RECONCILE_LABELS"
        hint="Confirm its final state with $command. Run from the owning repository checkout; this one-shot query updates watch completion."
      fi
      if [ -n "$known" ]; then
        lead="This command's exit status is not every command's, so it does not show that its merge or close succeeded."
      else
        lead='The runtime did not report an exit status for this merge or close.'
      fi
      _hook_remind "$lead $hint Pending or failing pull requests still need attention and a watcher."
      _HOOK_GH_WATCH_PASS_REMINDED=1
      [ -n "$_HOOK_GH_W_STARTS" ] || _HOOK_GH_WATCH_REMINDED=1
    fi
  fi
  if [ -z "$_HOOK_GH_W_STARTS" ]; then
    # The only start was a re-arm the command then ended: its reminder is
    # handled (the one-shot check above, or none due), so post-bash's
    # output evidence must not stand in for it.
    [ "$_HOOK_GH_W_DROPPED_IDX" = ' ' ] || _HOOK_GH_WATCH_REMINDED=1
    return 0
  fi
  # A create whose every pull request a proven merge or close in the same
  # command ended, with nothing else started: nothing is left to watch, as
  # for a dropped re-arm (_hook_gh_drop_ended_arms).
  if [ -z "$_HOOK_GH_WATCH_LABELS" ] && [ -n "${_HOOK_GH_W_ENDED_ONLY:-}" ] &&
    [ -z "$_HOOK_GH_W_PUSH" ]; then
    for key in ${classified[@]+"${classified[@]}"}; do
      [ "${key%% *}" = forget ] || break
    done
    if [ "${#classified[@]}" -eq 0 ] || [ "${key%% *}" = forget ]; then
      _HOOK_GH_WATCH_REMINDED=1
      return 0
    fi
  fi
  # Checks started only in repositories that run none: nothing to watch, and
  # a watcher would only stall on "no checks". Marked handled so post-bash's
  # output-evidence reminder does not stand in for it.
  if [ -z "$_HOOK_GH_WATCH_LABELS" ] && [ -n "${AGENTGUARD_PR_WATCH_UNCHECKED:-}" ]; then
    # Judge what the command started as classified (the bookkeeping above
    # may have cleared targets and creates), less the re-arms it ended.
    _HOOK_GH_W_TARGETS=()
    for ((key = 0; key < ${#classified[@]}; key++)); do
      case "$_HOOK_GH_W_DROPPED_IDX" in *" $key "*) continue ;; esac
      _HOOK_GH_W_TARGETS+=("${classified[key]}")
    done
    _HOOK_GH_W_CREATES="$classified_creates"
    if _hook_gh_starts_unchecked_only "$output"; then
      _HOOK_GH_WATCH_REMINDED=1
      return 0
    fi
  fi
  if [ -n "$_HOOK_GH_WATCH_LABELS" ]; then
    # Every record or re-arm is new work, so it always reminds, even when the
    # same command ran earlier in the prompt.
    _HOOK_GH_WATCH_REMINDED=1
    _HOOK_GH_WATCH_PASS_REMINDED=1
    lead="PR checks gate: this started checks on $_HOOK_GH_WATCH_LABELS, which is not done or green until they pass on the pushed commit."
    if [ -z "$known" ]; then
      lead="PR checks gate: this command may have started checks on $_HOOK_GH_WATCH_LABELS; the runtime did not report an exit status. Keep watching until the current head is confirmed green or the pull request is merged or closed."
    fi
    if [ -n "${AGENTGUARD_PR_WATCH_HINT:-}" ]; then
      _hook_gh_fill_hint hint "$AGENTGUARD_PR_WATCH_HINT" "$_HOOK_GH_WATCH_LABELS"
      _hook_remind "$lead $hint"
      return 0
    fi
    _hook_gh_watch_commands command "${watch:-git pr-watch --wait}" "$_HOOK_GH_WATCH_LABELS"
    _hook_gh_background_advice advice
    _hook_remind "$lead Watch them in the background with $command ($advice; never \`&\`, nohup, setsid, or disown) and act on its result when it exits; report pending or failing checks instead of calling it green. Restart it after every exit until it reports done, unless it reports a stall (report that instead); a foreground run is killed at the tool timeout and silently stops watching."
    return 0
  fi
  # Otherwise once per prompt for the same command text: re-running it while
  # monitoring must not repeat the reminder.
  [ -z "${_HOOK_GH_WATCH_REMINDED:-}" ] || return 0
  key="pr-checks-$(printf '%s' "command:$text" | cksum | tr -d ' ')"
  if _hook_once_per_prompt "$key"; then
    _hook_gh_checks_reminder "$watch"
    _HOOK_GH_WATCH_PASS_REMINDED=1
  else
    # Already reminded for this command in the prompt: the output it printed
    # is handled too, so post-bash's output-evidence reminder must not stand
    # in for it with another watcher.
    _HOOK_GH_WATCH_REMINDED=1
  fi
  return 0
}
