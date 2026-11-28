# 0003. World persistence: local disk, verified backups on the share

- Status: accepted
- Date: 2026-11-26

## Context
A Bedrock world is a LevelDB database. A database must not run live on NFS (client caching
and weaker locking and fsync guarantees), and a game server must not lag, so the live world
sits on node-local disk. The share is where it must survive a node loss. Any suitable node
must be able to run the service, so nothing may pin it to a host.

The server offers a hot-backup contract through its console: `save hold` defers writes
without pausing play, `save query` reports the files to copy and their valid lengths, and
`save resume` releases the hold. Observed output (server 1.26.66.1):

    Data saved. Files are now ready to be copied.
    world/db/MANIFEST-000002:50, world/db/000003.log:156, ... , world/level.dat:3038

## Decision
The container entrypoint (`scripts/mc-supervisor.sh`) owns the world's lifecycle.

- **Start.** If the world is absent from the local volume, restore the newest backup of this
  level (`<level>-YYYYMMDDTHHMMSSZ.mcworld`; other levels' archives are ignored) whose `.sha256`
  matches, which unzips cleanly, holds no symbolic links and contains `db/CURRENT` and
  `level.dat`, into a temp directory and rename it into place. If backups exist and none restores, exit non-zero:
  a blank world is never started over a real one. A generation marker on the local volume
  (`.mc-world-gen`, outside the supervisor's state directory) holds the name of the archive the
  local world is known to include; it is written after every restore and every successful
  publish. If a local world exists but the share holds a verified archive newer than the marker
  (the service moved from node A to B and back to A), the local world is moved aside to
  `worlds/.stale-<time>` and the newer archive is restored; if the restore fails, the local
  world is put back. A marker at or past the share's newest archive, or a missing or unrecognised marker (one
  that is not exactly `<level>-YYYYMMDDTHHMMSSZ.mcworld` or `<level>.mcworld` for this level, the
  shapes the backup and seed listings accept together), keeps the local world. Only archives newer than the
  marker are tried; if none extracts, the local world and marker are left as they were. After
  a successful stale restore only the newest `worlds/.stale-*` copy is kept. Only when the share has no backups at all
  and a seed world exists is the seed restored (first boot). The whole step has a time budget.
- **Run.** Every 30 minutes while players are online, and on the last logout, hold writes, poll
  `save query` until it returns the file list, copy each listed file truncated to its listed
  length, and always `save resume` (also from the exit path). The copy is zipped to a
  `.mcworld` on local disk, verified, hashed, copied to the share under a temporary name and
  renamed, then its `.sha256` is written. A failure in any of those steps removes what was
  written, marks the backup failed (`last_backup_ok` false) and skips retention. Retention keeps exactly three
  archives: the newest (last night, and what a restore uses, so a node move loses no play), the
  one closest to 7 days old, and the one closest to 30 days old. While nothing is that old yet,
  "closest" is simply the oldest available, so after a week there are the newest and the oldest,
  and so on. The archive just written is never removed, and the `seed` directory is never
  touched.
- **Stop.** On SIGTERM abandon any hold in progress and resume writes, send `stop`, wait up to
  90 seconds (`MC_STOP_TIMEOUT`), take a cold backup of the stopped world, and exit with the
  server's status. The service's stop grace period is 300 seconds: up to about 10 seconds to
  abandon and resume a hold, 90 seconds for the server to stop, and the rest for the cold backup
  (zip, verify and copy to the share; a world of a few GiB takes one to two minutes), with margin.
  A grace period shorter than that gets the supervisor killed mid-backup. Raise both together for
  a larger world. SIGTERM during a hot publish (zip, verify and copy) can still exceed 300 seconds,
  because that step is not interrupted: the orchestrator then kills the supervisor during the
  cold backup, leaving only a `.part` file (never an archive), and the last hot backup, seconds
  old, stands. A server that had to be killed gets no cold
  backup; the last hot backup stands.
- **Control.** An admin page asks for changes through files: requests in `control/requests`,
  results in `control/results`, a status file refreshed every 10 seconds. The supervisor
  validates every request against a whitelist and builds console commands only from
  validated pieces; free text never reaches the console.

The console is driven through a FIFO connected to the server process's standard input
rather than the image's `send-command` helper. That helper finds the server by scanning
`/proc` and fails unless the caller shares the server's uid and may read its `exe` link.

## Alternatives rejected
- World on NFS: unsafe for LevelDB and a source of lag.
- Pinning the service to a node: a node loss would need manual recovery. Any node with the
  `fastdisk` label can restore instead.
- A backup sidecar over the server's SSH console: a second container with a console
  credential on the DMZ, and no restore or refusal-to-start logic.
- Copying the world with the server stopped only: players would be disconnected every cycle.
- Trusting any archive in `backups`: a half-copied or corrupt newest file would start the
  server from a bad world. Verification and fall-back to the next newest prevent that.

## Consequences
- A hard node crash loses at most one backup interval of play.
- Backups are roughly the size of the world (LevelDB data is already compressed). With three
  kept, plan for about three times the world size on the share.
- History is shallow by design: a mistake older than a month, or one made and noticed between
  the newest and the 7 day archive, cannot be undone from these backups alone (off-box
  snapshots of the share are the longer-term copy).
- The supervisor depends on the server's console wording (`Data saved...`, the file list, the
  player connect and disconnect lines). Parsing is defensive and logs the raw output when it
  does not match; a server release that changes the wording makes backups fail visibly
  (`last_backup_ok` false) rather than silently.
- The seed world is trusted only as far as archive integrity and its two required files.
