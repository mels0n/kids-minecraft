#!/usr/bin/env bash
# The create command quoted in stack/broadcaster.yml equals the one in the executable
# script, and the broadcaster stays off every network and publishes nothing.
set -u
# shellcheck source=/dev/null
source "$(dirname "$0")/lib.sh"


yml_cmd=$(sed -n '/^# docker service create/,/^#   ghcr.io\/mcxboxbroadcast\/standalone:latest/p' "$REPO/stack/broadcaster.yml" | sed -E 's/^# ?//' | norm)
sh_cmd=$(sed -n '/^docker service create/,/^  ghcr.io\/mcxboxbroadcast\/standalone:latest/p' "$REPO/stack/broadcaster-service-create.sh" | norm)
assert_true "yml header holds a command" test -n "$yml_cmd"
assert_eq "header command equals the script command" "$sh_cmd" "$yml_cmd"

assert_false "no network option in the create command" grep -q -- '--network' "$REPO/stack/broadcaster-service-create.sh"
assert_false "no networks in the yml" grep -qE '^\s*networks:' "$REPO/stack/broadcaster.yml"
assert_false "no published ports in the create command" grep -qE -- '--publish|(^| )-p ' "$REPO/stack/broadcaster-service-create.sh"
assert_false "no published ports in the yml" grep -qE '^\s+ports:' "$REPO/stack/broadcaster.yml"
assert_false "no stack deploy in the broadcaster script" grep -qE 'docker stack (deploy|up)' "$REPO/stack/broadcaster-service-create.sh"

# The bind mount and memory limit in the yml body match the command.
assert_true "yml mounts the config directory" grep -q '<share-path>/minecraft/broadcaster' "$REPO/stack/broadcaster.yml"
assert_true "memory limit is in both forms" bash -c "grep -q -- '--limit-memory 512M' '$REPO/stack/broadcaster-service-create.sh' && grep -q 'memory: 512M' '$REPO/stack/broadcaster.yml'"

# The config file keeps the settings the deployment relies on.
cfg="$REPO/stack/broadcaster-config.yml"
assert_true "config targets the public name" grep -q '^  remote-address: <server-address>$' "$cfg"
assert_true "config targets the signaling port" grep -q '^  remote-port: "19132"$' "$cfg"
assert_true "config names the host" grep -q '^    host-name: <server-name>$' "$cfg"
assert_true "auto-friend is on" grep -q '^  auto-friend: true$' "$cfg"
assert_eq "friend expiry is on" "true" "$(awk '/^  expiry:/{f=1;next} f&&/^    enabled:/{print $2;exit}' "$cfg")"
t_finish
