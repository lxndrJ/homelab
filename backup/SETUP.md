# Setup — linearer Fahrplan (zwei Hosts)

Dieses Dokument ist der **Einrichtungsweg**: Schritt für Schritt, mit den
Install-Skripten für die mechanischen Teile. Die [`README.md`](README.md) ist
das Referenzwerk (Architektur, Entscheidungen, Betrieb, Monitoring, Restore) —
hier steht nur, was man in welcher Reihenfolge tut, mit Verweisen auf die
Details.

| Host | Rolle | Install-Skript |
|---|---|---|
| `thebigbang` | KVM/libvirt: VM-Dumps (00:30) + Push (02:00) | [`install/kvm-host.sh`](install/kvm-host.sh) |
| `nextcloud` | App- **und** Backup-Host: Push-Ziel, restic/rclone-Stack, Ansible-Export | [`install/backup-host.sh`](install/backup-host.sh) |

**Die Skripte:** POSIX-sh, idempotent (mehrfach laufen lassen ist unkritisch),
`-n` = Dry-Run (zeigt alles, ändert nichts), `-e` = Timer enablen. Sie legen
Verzeichnisse an, kopieren Units/Timer (Repo-Pfad ≠ `/srv/homelab` wird beim
Kopieren ersetzt), schreiben Env-Overrides als Drop-in `10-install.conf` und
installieren die Crons. Env-Overrides werden in den Drop-in **gemerged** — erneute Läufe (z. B. nur mit `-e`) behalten frühere Overrides wie `PUSH_TARGET`. **Secrets, `.env` und SSH-Keys fassen sie nie an**
(`.env` wird nur gelesen; `PUSH_PUBKEY` wird als Env übergeben). Timer werden
ohne `-e` bewusst **nicht** enabled — die Erstläufe sind manuell (unten).

---

## Schritt 0 — Voraussetzungen (beide Hosts)

```bash
# Repo auf beiden Hosts nach /srv/homelab (oder Pfad beim Aufruf beachten -
# die Skripte leiten ihn aus ihrem eigenen Speicherort ab):
git clone <repo-url> /srv/homelab && cd /srv/homelab   # main nach Merge von PR #19

# thebigbang:
sudo apt install -y libvirt-clients qemu-utils rsync util-linux openssh-client prometheus-node-exporter
# nextcloud:
sudo apt install -y rsync util-linux ansible prometheus-node-exporter   # docker: README "Voraussetzungen"
```

## Schritt 1 — `thebigbang`: Push-Key + Installation

```bash
cd /srv/homelab
# Push-Key erzeugen (privat bleibt auf thebigbang; der Public-Teil geht nach nextcloud):
sudo ssh-keygen -t ed25519 -f /root/.ssh/id_ed25519_vmpush -N '' -C 'vm-push@thebigbang'
sudo cat /root/.ssh/id_ed25519_vmpush.pub        # -> gleich als PUSH_PUBKEY verwenden

# Dry-Run, dann echt (PUSH_TARGET = IP oder aufloesbarer Name von nextcloud):
sudo sh backup/install/kvm-host.sh -n
sudo PUSH_TARGET=vmpush@10.99.20.78 sh backup/install/kvm-host.sh
```

