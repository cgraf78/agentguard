# shellcheck shell=bash
# telemetry-store.sh — keep the AgentGuard telemetry store bounded.
#
# Retention per kind (events older than AGENTGUARD_TELEMETRY_RETENTION_DAYS,
# hook records older than AGENTGUARD_TELEMETRY_HOOK_RETENTION_DAYS), the size
# cap (AGENTGUARD_TELEMETRY_MAX_MB, oldest records first in tier order, with
# hook records keeping AGENTGUARD_TELEMETRY_HOOK_MAX_PCT of it), and the
# keep-free target (AGENTGUARD_TELEMETRY_KEEP_FREE_PCT of the filesystem, at
# least 1 GiB). What the last two delete is logged, because it goes before its
# retention window ends. See docs/telemetry.md.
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
  _agentguard_telemetry_knob days AGENTGUARD_TELEMETRY_RETENTION_DAYS 30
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
# The default percentage never asks for more than this much (10 GiB, in KiB):
# 5% of a 1 TB disk is over 50 GiB, and history was deleted for a disk that was
# far from full. A percentage the user sets is taken as it is.
_AGENTGUARD_TELEMETRY_KEEP_FREE_CEILING_KB=10485760
# The default size cap follows the disk: 5% of it, within these bounds (MiB).
# A month of a busy host needs about 20 GiB, which a small disk cannot spare.
_AGENTGUARD_TELEMETRY_CAP_PCT=5
_AGENTGUARD_TELEMETRY_CAP_MIN_MB=8192
_AGENTGUARD_TELEMETRY_CAP_MAX_MB=24576
# Lines kept in the log of early deletions: weeks of hourly passes.
_AGENTGUARD_TELEMETRY_LOG_LINES=1000
# The size cap and keep-free never delete a record younger than this many
# seconds: its session may still be writing next to it.
_AGENTGUARD_TELEMETRY_SPOOL_AGE_S=600
# Keep-free only deletes records older than this many seconds. A disk that
# something else filled must cost old history, never the sessions in use.
_AGENTGUARD_TELEMETRY_KEEP_FREE_AGE_S=86400

# Delete old records under root $1, each kind on its own window: events
# (agent-hook-telemetry's payload records) older than $2 days, hook records
# (decisions, timings) older than AGENTGUARD_TELEMETRY_HOOK_RETENTION_DAYS.
# A window of 0 keeps that kind. Records age out one by one, because a long
# session never goes idle; whole session directories go once idle past both
# windows (a directory's mtime advances whenever a record is renamed in).
_agentguard_telemetry_prune() {
  local root="$1" days="$2" hook_days dir_days
  case "$days" in
    '' | *[!0-9]*) return 1 ;;
  esac
  _agentguard_telemetry_hook_retention_days hook_days
  [ "$days" -gt 0 ] || [ "$hook_days" -gt 0 ] || return 0
  _agentguard_telemetry_store_ok "$root" || return 1
  if [ "$days" -gt 0 ] && [ "$hook_days" -gt 0 ]; then
    dir_days=$days
    [ "$hook_days" -le "$dir_days" ] || dir_days=$hook_days
    find "$root/sessions" -mindepth 2 -maxdepth 2 -type d -mtime "+$dir_days" \
      -exec rm -rf {} + 2>/dev/null
    # Other files at record depth (not records, not temp files, which the
    # sweep handles) age out with the longer window.
    find "$root/sessions" -mindepth 3 -maxdepth 3 -type f ! -name '[0-9]*.json' \
      ! -name '.*' -mtime "+$dir_days" -exec rm -f {} + 2>/dev/null
  fi
  # Session directories this empties are left for the directory pass and
  # the sweep: removing one could race a writer that just created it for a
  # resumed session, and an agent directory is created in a separate step
  # from its first session directory.
  [ "$days" -eq 0 ] || _agentguard_telemetry_prune_kind "$root" event "$days"
  [ "$hook_days" -eq 0 ] || _agentguard_telemetry_prune_kind "$root" hook "$hook_days"
  return 0
}

# Store the hook-record retention window (days; 0 keeps them) into the
# variable named by $1. Invalid values fall back to the default, 30.
_agentguard_telemetry_hook_retention_days() {
  _agentguard_telemetry_knob "$1" AGENTGUARD_TELEMETRY_HOOK_RETENTION_DAYS 30
}

