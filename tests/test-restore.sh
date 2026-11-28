#!/usr/bin/env bash
# restore_world selection: newest verified backup, refusal, seed, stale local worlds after a
# node move, bounded behaviour.
set -u
# shellcheck source=/dev/null
source "$(dirname "$0")/lib.sh"
t_sandbox

# Two worlds with different content, so which archive was restored is observable.
W_OLD=$SB/world-old
W_NEW=$SB/world-new
make_world "$W_OLD"
make_world "$W_NEW"
W=$W_NEW
OLD=myworld-20261126T100000Z.mcworld
NEW=myworld-20261126T110000Z.mcworld
bk() { make_backup "$MC_BACKUPS" "$1" "${2:-$W}"; }
reset() {
  rm -rf "$MC_BACKUPS" "$MC_DATA/worlds" "$MC_GEN_FILE"
  mkdir -p "$MC_BACKUPS"
}
zero_sha() { printf '%064d  x\n' 0 >"$MC_BACKUPS/$1.sha256"; }
same_level() { cmp -s "$WORLD_DIR/level.dat" "$1/level.dat"; }
# symlink_zip <out> <world-dir> <member>: archive whose <member> entry is marked as a symlink.
symlink_zip() {
  perl "$MC_ZIP" "$1" "$2" || return 1
  perl -0777 -pi -e 'BEGIN{$m=shift} s/(PK\x01\x02.{34}).{4}(.{4}\Q$m\E)/$1.pack("V",0120777<<16).$2/se or die "no member"' "$3" "$1"
}

reset
mkdir -p "$WORLD_DIR"
: >"$WORLD_DIR/level.dat"
assert_true "existing world is left alone" restore_world

reset
mkdir -p "$WORLD_DIR"
: >"$WORLD_DIR/junk"
assert_false "dir with junk and no level.dat is refused" restore_world

reset
assert_true "no backups, no seed: allowed to start blank" restore_world
assert_false "and nothing was created" test -e "$WORLD_DIR"

reset
bk $OLD "$W_OLD"
bk $NEW "$W_NEW"
assert_true "restores the newest backup" restore_world
assert_true "world restored with CURRENT" test -f "$WORLD_DIR/db/CURRENT"
assert_true "the restored world is the newest archive's" same_level "$W_NEW"
assert_false "and not the older one's" same_level "$W_OLD"
assert_false "no temp dir left behind" bash -c "ls -A '$MC_DATA/worlds' | grep -q restore"
assert_eq "generation marker names the restored archive" "$NEW" "$(cat "$MC_GEN_FILE")"
assert_eq "latest_backup_iso reports the newest archive" "2026-11-26T11:00:00Z" "$(latest_backup_iso)"

reset
bk $OLD "$W_OLD"
bk $NEW "$W_NEW"
zero_sha $NEW
assert_true "bad sha on newest: falls back to older backup" restore_world
assert_true "the fallback is the older archive's world" same_level "$W_OLD"
assert_eq "marker names the fallback archive" "$OLD" "$(cat "$MC_GEN_FILE")"

reset
bk $OLD "$W_OLD"
bk $NEW "$W_NEW"
head -c 1000 "$MC_BACKUPS/$NEW" >"$SB/trunc"
mv "$SB/trunc" "$MC_BACKUPS/$NEW"
(cd "$MC_BACKUPS" && sha256sum "$NEW" >"$NEW.sha256")
assert_true "truncated zip with matching sha: falls back" restore_world
assert_true "fallback restored (truncated zip) from the older archive" same_level "$W_OLD"

reset
bk $OLD
rm "$MC_BACKUPS/$OLD.sha256"
assert_false "no sha file and no other backup: refuses" restore_world
assert_false "nothing restored" test -e "$WORLD_DIR"

reset
W2=$SB/world2
make_world "$W2"
rm "$W2/db/CURRENT"
make_backup "$MC_BACKUPS" $OLD "$W2"
assert_false "archive without db/CURRENT: refuses" restore_world

