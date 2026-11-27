#!/usr/bin/env bash
# Run every test file. Needs bash 5, coreutils, unzip, gzip, perl, jq and util-linux
# (all present in the server image), and must not run as root.
#
# Local, no live services:
#   docker run --rm --user 1000:1000 -v "<repo>:/repo:ro" --entrypoint bash \
#     itzg/minecraft-bedrock-server:latest /repo/tests/run.sh
set -u
if [[ $EUID -eq 0 ]]; then
  echo "run the tests as a non-root user" >&2
  exit 2
fi
here=$(cd "$(dirname "$0")" && pwd)
fail=0
for t in "$here"/test-*.sh; do
  printf '== %s\n' "$(basename "$t")"
  bash "$t" || fail=1
done
exit "$fail"
