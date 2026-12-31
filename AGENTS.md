# AGENTS.md

Ops-Repo für ein Homelab: POSIX-sh-Skripte, ein Ansible-Playbook, systemd-Units, Docker Compose. **Kein Anwendungscode, kein CI, keine Tests, kein Lint, kein Build.** Details stehen in `backup/README.md` und `ansible/README.md`.

## Drei Ausführungsumgebungen — nicht verwechseln

- **Backup-Container** (Alpine, Basis `restic/restic:0.17.3`): die meisten `backup/scripts/*.sh`. Skripte sind nach `/scripts` bind-gemountet → edits wirken ohne Rebuild. Aufruf: `cd backup && docker compose run --rm backup /scripts/<name>.sh`.
- **KVM/libvirt-Host**: `backup/scripts/libvirt-vm-backup.sh`, `backup/scripts/create-vm-from-base.sh`, `backup/monitoring/qcow2-metrics.sh` (brauchen `virsh`/`qemu-img` — im Container nicht vorhanden).
- **Backup-Host (Ansible)**: `ansible/site.yml` sammelt VM-Configs per SSH als root nach `/srv/vm-backups/ansible/<vm>`.

## Änderungen verifizieren (manuell, da kein CI)

```sh
for f in backup/scripts/*.sh backup/monitoring/*.sh; do sh -n "$f"; done
(cd backup && docker compose config >/dev/null)
(cd ansible && ansible-playbook --syntax-check -i inventory.ini.example site.yml)
python3 -m json.tool backup/monitoring/s3-lifecycle.json >/dev/null
python3 -c 'import yaml,sys; yaml.safe_load(open("backup/monitoring/prometheus-alerts.yml")); print("alerts ok")'
```

shellcheck ist im Repo nicht konfiguriert. `docker compose config` braucht Docker-Berechtigung auf dem jeweiligen Host; die YAML-/JSON-Prüfungen oben sind der Ersatz, wenn `docker` nicht verfügbar ist.

## Shell-/Ansible-Stil

- Alle Skripte sind `#!/bin/sh` (BusyBox/Alpine) — **keine Bashismen** (Arrays, `[[ ]]`, `local` in Bash-Form usw.).
- `$extra` (backup.sh) sowie `$S3_LOCK_FLAGS` und `$RCLONE_NET_FLAGS` (lib.sh) sind **absichtlich** unquoted (Word-Splitting, im Code kommentiert) — nicht "reparieren".
- `while read`-Schleifen **nie** am Ende einer Pipeline schreiben (`find … | while read`): die Schleife läuft dann in einer Subshell, Änderungen an `FAILURES`/`note_failure` gehen verloren. Liste in eine Datei und mit `done < "$datei"` lesen (so in `restore-check.sh`).
- `failed_when: false` bei den `/etc`-Syncs in `site.yml` ist Absicht: nicht jede VM hat alle Pfade.

## Design-Zwänge — nicht brechen

