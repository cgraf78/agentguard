#!/usr/bin/env bash
# clean-env.sh — run a test with a short list of variables and nothing else.
#
# A test that inherits the environment of whoever runs it can see that person's
# credentials, and a fixture that logs what it receives then prints them. So
# nothing is inherited unless it is named here.
#
#   . "$(dirname "$0")/../clean-env.sh" || exit 1   first command of a suite
#
# A suite is started again through `env -i` because unsetting is not enough:
# exported functions, variables with names that Bash cannot address and
# /proc/PID/environ would keep their values. `exec` keeps the process ID, so
# TEST_ENV_CLEAN_PID proves that this very process was started clean, and the
# mark of a parent never counts.
#
# HOME is passed on and names a directory that can hold a login. A test that
# starts a program which looks for one there needs a HOME of its own.
#
# To let a test switch through, add its exact name. Never add a prefix: a new
# setting that names a credential would come with it. Keep this file compatible
# with Bash 3.2.

_clean_env_names=(
  # Shell, user and language. SHLVL must stay: without it Bash can take a
  # child for a remote login and load ~/.bashrc, which sets everything again.
  CDPATH COLORTERM HOME LANG LANGUAGE LC_ALL LC_COLLATE LC_CTYPE LC_MESSAGES
  LC_MONETARY LC_NUMERIC LC_TIME LOCALE_ARCHIVE LOCPATH LOGNAME NO_COLOR PATH
  SHELL SHLVL TERM TMPDIR TZ USER
  # Where a tool manager keeps the programs behind its shims.
  ASDF_DATA_DIR MISE_DATA_DIR VOLTA_HOME
  # Platform.
  ANDROID_DATA ANDROID_ROOT DEVELOPER_DIR PREFIX SDKROOT TERMUX_VERSION
  TERMUX_EXEC__PROC_SELF_EXE WSL_DISTRO_NAME WSL_INTEROP
  # Continuous integration.
  CI GITHUB_ACTIONS RUNNER_OS RUNNER_TEMP
  # Switches of these tests.
  AGENTGUARD_FUZZ_COUNT AGENTGUARD_FUZZ_SEED
  AGENTGUARD_PERF_COMPOUND_MAX_MEDIAN_MS AGENTGUARD_PERF_COMPOUND_MAX_SAMPLE_MS
  AGENTGUARD_PERF_ITERATIONS AGENTGUARD_PERF_MAX_MEDIAN_MS
  AGENTGUARD_PERF_NESTED_MAX_MEDIAN_MS AGENTGUARD_PERF_NESTED_MAX_SAMPLE_MS
  AGENTGUARD_PERF_QUOTED_COMPOUND_MAX_MEDIAN_MS
  AGENTGUARD_PERF_QUOTED_COMPOUND_MAX_SAMPLE_MS AGENTGUARD_PERF_SPAWN_REF_MS
  AGENTGUARD_PERF_TIMEOUT_SEC AGENTGUARD_TEST_BASH3 AGENTGUARD_TEST_OPENCODE
  AGENTGUARD_TEST_UPGRADES PI_TEST_CLI TEST_STYLE
)

# Collects the arguments of `env -i` in _clean_env: `NAME=value`, then what the
# test starts through.
_clean_env_collect() {
  local exported name preload

  exported=$'\n'$(compgen -e)$'\n' || return
  _clean_env=("TEST_ENV_CLEAN_PID=$$")
  for name in "${_clean_env_names[@]}"; do
    case "$name" in
      *TOKEN* | *KEY* | *SECRET* | *CREDENTIAL* | *PASS* | *AUTH*)
        printf 'clean-env.sh: %s looks like a credential\n' "$name" >&2
        return 1
        ;;
    esac
    [[ "$exported" == *$'\n'"$name"$'\n'* ]] || continue
    _clean_env[${#_clean_env[@]}]="$name=${!name}"
  done
  # Termux starts programs through this library. Keep it, but no other preload.
  for preload in $(printf '%s' "${LD_PRELOAD:-}" | tr ':' ' '); do
    case "$preload" in
      /*/libtermux-exec*.so)
        _clean_env[${#_clean_env[@]}]="LD_PRELOAD=$preload"
        break
        ;;
    esac
  done
  # A test cannot become root. Where sudo asks for no password, a stand-in for it
  # that a test forgot, or that a program does not use, would otherwise change the
  # machine of whoever runs the tests. Linux only, by setpriv. Try it first: a
  # refusal must not keep a test from starting. For root, nothing changes.
  if ((EUID != 0)) && setpriv --no-new-privs env >/dev/null 2>&1; then
    _clean_env+=(setpriv --no-new-privs)
  fi
}

if [[ "${TEST_ENV_CLEAN_PID:-}" != "$$" ]]; then
  _clean_env_collect || exit 1
  [[ $- != *x* ]] || set -- -x "$0" "$@"
  [[ $- == *x* ]] || set -- "$0" "$@"
  exec env -i "${_clean_env[@]}" "$BASH" "$@" || exit
fi
unset TEST_ENV_CLEAN_PID _clean_env _clean_env_names
unset -f _clean_env_collect
