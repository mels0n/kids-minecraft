# 0004. Container hardening and the macvlan-only network

- Status: accepted
- Date: 2026-11-26

## Context
The server is reachable from the internet and its players are not individually vetted. It must
be contained as far as a container can be, and every path in or out of it must cross the
firewall.

Scope: the Network bullet describes the isolated deployment (a macvlan on a separate segment).
Publishing ports instead is a supported variant that gives up that isolation; the user,
capability, filesystem and mount decisions apply to both.

## Decision
- **Network.** One network only: a macvlan on an isolated segment (for example a DMZ VLAN) with a `/32` ip-range, which
  gives the service a fixed address. No overlay, no ingress and no published ports, so the
  task has no gateway-bridge leg. A per-node config-only network names each node's own
  parent interface, and the swarm network is created `--config-from` it, so the task can
  start on any node.
- **User.** The supervisor starts as root for two steps (chown of the data volume, then
  `setpriv`) and re-executes itself as uid and gid 1000 with `--no-new-privs`. Docker resets an
  empty named volume's ownership to the image's root-owned `/data` on every mount until it
  holds data, so a container started directly as a non-root user cannot write to a fresh
  volume. The image's own privilege-dropping wrapper is bypassed because the supervisor
  must itself run unprivileged.
- **Capabilities.** All dropped except CHOWN, SETUID and SETGID, which the two root steps
  need, and SETPCAP, which `setpriv --bounding-set=-all` needs to empty the bounding set (without
  it the drop fails with EPERM, checked against the image). `setpriv` also clears the inheritable
  set, so after the switch the effective, permitted, inheritable and bounding sets are all empty
  (verified from `/proc/<pid>/status`).
- **no-new-privileges.** The swarm service API has no security-option setting, so the
  supervisor sets the kernel flag itself, and the server inherits it.
- **Filesystem.** Read-only root, a 64 MiB tmpfs on `/tmp`. The server image writes only
  under `/data`; this was checked by running the real image with these settings.
- **Mounts.** The local data volume, the backup directory, the control directory and the
  script directory (read-only). No docker socket.
- **DNS.** Two resolvers set explicitly on the service, reached through a firewall rule the operator allows from the segment.

## Alternatives rejected
- An overlay network next to the macvlan: an overlay is a route around the firewall.
- Publishing ports through swarm ingress: same objection, and it changes the source address
  of every player.
- A reverse proxy in front: it adds no isolation for a UDP/WebRTC game protocol it cannot
  inspect, and would put the backend on the internal side.
- Starting as a non-root user from the first instruction: fails on an empty named volume.
- Keeping all capabilities for simplicity: the server needs none after start.

## Consequences
- A container escape would still land on the swarm node. Only running the service on a host
  that is itself in the DMZ removes that risk; hardening lowers the odds, not the blast radius.
- A macvlan container cannot reach or be reached from its own node, so it is checked from
  elsewhere.
- SETPCAP is held only during the two root steps; the server process has no capabilities and
  cannot regain any.
