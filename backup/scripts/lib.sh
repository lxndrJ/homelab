#!/bin/sh
set -eu

log() {
  printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"
}

die() {
  log "ERROR: $*"
  exit 1
}

if [ -z "${RESTIC_PASSWORD_FILE:-}" ] || [ ! -f "$RESTIC_PASSWORD_FILE" ]; then
  die "RESTIC_PASSWORD_FILE missing: ${RESTIC_PASSWORD_FILE:-unset}"
fi
if [ -z "${RCLONE_CONFIG:-}" ] || [ ! -f "$RCLONE_CONFIG" ]; then
  die "RCLONE_CONFIG missing: ${RCLONE_CONFIG:-unset}"
fi

# Backup-Ziele: ALLE Quellen gehen auf alle aktivierten Ziele. Beide Ziele sind
# per .env einzeln abschaltbar (BACKUP_TARGET_GDRIVE / BACKUP_TARGET_S3, z. B.
# wenn das GDrive-Kontingent endet). Alles ausser "yes" bedeutet deaktiviert;
# deaktivierte Ziele werden in allen Skripten uebersprungen und duerfen den
# Lauf NICHT als Fehler markieren.
normalize_switch() {
  case "$1" in
    yes|Yes|YES|y|1) echo yes ;;
    *) echo no ;;
  esac
}
GDRIVE_ENABLED=$(normalize_switch "${BACKUP_TARGET_GDRIVE:-yes}")
S3_ENABLED=$(normalize_switch "${BACKUP_TARGET_S3:-yes}")

require_backup_target() {
  if [ "$GDRIVE_ENABLED" != "yes" ] && [ "$S3_ENABLED" != "yes" ]; then
    die "kein Backup-Ziel aktiviert (BACKUP_TARGET_GDRIVE/BACKUP_TARGET_S3 in der .env)"
  fi
}

# Google Drive: restic direkt ueber rclone (kein Object Lock noetig);
# klassische restic-Retention per prune.sh (KEEP_*).
GDRIVE_REPO="${RESTIC_REPOSITORY_GDRIVE:-rclone:${RCLONE_REMOTE:-gdrive}:${RCLONE_PATH:-homelab-backups}}"

# Hetzner S3: restic-Repo lokal, danach rclone copy auf den Object-Lock-Bucket.
# restic darf nicht direkt auf einen COMPLIANCE-Bucket schreiben, weil es
# Lock-Dateien anlegt und wieder loescht.
S3_LOCAL_REPO="${S3_LOCAL_REPO:-/data/s3-repo}"
S3_REMOTE="${S3_RCLONE_REMOTE:-hetzner}:${S3_RCLONE_PATH:-homelab-backups/restic}"
AIO_BORG_REMOTE="${S3_RCLONE_REMOTE:-hetzner}:${AIO_BORG_S3_PATH:-homelab-backups/nextcloud-aio-borg}"
# Borg-Repo zusaetzlich als Datei-Kopie nach GDrive (rclone copy wie beim S3-Weg)
AIO_BORG_GDRIVE_REMOTE="${RCLONE_REMOTE:-gdrive}:${RCLONE_PATH:-homelab-backups}/nextcloud-aio-borg"
S3_OBJECT_LOCK_DAYS="${S3_OBJECT_LOCK_DAYS:-30}"
# Object-Lock-Header beim Upload (sorgt auch fuer Content-MD5).
# Unquoted verwenden: S3_LOCK_FLAGS
S3_LOCK_FLAGS="--s3-object-lock-mode COMPLIANCE --s3-object-lock-retain-until-date ${S3_OBJECT_LOCK_DAYS}d"

# Immich geht NICHT ueber das lokale restic-Repo nach S3: Fotos sind
# vorkomprimiert (kein Dedup-Gewinn) und das Staging-Repo wuerde die HDD
# mit einer zweiten Kopie belegen. Stattdessen direkter rclone copy mit
# Verschluesselung ueber die crypt-Remote; der Zielpfad steckt in deren
# Konfiguration ([immich-crypt] remote = hetzner:homelab-backups/immich).
IMMICH_S3_CRYPT_DEST="${IMMICH_S3_CRYPT_REMOTE:-immich-crypt}:"

# rclone-Robustheit: Connection-/IO-Timeouts und Retries, damit ein haengender
# Remote-Aufruf (S3/GDrive) den Lauf nicht unbegrenzt blockiert. RCLONE_BWLIMIT
# (z. B. "20M", leer = unlimitiert) schuetzt den Uplink im Backup-Fenster.
# Unquoted verwenden: RCLONE_NET_FLAGS
RCLONE_NET_FLAGS="--contimeout 30s --timeout 5m --retries 3 --low-level-retries 10"
if [ -n "${RCLONE_BWLIMIT:-}" ]; then
  RCLONE_NET_FLAGS="$RCLONE_NET_FLAGS --bwlimit $RCLONE_BWLIMIT"
else
  # rclone liest RCLONE_*-Env-Variablen zusaetzlich selbst: ein LEERES
  # RCLONE_BWLIMIT (compose setzt die Variable immer, Default "") bricht
  # jeden rclone-Aufruf mit "Invalid value ... --bwlimit" ab - auch wenn
  # hier gar kein Flag gesetzt wuerde. Leere Variable daher entfernen,
  # kein Subprocess (rclone, restic-rclone-Backend) darf sie sehen.
  unset RCLONE_BWLIMIT
fi

# Frische-Check fuer App-erzeugte Dumps/Exporte (Immich-DB-Dumps,
# Paperless-Export): Die Apps erzeugen ihre DB-Backups selbst, der Stack
# kopiert nur Dateien. Rueckgabe 0 = mindestens eine Datei juenger als $2
# Tage; 1 = Verzeichnis fehlt oder alles aelter. Der Aufrufer entscheidet
# ueber note_failure (Busybox-find, Ganzzahl-Tage).
dir_has_recent_file() {
  [ -d "$1" ] || return 1
  [ -n "$(find "$1" -type f -mtime -"$2" 2>/dev/null | head -n 1)" ]
}

restic_unlock() {
  if [ "$GDRIVE_ENABLED" = "yes" ]; then
    restic -r "$GDRIVE_REPO" unlock --remove-all >/dev/null 2>&1 || true
  fi
  if [ "$S3_ENABLED" = "yes" ] && [ -d "$S3_LOCAL_REPO" ]; then
    restic -r "$S3_LOCAL_REPO" unlock --remove-all >/dev/null 2>&1 || true
  fi
}
