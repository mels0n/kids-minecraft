#!/usr/bin/env bash
# shellcheck disable=SC2034,SC2016
# Control spool: strict validation, injection attempts, and the result/delete contract.
set -u
# shellcheck source=/dev/null
source "$(dirname "$0")/lib.sh"
t_sandbox

SENT=$SB/sent.log
: >"$SENT"
# Stand-in console: records what would reach the server.
console_exec() {
  printf '%s\n' "$1" >>"$SENT"
  CONSOLE_REPLY="done"
  return 0
}
take_hot_backup() {
  BACKUP_MSG="fake.mcworld"
  printf 'BACKUP\n' >>"$SENT"
}

# mkreq <id> <action> <arg-or-NULL>: writes requests/<id>.json
mkreq() {
  local id=$1 action=$2 arg=$3
  if [[ $arg == NULL ]]; then
    jq -n --arg id "$id" --arg a "$action" '{id:$id,action:$a,arg:null,requested_by:"player",ts:"2026-11-26T20:00:00Z"}' >"$REQUESTS_DIR/$id.json"
  else
    jq -n --arg id "$id" --arg a "$action" --arg arg "$arg" '{id:$id,action:$a,arg:$arg,requested_by:"player",ts:"2026-11-26T20:00:00Z"}' >"$REQUESTS_DIR/$id.json"
  fi
}
run_one() { # id action arg -> result ok value
  mkreq "$1" "$2" "$3"
  handle_request "$REQUESTS_DIR/$1.json"
  jq -r '.ok' "$RESULTS_DIR/$1.json"
}
sent_count() { grep -c . "$SENT"; }

n=0
for tag in "Steve" "Alex 99" "A" "1234567890123456" "Two  Spaces"; do
  n=$((n + 1))
  assert_eq "allowlist_add accepts [$tag]" true "$(run_one "g$n" allowlist_add "$tag")"
done
assert_eq "command is quoted and exact" 'allowlist add "Steve"' "$(head -n1 "$SENT")"
assert_eq "remove builds its command" 'allowlist remove "Steve"' "$(
  run_one r1 allowlist_remove "Steve" >/dev/null
  tail -n1 "$SENT"
)"

