#!/usr/bin/env bash
# Creates the minecraft-broadcaster swarm service. Run once, on a swarm manager, after
# the NFS directory holding config.yml exists (docs/how-to/deploy.md). Later changes use
# `docker service update`.
# The same command is quoted in the header of stack/broadcaster.yml.
set -Eeuo pipefail

docker service create \
  --name minecraft-broadcaster \
  --replicas 1 \
  --dns '<dns-server-1>' --dns '<dns-server-2>' \
  --limit-memory 512M \
  --restart-condition any --restart-delay 30s \
  --log-opt max-size=10m --log-opt max-file=3 \
  --update-order stop-first --update-failure-action rollback \
  --rollback-order stop-first \
  --cap-drop ALL \
  --mount 'type=bind,source=<share-path>/minecraft/broadcaster,target=/opt/app/config' \
  ghcr.io/mcxboxbroadcast/standalone:latest
