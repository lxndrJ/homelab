#!/bin/sh
# Installiert die Backup-Stack-Units des KVM-Hosts (thebigbang):
# homelab-vm-dump + homelab-vm-push (Service/Timer), Quell-Verzeichnisse und
# den qcow2-Metriken-Cron. Idempotent - mehrfaches Laufen ist unkritisch.
# Fasst KEINE Secrets/Keys an: Push-Key + known_hosts manuell nach
# backup/ssh/README.md (das Skript warnt nur, wenn sie fehlen).
#
# Aufruf (als root; Pfad egal, das Skript leitet das Repo aus $0 ab):
#   sudo sh backup/install/kvm-host.sh -n                     # Dry-Run
#   sudo PUSH_TARGET=vmpush@10.99.20.78 sh backup/install/kvm-host.sh
#   sudo sh backup/install/kvm-host.sh -e                     # + Timer enablen
#
# Env-Overrides (landen als systemd-Drop-in 10-install.conf, nicht in den
# kopierten Units - die bleiben repo-identisch bis auf den Repo-Pfad):
#   vm-dump: CONF_DIR DUMP_DIR DOMAINS DUMP_IMAGES LIVE_BACKUP FREEZE
#            PROM_TEXTFILE_DIR
#   vm-push: CONF_DIR DUMP_DIR PUSH_TARGET PUSH_CONF_DEST PUSH_DUMP_DEST
#            PUSH_DUMPS PURGE_AFTER_PUSH SSH_KEY KNOWN_HOSTS PROM_TEXTFILE_DIR
# Ohne -e werden die Timer NICHT enabled: der erste Lauf ist manuell
# (README/SETUP.md - Erstlauf beobachten, S messen, dann erst Timer).
#
# Repo-Pfad: die Units hardcoden /srv/homelab. Liegt das Repo woanders,
# wird der Pfad beim Kopieren nach /etc/systemd/system ersetzt.
set -eu

log() { printf '[install-kvm] %s\n' "$*"; }
die() { log "ERROR: $*"; exit 1; }
usage() {
  printf 'Usage: %s [-n] [-e] [-h]\n' "$0"
  printf '  -n  Dry-Run (zeigt alle Aktionen, aendert nichts; auch ohne root)\n'
  printf '  -e  Timer nach der Installation enablen (sonst nur installieren)\n'
  printf '  -h  diese Hilfe\n'
  printf 'Env-Overrides: siehe Kopfkommentar (PUSH_TARGET, PURGE_AFTER_PUSH, ...)\n'
}

DRY=0
ENABLE=0
while getopts "neh" OPT; do
  case "$OPT" in
    n) DRY=1 ;;
    e) ENABLE=1 ;;
    h) usage; exit 0 ;;
    *) usage >&2; exit 1 ;;
  esac
done

run() {
  if [ "$DRY" = 1 ]; then printf 'DRY: %s\n' "$*"; else "$@"; fi
}
put_file() { # pfad inhalt [modus]
  if [ "$DRY" = 1 ]; then
    printf 'DRY: schreibe %s (Modus %s):\n%s\n' "$1" "${3:-644}" "$2"
  else
    printf '%s\n' "$2" > "$1"
    chmod "${3:-644}" "$1"
  fi
}

[ "$DRY" = 1 ] || [ "$(id -u)" = 0 ] || die "als root ausfuehren (sudo sh $0 ...)"

SELF_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
REPO_ROOT=$(CDPATH= cd -- "$SELF_DIR/../.." && pwd)
[ -f "$REPO_ROOT/backup/systemd/homelab-vm-dump.service" ] ||
  die "Repo-Struktur unerwartet unter $REPO_ROOT (backup/systemd/homelab-vm-dump.service fehlt)"
log "Repo: $REPO_ROOT"

# --- Werkzeuge -------------------------------------------------------------
MISSING=""
need() { command -v "$1" >/dev/null 2>&1 || MISSING="$MISSING $1"; }
need virsh
need qemu-img
need rsync
need flock
need ssh
if [ -n "$MISSING" ]; then
  HINT="apt install libvirt-clients qemu-utils rsync util-linux openssh-client"
  if [ "$DRY" = 1 ]; then
    printf 'DRY: fehlende Werkzeuge:%s (auf dem Host: %s)\n' "$MISSING" "$HINT"
  else
    die "fehlende Werkzeuge:$MISSING - installieren: $HINT"
  fi
fi

PROMDIR=${PROM_TEXTFILE_DIR:-/var/lib/prometheus/node-exporter}
if [ ! -d "$PROMDIR" ]; then
  log "WARN: $PROMDIR fehlt - prometheus-node-exporter installieren (Ubuntu-Paket),"
  log "      sonst sind die Frische-Metriken unsichtbar und *NeverRan-Alerts feuern dauerhaft."
fi

