#!/bin/sh
. /scripts/lib.sh

require_backup_target

restic_unlock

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
    # Leeres Verzeichnis bei einer critical-Quelle ist praktisch immer ein
    # ausgehaengter/kaputter Mount - ohne Meldung ginge die Quelle still
    # verloren (derselbe Fall wie aio-borg-empty). Optionale Quellen
    # (baukasten-queue, vm-config, vms) duerfen dagegen leer sein.
    if [ "$critical" = "critical" ]; then
      log "CRITICAL source ist leer: $src (Tag '$tag', Mount pruefen)"
      note_failure "$tag-empty"
      return 0
    fi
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

# --- Datenquellen (restic auf alle aktivierten Ziele) ---
# Immich ist bewusst NICHT dabei: Fotos gehen per rclone crypt direkt nach
# S3 (kein Dedup-Gewinn bei vorkomprimierten Medien, siehe lib.sh) und per
# restic nur nach GDrive. DB-Backups erzeugen die Apps selbst, der Stack
# macht keine docker-exec-Dumps mehr (kein docker.sock im Container).
backup_source_all paperless /data/paperless critical
backup_source_all n8n /data/n8n critical
backup_source_all baukasten-queue /data/baukasten-queue optional
backup_source_all traefik /data/traefik critical
# OpenWebUI (DB mit Chats/Nutzern/Prompts unter /opt/open-webui/data) und
# SearXNG-Konfiguration. Beide optional: wenn ein Stack umzieht oder entfaellt,
# wird die Quelle still uebersprungen statt jeden Lauf kippen zu lassen.
backup_source_all open-webui /data/open-webui optional
backup_source_all searxng /data/searxng optional

# --- NFS-Mount-Praesenz (opt-in per NFS_MARKER) -------------------------------
# /data/vm-config und /data/vms kommen per NFS vom KVM-Host. Faellt der Mount
# weg (Reboot vor NFS, Server down, falsche fstab), sieht der Container ein
# leeres LOKALES Verzeichnis - und weil beide Tags optional sind, wuerde das
# still uebersprungen: kein VM-Config-Backup, aber auch kein Fehler. Der Marker
# ist eine Datei, die auf dem NFS-SERVER liegt und deshalb nur bei haengendem
# Mount sichtbar ist.
# Einrichtung: NFS_MARKER=.nfs-ok in backup/.env setzen UND auf dem KVM-Host
#   sudo touch /srv/vm-backups/.nfs-ok /srv/vzdump/.nfs-ok
# Leer (Default) = Pruefung aus, z. B. wenn beide Verzeichnisse lokal liegen.
if [ -n "${NFS_MARKER:-}" ]; then
  if [ -d /data/vm-config ] && [ ! -f "/data/vm-config/$NFS_MARKER" ]; then
    log "CRITICAL /data/vm-config ohne Marker '$NFS_MARKER' - NFS-Mount vom KVM-Host fehlt?"
    note_failure vm-config-mount
  fi
  if [ -d /data/vms ] && [ ! -f "/data/vms/$NFS_MARKER" ]; then
    log "CRITICAL /data/vms ohne Marker '$NFS_MARKER' - NFS-Mount vom KVM-Host fehlt?"
    note_failure vms-mount
  fi
fi

backup_source_all vm-config /data/vm-config optional

# --- VM-Image-Dumps: nur sichern, wenn der Export-Job fertig ist --------------
# libvirt-vm-backup.sh schreibt qemu-img-Ausgaben nach DUMP_DIR (als .partial +
# atomarer rename) und legt waehrend des Laufs scratch-<vm>/ mit NBD-Scratch-
# Dateien an. Ein Backup mitten im Lauf wuerde eine unvollstaendige qcow2
# sichern, ohne dass irgendetwas es meldet: 'vms' ist nur ein optionales Tag,
# und die vm_dump-Frische-Metrik wird erst nach Job-Ende geschrieben.
# -maxdepth 2 ist Pflicht: die mtime eines scratch-<vm>/-Verzeichnisses aendert
# sich nur beim Anlegen/Loeschen von Eintraegen - geschrieben wird in die
# .scratch-Dateien eine Ebene tiefer.
# Erste Sicherung ist der fruehe Timer (00:30), diese Pruefung die zweite.
# Die mtimes kommen per NFS vom KVM-Host: Uhren muessen synchron sein (NTP),
# sonst ist der Guard zu lasch (KVM-Host hinter Docker-Host) oder zu streng.
VM_DUMP_QUIET_MINUTES="${VM_DUMP_QUIET_MINUTES:-10}"
case "$VM_DUMP_QUIET_MINUTES" in
  ''|*[!0-9]*)
    # Nicht-numerischer Wert liesse find -mmin abbrechen; 2>/dev/null wuerde
    # den Fehler schlucken und der Guard waere still ausser Kraft (fail-open).
    log "WARN VM_DUMP_QUIET_MINUTES ungueltig ('$VM_DUMP_QUIET_MINUTES') - Guard nutzt 10 Minuten"
    VM_DUMP_QUIET_MINUTES=10
    ;;
