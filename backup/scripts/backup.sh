#!/bin/sh
. /scripts/lib.sh

require_backup_target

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
  # Dump erst in eine Temp-Datei: bei einem Abbruch bleibt kein halbes .sql
  # liegen, das spaeter irrtuemlich gesichert wuerde.
  tmp="$out.tmp"
  case "$db_type" in
    postgres)
      if [ -n "$db_password" ]; then
        docker exec -e PGPASSWORD="$db_password" "$container" pg_dumpall -U "$db_user" > "$tmp" || { rm -f "$tmp"; return 1; }
      else
        docker exec "$container" pg_dumpall -U "$db_user" > "$tmp" || { rm -f "$tmp"; return 1; }
      fi
      ;;
    mariadb)
      if [ -n "$db_password" ]; then
        docker exec -e MARIADB_PWD="$db_password" "$container" mariadb-dump -u "$db_user" --all-databases > "$tmp" || { rm -f "$tmp"; return 1; }
      else
        docker exec "$container" mariadb-dump -u "$db_user" --all-databases > "$tmp" || { rm -f "$tmp"; return 1; }
      fi
      ;;
    mysql)
      if [ -n "$db_password" ]; then
        docker exec -e MYSQL_PWD="$db_password" "$container" mysqldump -u "$db_user" --all-databases > "$tmp" || { rm -f "$tmp"; return 1; }
      else
        docker exec "$container" mysqldump -u "$db_user" --all-databases > "$tmp" || { rm -f "$tmp"; return 1; }
      fi
      ;;
    *)
      die "unknown db type '$db_type'"
      ;;
  esac
  mv "$tmp" "$out"
}

backup_source() {
  repo=$1
  tag=$2
  src=$3
  log "backing up $src (repo: $repo, tag: $tag)"
  extra=""
  [ -f "/config/excludes/$tag.txt" ] && extra="--exclude-file /config/excludes/$tag.txt"
  # extra ist absichtlich unquoted (0 oder 1 exclude-Argumente)
  restic -r "$repo" backup "$src" --tag "$tag" --exclude-file /config/excludes/global.txt $extra || {
    log "restic backup fehlgeschlagen: $src (Tag '$tag')"
    return 1
  }
}

# Quelle pruefen und in ALLE aktivierten restic-Repos sichern (GDrive + S3).
# Ein Fehler pro Repo wird einzeln notiert, die uebrigen Ziele laufen weiter.
# Rueckgabe ist immer 0: Fehler laufen ausschliesslich ueber note_failure.
backup_source_all() {
  tag=$1
  src=$2
  critical=$3   # "critical" = fehlender Pfad gilt als Lauf-Fehler
  if [ ! -d "$src" ]; then
    if [ "$critical" = "critical" ]; then
      log "CRITICAL source fehlt: $src (Tag '$tag')"
      note_failure "$tag"
      return 0
    fi
    log "skip $src (Tag '$tag', nicht gemountet/leer)"
    return 0
  fi
  if [ -z "$(ls -A "$src" 2>/dev/null)" ]; then
    log "skip $src (Tag '$tag', Verzeichnis leer)"
    return 0
  fi
  if [ "$S3_ENABLED" = "yes" ]; then
    backup_source "$S3_LOCAL_REPO" "$tag" "$src" || note_failure "$tag-s3"
  fi
  if [ "$GDRIVE_ENABLED" = "yes" ]; then
    backup_source "$GDRIVE_REPO" "$tag" "$src" || note_failure "$tag-gdrive"
  fi
}

# --- Fehlerbehandlung -------------------------------------------------------
# Ein fehlgeschlagenes Ziel (z. B. GDrive-Token abgelaufen) darf die uebrigen
# Ziele nicht blockieren: FAILURES sammelt die Namen, der Lauf wird am Ende
# trotzdem als fehlgeschlagen beendet (systemd -> keine Frische-Metrik ->
# Alert). "die" bleibt fuer Vorbedingungen, ohne die gar nichts geht.
FAILURES=""
note_failure() {
  FAILURES="${FAILURES}${FAILURES:+ }$1"
  log "ERROR: Ziel '$1' fehlgeschlagen - die uebrigen Ziele werden weiter gesichert"
}

