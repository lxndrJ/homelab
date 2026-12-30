#!/bin/sh
. /scripts/lib.sh

restic_unlock
if [ "$GDRIVE_ENABLED" = "yes" ]; then
  log "checking GDrive restic repository"
  restic -r "$GDRIVE_REPO" check --read-data-subset=5%
fi
if [ "$S3_ENABLED" = "yes" ]; then
  log "checking local S3 restic repository"
  restic -r "$S3_LOCAL_REPO" check --read-data-subset=5%
fi
log "check finished"
