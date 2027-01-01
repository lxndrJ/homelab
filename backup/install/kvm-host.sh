#!/bin/sh
# Installiert die Backup-Stack-Units des KVM-Hosts (thebigbang):
# homelab-vm-dump (taeglicher Config-Export) + homelab-vm-dump-images
# (monatliches Image-Vollbackup) + homelab-vm-push (Service/Timer je Einheit),
# Quell-Verzeichnisse und den qcow2-Metriken-Cron. Idempotent - mehrfaches
# Laufen ist unkritisch.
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
#   vm-dump (nur Config-Export): CONF_DIR DUMP_DIR PROM_TEXTFILE_DIR
#   vm-dump-images (Vollbackup): CONF_DIR DUMP_DIR DOMAINS DUMP_IMAGES
#            LIVE_BACKUP FREEZE PROM_TEXTFILE_DIR
#   vm-push: CONF_DIR DUMP_DIR PUSH_TARGET PUSH_CONF_DEST PUSH_DUMP_DEST
#            PUSH_DUMPS PURGE_AFTER_PUSH SSH_KEY KNOWN_HOSTS PROM_TEXTFILE_DIR
# DOMAINS wirkt bewusst NUR auf die Image-Dumps: der taegliche XML-Export
# kostet pro VM KBytes und soll alle Domains (auch gestoppte) abdecken.
# Env-Overrides werden in den Drop-in GEMERGT: erneute Laeufe (z. B. nur
# mit -e) behalten fruehere Overrides; ohne Env bleibt er unangetastet.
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

# SYSTEMD_DIR/CRON_DIR: Override fuer Tests/Alternate-Roots. Mit explizitem
# Override ist kein root noetig (Sandbox); im Normalfall beide unveraendert.
SYSTEMD_DIR=${SYSTEMD_DIR:-/etc/systemd/system}
CRON_DIR=${CRON_DIR:-/etc/cron.d}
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

[ "$DRY" = 1 ] || [ "$(id -u)" = 0 ] || [ "$SYSTEMD_DIR" != /etc/systemd/system ] ||
  die "als root ausfuehren (sudo sh $0 ...)"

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
for U in homelab-vm-dump homelab-vm-dump-images homelab-vm-push; do
  # Explizite Pruefung statt cp-Fehler: homelab-vm-dump-images.* ist neu
  # (01/2027) - ein altes Repo-Checkout auf dem Host soll eine klare Meldung
  # geben und nicht mitten in der Installation abbrechen.
  [ -f "$REPO_ROOT/backup/systemd/$U.service" ] && [ -f "$REPO_ROOT/backup/systemd/$U.timer" ] ||
    die "backup/systemd/$U.service/.timer fehlt im Repo unter $REPO_ROOT - Repo aktualisieren (git pull)"
  install_unit "$REPO_ROOT/backup/systemd/$U.service" "$SYSTEMD_DIR/$U.service"
  install_unit "$REPO_ROOT/backup/systemd/$U.timer" "$SYSTEMD_DIR/$U.timer"
done

# --- Drop-ins aus Env-Overrides --------------------------------------------
env_lines() { # var-namen... -> "Environment=VAR=WERT"-Zeilen
  OUT=""
  for V in "$@"; do
    eval "VAL=\${$V:-}"
    if [ -n "$VAL" ]; then
      # Werte mit Whitespace MUESSEN als ganze Zuweisung gequotet werden:
      # 'Environment=DOMAINS=a b' weist systemd nur DOMAINS=a zu und verwirft
      # 'b' als ungueltige eigene Zuweisung - dieselbe Falle, vor der die
      # Units mit Environment="DOMAINS=..." warnen. Quoting nur bei Bedarf,
      # damit einfache Werte (Pfade, IPs) byte-stabil bleiben.
      case "$VAL" in
        *[![:graph:]]*) LINE="Environment=\"$V=$VAL\"" ;;
        *)              LINE="Environment=$V=$VAL" ;;
      esac
      OUT="${OUT}${LINE}
