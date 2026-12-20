#!/bin/sh
. /scripts/lib.sh

DUMPS=/data/staging/dumps
mkdir -p "$DUMPS"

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
  tag=$1
  src=$2
  critical=$3   # "critical" = fehlender Pfad bricht den Lauf ab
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
  log "backing up $src (tag: $tag)"
  extra=""
  [ -f "/config/excludes/$tag.txt" ] && extra="--exclude-file /config/excludes/$tag.txt"
  restic backup "$src" --tag "$tag" --exclude-file /config/excludes/global.txt $extra
}

# --- DB-Dumps (Immich, Paperless) ---
dump_db "${IMMICH_DB_CONTAINER:-}" "${IMMICH_DB_TYPE:-postgres}" "${IMMICH_DB_USER:-postgres}" "${IMMICH_DB_PASSWORD:-}" "$DUMPS/immich-postgres.sql"
dump_db "${PAPERLESS_DB_CONTAINER:-}" "${PAPERLESS_DB_TYPE:-postgres}" "${PAPERLESS_DB_USER:-paperless}" "${PAPERLESS_DB_PASSWORD:-}" "$DUMPS/paperless-postgres.sql"

if ls "$DUMPS"/*.sql >/dev/null 2>&1; then
  log "backing up db dumps"
  restic backup "$DUMPS" --tag db
else
  log "skip db dumps (none created)"
fi

# --- Nextcloud AIO: fertiges Borg-Repo (Uhrzeit im AIO < 03:00 setzen!) ---
backup_source aio-borg /data/aio-borg critical

# --- Datenquellen ---
backup_source immich /data/immich critical
backup_source paperless /data/paperless critical
backup_source n8n /data/n8n critical
backup_source baukasten-queue /data/baukasten-queue optional
backup_source traefik /data/traefik critical

# --- VM-Konfiguration und VM-Dumps ---
backup_source vm-config /data/vm-config optional
backup_source vms /data/vms optional

log "snapshots:"
restic snapshots --compact
log "backup finished"
