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

## 3. Detektion (Wazuh läuft bereits auf der monitor-VM)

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

## 4. Verwandte Härtung (Deploy-Checks)

- Traefik (Homelab) mountet `docker.sock` — auch `:ro` ist API-seitig voll
  nutzbar. Besser: docker-socket-proxy (`CONTAINERS=1, POST=0`) dazwischen.
- AIO-mastercontainer (hat docker.sock): Weboberfläche Port 8080 **nur LAN**,
  nie über Traefik ins Internet routen.
- Der Backup-Container selbst hat seit PR #9 **kein docker.sock** mehr und
  keine published Ports ✓.
