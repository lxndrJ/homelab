#!/bin/sh
. /scripts/lib.sh

case "${1:-gdrive}" in
  gdrive|s3)
    repo=$1
    shift
    ;;
  *)
    repo=gdrive
    ;;
esac

SNAP=${1:-latest}
TARGET=${2:-/restore}
INCLUDE=${3:-}

mkdir -p "$TARGET"

case "$repo" in
  gdrive)
    log "restoring snapshot '$SNAP' from GDrive to $TARGET${INCLUDE:+ (include: $INCLUDE)}"
    if [ -n "$INCLUDE" ]; then
      restic -r "$GDRIVE_REPO" restore "$SNAP" --target "$TARGET" --include "$INCLUDE"
    else
      restic -r "$GDRIVE_REPO" restore "$SNAP" --target "$TARGET"
    fi
    ;;
  s3)
    log "copying S3 restic repo to a temporary local directory"
    TMP_REPO=$(mktemp -d /tmp/s3-restore-repo.XXXXXX)
    rclone copy "$S3_REMOTE" "$TMP_REPO" --exclude 'locks/*' --exclude 'tmp/*' $RCLONE_NET_FLAGS
    log "restoring snapshot '$SNAP' from S3 copy to $TARGET${INCLUDE:+ (include: $INCLUDE)}"
    if [ -n "$INCLUDE" ]; then
      restic -r "$TMP_REPO" restore "$SNAP" --target "$TARGET" --include "$INCLUDE"
    else
      restic -r "$TMP_REPO" restore "$SNAP" --target "$TARGET"
    fi
    rm -rf "$TMP_REPO"
    ;;
esac

log "restore finished -> $TARGET"
