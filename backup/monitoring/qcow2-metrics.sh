#!/bin/sh
# Schreibt qcow2-Dateigroessen (Basis-Images + Overlays) als Prometheus-Metriken
# in den textfile collector von node_exporter. Läuft per Cron auf dem KVM-Host.
#
#   */15 * * * * root /srv/homelab/backup/monitoring/qcow2-metrics.sh
set -eu

IMAGES_DIR=${IMAGES_DIR:-/var/lib/libvirt/images}
# Default = textfile-Verzeichnis des Ubuntu/Debian-Pakets prometheus-node-exporter
OUT_DIR=${OUT_DIR:-/var/lib/prometheus/node-exporter}
OUT="$OUT_DIR/qcow2-metrics.prom"
TMP="$OUT_DIR/.qcow2-metrics.prom.$$"

mkdir -p "$OUT_DIR"

{
  echo "# HELP qcow2_image_size_bytes Real belegter Platz der qcow2-Datei (actual-size)"
  echo "# TYPE qcow2_image_size_bytes gauge"
  for f in "$IMAGES_DIR"/*.qcow2 "$IMAGES_DIR"/overlays/*.qcow2; do
    [ -f "$f" ] || continue
    name=$(basename "$f" .qcow2)
    case "$f" in
      */overlays/*) kind="overlay" ;;
      *) kind="base" ;;
    esac
    size=$(qemu-img info --output=json "$f" | grep -o '"actual-size": *[0-9]*' | grep -o '[0-9]*')
    [ -n "$size" ] || continue
    echo "qcow2_image_size_bytes{image=\"$name\",kind=\"$kind\"} $size"
  done
} > "$TMP"

mv "$TMP" "$OUT"
chmod 644 "$OUT"
