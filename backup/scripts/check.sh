#!/bin/sh
# Repo-Integritaet pruefen (sonntags, eigene Unit homelab-backup-check.service).
# --read-data-subset liest den Anteil der Datenpacks wirklich zurueck und
# vergleicht die Hashes; beim GDrive-Repo ist das Download-Traffic in
# derselben Groessenordnung. Deshalb ist der Anteil per .env anpassbar
# (RESTIC_CHECK_SUBSET, Default 1%): woechentlich 1% deckt uebers Jahr
# rechnerisch den gesamten Bestand, ohne das Sonntagsfenster zu sprengen.
# restic akzeptiert Prozent ("1%", "5%") und absolute Angaben ("50G", "1000").
. /scripts/lib.sh

RESTIC_CHECK_SUBSET="${RESTIC_CHECK_SUBSET:-1%}"

restic_unlock
if [ "$GDRIVE_ENABLED" = "yes" ]; then
  log "checking GDrive restic repository (read-data-subset=$RESTIC_CHECK_SUBSET)"
  restic -r "$GDRIVE_REPO" check --read-data-subset="$RESTIC_CHECK_SUBSET"
fi
if [ "$S3_ENABLED" = "yes" ]; then
  log "checking local S3 restic repository (read-data-subset=$RESTIC_CHECK_SUBSET)"
  restic -r "$S3_LOCAL_REPO" check --read-data-subset="$RESTIC_CHECK_SUBSET"
fi
log "check finished"
