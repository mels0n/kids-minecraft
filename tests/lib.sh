#!/usr/bin/env bash
# Minimal test harness shared by the test files. Source it, do not execute it.
# shellcheck disable=SC2034
REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
T_PASS=0
T_FAIL=0

t_ok() { T_PASS=$((T_PASS + 1)); printf '  ok   %s\n' "$1"; }
t_bad() {
  T_FAIL=$((T_FAIL + 1))
  printf '  FAIL %s\n' "$1"
  [[ -z ${2:-} ]] || printf '       %s\n' "$2"
}

assert_eq() { # name expected actual
  if [[ $2 == "$3" ]]; then t_ok "$1"; else t_bad "$1" "expected [$2] got [$3]"; fi
}
assert_true() { # name cmd...
  local n=$1
  shift
  if "$@" >/dev/null 2>&1; then t_ok "$n"; else t_bad "$n" "command failed: $*"; fi
}
assert_false() { # name cmd...
  local n=$1
  shift
  if "$@" >/dev/null 2>&1; then t_bad "$n" "command unexpectedly succeeded: $*"; else t_ok "$n"; fi
}

t_finish() {
  printf '%s: %d passed, %d failed\n' "$(basename "$0")" "$T_PASS" "$T_FAIL"
  [[ $T_FAIL -eq 0 ]]
}

t_cleanup() { [[ -n ${SB:-} ]] && rm -rf "$SB"; }

# Fresh sandbox with the supervisor's functions loaded and paths pointed into it.
t_sandbox() {
  SB=$(mktemp -d)
  trap 't_cleanup' EXIT
  export LEVEL_NAME=myworld MC_DATA=$SB/data MC_BACKUPS=$SB/backups MC_CONTROL=$SB/control
  export MC_ZIP=$REPO/scripts/mc-zip.pl MC_UID=1000 MC_GID=1000
  mkdir -p "$MC_DATA" "$MC_BACKUPS" "$MC_CONTROL"
  # shellcheck source=/dev/null
  source "$REPO/scripts/mc-supervisor.sh"
  set +eu
  set +o pipefail
  load_config
  mkdir -p "$ONLINE_DIR" "$MC_TMP" "$REQUESTS_DIR" "$RESULTS_DIR"
  : >"$CONSOLE_LOG"
  # shellcheck disable=SC2329
  log() { :; }
  # shellcheck disable=SC2329
  warn() { :; }
}

# make_world <dir>: a minimal Bedrock world tree.
make_world() {
  mkdir -p "$1/db"
  printf 'MANIFEST-000002\n' >"$1/db/CURRENT"
  head -c 50 /dev/urandom >"$1/db/MANIFEST-000002"
  head -c 3000 /dev/urandom >"$1/db/000003.log"
  head -c 3038 /dev/urandom >"$1/level.dat"
  printf 'myworld' >"$1/levelname.txt"
}

# make_backup <dir> <name> <world-dir>: archive plus matching .sha256.
make_backup() {
  perl "$MC_ZIP" "$1/$2" "$3" || return 1
  (cd "$1" && sha256sum "$2" >"$2.sha256")
}

# Collapse a shell command block to one line, dropping line-continuation backslashes, so a
# command quoted in a comment can be compared with the executable script.
norm() { sed -E 's/\\$//' | tr -s ' \n' ' ' | sed -E 's/ +$//'; }
