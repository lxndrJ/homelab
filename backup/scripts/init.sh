#!/bin/sh
. /scripts/lib.sh

require_backup_target

if [ "$GDRIVE_ENABLED" = "yes" ]; then
  remote=${RCLONE_REMOTE:-gdrive}
  log "checking rclone remote '$remote'"
  rclone lsd "$remote:" --max-depth 1 $RCLONE_PROBE_FLAGS >/dev/null || die "rclone remote '$remote' not reachable (check config/rclone.conf and token)"

  # Zielpfade pruefen, bevor restic Daten schickt: ein Objekt am Pfad laesst
  # jeden spaeteren Copy abbrechen. Pfade immer ohne 'rclone:'-Prefix angeben
  # (das ist nur das Backend von restic, rclone selbst kennt 'fs:path').
  check_rclone_target "${GDRIVE_REPO#rclone:}" || die "GDrive-Zielpfad ungeeignet: ${GDRIVE_REPO#rclone:} (README 'Fehlerbilder aus dem Log')"
  check_rclone_target "$AIO_BORG_GDRIVE_REMOTE" || die "GDrive-Zielpfad ungeeignet: $AIO_BORG_GDRIVE_REMOTE (README 'Fehlerbilder aus dem Log')"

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
  rclone lsd "$s3remote:" --max-depth 1 $RCLONE_PROBE_FLAGS >/dev/null || die "rclone remote '$s3remote' not reachable (check config/rclone.conf and S3 credentials)"

  # Dieselbe Pruefung wie bei GDrive, fuer die drei Daten-Praefixe des Buckets
  # (restic-Repo, AIO-Borg-Kopie, Immich-crypt-Ziel). Das vierte Praefix
  # ('strato/') kommt unten separat, nur wenn der Pull-Job eingerichtet ist.
  for ziel in "$S3_REMOTE" "$AIO_BORG_REMOTE" "$IMMICH_S3_CRYPT_DEST"; do
    check_rclone_target "$ziel" || die "S3-Zielpfad ungeeignet: $ziel (README 'Fehlerbilder aus dem Log')"
  done

  # VPS-Ziel nur, wenn der Pull-Job eingerichtet ist - sonst wuerde init ein
  # Praefix anmeckern, den nie jemand beschreibt (Muster wie in vps-backup.sh).
  if [ -n "${VPS_STRATO_SSH:-}" ]; then
    check_rclone_target "$VPS_S3_DEST" \
      || die "VPS-Zielpfad ungeeignet: $VPS_S3_DEST (README 'Fehlerbilder aus dem Log')"
  fi

  mkdir -p "$S3_LOCAL_REPO"
  if [ -f "$S3_LOCAL_REPO/config" ]; then
    log "local S3 restic repository already initialized at $S3_LOCAL_REPO"
  else
    log "initializing local S3 restic repository at $S3_LOCAL_REPO"
    restic -r "$S3_LOCAL_REPO" init
  fi
fi

# Was init NICHT zusicert: die Pruefung erkennt nur "Objekt am Zielpfad". Ein
# falsches crypt-Passwort oder eine fehlende [immich-crypt]-Section taucht nur
# als Hinweis auf - der Befund koennte den Erstlauf blockieren, bevor ueberhaupt
# Daten fliegen, und die Erreichbarkeit der Remotes wird oben separat geprueft.
# Der Nachweis dafuer ist restore-check.sh (Readback durch immich-crypt).
if [ "$GDRIVE_ENABLED" = "yes" ]; then
  restic -r "$GDRIVE_REPO" snapshots --compact || true
fi
if [ "$S3_ENABLED" = "yes" ]; then
  restic -r "$S3_LOCAL_REPO" snapshots --compact || true
fi
log "init OK"
