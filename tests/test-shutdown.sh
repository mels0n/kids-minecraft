#!/usr/bin/env bash
# The real supervisor against the fake server, around shutdown: a hold in progress is resumed
# before the stop is sent, and a server that ignores the stop is killed without a cold backup.
# That the hold is abandoned promptly on SIGTERM is proven by test-publish.sh, not here: the
# queued save queries make this test pass with or without the prompt abort.
set -u
# shellcheck source=/dev/null
source "$(dirname "$0")/lib.sh"
SB=$(mktemp -d)
trap 't_cleanup' EXIT

export LEVEL_NAME=myworld MC_DATA=$SB/data MC_BACKUPS=$SB/backups MC_CONTROL=$SB/control
export MC_ZIP=$REPO/scripts/mc-zip.pl MC_ENTRY=$REPO/tests/fake-server.sh FAKE_INPUT_LOG=$SB/server-input.log
export MC_POLL_INTERVAL=0.2 MC_QUERY_TICK=0.2 MC_STATUS_INTERVAL=1 MC_CMD_WAIT_TICKS=8
export MC_BACKUP_INTERVAL=3600 MC_HOLD_TIMEOUT=30
SUP=$REPO/scripts/mc-supervisor.sh

wait_for() { # seconds cmd...
  local n=$1 i
  shift
  for ((i = 0; i < n * 10; i++)); do
    "$@" >/dev/null 2>&1 && return 0
    sleep 0.1
  done
  return 1
}
fresh() {
  rm -rf "$SB/data" "$SB/backups" "$SB/control"
  mkdir -p "$MC_DATA/worlds/myworld/db" "$MC_BACKUPS" "$MC_CONTROL"
  printf 'MANIFEST-000002\n' >"$MC_DATA/worlds/myworld/db/CURRENT"
  head -c 3000 /dev/urandom >"$MC_DATA/worlds/myworld/level.dat"
  : >"$FAKE_INPUT_LOG"
}
count_archives() { find "$MC_BACKUPS" -maxdepth 1 -name '*.mcworld' | wc -l; }
line_of() { grep -n -m1 -x -- "$1" "$FAKE_INPUT_LOG" | cut -d: -f1; }

# A hold is in progress (the server is slow to answer save query) when SIGTERM arrives.
fresh
export MC_STOP_TIMEOUT=60 FAKE_QUERY_DELAY=3
unset FAKE_IGNORE_STOP
bash "$SUP" >"$SB/sup1.log" 2>&1 &
PID=$!
assert_true "server ready" wait_for 20 test -f "$MC_DATA/.mc-supervisor/ready"
printf '{"id":"hb","action":"backup_now","arg":null,"requested_by":"player","ts":"2026-11-26T20:00:00Z"}' >"$MC_CONTROL/requests/.hb.tmp"
mv "$MC_CONTROL/requests/.hb.tmp" "$MC_CONTROL/requests/hb.json"
assert_true "the hold started" wait_for 20 grep -qx 'save hold' "$FAKE_INPUT_LOG"
kill -TERM "$PID"
assert_true "supervisor exits" wait_for 120 bash -c "! kill -0 $PID"
wait "$PID"
assert_eq "clean exit" 0 "$?"
hold=$(line_of 'save hold')
resume=$(line_of 'save resume')
stop=$(line_of 'stop')
assert_true "the hold was resumed" test -n "$resume"
assert_true "the stop was sent" test -n "$stop"
assert_true "save resume reached the server before stop" test "${resume:-999}" -lt "${stop:-0}"
assert_true "hold came first" test "${hold:-999}" -lt "${resume:-0}"

# A server that ignores stop is killed after MC_STOP_TIMEOUT: no cold backup, non-zero exit.
fresh
export MC_STOP_TIMEOUT=1 FAKE_IGNORE_STOP=1
unset FAKE_QUERY_DELAY
bash "$SUP" >"$SB/sup2.log" 2>&1 &
PID=$!
assert_true "server ready (ignoring stop)" wait_for 20 test -f "$MC_DATA/.mc-supervisor/ready"
n0=$(count_archives)
kill -TERM "$PID"
assert_true "supervisor exits after killing the server" wait_for 60 bash -c "! kill -0 $PID"
wait "$PID"
rc=$?
assert_true "exit status is non-zero" test "$rc" -ne 0
assert_eq "no cold backup after a forced kill" "$n0" "$(count_archives)"
assert_true "the kill is logged" grep -q 'killing it' "$SB/sup2.log"
t_finish
