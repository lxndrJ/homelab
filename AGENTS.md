# AGENTS.md

Ops-Repo fÃ¼r ein Homelab: POSIX-sh-Skripte, ein Ansible-Playbook, systemd-Units, Docker Compose. **Kein Anwendungscode, kein CI, keine Tests, kein Lint, kein Build.** Details stehen in `backup/README.md` und `ansible/README.md`.

## Drei AusfÃ¼hrungsumgebungen â nicht verwechseln

- **Backup-Container** (Alpine, Basis `restic/restic:0.17.3`): die meisten `backup/scripts/*.sh`. Skripte sind nach `/scripts` bind-gemountet â edits wirken ohne Rebuild. Aufruf: `cd backup && docker compose run --rm backup /scripts/<name>.sh`.
- **KVM/libvirt-Host**: `backup/scripts/libvirt-vm-backup.sh`, `backup/scripts/create-vm-from-base.sh`, `backup/monitoring/qcow2-metrics.sh` (brauchen `virsh`/`qemu-img` â im Container nicht vorhanden).
- **Backup-Host (Ansible)**: `ansible/site.yml` sammelt VM-Configs per SSH als root nach `/srv/vm-backups/ansible/<vm>`.

## Ãnderungen verifizieren (manuell, da kein CI)

```sh
for f in backup/scripts/*.sh backup/monitoring/*.sh; do sh -n "$f"; done
(cd backup && docker compose config >/dev/null)
(cd ansible && ansible-playbook --syntax-check -i inventory.ini.example site.yml)
```

shellcheck ist im Repo nicht konfiguriert.

## Shell-/Ansible-Stil

- Alle Skripte sind `#!/bin/sh` (BusyBox/Alpine) â **keine Bashismen** (Arrays, `[[ ]]`, `local` in Bash-Form usw.).
- `$extra` (backup.sh) sowie `$S3_LOCK_FLAGS` und `$RCLONE_NET_FLAGS` (lib.sh) sind **absichtlich** unquoted (Word-Splitting, im Code kommentiert) â nicht "reparieren".
- `failed_when: false` bei den `/etc`-Syncs in `site.yml` ist Absicht: nicht jede VM hat alle Pfade.

## Design-ZwÃ¤nge â nicht brechen