# --- DB-Dumps (auf alle aktivierten Ziele) ---
dump_db "${IMMICH_DB_CONTAINER:-}" "${IMMICH_DB_TYPE:-postgres}" "${IMMICH_DB_USER:-postgres}" "${IMMICH_DB_PASSWORD:-}" "$DUMPS/immich/immich-postgres.sql" || note_failure immich-db-dump
dump_db "${PAPERLESS_DB_CONTAINER:-}" "${PAPERLESS_DB_TYPE:-postgres}" "${PAPERLESS_DB_USER:-paperless}" "${PAPERLESS_DB_PASSWORD:-}" "$DUMPS/paperless/paperless-postgres.sql" || note_failure paperless-db-dump

if ls "$DUMPS/immich"/*.sql >/dev/null 2>&1; then
  backup_source_all immich-db "$DUMPS/immich" optional
else
  log "skip immich db dump (none created)"
fi

if ls "$DUMPS/paperless"/*.sql >/dev/null 2>&1; then
  backup_source_all paperless-db "$DUMPS/paperless" optional
else
  log "skip paperless db dump (none created)"
fi

# --- Datenquellen: ALLE Quellen auf ALLE aktivierten Ziele ---
backup_source_all immich /data/immich critical
backup_source_all paperless /data/paperless critical
backup_source_all n8n /data/n8n critical
backup_source_all baukasten-queue /data/baukasten-queue optional
backup_source_all traefik /data/traefik critical
backup_source_all vm-config /data/vm-config optional
backup_source_all vms /data/vms optional

# --- Lokales S3-restic-Repo nach Hetzner S3 kopieren (append-only, kein Loeschen) ---
if [ "$S3_ENABLED" = "yes" ]; then
  if [ ! -f "$S3_LOCAL_REPO/config" ]; then
    die "local S3 restic repo not initialized: $S3_LOCAL_REPO (init.sh ausfuehren)"
  fi
  log "copying local restic repo to $S3_REMOTE"
  rclone copy "$S3_LOCAL_REPO" "$S3_REMOTE" \
    --exclude 'locks/*' --exclude 'tmp/*' --create-empty-src-dirs $S3_LOCK_FLAGS $RCLONE_NET_FLAGS \
    || note_failure s3-copy
fi

# --- Nextcloud AIO: verschluesseltes Borg-Repo auf alle aktivierten Ziele kopieren ---
if [ ! -d /data/aio-borg ]; then
  log "CRITICAL AIO-Borg-Repo fehlt: /data/aio-borg"
  note_failure aio-borg
elif [ -f /data/aio-borg/aio-lockfile ]; then
  log "AIO-Borg-Backup laeuft noch (aio-lockfile vorhanden) - Copy uebersprungen"
  note_failure aio-borg-lockfile
else
  if [ "$S3_ENABLED" = "yes" ]; then
    log "copying Nextcloud AIO Borg repo to $AIO_BORG_REMOTE"
    rclone copy /data/aio-borg "$AIO_BORG_REMOTE" \
      --exclude 'aio-lockfile' --exclude 'lock.*' --create-empty-src-dirs $S3_LOCK_FLAGS $RCLONE_NET_FLAGS \
      || note_failure aio-borg-copy-s3
  fi
  if [ "$GDRIVE_ENABLED" = "yes" ]; then
    log "copying Nextcloud AIO Borg repo to $AIO_BORG_GDRIVE_REMOTE"
    rclone copy /data/aio-borg "$AIO_BORG_GDRIVE_REMOTE" \
      --exclude 'aio-lockfile' --exclude 'lock.*' --create-empty-src-dirs $RCLONE_NET_FLAGS \
      || note_failure aio-borg-copy-gdrive
  fi
fi

if [ "$GDRIVE_ENABLED" = "yes" ]; then
  log "snapshots (GDrive):"
  restic -r "$GDRIVE_REPO" snapshots --compact || log "GDrive-Snapshots nicht lesbar"
fi
if [ "$S3_ENABLED" = "yes" ]; then
  log "snapshots (S3 lokal):"
  restic -r "$S3_LOCAL_REPO" snapshots --compact || log "S3-Snapshots nicht lesbar"
fi

if [ -n "$FAILURES" ]; then
  log "backup finished WITH FAILURES: $FAILURES"
  exit 1
fi
log "backup finished"
