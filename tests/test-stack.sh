#!/usr/bin/env bash
# The create command quoted in stack/minecraft.yml equals the one in the executable script,
# and the networks script plans the documented commands.
set -u
# shellcheck source=/dev/null
source "$(dirname "$0")/lib.sh"


yml_cmd=$(sed -n '/^# docker service create/,/^#   itzg\/minecraft-bedrock-server:latest/p' "$REPO/stack/minecraft.yml" | sed -E 's/^# ?//' | norm)
sh_cmd=$(sed -n '/^docker service create/,/^  itzg\/minecraft-bedrock-server:latest/p' "$REPO/stack/minecraft-service-create.sh" | norm)
assert_true "yml header holds a command" test -n "$yml_cmd"
assert_eq "header command equals the script command" "$sh_cmd" "$yml_cmd"

# Every env var in the YAML is also passed by the create command.
yml_env=$(sed -n '/^    environment:/,/^    dns:/p' "$REPO/stack/minecraft.yml" | grep -E '^      [A-Z_]+:' | sed -E 's/^ +([A-Z_]+):.*/\1/' | sort)
cmd_env=$(grep -oE -- "--env '?[A-Z_]+=" "$REPO/stack/minecraft-service-create.sh" | sed -E "s/--env '?//; s/=//" | sort)
assert_eq "environment keys match between yml and create command" "$yml_env" "$cmd_env"

# Settings in the YAML body also appear in the create command.
yml_body() { grep -vE '^#' "$REPO/stack/$1"; }
both() { # name yml-file yml-regex script-file script-regex
  if yml_body "$2" | grep -qE -- "$3" && grep -qE -- "$5" "$REPO/stack/$4"; then t_ok "parity: $1"; else t_bad "parity: $1"; fi
}
mc=minecraft.yml
ms=minecraft-service-create.sh
both "replicas" $mc '^      replicas: 1$' $ms '--replicas 1 '
both "stop grace" $mc '^    stop_grace_period: 300s$' $ms '--stop-grace-period 300s'
both "restart delay" $mc '^        delay: 30s$' $ms '--restart-delay 30s'
both "log size" $mc '^        max-size: "10m"$' $ms '--log-opt max-size=10m'
both "log files" $mc '^        max-file: "3"$' $ms '--log-opt max-file=3'
both "setpcap" $mc '^      - SETPCAP$' $ms '--cap-add SETPCAP'
both "read only" $mc '^    read_only: true$' $ms '--read-only'
both "memory limit" $mc '^          memory: 4G$' $ms '--limit-memory 4G'
both "memory reservation" $mc '^          memory: 3G$' $ms '--reserve-memory 3G'
both "health start period" $mc '^      start_period: 15m$' $ms '--health-start-period 15m'
both "placement label" $mc '^          - node.labels.fastdisk == true$' $ms 'node.labels.fastdisk==true'
bc=broadcaster.yml
bs=broadcaster-service-create.sh
both "broadcaster restart delay" $bc '^        delay: 30s$' $bs '--restart-delay 30s'
both "broadcaster log size" $bc '^        max-size: "10m"$' $bs '--log-opt max-size=10m'
both "broadcaster log files" $bc '^        max-file: "3"$' $bs '--log-opt max-file=3'

assert_false "no stack deploy anywhere in the repo's scripts" grep -rEn 'docker stack (deploy|up)' "$REPO/stack" --include=*.sh
assert_true "single network is the macvlan" grep -q '^      - mc_dmz$' "$REPO/stack/minecraft.yml"
assert_false "no published ports" grep -qE '^\s+ports:' "$REPO/stack/minecraft.yml"

# networks-mc.sh in plan mode (docker may be absent: stub it)
bin=$(mktemp -d)
printf '#!/bin/sh\nexit 1\n' >"$bin/docker"
chmod +x "$bin/docker"
printf '#!/bin/sh\necho node-a\n' >"$bin/hostname"
chmod +x "$bin/hostname"
net_env=(MC_PARENT_IFACE=eth0 MC_SUBNET=192.0.2.0/24 MC_GATEWAY=192.0.2.1 MC_IP_RANGE=192.0.2.21/32)
out=$(env "${net_env[@]}" PATH="$bin:$PATH" bash "$REPO/stack/networks-mc.sh" config)
assert_eq "config plan without a vlan uses the nic directly" \
  "would run: docker network create --config-only --subnet 192.0.2.0/24 --gateway 192.0.2.1 --ip-range 192.0.2.21/32 -o parent=eth0 mc_dmz_config" "$out"
out=$(env "${net_env[@]}" MC_VLAN_ID=100 PATH="$bin:$PATH" bash "$REPO/stack/networks-mc.sh" config)
assert_true "vlan id adds a sub-interface" grep -q -- '-o parent=eth0.100 ' <<<"$out"
out=$(env "${net_env[@]}" MC_IP_RANGE=198.51.100.99/32 PATH="$bin:$PATH" bash "$REPO/stack/networks-mc.sh" config)
assert_true "ip range is a variable" grep -q -- '--ip-range 198.51.100.99/32' <<<"$out"
assert_false "config without a parent interface is refused" env MC_SUBNET=192.0.2.0/24 MC_GATEWAY=192.0.2.1 MC_IP_RANGE=192.0.2.21/32 PATH="$bin:$PATH" bash "$REPO/stack/networks-mc.sh" config
out=$(PATH="$bin:$PATH" bash "$REPO/stack/networks-mc.sh" swarm)
assert_eq "swarm plan" "would run: docker network create -d macvlan --scope swarm --config-from mc_dmz_config mc_dmz" "$out"
rm -rf "$bin"
t_finish
