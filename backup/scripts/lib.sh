#!/bin/sh
set -eu

log() {
  printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"
}

die() {
  log "ERROR: $*"
  exit 1
}

if [ -z "${RESTIC_PASSWORD_FILE:-}" ] || [ ! -f "$RESTIC_PASSWORD_FILE" ]; then
  die "RESTIC_PASSWORD_FILE missing: ${RESTIC_PASSWORD_FILE:-unset}"
fi
if [ -z "${RCLONE_CONFIG:-}" ] || [ ! -f "$RCLONE_CONFIG" ]; then
  die "RCLONE_CONFIG missing: ${RCLONE_CONFIG:-unset}"
fi

# rclone kann die Config nicht in den Mount zurueckschreiben: compose mountet
# ./config/rclone.conf als EINZELNE Datei (read-only), und rclone speichert
# atomar, indem es die vorhandene Datei umbenennt. Ein rename() auf einen
# Mountpoint ist unmoeglich (egal ob ro/rw) -> "rename /config/rclone.conf
# ...: device or resource busy", nach 10 Versuchen eine ERROR-Zeile "Failed to
# save config after 10 tries" - immer dann, wenn ein GDrive-Access-Token
# erneuert wird. Jeder Lauf arbeitet deshalb auf einer Kopie: /dev/shm ist im
# Container tmpfs (RAM, nie auf der Host-Disk, mit dem Container weg), /tmp nur
# als Fallback. Bewusst kein TMPDIR und keine .env-Variable: ein Secret-Dump
# darf nicht auf einen Host-Bind-Mount wandern koennen, und die Regel "jede zur
# Laufzeit gelesene Variable muss in compose unter environment: stehen" waere
# sonst nur scheinbar erfuellt. Bewusst auch kein Cleanup-trap: lib.sh wird vor
# allen Skripten gesourct und wuerde ihren EXIT-trap ueberschreiben
# (restore-check.sh setzt einen eigenen). Die Config im Repo bleibt die
# dauerhafte und die einzige, die je geaendert wird - Google rotiert den
# Refresh-Token eines Web-OAuth-Clients nicht, ein erneuertes Access-Token
# verliert mit der Kopie also nichts.
# Exportieren: auch restics rclone:-Backend (RESTIC_REPOSITORY_GDRIVE) und alle
# Kindprozesse muessen dieselbe Kopie sehen.
RCLONE_CFG_DIR=/tmp
if [ -w /dev/shm ]; then
  RCLONE_CFG_DIR=/dev/shm
fi
RCLONE_RUN_CONFIG="$RCLONE_CFG_DIR/rclone.conf.$$"
( umask 077; cp "$RCLONE_CONFIG" "$RCLONE_RUN_CONFIG" ) \
  || die "konnte RCLONE_CONFIG nicht nach $RCLONE_RUN_CONFIG kopieren"
chmod 600 "$RCLONE_RUN_CONFIG" \
  || die "chmod 600 auf $RCLONE_RUN_CONFIG fehlgeschlagen"
RCLONE_CONFIG="$RCLONE_RUN_CONFIG"
export RCLONE_CONFIG

# Backup-Ziele: ALLE Quellen gehen auf alle aktivierten Ziele. Beide Ziele sind
# per .env einzeln abschaltbar (BACKUP_TARGET_GDRIVE / BACKUP_TARGET_S3, z. B.
# wenn das GDrive-Kontingent endet). Alles ausser "yes" bedeutet deaktiviert;
# deaktivierte Ziele werden in allen Skripten uebersprungen und duerfen den
# Lauf NICHT als Fehler markieren.
normalize_switch() {
  case "$1" in
    yes|Yes|YES|y|1) echo yes ;;
    *) echo no ;;
  esac
}
GDRIVE_ENABLED=$(normalize_switch "${BACKUP_TARGET_GDRIVE:-yes}")
S3_ENABLED=$(normalize_switch "${BACKUP_TARGET_S3:-yes}")

require_backup_target() {
  if [ "$GDRIVE_ENABLED" != "yes" ] && [ "$S3_ENABLED" != "yes" ]; then
    die "kein Backup-Ziel aktiviert (BACKUP_TARGET_GDRIVE/BACKUP_TARGET_S3 in der .env)"
  fi
}

