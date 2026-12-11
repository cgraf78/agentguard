# shellcheck shell=bash
# telemetry-store.sh — keep the AgentGuard telemetry store bounded.
#
# Retention (records older than AGENTGUARD_TELEMETRY_RETENTION_DAYS), the size
# cap (AGENTGUARD_TELEMETRY_MAX_MB, oldest records first), and the keep-free
# target (AGENTGUARD_TELEMETRY_KEEP_FREE_PCT of the filesystem, at least
# 1 GiB). See docs/telemetry.md.
#
# Only the read-side CLI and agent-hook-telemetry's background maintenance
# job source this file. It is kept apart from telemetry.sh because every hook
# sources that one on its hot path, and bash parses a whole file on source.
# Requires telemetry.sh; brings in telemetry-due.sh (the due file shared with
# the hook's trigger). Sourcing defines functions and constants only.

# shellcheck source=telemetry-due.sh
# shellcheck disable=SC1091 # Resolved next to this file.
source "${BASH_SOURCE[0]%/*}/telemetry-due.sh" || return 1

# Retention window in days; 0 turns age pruning off (the size cap still
# applies). Invalid values fall back to the default rather than disabling
# pruning by accident.
_agentguard_telemetry_retention_days() {
  local days
  _agentguard_telemetry_knob days AGENTGUARD_TELEMETRY_RETENTION_DAYS 90
  printf '%s\n' "$days"
}

# A maintenance lock older than this is stale even if its pid is alive (pids
# recycle). A pass over a large store takes minutes at most.
_AGENTGUARD_TELEMETRY_MAINTAIN_MIN=60
# Temp files at record depth (a writer's `.<stem>.tmp`) and the due file's
# temp files older than this many minutes were left by a killed process.
_AGENTGUARD_TELEMETRY_STALE_TMP_MIN=1440
# Keep-free never asks for less than this much free space (1 GiB, in KiB):
# 5% of a small filesystem is too little headroom to matter.
_AGENTGUARD_TELEMETRY_KEEP_FREE_FLOOR_KB=1048576
# The size cap and keep-free never delete a record younger than this many
# seconds: its session may still be writing next to it.
_AGENTGUARD_TELEMETRY_SPOOL_AGE_S=600
# Keep-free only deletes records older than this many seconds. A disk that
# something else filled must cost old history, never the sessions in use.
_AGENTGUARD_TELEMETRY_KEEP_FREE_AGE_S=86400

# Delete records older than $2 days under root $1: whole session directories
# idle that long, then old records inside sessions that are still active.
# A session directory's mtime advances whenever a record is renamed into it,
# so it tracks the session's most recent hook; a long session never goes idle,
# which is why records also age out one by one.
_agentguard_telemetry_prune() {
  local root="$1" days="$2"
  case "$days" in
    '' | *[!0-9]*) return 1 ;;
  esac
  [ "$days" -gt 0 ] || return 0
  _agentguard_telemetry_store_ok "$root" || return 1
  find "$root/sessions" -mindepth 2 -maxdepth 2 -type d -mtime "+$days" \
    -exec rm -rf {} + 2>/dev/null
  # Any file type at record depth ages out, including the temp file of a
  # writer killed mid-record. Session directories this empties are left for
  # the directory pass above: removing one could race a writer that just
  # created it for a resumed session.
  find "$root/sessions" -mindepth 3 -maxdepth 3 -type f -mtime "+$days" \
    -exec rm -f {} + 2>/dev/null
  # Agent directories this empties are left to _agentguard_telemetry_sweep,
  # which waits until they are idle: the writer creates an agent directory
  # and its first session directory in two steps, and removing a brand-new
  # one between them would drop that agent's first record.
  return 0
}

