#!/bin/bash
set -euo pipefail

BASE_DIR="/home/madan/vaultwarden"
COMPOSE_FILE="$BASE_DIR/docker-compose.yml"
DATA_DIR="$BASE_DIR/vw-data"
PASS_FILE="/root/.vw-backup-pass"
CONTAINER_NAME="vaultwarden"
RETENTION_DAYS=30
TIMESTAMP=$(date +"%Y-%m-%d_%H-%M-%S")
FILENAME="vw-backup-$TIMESTAMP.tar.gz.gpg"

BACKUP_PASS=""
WAS_RUNNING=0
WORK_DIR=""

cleanup() {
    BACKUP_PASS=""
    unset BACKUP_PASS
    if [ -n "$WORK_DIR" ] && [ -d "$WORK_DIR" ]; then
        rm -rf "$WORK_DIR"
    fi
}
trap cleanup EXIT

# Load password from /root/.vw-backup-pass if present; otherwise prompt on terminal
if [ -s "$PASS_FILE" ]; then
    IFS= read -r BACKUP_PASS < "$PASS_FILE" || true
fi

if [ -z "${BACKUP_PASS:-}" ]; then
    if [ ! -r /dev/tty ]; then
        echo "Error: $PASS_FILE missing/empty and no interactive TTY available for password prompt." >&2
        exit 1
    fi
    read -r -s -p "Enter backup password (no password file found): " BACKUP_PASS < /dev/tty
    echo "" > /dev/tty
fi

if [ -z "${BACKUP_PASS:-}" ]; then
    echo "Error: Backup password cannot be empty." >&2
    exit 1
fi

# Check if Vaultwarden container is currently running
if docker inspect -f '{{.State.Running}}' "$CONTAINER_NAME" 2>/dev/null | grep -qx 'true'; then
    WAS_RUNNING=1
    echo "Vaultwarden is running; stopping for a clean backup snapshot..."
    docker compose -f "$COMPOSE_FILE" stop "$CONTAINER_NAME"
else
    echo "Vaultwarden is not running; skipping stop step."
fi

# Stage in /dev/shm (RAM) so zero backup bytes are written to the SD card
WORK_DIR=$(mktemp -d -p /dev/shm vw-backup.XXXXXX)
STAGING_DIR="$WORK_DIR/staging"
ARCHIVE="$WORK_DIR/$FILENAME"
mkdir -p "$STAGING_DIR"

# 1. Snapshot SQLite database into RAM (online .backup still works cleanly on stopped/live DB)
if [ -f "$DATA_DIR/db.sqlite3" ]; then
    sqlite3 "$DATA_DIR/db.sqlite3" ".backup '$STAGING_DIR/db.sqlite3'"
else
    echo "Error: db.sqlite3 not found in $DATA_DIR" >&2
    if [ "$WAS_RUNNING" -eq 1 ]; then
        docker compose -f "$COMPOSE_FILE" start "$CONTAINER_NAME" || true
    fi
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
    --batch --pinentry-mode loopback --passphrase "$BACKUP_PASS" -o "$ARCHIVE"
rm -rf "$STAGING_DIR"

# Restart Vaultwarden only if it was running before this script ran
if [ "$WAS_RUNNING" -eq 1 ]; then
    echo "Restarting Vaultwarden..."
    docker compose -f "$COMPOSE_FILE" start "$CONTAINER_NAME"
fi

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
