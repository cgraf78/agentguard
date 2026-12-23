#!/usr/bin/env bash
# detect.sh — detect whether an AI agent session is driving.
#
# Lightweight and self-contained so VCS hooks, agent hooks, and scripts
# can source it without pulling in the full hook infrastructure.
#
# Detection relies primarily on environment variables each agent runtime exports
# into child processes. The check order matters: Codex can coexist with
# Claude-compatible vars, Gemini sets CLAUDE_PROJECT_DIR (but not the
# session ID), and Grok injects CLAUDE_PROJECT_DIR on hook processes as a
# compatibility alias for GROK_WORKSPACE_ROOT, so the most-specific check must
# come first.
#
# Claude Code exports CLAUDE_CODE_SESSION_ID into every tool subprocess, but
# only the hook runtime sees the CLAUDE_CODE_CURRENT_SESSION_ID variant. We must
# accept either spelling, otherwise a plain Claude tool subprocess (e.g. a
# direct `hm` invocation) fails the env check and falls through to the weaker
# process-tree heuristic below.
#
# Pi exports AI_AGENT=pi to its children, and its bash tool adds PI_SESSION_ID.
# It removes nothing, so a Pi started from another agent's shell still carries
# that agent's ids: Pi's own marker must be tested before them (_agent_is_pi).
#
# Codex has had runtime builds that launch hooks without a Codex-specific env
# var. Keep a small process-tree fallback so already-running sessions still
# produce Codex-shaped hook JSON even before regenerated config can inject
# AGENTGUARD_NAME=codex explicitly.

# Ancestry snapshot
# -----------------
# Every process-tree consumer (the detectors below and the hook ancestor
# resolver in hook-helpers.sh) only walks upward from $$, so the snapshot is
# just that chain: one "pid ppid name" line per process, in walk order from
# $$, where name is the executable name as procps `ps -o comm=` prints it
# in a UTF-8 locale (control characters as "?", a zombie as
# "name <defunct>"), with whitespace runs collapsed to one space and the
# ends trimmed (the field split the old awk walkers applied), so both
# sources resolve the same keys. The chain stops at pid 0, a process
# that is its own parent, or a pid already in the chain; it stops early
# (incomplete) when the next ancestor cannot be read, and walkers report that
# as status 2 so callers keep their per-pid fallback.
#
# Linux, WSL, Android, and busybox systems read the chain from /proc with
# builtins only: no fork, and the cost scales with the chain depth (about 10
# processes) rather than the host's process count. A full-host
# `ps -axo pid=,ppid=,comm=` costs ~100 ms on a host with ~2,500 processes,
# more when parallel MCP hooks contend, and was paid on every hook that has
# no session id (Codex does not export one to hooks). Hosts without a
# readable /proc/$$/stat in the Linux format (macOS, BSD) keep the `ps`
# snapshot, reduced to the same chain by one awk pass at fetch time. Where
# both work they resolve identical keys; where /proc works but `ps -axo`
# cannot show the chain (Termux's ps, a container without ps), detection
# now answers from /proc instead of falling back as if no agent ran.
#
# _AGENTGUARD_PROC_ROOT overrides /proc for tests: point it at a fake tree,
# or at a missing directory to exercise the `ps` fallback on Linux. It is
# honored in production too, so the environment can fake the ancestry; that
# is the same class as a `ps` earlier on PATH (or AGENTGUARD_NAME), which
# the guardrail threat model already accepts.

