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

  # Repo-Pruefung: 'cat config' liest genau ein Objekt und prueft damit
  # Existenz UND Passwort. 'snapshots' dagegen listet den ganzen Ordner, und
  # restics Kind-rclone haelt sich dabei an kein eigenes Budget (README
  # 'Fehlerbilder aus dem Log') - dazu harte_grenze, damit ein Pacer-Sturm
  # nicht lautlos bis TimeoutStartSec laeuft.
  # Zuweisung nie direkt stehen lassen: lib.sh setzt 'set -eu', ein
  # fehlgeschlagenes restic wuerde init.sh hier sofort und ohne Meldung
  # beenden. Deshalb rc in der else-Abzweigung holen (Muster wie
  # check_rclone_target).
  if _ic_out=$(harte_grenze 300 restic -r "$GDRIVE_REPO" cat config 2>&1); then
    _ic_rc=0
  else
    _ic_rc=$?
  fi
  case "$_ic_rc" in
    0)
      log "GDrive restic repository already initialized"
      ;;
    124)
      # Die letzten Zeilen behalten: bei einem sitzenden Retry steckt darin der
      # Grund (Kontingent, 500, Netz) - ohne sie waere der Timeout nur eine Uhr.
      die "GDrive restic repository nicht lesbar: Timeout nach 300 s, letzter Stand: $(printf '%s\n' "$_ic_out" | tail -n 3)"
      ;;
    *)
      case "$_ic_out" in
        *"does not exist"*|*"IsNotExist"*|*"not a restic repository"*|*"no such file"*)
          log "initializing GDrive restic repository at $GDRIVE_REPO"
          harte_grenze 300 restic -r "$GDRIVE_REPO" init \
            || die "GDrive restic init fehlgeschlagen: $GDRIVE_REPO"
          ;;
        *)
          # restic schreibt den Kind-rclone voll mit (bei Kontingent-Fehlern
          # Dutzende Zeilen) - die letzten vier Zeilen enthalten den Grund.
          die "GDrive restic repository nicht lesbar: $(printf '%s\n' "$_ic_out" | tail -n 4)"
          ;;
      esac
      ;;
  esac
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
