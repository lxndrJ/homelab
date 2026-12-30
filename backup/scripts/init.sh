#!/bin/sh
. /scripts/lib.sh

require_backup_target

if [ "$GDRIVE_ENABLED" = "yes" ]; then
  remote=${RCLONE_REMOTE:-gdrive}
  log "checking rclone remote '$remote'"
  rclone lsd "$remote:" --max-depth 1 $RCLONE_NET_FLAGS >/dev/null || die "rclone remote '$remote' not reachable (check config/rclone.conf and token)"

  if restic -r "$GDRIVE_REPO" snapshots >/dev/null 2>&1; then
    log "GDrive restic repository already initialized"
  else
    log "initializing GDrive restic repository at $GDRIVE_REPO"
    restic -r "$GDRIVE_REPO" init
  fi
fi

if [ "$S3_ENABLED" = "yes" ]; then
  s3remote=${S3_RCLONE_REMOTE:-hetzner}
  log "checking rclone remote '$s3remote'"
  rclone lsd "$s3remote:" --max-depth 1 $RCLONE_NET_FLAGS >/dev/null || die "rclone remote '$s3remote' not reachable (check config/rclone.conf and S3 credentials)"

  mkdir -p "$S3_LOCAL_REPO"
  if [ -f "$S3_LOCAL_REPO/config" ]; then
    log "local S3 restic repository already initialized at $S3_LOCAL_REPO"
  else
    log "initializing local S3 restic repository at $S3_LOCAL_REPO"
    restic -r "$S3_LOCAL_REPO" init
  fi
fi

if [ "$GDRIVE_ENABLED" = "yes" ]; then
  restic -r "$GDRIVE_REPO" snapshots --compact || true
fi
if [ "$S3_ENABLED" = "yes" ]; then
  restic -r "$S3_LOCAL_REPO" snapshots --compact || true
fi
log "init OK"
