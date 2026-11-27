# Network: the mc_dmz macvlan

This is the optional isolated-network layout the service definition uses. The server task
has exactly one network: a macvlan on a segment you choose (for example a DMZ VLAN). It
has no overlay, no published ports and no gateway-bridge leg, so every connection it makes
or receives crosses your firewall. If you would rather publish ports, see the Quick start
in the README; nothing else in the supervisor depends on the macvlan.

| setting | value |
|---|---|
| network (swarm scope) | `mc_dmz`, driver macvlan, `--config-from mc_dmz_config` |
| per-node config-only network | `mc_dmz_config` |
| subnet and gateway | your segment's (`MC_SUBNET`, `MC_GATEWAY`) |
| ip-range (the service's fixed address) | a `/32` on that segment that is free (`MC_IP_RANGE`) |
| parent interface | the node's NIC (`MC_PARENT_IFACE`), plus `.<vlan id>` when `MC_VLAN_ID` is set |

Nodes may not share an interface name, so each node holds its own config-only network
naming its own parent, and the swarm network is created `--config-from` it. Docker
resolves the parent on whichever node the task lands. A missing VLAN sub-interface is not
a problem: Docker creates it when a task needs it.

## Creating it

`networks-mc.sh` does both steps. Every parameter is an environment variable documented in
the header of the script. It prints the docker commands and changes nothing unless
`--apply` is given.

```
# on every node, with that node's own NIC (documentation addresses shown)
sudo MC_PARENT_IFACE=<nic> MC_VLAN_ID=<vlan-id> MC_SUBNET=192.0.2.0/24 \
  MC_GATEWAY=192.0.2.1 MC_IP_RANGE=192.0.2.21/32 bash networks-mc.sh config --apply

# once, on a manager
sudo bash networks-mc.sh swarm --apply
```

Leave `MC_VLAN_ID` unset to use the NIC directly.

## Behaviour to know

- A macvlan container cannot reach, and cannot be reached from, the host that runs it.
  Check the server from a different node or from another machine on the network, never
  from its own node.
- Docker allows one macvlan per gateway address on a node, and swarm places the task
  accordingly. The service carries only the placement constraint
  `node.labels.fastdisk == true`.
- Per-service networks in swarm cannot pin an address. The `/32` ip-range is what gives
  the service a fixed IP: the network has exactly one assignable address.
- The container resolves names through the two resolvers set in the service
  (`<dns-server-1>`, `<dns-server-2>`). Your firewall must allow that DNS from the segment.