esac
if [ -d /data/vms ] &&
   [ -n "$(find /data/vms -maxdepth 2 -mmin -"$VM_DUMP_QUIET_MINUTES" 2>/dev/null | head -n 1)" ]; then
  log "CRITICAL VM-Dump laeuft noch (Eintrag in /data/vms juenger als $VM_DUMP_QUIET_MINUTES min) - Tag 'vms' wird uebersprungen"
  note_failure vm-dump-laeuft
else
  backup_source_all vms /data/vms optional
fi

# --- Paperless-Export (document_exporter, enthaelt DB-Inhalte) ---
# Der Export ist die DB-Sicherung von Paperless. Ohne ihn fehlt im Restore
# der komplette Dokumentenbestand inkl. Metadaten. PAPERLESS_EXPORT_DIR leer
# in der .env = Export nicht eingerichtet (dann nur Warnung, kein Fehler).
if [ -n "${PAPERLESS_EXPORT_DIR:-}" ]; then
  backup_source_all paperless-export /data/paperless-export optional
  if ! dir_has_recent_file /data/paperless-export 2; then
    log "CRITICAL Paperless-Export fehlt oder aelter als 2 Tage (document_exporter-Cron pruefen)"
    note_failure paperless-export
  fi
else
  log "skip Paperless-Export (PAPERLESS_EXPORT_DIR nicht gesetzt)"
fi

# --- Immich: GDrive per restic, S3 per rclone crypt (ohne Staging-Repo) ---
# Immich erzeugt seine DB-Dumps selbst (Verwaltung > Einstellungen >
# Database Dump Settings: taeglich, keep 30); sie liegen in
# UPLOAD_LOCATION/backups und wandern mit den Dateien auf beide Ziele.
if [ ! -d /data/immich ] || [ -z "$(ls -A /data/immich 2>/dev/null)" ]; then
  log "CRITICAL Immich-Quelle fehlt oder leer: /data/immich (HDD-Mount pruefen)"
  note_failure immich
else
  if [ "$GDRIVE_ENABLED" = "yes" ]; then
    backup_source "$GDRIVE_REPO" immich /data/immich || note_failure immich-gdrive
  fi
  if [ "$S3_ENABLED" = "yes" ]; then
    log "copying Immich to S3 via rclone crypt '$IMMICH_S3_CRYPT_DEST' (kein Staging)"
    rclone copy /data/immich "$IMMICH_S3_CRYPT_DEST" \
      --exclude-file /config/excludes/immich.txt --create-empty-src-dirs \
      $S3_LOCK_FLAGS $RCLONE_NET_FLAGS \
      || note_failure immich-s3-copy
  fi
  if ! dir_has_recent_file /data/immich/backups 2; then
    log "CRITICAL Immich-DB-Dump fehlt oder aelter als 2 Tage (Database Dump Settings pruefen)"
    note_failure immich-db-dump
  fi
fi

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
elif [ -z "$(ls -A /data/aio-borg 2>/dev/null)" ]; then
  # Leer = ausgehaengter/kaputter HDD-Mount. Ohne diese Pruefung wuerde ein
  # leerer Ordner still als "gesichert" durchgehen (backup_source_all skippt
  # leere Quellen bewusst), die Offsite-Kopie waere aber veraltet.
  log "CRITICAL AIO-Borg-Repo ist leer: /data/aio-borg (HDD-Mount pruefen)"
  note_failure aio-borg-empty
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
  # Frische des Borg-Repos: AIO schreibt bei jedem Lauf index.N/hints.N/
  # integrity.N/nonce. Ohne diese Pruefung schiebt der Stack still eine uralte
  # Kopie auf beide Offsite-Ziele und alles sieht gruen aus - Realbeispiel
  # 01/2027: letzter AIO-Backup-Stand 13.12., entdeckt erst beim Inventar,
  # waehrend die taeglichen Copy-Laeufe munter weiterliefen.
  if ! dir_has_recent_file /data/aio-borg 2; then
    log "CRITICAL AIO-Borg-Repo ist aelter als 2 Tage - der AIO-Backup laeuft nicht (Port 8080 > Backup & update: Zeitplan, Fehler, Backup-Verzeichnis)"
    note_failure aio-borg-stale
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
