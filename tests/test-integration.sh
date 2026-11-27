#!/usr/bin/env bash
# End to end: the real supervisor process drives a fake server through restore, status,
# control requests, hot backups, SIGTERM and restart. No network, no live services.
set -u
# shellcheck source=/dev/null
source "$(dirname "$0")/lib.sh"
SB=$(mktemp -d)
trap 't_cleanup' EXIT

export LEVEL_NAME=myworld MC_DATA=$SB/data MC_BACKUPS=$SB/backups MC_CONTROL=$SB/control
export MC_ZIP=$REPO/scripts/mc-zip.pl MC_ENTRY=$REPO/tests/fake-server.sh FAKE_INPUT_LOG=$SB/server-input.log
export MC_POLL_INTERVAL=0.2 MC_QUERY_TICK=0.1 MC_STATUS_INTERVAL=1 MC_CMD_WAIT_TICKS=8 MC_STOP_TIMEOUT=10
export MC_BACKUP_INTERVAL=3600
mkdir -p "$MC_DATA" "$MC_BACKUPS/seed" "$MC_CONTROL"
: >"$FAKE_INPUT_LOG"

W=$SB/seedworld
mkdir -p "$W/db"
printf 'MANIFEST-000002\n' >"$W/db/CURRENT"
head -c 4000 /dev/urandom >"$W/db/000003.log"
head -c 3038 /dev/urandom >"$W/level.dat"
perl "$MC_ZIP" "$MC_BACKUPS/seed/myworld.mcworld" "$W"
printf '[{"ignoresPlayerLimit":false,"name":"Steve"},{"ignoresPlayerLimit":false,"name":"Alex"}]\n' >"$MC_DATA/allowlist.json"

SUP=$REPO/scripts/mc-supervisor.sh
FIFO=$MC_DATA/.mc-supervisor/console.in

wait_for() { # seconds cmd...
  local n=$1 i
  shift
  for ((i = 0; i < n * 10; i++)); do
    "$@" >/dev/null 2>&1 && return 0
    sleep 0.1
  done
  return 1
}
count_backups() { find "$MC_BACKUPS" -maxdepth 1 -name '*.mcworld' | wc -l; }
status_has() { jq -e "$1" "$MC_CONTROL/status.json"; }
result_ok() { [[ -f $MC_CONTROL/results/$1.json ]] && jq -r .ok "$MC_CONTROL/results/$1.json"; }
submit() { # id action arg-json
  jq -n --arg id "$1" --arg a "$2" --argjson arg "$3" '{id:$id,action:$a,arg:$arg,requested_by:"player",ts:"2026-11-26T20:00:00Z"}' >"$MC_CONTROL/requests/.$1.tmp"
  mv "$MC_CONTROL/requests/.$1.tmp" "$MC_CONTROL/requests/$1.json"
}
answered() { [[ -f $MC_CONTROL/results/$1.json ]]; }

bash "$SUP" >"$SB/supervisor.log" 2>&1 &
SUP_PID=$!

assert_true "status.json appears" wait_for 20 test -f "$MC_CONTROL/status.json"
assert_true "world restored from the seed" test -f "$MC_DATA/worlds/myworld/db/CURRENT"
assert_true "server version parsed" wait_for 10 status_has '.server_version == "1.26.66.1"'
assert_true "allowlist names published" status_has '.allowlist == ["Steve","Alex"]'
assert_true "no backup yet" status_has '.last_backup == null'
assert_true "status has the contract keys" status_has 'keys == ["allowlist","last_backup","last_backup_ok","online","server_version","started","updated"]'

# players
printf '__join Steve\n' >"$FIFO"
assert_true "player shows as online" wait_for 10 status_has '.online == ["Steve"]'

# control requests
submit r1 allowlist_add '"Bob"'
assert_true "allowlist_add answered" wait_for 10 answered r1
assert_eq "allowlist_add ok" true "$(result_ok r1)"
assert_true "console received the add" grep -qx 'allowlist add "Bob"' "$FAKE_INPUT_LOG"

before=$(wc -l <"$FAKE_INPUT_LOG")
submit r2 allowlist_add "$(jq -n --arg a 'a"; op x' '$a')"
assert_true "injection answered" wait_for 10 answered r2
assert_eq "injection refused" false "$(result_ok r2)"
sleep 0.5
assert_eq "nothing reached the server for the injection" "$before" "$(wc -l <"$FAKE_INPUT_LOG")"

