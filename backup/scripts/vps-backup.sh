#!/bin/sh
# Pull-Backup des Strato-VPS (Ghost/Umami/Traefik-Stack) in den separaten
# Object-Lock-Bucket homelab-vps. Laeuft IM Backup-Container (openssh-client
# und rsync kommen aus dem Dockerfile). Sicherheitsmodell: Auf dem VPS liegen
# KEINE Backup-Credentials - der SSH-Key ist dort per authorized_keys
# (from=/restrict, optional Forced Command) beschraenkt, die S3-Keys gibt es
# nur hier. Setup: backup/ssh/README.md.
#
# Quellen:
#   - Ghost-MySQL-Dumps + Content: erzeugt der stack-eigene offenba/backup-Job
#     auf dem VPS (naechtlich), wird per rsync gepullt
#   - Umami-Postgres: Dump on-demand per SSH + docker exec (app-konsistent)
#   - Compose-Dateien + .env + ghost-content: per rsync
# staging spiegelt den aktuellen Stand (rsync --delete); S3 bleibt append-only
# (rclone copy ohne --delete, Object-Lock-Header).
. /scripts/lib.sh

# Nicht eingerichtet = still ueberspringen (Muster wie PAPERLESS_EXPORT_DIR),
# ebenso bei deaktiviertem S3-Ziel - kein note_failure dafuer.
if [ -z "${VPS_STRATO_SSH:-}" ]; then
  log "VPS-Backup nicht eingerichtet (VPS_STRATO_SSH leer) - ueberspringe"
  exit 0
fi
if [ "$S3_ENABLED" != "yes" ]; then
  log "S3-Ziel deaktiviert - VPS-Backup uebersprungen"
  exit 0
fi

VPS_STRATO_STACK_DIR="${VPS_STRATO_STACK_DIR:-/opt/zuendgeist}"
# Space-getrennte relative Pfade unterhalb des Stack-Dirs ( intentionally
# unquoted in der for-Schleife). An die reale Stack-Struktur anpassen.
VPS_STRATO_SYNC_PATHS="${VPS_STRATO_SYNC_PATHS:-offenba/backup ghost-content compose.yml .env}"
VPS_S3_DEST="${S3_RCLONE_REMOTE:-hetzner}:${VPS_S3_PATH:-homelab-vps/strato}"
STAGING=/data/vps-staging
SSH_KEY=/config/ssh-vps/id_ed25519
# SSH_OPTS ist absichtlich unquoted (mehrere Optionen, ein Wert)
SSH_OPTS="-i $SSH_KEY -o UserKnownHostsFile=/config/ssh-vps/known_hosts -o StrictHostKeyChecking=yes -o BatchMode=yes -o ConnectTimeout=30"

[ -f "$SSH_KEY" ] || die "SSH-Key fehlt: $SSH_KEY (backup/ssh/README.md)"
[ -f /config/ssh-vps/known_hosts ] || die "known_hosts fehlt: /config/ssh-vps/known_hosts (ssh-keyscan vom VPS)"

FAILURES=""
note_failure() {
  FAILURES="${FAILURES}${FAILURES:+ }$1"
  log "ERROR: Ziel '$1' fehlgeschlagen - die uebrigen Schritte laufen weiter"
}

# Eigenes Bandbreiten-Limit fuer diesen Job: der VPS-Pull (05:00) teilt sich
# Uplink und Backup-HDD mit dem Hauptlauf (03:00) und sonntags mit check/prune.
# --bwlimit HINTER $RCLONE_NET_FLAGS gesetzt, damit es ein global gesetztes
# RCLONE_BWLIMIT ueberschreibt (bei rclone gewinnt das letzte Flag).
# Unquoted verwenden: VPS_BWLIMIT_FLAGS (0 oder 1 Argumente)
VPS_BWLIMIT_FLAGS=""
if [ -n "${VPS_RCLONE_BWLIMIT:-}" ]; then
  VPS_BWLIMIT_FLAGS="--bwlimit $VPS_RCLONE_BWLIMIT"
fi

mkdir -p "$STAGING"

# --- Umami-Postgres-Dump on-demand (Ghost-MySQL kommt aus offenba/backup) ---
if [ -n "${VPS_UMAMI_DB_CONTAINER:-}" ]; then
  tmp="$STAGING/umami-postgres.sql.tmp"
  if ssh $SSH_OPTS "$VPS_STRATO_SSH" \
      "docker exec ${VPS_UMAMI_DB_CONTAINER} pg_dumpall -U ${VPS_UMAMI_DB_USER:-umami}" > "$tmp"; then
    mv "$tmp" "$STAGING/umami-postgres.sql"
  else
    rm -f "$tmp"
    note_failure umami-dump
  fi
else
  log "skip Umami-Dump (VPS_UMAMI_DB_CONTAINER nicht gesetzt)"
fi

# --- Stack-Dateien pullen (Spiegel im Staging; S3 behaelt die Historie) ---
for p in $VPS_STRATO_SYNC_PATHS; do
  dest="$STAGING/$(dirname "$p")"
  mkdir -p "$dest"
  rsync -a --delete -e "ssh $SSH_OPTS" \
    "$VPS_STRATO_SSH:$VPS_STRATO_STACK_DIR/$p" "$dest/" ||
    note_failure "rsync:$p"
done

# --- Aufs separate Object-Lock-Bucket kopieren (append-only, kein Loeschen) ---
log "copying VPS staging to $VPS_S3_DEST"
rclone copy "$STAGING" "$VPS_S3_DEST" \
  --create-empty-src-dirs $S3_LOCK_FLAGS $RCLONE_NET_FLAGS $VPS_BWLIMIT_FLAGS ||
  note_failure vps-s3-copy

if [ -n "$FAILURES" ]; then
  log "vps backup finished WITH FAILURES: $FAILURES"
  exit 1
fi
log "vps backup finished"
