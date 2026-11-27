#!/usr/bin/env bash
# Creates the minecraft swarm service. Run once, on a swarm manager, after the
# mc_dmz network, the node labels, the NFS directories and the scripts exist
# (docs/how-to/deploy.md). Later changes use `docker service update`.
# The same command is quoted in the header of stack/minecraft.yml.
set -Eeuo pipefail

docker service create \
  --name minecraft \
  --replicas 1 \
  --network mc_dmz \
  --dns '<dns-server-1>' --dns '<dns-server-2>' \
  --constraint 'node.labels.fastdisk==true' \
  --reserve-cpu 2 --reserve-memory 3G --limit-memory 4G \
  --stop-grace-period 300s \
  --restart-condition any --restart-delay 30s \
  --log-opt max-size=10m --log-opt max-file=3 \
  --update-order stop-first --update-failure-action rollback \
  --rollback-order stop-first \
  --read-only \
  --cap-drop ALL --cap-add CHOWN --cap-add SETUID --cap-add SETGID --cap-add SETPCAP \
  --entrypoint '/bin/bash /opt/mc-supervisor/mc-supervisor.sh' \
  --env EULA=TRUE --env VERSION=LATEST --env 'SERVER_NAME=<server-name>' \
  --env GAMEMODE=survival --env DIFFICULTY=easy --env ALLOW_CHEATS=false \
  --env ALLOW_LIST=true --env ONLINE_MODE=true --env MAX_PLAYERS=8 \
  --env LEVEL_NAME=world --env SERVER_PORT=19132 \
  --env 'SERVER_UDP_PORTS=<public_ipv4>:19140-19147:19140-19147' \
  --env TZ=UTC --env MC_UID=1000 --env MC_GID=1000 \
  --mount type=volume,source=mc_data,target=/data \
  --mount 'type=bind,source=<share-path>/minecraft/backups,target=/backups' \
  --mount 'type=bind,source=<share-path>/minecraft/control,target=/control' \
  --mount 'type=bind,source=<share-path>/scripts/minecraft,target=/opt/mc-supervisor,readonly' \
  --mount type=tmpfs,target=/tmp,tmpfs-size=67108864 \
  --health-cmd 'curl -fsS -m 5 -o /dev/null http://127.0.0.1:19132/v1/join' \
  --health-interval 30s --health-timeout 10s --health-retries 3 --health-start-period 15m \
  itzg/minecraft-bedrock-server:latest
