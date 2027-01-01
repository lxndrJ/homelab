#!/bin/sh
# Read-only Host-Inventar fuer den Pfad- und Deploy-Abgleich des Backup-Stacks.
#
# Gibt ausschliesslich Namen, Groessen, Mounts, Rechte und Metrikwerte aus.
# Es werden nie Secret-Werte ausgegeben: die echte .env wird nur fuer eine
# Whitelist von Pfad-/Schalter-Variablen ausgelesen (Keys, Token, Passwoerter,
# SSH-Inhalte bleiben unberuehrt). Unit-Dateien werden mit dem Repo-Stand
# verglichen (byte-identisch nach Repo-Pfad-Substitution?) und Drop-ins nach
# ueberschriebenen VARIABLENNAMEN durchsucht - beides nur als Befund
# (OK/ABWEICHEND/Variablenliste), nie als Dateiausgabe: ein Drop-in ist der
# einzige Ort, an dem ein altes Environment=DUMP_IMAGES=yes die Unit
# aushebeln koennte, und genau das soll hier sichtbar werden.
#
# Auf jedem beteiligten Host ausfuehren (Docker-/Backup-Host und KVM-Host):
#   cd /srv/homelab && git fetch origin
#   git show origin/<branch>:backup/monitoring/host-inventory.sh > /tmp/host-inventory.sh
#   sh /tmp/host-inventory.sh | tee /tmp/inventar-$(hostname).txt
#
# REPO=/pfad/zum/homelab sh /tmp/host-inventory.sh   falls das Repo woanders liegt.
# Vor dem Weitergeben ggf. Hostnamen/IPs schwaerzen (findmnt, lsblk, virsh, cron).
set -u

REPO=${REPO:-/srv/homelab}
ENV_FILE="$REPO/backup/.env"
# Default = textfile-Verzeichnis des Ubuntu/Debian-Pakets prometheus-node-exporter
# (dasselbe, das die Units ueber PROM_TEXTFILE_DIR benutzen). Beide Kandidaten
# werden unten ohnehin geprueft; TEXTFILE_DIR=... ueberschreibt bei Bedarf.
TEXTFILE_DIR=${TEXTFILE_DIR:-/var/lib/prometheus/node-exporter}
# SYSTEMD_DIR: Override fuer Sandbox-Tests (wie in den install-Skripten) -
# read-only, Default unveraendert.
SYSTEMD_DIR=${SYSTEMD_DIR:-/etc/systemd/system}

have() { command -v "$1" >/dev/null 2>&1; }
sec() { printf '\n===== %s =====\n' "$*"; }

# .env-Wert holen, OHNE die Datei zu sourcen (einzelne Werte enthalten
# unquoted Leerzeichen, z. B. VPS_STRATO_SYNC_PATHS).
env_value() {
  [ -f "$ENV_FILE" ] || return 0
  sed -n "s|^$1=||p" "$ENV_FILE" | tail -n 1
}

# Pfad-Check: Existenz, Typ, Dateisystem, Eintragszahl, Groesse, erste Namen.
pfad() {
  label=$1
  p=$2
  if [ -z "$p" ]; then
    printf '%-24s <nicht gesetzt>\n' "$label"
    return 0
  fi
  if [ ! -e "$p" ]; then
    printf '%-24s FEHLT              %s\n' "$label" "$p"
    return 0
  fi
  if [ -d "$p" ]; then
    typ="dir"
    anz=$(ls -A "$p" 2>/dev/null | wc -l | tr -d ' ')
    if have timeout; then
      groesse=$(timeout 90 du -sh "$p" 2>/dev/null | cut -f1)
      [ -n "$groesse" ] || groesse="(du>90s)"
    else
      groesse=$(du -sh "$p" 2>/dev/null | cut -f1)
    fi
    namen=$(ls -A "$p" 2>/dev/null | head -8 | tr '\n' ' ')
  else
    typ="file"
    anz="-"
    groesse=$(du -h "$p" 2>/dev/null | cut -f1)
    namen="-"
  fi
  if have findmnt; then
    mnt=$(findmnt -no TARGET,FSTYPE --target "$p" 2>/dev/null | head -1)
  else
    mnt=$(df -P "$p" 2>/dev/null | tail -1 | awk '{print $NF}')
  fi
  printf '%-24s %-4s %-9s %-22s %s\n' "$label" "$typ" "${groesse:-?}" "${mnt:-?}" "$p"
  printf '%-24s      Eintraege: %s | zuerst: %s\n' "" "${anz}" "${namen}"
}

