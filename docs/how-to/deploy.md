# How to deploy the server on Docker Swarm

Ordered steps to bring the Bedrock server up on a swarm for the first time. Commands are
POSIX shell, run from the repository root on your workstation unless noted. Placeholders:

- `<manager>`: an SSH alias for a swarm manager node.
- `<node>`: an SSH alias for any node that can write to the shared directory.
- `<share-path>`: the directory on shared storage (NFS or similar) that holds the backups,
  the control spool and the supervisor scripts. Every node that may run the service must
  mount it at the same path.
- `<server-address>`: the public host name (or address) players connect to, and that the
  broadcaster relays to.
- `<server-name>`, `<level-name>`, `<dns-server-1>`, `<dns-server-2>`: see the Quick start in
  the README. `<public_ipv4>` in `SERVER_UDP_PORTS` is literal; leave it as written.

Nothing here uses `docker stack deploy`. It is never used for this service: it
re-resolves every `:latest` image in a stack and restarts unrelated services. The service
is created once with `docker service create` and changed afterwards with
`docker service update`, one service at a time, on a manager.

For a single Docker host without Swarm, use the plain Docker Quick start in the README
instead; the supervisor behaves the same.

## 0. Before you start

- Decide how players reach the server: the macvlan layout (`stack/networks.md`, a fixed
  address on an isolated segment) or published ports (README Quick start).
- Firewall and DNS changes (last section) are separate from the steps below. The server can
  be created and tested from the local network before they exist.
- If you use the macvlan, confirm that the address you picked for `MC_IP_RANGE` is free.
- Review the seed world (step 5) before it goes anywhere near the share.

## 1. Label the fast-disk nodes

The service is constrained to `node.labels.fastdisk == true`, so it runs only where the
live world sits on fast local disk. Label each suitable node (the label name is a
convention you can change in the service definition). If you publish ports instead of using the
macvlan, label exactly one node, because players connect to that node's address:

```
ssh <manager> "docker node update --label-add fastdisk=true <node-name>"
```

Check:

```
ssh <manager> "docker node ls -q | xargs docker node inspect --format '{{.Description.Hostname}} {{.Spec.Labels}}'"
```

## 2. Create the directories on the share

The container runs as uid and gid 1000 (`MC_UID` and `MC_GID` in the service). That user
must own the backup and control directories. This assumes the share lets a node chown
(no root squash); if the chown fails, run the same commands on the storage host itself.

```
ssh <node> "sudo mkdir -p <share-path>/minecraft/backups/seed <share-path>/minecraft/control/requests <share-path>/minecraft/control/results <share-path>/scripts/minecraft"
ssh <node> "sudo chown -R 1000:1000 <share-path>/minecraft"
ssh <node> "sudo chmod -R u=rwX,g=rX,o= <share-path>/minecraft"
```

The admin page that writes control requests (mc-helper, see the README) must be able to
write to `<share-path>/minecraft/control/requests`, delete old files in `results`, and read
`results` and `status.json`. The supervisor creates `requests/` and `results/` with umask
022 as `MC_UID:MC_GID`, so run the admin page as the same uid, or widen the group
permissions on `control` and its two subdirectories for a shared group.

## 3. Install the supervisor scripts

The container mounts `<share-path>/scripts/minecraft` read-only. Write each file to a temp
path on a node, then into the share in place, then compare hashes. The repository pins
LF line endings for these files (`.gitattributes`); do not copy them from a checkout that
converted them.

```
scp scripts/mc-supervisor.sh scripts/mc-zip.pl <node>:/tmp/
ssh <node> "test -s /tmp/mc-supervisor.sh && sudo sh -c 'cat /tmp/mc-supervisor.sh > <share-path>/scripts/minecraft/mc-supervisor.sh'"
ssh <node> "test -s /tmp/mc-zip.pl && sudo sh -c 'cat /tmp/mc-zip.pl > <share-path>/scripts/minecraft/mc-zip.pl'"
ssh <node> "sha256sum <share-path>/scripts/minecraft/mc-supervisor.sh <share-path>/scripts/minecraft/mc-zip.pl"
sha256sum scripts/mc-supervisor.sh scripts/mc-zip.pl
```

