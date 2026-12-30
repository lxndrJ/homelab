# Backup-Stack (Immich → Google Drive, Nextcloud/VMs → Hetzner S3)

Sichert **Immich** (Daten + DB-Dump) verschlüsselt nach **Google Drive**, **Nextcloud AIO** als verschlüsseltes Borg-Repo auf der HDD sowie **Paperless, n8n, Traefik, VM-Config und VM-Dumps** nach **Hetzner S3 Object Storage**. Das S3-Ziel ist mit Object Lock (COMPLIANCE) unveränderbar; der Backup-Key darf nur upload/read, nicht löschen.

## Architektur

```
Quellen (HDD + nextcloud-VM/Host)
  ├─ Immich (HDD) + Immich-DB-Dump ─▶ restic ─▶ rclone ─▶ Google Drive
  ├─ Nextcloud AIO Borg-Repo (HDD) ─▶ rclone copy ─▶ Hetzner S3 (Object Lock)
  └─ Paperless/n8n/Traefik/VM-Config/VM-Dumps
       ─▶ restic (lokales Repo) ─▶ rclone copy ─▶ Hetzner S3 (Object Lock)
```

- **GDrive-Repo:** restic direkt über rclone (`RCLONE_REMOTE=gdrive`).
- **S3-restic-Repo:** restic schreibt in ein lokales Repo (`S3_STAGING_DIR`); danach kopiert `rclone copy` das Repo nach Hetzner S3. Grund: restic darf nicht direkt in einen Object-Lock-COMPLIANCE-Bucket schreiben, weil es Lock-Dateien anlegt und wieder löscht.
- **Nextcloud AIO:** AIO erstellt das verschlüsselte Borg-Repo auf der HDD. Nach Abschluss (kein `aio-lockfile`) wird es per `rclone copy` nach S3 kopiert. Restore über den AIO-Weg nach Rückkopie.
- **Append-only S3:** Auf dem Object-Lock-Bucket gibt es kein clientseitiges Prune/Löschen. Retention und Lifecycle werden serverseitig mit separatem Admin-Zugang (domain-unabhängige 2FA) verwaltet.

## Voraussetzungen

- Docker + Docker Compose auf dem Host
- `rclone` lokal (einmalig für Tokens/Keys)
- Zwei Remotes in `config/rclone.conf`: `gdrive` und `hetzner` (siehe `config/rclone.conf.example`)
- Google-Konto mit ausreichendem Kontingent für Immich
- Hetzner-S3-Bucket mit Object Lock **bei Erstellung** und Retention **COMPLIANCE** (mind. 30 Tage für Hiscox CyberClear)
- Separater S3-Admin-Zugang mit domain-unabhängiger 2FA für Bucket-Management

## Ersteinrichtung

```bash
cd backup
cp .env.example .env
# .env anpassen: Pfade, HDD-Mounts, S3-Remote

# restic-Passwort erzeugen (WICHTIG: im Passwort-Manager sichern!)
openssl rand -base64 32 > config/restic-password
chmod 600 config/restic-password

# config/rclone.conf mit Remotes "gdrive" und "hetzner" anlegen
# (Vorlage: config/rclone.conf.example)
chmod 600 config/rclone.conf

docker compose build
docker compose run --rm backup /scripts/init.sh
```

`init.sh` prüft beide rclone-Remotes, initialisiert das GDrive-restRepo und das lokale S3-restRepo. Der erste Backup-Lauf kopiert das lokale S3-Repo anschließend nach Hetzner S3.

**Sicherheit:** `.env`, `config/rclone.conf` und `config/restic-password` sind via `.gitignore` geschützt und dürfen **niemals committed** werden. Ohne das restic-Passwort ist ein Restore unmöglich — Passwort im Passwort-Manager ablegen und getrennt vom Repo aufbewahren.

Hinweis: Der Container mountet `/var/run/docker.sock`, damit er per `docker exec` die DB-Dumps aus den Immich-/Paperless-DB-Containern ziehen kann. Auf einem dedizierten Backup-Host ist das üblich; alternativ die Dumps hostseitig erzeugen und nur `STAGING_DIR` mounten.