# awk function kind(path): "event" for a record agent-hook-telemetry wrote
# (`<stamp>-<pid>-telemetry.json`), "hook" for any other record. The single
# definition of a record's kind, shared by retention and the size cap; a
# filename pattern for `find` cannot express it (a hook named
# `agent-hook-x-telemetry` would match `*-telemetry.json`).
# shellcheck disable=SC2016 # awk code, not shell expansions.
_AGENTGUARD_TELEMETRY_KIND_AWK='
  function kind(p,    n, part) {
    n = split(p, part, "/")
    return (part[n] ~ /^[0-9]+-[0-9]+-telemetry\.json$/) ? "event" : "hook"
  }'

# Delete records of kind $2 ("event" or "hook") under root $1 whose files are
# older than $3 days. Names with a newline, which would split the
# line-separated list, are skipped, and only paths under the sessions
# directory reach rm. (Matching any control character instead costs a
# locale-aware test per file, several times the rest of the walk.)
_agentguard_telemetry_prune_kind() {
  find "$1/sessions" -mindepth 3 -maxdepth 3 -type f -name '[0-9]*.json' \
    ! -name $'*\n*' -mtime "+$3" 2>/dev/null |
    prefix="$1/sessions/" LC_ALL=C awk -v want="$2" "$_AGENTGUARD_TELEMETRY_KIND_AWK"'
      substr($0, 1, length(ENVIRON["prefix"])) == ENVIRON["prefix"] && kind($0) == want' |
    tr '\n' '\0' | xargs -0 rm -f -- 2>/dev/null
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
# 0 when the knob is 0. Without a valid knob it is 5% and at most the ceiling.
# Values above 50 would vacuum ordinary disks, so they count as invalid. Fails
# when df gives no usable answer, including a zero size (some virtual
# filesystems), which turns keep-free off.
_agentguard_telemetry_space() {
  local _sp_total='' _sp_avail='' _sp_pct _sp_free=0 _sp_ceiling=''
  # POSIX output never wraps: header, then device, size, used, available.
  { read -r _ && read -r _ _sp_total _ _sp_avail _; } < <(df -Pk "$1" 2>/dev/null)
  case "$_sp_total:$_sp_avail" in
    :* | *: | *[!0-9:]*) return 1 ;;
  esac
  [ "$_sp_total" -gt 0 ] || return 1
  # An unset knob reads as a value above 50, so both get the default.
  _agentguard_telemetry_knob _sp_pct AGENTGUARD_TELEMETRY_KEEP_FREE_PCT 100
  if [ "$_sp_pct" -gt 50 ]; then
    _sp_pct=5
    _sp_ceiling=$_AGENTGUARD_TELEMETRY_KEEP_FREE_CEILING_KB
  fi
  if [ "$_sp_pct" -gt 0 ]; then
    _sp_free=$((_sp_total * _sp_pct / 100))
    [ -z "$_sp_ceiling" ] || [ "$_sp_free" -le "$_sp_ceiling" ] || _sp_free=$_sp_ceiling
    [ "$_sp_free" -ge "$_AGENTGUARD_TELEMETRY_KEEP_FREE_FLOOR_KB" ] ||
      _sp_free=$_AGENTGUARD_TELEMETRY_KEEP_FREE_FLOOR_KB
  fi
  printf -v "$2" '%s' "$_sp_total"
  printf -v "$3" '%s' "$_sp_avail"
  printf -v "$4" '%s' "$_sp_free"
}

# Store the KiB the size cap must free under root $4 into the variable named
# by $1, the KiB keep-free must free into $2, and the store's on-disk usage
# into $3. $5 is the size cap in MiB, when the caller has looked it up. Usage
# is allocated blocks (du), not apparent size: one-record files on a
# filesystem with 4 KiB blocks use far more disk than their bytes, and disk is
# what both limits protect.
#
# Keep-free stops at a store floor (half the size cap, but never more than
# 1 GiB, and 1 GiB with the cap off): when something else fills the disk,
# deleting the whole audit trail would barely help, and on a filesystem whose
# deletes do not raise free space (snapshots) every hourly pass would delete
# more until nothing is left. The 1 GiB ceiling keeps a large cap from
# turning the floor into gigabytes a small, full disk cannot spare. The size
# cap itself has no floor.
_agentguard_telemetry_budget() {
  local _bu_max_mb _bu_pct _bu_usage _bu_total _bu_avail _bu_free _bu_short _bu_floor
  printf -v "$1" '%s' 0
  printf -v "$2" '%s' 0
  printf -v "$3" '%s' 0
  _bu_max_mb="${5:-}"
  [ -n "$_bu_max_mb" ] || _agentguard_telemetry_max_mb _bu_max_mb "$4/sessions"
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
    if [ "$_bu_max_mb" -eq 0 ] || [ "$_bu_floor" -gt "$_AGENTGUARD_TELEMETRY_KEEP_FREE_FLOOR_KB" ]; then
      _bu_floor=$_AGENTGUARD_TELEMETRY_KEEP_FREE_FLOOR_KB
    fi
    [ $((_bu_usage - _bu_short)) -ge "$_bu_floor" ] || _bu_short=$((_bu_usage - _bu_floor))
    [ "$_bu_short" -le 0 ] || printf -v "$2" '%s' "$_bu_short"
  fi
}

