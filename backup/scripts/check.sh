#!/bin/sh
. /scripts/lib.sh

restic_unlock
log "checking GDrive restic repository"
restic -r "$GDRIVE_REPO" check --read-data-subset=5%
log "checking local S3 restic repository"
restic -r "$S3_LOCAL_REPO" check --read-data-subset=5%
log "check finished"