# Erwartung pruefen und mit OK/WARN kennzeichnen.
erwartung() {
  if eval "$2" >/dev/null 2>&1; then
    printf 'OK    %s\n' "$1"
  else
    printf 'WARN  %s\n' "$1"
  fi
}

sec "Host"
printf 'hostname: %s\n' "$(hostname 2>/dev/null)"
printf 'datum:    %s\n' "$(date -Is 2>/dev/null)"
uname -srm
[ -r /etc/os-release ] && grep -E '^(PRETTY_NAME|VERSION)=' /etc/os-release
printf 'REPO:     %s\n' "$REPO"
if [ -d "$REPO/.git" ]; then
  printf 'git:      %s\n' "$(git -C "$REPO" log --oneline -1 2>/dev/null)"
  printf 'branch:   %s\n' "$(git -C "$REPO" rev-parse --abbrev-ref HEAD 2>/dev/null)"
  printf 'status:   %s\n' "$(git -C "$REPO" status --porcelain 2>/dev/null | wc -l | tr -d ' ') geaenderte Dateien"
else
  echo "WARN  $REPO ist kein git-Checkout"
fi

sec "Werkzeuge"
for t in flock docker du findmnt df timeout rclone restic mc aws borg qemu-img virsh ansible-playbook git; do
  # Formatstring darf nicht mit '-' beginnen: dash (auf Ubuntu /bin/sh) lehnt
  # 'printf -- ...' ab ("Illegal option -"), BusyBox ash nicht. Deshalb das
  # Minus als Argument uebergeben statt ins Format zu schreiben.
  if have "$t"; then
    printf '%-6s %-18s %s\n' "OK" "$t" "$(command -v "$t")"
  else
    printf '%-6s %-18s %s\n' "-" "$t" "nicht installiert"
  fi
done
have docker && docker compose version 2>/dev/null | head -1
have flock && printf 'flock: %s\n' "$(flock --version 2>&1 | head -1)"
[ -w /run/lock ] && echo "OK    /run/lock beschreibbar (flock-Datei)" || echo "WARN  /run/lock nicht beschreibbar"

sec "backup/.env (nur Pfad-/Schalter-Variablen, keine Secrets)"
for v in BACKUP_TARGET_GDRIVE BACKUP_TARGET_S3 \
         RCLONE_REMOTE RCLONE_PATH S3_RCLONE_REMOTE S3_RCLONE_PATH \
         AIO_BORG_S3_PATH S3_OBJECT_LOCK_DAYS IMMICH_S3_CRYPT_REMOTE \
         IMMICH_DATA PAPERLESS_DATA PAPERLESS_EXPORT_DIR N8N_DATA \
         BAUKASTEN_QUEUE_DIR TRAEFIK_CONFIG AIO_BORG_DIR \
         VM_CONFIG_DIR VM_BACKUP_DIR S3_STAGING_DIR VPS_STAGING_DIR \
         RESTORE_DIR RESTORE_TMP_DIR \
         VPS_STRATO_STACK_DIR VPS_S3_PATH VPS_STRATO_SYNC_PATHS \
         RCLONE_BWLIMIT VPS_RCLONE_BWLIMIT \
         RESTORE_CHECK_TAG RESTORE_CHECK_S3_PACKS RESTORE_CHECK_HEAD_BYTES \
         VM_DUMP_QUIET_MINUTES RESTIC_CHECK_SUBSET \
         KEEP_DAILY KEEP_WEEKLY KEEP_MONTHLY KEEP_YEARLY TZ; do
  printf '%-26s %s\n' "$v" "$(env_value "$v")"