# Google Drive: restic direkt ueber rclone (kein Object Lock noetig);
# klassische restic-Retention per prune.sh (KEEP_*).
GDRIVE_REPO="${RESTIC_REPOSITORY_GDRIVE:-rclone:${RCLONE_REMOTE:-gdrive}:${RCLONE_PATH:-homelab-backups}}"

# Hetzner S3: restic-Repo lokal, danach rclone copy auf den Object-Lock-Bucket.
# restic darf nicht direkt auf einen COMPLIANCE-Bucket schreiben, weil es
# Lock-Dateien anlegt und wieder loescht.
S3_LOCAL_REPO="${S3_LOCAL_REPO:-/data/s3-repo}"
S3_REMOTE="${S3_RCLONE_REMOTE:-hetzner}:${S3_RCLONE_PATH:-homelab-backups/restic}"
AIO_BORG_REMOTE="${S3_RCLONE_REMOTE:-hetzner}:${AIO_BORG_S3_PATH:-homelab-backups/nextcloud-aio-borg}"
# Borg-Repo zusaetzlich als Datei-Kopie nach GDrive (rclone copy wie beim S3-Weg)
AIO_BORG_GDRIVE_REMOTE="${RCLONE_REMOTE:-gdrive}:${RCLONE_PATH:-homelab-backups}/nextcloud-aio-borg"
S3_OBJECT_LOCK_DAYS="${S3_OBJECT_LOCK_DAYS:-30}"
# Object-Lock-Header beim Upload (sorgt auch fuer Content-MD5).
# Unquoted verwenden: S3_LOCK_FLAGS
S3_LOCK_FLAGS="--s3-object-lock-mode COMPLIANCE --s3-object-lock-retain-until-date ${S3_OBJECT_LOCK_DAYS}d"

# Immich geht NICHT ueber das lokale restic-Repo nach S3: Fotos sind
# vorkomprimiert (kein Dedup-Gewinn) und das Staging-Repo wuerde die HDD
# mit einer zweiten Kopie belegen. Stattdessen direkter rclone copy mit
# Verschluesselung ueber die crypt-Remote; der Zielpfad steckt in deren
# Konfiguration ([immich-crypt] remote = hetzner:homelab-backups/immich).
IMMICH_S3_CRYPT_DEST="${IMMICH_S3_CRYPT_REMOTE:-immich-crypt}:"

# VPS-Ziel: Praefix "strato/" im selben Bucket (Entscheidung 01/2027: ein
# Bucket, vier Praefixe - restic/, nextcloud-aio-borg/, immich/, strato/).
# Object Lock, Default-Retention und Lifecycle gelten bucket-weit, und
# Hetzner-Keys gelten projektweit auf alle Buckets: ein zweites Bucket trennt
# also weder Haertung noch Rechte, nur die Loss-Dimension bei einem
# Loesch-Unfall. Die bleibt bewusst gemeinsam - auf den Lock-Bucket gehoert
# ausschliesslich rclone copy ohne --delete (AGENTS), und die Praefixe sind
# verschieden. Fallback unten ist ein Platzhalter: in der .env muss der
# tatsaechliche S3-Name stehen (Console-Anlage: Bucket-ID).
# Einmal komponieren, drei Leser: init.sh prueft den Pfad (nur bei
# eingerichtetem Job), vps-backup.sh schreibt dorthin, restore-check.sh
# vergleicht das Staging dagegen.
VPS_S3_DEST="${S3_RCLONE_REMOTE:-hetzner}:${VPS_S3_PATH:-BUCKET-ID/strato}"

