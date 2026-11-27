#!/usr/bin/env bash
# Creates the mc_dmz macvlan network for the minecraft service.
#
#   networks-mc.sh config [--apply]   on EVERY swarm node: local config-only network mc_dmz_config
#   networks-mc.sh swarm  [--apply]   once, on a manager: swarm-scoped macvlan mc_dmz
#
# Without --apply the docker commands are printed and nothing is changed. Both steps
# skip a network that already exists, so a re-run is harmless.
#
# Parameters (environment variables):
#   MC_PARENT_IFACE  (config step, required) this node's parent NIC, for example eth0.
#                    Nodes may differ; set it per node.
#   MC_VLAN_ID       optional VLAN id. When set, the parent is <MC_PARENT_IFACE>.<id>
#                    (Docker creates the sub-interface). When empty, the NIC is used directly.
#   MC_SUBNET        (config step, required) subnet of the segment, e.g. 192.0.2.0/24
#   MC_GATEWAY       (config step, required) gateway of that segment, e.g. 192.0.2.1
#   MC_IP_RANGE      (config step, required) a /32 giving the service its fixed address,
#                    e.g. 192.0.2.21/32. Use the same value on every node.
#   MC_CONFIG_NET, MC_SWARM_NET  network names (defaults mc_dmz_config and mc_dmz)
#
# The swarm network resolves the parent per node when a task starts, because each node
# holds its own config-only network naming its own parent.
set -Eeuo pipefail

MC_PARENT_IFACE=${MC_PARENT_IFACE:-}
MC_VLAN_ID=${MC_VLAN_ID:-}
MC_SUBNET=${MC_SUBNET:-}
MC_GATEWAY=${MC_GATEWAY:-}
MC_IP_RANGE=${MC_IP_RANGE:-}
MC_CONFIG_NET=${MC_CONFIG_NET:-mc_dmz_config}
MC_SWARM_NET=${MC_SWARM_NET:-mc_dmz}

usage() {
  echo "usage: $0 config|swarm [--apply]" >&2
  exit 2
}

run() { # command...
  if [[ $APPLY -eq 1 ]]; then
    printf '+ %s\n' "$*"
    "$@"
  else
    printf 'would run: %s\n' "$*"
  fi
}

network_exists() { docker network inspect "$1" >/dev/null 2>&1; }

main() {
  [[ $# -ge 1 ]] || usage
  local mode=$1 host parent v
  APPLY=0
  if [[ ${2:-} == --apply ]]; then APPLY=1; elif [[ -n ${2:-} ]]; then usage; fi

  case $mode in
    config)
      host=$(hostname -s)
      for v in MC_PARENT_IFACE MC_SUBNET MC_GATEWAY MC_IP_RANGE; do
        [[ -n ${!v} ]] || {
          echo "$v is required for the config step (see the header of this script)" >&2
          exit 1
        }
      done
      parent=$MC_PARENT_IFACE
      [[ -z $MC_VLAN_ID ]] || parent=${parent}.${MC_VLAN_ID}
      if network_exists "$MC_CONFIG_NET"; then
        echo "$MC_CONFIG_NET already exists on $host, nothing to do"
        return 0
      fi
      run docker network create --config-only \
        --subnet "$MC_SUBNET" --gateway "$MC_GATEWAY" --ip-range "$MC_IP_RANGE" \
        -o "parent=$parent" "$MC_CONFIG_NET"
      ;;
    swarm)
      if network_exists "$MC_SWARM_NET"; then
        echo "$MC_SWARM_NET already exists, nothing to do"
        return 0
      fi
      run docker network create -d macvlan --scope swarm --config-from "$MC_CONFIG_NET" "$MC_SWARM_NET"
      ;;
    *) usage ;;
  esac
}

main "$@"
