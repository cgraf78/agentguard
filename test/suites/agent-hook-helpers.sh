#!/usr/bin/env bash
# agent-hook-helpers.sh — shared setup for AI agent hook test shards.

# shellcheck disable=SC1090,SC1091,SC2030,SC2031,SC2034 # dynamic sources, subshell fixtures, shared fixture vars
# A hook that a test starts without input must find it closed. An agent's shell
# has an open pipe there, and hooks wait seconds for a payload.
exec </dev/null

set -o pipefail
export NO_COLOR=1
export AGENTGUARD_HIVE_MEMORY_HOOKS=0
# The test runner may itself be launched by Codex. Most hook fixtures below set
# explicit agent env, and the "no env" cases should stay no-env even when
# their parent process is Codex.
export AGENTGUARD_PROCESS_DETECT=0
# Fake ancestor pids for canned `ps` tables. They sit above every supported
# kernel's pid ceiling (Linux PID_MAX_LIMIT is 4194304; macOS and the BSDs stop
# at 99999), so no real process can hold one. A small constant could be the
# shell under test's own pid on a busy runner (macOS hands out pids in the low
# thousands mid-suite), turning the canned chain into a self-loop that reads
# as a complete non-match.
export MOCK_AGENT_PID=9004242 MOCK_WRAPPER_PID=9004243
# Same reasoning for inherited identity env: the runner may be launched by any
# agent (Claude exports CLAUDE_CODE_SESSION_ID into tool subprocesses, Codex
# CODEX_THREAD_ID, etc.). Scrub those so "no env" and explicit-agent fixtures are
# hermetic regardless of which agent runs the suite. Tests that need a signal set
# it explicitly in their own subshell.
unset CLAUDE_CODE_SESSION_ID CLAUDE_CODE_CURRENT_SESSION_ID \
  CODEX_THREAD_ID CODEX_INTERNAL_ORIGINATOR_OVERRIDE MUSE_SESSION_ID \
  GROK_SESSION_ID GROK_HOOK_EVENT GROK_WORKSPACE_ROOT GROK_HOOK_NAME AGENT \
  AI_AGENT PI_SESSION_ID AGENTGUARD_OPENCODE_SESSION_ID \
  HIVE_MEMORY_HOOK_ACTIVE
# The hook state root resolves from XDG_RUNTIME_DIR/XDG_STATE_HOME, and the
# protected-bare classifier cache resolves from XDG_CACHE_HOME. Scrub the ambient
# values (devservers set XDG_RUNTIME_DIR=/run/user/<uid>) so nothing leaks into
# the real per-user state or cache; the harness re-points them at the test tmpdir
# once TEST_TMPDIR exists (see below).
unset XDG_RUNTIME_DIR XDG_STATE_HOME XDG_CACHE_HOME
# Dotfiles and other consumers may tune or bypass edit-churn globally. Test
# default behavior against repo defaults; individual tests set custom values
# where that contract is under test.
unset AGENTGUARD_EDIT_CHURN_WARN AGENTGUARD_EDIT_CHURN_BLOCK \
  AGENTGUARD_EDIT_CHURN_BYPASS AGENTGUARD_EDIT_CHURN_WINDOW_MIN
# Edit-churn counter files start with this format tag, then one epoch per
# edit. Fixtures write it literally rather than reading the library's
# _HOOK_EDIT_CHURN_TAG so a format change must update the tests (and think
# about migration); agent-hook-helpers-test pins the two together.
# shellcheck disable=SC2034 # consumed by the suites that source this file.
CHURN_TAG='agentguard-edit-churn-v2'
# The hooks under test are Bash scripts, so a non-interactive Bash sources the
# caller's BASH_ENV (ENV under sh) at startup. A dotfiles env file there
# re-exports the churn thresholds scrubbed above, and anything else it sets,
# into every hook process. Suites that exercise BASH_ENV set it explicitly.
unset BASH_ENV ENV
# A machine that protects a bare-Git work tree exports these (e.g. a dotfiles
# bare repo). Scrub them so non-protected fixtures stay hermetic regardless of
# the running session; the protected-bare suites set them explicitly via
# _mock_protected_bare_git_home.
unset AGENTGUARD_PROTECTED_BARE_GIT_DIR AGENTGUARD_PROTECTED_BARE_GIT_WORK_TREE \
  AGENTGUARD_PROTECTED_BARE_GIT_ALIASES AGENTGUARD_PROTECTED_BARE_GIT_LAUNCHER \
  AGENTGUARD_PROTECTED_BARE_GIT_STATUS_MESSAGE \
  AGENTGUARD_PROTECTED_BARE_GIT_LS_FILES_MESSAGE \
  AGENTGUARD_PROTECTED_BARE_GIT_CLEAN_MESSAGE
