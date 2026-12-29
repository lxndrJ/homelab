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

case "$repo" in
  gdrive) restic -r "$GDRIVE_REPO" snapshots "$@" ;;
  s3) restic -r "$S3_LOCAL_REPO" snapshots "$@" ;;
esac