# rclone-Robustheit: Connection-/IO-Timeouts und Retries, damit ein haengender
# Remote-Aufruf (S3/GDrive) den Lauf nicht unbegrenzt blockiert. RCLONE_BWLIMIT
# (z. B. "20M") schuetzt den Uplink im Backup-Fenster; "off" oder leer bedeutet
# "kein Limit". Unquoted verwenden: RCLONE_NET_FLAGS
RCLONE_NET_FLAGS="--contimeout 30s --timeout 5m --retries 3 --low-level-retries 10"
case "${RCLONE_BWLIMIT:-off}" in
  off|Off|OFF|"")
    # rclone liest RCLONE_*-Env-Variablen zusaetzlich selbst und lehnt ein
    # LEERES Argument ab (CRITICAL "Invalid value when setting --bwlimit from
    # environment variable RCLONE_BWLIMIT ... empty string") - auch bei
    # Kindprozessen (rclone, restics rclone:-Backend) und ohne unser Flag.
    # Ohne Limit daher aus der Env entfernen; compose liefert fuer diesen
    # Fall "off" (rclones eigene Schreibweise dafuer).
    unset RCLONE_BWLIMIT
    ;;
  *)
    RCLONE_NET_FLAGS="$RCLONE_NET_FLAGS --bwlimit $RCLONE_BWLIMIT"
    ;;
esac

# Kurz-Budget fuer Pruefungen (init.sh, check_rclone_target): RCLONE_NET_FLAGS
# ist fuer stundenlange Copys gedacht - 5 min Timeout mal 3 Retry haetten
# init.sh im Netzhaenger-Fall ~15 min pro Pruefung warten lassen, bevor ueberhaupt
# eine Meldung kommt. Spaeter gesetzte Flags gewinnen (pflag), daher reicht
# Ueberschreiben. Unquoted verwenden: RCLONE_PROBE_FLAGS
RCLONE_PROBE_FLAGS="$RCLONE_NET_FLAGS --contimeout 15s --timeout 30s --retries 1 --low-level-retries 2"

# harte_grenze <sekunden> <befehl ...> - Begrenzung fuer Befehle, deren
# Zeitbudget man nicht selbst in der Hand hat. Noetig vor allem fuer restic
# gegen eine rclone-Remote: restic spawn dafuer 'rclone serve restic --stdio'
# und gibt KEINES unserer Flags mit, das Kind laeuft mit rclones
# Default-Budget (5 min pro Transaktion, 3 Retries) und sein Log geht auf
# stderr, das restic verschluckt - ein Pacer-Sturm nach GDrive-Kontingent ist
# damit von aussen ein lautloser Haenger. Hebel fuer das Kind sind nur die
# RCLONE_*-Env-Variablen (explizite Flags gewinnen immer, die Copys behalten
# also ihr langes Budget). timeout ist ein BusyBox-Applet; fehlendes timeout
# laesst den Befehl ohne Grenze laufen (Units sind dann ueber TimeoutStartSec
# begrenzt, manuelle Laeufe nicht - deshalb Pruefung nicht ohne Not entfernen).
# Rueckgabewert bei Zeitueberschreitung ist einheitlich 124 - BusyBox und
# util-linux melden einen Timeout naemlich unterschiedlich (siehe unten).
harte_grenze() {
  _hg_secs=$1
  shift
  if ! command -v timeout >/dev/null 2>&1; then
    "$@"
    return $?
  fi
  # _hg_rc in der else-Abzweigung holen, NICHT nach dem fi: der Status eines
  # if-Statements mit falscher Bedingung und ohne else ist 0 (POSIX), nach dem
  # fi stuende also 0 in _hg_rc und ein Timeout waere ununterscheidbar.
  if timeout "$_hg_secs" "$@"; then
    return 0
  else
    _hg_rc=$?
  fi
  # Normalisieren, damit Aufrufe nur EINEN Timeout-Fall behandeln: util-linux
  # meldet 124, BusyBox gibt den Status des Kindes weiter - ein Kind, das auf
  # SIGTERM sauber Raeum-Arbeit macht und dann exit 2 sagt, kommt dort als 143
  # (128+15) heraus, im Alpine-Container also fast immer. Beides ist "Grenze
  # erreicht". (set -eu: der Rueckgabewert kommt aus der else-Abzweigung, nie
  # aus einer nackten Zuweisung.)
  if [ "$_hg_rc" -eq 143 ]; then
    _hg_rc=124
  fi
  return "$_hg_rc"
}