submit r3 set_spawn_here '"Steve"'
assert_true "set_spawn_here answered" wait_for 10 answered r3
assert_eq "server ERROR reply surfaces as ok=false" false "$(result_ok r3)"
assert_true "spawn command had the exact syntax" grep -qx 'execute as "Steve" at @s run setworldspawn ~ ~ ~' "$FAKE_INPUT_LOG"

submit r4 set_time '"noon"'
assert_true "set_time answered" wait_for 10 answered r4
assert_eq "set_time ok" true "$(result_ok r4)"
assert_false "request file consumed" test -e "$MC_CONTROL/requests/r4.json"

# hot backup on demand
n0=$(count_backups)
submit b1 backup_now null
assert_true "backup_now answered" wait_for 30 answered b1
assert_eq "backup_now ok" true "$(result_ok b1)"
assert_eq "one more archive" $((n0 + 1)) "$(count_backups)"
newest=$(find "$MC_BACKUPS" -maxdepth 1 -name '*.mcworld' | sort | tail -n1)
assert_true "sha256 sidecar verifies" bash -c "cd '$MC_BACKUPS' && sha256sum -c '$(basename "$newest").sha256'"
assert_true "archive holds CURRENT and level.dat" bash -c "unzip -Z1 '$newest' | grep -qx db/CURRENT && unzip -Z1 '$newest' | grep -qx level.dat"
assert_false "no temp files left in backups" bash -c "ls -A '$MC_BACKUPS' | grep -q 'part$'"
assert_true "hold was always resumed" bash -c "[[ \$(grep -c '^save hold' '$FAKE_INPUT_LOG') -eq \$(grep -c '^save resume' '$FAKE_INPUT_LOG') ]]"
assert_true "last_backup is reported" wait_for 10 status_has '.last_backup != null and .last_backup_ok == true'

# last logout triggers a backup
n1=$(count_backups)
sleep 1.1
printf '__leave Steve\n' >"$FIFO"
assert_true "player gone from status" wait_for 10 status_has '.online == []'
assert_true "logout backup written" wait_for 30 bash -c "[[ \$(find '$MC_BACKUPS' -maxdepth 1 -name '*.mcworld' | wc -l) -gt $n1 ]]"

# SIGTERM: stop, cold backup, exit 0
n2=$(find "$MC_BACKUPS" -maxdepth 1 -name '*.mcworld' | sort | tail -n1)
sleep 1.1
kill -TERM "$SUP_PID"
assert_true "supervisor exits after SIGTERM" wait_for 40 bash -c "! kill -0 $SUP_PID"
wait "$SUP_PID"
assert_eq "exit status follows the server (0)" 0 "$?"
assert_true "stop was sent" grep -qx stop "$FAKE_INPUT_LOG"
newest2=$(find "$MC_BACKUPS" -maxdepth 1 -name '*.mcworld' | sort | tail -n1)
assert_true "cold backup written (a newer archive exists)" test "$newest2" != "$n2"
assert_true "retention left at most three archives" test "$(count_backups)" -le 3
assert_true "banner is logged" grep -q '^\[mc-supervisor v[0-9.]*-[0-9]*\]' <(sed 's/^\(\[mc-supervisor v[0-9.]*-[0-9]*\]\).*/\1/' "$SB/supervisor.log")

# restart request: world exists locally now, restart exits 0
: >"$FAKE_INPUT_LOG"
rm -f "$MC_CONTROL/results/"* "$MC_CONTROL/status.json"
bash "$SUP" >"$SB/supervisor2.log" 2>&1 &
SUP2=$!
assert_true "second boot: status.json" wait_for 20 test -f "$MC_CONTROL/status.json"
assert_true "second boot did not restore again" grep -q 'already on local disk' "$SB/supervisor2.log"
assert_true "ready" wait_for 10 grep -q 'Server started' "$SB/supervisor2.log"
sleep 0.5
submit rs restart null
assert_true "restart answered" wait_for 10 answered rs
assert_true "supervisor exits after restart" wait_for 40 bash -c "! kill -0 $SUP2"
wait "$SUP2"
assert_eq "restart exits 0" 0 "$?"

# an unwritable backup directory makes startup refuse cleanly
export MC_BACKUPS=$SB/missing
bash "$SUP" >"$SB/supervisor3.log" 2>&1
assert_eq "unwritable backup dir: non-zero exit" 1 "$?"
t_finish
