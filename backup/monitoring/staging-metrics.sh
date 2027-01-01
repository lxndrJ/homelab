#!/bin/sh
# Schreibt die Groesse der Backup-Staging-Bereiche als Prometheus-Metriken in
# den textfile collector von node_exporter. Laeuft per Cron auf dem Docker-Host
# (nicht im Container - dort ist nur /data/... gemountet).
#
#   0 */6 * * * root /srv/homelab/backup/monitoring/staging-metrics.sh
#
# 6-stuendlich reicht: der Wachstums-Alert rechnet mit einem 14-Tage-Fenster,
# und du -sb weckt die Backup-HDD nicht jede Stunde.
#
# Warum: beide Bereiche wachsen, ohne dass der Stack etwas loescht. Das lokale
# S3-restRepo (S3_STAGING_DIR) ist die Quelle der append-only rclone-Kopie auf
# den Object-Lock-Bucket und wird nie gepruned; das VPS-Staging
# (VPS_STAGING_DIR) ist ein rsync-Spiegel. Ohne Metrik faellt das Wachstum erst
# auf, wenn /srv voll ist und der naechtliche Lauf scheitert.
#
# Metriken: backup_staging_bytes{path} je Bereich (Grafana) und
# backup_staging_total_bytes als Summe (Wachstums-Alert ohne Subquery).
#
# Pfade: Defaults entsprechen .env.example; die echte .env wird ausgelesen,
# aber NICHT gesourct (einzelne Werte enthalten unquoted Leerzeichen).
# Abweichend per Umgebung uebergeben, z. B. in /etc/cron.d/homelab-staging:
#   0 * * * * root S3_STAGING_DIR=/mnt/hdd/backup-repos/s3 /srv/homelab/backup/monitoring/staging-metrics.sh
set -eu

ENV_FILE=${ENV_FILE:-/srv/homelab/backup/.env}
# Default = textfile-Verzeichnis des Ubuntu/Debian-Pakets prometheus-node-exporter
# (dasselbe wie PROM_TEXTFILE_DIR in den Units). Bei einer upstream-/Container-
# Installation per OUT_DIR=... im Cron ueberschreiben.
OUT_DIR=${OUT_DIR:-/var/lib/prometheus/node-exporter}
OUT="$OUT_DIR/homelab-backup-staging.prom"
TMP="$OUT_DIR/.homelab-backup-staging.prom.$$"
BODY="$OUT_DIR/.homelab-backup-staging.body.$$"

# Wert aus der .env holen, OHNE sie zu sourcen: kein eval, kein "." auf die
# Datei, nur sed. Fehlende Datei/fehlender Key -> leere Ausgabe.
env_value() {
  [ -f "$ENV_FILE" ] || return 0
  sed -n "s|^$1=||p" "$ENV_FILE" | tail -n 1
}

S3_STAGING_DIR=${S3_STAGING_DIR:-$(env_value S3_STAGING_DIR)}
S3_STAGING_DIR=${S3_STAGING_DIR:-/mnt/hdd/backup-repos/s3}
VPS_STAGING_DIR=${VPS_STAGING_DIR:-$(env_value VPS_STAGING_DIR)}
VPS_STAGING_DIR=${VPS_STAGING_DIR:-/mnt/hdd/vps-staging}

# Zeigen beide Variablen auf denselben Pfad (z. B. per ENV ueberschrieben),
# wuerde dieselbe Serie zweimal geschrieben - der textfile collector lehnt
# Duplikate ab und die Summe waere doppelt. Leeren String ueberspringt die
# Schleife unten ([ -d "" ] ist falsch).
if [ "$VPS_STAGING_DIR" = "$S3_STAGING_DIR" ]; then
  VPS_STAGING_DIR=""
fi

mkdir -p "$OUT_DIR"
: > "$BODY"

total=0
for dir in "$S3_STAGING_DIR" "$VPS_STAGING_DIR"; do
  # Kein Fehler, wenn ein Bereich nicht existiert (VPS-Job nicht eingerichtet,
  # Staging liegt auf einem anderen Host): Serie einfach weglassen.
  [ -d "$dir" ] || continue
  size=$(du -sb "$dir" 2>/dev/null | cut -f1)
  [ -n "$size" ] || continue
  # Dateisystem des Bereichs als Label: der Wachstums-Alert vergleicht mit dem
  # freien Platz eines mountpoints, und bei einem Umzug des Stagings (z. B. auf
  # die HDD) soll sichtbar werden, dass Metrik und Alert nicht mehr
  # zusammenpassen - statt still ins Leere zu laufen.
  fs=$(findmnt -no TARGET --target "$dir" 2>/dev/null | tail -n 1)
  if [ -z "$fs" ]; then
    fs=$(df -P "$dir" 2>/dev/null | tail -n 1 | awk '{print $NF}')
  fi
  [ -n "$fs" ] || fs="unknown"
  echo "backup_staging_bytes{path=\"$dir\",fs=\"$fs\"} $size" >> "$BODY"
  total=$((total + size))
done

{
  echo "# HELP backup_staging_bytes Belegte Bytes eines Backup-Staging-Bereichs (waechst ohne Prune)"
  echo "# TYPE backup_staging_bytes gauge"
  cat "$BODY"
  echo "# HELP backup_staging_total_bytes Summe aller Backup-Staging-Bereiche auf diesem Host"
  echo "# TYPE backup_staging_total_bytes gauge"
  echo "backup_staging_total_bytes $total"
} > "$TMP"

rm -f "$BODY"
mv "$TMP" "$OUT"
chmod 644 "$OUT"
