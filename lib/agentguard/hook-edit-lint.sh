# shellcheck shell=bash
# hook-edit-lint.sh — edit-time lint shared by the edit and shell hooks.
#
# agent-hook-post-edit lints files after an edit tool wrote them, and
# agent-hook-post-bash lints files a shell command wrote in place (see
# hook-shell-edit.sh). Both report the same findings the same way, under one
# time budget per hook, so this file is their single definition. Bash parses
# a whole file on source, and most post-bash calls lint nothing, so
# hook-helpers.sh sources this only on first use through _hook_load_edit_lint.
# Requires hook-helpers.sh. Sourcing defines functions and constants only.

# Whether absolute path $1 is scratch: under a temp directory (/tmp,
# /var/tmp, $TMPDIR, and their macOS /private forms) and not inside a
# checkout there. Agents keep scratch in temp (PR bodies, throwaway probes),
# and formatting or linting it only injects findings about files no commit
# will carry. A checkout under temp (a CI runner's or container's work tree,
# a `mktemp -d` clone) is real work and is still checked. A checkout is a
# Git, Sapling, Mercurial, or Jujutsu marker (.git, .sl, .hg, .jj; .git may
# be a linked worktree's file) between the file and a temp root, so a
# repository that merely contains $TMPDIR does not count; any one root that
# finds the file loose makes it scratch. Failing toward linting is cheap,
# so:
# - a path with a `..` segment is never scratch (matching it would need
#   normalization);
# - a temp root that contains $HOME is ignored (TMPDIR=$HOME, or HOME=/tmp
#   in a container), since home files such as agent configs are real work.
# Builtins only: this runs once per edited file.
_hook_edit_is_scratch() {
  local root dir tmpdir="${TMPDIR:-}" home="${HOME:-}" private_tmpdir=''
  case "$1" in
    */../* | */..) return 1 ;;
  esac
  while [[ "$tmpdir" == */ ]]; do tmpdir="${tmpdir%/}"; done
  while [[ "$home" == */ ]]; do home="${home%/}"; done
  # macOS TMPDIR is /var/folders/..., which tools may report as its real
  # /private/var/folders/... path.
  case "$tmpdir" in
    /var/* | /tmp/*) private_tmpdir="/private$tmpdir" ;;
  esac
  for root in /tmp /var/tmp /private/tmp /private/var/tmp "$tmpdir" "$private_tmpdir"; do
    [ -n "$root" ] || continue
    case "$1" in
      "$root"/*) ;;
      *) continue ;;
    esac
    if [ -n "$home" ]; then
      case "$home/" in
        "$root"/*) continue ;;
      esac
    fi
    # $1 is under $root, so stripping components reaches $root exactly.
    dir="${1%/*}"
    while [ "$dir" != "$root" ]; do
      if [ -e "$dir/.git" ] || [ -e "$dir/.sl" ] || [ -e "$dir/.hg" ] || [ -e "$dir/.jj" ]; then
        continue 2
      fi
      dir="${dir%/*}"
    done
    return 0
  done
  return 1
}

# Group the newline-separated paths in $1 by directory into the parallel
# arrays _HOOK_EDIT_DIRS and _HOOK_EDIT_LISTS (each list newline-separated,
# in first-seen order), keeping only existing regular files that are not
# scratch (_hook_edit_is_scratch), so scratch is neither formatted nor linted.
# Plain indexed arrays: these hooks still run under Bash 3.2 on stock macOS,
# which has no associative arrays. Relative paths are made absolute against
# $PWD BEFORE any `cd`: a relative `src/main.js` would otherwise re-resolve
# against the lint directory and look for `src/src/main.js`, silently linting
# nothing.
_hook_edit_group_dirs() {
  local fp abs_fp dir idx i
  _HOOK_EDIT_DIRS=()
  _HOOK_EDIT_LISTS=()
  while IFS= read -r fp; do
    [ -n "$fp" ] || continue
    [ -f "$fp" ] || continue
    case "$fp" in
      /*) abs_fp="$fp" ;;
      *) abs_fp="$PWD/$fp" ;;
    esac
    ! _hook_edit_is_scratch "$abs_fp" || continue
    dir="${abs_fp%/*}"
    [ -n "$dir" ] || dir=/
    idx=-1
    i=0
    while [ "$i" -lt "${#_HOOK_EDIT_DIRS[@]}" ]; do
      if [ "${_HOOK_EDIT_DIRS[i]}" = "$dir" ]; then
        idx=$i
        break
      fi
      i=$((i + 1))
    done
    if [ "$idx" -lt 0 ]; then
      _HOOK_EDIT_DIRS+=("$dir")
      _HOOK_EDIT_LISTS+=("$abs_fp")
    else
      _HOOK_EDIT_LISTS[idx]="${_HOOK_EDIT_LISTS[idx]}
$abs_fp"
    fi
  done <<<"$1"
}

# Edit-time lint runs `sley hook lint --stdin`, the same checks the commit gate
# runs, once for each directory, and turns findings into agent context. Edit
# time and commit time therefore agree on what is wrong with a file, and files
# no commit ever checks (a generated ~/.codex/config.toml, a self-written app
# config) are checked too. Commit readiness itself stays in the VCS hook.

# At most this many directories are linted at the same time. Each run may start
# many linters of its own.
_HOOK_EDIT_LINT_JOBS=4

# Lint every group of _hook_edit_group_dirs. $1 is the SLEY_CALLER, and $2 the
# warning's opening sentence (default: edited files).
#
# Several directories are linted side by side, because some linters take a
# second to start. They stay separate runs, each from its own directory: in one
# run for all, linters would look for their settings elsewhere, and one file
# that cannot be linted, or takes too long, would hide the findings in the
# others.
# shellcheck disable=SC2329 # Called through _hook_timed.
_hook_edit_lint_all() {
  local caller="$1" lead="${2:-}" i=0 count=${#_HOOK_EDIT_DIRS[@]}
  local left started results result
  if [ "$count" -le 1 ]; then
    [ "$count" -eq 0 ] ||
      _hook_edit_lint_dir "${_HOOK_EDIT_DIRS[0]}" "${_HOOK_EDIT_LISTS[0]}" "$caller" "$lead"
    return 0
  fi
  _hook_edit_lint_budget left
  started=$SECONDS
  # The hook waits for this subshell in the foreground, as it does for a single
  # directory: a signal to the hook takes effect once lint has ended.
  results=$(_hook_edit_lint_parallel "$caller" "$left" "$count")
  _HOOK_EDIT_LINT_SPENT=$((_HOOK_EDIT_LINT_SPENT + SECONDS - started))
  # One result per directory, in the order of the edit; none after a signal.
  while [ "$i" -lt "$count" ] && IFS= read -r -d $'\036' result; do
    case "$result" in
      quiet) ;;
      timeout) _hook_edit_lint_timed_out ;;
      findings:*) _hook_edit_lint_warn "${result#findings:}" "$lead" ;;
      # It had no turn, or its result could not be stored: lint it here, in
      # what is left of the time.
      *) _hook_edit_lint_dir "${_HOOK_EDIT_DIRS[i]}" "${_HOOK_EDIT_LISTS[i]}" "$caller" "$lead" ;;
    esac
    i=$((i + 1))
  done <<<"$results"
  return 0
}

# Lint the first $3 groups side by side as SLEY_CALLER $1, in $2 seconds in all
# (`off` for no limit), and print for each what _hook_edit_lint_digest makes of
# it, or `missing`, ended by the ASCII record separator. After a signal it
# prints nothing. Sets a trap and owns its temporary directory, so call it in a
# subshell; the hook itself may be gone when it ends.
# shellcheck disable=SC2329 # Called from _hook_edit_lint_all.
_hook_edit_lint_parallel() {
  local caller="$1" left="$2" count="$3"
  local i=0 oldest=0 jobs pid stopped='' store='' started=$SECONDS began
  local status seconds given output='' digest
  local -a pids=()
  # A signal to the hook's process group reaches the runs as well; one that
  # reached only this shell is passed on. Either way each run stops its linter.
  trap 'stopped=1; for pid in ${pids[@]+"${pids[@]:oldest}"}; do kill -TERM "$pid" 2>/dev/null; done' TERM HUP INT
  # More runs than processors would only make all of them slower, and a time
  # limit would then stop each of them instead of the last ones.
  jobs=$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null) || jobs=''
  case "$jobs" in
    [1-9]) [ "$jobs" -lt "$_HOOK_EDIT_LINT_JOBS" ] || jobs=$_HOOK_EDIT_LINT_JOBS ;;
    *) jobs=$_HOOK_EDIT_LINT_JOBS ;;
  esac
  store=$(mktemp -d "${TMPDIR:-/tmp}/agentguard-lint.XXXXXX" 2>/dev/null) || store=''
  # The runs change their directory.
  case "$store" in
    '' | /*) ;;
    *) store="$PWD/$store" ;;
  esac

  while [ -n "$store" ] && [ "$i" -lt "$count" ]; do
    # At the limit, wait for the oldest run: Bash 3.2 has no `wait -n`.
    if [ $((i - oldest)) -ge "$jobs" ]; then
      _hook_edit_lint_wait "${pids[oldest]}"
      oldest=$((oldest + 1))
    fi
    given=$left
    [ "$given" = off ] || given=$((given - (SECONDS - started)))
    if [ -n "$stopped" ] || { [ "$given" != off ] && [ "$given" -le 0 ]; }; then break; fi
    (
      began=$SECONDS
      status=0
      _hook_edit_lint_run "${_HOOK_EDIT_DIRS[i]}" "${_HOOK_EDIT_LISTS[i]}" "$caller" "$given" \
        >"$store/$i.out" || status=$?
      # Last, so that a full disk leaves no result that looks complete.
      printf '%s %s %s\n' "$status" "$((SECONDS - began))" "$given" >"$store/$i.status"
    ) >/dev/null 2>&1 &
    pids+=("$!")
    # A signal between the test and the assignment did not see this run.
    [ -z "$stopped" ] || kill -TERM "$!" 2>/dev/null
    i=$((i + 1))
  done
  while [ "$oldest" -lt "${#pids[@]}" ]; do
    _hook_edit_lint_wait "${pids[oldest]}"
    oldest=$((oldest + 1))
  done

  i=0
  while [ "$i" -lt "$count" ]; do
    digest=missing
    if [ -n "$store" ] && [ -s "$store/$i.status" ] &&
      read -r status seconds given <"$store/$i.status"; then
      digest=$(_hook_edit_lint_digest "$status" "$(cat "$store/$i.out")" "$given" "$seconds")
    fi
    output+="${digest//$'\036'/}"$'\036'
    i=$((i + 1))
  done
  [ -z "$store" ] || rm -rf -- "$store"
  [ -n "$stopped" ] || printf '%s' "$output"
}

# Wait until background process $1 has ended and return its status. A signal
# with a trap interrupts `wait` (status above 128) while the process still runs.
# Never call it twice for one process: its id may then name another one.
# shellcheck disable=SC2329 # Called from the lint functions.
_hook_edit_lint_wait() {
  local wait_status
  while :; do
    wait_status=0
    wait "$1" || wait_status=$?
    [ "$wait_status" -gt 128 ] && kill -0 "$1" 2>/dev/null || return "$wait_status"
  done
}

# Lint one directory. $1 is the directory, $2 its newline-separated absolute
# files, $3 the SLEY_CALLER, and $4 the warning's opening sentence.
# shellcheck disable=SC2329 # Called from _hook_edit_lint_all.
_hook_edit_lint_dir() {
  local output status=0 left started digest
  _hook_edit_lint_budget left
  if [ "$left" = 0 ]; then
    _hook_edit_lint_timed_out
    return 0
  fi
  started=$SECONDS
  output=$(_hook_edit_lint_run "$1" "$2" "$3" "$left") || status=$?
  _HOOK_EDIT_LINT_SPENT=$((_HOOK_EDIT_LINT_SPENT + SECONDS - started))
  digest=$(_hook_edit_lint_digest "$status" "$output" "$left" "$((SECONDS - started))")
  case "$digest" in
    timeout) _hook_edit_lint_timed_out ;;
    findings:*) _hook_edit_lint_warn "${digest#findings:}" "${4:-}" ;;
  esac
}

# Run Sley from directory $1 on the newline-separated files $2 as SLEY_CALLER
# $3, for at most $4 seconds (`off` for no limit). Prints the linters' output
# and returns their status. Changes the directory and sets a trap, so call it in
# a subshell.
#
# Lint is guarded by _hook_timeout_prefix: TERM to the linter's whole process
# group when the time runs out, so a linter can remove its lock and temp files,
# then KILL 2 s later. The guard runs as a background job: GNU timeout sends
# that KILL only while sley itself is alive, so a helper that survives sley's
# exit, still holding the output, is killed by _hook_edit_lint_reap instead of
# holding the hook.
# shellcheck disable=SC2329 # Called from the lint functions.
_hook_edit_lint_run() {
  local dir="$1" files="$2" caller="$3" left="$4"
  local forwarded='' guard_pid='' guard_status=0
  local -a guard=()
  cd "$dir" || return 2
  if [ "$left" != off ]; then
    _hook_timeout_prefix "$left" 2
    guard=("${_HOOK_TIMEOUT_PREFIX[@]}")
  fi
  # A signal to the hook's process group reaches this subshell but not the
  # linter, which the guard keeps in its own group: relay it to the guard
  # as TERM, which stops the linter's group, keep waiting, and reap as
  # after a timeout. Without the trap the signal would kill this reaper
  # and leave a surviving helper holding the lint output. The trap is set
  # before the guard starts, so no signal falls between the two.
  trap 'forwarded=1; [ -z "$guard_pid" ] || kill -TERM "$guard_pid" 2>/dev/null' TERM HUP INT
  SLEY_CALLER="$caller" NO_COLOR=1 ${guard[@]+"${guard[@]}"} sley hook lint --stdin <<<"$files" 2>&1 &
  guard_pid=$!
  [ -z "$forwarded" ] || kill -TERM "$guard_pid" 2>/dev/null
  _hook_edit_lint_wait "$guard_pid" || guard_status=$?
  # Without a guard the process is Sley itself, which leads no group.
  [ "$left" != off ] || return "$guard_status"
  case "$guard_status" in
    124 | 137) _hook_edit_lint_reap "$guard_pid" ;;
    *) [ -z "$forwarded" ] || _hook_edit_lint_reap "$guard_pid" ;;
  esac
  return "$guard_status"
}

# Print what one run means for the agent: `quiet`, `timeout`, or `findings:` and
# the findings. $1 is its status, $2 its output, $3 the seconds it was given (or
# `off`), and $4 the seconds it took.
# Statuses follow autolint(1): a linter's own nonzero status other than 2 is
# passed through and means findings (git config exits 128, php -l 255), so
# report every status except the ones that mean lint did not run or finish:
# 2 (could not run), 125 (internal failure), 127 (missing dependency), and
# 129, 130, 143 (cancelled). The commit gate already reports those.
# shellcheck disable=SC2329 # Called from the lint functions.
_hook_edit_lint_digest() {
  local status="$1" output="$2" left="$3" seconds="$4" total
  case "$status" in
    0 | 2 | 125 | 127 | 129 | 130 | 143)
      printf quiet
      return 0
      ;;
    # The guard exits 124 on a timeout, and GNU timeout 137 when the grace's
    # KILL was needed. Sley passes linter statuses through, so a linter's own
    # 124 or 137 is told apart by the clock: a timeout used up the budget.
    124 | 137)
      if [ "$left" != off ] && [ "$seconds" -ge $((left - 1)) ]; then
        printf timeout
        return 0
      fi
      ;;
  esac
  # Bound the context: a malformed generated file can produce many findings,
  # and the first lines already tell the agent what to fix. Say when lines
  # were cut so the agent knows the list is incomplete.
  total=$(printf '%s\n' "$output" | wc -l | tr -d ' ')
  output=$(printf '%s\n' "$output" | sed -n '1,40p')
  [ "$total" -le 40 ] || output="$output
... $((total - 40)) more lines not shown; run checkrun lint on these files for the full report."
  printf 'findings:%s' "$output"
}

# Give the agent findings $1 after the opening sentence $2 (default: edited
# files).
# shellcheck disable=SC2329 # Called from the lint functions.
_hook_edit_lint_warn() {
  local output="$1" lead="${2:-Lint reported findings in edited files.}"
  # Lint covers whole files, including spelling (typos), so findings can
  # predate this edit. Steer the agent toward what its edit introduced and
  # toward real errors, and away from renaming keys or identifiers a tool or
  # caller reads just to satisfy a spell check.
  _hook_warn "$lead Fix errors and anything this edit introduced; findings elsewhere may predate it, and do not rename keys, values, or identifiers something else reads only to satisfy a spelling check:
$output"
}

# Edit-time lint gets one time budget per hook, shared by every directory the
# hook lints: AGENTGUARD_POST_EDIT_LINT_TIMEOUT seconds of lint (default 20,
# `0` for none; anything else that is not a whole number up to 99999 keeps the
# default). Formatting between lint runs does not count. Some linters take
# most of a minute on large files, and post-edit itself has a 60 s host
# timeout (see share/agentguard/integrations), past which the host kills it
# and the agent sees nothing. A lint that runs out is stopped with a note,
# because the commit gate lints the same files anyway. Stores the seconds
# left into the variable named by $1, `0` once the budget is spent, or `off`.
# SECONDS has whole-second resolution, which a budget in seconds can afford.
_HOOK_EDIT_LINT_SPENT=0
_HOOK_EDIT_LINT_SECONDS=''
# shellcheck disable=SC2329 # Called from the lint functions.
_hook_edit_lint_budget() {
  # Prefixed locals: printf -v below writes the caller's variable by name.
  local _lint_budget="${AGENTGUARD_POST_EDIT_LINT_TIMEOUT:-20}" _lint_left
  case "$_lint_budget" in
    '' | *[!0-9]* | ??????*) _lint_budget=20 ;;
  esac
  _lint_budget=$((10#$_lint_budget))
  _HOOK_EDIT_LINT_SECONDS="$_lint_budget"
  if [ "$_lint_budget" -eq 0 ]; then
    printf -v "$1" off
    return 0
  fi
  _lint_left=$((_lint_budget - _HOOK_EDIT_LINT_SPENT))
  [ "$_lint_left" -gt 0 ] || _lint_left=0
  printf -v "$1" '%s' "$_lint_left"
}

# After a GNU guard ($1, whose pid is its process-group id because
# GNU timeout makes itself a group leader) timed out or was sent a relayed
# signal: give the rest of the group the 2 s grace to finish cleaning up
# after the TERM timeout already sent, then
# KILL whatever is left. GNU timeout skips that KILL when sley itself exited
# on TERM, and a surviving helper would hold the lint output open. The
# portable guard KILLs its group itself, and its pid is not a group id, so it
# is left alone. Probing the group (kill -0) right before the KILL keeps the
# id from naming a reused group: an id stays reserved while it has members.
# Runs only after a timeout or a signal, so its sleeps cost nothing on the
# normal path.
# shellcheck disable=SC2329 # Called from the lint functions.
_hook_edit_lint_reap() {
  local group="$1" tick=0
  case "${_HOOK_TIMEOUT_BACKEND:-}" in
    gnu | gtimeout) ;;
    *) return 0 ;;
  esac
  while [ "$tick" -lt 20 ] && kill -0 -- "-$group" 2>/dev/null; do
    sleep 0.1 || break
    tick=$((tick + 1))
  done
  kill -0 -- "-$group" 2>/dev/null && kill -KILL -- "-$group" 2>/dev/null
  return 0
}

# Record that the lint budget ran out: one note to the agent per hook, the
# `lint` entry in the record's `timeouts`, and the time charged to a
# `lint_timeout` phase instead of `lint`.
_HOOK_EDIT_LINT_TIMED_OUT=''
# shellcheck disable=SC2329 # Called from the lint functions.
_hook_edit_lint_timed_out() {
  _hook_phase_rename lint_timeout
  [ -z "$_HOOK_EDIT_LINT_TIMED_OUT" ] || return 0
  _HOOK_EDIT_LINT_TIMED_OUT=1
  _hook_telemetry_note _HOOK_TELEMETRY_TIMEOUTS lint
  _hook_warn "Lint stopped after $_HOOK_EDIT_LINT_SECONDS s (AGENTGUARD_POST_EDIT_LINT_TIMEOUT); files it had not finished were not linted. The commit gate still lints them."
}

# Last line: the whole file was read (see _hook_load_module).
_HOOK_EDIT_LINT_MODULE_READY=1