# Empty, not unset: unset would read the user's own settings file.
export AGENTGUARD_PROTECTED_BARE_GIT_DIR=''

AGENTGUARD_TEST_DIR="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
AGENTGUARD_ROOT="$(cd -- "$AGENTGUARD_TEST_DIR/.." && pwd -P)"
AGENTGUARD_REAL_HOME="$HOME"
export AGENTGUARD_ROOT AGENTGUARD_REAL_HOME

BIN_DIR="$AGENTGUARD_ROOT/bin"
HELPERS="$AGENTGUARD_ROOT/lib/agentguard/hook-helpers.sh"

# shellcheck source=../helpers.sh
. "$AGENTGUARD_TEST_DIR/helpers.sh" || exit 1
# _scratch_tmpdir makes its folders in the checkout, which Git must not find.
export GIT_CEILING_DIRECTORIES="$GIT_CEILING_DIRECTORIES:$AGENTGUARD_TEST_DIR"

# ---------------------------------------------------------------------------
# Setup
# ---------------------------------------------------------------------------

TEST_TMPDIR=$(_tmpdir)
TEST_SID="agent-hook-test-$$"

# Set the variable named $1 to a fresh directory for fixtures a hook must
# format or lint. The edit hooks skip temp scratch (_hook_edit_is_scratch),
# and _tmpdir's files are exactly that, so this is an ignored directory in
# the checkout (.gitignore: /test/.scratch.*/), removed at exit. It counts as
# real work even when the checkout itself sits under a temp directory,
# because the checkout's .git lies between it and the temp root. Call it in
# the suite's own shell, not in $(...), so the cleanup entry reaches the
# suite.
_scratch_tmpdir() {
  local _scratch_d
  _scratch_d=$(mktemp -d "$AGENTGUARD_TEST_DIR/.scratch.XXXXXX") || exit 1
  CLEANUP_DIRS+=("$_scratch_d")
  printf -v "$1" '%s' "$_scratch_d"
}

# Point the hook state root and the classifier cache at the test tmpdir for every
# fixture and child process (hooks resolve state from XDG_RUNTIME_DIR first; the
# protected-bare classifier cache resolves from XDG_CACHE_HOME). Exporting once
# here keeps both spawned hooks and the test process's own _hook_* helpers
# hermetic, so nothing writes into the real ~/.local/state or ~/.cache.
#
# Hermeticity contract for new fixtures: rely on this inherited export. A fixture
# that unsets/overrides XDG_RUNTIME_DIR (e.g. to exercise a fallback tier) must
# EITHER only compute the state path without writing, OR also point HOME at a
# temp dir (`_mock_home`) so a resolved ~/.local/state still can't reach the real
# home. Never run a hook that writes state with the ambient HOME and no XDG root.
export XDG_RUNTIME_DIR="$TEST_TMPDIR"
export XDG_CACHE_HOME="$TEST_TMPDIR"
# A session start prunes every place that can hold state, the ambient HOME's too.
# The tests of the pruning set their own days, and a HOME of their own.
export AGENTGUARD_STATE_PRUNE_DAYS=0

# Neither busy marks nor bells may reach the user's pane, through inherited
# mux identity or the controlling terminal. Suites that assert delivery use a
# logging stub ahead of these no-ops.
unset TMUX TMUX_PANE HERDR_ENV HERDR_PANE_ID HERDR_SESSION HERDR_SOCKET_PATH
mkdir -p "$TEST_TMPDIR/hermetic-bin"
for _provider in term-pane-mark term-notify-sound; do
  printf '#!/usr/bin/env bash\nexit 0\n' >"$TEST_TMPDIR/hermetic-bin/$_provider"
  chmod +x "$TEST_TMPDIR/hermetic-bin/$_provider"
done
unset _provider
# The hook adds a missing ~/.local/bin ahead of PATH. Keep that fallback
# behind our stubs even when the test runner started with a sparse PATH.
case ":$PATH:" in
  *":$HOME/.local/bin:"*) ;;
  *) [ ! -d "$HOME/.local/bin" ] || PATH="$PATH:$HOME/.local/bin" ;;
esac
export PATH="$TEST_TMPDIR/hermetic-bin:$PATH"

PRE_MCP="$BIN_DIR/agent-hook-pre-mcp"
POST_MCP="$BIN_DIR/agent-hook-post-mcp"
PRE_BASH="$BIN_DIR/agent-hook-pre-bash"
PRE_EDIT="$BIN_DIR/agent-hook-pre-edit"
POST_EDIT="$BIN_DIR/agent-hook-post-edit"
PRE_SEARCH="$BIN_DIR/agent-hook-pre-search"
SESSION_START="$BIN_DIR/agent-hook-session-start"

