FROM restic/restic:0.17.3

# rclone >= 1.75.0 wird fuer S3 Object Lock benoetigt.
# Statisches Binary, damit nicht die aeltere Alpine-Version verwendet wird.
# Kein docker-cli mehr: Der Stack macht keine docker-exec-DB-Dumps, der
# Container braucht weder Docker-Zugriff noch docker.sock.
# openssh-client + rsync: nur fuer den VPS-Pull-Job (vps-backup.sh) - der
# Backup-Host holt Dumps/Configs per SSH vom Strato-VPS; auf dem VPS selbst
# liegen keine Backup-Credentials.
# rclone liefert Linux-Archive nur als .zip aus (kein .tar.gz), daher unzip.
RUN apk add --no-cache ca-certificates tzdata openssh-client rsync unzip \
 && rm -f /usr/bin/rclone \
 && arch=$(uname -m) \
 && case "$arch" in \
      x86_64) rclone_arch=amd64 ;; \
      aarch64) rclone_arch=arm64 ;; \
      *) echo "unsupported architecture: $arch" >&2; exit 1 ;; \
    esac \
 && wget -q -O /tmp/rclone.zip "https://downloads.rclone.org/v1.76.1/rclone-v1.76.1-linux-${rclone_arch}.zip" \
 && unzip -q /tmp/rclone.zip -d /tmp \
 && cp "/tmp/rclone-v1.76.1-linux-${rclone_arch}/rclone" /usr/local/bin/rclone \
 && chmod 755 /usr/local/bin/rclone \
 && rm -rf /tmp/rclone.zip "/tmp/rclone-v1.76.1-linux-${rclone_arch}"