# Store the size cap in MiB (0 = no cap) into the variable named by $1: the
# knob, or without a valid one the default for the filesystem holding path $2.
# When df gives no answer the default is the largest one: a smaller one would
# delete most of a store that its disk has room for, for one failed df.
_agentguard_telemetry_max_mb() {
  local _mm_cap _mm_total _mm_avail _mm_free
  # A valid knob has at most 15 digits, so this default cannot be one.
  _agentguard_telemetry_knob _mm_cap AGENTGUARD_TELEMETRY_MAX_MB 1000000000000000
  if [ "$_mm_cap" -eq 1000000000000000 ]; then
    _mm_cap=$_AGENTGUARD_TELEMETRY_CAP_MAX_MB
    if _agentguard_telemetry_space "$2" _mm_total _mm_avail _mm_free; then
      _mm_cap=$((_mm_total * _AGENTGUARD_TELEMETRY_CAP_PCT / 100 / 1024))
      [ "$_mm_cap" -ge "$_AGENTGUARD_TELEMETRY_CAP_MIN_MB" ] || _mm_cap=$_AGENTGUARD_TELEMETRY_CAP_MIN_MB
      [ "$_mm_cap" -le "$_AGENTGUARD_TELEMETRY_CAP_MAX_MB" ] || _mm_cap=$_AGENTGUARD_TELEMETRY_CAP_MAX_MB
    fi
  fi
  printf -v "$1" '%s' "$_mm_cap"
}

# Free $2 KiB under root $1 from records stamped at or before $3
# (microseconds), in tier order:
#   1. hook records above their share of the cap, oldest first;
#   2. events, oldest first;
#   3. hook records within their share, oldest first.
# Hook records thus keep their share however many events arrive, and a
# flood of hook records cannot push events out beyond it. $4 is the share
# in KiB, or -1 for no share (cap off): every hook record is then tier 3.
# Prints "<hook-records> <event-records> <KiB>".
#
# One walk does it all. The first awk measures every record (the hook
# records' usage counts toward the share whatever their age) and passes
# on those old enough to delete; sort reads all of its input before writing
# any, so the totals the first awk prints last reach the second awk first,
# on a line with an empty sort key. From them the second awk works out how
# much each kind gives up (tier 1 plus tier 3 are simply the oldest hook
# records) and picks oldest first per kind, overshooting by at most one
# record each, as any oldest-first deletion by size does.
#
# Age comes from the record filename's fixed-width microsecond stamp, the
# record's own time even if a copy reset file mtimes. Temp files of in-flight
# writers start with a dot and never match. Names with a tab or newline,
# which would split the tab- and line-separated streams, are skipped, and
# only paths under the sessions directory reach rm, so a crafted name cannot
# split into a path elsewhere. The candidate list streams straight into rm
# (a full disk is when this runs), and the counts come back on stderr.
_agentguard_telemetry_free_tiers() {
  local result
  result=$(
    {
      find "$1/sessions" -mindepth 3 -maxdepth 3 -type f -name '[0-9]*.json' \
        ! -name $'*\n*' ! -name $'*\t*' -print0 2>/dev/null |
        _agentguard_telemetry_stat blocks 2>/dev/null |
        prefix="$1/sessions/" LC_ALL=C awk -F '\t' -v cutoff="$3" \
          "$_AGENTGUARD_TELEMETRY_KIND_AWK"'
          # ENVIRON, not -v: awk would expand backslashes in the path.
          substr($3, 1, length(ENVIRON["prefix"])) != ENVIRON["prefix"] { next }
          {
            k = kind($3); kb = int(($1 * $2 + 1023) / 1024)
            if (k == "hook") hook_kb += kb
            n = split($3, part, "/"); stamp = part[n]; sub(/-.*/, "", stamp)
            if (stamp + 0 > cutoff + 0) next
            old[k] += kb
            printf "%s\t%s\t%d\t%s\n", stamp, k, kb, $3
          }
          END { printf "\t\t%d\t%d\t%d\n", hook_kb, old["hook"], old["event"] }' |
        LC_ALL=C sort -t $'\t' -k1,1 2>/dev/null |
        LC_ALL=C awk -F '\t' -v need="$2" -v share="$4" '
          # Every value is forced to a number: busybox awk passes a field
          # through a function as a string, and comparing a number with a
          # string compares text ("256" < "1536" is false).
          function min(a, b) { a += 0; b += 0; return a < b ? a : b }
          NR == 1 {
            # Totals: $3 hook usage, $4 old hook records, $5 old events.
            need += 0; share += 0; used = $3 + 0; old_h = $4 + 0; old_e = $5 + 0
            t1 = 0
            if (share >= 0 && used > share) t1 = min(min(used - share, need), old_h)
            t2 = min(need - t1, old_e)
            hook_need = t1 + min(need - t1 - t2, old_h - t1)
            event_need = t2
            next
          }
          $2 == "hook" && hook_freed < hook_need {
            print $4; hook_freed += $3; hooks++
          }
          $2 == "event" && event_freed < event_need {
            print $4; event_freed += $3; events++
          }
          END { printf "%d %d %d\n", hooks, events, hook_freed + event_freed > "/dev/stderr" }' |
        tr '\n' '\0' | xargs -0 rm -f -- 2>/dev/null
    } 2>&1
  )
  case "$result" in
    *[!0-9\ ]* | ' '* | *' ' | *'  '* | *' '*' '*' '*) result='0 0 0' ;;
    *' '*' '*) ;;
    *) result='0 0 0' ;;
  esac
  printf '%s\n' "$result"
}

