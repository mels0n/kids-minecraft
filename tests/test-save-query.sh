#!/usr/bin/env bash
# parse_save_query against output captured from a real 1.26.66.1 server and failure shapes.
set -u
# shellcheck source=/dev/null
source "$(dirname "$0")/lib.sh"
t_sandbox

real='[2026-11-27 04:10:53:540 INFO] Saving...
[2026-11-27 04:10:55:894 INFO] Data saved. Files are now ready to be copied.
myworld/db/MANIFEST-000002:50, myworld/db/000003.log:156, myworld/db/CURRENT:16, myworld/level.dat:3038, myworld/level.dat_old:3038, myworld/levelname.txt:12'
out=$(parse_save_query <<<"$real")
assert_eq "real output: six files" 6 "$(grep -c . <<<"$out")"
assert_eq "real output: first entry" $'myworld/db/MANIFEST-000002\t50' "$(head -n1 <<<"$out")"
assert_eq "real output: last entry" $'myworld/levelname.txt\t12' "$(tail -n1 <<<"$out")"

pending='[2026-11-27 04:10:53:540 INFO] Saving...
[2026-11-27 04:10:54:000 INFO] A previous save has not been completed.'
assert_false "pending output is not a result" parse_save_query <<<"$pending"
assert_false "marker without a list yet" parse_save_query <<<'[x INFO] Data saved. Files are now ready to be copied.'
assert_false "empty input" parse_save_query <<<""
assert_false "garbage list line" parse_save_query <<<$'Data saved. Files are now ready to be copied.\nnot a file list'
assert_false "entry without length" parse_save_query <<<$'Data saved. Files are now ready to be copied.\nmyworld/db/CURRENT'

prefixed=$'[2026-11-27 04:10:55:894 INFO] Data saved. Files are now ready to be copied.\r\n[2026-11-27 04:10:55:900 INFO] myworld/db/CURRENT:16, myworld/level.dat:3038\r'
out=$(parse_save_query <<<"$prefixed")
assert_eq "log-prefixed list with CRLF" 2 "$(grep -c . <<<"$out")"

assert_true "path in the world is safe" safe_world_path "myworld/db/CURRENT"
assert_false "other world rejected" safe_world_path "other/db/CURRENT"
assert_false "traversal rejected" safe_world_path "myworld/../../etc/passwd"
assert_false "absolute rejected" safe_world_path "/etc/passwd"
assert_false "trailing dotdot rejected" safe_world_path "myworld/db/.."
t_finish
