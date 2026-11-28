#!/usr/bin/env bash
# mc-supervisor: container entrypoint for the Bedrock server.
#
# Restores the world from a verified backup when the local volume is empty,
# runs the server image's own entrypoint as a child, takes hot backups with the
# save hold / save query / save resume contract, serves the control spool used by
# the web app, publishes status.json, and takes a final cold backup on SIGTERM.
#
# Start as root only for the first lines (chown of the data volume), then re-exec
# as MC_UID:MC_GID with no-new-privs. Everything else runs unprivileged.
set -Eeuo pipefail

MC_SUPERVISOR_VERSION="v2026.11.28-3"
export LC_ALL=C

#######################################################################################################################
# Logging
#######################################################################################################################

log() { printf '[mc-supervisor %s] %s\n' "$MC_SUPERVISOR_VERSION" "$*"; }
warn() { log "WARN $*"; }
die() { log "FATAL $*"; exit 1; }

iso_now() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# Strip control characters and cap the length so values are safe to log or echo.
sanitize() { printf '%s' "$1" | tr -cd '[:print:]' | cut -c1-"${2:-200}"; }

#######################################################################################################################
# Configuration: the only place the environment is read
#######################################################################################################################

require_match() { # name value regex
  [[ $2 =~ $3 ]] || die "invalid $1"
}

load_config() {
  local num='^[0-9]+$' dec='^[0-9]+(\.[0-9]+)?$'
  MC_LEVEL_NAME=${LEVEL_NAME:-}
  require_match LEVEL_NAME "$MC_LEVEL_NAME" '^[A-Za-z0-9_-]{1,64}$'
  MC_UID=${MC_UID:-1000}
  MC_GID=${MC_GID:-1000}
  require_match MC_UID "$MC_UID" "$num"
  require_match MC_GID "$MC_GID" "$num"
  MC_DATA=${MC_DATA:-/data}
  MC_BACKUPS=${MC_BACKUPS:-/backups}
  MC_CONTROL=${MC_CONTROL:-/control}
  MC_ENTRY=${MC_ENTRY:-/opt/bedrock-entry.sh}
  MC_ZIP=${MC_ZIP:-$(dirname "${BASH_SOURCE[0]}")/mc-zip.pl}
  MC_BACKUP_INTERVAL=${MC_BACKUP_INTERVAL:-1800}
  MC_STATUS_INTERVAL=${MC_STATUS_INTERVAL:-10}
  MC_POLL_INTERVAL=${MC_POLL_INTERVAL:-2}
  MC_QUERY_TICK=${MC_QUERY_TICK:-0.5}
  MC_STOP_TIMEOUT=${MC_STOP_TIMEOUT:-90}
  MC_HOLD_TIMEOUT=${MC_HOLD_TIMEOUT:-60}
  MC_RESTORE_TIMEOUT=${MC_RESTORE_TIMEOUT:-480}
  MC_VERIFY_TIMEOUT=${MC_VERIFY_TIMEOUT:-300}
  MC_CMD_WAIT_TICKS=${MC_CMD_WAIT_TICKS:-12}
  MC_KEEP_WEEK_DAYS=${MC_KEEP_WEEK_DAYS:-7}
  MC_KEEP_MONTH_DAYS=${MC_KEEP_MONTH_DAYS:-30}
  MC_LOG_MAX=${MC_LOG_MAX:-10485760}
  local v
  for v in MC_BACKUP_INTERVAL MC_STATUS_INTERVAL MC_STOP_TIMEOUT MC_HOLD_TIMEOUT MC_RESTORE_TIMEOUT \
    MC_VERIFY_TIMEOUT MC_CMD_WAIT_TICKS MC_KEEP_WEEK_DAYS MC_KEEP_MONTH_DAYS MC_LOG_MAX; do
    require_match "$v" "${!v}" "$num"
  done
  require_match MC_POLL_INTERVAL "$MC_POLL_INTERVAL" "$dec"
  require_match MC_QUERY_TICK "$MC_QUERY_TICK" "$dec"
  ((MC_KEEP_WEEK_DAYS >= 1 && MC_KEEP_MONTH_DAYS > MC_KEEP_WEEK_DAYS)) || die "invalid MC_KEEP_WEEK_DAYS or MC_KEEP_MONTH_DAYS"

  MC_STATE=$MC_DATA/.mc-supervisor
  MC_TMP=$MC_DATA/.mc-tmp
  ONLINE_DIR=$MC_STATE/online
  CONSOLE_LOG=$MC_STATE/console.log
  CONSOLE_FIFO=$MC_STATE/console.in
  REQUESTS_DIR=$MC_CONTROL/requests
  RESULTS_DIR=$MC_CONTROL/results
  STATUS_FILE=$MC_CONTROL/status.json
  WORLD_DIR=$MC_DATA/worlds/$MC_LEVEL_NAME
  MC_GEN_FILE=$MC_DATA/.mc-world-gen
}

# Runtime state shared by the main loop (the console reader is a separate process
# and talks to it through files under MC_STATE).
HOLD_ACTIVE=0
SHUTDOWN_REQ=0
SHUTDOWN_REASON=""
SERVER_PID=""
CONSOLE_FD=""
STARTED_ISO=""
LAST_BACKUP_ISO=""
LAST_BACKUP_OK=true
LAST_BACKUP_TRY=0
VERIFY_ERR=""
CONSOLE_REPLY=""
BACKUP_MSG=""

#######################################################################################################################
# Privilege drop
#######################################################################################################################

drop_privileges() {
  [[ $EUID -eq 0 ]] || return 0
  [[ $MC_UID -ne 0 && $MC_GID -ne 0 ]] || die "MC_UID and MC_GID must not be 0"
  log "starting as root: preparing $MC_DATA for uid $MC_UID gid $MC_GID"
  mkdir -p "$MC_DATA"
  if [[ $(stat -c %u:%g "$MC_DATA") != "$MC_UID:$MC_GID" ]]; then
    chown -R "$MC_UID:$MC_GID" "$MC_DATA"
  fi
  log "dropping privileges (setpriv, no capabilities, no-new-privs)"
  exec setpriv --reuid="$MC_UID" --regid="$MC_GID" --clear-groups --inh-caps=-all --bounding-set=-all --no-new-privs -- \
    /bin/bash "${BASH_SOURCE[0]}"
}