# Log what the size cap and keep-free just deleted under root $1, one line per
# phase that deleted anything: "<local time> <phase> <records> <hook records>
# <KiB>", tab-separated, in `sessions/.maintain.log`. A background pass has no
# other way to say that history went before its retention window ended. $2 is
# the caller's own pid for the temp name, $3 to $5 are the size cap's numbers
# and $6 to $8 those of keep-free. Best-effort: retention must not depend on
# a log. The caller holds the maintenance lock, so there is one writer, and the
# rename means a reader never sees a partial file.
_agentguard_telemetry_log_deleted() {
  local log="$1/sessions/.maintain.log" tmp="$1/sessions/.maintain.log.$2.tmp" now
  local cap_n="$3" cap_h="$4" cap_kb="$5" kf_n="$6" kf_h="$7" kf_kb="$8"
  [ "$cap_n" -gt 0 ] || [ "$kf_n" -gt 0 ] || return 0
  # As for the due file: never through a symlink, and no FIFO to block on.
  if [ -e "$log" ] || [ -L "$log" ]; then
    [ -f "$log" ] && [ ! -L "$log" ] || return 1
  fi
  now=$(date +%Y-%m-%dT%H:%M:%S%z 2>/dev/null) || return 1
  {
    {
      { [ ! -e "$log" ] || tail -n "$((_AGENTGUARD_TELEMETRY_LOG_LINES - 2))" "$log"; } &&
        { [ "$cap_n" -eq 0 ] ||
          printf '%s\tsize-cap\t%s\t%s\t%s\n' "$now" "$cap_n" "$cap_h" "$cap_kb"; } &&
        { [ "$kf_n" -eq 0 ] ||
          printf '%s\tkeep-free\t%s\t%s\t%s\n' "$now" "$kf_n" "$kf_h" "$kf_kb"; }
    } >"$tmp" && mv -f -- "$tmp" "$log"
  } 2>/dev/null || {
    rm -f -- "$tmp" 2>/dev/null
    return 1
  }
}

