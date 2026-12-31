#!/bin/sh
# Monatlicher Restore-/Offsite-Nachweis (Hiscox CyberClear).
# check.sh prueft nur die Repo-Integritaet; dieses Skript beantwortet die
# andere Frage: Kommen die Daten aus den EXTERNEN Kopien wirklich zurueck?
#
# Drei Stufen, von billig zu gruendlich:
#   1. echter Restore aus dem GDrive-restic-Repo (kleiner Tag) mit
#      "restic restore --verify" - vergleicht jede restaurierte Datei gegen
#      den Hash aus dem Index, ist also ein vollwertiger Restore-Test
#   2. Vollstaendigkeit jeder Offsite-Kopie per "rclone check --one-way
#      --size-only" (LIST ohne Download): S3-restic-Repo, AIO-Borg auf S3 und
#      GDrive, VPS-Staging
#   3. Byte-Stichproben, die wirklich ueber S3 zurueckgelesen werden:
#      Datenpacks des lokalen S3-Repos (sha256-Vergleich lokal/remote) und
#      eine Datei durch die crypt-Remote immich-crypt (beweist S3-Lesezugriff
#      UND dass die crypt-Passwoerter noch stimmen)
#
# Aufruf: cd backup && docker compose run --rm backup /scripts/restore-check.sh
# Fehlermuster wie backup.sh: Einzelfehler per note_failure sammeln, die
# uebrigen Pruefungen laufen weiter, am Ende exit 1. Deaktivierte Ziele
# (BACKUP_TARGET_*) sind KEIN Fehler und werden still uebersprungen.
. /scripts/lib.sh

require_backup_target

# Kleinster "critical"-Tag fuer den echten Restore (Traefik-Config: wenige KB,
# aber ohne sie ist kein einziger Dienst erreichbar).
RESTORE_CHECK_TAG="${RESTORE_CHECK_TAG:-traefik}"
# Anzahl Datenpacks, die fuer den Byte-Vergleich aus S3 zurueckgelesen werden
# (ein Pack ~16 MiB; mehr Packs = mehr Vertrauen, mehr Traffic).
RESTORE_CHECK_S3_PACKS="${RESTORE_CHECK_S3_PACKS:-1}"
# Wie viel vom Immich-DB-Dump zurueckgelesen wird (entschluesselt).
RESTORE_CHECK_HEAD_BYTES="${RESTORE_CHECK_HEAD_BYTES:-64k}"

FAILURES=""
note_failure() {
  FAILURES="${FAILURES}${FAILURES:+ }$1"
  log "ERROR: Pruefung '$1' fehlgeschlagen - die uebrigen Pruefungen laufen weiter"
}

# Arbeitsverzeichnis fuer Restore- und Byte-Stichproben. Wie bei restore.sh per
# RESTORE_TMP_DIR auf einen Host-Pfad legbar (/tmp = Container-Writable-Layer,
# bei knapper Groesse z. B. RESTORE_TMP_DIR=/restore/tmp setzen).
RESTORE_TMP_DIR="${RESTORE_TMP_DIR:-/tmp}"
mkdir -p "$RESTORE_TMP_DIR" 2>/dev/null ||
  die "RESTORE_TMP_DIR nicht anlegbar: $RESTORE_TMP_DIR"
WORK_DIR=$(mktemp -d "$RESTORE_TMP_DIR/restore-check.XXXXXX")
# EXIT faengt auch "die" und Abbrueche ein; doppeltes Aufraeumen ist harmlos.
cleanup() { rm -rf "$WORK_DIR"; }
trap cleanup EXIT

# Vollstaendigkeit einer Offsite-Kopie pruefen: alle Dateien der Quelle muessen
# im Ziel vorhanden sein und dieselbe Groesse haben. --one-way, weil die Ziele
# append-only sind und deshalb aeltere/ueberzaehlige Dateien enthalten duerfen.
# Zusaetzliche rclone-Flags kommen als Argumente 4..n (z. B. --exclude).
offsite_complete() {
  name=$1
  src=$2
  dest=$3
  shift 3
  if [ ! -d "$src" ]; then
    log "CRITICAL Quelle fuer Offsite-Check fehlt: $src ($name)"
    note_failure "offsite-$name"
    return 0
  fi
  log "offsite check: $name ($src -> $dest)"
  # $RCLONE_NET_FLAGS ist absichtlich unquoted (siehe lib.sh)
  if rclone check --one-way --size-only "$src" "$dest" "$@" $RCLONE_NET_FLAGS; then
    log "offsite check ok: $name"
  else
    note_failure "offsite-$name"
  fi
}