# Frische-Check fuer App-erzeugte Dumps/Exporte (Immich-DB-Dumps,
# Paperless-Export): Die Apps erzeugen ihre DB-Backups selbst, der Stack
# kopiert nur Dateien. Rueckgabe 0 = mindestens eine Datei juenger als $2
# Tage; 1 = Verzeichnis fehlt oder alles aelter. Der Aufrufer entscheidet
# ueber note_failure (Busybox-find, Ganzzahl-Tage).
dir_has_recent_file() {
  [ -d "$1" ] || return 1
  [ -n "$(find "$1" -type f -mtime -"$2" 2>/dev/null | head -n 1)" ]
}

# Prueft einen rclone-ZIELPFAD, BEVOR Daten fliegen sollen. Liegt am Zielpfad
# ein gleichnamiges OBJEKT (z. B. ein "Ordner", der je nach Tool ohne
# schliessenden Slash als 0-Byte-Objekt angelegt wurde), bricht JEDER Copy
# darauf mit "Failed to create file system for '<ziel>': is a file not a
# directory" ab - erst mitten im Lauf, waehrend die uebrigen Ziele schon
# kopiert wurden. Die Remote-Pruefung auf der Wurzel ('lsd remote:') faengt das
# nicht, weil sie nur Bucket bzw. Drive-Root sieht. 'lsf --max-depth 1' ist
# genau der NewFs-Schritt, an dem spaeter jeder Copy haengt, und kostet eine
# LIST. Rueckgabe 1 NUR bei diesem Befund; andere Fehler (Ordner beim Erstlauf
# noch nicht vorhanden, AccessDenied, Netzwerk) bleiben ein Hinweis - dafuer
# prueft init.sh die Erreichbarkeit der Remotes separat. Der Text wird auch im
# Erfolgsfall geprueft, damit der Befund nicht untergeht, falls rclone ihn je
# nach Version auf stdout und mit Exit 0 meldet. Kein 'local' (Bashismus):
# Unterstrich-Praefix genuegt als Namensraum fuer die zwei globalen Variablen.
check_rclone_target() {
  if _crct_out=$(rclone lsf "$1" --max-depth 1 $RCLONE_PROBE_FLAGS 2>&1); then
    _crct_rc=0
  else
    _crct_rc=$?
  fi
  _crct_remote=${1%%:*}
  case "$_crct_out" in
    *"is a file not a directory"*)
      log "CRITICAL: Zielpfad '$1' ist ein Objekt, kein Ordner/Prefix - dorthin kann rclone nichts kopieren"
      return 1
      ;;
    *"AccessDenied"*|*"NoSuchBucket"*)
      # Kein "Prefix fehlt noch": AccessDenied heisst, dass der Bucket fuer
      # DIESEN Key nicht existiert (Ceph meldet dafuer immer 403, nie
      # NoSuchBucket). Bei in der Hetzner Console angelegten Buckets ist der
      # S3-Name die generierte Bucket-ID, nicht der vergebene Name; danach
      # project_id des Keys und region/endpoint pruefen. Hinweis statt Abbruch,
      # weil init.sh die Remote-Erreichbarkeit separat prueft.
      log "Hinweis: Zielpfad '$1' liefert AccessDenied - Bucket-Name fuer diesen Key nicht vorhanden; sichtbare Namen: 'rclone lsd $_crct_remote:' (Hetzner-Console-Anlage: S3-Name = Bucket-ID), dann Projekt des Keys und region/endpoint"
      _crct_hinted=1
      ;;
    *) _crct_hinted=0 ;;
  esac
  if [ "$_crct_rc" -ne 0 ] && [ "${_crct_hinted:-0}" -eq 0 ]; then
    log "Hinweis: Zielpfad '$1' nicht bestaetigt: $(printf '%s' "$_crct_out" | tr '\n' ' ' | cut -c1-160)"
  fi
  return 0
}

restic_unlock() {
  if [ "$GDRIVE_ENABLED" = "yes" ]; then
    restic -r "$GDRIVE_REPO" unlock --remove-all >/dev/null 2>&1 || true
  fi
  if [ "$S3_ENABLED" = "yes" ] && [ -d "$S3_LOCAL_REPO" ]; then
    restic -r "$S3_LOCAL_REPO" unlock --remove-all >/dev/null 2>&1 || true
  fi
}