# Enforce the size cap and keep-free on root $1. Prints "<cap-records>
# <cap-KiB> <keep-free-records> <keep-free-KiB> <KiB-before>
# <cap-hook-records> <keep-free-hook-records>", and logs what was deleted. $2
# is the caller's own pid. Never call this in a command substitution: when the
# pass is killed, the child would go on deleting without the lock.
#
# The size cap may take any record older than the spool age; keep-free then
# frees what is still missing from its target, from records older than a
# day. Both follow the tier order of _agentguard_telemetry_free_tiers, with
# AGENTGUARD_TELEMETRY_HOOK_MAX_PCT of the cap as the hook records' share.
# Each tier stops when nothing it may take is left, which also ends the pass
# when only non-record files keep du above the cap. The counts are split
# with parameter expansion, not a here-string, which bash before 5.1 writes
# to a temp file: that fails on the full disk keep-free exists for.
_agentguard_telemetry_cap() {
  local root="$1" cap kf usage cap_now max_mb pct share=-1 r
  local cap_h=0 cap_e=0 cap_kb=0 kf_h=0 kf_e=0 kf_kb=0
  _agentguard_telemetry_store_ok "$root" || return 1
  # Once, so that both phases and the share follow the same cap.
  _agentguard_telemetry_max_mb max_mb "$root/sessions"
  _agentguard_telemetry_budget cap kf usage "$root" "$max_mb"
  if [ "$cap" -le 0 ] && [ "$kf" -le 0 ]; then
    printf '0 0 0 0 %s 0 0\n' "$usage"
    return 0
  fi
  _agentguard_telemetry_now_us cap_now
  _agentguard_telemetry_knob pct AGENTGUARD_TELEMETRY_HOOK_MAX_PCT 25
  [ "$pct" -le 100 ] || pct=25
  [ "$max_mb" -eq 0 ] || share=$((max_mb * 1024 * pct / 100))
  if [ "$cap" -gt 0 ]; then
    r=$(_agentguard_telemetry_free_tiers "$root" "$cap" \
      $((cap_now - _AGENTGUARD_TELEMETRY_SPOOL_AGE_S * 1000000)) "$share")
    cap_h=${r%% *} r=${r#* }
    cap_e=${r%% *} cap_kb=${r#* }
  fi
  if [ $((kf - cap_kb)) -gt 0 ]; then
    r=$(_agentguard_telemetry_free_tiers "$root" $((kf - cap_kb)) \
      $((cap_now - _AGENTGUARD_TELEMETRY_KEEP_FREE_AGE_S * 1000000)) "$share")
    kf_h=${r%% *} r=${r#* }
    kf_e=${r%% *} kf_kb=${r#* }
  fi
  printf '%s %s %s %s %s %s %s\n' $((cap_h + cap_e)) "$cap_kb" \
    $((kf_h + kf_e)) "$kf_kb" "$usage" "$cap_h" "$kf_h"
  _agentguard_telemetry_log_deleted "$root" "$2" $((cap_h + cap_e)) "$cap_h" "$cap_kb" \
    $((kf_h + kf_e)) "$kf_h" "$kf_kb"
  return 0
}

# Remove empty session directories under root $1 (the cap and retention
# empty them), then agent directories left empty, but only once untouched
# for the spool age: a resuming writer may have just created one and be
# about to rename its first record in. A directory a pass empties therefore
# goes on a later pass.
_agentguard_telemetry_sweep() {
  local min=$((_AGENTGUARD_TELEMETRY_SPOOL_AGE_S / 60))
  # Temp files a killed writer (or due-file or log update) left behind. A writer
  # renames its temp file within seconds, so a day-old one is abandoned; the
  # per-record age prune would only reach it after the whole retention
  # window. Runs before the directory sweep so a session holding only an
  # abandoned temp file can go too, on a later pass.
  find "$1/sessions" -mindepth 3 -maxdepth 3 -type f -name '.*.tmp' \
    -mmin "+$_AGENTGUARD_TELEMETRY_STALE_TMP_MIN" -exec rm -f {} + 2>/dev/null
  find "$1/sessions" -mindepth 1 -maxdepth 1 -type f -name '.maintain.*.tmp' \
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
  _agentguard_telemetry_cap "$root" "$pid" || exit 5
  _agentguard_telemetry_sweep "$root"
  # The hourly stamp file of earlier versions; the due file replaces it.
  [ ! -f "$1/sessions/.maintain.stamp" ] || [ -L "$1/sessions/.maintain.stamp" ] ||
    rm -f -- "$1/sessions/.maintain.stamp"
  _agentguard_telemetry_due_write "$root" "$_AGENTGUARD_TELEMETRY_DUE_INTERVAL" "$pid"
  exit 0
)
