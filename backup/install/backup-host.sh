#!/bin/sh
# Installiert den Backup-Stack auf dem Backup-/App-Host (nextcloud):
# Verzeichnisse aus der .env, optional den Push-User vmpush (rrsync),
# die Backup-/Ansible-Units+Timer und die Metriken-/Export-Crons.
# Idempotent. Fasst KEINE Secrets an: restic-password/rclone.conf bleiben
# manuell (README "Setup auf dem Backup-Host"); .env wird nur GELESEN.
#
# Aufruf (als root; Pfad egal, das Skript leitet das Repo aus $0 ab):
#   sudo sh backup/install/backup-host.sh -n                  # Dry-Run
#   sudo sh backup/install/backup-host.sh                     # installieren
#   sudo PUSH_PUBKEY='ssh-ed25519 AAAA... vm-push@thebigbang' \
#        PUSH_FROM_IP=10.99.50.100 sh backup/install/backup-host.sh
#   sudo sh backup/install/backup-host.sh -e                  # + Timer enablen
#
# Env:
#   PUSH_PUBKEY        Public Key von thebigbang (aktiviert das vmpush-Setup;
#                      ohne ihn: Verzeichnisse/Units/Crons, Push-User manuell
#                      nach backup/ssh/README.md)
#   PUSH_FROM_IP       LAN-IP des KVM-Hosts fuer die from=-Restriction (Pflicht
#                      zusammen mit PUSH_PUBKEY)
#   VM_INCOMING_ROOT   rrsync-Root (Default /mnt/hdd/vm-incoming)
#   PAPERLESS_CONTAINER  Name/ID des Paperless-Containers fuer den Export-Cron
#                      (ohne: Cron-Vorlage wird nur ausgegeben)
#   PROM_TEXTFILE_DIR  Override fuer alle Units (Drop-in) + OUT_DIR der Crons
#
# Env-Overrides werden in den Drop-in GEMERGT: erneute Laeufe (z. B. nur
# mit -e) behalten fruehere Overrides; ohne Env bleibt er unangetastet.
# Ohne -e werden die Timer NICHT enabled: Erstlauf manuell (SETUP.md -
# Buckets/Secrets/init.sh muessen vorher stehen, GDrive-Erstlauf per tmux).
# Repo-Pfad: Units hardcoden /srv/homelab; liegt das Repo woanders, wird der
# Pfad beim Kopieren ersetzt.
set -eu

