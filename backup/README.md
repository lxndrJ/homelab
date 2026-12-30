# Backup-Stack (alle Quellen â Google Drive + Hetzner S3, jedes Ziel abschaltbar)

Sichert **alle Quellen** â **Immich** (Daten + DB-Dump), **Paperless, n8n, Traefik, VM-Config und VM-Dumps** â verschlÃ¼sselt per restic auf **beide Ziele**: **Google Drive** und **Hetzner S3 Object Storage**. Das **Nextcloud-AIO-Borg-Repo** wird per `rclone copy` ebenfalls auf beide Ziele kopiert. Das S3-Ziel ist mit Object Lock (COMPLIANCE) unverÃ¤nderbar; der Backup-Key darf nur upload/read, nicht lÃ¶schen. Beide Ziele sind per `.env` einzeln abschaltbar.

## Architektur

```
Quellen (HDD + nextcloud-VM/Host)
  ââ Immich (inkl. eingebauter DB-Dumps in UPLOAD_LOCATION/backups)
  â    ââ restic ââ¶ rclone ââ¶ Google Drive (Retention per prune.sh)
  â    ââ rclone crypt (Direktkopie, kein Staging) ââ¶ Hetzner S3 (Object Lock)
  ââ Paperless-Export, Paperless, n8n, Traefik, VM-Config, VM-Dumps
  â    ââ restic ââ¶ rclone ââ¶ Google Drive
  â    ââ restic (lokales Repo) ââ¶ rclone copy ââ¶ Hetzner S3 (Object Lock)
  ââ Nextcloud AIO Borg-Repo (HDD) ââ¶ rclone copy ââ¶ Hetzner S3 (Object Lock)
                                      ââ¶ rclone copy ââ¶ Google Drive
```

- **Dual-Target:** Alle Quellen gehen auf alle aktivierten Ziele. `BACKUP_TARGET_GDRIVE=no` bzw. `BACKUP_TARGET_S3=no` in der `.env` nimmt ein Ziel komplett aus der Kette (still, ohne Fehler), z. B. wenn das GDrive-Kontingent endet. Die Hiscox-Anforderung "unverÃ¤nderbar online" erfÃ¼llt das S3-Ziel.
- **GDrive-Repo:** restic direkt Ã¼ber rclone (`RCLONE_REMOTE=gdrive`); klassische restic-Retention per `prune.sh` (`KEEP_*`).
- **S3-restic-Repo:** restic schreibt in ein lokales Repo (`S3_STAGING_DIR`); danach kopiert `rclone copy` das Repo nach Hetzner S3. Grund: restic darf nicht direkt in einen Object-Lock-COMPLIANCE-Bucket schreiben, weil es Lock-Dateien anlegt und wieder lÃ¶scht.
- **Nextcloud AIO:** AIO erstellt das verschlÃ¼sselte Borg-Repo auf der HDD. Nach Abschluss (kein `aio-lockfile`) wird es per `rclone copy` nach S3 und GDrive kopiert. Restore Ã¼ber den AIO-Weg nach RÃ¼ckkopie.
- **Append-only S3:** Auf dem Object-Lock-Bucket gibt es kein clientseitiges Prune/LÃ¶schen. Retention und Lifecycle werden serverseitig mit separatem Admin-Zugang (domain-unabhÃ¤ngige 2FA) verwaltet.

## Voraussetzungen

- Docker + Docker Compose auf dem Host
- `rclone` lokal (einmalig fÃ¼r Tokens/Keys)
- Remotes in `config/rclone.conf` fÃ¼r **alle aktivierten Ziele**: `gdrive`, `hetzner` und `immich-crypt` (siehe `config/rclone.conf.example`); bei `BACKUP_TARGET_GDRIVE=no` genÃ¼gt `hetzner` + `immich-crypt`
- Google-Konto mit ausreichendem Kontingent (nur bei aktiviertem GDrive-Ziel)
- Hetzner-S3-Bucket mit Object Lock **bei Erstellung** und Retention **COMPLIANCE** (mind. 30 Tage fÃ¼r Hiscox CyberClear)
- Separater S3-Admin-Zugang mit domain-unabhÃ¤ngiger 2FA fÃ¼r Bucket-Management