# --- Quell-Verzeichnisse ---------------------------------------------------
CONF_DIR=${CONF_DIR:-/srv/vm-backups/libvirt-config}
DUMP_DIR=${DUMP_DIR:-/srv/vzdump}
run mkdir -p "$CONF_DIR" "$DUMP_DIR"
# Blast-Radius-Check: DUMP_DIR gehoert auf eine dedizierte LV, nicht auf /
# (volles Root-FS = der ganze Hypervisor bricht; README "LVM-Layout").
if command -v findmnt >/dev/null 2>&1; then
  SRC_DUMP=$(findmnt -no SOURCE --target "$DUMP_DIR" 2>/dev/null || true)
  SRC_ROOT=$(findmnt -no SOURCE --target / 2>/dev/null || true)
  if [ -n "$SRC_DUMP" ] && [ "$SRC_DUMP" = "$SRC_ROOT" ]; then
    log "WARN: DUMP_DIR ($DUMP_DIR) liegt auf dem Root-Dateisystem ($SRC_ROOT)."
    log "      Empfohlen: dedizierte LV (data_vg-backup_lv, README 'LVM-Layout')."
  fi
fi

# --- Units/Timer installieren ----------------------------------------------
SED_NOTE=""
if [ "$REPO_ROOT" != /srv/homelab ]; then
  SED_NOTE=" (Pfad /srv/homelab -> $REPO_ROOT)"
fi
install_unit() { # quelle ziel
  if [ "$DRY" = 1 ]; then
    printf 'DRY: installiere %s -> %s%s\n' "$1" "$2" "$SED_NOTE"
  elif [ "$REPO_ROOT" != /srv/homelab ]; then
    sed "s|/srv/homelab|$REPO_ROOT|g" "$1" > "$2"
    chmod 644 "$2"
  else
    cp "$1" "$2"
    chmod 644 "$2"
  fi
}
for U in homelab-vm-dump homelab-vm-push; do
  install_unit "$REPO_ROOT/backup/systemd/$U.service" "/etc/systemd/system/$U.service"
  install_unit "$REPO_ROOT/backup/systemd/$U.timer" "/etc/systemd/system/$U.timer"
done

# --- Drop-ins aus Env-Overrides --------------------------------------------
env_lines() { # var-namen... -> "Environment=VAR=WERT"-Zeilen
  OUT=""
  for V in "$@"; do
    eval "VAL=\${$V:-}"
    if [ -n "$VAL" ]; then
      OUT="${OUT}Environment=$V=$VAL
"
    fi
  done
  printf '%s' "$OUT"
}
manage_dropin() { # unit inhalt
  F="/etc/systemd/system/$1.d/10-install.conf"
  if [ -n "$2" ]; then
    run mkdir -p "/etc/systemd/system/$1.d"
    put_file "$F" "[Service]
$2"
  elif [ -e "$F" ]; then
    # Nur die eigene Datei verwalten; manuelle Drop-ins (override.conf) bleiben.
    run rm -f "$F"
  fi
}
manage_dropin homelab-vm-dump.service \
  "$(env_lines CONF_DIR DUMP_DIR DOMAINS DUMP_IMAGES LIVE_BACKUP FREEZE PROM_TEXTFILE_DIR)"
manage_dropin homelab-vm-push.service \
  "$(env_lines CONF_DIR DUMP_DIR PUSH_TARGET PUSH_CONF_DEST PUSH_DUMP_DEST PUSH_DUMPS PURGE_AFTER_PUSH SSH_KEY KNOWN_HOSTS PROM_TEXTFILE_DIR)"

# --- Cron: qcow2/Overlay-Metriken (alle 15 min) ------------------------------
CRON_ENV=""
if [ -n "${PROM_TEXTFILE_DIR:-}" ]; then
  CRON_ENV="OUT_DIR=$PROM_TEXTFILE_DIR "
fi
put_file /etc/cron.d/qcow2-metrics \
"# Homelab qcow2/Overlay-Metriken - installiert von backup/install/kvm-host.sh
*/15 * * * * root ${CRON_ENV}$REPO_ROOT/backup/monitoring/qcow2-metrics.sh >> /var/log/qcow2-metrics.log 2>&1"

run systemctl daemon-reload

# --- Push-Key: nur pruefen, nie erzeugen ------------------------------------
if [ ! -f "${SSH_KEY:-/root/.ssh/id_ed25519_vmpush}" ]; then
  log "WARN: Push-Key fehlt (${SSH_KEY:-/root/.ssh/id_ed25519_vmpush})."
  log "      Erzeugen + known_hosts + authorized_keys auf nextcloud: backup/ssh/README.md"
fi

# --- Timer ------------------------------------------------------------------
if [ "$ENABLE" = 1 ]; then
  run systemctl enable --now homelab-vm-dump.timer homelab-vm-push.timer
else
  log "Timer NICHT enabled (kein -e). Nach dem ersten manuellen Lauf:"
  log "  sudo systemctl enable --now homelab-vm-dump.timer homelab-vm-push.timer"
fi

log "Fertig. Naechste Schritte (SETUP.md, Schritt 3):"
log "  1. Push-Key/known_hosts (backup/ssh/README.md), dann Verbindungstest:"
log "     sudo ssh -i /root/.ssh/id_ed25519_vmpush vmpush@<backup-host> true"
log "     (erwartet: rrsync-Abweisung - 'true' ist kein rsync-Kommando)"
log "  2. Erster Dump manuell:  sudo systemctl start homelab-vm-dump.service"
log "     danach: du -sh $DUMP_DIR   (= S; Faustregel 2S muss auf die LV passen)"
log "  3. Erster Push manuell:  sudo systemctl start homelab-vm-push.service"
log "  4. Kontrolle auf dem Backup-Host, dann Timer enablen (-e erneut laufen lassen)"