reset
W3=$SB/world3
make_world "$W3"
rm "$W3/level.dat"
make_backup "$MC_BACKUPS" $OLD "$W3"
assert_false "archive without level.dat: refuses" restore_world

reset
bk $OLD
zero_sha $OLD
mkdir -p "$MC_BACKUPS/seed"
perl "$MC_ZIP" "$MC_BACKUPS/seed/myworld.mcworld" "$W"
assert_false "backups exist but none valid: seed is not used, start refused" restore_world
assert_false "world not created from seed" test -e "$WORLD_DIR"

reset
mkdir -p "$MC_BACKUPS/seed"
perl "$MC_ZIP" "$MC_BACKUPS/seed/myworld.mcworld" "$W"
assert_true "seed only: first boot restores the seed" restore_world
assert_true "seed restored" test -f "$WORLD_DIR/db/CURRENT"

reset
mkdir -p "$MC_BACKUPS/seed"
printf 'not a zip' >"$MC_BACKUPS/seed/myworld.mcworld"
assert_false "unusable seed: refuses" restore_world

reset
mkdir -p "$SB/slip"
make_world "$SB/slip"
perl "$MC_ZIP" "$SB/slip.zip" "$SB/slip"
perl -0777 -pe 's/levelname\.txt/..\/..\/evil.tx/g' "$SB/slip.zip" >"$SB/slip2.zip"
assert_false "traversal member is detected" verify_archive "$SB/slip2.zip"

reset
: >"$MC_BACKUPS/readme.txt"
: >"$MC_BACKUPS/.x.mcworld.part"
assert_true "stray files do not count as backups" restore_world

# An empty world directory must be replaced, not receive the restored tree inside it.
reset
bk $NEW "$W_NEW"
mkdir -p "$WORLD_DIR"
assert_true "restore into an existing empty world directory" restore_world
assert_true "level.dat sits at the top of the world directory" same_level "$W_NEW"
assert_eq "nothing is nested inside the world directory" "" "$(find "$WORLD_DIR" -maxdepth 1 -name '.restore-*')"

# Another level's archives are never candidates, even when they sort higher.
reset
bk zzz-20261201T000000Z.mcworld "$W_OLD"
bk $NEW "$W_NEW"
assert_eq "list_backups only returns this level" "$NEW" "$(list_backups "$MC_BACKUPS")"
assert_eq "latest_backup_iso ignores a foreign prefix" "2026-11-26T11:00:00Z" "$(latest_backup_iso)"
assert_true "restore uses this level's archive" restore_world
assert_true "and not the foreign one" same_level "$W_NEW"
reset
bk zzz-20261201T000000Z.mcworld "$W_OLD"
assert_true "only a foreign archive: treated as no backups, allowed to start blank" restore_world
assert_false "nothing restored from the foreign archive" test -e "$WORLD_DIR"

# Symbolic links inside an archive are refused, whether or not they are required members.
reset
symlink_zip "$MC_BACKUPS/$NEW" "$W_NEW" level.dat
(cd "$MC_BACKUPS" && sha256sum "$NEW" >"$NEW.sha256")
bk $OLD "$W_OLD"
assert_false "verify_archive refuses a symlinked level.dat" verify_archive "$MC_BACKUPS/$NEW"
assert_true "restore skips the symlink archive and falls back" restore_world
assert_true "fallback world is the older archive's" same_level "$W_OLD"
reset
symlink_zip "$SB/link.zip" "$W_NEW" levelname.txt
assert_false "verify_archive refuses any symlink member" verify_archive "$SB/link.zip"
assert_false "extraction itself refuses a symlink member" extract_into_world "$SB/link.zip" 60
assert_false "and leaves no world behind" test -e "$WORLD_DIR"
reset
mkdir -p "$MC_BACKUPS/seed"
symlink_zip "$MC_BACKUPS/seed/myworld.mcworld" "$W_NEW" level.dat
assert_false "a seed with a symlinked level.dat is refused" restore_world