## Ersteinrichtung

```bash
cd backup
cp .env.example .env
# .env anpassen: Pfade, HDD-Mounts, S3-Remote, BACKUP_TARGET_*-Schalter

# restic-Passwort erzeugen (WICHTIG: im Passwort-Manager sichern!)
openssl rand -base64 32 > config/restic-password
chmod 600 config/restic-password

# config/rclone.conf mit Remotes "gdrive", "hetzner" und "immich-crypt" anlegen
# (Vorlage: config/rclone.conf.example)
chmod 600 config/rclone.conf

docker compose build
docker compose run --rm backup /scripts/init.sh
```

`init.sh` prÃ¼ft nur die Remotes **aktiverter** Ziele, initialisiert das GDrive-restRepo und das lokale S3-restRepo. Der erste Backup-Lauf kopiert das lokale S3-Repo anschlieÃend nach Hetzner S3.

**Sicherheit:** `.env`, `config/rclone.conf` (inklusive der crypt-PasswÃ¶rter) und `config/restic-password` sind via `.gitignore` geschÃ¼tzt und dÃ¼rfen **niemals committed** werden. Ohne restic-Passwort und crypt-PasswÃ¶rter ist ein Restore unmÃ¶glich â alles im Passwort-Manager ablegen und getrennt vom Repo aufbewahren.

**App-seitige DB-Backups** (der Stack selbst macht keine docker-exec-Dumps mehr, der Container braucht kein docker.sock):

- **Immich:** Verwaltung â Einstellungen â **Database Dump Settings**: tÃ¤glich 02:00, **keep 30**. Die Dumps liegen in `UPLOAD_LOCATION/backups` und werden mit den Fotos gesichert; `backup.sh` prÃ¼ft ihre Frische (48 h).
- **Paperless:** Host-Cron tÃ¤glich (z. B. 02:30, vor dem Backup um 03:00):

```bash
# /etc/cron.d/paperless-export
30 2 * * * root docker exec <paperless-webserver> document_exporter -d -f /export >> /var/log/paperless-export.log 2>&1
```

Der Export-Ordner im Container wird per Volume auf `PAPERLESS_EXPORT_DIR` des Hosts gelegt; er enthÃ¤lt Dokumente, Thumbnails, Metadaten **und Datenbankinhalte** (API-Tokens ausgenommen, nach Import neu erzeugen).

## Betrieb

```bash
cd backup

# Backup ausfÃ¼hren (alle aktivierten Ziele)
docker compose run --rm backup /scripts/backup.sh

# Snapshots anzeigen
docker compose run --rm backup /scripts/list.sh gdrive
docker compose run --rm backup /scripts/list.sh s3

# Alte GDrive-Snapshots aufrÃ¤umen + Repos prÃ¼fen
docker compose run --rm backup /scripts/prune.sh
docker compose run --rm backup /scripts/check.sh
```

`prune.sh` rÃ¤umt **nur das GDrive-Repo** auf (bei `BACKUP_TARGET_GDRIVE=no` wird es still Ã¼bersprungen). Auf den Object-Lock-Buckets wird nicht gepruned oder gelÃ¶scht; dort gilt die serverseitige Retention.

### Fehlerverhalten eines Laufs

Einzelne Ziele sind voneinander entkoppelt: SchlÃ¤gt ein Ziel fehl (z. B. GDrive-Token abgelaufen, eine kritische Quelle fehlt, der S3-Copy bricht ab, das AIO-Borg-Repo fehlt oder ist gelockt, der Immich-DB-Dump-Job oder der Paperless-Export-Cron ist still ausgefallen und die Frische-Checks schlagen an), **werden die Ã¼brigen Ziele trotzdem gesichert**. Der Lauf endet danach mit Exit 1 und loggt `backup finished WITH FAILURES: <ziele>`. Konsequenz: `homelab-backup.service` gilt als fehlgeschlagen, die Frische-Metrik wird nicht geschrieben und `BackupTooOld` meldet sich â aber das S3-Offsite-Backup fÃ¤llt nicht wegen eines GDrive-Problems aus.