before=$(sent_count)
bad=("" "12345678901234567" 'a"; op x' 'Bob"' 'x; stop' 'Bob
op x' $'Bob\n' $'Bob\r' "Bob/../x" "caf$(printf '\303\251')" "   " 'Bob$(id)' 'Bob`id`' '"' "Bob;" "Bob|x" "a\\b" '../etc')
i=0
for tag in "${bad[@]}"; do
  i=$((i + 1))
  assert_eq "allowlist_add rejects bad gamertag #$i" false "$(run_one "b$i" allowlist_add "$tag")"
done
assert_eq "no bad request reached the console" "$before" "$(sent_count)"

assert_eq "request file is deleted after handling" 0 "$(find "$REQUESTS_DIR" -name '*.json' | wc -l)"
assert_eq "result carries the request id" b1 "$(jq -r '.id' "$RESULTS_DIR/b1.json")"
assert_true "result has a message and a ts" jq -e '(.message|type)=="string" and (.ts|type)=="string"' "$RESULTS_DIR/b1.json"

# time and weather
for v in day noon night midnight; do assert_eq "set_time $v" true "$(run_one "t$v" set_time "$v")"; done
assert_eq "time command" 'time set midnight' "$(tail -n1 "$SENT")"
for v in clear rain thunder; do assert_eq "set_weather $v" true "$(run_one "w$v" set_weather "$v")"; done
assert_eq "weather command" 'weather thunder' "$(tail -n1 "$SENT")"
before=$(sent_count)
for v in "Noon" "6000" "day; stop" "" "dusk"; do
  assert_eq "set_time rejects [$v]" false "$(run_one "tb$RANDOM" set_time "$v")"
done
for v in "Rain" "storm" "clear; op x" ""; do
  assert_eq "set_weather rejects [$v]" false "$(run_one "wb$RANDOM" set_weather "$v")"
done
assert_eq "set_time with null arg rejected" false "$(run_one tn set_time NULL)"
assert_eq "bad time/weather never reached the console" "$before" "$(sent_count)"

# set_spawn_here needs an online player
assert_eq "spawn for an offline player is rejected" false "$(run_one s1 set_spawn_here "Steve")"
: >"$ONLINE_DIR/Steve"
assert_eq "spawn for an online player" true "$(run_one s2 set_spawn_here "steve")"
assert_eq "spawn command" 'execute as "steve" at @s run setworldspawn ~ ~ ~' "$(tail -n1 "$SENT")"
assert_eq "spawn injection is rejected" false "$(run_one s3 set_spawn_here 'Steve" at @s run op x')"

# argument shape of arg-less actions
assert_eq "backup_now accepted" true "$(run_one k1 backup_now NULL)"
assert_eq "backup_now ran the backup" BACKUP "$(tail -n1 "$SENT")"
assert_eq "backup_now with an arg rejected" false "$(run_one k2 backup_now "x")"
assert_eq "unknown action rejected" false "$(run_one u1 format_disk NULL)"
assert_eq "unknown action does not run a shell" false "$(run_one u2 'allowlist_add; rm' "Bob")"

# structural validation
struct_before=$(sent_count)
printf '{"id":"m1","action":"set_time","arg":"day","requested_by":"x"}' >"$REQUESTS_DIR/m1.json"
handle_request "$REQUESTS_DIR/m1.json"
assert_eq "missing ts rejected" false "$(jq -r .ok "$RESULTS_DIR/m1.json")"
printf '{"id":"m2","action":"set_time","arg":5,"requested_by":"x","ts":"t"}' >"$REQUESTS_DIR/m2.json"
handle_request "$REQUESTS_DIR/m2.json"
assert_eq "numeric arg rejected" false "$(jq -r .ok "$RESULTS_DIR/m2.json")"
printf 'not json' >"$REQUESTS_DIR/m3.json"
handle_request "$REQUESTS_DIR/m3.json"
assert_eq "garbage rejected with a result" false "$(jq -r .ok "$RESULTS_DIR/m3.json")"
printf '{"id":"other","action":"set_time","arg":"day","requested_by":"x","ts":"t"}' >"$REQUESTS_DIR/m4.json"
handle_request "$REQUESTS_DIR/m4.json"
assert_eq "id differing from the file name rejected" false "$(jq -r .ok "$RESULTS_DIR/m4.json")"
printf '{"id":"m5","action":"allowlist_add","arg":"Bob\\u0000x","requested_by":"x","ts":"t"}' >"$REQUESTS_DIR/m5.json"
handle_request "$REQUESTS_DIR/m5.json"
assert_eq "NUL byte in arg rejected" false "$(jq -r .ok "$RESULTS_DIR/m5.json")"
printf '{"id":"m6","action":"allowlist_add","arg":"Bob\\n","requested_by":"x","ts":"t"}' >"$REQUESTS_DIR/m6.json"
handle_request "$REQUESTS_DIR/m6.json"
assert_eq "trailing newline in arg rejected" false "$(jq -r .ok "$RESULTS_DIR/m6.json")"
head -c 5000 /dev/zero | tr '\0' 'a' >"$REQUESTS_DIR/m7.json"
handle_request "$REQUESTS_DIR/m7.json"
assert_eq "oversized request rejected" false "$(jq -r .ok "$RESULTS_DIR/m7.json")"
assert_eq "none of the structural failures reached the console" "$struct_before" "$(sent_count)"

# already answered requests are not run twice
mkreq t1 set_time day
handle_request "$REQUESTS_DIR/t1.json"
once=$(sent_count)
mkreq t1 set_time night
handle_request "$REQUESTS_DIR/t1.json"
assert_eq "a request id is executed once" "$once" "$(sent_count)"

# restart sets the shutdown flag and answers first
SHUTDOWN_REQ=0
mkreq rs restart NULL
handle_request "$REQUESTS_DIR/rs.json"
assert_eq "restart accepted" true "$(jq -r .ok "$RESULTS_DIR/rs.json")"
assert_eq "restart requests a shutdown" 1 "$SHUTDOWN_REQ"
assert_eq "restart reason" restart "$SHUTDOWN_REASON"

# requested_by and ts shape, and a single JSON document per file
printf '{"id":"v1","action":"set_time","arg":"day","requested_by":"a b","ts":"t"}' >"$REQUESTS_DIR/v1.json"
handle_request "$REQUESTS_DIR/v1.json"
assert_eq "requested_by with a space rejected" false "$(jq -r .ok "$RESULTS_DIR/v1.json")"
printf '{"id":"v2","action":"set_time","arg":"day","requested_by":"%s","ts":"t"}' "$(head -c 65 /dev/zero | tr '\0' a)" >"$REQUESTS_DIR/v2.json"
handle_request "$REQUESTS_DIR/v2.json"
assert_eq "requested_by of 65 characters rejected" false "$(jq -r .ok "$RESULTS_DIR/v2.json")"
printf '{"id":"v3","action":"set_time","arg":"day","requested_by":"","ts":"t"}' >"$REQUESTS_DIR/v3.json"
handle_request "$REQUESTS_DIR/v3.json"
assert_eq "empty requested_by rejected" false "$(jq -r .ok "$RESULTS_DIR/v3.json")"
printf '{"id":"v4","action":"set_time","arg":"day","requested_by":"a.b_c-9","ts":5}' >"$REQUESTS_DIR/v4.json"
handle_request "$REQUESTS_DIR/v4.json"
assert_eq "numeric ts rejected" false "$(jq -r .ok "$RESULTS_DIR/v4.json")"
printf '{"id":"v5","action":"set_time","arg":"day","requested_by":"a.b_c-9","ts":"t"}' >"$REQUESTS_DIR/v5.json"
handle_request "$REQUESTS_DIR/v5.json"
assert_eq "a well-formed requested_by is accepted" true "$(jq -r .ok "$RESULTS_DIR/v5.json")"
before=$(sent_count)
printf '{"id":"d1","action":"set_time","arg":"day","requested_by":"x","ts":"t"}\n{"id":"d1","action":"set_time","arg":"night","requested_by":"x","ts":"t"}\n' >"$REQUESTS_DIR/d1.json"
handle_request "$REQUESTS_DIR/d1.json"
assert_eq "two JSON documents in one file rejected" false "$(jq -r .ok "$RESULTS_DIR/d1.json")"
assert_eq "and nothing reached the console" "$before" "$(sent_count)"
printf '[{"id":"d2"}]' >"$REQUESTS_DIR/d2.json"
handle_request "$REQUESTS_DIR/d2.json"
assert_eq "a JSON array is rejected" false "$(jq -r .ok "$RESULTS_DIR/d2.json")"

# the action is sanitized and capped in the rejection log
WARNLOG=$SB/warn.log
: >"$WARNLOG"
warn() { printf '%s\n' "$*" >>"$WARNLOG"; }
long=$(head -c 300 /dev/zero | tr '\0' a)
jq -n --arg a "$long" '{id:"l1",action:$a,arg:null,requested_by:"x",ts:"t"}' >"$REQUESTS_DIR/l1.json"
handle_request "$REQUESTS_DIR/l1.json"
assert_true "the rejection was logged" grep -q 'l1' "$WARNLOG"
assert_false "an over-long action is cut in the log" grep -Eq 'a{65}' "$WARNLOG"
t_finish