# Fill _AGENT_PROCESS_SNAPSHOT from /proc. Returns 1, leaving the snapshot
# untouched, when this process's own stat entry is missing, unreadable, or
# not in the Linux "pid (comm) state ppid ..." format, so the caller falls
# back to `ps`. An unreadable or vanished ancestor (a parent that exits
# mid-walk, or a hidepid /proc on Android) ends the chain early instead.
_agent_proc_ancestry() {
  local root="${_AGENTGUARD_PROC_ROOT:-/proc}" pid="$$" stat rest state ppid name
  # $'\n' in a variable, not inside "${...}": that form depends on the
  # caller's `shopt extquote`.
  local chain='' seen=' ' nl=$'\n' depth=0
  while :; do
    # -d '' reads the whole entry: a comm containing a newline must not cut
    # the line short. read fails at EOF without a NUL, so test the content.
    stat=''
    { IFS= read -r -d '' stat <"$root/$pid/stat"; } 2>/dev/null
    # comm (field 2) may contain spaces and parens, so it runs from the first
    # "(" to the LAST ")"; the state and ppid follow that last ")".
    case "$stat" in
      "$pid ("*")"*) ;;
      *)
        [ -n "$chain" ] || return 1
        break
        ;;
    esac
    name="${stat#*\(}"
    name="${name%\)*}"
    rest="${stat##*\)}"
    rest="${rest# }"
    state="${rest%% *}"
    rest="${rest#* }"
    ppid="${rest%% *}"
    case "$ppid" in
      '' | *[!0-9]*)
        [ -n "$chain" ] || return 1
        break
        ;;
    esac
    # Match what the `ps` path yields for the same process: procps prints
    # control characters as "?" and marks a zombie (an ancestor whose main
    # thread exited while others run) " <defunct>", and the old awk walkers
    # split the name on whitespace and rejoined it with single spaces.
    [ "$state" != Z ] || name="$name <defunct>"
    case "$name" in
      *[[:cntrl:]]*) name="${name//[[:cntrl:]]/?}" ;;
    esac
    case "$name" in
      " "* | *" " | *"  "*)
        while :; do
          case "$name" in
            *"  "*) name="${name//  / }" ;;
            *) break ;;
          esac
        done
        name="${name# }"
        name="${name% }"
        ;;
    esac
    chain="$chain$pid $ppid $name$nl"
    seen="$seen$pid "
    case "$ppid" in
      0 | "$pid") break ;;
    esac
    # A pid already in the chain (a pid-reuse race) ends it, as it ended the
    # old awk walk.
    case "$seen" in
      *" $ppid "*) break ;;
    esac
    # Real chains are a few dozen deep at most. The cap bounds the quadratic
    # seen-list scan on a pathological (or faked) tree; stopping there reads
    # as incomplete, so detection takes its per-pid fallback and only an
    # agent more than 256 levels up goes unkeyed.
    depth=$((depth + 1))
    [ "$depth" -lt 256 ] || break
    pid="$ppid"
  done
  _AGENT_PROCESS_SNAPSHOT="${chain%"$nl"}"
}

# Fill _AGENT_PROCESS_SNAPSHOT from one `ps` table, reduced to the ancestor
# chain in the same format as _agent_proc_ancestry. A failed `ps` leaves it
# empty, as before the reduction: pipefail is scoped to the $() subshell.
_agent_ps_ancestry() {
  _AGENT_PROCESS_SNAPSHOT=$(
    set -o pipefail
    ps -axo pid=,ppid=,comm= 2>/dev/null | awk -v start="$$" '
    {
      pid = $1
      parent[pid] = $2
      $1 = $2 = ""
      sub(/^[[:space:]]+/, "")
      command[pid] = $0
    }
    END {
      pid = start
      while (pid in command && !seen[pid]++) {
        print pid " " parent[pid] " " command[pid]
        next_pid = parent[pid]
        if (next_pid == "" || next_pid == "0" || next_pid == pid) break
        pid = next_pid
      }
    }
  '
  ) || _AGENT_PROCESS_SNAPSHOT=''
}

# One ancestry snapshot per process, shared by every detector in this file
# and by the hook ancestor resolver. A hook's parent chain is fixed once the
# hook is spawned, so ancestors cannot change mid-hook. Callers must invoke
# this in the current shell (never in $(), whose assignment would die with
# the subshell) and then walk it with _agent_chain_find. A failed fetch
# caches as empty, and every caller already treats an empty snapshot as
# "unresolved" with its usual fallback.
_agent_process_snapshot() {
  if [ -z "${_AGENT_PROCESS_SNAPSHOT_FETCHED:-}" ]; then
    _AGENT_PROCESS_SNAPSHOT_FETCHED=1
    _AGENT_PROCESS_SNAPSHOT=''
    _agent_proc_ancestry || _agent_ps_ancestry
  fi
  [ -n "${_AGENT_PROCESS_SNAPSHOT:-}" ]
}