done
[ -f "$ENV_FILE" ] || echo "WARN  $ENV_FILE nicht gefunden (auf dem KVM-Host normal)"

sec "Secrets: nur Existenz und Rechte (Inhalt wird nie gelesen)"
for f in "$ENV_FILE" "$REPO/backup/config/rclone.conf" "$REPO/backup/config/restic-password" \
         "$REPO/backup/config/ssh-vps/id_ed25519" "$REPO/backup/config/ssh-vps/known_hosts" \
         "$REPO/ansible/inventory.ini" "$REPO/ansible/ansible.cfg" "$REPO/ansible/known_hosts"; do
  if [ -e "$f" ]; then
    printf 'vorhanden  %s %s:%s  %s\n' "$(ls -l "$f" | awk '{print $1}')" \
      "$(ls -l "$f" | awk '{print $3}')" "$(ls -l "$f" | awk '{print $4}')" "$f"
  else
    printf 'fehlt      %s\n' "$f"
  fi
done
if have git; then printf "git-ignorierte Eintraege: %s\n" "$(git -C "$REPO" status --porcelain --ignored 2>/dev/null | grep -c "^!!")"; fi

sec "Dateisysteme und Mounts"
if have df; then
  # BusyBox-df kennt -T/-x nicht: dann auf die einfache Variante ausweichen.
  out=$(df -hT -x tmpfs -x devtmpfs -x overlay 2>/dev/null)
  [ -n "$out" ] || out=$(df -h 2>/dev/null)
  printf '%s\n' "${out:-(df lieferte keine Ausgabe)}"
fi
if have findmnt; then
  echo "--- Netzwerk-Mounts (NFS/CIFS/sshfs) ---"
  out=$(findmnt -t nfs,nfs4,cifs,fuse.sshfs -o TARGET,SOURCE,FSTYPE 2>/dev/null)
  printf '%s\n' "${out:-(keine Netzwerk-Mounts)}"
fi
have lsblk && lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT 2>/dev/null

sec "LVM: Volume Groups, Logical Volumes, freie Extents"
if have vgs; then
  vgs -o vg_name,pv_count,vg_size,vg_free,vg_free_count 2>/dev/null
else
  echo "(vgs nicht verfuegbar)"
fi
if have lvs; then
  echo "--- LVs inkl. Mount-Status (Kandidaten fuer Dumps/Staging) ---"
  # read-only-Schleife: keine Variablen, die aus der Subshell heraus muessten
  lvs --noheadings -o lv_path,lv_size,vg_name,lv_name 2>/dev/null |
  while read -r path size vg lv; do
    [ -n "$path" ] || continue
    fstype=$(lsblk -no FSTYPE "$path" 2>/dev/null | head -1)
    if have findmnt; then
      mnt=$(findmnt -no TARGET --source "$path" 2>/dev/null | head -1)
    else
      mnt=$(df -P "$path" 2>/dev/null | tail -1 | awk '{print $NF}')
    fi
    if [ -n "$mnt" ] && [ "$mnt" != "$path" ]; then
      status="gemountet auf $mnt"
    elif [ -n "$fstype" ]; then
      status="hat $fstype, ist aber NICHT gemountet"
    else
      status="OHNE Dateisystem (mkfs noetig)"
    fi
    printf '%-42s %-8s %s/%s: %s\n' "$path" "${size:-?}" "$vg" "$lv" "$status"
  done
else
  echo "(lvs nicht verfuegbar)"
fi