## Betrieb

```bash
cd backup

# Backup ausführen (GDrive + lokale S3-restic-Kopie + Nextcloud-Borg-Kopie)
docker compose run --rm backup /scripts/backup.sh

# Snapshots anzeigen
docker compose run --rm backup /scripts/list.sh gdrive
docker compose run --rm backup /scripts/list.sh s3

# Alte GDrive-Snapshots aufräumen + Repos prüfen
docker compose run --rm backup /scripts/prune.sh
docker compose run --rm backup /scripts/check.sh
```

`prune.sh` räumt **nur das GDrive-Repo** auf. Auf den Object-Lock-Buckets wird nicht gepruned oder gelöscht; dort gilt die serverseitige Retention.

### Fehlerverhalten eines Laufs

Einzelne Ziele sind voneinander entkoppelt: Schlägt ein Ziel fehl (z. B. GDrive-Token abgelaufen, eine kritische Quelle fehlt, der S3-Copy bricht ab, das AIO-Borg-Repo fehlt oder ist gelockt), **werden die übrigen Ziele trotzdem gesichert**. Der Lauf endet danach mit Exit 1 und loggt `backup finished WITH FAILURES: <ziele>`. Konsequenz: `homelab-backup.service` gilt als fehlgeschlagen, die Frische-Metrik wird nicht geschrieben und `BackupTooOld` meldet sich — aber das S3-Offsite-Backup fällt nicht wegen eines GDrive-Problems aus.

Nur Vorbedingungen, ohne die gar nichts geht, brechen sofort ab (`die`): fehlendes restic-Passwort, fehlende `rclone.conf`, nicht initialisiertes lokales S3-Repo, unbekannte DB-Type.

### Automatisierung (systemd, auf dem Docker-Host)

```bash
sudo cp backup/systemd/homelab-backup*.{service,timer} /etc/systemd/system/
sudo sed -i 's|/srv/homelab/backup|/PFAD/ZU/homelab/backup|' /etc/systemd/system/homelab-backup*.service
sudo systemctl daemon-reload
sudo systemctl enable --now homelab-backup.timer homelab-backup-maintenance.timer
```

- `homelab-backup.timer`: täglich 03:00 Uhr Backup
- `homelab-backup-maintenance.timer`: sonntags 04:00 Uhr GDrive-prune + check
- Nextcloud-AIO-Backup-Uhrzeit vor 03:00 setzen (z. B. 02:00), damit das Borg-Repo vor dem Copy-Lauf fertig ist.

Cron-Alternative: `0 3 * * * cd /srv/homelab/backup && docker compose run --rm backup /scripts/backup.sh`

### Nextcloud AIO: Backup via AIO-Borg

Nextcloud AIO sichert sich selbst über seinen eingebauten, verschlüsselten Borg-Backup (app-konsistent: Maintenance-Modus + DB-Dump + Config + Daten in einem Repo, auf der HDD).

- In der AIO-Weboberfläche (Port 8080) ist der Borg-Backup bereits eingerichtet; **Backup-Uhrzeit vor 03:00** wählen.
- `.env`: `AIO_BORG_DIR` auf den Pfad des Borg-Backup-Verzeichnisses auf der HDD setzen. `AIO_BORG_S3_PATH` legt das Ziel im S3-Bucket fest.
- `backup.sh` kopiert das Borg-Repo nur, wenn kein `aio-lockfile` vorhanden ist. Läuft das AIO-Backup noch, wird die Kopie **übersprungen** und der Lauf am Ende als fehlgeschlagen beendet (keine Frische-Metrik → `BackupTooOld`-Alert). Die übrigen Ziele werden trotzdem gesichert.
- **Kein** NC-DB-Dump und kein NEXTCLOUD_DATA-Mount mehr nötig — das Borg-Repo enthält alles und ist durch AIO verschlüsselt.
- Restore: Borg-Repo von S3 in ein frisches lokales Verzeichnis kopieren und in AIO als Backup-Quelle verwenden (Borg-Encryption-Passwort erforderlich):