# World moved A -> B -> A: node A's local copy is older than what B published.
reset
NODE_A=$SB/node-a
NODE_B=$SB/node-b
mkdir -p "$NODE_A" "$NODE_B"
node() {
  MC_DATA=$1
  load_config
}
bk $OLD "$W_OLD"
node "$NODE_A"
assert_true "node A restores the first archive" restore_world
assert_true "node A holds the old world" same_level "$W_OLD"
node "$NODE_B"
assert_true "node B restores the same archive" restore_world
# B plays, then publishes a newer archive of its (changed) world.
rm -rf "$WORLD_DIR"
cp -R "$W_NEW" "$WORLD_DIR"
publish_backup "$WORLD_DIR"
B_ARCHIVE=$BACKUP_MSG
assert_eq "publishing records the generation" "$B_ARCHIVE" "$(cat "$MC_GEN_FILE")"
assert_true "the published archive is newer than the first" test "$B_ARCHIVE" \> "$OLD"
node "$NODE_A"
assert_true "node A restarts: its world is stale and is replaced" restore_world
assert_true "node A now holds B's world" same_level "$W_NEW"
assert_eq "node A's marker follows the restore" "$B_ARCHIVE" "$(cat "$MC_GEN_FILE")"
assert_eq "the stale world was kept aside" 1 "$(find "$NODE_A/worlds" -maxdepth 1 -name '.stale-*' | wc -l)"
assert_true "and it is the old world" cmp -s "$(find "$NODE_A/worlds" -maxdepth 1 -name '.stale-*')/level.dat" "$W_OLD/level.dat"
assert_true "restarting A again keeps the local world" restore_world
assert_eq "no second stale copy" 1 "$(find "$NODE_A/worlds" -maxdepth 1 -name '.stale-*' | wc -l)"
# Local world newer than the share (marker ahead or equal): kept.
printf 'myworld-29991231T000000Z.mcworld\n' >"$MC_GEN_FILE"
assert_true "marker newer than the share: local world kept" restore_world
assert_eq "still one stale copy" 1 "$(find "$NODE_A/worlds" -maxdepth 1 -name '.stale-*' | wc -l)"
# A newer archive that does not verify does not displace the local world.
rm -f "$MC_GEN_FILE"
printf '%s\n' "$OLD" >"$MC_GEN_FILE"
bk myworld-20271231T000000Z.mcworld "$W_OLD"
zero_sha myworld-20271231T000000Z.mcworld
rm -f "$MC_BACKUPS/$B_ARCHIVE" "$MC_BACKUPS/$B_ARCHIVE.sha256"
assert_true "a newer but unverifiable archive is ignored" restore_world
assert_true "local world still B's" same_level "$W_NEW"
# No marker: the local world is kept.
rm -f "$MC_GEN_FILE"
bk myworld-20281231T000000Z.mcworld "$W_OLD"
assert_true "no marker: local world kept" restore_world
assert_true "local world untouched" same_level "$W_NEW"

# Stale path: only archives newer than the marker are tried; when none extracts, the local
# world and the marker are untouched (the marker's own, older archive is never restored over it).
local_old() {
  mkdir -p "$WORLD_DIR"
  cp -R "$W_OLD"/. "$WORLD_DIR"/
  printf '%s\n' "$OLD" >"$MC_GEN_FILE"
}
reset
bk $OLD "$W_OLD"
bk $NEW "$W_NEW"
local_old
TRIED=()
REAL_EXTRACT=$(declare -f extract_into_world)
# shellcheck disable=SC2034,SC2329
extract_into_world() {
  TRIED+=("${1##*/}")
  VERIFY_ERR="injected failure"
  return 1
}
assert_false "stale restore whose extraction fails reports failure" restore_world
eval "$REAL_EXTRACT"
assert_eq "only the newer archive was tried" "$NEW" "${TRIED[*]}"
assert_true "the local world is back" same_level "$W_OLD"
assert_eq "the marker is unchanged" "$OLD" "$(cat "$MC_GEN_FILE")"
assert_eq "no stale copy is left behind" 0 "$(find "$MC_DATA/worlds" -maxdepth 1 -name '.stale-*' | wc -l)"