# Whether root $1 holds a sessions tree that maintenance may delete from: an
# absolute root other than $HOME, both it and its sessions directory real
# directories this user owns (the writer requires the same before creating
# anything). Paths with a tab or newline are refused because the size cap
# streams tab-separated, line-based file lists.
_agentguard_telemetry_store_ok() {
  case "$1" in
    '' | *$'\t'* | *$'\n'*) return 1 ;;
    /*) ;;
    *) return 1 ;;
  esac
  [ -d "$1" ] && [ -O "$1" ] &&
    [ -d "$1/sessions" ] && [ ! -L "$1/sessions" ] && [ -O "$1/sessions" ] || return 1
  # Compare resolved paths: `$HOME/.`, `$HOME///`, or a symlink to it are
  # all the home directory.
  if [ -n "${HOME:-}" ] && [ -d "$HOME" ]; then
    [ "$(CDPATH='' cd -P -- "$1" 2>/dev/null && pwd)" != \
      "$(CDPATH='' cd -P -- "$HOME" 2>/dev/null && pwd)" ] || return 1
  fi
  return 0
}

# Print "<field><TAB><path>" for each NUL-separated path on stdin, where field
# is `mtime` (epoch seconds) or `blocks` ("<count><TAB><unit-bytes>"). GNU,
# busybox, and toybox stat take -c; macOS and BSD stat take -f, whose %b is
# always in 512-byte units.
_agentguard_telemetry_stat() {
  local tab=$'\t'
  if stat -c %Y / >/dev/null 2>&1; then
    case "$1" in
      mtime) xargs -0 stat -c "%Y$tab%n" -- ;;
      blocks) xargs -0 stat -c "%b$tab%B$tab%n" -- ;;
    esac
  else
    case "$1" in
      mtime) xargs -0 stat -f "%m$tab%N" -- ;;
      blocks) xargs -0 stat -f "%b${tab}512$tab%N" -- ;;
    esac
  fi
}

# Whether path $1 was last modified more than the maintenance interval ago,
# or is missing, or carries a future mtime. A clock that jumped back (or a
# copied file) must not leave a stamp or lock that blocks maintenance until
# the clock catches up.
_agentguard_telemetry_expired() {
  # Not `now`: the clock helper's own local of that name would shadow it.
  local mtime ex_now
  mtime=$(stat -c %Y -- "$1" 2>/dev/null || stat -f %m -- "$1" 2>/dev/null) || return 0
  case "$mtime" in '' | *[!0-9]*) return 0 ;; esac
  _agentguard_telemetry_now_us ex_now
  ex_now="${ex_now%??????}"
  [ "$mtime" -gt "$ex_now" ] ||
    [ $((ex_now - mtime)) -ge $((_AGENTGUARD_TELEMETRY_MAINTAIN_MIN * 60)) ]
}

# Store the size and available space (KiB) of the filesystem holding path $1
# into the variables named by $2 and $3, and the keep-free target into $4:
# AGENTGUARD_TELEMETRY_KEEP_FREE_PCT of the size, but at least the floor, or
# 0 when the knob is 0. Values above 50 would vacuum ordinary disks, so they
# count as invalid and fall back to 5. Fails when df gives no usable answer,
# including a zero size (some virtual filesystems), which turns keep-free off.
_agentguard_telemetry_space() {
  local _sp_total='' _sp_avail='' _sp_pct _sp_free=0
  # POSIX output never wraps: header, then device, size, used, available.
  { read -r _ && read -r _ _sp_total _ _sp_avail _; } < <(df -Pk "$1" 2>/dev/null)
  case "$_sp_total:$_sp_avail" in
    :* | *: | *[!0-9:]*) return 1 ;;
  esac
  [ "$_sp_total" -gt 0 ] || return 1
  _agentguard_telemetry_knob _sp_pct AGENTGUARD_TELEMETRY_KEEP_FREE_PCT 5
  [ "$_sp_pct" -le 50 ] || _sp_pct=5
  if [ "$_sp_pct" -gt 0 ]; then
    _sp_free=$((_sp_total * _sp_pct / 100))
    [ "$_sp_free" -ge "$_AGENTGUARD_TELEMETRY_KEEP_FREE_FLOOR_KB" ] ||
      _sp_free=$_AGENTGUARD_TELEMETRY_KEEP_FREE_FLOOR_KB
  fi
  printf -v "$2" '%s' "$_sp_total"
  printf -v "$3" '%s' "$_sp_avail"
  printf -v "$4" '%s' "$_sp_free"
}

# Store the KiB the size cap must free under root $4 into the variable named
# by $1, the KiB keep-free must free into $2, and the store's on-disk usage
# into $3. Usage is allocated blocks (du), not apparent size: one-record
# files on a filesystem with 4 KiB blocks use far more disk than their bytes,
# and disk is what both limits protect.
#
# Keep-free stops at a store floor (half the size cap, or 1 GiB with the cap
# off): when something else fills the disk, deleting the whole audit trail
# would barely help, and on a filesystem whose deletes do not raise free
# space (snapshots) every hourly pass would delete more until nothing is
# left. The size cap itself has no floor.
_agentguard_telemetry_budget() {
  local _bu_max_mb _bu_pct _bu_usage _bu_total _bu_avail _bu_free _bu_short _bu_floor
  printf -v "$1" '%s' 0
  printf -v "$2" '%s' 0
  printf -v "$3" '%s' 0
  _agentguard_telemetry_knob _bu_max_mb AGENTGUARD_TELEMETRY_MAX_MB 2048
  _agentguard_telemetry_knob _bu_pct AGENTGUARD_TELEMETRY_KEEP_FREE_PCT 5
  # Both limits off: skip the tree walk entirely.
  [ "$_bu_max_mb" -gt 0 ] || [ "$_bu_pct" -gt 0 ] || return 0
  _bu_usage=$(du -sk "$4/sessions" 2>/dev/null)
  _bu_usage="${_bu_usage%%[!0-9]*}"
  [ -n "$_bu_usage" ] || return 0
  printf -v "$3" '%s' "$_bu_usage"
  if [ "$_bu_max_mb" -gt 0 ] && [ "$_bu_usage" -gt $((_bu_max_mb * 1024)) ]; then
    printf -v "$1" '%s' $((_bu_usage - _bu_max_mb * 1024))
  fi
  if _agentguard_telemetry_space "$4/sessions" _bu_total _bu_avail _bu_free &&
    [ "$_bu_free" -gt 0 ] && [ "$_bu_avail" -lt "$_bu_free" ]; then
    _bu_short=$((_bu_free - _bu_avail))
    _bu_floor=$((_bu_max_mb * 512))
    [ "$_bu_max_mb" -gt 0 ] || _bu_floor=$_AGENTGUARD_TELEMETRY_KEEP_FREE_FLOOR_KB
    [ $((_bu_usage - _bu_short)) -ge "$_bu_floor" ] || _bu_short=$((_bu_usage - _bu_floor))
    [ "$_bu_short" -le 0 ] || printf -v "$2" '%s' "$_bu_short"
  fi
}

# Enforce the size cap and keep-free on root $1, oldest records first across
# every session. Prints "<cap-records> <cap-KiB> <keep-free-records>
# <keep-free-KiB> <KiB-before>".
#
# Age comes from the record filename's fixed-width microsecond stamp, the
# record's own time even if a copy reset file mtimes. The size cap may take
# any record older than the spool age; keep-free only records older than a
# day. The walk stops at the first record neither may take, which also ends
# it when only non-record files keep du above the cap. Temp files of
# in-flight writers start with a dot and never match. Names with control
# characters are skipped, and only paths under the sessions directory reach
# rm, so a crafted name cannot split into a path elsewhere. The candidate
# list streams straight into rm (a full disk is when this runs), and the
# counts come back on stderr.
_agentguard_telemetry_cap() {
  local root="$1" cap kf usage cap_now result
  _agentguard_telemetry_store_ok "$root" || return 1
  _agentguard_telemetry_budget cap kf usage "$root"
  if [ "$cap" -le 0 ] && [ "$kf" -le 0 ]; then
    printf '0 0 0 0 %s\n' "$usage"
    return 0
  fi
  _agentguard_telemetry_now_us cap_now
  result=$(
    {
      find "$root/sessions" -mindepth 3 -maxdepth 3 -type f -name '[0-9]*.json' \
        ! -name '*[[:cntrl:]]*' -print0 2>/dev/null |
        _agentguard_telemetry_stat blocks 2>/dev/null |
        awk -F '\t' '{
          n = split($3, part, "/"); stamp = part[n]; sub(/-.*/, "", stamp)
          printf "%s\t%d\t%s\n", stamp, int(($1 * $2 + 1023) / 1024), $3
        }' |
        LC_ALL=C sort -t $'\t' -k1,1 2>/dev/null |
        prefix="$root/sessions/" awk -F '\t' -v cap="$cap" -v kf="$kf" \
          -v spool=$((cap_now - _AGENTGUARD_TELEMETRY_SPOOL_AGE_S * 1000000)) \
          -v old=$((cap_now - _AGENTGUARD_TELEMETRY_KEEP_FREE_AGE_S * 1000000)) '
          # ENVIRON, not -v: awk would expand backslashes in the path.
          substr($3, 1, length(ENVIRON["prefix"])) != ENVIRON["prefix"] { next }
          {
            if (freed < cap && $1 + 0 <= spool) { nc++; fc += $2 }
            else if (freed < kf && $1 + 0 <= old) { nk++; fk += $2 }
            else exit
            print $3
            freed += $2
          }
          END { printf "%d %d %d %d\n", nc, fc, nk, fk > "/dev/stderr" }' |
        tr '\n' '\0' | xargs -0 rm -f -- 2>/dev/null
    } 2>&1
  )
  printf '%s %s\n' "${result:-0 0 0 0}" "$usage"
}