The hashes must match.

## 4. Create the network (macvlan layout only)

Skip this step if you publish ports instead. On every node, create the local config-only
network. Copy the script, look at what it would run, then apply it. The parameters are
documented in the header of `stack/networks-mc.sh` and in `stack/networks.md`; each node
sets its own `MC_PARENT_IFACE`.

```
scp stack/networks-mc.sh <node>:/tmp/networks-mc.sh
ssh <node> "MC_PARENT_IFACE=<nic> MC_VLAN_ID=<vlan-id> MC_SUBNET=<subnet> MC_GATEWAY=<gateway> MC_IP_RANGE=<address>/32 bash /tmp/networks-mc.sh config"
ssh <node> "sudo MC_PARENT_IFACE=<nic> MC_VLAN_ID=<vlan-id> MC_SUBNET=<subnet> MC_GATEWAY=<gateway> MC_IP_RANGE=<address>/32 bash /tmp/networks-mc.sh config --apply"
```

Repeat for every node, using the same subnet, gateway and address everywhere. When all
nodes have `mc_dmz_config`, create the swarm network once on a manager:

```
scp stack/networks-mc.sh <manager>:/tmp/networks-mc.sh
ssh <manager> "sudo bash /tmp/networks-mc.sh swarm --apply"
ssh <manager> "docker network ls --filter name=mc_dmz"
```

## 5. Place the seed world

The first boot restores a seed world from `backups/seed` only when the share holds no
backups at all. Place the seed BEFORE the first start: a first boot with no seed creates a
new blank world, and its first backup would make the seed ineligible from then on.

Any `.mcworld` archive works. It must have `level.dat` and `db/CURRENT` at its root, not
inside a folder, and its file name must be `<level-name>.mcworld` where `<level-name>` is the
`LEVEL_NAME` you set on the service. Look at the archive and its hash first:

```
unzip -l <level-name>.mcworld | head -n 20
sha256sum <level-name>.mcworld
```

If the files sit inside a single folder, the supervisor refuses the seed and the service
will not start; repack it with the files at the root. Open it in Minecraft as a local
world to review it, then place it:

```
scp <level-name>.mcworld <node>:/tmp/
ssh <node> "test -s /tmp/<level-name>.mcworld && sudo sh -c 'cat /tmp/<level-name>.mcworld > <share-path>/minecraft/backups/seed/<level-name>.mcworld' && sudo chown 1000:1000 <share-path>/minecraft/backups/seed/<level-name>.mcworld"
ssh <node> "sha256sum <share-path>/minecraft/backups/seed/<level-name>.mcworld"
```

The hash must equal the local one. Seed worlds are checked for archive integrity and the
two required members; they have no `.sha256` file.

## 6. Create the service

Edit `stack/minecraft-service-create.sh` first: replace every `<placeholder>` (DNS servers,
share path, server name) and set `LEVEL_NAME`, `TZ` and the other `--env` values you want.
If you publish ports instead of using the macvlan, also follow the README Quick start.

```
scp stack/minecraft-service-create.sh <manager>:/tmp/minecraft-service-create.sh
ssh <manager> "bash /tmp/minecraft-service-create.sh"
```

The first start pulls the image, restores the seed, downloads the server binary and
starts. Allow several minutes; the health check has a 15 minute start period.

## 7. Check it

```
ssh <manager> "docker service ps minecraft --no-trunc"
ssh <manager> "docker service logs --tail 60 minecraft"
```

The log shows the `[mc-supervisor ...]` banner lines, `restore: seeded <level-name>`, and
the server's `Server started.` line. The status file is the quickest health read:

```
ssh <node> "cat <share-path>/minecraft/control/status.json"
```

With the macvlan, the server cannot be reached from the node that runs it, so test the
port from another machine once the firewall allows it:

```
nc -vz <server-address> 19132
```

## 8. Restore drill

Do this once after the first successful start, and after any change to the supervisor.
It proves a node with an empty local disk comes back from the backups.

Take a backup on demand. The request is written to a temp name and renamed, because the
supervisor only reads finished `*.json` files:

```
printf '%s' '{"id":"drill1","action":"backup_now","arg":null,"requested_by":"operator","ts":"2026-01-01T00:00:00Z"}' > drill1.json
scp drill1.json <node>:/tmp/drill1.json
ssh <node> "sudo install -o 1000 -g 1000 -m 640 /tmp/drill1.json <share-path>/minecraft/control/requests/.drill1.tmp && sudo mv <share-path>/minecraft/control/requests/.drill1.tmp <share-path>/minecraft/control/requests/drill1.json"
ssh <node> "cat <share-path>/minecraft/control/results/drill1.json; ls -l <share-path>/minecraft/backups"
```

The result must say `"ok": true` and a new `.mcworld` with a `.sha256` must appear. Now stop
the service, find the node that held the local volume, and delete the volume:

```
ssh <manager> "docker service ps minecraft --format '{{.Node}} {{.CurrentState}}' | head -n 1"
ssh <manager> "docker service scale minecraft=0"
```

A clean stop writes a final cold backup (the log line `backup: cold backup starting`); the
service allows 300 seconds for it. Then, on the node reported above, remove the exited task
container (it still holds the volume) and then the volume:

```
ssh <that-node> "docker ps -aq --filter volume=mc_data | xargs -r docker rm"
ssh <that-node> "docker volume rm mc_data"
ssh <manager> "docker service scale minecraft=1"
```

The new task starts with an empty disk. The log must show `restore: restored <level-name>
from ...` naming the newest backup, then `Server started.`. If the task lands on a node that
never ran it, the same happens there.

## 9. Everyday operation

- Changes to the running service: `docker service update ... minecraft` on a manager, then
  edit `stack/minecraft.yml` and `stack/minecraft-service-create.sh` to match.
- Script changes: write the new files to the share as in step 3, then restart the task with
  a control request (`"action":"restart"`) or `docker service update --force minecraft`.
- A `restart` request, and every `docker stop`, makes the supervisor stop the server, write a
  cold backup and exit; swarm starts a new task, and `VERSION=LATEST` fetches the current
  server release on that start.
- Players are managed by gamertag. Only gamertags of 1 to 16 letters, digits and spaces can be
  added, removed or targeted through the control spool; others must be edited by hand.
- Retention keeps three archives: the newest, the one closest to 7 days old and the one closest to
  30 days old (the oldest available until the history is that long).
- Restoring an older world: stop the service, remove the unwanted newer archives (and their
  `.sha256`) from `backups`, scale the service to 0, remove the exited task container and the
  `mc_data` volume as in step 8 (`docker ps -aq --filter volume=mc_data | xargs -r docker rm`,
  then `docker volume rm mc_data`), and start the service. Deleting the volume is what makes the
  supervisor restore from the share. A local world that is merely older than the share is replaced
  on its own (see `docs/adr/0003`); one that is newer is kept. The replaced world is kept under
  `worlds/.stale-<time>` inside the volume (only the newest such copy is retained); delete it by
  hand once you are sure it is not needed.

## 10. Broadcaster (Friends tab, optional)

A Switch player cannot type a server address; the broadcaster makes the server show up in
the Friends tab of anyone who has added its Xbox account as a friend. It is a separate swarm
service (`docs/adr/0005`). Do this after the server is up (step 7).

Create a NEW Microsoft account with its own Xbox gamertag for this and nothing else. Never
use a personal account: the tool may get its account banned. Pick a gamertag players can
recognise.