# Only the newest stale copy is kept.
reset
bk $OLD "$W_OLD"
bk $NEW "$W_NEW"
local_old
mkdir -p "$MC_DATA/worlds/.stale-20200101T000000Z" "$MC_DATA/worlds/.stale-20200102T000000Z"
assert_true "stale restore succeeds" restore_world
assert_true "the newer archive was restored" same_level "$W_NEW"
assert_eq "exactly one stale copy remains" 1 "$(find "$MC_DATA/worlds" -maxdepth 1 -name '.stale-*' | wc -l)"
assert_false "and it is not an old one" test -e "$MC_DATA/worlds/.stale-20200102T000000Z"

# A marker naming another level (or nothing recognisable) counts as no marker.
reset
bk $NEW "$W_NEW"
local_old
printf 'other-20200101T000000Z.mcworld\n' >"$MC_GEN_FILE"
assert_true "foreign marker: local world kept" restore_world
assert_true "local world untouched" same_level "$W_OLD"
printf 'garbage\n' >"$MC_GEN_FILE"
assert_true "garbage marker: local world kept" restore_world
assert_true "local world still untouched" same_level "$W_OLD"

# The marker must be exactly this level's archive name (same shape as list_backups/list_seeds).
reset
bk $NEW "$W_NEW"
local_old
printf 'myworld-junk\n' >"$MC_GEN_FILE"
assert_true "marker 'myworld-junk': treated as no marker, local world kept" restore_world
assert_true "local world untouched by a junk marker" same_level "$W_OLD"
printf 'myworld.mcworld.bak\n' >"$MC_GEN_FILE"
assert_true "marker with a suffix: local world kept" restore_world
assert_true "local world untouched by a suffixed marker" same_level "$W_OLD"
printf 'myworld.mcworld\n' >"$MC_GEN_FILE"
assert_true "a seed marker (no timestamp) is a valid marker: newer archive restored" restore_world
assert_true "and the newer archive is restored" same_level "$W_NEW"

# Level-prefix collision: level "my" must not accept a marker of level "my-world".
export LEVEL_NAME=my
load_config
reset
make_backup "$MC_BACKUPS" my-20261126T110000Z.mcworld "$W_NEW"
mkdir -p "$WORLD_DIR"
cp -R "$W_OLD"/. "$WORLD_DIR"/
printf 'my-world-20200101T000000Z.mcworld\n' >"$MC_GEN_FILE"
assert_true "level 'my' ignores a marker of level 'my-world'" restore_world
assert_true "and keeps its local world" same_level "$W_OLD"
printf 'my-20200101T000000Z.mcworld\n' >"$MC_GEN_FILE"
assert_true "level 'my' with its own marker restores the newer archive" restore_world
assert_true "the newer archive is restored" same_level "$W_NEW"
export LEVEL_NAME=myworld
load_config

# verify_archive fails safe when listing the entry modes fails or times out.
reset
perl "$MC_ZIP" "$SB/good.zip" "$W_NEW"
assert_true "control: a good archive verifies" verify_archive "$SB/good.zip"
# shellcheck disable=SC2329
timeout() {
  if [[ ${2:-} == unzip && ${3:-} == -Z ]]; then return "${UNZIP_Z_RC:-1}"; fi
  command timeout "$@"
}
UNZIP_Z_RC=1
assert_false "unzip -Z failing makes verification fail" verify_archive "$SB/good.zip"
assert_eq "with a clear reason" "cannot read archive entry modes" "$VERIFY_ERR"
UNZIP_Z_RC=124
assert_false "unzip -Z timing out makes verification fail" verify_archive "$SB/good.zip"
unset -f timeout
t_finish
