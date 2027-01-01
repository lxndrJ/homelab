# Ansible: VM-Config-Export

Sammelt **vor dem Backup-Lauf** die Konfiguration aller VMs per SSH ein und legt sie unter `/mnt/hdd/vm-incoming/vm-backups/ansible/<vm>` ab. Der Backup-Container (siehe `../backup/`) nimmt das Verzeichnis als `/data/vm-config` auf und sichert es mit restic-Tags `vm-config:<name>`.

## Zweck

Der Export ist der **Bauplan** für einen VM-Neuaufbau (Tier 1/2 der Backup-Strategie):

- System-Facts (Netzwerk, IPs, Disks, OS-Version)
- Paketliste (`dpkg --get-selections`)
- Relevante `/etc`-Teile (Netzwerk, fstab, hosts, eigene systemd-Units, cron.d)
- Docker-Compose-Stapel inkl. `.env`
- Optional: eigene Config-Pfade pro VM (per Host-Var `config_dirs`)

## Setup

```bash
cd ansible
cp inventory.ini.example inventory.ini          # Hostnamen + IPs anpassen
cp host_vars/docker-vm.yml.example host_vars/<vm>.yml   # pro VM eine Datei
cp ansible.cfg.example ansible.cfg
sudo mkdir -p /mnt/hdd/vm-incoming/vm-backups && sudo chmod 700 /mnt/hdd/vm-incoming/vm-backups

# SSH-Key des Backup-Hosts auf alle VMs verteilen (einmalig)
ssh-copy-id root@<vm>

# known_hosts erzeugen (host_key_checking=True in ansible.cfg):
for ip in $(grep -oE 'ansible_host=[0-9.]+' inventory.ini | cut -d= -f2); do
  ssh-keyscan -H "$ip"
done > known_hosts
chmod 600 known_hosts

# Testlauf
ansible-playbook site.yml
```

- `known_hosts` ist gitignored (hostspezifisch). Ändert sich ein Host-Key (VM neu aufgebaut), bricht der Export mit einem Host-Key-Fehler ab → Zeile für den Host neu einscannen (`ssh-keyscan -H <ip>`) und `known_hosts` ersetzen. Das ist gewollt: ohne Prüfung wäre der Root-SSH-Zugriff auf alle VMs MITM-anfällig.
- **Benutzer:** Die Vorlage nutzt `ansible_user=root` (einfachste Variante). Empfohlen ist ein eigener Export-User mit passwordless sudo (`ansible_user=export ansible_become=true ansible_become_method=sudo`, siehe Kommentar in `inventory.ini.example`) — der Backup-Host braucht dann kein Root-SSH auf jede VM. `site.yml` arbeitet bereits mit `become: true`.
- `/mnt/hdd/vm-incoming/vm-backups` wird von `site.yml` zusätzlich mit `mode: 0700` angelegt/geprüft, damit die Klartext-Exporte nicht versehentlich world-readable sind.

## Zeitplan

systemd (auf dem Docker-Host), **02:30 Uhr**, also 30 min vor dem Backup-Lauf um 03:00:

```bash
sudo cp ansible/systemd/homelab-ansible-export*.{service,timer} /etc/systemd/system/
sudo sed -i 's|/srv/homelab/ansible|/PFAD/ZU/homelab/ansible|' /etc/systemd/system/homelab-ansible-export.service
sudo systemctl daemon-reload
sudo systemctl enable --now homelab-ansible-export.timer
```

Die Unit schreibt nach einem erfolgreichen Lauf `ansible_export_last_success_timestamp_seconds` in den node_exporter-textfile-Collector; die Alerts `AnsibleExportTooOld`/`AnsibleExportNeverRan` (siehe `../backup/monitoring/prometheus-alerts.yml`) melden einen still ausgefallenen Export.

## KVM-Host selbst als Managed Node (Schicht 2 des Host-Backups)

Der Hypervisor steht als Gruppe `kvm_host` in der Inventory (siehe `inventory.ini.example`); `site.yml` läuft mit `hosts: pve_vms:kvm_host:vps:backup_host` auch gegen ihn. So landen Paketliste, `/etc`, systemd-Units und cron.d des Hosts im selben Export wie die der VMs. Per `host_vars/kvm-host.yml` (Vorlage: `host_vars/kvm-host.yml.example`) zusätzlich `/etc/exports` (NFS-Shares für die Backup-VM) und `/etc/lvm` einsammeln — dort liegen die `vgcfgbackup`-Backups, die `vgcfgrestore` für einen Host-Rebuild braucht.

