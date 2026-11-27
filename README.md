# kids-minecraft

## What this is
The server side of a self-hosted Minecraft Bedrock server for a small group of players,
run on Docker Swarm or plain Docker. It holds:

- `scripts/mc-supervisor.sh`: the container entrypoint for the upstream
  `itzg/minecraft-bedrock-server` image. It restores the world from a verified backup on a
  fresh node, runs the server, takes hot backups with the server's `save hold` /
  `save query` / `save resume` contract, serves a file-based control spool (allow list,
  time, weather, spawn, backup, restart) and a status file, and takes a final backup on
  shutdown. `scripts/mc-zip.pl` writes the `.mcworld` archives (the image has no zip tool).
- `stack/`: the swarm service definition (`minecraft.yml`), the exact `docker service create`
  command, an optional macvlan network setup (`networks-mc.sh`, `networks.md`), and an
  optional Xbox Friends-tab broadcaster (`broadcaster*.yml`, `broadcaster-service-create.sh`).
- `tests/`: bash tests, including a run of the real supervisor against a fake server.
- `docs/`: the deployment how-to and the decision records.

## How it fits together
- **Server**: the unmodified `itzg/minecraft-bedrock-server` image, started through the
  supervisor instead of its own entrypoint. The live world sits on node-local disk.
- **Supervisor**: restores and backs up the world (backups land on a shared directory) and
  executes a whitelisted set of requests from the control spool.
- **Broadcaster** (optional): a separate service that advertises the server in an Xbox
  account's friends' Friends tab, so console players who cannot type an address can join.
  See `docs/adr/0005-xbox-live-broadcaster.md`.
- **Admin page** (optional): [mc-helper](https://github.com/mels0n/mc-helper) is a web page
  that writes requests into the control spool and reads results and `status.json`.

### Control spool contract
The control directory (`/control` in the container, `MC_CONTROL`) holds `requests/`,
`results/` and `status.json`. The supervisor creates `requests/` and `results/` at start
(as `MC_UID:MC_GID`, umask 022), validates each finished `requests/<id>.json` against an
action whitelist, writes `results/<id>.json`, and rewrites `status.json` every 10 seconds
(players online, allow list, server version, last backup and whether it succeeded, start
and update times). The admin page must run as the same uid, or be given write access to
`requests/` and `results/` through a shared group, and must be able to read `results/` and
`status.json`. Field-level detail is in mc-helper's
[docs/reference/control-spool.md](https://github.com/mels0n/mc-helper/blob/main/docs/reference/control-spool.md).
Do not change field names or semantics here without changing that contract too. Gamertags
are managed only when they are 1 to 16 letters, digits and spaces; a gamertag with any other
character cannot be added, removed or targeted through the spool.

## Quick start
Replace every `<placeholder>` except `<public_ipv4>` (that one stays literal: the image fills it in at
start). The placeholders are `<server-name>` (shown in the game's server list),
`<level-name>` (the world folder, `LEVEL_NAME`), `<share-path>` (a directory for backups,
control spool and scripts), `<dns-server-1>` and `<dns-server-2>`. Place the supervisor
files and a seed world as described in `docs/how-to/deploy.md` (steps 2, 3 and 5). The first
boot with no backups and no seed creates a blank world.

### Docker Swarm, macvlan
Gives the server its own address on an isolated network segment. Create the network with
`stack/networks-mc.sh` (see `stack/networks.md`), label suitable nodes
(`docker node update --label-add fastdisk=true <node>`), edit
`stack/minecraft-service-create.sh` and run it on a manager. Full steps:
`docs/how-to/deploy.md`.

### Docker Swarm, published ports
Skip the macvlan. In `stack/minecraft-service-create.sh` remove `--network mc_dmz` and add
`--publish mode=host,target=19132,published=19132,protocol=tcp` plus the same for UDP ports
19140 to 19147 (one per player, matching `SERVER_UDP_PORTS`). The placement constraint then
decides which node's address players use, so label exactly one node `fastdisk=true`, and point
your DNS and port forward at that node.

### Plain Docker
```
docker run -d --name minecraft --restart unless-stopped \
  --read-only --tmpfs /tmp:size=64m \
  --cap-drop ALL --cap-add CHOWN --cap-add SETUID --cap-add SETGID --cap-add SETPCAP \
  --stop-timeout 300 \
  --log-opt max-size=10m --log-opt max-file=3 \
  --entrypoint /bin/bash \
  -e EULA=TRUE -e VERSION=LATEST -e 'SERVER_NAME=<server-name>' \
  -e ALLOW_LIST=true -e ONLINE_MODE=true -e MAX_PLAYERS=8 \
  -e LEVEL_NAME=<level-name> -e SERVER_PORT=19132 -e TZ=UTC \
  -e MC_UID=1000 -e MC_GID=1000 \
  -e 'SERVER_UDP_PORTS=<public_ipv4>:19140-19147:19140-19147' \
  -p 19132:19132/tcp -p 19140-19147:19140-19147/udp \
  -v mc_data:/data \
  -v <share-path>/minecraft/backups:/backups \
  -v <share-path>/minecraft/control:/control \
  -v <share-path>/scripts/minecraft:/opt/mc-supervisor:ro \
  itzg/minecraft-bedrock-server:latest /opt/mc-supervisor/mc-supervisor.sh
```
The `<share-path>` directories must exist and be owned by uid and gid 1000. Keep `<public_ipv4>`
literal. The server signals over TCP 19132 and carries player traffic on UDP 19140 to 19147 (one
port per player, matching `SERVER_UDP_PORTS` and `MAX_PLAYERS`), so there is no `19132/udp`
mapping. The 300 second stop timeout covers the final backup; see `docs/adr/0003`.

## Run locally
There is nothing to start locally; the tests and linters are the local run. The tests run
inside the server image so they see the same tools as production:

```
docker run --rm --user 1000:1000 -v "$PWD:/repo:ro" --entrypoint bash \
  itzg/minecraft-bedrock-server:latest /repo/tests/run.sh
```

Lint, as CI does it: `shellcheck` on every `*.sh` and `yamllint` on every YAML file.

## Deploy
Changes reach a swarm by hand, one service at a time: the service is created with
`docker service create` and modified with `docker service update`. `docker stack deploy` is
never used. Nothing is deployed from CI, which only runs the checks. The ordered
procedure, including the restore drill, is in `docs/how-to/deploy.md`.

## Where secrets live
The repository needs none. Players authenticate with Microsoft/Xbox accounts and the
allow list is by gamertag. There are no keys, tokens or passwords in the service definition
or the scripts; the server's console is reached only through a local pipe, not over the
network. The optional broadcaster stores its Xbox sign-in token in its config directory
(`<share-path>/minecraft/broadcaster/cache`); treat that directory as a credential and keep
it readable only by uid 1001.
