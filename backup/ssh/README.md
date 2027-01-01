# SSH-Härtung für Backup-Zugriffe

Der Backup-Host (nextcloud-VM) hält SSH-Keys für zwei Zwecke:

1. **VPS-Pull** (`vps-backup.sh`): Key `config/ssh-vps/id_ed25519` → Strato-VPS
   (Admin-User, docker-Gruppe). Holt Umami-Dump + rsync von Stack-Dateien.
2. **Ansible-Export** (`site.yml`): Keys → VMs, KVM-Host, Relay-VPS.

Grundregel: **Eigene Backup-Keys, nie persönliche Keys.** Auf den Zielen werden
die Keys in `authorized_keys` beschnitten (`from=`, `restrict`), damit ein
gestohlener Key keinen vollen Shell-Zugang ergibt. Der Backup-Host ist die am
stärksten exponierte Maschine (internet-facing Nextcloud/Immich/n8n) — die
Key-Beschränkung begrenzt die Schadenshöhe bei einem App-Exploit.

## 1. Pull-Key für den Strato-VPS

Auf der Backup-VM (im Repo-Verzeichnis `backup/`):

```bash
mkdir -p config/ssh-vps && chmod 700 config/ssh-vps
ssh-keygen -t ed25519 -f config/ssh-vps/id_ed25519 -N "" -C "homelab-vps-pull"
# Public Key auf den VPS (als Admin-User):
ssh-copy-id -i config/ssh-vps/id_ed25519.pub <admin>@<strato-vps>
# known_hosts für den Container (StrictHostKeyChecking=yes im Skript):
ssh-keyscan <strato-vps-ip> > config/ssh-vps/known_hosts
chmod 600 config/ssh-vps/id_ed25519 config/ssh-vps/known_hosts
```

Auf dem VPS die Zeile in `~/.ssh/authorized_keys` des Admin-Users ersetzen
durch (Vorlage: `authorized_keys.example`):

```
restrict,from="<ABSANDER-IP>" ssh-ed25519 AAAA... homelab-vps-pull
```

- `restrict` deaktiviert PTY, Port-/Agent-/X11-Forwarding und User-Rc.
- `from=`: Bei **fester** Homelab-IP die Public IP eintragen; bei dynamischer
  IP einen DynDNS-Hostnamen verwenden (`from="mein.dyndns.example"`) — sonst
  bricht der Pull nach dem nächsten IP-Wechsel. Für LAN-Ziele (VMs, Host)
  die LAN-IP der Backup-VM.
- **Optionale Verschärfung (empfohlen für den VPS):** Forced Command statt
  Shell. Zwei etablierte Muster:
  - `command="rrsync -ro /opt/zuendgeist"` (rrsync liegt je nach Distrikt unter
    `/usr/share/doc/rsync/support/rrsync` bzw. `rsync-rrsync`) — der Key kann
    dann NUR lesen, kein `docker exec`. Der Umami-Dump braucht dann einen
    zweiten Key mit eigenem Forced-Command-Wrapper oder einen VPS-seitigen
    Cron, der den Dump in den rsync-Bereich legt.
  - Eigener Wrapper, der `$SSH_ORIGINAL_COMMAND` per exaktem `case`-Match auf
    `docker exec <umami-container> pg_dumpall -U <user>` und `rsync --server …`
    beschränkt. Nur bauen, wenn beide Zweige wirklich gebraucht werden —
    ein halbgares Matching ist unsicherer als `restrict` allein.

`config/ssh-vps/` ist gitignored — Keys und known_hosts nie committen.

## 2. Ansible-Export-User (VMs, KVM-Host, Relay)

Statt root-SSH (Vorlage nutzt root der Einfachheit halber) auf jedem Ziel:

```bash
sudo useradd -m -s /bin/bash export
sudo mkdir -p /home/export/.ssh && sudo chmod 700 /home/export/.ssh
# Public Key der Backup-VM eintragen (authorized_keys.example als Vorlage)
sudo visudo -f /etc/sudoers.d/export   # Inhalt: sudoers-export.example
```

`site.yml` braucht remote nur `sudo rsync` (synchronize-Modul); die sudoers-
Vorlage whitelistet genau das. Auf dem Relay ist become Pflicht
(`/etc/wireguard` ist root-only). `known_hosts` im ansible-Verzeichnis
aktuell halten (`ssh-keyscan`, siehe ansible/README.md).

## 3. VM-Push-Key (KVM-Host → Backup-Host)

