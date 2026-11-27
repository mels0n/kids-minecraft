#!/usr/bin/env bash
# shellcheck disable=SC2034,SC2016
# retention_select keeps exactly three: the newest, the one closest to 7 days old and the one
# closest to 30 days old; everything else is selected for deletion.
set -u
# shellcheck source=/dev/null
source "$(dirname "$0")/lib.sh"
t_sandbox

NOW=$(date -u -d '2026-12-01 12:00:00' +%s)

# nm <age-in-seconds>: archive name for a backup that old.
nm() { printf 'myworld-%s.mcworld' "$(date -u -d "@$((NOW - $1))" +%Y%m%dT%H%M%SZ)"; }
H=3600
D=86400
# keep_of <ages...>: space-separated names kept (not selected for deletion), sorted.
kept_ages() {
  local all=() a del
  for a in "$@"; do all+=("$(nm "$a")"); done
  del=$(printf '%s\n' "${all[@]}" | retention_select "" "$NOW")
  for a in "$@"; do
    grep -qxF "$(nm "$a")" <<<"$del" || printf '%s ' "$a"
  done
}

assert_eq "no backups: nothing selected" "" "$(retention_select "" "$NOW" </dev/null)"
assert_eq "one backup is kept" "$((1 * H)) " "$(kept_ages $((1 * H)))"

# first day: only young backups; newest plus the oldest (both older slots fall back to the oldest)
assert_eq "first day: newest and oldest kept" "$((1 * H)) $((10 * H)) " \
  "$(kept_ages $((1 * H)) $((3 * H)) $((6 * H)) $((10 * H)))"

# day 3: nightly plus hourly; newest and the oldest (3 days)
assert_eq "day 3: newest and oldest kept" "$((1 * H)) $((3 * D)) " \
  "$(kept_ages $((1 * H)) $((2 * H)) $((1 * D)) $((2 * D)) $((3 * D)))"

# day 8: newest, the one 7 days old, the oldest (8 days) for the month slot
assert_eq "day 8: newest, 7 days, oldest" "$((1 * H)) $((7 * D)) $((8 * D)) " \
  "$(kept_ages $((1 * H)) $((1 * D)) $((3 * D)) $((6 * D)) $((7 * D)) $((8 * D)))"

# day 31: one per day for a month
days=()
for i in $(seq 0 31); do days+=($((i * D + 1 * H))); done
assert_eq "day 31: newest, 7 days, 30 days" "$((1 * H)) $((7 * D + H)) $((30 * D + H)) " "$(kept_ages "${days[@]}")"

# day 90: sparse history
assert_eq "day 90: newest, closest to 7d (8d), closest to 30d (33d)" "$((1 * H)) $((8 * D)) $((33 * D)) " \
  "$(kept_ages $((1 * H)) $((5 * D)) $((8 * D)) $((25 * D)) $((33 * D)) $((90 * D)))"

# gaps
assert_eq "gap: all three slots are different backups, all kept" "$((1 * H)) $((10 * D)) $((45 * D)) " \
  "$(kept_ages $((1 * H)) $((10 * D)) $((45 * D)))"
assert_eq "gap: a 2 hour old backup is closer to 7 days than a 20 day old one" "$((1 * H)) $((3 * H)) $((20 * D)) " \
  "$(kept_ages $((1 * H)) $((3 * H)) $((20 * D)) $((50 * D)))"
assert_eq "tie between 29 and 31 days keeps the older" "$((1 * H)) $((7 * D)) $((31 * D)) " \
  "$(kept_ages $((1 * H)) $((7 * D)) $((29 * D)) $((31 * D)))"

# a kept set selects nothing further
kept=$(kept_ages $((1 * H)) $((2 * H)) $((8 * D)) $((33 * D)) $((90 * D)))
assert_eq "selection is stable on its own result" "" "$(for a in $kept; do nm "$a"; echo; done | retention_select "" "$NOW")"

# unstamped names are never selected
assert_eq "unstamped names are never selected" "" "$(printf '%s\n' notes.mcworld seed.mcworld | retention_select "" "$NOW")"

# the archive just written is never selected, even when it is not the newest by name
old=$(nm $((3 * D)))
mid=$(nm $((2 * D)))
new=$(nm $((1 * H)))
del=$(printf '%s\n' "$new" "$mid" "$old" | retention_select "$mid" "$NOW")
assert_eq "protected name is never selected" "" "$del"

# prune_backups: removes the sidecar too, spares the seed directory and the protected name
mkdir -p "$MC_BACKUPS/seed"
: >"$MC_BACKUPS/seed/myworld.mcworld"
for a in $((1 * H)) $((2 * H)) $((3 * H)) $((9 * D)); do
  : >"$MC_BACKUPS/$(nm "$a")"
  : >"$MC_BACKUPS/$(nm "$a").sha256"
done
prune_backups "$(nm $((2 * H)))" "$NOW"
assert_true "newest stays" test -f "$MC_BACKUPS/$(nm $((1 * H)))"
assert_true "protected stays" test -f "$MC_BACKUPS/$(nm $((2 * H)))"
assert_true "oldest stays (week and month slots)" test -f "$MC_BACKUPS/$(nm $((9 * D)))"
assert_false "other archive removed" test -e "$MC_BACKUPS/$(nm $((3 * H)))"
assert_false "its sha256 removed" test -e "$MC_BACKUPS/$(nm $((3 * H))).sha256"
assert_true "seed directory untouched" test -f "$MC_BACKUPS/seed/myworld.mcworld"
t_finish