**Deaktivierte Ziele** (`BACK_TARGET`-Schalter auf `no`) sind kein Fehler: Sie werden still Ã¼bersprungen und tauchen auch nicht in `WITH FAILURES` auf.

Nur Vorbedingungen, ohne die gar nichts geht, brechen sofort ab (`die`): fehlendes restic-Passwort, fehlende `rclone.conf`, kein aktiviertes Ziel, nicht initialisiertes lokales S3-Repo. Die Frische-Checks fÃ¼r App-erzeugte Dumps (Immich-DB-Dumps, Paperless-Export) laufen Ã¼ber `note_failure` (`immich-db-dump`, `paperless-export`): Ein zu alter oder fehlender Dump macht den Lauf fehlgeschlagen, ohne die Ã¼brigen Ziele zu blockieren.

### Automatisierung (systemd, auf dem Docker-Host)

```bash
sudo cp backup/systemd/homelab-backup*.{service,timer} /etc/systemd/system/
sudo sed -i 's|/srv/homelab/backup|/PFAD/ZU/homelab/backup|' /etc/systemd/system/homelab-backup*.service
sudo systemctl daemon-reload
sudo systemctl enable --now homelab-backup.timer homelab-backup-maintenance.timer
```

- `homelab-backup.timer`: tÃ¤glich 03:00 Uhr Backup
- `homelab-backup-maintenance.timer`: sonntags 04:00 Uhr prune (nur bei aktiviertem GDrive-Ziel) + check
- Nextcloud-AIO-Backup-Uhrzeit vor 03:00 setzen (z. B. 02:00), damit das Borg-Repo vor dem Copy-Lauf fertig ist.

Cron-Alternative: `0 3 * * * cd /srv/homelab/backup && docker compose run --rm backup /scripts/backup.sh`

### Nextcloud AIO: Backup via AIO-Borg

Nextcloud AIO sichert sich selbst Ã¼ber seinen eingebauten, verschlÃ¼sselten Borg-Backup (app-konsistent: Maintenance-Modus + DB-Dump + Config + Daten in einem Repo, auf der HDD).

- In der AIO-WeboberflÃ¤che (Port 8080) ist der Borg-Backup bereits eingerichtet; **Backup-Uhrzeit vor 03:00** wÃ¤hlen.
- `.env`: `AIO_BORG_DIR` auf den Pfad des Borg-Backup-Verzeichnisses auf der HDD setzen. `AIO_BORG_S3_PATH` legt das Ziel im S3-Bucket fest; das GDrive-Ziel liegt bei `<RCLONE_PATH>/nextcloud-aio-borg` (`AIO_BORG_GDRIVE_REMOTE` in `scripts/lib.sh`).
- `backup.sh` kopiert das Borg-Repo nur, wenn kein `aio-lockfile` vorhanden ist. LÃ¤uft das AIO-Backup noch, wird die Kopie **Ã¼bersprungen** und der Lauf am Ende als fehlgeschlagen beendet (keine Frische-Metrik â `BackupTooOld`-Alert). Die Ã¼brigen Ziele werden trotzdem gesichert.
- **Kein** NC-DB-Dump und kein NEXTLOUD_DATA-Mount mehr nÃ¶tig â das Borg-Repo enthÃ¤lt alles und ist durch AIO verschlÃ¼sselt.
- Restore: Borg-Repo von S3 oder GDrive in ein frisches lokales Verzeichnis kopieren und in AIO als Backup-Quelle verwenden (Borg-Encryption-Passwort erforderlich):

```bash
rclone copy hetzner:homelab-backups/nextcloud-aio-borg /mnt/restore/nextcloud-aio-borg
```

### VMs (KVM/libvirt)

`scripts/libvirt-vm-backup.sh` lÃ¤uft **auf dem libvirt-Host** und exportiert:

