# 0002. Stack and profile: shell and compose YAML, ops profile

- Status: accepted
- Date: 2026-11-26

## Context
The repository holds the server side of a self-hosted Minecraft Bedrock server: a swarm
service definition, a network setup script, a container entrypoint (the supervisor) that
restores, backs up and administers the world, and tests. Nothing in it is a long-running
application of its own: the game server is the upstream `itzg/minecraft-bedrock-server`
image, and the supervisor wraps it.

The supervisor runs inside that image, so it can only use what the image ships: bash 5,
coreutils, `unzip`, `gzip`, `jq`, `curl`, util-linux and a minimal perl. There is no Python,
Node or zip tool, and the image is not rebuilt.

## Decision
- Language: bash for the supervisor, the network and service scripts and the tests; one small
  core-perl helper (`scripts/mc-zip.pl`) for writing zip archives, because the image has no
  zip tool.
- Configuration: YAML (compose v3.8 syntax) describing the swarm service. It is applied with
  `docker service create` and `docker service update`, never `docker stack deploy`.
- Profile: `ops`. A profile is the repository's tooling category, which decides the checks that
  run; `ops` is for compose, shell and YAML repositories, with shellcheck and yamllint and no
  layered source tree. CI runs `shellcheck` on every
  tracked shell script and `yamllint` on every tracked YAML file, and fails on findings.
- Tests are plain bash, run inside the server image so they see the tools the supervisor
  will see. No npm or TypeScript tooling.

## Alternatives rejected
- A Python or Node supervisor: neither exists in the image, and adding a runtime means
  building and distributing a derived image for what is about a thousand lines of glue.
- A derived image with `zip` installed: needs a registry or a per-node build, and breaks
  the "pull the vendor image, nothing else" update path. The perl helper is about 110 lines.
- A backup sidecar container: it would still need the restore, refusal-to-start and
  control-spool behaviour written separately, and adds a second container (and a second
  console credential) to a hardened DMZ service.
- The `python` profile: the repository has no Python package.

## Consequences
- Everything runs where the server runs, from one read-only mounted directory of scripts.
- Bash is a weak place for complex logic, so each behaviour is a small function that the
  tests source and call directly, with the console and filesystem paths injectable.
- The zip writer does not support zip64; a world whose archive grows past 4 GiB makes the
  backup fail loudly (and the status file report it) rather than write a corrupt file.
