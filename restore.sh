#!/bin/bash
set -euo pipefail

REMOTE="${1:-}"
FILENAME="${2:-}"
PASS_FILE="/root/.vw-backup-pass"

if [[ "$REMOTE" != "dropbox" && "$REMOTE" != "box" ]]; then
    echo "Usage: sudo /home/madan/vaultwarden/restore.sh <dropbox|box> [optional-backup-filename]" >&2
    exit 1
fi

if [ ! -s "$PASS_FILE" ]; then
    echo "Error: Password file $PASS_FILE is missing or empty" >&2
    exit 1
fi

# Read the first line from /root/.vw-backup-pass into BACKUP_PASS and clear it on exit
IFS= read -r BACKUP_PASS < "$PASS_FILE" || true
if [ -z "${BACKUP_PASS:-}" ]; then
    echo "Error: Backup password in $PASS_FILE is empty" >&2
    exit 1
fi

cleanup() {
    BACKUP_PASS=""
    unset BACKUP_PASS
}
trap cleanup EXIT

export GOGC=40
export GOMEMLIMIT=80MiB
export GOMAXPROCS=1

if [ -z "$FILENAME" ]; then
    FILENAME=$(rclone lsf "${REMOTE}:VaultwardenBackups" --include "vw-backup-*.tar.gz.gpg" --checkers 1 | sort | tail -n 1)
    if [ -z "$FILENAME" ]; then
        echo "Error: No backups found in ${REMOTE}:VaultwardenBackups" >&2
        exit 1
    fi
    echo "Selected latest backup from ${REMOTE}: ${FILENAME}"
fi

BASE_DIR="/home/madan/vaultwarden"
DATA_DIR="$BASE_DIR/vw-data"
SAFETY_DIR=""

echo "Stopping Vaultwarden..."
docker compose -f "$BASE_DIR/docker-compose.yml" down

if [ -d "$DATA_DIR" ]; then
    SAFETY_DIR="${DATA_DIR}_pre_restore_$(date +%s)"
    echo "Moving current data to $SAFETY_DIR..."
    mv "$DATA_DIR" "$SAFETY_DIR"
fi

mkdir -p "$DATA_DIR"

echo "Streaming and decrypting ${REMOTE}:VaultwardenBackups/${FILENAME} using $PASS_FILE..."
rclone cat "${REMOTE}:VaultwardenBackups/${FILENAME}" --buffer-size 0M \
    | gpg --decrypt --batch --pinentry-mode loopback --passphrase "$BACKUP_PASS" \
    | tar -xzf - -C "$DATA_DIR"

echo "Starting Vaultwarden..."
docker compose -f "$BASE_DIR/docker-compose.yml" up -d

echo "Restore complete! Once verified, you can remove $SAFETY_DIR."
