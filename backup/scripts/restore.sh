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

# Temporaeres Verzeichnis fuer die S3-Repo-Kopie (nur bei "restore.sh s3").
# /tmp liegt im Writable-Layer des Containers und ist oft knapp bemessen -
# fuer einen grossen Restore auf einen Host-Pfad legen:
#   RESTORE_TMP_DIR=/restore/tmp   (nutzt das rw gemountete RESTORE_DIR)
# oder ein eigenes Volume in docker-compose.yml mounten.
RESTORE_TMP_DIR="${RESTORE_TMP_DIR:-/tmp}"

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
    mkdir -p "$RESTORE_TMP_DIR" 2>/dev/null ||
      die "RESTORE_TMP_DIR nicht anlegbar: $RESTORE_TMP_DIR"
    TMP_REPO=$(mktemp -d "$RESTORE_TMP_DIR/s3-restore-repo.XXXXXX")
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