# Prints a directory for the front of PATH where Bash itself runs the text of
# guard cases: a case that names sudo reaches this stand-in, never the real one.
_refused_sudo_bin() {
  local dir
  dir=$(_tmpdir) || return
  printf '#!/bin/sh\n: >"%s"\nexit 1\n' "$dir/asked" >"$dir/sudo" && chmod +x "$dir/sudo" || return
  printf '%s\n' "$dir"
}

_install_hook_fixture() {
  local install_dir="$1" hook
  shift

  mkdir -p "$install_dir/bin" "$install_dir/lib/agentguard"
  cp "$AGENTGUARD_ROOT"/lib/agentguard/*.sh "$install_dir/lib/agentguard/"
  cp "$AGENTGUARD_ROOT"/lib/agentguard/busy-team.py "$install_dir/lib/agentguard/"
  cp "$AGENTGUARD_ROOT"/lib/agentguard/*.jq "$install_dir/lib/agentguard/"
  cp "$AGENTGUARD_ROOT"/lib/agentguard/*.sed "$install_dir/lib/agentguard/"
  for hook in "$@"; do
    cp "$BIN_DIR/$hook" "$install_dir/bin/$hook"
    chmod +x "$install_dir/bin/$hook"
  done
}

_mock_protected_bare_git_home() {
  local real_git candidate
  while IFS= read -r candidate; do
    case "$candidate" in
      "$AGENTGUARD_REAL_HOME/.local/bin/git")
        continue
        ;;
    esac
    [ -x "$candidate" ] || continue
    real_git="$candidate"
    break
  done < <(type -P -a git 2>/dev/null)
  [ -n "${real_git:-}" ] || real_git=/usr/bin/git

  _mock_home
  mkdir -p "$HOME/.protected-bare-git" "$HOME/.local/bin" "$HOME/.normal-git-repo"
  printf '#!/usr/bin/env bash\nexec %q "$@"\n' "$real_git" >"$HOME/.local/bin/git"
  chmod +x "$HOME/.local/bin/git"
  export AGENTGUARD_PROTECTED_BARE_GIT_DIR="$HOME/.protected-bare-git"
  export AGENTGUARD_PROTECTED_BARE_GIT_WORK_TREE="$HOME"
  export AGENTGUARD_PROTECTED_BARE_GIT_ALIASES="BARE_HOME_GIT"
  export AGENTGUARD_PROTECTED_BARE_GIT_LAUNCHER="$HOME/.local/bin/git"
  export AGENTGUARD_PROTECTED_BARE_GIT_STATUS_MESSAGE="do not run protected bare-Git status with untracked files enabled; inspect a scoped path instead."
  export AGENTGUARD_PROTECTED_BARE_GIT_LS_FILES_MESSAGE="do not list every untracked file in the protected bare-Git repo; use -- <path> for a scoped check."
  export AGENTGUARD_PROTECTED_BARE_GIT_CLEAN_MESSAGE="do not run unscoped git clean in the protected bare-Git repo; inspect a scoped path instead."

  # The protected-bare guard models the PATH-visible git launcher only when the
  # command would run from the broad work tree or a non-repo descendant. Keep
  # that ambient context hermetic so these suites can run anywhere.
  git init -q "$HOME/.normal-git-repo"
  cd -- "$HOME" || exit 1
}

# Several shards need the same synthetic apply_patch payload. Keep it here so
# parser and edit-hook tests exercise the same fixture shape.
_apply_patch_json=$(jq -n --arg patch \
  "$(printf '%s\n' \
    "*** Begin Patch" \
    "*** Update File: /tmp/test/a.py" \
    "@@" \
    "-old" \
    "+new" \
    "*** Update File: /tmp/test/b.py" \
    "*** Move to: /tmp/test/c.py" \
    "@@" \
    "-old" \
    "+new" \
    "*** End Patch")" \
  '{"tool_input":$patch}')

# Capture files for _run_hook_env. They live outside $TEST_TMPDIR, which hooks
# use as TMPDIR, so checks for leftover hook temp files never see them.
_HOOK_CAPTURE_DIR=$(_tmpdir)
_HOOK_CAPTURE_SEQ=0

# Run a hook with controlled env. Captures stdout into $HOOK_STDOUT, stderr
# into $HOOK_STDERR, and exit code into $HOOK_EXIT. The environment is taken from
# the caller's `_RUN_HOOK_ENV` array (env(1) operands: NAME=value entries and
# `-u NAME` removals); the thin wrappers below differ only in that array.
#
# The suites run hooks thousands of times, so nothing here runs a program
# besides env, which becomes the hook. The mktemp, cat, and rm calls this once
# made took about as long as the hook itself on macOS CI. Each call gets fresh
# file names, so a process that outlives its hook cannot write into a later
# capture. A subshell inherits the counter, so the name also holds $BASHPID, or
# a random number on Bash 3.2, which has no BASHPID. The suite's exit cleanup
# removes the files.
_run_hook_env() {
  local hook="$1" input="${2:-}"
  # shellcheck disable=SC2034
  HOOK_STDOUT=""
  HOOK_STDERR=""
  HOOK_EXIT=0
  local capture
  _HOOK_CAPTURE_SEQ=$((_HOOK_CAPTURE_SEQ + 1))
  capture="$_HOOK_CAPTURE_DIR/${BASHPID:-$$-$RANDOM}.$_HOOK_CAPTURE_SEQ"
  if [ -n "$input" ]; then
    # Feed stdin from a file, not a pipe: a hook that legitimately exits
    # without reading stdin (the permission-request gate answers `{}` and
    # exits before the rest of the library runs) leaves a pipe writer with
    # nowhere to write, and under pipefail its SIGPIPE (141) masquerades as
    # the hook's exit status. A file has no writer to kill, so the reported
    # status is always the hook's own.
    printf '%s' "$input" >"$capture.in"
    env "${_RUN_HOOK_ENV[@]}" "$hook" <"$capture.in" >"$capture.out" 2>"$capture.err" || HOOK_EXIT=$?
  else
    env "${_RUN_HOOK_ENV[@]}" "$hook" >"$capture.out" 2>"$capture.err" </dev/null || HOOK_EXIT=$?
  fi
  # shellcheck disable=SC2034
  HOOK_STDOUT=$(<"$capture.out")
  HOOK_STDERR=$(<"$capture.err")
}

_run_hook() {
  # shellcheck disable=SC2034  # read by _run_hook_env via dynamic scope.
  local _RUN_HOOK_ENV=(
    AGENTGUARD_SESSION_ID="$TEST_SID"
    TMPDIR="$TEST_TMPDIR"
    AGENTGUARD_NAME="agent"
    CODEX_THREAD_ID=
  )
  _run_hook_env "$@"
}

_run_hook_with_git_env() {
  # shellcheck disable=SC2034  # read by _run_hook_env via dynamic scope.
  local _RUN_HOOK_ENV=(
    GIT_DIR="$HOME/.protected-bare-git"
    GIT_WORK_TREE="$HOME"
    AGENTGUARD_SESSION_ID="$TEST_SID"
    TMPDIR="$TEST_TMPDIR"
    AGENTGUARD_NAME="agent"
    CODEX_THREAD_ID=
  )
  _run_hook_env "$@"
}

_run_hook_without_user() {
  # shellcheck disable=SC2034  # read by _run_hook_env via dynamic scope.
  local _RUN_HOOK_ENV=(
    -u USER
    AGENTGUARD_SESSION_ID="$TEST_SID"
    TMPDIR="$TEST_TMPDIR"
    AGENTGUARD_NAME="agent"
    CODEX_THREAD_ID=
  )
  _run_hook_env "$@"
}

# Run a hook with Grok env vars. Grok injects GROK_SESSION_ID on hook
# processes and sends camelCase envelopes; tests that need that payload pass
# it as stdin rather than relying on this helper to rewrite JSON.
_run_hook_grok() {
  # shellcheck disable=SC2034  # read by _run_hook_env via dynamic scope.
  local _RUN_HOOK_ENV=(
    GROK_SESSION_ID="$TEST_SID-grok"
    AGENTGUARD_SESSION_ID="$TEST_SID-grok"
    AGENTGUARD_NAME="grok"
    CLAUDE_CODE_CURRENT_SESSION_ID=
    CLAUDE_CODE_SESSION_ID=
    TMPDIR="$TEST_TMPDIR"
  )
  _run_hook_env "$@"
}

# Run a hook with Muse env vars. Same capture contract.
_run_hook_muse() {
  # shellcheck disable=SC2034  # read by _run_hook_env via dynamic scope.
  local _RUN_HOOK_ENV=(
    MUSE_SESSION_ID="$TEST_SID-muse"
    AGENTGUARD_SESSION_ID="$TEST_SID-muse"
    AGENTGUARD_NAME="muse"
    CLAUDE_CODE_CURRENT_SESSION_ID=
    TMPDIR="$TEST_TMPDIR"
  )
  _run_hook_env "$@"
}

# Run a hook under an explicitly named agent. Same capture contract.
_run_hook_named_agent() {
  local agent_name="$1"
  shift
  # shellcheck disable=SC2034  # read by _run_hook_env via dynamic scope.
  local _RUN_HOOK_ENV=(
    AGENTGUARD_SESSION_ID="$TEST_SID"
    TMPDIR="$TEST_TMPDIR"
    AGENTGUARD_NAME="$agent_name"
    CODEX_THREAD_ID=
  )
  _run_hook_env "$@"
}

# Clean hook state between tests
_reset_state() {
  rm -rf "$TEST_TMPDIR/agentguard/hook-state/$TEST_SID"
}