- Domain-XMLs (`virsh dumpxml`) aller VMs nach `CONF_DIR` (Standard: `/srv/vm-backups/libvirt-config`, wird Ã¼ber `VM_CONFIG_DIR` mitgesichert)
- Storage-Pool-XMLs, UEFI-NVRAM-Dateien und `/etc/libvirt/qemu`
- LVM-Metadaten (`vgcfgbackup` + `vgs`/`lvs`/`pvs`-Listen) nach `CONF_DIR/lvm` â Rebuild-Quelle fÃ¼r die Storage-Topologie des Hosts (`vgcfgrestore`)
- optional mit `DUMP_IMAGES=yes`: qcow2-Images gestoppter VMs nach `VM_BACKUP_DIR` (`qemu-img convert`); mit `LIVE_BACKUP=yes` auch **laufender** VMs (Live-Backup per `virsh backup-begin`, Pull-Mode via NBD). Mit `FREEZE=yes` wird der Gast-I/O dafÃ¼r sekundenkurz eingefroren (`virsh domfsfreeze`, benÃ¶tigt qemu-guest-agent) â filesystem-konsistente statt nur crash-consistenter Dumps; ohne Agent lÃ¤uft der Dump trotzdem (crash-consistent). Datenbank-Konsistenz kommt nie aus dem Image, sondern aus den DB-Dumps bzw. dem AIO-Borg-Repo.

```bash
# systemd auf dem KVM-Host (tÃ¤glich 02:00, vor Ansible 02:30 / Backup 03:00)
sudo cp backup/systemd/homelab-vm-dump.{service,timer} /etc/systemd/system/
sudo sed -i 's|/srv/homelab|/PFAD/ZU/homelab|' /etc/systemd/system/homelab-vm-dump.service
# Environment=DOMAINS=... in der Unit an die eigenen VM-Namen anpassen
sudo systemctl daemon-reload
sudo systemctl enable --now homelab-vm-dump.timer
```

Cron-Alternative: `0 2 * * * root CONF_DIR=/srv/vm-backups/libvirt-config DUMP_DIR=/srv/vzdump DUMP_IMAGES=no /srv/homelab/backup/scripts/libvirt-vm-backup.sh >> /var/log/libvirt-vm-backup.log 2>&1`

- `DOMAINS` leer = alle VMs; sonst Liste von Domain-Namen. Gilt fÃ¼r XML-Export **und** Image-Dumps.
- `DUMP_DIR` auf eine eigene LV legen (z. B. aus freien VG-Extents), **nicht** auf die Backup-HDD: Die hÃ¤ngt per Passthrough exklusiv in der Backup-VM, der Host kann nicht direkt darauf schreiben. Die Backup-VM holt sich die Dumps wie `CONF_DIR` per NFS-Share vom Host.
- Block-GerÃ¤te (LVs, durchgereichte Disks wie Storj-Platten) werden beim Image-Dump immer Ã¼bersprungen â gestoppt wie live. File-basierte Root-Disks (qcow2) werden gedumpt.
- Restore einer VM-Definition: `virsh define <vm>.xml`; Disk-Image zurÃ¼ckkopieren und in der XML auf den Pfad zeigen lassen.
- Die Exporte landen in **beiden** restic-Repos (S3 + GDrive); das lokale S3-Repo wird per `rclone copy` nach Hetzner S3 kopiert.

## Golden-Image-VMs (qcow2-Overlays)

Tier-1/Tier-2-VMs kÃ¶nnen statt eigener Voll-Disks ein **Overlay (Copy-on-Write) auf einem read-only Basis-Image** nutzen:

```
/srv/images/ubuntu-base-cloud-v1.qcow2     (read-only, reproduzierbar)
   âââ overlays/dns-vm.qcow2               (backing_file=base, nur Deltas)
   âââ overlays/docker-vm.qcow2            (OS-Overlay; Daten auf separater Disk ohne Backing-File!)
```

### Basis-Image: Ubuntu Cloud Image (empfohlener Standard)

Als Golden Image wird ein **Ubuntu Cloud Image** empfohlen (nocloud-Variante): klein (~600 MB), native qcow2, cloud-init vorbereitet, ohne SSH-Host-Keys/machine-id â dadurch entfÃ¤llt `virt-sysprep` komplett.