#######################################################################################################################
# Backup verification and listing
#######################################################################################################################

# This level's backup archives (<level>-YYYYMMDDTHHMMSSZ.mcworld), newest first. Names carry a
# UTC timestamp, so name order is time order. Archives of any other level are ignored.
list_backups() { # dir
  local f re="^${MC_LEVEL_NAME}-[0-9]{8}T[0-9]{6}Z\.mcworld$"
  for f in "$1"/*.mcworld; do
    [[ -f $f ]] || continue
    f=${f##*/}
    [[ $f =~ $re ]] && printf '%s\n' "$f"
  done | sort -r
}

# True when a name is one of this level's archive names: <level>.mcworld, optionally with a
# timestamp. The one definition of that shape (seed listing and generation marker use it).
is_level_archive_name() { # name
  local re="^${MC_LEVEL_NAME}(-[0-9]{8}T[0-9]{6}Z)?\.mcworld$"
  [[ $1 =~ $re ]]
}

# Seed archives: <level>.mcworld, optionally with a timestamp. Newest first.
list_seeds() { # dir
  local f
  for f in "$1"/*.mcworld; do
    [[ -f $f ]] || continue
    f=${f##*/}
    if is_level_archive_name "$f"; then printf '%s\n' "$f"; fi
  done | sort -r
}

# The UTC timestamp inside an archive name; fails when there is none.
archive_key() { # name
  [[ $1 =~ -([0-9]{8}T[0-9]{6}Z)\.mcworld$ ]] && printf '%s' "${BASH_REMATCH[1]}"
}

# Generation marker: the name of the archive the local world is known to include. It lives on
# the local volume outside MC_STATE and is written after every restore and successful publish.
write_gen() { # archive-name
  local tmp
  tmp=$(mktemp "$MC_DATA/.mc-world-gen.XXXXXX") || return 1
  if printf '%s\n' "$1" >"$tmp" && mv -f -- "$tmp" "$MC_GEN_FILE"; then return 0; fi
  rm -f "$tmp"
  return 1
}

# Integrity of one archive: unzips cleanly, holds db/CURRENT and level.dat, no unsafe member paths.
verify_archive() { # file
  local f=$1 listing modes
  VERIFY_ERR=""
  if ! timeout "$MC_VERIFY_TIMEOUT" unzip -tqq "$f" >/dev/null 2>&1; then
    VERIFY_ERR="archive failed the zip integrity test"
    return 1
  fi
  if ! listing=$(timeout "$MC_VERIFY_TIMEOUT" unzip -Z1 "$f" 2>/dev/null); then
    VERIFY_ERR="cannot list archive"
    return 1
  fi
  if grep -Eq '(^/|(^|/)\.\.(/|$))' <<<"$listing"; then
    VERIFY_ERR="archive has unsafe member paths"
    return 1
  fi
  if ! modes=$(timeout "$MC_VERIFY_TIMEOUT" unzip -Z "$f" 2>/dev/null); then
    VERIFY_ERR="cannot read archive entry modes"
    return 1
  fi
  if grep -q '^l' <<<"$modes"; then
    VERIFY_ERR="archive holds symbolic links"
    return 1
  fi
  if ! grep -qx 'db/CURRENT' <<<"$listing"; then
    VERIFY_ERR="archive has no db/CURRENT"
    return 1
  fi
  if ! grep -qx 'level.dat' <<<"$listing"; then
    VERIFY_ERR="archive has no level.dat"
    return 1
  fi
}

# A backup is usable when its .sha256 matches and the archive verifies.
verify_backup() { # file
  local f=$1 want got
  VERIFY_ERR=""
  if [[ ! -f $f.sha256 ]]; then
    VERIFY_ERR="no .sha256 file"
    return 1
  fi
  want=$(cut -d' ' -f1 <"$f.sha256" | head -n1)
  if [[ ! $want =~ ^[0-9a-f]{64}$ ]]; then
    VERIFY_ERR="malformed .sha256 file"
    return 1
  fi
  got=$(sha256sum "$f" | cut -d' ' -f1)
  if [[ $got != "$want" ]]; then
    VERIFY_ERR="sha256 mismatch"
    return 1
  fi
  verify_archive "$f"
}

#######################################################################################################################
# Restore
#######################################################################################################################

extract_into_world() { # archive deadline-seconds
  local f=$1 budget=$2 tmp
  tmp=$MC_DATA/worlds/.restore-$$
  rm -rf "$tmp"
  mkdir -p "$tmp"
  if ! timeout "$budget" unzip -qq -o "$f" -d "$tmp"; then
    VERIFY_ERR="extraction failed or timed out"
    rm -rf "$tmp"
    return 1
  fi
  if [[ -n $(find "$tmp" -type l -print -quit) ]]; then
    VERIFY_ERR="extracted tree holds symbolic links"
    rm -rf "$tmp"
    return 1
  fi
  if [[ ! -f $tmp/db/CURRENT || ! -f $tmp/level.dat ]]; then
    VERIFY_ERR="extracted tree lacks db/CURRENT or level.dat"
    rm -rf "$tmp"
    return 1
  fi
  # An empty world directory would make mv nest the tree inside it: remove it first.
  if [[ -d $WORLD_DIR ]] && ! rmdir "$WORLD_DIR"; then
    VERIFY_ERR="cannot replace the existing world directory"
    rm -rf "$tmp"
    return 1
  fi
  if ! mv -T -- "$tmp" "$WORLD_DIR"; then
    VERIFY_ERR="cannot move the restored world into place"
    rm -rf "$tmp"
    return 1
  fi
}

