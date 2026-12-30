#!/bin/sh
. /scripts/lib.sh

if [ "$GDRIVE_ENABLED" != "yes" ]; then
  log "GDrive-Ziel deaktiviert (BACKUP_TARGET_GDRIVE=no) - prune uebersprungen"
  exit 0
fi

restic_unlock
log "forget + prune nur fuer GDrive-Repo (daily=${KEEP_DAILY:-7} weekly=${KEEP_WEEKLY:-4} monthly=${KEEP_MONTHLY:-12} yearly=${KEEP_YEARLY:-3})"
restic -r "$GDRIVE_REPO" forget \
  --keep-daily "${KEEP_DAILY:-7}" \
  --keep-weekly "${KEEP_WEEKLY:-4}" \
  --keep-monthly "${KEEP_MONTHLY:-12}" \
  --keep-yearly "${KEEP_YEARLY:-3}" \
  --prune

log "S3-Repos: kein clientseitiges Prune (Object Lock COMPLIANCE, append-only rclone-Kopie)"
log "prune finished"