```bash
rclone copy hetzner:homelab-backups/nextcloud-aio-borg /mnt/restore/nextcloud-aio-borg
```

### VMs (KVM/libvirt)

`scripts/libvirt-vm-backup.sh` läuft **auf dem libvirt-Host** und exportiert:

- Domain-XMLs (`virsh dumpxml`) aller VMs nach `CONF_DIR` (Standard: `/srv/vm-backups/libvirt-config`, wird über `VM_CONFIG_DIR` mitgesichert)
- Storage-Pool-XMLs, UEFI-NVRAM-Dateien und `/etc/libvirt/qemu`
- LVM-Metadaten (`vgcfgbackup` + `vgs`/`lvs`/`pvs`-Listen) nach `CONF_DIR/lvm` — Rebuild-Quelle für die Storage-Topologie des Hosts (`vgcfgrestore`)
- optional mit `DUMP_IMAGES=yes`: qcow2-Images gestoppter VMs nach `VM_BACKUP_DIR` (`qemu-img convert`); mit `LIVE_BACKUP=yes` auch **laufender** VMs (Live-Backup per `virsh backup-begin`, Pull-Mode via NBD). Mit `FREEZE=yes` wird der Gast-I/O dafür sekundenkurz eingefroren (`virsh domfsfreeze`, benötigt qemu-guest-agent) → filesystem-konsistente statt nur crash-consistenter Dumps; ohne Agent läuft der Dump trotzdem (crash-consistent). Datenbank-Konsistenz kommt nie aus dem Image, sondern aus den DB-Dumps bzw. dem AIO-Borg-Repo.

```bash
# systemd auf dem KVM-Host (täglich 02:00, vor Ansible 02:30 / Backup 03:00)
sudo cp backup/systemd/homelab-vm-dump.{service,timer} /etc/systemd/system/
sudo sed -i 's|/srv/homelab|/PFAD/ZU/homelab|' /etc/systemd/system/homelab-vm-dump.service
# Environment=DOMAINS=... in der Unit an die eigenen VM-Namen anpassen
sudo systemctl daemon-reload
sudo systemctl enable --now homelab-vm-dump.timer
```

Cron-Alternative: `0 2 * * * root CONF_DIR=/srv/vm-backups/libvirt-config DUMP_DIR=/srv/vzdump DUMP_IMAGES=no /srv/homelab/backup/scripts/libvirt-vm-backup.sh >> /var/log/libvirt-vm-backup.log 2>&1`

- `DOMAINS` leer = alle VMs; sonst Liste von Domain-Namen. Gilt für XML-Export **und** Image-Dumps.
- `DUMP_DIR` auf eine eigene LV legen (z. B. aus freien VG-Extents), **nicht** auf die Backup-HDD: Die hängt per Passthrough exklusiv in der Backup-VM, der Host kann nicht direkt darauf schreiben. Die Backup-VM holt sich die Dumps wie `CONF_DIR` per NFS-Share vom Host.
- Block-Geräte (LVs, durchgereichte Disks wie Storj-Platten) werden beim Image-Dump immer übersprungen — gestoppt wie live. File-basierte Root-Disks (qcow2) werden gedumpt.
- Restore einer VM-Definition: `virsh define <vm>.xml`; Disk-Image zurückkopieren und in der XML auf den Pfad zeigen lassen.
- Die Exporte landen im lokalen S3-restRepo und werden per `rclone copy` nach Hetzner S3 kopiert.

## Golden-Image-VMs (qcow2-Overlays)

Tier-1/Tier-2-VMs können statt eigener Voll-Disks ein **Overlay (Copy-on-Write) auf einem read-only Basis-Image** nutzen:

```
/srv/images/ubuntu-base-cloud-v1.qcow2     (read-only, reproduzierbar)
   ├── overlays/dns-vm.qcow2               (backing_file=base, nur Deltas)
   └── overlays/docker-vm.qcow2            (OS-Overlay; Daten auf separater Disk ohne Backing-File!)
```

