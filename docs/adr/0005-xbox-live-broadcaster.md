# 0005. Xbox Live broadcaster for the Friends tab

- Status: accepted
- Date: 2026-11-26

## Context
The server is a Bedrock dedicated server reached by name. Nintendo Switch (and console)
players cannot type a server address, so a player on a Switch can only join through the
Friends tab, which lists sessions advertised by Xbox Live friends. A dedicated server is
not an Xbox Live session, so something has to advertise it.

MCXboxBroadcast (standalone) signs in to one Xbox account and advertises a server in that
account's friends' Friends tab. A player adds the account as a friend, sees the configured server name
in the tab and joins; the broadcaster relays the join (NetherNet signaling) to the server.
Joining is still decided by the server's allow list.

## Decision
- **Own swarm service**, `minecraft-broadcaster`, separate from the server so either can be
  restarted or updated alone. One replica, restarted on any exit, updated stop-first.
- **Dedicated throwaway Xbox account. Never a personal account.** The tool emulates parts of a
  game client, which may breach Microsoft's terms, and its authors advise an alternate
  account because the account may be banned. A ban on a throwaway costs a new gamertag; a
  ban on a personal account could cost a player's purchases and online play. The account holds
  no purchases, no real personal details and no payment method, and is used for nothing
  else. Its sign-in token lives in the config directory and is treated as a credential.
- **Friend handling.** Automatic acceptance of friend requests is on, so any player can add
  the account without the operator's involvement. This exposes nothing: a friend can see the session, but the
  server's allow list refuses anyone not listed. Expiry is on (60 days without joining): the
  program has no separate auto-unfollow switch (removed in its config version 5), and expiry
  keeps the friend list from growing without bound.
- **Network.** No `--network`, no published ports, not on `mc_dmz`, not on any overlay shared
  with other services. The service only makes outbound connections. A task with no network
  of its own is expected to get the node's default bridge; this was not checked on the
  cluster (deploy.md has the check).
- **Server address.** The public name of the server, so the relayed connection follows the
  same path a player's does. From a swarm node that path crosses the router and returns
  (hairpin), which the router has to allow. If it does not, point the broadcaster at
  the service's internal address instead, which needs a firewall rule from the node network (TCP 19132).
- **No status query.** The server speaks NetherNet, not RakNet, so the broadcaster's UDP
  status query has nothing to answer it; the player count and names it advertises come from
  the config file (`query-server: false`).
- **Hardening.** All capabilities dropped (the program needs none), memory limited to 512M,
  no host path except the config directory, no docker socket. The root filesystem stays
  writable: the program unpacks a native SQLite library into `/tmp` and loads it, and a swarm
  tmpfs mount is `noexec`, so a read-only root with a tmpfs `/tmp` fails at start. This was
  checked against the real image (a `noexec` `/tmp` fails with "failed to map segment from
  shared object"; a writable root with `--cap-drop ALL` starts and prints the sign-in code).
  The image runs as uid and gid 1001, which must own the config directory.
- **Image.** `ghcr.io/mcxboxbroadcast/standalone:latest`, multi-architecture (amd64 and
  arm64), so no placement constraint. Unpinned, like the other images in this repository.

## Alternatives rejected
- **Running the broadcaster inside the server container:** a second long-running Java process
  in a container whose supervisor exists to protect the world.
- **A personal Xbox account:** ban risk, see above.
- **No broadcaster, join by address only:** works on PC, phone and Xbox; impossible on a
  Switch.
- **Attaching it to `mc_dmz`:** it would sit beside the server for no benefit and need its
  own macvlan address; it needs only the internet.

## Consequences
- If Microsoft changes the sign-in or session API the broadcaster stops until the image is
  updated; the server and existing players are unaffected.
- The sign-in token occasionally expires or is revoked; the log then prints a new code and
  the sign-in is repeated.
- The server's port forward must stay in place; the broadcaster does not replace it.