# Remove empty session directories under root $1 (the cap and retention
# empty them), then agent directories left empty, but only once untouched
# for the spool age: a resuming writer may have just created one and be
# about to rename its first record in. A directory a pass empties therefore
# goes on a later pass.
_agentguard_telemetry_sweep() {
  local min=$((_AGENTGUARD_TELEMETRY_SPOOL_AGE_S / 60))
  # Temp files a killed writer (or due-file update) left behind. A writer
  # renames its temp file within seconds, so a day-old one is abandoned; the
  # per-record age prune would only reach it after the whole retention
  # window. Runs before the directory sweep so a session holding only an
  # abandoned temp file can go too, on a later pass.
  find "$1/sessions" -mindepth 3 -maxdepth 3 -type f -name '.*.tmp' \
    -mmin "+$_AGENTGUARD_TELEMETRY_STALE_TMP_MIN" -exec rm -f {} + 2>/dev/null
  find "$1/sessions" -mindepth 1 -maxdepth 1 -type f -name '.maintain.due.*.tmp' \
    -mmin "+$_AGENTGUARD_TELEMETRY_STALE_TMP_MIN" -exec rm -f {} + 2>/dev/null
  find "$1/sessions" -mindepth 2 -maxdepth 2 -type d -empty -mmin "+$min" \
    -exec rmdir {} + 2>/dev/null
  find "$1/sessions" -mindepth 1 -maxdepth 1 -type d -empty ! -name '.*' -mmin "+$min" \
    -exec rmdir {} + 2>/dev/null
  return 0
}

