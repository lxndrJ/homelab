#!/bin/sh
# Runs on the KVM/libvirt host (not inside the backup container).
# Exports VM definitions (virsh dumpxml), storage pools, UEFI NVRAM files and
# /etc/libvirt/qemu to CONF_DIR. Optionally (DUMP_IMAGES=yes) creates qcow2
# images of STOPPED VMs in DUMP_DIR; with LIVE_BACKUP=yes also running VMs
# (virsh backup-begin, pull-mode via NBD; block devices are skipped).
# With FREEZE=yes the guest filesystem is frozen for a few seconds around
# backup-begin (needs qemu-guest-agent) -> filesystem-consistent dumps.
# DOMAINS (empty = all VMs) applies to the XML export and the image dumps.
# Both directories are picked up by the backup container
# (VM_CONFIG_DIR / VM_BACKUP_DIR).
set -eu

CONF_DIR=${CONF_DIR:-/srv/vm-backups/libvirt-config}
DUMP_DIR=${DUMP_DIR:-/srv/vzdump}
DUMP_IMAGES=${DUMP_IMAGES:-no}
LIVE_BACKUP=${LIVE_BACKUP:-no}
FREEZE=${FREEZE:-no}
DOMAINS=${DOMAINS:-}

# Fehler-Buchhaltung wie in backup.sh/vm-push.sh: Einzelfehler (backup-begin,
# NBD-Port, qemu-img convert, domjobabort) werden gesammelt, die uebrigen
# Domains laufen weiter, am Ende folgt exit 1. Die Unit bleibt dann rot, die
# Frische-Metrik wird NICHT geschrieben und VmDumpTooOld feuert. Frueher wurde
# nur "ueberspringe" geloggt und exit 0 zurueckgegeben: alle Live-Dumps konnten
# still scheitern, waehrend Metrik und Backup-Lauf gruen blieben (Realfall
# 01/2027: backup-begin schlug fuer jede laufende VM fehl, Unit war gruen).
FAILURES=""
note_failure() {
  FAILURES="${FAILURES}${FAILURES:+ }$1"
  echo "ERROR: '$1' fehlgeschlagen - die uebrigen Domains laufen weiter"
}

# QEMU laeuft NICHT als root und legt die Scratch-Dateien beim Pull-Backup
# selbst an: die Scratch-Verzeichnisse muessen diesem User gehoeren, sonst
# scheitert backup-begin mit Permission denied. User/Group aus qemu.conf
# (Ubuntu-Default, wenn auskommentiert: libvirt-qemu:kvm).
QEMU_USER=$(sed -n 's/^[[:space:]]*user[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' /etc/libvirt/qemu.conf 2>/dev/null | tail -n 1)
QEMU_GROUP=$(sed -n 's/^[[:space:]]*group[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' /etc/libvirt/qemu.conf 2>/dev/null | tail -n 1)
QEMU_USER=${QEMU_USER:-libvirt-qemu}
QEMU_GROUP=${QEMU_GROUP:-kvm}

mkdir -p "$CONF_DIR/pools" "$CONF_DIR/nvram" "$DUMP_DIR"
# VM-XMLs/NVRAM/LVM-Metadaten koennen Secrets und Interna enthalten:
# Verzeichnis nur fuer root lesbar (der Backup-Container liest es per Bind-Mount
# als root; auf den Backup-Host kommt es per vm-push.sh).
chmod 700 "$CONF_DIR"

