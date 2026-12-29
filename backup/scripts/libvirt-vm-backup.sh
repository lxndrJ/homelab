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

mkdir -p "$CONF_DIR/pools" "$CONF_DIR/nvram" "$DUMP_DIR"
# VM-XMLs/NVRAM/LVM-Metadaten koennen Secrets und Interna enthalten:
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

# Live-Dump einer laufenden VM per virsh backup-begin (Pull-Mode): libvirt
# stellt jede Disk per NBD bereit, qemu-img konvertiert sie nach qcow2.
# Block-Geraete (LVs/Passthrough-Disks) werden uebersprungen - sie sind
# entweder anderweitig gesichert (z. B. HDD) oder bewusst nicht dumpbar
# (z. B. Storj-Nodes).
dump_running_vm() {
  d=$1
  frozen=no
  if [ "$FREEZE" = "yes" ]; then
    if virsh domfsfreeze "$d" >/dev/null 2>&1; then
      frozen=yes
    else
      echo "  domfsfreeze fehlgeschlagen (qemu-guest-agent aktiv?), Dump wird crash-consistent"
    fi
  fi
  echo "live-dumping running vm: $d"
  nbd_list=$(virsh backup-begin "$d" 2>/dev/null) || {
    echo "  backup-begin fehlgeschlagen fuer $d, ueberspringe"
    if [ "$frozen" = "yes" ]; then
      virsh domfsthaw "$d" >/dev/null 2>&1 || true
    fi
    return 0
  }
  # Point-in-Time steht fest, der Freeze kann sofort geloest werden
  # (der NBD-Export haelt die Snapshot-Sicht, die VM laeuft normal weiter).
  if [ "$frozen" = "yes" ]; then
    virsh domfsthaw "$d" >/dev/null 2>&1 || true
  fi
  for url in $(echo "$nbd_list" | grep -o 'tcp://[^ ]*'); do
    port=$(echo "$url" | sed 's|tcp://[^:]*:\([0-9]*\)/.*|\1|')
    name=${url##*/}
    if ! virsh domblklist "$d" --details | awk -v t="$name" '$1 == "file" && $3 == t { found = 1 } END { exit !found }'; then
      echo "  skip $name (Block-Geraet/Passthrough)"
      continue
    fi
    echo "  dumping $name via NBD (localhost:$port)"
    qemu-img convert -p -f raw -O qcow2 "nbd:localhost:${port}:exportname=${name}" "$DUMP_DIR/${d}-${name}.qcow2" ||
      echo "  qemu-img convert fehlgeschlagen fuer $name"
  done
  virsh backup-end "$d" >/dev/null 2>&1 || true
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
        qemu-img convert -O qcow2 "$disk" "$DUMP_DIR/${d}-$(basename "$disk").qcow2"
      done
    elif [ "$LIVE_BACKUP" = "yes" ]; then
      dump_running_vm "$d"
    else
      echo "skip $d (running: LIVE_BACKUP=yes fuer Live-Dump oder VM stoppen)"
    fi
  done
fi

echo "libvirt export finished"