## Hinweise

- **Secrets:** Exporte können `.env`-Dateien und Passwörter enthalten. `inventory.ini`, `host_vars/*` und der Export unter `/mnt/hdd/vm-incoming/vm-backups` sind Klartext — Verzeichnis mit `chmod 700`, und echte Inventory/Host-Var-Dateien nicht committen (nur die `.example`-Templates).
- **UIDs/GIDs:** Der Export läuft als root, `ansible.builtin.synchronize` (rsync `-a`) erhält Berechtigungen und numerische IDs. Beim Restore `tar --numeric-owner -p` verwenden.
- **Ignorierte Fehler:** Nicht jede VM hat netplan/systemd-Units; fehlende Pfade werden übersprungen, damit ein Playbook-Lauf nicht komplett abbricht.
- Zielzustand wäre, die VMs komplett in Ansible zu deklarieren; dieser Export ist das Sicherheitsnetz für den unmodellierten Rest.
## Relay-VPS (UpCloud) als Managed Node

Der Relay (Traefik + WireGuard-Tunnel ins Homelab) steht als Gruppe `[vps]` in der Inventory; `site.yml` läuft mit `hosts: pve_vms:kvm_host:vps:backup_host` auch gegen ihn. Kritischstes Stück: `/etc/wireguard/wg0.conf` mit den **WG-Private-Keys** — ohne sie müssen nach einem Rebuild alle Peers neu konfiguriert werden. Da der Host öffentlich erreichbar ist: **Export-User mit passwordless sudo statt root-SSH** (Vorlagen: `../backup/ssh/README.md`, `sudoers-export.example`), `known_hosts` aktuell halten. Vorlage für die Host-Vars: `host_vars/relay.yml.example` (Pfade an die reale Traefik-Installation anpassen — Docker oder nativ).

## Backup-Host selbst als Managed Node (Gruppe `backup_host`)

Der Backup-Host (VM `nextcloud-ubuntu24.04`, auf dem `ansible-playbook` und `docker compose` laufen) steht als Gruppe `[backup_host]` mit **`ansible_connection=local`** in der Inventory — kein SSH auf sich selbst. Ohne diese Gruppe wäre ausgerechnet der Host nicht im Backup, der alle anderen sichert: dort liegen `/srv/homelab` (Repo), die Compose-Projekte der Apps (AIO, Paperless, Immich, n8n, Traefik, OpenWebUI), `/etc/fstab` (u. a. der Mount der durchgereichten `vmincoming_lv` nach `/mnt/hdd/vm-incoming`), `/etc/cron.d` (paperless-export, staging-metrics) und `/etc/systemd/system` mit den Backup-Units.

Vorlage: `host_vars/nextcloud.yml.example` (mit den echten Compose-Projektverzeichnissen aus dem Inventar: `/opt/nextcloud-aio`, `/opt/paperless`, `/opt/immich`, `/opt/open-webui`, `/opt/n8n`, `/opt/searxng`). Die `compose_dirs` müssen die echten Projektverzeichnisse sein — die liefert `../backup/monitoring/host-inventory.sh` im Abschnitt „Docker-Bind-Mounts" (pro Container das Label `com.docker.compose.project.working_dir`).

**Dieser Export liegt als Klartext auf dem Backup-Host** (`/mnt/hdd/vm-incoming/vm-backups/ansible` auf der durchgereichten `vmincoming_lv`, `chmod 700`, danach restic-verschlüsselt) — deshalb filtert `site.yml` die Compose-Stapel über `compose_rsync_opts` (host_vars): live DB-Daten (`/opt/immich/postgres`), regenerierbare Caches, Verzeichnisse die bereits verschlüsselte restic-Quellen sind (`data/`, `n8n-data/`, `tenants/`) und private Keys (`sftp-ssh/`, `sftp-keys/`) bleiben draußen. `/opt/traefik` wird gar nicht erst exportiert (ist restic-Quelle `TRAEFIK_CONFIG`, und `acme.json`/`secrets/` gehören nicht in den Klartext-Export). `config_dirs` enthält nur `/home/nextcloud/cacerts`, weil `site.yml` fstab, hosts, netplan, systemd-Units, cron.d und die Paketliste ohnehin einsammelt.