"
    fi
  done
  printf '%s' "$OUT"
}
manage_dropin() { # unit inhalt
  # MERGE-Semantik: Variablen, die bei DIESEM Lauf gesetzt wurden (also im
  # Inhalt stehen), ersetzen ihre alten Zeilen; alle anderen bestehenden
  # Zeilen bleiben erhalten. Ohne Overrides bleibt der Drop-in UNVERAENDERT -
  # ein erneuter Lauf (z. B. nur mit -e) darf fruehere Overrides wie
  # PUSH_TARGET nicht loeschen. Entfernen nur manuell (systemctl edit bzw.
  # rm). Manuelle override.conf bleibt sowieso unangetastet.
  D="$SYSTEMD_DIR/$1.d"
  F="$D/10-install.conf"
  [ -n "$2" ] || return 0
  MERGED=""
  APPEND=""
  if [ -f "$F" ]; then
    # Reihenfolge erhalten: bestehende Zeilen werden bei erneut gesetzter
    # Variable in-place ersetzt, sonst unveraendert uebernommen. Pipelines
    # nur zur Ausgabe-Erzeugung (keine Variablen-Aenderung ausserhalb noetig).
    MERGED=$(grep '^Environment=' "$F" | while read -r L; do
      # Optionales Anfuehrungszeichen abziehen: env_lines quotet Werte mit
      # Whitespace (Environment="DOMAINS=a b"), der Variablenname steht aber
      # hinter dem Quote - sonst wuerde beim Merge '"DOMAINS' verglichen.
      V=${L#Environment=}; V=${V#\"}; V=${V%%=*}
      NL=$(printf '%s\n' "$2" | grep "^Environment=\"\{0,1\}$V=" | head -n 1)
      if [ -n "$NL" ]; then printf '%s\n' "$NL"; else printf '%s\n' "$L"; fi
    done)
    # Variablen, die es noch nicht gab, hinten anhaengen
    APPEND=$(printf '%s\n' "$2" | while read -r L; do
      [ -n "$L" ] || continue
      V=${L#Environment=}; V=${V#\"}; V=${V%%=*}
      grep -q "^Environment=\"\{0,1\}$V=" "$F" || printf '%s\n' "$L"
    done)
  else
    MERGED=$2
  fi
  CONTENT="[Service]
$MERGED"
  if [ -n "$APPEND" ]; then
    CONTENT="$CONTENT
$APPEND"
  fi
  # Byte-stabil: ohne Aenderung nicht schreiben (kein mtime-Churn)
  if [ -f "$F" ] && [ "$(cat "$F")" = "$CONTENT" ]; then
    return 0
  fi
  run mkdir -p "$D"
  put_file "$F" "$CONTENT"
}
# CONF_VARS bewusst OHNE DOMAINS: der taegliche Config-Export soll alle
# Domains (auch gestoppte) abdecken; ein DOMAINS-Override gehoert zu den
# Image-Dumps und wuerde hier nur die XML-Abdeckung verkleinern.
CONF_VARS="CONF_DIR DUMP_DIR PROM_TEXTFILE_DIR"
IMAGE_VARS="CONF_DIR DUMP_DIR DOMAINS DUMP_IMAGES LIVE_BACKUP FREEZE PROM_TEXTFILE_DIR"
PUSH_VARS="CONF_DIR DUMP_DIR PUSH_TARGET PUSH_CONF_DEST PUSH_DUMP_DEST PUSH_DUMPS PURGE_AFTER_PUSH SSH_KEY KNOWN_HOSTS PROM_TEXTFILE_DIR"
# env_lines $VARS absichtlich unquoted: Word-Splitting der Namensliste
manage_dropin homelab-vm-dump.service "$(env_lines $CONF_VARS)"
manage_dropin homelab-vm-dump-images.service "$(env_lines $IMAGE_VARS)"
manage_dropin homelab-vm-push.service "$(env_lines $PUSH_VARS)"

# --- Cron: qcow2/Overlay-Metriken (alle 15 min) ------------------------------
CRON_ENV=""
if [ -n "${PROM_TEXTFILE_DIR:-}" ]; then
  CRON_ENV="OUT_DIR=$PROM_TEXTFILE_DIR "
fi
put_file "$CRON_DIR/qcow2-metrics" \
"# Homelab qcow2/Overlay-Metriken - installiert von backup/install/kvm-host.sh
*/15 * * * * root ${CRON_ENV}$REPO_ROOT/backup/monitoring/qcow2-metrics.sh >> /var/log/qcow2-metrics.log 2>&1"

run systemctl daemon-reload

# --- Push-Key: nur pruefen, nie erzeugen ------------------------------------
if [ ! -f "${SSH_KEY:-/root/.ssh/id_ed25519_vmpush}" ]; then
  log "WARN: Push-Key fehlt (${SSH_KEY:-/root/.ssh/id_ed25519_vmpush})."
  log "      Erzeugen + known_hosts + authorized_keys auf nextcloud: backup/ssh/README.md"
fi

# --- Timer ------------------------------------------------------------------
TIMERS="homelab-vm-dump.timer homelab-vm-dump-images.timer homelab-vm-push.timer"
if [ "$ENABLE" = 1 ]; then
  # TIMERS absichtlich unquoted: Word-Splitting der Liste (ein Argument je Timer)
  run systemctl enable --now $TIMERS
else
  log "Timer NICHT enabled (kein -e). Nach dem ersten manuellen Lauf:"
  log "  sudo systemctl enable --now $TIMERS"
fi

log "Fertig. Rhythmus: Config-Export taeglich 00:30, Image-Vollbackup monatlich"
log "(1. um 18:00) + Push taeglich 02:00 UND am 1. um 21:00."
log "Naechste Schritte (SETUP.md, Schritt 3):"
log "  1. Push-Key/known_hosts (backup/ssh/README.md), dann Verbindungstest:"
log "     sudo ssh -i /root/.ssh/id_ed25519_vmpush vmpush@<backup-host> true"
log "     (erwartet: rrsync-Abweisung - 'true' ist kein rsync-Kommando)"
log "  2. Config-Export manuell:  sudo systemctl start homelab-vm-dump.service"
log "  3. ERSTES Image-Vollbackup manuell (dauert, Budget 4h):"
log "       sudo systemctl start homelab-vm-dump-images.service"
log "     danach: du -sh $DUMP_DIR   (= S; Faustregel 2S muss auf die LV passen,"
log "             sonst PURGE_AFTER_PUSH=yes - README 'Groessenregel')"
log "     Ohne diesen Lauf bleibt vm_images_last_success leer und VmImagesNeverRan feuert."
log "  4. Erster Push manuell:  sudo systemctl start homelab-vm-push.service"
log "  5. Kontrolle auf dem Backup-Host, dann Timer enablen (-e erneut laufen lassen)"