export_domain() {
  d=$1
  echo "exporting domain xml: $d"
  virsh dumpxml "$d" > "$CONF_DIR/$d.xml"

  # UEFI-NVRAM mit sichern (Pfad steht im <nvram>-Element)
  line=$(grep -o "<nvram[^<]*</nvram>" "$CONF_DIR/$d.xml" || true)
  if [ -n "$line" ]; then
    nvram=${line#*>}
    nvram=${nvram%</nvram>}
    if [ -f "$nvram" ]; then
      cp "$nvram" "$CONF_DIR/nvram/$(basename "$nvram")"
    fi
  fi
}

if [ -n "$DOMAINS" ]; then
  for d in $DOMAINS; do
    export_domain "$d"
  done
else
  for d in $(virsh list --all --name); do
    export_domain "$d"
  done
fi

for p in $(virsh pool-list --name 2>/dev/null); do
  virsh pool-dumpxml "$p" > "$CONF_DIR/pools/$p.xml"
done

cp -a /etc/libvirt/qemu "$CONF_DIR/etc-libvirt-qemu" 2>/dev/null || true

# LVM-Metadaten + Storage-Topologie (Schicht 3 des Host-Backups):
# vgcfgrestore braucht die vgcfg-Backups, um VG/LV-Layouts wiederherzustellen.
if command -v vgs >/dev/null 2>&1; then
  mkdir -p "$CONF_DIR/lvm"
  vgs > "$CONF_DIR/lvm/vgs.txt" 2>/dev/null || true
  lvs > "$CONF_DIR/lvm/lvs.txt" 2>/dev/null || true
  pvs > "$CONF_DIR/lvm/pvs.txt" 2>/dev/null || true
  vgcfgbackup -f "$CONF_DIR/lvm/vgcfg-%s.backup" >/dev/null 2>&1 || true
fi

# Live-Dump einer laufenden VM per virsh backup-begin im PULL-Modus:
# libvirt startet pro VM einen NBD-Export auf 127.0.0.1. ACHTUNG: Ubuntu 24.04
# (libvirt 10.0) verlangt einen EXPLIZITEN TCP-Port im Backup-XML ("must
# specify TCP port for now", Realfall 01/2027) - nur neuere libvirt-Versionen
# waehlen ihn selbst. Deshalb sucht find_free_port einen freien Port (ss-Scan
# ueber NBD_PORT_START..NBD_PORT_END, Default 10809-10899; python3-Fallback).
# qemu-img liest die Exports (Exportname = Disk-Target, Sicht ist raw) und
# schreibt qcow2 nach DUMP_DIR. Scratch-Dateien (Gast-Writes waehrend des
# Dumps) liegen auf der Dump-LV, libvirt/QEMU legt sie selbst an und loescht
# sie beim Job-Ende - deshalb gehoert das Scratch-Verzeichnis dem QEMU-User.
# Block-Geraete (LVs/Passthrough) und ISO-Laufwerke werden mit backup='no'
# markiert - sie sind entweder anderweitig gesichert (z. B. HDD) oder bewusst
# nicht dumpbar (z. B. Storj-Nodes).
# WICHTIG: Der Pull-Modus-Job endet NICHT von selbst, sondern erst per
# virsh domjobabort (ein Kommando "virsh backup-end" existiert in libvirt
# nicht). Ohne Abbruch blockiert der aktive Job den naechsten backup-begin.

# Freien TCP-Port fuer den NBD-Export suchen. ss (iproute2) scannt die
# LISTEN-Ports; ohne ss nimmt python3 einen Kernel-zugewiesenen Port; ohne
# beides wird der Start-Port mit Warnung benutzt (Kollision -> sichtbarer
# backup-begin-Fehler). Das Zeitfenster zwischen Scan und libvirt-Bind ist
# klein; eine Kollision meldet backup-begin und der naechste Lauf scannt neu.
find_free_port() {
  p=${NBD_PORT_START:-10809}
  end=${NBD_PORT_END:-10899}
  if command -v ss >/dev/null 2>&1; then
    while [ "$p" -le "$end" ]; do
      if ! ss -ltn 2>/dev/null | grep -q ":$p "; then
        printf '%s\n' "$p"
        return 0
      fi
      p=$((p + 1))
    done
    return 1
  fi
  if command -v python3 >/dev/null 2>&1; then
    python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()' && return 0
    return 1
  fi
  echo "WARN: weder ss noch python3 fuer die Port-Wahl - nehme $p (Kollision moeglich)" >&2
  printf '%s\n' "$p"
}

dump_running_vm() {
  d=$1
  xml=$(mktemp "/tmp/homelab-backup-$d.XXXXXX")
  jobxml=$(mktemp "/tmp/homelab-backup-$d-job.XXXXXX")
  scratch_dir="$DUMP_DIR/scratch-$d"
  mkdir -p "$scratch_dir"
  # QEMU muss hier die Scratch-Datei anlegen koennen (siehe QEMU_USER oben).
  chown "$QEMU_USER:$QEMU_GROUP" "$scratch_dir" 2>/dev/null ||
    echo "  WARN: chown $QEMU_USER:$QEMU_GROUP auf $scratch_dir fehlgeschlagen"
  chmod 700 "$scratch_dir"

  disks_raw=$(virsh domblklist "$d" --details)

  # Dumpbare Datei-Disks (Exportname = Disk-Target); ISO-Medien und
  # Block-Geraete/Passthrough sind bewusst nicht dabei.
  # ACHTUNG Spalten von domblklist --details: Type Device Target Source
  # -> Target = $3, Source = $4. NICHT $2 (das ist Device = "disk"/"cdrom"):
  # damit hiesse im Backup-XML jeder Disk <disk name="disk"> und
  # backup-begin wuerde fuer JEDE VM fehlschlagen (Realfall 01/2027).
  targets=$(printf '%s\n' "$disks_raw" | awk '
    $1 == "file" && $4 != "" && $4 != "-" && $4 !~ /\.iso$/ { print $3 }')
  printf '%s\n' "$disks_raw" | awk '
    $1 == "Type" || $3 == "" || $3 == "Target" { next }
    $1 == "file" && $4 != "" && $4 != "-" && $4 !~ /\.iso$/ { next }
    { print "  skip " $3 " (Block-Geraet/Passthrough/ISO)" }'

  if [ -z "$targets" ]; then
    echo "  keine dumpbaren Datei-Disks fuer $d, ueberspringe"
    rm -f "$xml" "$jobxml"
    rm -rf "$scratch_dir"
    return 0
  fi

  # Backup-XML: Pull-Modus, NBD-Server nur auf localhost. Der Port MUSS
  # explizit angegeben werden (libvirt 10.0/Ubuntu 24.04: "must specify TCP
  # port for now") - find_free_port sucht einen freien. Nicht gelistete Disks
  # wuerde libvirt mit Default-Einstellungen ebenfalls sichern wollen ->
  # Block-/ISO-Disks explizit backup='no' setzen.
  port=$(find_free_port) || {
    echo "  kein freier NBD-Port im Bereich ${NBD_PORT_START:-10809}-${NBD_PORT_END:-10899} fuer $d"
    note_failure "nbd-port-$d"
    rm -f "$xml" "$jobxml"
    rm -rf "$scratch_dir"
    return 0
  }
  {
    echo "<domainbackup mode='pull'>"
    echo "  <server transport='tcp' name='127.0.0.1' port='$port'/>"
    echo "  <disks>"
    printf '%s\n' "$disks_raw" | awk -v scratch="$scratch_dir" '
      $1 == "Type" || $3 == "" || $3 == "Target" { next }
      $1 == "file" && $4 != "" && $4 != "-" && $4 !~ /\.iso$/ {
        printf "    <disk name=\"%s\" type=\"file\"><scratch file=\"%s/%s.scratch\"/></disk>\n", $3, scratch, $3
        next
      }
      { printf "    <disk name=\"%s\" backup=\"no\"/>\n", $3 }'
    echo "  </disks>"
    echo "</domainbackup>"
  } > "$xml"

  frozen=no
  if [ "$FREEZE" = "yes" ]; then
    if virsh domfsfreeze "$d" >/dev/null 2>&1; then
      frozen=yes
    else
      echo "  domfsfreeze fehlgeschlagen (qemu-guest-agent aktiv?), Dump wird crash-consistent"
    fi
  fi

  echo "live-dumping running vm: $d"
  # stderr von virsh mitschreiben (nach $jobxml, wird gleich ueberschrieben):
  # ohne die Fehlermeldung ist die Ursache (Rechte, AppArmor, libvirt) im
  # Journal nicht sichtbar - genau das hat den ersten Realfall undiagnosierbar
  # gemacht.
  if ! virsh backup-begin "$d" "$xml" >/dev/null 2>"$jobxml"; then
    echo "  backup-begin fehlgeschlagen fuer $d:"
    sed 's/^/    /' "$jobxml"
    note_failure "live-dump-$d"
    if [ "$frozen" = "yes" ]; then
      virsh domfsthaw "$d" >/dev/null 2>&1 || true
    fi
    rm -f "$xml" "$jobxml"
    rm -rf "$scratch_dir"
    return 0
  fi
  # Point-in-Time steht fest, der Freeze kann sofort geloest werden
  # (der NBD-Export haelt die Snapshot-Sicht, die VM laeuft normal weiter).
  if [ "$frozen" = "yes" ]; then
    virsh domfsthaw "$d" >/dev/null 2>&1 || true
  fi

  # Port aus der Job-Beschreibung gegenlesen (Sanity-Check; Exportname = Target)
  virsh backup-dumpxml "$d" > "$jobxml" 2>/dev/null || true
  port=$(sed -n "s/.*port='\([0-9][0-9]*\)'.*/\1/p" "$jobxml" | head -n 1)
  if [ -z "$port" ]; then
    echo "  kein NBD-Port in backup-dumpxml, breche Job fuer $d ab"
    note_failure "nbd-port-$d"
    virsh domjobabort "$d" >/dev/null 2>&1 || true
    rm -f "$xml" "$jobxml"
    rm -rf "$scratch_dir"
    return 0
  fi

  for t in $targets; do
    echo "  dumping $t via NBD (127.0.0.1:$port)"
    # Erst nach .partial schreiben und dann umbenennen (rename im selben
    # Verzeichnis ist atomar): eine angerissene qcow2 nach Job-Abbruch,
    # Timeout oder Host-Crash wuerde sonst als fertiger Dump im Backup landen.
    # Der Guard in backup.sh erkennt nur laufende Schreibvorgaenge, keine
    # liegen gebliebenen Artefakte.
    if qemu-img convert -p -f raw -O qcow2 \
        "nbd:127.0.0.1:${port}:exportname=${t}" \
        "$DUMP_DIR/${d}-${t}.qcow2.partial"; then
      mv "$DUMP_DIR/${d}-${t}.qcow2.partial" "$DUMP_DIR/${d}-${t}.qcow2"
    else
      echo "  qemu-img convert fehlgeschlagen fuer $t"
      note_failure "convert-$d-$t"
      rm -f "$DUMP_DIR/${d}-${t}.qcow2.partial"
    fi
  done

  # Pull-Modus-Job beenden: Pull-Backups laufen nicht von selbst aus, ohne
  # domjobabort bleibt der Job aktiv und blockiert den naechsten Lauf.
  if ! virsh domjobabort "$d" >/dev/null 2>&1; then
    echo "  domjobabort fehlgeschlagen fuer $d (Job noch aktiv? manuell: virsh domjobabort $d)"
    note_failure "jobabort-$d"
  fi
  rm -f "$xml" "$jobxml"
  # Scratch-Verzeichnis INHALTLICH leeren: libvirt/QEMU raemt die Scratch-Datei
  # beim Job-Abort nicht zuverlaessig weg (Realfall 01/2027: scratch-<vm>/ blieb
  # nach jedem Lauf liegen). rmdir wuerde nur leere Verzeichnisse entfernen -
  # die Reste wuerden sich ueber die Naechte summieren und mitgepusht. Nach
  # domjobabort ist der Job tot, rm -rf ist sicher (auch gegen libvirt-eigene
  # Reste-Aufraeumung: Datei schon weg -> kein Fehler).
  rm -rf "$scratch_dir"
}

if [ "$DUMP_IMAGES" = "yes" ]; then
  # DOMAINS gilt fuer XML-Export und Image-Dump gleichermassen
  dump_targets="$DOMAINS"
  [ -n "$dump_targets" ] || dump_targets=$(virsh list --all --name)
  for d in $dump_targets; do
    state=$(virsh domstate "$d")
    if [ "$state" = "shut off" ]; then
      echo "dumping images of stopped vm: $d"
      for disk in $(virsh domblklist "$d" --name | grep -v "^-"); do
        [ -f "$disk" ] || continue
        # basename traegt oft schon .qcow2/.raw - sonst endet der Dump auf
        # .qcow2.qcow2. Naming wie beim Live-Dump: <domain>-<name>.qcow2.
        base=$(basename "$disk")
        base=${base%.qcow2}
        base=${base%.raw}
        out="$DUMP_DIR/${d}-${base}.qcow2"
        # Wie beim Live-Dump: .partial + rename, damit kein angerissenes Image
        # als fertiger Dump gesichert wird.
        if qemu-img convert -O qcow2 "$disk" "$out.partial"; then
          mv "$out.partial" "$out"
        else
          echo "  qemu-img convert fehlgeschlagen fuer $disk"
          note_failure "convert-$d-$base"
          rm -f "$out.partial"
        fi
      done
    elif [ "$LIVE_BACKUP" = "yes" ]; then
      dump_running_vm "$d"
    else
      echo "skip $d (running: LIVE_BACKUP=yes fuer Live-Dump oder VM stoppen)"
    fi
  done
fi

if [ -n "$FAILURES" ]; then
  echo "libvirt export finished WITH FAILURES: $FAILURES"
  exit 1
fi
echo "libvirt export finished"