sec "Backup-Quellen und Staging (Pfade aus der .env)"
pfad IMMICH_DATA "$(env_value IMMICH_DATA)"
pfad PAPERLESS_DATA "$(env_value PAPERLESS_DATA)"
pfad PAPERLESS_EXPORT_DIR "$(env_value PAPERLESS_EXPORT_DIR)"
pfad N8N_DATA "$(env_value N8N_DATA)"
pfad BAUKASTEN_QUEUE_DIR "$(env_value BAUKASTEN_QUEUE_DIR)"
pfad TRAEFIK_CONFIG "$(env_value TRAEFIK_CONFIG)"
pfad AIO_BORG_DIR "$(env_value AIO_BORG_DIR)"
pfad VM_CONFIG_DIR "$(env_value VM_CONFIG_DIR)"
pfad VM_BACKUP_DIR "$(env_value VM_BACKUP_DIR)"
pfad S3_STAGING_DIR "$(env_value S3_STAGING_DIR)"
pfad VPS_STAGING_DIR "$(env_value VPS_STAGING_DIR)"
pfad RESTORE_DIR "$(env_value RESTORE_DIR)"

sec "Struktur-Checks, von denen Skripte abhaengen"
AIO=$(env_value AIO_BORG_DIR)
IMMICH=$(env_value IMMICH_DATA)
VMCFG=$(env_value VM_CONFIG_DIR)
VMS=$(env_value VM_BACKUP_DIR)
STAGE=$(env_value S3_STAGING_DIR)
RTMP=$(env_value RESTORE_TMP_DIR)

if [ -n "$AIO" ]; then
  erwartung "AIO-Borg-Repo hat borg-Layout (config + data/) - sonst greift der byte_check auf config nicht: $AIO" \
    "[ -f '$AIO/config' ] && [ -d '$AIO/data' ]"
  erwartung "kein aio-lockfile (AIO-Backup laeuft nicht dauerhaft)" "[ ! -e '$AIO/aio-lockfile' ]"
else
  echo "uebersprungen: AIO_BORG_DIR nicht gesetzt"
fi

if [ -n "$IMMICH" ]; then
  erwartung "Immich-DB-Dumps liegen in IMMICH_DATA/backups - sonst schlaegt immich-crypt-listing fehl: $IMMICH/backups" \
    "[ -d '$IMMICH/backups' ] && [ -n \"\$(ls -A '$IMMICH/backups' 2>/dev/null)\" ]"
  printf '      neueste Dump-Datei: %s\n' "$(ls -1t "$IMMICH/backups" 2>/dev/null | head -1)"
else
  echo "uebersprungen: IMMICH_DATA nicht gesetzt"
fi

if [ -n "$VMCFG" ]; then
  erwartung "VM_CONFIG_DIR enthaelt ansible/ (Export des Ansible-Playbooks): $VMCFG/ansible" "[ -d '$VMCFG/ansible' ]"
  erwartung "VM_CONFIG_DIR enthaelt libvirt-config/ (per vm-push.sh vom KVM-Host): $VMCFG/libvirt-config" "[ -d '$VMCFG/libvirt-config' ]"
  erwartung "libvirt-config/lvm/ vorhanden (LVM-Metadaten)" "[ -d '$VMCFG/libvirt-config/lvm' ]"
  erwartung "VM-Configs sind frisch (Push laeuft; backup.sh meldet sonst vm-push-stale)" \
    "[ -n \"\$(find '$VMCFG' -type f -mtime -2 2>/dev/null | head -n 1)\" ]"
else
  echo "uebersprungen: VM_CONFIG_DIR nicht gesetzt"
fi

if [ -n "$VMS" ]; then
  erwartung "keine scratch-* oder *.partial-Reste im Dump-Verzeichnis (Guard wuerde sonst dauernd anspringen): $VMS" \
    "[ -z \"\$(ls -A '$VMS'/scratch-* '$VMS'/*.partial 2>/dev/null)\" ]"
  printf '      Dump-Dateien: %s\n' "$(ls -1 "$VMS" 2>/dev/null | head -8 | tr '\n' ' ')"