```bash
# 1. Basis-Image laden
wget https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img \
  -O /srv/images/ubuntu-base-cloud-v1.qcow2

# 2. Auf sinnvolle GrÃ¶sse resizen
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

1. **Basis-Image nie verÃ¤ndern.** Updates = neue Datei (`ubuntu-base-cloud-v2.qcow2`), alte Version optional lokal behalten (Rollback-Geschwindigkeit, kein Backup-Objekt).
2. **Umstellen auf neue Basis:** `qemu-img rebase -b /srv/images/ubuntu-base-cloud-v2.qcow2 overlays/<vm>.qcow2` (VM vorher stoppen).
3. **Maximal 2 Ebenen** (Basis + Overlay). Keine Overlays auf Overlays.
4. **Anwendungsdaten immer auf einer separaten Disk** ohne Backing-File; im Overlay nur OS/Config.
5. **Overlays aufrÃ¤umen:** gelegentlich `virt-sparsify --in-place overlays/<vm>.qcow2` (VM gestoppt).

### Backup-Auswirkungen

- **Basis-Image: NICHT im Backup.** Es ist Ã¼ber `cloud-images.ubuntu.com` jederzeit reproduzierbar.
- Pro VM: Overlay (meist MB-Bereich) + Daten-Disk-Inhalte in beiden restic-Repos + Ansible-Config-Export.
- FÃ¼r Overlay-basierte Tier-1-VMs ist `DUMP_IMAGES=yes` i. d. R. unnÃ¶tig â Overlay + Config reichen zum Rebuild.

## Monitoring (Prometheus/Grafana)

Der Stack schreibt Status-Metriken in den **textfile collector** von node_exporter; Prometheus/Grafana Ã¼bernimmt das Alerting.

### Backup-Frische (Szenario "Backup lÃ¤uft still fehl")

Jede Stufe der Kette schreibt nach einem **erfolgreichen** Lauf via `ExecStartPost` eine Frische-Metrik in den textfile collector:

| Unit | Metrik | Alert |
|---|---|---|
| `homelab-vm-dump.service` (KVM-Host) | `vm_dump_last_success_timestamp_seconds` | `VmDumpTooOld` (> 25 h), `VmDumpNeverRan` |
| `homelab-ansible-export.service` | `ansible_export_last_success_timestamp_seconds` | `AnsibleExportTooOld` (> 25 h), `AnsibleExportNeverRan` |
| `homelab-backup.service` | `backup_last_success_timestamp_seconds` | `BackupTooOld` (> 24 h), `BackupNeverRan` |
| `homelab-backup-maintenance.service` | `backup_maintenance_last_success_timestamp_seconds` | `BackupMaintenanceTooOld` (> 8 Tage), `BackupMaintenanceNeverRan` |

Die Backup-Metrik wird erst nach einem erfolgreichen Lauf **aller aktivierten Ziele** geschrieben (GDrive-Backup, S3-restic-Kopie und Nextcloud-Borg-Kopie, soweit eingeschaltet). `backup.sh` prÃ¼ft dabei auch die Frische der App-eigenen DB-Backups (Immich-DB-Dumps, Paperless-Export): Ist ein Dump Ã¤lter als 48 h oder fehlt er, gilt der Lauf als fehlgeschlagen â `BackupTooOld`. Die Stufen-Metriken sind wichtig, weil `vm-config`/`vms` im Backup nur *optionale* Tags sind: Ohne sie bliebe ein ausgefallener VM-Dump oder Config-Export still, bis ein Restore die Daten vermisst. Alert: `time() - <metrik> > <schwelle>` (siehe `monitoring/prometheus-alerts.yml`).

### StÃ¶rungen (Kurzbefund je Alert)

| Alert | Erste PrÃ¼fung | Typische Ursache / MaÃnahme |
|---|---|---|
| `BackupTooOld` / `BackupNeverRan` | `systemctl status homelab-backup.service`, `journalctl -u homelab-backup.service -n 200`, `docker compose logs` | rclone-Token abgelaufen (`init.sh` erneut laufen lassen), S3-Key ungÃ¼ltig, Volume voll, `aio-lockfile` steht noch â AIO-Backup-Zeit prÃ¼fen, Immich-Database-dump-Settings prÃ¼fen (Frische-Check `immich-db-dump`), Paperless-Export-Cron prÃ¼fen (`paperless-export`) |
| `VmDumpTooOld` / `VmDumpNeverRan` | `journalctl -u homelab-vm-dump.service -n 200` auf dem KVM-Host | `libvirtd` nicht aktiv, `DUMP_DIR`-LV voll, `virsh backup-begin`/NBD-Fehler, `DOMAINS`-Name umbenannt |
| `AnsibleExportTooOld` / `AnsibleExportNeverRan` | `journalctl -u homelab-ansible-export.service -n 200`, `/var/log/ansible-export.log` | VM offline, SSH-Key fehlt, `known_hosts` veraltet (Host-Key geÃ¤ndert â neu einscannen, siehe `../ansible/README.md`) |
| `BackupMaintenanceTooOld` | `journalctl -u homelab-backup-maintenance.service -n 200` | `restic check` schlÃ¤gt fehl (Repo-Korruption!) oder GDrive-Prune bricht ab â unbedingt manuell nachziehen |
| `HostPoolFillingUp` / `HostPoolCritical` | `df -h /srv`, `lvs`, `qcow2_image_size_bytes` in Grafana | Overlays mit `virt-sparsify --in-place` verkleinern (VM gestoppt), altes Basis-Image lÃ¶schen, LV erweitern |

### qcow2/Overlay-GrÃ¶ssen

`monitoring/qcow2-metrics.sh` (Cron auf dem KVM-Host, alle 15 min) schreibt `qcow2_image_size_bytes{image,kind}` fÃ¼r Basis-Images und Overlays (`qemu-img info`).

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

Host-Pool-Platz (`/srv`) Ã¼berwacht der normale node_exporter (`node_filesystem_avail_bytes`), inkl. `predict_linear`-Regel fÃ¼r "Platte in X Tagen voll". ZusÃ¤tzlich `/srv/backup-repos` Ã¼berwachen, weil das lokale S3-restRepo append-only wÃ¤chst.

## Restore

```bash
cd backup