# Einzelne Datei byte-genau gegen die Offsite-Kopie pruefen: rclone cat holt
# die Datei zurueck, sha256 wird verglichen. Der Exit-Status von rclone wird
# explizit geprueft - in einer Pipeline zu sha256sum ginge er verloren und ein
# Download-Fehler kaeme als Hash des Leerstrings an (nicht von einer echten
# Byte-Abweichung zu unterscheiden).
byte_check() {
  name=$1
  local_file=$2
  remote_url=$3
  if [ ! -f "$local_file" ]; then
    log "WARN byte check uebersprungen: $local_file fehlt lokal ($name)"
    return 0
  fi
  log "byte check: $name <- $remote_url"
  if ! rclone cat "$remote_url" $RCLONE_NET_FLAGS > "$WORK_DIR/byte-check.bin" 2>/dev/null; then
    log "CRITICAL $name liess sich nicht zuruecklesen (rclone cat auf $remote_url fehlgeschlagen)"
    note_failure "$name"
    return 0
  fi
  sum_local=$(sha256sum "$local_file" | cut -d' ' -f1)
  sum_remote=$(sha256sum "$WORK_DIR/byte-check.bin" | cut -d' ' -f1)
  rm -f "$WORK_DIR/byte-check.bin"
  if [ "$sum_local" = "$sum_remote" ]; then
    log "byte check ok: $name (sha256 identisch)"
  else
    log "CRITICAL sha256 von $name weicht ab (lokal: $sum_local, Offsite: $sum_remote)"
    note_failure "$name"
  fi
}

# --- 1. Echter Restore aus GDrive (restic --verify) -------------------------
if [ "$GDRIVE_ENABLED" = "yes" ]; then
  dest="$WORK_DIR/gdrive-$RESTORE_CHECK_TAG"
  log "restore test: GDrive-Repo, Tag '$RESTORE_CHECK_TAG' -> $dest (mit --verify)"
  if restic -r "$GDRIVE_REPO" restore latest --tag "$RESTORE_CHECK_TAG" \
      --target "$dest" --verify; then
    files=$(find "$dest" -type f 2>/dev/null | wc -l)
    if [ "$files" -gt 0 ]; then
      log "restore test GDrive ok: $files Dateien restauriert und gegen die Index-Hashes verifiziert"
    else
      log "CRITICAL Restore aus GDrive lieferte keine Dateien (Tag '$RESTORE_CHECK_TAG' leer?)"
      note_failure restore-gdrive-empty
    fi
  else
    note_failure restore-gdrive
  fi
else
  log "GDrive-Ziel deaktiviert - Restore-Test uebersprungen"
fi

# --- 2. Vollstaendigkeit der Offsite-Kopien (LIST/HEAD, kein Download) ------
if [ "$S3_ENABLED" = "yes" ]; then
  offsite_complete s3-restic "$S3_LOCAL_REPO" "$S3_REMOTE" \
    --exclude 'locks/*' --exclude 'tmp/*'
fi

if [ ! -d /data/aio-borg ]; then
  log "CRITICAL AIO-Borg-Repo fehlt: /data/aio-borg (HDD-Mount pruefen)"
  note_failure aio-borg
elif [ -z "$(ls -A /data/aio-borg 2>/dev/null)" ]; then
  # Leer = ausgehaengter/kaputter Mount. Ohne diese Pruefung liefe rclone check
  # gegen eine leere Quelle gruen durch, obwohl die Offsite-Kopie nie
  # aktualisiert wurde (Muster wie bei /data/immich in backup.sh).
  log "CRITICAL AIO-Borg-Repo ist leer: /data/aio-borg (Mount pruefen)"
  note_failure aio-borg-empty