# True when the share holds a verified archive of this level newer than the one the local
# world is known to include (the world moved to another node and back). Sets STALE_BY.
STALE_BY=""
STALE_FLOOR=""
world_is_stale() {
  local gen mkey c key
  STALE_BY="" STALE_FLOOR=""
  gen=""
  [[ ! -f $MC_GEN_FILE ]] || gen=$(head -n1 "$MC_GEN_FILE")
  if ! is_level_archive_name "$gen"; then
    warn "restore: no usable generation marker for the local world; keeping it"
    return 1
  fi
  mkey=$(archive_key "$gen" || true)
  STALE_FLOOR=$mkey
  while IFS= read -r c; do
    key=$(archive_key "$c") || continue
    [[ $key > $mkey ]] || return 1
    if verify_backup "$MC_BACKUPS/$c"; then
      STALE_BY=$c
      return 0
    fi
    warn "restore: $c is newer than the local world but unusable: $VERIFY_ERR"
  done < <(list_backups "$MC_BACKUPS")
  return 1
}

restore_world() {
  local stale rc=0 c
  if [[ -f $WORLD_DIR/level.dat ]]; then
    if ! world_is_stale; then
      log "restore: world $MC_LEVEL_NAME already on local disk, nothing to restore"
      return 0
    fi
    stale=$MC_DATA/worlds/.stale-$(date -u +%Y%m%dT%H%M%SZ)
    warn "restore: the local world is older than $STALE_BY on the share; moving it to ${stale##*/}"
    if ! mv -T -- "$WORLD_DIR" "$stale"; then
      log "FATAL restore: cannot move the stale local world aside"
      return 1
    fi
    restore_from_share "$STALE_FLOOR" || rc=$?
    if ((rc == 0)) && [[ ! -f $WORLD_DIR/level.dat ]]; then rc=1; fi
    if ((rc != 0)); then
      warn "restore: restoring $STALE_BY failed; putting the local world back"
      rm -rf "$WORLD_DIR"
      mv -T -- "$stale" "$WORLD_DIR" || log "FATAL restore: cannot put the local world back from ${stale##*/}"
      return 1
    fi
    # Keep only the newest stale copy (the one just made).
    while IFS= read -r c; do
      [[ $c == "$stale" ]] || rm -rf -- "$c"
    done < <(find "$MC_DATA/worlds" -mindepth 1 -maxdepth 1 -name '.stale-*' | sort)
    return 0
  fi
  restore_from_share
}