# Walk the cached snapshot upward from $$, calling MATCHER NAME [ARG] for
# each process with the basename of its executable name, until MATCHER
# succeeds. Pure parameter expansion, so callers can resolve keys without a
# fork. On a match, sets _AGENT_CHAIN_PID and _AGENT_CHAIN_NAME and returns
# 0. Returns 1 when the chain ends without a match, and 2 when it is
# incomplete (empty, cut short by an unreadable ancestor, or malformed), so
# callers can tell "no agent ancestor" from "could not see the ancestors".
_agent_chain_find() {
  local matcher="$1" arg="${2:-}" rest="${_AGENT_PROCESS_SNAPSHOT:-}"
  local line pid ppid name expect="$$" seen=' ' nl=$'\n'
  _AGENT_CHAIN_PID=''
  _AGENT_CHAIN_NAME=''
  while [ -n "$rest" ]; do
    line="${rest%%"$nl"*}"
    case "$rest" in
      *"$nl"*) rest="${rest#*"$nl"}" ;;
      *) rest='' ;;
    esac
    pid="${line%% *}"
    line="${line#* }"
    ppid="${line%% *}"
    name="${line#"$ppid"}"
    name="${name# }"
    [ "$pid" = "$expect" ] || return 2
    name="${name##*/}"
    if "$matcher" "$name" "$arg"; then
      _AGENT_CHAIN_PID="$pid"
      _AGENT_CHAIN_NAME="$name"
      return 0
    fi
    case "$ppid" in
      '' | 0 | "$pid") return 1 ;;
    esac
    seen="$seen$pid "
    case "$seen" in
      *" $ppid "*) return 1 ;;
    esac
    expect="$ppid"
  done
  return 2
}

# _agent_chain_find matcher: the executable name is exactly ARG.
_agent_chain_is() {
  [ "$1" = "$2" ]
}

# Nearest ancestor named TARGET from the snapshot alone: sets
# _AGENT_CHAIN_PID; returns 2 when the snapshot cannot answer.
_agent_process_tree_snapshot_find() {
  _agent_process_snapshot || return 2
  _agent_chain_find _agent_chain_is "$1"
}

_agent_process_tree_snapshot_pid() {
  _agent_process_tree_snapshot_find "$1" || return
  printf '%s\n' "$_AGENT_CHAIN_PID"
}

_agent_process_tree_walk_pid() {
  local target="$1"
  local pid parent comm

  # Fall back when the ancestry snapshot is empty or incomplete: minimal or
  # older `ps` implementations without a portable all-process table, or an
  # ancestor the snapshot could not read. This path is slower but preserves
  # detection rather than turning a missing capability into a false human
  # classification.
  pid="$$"
  while [ -n "$pid" ] && [ "$pid" != "0" ]; do
    # Match on the executable NAME only, never the argument text. An earlier
    # version scanned `ps args`, which let a command's own arguments masquerade
    # as a Codex process: any ancestor running `hm remember`, `git commit`, or
    # similar with the word "codex" in its payload was misattributed to Codex,
    # corrupting agent identity. Process identity must come from the binary
    # name, not from what the binary was asked to do.
    comm=$(ps -o comm= -p "$pid" 2>/dev/null | sed 's/^[[:space:]]*//; s/[[:space:]]*$//') || break
    if [ "$(basename "$comm" 2>/dev/null)" = "$target" ]; then
      echo "$pid"
      return 0
    fi

    parent=$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')
    [ "$parent" != "$pid" ] || break
    pid="$parent"
  done

  return 1
}

# Nearest ancestor named TARGET: sets _AGENT_CHAIN_PID. Forks only when the
# snapshot cannot answer and the per-pid `ps` walk has to.
_agent_process_tree_find() {
  local target="$1" snapshot_status=0

  _agent_process_tree_snapshot_find "$target" || snapshot_status=$?
  [ "$snapshot_status" -ne 2 ] && return "$snapshot_status"
  _AGENT_CHAIN_PID=$(_agent_process_tree_walk_pid "$target") || return 1
  _AGENT_CHAIN_NAME="$target"
}

_agent_process_tree_pid() {
  _agent_process_tree_find "$1" || return
  printf '%s\n' "$_AGENT_CHAIN_PID"
}

_agent_codex_process_pid() {
  _agent_process_tree_pid codex
}

_agent_grok_process_pid() {
  # Match the grok binary only. The installer also links `agent` to the same
  # image, but `agent` is a generic process name and would misattribute
  # unrelated tools the way argv scanning once misattributed Codex.
  _agent_process_tree_pid grok
}

_agent_name_from_process_tree() {
  local snapshot_status=0 match_status target

  [ "${AGENTGUARD_PROCESS_DETECT:-1}" != "0" ] || return 1

  # One ancestry snapshot, then Codex before Grok on that same chain. A
  # second fetch per runtime would make every human `hm` invocation pay for
  # Grok even when the chain is already a complete non-match.
  if _agent_process_snapshot; then
    for target in codex grok; do
      match_status=0
      _agent_chain_find _agent_chain_is "$target" || match_status=$?
      case "$match_status" in
        0)
          echo "$target"
          return 0
          ;;
        2) snapshot_status=2 ;;
      esac
    done
    [ "$snapshot_status" -ne 2 ] && return 1
  fi

  for target in codex grok; do
    if _agent_process_tree_walk_pid "$target" >/dev/null; then
      echo "$target"
      return 0
    fi
  done

  return 1
}

