#!/bin/sh
# Repo-Integritaet pruefen (sonntags, eigene Unit homelab-backup-check.service).
# --read-data-subset liest den Anteil der Datenpacks wirklich zurueck und
# vergleicht die Hashes; beim GDrive-Repo ist das Download-Traffic in
# derselben Groessenordnung. Deshalb ist der Anteil per .env anpassbar
# (RESTIC_CHECK_SUBSET, Default 1% statt vorher fest 5%).
# restic akzeptiert Prozent ("1%"), Groessen mit Suffix ("50G") und Brueche
# ("n/t", z. B. "7/52" fuer die siebte von 52 Scheiben).
# Achtung Abdeckung: restic zieht pro Lauf eine ZUFALLS-Stichprobe - 1%
# woechentlich erfasst uebers Jahr erwartungsgemaess nur ~40% aller Packs
# mindestens einmal (5% ~93%). Fuer deterministische Vollabdeckung den
# Bruch rotieren, z. B. RESTIC_CHECK_SUBSET="$(date +%V)/52" als Cron-/Unit-
# Environment (Woche 53 abfangen). Siehe README "Integritaetscheck".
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