### Basis-Image: Ubuntu Cloud Image (empfohlener Standard)

Als Golden Image wird ein **Ubuntu Cloud Image** empfohlen (nocloud-Variante): klein (~600 MB), native qcow2, cloud-init vorbereitet, ohne SSH-Host-Keys/machine-id — dadurch entfällt `virt-sysprep` komplett.

```bash
# 1. Basis-Image laden
wget https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img \
  -O /srv/images/ubuntu-base-cloud-v1.qcow2

# 2. Auf sinnvolle Grösse resizen
qemu-img resize /srv/images/ubuntu-base-cloud-v1.qcow2 10G

# 3. Optional anpassen
virt-customize -a /srv/images/ubuntu-base-cloud-v1.qcow2 \
  --install qemu-guest-agent --run-command 'apt update && apt upgrade -y'
```

### Neue VM vom Basis-Image

```bash
BASE_IMAGE=/srv/images/ubuntu-base-cloud-v1.qcow2 VM_NAME=dns-vm OVERLAY_SIZE=20G \
  /srv/homelab/backup/scripts/create-vm-from-base.sh
```

- Erzeugt `overlays/<VM_NAME>.qcow2` (`qemu-img create -b <base>`) und optional eine separate Daten-Disk (`DATA_DISK_SIZE=50G`).
- Mit `XML_TEMPLATE=/srv/images/vm-template.xml` wird die VM direkt per `virsh define` registriert.

### Pflege-Regeln

1. **Basis-Image nie verändern.** Updates = neue Datei (`ubuntu-base-cloud-v2.qcow2`), alte Version optional lokal behalten (Rollback-Geschwindigkeit, kein Backup-Objekt).
2. **Umstellen auf neue Basis:** `qemu-img rebase -b /srv/images/ubuntu-base-cloud-v2.qcow2 overlays/<vm>.qcow2` (VM vorher stoppen).
3. **Maximal 2 Ebenen** (Basis + Overlay). Keine Overlays auf Overlays.
4. **Anwendungsdaten immer auf einer separaten Disk** ohne Backing-File; im Overlay nur OS/Config.
5. **Overlays aufräumen:** gelegentlich `virt-sparsify --in-place overlays/<vm>.qcow2` (VM gestoppt).

### Backup-Auswirkungen

- **Basis-Image: NICHT im Backup.** Es ist über `cloud-images.ubuntu.com` jederzeit reproduzierbar.
- Pro VM: Overlay (meist MB-Bereich) + Daten-Disk-Inhalte im S3-restRepo + Ansible-Config-Export.
- Für Overlay-basierte Tier-1-VMs ist `DUMP_IMAGES=yes` i. d. R. unnötig — Overlay + Config reichen zum Rebuild.

## Monitoring (Prometheus/Grafana)

Der Stack schreibt Status-Metriken in den **textfile collector** von node_exporter; Prometheus/Grafana übernimmt das Alerting.

### Backup-Frische (Szenario "Backup läuft still fehl")

Jede Stufe der Kette schreibt nach einem **erfolgreichen** Lauf via `ExecStartPost` eine Frische-Metrik in den textfile collector:

| Unit | Metrik | Alert |
|---|---|---|
| `homelab-vm-dump.service` (KVM-Host) | `vm_dump_last_success_timestamp_seconds` | `VmDumpTooOld` (> 25 h), `VmDumpNeverRan` |
| `homelab-ansible-export.service` | `ansible_export_last_success_timestamp_seconds` | `AnsibleExportTooOld` (> 25 h), `AnsibleExportNeverRan` |
| `homelab-backup.service` | `backup_last_success_timestamp_seconds` | `BackupTooOld` (> 24 h), `BackupNeverRan` |
| `homelab-backup-maintenance.service` | `backup_maintenance_last_success_timestamp_seconds` | `BackupMaintenanceTooOld` (> 8 Tage), `BackupMaintenanceNeverRan` |

