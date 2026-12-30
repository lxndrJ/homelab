# Backup-Stack (alle Quellen â Google Drive + Hetzner S3, jedes Ziel abschaltbar)

Sichert **alle Quellen** â **Immich** (Daten + DB-Dump), **Paperless, n8n, Traefik, VM-Config und VM-Dumps** â verschlÃ¼sselt per restic auf **beide Ziele**: **Google Drive** und **Hetzner S3 Object Storage**. Das **Nextcloud-AIO-Borg-Repo** wird per `rclone copy` ebenfalls auf beide Ziele kopiert. Das S3-Ziel ist mit Object Lock (COMPLIANCE) unverÃ¤nderbar; der Backup-Key darf nur upload/read, nicht lÃ¶schen. Beide Ziele sind per `.env` einzeln abschaltbar.

## Architektur

```
Quellen (HDD + nextcloud-VM/Host)
  ââ Immich, DB-Dumps, Paperless, n8n, Traefik, VM-Config, VM-Dumps
  â    ââ restic ââ¶ rclone ââ¶ Google Drive (Retention per prune.sh)
  â    ââ restic (lokales Repo) ââ¶ rclone copy ââ¶ Hetzner S3 (Object Lock)
  ââ Nextcloud AIO Borg-Repo (HDD) ââ¶ rclone copy ââ¶ Hetzner S3 (Object Lock)
                                      ââ¶ rclone copy ââ¶ Google Drive
```

- **Dual-Target:** Alle Quellen gehen auf alle aktivierten Ziele. `BACKUP_TARGET_GDRIVE=no` bzw. `BACKUP_TARGET_S3=no` in der `.env` nimmt ein Ziel komplett aus der Kette (still, ohne Fehler), z. B. wenn das GDrive-Kontingent endet. Die Hiscox-Anforderung "unverÃ¤nderbar online" erfÃ¼llt das S3-Ziel.
- **GDrive-Repo:** restic direkt Ã¼ber rclone (`RCLONE_REMOTE=gdrive`); klassische restic-Retention per `prune.sh` (`KEEP_*`).
- **S3-restic-Repo:** restic schreibt in ein lokales Repo (`S3_STAGING_DIR`); danach kopiert `rclone copy` das Repo nach Hetzner S3. Grund: restic darf nicht direkt in einen Object-Lock-COMPLIANCE-Bucket schreiben, weil es Lock-Dateien anlegt und wieder lÃ¶scht.
- **Nextcloud AIO:** AIO erstellt das verschlÃ¼sselte Borg-Repo auf der HDD. Nach Abschluss (kein `aio-lockfile`) wird es per `rclone copy` nach S3 und GDrive kopiert. Restore Ã¼ber den AIO-Weg nach RÃ¼ckkopie.
- **Append-only S3:** Auf dem Object-Lock-Bucket gibt es kein clientseitiges Prune/Âschn]wird gelÃ¶scht. REPLACE_TITLEER
