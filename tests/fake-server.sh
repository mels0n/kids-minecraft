#!/usr/bin/env bash
# Stand-in for the image's entrypoint, used only by the integration test. It speaks the
# same console dialect as the real server (captured from 1.26.66.1) and records every
# line it receives in $FAKE_INPUT_LOG. Test hooks: "__join NAME" and "__leave NAME".
# FAKE_QUERY_DELAY=<seconds> delays each save query reply; FAKE_IGNORE_STOP=1 ignores stop.
set -u
level=${LEVEL_NAME:?}
stamp() { printf '[2026-11-27 04:09:18:000 %s] ' "$1"; }

mkdir -p "$MC_DATA/worlds/$level/db"
if [[ ! -f $MC_DATA/worlds/$level/level.dat ]]; then
  printf 'MANIFEST-000002\n' >"$MC_DATA/worlds/$level/db/CURRENT"
  head -c 3000 /dev/urandom >"$MC_DATA/worlds/$level/level.dat"
fi

echo "$(stamp INFO)Starting Server"
echo "$(stamp INFO)Version: 1.26.66.1"
sleep 0.5
echo "$(stamp INFO)Server started."

while IFS= read -r line; do
  printf '%s\n' "$line" >>"$FAKE_INPUT_LOG"
  case $line in
    "save hold") echo "$(stamp INFO)Saving..." ;;
    "save query")
      [[ -z ${FAKE_QUERY_DELAY:-} ]] || sleep "$FAKE_QUERY_DELAY"
      echo "$(stamp INFO)Data saved. Files are now ready to be copied."
      (cd "$MC_DATA/worlds" && find "$level" -type f -printf '%p:%s\n' | paste -sd, | sed 's/,/, /g')
      ;;
    "save resume") echo "$(stamp INFO)Changes to the world are resumed." ;;
    "stop")
      [[ -z ${FAKE_IGNORE_STOP:-} ]] || continue
      echo "$(stamp INFO)Stopping server..."
      echo "$(stamp INFO)Quit correctly"
      exit 0
      ;;
    "__join "*)
      echo "$(stamp INFO)Player connected: ${line#__join }, xuid: 2535400000000000"
      echo "$(stamp INFO)Player Spawned: ${line#__join } xuid: 2535400000000000, pfid: abc"
      ;;
    "__leave "*) echo "$(stamp INFO)Player disconnected: ${line#__leave }, xuid: 2535400000000000, pfid: abc" ;;
    "allowlist add "*) echo "$(stamp INFO)Added ${line#allowlist add } to the allowlist" ;;
    "allowlist remove "*) echo "$(stamp INFO)Removed ${line#allowlist remove } from the allowlist" ;;
    "execute as "*) echo "$(stamp ERROR)No targets matched selector" ;;
    "time set "*) echo "$(stamp INFO)Set the time of 'minecraft:overworld' to 6000" ;;
    "weather "*) echo "$(stamp INFO)Changing to clear weather" ;;
    *) echo "$(stamp ERROR)Unknown command" ;;
  esac
done