log() { printf '[install-backup] %s\n' "$*"; }
die() { log "ERROR: $*"; exit 1; }
usage() {
  printf 'Usage: %s [-n] [-e] [-h]\n' "$0"
  printf '  -n  Dry-Run (zeigt alle Aktionen, aendert nichts; auch ohne root)\n'
  printf '  -e  Timer nach der Installation enablen (sonst nur installieren)\n'
  printf '  -h  diese Hilfe\n'
  printf 'Env: PUSH_PUBKEY, PUSH_FROM_IP, VM_INCOMING_ROOT, PAPERLESS_CONTAINER,\n'
  printf '     PROM_TEXTFILE_DIR (Details: Kopfkommentar)\n'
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
ENV_FILE="$REPO_ROOT/backup/.env"
[ -f "$REPO_ROOT/backup/docker-compose.yml" ] ||
  die "Repo-Struktur unerwartet unter $REPO_ROOT (backup/docker-compose.yml fehlt)"
log "Repo: $REPO_ROOT"

# --- Werkzeuge -------------------------------------------------------------
MISSING=""
need() { command -v "$1" >/dev/null 2>&1 || MISSING="$MISSING $1"; }
need docker
need flock
need rsync
if [ -n "$MISSING" ]; then
  HINT="apt install rsync util-linux (docker: siehe README 'Voraussetzungen')"
  if [ "$DRY" = 1 ]; then
    printf 'DRY: fehlende Werkzeuge:%s (auf dem Host: %s)\n' "$MISSING" "$HINT"
  else
    die "fehlende Werkzeuge:$MISSING - installieren: $HINT"
  fi
fi
if command -v docker >/dev/null 2>&1; then
  docker compose version >/dev/null 2>&1 ||
    log "WARN: 'docker compose' (Plugin) nicht verfuegbar - die Units brauchen es."
fi
command -v ansible-playbook >/dev/null 2>&1 ||
  log "WARN: ansible-playbook fehlt - homelab-ansible-export.service wird erst mit 'apt install ansible' laufen."

PROMDIR=${PROM_TEXTFILE_DIR:-/var/lib/prometheus/node-exporter}
if [ ! -d "$PROMDIR" ]; then
  log "WARN: $PROMDIR fehlt - prometheus-node-exporter installieren (Ubuntu-Paket),"
  log "      sonst sind die Frische-Metriken unsichtbar und *NeverRan-Alerts feuern dauerhaft."
fi

# --- .env (nur lesen; Pfade daraus anlegen) ----------------------------------
if [ ! -f "$ENV_FILE" ]; then
  if [ "$DRY" = 1 ]; then
    log "DRY-Hinweis: $ENV_FILE fehlt - real wuerde das Skript hier abbrechen."
    log "             Erst cp .env.example .env und die Werte setzen (README-Tabelle)."
  else
    die "$ENV_FILE fehlt - erst anlegen: cd $REPO_ROOT/backup && cp .env.example .env (Werte: README 'Konkrete .env-Werte')"
  fi
fi
env_value() { # gleicher Parser wie monitoring/host-inventory.sh
  [ -f "$ENV_FILE" ] || return 0
  sed -n "s|^$1=||p" "$ENV_FILE" | tail -n 1
}

for V in S3_STAGING_DIR VPS_STAGING_DIR RESTORE_DIR VM_BACKUP_DIR PAPERLESS_EXPORT_DIR; do
  P=$(env_value "$V")
  if [ -n "$P" ]; then
    run mkdir -p "$P"
  else
    log "skip $V (nicht in .env gesetzt - optional bzw. erst konfigurieren)"
  fi
done
VMCFG=$(env_value VM_CONFIG_DIR)
if [ -n "$VMCFG" ]; then
  run mkdir -p "$VMCFG/libvirt-config" "$VMCFG/ansible"
  # Klartext-Exporte (ansible/) und Push-Ziel: 700, Besitzer kommt unten mit
  # dem vmpush-Setup (chown -R auf den rrsync-Root).
  run chmod 700 "$VMCFG" "$VMCFG/ansible"
else
  log "skip VM_CONFIG_DIR (nicht gesetzt)"
fi

# --- Push-User vmpush (optional, nur mit PUSH_PUBKEY) -------------------------
if [ -n "${PUSH_PUBKEY:-}" ]; then
  [ -n "${PUSH_FROM_IP:-}" ] ||
    die "PUSH_FROM_IP fehlt (LAN-IP des KVM-Hosts fuer die from=-Restriction)"
  ROOT=${VM_INCOMING_ROOT:-/mnt/hdd/vm-incoming}
  # Login-Shell MUSS /bin/sh sein: sshd fuehrt den Forced Command als
  # 'shell -c' aus - nologin meldet nur 'This account is currently not
  # available.' bzw. rsync 'protocol version mismatch' (README Fehlerbilder).
  id vmpush >/dev/null 2>&1 ||
    run useradd --system --home "$ROOT" --shell /bin/sh vmpush
  run mkdir -p "$ROOT/vm-backups/libvirt-config" "$ROOT/vzdump" "$ROOT/.ssh"
  RRSYNC=$(command -v rrsync 2>/dev/null || true)
  if [ -z "$RRSYNC" ] && [ -x /usr/share/doc/rsync/support/rrsync ]; then
    RRSYNC=/usr/share/doc/rsync/support/rrsync
  fi
  [ -n "$RRSYNC" ] || die "rrsync nicht gefunden (apt install rsync; Kandidat: /usr/share/doc/rsync/support/rrsync)"
  AK="$ROOT/.ssh/authorized_keys"
  LINE="restrict,from=\"$PUSH_FROM_IP\",command=\"$RRSYNC $ROOT\" $PUSH_PUBKEY"
  if [ -f "$AK" ] && [ "$(cat "$AK" 2>/dev/null)" != "$LINE" ]; then
    run cp "$AK" "$AK.bak"
  fi
  put_file "$AK" "$LINE" 600
  run chown -R vmpush:vmpush "$ROOT"
  run chmod 700 "$ROOT" "$ROOT/.ssh"
  run chmod 600 "$AK"
  log "vmpush eingerichtet (rrsync-Root $ROOT, from=$PUSH_FROM_IP)."
else
  log "PUSH_PUBKEY nicht gesetzt - vmpush-Setup uebersprungen."
  log "  Manuell: backup/ssh/README.md, oder erneut mit PUSH_PUBKEY=... PUSH_FROM_IP=..."
fi

# --- Units/Timer installieren -------------------------------------------------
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
env_lines() { # var-namen... -> "Environment=VAR=WERT"-Zeilen
  OUT=""
  for V in "$@"; do
    eval "VAL=\${$V:-}"
    if [ -n "$VAL" ]; then
      # Werte mit Whitespace MUESSEN als ganze Zuweisung gequotet werden:
      # 'Environment=VAR=a b' weist systemd nur VAR=a zu und verwirft 'b' als
      # ungueltige eigene Zuweisung ("Invalid environment assignment").
      # Quoting nur bei Bedarf, damit Pfade/IPs byte-stabil bleiben.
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
      # Whitespace (Environment="VAR=a b"), der Name steht hinter dem Quote.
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
for U in homelab-backup homelab-backup-check homelab-backup-maintenance \
         homelab-backup-restore-check homelab-vps-backup; do
  install_unit "$REPO_ROOT/backup/systemd/$U.service" "$SYSTEMD_DIR/$U.service"
  install_unit "$REPO_ROOT/backup/systemd/$U.timer" "$SYSTEMD_DIR/$U.timer"
  manage_dropin "$U.service" "$(env_lines PROM_TEXTFILE_DIR)"
done
install_unit "$REPO_ROOT/ansible/systemd/homelab-ansible-export.service" \
  "$SYSTEMD_DIR/homelab-ansible-export.service"
install_unit "$REPO_ROOT/ansible/systemd/homelab-ansible-export.timer" \
  "$SYSTEMD_DIR/homelab-ansible-export.timer"
manage_dropin homelab-ansible-export.service "$(env_lines PROM_TEXTFILE_DIR)"

# --- Crons ---------------------------------------------------------------------
CRON_ENV=""
if [ -n "${PROM_TEXTFILE_DIR:-}" ]; then
  CRON_ENV="OUT_DIR=$PROM_TEXTFILE_DIR "
fi
put_file "$CRON_DIR/homelab-staging-metrics" \
"# Homelab Staging-Wachstum (alle 6 h) - installiert von backup/install/backup-host.sh
0 */6 * * * root ${CRON_ENV}$REPO_ROOT/backup/monitoring/staging-metrics.sh >> /var/log/staging-metrics.log 2>&1"
if [ -n "${PAPERLESS_CONTAINER:-}" ]; then
  put_file "$CRON_DIR/paperless-export" \
"# Paperless document_exporter (01:00, vor dem Backup-Lauf) - backup/install/backup-host.sh
0 1 * * * root docker exec $PAPERLESS_CONTAINER document_exporter -d -f /export >> /var/log/paperless-export.log 2>&1"
else
  log "PAPERLESS_CONTAINER nicht gesetzt - Cron-Vorlage (manuell anpassen):"
  log "  /etc/cron.d/paperless-export:"
  log "  0 1 * * * root docker exec <paperless-webserver> document_exporter -d -f /export >> /var/log/paperless-export.log 2>&1"
fi

run systemctl daemon-reload

# --- Timer -----------------------------------------------------------------------
TIMERS="homelab-backup.timer homelab-backup-check.timer homelab-backup-maintenance.timer homelab-backup-restore-check.timer homelab-ansible-export.timer"
if [ -n "$(env_value VPS_STRATO_SSH)" ]; then
  TIMERS="$TIMERS homelab-vps-backup.timer"
else
  log "homelab-vps-backup.timer bleibt aus (VPS_STRATO_SSH leer in .env - stiller Skip, kein Fehler)."
fi
if [ "$ENABLE" = 1 ]; then
  # TIMERS absichtlich unquoted: Word-Splitting der Liste (ein Argument je Timer)
  run systemctl enable --now $TIMERS
else
  log "Timer NICHT enabled (kein -e). Nach Buckets/Secrets/init.sh und dem ersten"
  log "manuellen Lauf (SETUP.md Schritt 4) erneut mit -e laufen lassen, oder:"
  log "  sudo systemctl enable --now $TIMERS"
fi

log "Fertig. Naechste Schritte (SETUP.md, Schritt 4):"
log "  1. Secrets: backup/config/restic-password + rclone.conf (chmod 600) - README"
log "  2. S3-Buckets anlegen + haerten (Object Lock bei Erstellung!) - README"
log "  3. App-Dumps: Immich 02:00/keep 30, Paperless-Cron 01:00, AIO-Borg vor 02:00"
log "  4. cd $REPO_ROOT/backup && docker compose build && docker compose run --rm backup /scripts/init.sh"
log "  5. Alert-Regeln in Prometheus (monitoring/prometheus-alerts.yml)"
log "  6. Ersten Backup-Lauf MANUELL in tmux fahren (GDrive-Tagesquota!):"
log "     docker compose run --rm backup /scripts/backup.sh"
log "  7. Danach Timer enablen (-e erneut laufen lassen)"