`vm-push.sh` läuft auf dem KVM-Host (`thebigbang`) und schiebt VM-Configs + Image-Dumps per `rsync` auf den Backup-Host (`nextcloud`) — **Push statt NFS-Pull**, damit der internet-exponierte App-Host keinen `rw`+`no_root_squash`-Zugriff auf den Hypervisor braucht (Begründung: `../README.md`, „VM-Daten auf den Backup-Host schieben").

Aufbau: dedizierter User `vmpush` **ohne interaktiven Zugang** auf dem Backup-Host, `authorized_keys` mit `restrict`, `from=<IP-KVM-HOST>` und einem **Forced Command** (`rrsync`), der rsync auf ein einziges Wurzelverzeichnis begrenzt. Die Shell muss eine **echte** Shell (`/bin/sh`) sein: sshd führt den Forced Command als `shell -c …` aus — `/usr/sbin/nologin` führt prinzipiell nichts aus und quittiert jeden Login mit „This account is currently not available.“. Der Schutz kommt aus `restrict` (kein PTY → keine interaktive Shell) + `from=` + Forced Command, **nicht** aus dem Shell-Eintrag.

```bash
# --- auf dem Backup-Host (nextcloud) ---
sudo apt install -y rsync
sudo mkdir -p /mnt/hdd/vm-incoming/vm-backups/libvirt-config /mnt/hdd/vm-incoming/vzdump
# Shell /bin/sh, NICHT nologin (sshd fuehrt den Forced Command als shell -c aus)
sudo useradd --system --home /mnt/hdd/vm-incoming --shell /bin/sh vmpush
sudo chown -R vmpush:vmpush /mnt/hdd/vm-incoming && sudo chmod 700 /mnt/hdd/vm-incoming

# rrsync-Pfad ermitteln (je nach Version /usr/bin/rrsync oder support-Verzeichnis)
command -v rrsync || ls -l /usr/share/doc/rsync/support/rrsync

sudo mkdir -p /mnt/hdd/vm-incoming/.ssh
echo 'restrict,from="<IP-KVM-HOST>",command="/usr/bin/rrsync /mnt/hdd/vm-incoming" <PUBKEY>' |
  sudo tee /mnt/hdd/vm-incoming/.ssh/authorized_keys
sudo chown -R vmpush:vmpush /mnt/hdd/vm-incoming/.ssh
sudo chmod 700 /mnt/hdd/vm-incoming/.ssh && sudo chmod 600 /mnt/hdd/vm-incoming/.ssh/authorized_keys

# --- auf dem KVM-Host (thebigbang) ---
sudo ssh-keygen -t ed25519 -f /root/.ssh/id_ed25519_vmpush -N '' -C 'vm-push@thebigbang'
sudo ssh-keyscan -H <IP-BACKUP-HOST> | sudo tee -a /root/.ssh/known_hosts
# Public Key in die authorized_keys-Zeile oben einsetzen, dann testen.
# 'true' ist KEIN rsync-Kommando - rrsync lehnt es ab (Wortlaut versions-
# abhaengig). Genau diese Abweisung beweist: Auth + Forced Command funktionieren.
# 'Permission denied (publickey)' waere dagegen Key/from=/Rechte-kaputt.
sudo ssh -i /root/.ssh/id_ed25519_vmpush vmpush@<IP-BACKUP-HOST> true
# Echter Beweis: eine Testdatei durch den Kanal schieben
echo ok | sudo tee /tmp/push-test.txt
sudo rsync -av -e 'ssh -i /root/.ssh/id_ed25519_vmpush' /tmp/push-test.txt vmpush@<IP-BACKUP-HOST>:vzdump/
# auf dem Backup-Host: ls -l /mnt/hdd/vm-incoming/vzdump/push-test.txt, dann rm
```

**Wichtig:**
- `restrict` ersetzt `no-agent-forwarding,no-port-forwarding,no-pty,no-X11-forwarding,no-user-rc` — kein PTY (also keine interaktive Shell), kein Forwarding.
- Die Login-Shell **muss `/bin/sh`** sein (nicht `nologin`): sshd führt den Forced Command als `shell -c …` aus. Jeder Login — egal was der Client anfordert — landet zwangsweise bei `rrsync /mnt/hdd/vm-incoming`.
- `from=` begrenzt auf die LAN-IP des KVM-Hosts (zusätzlich zur Firewall).
- Der Forced Command macht den Key **unbrauchbar für alles außer rsync in genau dieses Verzeichnis** — `PUSH_CONF_DEST`/`PUSH_DUMP_DEST` in `homelab-vm-push.service` sind deshalb **relative** Pfade innerhalb von `/mnt/hdd/vm-incoming`; absolute Pfade oder `..` lehnt `rrsync` ab.
- Das `rrsync`-Root ist bewusst ein **eigenes** Verzeichnis und nicht `/mnt/hdd`: Der Push-Key darf nicht in `immich-library`, das Borg-Repo oder das Staging-Repo schreiben können.
- `sshd_config`: `AllowUsers`/`Match User vmpush` kann den Zugriff zusätzlich einschränken; `PermitRootLogin` bleibt unverändert (der Push läuft als `vmpush`, nicht als root).
- Metrik/Alert: `vm_push_last_success_timestamp_seconds` + `VmPushTooOld`/`VmPushNeverRan`; im Backup-Lauf zusätzlich die Frischeprüfung `vm-push-stale` (`VM_PUSH_STALE_DAYS`).

## 4. Detektion (Wazuh läuft bereits auf der monitor-VM)

FIM-Regeln (syscheck) auf der Backup-VM und den Zielen, z. B.:

```xml
<directories check_all="yes" realtime="yes">/srv/homelab/backup/config</directories>
<directories check_all="yes" realtime="yes">/root/.ssh</directories>
<directories check_all="yes" realtime="yes">/home/export/.ssh</directories>
```

Alerts auf: Änderungen an `authorized_keys`/`rclone.conf`/`restic-password`,
SSH-Logins außerhalb der Backup-Fenster (00:30–07:00 — vm-dump ab 00:30, VPS-Pull 05:00 mit bis zu 2 h Laufzeit), neue User.
Ein stiller Key-Diebstahl fällt so auf, auch wenn `restrict` den Schaden
begrenzt.

## 5. Verwandte Härtung (Deploy-Checks)

- Traefik (Homelab) mountet `docker.sock` — auch `:ro` ist API-seitig voll
  nutzbar. Besser: docker-socket-proxy (`CONTAINERS=1, POST=0`) dazwischen.
- AIO-mastercontainer (hat docker.sock): Weboberfläche Port 8080 **nur LAN**,
  nie über Traefik ins Internet routen.
- Der Backup-Container selbst hat seit PR #9 **kein docker.sock** mehr und
  keine published Ports ✓.