# With a floor (a marker timestamp) only archives newer than it are tried, and the seed is never used.
restore_from_share() { # [floor]
  local floor=${1:-} c deadline left key
  local -a cands seeds
  if [[ -d $WORLD_DIR && -n $(ls -A "$WORLD_DIR") ]]; then
    log "FATAL restore: $WORLD_DIR exists, is not empty and has no level.dat; refusing to touch it"
    return 1
  fi
  mkdir -p "$MC_DATA/worlds"
  rm -rf "$MC_DATA"/worlds/.restore-*
  deadline=$((SECONDS + MC_RESTORE_TIMEOUT))
  mapfile -t cands < <(list_backups "$MC_BACKUPS")
  if [[ -n $floor ]]; then
    local -a newer=()
    for c in "${cands[@]}"; do
      key=$(archive_key "$c" || true)
      [[ $key > $floor ]] && newer+=("$c")
    done
    cands=("${newer[@]}")
    ((${#cands[@]} > 0)) || return 1
  fi
  if ((${#cands[@]} > 0)); then
    log "restore: ${#cands[@]} backup(s) found, trying newest first (budget ${MC_RESTORE_TIMEOUT}s)"
    for c in "${cands[@]}"; do
      if ((SHUTDOWN_REQ)); then
        log "restore: shutdown requested, abandoning"
        return 1
      fi
      left=$((deadline - SECONDS))
      if ((left <= 0)); then
        log "FATAL restore: time budget exhausted before a usable backup was found"
        return 1
      fi
      if ! verify_backup "$MC_BACKUPS/$c"; then
        warn "restore: skipping $c: $VERIFY_ERR"
        continue
      fi
      left=$((deadline - SECONDS))
      ((left >= 30)) || left=30
      if extract_into_world "$MC_BACKUPS/$c" "$left"; then
        write_gen "$c" || warn "restore: cannot write the generation marker"
        log "restore: restored $MC_LEVEL_NAME from $c"
        return 0
      fi
      warn "restore: $c failed: $VERIFY_ERR"
    done
    log "FATAL restore: backups exist but none is usable; refusing to start a blank world"
    return 1
  fi
  mapfile -t seeds < <(list_seeds "$MC_BACKUPS/seed")
  if ((${#seeds[@]} > 0)); then
    log "restore: no backups; first boot from seed ${seeds[0]}"
    for c in "${seeds[@]}"; do
      if verify_archive "$MC_BACKUPS/seed/$c" && extract_into_world "$MC_BACKUPS/seed/$c" "$MC_RESTORE_TIMEOUT"; then
        write_gen "$c" || warn "restore: cannot write the generation marker"
        log "restore: seeded $MC_LEVEL_NAME from seed/$c"
        return 0
      fi
      warn "restore: seed $c unusable: $VERIFY_ERR"
    done
    log "FATAL restore: seed worlds exist but none is usable"
    return 1
  fi
  log "restore: no backups and no seed; the server will create a new world"
}

#######################################################################################################################
# Console: input through a FIFO the server's stdin reads, output captured to a rolling log
#######################################################################################################################

# Server console lines look like "[2026-11-27 04:09:19:375 INFO] Server started."
LOG_PREFIX_RE='^\[[0-9: .-]+ [A-Z]+\] ?'

# Called for every server output line, in the reader process.
parse_log_line() {
  local line=$1 name
  if [[ $line =~ \]\ Version:\ ([0-9][0-9.]*)$ && ! -e $MC_STATE/version ]]; then
    printf '%s\n' "${BASH_REMATCH[1]}" >"$MC_STATE/version"
  elif [[ $line == *"Server started."* ]]; then
    : >"$MC_STATE/ready"
  elif [[ $line =~ Player\ connected:\ ([^,]+),\ xuid: || $line =~ Player\ Spawned:\ (.+)\ xuid: ]]; then
    name=${BASH_REMATCH[1]}
    if player_name_ok "$name"; then : >"$ONLINE_DIR/$name"; fi
  elif [[ $line =~ Player\ disconnected:\ ([^,]+),\ xuid: ]]; then
    name=${BASH_REMATCH[1]}
    if player_name_ok "$name"; then
      rm -f "$ONLINE_DIR/$name"
      if [[ $(online_count) -eq 0 ]]; then : >"$MC_STATE/logout_pending"; fi
    fi
  fi
}

player_name_ok() {
  local n=$1
  [[ -n $n && ${#n} -le 64 && $n != .* && $n != */* && $n =~ ^[[:print:]]+$ ]]
}

console_reader() {
  local line
  while IFS= read -r line || [[ -n $line ]]; do
    printf '%s\n' "$line"
    printf '%s\n' "$line" >>"$CONSOLE_LOG"
    parse_log_line "$line"
  done
}

online_count() {
  local f n=0
  for f in "$ONLINE_DIR"/*; do
    [[ -e $f ]] && n=$((n + 1))
  done
  printf '%s\n' "$n"
}

online_names() { find "$ONLINE_DIR" -mindepth 1 -maxdepth 1 -printf '%f\n' | sort; }

is_online() { # name, case-insensitive
  local want=${1,,} n
  while IFS= read -r n; do
    [[ ${n,,} == "$want" ]] && return 0
  done < <(online_names)
  return 1
}

console_offset() { stat -c %s "$CONSOLE_LOG" 2>/dev/null || printf '0\n'; }
console_since() { tail -c "+$(($1 + 1))" "$CONSOLE_LOG" 2>/dev/null || true; }

# The only path to the server console. Every command is built from validated pieces;
# this is the last line of defence and refuses anything outside a small charset.
send_console() { # command
  local cmd=$1 re='^[A-Za-z0-9 "~@]+$'
  if [[ ! $cmd =~ $re ]]; then
    warn "refusing console input with unexpected characters"
    return 1
  fi
  printf '%s\n' "$cmd" >&"$CONSOLE_FD"
}

# Send a command and collect the server's reply. Sets CONSOLE_REPLY; returns 1 if the
# server answered with an ERROR line or the command was refused.
console_exec() { # command
  local cmd=$1 off lines="" i first
  off=$(console_offset)
  if ! send_console "$cmd"; then
    CONSOLE_REPLY="command refused"
    return 1
  fi
  for ((i = 0; i < MC_CMD_WAIT_TICKS; i++)); do
    sleep 0.25
    lines=$(console_since "$off")
    [[ -n $lines ]] && break
  done
  if [[ -n $lines ]]; then
    sleep 0.3
    lines=$(console_since "$off")
  fi
  if [[ -z $lines ]]; then
    CONSOLE_REPLY="sent, no reply from the server"
    return 0
  fi
  first=$(grep -m1 -E '^\[[0-9: .-]+ ERROR\]' <<<"$lines" || true)
  if [[ -n $first ]]; then
    CONSOLE_REPLY=$(sanitize "$(sed -E "s/$LOG_PREFIX_RE//" <<<"$first")")
    return 1
  fi
  CONSOLE_REPLY=$(sanitize "$(sed -E "s/$LOG_PREFIX_RE//" <<<"$lines" | head -n1)")
  return 0
}

rotate_console_log() {
  local size
  size=$(console_offset)
  if ((size > MC_LOG_MAX)); then
    mv -f "$CONSOLE_LOG" "$CONSOLE_LOG.1"
  fi
}

#######################################################################################################################
# save query parsing (BDS hot-backup contract)
#######################################################################################################################

# Reads console text on stdin. The server prints
#   Data saved. Files are now ready to be copied.
#   <world>/db/MANIFEST-000002:50, <world>/db/000003.log:156, <world>/level.dat:3038, ...
# Emits "path<TAB>length" per file. Returns 1 when the marker or the file list is missing
# (for example "A previous save has not been completed" while the hold is still settling).
parse_save_query() {
  local line seen=0 entry count=0 path len
  local -a parts
  while IFS= read -r line; do
    line=${line%$'\r'}
    if ((seen == 0)); then
      [[ $line == *"Data saved. Files are now ready to be copied."* ]] && seen=1
      continue
    fi
    [[ -n ${line//[[:space:]]/} ]] || continue
    line=$(sed -E "s/$LOG_PREFIX_RE//" <<<"$line")
    IFS=',' read -r -a parts <<<"$line"
    for entry in "${parts[@]}"; do
      entry=${entry#"${entry%%[![:space:]]*}"}
      entry=${entry%"${entry##*[![:space:]]}"}
      if [[ $entry =~ ^(.+):([0-9]+)$ ]]; then
        path=${BASH_REMATCH[1]}
        len=${BASH_REMATCH[2]}
        printf '%s\t%s\n' "$path" "$len"
        count=$((count + 1))
      else
        return 1
      fi
    done
    ((count > 0)) && return 0
    return 1
  done
  return 1
}

# A listed path must stay inside this world's directory.
safe_world_path() { # path
  local p=$1
  [[ $p == "$MC_LEVEL_NAME"/* ]] || return 1
  [[ $p != /* && $p != *$'\n'* ]] || return 1
  [[ $p != *"/../"* && $p != */.. && $p != ../* ]] || return 1
}

#######################################################################################################################
# Backups
#######################################################################################################################

resume_if_held() {
  local off i
  ((HOLD_ACTIVE)) || return 0
  HOLD_ACTIVE=0
  off=$(console_offset)
  send_console "save resume" || return 0
  for ((i = 0; i < 20; i++)); do
    sleep 0.25
    if grep -q "resumed" < <(console_since "$off"); then
      log "backup: save resume confirmed"
      return 0
    fi
  done
  warn "backup: no confirmation of save resume; check the server console output above"
}

# Hold writes, wait for the file list, copy each listed file truncated to its listed length.
hot_snapshot() { # dest-dir
  local dest=$1 off raw="" entries="" deadline i path len rel
  HOLD_ACTIVE=1
  send_console "save hold" || return 1
  deadline=$((SECONDS + MC_HOLD_TIMEOUT))
  while ((SECONDS < deadline)); do
    if ((SHUTDOWN_REQ)); then
      log "backup: shutdown requested, abandoning hot backup"
      return 1
    fi
    off=$(console_offset)
    send_console "save query" || return 1
    for ((i = 0; i < 8; i++)); do
      sleep "$MC_QUERY_TICK"
      if ((SHUTDOWN_REQ)); then
        log "backup: shutdown requested, abandoning hot backup"
        return 1
      fi
      raw=$(console_since "$off")
      if entries=$(parse_save_query <<<"$raw"); then
        break 2
      fi
      entries=""
    done
  done
  if [[ -z $entries ]]; then
    warn "backup: save query never produced a file list; raw output follows"
    printf '%s\n' "$raw" | tail -n 20 | while IFS= read -r line; do log "  raw: $(sanitize "$line" 300)"; done
    return 1
  fi
  while IFS=$'\t' read -r path len; do
    if ((SHUTDOWN_REQ)); then
      log "backup: shutdown requested, abandoning hot backup"
      return 1
    fi
    if ! safe_world_path "$path"; then
      warn "backup: unsafe path in save query output: $(sanitize "$path")"
      return 1
    fi
    rel=${path#"$MC_LEVEL_NAME"/}
    if [[ ! -f $MC_DATA/worlds/$path ]]; then
      warn "backup: listed file is missing: $rel"
      return 1
    fi
    mkdir -p "$(dirname "$dest/$rel")"
    head -c "$len" -- "$MC_DATA/worlds/$path" >"$dest/$rel"
    if [[ $(stat -c %s "$dest/$rel") -ne $len ]]; then
      warn "backup: $rel is shorter than its listed length $len"
      return 1
    fi
  done <<<"$entries"
  [[ -f $dest/db/CURRENT && -f $dest/level.dat ]] || {
    warn "backup: snapshot lacks db/CURRENT or level.dat"
    return 1
  }
}

# Zip a directory, verify, then place it in the backup share with a temp name and mv.
publish_backup() { # source-dir
  local src=$1 name tmp sum back
  name=${MC_LEVEL_NAME}-$(date -u +%Y%m%dT%H%M%SZ).mcworld
  while [[ -e $MC_BACKUPS/$name ]]; do
    sleep 1
    name=${MC_LEVEL_NAME}-$(date -u +%Y%m%dT%H%M%SZ).mcworld
  done
  mkdir -p "$MC_TMP"
  tmp=$MC_TMP/$name.tmp
  rm -f "$tmp"
  if ! nice -n 19 perl "$MC_ZIP" "$tmp" "$src"; then
    BACKUP_MSG="zip failed"
    rm -f "$tmp"
    return 1
  fi
  if ! verify_archive "$tmp"; then
    BACKUP_MSG="local archive failed verification: $VERIFY_ERR"
    rm -f "$tmp"
    return 1
  fi
  sum=$(sha256sum "$tmp" | cut -d' ' -f1)
  if ! cp -- "$tmp" "$MC_BACKUPS/.$name.part"; then
    BACKUP_MSG="copy to $MC_BACKUPS failed"
    rm -f "$tmp" "$MC_BACKUPS/.$name.part"
    return 1
  fi
  back=$(sha256sum "$MC_BACKUPS/.$name.part" | cut -d' ' -f1)
  if [[ $back != "$sum" ]]; then
    BACKUP_MSG="copy to $MC_BACKUPS differs from the local archive"
    rm -f "$tmp" "$MC_BACKUPS/.$name.part"
    return 1
  fi
  if ! mv -- "$MC_BACKUPS/.$name.part" "$MC_BACKUPS/$name"; then
    BACKUP_MSG="cannot move the archive into place in $MC_BACKUPS"
    rm -f "$tmp" "$MC_BACKUPS/.$name.part"
    return 1
  fi
  # An archive without its checksum is never usable (and would count as the newest for
  # retention), so every failure from here on removes it again.
  if ! printf '%s  %s\n' "$sum" "$name" >"$MC_BACKUPS/.$name.sha256.part"; then
    BACKUP_MSG="cannot write the checksum file in $MC_BACKUPS"
    rm -f "$tmp" "$MC_BACKUPS/$name" "$MC_BACKUPS/.$name.sha256.part" 2>/dev/null
    return 1
  fi
  if ! mv -- "$MC_BACKUPS/.$name.sha256.part" "$MC_BACKUPS/$name.sha256"; then
    BACKUP_MSG="cannot move the checksum file into place in $MC_BACKUPS"
    rm -f "$tmp" "$MC_BACKUPS/$name" "$MC_BACKUPS/.$name.sha256.part" 2>/dev/null
    return 1
  fi
  rm -f "$tmp"
  write_gen "$name" || warn "backup: cannot write the generation marker"
  BACKUP_MSG=$name
}

record_backup() { # rc
  if (($1 == 0)); then
    LAST_BACKUP_ISO=$(iso_now)
    LAST_BACKUP_OK=true
    log "backup: ok: $BACKUP_MSG"
    prune_backups "$BACKUP_MSG" || warn "backup: retention pruning failed"
  else
    LAST_BACKUP_OK=false
    warn "backup: FAILED: $BACKUP_MSG"
  fi
  LAST_BACKUP_TRY=$SECONDS
}

take_hot_backup() {
  local work=$MC_TMP/work rc=0
  log "backup: hot backup starting"
  write_status || true
  BACKUP_MSG="snapshot failed"
  rm -rf "$work"
  mkdir -p "$work"
  hot_snapshot "$work" || rc=1
  resume_if_held
  if ((rc != 0 && SHUTDOWN_REQ)); then
    # Abandoned for shutdown: not a backup failure; the cold backup follows.
    rm -rf "$work"
    return 1
  fi
  if ((rc == 0)); then
    publish_backup "$work" || rc=1
  fi
  rm -rf "$work"
  record_backup "$rc"
  write_status || true
  return "$rc"
}

# Server is stopped: archive the world directory as it is.
take_cold_backup() {
  local rc=0
  log "backup: cold backup starting"
  if [[ ! -f $WORLD_DIR/level.dat ]]; then
    BACKUP_MSG="no world on disk to back up"
    record_backup 1
    return 1
  fi
  publish_backup "$WORLD_DIR" || rc=1
  record_backup "$rc"
  return "$rc"
}

#######################################################################################################################
# Retention: exactly three slots. The newest backup (last night, and what a restore uses),
# the one closest to 7 days old, and the one closest to 30 days old. While nothing is that
# old yet, "closest" is simply the oldest available, so the slot still holds the earliest history.
#######################################################################################################################

# stdin: archive names. stdout: names to delete. Never selects the newest backup or the
# protected name (the archive just written). Names without a timestamp are never selected.
# Arguments: [protected-name [now-epoch-seconds]].
retention_select() {
  local protect=${1:-} now=${2:-} name ts age diff i
  [[ -n $now ]] || now=$(date -u +%s)
  local -a names=() ages=()
  local best7=-1 best30=-1 d7=0 d30=0 a7=0 a30=0
  while IFS= read -r name; do
    [[ $name =~ ^.+-([0-9]{4})([0-9]{2})([0-9]{2})T([0-9]{2})([0-9]{2})([0-9]{2})Z\.mcworld$ ]] || continue
    ts=$(date -u -d "${BASH_REMATCH[1]}-${BASH_REMATCH[2]}-${BASH_REMATCH[3]} ${BASH_REMATCH[4]}:${BASH_REMATCH[5]}:${BASH_REMATCH[6]}" +%s) || continue
    names+=("$name")
    ages+=("$((now - ts))")
  done < <(sort -r)
  ((${#names[@]} > 0)) || return 0
  for ((i = 0; i < ${#names[@]}; i++)); do
    age=${ages[i]}
    diff=$((age - MC_KEEP_WEEK_DAYS * 86400))
    diff=${diff#-}
    if ((best7 < 0 || diff < d7 || (diff == d7 && age > a7))); then best7=$i d7=$diff a7=$age; fi
    diff=$((age - MC_KEEP_MONTH_DAYS * 86400))
    diff=${diff#-}
    if ((best30 < 0 || diff < d30 || (diff == d30 && age > a30))); then best30=$i d30=$diff a30=$age; fi
  done
  for ((i = 0; i < ${#names[@]}; i++)); do
    ((i == 0 || i == best7 || i == best30)) && continue
    [[ ${names[i]} == "$protect" ]] && continue
    printf '%s\n' "${names[i]}"
  done
  return 0
}

# Applies the retention to the top level of the backup share. The seed directory is never touched.
prune_backups() { # [just-written-name [now-epoch-seconds]]
  local name
  while IFS= read -r name; do
    [[ -n $name ]] || continue
    log "retention: removing $name"
    rm -f -- "$MC_BACKUPS/$name" "$MC_BACKUPS/$name.sha256"
  done < <(list_backups "$MC_BACKUPS" | retention_select "${1:-}" "${2:-}")
  find "$MC_BACKUPS" -maxdepth 1 -name '.*.part' -mmin +1440 -delete 2>/dev/null || true
}

#######################################################################################################################
# Control spool
#######################################################################################################################

write_json_atomic() { # target ; json on stdin
  local target=$1 tmp
  # mktemp creates the file exclusively (O_EXCL), so a planted file or symlink at a guessable
  # name is never followed; the rename then replaces the target itself.
  tmp=$(mktemp "$(dirname "$target")/.$(basename "$target").XXXXXX") || return 1
  if cat >"$tmp" && chmod 644 "$tmp" && mv -f -- "$tmp" "$target"; then
    return 0
  fi
  rm -f "$tmp"
  return 1
}

write_result() { # id ok message
  local id=$1 ok=$2 msg
  msg=$(sanitize "$3" 300)
  jq -n --arg id "$id" --arg ok "$ok" --arg m "$msg" --arg ts "$(iso_now)" \
    '{id:$id, ok:($ok=="true"), message:$m, ts:$ts}' | write_json_atomic "$RESULTS_DIR/$id.json"
}

valid_gamertag() { # value
  local re='^[A-Za-z0-9 ]{1,16}$'
  [[ $1 =~ $re && $1 =~ [A-Za-z0-9] ]]
}

REQ_ID="" REQ_ACTION="" REQ_ARG="" REQ_ARG_NULL=0 REQ_BY="" REQ_ERR="" REQ_CMD="" REQ_KIND=""

# Strict structural validation. Sets the REQ_* globals; returns 1 and sets REQ_ERR on any problem.
# One jq run validates the file and, when it is valid, prints the fields (one per line; control
# characters are rejected, so no field can hold a newline).
parse_request() { # file
  local f=$1 out
  local -a lines
  REQ_ERR="" REQ_ID="" REQ_ACTION="" REQ_ARG="" REQ_ARG_NULL=0 REQ_BY=""
  if [[ $(stat -c %s "$f") -gt 4096 ]]; then
    REQ_ERR="request is too large"
    return 1
  fi
  if ! out=$(jq -rs '
      if length != 1 then "request must hold exactly one JSON document"
      else .[0] |
        if type != "object" then "request must be a JSON object"
        elif (.id | type) != "string" then "id must be a string"
        elif (.action | type) != "string" then "action must be a string"
        elif ((.arg | type) != "string" and (.arg | type) != "null") then "arg must be a string or null"
        elif (.requested_by | type) != "string" then "requested_by must be a string"
        elif (.ts | type) != "string" then "ts must be a string"
        elif ([.id, .action, .arg, .requested_by, .ts] | map(select(type == "string" and (contains("\u0000") or test("[\u0001-\u001f\u007f]")))) | length) > 0
          then "control characters are not allowed"
        elif (.requested_by | test("^[A-Za-z0-9._-]{1,64}$") | not)
          then "requested_by must be 1 to 64 letters, digits, dots, underscores or hyphens"
        else "", .id, .action, (.arg // ""), .requested_by, (if .arg == null then "1" else "0" end) end
      end' "$f" 2>/dev/null); then
    REQ_ERR="request is not valid JSON"
    return 1
  fi
  mapfile -t lines <<<"$out"
  if [[ -n ${lines[0]} ]]; then
    REQ_ERR=${lines[0]}
    return 1
  fi
  REQ_ID=${lines[1]}
  REQ_ACTION=${lines[2]}
  REQ_ARG=${lines[3]}
  REQ_BY=${lines[4]}
  REQ_ARG_NULL=${lines[5]}
}

# Maps a validated action and argument to a console command. Free text never reaches the console.
build_command() {
  REQ_CMD="" REQ_KIND=""
  case $REQ_ACTION in
    allowlist_add | allowlist_remove)
      if ((REQ_ARG_NULL)) || ! valid_gamertag "$REQ_ARG"; then
        REQ_ERR="arg must be a gamertag (letters, digits and spaces, 1 to 16 characters)"
        return 1
      fi
      REQ_KIND=console
      REQ_CMD="allowlist ${REQ_ACTION#allowlist_} \"$REQ_ARG\""
      ;;
    backup_now | restart)
      if ((!REQ_ARG_NULL)) && [[ -n $REQ_ARG ]]; then
        REQ_ERR="$REQ_ACTION takes no arg"
        return 1
      fi
      if [[ $REQ_ACTION == restart ]]; then REQ_KIND=restart; else REQ_KIND=backup; fi
      ;;
    set_time)
      case $REQ_ARG in
        day | noon | night | midnight) REQ_KIND=console REQ_CMD="time set $REQ_ARG" ;;
        *)
          REQ_ERR="arg must be one of day, noon, night, midnight"
          return 1
          ;;
      esac
      ;;
    set_weather)
      case $REQ_ARG in
        clear | rain | thunder) REQ_KIND=console REQ_CMD="weather $REQ_ARG" ;;
        *)
          REQ_ERR="arg must be one of clear, rain, thunder"
          return 1
          ;;
      esac
      ;;
    set_spawn_here)
      if ((REQ_ARG_NULL)) || ! valid_gamertag "$REQ_ARG"; then
        REQ_ERR="arg must be the gamertag of an online player"
        return 1
      fi
      if ! is_online "$REQ_ARG"; then
        REQ_ERR="that player is not online"
        return 1
      fi
      REQ_KIND=console
      REQ_CMD="execute as \"$REQ_ARG\" at @s run setworldspawn ~ ~ ~"
      ;;
    *)
      REQ_ERR="unknown action"
      return 1
      ;;
  esac
}

handle_request() { # file
  local f=$1 base id
  base=${f##*/}
  id=${base%.json}
  if [[ ! $id =~ ^[A-Za-z0-9_-]{1,64}$ ]]; then
    warn "control: dropping request with unusable file name"
    rm -f -- "$f"
    return 0
  fi
  if [[ -e $RESULTS_DIR/$id.json ]]; then
    log "control: $id already answered, removing the request"
    rm -f -- "$f"
    return 0
  fi
  if ! parse_request "$f"; then
    warn "control: $id rejected: $REQ_ERR"
    write_result "$id" false "$REQ_ERR" || warn "control: cannot write result for $id"
    rm -f -- "$f"
    return 0
  fi
  if [[ $REQ_ID != "$id" ]]; then
    warn "control: $id rejected: id does not match the file name"
    write_result "$id" false "id does not match the file name" || true
    rm -f -- "$f"
    return 0
  fi
  if ! build_command; then
    warn "control: $id ($(sanitize "$REQ_ACTION" 64)) rejected: $REQ_ERR"
    write_result "$id" false "$REQ_ERR" || true
    rm -f -- "$f"
    return 0
  fi
  log "control: $id $(sanitize "$REQ_ACTION" 64) by $(sanitize "$REQ_BY" 64)"
  case $REQ_KIND in
    console)
      if console_exec "$REQ_CMD"; then
        write_result "$id" true "$CONSOLE_REPLY" || true
      else
        write_result "$id" false "$CONSOLE_REPLY" || true
      fi
      ;;
    backup)
      if take_hot_backup; then
        write_result "$id" true "backup written: $BACKUP_MSG" || true
      else
        write_result "$id" false "backup failed: $BACKUP_MSG" || true
      fi
      ;;
    restart)
      write_result "$id" true "restarting: the server stops, backs up and starts again" || true
      SHUTDOWN_REQ=1
      SHUTDOWN_REASON=restart
      ;;
  esac
  rm -f -- "$f"
}

process_requests() {
  local f
  while IFS= read -r f; do
    [[ -n $f ]] || continue
    handle_request "$REQUESTS_DIR/$f"
    write_status || true
    ((SHUTDOWN_REQ)) && break
  done < <(find "$REQUESTS_DIR" -maxdepth 1 -type f -name '*.json' ! -name '.*' -printf '%T@ %f\n' 2>/dev/null | sort -n | cut -d' ' -f2-)
  return 0
}

#######################################################################################################################
# Status
#######################################################################################################################

server_version() {
  local v f
  if [[ -s $MC_STATE/version ]]; then
    head -n1 "$MC_STATE/version"
    return
  fi
  for f in "$MC_DATA"/bedrock_server-*; do
    [[ -e $f ]] || continue
    v=${f##*/bedrock_server-}
    printf '%s\n' "$v"
    return
  done
  printf 'unknown\n'
}

allowlist_names() {
  local out
  if [[ -f $MC_DATA/allowlist.json ]] &&
    out=$(jq -c '[.[]? | .name? | strings]' "$MC_DATA/allowlist.json" 2>/dev/null); then
    printf '%s\n' "$out"
  else
    printf '[]\n'
  fi
}

write_status() {
  local online allow
  online=$(online_names | jq -Rn '[inputs]')
  allow=$(allowlist_names)
  jq -n --argjson online "$online" --argjson allow "$allow" --arg ver "$(server_version)" \
    --arg lb "$LAST_BACKUP_ISO" --arg ok "$LAST_BACKUP_OK" --arg started "$STARTED_ISO" --arg now "$(iso_now)" \
    '{online:$online, allowlist:$allow, server_version:$ver,
      last_backup:(if $lb == "" then null else $lb end), last_backup_ok:($ok == "true"),
      started:$started, updated:$now}' | write_json_atomic "$STATUS_FILE"
}

latest_backup_iso() {
  local name d t
  name=$(list_backups "$MC_BACKUPS" | head -n1 || true)
  [[ -n $name ]] || return 0
  if [[ $name =~ -([0-9]{8})T([0-9]{6})Z\.mcworld$ ]]; then
    d=${BASH_REMATCH[1]}
    t=${BASH_REMATCH[2]}
    printf '%s-%s-%sT%s:%s:%sZ\n' "${d:0:4}" "${d:4:2}" "${d:6:2}" "${t:0:2}" "${t:2:2}" "${t:4:2}"
  fi
}

#######################################################################################################################
# Server lifecycle
#######################################################################################################################

on_signal() {
  if ((SHUTDOWN_REQ == 0)); then
    SHUTDOWN_REQ=1
    SHUTDOWN_REASON=signal
  fi
}

on_exit() {
  resume_if_held || true
}

init_dirs() {
  umask 022
  mkdir -p "$MC_DATA"
  rm -rf "$MC_STATE" "$MC_TMP"
  mkdir -p "$ONLINE_DIR" "$MC_TMP"
  : >"$CONSOLE_LOG"
  local d
  for d in "$MC_BACKUPS" "$MC_CONTROL"; do
    [[ -d $d && -w $d ]] || die "$d is missing or not writable by uid $(id -u)"
  done
  mkdir -p "$REQUESTS_DIR" "$RESULTS_DIR" || die "cannot create the control spool under $MC_CONTROL"
}

start_server() {
  mkfifo "$CONSOLE_FIFO"
  exec {CONSOLE_FD}<>"$CONSOLE_FIFO"
  cd "$MC_DATA"
  log "starting the server through $MC_ENTRY"
  "$MC_ENTRY" <&"$CONSOLE_FD" > >(console_reader) 2>&1 &
  SERVER_PID=$!
}

graceful_stop() { # reason; sets SERVER_STATUS
  local reason=$1 i forced=0
  SERVER_STATUS=0
  log "shutdown: $reason: stopping the server"
  resume_if_held
  if kill -0 "$SERVER_PID" 2>/dev/null; then
    send_console stop || true
    for ((i = 0; i < MC_STOP_TIMEOUT; i++)); do
      kill -0 "$SERVER_PID" 2>/dev/null || break
      sleep 1
    done
    if kill -0 "$SERVER_PID" 2>/dev/null; then
      warn "shutdown: server still running after ${MC_STOP_TIMEOUT}s, killing it"
      kill -KILL "$SERVER_PID" 2>/dev/null || true
      forced=1
    fi
  fi
  wait "$SERVER_PID" 2>/dev/null || SERVER_STATUS=$?
  rm -f "${ONLINE_DIR:?}"/* 2>/dev/null || true
  if ((forced)); then
    warn "shutdown: skipping the cold backup because the server was killed; the last hot backup stands"
  else
    take_cold_backup || true
  fi
  write_status || true
}

main_loop() {
  local last_status=0 now
  LAST_BACKUP_TRY=$SECONDS
  while kill -0 "$SERVER_PID" 2>/dev/null; do
    ((SHUTDOWN_REQ)) && return 0
    if [[ -e $MC_STATE/ready ]]; then
      process_requests || warn "control: request processing error"
      if ((!SHUTDOWN_REQ)); then
        if [[ -e $MC_STATE/logout_pending ]]; then
          rm -f "$MC_STATE/logout_pending"
          if [[ $(online_count) -eq 0 ]]; then
            log "backup: last player left"
            take_hot_backup || true
          fi
        elif [[ $(online_count) -gt 0 ]] && ((SECONDS - LAST_BACKUP_TRY >= MC_BACKUP_INTERVAL)); then
          take_hot_backup || true
        fi
      fi
    else
      LAST_BACKUP_TRY=$SECONDS
    fi
    now=$SECONDS
    if ((now - last_status >= MC_STATUS_INTERVAL)); then
      write_status || warn "status: cannot write $STATUS_FILE"
      last_status=$now
    fi
    rotate_console_log || true
    sleep "$MC_POLL_INTERVAL" &
    wait $! || true
  done
}

main() {
  load_config
  drop_privileges
  log "supervisor $MC_SUPERVISOR_VERSION up as uid $(id -u) gid $(id -g), level $MC_LEVEL_NAME"
  init_dirs
  STARTED_ISO=$(iso_now)
  LAST_BACKUP_ISO=$(latest_backup_iso || true)
  trap on_signal TERM INT
  trap on_exit EXIT
  restore_world || exit 1
  if ((SHUTDOWN_REQ)); then
    log "shutdown requested before the server started"
    exit 0
  fi
  start_server
  write_status || warn "status: cannot write $STATUS_FILE"
  main_loop
  if ((SHUTDOWN_REQ)); then
    graceful_stop "$SHUTDOWN_REASON"
    log "exiting with status $SERVER_STATUS"
    [[ $SHUTDOWN_REASON == restart ]] && exit 0
    exit "$SERVER_STATUS"
  fi
  SERVER_STATUS=0
  wait "$SERVER_PID" 2>/dev/null || SERVER_STATUS=$?
  warn "the server process exited on its own with status $SERVER_STATUS"
  rm -f "${ONLINE_DIR:?}"/* 2>/dev/null || true
  write_status || true
  exit "$SERVER_STATUS"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  main "$@"
fi
