# Backup-Stack (alle Quellen → Google Drive + Hetzner S3, jedes Ziel abschaltbar)

Sichert **alle Quellen** — **Immich** (Daten + DB-Dump), **Paperless, n8n, Traefik, VM-Config und VM-Dumps** — verschlüsselt per restic auf **beide Ziele**: **Google Drive** und **Hetzner S3 Object Storage**. Das **Nextcloud-AIO-Borg-Repo** wird per `rclone copy` ebenfalls auf beide Ziele kopiert. Das S3-Ziel ist mit Object Lock (COMPLIANCE) unveränderbar — die garantierte Löschsperre kommt aus der Retention, nicht aus den Zugriffsrechten (Hetzner-S3-Keys gelten standardmäßig projektweit mit Lese- und Schreibrechten; Least Privilege muss per separatem Projekt oder Bucket Policy selbst gebaut werden). Beide Ziele sind per `.env` einzeln abschaltbar.

> **Schnellstart:** Der lineare Einrichtungsweg steht in [`SETUP.md`](SETUP.md) —
> Schritt für Schritt für beide Hosts, inkl. der Install-Skripte
> [`install/kvm-host.sh`](install/kvm-host.sh) (`thebigbang`) und
> [`install/backup-host.sh`](install/backup-host.sh) (`nextcloud`): idempotent,
> `-n` = Dry-Run, `-e` = Timer enablen. Sie erledigen Verzeichnisse, Units/Timer,
> Crons und optional den Push-User `vmpush`; Secrets, `.env` und SSH-Keys bleiben
> manuell. Diese README ist das Referenzwerk (Architektur, Entscheidungen,
> Betrieb, Restore).

## Inhalt