else
  echo "uebersprungen: VM_BACKUP_DIR nicht gesetzt"
fi

if [ -n "$STAGE" ]; then
  erwartung "lokales S3-Staging-Repo ist initialisiert (config-Datei): $STAGE" "[ -f '$STAGE/config' ]"
else
  echo "uebersprungen: S3_STAGING_DIR nicht gesetzt"
fi

if [ -n "$RTMP" ]; then
  erwartung "RESTORE_TMP_DIR existiert oder ist anlegbar: $RTMP" "[ -d '$RTMP' ]"
else
  echo "RESTORE_TMP_DIR nicht gesetzt (Default /tmp im Container)"
fi

sec "Zeit, Zeitzone und NTP (Timing-Kette)"
# OnCalendar= wird in der SYSTEM-Zeitzone ausgewertet, und die Kette laeuft
# ueber zwei Hosts: KVM-Host 00:30 Config-Export / 02:00 Push (am 1. dazu
# 18:00 Image-Dump und 21:00 Push), Backup-Host 03:00 backup.sh.
# Unterschiedliche Zeitzonen verschieben die Reihenfolge UNBEMERKT - bei
# einer Stunde Offset startet backup.sh, waehrend der Push noch laeuft, und
# der Guard vm-dump-laeuft ueberspringt den Tag 'vms'. Dazu vergleichen die
# Frische-Pruefungen (vm-push-stale, vm-dump-laeuft) mtimes, die per rsync -a
# vom KVM-Host kommen: NTP muss auf BEIDEN Hosts synchron sein.
TZ_NAME=""
if have timedatectl; then
  TZ_NAME=$(timedatectl show -p Timezone --value 2>/dev/null)
fi
if [ -z "$TZ_NAME" ] && [ -r /etc/timezone ]; then
  TZ_NAME=$(tr -d '[:space:]' < /etc/timezone)