# _agent_chain_find matcher: the agents that can run inside Pi, or Pi in them.
_agent_is_pi_or_rival() {
  case "$1" in
    pi | claude | codex | gemini | grok | muse | muse.real | muse-bin-*) return 0 ;;
  esac
  return 1
}

# Succeed when the agent driving this process is Pi. Sets _AGENT_CHAIN_* when
# it looks at the ancestry, which forks only where that needs `ps`.
#
# Pi marks its children with AI_AGENT=pi. The marker is generic, so only that
# exact value counts, and a process named `pi` is never evidence on its own: the
# name is too short to belong to one program.
#
# The marker alone does not settle it, because an agent started from Pi inherits
# it: few agents replace it (Claude Code does in its tool shells, but not in its
# hooks), and several can run without any variable of their own. So the nearest
# agent process decides. If that is another agent, Pi is still the answer unless
# the other one shows a variable of its own or a `pi` process further up shows
# that it runs inside Pi. Pi's process can have another name (`node` on macOS),
# and then only the marker tells that Pi is there.
#
# Known limits: such a renamed Pi, started from an agent whose variables it
# inherits, reads as that agent. An agent whose own process has an unlisted name
# (Grok started as `agent`) reads as Pi when it was started from Pi.
_agent_is_pi() {
  case "${AGENTGUARD_NAME:-}" in
    '') ;;
    pi) return 0 ;;
    *) return 1 ;;
  esac
  [ "${AI_AGENT:-}" = pi ] || return 1
  [ "${AGENTGUARD_PROCESS_DETECT:-1}" != "0" ] || return 0
  _agent_process_snapshot || return 0
  _agent_chain_find _agent_is_pi_or_rival || return 0
  [ "$_AGENT_CHAIN_NAME" != pi ] || return 0
  [ -z "${CODEX_THREAD_ID:-}${GROK_SESSION_ID:-}${MUSE_SESSION_ID:-}" ] || return 1
  [ "${CODEX_INTERNAL_ORIGINATOR_OVERRIDE:-}" != codex ] || return 1
  case "${AGENT:-}" in
    [Cc][Oo][Dd][Ee][Xx] | [Gg][Rr][Oo][Kk] | [Mm][Uu][Ss][Ee]) return 1 ;;
  esac
  ! _agent_chain_find _agent_chain_is pi
}

# Returns 0 when an AI agent session is detected, 1 otherwise.
_is_agent_session() {
  [ -n "${AGENTGUARD_NAME:-}" ] ||
    [ -n "${AGENTGUARD_SESSION_ID:-}" ] ||
    [ "${AI_AGENT:-}" = pi ] ||
    [ -n "${CODEX_THREAD_ID:-}" ] ||
    [ "${CODEX_INTERNAL_ORIGINATOR_OVERRIDE:-}" = "codex" ] ||
    [ -n "${GROK_SESSION_ID:-}" ] ||
    [ -n "${CLAUDE_CODE_CURRENT_SESSION_ID:-}" ] ||
    [ -n "${CLAUDE_CODE_SESSION_ID:-}" ] ||
    [ -n "${GEMINI_PROJECT_DIR:-}" ] ||
    _agent_name_from_generic_env >/dev/null 2>&1 ||
    [ -n "$(_agent_name_from_process_tree)" ]
}

# Resolve a generic $AGENT export to a known runtime name. Some launchers
# identify the runtime only through $AGENT (no runtime-specific session id),
# which previously forced full process-tree detection on every hook. Only
# exact known-runtime names match (ASCII case-insensitive); anything else
# returns 1 silently so detection falls through unchanged.
# NOTE: resolving here also activates the runtime's hook extensions in
# unmanaged environments (e.g. `agent-hook-pre-search-muse` blocks
# symlink-blind file search under $AGENT=muse, exactly as in managed
# hooks). That verdict convergence is intended: unmanaged now enforces
# the same policy the managed contract already applies.
_agent_name_from_generic_env() {
  case "${AGENT:-}" in
    [Cc][Ll][Aa][Uu][Dd][Ee]) echo "claude" ;;
    [Cc][Oo][Dd][Ee][Xx]) echo "codex" ;;
    [Gg][Ee][Mm][Ii][Nn][Ii]) echo "gemini" ;;
    [Gg][Rr][Oo][Kk]) echo "grok" ;;
    [Mm][Uu][Ss][Ee]) echo "muse" ;;
    *) return 1 ;;
  esac
}