Die Backup-Metrik wird erst nach erfolgreichem GDrive-Backup, S3-restic-Kopie **und** Nextcloud-Borg-Kopie geschrieben. Die Stufen-Metriken sind wichtig, weil `vm-config`/`vms` im Backup nur *optionale* Tags sind: Ohne sie bliebe ein ausgefallener VM-Dump oder Config-Export still, bis ein Restore die Daten vermisst. Alert: `time() - <metrik> > <schwelle>` (siehe `monitoring/prometheus-alerts.yml`).

### Störungen (Kurzbefund je Alert)

| Alert | Erste Prüfung | Typische Ursache / Maßnahme |
|---|---|---|
| `BackupTooOld` / `BackupNeverRan` | `systemctl status homelab-backup.service`, `journalctl -u homelab-backup.service -n 200`, `docker compose logs` | rclone-Token abgelaufen (`init.sh` erneut laufen lassen), S3-Key ungültig, Volume voll, `aio-lockfile` steht noch → AIO-Backup-Zeit prüfen |
| `VmDumpTooOld` / `VmDumpNeverRan` | `journalctl -u homelab-vm-dump.service -n 200` auf dem KVM-Host | `libvirtd` nicht aktiv, `DUMP_DIR`-LV voll, `virsh backup-begin`/NBD-Fehler, `DOMAINS`-Name umbenannt |
| `AnsibleExportTooOld` / `AnsibleExportNeverRan` | `journalctl -u homelab-ansible-export.service -n 200`, `/var/log/ansible-export.log` | VM offline, SSH-Key fehlt, `known_hosts` veraltet (Host-Key geändert → neu einscannen, siehe `../ansible/README.md`) |
| `BackupMaintenanceTooOld` | `journalctl -u homelab-backup-maintenance.service -n 200` | `restic check` schlägt fehl (Repo-Korruption!) oder GDrive-Prune bricht ab → unbedingt manuell nachziehen |
| `HostPoolFillingUp` / `HostPoolCritical` | `df -h /srv`, `lvs`, `qcow2_image_size_bytes` in Grafana | Overlays mit `virt-sparsify --in-place` verkleinern (VM gestoppt), altes Basis-Image löschen, LV erweitern |

### qcow2/Overlay-Grössen

`monitoring/qcow2-metrics.sh` (Cron auf dem KVM-Host, alle 15 min) schreibt `qcow2_image_size_bytes{image,kind}` für Basis-Images und Overlays (`qemu-img info`).

### Einrichtung

```bash
# node_exporter mit textfile collector:
#   --collector.textfile.directory=/var/lib/node_exporter/textfile
sudo mkdir -p /var/lib/node_exporter/textfile

# Overlay-Metriken per Cron (KVM-Host):
# /etc/cron.d/qcow2-metrics
# */15 * * * * root /srv/homelab/backup/monitoring/qcow2-metrics.sh >> /var/log/qcow2-metrics.log 2>&1

# Alert-Regeln in Prometheus einbinden:
#   rule_files: ["/etc/prometheus/rules/homelab-backup.yml"]
```

Host-Pool-Platz (`/srv`) überwacht der normale node_exporter (`node_filesystem_avail_bytes`), inkl. `predict_linear`-Regel für "Platte in X Tagen voll". Zusätzlich `/srv/backup-repos` überwachen, weil das lokale S3-restRepo append-only wächst.

## Restore

```bash
cd backup

# Immich aus GDrive
docker compose run --rm backup /scripts/list.sh gdrive
docker compose run --rm backup /scripts/restore.sh gdrive latest /restore

# VMs/Weitere Dienste aus Hetzner S3
docker compose run --rm backup /scripts/list.sh s3
docker compose run --rm backup /scripts/restore.sh s3 latest /restore
```

Für `restore.sh s3` kopiert das Skript das S3-restRepo zunächst in ein temporäres lokales Verzeichnis und restoriert danach daraus. Die Dateien liegen danach unter `$RESTORE_DIR/data/...`. `list.sh s3` listet das lokale S3-Repo; auf einem neuen Host ohne lokales Repo direkt `restore.sh s3 latest /restore` ausführen.

**Immich-Datenbank wiederherstellen:**