# Snapshots ansehen (jede Quelle liegt auf beiden Zielen)
docker compose run --rm backup /scripts/list.sh gdrive
docker compose run --rm backup /scripts/list.sh s3

# Restore aus GDrive (z. B. Immich per restic)
docker compose run --rm backup /scripts/restore.sh gdrive latest /restore

# Restore aus Hetzner S3 (restic-Quellen: Paperless, n8n, Traefik, VMs, ...)
docker compose run --rm backup /scripts/restore.sh s3 latest /restore
```

**Immich wiederherstellen** (Dateien aus GDrive oder S3, Datenbank Ã¼ber die Immich-WeboberflÃ¤che):

```bash
# Dateien aus GDrive (restic):
docker compose run --rm backup /scripts/restore.sh gdrive latest /restore

# Dateien aus S3 (rclone crypt, entschlÃ¼sselt transparent):
rclone copy immich-crypt: /mnt/hdd/restore/immich
```

Danach `UPLOAD_LOCATION` auf das Restore-Verzeichnis zeigen lassen und die Datenbank Ã¼ber **Verwaltung â Wartung â Datenbank-Backup wiederherstellen** aus dem mitgesicherten `backups/`-Ordner einspielen (die Dump-Dateien liegen im Restore unter `<ziel>/backups/`).

**Paperless wiederherstellen:** Export aus GDrive oder S3 zurÃ¼ckkopieren und in einer frischen Paperless-Instanz importieren:

```bash
docker exec <paperless-webserver> document_importer <pfad-zum-export>
```

API-Tokens sind nicht im Export enthalten und mÃ¼ssen neu erzeugt werden.

FÃ¼r `restore.sh s3` kopiert das Skript das S3-Repo zunÃ¤chst in ein temporÃ¤res Verzeichnis unter `/tmp` im Container und restoriert danach daraus. Bei Platzmangel beim Restore per `docker compose run` ein ausreichend groÃes Volume auf `/tmp` mounten. Die Dateien liegen danach unter `$RESTORE_DIR/data/...`. `list.sh s3` listet das lokale S3-Repo; auf einem neuen Host ohne lokales Repo direkt `restore.sh s3 latest /restore` ausfÃ¼hren.

**Nextcloud wiederherstellen:** Borg-Repo von S3 oder GDrive zurÃ¼ckkopieren (siehe Abschnitt "Nextcloud AIO") und Restore Ã¼ber die AIO-OberflÃ¤che durchfÃ¼hren.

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
| `.env` | Ziel-Schalter (`BACKUP_TARGET_*`), Pfade, HDD-Mounts, S3-Remote, Retention (aus `.env.example` kopieren, gitignored) |
| `config/rclone.conf` | Remotes `gdrive`, `hetzner` und `immich-crypt` (gitignored, nie committen) |
| `config/restic-password` | restic-Passwort (gitignored, im Passwort-Manager sichern!) |
| `config/excludes/*.txt` | restic-Exclude-Dateien pro Quelle |

## Hinweise

- **Immich:** `thumbs/` und `encoded-video/` werden ausgeschlossen (werden von Immich neu generiert). `IMMICH_DATA` auf das gesamte `UPLOAD_LOCATION` auf der HDD zeigen lassen. Die DB-Dumps erzeugt Immich selbst (Database Dump Settings, tÃ¤glich/keep 30) in `UPLOAD_LOCATION/backups`; sie gehen mit den Fotos auf **alle aktivierten Ziele**. Keine DB-Container-Variablen und kein docker.sock mehr nÃ¶tig.
- **Immich auf S3:** verschlÃ¼sselte Datei-Kopie per rclone crypt (`immich-crypt`), kein restic und kein Staging-Repo (Fotos sind vorkomprimiert, Dedup bringt nichts). Historie entsteht serverseitig Ã¼ber Object-Lock-Versionen (30 Tage); Snapshot-Semantik gibt es nur im GDrive-restic. Restore: `rclone copy immich-crypt: <ziel>`.
- **GDrive-Tagesquota:** Der Erstlauf Ã¼bertrÃ¤gt alle Quellen je Ziel; die GDrive-Uploadquote (~750 G/Tag) kann das auf zwei NÃ¤chte verteilen. restic setzt im Folgelauf nahtlos fort; dafÃ¼r `RCLONE_BWLIMIT` passend setzen.
- **Nextcloud:** ausschlieÃlich Ã¼ber das AIO-Borg-Repo auf der HDD; kein separater restic-Data-Mount mehr.
- **Hetzner S3 / Object Lock:** Bucket bei Erstellung mit Object Lock und Retention COMPLIANCE anlegen (mind. 30 Tage). Backup-Key nur upload/read; kein clientseitiges Prune/LÃ¶schen auf dem Lock-Bucket. Bucket-Management nur mit separatem Admin-Zugang (domain-unabhÃ¤ngige 2FA). Retention/Lifecycle serverseitig pflegen; der Bucket wÃ¤chst append-only. Die Skripte setzen Object-Lock-Header (`S3_OBJECT_LOCK_DAYS=30`, muss zur Bucket-Default-Retention passen), damit rclone beim Upload auch Content-MD5 mitschickt.
- **Lokales S3-restRepo:** wÃ¤chst, weil dort kein Prune lÃ¤uft. Es enthÃ¤lt **nicht** die Immich-Fotos (die gehen per rclone crypt direkt nach S3), also im Wesentlichen Paperless/n8n/Traefik/VM-Config/VM-Dumps. VM-Image-Dumps sind optional (`DUMP_IMAGES=no` als Standard); Config-Exporte sind klein.
- **VM-Config-Exporte** kÃ¶nnen Secrets enthalten (`.env`-Dateien, App-Configs mit PasswÃ¶rtern). Der Export auf dem Host sollte mit `chmod 700`/`600` laufen; restic verschlÃ¼sselt client-seitig, aber der Staging-Bereich auf dem Host ist Klartext.
- **Berechtigungen (uid/gid)** bleiben beim Ansible-Export erhalten (`rsync -a` Ã¼ber `synchronize` als root). Beim Restore `tar --numeric-owner -p` bzw. `restic restore` als root verwenden.
- **Restore-Tests** fÃ¼r GDrive, S3-restic, die Immich-crypt-Kopie und Nextcloud-Borg regelmÃ¤Ãig durchfÃ¼hren (Hiscox CyberClear).