Das Skript installiert `homelab-vm-dump` (täglicher Config-Export),
`homelab-vm-dump-images` (monatliches Image-Vollbackup, 1. um 18:00) und
`homelab-vm-push` (Service+Timer je Einheit, **nicht** enabled), legt
`/srv/vm-backups/libvirt-config` + `/srv/vzdump` an (warnt, wenn `DUMP_DIR`
auf dem Root-FS liegt — es gehört auf die dedizierte LV, README „LVM-Layout")
und den qcow2-Metriken-Cron.

## Schritt 2 — `nextcloud`: `.env`, Verzeichnisse, Push-User, Units

```bash
cd /srv/homelab/backup
cp .env.example .env
# Werte setzen: README "Konkrete .env-Werte" (gegen das echte Inventar geprueft).
# VM_CONFIG_DIR/VM_BACKUP_DIR zeigen auf /mnt/hdd/vm-incoming/... (Defaults passen).

cd /srv/homelab
# Dry-Run, dann echt - mit dem Public Key aus Schritt 1 und der LAN-IP von thebigbang:
sudo sh backup/install/backup-host.sh -n
sudo PUSH_PUBKEY='ssh-ed25519 AAAA... vm-push@thebigbang' \
     PUSH_FROM_IP=10.99.50.100 \
     PAPERLESS_CONTAINER=paperless-webserver-1 \
     sh backup/install/backup-host.sh
```

Das Skript legt die Staging-/Restore-/Push-Verzeichnisse aus der `.env` an,
richtet `vmpush` ein (Login-Shell `/bin/sh` — **nicht** `nologin`, sonst
„This account is currently not available." bzw. rsync „protocol version
mismatch"; Forced Command `rrsync`, `restrict`, `from=`), installiert die
Backup-/Ansible-Units+Timer (nicht enabled) und die Crons (staging-metrics,
paperless-export). Secrets (`config/restic-password`, `config/rclone.conf`)
bleiben manuell — Schritt 4.

## Schritt 3 — `thebigbang`: Verbindung testen, erster Dump + Push, Timer

```bash
# known_hosts (StrictHostKeyChecking=yes in vm-push.sh):
ssh-keyscan -H 10.99.20.78 | sudo tee -a /root/.ssh/known_hosts
# Auth-Test: erwartet wird eine rrsync-ABWEISUNG ('true' ist kein rsync-Kommando)
# - sie beweist Key+Forced Command. 'Permission denied (publickey)' waere ein Fehler:
sudo ssh -i /root/.ssh/id_ed25519_vmpush vmpush@10.99.20.78 true

# 1) Config-Export MANUELL (dauert Sekunden; taeglicher Job):
sudo systemctl start homelab-vm-dump.service
journalctl -u homelab-vm-dump.service -n 20 --no-pager

# 2) Erstes Image-Vollbackup MANUELL (dauert: 4 laufende VMs, LIVE_BACKUP+FREEZE;
#    Budget 4h). Ohne diesen Lauf bleibt vm_images_last_success leer und
#    VmImagesNeverRan feuert - der Timer laeuft sonst erst am 1. des Monats:
sudo systemctl start homelab-vm-dump-images.service
journalctl -u homelab-vm-dump-images.service -f
du -sh /srv/vzdump && ls -lh /srv/vzdump
#   -> S notieren! Gemessen 01/2027: S=281G -> Spiegel (2S=562G) passt NICHT
#      in 466G: PURGE_AFTER_PUSH=yes setzen (sudo PURGE_AFTER_PUSH=yes sh
#      backup/install/kvm-host.sh) oder lvextend -r -L +250G (README "Groessenregel").
#      Keine *.partial/scratch-* Reste; 4 Dumps + libvirt-config-Export.

# 3) Erster Push (flock serialisiert, falls der Dump noch laeuft):
sudo systemctl start homelab-vm-push.service
journalctl -u homelab-vm-push.service -n 30 --no-pager   # "push ok: ..."

# Kontrolle auf nextcloud:
ls -lh /mnt/hdd/vm-incoming/vzdump/ /mnt/hdd/vm-incoming/vm-backups/libvirt-config/

# Alles gruen -> Timer scharf (Config-Export 00:30 taeglich, Image-Vollbackup
# 1. um 18:00, Push 02:00 taeglich + 1. um 21:00):
sudo systemctl enable --now homelab-vm-dump.timer homelab-vm-dump-images.timer homelab-vm-push.timer
systemctl list-timers 'homelab-*'
# Hinweis: list-timers zeigt pro Timer nur den NAECHSTEN Treffer - der Push-Timer
# hat zwei OnCalendar=-Zeilen (02:00 taeglich, 21:00 am 1.). Beide pruefen:
systemctl cat homelab-vm-push.timer | grep OnCalendar
```

Fehlerbilder (nologin, publickey, Fremd-rsync, …): README „VM-Daten auf den
Backup-Host schieben → Fehlerbilder".

## Schritt 4 — `nextcloud`: Secrets, Buckets, App-Dumps, erster Backup-Lauf

Reihenfolge ist Pflicht (Buckets **vor** dem ersten Upload, sonst landen
Objekte ohne Object Lock im Bucket):

1. **Secrets**: `backup/config/restic-password` + `backup/config/rclone.conf`
   aus den `.example`-Vorlagen, `chmod 600` — README „Setup auf dem Backup-Host".
   Ohne restic-Passwort ist kein Restore möglich; die Datei nie löschen.
2. **S3-Bucket anlegen + härten** — README „S3-Bucket härten": per
   `mc` im Docker (`docker pull minio/mc`), Object Lock **bei der
   Erstellung** (die Hetzner Console kann das nicht), DefaultRetention
   COMPLIANCE 30 Tage, Lifecycle per `monitoring/s3-lifecycle.json`,
   Lösch-Smoke-Test mit `--version-id`. **Ein** Bucket genügt — die vier
   Ziele sind Präfixe darin (`restic/`, `nextcloud-aio-borg/`, `immich/`,
   `strato/`) und Lock/Retention/Lifecycle wirken bucket-weit, der VPS-Präfix
   ist damit automatisch genauso Lock-only (README 'VPS-Backup', Entscheidung
   01/2027).
   Danach die **S3-Namen** abfragen, die der Key wirklich sieht, und in
   `.env`/`rclone.conf` eintragen: bei in der Console angelegten Buckets ist
   das die **generierte Bucket-ID**, nicht der dort vergebene Name
   (`docker compose run --rm --entrypoint sh backup -c 'rclone lsd hetzner:'`;
   falscher Name antwortet als `403 AccessDenied`, nie als `NoSuchBucket`).
3. **App-seitige Dumps** (der Stack macht keine docker-exec-Dumps):
   Immich → Database Dump Settings (02:00, keep 30); Paperless-Cron 01:00
   (hat das Skript mit `PAPERLESS_CONTAINER` installiert); AIO-Borg-Uhrzeit
   so, dass es **vor 02:00 fertig** ist.
4. **Bauen + initialisieren**:
   ```bash
   cd /srv/homelab/backup
   docker compose build
   docker compose run --rm backup /scripts/init.sh
   ```
   `init.sh` prüft beide Remote-Roots **und** alle Zielpfade, bevor Daten
   fließen: liegt am Zielpfad ein gleichnamiges Objekt (in der Console
   angelegter „Ordner“ ohne schließenden `/`), bricht später jeder
   `rclone copy` mit `is a file not a directory`. Fehlerbilder und Fixes:
   README „Betrieb → Fehlerbilder aus dem Log“.
5. **Alerts**: `monitoring/prometheus-alerts.yml` in Prometheus einbinden
   (README „Monitoring → Einrichtung").
6. **Ersten Backup-Lauf MANUELL in tmux/screen** (nicht per Timer/Unit —
   `TimeoutStartSec=7h` gilt auch für `systemctl start`, und der
   GDrive-Erstupload kann wegen Tagesquota mehrere Nächte brauchen):
   ```bash
   tmux new -s backup
   cd /srv/homelab/backup && docker compose run --rm backup /scripts/backup.sh
   ```
   Der Erstlauf scheitert häufig am GDrive-**Request**-Kontingent
   (`User rate limit exceeded`), nicht an der Bandbreite: Lauf am nächsten
   Tag erneut starten (restic/rclone setzen fort) oder eigenen
   OAuth-Client in die `gdrive`-Remote eintragen — README „GDrive-Kontingent
   im Erstlauf“.
7. **Timer scharf** — Skript erneut mit `-e` (idempotent) oder direkt:
   ```bash
   sudo sh backup/install/backup-host.sh -e
   systemctl list-timers 'homelab-*'
   ```
   `homelab-vps-backup.timer` wird nur enabled, wenn `VPS_STRATO_SSH` in der
   `.env` gesetzt ist (leer = stiller Skip).

## Schritt 5 — Nachweis

- Am Morgen nach dem ersten Nachtlauf: `journalctl -u homelab-backup.service`
  grün, `.prom`-Dateien in `/var/lib/prometheus/node-exporter/` aktuell,
  keine Alert-Feuer.
- `backup/monitoring/host-inventory.sh` auf **beiden** Hosts laufen lassen
  (read-only; vergleicht Pfade/Mounts/Units/Crons mit dem Repo).
- Restore-Beweis: `restore-check` läuft automatisch am 15. um 08:00 — oder
  einmal manuell vorziehen (`homelab-backup-restore-check.service`).

---

## systemd in 60 Sekunden (die wichtigen Befehle)

```bash
sudo systemctl start homelab-vm-dump.service     # oneshot: laeuft SOFORT einmal
                                                 # (Image-Vollbackup: homelab-vm-dump-images.service, Timer nur am 1.)
sudo systemctl enable --now homelab-backup.timer # Timer: ab jetzt nach Zeitplan
systemctl list-timers 'homelab-*'                # wann laeuft was als naechstes
systemctl status homelab-backup.service          # letzter Lauf, Exit-Code
journalctl -u homelab-backup.service -f          # Live-Log (auch vergangener Laeufe: -n 200)
sudo systemctl edit homelab-backup.service       # Drop-in fuer Env-Overrides
sudo systemctl daemon-reload                     # nach Aenderungen an Unit-Dateien
```

- **Service vs. Timer:** die Services sind `Type=oneshot` (ein Lauf, dann
  Ende). Der **Timer** löst sie nach Zeitplan aus (Timeline: README
  „Timeline"). `start` = sofort manuell, `enable --now` am Timer = Zeitplan
  scharf. Einen oneshot-Service zu `enable` ist sinnlos — er hat keinen
  Dauerdienst.
- **Timeouts:** jede Unit trägt `TimeoutStartSec` (Budget = flock-Wartezeit +
  Laufzeit). `RuntimeMaxSec` wirkt bei oneshot **nicht**. Hänger werden also
  beendet, die Frische-Metrik bleibt aus → Alert. Details: README
  „Automatisierung".
- **Serialisierung:** backup/check/prune/restore-check teilen sich
  `flock /run/lock/homelab-restic.lock`, vm-dump/vm-push teilen sich
  `homelab-vm-dump.lock` — Überlappungen warten statt zu kollidieren.
- **Erstläufe immer manuell** (Schritt 3/4): beobachten, Fehlerbilder lesen,
  dann erst Timer.