```bash
docker exec -i immich_postgres psql -U postgres < $RESTORE_DIR/data/staging/dumps/immich/immich-postgres.sql
```

**Nextcloud wiederherstellen:** Borg-Repo von S3 zurückkopieren (siehe Abschnitt "Nextcloud AIO") und Restore über die AIO-Oberfläche durchführen.

### STRATO-VPS: Recovery über DB-Dumps (Entscheidung 30.12.2026)

Für den STRATO-VPS (Webserver/Docker) ist keine Disk-Image-Sicherung vorgesehen. Recovery-Grundlage sind die extern kopierten DB-Dumps:

- **Ghost:** MySQL-Dump aus `offenba/backup` plus `ghost-content/`
- **Umami:** separater Postgres-Dump, ergänzend zu `offenba/backup`
- **Stack-Neubau:** zusätzlich Docker Compose und `.env`; die echte `.env` wird nicht ins Repo committed

Die Dumps und Konfigurationsdateien werden per rclone in den separaten Bucket `homelab-vps`, Präfix `strato/`, kopiert. Geplant sind Object Lock COMPLIANCE (mindestens 30 Tage), ein Backup-Key nur für Upload/Lesen sowie Bucket-Management mit separatem Admin-Zugang und domain-unabhängiger 2FA.

Recovery auf einem neu installierten VPS: Docker/Compose bereitstellen, Ghost- und Umami-Dumps einspielen und Ghost-Content wiederherstellen. Der externe Copy-Job, die finalen Bucket-Einstellungen und ein dokumentierter Restore-Test sind noch offen.

## Konfiguration

| Datei | Zweck |
|---|---|
| `.env` | Pfade, HDD-Mounts, S3-Remote, Retention (aus `.env.example` kopieren, gitignored) |
| `config/rclone.conf` | Remotes `gdrive` und `hetzner` (gitignored, nie committen) |
| `config/restic-password` | restic-Passwort (gitignored, im Passwort-Manager sichern!) |
| `config/excludes/*.txt` | restic-Exclude-Dateien pro Quelle |

## Hinweise

- **Immich:** `thumbs/` und `encoded-video/` werden ausgeschlossen (werden von Immich neu generiert). `IMMICH_DATA` auf das gesamte `UPLOAD_LOCATION` auf der HDD zeigen lassen. Immich-Daten und Immich-DB-Dump gehen gemeinsam nach Google Drive.
- **Nextcloud:** ausschließlich über das AIO-Borg-Repo auf der HDD; kein separater restic-Data-Mount mehr.
- **Hetzner S3 / Object Lock:** Bucket bei Erstellung mit Object Lock und Retention COMPLIANCE anlegen (mind. 30 Tage). Backup-Key nur upload/read; kein clientseitiges Prune/Löschen auf dem Lock-Bucket. Bucket-Management nur mit separatem Admin-Zugang (domain-unabhängige 2FA). Retention/Lifecycle serverseitig pflegen; der Bucket wächst append-only. Die Skripte setzen Object-Lock-Header (`S3_OBJECT_LOCK_DAYS=30`, muss zur Bucket-Default-Retention passen), damit rclone beim Upload auch Content-MD5 mitschickt.
- **Lokales S3-restRepo:** wächst ebenfalls, weil dort kein Prune läuft. VM-Image-Dumps sind optional (`DUMP_IMAGES=no` als Standard); Config-Exporte sind klein.
- **VM-Config-Exporte** können Secrets enthalten (`.env`-Dateien, App-Configs mit Passwörtern). Der Export auf dem Host sollte mit `chmod 700`/`600` laufen; restic verschlüsselt clientseitig, aber der Staging-Bereich auf dem Host ist Klartext.
- **Berechtigungen (uid/gid)** bleiben beim Ansible-Export erhalten (`rsync -a` über `synchronize` als root). Beim Restore `tar --numeric-owner -p` bzw. `restic restore` als root verwenden.
- **Restore-Tests** für GDrive, S3-restic und Nextcloud-Borg regelmäßig durchführen (Hiscox CyberClear).