# Take maintenance lock directory $1 on behalf of pid $2 (mkdir is atomic
# everywhere; flock is missing on stock macOS). Returns 3 when a live pass
# holds it, 4 when the lock path is unusable (not a directory, a symlink, or
# not creatable). A lock is stale when its holder is dead, or when it is
# older than the maintenance interval or dated in the future (the pid may
# have been recycled, and a lock without a pid file yet is only young).
# Two contenders that find the same stale lock at the same moment can both
# proceed. That needs a crashed pass plus simultaneous session starts, and
# at worst the two passes together delete up to twice the excess.
_agentguard_telemetry_lock() {
  local lock="$1" holder=''
  case "$lock" in
    /*/sessions/.maintain.lock) ;;
    *) return 4 ;;
  esac
  if ! mkdir "$lock" 2>/dev/null; then
    [ -d "$lock" ] && [ ! -L "$lock" ] || return 4
    [ ! -f "$lock/pid" ] || IFS= read -r holder <"$lock/pid" 2>/dev/null
    case "$holder" in
      '' | *[!0-9]*) holder='' ;;
    esac
    if [ -z "$holder" ] || kill -0 "$holder" 2>/dev/null; then
      _agentguard_telemetry_expired "$lock" || return 3
    fi
    rm -rf -- "$lock" 2>/dev/null
    # Losing a simultaneous takeover means another pass holds it now.
    if ! mkdir "$lock" 2>/dev/null; then
      [ -d "$lock" ] && [ ! -L "$lock" ] && return 3
      return 4
    fi
  fi
  printf '%s\n' "$2" >"$lock/pid" 2>/dev/null || {
    rm -rf -- "$lock" 2>/dev/null
    return 4
  }
  return 0
}

# Remove maintenance lock directory $1 if pid $2 still holds it.
_agentguard_telemetry_unlock() {
  local holder=''
  [ -f "$1/pid" ] && IFS= read -r holder <"$1/pid" 2>/dev/null
  [ "$holder" = "$2" ] || return 0
  rm -rf -- "$1" 2>/dev/null
}

# Apply retention ($2 days, 0 = no age pruning) and then the size cap and
# keep-free to root $1 under the maintenance lock. With $3 = auto (the hook's
# background job), run only if the due file says a pass is due, at low CPU
# and I/O priority. Every pass that runs, automatic or manual, then records
# the next due time; it does so only once it finishes, so a killed pass is
# retried at the next trigger. Prints the cap's line. Returns 3 when another
# pass holds the lock, 4 when the lock or due path is unusable, 5 when the
# root is refused. The body is a subshell so its EXIT trap, umask, priority,
# and working directory never reach the caller.
#
# The due file and lock live inside the sessions directory, which
# _agentguard_telemetry_store_ok has verified is a real directory this user
# owns: the root itself may sit on a shared path (an override under /tmp)
# where another user could plant a symlink at a fixed name.
_agentguard_telemetry_maintain() (
  root="$1"
  days="$2"
  lock="$1/sessions/.maintain.lock"
  due="$1/sessions/.maintain.due"
  _agentguard_telemetry_store_ok "$root" || exit 5
  # Every path below is absolute; a stray relative one must not resolve
  # against the hook's project directory.
  cd / || exit 5
  # Only a regular file is ever replaced as the due file (never a symlink,
  # or a FIFO the hook's read would block on).
  if [ -e "$due" ] || [ -L "$due" ]; then
    [ -f "$due" ] && [ ! -L "$due" ] || exit 4
  fi
  if [ "${3:-}" = auto ] && ! _agentguard_telemetry_due "$root"; then
    exit 0
  fi
  umask 077
  # $$ names the parent shell inside a subshell; BASHPID is bash 4+, and an
  # exec'd child's parent is this subshell on any shell.
  pid="${BASHPID:-}"
  # shellcheck disable=SC2016 # expanded by the child sh, not here.
  [ -n "$pid" ] || pid=$(exec sh -c 'echo "$PPID"')
  if [ "${3:-}" = auto ]; then
    # The first pass on a large store deletes a lot of files; keep it out
    # of the way of the session that just started. Children inherit both.
    renice -n 10 -p "$pid" >/dev/null 2>&1
    ! command -v ionice >/dev/null 2>&1 || ionice -c 3 -p "$pid" >/dev/null 2>&1
  fi
  _agentguard_telemetry_lock "$lock" "$pid"
  status=$?
  if [ "$status" -eq 4 ]; then
    # An unusable lock would make every trigger fork a pass that fails the
    # same way; push the next try out by an interval instead.
    _agentguard_telemetry_due_write "$root" "$_AGENTGUARD_TELEMETRY_DUE_INTERVAL" "$pid"
  fi
  [ "$status" -eq 0 ] || exit "$status"
  # Release only a lock that is still ours: a pass that outlived the
  # interval may have been taken over, and the successor holds it now.
  trap '_agentguard_telemetry_unlock "$lock" "$pid"' EXIT
  if [ "${3:-}" = auto ]; then
    # Re-check under the lock: a pass may have finished since the first look.
    _agentguard_telemetry_due "$root" || exit 0
  fi
  _agentguard_telemetry_prune "$root" "$days"
  _agentguard_telemetry_cap "$root" || exit 5
  _agentguard_telemetry_sweep "$root"
  # The hourly stamp file of earlier versions; the due file replaces it.
  [ ! -f "$1/sessions/.maintain.stamp" ] || [ -L "$1/sessions/.maintain.stamp" ] ||
    rm -f -- "$1/sessions/.maintain.stamp"
  _agentguard_telemetry_due_write "$root" "$_AGENTGUARD_TELEMETRY_DUE_INTERVAL" "$pid"
  exit 0
)
