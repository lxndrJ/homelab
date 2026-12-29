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

# Google Drive: restic direkt ueber rclone (kein Object Lock noetig)
GDRIVE_REPO="${RESTIC_REPOSITORY_GDRIVE:-rclone:${RCLONE_REMOTE:-gdrive}:${RCLONE_PATH:-homelab-backups}}"

# Hetzner S3: restic-Repo lokal, danach rclone copy auf den Object-Lock-Bucket.
# restic darf nicht direkt auf einen COMPLIANCE-Bucket schreiben, weil es
# Lock-Dateien anlegt und wieder loescht.
S3_LOCAL_REPO="${S3_LOCAL_REPO:-/data/s3-repo}"
S3_REMOTE="${S3_RCLONE_REMOTE:-hetzner}:${S3_RCLONE_PATH:-homelab-backups/restic}"
AIO_BORG_REMOTE="${S3_RCLONE_REMOTE:-hetzner}:${AIO_BORG_S3_PATH:-homelab-backups/nextcloud-aio-borg}"
S3_OBJECT_LOCK_DAYS="${S3_OBJECT_LOCK_DAYS:-30}"
# Object-Lock-Header beim Upload (sorgt auch fuer Content-MD5).
# Unquoted verwenden: S3_LOCK_FLAGS
S3_LOCK_FLAGS="--s3-object-lock-mode COMPLIANCE --s3-object-lock-retain-until-date ${S3_OBJECT_LOCK_DAYS}d"

restic_unlock() {
  restic -r "$GDRIVE_REPO" unlock --remove-all >/dev/null 2>&1 || true
  if [ -d "$S3_LOCAL_REPO" ]; then
    restic -r "$S3_LOCAL_REPO" unlock --remove-all >/dev/null 2>&1 || true
  fi
}