# Prints the name of the detected agent, or "unknown" when detection
# cannot identify one. Callers that need a hook-context fallback (e.g.,
# SLEY_CALLER attribution) should default "unknown" to their own label.
_agent_name() {
  local process_name
  if [ -n "${AGENTGUARD_NAME:-}" ]; then
    echo "$AGENTGUARD_NAME"
  elif _agent_is_pi; then
    # Before every other runtime: Pi inherits their variables, see above.
    echo "pi"
  elif [ -n "${CODEX_THREAD_ID:-}" ] || [ "${CODEX_INTERNAL_ORIGINATOR_OVERRIDE:-}" = "codex" ]; then
    echo "codex"
  elif [ -n "${GEMINI_PROJECT_DIR:-}" ]; then
    echo "gemini"
  elif [ -n "${GROK_SESSION_ID:-}" ]; then
    # Grok hook subprocesses also export CLAUDE_PROJECT_DIR as an alias for
    # GROK_WORKSPACE_ROOT. Identify Grok by its own session id before Claude
    # session vars so a future Claude-compat export cannot relabel the runtime.
    echo "grok"
  elif [ -n "${CLAUDE_CODE_CURRENT_SESSION_ID:-}" ] || [ -n "${CLAUDE_CODE_SESSION_ID:-}" ]; then
    echo "claude"
  elif _agent_name_from_generic_env; then
    # The helper already printed the resolved name; nothing left to do.
    :
  elif [ -n "${AGENTGUARD_SESSION_ID:-}" ]; then
    echo "agent"
  elif process_name=$(_agent_name_from_process_tree); then
    echo "$process_name"
  else
    echo "unknown"
  fi
}

# Print the best available session identity for a detected agent. This is the
# non-hook counterpart to the JSON-aware session state in hook-helpers.sh:
# direct child processes have no hook payload to consult, so they use stable
# runtime environment ids where available and the long-lived parent otherwise.
#
# Keep this inference next to _agent_name so sourceable consumers cannot drift
# into subtly different precedence rules. In particular, AGENTGUARD_NAME is an
# explicit runtime selection: when it is present, inherited variables from an
# outer or compatible agent must not silently change the synthetic identity.
#
# An optional caller namespace applies only to the generic parent fallback. It
# lets an adapter retain its own public identity without duplicating this
# precedence matrix. Native ids and runtime-specific fallbacks deliberately
# ignore it so relabeling a Codex, Claude, Gemini, Grok, or Pi call cannot split
# one runtime session into unrelated identities. Return 1 without output for
# an ordinary human shell when the caller supplies no namespace.
_agent_session_id() {
  local fallback_namespace="${1:-}" name

  if [ -n "${AGENTGUARD_SESSION_ID:-}" ]; then
    printf '%s\n' "$AGENTGUARD_SESSION_ID"
    return 0
  fi

  name=$(_agent_name)
  case "$name" in
    unknown)
      if [ -n "$fallback_namespace" ]; then
        printf '%s-%s\n' "$fallback_namespace" "$PPID"
      else
        return 1
      fi
      ;;
    codex)
      printf '%s\n' "${CODEX_THREAD_ID:-codex-$PPID}"
      ;;
    claude)
      printf '%s\n' \
        "${CLAUDE_CODE_CURRENT_SESSION_ID:-${CLAUDE_CODE_SESSION_ID:-claude-$PPID}}"
      ;;
    gemini)
      # Gemini does not currently expose a durable session id to ordinary
      # subprocesses. Its parent CLI remains stable for the direct-call
      # lifetime, matching AgentGuard's hook fallback.
      printf 'gemini-%s\n' "$PPID"
      ;;
    grok)
      printf '%s\n' "${GROK_SESSION_ID:-grok-$PPID}"
      ;;
    pi)
      # Only Pi's bash tool exports the id. A program that an extension starts
      # has none, or that of an outer Pi.
      printf '%s\n' "${PI_SESSION_ID:-pi-$PPID}"
      ;;
    *)
      # Compatible runtimes can opt in with AGENTGUARD_NAME even before they
      # have a native stable-id variable. Namespacing the parent avoids cross-
      # runtime collisions while keeping repeated direct calls correlated.
      printf '%s-%s\n' "${fallback_namespace:-$name}" "$PPID"
      ;;
  esac
}
