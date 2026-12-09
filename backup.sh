#!/bin/bash
set -euo pipefail

BASE_DIR="/home/madan/vaultwarden"
DATA_DIR="$BASE_DIR/vw-data"
PASS_FILE="/root/.vw-backup-pass"
RETENTION_DAYS=30
TIMESTAMP=$(date +"%Y-%m-%d_%H-%M-%S")
FILENAME="vw-backup-$TIMESTAMP.tar.gz.gpg"

if [ ! -s "$PASS_FILE" ]; then
    echo "Error: Password file $PASS_FILE is missing or empty" >&2
    exit 1
fi

# Stage in /dev/shm (RAM) so zero backup bytes are written to the SD card
WORK_DIR=$(mktemp -d -p /dev/shm vw-backup.XXXXXX)
STAGING_DIR="$WORK_DIR/staging"
ARCHIVE="$WORK_DIR/$FILENAME"
mkdir -p "$STAGING_DIR"

trap 'rm -rf "$WORK_DIR"' EXIT

# 1. Safely snapshot the live SQLite database into RAM
if [ -f "$DATA_DIR/db.sqlite3" ]; then
    sqlite3 "$DATA_DIR/db.sqlite3" ".backup '$STAGING_DIR/db.sqlite3'"
else
    echo "Error: db.sqlite3 not found in $DATA_DIR" >&2
    exit 1
fi

# 2. Copy config, attachments, sends, and RSA keys (if present) into RAM
for item in config.json attachments sends rsa_key.pem rsa_key.pub.pem rsa_key.der rsa_key.pub.der; do
    if [ -e "$DATA_DIR/$item" ]; then
        cp -a "$DATA_DIR/$item" "$STAGING_DIR/"
    fi
done

# 3. Compress & password-encrypt (AES256 symmetric) in RAM, then free staging RAM
tar -czf - -C "$STAGING_DIR" . | gpg --symmetric --cipher-algo AES256 \
    --batch --yes --passphrase-file "$PASS_FILE" -o "$ARCHIVE"
rm -rf "$STAGING_DIR"

# 4. Upload directly to Dropbox and Box with low-RAM Go settings, then prune old cloud backups
export GOGC=40
export GOMEMLIMIT=80MiB
export GOMAXPROCS=1

EXIT_CODE=0
for REMOTE in dropbox box; do
    if rclone copyto "$ARCHIVE" "${REMOTE}:VaultwardenBackups/${FILENAME}" \
        --transfers 1 --checkers 1 --buffer-size 0M --use-mmap; then
        rclone delete "${REMOTE}:VaultwardenBackups" \
            --min-age "${RETENTION_DAYS}d" \
            --include "vw-backup-*.tar.gz.gpg" \
            --checkers 1
        echo "Uploaded and pruned on ${REMOTE}: ${FILENAME}"
    else
        echo "ERROR: Upload failed for ${REMOTE}" >&2
        EXIT_CODE=1
    fi
done

exit "$EXIT_CODE"
