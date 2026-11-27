# Working in kids-minecraft

This file is for anyone making changes to this repository. It covers how to build and
check the code and where things live.

## Build, test, lint

- Tests (inside the server image, as a non-root user):
  `docker run --rm --user 1000:1000 -v "$PWD:/repo:ro" --entrypoint bash itzg/minecraft-bedrock-server:latest /repo/tests/run.sh`
- One test file: the same command with `/repo/tests/test-restore.sh` (or another
  `tests/test-*.sh`) instead of `run.sh`.
- Shell scripts: `shellcheck scripts/*.sh stack/*.sh tests/*.sh` (no findings at any severity).
- YAML: `yamllint .` (the repository's `.yamllint.yml`).
- CI (`.github/workflows/standards-ops.yml`) runs shellcheck and yamllint only.

## Layout

- `scripts/`: `mc-supervisor.sh` (container entrypoint) and `mc-zip.pl` (zip writer).
- `stack/`: swarm service definition, create command, macvlan network setup.
- `tests/`: `test-*.sh` files, `lib.sh` (harness), `fake-server.sh` (console stand-in).
- `docs/`: `how-to/` and `adr/`. Read the ADRs before changing persistence, privileges or networking.

## Conventions

- Validate every external input before acting on it. The supervisor builds console commands
  only from validated pieces; `send_console` also refuses any character outside a small set.
- `mc-supervisor.sh` is sourceable: functions are called directly by the tests. Keep
  environment reads inside `load_config`.
- Bump the version banner (`MC_SUPERVISOR_VERSION`, format `vYYYY.MM.DD-N`) with every edit to it.
- The control spool contract (request and result JSON, `status.json` keys) is shared with
  another program. Do not change field names or semantics without coordinating.
- The service is never applied with `docker stack deploy`.
- Shell and Perl files use LF line endings (`.gitattributes`).
- No em dashes in documentation.

## Decisions

Non-obvious choices are recorded in `docs/adr/`. Read the relevant ADR before proposing an
approach that a past decision may already have rejected.