- [Architektur](#architektur) — Datenfluss, Dual-Target, Staging
- [Topologie dieses Homelabs](#topologie-dieses-homelabs-ist-zustand-012027) — Ist-Zustand; Einrichtung auf [`thebigbang`](#einrichtung-auf-thebigbang-kvm-host) und [`nextcloud`](#einrichtung-auf-nextcloud-app--und-backup-host); [S3-Bucket härten](#s3-bucket-härten-einmalig-object-lock-default-retention-lifecycle)
- [Voraussetzungen](#voraussetzungen)
- [Ersteinrichtung](#ersteinrichtung) — Repo, [Setup auf dem Backup-Host](#setup-auf-dem-backup-host), [rclone-Remotes](#remotes-in-configrcloneconf-anlegen), [konkrete `.env`-Werte](#konkrete-env-werte-aus-den-container-mounts-abgeleitet-stand-012027)
- [Betrieb](#betrieb) — [Automatisierung](#automatisierung-systemd-auf-dem-docker-host), [Timeline](#timeline-wer-wann-läuft), Fehlerverhalten, [Fehlerbilder](#fehlerbilder-aus-dem-log), Host-Inventar
- [Golden-Image-VMs](#golden-image-vms-qcow2-overlays)
- [Monitoring](#monitoring-prometheusgrafana) — Frische-Metriken, Alerts, Staging-Wachstum
- [Restore](#restore) — inkl. [monatlichem Restore-Test](#restore-test-monatlich-automatisiert)
- [Konfiguration](#konfiguration)
- [Hinweise](#hinweise)

## Architektur

```
Quellen (App-/Backup-Host nextcloud: /mnt/hdd, /mnt/ssd, /opt; KVM-Host per Push)
  ├─ Immich (inkl. eingebauter DB-Dumps in UPLOAD_LOCATION/backups)
  │    ├─ restic ─▶ rclone ─▶ Google Drive (Retention per prune.sh)
  │    └─ rclone crypt (Direktkopie, kein Staging) ─▶ Hetzner S3 (Object Lock)
  ├─ Paperless-Export, Paperless, n8n, Traefik, OpenWebUI, SearXNG,
  │  VM-Config, VM-Dumps
  │    ├─ restic ─▶ rclone ─▶ Google Drive
  │    └─ restic (lokales Repo) ─▶ rclone copy ─▶ Hetzner S3 (Object Lock)
  └─ Nextcloud AIO Borg-Repo (/mnt/hdd/borg) ─▶ rclone copy ─▶ Hetzner S3 (Object Lock)
                                             ─▶ rclone copy ─▶ Google Drive
```

- **Dual-Target:** Alle Quellen gehen auf alle aktivierten Ziele. `BACKUP_TARGET_GDRIVE=no` bzw. `BACKUP_TARGET_S3=no` in der `.env` nimmt ein Ziel komplett aus der Kette (still, ohne Fehler), z. B. wenn das GDrive-Kontingent endet. Die Hiscox-Anforderung "unveränderbar online" erfüllt das S3-Ziel.
- **GDrive-Repo:** restic direkt über rclone (`RCLONE_REMOTE=gdrive`); klassische restic-Retention per `prune.sh` (`KEEP_*`).
- **S3-restic-Repo:** restic schreibt in ein lokales Repo (`S3_STAGING_DIR`); danach kopiert `rclone copy` das Repo nach Hetzner S3. Grund: restic darf nicht direkt in einen Object-Lock-COMPLIANCE-Bucket schreiben, weil es Lock-Dateien anlegt und wieder löscht.
- **Nextcloud AIO:** AIO erstellt das verschlüsselte Borg-Repo auf der HDD. Nach Abschluss (kein `aio-lockfile`) wird es per `rclone copy` nach S3 und GDrive kopiert. Restore über den AIO-Weg nach Rückkopie.
- **Append-only S3:** Auf dem Object-Lock-Bucket gibt es kein clientseitiges Prune/Löschen — ausschließlich `rclone copy` ohne `--delete`. Retention und Lifecycle werden serverseitig verwaltet (Regel: `monitoring/s3-lifecycle.json`, Setup: Abschnitt „S3-Bucket härten"). **Delete-Marker-Falle:** Ein `DELETE` ohne Version-ID erzeugt bei Hetzner auch im COMPLIANCE-Modus einen Delete-Marker und gilt als **Erfolg** — `rclone sync --delete`, `rclone purge` oder `rclone delete` laufen also scheinbar fehlerfrei durch, die gesperrten Daten bleiben physisch liegen, sind über den normalen Pfad aber nicht mehr sichtbar → der Restore bricht.

### Detailansicht: Host-Pfad → Container-Mount → Ziel

```mermaid
flowchart LR
    subgraph SRC["Quellen auf dem Docker-Host (read-only gemountet)"]
        IMM["Immich<br/>/srv/immich &rarr; /data/immich"]
        PAP["Paperless<br/>/opt/paperless &rarr; /data/paperless"]
        PEX["Paperless-Export<br/>/opt/paperless-export &rarr; /data/paperless-export"]
        N8N["n8n<br/>/opt/n8n &rarr; /data/n8n"]
        BAU["Baukasten-Queue<br/>/data/baukasten/queue &rarr; /data/baukasten-queue"]
        TRF["Traefik<br/>/opt/traefik &rarr; /data/traefik"]
        OWE["OpenWebUI<br/>/opt/open-webui/data &rarr; /data/open-webui"]
        SXG["SearXNG<br/>/opt/searxng/core-config &rarr; /data/searxng"]
        VMC["VM-Configs (Push vom KVM-Host + lokaler Ansible-Export)<br/>/mnt/hdd/vm-incoming/vm-backups &rarr; /data/vm-config"]
        VMS["VM-Image-Dumps<br/>/mnt/hdd/vm-incoming/vzdump (Push vom KVM-Host) &rarr; /data/vms"]
        AIO["Nextcloud AIO Borg-Repo<br/>/mnt/hdd/borg &rarr; /data/aio-borg"]
        VPSS["VPS-Staging (Pull vom Strato-VPS)<br/>/mnt/hdd/vps-staging &rarr; /data/vps-staging"]
    end

    RESTIC{{"restic im Container<br/>zwei Repos parallel"}}
    STAGE[("lokales S3-Staging-Repo<br/>/data/s3-repo = /mnt/hdd/backup-repos/s3<br/>rw, append-only, kein Prune")]

    subgraph GD["Google Drive — Remote gdrive, Pfad homelab-backups"]
        GD1["restic-Repo in der Wurzel<br/>Retention per prune.sh (KEEP_*)"]
        GD2["nextcloud-aio-borg/<br/>verschachtelt im Repo-Root"]
    end

    subgraph S3["Hetzner S3 — EIN Bucket, Object Lock COMPLIANCE 30 Tage<br/>S3-Name = Bucket-ID (Console-Anlage)"]
        S3R["Prefix restic/"]
        S3I["Prefix immich/<br/>(rclone-crypt)"]
        S3A["Prefix nextcloud-aio-borg/"]
        S3V["Prefix strato/<br/>(VPS-Pull)"]
    end

    IMM -->|"Frische-Check der DB-Dumps, 48 h"| RESTIC
    PEX -->|"Frische-Check, 48 h"| RESTIC
    PAP --> RESTIC
    N8N --> RESTIC
    BAU --> RESTIC
    TRF --> RESTIC
    OWE -->|"optional, DB mit Chats/Nutzern"| RESTIC
    SXG -->|"optional, nur Konfiguration"| RESTIC
    VMC --> RESTIC
    VMS -->|"nur wenn der Dump fertig ist, sonst vm-dump-laeuft"| RESTIC
    RESTIC -->|"restic ueber das rclone-Backend"| GD1
    RESTIC -->|"restic schreibt nie direkt ins Bucket"| STAGE
    STAGE -->|"rclone copy + Object-Lock-Header"| S3R
    IMM -->|"rclone copy ueber immich-crypt, ohne Staging"| S3I
    AIO -->|"rclone copy, nur ohne aio-lockfile"| S3A
    AIO -->|"rclone copy"| GD2
    VPSS -->|"rclone copy, append-only ohne --delete"| S3V
```

## Topologie dieses Homelabs (Ist-Zustand 01/2027)

Zwei Hosts, inventarisiert mit `monitoring/host-inventory.sh`:

| Host | Rolle | Platten/Mounts | VMs |
|---|---|---|---|
| `thebigbang` | KVM-/libvirt-Host: `vm-dump`, `vm-push`, `qcow2-metrics` | `/` = `ubuntu-vg-ubuntu-lv` 246G (212G frei) · `/var/lib/libvirt/images` = `ubuntu-vg-vm_pool` 738G (382G frei) · `data_vg-backup_lv` 500G (466G nutzbar) → **`/srv/vzdump`**, bereits ext4 + gemountet · `data_vg-frigate_lv` 250G ungenutzt · `data_vg` VFree 363G · `ubuntu-vg-llm_pool` 500G ungenutzt · `sda` 3.6T **per Passthrough an `nextcloud`** · `sdb`/`sdc`/`sdd` je 14.6T | `nextcloud-ubuntu24.04`, `monitor-ubuntu24.04`, `gpu-ubuntu24.04`, `storj` (running); `fedora`, `lfcs`, `win10` (shut off) |
| `nextcloud` | App-Host **und** Backup-Host: AIO, Paperless, Immich, n8n, Traefik, OpenWebUI + `docker compose` des Backup-Stacks, Ansible-Export, Staging | `/` = `vda2` 122G (**nur 44G frei** — nichts Großes hierher) · `/mnt/ssd` = `vdb` 738G (= `data_vg-nextcloud_lv`) · `/mnt/hdd` = `vdc1` 3.6T (= Host-`sda`, 2.3T frei) · Push-Ziel `/mnt/hdd/vm-incoming` = normales Verzeichnis auf der HDD | — |

**Konsequenzen gegenüber den ursprünglichen `.env.example`-Defaults:**

- **Staging und Restore liegen auf `/mnt/hdd`**, nicht unter `/srv` (das ist die Root-Partition mit 44G frei, und das lokale S3-Staging-Repo wächst append-only ohne Prune): `S3_STAGING_DIR=/mnt/hdd/backup-repos/s3`, `VPS_STAGING_DIR=/mnt/hdd/vps-staging`, `RESTORE_DIR=/mnt/hdd/restore`, `RESTORE_TMP_DIR=/restore/tmp` (**Container**-Pfad, liegt auf dem Host unter `RESTORE_DIR`).
- **Der Backup-Host ist zugleich der App-Host.** Die frühere Annahme „die Backup-HDD hängt exklusiv per Passthrough in einer eigenen Backup-VM" gilt nur halb: Die HDD steckt per Passthrough in `nextcloud` — und dieselbe VM führt die Backups aus. Vorteil: keine NFS-Hops für Immich/AIO/Paperless. Nachteil: App- und Backup-I/O teilen sich die Platte, und ein Ausfall der VM betrifft beides; abgefedert durch die Offsite-Kopien (S3 + GDrive) und den monatlichen `restore-check.sh`.
- **`DOMAINS`** in `homelab-vm-dump-images.service`: `nextcloud-ubuntu24.04 monitor-ubuntu24.04 gpu-ubuntu24.04 storj` (Namen aus `virsh list --all`; die gestoppten `fedora`/`lfcs`/`win10` bewusst nicht — gestoppte VMs würden vollständig gedumpt und könnten die Dump-LV sprengen). Der **tägliche Config-Export** (`homelab-vm-dump.service`) hat `DOMAINS=` leer und exportiert damit alle Domains inklusive der gestoppten — ihre Definitionen kosten nur KBytes.
- **`IMAGES_DIR`** = `/var/lib/libvirt/images` (nicht `/srv/images`, das existiert nicht). Das Overlay-/Golden-Image-Modell wird derzeit nicht genutzt, die VMs haben Voll-Disks in der vm_pool-LV.
- **Alerts** sind auf die echten Mountpoints gestellt: `HostPoolFillingUp`/`HostPoolCritical` beobachten `/var/lib/libvirt/images` **und** `/srv/vzdump`, `BackupStagingOutgrowsDisk` vergleicht mit `mountpoint="/mnt/hdd"`.
- **Der Backup-Host sichert sich selbst** über die Ansible-Gruppe `[backup_host]` mit `ansible_connection=local` (`../ansible/README.md`) — sonst wären fstab, Crons, Units und die Compose-Projekte ausgerechnet dort nicht im Backup.
- **Noch zu installieren:** auf `nextcloud` `prometheus-node-exporter` (Ubuntu-Paket; textfile-Dir `/var/lib/prometheus/node-exporter` = Default dieses Stacks), `ansible` und `rsync`; auf `thebigbang` `prometheus-node-exporter` und `rsync` (für den VM-Push). **Kein** `nfs-kernel-server`/`nfs-common` mehr nötig. `rclone`/`restic` kommen aus dem Container-Image und gehören **nicht** auf die Hosts; `mc` für das einmalige Bucket-Setup läuft ebenfalls per Docker (`docker pull minio/mc`) — weder `mc` noch AWS CLI müssen installiert werden.
- Unabhängig aufgefallen: auf `thebigbang` sind `logrotate.service` und `systemd-networkd-wait-online.service` failed, auf `nextcloud` `openipmi.service` — kein Backup-Bezug, aber ansehen.

### Einrichtung auf `thebigbang` (KVM-Host)

#### LVM-Layout auf `thebigbang` und Push-Ziel (Ist-Zustand 01/2027)

**Ist-Zustand (01/2027):** Zwei Volume Groups auf je einer NVMe. Für den Backup-Job ist die Aufteilung günstig: die Dumps **lesen** von der VM-Platte und **schreiben** auf die andere.

| VG (PV) | LV | Größe | Mount | Rolle |
|---|---|---|---|---|
| `ubuntu-vg` (nvme mit `/boot`) | `ubuntu-lv` | 250G (212G frei) | `/` | System; hier liegt auch `/srv/vm-backups` (nur Configs, MB-Bereich) |
| `ubuntu-vg` | `vm_pool` | 750G (380G frei) | `/var/lib/libvirt/images` | **live VM-Disks** — hier gehören keine Dumps hin |
| `ubuntu-vg` | `llm_pool` | 500G | — | reserviert, unangetastet |
| `data_vg` (zweite NVMe) | `nextcloud_lv` | 750G | — (Passthrough → `nextcloud:/mnt/ssd`) | Daten der nextcloud-VM |
| `data_vg` | `frigate_lv` | 250G | — | reserviert, unangetastet |
| `data_vg` | **`backup_lv`** | 500G (466G nutzbar) | **`/srv/vzdump`** | `DUMP_DIR`: qcow2-Image-Dumps — bereits ext4 und gemountet |
| `data_vg` | VFree | 363G | — | Reserve |

**`CONF_DIR` und `DUMP_DIR` liegen bewusst auf verschiedenen Dateisystemen** (`/srv/vm-backups/libvirt-config` auf `/`, `/srv/vzdump` auf `backup_lv`): Läuft die Dump-LV voll, bricht nur der Image-Dump ab — der XML-/NVRAM-/LVM-Export läuft weiter. Seit dem Push-Modell schreibt außerdem niemand mehr von `nextcloud` in diese Verzeichnisse (der Ansible-Export bleibt lokal auf dem Backup-Host), der frühere Grund für einen gemeinsamen `rw`-Export ist damit entfallen.

**Dumps gehören nicht in `vm_pool`.** `vm_pool` trägt die laufenden VM-Disks: Läuft es voll, bekommen **alle VMs** I/O-Fehler statt nur der Backup-Job, und der Dump würde sich Lese-/Schreib-I/O mit den VMs auf derselben NVMe teilen. `vm_pool` zu vergrößern ist nur sinnvoll, wenn die **VMs** selbst Platz brauchen — nicht als Ablage für Dumps.

**Push-Ziel: normales Verzeichnis auf der Backup-HDD (entschieden 01/2027).** `vm-push.sh` schiebt nach `/mnt/hdd/vm-incoming` **auf der Backup-HDD** (2.3T frei) — ein einfaches Verzeichnis, keine eigene durchgereichte LV. Gründe: die HDD ist ein **zweites physisches Medium** neben der Scratch-NVMe des KVM-Hosts (mit `PURGE_AFTER_PUSH=no` liegen die Dumps damit lokal auf zwei verschiedenen Platten), es gibt kein zusätzliches Moving Part (kein `attach-device`, keine fstab in der VM, „host-seitig nie mounten"-Regeln), und bei 2.3T frei braucht es kein festes Budget. Eine eigene `vmincoming_lv` (250G, exklusiv in der VM gemountet) war erwogen und **verworfen**: Scratch und Ziel lägen auf **derselben** NVMe — ein Plattenverlust würde beide lokalen Kopien gleichzeitig kosten; der Gewinn (festes 250G-Budget, schnellere restic-Leserate von NVMe) wiegt das nicht auf. Das Wachstum auf `/mnt/hdd` beobachtet `BackupStagingOutgrowsDisk`.

**Größenregel für `backup_lv` — erst `S` (Summe der Dump-Größen) messen.** Passthrough-Disks zählt der Dump nicht (weder die 14.6T-Platten von `storj` noch `nextcloud_lv`):

| Modus | Peak auf `backup_lv` (466G nutzbar) |
|---|---|
| `PURGE_AFTER_PUSH=no` (Default) | **2S** — alter Dump und neue `.partial`-Datei liegen während des Laufs gleichzeitig auf der LV → passt für S ≤ ~230G |
| `PURGE_AFTER_PUSH=yes` | **S** — Scratch ist nach jedem erfolgreichen Push leer; erst nötig, wenn `S` über ~230G wächst oder `backup_lv` verkleinert werden soll |

**Gemessen (01/2027, erster Real-Lauf): S = 281G** — `nextcloud` 122G, `monitor` 78G, `gpu` 66G, `storj` 17G (nur die Datei-Root-Disks; Passthrough zählt nicht). Damit passt der Spiegel-Modus (**2S = 562G**) **nicht** in die 466G nutzbar — der nächste Dump-Lauf liefe in ENOSPC. Zwei Optionen:

- **A) `PURGE_AFTER_PUSH=yes`** (Empfehlung, kein LVM-Eingriff): Peak = S = 281G, nach jedem erfolgreichen Push ist der Scratch leer. Die dauerhafte lokale Kopie liegt auf der Backup-HDD (zweites physisches Medium), der Host-Scratch ist nur Puffer. Restrisiko: nach *fehlgeschlagenem* Push Peak 2S → ENOSPC trifft nur den Dump-Job und heilt nach dem nächsten erfolgreichen Push. Setzen: `sudo PURGE_AFTER_PUSH=yes sh backup/install/kvm-host.sh` (der Drop-in-Merge behält übrige Overrides wie `PUSH_TARGET`).
- **B) `sudo lvextend -r -L +250G /dev/data_vg/backup_lv`** (online, VFree 363G → 113G): Spiegel-Modus bleibt, zwei persistente lokale Kopien auf zwei Medien, auch der Failed-Push-Fall passt (562G < ~700G nutzbar).

```bash
# (Erneut) messen: Image-Dump EINMAL laufen lassen. Unit installiert? Dann:
sudo systemctl start homelab-vm-dump-images.service
# sonst manuell (LIVE_BACKUP=yes noetig - alle vier Domains laufen):
#   sudo CONF_DIR=/srv/vm-backups/libvirt-config DUMP_DIR=/srv/vzdump \
#     DUMP_IMAGES=yes LIVE_BACKUP=yes FREEZE=yes /srv/homelab/backup/scripts/libvirt-vm-backup.sh
du -sh /srv/vzdump && ls -lh /srv/vzdump                 # = S
# Vorabschaetzung ohne Dump-Lauf (Passthrough-Disks zaehlen NICHT mit):
for d in nextcloud-ubuntu24.04 monitor-ubuntu24.04 gpu-ubuntu24.04 storj; do
  echo "== $d"; sudo virsh domblklist "$d" --details
done
sudo vgs data_vg                                          # VFree = 363G

# Falls S zu gross wird: backup_lv ONLINE vergroessern (-r macht resize2fs
# gleich mit), data_vg hat 363G VFree. Alternative vor dem Vergroessern:
# PURGE_AFTER_PUSH=yes (Peak S statt 2S) - kostet die Zweitkopie auf dem Host.
sudo lvextend -r -L +250G /dev/data_vg/backup_lv
sudo df -h /srv/vzdump && sudo vgs data_vg
```

**fstab prüfen:** Der Mount von `backup_lv` existiert bereits — er muss über den **LVM-Pfad oder die UUID** laufen, nicht über `/dev/nvme*`. Die NVMe-Namen haben zwischen zwei Inventar-Läufen getauscht (`nvme0n1` ↔ `nvme1n1`), was `/dev/nvmeX`-Einträge unbrauchbar macht:

```bash
grep vzdump /etc/fstab
# gut:   /dev/data_vg/backup_lv /srv/vzdump ext4 defaults,nofail,noatime 0 2
# besser: UUID=ceae5158-656e-4714-8420-f01c2ec985ad /srv/vzdump ext4 defaults,nofail,noatime 0 2
findmnt /srv/vzdump
```

Falls die LV auf einem frischen Host noch nicht formatiert/gemountet ist (Ersteinrichtung):

```bash
sudo lvchange -ay data_vg/backup_lv
sudo vgs data_vg                                   # vorher groesse waehlen, nach mkfs nur noch online moeglich
sudo mkfs.ext4 -T largefile4 -L vzdump /dev/data_vg/backup_lv   # largefile4: eine Inode pro 4 MB
sudo mkdir -p /srv/vzdump /srv/vm-backups/libvirt-config
echo '/dev/data_vg/backup_lv /srv/vzdump ext4 defaults,nofail,noatime 0 2' | sudo tee -a /etc/fstab
sudo mount -a && df -h /srv/vzdump
```

`noatime` (viele große Dateien, keine Lesezugriffszeiten nötig) und `nofail` (Boot hängt nicht, falls die LV fehlt) sind die sinnvollen Optionen. `HostPoolFillingUp`/`HostPoolCritical` überwachen `/var/lib/libvirt/images` **und** `/srv/vzdump`.

#### VM-Daten auf den Backup-Host schieben (Push statt NFS)

**Warum Push:** Der Backup-Host (`nextcloud`) ist der internet-exponierte App-Host. Beim NFS-**Pull** bräuchte er einen Export mit `rw` + `no_root_squash` in ein Verzeichnis des Hypervisors — nötig, weil `libvirt-vm-backup.sh` `CONF_DIR` mit `chmod 700` anlegt und der Ansible-Export als root schreibt. Ein kompromittierter App-Host könnte damit Backups **manipulieren** und VM-Images lesen. Beim Push läuft auf dem Hypervisor **kein** zusätzlicher Netzwerk-Dienst, und auf `nextcloud` liegt nur eine `authorized_keys`-Zeile mit `restrict`, `from=` und Forced Command für einen User ohne Shell.

> Kein Widerspruch zum Design-Zwang „VPS-Backup ist Pull, nie Push": Dort ist der VPS der **unvertraute**, öffentliche Host und darf keine Backup-Credentials halten, also zieht der vertraute Backup-Host. Hier ist es umgekehrt: Der Schlüssel liegt auf der vertrauten Seite (`thebigbang`), `nextcloud` bekommt nur die eingeschränkte `authorized_keys`-Zeile.

**Warum der Zwischenspeicher (die LV) nötig ist** — „die Partition einfach in `nextcloud` mounten" funktioniert nicht:

| Variante | Problem |
|---|---|
| LV per **NFS** exportieren | genau die Variante, die ersetzt werden soll (NFS-Dienst + `no_root_squash` auf dem Hypervisor) |
| LV als **Block-Gerät** an die VM durchreichen | ext4 ist kein Cluster-Dateisystem: genau **ein** System darf rw mounten. Mountet `nextcloud`, kann `thebigbang` nicht schreiben (und umgekehrt); beide gleichzeitig = garantierte Korruption. Ein RO-Mount einer live geschriebenen ext4 ist nicht unterstützt. `virtlockd` in libvirt existiert genau für dieses Problem |
| **iSCSI** | dasselbe Problem, für gleichzeitigen rw-Zugriff bräuchte es OCFS2/GFS2 |
| **direkt streamen** (`qemu-img convert … ssh://…`) | kein Resume, keine Atomarität: ein Netzwerk-Hickup mitten im Convert ergibt einen kaputten Dump **ohne** Fehlermeldung |

Ausgeschlossen ist damit nur, **dieselbe LV gleichzeitig auf beiden Seiten rw zu mounten** — der Zwischenspeicher bleibt auf dem Host, das Ziel ist ein normales Verzeichnis auf der Backup-HDD, dazwischen transportiert rsync/SSH. Lokal schreiben (`.partial` + atomarer Rename) und dann `rsync` (Checksummen, Resume) ist prüfbar und wiederholbar. Der Push lässt Scratch-/Partial-Artefakte außen vor (`--exclude=scratch-* --exclude=*.scratch --exclude=*.partial`, gleiche Liste wie `config/excludes/vms.txt`); Achtung: `--delete` entfernt ausgeschlossene Altlasten im Ziel nicht mit — dort einmalig manuell aufräumen. `rsync` ohne `--inplace` schreibt zudem Temp-Dateien und benennt um — ein gleichzeitig lesender Backup-Lauf sieht nie eine halbe Datei.

**Ownership im Ziel ist `vmpush:vmpush`** (beobachtet 01/2027, erster Real-Push): der Empfänger-rsync läuft unter dem Forced Command als unprivilegierter User `vmpush` und kann kein root-Ownership setzen — `rsync -a` erhält Modi und **mtimes** (wichtig: die `vm-push-stale`-Prüfung in `backup.sh` liest sie), Ownership fällt aber auf den Empfänger-User zurück. Der Backup-Container liest als root (kein Problem); beim Restore auf den KVM-Host muss der Besitzer ohnehin neu gesetzt werden (siehe „Restore").

**Warum nicht virtiofs?** virtiofs (host → guest, `<filesystem type='mount' accessmode='passthrough'>`) wäre technisch der eleganteste Mount: kein Netzwerk-Dienst, und `passthrough` löst das `chmod 700`-Problem von `CONF_DIR` ohne jede `root_squash`-Diskussion (virtiofsd läuft als root, der Backup-Container auch). Als **Transportweg für den primären Backup-Pfad** scheidet es trotzdem aus:

1. **Kaltstart der VM.** virtiofs braucht `<memoryBacking><source type='memfd'/><access mode='shared'/></memoryBacking>`, und das lässt sich an einer laufenden VM nicht ändern → `nextcloud` (AIO, Immich, Paperless, n8n und **Traefik** als Reverse Proxy für alles) müsste neu definiert und kalt gestartet werden. Ohne `<source type='memfd'/>` fällt libvirt auf `memory-backend-file` zurück und legt eine Datei in **Größe des VM-RAM** unter `/var/lib/libvirt/qemu/ram` an — auf der Root-LV, nicht im RAM.
2. **Laufzeit-Abhängigkeit des primären Pfads.** restic liest während des mehrstündigen Laufs über das Share. Hängt oder stirbt `virtiofsd`, bekommt der Backup-Lauf ESTALE/hung tasks — dann ist der **gesamte** Lauf betroffen, nicht nur das Tag `vms`. Das widerspricht dem Grundprinzip des Stacks (Einzelfehler dürfen die übrigen Ziele nicht blockieren). Beim Push liest `backup.sh` lokale Pfade; ein Problem auf dem KVM-Host kostet höchstens die Frische einer Quelle (`vm-push-stale`).
3. **Nur eine Kopie.** Fällt die Dump-LV weg oder wird sie neu aufgebaut, ist auch der Vortagsstand weg. Beim Push liegt die vorige Generation auf `nextcloud`.

**Wann virtiofs sinnvoll ist:** für nicht-kritische, read-mostly gemeinsame Daten — z. B. LLM-Gewichte/Model-Caches aus `llm_pool` für `gpu-ubuntu24.04`, geteilte Medien, ISO-/Installationsmedien, Build-Caches. Faustregel: die Daten sind reproduzierbar, ein Hänger des Mounts blockiert keinen kritischen Job, der Export ist `<readonly/>` und auf einen engen Pfad begrenzt (`passthrough` vererbt Host-Rechte, `virtiofsd` läuft als root), und der einmalige Kaltstart der jeweiligen VM ist vertretbar. **Nicht** für den Backup-Pfad — dort bleibt es bei `vm-push.sh` (rsync/SSH).

**Option: Quellen nach dem Push leeren (`PURGE_AFTER_PUSH=yes`)** — Default ist `no` (Spiegel-Modus, Unit und Skript): die Quelle ist dauerhaft, das Ziel folgt ihr exakt per `rsync --delete`, und auf dem Host bleibt eine **zweite lokale Kopie auf einem anderen physischen Medium** (Scratch-NVMe auf `thebigbang`, Backup-HDD auf `nextcloud`). `yes` macht `backup_lv` zum reinen Scratch — sinnvoll erst, wenn `S` nicht mehr in zwei Generationen auf die LV passt oder die LV verkleinert werden soll; die Zweitkopie auf dem Host fällt dann weg.

Sicherheit: gelöscht wird **ausschließlich nach `rsync`-Exit 0**, und nur der Inhalt (nicht das Verzeichnis). Eine leere Quelle wird übersprungen. Das `flock` garantiert, dass beim Löschen kein Dump läuft, also dürfen auch `*.partial`/`scratch-*` weg.

**Mit `PURGE_AFTER_PUSH=yes` pusht `vm-push.sh` automatisch OHNE `rsync --delete`** (im Skript gekoppelt): Die gepurgte Quelle ist eine Warteschlange, kein Bestand — schlägt der Dump einer VM fehl, fehlt ihre Datei in der Quelle, und `--delete` würde dann den **letzten guten Dump dieser VM** auf dem Backup-Host löschen. Ohne `--delete` wird das Ziel zur Union „letzter guter Stand pro VM". Preis: Dumps gelöschter/umbenannter VMs bleiben auf der Ziel-LV liegen — gelegentlich gegen `virsh list --all` prüfen und manuell entfernen (siehe „Fehlerbilder"), sonst schleppt restic die Waisen dauerhaft mit.

**`DUMP_DIR` muss dabei auf der dedizierten LV bleiben.** Der Ort des Scratch bestimmt den Blast Radius, wenn ein Dump mehr Platz braucht als gedacht (Peak = alle Dumps + eine `.partial`-Datei):

| `DUMP_DIR` auf | frei (Stand 01/2027) | Folge bei Platzmangel |
|---|---|---|
| `/` (root LV) | 212G | **Der Hypervisor selbst** bricht: journald/libvirtd/SSH schreiben nicht mehr, VMs können pausieren |
| `vm_pool` (`/var/lib/libvirt/images`) | 380G | **Alle VMs** bekommen I/O-Fehler bzw. read-only-Dateisysteme (dort liegen die live VM-Disks); dazu Dump-I/O auf derselben NVMe wie die VMs |
| **`backup_lv` → `/srv/vzdump`** | 466G | Nur der Backup-Job scheitert (`HostPoolCritical` meldet es), Apps und VMs laufen weiter |

`PURGE_AFTER_PUSH` macht die LV *leer*, aber nicht *kleiner* — freier Platz in `data_vg` entsteht erst durch `lvreduce` (ext4-Schrumpfen braucht `umount` und ist die riskanteste LVM-Operation; bei flüchtigen Dump-Daten vertretbar, aber bewusst als eigener Schritt). Restrisiko im Purge-Modus: nach einem **fehlgeschlagenen** Push bleiben die Dumps auf dem Scratch liegen, der nächste Lauf schreibt `.partial` dazu → Peak 2S; läuft dieser eine Lauf in ENOSPC, betrifft das nur den Dump-Job (`HostPoolCritical` und die Dump-Metrik melden es), nicht VMs oder Host. Wer den Peak wirklich drücken will, muss Dump und Push **pro VM verzahnen** (Peak = eine VM statt alle) — das ist eine Änderung an `libvirt-vm-backup.sh`/`vm-push.sh`, nicht an der LV-Wahl.

**Ablauf:** `homelab-vm-dump.timer` 00:30 (Config-Export) → `homelab-vm-push.timer` 02:00 (wartet am gemeinsamen `flock /run/lock/homelab-vm-dump.lock`, falls der Export noch läuft) → Ansible-Export 02:30 → `backup.sh` 03:00 liest **lokale** Pfade auf `nextcloud`. Das **Image-Vollbackup** hängt separat am Monatsrand: `homelab-vm-dump-images.timer` am 1. um 18:00, der zweite Push-Auslöser am 1. um 21:00 — beides deutlich vor 03:00, damit der Guard `vm-dump-laeuft` nicht in der Nacht der frischen Dumps greift.

**Einrichtung auf `nextcloud`** (Push-User + Zielverzeichnis auf der Backup-HDD, Vorlagen in `ssh/README.md`):

```bash
# rrsync-Root: bewusst EIN eigenes Verzeichnis, nicht /mnt/hdd - der Push-Key
# darf nicht in immich-library, das Borg-Repo oder das Staging schreiben koennen.
sudo mkdir -p /mnt/hdd/vm-incoming/vm-backups/libvirt-config /mnt/hdd/vm-incoming/vzdump
# Push-User. Shell MUSS /bin/sh sein (nicht nologin!): sshd fuehrt den Forced
# Command als 'shell -c "rrsync ..."' aus - nologin fuehrt prinzipiell nichts
# aus und meldet nur 'This account is currently not available.'. Der Schutz
# vor interaktivem Login kommt von restrict (kein PTY) + from= + Forced Command.
sudo useradd --system --home /mnt/hdd/vm-incoming --shell /bin/sh vmpush
sudo chown -R vmpush:vmpush /mnt/hdd/vm-incoming
sudo chmod 700 /mnt/hdd/vm-incoming

# rrsync liegt je nach Version in /usr/bin oder unter /usr/share/doc/rsync/support
sudo apt install -y rsync
command -v rrsync || ls -l /usr/share/doc/rsync/support/rrsync

sudo mkdir -p /mnt/hdd/vm-incoming/.ssh
echo 'restrict,from=<IP-THEBIGBANG>,command="/usr/bin/rrsync /mnt/hdd/vm-incoming" <PUBKEY>' |
  sudo tee /mnt/hdd/vm-incoming/.ssh/authorized_keys
sudo chown -R vmpush:vmpush /mnt/hdd/vm-incoming/.ssh
sudo chmod 700 /mnt/hdd/vm-incoming/.ssh && sudo chmod 600 /mnt/hdd/vm-incoming/.ssh/authorized_keys
```

Daraus ergeben sich die Pfade in `backup/.env` auf `nextcloud`:

| Variable | Wert | Inhalt |
|---|---|---|
| `VM_CONFIG_DIR` | `/mnt/hdd/vm-incoming/vm-backups` | `libvirt-config/` (per Push) **und** `ansible/` (lokal vom Ansible-Export) |
| `VM_BACKUP_DIR` | `/mnt/hdd/vm-incoming/vzdump` | qcow2-Image-Dumps (per Push) |
| `export_root` in `ansible/site.yml` | `/mnt/hdd/vm-incoming/vm-backups/ansible` | Config-Export aller Hosts/VMs |

Im Container werden daraus `/data/vm-config` und `/data/vms`. Die Push-Ziele in `homelab-vm-push.service` sind **relativ** zum `rrsync`-Root: `PUSH_CONF_DEST=vm-backups/libvirt-config`, `PUSH_DUMP_DEST=vzdump`.

**Auf `thebigbang`:** Push-Key erzeugen und public Teil nach `nextcloud` (in die `authorized_keys`-Zeile oben):

```bash
sudo ssh-keygen -t ed25519 -f /root/.ssh/id_ed25519_vmpush -N '' -C 'vm-push@thebigbang'
ssh-keyscan -H <IP-NEXTCLOUD> | sudo tee -a /root/.ssh/known_hosts   # StrictHostKeyChecking=yes
sudo ssh -i /root/.ssh/id_ed25519_vmpush vmpush@<IP-NEXTCLOUD> true
#   Erwartet: eine rrsync-Abweisung ('true' ist kein rsync-Kommando) - das ist
#   der Beweis, dass Auth + Forced Command funktionieren. Permission denied
#   (publickey) waere dagegen Key/from=/Rechte-kaputt. Echter Beweis per Testdatei:
echo ok | sudo tee /tmp/push-test.txt
sudo rsync -av -e 'ssh -i /root/.ssh/id_ed25519_vmpush' /tmp/push-test.txt vmpush@<IP-NEXTCLOUD>:vzdump/
#   auf nextcloud: ls -l /mnt/hdd/vm-incoming/vzdump/push-test.txt, danach rm
```

**Verifikation:**

```bash
# auf thebigbang:
sudo systemctl start homelab-vm-push.service && journalctl -u homelab-vm-push.service -n 30 --no-pager
# auf nextcloud:
ls -l /mnt/hdd/vm-incoming/vm-backups/libvirt-config /mnt/hdd/vm-incoming/vzdump
find /mnt/hdd/vm-incoming/vm-backups/libvirt-config -mtime -1 | head    # frisch?
cat /var/lib/prometheus/node-exporter/homelab-vm-push.prom              # Metrik geschrieben?
```

**Fehlerbilder:**

| Symptom | Ursache / Fix |
|---|---|
| `Permission denied (publickey)` | **Erst die Client-Seite:** Test ohne `sudo` ausgeführt? Der Key liegt unter `/root/.ssh/id_ed25519_vmpush` (root, 600) und ist für Normalnutzer unlesbar — ssh schickt dann `Warning: Identity file … not accessible` voraus und bietet keinen Key an. Sonst Server-Seite: `authorized_keys`-Besitzer/Rechte (`vmpush`, 700/600), `from=<IP>` passt nicht (`ip route get <IP-NEXTCLOUD>` auf `thebigbang` = Quelle?), Key nicht oder falsch eingetragen, `sudo journalctl -u ssh -n 30` auf `nextcloud` zeigt die Richtung (`bad ownership or modes` = StrictModes, `Failed publickey` = Key/`from=`) |
| `This account is currently not available.` | `vmpush` hat `/usr/sbin/nologin` als Login-Shell: sshd führt den Forced Command **über die Login-Shell** aus (`shell -c …`), nologin führt nichts aus. Fix: `sudo usermod --shell /bin/sh vmpush` — der Schutz vor interaktivem Login kommt von `restrict` (kein PTY) + `from=` + Forced Command, nicht vom Shell-Eintrag |
| `protocol version mismatch -- is your shell clean?` (rsync, exit 2) | Dasselbe in anderer Verkleidung: die Remote-Login-Shell ist (noch) `nologin` — der Satz landet auf **stdout**, wo rsync den Protokoll-Gruß (`@RSYNCD: …`) erwartet. Test: `ssh … true` zeigt den Klartext; Fix: `usermod --shell /bin/sh vmpush`. Allgemein gilt: alles, was die Remote-Seite auf stdout schreibt (Shell-rc, Banner, Wrapper), erzeugt diesen Fehler — `ssh … true \| od -c` macht die Bytes sichtbar |
| `error: unexpected argument '…' found` bei rsync (oder andere ungewohnte Wortwahl) | Fremd-Binary gleichen Namens im PATH (z. B. Rust-Nachbau), echtes rsync fehlt oder wird verdeckt: `type -a rsync`, `rsync --version \| head -1` muss mit `rsync  version 3.x` antworten; Fix: `sudo apt install -y rsync`, danach `hash -r`, Shadowing-Kandidaten in `/usr/local/bin`/`~/.cargo/bin` umbenennen. `vm-push.sh` bricht diesen Fall vorab mit klarer Meldung ab (Versions-Guard) |
| `Unable to negotiate … no matching host key type … sk-ssh-ed25519@openssh.com [preauth]` im sshd-Journal | Harmloses Noise von `ssh-keyscan`: der probiert mehrere Host-Key-Typen in getrennten Verbindungen (inkl. FIDO/`sk-`-Typen); hat der Server solche Keys nicht, wird dieser eine Probe-Lauf abgewiesen, während die übrigen Typen normal in `known_hosts` landen. `[preauth]` = vor der Authentifizierung — kein vmpush-Problem |
| `rrsync: command not found` / `Badly quoted command` | Pfad im `command="…"` stimmt nicht — `command -v rrsync` bzw. `/usr/share/doc/rsync/support/rrsync` prüfen |
| `rsync: ... outside module` / Zugriff verweigert | `PUSH_*_DEST` liegt außerhalb des `rrsync`-Roots (absolute Pfade oder `..` sind tabu) |
| Push grün, aber `vm-push-stale` im Backup-Lauf | `VM_CONFIG_DIR`/`VM_BACKUP_DIR` zeigen nicht auf die Push-Ziele, oder `rsync -a` wurde ohne Zeiterhalt konfiguriert |
| Dump und Push überlappen | `flock /run/lock/homelab-vm-dump.lock` fehlt in einer der beiden Units |
| Dumps gelöschter/umbenannter VMs bleiben auf `nextcloud` liegen | Im Purge-Modus Absicht (kein `--delete`, Ziel = letzter guter Stand pro VM): `ls -l /mnt/hdd/vm-incoming/vzdump` gegen `virsh list --all` prüfen und Waisen manuell löschen. Im Spiegel-Modus (`PURGE_AFTER_PUSH=no`) wirkt `--delete` nur innerhalb der Zielverzeichnisse — nie auf den Elternordner zeigen (der enthält auch `ansible/`) |
| Push bricht ab: `No space left on device` im Ziel | Backup-HDD voll — Push-Ziel teilt sich `/mnt/hdd` mit restic-Staging, Immich und Borg: `df -h /mnt/hdd`, Waisen-Dumps prüfen, Trend zeigt `BackupStagingOutgrowsDisk` |

### Einrichtung auf `nextcloud` (App- und Backup-Host)

```bash
# 1. Push-Ziele fuer die VM-Daten vom KVM-Host anlegen (KEIN NFS mehr - der
#    KVM-Host schiebt per rsync/SSH, siehe Abschnitt "VM-Daten auf den
#    Backup-Host schieben"). rrsync-Root ist ein EIGENES Verzeichnis, damit der
#    Push-Key nicht in immich-library, das Borg-Repo oder das Staging schreiben
#    kann.
sudo apt install -y rsync ansible util-linux
sudo mkdir -p /mnt/hdd/vm-incoming/vm-backups/libvirt-config /mnt/hdd/vm-incoming/vzdump
# Push-User + authorized_keys mit Forced Command: Befehle stehen im Abschnitt
# "VM-Daten auf den Backup-Host schieben" und in ssh/README.md.
# Kontrolle nach dem ersten Push:
#   ls -l /mnt/hdd/vm-incoming/vm-backups/libvirt-config /mnt/hdd/vm-incoming/vzdump
#   find /mnt/hdd/vm-incoming/vm-backups/libvirt-config -mtime -1 | head

# 2. Staging/Restore auf der HDD (NICHT unter /srv = Root-Partition)
sudo mkdir -p /mnt/hdd/backup-repos/s3 /mnt/hdd/vps-staging /mnt/hdd/restore/tmp

# 3. node_exporter mit textfile collector (Paket prometheus-node-exporter);
#    fuer das einmalige Bucket-Setup reicht 'docker pull minio/mc' - kein mc/aws
#    auf dem Host noetig (Befehle: Abschnitt "S3-Bucket haerten")
sudo mkdir -p /var/lib/prometheus/node-exporter   # Paket-Default; bei upstream-Binary: /var/lib/node_exporter/textfile

# 4. Repo + .env + Secrets, dann weiter mit "Setup auf dem Backup-Host"
```

### Konkrete `.env`-Werte (aus den Container-Mounts abgeleitet, Stand 01/2027)

| Variable | Wert | Beleg aus dem Inventar |
|---|---|---|
| `IMMICH_DATA` | `/mnt/hdd/immich-library` | `immich_server`: `/mnt/hdd/immich-library → /data` (= `UPLOAD_LOCATION`, DB-Dumps in `backups/`) |
| `PAPERLESS_DATA` | `/mnt/ssd/paperless` | `paperless-webserver-1`: `consume/`, `data/`, `media/` liegen darunter |
| `PAPERLESS_EXPORT_DIR` | `/mnt/hdd/paperless/export` | `paperless-webserver-1`: `/mnt/hdd/paperless/export → /usr/src/paperless/export` |
| `N8N_DATA` | `/opt/n8n` | `n8n`: `n8n-data → /home/node/.n8n` und `tenants → /tenants` |
| `TRAEFIK_CONFIG` | `/opt/traefik` | `traefik`: `dynamic/`, `letsencrypt/`, `traefik.yml`, `secrets/` |
| `BAUKASTEN_QUEUE_DIR` | `/mnt/hdd/baukasten-queue` | kein solcher Stack vorhanden → bewusst leerer Ordner **auf der HDD** (Tag ist optional und wird übersprungen), damit Docker nichts auf der vollen Root-Partition anlegt |
| `AIO_BORG_DIR` | `/mnt/hdd/borg` | Angabe aus dem AIO-Terminal (01/2027). **Layout vor dem ersten Lauf prüfen**: `ls -la /mnt/hdd/borg` muss `config`, `README`, `data/`, `index/` zeigen — `restore-check.sh` prüft die `config` byte-genau gegen beide Offsite-Kopien, und `host-inventory.sh` hat dafür einen Struktur-Check. Liegt das Repo eine Ebene tiefer, den vollen Pfad eintragen |
| `VM_CONFIG_DIR` / `VM_BACKUP_DIR` | `/mnt/hdd/vm-incoming/vm-backups` / `/mnt/hdd/vm-incoming/vzdump` | Push-Ziele von `thebigbang` (`rrsync`-Root `/mnt/hdd/vm-incoming`, normales Verzeichnis auf der Backup-HDD); `ansible/` schreibt der Config-Export lokal dazu |
| `S3_STAGING_DIR` / `VPS_STAGING_DIR` / `RESTORE_DIR` | `/mnt/hdd/backup-repos/s3` / `/mnt/hdd/vps-staging` / `/mnt/hdd/restore` | große Platte; `/` hat nur 44G frei |
| `RESTORE_TMP_DIR` | `/restore/tmp` | **Container**-Pfad auf dem rw gemounteten `RESTORE_DIR` |

**Vor dem ersten Backup-Lauf prüfen — sonst ist Nextcloud unter Umständen gar nicht gesichert:**

```bash
# 1. AIO-Borg-Repo: liegt es unter /mnt/hdd/borg und hat es Borg-Layout?
ls -la /mnt/hdd/borg            # erwartet: README, config, data/, index/
docker inspect -f '{{range .Mounts}}{{.Source}} -> {{.Destination}}{{"\n"}}{{end}}' nextcloud-aio-mastercontainer
#    Fehlen config/ oder data/, liegt das Repo evtl. eine Ebene tiefer:
sudo find /mnt/hdd -maxdepth 3 -type d -name data 2>/dev/null
#    Dann AIO_BORG_DIR auf den vollen Pfad setzen. host-inventory.sh prueft das
#    Layout ebenfalls (Struktur-Check "AIO-Borg-Repo hat borg-Layout"), und
#    restore-check.sh vergleicht die statische Borg-config byte-genau gegen
#    beide Offsite-Kopien. Ist der Mastercontainer ohne Backup-Mount unterwegs,
#    schreibt AIO sein Repo in ein Container-Volume - dann in der AIO-UI
#    (Port 8080 > Backup & update) einen Host-Pfad als Backup-Verzeichnis
#    setzen und den Mastercontainer mit dem Bind-Mount neu erzeugen.

# 2. Ist das Nextcloud-Datadir vom AIO-Backup ausgenommen? AIO sichert das
#    Datadir (/mnt/ssd/ncdata) NORMALLERWEISE mit; eine Datei .noaiobackup im
#    Wurzelverzeichnis des Datadirs schliesst es aus.
ls -la /mnt/ssd/ncdata/.noaiobackup 2>&1

# 3. Erzeugt Immich seine DB-Dumps wirklich? (backup.sh prüft Frische 48 h und
#    meldet sonst immich-db-dump)
ls -lt /mnt/hdd/immich-library/backups 2>&1 | head -5

# 4. Läuft der Paperless-Export-Cron in dieses Verzeichnis?
ls -lt /mnt/hdd/paperless/export 2>&1 | head -5
```

### Coverage: neu aufgenommen und bewusst draußen (Entscheidung 01/2027)

**Neu als restic-Quellen** (eigene Tags, `optional` — ein fehlender Pfad kippt also keinen Lauf, die Quelle wird still übersprungen):

| Quelle | `.env`-Variable | Mount | Tag |
|---|---|---|---|
| OpenWebUI-Daten inkl. DB (Chats, Nutzer, Prompts) | `OPENWEBUI_DATA=/opt/open-webui/data` | `/data/open-webui` | `open-webui` |
| SearXNG-Konfiguration | `SEARXNG_CONFIG=/opt/searxng/core-config` | `/data/searxng` | `searxng` |

**Über den Ansible-Config-Export** statt restic: `/home/nextcloud/cacerts` (eigene CA-Zertifikate, werden von mehreren AIO-Containern gemountet) — `config_dirs` in `ansible/host_vars/nextcloud.yml`.

**Bewusst nicht aufgenommen** (mit Restrisiko, damit es eine Entscheidung bleibt und keine Lücke aus Versehen):

| Was | Pfad | Begründung / Restrisiko |
|---|---|---|
| **Nextcloud External Storage** | `/mnt/hdd/ncexternal` | AIO sichert per External-Storage-App eingebundene Ordner **nie**. Entscheidung 01/2027: bleibt draußen. **Restrisiko: diese Dateien existieren nur auf der einen HDD** — kein Offsite. Nachrüstung ist klein: Quelle wie `open-webui` ergänzen (`.env`-Variable + Compose-Mount + `backup_source_all`) |
| **Nextcloud-Datadir** | `/mnt/ssd/ncdata` | über das AIO-Borg-Repo gedeckt: AIO sichert das Datadir mit (Ausnahme: eine `.noaiobackup`-Datei darin — Prüfbefehl oben) |
| Paperless-SFTP-Keys | `/opt/paperless/sftp-ssh`, `/opt/paperless/sftp-keys` | Host-Keys und `authorized_keys` des Scan-Eingangs; regenerierbar, Scanner müssten danach neu vertrauen |
| Immich-Postgres-Bind | `/opt/immich/postgres` | rohe DB-Daten — über die Immich-Dumps in `immich-library/backups` gedeckt, **sofern** sie laufen (Prüfbefehl oben, sonst `immich-db-dump`). Kein zweites Backup der rohen DB |
| Docker-Volumes AIO/Paperless | `/var/lib/docker/volumes/...` | AIO-Volumes stecken im Borg-Repo, `paperless_pgdata` im `document_exporter`-Export |

## Voraussetzungen

- Docker + Docker Compose auf dem Host
- `flock` (util-linux) auf dem Host — die Units serialisieren damit alle Läufe, die das GDrive-restic-Repo anfassen (`command -v flock || sudo apt install -y util-linux`)
- `rclone` lokal (einmalig für Tokens/Keys)
- Remotes in `config/rclone.conf` für **alle aktivierten Ziele**: `gdrive`, `hetzner` und `immich-crypt` (siehe `config/rclone.conf.example`); bei `BACKUP_TARGET_GDRIVE=no` genügt `hetzner` + `immich-crypt`
- Google-Konto mit ausreichendem Kontingent (nur bei aktiviertem GDrive-Ziel)
- Hetzner-S3-Bucket mit Object Lock **bei Erstellung**, Default-Retention **COMPLIANCE** (mind. 30 Tage für Hiscox CyberClear) und Lifecycle-Regel — komplettes Setup inkl. Gegenprüfung: Abschnitt „S3-Bucket härten". **Ein** Bucket genügt (Entscheidung 01/2027): die vier Ziele sind Präfixe darin (`restic/`, `nextcloud-aio-borg/`, `immich/`, `strato/`) und Lock, Default-Retention sowie Lifecycle wirken bucket-weit — Details im Abschnitt „VPS-Backup auf einen fremden VPS
- Separater Admin-Zugang für Bucket-Management (Object Lock, Default-Retention, Lifecycle, Bucket-Policy): bei Hetzner das Console-Konto mit domain-unabhängiger 2FA bzw. ein eigenes Projekt für die Backup-Buckets — **nicht** ein zweiter S3-Key im selben Projekt, der automatisch dieselben Rechte hätte (Details: Abschnitt „S3-Bucket härten")
- S3-API-Tool für das einmalige Bucket-Setup: **MinIO Client per Docker** (`docker pull minio/mc`, keine Host-Installation) oder AWS CLI v2 — die Hetzner Console kann Object Lock, Default-Retention, Lifecycle und Bucket-Policy **nicht** setzen (beim Anlegen sind dort nur Location/Name/Visibility wählbar)

## Ersteinrichtung

> Mechanische Teile (Verzeichnisse, Units/Timer, Crons, Push-User) erledigen die Install-Skripte — linearer Fahrplan: [`SETUP.md`](SETUP.md).

### Repo clonen: wo liegt was auf welchem Host

`backup/` und `ansible/` sind **Ordner im Repo** — die legst du nicht an, sie kommen mit dem Clone. Selbst erstellt werden müssen nur die gitignored Echt-Dateien (`.env`, `config/rclone.conf`, `config/restic-password`, `config/ssh-vps/`, `ansible/inventory.ini`, `ansible/host_vars/*.yml`) und die Host-Verzeichnisse aus der `.env`.

Clone-Ziel ist auf **beiden** Hosts `/srv/homelab`, weil Units und Cron-Beispiele diesen Pfad hardcodieren (`WorkingDirectory=/srv/homelab/backup`, `ExecStart=/srv/homelab/backup/scripts/libvirt-vm-backup.sh`, `WorkingDirectory=/srv/homelab/ansible`):

```bash
sudo mkdir -p /srv
sudo git clone https://github.com/lxndrJ/homelab /srv/homelab
sudo chown -R "$USER": /srv/homelab
```

Ein anderer Pfad geht ebenfalls — dann aber in **allen** Units und Cron-Einträgen ersetzen (die `sed`-Befehle stehen bei den jeweiligen Installations-Schritten unten):

```bash
sudo sed -i 's|/srv/homelab|/DEIN/PFAD/homelab|' /etc/systemd/system/homelab-*.service
```

| Host | braucht vom Repo | zusätzlich auf dem Host |
|---|---|---|
| **Backup-Host** (Docker-VM) | komplettes Repo: `backup/` (Compose, Skripte, Units, Monitoring) und `ansible/` (Config-Export) | Docker + Compose, `flock` (util-linux), node_exporter mit textfile-Collector, `rsync` (Ziel des VM-Push), Push-User `vmpush` + `rrsync`, Backup-HDD per Passthrough, echte `.env` + Secrets |
| **KVM-/libvirt-Host** | `backup/scripts/libvirt-vm-backup.sh` + `vm-push.sh`, `backup/systemd/homelab-vm-{dump,push}.*`, `backup/monitoring/qcow2-metrics.sh` | `virsh`/`qemu-img`, `rsync` + SSH-Key für den Push, LV `data_vg-backup_lv` → `/srv/vzdump` für `DUMP_DIR`, `/srv/vm-backups/libvirt-config` (auf `/`) für `CONF_DIR`, `IMAGES_DIR=/var/lib/libvirt/images` |
| **nextcloud-VM** | nichts | AIO-Borg-Backup schreibt auf die HDD; Uhrzeit so wählen, dass der Lauf **vor 02:00 fertig** ist |
| **Strato-VPS** | nichts (Pull-Modell!) | nur `authorized_keys` mit `restrict`/`from=` für den Backup-Host, siehe `ssh/README.md` — dort liegen **keine** Backup-Credentials |

**Topologie-Falle:** Die Backup-HDD hängt exklusiv per Passthrough in der VM `nextcloud` (Host-`sda` → dort `/mnt/hdd`), der KVM-Host `thebigbang` kann nicht direkt darauf schreiben. `DUMP_DIR` liegt deshalb auf einer **eigenen LV des KVM-Hosts** (`data_vg-backup_lv` → `/srv/vzdump`, nicht auf der Backup-HDD und nicht in `vm_pool` bei den live VM-Disks), `CONF_DIR` als normales Verzeichnis auf `/` und werden per **`vm-push.sh` (rsync/SSH)** auf den Backup-Host geschoben — **nicht per NFS**: `nextcloud` ist der internet-exponierte App-Host und soll keinen `rw`+`no_root_squash`-Zugriff auf den Hypervisor haben. Der Ansible-Export läuft auf dem Backup-Host und schreibt per `delegate_to: localhost` in `<VM_CONFIG_DIR>/ansible`, also **neben** das gepushte `libvirt-config/`. Beide landen in einem Verzeichnisbaum, den `backup.sh` als `/data/vm-config` sichert (getrennte Unterordner, kein Überschreiben; `rsync --delete` wirkt nur innerhalb der Push-Ziele, nie auf den Elternordner). Ist-Zustand, Platten und die Einrichtungsbefehle beider Hosts: Abschnitt „Topologie dieses Homelabs".

**Host-Verzeichnisse vor dem ersten `docker compose`-Aufruf anlegen bzw. mounten.** Fehlende Bind-Mount-Quellen legt Docker selbst an — leer und root-gehörig. Das sieht aus wie eine vorhandene Quelle und endet seit dem `<tag>-empty`-Guard als fehlgeschlagener Lauf (besser als still, aber vermeidbar):

```bash
# Staging/Restore (Pfade aus der .env, Beispiele = Defaults aus .env.example)
sudo mkdir -p /mnt/hdd/backup-repos/s3 /mnt/hdd/vps-staging /mnt/hdd/restore/tmp

# Quellen muessen MOUNTS sein, nicht nur existieren:
mountpoint /mnt/aio-backup /srv/immich /srv/vm-backups /srv/vzdump /opt/paperless /opt/n8n /opt/traefik
```

### Reihenfolge über die Hosts

Kurz: **Buckets → KVM-Host → Backup-Host.** Der KVM-Host kommt zuerst, weil er die VM-Exporte liefert (Configs + Dumps) und sie per `vm-push.sh` (rsync/SSH) auf den Backup-Host schiebt — der Push braucht den `vmpush`-User und das Zielverzeichnis dort, aber die Units/Timer lassen sich unabhängig davon installieren. Die Buckets kommen zuerst, weil Object Lock nur **bei der Erstellung** gesetzt werden kann und Objekte ohne `DefaultRetention` ungeschützt bleiben.

**Schritt 0 — Ist-Zustand aufnehmen (auf beiden Hosts).** Beantwortet die zwei Entscheidungen unten, bevor Pfade festgelegt werden:

```bash
cd /srv/homelab && git fetch origin    # Repo ggf. erst clonen, siehe oben
git show origin/main:backup/monitoring/host-inventory.sh > /tmp/host-inventory.sh
sh /tmp/host-inventory.sh | tee /tmp/inventar-$(hostname).txt
```

**Zwei Entscheidungen vor dem Anlegen der `.env`:**

1. **Wo hängt die Backup-HDD wirklich?** `.env.example` vermischt drei Wurzeln (`/srv/immich`, `/opt/paperless`, `/mnt/aio-backup/nextcloud-aio-borg`). Liegt die HDD z. B. unter `/mnt/hdd`, müssen `IMMICH_DATA`, `AIO_BORG_DIR`, `PAPERLESS_DATA`, `PAPERLESS_EXPORT_DIR`, `N8N_DATA`, `BAUKASTEN_QUEUE_DIR` und `TRAEFIK_CONFIG` auf die echten Pfade. Sonst legt Docker fehlende Bind-Mount-Quellen leer und root-gehörig an, und der Lauf endet mit `<tag>-empty`.
2. **Liegen Staging und Quellen auf demselben Dateisystem wie `mountpoint="/srv"`?** Davon hängt der Alert `BackupStagingOutgrowsDisk` ab. Liegt `S3_STAGING_DIR` auf einer anderen Platte, muss der `mountpoint` in `monitoring/prometheus-alerts.yml` angepasst werden; das `fs`-Label von `backup_staging_bytes{path,fs}` zeigt in Grafana, wo die Bereiche tatsächlich liegen.

**Schritt 1 — Hetzner-Bucket anlegen und härten** (von einem beliebigen Rechner mit `mc` oder AWS CLI, unabhängig von den Hosts): **ein** Bucket mit Object Lock **bei der Erstellung**, `DefaultRetention` COMPLIANCE/30 Tage, Lifecycle-Regel und Smoke-Test mit `--version-id` → Abschnitt „S3-Bucket härten". Die vier Ziele sind Präfixe darin (`restic/`, `nextcloud-aio-borg/`, `immich/`, `strato/`); ein zweites Bucket für den VPS ist möglich, trennt aber weder Härtung noch Rechte (Keys gelten projektweit) — Entscheidung und Grund im Abschnitt „VPS-Backup auf einen fremden VPS".  S3-Key/Secret für `config/rclone.conf` bereitlegen. Die Hetzner Console reicht dafür nicht. Danach die **S3-Namen** notieren (`rclone lsd <remote>:`) — bei Console-angelegten Buckets ist das die generierte Bucket-ID, nicht der vergebene Name (README „Fehlerbilder aus dem Log").

**Schritt 2 — KVM-/libvirt-Host.** Repo wie oben nach `/srv/homelab` clonen, dann:

```bash
# DUMP_DIR auf EIGENE LV, nicht auf die Backup-HDD: die haengt per Passthrough
# exklusiv in der Backup-VM, der KVM-Host kann nicht darauf schreiben.
sudo mkdir -p /srv/vm-backups/libvirt-config /srv/vzdump

# NFS-Exporte fuer die Backup-VM:
#   /srv/vm-backups  rw  (dorthin schreibt auch der Ansible-Export der Backup-VM
#                         per delegate_to: localhost, Unterordner ansible/)
#   /srv/vzdump      ro  (Backup-VM liest die Image-Dumps nur)
```

Danach `homelab-vm-dump.{service,timer}` installieren (Pfad-`sed` und `Environment="DOMAINS=…"` an die echten VM-Namen anpassen), den Job **einmal manuell starten** und prüfen, dass `/srv/vm-backups/libvirt-config/*.xml` samt `lvm/` entstehen und — bei `DUMP_IMAGES=yes` — `/srv/vzdump/*.qcow2` **ohne** `*.partial`- oder `scratch-*`-Reste. Zum Schluss den `qcow2-metrics`-Cron eintragen (alle 15 min).

**Schritt 3 — Backup-Host.** Repo nach `/srv/homelab` clonen, NFS-Mounts einhängen und in `/etc/fstab` absichern (sonst sind die Quellen nach einem Reboot leer), dann die acht Schritte im Abschnitt „Setup auf dem Backup-Host". Den **ersten Backup-Lauf manuell** in `tmux`/`screen` fahren, nicht per Timer: `TimeoutStartSec=7h` gilt auch für `systemctl start`, und der GDrive-Erstlauf kann wegen der Tagesquota mehrere Nächte brauchen.

**Strato-VPS:** dort ist nichts zu installieren (Pull-Modell). Nur `authorized_keys` mit `restrict`/`from=` für den Backup-Host einrichten (`ssh/README.md`); auf dem VPS liegen keine Backup-Credentials.

**nextcloud-VM:** ebenfalls nichts vom Repo — nur die AIO-Borg-Uhrzeit so setzen, dass der Lauf vor 02:00 fertig ist.

### Setup auf dem Backup-Host

```bash
cd /srv/homelab/backup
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

`init.sh` prüft nur die Remotes **aktiverter** Ziele, initialisiert das GDrive-restRepo und das lokale S3-restRepo. Alle **rclone**-Prüfungen laufen mit `RCLONE_PROBE_FLAGS` (kurzes Budget: 15 s Connect, 30 s pro Anfrage, 1 Retry) — die langen Wartezeiten von `RCLONE_NET_FLAGS` sind für die Copys gedacht und würden einen Netzhäng sonst 15 min pro Prüfung anzeigen lassen. Die **restic**-Prüfung des GDrive-Repos ist davon unabhängig begrenzt (`cat config` unter `harte_grenze 300`), weil restic sein eigenes rclone startet: Abschnitt „restic bringt sein eigenes rclone mit". Der erste Backup-Lauf kopiert das lokale S3-Repo anschließend nach Hetzner S3.

**Reihenfolge einhalten** — die Buckets müssen *vor* dem ersten Upload existieren und gehärtet sein, sonst landen Objekte ohne Object Lock/Default-Retention im Bucket und sind danach nicht mehr geschützt:

1. Repo clonen (`/srv/homelab`), `.env` aus `.env.example` anlegen und Pfade/Ziel-Schalter setzen, `config/restic-password` + `config/rclone.conf` erzeugen (`chmod 600`).
2. Host-Verzeichnisse anlegen (siehe oben): auf dem KVM-Host `/srv/vzdump` (LV `backup_lv`) und `/srv/vm-backups/libvirt-config`, auf `nextcloud` das Push-Ziel `/mnt/hdd/vm-incoming` (Verzeichnis auf der Backup-HDD). Dann den Push-Zugang bauen (`vmpush` + `rrsync` auf `nextcloud`, Push-Key auf `thebigbang`).
3. **Beide S3-Buckets anlegen und härten**: Object Lock bei der Erstellung, `DefaultRetention` COMPLIANCE 30 Tage, Lifecycle-Regel, Smoke-Test mit `--version-id` → Abschnitt „S3-Bucket härten". Geht nur per `mc` oder AWS CLI, **nicht** über die Hetzner Console.
4. App-seitige Backups einrichten: Immich Database Dump Settings (02:00, keep 30), Paperless-`document_exporter` per Host-Cron (01:00), AIO-Borg-Uhrzeit (fertig vor 02:00).
5. `docker compose build` und `docker compose run --rm backup /scripts/init.sh` (Remotes + Repos).
6. Units/Timer installieren und enablen (Abschnitt „Automatisierung"), Crons für `qcow2-metrics.sh` (KVM-Host) und `staging-metrics.sh` (Backup-Host) eintragen, Alert-Regeln in Prometheus einbinden.
7. **Ersten Lauf manuell fahren**, nicht per Timer: `docker compose run --rm backup /scripts/backup.sh` in `tmux`/`screen`. Grund: der GDrive-Erstlauf kann wegen der Tagesquota mehrere Nächte brauchen, und `TimeoutStartSec=7h` gilt auch für `systemctl start` → Abschnitt „GDrive-Tagesquota".
8. Kontrolle: `sh /srv/homelab/backup/monitoring/host-inventory.sh` auf beiden Hosts, danach `restore-check.sh` einmal manuell (Abschnitt „Restore-Test") und `systemctl list-timers 'homelab-*'` gegen die Timeline-Tabelle prüfen.

**Sicherheit:** `.env`, `config/rclone.conf` (inklusive der crypt-Passwörter) und `config/restic-password` sind via `.gitignore` geschützt und dürfen **niemals committed** werden. Ohne restic-Passwort und crypt-Passwörter ist ein Restore unmöglich — alles im Passwort-Manager ablegen und getrennt vom Repo aufbewahren.

> **`rclone.conf` enthält Secrets im Klartext** — das ist rclones Standardformat, keine Fehlkonfiguration:
> `secret_access_key` und der GDrive-`token` stehen unverschlüsselt in der Datei. Nur `password`-artige Felder
> speichert rclone „obscured", und das ist nach rclone-eigener Aussage bloß Verschleierung gegen flüchtiges
> Mitlesen (`rclone obscure` ist umkehrbar). Absicherung ist hier also das Dateirecht (`chmod 600`, Repo gehört
> root) plus Git-Ignore und die Laufzeit-Kopie in `/dev/shm` (tmpfs, verschwindet mit dem Container).
>
> Wer die Datei auf einem Host ablegen muss, der nicht vertraut ist, kann sie **ganzzahlig** verschlüsseln
> (Config-Passwort via `rclone config`, dann `RCLONE_CONFIG_PASS` oder `--password-command`). Das bringt im
> Container aber nur etwas, wenn das Passwort **nicht** wieder auf derselben Disk steht: in `docker-compose.yml`
> unter `environment:` oder in der `.env` wäre es über `docker inspect` bzw. die Datei ebenso lesbar wie der
> Klartext. Bewusst nicht verbaut; den Token-Refresh schreibt rclone in beiden Fällen nur in die Kopie.

#### Remotes in `config/rclone.conf` anlegen

Vorlage: `config/rclone.conf.example`. Drei Sektionen sind nötig — die `.env` nennt die Remotes nur beim **Namen** (`RCLONE_REMOTE`, `S3_RCLONE_REMOTE`, `IMMICH_S3_CRYPT_REMOTE`), die Zugangsdaten stehen ausschließlich in dieser Datei.

**`gdrive`** — OAuth-Token. Auf einem Rechner mit Browser `rclone authorize "drive" "<client_id>" "<client_secret>"` (eigener Client, sonst teilt man sich das Request-Kontingent mit allen rclone-Nutzern → Abschnitt „GDrive-Tagesquota") und die ausgegebene JSON-Zeile als `token` eintragen. `scope = drive.file` belassen: der Token darf nur von rclone angelegte Dateien sehen.

**`hetzner`** — statischer S3-Key aus der Console (`provider = Hetzner`, `endpoint` auf die Region des Buckets). **Kein** Bucket-Pfad in dieser Sektion: die Pfade kommen aus `.env` (`S3_RCLONE_PATH`, `AIO_BORG_S3_PATH`, `VPS_S3_PATH`) — Präfixe nicht von Hand im Bucket anlegen („Fehlerbilder aus dem Log").

**`immich-crypt`** — `crypt` über dem Immich-Präfix **desselben** Buckets. Sie ist der einzige Weg, die Immich-Fotos aus S3 zurückzuholen — die übrigen Präfixe des Buckets sind restic- bzw. Borg-Repos, deren Inhalt schon durch das Repo selbst verschlüsselt ist:

```bash
cd /srv/homelab/backup
# Zwei Passphrasen: Passwort +Salt. Sie entstehen und leben nur in dieser Shell.
PW=$(openssl rand -base64 24); SALT=$(openssl rand -base64 24)
# Obscuren Wert im Container erzeugen (rclone 1.76.1 im Image, auf dem Host braucht es keinen)
O1=$(docker compose run --rm --entrypoint rclone backup obscure "$PW")
O2=$(docker compose run --rm --entrypoint rclone backup obscure "$SALT")
# B = S3-Name des Buckets, nicht der Console-Name ('rclone lsd hetzner:')
B=a1b2c3d4e5f6a7b8
cat >> config/rclone.conf <<EOF

[immich-crypt]
type = crypt
remote = hetzner:$B/immich
password = $O1
password2 = $O2
EOF
chmod 600 config/rclone.conf
printf 'immich-crypt PW=%s\nimmich-crypt SALT=%s\n' "$PW" "$SALT"
```

Die letzte Zeile schreibt die beiden Klartext-Passphrasen auf die Konsole, damit sie in den **Passwort-Manager** wandern — ohne sie ist der Immich-Bestand aus S3 nicht wiederherzustellen (`restore-check.sh` meldet `immich-crypt-readback`, wenn sie nicht mehr passen). In der `rclone.conf` stehen nur die obscured-Werte; `$PW`/`$SALT` bleiben in dieser Shell. Die Befehle stehen auf dem Host in der History (nicht im Container) — bei Bash mit vorangestelltem Leerzeichen ausführen oder die Sätze danach per `history -d` entfernen.

- `remote` braucht den **S3-Namen** des Buckets (`rclone lsd hetzner:`) und das Präfix `immich/` — Präfix nicht von Hand anlegen; `IMMICH_S3_CRYPT_REMOTE` in der `.env` muss dem Sektionsnamen entsprechen (Default `immich-crypt`).
- **Keine Defaults ändern:** `filename_encryption = standard` und `directory_encryption = true` sind rclones Vorgaben und stehen deshalb nicht in der Datei. Nach dem ersten Upload **niemals** umstellen — die vorhandenen Objekt- und Verzeichnisnamen sind dann nicht mehr zu rekonstruieren, der Immich-Bestand ist verloren.
- `rclone config` **im Container** funktioniert zum Anlegen nicht: die kopierte Config in `/dev/shm` (siehe „Fehlerbilder aus dem Log") verschwindet mit dem Container, das Ergebnis wäre weg.
- Gegenprobe, bevor Daten fließen: `docker compose run --rm backup -c '. /scripts/lib.sh && rclone lsf immich-crypt:'` muss fehlerfrei leer enden (kein `AccessDenied`, kein `is a file not a directory` — das Präfix legt rclone selbst an).
- Und der Nachweis, dass die Object-Lock-Header **durch die crypt-Remote hindurch** ankommen: der Test setzt 45 Tage —
  liegt im Bucket später ein Objekt mit 45 Tagen Sperre, hat das per-Objekt-Flag gewonnen (die Bucket-Default sind 30
  Tage). rclone wendet `--s3-*` auf **Typ**-Ebene an, trifft also auch den unter `crypt` liegenden S3-Fs; die
  per-Remote-Variante (`RCLONE_CONFIG_immichcrypt_S3_*`) greift bei einem Wrapper nicht — rclone-Doku: „you can only
  set the options of the immediate backend".

```bash
cd /srv/homelab/backup
B=a1b2c3d4e5f6a7b8; EP=https://fsn1.your-objectstorage.com   # B: rclone lsd hetzner:
# 1) winziges Testobjekt durch die crypt-Remote (45d = absichtlich mehr als die Bucket-Default von 30d)
docker compose run --rm backup -c '. /scripts/lib.sh && printf selftest > /tmp/t.txt && \
  rclone copy /tmp/t.txt immich-crypt:selftest/ \
  --s3-object-lock-mode COMPLIANCE --s3-object-lock-retain-until-date 45d $RCLONE_NET_FLAGS'
# 2) rohen Schluessel im Bucket suchen (im Bucket steht der verschluesselte Name, nicht "selftest/")
KEY=$(AWS_PAGER="" aws s3api list-objects-v2 --bucket "$B" --prefix immich/ \
      --endpoint-url "$EP" --query 'sort_by(Contents, &LastModified)[-1].Key' --output text)
# 3) Header gegenlesen: mode=COMPLIANCE, until in ~45 Tagen
AWS_PAGER="" aws s3api head-object --bucket "$B" --key "$KEY" --endpoint-url "$EP" \
  --query '{mode: "x-amz-object-lock-mode", until: "x-amz-object-lock-retain-until-date"}'
```

Der erste Befehl sourct `lib.sh` (damit gelten `RCLONE_CONFIG`-Kopie und die Flags wie im echten Lauf) und setzt die
Retention bewusst auf 45 Tage statt der 30 aus `S3_LOCK_FLAGS` — nur so ist das Ergebnis von der Bucket-Default zu
unterscheiden. Das Selbsttest-Objekt bleibt 45 Tage liegen — COMPLIANCE lässt kein Löschen zu, ein Delete-Marker macht
es nur unsichtbar, die Bytes bleiben (Delete-Marker-Falle). Ein paar Bytes, die man stehen lässt.

### S3-Bucket härten (einmalig): Object Lock, Default-Retention, Lifecycle

Object Lock muss **bei der Bucket-Erstellung** aktiviert werden (nachträglich nicht möglich); Versioning ist dann automatisch aktiv und nicht mehr deaktivierbar. Einmalig mit dem Admin-Zugang ausführen (`ENDPOINT`/Region/`BUCKET` an die eigene Location anpassen: `fsn1`, `nbg1`, `hel1`):

> **Die Hetzner Console reicht dafür nicht.** Beim Anlegen eines Buckets sind dort nur **Location**, **Name/URL** und **Visibility** wählbar — es gibt keinen Object-Lock-Schalter. Da Object Lock nicht nachträglich aktivierbar ist, müsste ein in der Console angelegter Bucket wieder gelöscht und per CLI neu angelegt werden. Auch Default-Retention, Lifecycle und Bucket-Policy sind nur über die S3-API setzbar (Hetzner: „For essential tasks, such as creating a Bucket, you can use the Hetzner Console. For all other features … you need to use our S3-compatible API"). Die Console bleibt nützlich für S3-Credentials, Projekt-/Rechnungs-Themen und zum Ansehen des Buckets — wobei sie einen per Bucket-Policy eingeschränkten Bucket ggf. nicht mehr listen kann.
>
> **Zwei Wege, beide von Hetzner dokumentiert:** MinIO Client (`mc`, ein statisches Binary, von Hetzner als Erstes genannt) oder AWS CLI v2. `mc` vermeidet die AWS-CLI-Stolperfalle mit `addressing_style` in `~/.aws/config`.

```bash
cd /srv/homelab/backup
ENDPOINT=https://fsn1.your-objectstorage.com
BUCKET=homelab-backups

# 1. Bucket MIT Object Lock anlegen
aws s3api create-bucket --bucket "$BUCKET" --region fsn1 \
  --object-lock-enabled-for-bucket --endpoint-url "$ENDPOINT"
#    Schlägt das fehl: in ~/.aws/config ggf. "addressing_style = virtual" auskommentieren.

# 2. Default-Retention setzen (COMPLIANCE, 30 Tage = S3_OBJECT_LOCK_DAYS)
aws s3api put-object-lock-configuration --bucket "$BUCKET" --endpoint-url "$ENDPOINT" \
  --object-lock-configuration '{"ObjectLockEnabled":"Enabled","Rule":{"DefaultRetention":{"Mode":"COMPLIANCE","Days":30}}}'

# 3. Gegenprüfen (ObjectLockEnabled + COMPLIANCE/30, Versioning: Enabled)
#    Dabei den S3-Namen notieren, der hier wirklich durchgeht: bei Console-angelegten
#    Buckets ist das die generierte Bucket-ID, nicht der vergebene Name. Er gehört in
#    .env (S3_RCLONE_PATH, AIO_BORG_S3_PATH, VPS_S3_PATH) und in [immich-crypt].
aws s3api get-object-lock-configuration --bucket "$BUCKET" --endpoint-url "$ENDPOINT"
aws s3api get-bucket-versioning --bucket "$BUCKET" --endpoint-url "$ENDPOINT"

# 4. Lifecycle-Regel setzen und gegenprüfen
aws s3api put-bucket-lifecycle-configuration --bucket "$BUCKET" --endpoint-url "$ENDPOINT" \
  --lifecycle-configuration file://monitoring/s3-lifecycle.json
aws s3api get-bucket-lifecycle-configuration --bucket "$BUCKET" --endpoint-url "$ENDPOINT"

# 5. Smoke-Test: Objekt hochladen und belegen, dass die Sperre wirklich greift
#    (Praefix _smoke/ statt des echten Datenlayouts restic/, immich/,
#    nextcloud-aio-borg/ - der Bucket-Name steht bereits in $BUCKET)
printf 'object-lock smoke test %s\n' "$(date -u +%FT%TZ)" > /tmp/smoke.txt
rclone copyto /tmp/smoke.txt "hetzner:$BUCKET/_smoke/smoke.txt" \
  --s3-object-lock-mode COMPLIANCE --s3-object-lock-retain-until-date 30d
aws s3api get-object-retention --bucket "$BUCKET" --endpoint-url "$ENDPOINT" \
  --key _smoke/smoke.txt          # erwartet: COMPLIANCE + Datum
VID=$(aws s3api list-object-versions --bucket "$BUCKET" --endpoint-url "$ENDPOINT" \
  --prefix _smoke/smoke.txt --query 'Versions[0].VersionId' --output text)
aws s3api delete-object --bucket "$BUCKET" --endpoint-url "$ENDPOINT" \
  --key _smoke/smoke.txt --version-id "$VID"   # erwartet: AccessDenied
```

**Mit dem MinIO Client (`mc`) — per Docker, ohne Installation auf dem Host.** Hetzner dokumentiert `mc` als ersten Weg; das Image `minio/mc` reicht völlig und muss nicht ins System:

```bash
docker pull minio/mc
docker run --rm minio/mc --help          # Funktioniert? Dann weiter.

# Credentials einmalig als Alias ablegen - in ein Config-Volume, sonst ist der
# Alias nach jedem --rm wieder weg:
mkdir -p ~/mc-config
docker run --rm -v ~/mc-config:/root/.mc -it minio/mc \
  alias set hetzner "$ENDPOINT" <ACCESS_KEY> <SECRET_KEY>
docker run --rm -v ~/mc-config:/root/.mc minio/mc alias ls   # Kontrolle

# 1. Bucket MIT Object Lock anlegen (Versioning ist danach automatisch an)
docker run --rm -v ~/mc-config:/root/.mc minio/mc \
  mb hetzner/"$BUCKET" --with-lock --region fsn1

# 2. Default-Retention COMPLIANCE, 30 Tage
docker run --rm -v ~/mc-config:/root/.mc minio/mc \
  retention set COMPLIANCE "30d" --default hetzner/"$BUCKET"

# 3. Gegenprüfen (Object-Lock-Status, Default-Retention)
docker run --rm -v ~/mc-config:/root/.mc minio/mc stat hetzner/"$BUCKET"
docker run --rm -v ~/mc-config:/root/.mc minio/mc retention info --json --default hetzner/"$BUCKET"

# 4. Lifecycle: dieselbe JSON-Datei wie beim AWS-Weg (Import liest stdin,
#    deshalb das Repo-Verzeichnis in den Container mounten und -i mitgeben)
docker run --rm -i -v ~/mc-config:/root/.mc -v "$PWD:/work:ro" minio/mc \
  ilm rule import hetzner/"$BUCKET" < /work/monitoring/s3-lifecycle.json
docker run --rm -v ~/mc-config:/root/.mc minio/mc ilm rule ls hetzner/"$BUCKET"

# 5. Smoke-Test: Object Lock wirkt wirklich (Bucket-Default greift beim Upload)
printf 'object-lock smoke test %s\n' "$(date -u +%FT%TZ)" > /tmp/smoke.txt
docker run --rm -v ~/mc-config:/root/.mc -v /tmp:/tmp:ro minio/mc \
  cp /tmp/smoke.txt hetzner/"$BUCKET"/_smoke/smoke.txt
docker run --rm -v ~/mc-config:/root/.mc minio/mc \
  retention info hetzner/"$BUCKET"/_smoke/smoke.txt          # erwartet: COMPLIANCE + Datum
# Gegenprobe: endgueltiges Loeschen MUSS scheitern (mit Versions-ID!)
docker run --rm -v ~/mc-config:/root/.mc minio/mc \
  rm --versions --force hetzner/"$BUCKET"/_smoke/smoke.txt   # erwartet: Fehler
# Ohne --versions wuerde nur ein Delete-Marker gesetzt und mc meldet Erfolg -
# das beweist nichts (Delete-Marker-Falle).
```

Statt Alias-Volume gehen einzelne Befehle auch über die Umgebungsvariable `MC_HOST_<alias>` (`https://<ACCESS_KEY>:<SECRET_KEY>@<host>`):

```bash
export MC_HOST_hetzner="https://<ACCESS_KEY>:<SECRET_KEY>@fsn1.your-objectstorage.com"
docker run --rm -e MC_HOST_hetzner minio/mc ls hetzner
```

**Beide Wege haben dasselbe Sicherheits-Problem:** Secret-Key in der Shell-History bzw. in der Prozessliste (`docker inspect`, `ps`). Deshalb einmalig ausführen, danach `history -d` bzw. `unset MC_HOST_hetzner`, und die Keys gehören ohnehin nur aus dem Admin-Konto (nicht aus der laufenden `.env`).

Der Smoke-Test gilt für beide Tools (Object Lock wirkt bucket-weit, nicht pro Client); die Retention eines Objekts zeigt `mc retention info hetzner/"$BUCKET"/_smoke/smoke.txt`.

**Vorsicht bei `mc ilm rule add`:** Die Kurzform `--expire-days N` löscht **aktuelle** Objekte nach N Tagen — für ein Backup fatal. Für diesen Stack nur die JSON-Datei importieren, sie enthält ausschließlich `NoncurrentVersionExpiration`, `AbortIncompleteMultipartUpload` und `ExpiredObjectDeleteMarker`. Wer die Regeln einzeln setzen will: `mc ilm rule add --noncurrent-expire-days 35 hetzner/"$BUCKET"` und `mc ilm rule add --expire-delete-marker hetzner/"$BUCKET"` — `AbortIncompleteMultipartUpload` deckt die Kurzform nicht ab, dafür beim JSON-Import bleiben.

Gilt genauso für das VPS-Präfix `strato/`: Lock, Default-Retention und Lifecycle sind **Bucket**-Eigenschaften — bei einem Bucket für alle vier Präfixe ist das bereits erledigt, ein zweites Bucket bräuchte dieselben drei Schritte erneut. Der VPS-Anteil ist der einzige, bei dem `NoncurrentVersionExpiration` regelmäßig greift (Stack-Dateien werden täglich überschrieben).

**Warum die Default-Retention entscheidend ist:** Die Skripte setzen die Object-Lock-Header pro Objekt (`S3_LOCK_FLAGS` in `scripts/lib.sh`). Ohne Bucket-Default-Retention ist jedes Objekt **ungeschützt**, das ohne diese Header hochgeladen wurde — ein manuelles `rclone copy`, ein Upload mit einem anderen Tool oder eine künftige Skriptänderung. Die Default-Retention ist das eigentliche Sicherheitsnetz; Schritt 3 gehört zur Abnahme, nicht zu den Optionen.

**Der Löschtest muss mit Version-ID laufen:** Ein `DELETE` *ohne* Version-ID erzeugt bei Hetzner auch im COMPLIANCE-Modus nur einen Delete-Marker und meldet Erfolg (Hetzner-FAQ, Scenario 4). Wer das für den Löschtest nimmt, bekommt ein grünes Ergebnis und hat nichts bewiesen — und hinterlässt einen Marker auf dem Backup-Pfad. Das Testobjekt bleibt 30 Tage gesperrt im Bucket (vernachlässigbare Größe).

**Was die Lifecycle-Regel bewirkt — und was nicht:**

| Regel (`monitoring/s3-lifecycle.json`) | Wirkung |
|---|---|
| `NoncurrentVersionExpiration.NoncurrentDays: 35` | Ersetzte Objektversionen werden 35 Tage nach dem Überschreiben gelöscht; die 30-Tage-COMPLIANCE-Sperre ist dann abgelaufen, die dokumentierte 30-Tage-Historie der Immich-Kopie bleibt erhalten. Hetzner unterstützt bei diesem Typ ausschließlich `NoncurrentDays`. **Greift nur bei überschriebenen Keys:** im VPS-Bucket täglich (`umami-postgres.sql`, `compose.yml`, `.env`), bei der Immich-Kopie gelegentlich, im restic/Borg-Bereich praktisch nie (write-once). |
| `AbortIncompleteMultipartUpload.DaysAfterInitiation: 7` | Liegen gebliebene Teile abgebrochener Nachtläufe (Timeout, Absturz, Bandbreite) werden entfernt — der Punkt, der regelmäßig am meisten Platz spart. |
| `Expiration.ExpiredObjectDeleteMarker: true` | Verwaiste Delete-Marker aufräumen (siehe Delete-Marker-Falle im Architektur-Abschnitt). |

**Gegen das Wachstum des Buckets hilft Lifecycle kaum:** restic-Packdateien und Borg-Segmente werden nie überschrieben, bleiben also dauerhaft *current* und werden von `NoncurrentVersionExpiration` nie erfasst. Der Bucket wächst append-only weiter, und das 1-TB-Inklusivkontingent gilt für **alle** Buckets des Hetzner-Accounts gemeinsam. Regelmäßig manuell prüfen (dafür gibt es keine API-Metrik):

```bash
# Bucket gesamt und pro Praefix (ein Bucket, vier Praefixe). B ist der
# S3-Name, nicht der Console-Name: 'rclone lsd hetzner:' zeigt ihn.
B=a1b2c3d4e5f6a7b8
rclone size "hetzner:$B"
for p in restic nextcloud-aio-borg immich strato; do
  printf '%-22s ' "$p"
  rclone size --json "hetzner:$B/$p" | sed -n 's/.*"bytes"[^0-9]*\([0-9][0-9]*\).*/\1/p'
done
```

`rclone size` auf dem Bucket allein reicht nicht als Kontrolle: das VPS-Präfix wird täglich überschrieben und wächst damit am schnellsten — in der Gesamtzahl verschwindet sein Anteil (Spaltenweise nach Präfix trennt außerdem bei einem zweiten Bucket).

**Zugriffsrechte bei Hetzner:** Standardmäßig gilt jedes S3-Key-Paar für **alle** Buckets desselben Projekts — mit Lese- *und* Schreibrechten (Hetzner-Doku). „Der Backup-Key darf nur upload/read" ist also kein Zustand, der von selbst entsteht, sondern muss gebaut und getestet werden:

- **Separate Projekte** (einfachster Weg): Backup-Buckets in ein eigenes Hetzner-Projekt legen, der Backup-Host bekommt nur dessen Key; das Admin-Konto (Console, domain-unabhängige 2FA) bleibt getrennt. Für Bucket Policies muss mindestens ein Key-Paar im Projekt der Buckets existieren.
- **Bucket Policy** (Least Privilege innerhalb eines Projekts): Hetzner unterstützt S3-Bucket-Policies mit Key-Allowlists; das Element `NotAction` wird akzeptiert, wirkt aber nicht. Beispiel — dem Backup-Key Löschen und Bucket-Verwaltung verbieten:

```bash
aws s3api put-bucket-policy --bucket "$BUCKET" --endpoint-url "$ENDPOINT" --policy '{
  "Version": "2012-10-17",
  "Statement": [{
    "Sid": "DenyDeleteAndBucketAdminForBackupKey",
    "Effect": "Deny",
    "Action": ["s3:DeleteObject", "s3:DeleteObjectVersion", "s3:PutObjectRetention",
               "s3:PutBucketPolicy", "s3:DeleteBucketPolicy",
               "s3:PutLifecycleConfiguration", "s3:PutObjectLockConfiguration"],
    "Principal": {"AWS": "arn:aws:iam:::user/p<PROJEKT_ID>:<ACCESS_KEY_BACKUP_HOST>"},
    "Resource": ["arn:aws:s3:::'"$BUCKET"'", "arn:aws:s3:::'"$BUCKET"'/*"]
  }]
}'
aws s3api get-bucket-policy --bucket "$BUCKET" --endpoint-url "$ENDPOINT"
```

Danach **zwingend testen**: Läuft `backup.sh` noch (Upload erlaubt)? Liefert `aws s3api delete-object` mit dem Backup-Key `AccessDenied`? Nicht jeder Action-Name ist bei Hetzner dokumentiert, und die Hetzner-Doku weist darauf hin, dass die Console einen per Policy eingeschränkten Bucket nicht mehr listen/anzeigen kann.

Unabhängig davon bleibt Object Lock COMPLIANCE die einzige **garantierte** Löschsperre (siehe Delete-Marker-Falle oben) — Policies sind eine zusätzliche Schicht, kein Ersatz.

**App-seitige DB-Backups** (der Stack selbst macht keine docker-exec-Dumps mehr, der Container braucht kein docker.sock):

- **Immich:** Verwaltung → Einstellungen → **Database Dump Settings**: täglich 02:00, **keep 30**. Die Dumps liegen in `UPLOAD_LOCATION/backups` und werden mit den Fotos gesichert; `backup.sh` prüft ihre Frische (48 h).
- **Paperless:** Host-Cron täglich um **01:00** (nicht 02:30 — der Export großer Bestände läuft länger als die halbe Stunde bis zum Backup, und `backup.sh` würde einen halben Export sichern, während der Frische-Check grün bleibt):

```bash
# /etc/cron.d/paperless-export
0 1 * * * root docker exec <paperless-webserver> document_exporter -d -f /export >> /var/log/paperless-export.log 2>&1
```

Der Export-Ordner im Container wird per Volume auf `PAPERLESS_EXPORT_DIR` des Hosts gelegt; er enthält Dokumente, Thumbnails, Metadaten **und Datenbankinhalte** (API-Tokens ausgenommen, nach Import neu erzeugen).

## Betrieb

```bash
cd /srv/homelab/backup

# Backup ausführen (alle aktivierten Ziele)
docker compose run --rm backup /scripts/backup.sh

# Snapshots anzeigen
docker compose run --rm backup /scripts/list.sh gdrive
docker compose run --rm backup /scripts/list.sh s3

# Repos prüfen (Integrität) bzw. alte GDrive-Snapshots aufräumen - getrennte Läufe
docker compose run --rm backup /scripts/check.sh
docker compose run --rm backup /scripts/prune.sh

# Restore-/Offsite-Nachweis (monatlich; echter Restore + Stichproben aus S3)
docker compose run --rm backup /scripts/restore-check.sh
```

`prune.sh` räumt **nur das GDrive-Repo** auf (bei `BACKUP_TARGET_GDRIVE=no` wird es still übersprungen). Auf den Object-Lock-Buckets wird nicht gepruned oder gelöscht; dort gilt die serverseitige Retention.

### Host-Inventar / Pfad-Abgleich

`monitoring/host-inventory.sh` ist ein Read-only-Audit für Setup, Umzug und Fehlersuche. Es vergleicht die Pfade aus der echten `.env` mit dem, was auf dem Host tatsächlich existiert, und prüft: **Zeit/Zeitzone/NTP** (die `OnCalendar=`-Zeiten der Kette gelten in der System-Zeitzone — beide Hosts müssen gleich stehen, sonst verschiebt sich die Reihenfolge unbemerkt) plus die nächsten Timer-Läufe in UTC, Dateisysteme/Mounts, Werkzeuge (`flock`, `du`, `findmnt`, `timeout`, `mc`/`aws`, `docker`), installierte Units mit `WorkingDirectory`/`TimeoutStartSec`/`--name`/`ExecStopPost`, **Abgleich jeder installierten Unit/jedes Timers gegen den Repo-Stand** (byte-identisch nach Repo-Pfad-Substitution? → `OK`/`ABWEICHEND`/`nicht installiert`, plus `git`-Warnung, wenn `origin/main` voraus ist) und die **Drop-ins mit ihren überschriebenen Variablennamen** (ein `Environment=DUMP_IMAGES=yes` im Drop-in gewinnt gegen die Unit und hebt sie still aus), Timer-Zeiten und fehlgeschlagene Units, Inhalt des textfile-Collectors, Cron-Einträge mit Backup-Bezug, Waisen-Container (`homelab-*`) sowie die Strukturannahmen der Skripte — Borg-Layout (`config` + `data/`), Immich-Dumps in `backups/`, `ansible/` und `libvirt-config/` unter `VM_CONFIG_DIR`, keine `scratch-*`/`*.partial`-Reste im Dump-Verzeichnis, initialisiertes Staging-Repo, `RESTORE_TMP_DIR`, sowie LVM (`vgs`/`lvs` inkl. ungemounteter LVs).

```bash
# Auf dem Docker-/Backup-Host UND auf dem KVM-Host ausführen:
cd /srv/homelab && git fetch origin
git show origin/main:backup/monitoring/host-inventory.sh > /tmp/host-inventory.sh
sh /tmp/host-inventory.sh | tee /tmp/inventar-$(hostname).txt
# Repo liegt woanders:  REPO=/pfad/zum/homelab sh /tmp/host-inventory.sh
```

Das Skript gibt **keine Secret-Werte** aus: die `.env` wird nur für eine Whitelist von Pfad-/Schalter-Variablen ausgewertet (Keys, Token, Passwörter werden nicht berührt), von `rclone.conf`/`restic-password`/SSH-Keys/`inventory.ini` werden nur Existenz und Rechte angezeigt. Unit-Dateien werden mit dem Repo verglichen und Drop-ins nach Variablennamen durchsucht — ausgegeben wird davon aber nur der Befund (`OK`/`ABWEICHEND`/Variablenliste), nie der Dateiinhalt. Hostnamen und interne IPs tauchen in den Abschnitten Mounts, `lsblk`, `virsh` und Cron auf — vor dem Weitergeben ggf. schwärzen. Für Sandbox-Tests ohne root akzeptiert das Skript `SYSTEMD_DIR=` und `TEXTFILE_DIR=` (read-only, Defaults unverändert).



### Fehlerverhalten eines Laufs

Einzelne Ziele sind voneinander entkoppelt: Schlägt ein Ziel fehl (z. B. GDrive-Token abgelaufen, eine kritische Quelle fehlt, der S3-Copy bricht ab, das AIO-Borg-Repo fehlt oder ist gelockt, der Immich-DB-Dump-Job oder der Paperless-Export-Cron ist still ausgefallen und die Frische-Checks schlagen an), **werden die übrigen Ziele trotzdem gesichert**. Der Lauf endet danach mit Exit 1 und loggt `backup finished WITH FAILURES: <ziele>`. Konsequenz: `homelab-backup.service` gilt als fehlgeschlagen, die Frische-Metrik wird nicht geschrieben und `BackupTooOld` meldet sich — aber das S3-Offsite-Backup fällt nicht wegen eines GDrive-Problems aus.

**Deaktivierte Ziele** (`BACKUP_TARGET_*`-Schalter auf `no`) sind kein Fehler: Sie werden still übersprungen und tauchen auch nicht in `WITH FAILURES` auf.

Nur Vorbedingungen, ohne die gar nichts geht, brechen sofort ab (`die`): fehlendes restic-Passwort, fehlende `rclone.conf`, kein aktiviertes Ziel, nicht initialisiertes lokales S3-Repo. Alles andere läuft über `note_failure`:

| Name in `WITH FAILURES` | Auslöser |
|---|---|
| `<tag>` | kritische Quelle fehlt |
| `<tag>-empty` | kritische Quelle ist ein **leeres** Verzeichnis (fast immer ein ausgehängter Mount) — optionale Quellen dürfen leer sein und werden still übersprungen |
| `<tag>-s3`, `<tag>-gdrive` | restic-Lauf dieser Quelle auf dem jeweiligen Repo fehlgeschlagen |
| `immich`, `immich-gdrive`, `immich-s3-copy` | Immich-Quelle fehlt/leer, restic-Lauf nach GDrive bzw. `rclone copy` der crypt-Kopie fehlgeschlagen |
| `immich-db-dump`, `paperless-export` | App-eigener Dump/Export fehlt oder ist älter als 48 h |
| `aio-borg`, `aio-borg-empty`, `aio-borg-lockfile`, `aio-borg-stale`, `aio-borg-copy-s3`, `aio-borg-copy-gdrive` | Borg-Repo fehlt, Mount ist leer, AIO-Backup läuft noch, **Borg-Repo ist älter als 2 Tage (AIO-Backup läuft nicht mehr!)**, Kopie auf eines der Ziele fehlgeschlagen |
| `vm-dump-laeuft` | in `/data/vms` wird noch geschrieben (vm-dump-Job nicht fertig) → Tag `vms` übersprungen statt angerissene qcow2 sichern |
| `vm-push-stale` | In `VM_CONFIG_DIR` ist keine Datei jünger als `VM_PUSH_STALE_DAYS` (Default 2) — der Push vom KVM-Host läuft nicht. Ohne die Prüfung würde `backup.sh` still den Vortagsstand sichern, weil `vm-config` ein optionales Tag ist |
| `s3-copy` | `rclone copy` des lokalen S3-Repos ins Bucket fehlgeschlagen |

`restore-check.sh` nutzt dieselbe Mechanik mit eigenen Namen (`restore-gdrive`, `restore-gdrive-empty`, `offsite-*`, `s3-byte-check`, `s3-sample-nodata`, `borg-config-s3`, `borg-config-gdrive`, `immich-crypt-listing`, `immich-crypt-readback`, `aio-borg`, `aio-borg-empty`); Bedeutung je Name steht in der Störungs-Tabelle im Monitoring-Abschnitt.

### Fehlerbilder aus dem Log

Die Meldungen des ersten realen Laufs (02.01.2027) und seiner Diagnose-Befehle — jede ist eindeutig genug, um ohne Umweg zur Ursache zu führen:

| Meldung | Ursache | Fix |
|---|---|---|
| `Fatal error: unknown flag: --exclude-file` | Bei **rclone** heisst das Flag `--exclude-from`; `--exclude-file` ist das **restic**-Flag. Dieselbe Datei (`config/excludes/immich.txt`) wird von beiden Engines gelesen — die Flag-Namen sind nicht austauschbar | Code-Fix in `backup.sh` (Exclude-Datei bleibt, wie sie ist) |
| `Failed to create file system for "hetzner:homelab-backups/restic": is a file not a directory` | Am **Zielpfad** liegt ein gleichnamiges Objekt statt eines Präfix — fast immer ein „Ordner", der je nach Tool **ohne** schliessenden `/` als 0-Byte-Objekt angelegt wurde. Jeder Copy auf dieses Ziel bricht ab, die übrigen Ziele laufen weiter | siehe unten: „Zielpfad ist ein Objekt (S3)" |
| `Failed to save config after 10 tries: … rename /config/rclone.conf /config/rclone.conf.old…: device or resource busy` | rclone speichert die Config, indem es die **vorhandene Datei umbenennt** — die ist aber ein Bind-Mount, also Mountpoint und nicht umbenennbar (unabhängig von `ro`/`rw`). Kein Datenverlust, aber 10 Retries und eine ERROR-Zeile bei jeder Token-Erneuerung | `lib.sh` arbeitet pro Lauf auf einer beschreibbaren Kopie (`/dev/shm/rclone.conf.$$`, notfalls `/tmp`) und lässt den Mount unberührt |
| `CRITICAL: Invalid value when setting --bwlimit from environment variable RCLONE_BWLIMIT="": parsing "" as fs.BwTimetable failed: empty string` | rclone liest `RCLONE_*`-Variablen **selbst** — und `compose` gab `RCLONE_BWLIMIT` immer, vorher als **leeren** String. `lib.sh` entfernt die Variable für eigene Aufrufe, aber jeder Aufruf, der `lib.sh` umgeht (`docker compose run --rm --entrypoint rclone …`), lief in die Falle | `compose`-Default ist `off` (= rclones eigene Schreibweise für „kein Limit“); `lib.sh` entfernt die Variable weiter, wenn kein Limit gesetzt ist |
| `operation error S3: ListObjectsV2 … api error AccessDenied: UnknownError` | Der angegebene **Bucket-Name** existiert für diesen Key nicht. Bei in der Hetzner Console angelegten Buckets ist der S3-Name die **generierte Bucket-ID** (z. B. `d2ebf17160e8c29f`), der dort vergebene Name nur ein Label; Ceph antwortet auf „gibt es nicht / gehört dir nicht" mit 403, **nie** mit `NoSuchBucket` | Namen mit `rclone lsd hetzner:` ablesen und in `.env` + `config/rclone.conf` eintragen (siehe unten: „Bucket-Name ist die Bucket-ID"); `init.sh` meldet den Fall beim Setup als Hinweis mit genau diesem Abgleich |
| `init.sh` bleibt bei `checking rclone remote 'gdrive'` stehen (minutenlang, ohne Meldung) | Kein Hänger im Skript: der Check lief mit dem **Copy**-Budget (`--timeout 5m --retries 3` → bis ~15 min pro Prüfung), sichtbar wird der Grund (gedrosselter Remote, Netzhänger, abgelaufener Token) also erst ganz am Ende | Prüfungen nutzen `RCLONE_PROBE_FLAGS` (15 s/30 s, 1 Retry), Copys behalten das lange Budget; Diagnose: `docker compose run --rm backup -c '. /scripts/lib.sh && rclone about gdrive: --timeout 30s -vv'` |
| `init.sh` meldet `checking rclone remote „gdrive"` und dann minutenlang nichts; `docker top <container>` zeigt `restic -r rclone:gdrive:… cat config` als Kindprozess | **restics eigenes rclone** ist nicht unser rclone: restic spawn `rclone serve restic --stdio` und gibt dabei keines unserer Flags mit — das Kind läuft mit rclones Default-Budget (5 min pro Transaktion, 3 Retries, dazu der Pacer), und sein Log geht auf stderr, das restic verschluckt. Nach `userRateLimitExceeded` (geteilter OAuth-Client) sitzt es lautlos im Pacer | Repo-Prüfung liest ein Objekt statt zu listen (`cat config`) und läuft unter `harte_grenze` (300 s); Diagnose im Abschnitt „restic bringt sein eigenes rclone mit" |
| `googleapi: Error 403: User rate limit exceeded` | **Request**-Tageskontingent des geteilten rclone-OAuth-Clients erschöpft — nicht Bandbreite, nicht Speicher. Typisch im Erstlauf, wenn restic das Repo komplett gelistet und hochgeladen hat, und danach für die Borg-Kopie keine Requests mehr übrig sind | siehe unten: „GDrive-Kontingent im Erstlauf" |

**Bucket-Name ist die Bucket-ID.** `403 AccessDenied: UnknownError` auf einen Bucket ist fast immer ein Namensproblem, kein Berechtigungsproblem: Hetzner vergibt den **S3-Namen** selbst — bei in der Console angelegten Buckets ist das die generierte ID (`d2ebf17160e8c29f`, `4lehakca8wyh666hr73y`, …), der in der Console eingegebene Name ist nur ein Label. Maßgeblich ist, was der Key tatsächlich sieht:

```bash
# Namen anzeigen, die der Key im Projekt sieht
docker compose run --rm --entrypoint sh backup -c 'unset RCLONE_BWLIMIT; rclone lsd hetzner:'
# Label <-> S3-Name aufloesen (Cloud-API, id ist der S3-Name)
curl -s -H "Authorization: Bearer $HCLOUD_TOKEN" \
  "https://api.hetzner.cloud/v1/object-storage/buckets?project_id=$PROJEKT" \
  | jq -r '.object_storage_buckets[] | [.id, .name, (.datacenter.name // "?")] | @tsv'
```

Die ID gehört in `S3_RCLONE_PATH`, `AIO_BORG_S3_PATH`, `VPS_S3_PATH` (`.env`) und in `remote` der `[immich-crypt]`-Section (`config/rclone.conf`) — seit der Entscheidung 01/2027 alle vier mit **derselben** ID und verschiedenem Präfix — die Beispielnamen in dieser Doku (`homelab-backups`, `homelab-vps`) stehen für den *Zweck*, nicht für den S3-Namen. Ist der Name richtig und es bleibt 403, bleiben zwei Ursachen: Key und Bucket in **verschiedenen Projekten** (Hetzner-Keys sind projektgebunden) oder `region`/`endpoint` im Remote passt nicht zum Datacenter des Buckets.

**Zielpfad ist ein Objekt (S3).** In den Befehlen steht `homelab-backups` für den **S3-Namen** des Buckets (`rclone lsd hetzner:`) — bei Console-Anlage ist das die Bucket-ID. Zuerst bestätigen, dass am Pfad wirklich ein Objekt liegt (`restic` muss in `CommonPrefixes` erscheinen, nicht in `Contents`):

```bash
cd /srv/homelab/backup
ENDPOINT=https://fsn1.your-objectstorage.com
docker compose run --rm --entrypoint rclone backup lsf hetzner:homelab-backups/ --max-depth 1
aws s3api list-objects-v2 --bucket homelab-backups --delimiter / --endpoint-url "$ENDPOINT" \
  --query '{files:Contents[].Key,dirs:CommonPrefixes[].Prefix}'
```

Dann in dieser Reihenfolge (Präfix im Beispiel: `restic`; für `nextcloud-aio-borg` und das Immich-Präfix ebenso):

1. **Version löschen** — Lösch-Nachweis nur mit `--version-id` („Delete-Marker-Falle"). `--prefix` trifft auch `restic/…`, also die Versionen *aller* Keys darunter (bei einem großen Repo teuer — dafür hält der JMESPath-Filter nur das exakte Key):

```bash
VID=$(aws s3api list-object-versions --bucket homelab-backups --prefix restic --endpoint-url "$ENDPOINT" \
        --query "Versions[?Key=='restic'].VersionId | [0]" --output text)
if [ -z "$VID" ] || [ "$VID" = "None" ]; then echo "kein Objekt am Key 'restic' -> Ursache woanders" >&2; exit 1; fi
aws s3api delete-object --bucket homelab-backups --key restic --version-id "$VID" --endpoint-url "$ENDPOINT"
```

2. Ist die Version durch die Default-Retention gesperrt (`AccessDenied`), **reicht der Delete-Marker**: er macht den Key für den normalen Pfad unsichtbar, rclone sieht das Präfix damit wieder als Verzeichnis, und die gesperrte 0-Byte-Version bleibt harmlos liegen (kein `rclone sync --delete`/`purge`/`delete` — nur dieses eine Key):

```bash
aws s3api delete-object --bucket homelab-backups --key restic --endpoint-url "$ENDPOINT"
# muss jetzt fehlerfrei und leer sein (ohne 'is a file not a directory'):
docker compose run --rm --entrypoint rclone backup lsf hetzner:homelab-backups/restic --max-depth 1
```

> `--entrypoint rclone` umgeht `lib.sh`: kein `RCLONE_NET_FLAGS` (also keine Timeouts/Retries) und `RCLONE_CONFIG` bleibt der Read-only-Mount. Für `hetzner` (statische S3-Keys) ist beides harmlos; wer per GDrive diagnostiziert, umgeht das Rename-Problem mit `docker compose run --rm backup -c '. /scripts/lib.sh && rclone lsf gdrive:homelab-backups --max-depth 1'` — derselbe Befehl ist auch für S3 die sauberere Variante, weil er die Flags und die `RCLONE_BWLIMIT`-Behandlung der Skripte genau nachbildet.

3. Meldet rclone danach trotzdem ein Problem: AWS-konform ist ein `404` (mit `x-amz-delete-marker: true`) auf den Key, dessen *aktuelle* Version ein Delete-Marker ist; `405` ist die reguläre Antwort auf `HEAD` einer **per `--version-id` angefragten** Delete-Marker-Version. S3-kompatible Implementierungen und einzelne rclone-Versionen weichen ab, dann rutscht der Befund als neue Meldung durch. In dem Fall: **Präfix umbiegen**, solange noch keine Offsite-Daten im Bucket liegen — `S3_RCLONE_PATH` und `AIO_BORG_S3_PATH` in der `.env` auf ein frisches Präfix (z. B. `homelab-backups/restic-2`) setzen, dann `init.sh` und den Backup-Lauf erneut starten. `monitoring/s3-lifecycle.json` wirkt bucketweit, die Retention-Regeln greifen also weiter. **Das Immich-Präfix biegt man nicht über die `.env` um** — es steht in `config/rclone.conf` als `remote = hetzner:homelab-backups/immich` unter `[immich-crypt]`; alternativ `IMMICH_S3_CRYPT_REMOTE` auf eine neue crypt-Remote zeigen lassen.

**Vorbeugend:** Präfixe im Bucket nicht von Hand anlegen — `rclone copy` und restic erzeugen die Schlüssel beim ersten Upload selbst. Ein in der Console angelegter „Ordner" ist überflüssig und genau diese Fehlerquelle. `init.sh` prüft jetzt alle Zielpfade, bevor Daten fließen (`check_rclone_target` in `lib.sh`: restic-Repo, AIO-Borg- und VPS-Kopie auf S3, dazu das Immich-crypt-Ziel und die beiden GDrive-Pfade), damit der Befund im Setup und nicht mitten im Backup-Lauf auftaucht. Die Prüfung erkennt **genau diesen einen Fehler**: Ein falsches crypt-Passwort oder eine fehlende `[immich-crypt]`-Section erscheint nur als `Hinweis:` und macht `init.sh` nicht rot — der Nachweis dafür ist `restore-check.sh` (Readback durch `immich-crypt`).

**GDrive-Kontingent im Erstlauf.** `userRateLimitExceeded` ist ein **Tageskontingent an API-Requests** pro Nutzer für den OAuth-Client, mit dem die `gdrive`-Remote angelegt wurde — rclones voreingestellter Client wird von allen rclone-Nutzern geteilt, Google drosselt darin aggressiv. Der Erstlauf ist der Worst Case: restic listet und lädt alle Quellen (bis zu zehn Tags, jedes gegen das volle Repo), dann soll zusätzlich das Borg-Repo als Datei-Kopie hochgeladen werden.

- **Erst mal nach ein paar Minuten erneut versuchen** — `userRateLimitExceeded` ist manchmal nur ein kurzlebiges Per-User-/Burst-Limit, das deutlich früher weg ist als das Tageskontingent.
- **Sonst: erneut fahren** — die Tageskontingente rollen zu Mitternacht **Pacific Time** wieder auf (08:00/09:00 UTC, je nach Sommerzeit), restic und rclone setzen nahtlos fort: `docker compose run --rm backup /scripts/backup.sh` in `tmux`. **Nicht** per Unit/`systemctl start` versuchen: `TimeoutStartSec=7h` gilt auch dort. Die ERROR-Zeilen des abgebrochenen Laufs sind dabei kein Datenverlust — es fehlt nur die Frische-Metrik, weshalb `BackupTooOld` meldet (`BackupRunningTooLong` zusätzlich nur bei einem per Unit gestarteten Lauf; ein manueller `docker compose run` schreibt gar keine Metrik).
- **Dauerhaft: eigener OAuth-Client.** In der Google Cloud Console ein Projekt mit *Google Drive API* + OAuth-Client („Desktop app") anlegen und `client_id`/`client_secret` in den `gdrive`-Remote schreiben (`rclone config` auf dem Host, `config/rclone.conf.example`), dann gilt das deutlich höhere Kontingent des eigenen Projekts (rclone-Doku: „Creating your own Client ID").
- **Danach beruhigt es sich von selbst:** `RESTIC_CACHE_DIR=/cache` ist ein benanntes Volume, die Repo-Caches bleiben also über Läufe erhalten; spätere Läufe übertragen nur Änderungen und brauchen sehr viel weniger Requests.
- **Hilft nicht:** `RCLONE_BWLIMIT` (Rate in Bytes/s, kein Request-Kontingent) und `--max-transfer` (harter Abbruch mitten im restic-Lauf → `note_failure`). „Kein Limit“ heißt in der `.env` weiterhin leer lassen — `compose` übergibt dann `off`; ein **leerer** Wert in der Env wäre selbst ein Fehler (siehe Tabelle oben).

**restic bringt sein eigenes rclone mit.** Für `restic -r rclone:…` startet restic einen eigenen `rclone serve restic --stdio`-Prozess. Der erbt **keine** unserer Flags — weder `RCLONE_NET_FLAGS` noch `RCLONE_PROBE_FLAGS`, weil restic die Befehlszeile selbst baut. Er läuft damit nach rclones Vorgaben (5 min pro Transaktion, 3 Retries, `--low-level-retries 10`) und zusätzlich im Pacer, der Kontingent-Fehler minutlang retryt. Sein Log geht auf stderr, und weil der stdio-Kanal des Protokolls gehört, verschluckt restic es: von außen ist das ein lautloser Hänger, der erst an `TimeoutStartSec` endet. Drei Konsequenzen:

- **Prüfung hängt nicht an restics Kind:** `init.sh` prüft das GDrive-Repo mit `restic cat config` (ein Objekt, prüft Existenz *und* Passwort) statt `restic snapshots` (listet den ganzen Ordner) und verpackt das in `harte_grenze 300` (lib.sh; `timeout` ist ein BusyBox-Applet). Die Grenze **normalisiert den Rückgabewert auf 124**: util-linux meldet 124, BusyBox gibt den Status des Kindes weiter — ein rclone, das auf SIGTERM noch aufräumt und dann exit 2 sagt, kommt dort als 143 raus. Wer `124` hart abfragt, sieht den BusyBox-Fall nie (Realfall 01/2027).
- **Hebel für das Kind sind die `RCLONE_*`-Variablen** (`RCLONE_TIMEOUT`, `RCLONE_CONTIMEOUT`, `RCLONE_RETRIES`) — explizit gesetzte Flags gewinnen immer, die großen Copys behalten also ihr langes Budget. Für einen einzelnen Diagnose-Lauf setzen, nicht dauerhaft in der Compose-Env: ein 30-s-Transaktions-Timeout wäre für stundenlange Uploads zu knapp.
- **Diagnose von außen:** `docker top <container>` (zeigt den Kindprozess samt Argumenten), dann sichtbar machen:

```bash
cd /srv/homelab/backup
docker compose run --rm backup -c \
  '. /scripts/lib.sh && RCLONE_VERBOSE=2 restic -v 3 -r "$GDRIVE_REPO" cat config 2>&1 | tail -40'
```

Dazu zwei Fallstricke, die beim ersten echten Lauf genau hier zugeschlagen haben. **`set -eu`:** `lib.sh` setzt es, deshalb beendet `x=$(restic …)` bei Fehler das Skript **ohne Meldung** — der Befehl steckte in einer Zuweisung, nicht in einer Bedingung. **`$?` nach `fi`:** der Status eines `if`-Statements mit falscher Bedingung und ohne `else` ist 0 (POSIX), `_rc=$?` **nach** dem `fi` überschreibt den Fehler also mit Erfolg. Beides mal: Rückgabewert in der `else`-Abzweigung holen — Muster `check_rclone_target` und `harte_grenze`:

```sh
if _out=$(harte_grenze 300 restic -r "$GDRIVE_REPO" cat config 2>&1); then
  _rc=0
else
  _rc=$?
fi
```

Der erste echte Lauf (2027-01-02) zeigt, wie das nachher aussieht — `userRateLimitExceeded` am **Lock-Objekt**, weil restic das Repo auch für `cat config` mit Lock öffnet (sichtbar an `locks/<id>` in der Ausgabe), und Google antwortet zusätzlich mit 500:

```
[2027-01-02 13:22:37] checking rclone remote 'gdrive'
[2027-01-02 13:27:39] ERROR: GDrive restic repository nicht lesbar: Timeout nach 300 s, letzter Stand:
  rclone: … ERROR : locks/52ba0b33…: Post request put error: googleapi: Error 403: User rate limit exceeded.
  Save(<lock/52ba0b33c>) returned error, retrying after 1m18s: unexpected HTTP response (500)
  signal terminated received, cleaning up
```

Vorher war an dieser Stelle 70 Minuten lang *nichts* — die 300 s sind der Unterschied zwischen „Kontingent, später nochmal" und einem Lauf, der die Unit blockiert. Weil die Lock-PUTs selbst fehlschlugen, liegt im Repo kein Lock-Objekt; falls doch einmal einer zurückbleibt (abgebrochener Lauf), räumt `restic -r "$GDRIVE_REPO" unlock --remove-all` auf — dasselbe Muster wie `restic_unlock` in den Units.

### Automatisierung (systemd, auf dem Docker-Host)

> Installation auch per Skript: `sudo sh backup/install/backup-host.sh [-n|-e]` (Units/Timer/Crons, idempotent; auf dem KVM-Host: `install/kvm-host.sh`) — siehe [`SETUP.md`](SETUP.md).

```bash
sudo cp backup/systemd/homelab-backup*.{service,timer} \
        backup/systemd/homelab-vps-backup.{service,timer} /etc/systemd/system/
# Achtung: der Glob homelab-backup* erfasst homelab-vps-backup.service NICHT
sudo sed -i 's|/srv/homelab/backup|/PFAD/ZU/homelab/backup|' \
  /etc/systemd/system/homelab-backup*.service /etc/systemd/system/homelab-vps-backup.service
sudo systemctl daemon-reload
sudo systemctl enable --now homelab-backup.timer homelab-backup-check.timer \
  homelab-backup-maintenance.timer homelab-backup-restore-check.timer homelab-vps-backup.timer
```

### Timeline (wer wann läuft)

```mermaid
gantt
    title Backup-Timeline — Balken = Budget (TimeoutStartSec inkl. flock-Wartezeit), nicht die typische Laufzeit
    dateFormat HH:mm
    axisFormat %H:%M

    section App-eigen, kein Timer
    AIO-Borg-Backup, muss vor 02 Uhr fertig sein :crit, aio, 00:00, 02:00
    Immich-DB-Dump, keep 30                      :immich, 02:00, 02:30

    section KVM-Host
    vm-dump Config-Export taeglich, Budget 4h    :crit, vm, 00:30, 04:30
    vm-push Configs+Dumps per rsync, Budget 6h   :crit, vmpush, 02:00, 08:00
    qcow2-metrics, alle 15 min per Cron          :qcow2, 00:00, 00:15

    section KVM-Host, nur am 1. (monatlich)
    vm-dump-images Vollbackup, Budget 4h         :crit, vmimg, 18:00, 22:00
    vm-push der frischen Dumps, Budget 6h        :crit, vmpushm, 21:00, 23:59

    section Docker-Host, Cron
    Paperless document_exporter                  :paperless, 01:00, 02:00
    staging-metrics, alle 6 h                    :staging, 00:00, 00:10

    section Docker-Host, systemd
    ansible-export, Budget 2h                    :ansible, 02:30, 04:30
    backup.sh, fuenf Upload-Pfade, 7h + flock    :crit, backup, 03:00, 10:00
    vps-backup, Pull vom Strato-VPS, 2h          :vps, 05:00, 07:00

    section nur sonntags
    check.sh, Repo-Integritaet, 8h + flock       :check, 04:00, 12:00
    prune.sh, nur GDrive-Repo, 4h + flock        :prune, 10:00, 14:00

    section nur am 15.
    restore-check.sh, Offsite-Nachweis, 8h       :restore, 08:00, 16:00
```

Überlappungen sind Absicht, solange sie nicht dasselbe Repo anfassen: `backup`, `check`, `prune` und `restore-check` serialisieren sich über `flock /run/lock/homelab-restic.lock` (die Balken zeigen deshalb das Budget inklusive Wartezeit), `vps-backup` teilt sich nur Uplink und HDD.

| Zeit | Job | Host | Guard / Metrik |
|---|---|---|---|
| Start 00:00–00:30 | Nextcloud-AIO-Borg-Backup, muss **vor 02:00 fertig** sein | NC-VM → HDD | `aio-lockfile` → `note_failure aio-borg-lockfile` |
| 00:30 | `homelab-vm-dump.timer`: **nur Config-Export** — VM-XMLs (alle Domains), NVRAM, Pools, LVM-Metadaten | KVM-Host | `flock homelab-vm-dump.lock`, `TimeoutStartSec=4h`; `vm_dump_…`; `backup.sh` prüft die Frische als `vm-push-stale` |
| 18:00 (am 1.) | `homelab-vm-dump-images.timer`: **Image-Vollbackup** — qcow2-Dumps der vier laufenden Domains (`LIVE_BACKUP`/`FREEZE`), max. 1×/Monat | KVM-Host | `flock homelab-vm-dump.lock`, `TimeoutStartSec=4h`; `vm_images_…`; Guard `vm-dump-laeuft` im Backup-Lauf |
| 21:00 (am 1.) | `homelab-vm-push.timer`, zweiter Auslöser: schiebt die frischen Dumps noch am selben Abend (sonst käme der Push um 02:00 dem Backup um 03:00 in die Quere) | KVM-Host | `flock homelab-vm-dump.lock`, `TimeoutStartSec=6h`; `vm_push_…` |
| 02:00 | `homelab-vm-push.timer`: `vm-push.sh` schiebt Configs + Dumps per rsync/SSH auf den Backup-Host | KVM-Host | `flock homelab-vm-dump.lock`, `TimeoutStartSec=6h`; `vm_push_…`; Frische wird im Backup-Lauf als `vm-push-stale` geprüft |
| 01:00 | Paperless `document_exporter` (Host-Cron) | Docker-Host | Frische 48 h → `note_failure paperless-export` |
| 02:00 | Immich Database Dump (app-eigen, keep 30) | Immich-Container | Frische 48 h → `note_failure immich-db-dump` |
| 02:30 | `homelab-ansible-export.timer`: `/etc`, Compose, Pakete von VMs, KVM-Host und Relay | Docker-Host | `TimeoutStartSec=2h`; `ansible_export_…` |
| 03:00 | `homelab-backup.timer`: `backup.sh` (fünf Upload-Pfade) | Docker-Host | flock, `TimeoutStartSec=7h`, `backup_…` |
| 04:00 (So) | `homelab-backup-check.timer`: `check.sh` | Docker-Host | flock, `TimeoutStartSec=8h`, `backup_check_…` |
| 10:00 (So) | `homelab-backup-maintenance.timer`: `prune.sh` | Docker-Host | flock + `After=`, `TimeoutStartSec=4h`, `backup_maintenance_…` |
| 05:00 | `homelab-vps-backup.timer`: `vps-backup.sh` | Docker-Host | `TimeoutStartSec=2h`, `vps_backup_…`; kein flock (nutzt kein restic) |
| 08:00 (am 15.) | `homelab-backup-restore-check.timer`: `restore-check.sh` | Docker-Host | flock, `TimeoutStartSec=8h`, `restore_check_…` |
| alle 15 min | `monitoring/qcow2-metrics.sh` (Cron) | KVM-Host | — |
| alle 6 h | `monitoring/staging-metrics.sh` (Cron) | Docker-Host | `BackupStagingMetricsMissing` |

Reihenfolge-Regeln: Alle Exporte (vm-dump, ansible, App-Dumps) müssen **vor** 03:00 fertig sein. Das gilt auch am 1. des Monats, wenn das Image-Vollbackup läuft — deshalb liegt es am **Vorabend** (Dump 18:00, Push 21:00) und nicht um 00:30: so bleibt zwischen Dump-Ende (Budget bis 22:00), Push-Ende und dem Backup-Lauf um 03:00 Puffer, und der Guard `vm-dump-laeuft` überspringt den Tag `vms` nicht in der Nacht der frischen Dumps. Der VPS-Pull (05:00) liegt hinter dem Hauptlauf, weil sich beide Uplink und Backup-HDD teilen; der Restore-Test (08:00) liegt wiederum hinter dem VPS-Pull. Prune startet sonntags erst um 10:00, damit ein langer Check ihm nicht das Timeout-Budget auffrisst. Alle restic-Läufe sind per flock serialisiert.

- `homelab-vps-backup.timer`: nur sinnvoll, wenn `VPS_STRATO_SSH` in der `.env` gesetzt ist (leer = stiller Skip, keine Metrik → `VpsBackupNeverRan`).
- `homelab-backup-maintenance.timer` **nicht wieder mit dem Check zusammenlegen:** liefen beide als zwei `ExecStart=` in einer oneshot-Unit, fiel der Check bei jedem Prune-Fehler still aus.
- Bestehende Installationen nachziehen: Units neu kopieren (inkl. VPS-Unit), `daemon-reload`, neue Timer enablen (`homelab-backup-check.timer`, `homelab-backup-restore-check.timer`), `homelab-vps-backup.timer` bleibt aktiv (nur die Zeit ändert sich), `systemctl list-timers 'homelab-*'` gegen die Tabelle oben prüfen.
- **Umstellung auf monatliche Image-Dumps (01/2027):** `homelab-vm-dump.service` exportiert seitdem nur noch Configs (`DUMP_IMAGES=no`), die Images macht die neue `homelab-vm-dump-images.service` (1. um 18:00). Auf einem bereits eingerichteten Host: Repo aktualisieren, `sudo sh backup/install/kvm-host.sh -e` erneut laufen lassen (idempotent; installiert die neue Unit + Timer und enabeled sie), dann **einmal manuell** `sudo systemctl start homelab-vm-dump-images.service` — sonst ist `vm_images_last_success_timestamp_seconds` leer und `VmImagesNeverRan` feuert. Kontrollieren: `systemctl list-timers 'homelab-*'` (drei KVM-Timer: dump 00:30, dump-images am 1. 18:00, push 02:00 **und** am 1. 21:00 — `systemctl list-timers` zeigt bei zwei `OnCalendar=` nur den nächsten Treffer) und `systemctl cat homelab-vm-dump.service`, falls ein alter Drop-in noch `DOMAINS`/`DUMP_IMAGES=yes` setzt.

**Timeouts:** `Type=oneshot` hat standardmäßig **kein** Start-Timeout, und `RuntimeMaxSec=` wirkt bei oneshot laut `systemd.service(5)` ausdrücklich nicht. Ohne `TimeoutStartSec=` hält ein Hänger (TLS, Drosselung, DNS) Unit **und** flock unbegrenzt → alle Folgeläufe starten nie, und sichtbar wird nur `BackupTooOld`. Deshalb trägt jede Unit ein Limit: vm-dump 4h, ansible-export 2h, backup 7h, check 8h, prune 4h, vps 2h, restore-check 8h. **Das Budget muss Wartezeit am flock plus eigene Laufzeit abdecken** — deshalb liegt der Prune erst um 10:00 und der Restore-Test um 08:00, sonst frisst das Warten das Limit auf und die Unit wird beendet, bevor sie je drankam. Bei Timeout-Abbruch beendet systemd die Unit, flock wird frei, die Frische-Metrik fehlt → Alert.

**Waisen-Container bei Timeout-Abbruch:** `TimeoutStartSec` tötet nur die Unit-Cgroup — der von `docker compose run` gestartete Container liegt in der Cgroup des `dockerd` und würde als Waise weiterschreiben, während der nächste Lauf `restic unlock --remove-all` ausführt (zwei schreibende restic-Prozesse). Deshalb hat jede Unit einen festen Container-Namen (`--name homelab-backup-run` usw.) plus `ExecStopPost=docker rm -f <name>`, das den Container nach jedem Ende (auch nach Timeout/SIGKILL) wegräumt. Nach einem Timeout-Abbruch trotzdem kurz prüfen: `docker ps -a --filter name=homelab-`.

**Mehrtägiger GDrive-Erstlauf:** `TimeoutStartSec=7h` gilt auch für `systemctl start homelab-backup.service`. Für den Erstlauf deshalb den Timer stoppen und per `docker compose run --rm backup /scripts/backup.sh` in `tmux`/`screen` fahren (kein Unit-Timeout), oder das Limit temporär anheben (Abschnitt „Hinweise").

**Serialisierung (`flock`):** Alle Units, die auf das GDrive-restic-Repo zugreifen (`homelab-backup`, `-check`, `-maintenance`, `-restore-check`), laufen unter `flock /run/lock/homelab-restic.lock`. Grund: restic bricht mit „repository is already locked" ab, sobald sich zwei Läufe überschneiden — z. B. ein mehrstündiger Sonntags-Check mit dem täglichen Backup um 03:00, oder der monatliche Restore-Test mit einem noch laufenden Erstlauf. `After=homelab-backup-check.service` in der Prune-Unit dokumentiert die Wunschreihenfolge, **ersetzt das Lock aber nicht**: Zwei getrennt auslösende Timer landen nicht zuverlässig in derselben systemd-Transaktion, und `After=` wartet nicht auf eine bereits laufende Unit. Der VPS-Job braucht den Lock nicht (`vps-backup.sh` nutzt kein restic).

Cron-Alternative: `0 3 * * * cd /srv/homelab/backup && docker compose run --rm backup /scripts/backup.sh`

### Nextcloud AIO: Backup via AIO-Borg

Nextcloud AIO sichert sich selbst über seinen eingebauten, verschlüsselten Borg-Backup (app-konsistent: Maintenance-Modus + DB-Dump + Config + Daten in einem Repo, auf der HDD).

- In der AIO-Weboberfläche (Port 8080) ist der Borg-Backup bereits eingerichtet; **Uhrzeit so wählen, dass der Lauf vor 02:00 fertig ist** (Start z. B. 00:00–00:30) — siehe Timeline.
- `.env`: `AIO_BORG_DIR` auf den Pfad des Borg-Backup-Verzeichnisses auf der HDD setzen. `AIO_BORG_S3_PATH` legt das Ziel im S3-Bucket fest; das GDrive-Ziel liegt bei `<RCLONE_PATH>/nextcloud-aio-borg` (`AIO_BORG_GDRIVE_REMOTE` in `scripts/lib.sh`).
- `backup.sh` kopiert das Borg-Repo nur, wenn kein `aio-lockfile` vorhanden ist. Läuft das AIO-Backup noch, wird die Kopie **übersprungen** und der Lauf am Ende als fehlgeschlagen beendet (keine Frische-Metrik → `BackupTooOld`-Alert). Die übrigen Ziele werden trotzdem gesichert.
- **Kein** NC-DB-Dump und kein NEXTLOUD_DATA-Mount mehr nötig — das Borg-Repo enthält alles und ist durch AIO verschlüsselt.
- Restore: Borg-Repo von S3 oder GDrive in ein frisches lokales Verzeichnis kopieren und in AIO als Backup-Quelle verwenden (Borg-Encryption-Passwort erforderlich):

```bash
rclone copy hetzner:homelab-backups/nextcloud-aio-borg /mnt/restore/nextcloud-aio-borg
```

### VMs (KVM/libvirt)

`scripts/libvirt-vm-backup.sh` läuft **auf dem libvirt-Host** und exportiert:

- Domain-XMLs (`virsh dumpxml`) aller VMs nach `CONF_DIR` (Standard: `/srv/vm-backups/libvirt-config`, wird über `VM_CONFIG_DIR` mitgesichert)
- Storage-Pool-XMLs, UEFI-NVRAM-Dateien und `/etc/libvirt/qemu`
- LVM-Metadaten (`vgcfgbackup` + `vgs`/`lvs`/`pvs`-Listen) nach `CONF_DIR/lvm` — Rebuild-Quelle für die Storage-Topologie des Hosts (`vgcfgrestore`)
- optional mit `DUMP_IMAGES=yes`: qcow2-Images gestoppter VMs nach `VM_BACKUP_DIR` (`qemu-img convert`); mit `LIVE_BACKUP=yes` auch **laufender** VMs (Live-Backup per `virsh backup-begin`, Pull-Mode via NBD). Mit `FREEZE=yes` wird der Gast-I/O dafür sekundenkurz eingefroren (`virsh domfsfreeze`, benötigt qemu-guest-agent) → filesystem-konsistente statt nur crash-consistenter Dumps; ohne Agent läuft der Dump trotzdem (crash-consistent). Datenbank-Konsistenz kommt nie aus dem Image, sondern aus den DB-Dumps bzw. dem AIO-Borg-Repo.

**Zwei Units, zwei Rhythmen** (Aufteilung 01/2027 — ein Image-Vollbackup kostet ~281 G Dump-I/O und soll max. 1×/Monat laufen, die Configs bleiben täglich):

| Unit | Timer | Inhalt | Metrik / Alert |
|---|---|---|---|
| `homelab-vm-dump.service` | täglich 00:30 | nur Config-Export (`DUMP_IMAGES=no`, `DOMAINS=` leer → **alle** Domains inkl. gestoppter) | `vm_dump_…` / `VmDumpTooOld` (25 h) |
| `homelab-vm-dump-images.service` | **1. des Monats 18:00** | Image-Vollbackup (`DUMP_IMAGES=yes`, `LIVE_BACKUP=yes`, `FREEZE=yes`, `DOMAINS=` die vier laufenden) | `vm_images_…` / `VmImagesTooOld` (35 Tage) |
| `homelab-vm-push.service` | täglich 02:00 **und** 1. des Monats 21:00 | rsync-Push von `CONF_DIR` + `DUMP_DIR` | `vm_push_…` / `VmPushTooOld` (25 h) |

Alle drei teilen sich `flock /run/lock/homelab-vm-dump.lock` — Reihenfolge ergibt sich aus dem Lock, nicht aus `After=`. Der abendliche Slot für das Vollbackup (18:00 Dump, 21:00 Push) ist Absicht: Beides muss fertig sein, bevor `backup.sh` um 03:00 `/data/vms` liest, sonst überspringt der Guard `vm-dump-laeuft` den Tag `vms` genau in der Nacht der frischen Dumps.

```bash
# systemd auf dem KVM-Host - empfohlen per Install-Skript (idempotent,
# ersetzt den Repo-Pfad, schreibt Env-Overrides als Drop-in):
sudo sh backup/install/kvm-host.sh -n        # Dry-Run
sudo sh backup/install/kvm-host.sh -e        # installieren + Timer enablen

# manuell (dann für ALLE drei Units den Repo-Pfad anpassen):
sudo cp backup/systemd/homelab-vm-dump.{service,timer} \
        backup/systemd/homelab-vm-dump-images.{service,timer} \
        backup/systemd/homelab-vm-push.{service,timer} /etc/systemd/system/
sudo sed -i 's|/srv/homelab|/PFAD/ZU/homelab|' /etc/systemd/system/homelab-vm-*.service
# Environment="DOMAINS=..." in homelab-vm-dump-images.service an die eigenen VM-Namen anpassen
sudo systemctl daemon-reload
sudo systemctl enable --now homelab-vm-dump.timer homelab-vm-dump-images.timer homelab-vm-push.timer
```

Cron-Alternative (Config-Export täglich, Vollbackup am 1.):

```cron
30 0 * * *  root CONF_DIR=/srv/vm-backups/libvirt-config DUMP_DIR=/srv/vzdump DUMP_IMAGES=no /srv/homelab/backup/scripts/libvirt-vm-backup.sh >> /var/log/libvirt-vm-backup.log 2>&1
0 18 1 * *  root CONF_DIR=/srv/vm-backups/libvirt-config DUMP_DIR=/srv/vzdump DUMP_IMAGES=yes LIVE_BACKUP=yes FREEZE=yes /srv/homelab/backup/scripts/libvirt-vm-backup.sh >> /var/log/libvirt-vm-images.log 2>&1
```

- `DOMAINS` leer = alle VMs; sonst Liste von Domain-Namen. Gilt für XML-Export **und** Image-Dumps — deshalb liegt die Beschränkung auf die laufenden VMs in der Image-Unit, die Config-Unit exportiert alle.
- `DUMP_DIR` auf eine eigene LV legen (`data_vg-backup_lv` → `/srv/vzdump`) — **nicht** in `vm_pool` (live VM-Disks), **nicht** auf die Backup-HDD: Die hängt per Passthrough exklusiv in der Backup-VM, der Host kann nicht direkt darauf schreiben. Auf den Backup-Host kommen Configs und Dumps per `vm-push.sh` (rsync/SSH), nicht per NFS; das Ziel `/mnt/hdd/vm-incoming` ist ein normales Verzeichnis auf der Backup-HDD — bewusst: zweites physisches Medium neben der Scratch-NVMe.
- Block-Geräte (LVs, durchgereichte Disks wie Storj-Platten) werden beim Image-Dump immer übersprungen — gestoppt wie live. File-basierte Root-Disks (qcow2) werden gedumpt.
- **Fehler sind Fehler, keine Skips:** Scheitern `backup-begin`, der NBD-Port, `qemu-img convert` oder `domjobabort`, sammelt das Skript die Fehler (`note_failure`), die übrigen Domains laufen weiter, und es endet mit **exit 1** — die Unit bleibt rot, `vm_dump_last_success` wird nicht geschrieben, `VmDumpTooOld` feuert. Die virsh-Fehlermeldung steht eingerückt im Journal unter `backup-begin fehlgeschlagen`. Bewusst **kein** Fehler: „keine dumpbaren Datei-Disks“ (z. B. `storj`, nur Passthrough) und laufende VMs bei `LIVE_BACKUP=no`. (Früher wurde nur „ueberspringe“ geloggt und exit 0 zurückgegeben — Realfall 01/2027: alle Live-Dumps scheiterten still, Unit und Metrik waren grün.)
- **Scratch-Verzeichnisse gehören dem QEMU-User:** Beim Pull-Backup legt QEMU (nicht root!) die Scratch-Datei in `DUMP_DIR/scratch-<vm>/` selbst an — das Skript chownt das Verzeichnis auf User/Gruppe aus `/etc/libvirt/qemu.conf` (Ubuntu-Default `libvirt-qemu:kvm`). Root-eigene 755er-Verzeichnisse führen sonst zu `backup-begin`-Fehlern mit Permission denied. Bleibt es dabei: AppArmor prüfen (`sudo journalctl -k | grep -i apparmor | grep -i DENIED | tail`); gibt virt-aa-helper den Scratch-Pfad nicht frei, in `/etc/apparmor.d/local/abstractions/libvirt-qemu` ergänzen: `/srv/vzdump/** rwk,` und `sudo systemctl reload apparmor`.
- **Scratch-Aufräumen passiert im Skript:** Nach `domjobabort` entfernt das Skript `scratch-<vm>/` per `rm -rf` — libvirt/QEMU räumt die Scratch-Datei beim Job-Abort nicht zuverlässig weg (Realfall 01/2027: die Verzeichnisse blieben nach jedem Lauf liegen). `rmdir` würde nur leere Verzeichnisse erwischen; die Reste würden sich über die Nächte summieren und mitgepusht. Der Push nimmt Scratch-/Partial-Artefakte zusätzlich per `--exclude` aus (gleiche Liste wie `config/excludes/vms.txt`).
- **`FREEZE=yes` braucht qemu-guest-agent im Gast** (`sudo apt install qemu-guest-agent` in der VM, dann `virsh qemu-agent-command <domain> '{"execute":"guest-info"}'` als Test). Ohne Agent läuft der Dump crash-consistent weiter (kein Fehler) — Datenbank-Konsistenz kommt ohnehin aus den DB-Dumps bzw. dem AIO-Borg-Repo, nicht aus dem Image.
- **NBD-Port wählt das Skript:** Ubuntu-24.04-libvirt (10.0) verlangt einen expliziten TCP-Port im Pull-Backup-XML (`Operation not supported: <domainbackup> must specify TCP port for now` — Realfall 01/2027); nur neuere libvirt-Versionen wählen ihn selbst. Das Skript scannt mit `ss` einen freien Port im Bereich `NBD_PORT_START`–`NBD_PORT_END` (Default 10809–10899, Server nur auf 127.0.0.1; ohne `ss`: python3-Fallback). Kollision im Millisekunden-Fenster zwischen Scan und Bind → sichtbarer `backup-begin`-Fehler, der nächste Lauf scannt neu.
- Restore einer VM-Definition: `virsh define <vm>.xml`; Disk-Image zurückkopieren und in der XML auf den Pfad zeigen lassen.
- Die Exporte landen in **beiden** restic-Repos (S3 + GDrive); das lokale S3-Repo wird per `rclone copy` nach Hetzner S3 kopiert.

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
- Pro VM: Overlay (meist MB-Bereich) + Daten-Disk-Inhalte in beiden restic-Repos + Ansible-Config-Export.
- Für Overlay-basierte Tier-1-VMs ist `DUMP_IMAGES=yes` i. d. R. unnötig — Overlay + Config reichen zum Rebuild.

## Monitoring (Prometheus/Grafana)

Der Stack schreibt Status-Metriken in den **textfile collector** von node_exporter; Prometheus/Grafana übernimmt das Alerting.

### Backup-Frische (Szenario "Backup läuft still fehl")

Jede Stufe der Kette schreibt nach einem **erfolgreichen** Lauf via `ExecStartPost` eine Frische-Metrik in den textfile collector:

| Unit | Metrik | Alert |
|---|---|---|
| `homelab-vm-dump.service` (KVM-Host, täglich) | `vm_dump_last_success_timestamp_seconds` | `VmDumpTooOld` (> 25 h), `VmDumpNeverRan` |
| `homelab-vm-dump-images.service` (KVM-Host, monatlich) | `vm_images_last_success_timestamp_seconds` | `VmImagesTooOld` (> 35 Tage), `VmImagesNeverRan` |
| `homelab-vm-push.service` (KVM-Host) | `vm_push_last_success_timestamp_seconds` | `VmPushTooOld` (> 25 h), `VmPushNeverRan`, zusätzlich `vm-push-stale` im Backup-Lauf |
| `homelab-ansible-export.service` | `ansible_export_last_success_timestamp_seconds` | `AnsibleExportTooOld` (> 25 h), `AnsibleExportNeverRan` |
| `homelab-backup.service` | `backup_last_success_timestamp_seconds` (Erfolg), `backup_last_start_timestamp_seconds` (Start, per `ExecStartPre`) | `BackupTooOld` (> 24 h), `BackupNeverRan`, `BackupRunningTooLong` (> 7 h ohne Erfolg) |
| `homelab-backup-check.service` | `backup_check_last_success_timestamp_seconds` | `BackupCheckTooOld` (> 8 Tage, critical), `BackupCheckNeverRan` |
| `homelab-backup-maintenance.service` | `backup_maintenance_last_success_timestamp_seconds` | `BackupMaintenanceTooOld` (> 8 Tage), `BackupMaintenanceNeverRan` |
| `homelab-backup-restore-check.service` | `restore_check_last_success_timestamp_seconds` | `RestoreCheckTooOld` (> 40 Tage), `RestoreCheckNeverRan` |
| `homelab-vps-backup.service` | `vps_backup_last_success_timestamp_seconds` | `VpsBackupTooOld` (> 25 h), `VpsBackupNeverRan` |
| Cron: `monitoring/staging-metrics.sh` (Docker-Host) | `backup_staging_bytes{path}`, `backup_staging_total_bytes` | `BackupStagingOutgrowsDisk`, `BackupStagingMetricsMissing` |

`vm_dump_…` und `vm_images_…` sind ebenfalls getrennt, weil die **Rhythmen** unterschiedlich sind: der Config-Export läuft täglich (Schwelle 25 h), das Image-Vollbackup nur am 1. des Monats um 18:00 (Schwelle 35 Tage = Monat + 5 Tage Puffer). Eine gemeinsame Metrik würde entweder jeden Monat einen Fehlalarm produzieren oder einen ausgefallenen Monats-Dump ein Jahr lang unsichtbar lassen. Beide Units schreiben deshalb in **eigene** `.prom`-Dateien (`homelab-vm-dump.prom`, `homelab-vm-dump-images.prom`).

`backup_check_…` und `backup_maintenance_…` sind bewusst getrennt: Früher liefen `check.sh` und `prune.sh` als zwei `ExecStart=` in einer oneshot-Unit — schlug der Prune fehl (z. B. GDrive-Token), wurde der Integritätscheck **nie ausgeführt**, und die gemeinsame Metrik zeigte nur „Maintenance zu alt". Jetzt hat jede Stufe eigene Unit, eigene Metrik und eigenen Alert; die Läufe sind per `flock` serialisiert (Abschnitt „Automatisierung").

Die Backup-Metrik wird erst nach einem erfolgreichen Lauf **aller aktivierten Ziele** geschrieben (GDrive-Backup, S3-restic-Kopie und Nextcloud-Borg-Kopie, soweit eingeschaltet). `backup.sh` prüft dabei auch die Frische der App-eigenen DB-Backups (Immich-DB-Dumps, Paperless-Export): Ist ein Dump älter als 48 h oder fehlt er, gilt der Lauf als fehlgeschlagen → `BackupTooOld`. Die Stufen-Metriken sind wichtig, weil `vm-config`/`vms` im Backup nur *optionale* Tags sind: Ohne sie bliebe ein ausgefallener VM-Dump oder Config-Export still, bis ein Restore die Daten vermisst. Alert: `time() - <metrik> > <schwelle>` (siehe `monitoring/prometheus-alerts.yml`).

### Störungen (Kurzbefund je Alert)

| Alert | Erste Prüfung | Typische Ursache / Maßnahme |
|---|---|---|
| `BackupTooOld` / `BackupNeverRan` | `systemctl status homelab-backup.service`, `journalctl -u homelab-backup.service -n 200`, `docker compose logs` | rclone-Token abgelaufen (`init.sh` erneut laufen lassen), S3-Key ungültig, Volume voll, `TimeoutStartSec=7h` hat einen Hänger beendet, `aio-lockfile` steht noch → AIO-Backup-Zeit prüfen, `aio-borg-stale` → **AIO-Backup läuft nicht mehr** (Port 8080 > Backup & update), `aio-borg-empty`/`<tag>-empty` → Mount prüfen, `vm-dump-laeuft` → vm-dump-Timer (00:30) oder `VM_DUMP_QUIET_MINUTES` prüfen, Immich-Database-dump-Settings prüfen (`immich-db-dump`), Paperless-Export-Cron prüfen (`paperless-export`) |
| `BackupRunningTooLong` | `journalctl -u homelab-backup.service -f`, `docker ps -a --filter name=homelab-backup-run`, `systemctl status homelab-backup-check.service homelab-backup-maintenance.service` | Lauf hängt oder ist ohne Erfolg geblieben: flock von einem langen Sonntags-Check/Prune belegt, GDrive-Tagesquota ausgeschöpft, Bandbreite, `TimeoutStartSec=7h` hat die Unit beendet (dann `docker ps -a` auf Waisen-Container prüfen), oder ein geplanter mehrtägiger Erstlauf wurde entgegen der Doku per Unit statt manuell gefahren |
| `VmDumpTooOld` / `VmDumpNeverRan` | `journalctl -u homelab-vm-dump.service -n 200` auf dem KVM-Host | Täglich nur Config-Export: `libvirtd` nicht aktiv, `CONF_DIR` nicht beschreibbar, `virsh dumpxml` schlägt fehl (Domain umbenannt/undefiniert), flock wird von einem langen Monats-Dump gehalten |
| `VmImagesTooOld` / `VmImagesNeverRan` | `journalctl -u homelab-vm-dump-images.service -n 200` auf dem KVM-Host — die virsh-Fehlermeldung steht eingerückt unter `backup-begin fehlgeschlagen`; `systemctl list-timers homelab-vm-dump-images.timer` zeigt den nächsten Lauf | Läuft nur am 1. um 18:00: `DUMP_DIR`-LV voll (Größenregel, `PURGE_AFTER_PUSH`), `virsh backup-begin`/NBD-Fehler (Permission denied → Scratch-Eigentümer/AppArmor, siehe „VMs (KVM/libvirt)“), `DOMAINS`-Name umbenannt, Timer nach der Installation nie enabled (`VmImagesNeverRan` → einmal manuell starten) |
| `VmPushTooOld` | `journalctl -u homelab-vm-push.service -n 200` auf dem KVM-Host, `ls -l /mnt/hdd/vm-incoming/vm-backups/libvirt-config` auf dem Backup-Host | `Permission denied (publickey)` (Key/Rechte/`from=`), `rrsync`-Pfad im Forced Command falsch, `PUSH_*_DEST` außerhalb des rrsync-Roots, Zielverzeichnis gehört nicht `vmpush`, flock wird vom vm-dump gehalten, `TimeoutStartSec=6h` hat einen Hänger beendet |
| `AnsibleExportTooOld` / `AnsibleExportNeverRan` | `journalctl -u homelab-ansible-export.service -n 200`, `/var/log/ansible-export.log` | VM offline, SSH-Key fehlt, `known_hosts` veraltet (Host-Key geändert → neu einscannen, siehe `../ansible/README.md`) |
| `BackupCheckTooOld` | `journalctl -u homelab-backup-check.service -n 200` | **Repo-Korruption** (`restic check` hat Fehler gefunden) oder der Check lief wegen eines Locks/Timeouts nicht durch → sofort manuell `check.sh` laufen lassen, bei Korruption `restic rebuild-index`/Restore aus der zweiten Kopie |
| `BackupMaintenanceTooOld` | `journalctl -u homelab-backup-maintenance.service -n 200` | GDrive-Prune bricht ab (Token abgelaufen, Repo gelockt, `flock` hängt an einem anderen Lauf) → das GDrive-Repo wächst. Bei `BACKUP_TARGET_GDRIVE=no` beendet `prune.sh` sich erfolgreich (stiller Skip), die Metrik wird also weiter geschrieben und der Alert feuert **nicht** |
| `RestoreCheckTooOld` | `journalctl -u homelab-backup-restore-check.service -n 300`, Log nach `restore check finished WITH FAILURES` | Je nach Name in der Failure-Liste: `restore-gdrive` (restic-Lock/Token/Repo) oder `restore-gdrive-empty` (Restore lieferte keine Dateien), `offsite-s3-restic`/`offsite-aio-borg-s3`/`offsite-aio-borg-gdrive`/`offsite-vps-s3` (Offsite-Kopie unvollständig = ein Upload-Lauf hat nicht alles kopiert), `aio-borg`/`aio-borg-empty` (Borg-Repo fehlt oder Mount leer), `s3-sample-nodata` (lokales S3-Repo ohne `data/`), `s3-byte-check` (Objekt ließ sich nicht aus S3 lesen **oder** sha256 weicht ab — Datenkorruption!), `immich-crypt-listing`/`immich-crypt-readback` (crypt-Passwörter, Dump-Pfad oder Lesezugriff) |
| `VpsBackupTooOld` | `journalctl -u homelab-vps-backup.service -n 200` auf dem Backup-Host, Log nach `vps backup finished WITH FAILURES` | Failure-Namen: `umami-dump` (SSH/`docker exec` auf dem VPS, Container-Name geändert), `rsync:<pfad>` (Pfad in `VPS_STRATO_SYNC_PATHS` existiert nicht mehr), `vps-s3-copy` (S3-Key/Kontingent/Netz). Außerdem: SSH-Key/`known_hosts` in `config/ssh-vps/`, `TimeoutStartSec=2h` hat einen Hänger beendet; `VPS_STRATO_SSH` leer = Job springt still und schreibt **keine** Metrik → `VpsBackupNeverRan` |
| `BackupStagingOutgrowsDisk` | `du -sh /mnt/hdd/backup-repos/s3 /mnt/hdd/vps-staging`, `df -h /mnt/hdd` | Staging wächst schneller als Platte frei wird → `DUMP_IMAGES=no`, `S3_STAGING_DIR` auf eigene Platte verlegen, LV erweitern |
| `HostPoolFillingUp` / `HostPoolCritical` | `df -h /var/lib/libvirt/images /srv/vzdump`, `lvs`, `qcow2_image_size_bytes` in Grafana | Overlays mit `virt-sparsify --in-place` verkleinern (VM gestoppt), altes Basis-Image löschen, LV erweitern |

### qcow2/Overlay-Grössen

`monitoring/qcow2-metrics.sh` (Cron auf dem KVM-Host, alle 15 min) schreibt `qcow2_image_size_bytes{image,kind}` für Basis-Images und Overlays (`qemu-img info`).

### Staging-Grössen (Wachstum ohne Prune)

`monitoring/staging-metrics.sh` (Cron auf dem **Docker-Host**, alle 6 h) schreibt `backup_staging_bytes{path}` je Staging-Bereich und `backup_staging_total_bytes` als Summe. Beide Bereiche wachsen, ohne dass der Stack etwas löscht: das lokale S3-restRepo ist die Quelle der append-only rclone-Kopie auf den Object-Lock-Bucket (kein Prune, siehe `prune.sh`), das VPS-Staging ist ein `rsync`-Spiegel. Die Pfade liest das Skript aus der `.env` (ohne sie zu sourcen — einzelne Werte enthalten unquoted Leerzeichen), Defaults entsprechen `.env.example`.

Der Alert `BackupStagingOutgrowsDisk` vergleicht den 14-Tage-Trend mit dem aktuell freien Platz auf `/mnt/hdd` (`predict_linear`) und meldet sich, wenn das Staging innerhalb von 30 Tagen mehr Platz bräuchte, als frei ist. Annahme: beide Staging-Bereiche liegen auf `/mnt/hdd` — sonst den `mountpoint` in der Regel anpassen (das `fs`-Label der Metrik zeigt, wo sie wirklich liegen).

Für das **Hetzner-Bucket** gibt es keine API-Metrik; Verbrauch manuell prüfen (`rclone size hetzner:<Bucket-ID>`, pro Präfix der Befehl im Abschnitt „S3-Bucket härten"), das 1-TB-Inklusivkontingent gilt für alle Buckets des Accounts gemeinsam — bei einem Bucket für alle vier Präfixe sowieso.

### Einrichtung

```bash
# node_exporter mit textfile collector. ZWEI Varianten mit UNTERSCHIEDLICHEM
# Verzeichnis - das ist die häufigste Ursache für unsichtbare Metriken:
#   a) Ubuntu/Debian-Paket prometheus-node-exporter: /var/lib/prometheus/node-exporter
#      (= Default dieses Stacks; dorthin schreiben auch die Helfer-Units des
#      Pakets apt.prom/nvme.prom/smartmon, die man nicht verlieren will)
#   b) upstream-Binary/Container mit --collector.textfile.directory=/var/lib/node_exporter/textfile
# Welches gilt, zeigt monitoring/host-inventory.sh (Abschnitt „node_exporter und
# textfile collector" inkl. Abgleich gegen die installierten Units), oder:
#   systemctl cat prometheus-node-exporter 2>/dev/null | grep -i textfile
#   grep -ri textfile /etc/default/prometheus-node-exporter 2>/dev/null
sudo mkdir -p /var/lib/prometheus/node-exporter

# Die Units schreiben nach $PROM_TEXTFILE_DIR (Environment= in der Unit, Default
# /var/lib/prometheus/node-exporter). Nur bei Variante b) anpassen — EIN Drop-in
# pro Unit statt die Units zu editieren:
for u in homelab-backup homelab-backup-check homelab-backup-maintenance \
         homelab-backup-restore-check homelab-vps-backup; do
  sudo mkdir -p "/etc/systemd/system/$u.service.d"
  printf '[Service]\nEnvironment=PROM_TEXTFILE_DIR=/var/lib/node_exporter/textfile\n' |
    sudo tee "/etc/systemd/system/$u.service.d/textfile-dir.conf" >/dev/null
done
sudo systemctl daemon-reload
# Auf dem KVM-Host dasselbe für homelab-vm-dump.service, für den Ansible-Export
# homelab-ansible-export.service. Die Crons bekommen OUT_DIR= mit (siehe unten).
#
# Stimmt das Verzeichnis nicht, sieht Prometheus die Serien nie: BackupNeverRan,
# VmDumpNeverRan & Co. feuern dauerhaft, obwohl die Backups laufen.

# Sichtbarkeit pruefen - lokal am Host, ohne Prometheus/Grafana:
#   curl -s localhost:9100/metrics | grep -c 'backup_last_success_timestamp_seconds'
#   curl -s localhost:9100/metrics | grep 'homelab\|backup_staging' | head
# Und die Mountpoints, die die Alert-Regeln brauchen (muss je >= 1 liefern):
#   curl -s localhost:9100/metrics | grep -c 'node_filesystem_avail_bytes{.*mountpoint="/mnt/hdd"'                 # Backup-Host
#   curl -s localhost:9100/metrics | grep -c 'node_filesystem_avail_bytes{.*mountpoint="/var/lib/libvirt/images"'   # KVM-Host
#   curl -s localhost:9100/metrics | grep -c 'node_filesystem_avail_bytes{.*mountpoint="/srv/vzdump"'               # KVM-Host
# Kommt 0, filtert node_exporter den Mount weg: ARGS in
# /etc/default/prometheus-node-exporter auf --collector.filesystem.mount-points-exclude
# pruefen. Der auf nextcloud gesetzte Wert schliesst ^/(dev|proc|run|sys|media|var/lib/docker/.+)
# aus - /mnt/hdd, /srv/vzdump und /var/lib/libvirt/images werden davon NICHT erfasst,
# die Alert-Regeln bekommen also Daten.

# Overlay-Metriken per Cron (KVM-Host):
# /etc/cron.d/qcow2-metrics
# */15 * * * * root /srv/homelab/backup/monitoring/qcow2-metrics.sh >> /var/log/qcow2-metrics.log 2>&1

# Staging-Metriken per Cron (Docker-Host, wo die .env des Stacks liegt):
# /etc/cron.d/homelab-staging-metrics
# 6-stündlich statt stündlich: der Trend-Alert rechnet mit einem 14-Tage-Fenster
# (predict_linear), dafür reichen 4 Punkte pro Tag — und du -sb weckt die
# Backup-HDD nicht jede Stunde.
# 0 */6 * * * root /srv/homelab/backup/monitoring/staging-metrics.sh >> /var/log/staging-metrics.log 2>&1
# (bei Variante b) in beiden Cron-Zeilen OUT_DIR=/var/lib/node_exporter/textfile
#  vor das Skript setzen)

# Alert-Regeln in Prometheus einbinden:
#   rule_files: ["/etc/prometheus/rules/homelab-backup.yml"]
```

Plattenplatz überwacht der normale node_exporter (`node_filesystem_avail_bytes`): auf dem KVM-Host `/var/lib/libvirt/images` und `/srv/vzdump` (`HostPoolFillingUp`/`HostPoolCritical`), auf dem Backup-Host `/mnt/hdd` (`BackupStagingOutgrowsDisk`, zusätzlich zum 14-Tage-Trend von `backup_staging_bytes{path,fs}`).

## Restore

```bash
cd /srv/homelab/backup

# Snapshots ansehen (jede Quelle liegt auf beiden Zielen)
docker compose run --rm backup /scripts/list.sh gdrive
docker compose run --rm backup /scripts/list.sh s3

# Restore aus GDrive (z. B. Immich per restic)
docker compose run --rm backup /scripts/restore.sh gdrive latest /restore

# Restore aus Hetzner S3 (restic-Quellen: Paperless, n8n, Traefik, VMs, ...)
docker compose run --rm backup /scripts/restore.sh s3 latest /restore
```

**Immich wiederherstellen** (Dateien aus GDrive oder S3, Datenbank über die Immich-Weboberfläche):

```bash
# Dateien aus GDrive (restic):
docker compose run --rm backup /scripts/restore.sh gdrive latest /restore

# Dateien aus S3 (rclone crypt, entschlüsselt transparent):
rclone copy immich-crypt: /mnt/hdd/restore/immich
```

Danach `UPLOAD_LOCATION` auf das Restore-Verzeichnis zeigen lassen und die Datenbank über **Verwaltung → Wartung → Datenbank-Backup wiederherstellen** aus dem mitgesicherten `backups/`-Ordner einspielen (die Dump-Dateien liegen im Restore unter `<ziel>/backups/`).

**Paperless wiederherstellen:** Export aus GDrive oder S3 zurückkopieren und in einer frischen Paperless-Instanz importieren:

```bash
docker exec <paperless-webserver> document_importer <pfad-zum-export>
```

API-Tokens sind nicht im Export enthalten und müssen neu erzeugt werden.

Für `restore.sh s3` kopiert das Skript das S3-Repo zunächst in ein temporäres Verzeichnis (`RESTORE_TMP_DIR`, Default `/tmp` = Writable-Layer des Containers) und restoriert danach daraus. Bei großen Repos reicht `/tmp` oft nicht: `RESTORE_TMP_DIR=/restore/tmp` legt die Kopie auf den Host (das rw gemountete `RESTORE_DIR`), alternativ ein eigenes Volume in `docker-compose.yml` mounten. Die Dateien liegen danach unter `$RESTORE_DIR/data/...`. `list.sh s3` listet das lokale S3-Repo; auf einem neuen Host ohne lokales Repo direkt `restore.sh s3 latest /restore` ausführen.

**Nextcloud wiederherstellen:** Borg-Repo von S3 oder GDrive zurückkopieren (siehe Abschnitt "Nextcloud AIO") und Restore über die AIO-Oberfläche durchführen.

**VM-Image wiederherstellen:** qcow2 aus dem restic-Snapshot (Tag `vms`) oder direkt aus `/mnt/hdd/vm-incoming/vzdump/` auf den KVM-Host holen, Domain-XML liegt in `/mnt/hdd/vm-incoming/vm-backups/libvirt-config/` (`virsh define`). Vor dem Start Besitzer setzen, wie libvirt ihn erwartet (Ubuntu-Default: `libvirt-qemu:kvm`, siehe `dynamic_owners` in `/etc/libvirt/qemu.conf`) — über den Push gekommene Dateien sind `vmpush:vmpush`, nicht `root:root`.

### Restore-Test (monatlich, automatisiert)

`scripts/restore-check.sh` beantwortet die Frage, die ein grüner Upload-Lauf nicht beantwortet: **Kommen die Daten aus den externen Kopien zurück?** `check.sh` prüft nur die Repo-Integrität (bei S3 sogar nur das *lokale* Repo), deshalb läuft dieser Test zusätzlich — automatisch monatlich am 15. um 08:00 (`homelab-backup-restore-check.timer`), manuell jederzeit:

```bash
cd /srv/homelab/backup
docker compose run --rm backup /scripts/restore-check.sh
```

| Stufe | Prüfung | Was sie beweist |
|---|---|---|
| 1 | `restic restore latest --tag traefik --verify` aus dem **GDrive**-Repo | Echter Restore: jede restaurierte Datei wird gegen den Hash aus dem Index geprüft (`--verify`, restic ≥ 0.16) |
| 2 | `rclone check --one-way --size-only` für S3-restic-Repo, AIO-Borg (S3 **und** GDrive) und VPS-Staging | Vollständigkeit der Offsite-Kopie: jede lokale Datei ist im Ziel vorhanden und gleich groß — per LIST/HEAD, ohne Download. Belegt **keine** Byte-Integrität, dafür gibt es Stufe 3 |
| 3 | sha256-Vergleich byte-genau zurückgelesener Dateien: `RESTORE_CHECK_S3_PACKS` Datenpacks aus dem S3-restic-Repo und die statische Borg-Repo-`config` aus beiden Borg-Kopien; außerdem Readback des neuesten Immich-DB-Dumps durch `immich-crypt` | Echte Bytes über S3/GDrive und TLS zurückgelesen und gegen die lokale Quelle geprüft; beim Immich-Sample zusätzlich, dass die crypt-Passwörter in `config/rclone.conf` noch stimmen — ohne sie ist kein Immich-Restore möglich |

Stellschrauben in der `.env` (werden über `docker-compose.yml` in den Container durchgereicht): `RESTORE_CHECK_TAG` (kleinster critical-Tag für den echten Restore), `RESTORE_CHECK_S3_PACKS` (Anzahl der ~16-MiB-Packs für den Byte-Vergleich), `RESTORE_CHECK_HEAD_BYTES` (wie viel vom Immich-Dump entschlüsselt gelesen wird).

Fehlerverhalten wie bei `backup.sh`: Jede Prüfung meldet ihren Fehler einzeln (`restore check finished WITH FAILURES: <namen>`), die übrigen laufen weiter, am Ende Exit 1 → keine Frische-Metrik → `RestoreCheckTooOld`. Deaktivierte Ziele (`BACKUP_TARGET_*`) sind kein Fehler und werden still übersprungen. Die Namen der Failure-Einträge und ihre Bedeutung stehen in der Störungs-Tabelle im Monitoring-Abschnitt.

**Tiefer Restore-Test aus der S3-Kopie (quartalsweise, manuell):** Stufe 2 belegt die Vollständigkeit der S3-Kopie und Stufe 3 die Lesbarkeit echter Bytes daraus — aber dass sich aus ihr ein kompletter Snapshot rekonstruieren lässt, prüft nur der echte Weg. Deshalb zusätzlich quartalsweise (und nach größeren Änderungen) manuell:

```bash
cd /srv/homelab/backup
docker compose run --rm backup /scripts/restore.sh s3 latest /restore
ls -la /mnt/hdd/restore/data/        # RESTORE_DIR aus der .env
docker compose run --rm backup /scripts/restore.sh s3 latest /restore /data/traefik
```

`restore.sh s3` kopiert das Repo erst in ein temporäres Verzeichnis (`RESTORE_TMP_DIR`, Default `/tmp` im Container — für große Repos auf `/restore/tmp` setzen) und restauriert daraus; das lädt das **gesamte** Repo herunter, ist also nichts für einen Monats-Job. Automatisiert wird dieser Weg bewusst nicht, und `restic` darf auch für Tests **nie** direkt gegen die S3-Remote laufen (`restic -r rclone:hetzner:…`): restic legt Lock-Dateien an, die mit Object Lock 30 Tage unlöschbar im Bucket landen würden.

**Ebenfalls manuell und zu protokollieren** (Datum, Prüfer, Ergebnis — Hiscox CyberClear): Borg-Restore über die AIO-Oberfläche, Paperless-`document_importer`, VM-Rebuild (`virsh define` + Disk zurück) und der VPS-Neuaufbau.

### STRATO-VPS: Pull-Backup und Recovery (Entscheidung 30.12.2026, Job seit 31.12.)

Für den STRATO-VPS (Webserver/Docker) ist keine Disk-Image-Sicherung vorgesehen. Recovery-Grundlage sind die extern kopierten DB-Dumps:

- **Ghost:** MySQL-Dump aus `offenba/backup` (stack-eigener Nightly-Job auf dem VPS) plus `ghost-content/`
- **Umami:** Postgres-Dump on-demand per SSH + `docker exec` durch `vps-backup.sh`
- **Stack-Neubau:** zusätzlich Docker Compose und `.env`; die echte `.env` wird nicht ins Repo committed

**Pull-Modell (`scripts/vps-backup.sh`, täglich 05:00):** Die Backup-VM holt die Daten per SSH/rsync vom VPS und kopiert sie per rclone in das Präfix `strato/` des Backup-Buckets (`VPS_S3_PATH`, Ziel in `lib.sh` komponiert, von `init.sh` geprüft, von `restore-check.sh` verglichen). **Auf dem VPS liegen keine Backup-Credentials** — der SSH-Key ist dort per `authorized_keys` (`restrict`, `from=`, optional Forced Command) beschränkt (Setup: `ssh/README.md`). Das Staging (`VPS_STAGING_DIR`) spiegelt den aktuellen Stand (`rsync --delete`); S3 bleibt append-only (`rclone copy` ohne `--delete`, Object-Lock-Header). **Ein Bucket, vier Präfixe** (Entscheidung 01/2027): Lock, Default-Retention und Lifecycle sind Bucket-Eigenschaften, Hetzner-Keys gelten projektweit für alle Buckets des Projekts — ein eigenes VPS-Bucket hätte also weder Härtung noch Rechte getrennt, nur die Loss-Dimension bei einem Lösch-Unfall verkleinert. Die bleibt bewusst gemeinsam, weil auf den Lock-Bucket ohnehin ausschließlich `rclone copy` ohne `--delete` gehört und die Präfixe verschieden sind (`strato/` darf nicht in `restic/` übergehen). Wer die Loss-Dimension trennen will: zweites Bucket mit **denselben** drei Härtungsschritten anlegen und `VPS_S3_PATH` auf dessen S3-Namen setzen. Bucket-Anforderungen: Object Lock COMPLIANCE (mind. 30 Tage) **bei Erstellung**, Default-Retention und Lifecycle-Regel (Abschnitt „S3-Bucket härten"), Bucket-Management über das Admin-Konto (Console, domain-unabhängige 2FA). Der Backup-Key hat bei Hetzner standardmäßig Lese- **und** Schreibrechte auf alle Buckets des Projekts — Least Privilege nur per separatem Projekt oder getesteter Bucket Policy. Der gleiche Hetzner-Account teilt das 1-TB-Inklusivkontingent über alle Buckets.

Einrichtung: `.env`-Variablen `VPS_STRATO_SSH`, `VPS_STRATO_STACK_DIR`, `VPS_STRATO_SYNC_PATHS`, `VPS_UMAMI_DB_CONTAINER`/`-USER`, `VPS_STAGING_DIR` setzen, optional `VPS_RCLONE_BWLIMIT` (überschreibt `RCLONE_BWLIMIT` nur in diesem Job — der Pull teilt sich Uplink und Backup-HDD mit dem Hauptlauf); SSH-Key + known_hosts nach `config/ssh-vps/` (gitignored); VPS-Präfix im gehärteten Bucket nutzen (Lock/Retention/Lifecycle sind Bucket-Eigenschaften, Abschnitt „S3-Bucket härten"); Timer enablen. Frische-Metrik `vps_backup_last_success_timestamp_seconds` + Alerts `VpsBackupTooOld`/`VpsBackupNeverRan`; die Offsite-Vollständigkeit des Stagings prüft `restore-check.sh` (`offsite-vps-s3`).

**Recovery auf einem neu installierten VPS:** Docker/Compose bereitstellen, Stack-Dateien (Compose, `.env`, `ghost-content/`) aus `<Bucket-ID>/strato/` zurückholen, Ghost-MySQL-Dump einspielen, Umami-Postgres-Dump einspielen, Stack starten. Die Rücklesbarkeit der Kopie belegt `restore-check.sh`; der **End-to-End-Neuaufbau** auf einem frischen VPS ist damit nicht getestet und muss einmal manuell durchgespielt und dokumentiert werden (Hiscox).

**Relay-VPS (UpCloud, Traefik + WireGuard):** kein eigener Pull-Job — der Relay hängt als Gruppe `[vps]` im Ansible-Export (`host_vars/relay.yml.example`): `/etc/wireguard` (**WG-Private-Keys!**), Traefik-Config/Compose. Läuft über die bestehende Kette restic → beide Ziele. Export-User mit sudo statt root-SSH (öffentlich erreichbarer Host), siehe `ssh/README.md`.

## Konfiguration

| Datei | Zweck |
|---|---|
| `.env` | Ziel-Schalter (`BACKUP_TARGET_*`), Pfade, HDD-Mounts, S3-Remote, Retention, `RESTORE_CHECK_*` (aus `.env.example` kopieren, gitignored) |
| `config/rclone.conf` | Remotes `gdrive`, `hetzner` und `immich-crypt` (gitignored, nie committen) |
| `config/restic-password` | restic-Passwort (gitignored, im Passwort-Manager sichern!) |
| `config/excludes/*.txt` | restic-Exclude-Dateien pro Quelle |
| `monitoring/s3-lifecycle.json` | Lifecycle-Regel für beide Object-Lock-Buckets (einmalig per AWS CLI anwenden, Abschnitt „S3-Bucket härten") |
| `monitoring/prometheus-alerts.yml` | Alert-Regeln für alle Stufen-Metriken |
| `monitoring/qcow2-metrics.sh` | Cron auf dem KVM-Host: qcow2-Größen in den textfile collector |
| `monitoring/staging-metrics.sh` | Cron auf dem Docker-Host: Staging-Größen in den textfile collector |

## Hinweise

- **Immich:** `thumbs/` und `encoded-video/` werden ausgeschlossen (werden von Immich neu generiert). `IMMICH_DATA` auf das gesamte `UPLOAD_LOCATION` auf der HDD zeigen lassen. Die DB-Dumps erzeugt Immich selbst (Database Dump Settings, täglich/keep 30) in `UPLOAD_LOCATION/backups`; sie gehen mit den Fotos auf **alle aktivierten Ziele**. Keine DB-Container-Variablen und kein docker.sock mehr nötig.
- **Immich auf S3:** verschlüsselte Datei-Kopie per rclone crypt (`immich-crypt`), kein restic und kein Staging-Repo (Fotos sind vorkomprimiert, Dedup bringt nichts). Historie entsteht serverseitig über Object-Lock-Versionen (30 Tage); Snapshot-Semantik gibt es nur im GDrive-restic. Restore: `rclone copy immich-crypt: <ziel>`. Die Lifecycle-Regel löscht ersetzte Versionen erst nach 35 Tagen (`NoncurrentDays`), diese Historie bleibt also erhalten — `NoncurrentDays` nie unter `S3_OBJECT_LOCK_DAYS` + Puffer setzen.
- **GDrive-Tagesquota:** **Zwei verschiedene Kontingente** — die Upload-*Menge* (~750 G/Tag) und das *Request*-Kontingent des geteilten rclone-OAuth-Clients (`googleapi: Error 403: User rate limit exceeded`), an dem der Erstlauf meist vorher scheitert. Der Erstlauf überträgt alle Quellen je Ziel; die Uploadquote kann das auf zwei Nächte verteilen. restic setzt im Folgelauf nahtlos fort; dafür `RCLONE_BWLIMIT` passend setzen. **Erstlauf nicht per Unit fahren:** `TimeoutStartSec=7h` gilt auch für `systemctl start homelab-backup.service` — der Lauf würde am ersten Tag gekillt. Stattdessen `homelab-backup.timer` stoppen und `docker compose run --rm backup /scripts/backup.sh` in `tmux`/`screen` laufen lassen; dabei entstehen keine Metriken und damit auch keine Fehlalarme. Läuft der Erstlauf doch per Unit, melden `BackupRunningTooLong` (Start ohne Erfolg > 7 h) und danach `BackupTooOld`. `RCLONE_BWLIMIT` ist eine Rate, kein Tagesbudget; „kein Limit“ wird als `off` übergeben (rclones eigene Schreibweise — ein leerer Wert in der Env ist für rclone ein Fehler), und `--max-transfer` ist bewusst nicht gesetzt, weil ein harter Abbruch mitten im restic-Lauf zu `note_failure` führen würde. Für den VPS-Pull gibt es ein eigenes Limit (`VPS_RCLONE_BWLIMIT`), damit der Job den Uplink nicht zusätzlich zum Hauptlauf beansprucht.
- **Nextcloud:** ausschließlich über das AIO-Borg-Repo (`AIO_BORG_DIR=/mnt/hdd/borg`, Borg-Layout per `ls -la` bestätigt: `config`, `data/`, `index.N`, `hints.N`, `integrity.N`, `nonce`, `README`); kein separater restic-Data-Mount. `backup.sh` prüft zusätzlich die **Frische** des Borg-Repos → `aio-borg-stale`, wenn keine Datei jünger als 2 Tage ist. AIO schreibt bei jedem Lauf `index.N`/`hints.N`/`integrity.N`/`nonce`; fällt der AIO-Zeitplan aus, würde der Stack sonst still eine uralte Kopie auf beide Offsite-Ziele schieben, während alles grün aussieht (Realbeispiel 01/2027: letzter AIO-Stand 13.12., entdeckt erst beim Inventar — AIO-UI Port 8080 > Backup & update prüfen). **Zwei Einschränkungen** (Details in „Coverage"): AIO sichert zwar das Datadir `/mnt/ssd/ncdata` mit (außer bei einer `.noaiobackup`-Datei darin), aber **keine** per External-Storage-App eingebundenen Ordner — `/mnt/hdd/ncexternal` braucht eine eigene Quelle, wenn es offsite soll.
- **GDrive-Layout ist asymmetrisch zu S3:** Auf S3 sind `restic/`, `immich/` und `nextcloud-aio-borg/` Geschwisterpräfixe im Bucket; auf GDrive ist das restic-Repo die Wurzel `<RCLONE_PATH>` und die Borg-Kopie liegt **verschachtelt** in `<RCLONE_PATH>/nextcloud-aio-borg` (`AIO_BORG_GDRIVE_REMOTE` in `scripts/lib.sh`). Kein Konflikt — restic und `prune.sh` fassen den Ordner nicht an — aber `rclone size gdrive:<RCLONE_PATH>` zählt beides, und ein `rclone purge` auf den Repo-Root würde die Borg-Kopie mitlöschen. Pfad nicht nachträglich ändern (Neu-Upload von TB-Daten).
- **`config/rclone.conf` ist read-only gemountet, rclone kann trotzdem speichern:** rclone schreibt die Config atomar, indem es die **vorhandene Datei umbenennt** — auf einem Bind-Mount (Mountpoint) unmöglich, egal ob `ro` oder `rw` (`Failed to save config after 10 tries: … device or resource busy`). `lib.sh` kopiert die Config deshalb pro Lauf auf `/dev/shm/rclone.conf.$$` (`/tmp`, falls kein tmpfs; Modus 600) und biegt `RCLONE_CONFIG` dorthin um: erneuerte Access-Token lassen sich zurückschreiben (auch in restics `rclone:`-Backend), die Config im Repo bleibt unverändert und wird aus dem Container nie beschrieben. `/dev/shm` ist im Container tmpfs — die Kopie liegt im RAM und verschwindet mit dem Container; bewusst kein `TMPDIR` und keine `.env`-Variable, damit ein Secret nicht auf einen Host-Bind-Mount wandern kann. Ein von Google *rotierter* Refresh-Token würde so nicht dauerhaft übernommen — für einen Web-OAuth-Client rotiert Google ihn nicht. Treten irgendwann doch Token-Fehler auf: `rclone config` einmal auf dem Host laufen lassen (schreibt die frische `token`-Zeile in die Datei im Repo).
- **`config/excludes/immich.txt` wird von zwei Engines gelesen:** restic (Tag `immich`, Flag `--exclude-file`) und rclone (crypt-Kopie, Flag **`--exclude-from`**) — `--exclude-file` existiert bei rclone nicht und lässt den Lauf mit `unknown flag` abbrechen. Beide verstehen `**/<dir>/**`-Globs, aber die Semantik unterscheidet sich im Detail — keine Engine-spezifischen Sonderformen einbauen, sonst greift der Exclude bei einem der beiden Wege nicht mehr.
- **VM-Image-Dumps:** `libvirt-vm-backup.sh` schreibt `qemu-img`-Ausgaben als `*.partial` und benennt sie erst nach Erfolg um (ein abgebrochener Dump hinterlässt sonst eine unvollständige `.qcow2`, die später als fertiger Dump gesichert würde), und legt während des Laufs `scratch-<vm>/` an. Drei Sicherungen: Timer um 00:30 (statt 02:00), der Guard in `backup.sh` (`find /data/vms -maxdepth 2 -mmin -$VM_DUMP_QUIET_MINUTES` — `-maxdepth 2`, weil die mtime eines `scratch-<vm>/`-Verzeichnisses sich nicht ändert, während in die `.scratch`-Dateien darin geschrieben wird) und `config/excludes/vms.txt` für `scratch-*`/`*.partial`-Reste nach einem Host-Absturz. Feuert der Guard, wird der Tag `vms` übersprungen und `vm-dump-laeuft` gemeldet. **Voraussetzung:** `rsync -a` erhält die mtimes vom KVM-Host, und beide Hosts brauchen NTP — bei Clock-Skew ist der Guard zu lasch oder zu streng. Dauern die Dumps regelmäßig länger als bis 03:00, Timer vorverlegen statt `VM_DUMP_QUIET_MINUTES` zu erhöhen. Ein **fehlendes oder leeres** `/data/vms` bleibt dagegen absichtlich still (`vms` ist optional, weil `DUMP_IMAGES=no` ein gültiger Zustand ist) — auffallen würde das über `VmDumpTooOld` auf dem KVM-Host oder spätestens beim Restore.
- **Hetzner S3 / Object Lock:** Bucket **bei Erstellung** mit Object Lock anlegen, danach Default-Retention COMPLIANCE (mind. 30 Tage) und Lifecycle-Regel setzen und gegenprüfen — kompletter Ablauf im Abschnitt „S3-Bucket härten". Kein clientseitiges Prune/Löschen auf dem Lock-Bucket, und **nie** `rclone sync --delete`/`purge`/`delete`: ein DELETE ohne Version-ID erzeugt nur einen Delete-Marker und meldet Erfolg, während die gesperrten Daten liegen bleiben und der Restore bricht. Bucket-Management nur über das Admin-Konto (Console, domain-unabhängige 2FA) bzw. ein separates Projekt. **Achtung Rechte:** Hetzner-S3-Keys gelten standardmäßig projektweit für alle Buckets mit Lese- und Schreibrechten — „Backup-Key nur upload/read" entsteht nicht von selbst, sondern nur per separatem Projekt oder getesteter Bucket Policy (Beispiel im Abschnitt „S3-Bucket härten"). Die garantierte Löschsperre bleibt COMPLIANCE. Der Bucket wächst append-only (Lifecycle räumt nur ersetzte Versionen und Multipart-Reste auf); Verbrauch manuell mit `rclone size` prüfen. Die Skripte setzen Object-Lock-Header (`S3_OBJECT_LOCK_DAYS=30`, muss zur Bucket-Default-Retention passen), damit rclone beim Upload auch Content-MD5 mitschickt — `disable_checksum` in der rclone-Remote deshalb niemals setzen.
- **Lokales S3-restRepo:** wächst, weil dort kein Prune läuft. Es enthält **nicht** die Immich-Fotos (die gehen per rclone crypt direkt nach S3), also im Wesentlichen Paperless/n8n/Traefik/VM-Config/VM-Dumps. VM-Image-Dumps sind optional (`DUMP_IMAGES=no` als Standard); Config-Exporte sind klein. Wachstum sichtbar machen: `monitoring/staging-metrics.sh` per Host-Cron (`backup_staging_bytes{path}`) plus Alert `BackupStagingOutgrowsDisk`.
- **VM-Config-Exporte** können Secrets enthalten (`.env`-Dateien, App-Configs mit Passwörtern). Der Export auf dem Host sollte mit `chmod 700`/`600` laufen; restic verschlüsselt client-seitig, aber der Staging-Bereich auf dem Host ist Klartext.
- **Berechtigungen (uid/gid)** bleiben beim Ansible-Export erhalten (`rsync -a` über `synchronize` als root). Beim Restore `tar --numeric-owner -p` bzw. `restic restore` als root verwenden.
- **Restore-Tests** laufen automatisiert monatlich über `scripts/restore-check.sh` (GDrive-Restore mit `--verify`, Offsite-Vollständigkeit von S3-restic/AIO-Borg/VPS-Staging, Byte-Vergleich aus S3, immich-crypt-Readback) — siehe Abschnitt „Restore-Test". Manuell und zu protokollieren bleiben die app-seitigen Wiederanläufe: Borg-Restore über die AIO-Oberfläche, Paperless-`document_importer`, VM-Rebuild und VPS-Neuaufbau (Hiscox CyberClear).
