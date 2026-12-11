#!/bin/bash
set -euo pipefail

REMOTE="${1:-}"
FILENAME="${2:-}"

BASE_DIR="/home/madan/vaultwarden"
COMPOSE_FILE="$BASE_DIR/docker-compose.yml"
DATA_DIR="$BASE_DIR/vw-data"
PASS_FILE="/root/.vw-backup-pass"
CONTAINER_NAME="vaultwarden"

if [[ "$REMOTE" != "dropbox" && "$REMOTE" != "box" ]]; then
    echo "Usage: sudo /home/madan/vaultwarden/restore.sh <dropbox|box> [optional-backup-filename]" >&2
    exit 1
fi

BACKUP_PASS=""
WAS_RUNNING=0
SAFETY_DIR=""

cleanup() {
    BACKUP_PASS=""
    unset BACKUP_PASS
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

# Stop Vaultwarden only if it is currently running
if docker inspect -f '{{.State.Running}}' "$CONTAINER_NAME" 2>/dev/null | grep -qx 'true'; then
    WAS_RUNNING=1
    echo "Vaultwarden is running; stopping before restore..."
    docker compose -f "$COMPOSE_FILE" stop "$CONTAINER_NAME"
else
    echo "Vaultwarden is not running; skipping stop step."
fi

if [ -d "$DATA_DIR" ]; then
    SAFETY_DIR="${DATA_DIR}_pre_restore_$(date +%s)"
    echo "Moving current data to $SAFETY_DIR..."
    mv "$DATA_DIR" "$SAFETY_DIR"
fi

mkdir -p "$DATA_DIR"

echo "Streaming and decrypting ${REMOTE}:VaultwardenBackups/${FILENAME}..."
rclone cat "${REMOTE}:VaultwardenBackups/${FILENAME}" --buffer-size 0M \
    | gpg --decrypt --batch --pinentry-mode loopback --passphrase "$BACKUP_PASS" \
    | tar -xzf - -C "$DATA_DIR"

if [ "$WAS_RUNNING" -eq 1 ]; then
    echo "Starting Vaultwarden..."
    docker compose -f "$COMPOSE_FILE" start "$CONTAINER_NAME"
else
    echo "Vaultwarden was not running before restore; leaving it stopped (start with: docker compose -f $COMPOSE_FILE up -d)."
fi

echo "Restore complete! Once verified, you can remove $SAFETY_DIR."