fi
if [ -z "$TZ_NAME" ] && [ -e /etc/localtime ]; then
  TZ_NAME=$(readlink /etc/localtime 2>/dev/null)
  TZ_NAME=${TZ_NAME##*/zoneinfo/}
fi
printf 'Zeitzone:   %s\n' "${TZ_NAME:-(unbekannt - /etc/localtime fehlt?)}"
printf 'lokal:      %s\n' "$(date '+%Y-%m-%d %H:%M:%S %Z %z' 2>/dev/null)"
printf 'UTC:        %s\n' "$(date -u '+%Y-%m-%d %H:%M:%S UTC' 2>/dev/null)"
if have timedatectl; then
  printf 'NTP sync:   %s\n' "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)"
fi
if [ -z "$TZ_NAME" ] || [ "$TZ_NAME" = UTC ]; then
  printf 'Hinweis:    System steht auf UTC - OnCalendar= feuert dann in UTC. In\n'
  printf '            Ordnung, solange BEIDE Hosts so stehen: diesen Abschnitt auf\n'
  printf '            KVM-Host UND Backup-Host vergleichen.\n'
else
  printf 'Hinweis:    OnCalendar= feuert in %s - dieselbe Zeitzone muss auf BEIDEN\n' "$TZ_NAME"
  printf '            Hosts eingestellt sein (diesen Abschnitt dort vergleichen).\n'
fi
if have systemctl; then
  echo "--- naechste Laeufe der homelab-Timer in UTC (TZ-unabhaengig vergleichbar) ---"
  for t in "$SYSTEMD_DIR"/homelab-*.timer; do
    [ -f "$t" ] || continue
    n=$(basename "$t")
    utc=$(systemctl show "$n" -p NextElapseUSCUtc --value 2>/dev/null)
    printf '%-40s %s\n' "$n" "${utc:-n/a (nicht geladen/enabled?)}"
  done
fi

sec "systemd: Units und Timer"
if have systemctl; then
  systemctl list-unit-files 'homelab-*' --no-pager 2>/dev/null
  echo "--- naechste Laeufe ---"
  systemctl list-timers 'homelab-*' --all --no-pager 2>/dev/null
  echo "--- installierte Units: Pfade, Timeouts, Container-Namen ---"
  for u in "$SYSTEMD_DIR"/homelab-*.service; do
    [ -e "$u" ] || continue
    printf '\n-- %s\n' "$u"
    grep -E '^(WorkingDirectory|TimeoutStartSec|ExecStart|ExecStopPost|ExecStartPre|After)=' "$u" 2>/dev/null
  done
  echo "--- Abgleich installierte Units/Timer gegen das Repo ---"
  # Das Install-Skript ersetzt beim Kopieren nur den Repo-Pfad
  # (/srv/homelab -> $REPO), alles andere muss byte-identisch sein. Eine
  # Abweichung heisst: alte Unit auf dem Host. Realfall 01/2027: der Host
  # dumpete weiter JEDE Nacht Images, weil homelab-vm-dump-images.* fehlte und
  # in der alten homelab-vm-dump.service noch DUMP_IMAGES=yes stand.
  # Dateiinhalte werden hier NICHT ausgegeben, nur OK/ABWEICHEND/nicht
  # installiert - "nicht installiert" ist auf dem jeweils anderen Host normal
  # (KVM-Host: vm-*; Backup-Host: backup-*/vps/ansible).
  if have git && [ -d "$REPO/.git" ]; then
    printf 'Repo-Stand: %s (%s)\n' \
      "$(git -C "$REPO" rev-parse --short HEAD 2>/dev/null)" \
      "$(git -C "$REPO" rev-parse --abbrev-ref HEAD 2>/dev/null)"
    ahead=$(git -C "$REPO" rev-list --count HEAD..origin/main 2>/dev/null)
    if [ -n "$ahead" ] && [ "$ahead" != 0 ]; then
      printf 'ACHTUNG:    origin/main ist %s Commit(s) voraus - erst git pull, sonst\n' "$ahead"
      printf '            vergleicht dieser Abgleich gegen einen veralteten Stand.\n'
    fi
  else
    printf 'Repo-Stand: unbekannt (kein git oder %s/.git fehlt)\n' "$REPO"
  fi
  for q in "$REPO"/backup/systemd/*.service "$REPO"/backup/systemd/*.timer \
           "$REPO"/ansible/systemd/*.service "$REPO"/ansible/systemd/*.timer; do
    [ -f "$q" ] || continue
    n=$(basename "$q")
    i="$SYSTEMD_DIR/$n"
    if [ ! -f "$i" ]; then
      printf '%-42s nicht installiert\n' "$n"
    elif sed "s|/srv/homelab|$REPO|g" "$q" | diff -q - "$i" >/dev/null 2>&1; then
      printf '%-42s OK (identisch mit Repo)\n' "$n"
    else
      printf '%-42s ABWEICHEND -> git pull + install-Skript erneut\n' "$n"
    fi
  done
  echo "--- Drop-ins (bewusste Overrides, kein Abweichungs-Fund) ---"
  # Nur die Dateinamen und die UEBERSCHRIEBENEN VARIABLENNAMEN, keine Werte:
  # ein Drop-in ist der einzige Ort, an dem z. B. ein altes DUMP_IMAGES=yes
  # die Unit aushebeln kann (Environment= im Drop-in gewinnt gegen die Unit).
  FOUND_DROPIN=0
  for d in "$SYSTEMD_DIR"/homelab-*.service.d "$SYSTEMD_DIR"/homelab-*.timer.d; do
    [ -d "$d" ] || continue
    for f in "$d"/*.conf; do
      [ -f "$f" ] || continue
      FOUND_DROPIN=1
      vars=$(grep -h '^Environment=' "$f" 2>/dev/null |
             sed 's/^Environment=//; s/^"//; s/=.*//' | tr '\n' ' ')
      printf '%s\n   Variablen: %s\n' "$f" "${vars:-(keine Environment-Zeilen)}"
    done
  done
  [ "$FOUND_DROPIN" = 1 ] || echo "(keine Drop-ins installiert)"
  echo "--- fehlgeschlagene Units ---"
  systemctl --failed --no-pager 2>/dev/null | head -20
else
  echo "(kein systemctl - Container?)"
fi

sec "node_exporter und textfile collector"
# node_exporter heisst je nach Installationsweg anders: upstream-Binary
# "node_exporter", Distro-Paket "prometheus-node-exporter" (Ubuntu/Debian,
# Binary /usr/bin/prometheus-node-exporter), oder Container. Ein blosser
# "command -v node_exporter"-Check gibt deshalb falsch "nicht installiert".
for b in node_exporter prometheus-node-exporter; do
  if have "$b"; then
    printf '%-7s Binary im PATH: %s\n' "OK" "$(command -v "$b")"
  else
    # Formatstring nie mit '-' beginnen (dash: "Illegal option -")
    printf '%-7s Binary nicht im PATH: %s\n' "-" "$b"
  fi
done
[ -x /usr/local/bin/node_exporter ] && printf 'OK     /usr/local/bin/node_exporter vorhanden\n'
if have systemctl; then
  printf 'Units:  %s\n' "$(systemctl list-unit-files 'node_exporter*' 'prometheus-node-exporter*' --no-pager 2>/dev/null | grep -E 'node.exporter' | tr '\n' '|')"
  printf 'aktiv:  %s\n' "$(systemctl is-active prometheus-node-exporter node_exporter 2>/dev/null | tr '\n' ' ')"
fi
if have docker && docker ps >/dev/null 2>&1; then
  c=$(docker ps --format '{{.Names}} {{.Image}}' 2>/dev/null | grep -i 'node.exporter')
  [ -n "$c" ] && printf 'Container: %s (textfile-Dir muss dann ein Mount sein!)\n' "$c"
fi
if have ss; then
  out=$(ss -ltnp 2>/dev/null | grep ':9100' | head -2)
  if [ -n "$out" ]; then printf 'Port 9100: hoert\n%s\n' "$out"; else printf 'Port 9100: nichts\n'; fi
fi

echo "--- wirksames textfile-Verzeichnis (Konfiguration) ---"
if [ -r /etc/default/prometheus-node-exporter ]; then
  printf '/etc/default/prometheus-node-exporter:\n'
  grep -i 'textfile\|ARGS' /etc/default/prometheus-node-exporter 2>/dev/null | head -3
fi
have systemctl && systemctl cat prometheus-node-exporter node_exporter 2>/dev/null |
  grep -i 'textfile' | head -3
have ps && ps ax 2>/dev/null | grep -o 'collector\.textfile\.directory=[^ ]*' | head -2

echo "--- Kandidaten-Verzeichnisse und ihr Inhalt ---"
seen_dirs=""
for d in "$TEXTFILE_DIR" /var/lib/node_exporter/textfile /var/lib/prometheus/node-exporter; do
  # Duplikate ueberspringen (TEXTFILE_DIR ist oft gleich dem ersten Kandidaten);
  # die festen Pfade enthalten keine Leerzeichen, deshalb reicht der Vergleich.
  case " $seen_dirs " in *" $d "*) continue ;; esac
  seen_dirs="$seen_dirs $d"
  if [ -d "$d" ]; then
    printf '%-7s %s (%s Eintraege)\n' "OK" "$d" "$(ls -A "$d" 2>/dev/null | wc -l | tr -d ' ')"
    ls -l "$d" 2>/dev/null | head -12
    grep -h -v '^#' "$d"/*.prom 2>/dev/null | head -20
  else
    printf '%-7s %s\n' "FEHLT" "$d"
  fi
done

echo "--- Abgleich: wohin schreiben die homelab-Units? ---"
# Die Units schreiben nach $PROM_TEXTFILE_DIR (Environment= in der Unit, per
# Drop-in ueberschreibbar). Weicht das vom node_exporter-Verzeichnis ab, sind
# ALLE Frische-Metriken unsichtbar und die *NeverRan-Alerts feuern dauerhaft.
unit_dirs=$(grep -h '^Environment=PROM_TEXTFILE_DIR=' "$SYSTEMD_DIR"/homelab-*.service 2>/dev/null |
  sed 's|^Environment=PROM_TEXTFILE_DIR=||' | sort -u)
printf '%s\n' "${unit_dirs:-(keine installierten homelab-Units gefunden - Default waere /var/lib/prometheus/node-exporter)}"
for d in $unit_dirs; do
  [ -d "$d" ] || printf 'WARN   Unit-Ziel %s existiert nicht (node_exporter liest dort nichts)\n' "$d"
done

sec "Cron"
if [ -d /etc/cron.d ]; then
  ls -l /etc/cron.d 2>/dev/null
  echo "--- Eintraege mit Backup-Bezug ---"
  grep -rEi 'paperless|qcow2-metrics|staging-metrics|document_exporter|homelab' /etc/cron.d /etc/crontab 2>/dev/null | head -20
fi

sec "Docker (nur Namen/Images, keine Konfiguration)"
if have docker; then
  docker compose version >/dev/null 2>&1 &&
    (cd "$REPO/backup" 2>/dev/null && docker compose ps 2>/dev/null | head -20)
  docker ps --format '{{.Names}}\t{{.Image}}\t{{.Status}}' 2>/dev/null | head -20
  echo "--- Waisen-Container aus Backup-Units? ---"
  docker ps -a --filter 'name=homelab-' --format '{{.Names}}\t{{.Status}}' 2>/dev/null
else
  echo "(kein docker oder kein Zugriff - auf dem KVM-Host normal)"
fi

sec "Docker-Bind-Mounts der laufenden Container (echte Quellpfade fuer die .env)"
# Nur Pfade, keine Inhalte: zeigt, wo die Host-Verzeichnisse der Apps wirklich
# liegen (IMMICH_DATA, PAPERLESS_DATA, N8N_DATA, TRAEFIK_CONFIG, AIO_BORG_DIR,
# PAPERLESS_EXPORT_DIR). Genau diese Werte gehoeren in backup/.env - die
# Defaults aus .env.example (/srv/..., /opt/...) passen oft nicht.
if have docker && docker ps >/dev/null 2>&1; then
  for c in $(docker ps --format '{{.Names}}' 2>/dev/null); do
    printf '\n-- %s\n' "$c"
    # Compose-Projektverzeichnis: genau das gehoert als compose_dirs in
    # ansible/host_vars/<backup-host>.yml (enthaelt compose.yml + .env).
    cdir=$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' "$c" 2>/dev/null)
    [ -n "$cdir" ] && printf '   compose-dir: %s\n' "$cdir"
    docker inspect -f '{{range .Mounts}}   {{.Type}}  {{.Source}} -> {{.Destination}}{{if .RW}} (rw){{else}} (ro){{end}}{{"\n"}}{{end}}' "$c" 2>/dev/null
  done
else
  echo "(kein docker oder kein Zugriff)"
fi

sec "KVM/libvirt (nur auf dem Virtualisierungshost relevant)"
if have virsh; then
  virsh list --all 2>/dev/null
  echo "--- Pools ---"
  virsh pool-list --all 2>/dev/null
  echo "--- Images/Overlays (Namen und Groessen) ---"
  for d in /srv/images /srv/images/overlays; do
    [ -d "$d" ] || continue
    printf '%s:\n' "$d"
    ls -lh "$d" 2>/dev/null | awk 'NR>1 {printf "  %-40s %s\n", $NF, $5}'
  done
fi

sec "Fertig"
echo "Ausgabe endet hier. Bitte vor dem Weitergeben Hostnamen/IPs pruefen."