- Beide Backup-Ziele (Google Drive + Hetzner S3) bekommen **alle** Quellen (restic-Repos Ã¼ber `backup_source_all` in `backup.sh`, AIO-Borg-Kopie auf beide Ziele). Ziele sind per `.env` einzeln abschaltbar (`BACKUP_TARGET_GDRIVE`/`BACKUP_TARGET_S3`, alles auÃer âyes" = aus, z. B. wenn das GDrive-Kontingent endet). Deaktivierte Ziele sind **kein Fehler**: Skripte Ã¼berspringen sie still, `note_failure` darf dafÃ¼r nicht feuern. Sind beide Ziele aus, bricht `require_backup_target` (lib.sh) mit `die` ab. Die Schalter mÃ¼ssen in `docker-compose.yml` unter `environment:` durchgereicht werden â sonst erreichen sie den Container nie.
- **DB-Backups machen die Apps selbst, nicht der Stack**: Immich erzeugt seine Dumps eingebaut (Database Dump Settings: tÃ¤glich, keep 30, in `UPLOAD_LOCATION/backups`), Paperless per `document_exporter`-Host-Cron (`PAPERLESS_EXPORT_DIR`). Es gibt **kein docker-exec** im Stack, der Container bekommt **kein docker.sock**. `backup.sh` prÃ¼ft nur die Frische dieser Dumps (`dir_has_recent_file`, 2 Tage) â fehlt/zu alt = `note_failure` (`immich-db-dump`, `paperless-export`).
- **Immich geht nicht Ã¼ber das restic-Staging nach S3**, sondern per `rclone copy` Ã¼ber die crypt-Remote `immich-crypt` direkt auf den Object-Lock-Bucket (Fotos sind vorkomprimiert: kein Dedup-Gewinn, Staging wÃ¼rde die HDD doppelt belegen). Alle anderen Quellen weiter Ã¼ber das lokale restic-Staging-Repo. Die crypt-PasswÃ¶rter stehen in `config/rclone.conf` â ohne sie kein Immich-Restore aus S3.
- Hetzner S3 hat Object Lock COMPLIANCE: auf dem S3-Repo **niemals clientseitig prune/forget/lÃ¶schen**; das lokale Repo (`S3_LOCAL_REPO`) wÃ¤chst append-only. `prune.sh` darf nur das GDrive-Repo anfassen.
- restic schreibt nie direkt ins S3-Bucket (legt/lÃ¶scht Lock-Dateien) â Umweg lokales Repo + `rclone copy` mit Object-Lock-Headern (siehe Kommentare in `lib.sh`).
- rclone â¥ 1.75 ist fÃ¼r Object Lock nÃ¶tig; das Dockerfile ersetzt das alte Alpine-rclone bewusst durch ein statisches Binary (gepinnt: 1.76.1).
- Nextcloud lÃ¤uft **ausschlieÃlich** Ã¼ber das fertige AIO-Borg-Repo (`/data/aio-borg`) â keinen separaten NC-Dump/Mount wieder einfÃ¼hren. Copy nur ohne `aio-lockfile`.
- `backup.sh` ist **fehlertolerant je Ziel**: Einzelfehler (Quelle fehlt, GDrive-/S3-Copy bricht ab, `aio-lockfile` vorhanden, App-Dump zu alt) werden per `note_failure` gesammelt, die Ã¼brigen Ziele laufen weiter, am Ende folgt `exit 1`. Nur Vorbedingungen, ohne die gar nichts geht (restic-Passwort, `rclone.conf`, kein aktiviertes Backup-Ziel, nicht initialisiertes S3-Repo), nutzen `die`. Nicht zurÃ¼ck auf "erster Fehler bricht alles ab" umbauen â sonst blockiert ein GDrive-Problem das S3-Offsite-Backup.
- Jede Stufe der Kette schreibt per `ExecStartPost` eine Frische-Metrik in den node_exporter-textfile-Collector (`vm_dump_â¦`, `ansible_export_â¦`, `backup_â¦`, `backup_maintenance_â¦`) mit zugehÃ¶rigem Alert in `backup/monitoring/prometheus-alerts.yml`. Neue Units brauchen dieselbe Metrik, sonst fallen sie still aus.
- Timing-Kette einhalten: AIO-Backup < 02:00 â VM-Dump + libvirt/LVM-Export (`homelab-vm-dump.timer`, KVM-Host) 02:00 â Ansible-Timer 02:30 â `homelab-backup.timer` 03:00 â Maintenance So 04:00. Exporte mÃ¼ssen vor `backup.sh` fertig sein.
- Golden-Image-Regeln: Basis-Image nie verÃ¤ndern (neue Version = neue Datei `â¦-vN.qcow2`), max. 2 Ebenen (Base + Overlay), App-Daten immer auf separater Disk ohne Backing-File.
- systemd-Units hardcoden `/srv/homelab` â bei Umzug Pfade anpassen (sed-Befehle in den READMEs).

## Secrets / Git-Hygiene

- Nur `.example`-Templates committen. Echte Dateien gehÃ¶ren nicht ins Repo: `backup/.env`, `backup/config/rclone.conf`, `backup/config/restic-password`, `ansible/inventory.ini`, `ansible/host_vars/*.yml`, `ansible/ansible.cfg` (interne IPs, DB-PasswÃ¶rter, Tokens). Abgesichert durch `backup/.gitignore` bzw. `ansible/.gitignore` â vor Commits trotzdem `git status` prÃ¼fen.
- Compose mountet `./config/rclone.conf` read-only nach `/config/rclone.conf` (`RCLONE_CONFIG`); ohne die echte Datei schlÃ¤gt schon `lib.sh` mit "RCLONE_CONFIG missing" fehl.
- Ohne `config/restic-password` ist kein Restore mÃ¶glich â Datei nie anfassen/lÃ¶schen.

## Konventionen

- Doku, Kommentare und Commit-Messages auf Deutsch; Commits imperativ ("Entferne â¦"). Branches bisher `vibe/<topic>`, Merge per PR nach `main`.
- UID/GID-Erhalt: Exporte laufen als root mit `rsync -a`; Restore mit `tar --numeric-owner -p` bzw. restic als root.
