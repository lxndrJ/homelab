#!/bin/sh
. /scripts/lib.sh

DUMPS=/data/staging/dumps
mkdir -p "$DUMPS/immich" "$DUMPS/paperless"

restic_unlock

dump_db() {
  container=$1
  db_type=$2
  db_user=$3
  db_password=$4
  out=$5
  if [ -z "$container" ]; then
    log "no db container configured, skipping $out"
    return 0
  fi
  log "dumping database from container '$container' to $out"
  case "$db_type" in
    postgres)
      if [ -n "$db_password" ]; then
        docker exec -e PGPASSWORD="$db_password" "$container" pg_dumpall -U "$db_user" > "$out"
      else
        docker exec "$container" pg_dumpall -U "$db_user" > "$out"
      fi
      ;;
    mariadb)
      if [ -n "$db_password" ]; then
        docker exec -e MARIADB_PWD="$db_password" "$container" mariadb-dump -u "$db_user" --all-databases > "$out"
      else
        docker exec "$container" mariadb-dump -u "$db_user" --all-databases > "$out"
      fi
      ;;
    mysql)
      if [ -n "$db_password" ]; then
        docker exec -e MYSQL_PWD="$db_password" "$container" mysqldump -u "$db_user" --all-databases > "$out"
      else
        docker exec "$container" mysqldump -u "$db_user" --all-databases > "$out"
      fi
      ;;
    *)
      die "unknown db type '$db_type'"
      ;;
  esac
}

backup_source() {
  repo=$1
  tag=$2
  src=$3
  critical=$4   # "critical" = fehlender Pfad bricht den Lauf ab
  if [ ! -d "$src" ]; then
    if [ "$critical" = "critical" ]; then
      die "CRITICAL source fehlt: $src (Tag '$tag') - Backup abgebrochen"
    fi
    log "skip $src (Tag '$tag', nicht gemountet/leer)"
    return 0
  fi
  if [ -z "$(ls -A "$src" 2>/dev/null)" ]; then
    log "skip $src (Tag '$tag', Verzeichnis leer)"
    return 0
  fi
  log "backing up $src (repo: $repo, tag: $tag)"
  extra=""
  [ -f "/config/excludes/$tag.txt" ] && extra="--exclude-file /config/excludes/$tag.txt"
  # extra ist absichtlich unquoted (0 oder 1 exclude-Argumente)
  restic -r "$repo" backup "$src" --tag "$tag" --exclude-file /config/excludes/global.txt $extra
}

# --- DB-Dumps: Immich nach GDrive, Paperless nach S3 ---
dump_db "${IMMICH_DB_CONTAINER:-}" "${IMMICH_DB_TYPE:-postgres}" "${IMMICH_DB_USER:-postgres}" "${IMMICH_DB_PASSWORD:-}" "$DUMPS/immich/immich-postgres.sql"
dump_db "${PAPERLESS_DB_CONTAINER:-}" "${PAPERLESS_DB_TYPE:-postgres}" "${PAPERLESS_DB_USER:-paperless}" "${PAPERLESS_DB_PASSWORD:-}" "$DUMPS/paperless/paperless-postgres.sql"

if ls "$DUMPS/immich"/*.sql >/dev/null 2>&1; then
  backup_source "$GDRIVE_REPO" immich-db "$DUMPS/immich" optional
else
  log "skip immich db dump (none created)"
fi

if ls "$DUMPS/paperless"/*.sql >/dev/null 2>&1; then
  backup_source "$S3_LOCAL_REPO" paperless-db "$DUMPS/paperless" optional
else
  log "skip paperless db dump (none created)"
fi

# --- Datenquellen ---
# Immich (Daten auf HDD) -> Google Drive
backup_source "$GDRIVE_REPO" immich /data/immich critical

# Uebrige VM-/Anwendungsdaten -> lokales restic-Repo fuer Hetzner S3
backup_source "$S3_LOCAL_REPO" paperless /data/paperless critical
backup_source "$S3_LOCAL_REPO" n8n /data/n8n critical
backup_source "$S3_LOCAL_REPO" baukasten-queue /data/baukasten-queue optional
backup_source "$S3_LOCAL_REPO" traefik /data/traefik critical
backup_source "$S3_LOCAL_REPO" vm-config /data/vm-config optional
backup_source "$S3_LOCAL_REPO" vms /data/vms optional

# --- Lokales S3-restic-Repo nach Hetzner S3 kopieren (append-only, kein Loeschen) ---
if [ ! -f "$S3_LOCAL_REPO/config" ]; then
  die "local S3 restic repo not initialized: $S3_LOCAL_REPO (init.sh ausfuehren)"
fi
log "copying local restic repo to $S3_REMOTE"
rclone copy "$S3_LOCAL_REPO" "$S3_REMOTE" \
  --exclude 'locks/*' --exclude 'tmp/*' --create-empty-src-dirs $S3_LOCK_FLAGS

# --- Nextcloud AIO: verschluesseltes Borg-Repo von der HDD nach S3 kopieren ---
if [ ! -d /data/aio-borg ]; then
  die "CRITICAL AIO-Borg-Repo fehlt: /data/aio-borg"
fi
if [ -f /data/aio-borg/aio-lockfile ]; then
  die "AIO-Borg-Backup laeuft noch (aio-lockfile vorhanden) - Copy abgebrochen"
fi
log "copying Nextcloud AIO Borg repo to $AIO_BORG_REMOTE"
rclone copy /data/aio-borg "$AIO_BORG_REMOTE" \
  --exclude 'aio-lockfile' --exclude 'lock.*' --create-empty-src-dirs $S3_LOCK_FLAGS

log "snapshots (GDrive):"
restic -r "$GDRIVE_REPO" snapshots --compact
log "snapshots (S3 lokal):"
restic -r "$S3_LOCAL_REPO" snapshots --compact
log "backup finished"
