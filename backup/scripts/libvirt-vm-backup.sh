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

CONF_DIR=${CONF_DIR:-/srv/backup/libvirt-config}
DUMP_DIR=${DUMP_DIR:-/srv/backup/vzdump}
DUMP_IMAGES=${DUMP_IMAGES:-no}
LIVE_BACKUP=${LIVE_BACKUP:-no}
FREEZE=${FREEZE:-no}
DOMAINS=${DOMAINS:-}

mkdir -p "$CONF_DIR/pools" "$CONF_DIR/nvram" "$DUMP_DIR"
# VM-XMls/NVRAM/LVM-Metadaten koennen Secrets und Interna enthalten:
# Verzeichnis nur fuer root lesbar (der Backup-Container liest es per NFS als root).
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
# libvirt startet pro VM einen NBD-Export auf 127.0.0.1 (Port vergibt libvirt;
# die Ausgabe von backup-begin enthaelt KEINE URLs - Port und Exportnamen stehen
# nur in virsh backup-dumpxml). qemu-img liest die Exports (Exportname =
# Disk-Target, Sicht ist raw) und schreibt qcow2 nach DUMP_DIR. Scratch-Dateien
# (Gast-Writes waehrend des Dumps) liegen auf der Dump-LV, libvirt legt sie
# selbst an und loescht sie beim Job-Ende. Block-Geraete (LVs/Passthrough) und
# ISO-Laufwerke werden mit backup='no' markiert - sie sind entweder anderweitig
# gesichert (z. B. HDD) oder bewusst nicht dumpbar (z. B. Storj-Nodes).
# WICHTIG: Der Pull-Modus-Job endet NICHT von selbst, sondern erst per
# virsh domjobabort (ein Kommando "virsh backup-end" existiert in libvirt
# nicht). Ohne Abbruch blockiert der aktive Job den naechsten backup-begin.
dump_running_vm() {
  d=$1
  xml=$(mktemp "/tmp/homelab-backup-$d.XXXXXX")
  jobxml=$(mktemp "/tmp/homelab-backup-$d-job.XXXXXX")
  scratch_dir="$DUMP_DIR/scratch-$d"
  mkdir -p "$scratch_dir"

  disks_raw=$(virsh domblklist "$d" --details)

  # Dumpbare Datei-Disks (Exportname = Disk-Target); ISO-Medien und
  # Block-Geraete/Passthrough sind bewusst nicht dabei.
  targets=$(printf '%s\n' "$disks_raw" | awk '
    $1 == "file" && $3 != "" && $3 != "-" && $3 !~ /\.iso$/ { print $2 }')
  printf '%s\n' "$disks_raw" | awk '
    $1 != "Type" && $1 != "file" && $2 != "" && $2 != "Target" {
      print "  skip " $2 " (Block-Geraet/Passthrough/ISO)"
    }'

  if [ -z "$targets" ]; then
    echo "  keine dumpbaren Datei-Disks fuer $d, ueberspringe"
    rm -f "$xml" "$jobxml"
    rmdir "$scratch_dir" 2>/dev/null || true
    return 0
  fi

  # Backup-XML: Pull-Modus, NBD-Server nur auf localhost; ohne Port-Angabe
  # waehlt libvirt einen freien Port (ab libvirt 8.10). Nicht gelistete Disks
  # wuerde libvirt mit Default-Einstellungen ebenfalls sichern wollen ->
  # Block-/ISO-Disks explizit backup='no' setzen.
  {
    echo "<domainbackup mode='pull'>"
    echo "  <server transport='tcp' name='127.0.0.1'/>"
    echo "  <disks>"
    printf '%s\n' "$disks_raw" | awk -v scratch="$scratch_dir" '
      $1 == "Type" || $2 == "" || $2 == "Target" { next }
      $1 == "file" && $3 != "" && $3 != "-" && $3 !~ /\.iso$/ {
        printf "    <disk name=\"%s\" type=\"file\"><scratch file=\"%s/%s.scratch\"/></disk>\n", $2, scratch, $2
        next
      }
      { printf "    <disk name=\"%s\" backup=\"no\"/>\n", $2 }'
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
  if ! virsh backup-begin "$d" "$xml" >/dev/null 2>&1; then
    echo "  backup-begin fehlgeschlagen fuer $d, ueberspringe"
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

  # Tatsaechlichen NBD-Port aus der Job-Beschreibung lesen (Exportname = Target)
  virsh backup-dumpxml "$d" > "$jobxml" 2>/dev/null || true
  port=$(sed -n "s/.*port='\([0-9][0-9]*\)'.*/\1/p" "$jobxml" | head -n 1)
  if [ -z "$port" ]; then
    echo "  kein NBD-Port in backup-dumpxml, breche Job fuer $d ab"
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
      rm -f "$DUMP_DIR/${d}-${t}.qcow2.partial"
    fi
  done

  # Pull-Modus-Job beenden: Pull-Backups laufen nicht von selbst aus, ohne
  # domjobabort bleibt der Job aktiv und blockiert den naechsten Lauf.
  virsh domjobabort "$d" >/dev/null 2>&1 ||
    echo "  domjobabort fehlgeschlagen fuer $d (Job noch aktiv? manuell: virsh domjobabort $d)"
  rm -f "$xml" "$jobxml"
  rmdir "$scratch_dir" 2>/dev/null || true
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
        out="$DUMP_DIR/${d}-$(basename "$disk").qcow2"
        # Wie beim Live-Dump: .partial + rename, damit kein angerissenes Image
        # als fertiger Dump gesichert wird.
        if qemu-img convert -O qcow2 "$disk" "$out.partial"; then
          mv "$out.partial" "$out"
        else
          echo "  qemu-img convert fehlgeschlagen fuer $disk"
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

echo "libvirt export finished"