- Beide Backup-Ziele (Google Drive + Hetzner S3) bekommen **alle** Quellen (restic-Repos über `backup_source_all` in `backup.sh`, AIO-Borg-Kopie auf beide Ziele). Ziele sind per `.env` einzeln abschaltbar (`BACKUP_TARGET_GDRIVE`/`BACKUP_TARGET_S3`, alles außer „yes" = aus, z. B. wenn das GDrive-Kontingent endet). Deaktivierte Ziele sind **kein Fehler**: Skripte überspringen sie still, `note_failure` darf dafür nicht feuern. Sind beide Ziele aus, bricht `require_backup_target` (lib.sh) mit `die` ab. Die Schalter müssen in `docker-compose.yml` unter `environment:` durchgereicht werden — sonst erreichen sie den Container nie.
- **DB-Backups machen die Apps selbst, nicht der Stack**: Immich erzeugt seine Dumps eingebaut (Database Dump Settings: täglich, keep 30, in `UPLOAD_LOCATION/backups`), Paperless per `document_exporter`-Host-Cron (`PAPERLESS_EXPORT_DIR`). Es gibt **kein docker-exec** im Stack, der Container bekommt **kein docker.sock**. `backup.sh` prüft nur die Frische dieser Dumps (`dir_has_recent_file`, 2 Tage) — fehlt/zu alt = `note_failure` (`immich-db-dump`, `paperless-export`).
- **Immich geht nicht über das restic-Staging nach S3**, sondern per `rclone copy` über die crypt-Remote `immich-crypt` direkt auf den Object-Lock-Bucket (Fotos sind vorkomprimiert: kein Dedup-Gewinn, Staging würde die HDD doppelt belegen). Alle anderen Quellen weiter über das lokale restic-Staging-Repo. Die crypt-Passwörter stehen in `config/rclone.conf` — ohne sie kein Immich-Restore aus S3.
- Hetzner S3 hat Object Lock COMPLIANCE: auf dem S3-Repo **niemals clientseitig prune/forget/löschen**; das lokale Repo (`S3_LOCAL_REPO`) wächst append-only. `prune.sh` darf nur das GDrive-Repo anfassen.
- **Delete-Marker-Falle:** Bei Hetzner erzeugt ein `DELETE` ohne Version-ID auch im COMPLIANCE-Modus einen Delete-Marker und meldet **Erfolg** (Hetzner-FAQ, Scenario 4). `rclone sync --delete`, `rclone purge` und `rclone delete` laufen auf dem Lock-Bucket also scheinbar fehlerfrei, die Daten bleiben physisch, sind aber über den normalen Pfad nicht mehr sichtbar → Restore bricht. Auf die S3-Ziele gehört ausschließlich `rclone copy` ohne `--delete`. Ein Lösch-Nachweis muss mit `--version-id` geführt werden, sonst beweist er nichts.
- **Rechte bei Hetzner S3**: Jedes Key-Paar gilt standardmäßig projektweit für **alle** Buckets — mit Lese- *und* Schreibrechten (kein IAM). „Backup-Key nur upload/read" ist deshalb keine gegebene Eigenschaft, sondern braucht ein separates Projekt oder eine Bucket Policy (Hetzner unterstützt Bucket Policies mit Key-Allowlists, `NotAction` wird akzeptiert, wirkt aber nicht) — und muss getestet werden, bevor man sich darauf verlässt. Die **garantierte** Löschsperre bleibt Object Lock COMPLIANCE: Bucket beim Erstellen damit anlegen, `DefaultRetention` setzen und gegenprüfen (`backup/README.md` „S3-Bucket härten"). Die alte Formulierung „Backup-Key nur upload/read" nicht wieder als Tatsache in Doku/Config schreiben.
- Bucket-Lifecycle liegt als Datei im Repo (`backup/monitoring/s3-lifecycle.json`) und wird einmalig per AWS CLI auf **beide** Lock-Buckets angewendet. `NoncurrentDays: 35` = 30-Tage-Retention + 5 Tage Puffer, damit die serverseitige Historie der Immich-Kopie erhalten bleibt; `NoncurrentDays` nie unter `S3_OBJECT_LOCK_DAYS` setzen. **Wirkung nicht überschätzen:** `NoncurrentVersionExpiration` greift nur bei überschriebenen Keys — im Haupt-Bucket praktisch nie (restic-Packs/Borg-Segmente sind write-once und bleiben *current*), im VPS-Bucket dagegen täglich (`umami-postgres.sql`, `compose.yml`, `.env` werden überschrieben). Spürbar Platz spart vor allem `AbortIncompleteMultipartUpload`. Gegen das append-only-Wachstum des Haupt-Buckets hilft Lifecycle nicht — dafür sind `staging-metrics.sh` (lokal) und manuelles `rclone size` (Bucket) da.
- `check.sh` (Integrität) und `prune.sh` (GDrive-Retention) laufen in **getrennten Units** mit eigener Metrik: zwei `ExecStart=` in einer oneshot-Unit bedeuten, dass der zweite Befehl bei Fehler des ersten nie ausgeführt wird — ein abgebrochener Prune hätte die Integritätsprüfung still mitgerissen. Nicht wieder zusammenlegen.
- **Serialisierung über `flock`, nicht über `After=`**: Alle Units, die das GDrive-restic-Repo anfassen (`homelab-backup`, `-check`, `-maintenance`, `-restore-check`), laufen unter `flock /run/lock/homelab-restic.lock`. `After=homelab-backup-check.service` in der Prune-Unit ist nur die dokumentierte Wunschreihenfolge: zwei getrennt auslösende Timer landen nicht zuverlässig in derselben systemd-Transaktion, und auf eine bereits laufende Unit wartet `After=` ohnehin nicht. Ohne Lock bricht restic mit „repository is already locked" ab. Der VPS-Job braucht keinen Lock (kein restic). `flock` kommt aus util-linux und muss auf dem Host vorhanden sein.
- `restore-check.sh` (monatlich) ist der **Restore-Nachweis**, `check.sh` ist es nicht: `check.sh` prüft nur die Repo-Integrität (bei S3 nur das lokale Repo), `restore-check.sh` beweist Rücklesbarkeit der externen Kopien (echter Restore aus GDrive mit `restic --verify`, `rclone check --one-way --size-only` für alle Offsite-Kopien, byte-genaue sha256-Stichproben: Datenpacks aus S3 und die statische Borg-Repo-`config` aus beiden Borg-Kopien, Readback durch `immich-crypt` = Beweis, dass die crypt-Passwörter noch stimmen). Beide behalten, keines ersetzt das andere. `--size-only` belegt nur Vollständigkeit/Größe — deshalb die byte-genauen Stichproben zusätzlich, nicht statt-dessen.
- **Kein restic direkt gegen die S3-Remote** (`restic -r rclone:hetzner:…`), auch nicht für Tests: restic legt Lock-Dateien im Repo an, die würden mit den Object-Lock-Headern bzw. der Default-Retention 30 Tage unlöschbar im Bucket landen (Design-Zwang „restic schreibt nie direkt ins S3-Bucket"). Der tiefe Restore-Test aus der S3-Kopie ist deshalb manuell/quartalsweise über `restore.sh s3` (lädt das Repo nach `/tmp` und restauriert daraus) — nicht automatisiert, weil er das ganze Repo herunterlädt.
- restic schreibt nie direkt ins S3-Bucket (legt/löscht Lock-Dateien) → Umweg lokales Repo + `rclone copy` mit Object-Lock-Headern (siehe Kommentare in `lib.sh`).
- rclone ≥ 1.75 ist für Object Lock nötig; das Dockerfile ersetzt das alte Alpine-rclone bewusst durch ein statisches Binary (gepinnt: 1.76.1).
- Nextcloud läuft **ausschließlich** über das fertige AIO-Borg-Repo (`/data/aio-borg`) — keinen separaten NC-Dump/Mount wieder einführen. Copy nur ohne `aio-lockfile`.
- `backup.sh` ist **fehlertolerant je Ziel**: Einzelfehler (Quelle fehlt, GDrive-/S3-Copy bricht ab, `aio-lockfile` vorhanden, App-Dump zu alt) werden per `note_failure` gesammelt, die übrigen Ziele laufen weiter, am Ende folgt `exit 1`. Nur Vorbedingungen, ohne die gar nichts geht (restic-Passwort, `rclone.conf`, kein aktiviertes Backup-Ziel, nicht initialisiertes S3-Repo), nutzen `die`. Nicht zurück auf "erster Fehler bricht alles ab" umbauen — sonst blockiert ein GDrive-Problem das S3-Offsite-Backup.
- Jede Stufe der Kette schreibt per `ExecStartPost` eine Frische-Metrik in den node_exporter-textfile-Collector (`vm_dump_…`, `ansible_export_…`, `backup_…`, `backup_check_…`, `backup_maintenance_…`, `restore_check_…`, `vps_backup_…`) mit zugehörigem Alert in `backup/monitoring/prometheus-alerts.yml`. Neue Units brauchen dieselbe Metrik, sonst fallen sie still aus. Zusätzlich schreibt `backup/monitoring/staging-metrics.sh` per Host-Cron `backup_staging_bytes{path}`/`backup_staging_total_bytes` (Wachstum der append-only Staging-Bereiche, Alert `BackupStagingOutgrowsDisk`).
- **VPS-Backup ist Pull, nie Push**: `vps-backup.sh` (im Container, braucht openssh-client/rsync aus dem Dockerfile) holt Ghost-Dumps (stack-eigener `offenba/backup`-Job), Umami-Dump (on-demand per SSH+docker exec) und Stack-Configs per rsync vom Strato-VPS → separates Bucket `homelab-vps` (Präfix `strato/`). Auf dem VPS liegen **keine Backup-Credentials**; SSH-Key dort per `restrict`/`from=` beschränken (`backup/ssh/README.md`). Staging spiegelt (`rsync --delete`), S3 bleibt append-only. `VPS_STRATO_SSH` leer oder S3-Ziel aus = stiller Skip, kein `note_failure`. Der Relay-VPS (UpCloud) läuft über den Ansible-Export (Gruppe `[vps]`, WG-Private-Keys!), nicht über den Pull-Job.
- Timing-Kette einhalten: AIO-Backup < 02:00 → VM-Dump + libvirt/LVM-Export (`homelab-vm-dump.timer`, KVM-Host) 02:00 → Ansible-Timer 02:30 → `homelab-backup.timer` 03:00 → VPS-Pull (`homelab-vps-backup.timer`) 03:30 → Integritätscheck (`homelab-backup-check.timer`) So 04:00 → GDrive-Prune (`homelab-backup-maintenance.timer`, per `After=` hinter den Check sortiert) → Restore-/Offsite-Nachweis (`homelab-backup-restore-check.timer`) am 15. um 06:00. Exporte müssen vor `backup.sh` fertig sein; Check/Prune/Restore-Check bewusst außerhalb des Backup-Fensters (restic-Locks).
- Golden-Image-Regeln: Basis-Image nie verändern (neue Version = neue Datei `…-vN.qcow2`), max. 2 Ebenen (Base + Overlay), App-Daten immer auf separater Disk ohne Backing-File.
- systemd-Units hardcoden `/srv/homelab` — bei Umzug Pfade anpassen (sed-Befehle in den READMEs).

## Secrets / Git-Hygiene

- Nur `.example`-Templates committen. Echte Dateien gehören nicht ins Repo: `backup/.env`, `backup/config/rclone.conf`, `backup/config/restic-password`, `backup/config/ssh-vps/` (Keys + known_hosts), `ansible/inventory.ini`, `ansible/host_vars/*.yml`, `ansible/ansible.cfg`, `ansible/known_hosts` (interne IPs, DB-Passwörter, Tokens, WG-Keys). Abgesichert durch `backup/.gitignore` bzw. `ansible/.gitignore` — vor Commits trotzdem `git status` prüfen.
- Compose mountet `./config/rclone.conf` read-only nach `/config/rclone.conf` (`RCLONE_CONFIG`); ohne die echte Datei schlägt schon `lib.sh` mit "RCLONE_CONFIG missing" fehl.
- Ohne `config/restic-password` ist kein Restore möglich — Datei nie anfassen/löschen.

## Konventionen

- Doku, Kommentare und Commit-Messages auf Deutsch; Commits imperativ ("Entferne …"). Branches bisher `vibe/<topic>`, Merge per PR nach `main`.
- UID/GID-Erhalt: Exporte laufen als root mit `rsync -a`; Restore mit `tar --numeric-owner -p` bzw. restic als root.