Edit `stack/broadcaster-config.yml` first: set `remote-address` to your `<server-address>`
and the host and world names to your `<server-name>`.

The image runs as uid and gid 1001. The directory holds the sign-in token, so it is private
to that user.

```
ssh <node> "sudo mkdir -p <share-path>/minecraft/broadcaster && sudo chown 1001:1001 <share-path>/minecraft/broadcaster && sudo chmod 700 <share-path>/minecraft/broadcaster"
scp stack/broadcaster-config.yml <node>:/tmp/broadcaster-config.yml
ssh <node> "test -s /tmp/broadcaster-config.yml && sudo sh -c 'cat /tmp/broadcaster-config.yml > <share-path>/minecraft/broadcaster/config.yml' && sudo chown 1001:1001 <share-path>/minecraft/broadcaster/config.yml"
ssh <node> "sha256sum <share-path>/minecraft/broadcaster/config.yml"
sha256sum stack/broadcaster-config.yml
```

The hashes must match. Edit `stack/broadcaster-service-create.sh` (DNS servers, share path),
then create the service:

```
scp stack/broadcaster-service-create.sh <manager>:/tmp/broadcaster-service-create.sh
ssh <manager> "bash /tmp/broadcaster-service-create.sh"
```

Read the sign-in code from the log (allow a minute for the image pull and start):

```
ssh <manager> "docker service logs --tail 30 minecraft-broadcaster"
```

It prints `To sign in, use a web browser to open the page https://www.microsoft.com/link and
enter the code XXXXXXXX`. Open that page, enter the code and sign in as the throwaway
account. If the code has expired, restart the service for a new one:

```
ssh <manager> "docker service update --force minecraft-broadcaster"
```

After sign-in the token is saved under `<share-path>/minecraft/broadcaster/cache`, so a
restart does not ask again. Check the service:

```
ssh <manager> "docker service ps minecraft-broadcaster --no-trunc"
```

Check the task's networks on the node it runs on. It should list only a default bridge, no
overlay and no `mc_dmz`:

```
ssh <that-node> 'docker inspect --format "{{json .NetworkSettings.Networks}}" $(docker ps -q --filter name=minecraft-broadcaster)'
```

Then each player adds the account as a friend: on a Switch, Friends, Add Friend, search the
gamertag (the Switch needs a Microsoft account linked in Minecraft); on Xbox or PC, search the
gamertag in the Xbox app or in Minecraft's Friends tab. The broadcaster accepts the request
within about a minute, and the server appears under Friends. A player still has to be on the
server's allow list to get in.

If the broadcaster cannot reach the server through its public name from the node, it logs
connection errors when someone tries to join. Change `remote-address` in the config to the
server's internal address (and allow TCP 19132 to it from the node network), rewrite the
file as above and restart the service.

Changes to the running service: `docker service update ... minecraft-broadcaster`, then edit
`stack/broadcaster.yml` and `stack/broadcaster-service-create.sh` to match.

## Firewall and DNS changes

These change your network edge and are not part of the steps above. Adapt them to your
router and zones.

- From the internet to the server: TCP 19132 and UDP 19140 to 19147 (a port forward; one UDP
  port per player, matching `SERVER_UDP_PORTS`).
- Isolated segment (macvlan layout): deny it to every internal network; allow established
  return traffic and outbound internet (sign-in, server downloads), plus DNS to the resolvers
  you configured (UDP and TCP 53).
- Internal networks to the server: TCP 19132 and UDP 19140 to 19147 only.
- DNS: a public record for the server's name pointing at the WAN address.
- The broadcaster needs outbound internet from its node (Xbox Live sign-in and session
  endpoints) and a path to the server's address on TCP 19132.
- If you filter DNS for some players, check that the filter does not block the Xbox Live and
  Minecraft endpoints.
