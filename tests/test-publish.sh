#!/usr/bin/env bash
# shellcheck disable=SC2034,SC2016,SC2329
# Publishing a backup (every failing step cleans up and reports), atomic JSON files that never
# follow a planted link, status freshness around long operations, and prompt shutdown aborts.
set -u
# shellcheck source=/dev/null
source "$(dirname "$0")/lib.sh"
t_sandbox

WORLD=$SB/src-world
make_world "$WORLD"
STAMP=$(command date -u +%Y%m%dT%H%M%SZ)
NAME=myworld-$STAMP.mcworld
# Fixed timestamp for archive names, so the failure injection knows the temporary names.
date() {
  if [[ ${1:-} == -u && ${2:-} == +%Y%m%dT%H%M%SZ ]]; then printf '%s\n' "$STAMP"; else command date "$@"; fi
}
# mv that fails on demand: MV_FAIL=archive (the archive rename) or sidecar (the checksum rename).
mv() {
  case ${MV_FAIL:-} in
    archive) [[ ${!#} == *.mcworld ]] && return 1 ;;
    sidecar) [[ ${!#} == *.sha256 ]] && return 1 ;;
  esac
  command mv "$@"
}
leftovers() { find "$MC_BACKUPS" -mindepth 1 -maxdepth 1 \( -name '.*' -o -name '*.part' \) | wc -l; }
fresh() {
  rm -rf "$MC_BACKUPS" "$MC_TMP" "$MC_GEN_FILE"
  mkdir -p "$MC_BACKUPS" "$MC_TMP"
  MV_FAIL=""
  LAST_BACKUP_OK=true
  LAST_BACKUP_ISO=""
}

# --- write_json_atomic -------------------------------------------------------------------
OUT=$SB/out
mkdir -p "$OUT"
printf 'keep\n' >"$SB/victim"
ln -s "$SB/victim" "$OUT/.status.json.$$.tmp"
printf '{"a":1}\n' | write_json_atomic "$OUT/status.json"
assert_eq "a planted link at the old temp name is not followed" keep "$(cat "$SB/victim")"
assert_eq "the target holds the new content" '{"a":1}' "$(cat "$OUT/status.json")"
assert_eq "the target is mode 644" 644 "$(stat -c %a "$OUT/status.json")"
ln -s "$SB/victim" "$OUT/link.json"
printf '{"b":2}\n' | write_json_atomic "$OUT/link.json"
assert_eq "a link at the target is replaced, not followed" keep "$(cat "$SB/victim")"
assert_false "and the target is now a regular file" test -L "$OUT/link.json"
assert_eq "no temp files are left behind" "" "$(find "$OUT" -name '.status.json.*' ! -type l -o -name '.link.json.*' ! -type l)"
assert_false "an unwritable directory fails" bash -c "source '$REPO/scripts/mc-supervisor.sh'; echo x | write_json_atomic '$SB/nonexistent/x.json'"

# --- publish_backup failure branches -----------------------------------------------------
fresh
assert_true "control: a clean publish succeeds" publish_backup "$WORLD"
assert_true "archive exists" test -f "$MC_BACKUPS/$NAME"
assert_true "sidecar exists" test -f "$MC_BACKUPS/$NAME.sha256"
assert_eq "no temporary files" 0 "$(leftovers)"
assert_eq "the generation marker names the archive" "$NAME" "$(cat "$MC_GEN_FILE")"

fresh
MV_FAIL=archive
assert_false "archive rename failure is reported" publish_backup "$WORLD"
assert_eq "archive rename failure leaves nothing behind" 0 "$(find "$MC_BACKUPS" -mindepth 1 | wc -l)"
assert_false "and writes no generation marker" test -e "$MC_GEN_FILE"

fresh
mkdir "$MC_BACKUPS/.$NAME.sha256.part"
assert_false "checksum write failure is reported" publish_backup "$WORLD"
assert_false "the archive is removed again" test -e "$MC_BACKUPS/$NAME"
assert_false "the archive part is gone" test -e "$MC_BACKUPS/.$NAME.part"
assert_false "no generation marker" test -e "$MC_GEN_FILE"
rmdir "$MC_BACKUPS/.$NAME.sha256.part"

fresh
MV_FAIL=sidecar
assert_false "checksum rename failure is reported" publish_backup "$WORLD"
assert_eq "checksum rename failure leaves nothing behind" 0 "$(find "$MC_BACKUPS" -mindepth 1 | wc -l)"
assert_false "no generation marker" test -e "$MC_GEN_FILE"

# --- a failed publish marks the backup failed and never prunes ----------------------------
old() { printf 'myworld-%s.mcworld' "$(command date -u -d "@$(($(command date -u +%s) - $1))" +%Y%m%dT%H%M%SZ)"; }
seed_old() {
  local h n
  OLDS=()
  for h in 2 3 4 5; do
    n=$(old $((h * 3600)))
    OLDS+=("$n")
    : >"$MC_BACKUPS/$n"
    : >"$MC_BACKUPS/$n.sha256"
  done
}
mkdir -p "$WORLD_DIR"
cp -R "$WORLD"/. "$WORLD_DIR"/
fresh
seed_old
take_cold_backup
assert_true "control: a successful backup prunes the surplus" test ! -e "$MC_BACKUPS/${OLDS[1]}"
assert_eq "control: last_backup_ok stays true" true "$LAST_BACKUP_OK"
fresh
seed_old
MV_FAIL=archive
take_cold_backup
assert_eq "failed publish: last_backup_ok is false" false "$LAST_BACKUP_OK"
assert_eq "failed publish: nothing was pruned" 4 "$(find "$MC_BACKUPS" -name '*.mcworld' | wc -l)"
write_status
assert_true "status.json reports last_backup_ok false" jq -e '.last_backup_ok == false and .last_backup == null' "$STATUS_FILE"

fresh
hot_snapshot() { cp -R "$WORLD_DIR"/. "$1"/; }
resume_if_held() { :; }
MV_FAIL=archive
jq -n '{id:"hb1",action:"backup_now",arg:null,requested_by:"player",ts:"2026-11-26T20:00:00Z"}' >"$REQUESTS_DIR/hb1.json"
handle_request "$REQUESTS_DIR/hb1.json"
assert_eq "the request result says ok false" false "$(jq -r .ok "$RESULTS_DIR/hb1.json")"
assert_true "and names the failure" jq -e '.message | startswith("backup failed")' "$RESULTS_DIR/hb1.json"
assert_true "status.json was refreshed with the failure" jq -e '.last_backup_ok == false' "$STATUS_FILE"
assert_eq "no .part files remain" 0 "$(leftovers)"
MV_FAIL=""

# --- the status file is refreshed around long operations -----------------------------------
(
  WS=0
  write_status() { WS=$((WS + 1)); }
  fresh
  take_hot_backup
  [[ $WS -ge 2 ]] && echo ok >"$SB/ws-hot"
  WS=0
  console_exec() {
    CONSOLE_REPLY="done"
    return 0
  }
  jq -n '{id:"sa",action:"set_time",arg:"day",requested_by:"player",ts:"t"}' >"$REQUESTS_DIR/sa.json"
  jq -n '{id:"sb",action:"set_time",arg:"night",requested_by:"player",ts:"t"}' >"$REQUESTS_DIR/sb.json"
  process_requests
  [[ $WS -ge 2 ]] && echo ok >"$SB/ws-req"
)
assert_true "take_hot_backup writes the status at its start and end" test -f "$SB/ws-hot"
assert_true "process_requests writes the status between requests" test -f "$SB/ws-req"

# --- shutdown aborts a hold promptly -------------------------------------------------------
(
  unset -f hot_snapshot resume_if_held
  # shellcheck source=/dev/null
  source "$REPO/scripts/mc-supervisor.sh"
  set +eu
  load_config
  log() { :; }
  warn() { :; }
  MC_QUERY_TICK=1
  MC_HOLD_TIMEOUT=60
  send_console() {
    [[ $1 == "save query" ]] && SHUTDOWN_REQ=1
    return 0
  }
  start=$SECONDS
  hot_snapshot "$SB/snap"
  rc=$?
  echo "$rc $((SECONDS - start))" >"$SB/abort"
)
read -r abort_rc abort_secs <"$SB/abort"
assert_eq "an abandoned hold returns failure" 1 "$abort_rc"
assert_true "and does so within a tick, not after the whole query round" test "$abort_secs" -le 3

(
  unset -f hot_snapshot resume_if_held
  # shellcheck source=/dev/null
  source "$REPO/scripts/mc-supervisor.sh"
  set +eu
  load_config
  log() { :; }
  warn() { :; }
  mkdir -p "$MC_TMP"
  hot_snapshot() {
    SHUTDOWN_REQ=1
    return 1
  }
  resume_if_held() { :; }
  LAST_BACKUP_OK=true
  take_hot_backup
  echo "$? $LAST_BACKUP_OK" >"$SB/abort2"
)
assert_eq "a hot backup abandoned for shutdown is not recorded as a failure" "1 true" "$(cat "$SB/abort2")"
t_finish
