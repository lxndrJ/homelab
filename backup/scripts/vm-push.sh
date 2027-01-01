#!/bin/sh
# Schiebt VM-Configs und Image-Dumps vom KVM-Host auf den Backup-Host.
# Laeuft auf dem KVM-Host (nicht im Backup-Container), direkt nach dem
# vm-dump-Lauf: homelab-vm-push.timer 02:00, serialisiert ueber dasselbe flock
# wie homelab-vm-dump.service.
#
# Warum PUSH und nicht NFS-Pull durch den Backup-Host:
# Der Backup-Host (nextcloud) ist der internet-exponierte App-Host. Mit NFS
# braeuchte er einen Export mit rw + no_root_squash in ein Verzeichnis des
# Hypervisors - ein kompromittierter App-Host koennte dann Backups manipulieren
# und VM-Images lesen. Beim Push laeuft auf dem Hypervisor zusaetzlich KEIN
# Netzwerk-Dienst, und auf dem Backup-Host liegt nur eine authorized_keys-Zeile
# mit restrict/from/Forced Command (rrsync) fuer einen dedizierten User.
# (Der VPS-Job ist bewusst andersherum gebaut: dort ist der VPS der
# unvertraute Host und darf keine Credentials halten - "Pull, nie Push".)
#
# Einrichtung auf dem Backup-Host: backup/ssh/README.md, Abschnitt
# "VM-Push (KVM-Host -> Backup-Host)". Kurzform:
#   useradd --home /mnt/hdd/vm-incoming --shell /usr/sbin/nologin vmpush
#   authorized_keys: restrict,from=<IP-KVM>,command="rrsync /mnt/hdd/vm-incoming" <pubkey>
# und PUSH_TARGET/PUSH_*_DEST passend zu diesem rrsync-Pfad.
set -eu

log() { printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
die() { log "ERROR: $*"; exit 1; }

CONF_DIR=${CONF_DIR:-/srv/vm-backups/libvirt-config}
DUMP_DIR=${DUMP_DIR:-/srv/vzdump}
PUSH_TARGET=${PUSH_TARGET:?PUSH_TARGET=vmpush@<backup-host> erforderlich}
# Ziele auf dem Backup-Host - MUESSEN innerhalb des rrsync-Roots liegen, sonst
# lehnt der Forced Command ab. Getrennte Verzeichnisse pro Inhalt, weil rsync
# --delete benutzt wird: nie auf den Elternordner zeigen, der auch den
# Ansible-Export (ansible/) enthaelt.
PUSH_CONF_DEST=${PUSH_CONF_DEST:-vm-backups/libvirt-config}
PUSH_DUMP_DEST=${PUSH_DUMP_DEST:-vzdump}
PUSH_DUMPS=${PUSH_DUMPS:-yes}
# Quellen nach ERFOLGREICHEM Push leeren (nur Inhalt, nicht das Verzeichnis).
# Default nein: die LV ist dediziert, die zweite Kopie kostet nichts und ist ein
# lokaler Puffer, falls auf dem Backup-Host etwas schiefgeht. Sinnvoll wird "yes"
# erst, wenn die LV schrumpfen soll oder der Platz anderswo gebraucht wird.
# Sicherheit: geloescht wird ausschliesslich nach rsync-Exit 0; eine leere Quelle
# wird uebersprungen (kein --delete gegen ein leeres Verzeichnis, sonst wuerde
# das Ziel auf dem Backup-Host geleert).
PURGE_AFTER_PUSH=${PURGE_AFTER_PUSH:-no}
SSH_KEY=${SSH_KEY:-/root/.ssh/id_ed25519_vmpush}
KNOWN_HOSTS=${KNOWN_HOSTS:-/root/.ssh/known_hosts}
# SSH_OPTS und RSYNC_OPTS sind absichtlich unquoted (mehrere Optionen, ein Wert)
SSH_OPTS="-i $SSH_KEY -o UserKnownHostsFile=$KNOWN_HOSTS -o StrictHostKeyChecking=yes -o BatchMode=yes -o ConnectTimeout=30"
# -a: Rechte/UID/GID erhalten (Restore mit tar --numeric-owner -p);
# --delete: Ziel spiegelt die Quelle; --partial + --timeout: lange Uebertragung
# bricht bei Haengern ab statt ewig zu warten; --inplace bewusst NICHT, damit
# rsync Temporaer-Dateien schreibt und atomar umbenennt - ein gleichzeitig
# lesender Backup-Lauf sieht deshalb nie eine halbe Datei.
RSYNC_OPTS="-a --delete --partial --timeout=600 --info=stats1"

[ -f "$SSH_KEY" ] || die "SSH-Key fehlt: $SSH_KEY (Setup: backup/ssh/README.md)"
[ -f "$KNOWN_HOSTS" ] || die "known_hosts fehlt: $KNOWN_HOSTS (ssh-keyscan des Backup-Hosts)"
command -v rsync >/dev/null 2>&1 || die "rsync fehlt auf dem KVM-Host (apt install rsync)"

FAILURES=""
note_failure() {
  FAILURES="${FAILURES}${FAILURES:+ }$1"
  log "ERROR: '$1' fehlgeschlagen - die uebrigen Schritte laufen weiter"
}

push_dir() {
  name=$1
  src=$2
  dest=$3
  if [ ! -d "$src" ]; then
    # Kein Fehler: bei DUMP_IMAGES=no bleibt DUMP_DIR z. B. leer bzw. fehlt.
    # WICHTIG: leere/fehlende Quelle bedeutet auch "nicht pushen" - ein
    # rsync --delete gegen ein leeres Verzeichnis wuerde das Ziel leerraeumen.
    # Das ist die Absicherung fuer PURGE_AFTER_PUSH (Quelle ist danach leer).
    log "skip $name: $src existiert nicht"
    return 0
  fi
  if [ -z "$(ls -A "$src" 2>/dev/null)" ]; then
    log "skip $name: $src ist leer"
    return 0
  fi
  log "push $name: $src -> $PUSH_TARGET:$dest"
  if rsync $RSYNC_OPTS -e "ssh $SSH_OPTS" "$src/" "$PUSH_TARGET:$dest/"; then
    log "push ok: $name"
    if [ "$PURGE_AFTER_PUSH" = "yes" ]; then
      # Erst NACH erfolgreichem rsync loeschen, und nur den Inhalt (nicht das
      # Verzeichnis selbst). Das flock stellt sicher, dass kein Dump laeuft,
      # deshalb duerfen auch *.partial/scratch-* weg. Schlaegt das Loeschen
      # fehl, ist das ein eigener Fehler - die Daten sind dann aber sicher
      # gepusht, es bleibt nur der Platz belegt.
      log "purge: loesche Inhalt von $src (Push war erfolgreich)"
      find "$src" -mindepth 1 -maxdepth 1 -exec rm -rf {} + 2>/dev/null ||
        note_failure "purge-$name"
    fi
  else
    note_failure "push-$name"
  fi
}

push_dir libvirt-config "$CONF_DIR" "$PUSH_CONF_DEST"
if [ "$PUSH_DUMPS" = "yes" ]; then
  push_dir vzdump "$DUMP_DIR" "$PUSH_DUMP_DEST"
else
  log "PUSH_DUMPS=$PUSH_DUMPS - Image-Dumps werden nicht geschoben"
fi

if [ -n "$FAILURES" ]; then
  log "vm push finished WITH FAILURES: $FAILURES"
  exit 1
fi
log "vm push finished"