else
  if [ "$S3_ENABLED" = "yes" ]; then
    offsite_complete aio-borg-s3 /data/aio-borg "$AIO_BORG_REMOTE" \
      --exclude 'aio-lockfile' --exclude 'lock.*'
  fi
  if [ "$GDRIVE_ENABLED" = "yes" ]; then
    offsite_complete aio-borg-gdrive /data/aio-borg "$AIO_BORG_GDRIVE_REMOTE" \
      --exclude 'aio-lockfile' --exclude 'lock.*'
  fi
  # rclone check --size-only belegt nur Vollstaendigkeit und Groesse - gleiche
  # Groesse mit kaputten Bytes bliebe gruen. Deshalb zusaetzlich ein byte-genauer
  # Vergleich: die Borg-Repo-Config wird beim Init einmal geschrieben und danach
  # nie veraendert, eignet sich also als stabile Stichprobe (im Gegensatz zu
  # Segmenten, die AIO laufend neu schreibt).
  if [ "$S3_ENABLED" = "yes" ]; then
    byte_check borg-config-s3 /data/aio-borg/config "$AIO_BORG_REMOTE/config"
  fi
  if [ "$GDRIVE_ENABLED" = "yes" ]; then
    byte_check borg-config-gdrive /data/aio-borg/config "$AIO_BORG_GDRIVE_REMOTE/config"
  fi
fi

# VPS-Pull-Job: nur pruefbar, wenn er eingerichtet ist (Muster wie
# vps-backup.sh - nicht eingerichtet heisst still ueberspringen).
if [ -n "${VPS_STRATO_SSH:-}" ] && [ "$S3_ENABLED" = "yes" ]; then
  VPS_S3_DEST="${S3_RCLONE_REMOTE:-hetzner}:${VPS_S3_PATH:-homelab-vps/strato}"
  offsite_complete vps-s3 /data/vps-staging "$VPS_S3_DEST"
fi

# --- 3. Byte-Stichproben ueber S3 zuruecklesen ------------------------------
if [ "$S3_ENABLED" = "yes" ]; then
  if [ -d "$S3_LOCAL_REPO/data" ]; then
    # Liste in eine Datei statt Pipe in while: eine While-Schleife am Ende
    # einer Pipeline liefe in einer Subshell, note_failure kaeme nie an.
    find "$S3_LOCAL_REPO/data" -type f 2>/dev/null |
      head -n "$RESTORE_CHECK_S3_PACKS" > "$WORK_DIR/packs.txt"
    if [ ! -s "$WORK_DIR/packs.txt" ]; then
      log "CRITICAL keine Datenpacks im lokalen S3-Repo gefunden"
      note_failure s3-sample-nodata
    fi
    while read -r pack; do
      rel="${pack#"$S3_LOCAL_REPO"/}"
      byte_check s3-byte-check "$pack" "$S3_REMOTE/$rel"
    done < "$WORK_DIR/packs.txt"
  else
    log "CRITICAL lokales S3-Repo ohne data/: $S3_LOCAL_REPO (init.sh/backup.sh gelaufen?)"
    note_failure s3-sample-nodata
  fi

  # Immich-crypt: eine Datei aus den von Immich erzeugten DB-Dumps
  # zuruecklesen. Beweist Lesezugriff auf den Lock-Bucket, intakte Objekte
  # UND dass die crypt-Passwoerter in config/rclone.conf noch passen - ohne
  # sie ist der Immich-Restore aus S3 unmoeglich.
  sample=$(rclone lsf --files-only --max-depth 1 "${IMMICH_S3_CRYPT_DEST}backups" \
    $RCLONE_NET_FLAGS 2>/dev/null | sort | tail -n 1)
  if [ -z "$sample" ]; then
    log "CRITICAL keine Immich-DB-Dumps in ${IMMICH_S3_CRYPT_DEST}backups (Database Dump Settings / crypt-Remote pruefen)"
    note_failure immich-crypt-listing
  elif rclone cat "${IMMICH_S3_CRYPT_DEST}backups/$sample" \
      --head "$RESTORE_CHECK_HEAD_BYTES" $RCLONE_NET_FLAGS \
      > "$WORK_DIR/immich-sample" 2>/dev/null && [ -s "$WORK_DIR/immich-sample" ]; then
    log "immich-crypt readback ok: backups/$sample ($(wc -c < "$WORK_DIR/immich-sample") Bytes entschluesselt)"
  else
    note_failure immich-crypt-readback
  fi
fi

if [ -n "$FAILURES" ]; then
  log "restore check finished WITH FAILURES: $FAILURES"
  exit 1
fi
log "restore check finished"
