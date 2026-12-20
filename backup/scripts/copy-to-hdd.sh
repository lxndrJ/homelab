#!/bin/sh
# Kopiert Snapshots vom Google-Drive-Repo in das Zweit-Repo auf der HDD
# (NFS-Share der Storj-VM, siehe README). Nur die Tags aus COPY_TAGS -
# 'aio-borg' liegt bereits auf einer eigenen HDD und wird geskippt.
. /scripts/lib.sh

SOURCE_REPO="rclone:${RCLONE_REMOTE:-gdrive}:${RCLONE_PATH:-homelab-backups}"
TARGET_REPO="${HDD_REPO:-/data/target-hdd/homelab-backups}"

if [ ! -d /data/target-hdd ]; then
  die "hdd target not mounted (/data/target-hdd) - NFS-Share pruefen (storj-vm laeuft?)"
fi
mkdir -p "$TARGET_REPO"

if [ ! -f "$TARGET_REPO/config" ]; then
  log "initialising secondary restic repository on hdd"
  restic -r "$TARGET_REPO" init
fi

TAGFLAGS=""
IFS=","
for t in ${COPY_TAGS:-immich,paperless,n8n,traefik,vm-config,vms,db}; do
  TAGFLAGS="$TAGFLAGS --tag $t"
done
unset IFS

log "copying snapshots: gdrive -> hdd (tags: ${COPY_TAGS:-immich,paperless,n8n,traefik,vm-config,vms,db})"
restic copy --repo2 "$TARGET_REPO" --password-file2 /run/secrets/restic_password $TAGFLAGS

log "pruning secondary repository (hdd)"
restic -r "$TARGET_REPO" forget \
  --keep-daily "${KEEP_DAILY:-7}" --keep-weekly "${KEEP_WEEKLY:-4}" \
  --keep-monthly "${KEEP_MONTHLY:-12}" --keep-yearly "${KEEP_YEARLY:-3}" \
  --prune

restic -r "$TARGET_REPO" snapshots --compact
log "hdd copy finished"
