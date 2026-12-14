#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail

if [ "$EUID" -ne 0 ]; then
    echo "Please run as root (e.g. sudo compose-guardian-restore.sh)"
    exit 1
fi

[ -f /etc/compose-guardian/guardian.env ] && source /etc/compose-guardian/guardian.env

HOST_LABEL="$(hostname)"
STORAGE_NODE="${STORAGE_NODE:-$HOST_LABEL}"
STORAGE_HOST="${STORAGE_HOST:-127.0.0.1}"
SSH_USER="${SSH_USER:-deploy}"
BACKUP_BASE="${BACKUP_BASE:-/srv/backups/compose-guardian}"
COMPOSE_ROOT="${COMPOSE_ROOT:-/opt/docker/compose_files}"
FAILED_DIR="${FAILED_DIR:-/opt/docker/failed_updates}"

on_store() {
    local opts=(-o BatchMode=yes -o ConnectTimeout=10)
    if [ "$HOST_LABEL" = "$STORAGE_NODE" ] || [ "$STORAGE_HOST" = "127.0.0.1" ] || [ "$STORAGE_HOST" = "localhost" ]; then
        bash -c "$1"
    else
        sudo -u "$SSH_USER" ssh "${opts[@]}" -o StrictHostKeyChecking=accept-new "${SSH_USER}@${STORAGE_HOST}" "$1"
    fi
}

usage() {
    cat << USAGE
Usage:
  $0 --list [host]                         List available snapshots (daily, weekly, latest)
  $0 <stack> [tier] [snapshot-date]        Restore a stack on the local host
                                           tier: latest (default), daily, or weekly
Examples:
  $0 --list
  $0 my-app latest
  $0 my-app daily 2026-12-14
USAGE
    exit 1
}

[ $# -lt 1 ] && usage

if [ "$1" = "--list" ]; then
    TARGET_HOST="${2:-$HOST_LABEL}"
    echo "=== Available Backups for '$TARGET_HOST' ==="
    on_store "find '$BACKUP_BASE' -path '*/$TARGET_HOST/*' -name '*.tar.gz' ! -name '*.volumes.tar.gz' 2>/dev/null | sort"
    exit 0
fi

STACK="$1"
TIER="${2:-latest}"
SNAP_DATE="${3:-}"

case "$TIER" in
    latest)
        REMOTE_PREFIX="$BACKUP_BASE/latest/$HOST_LABEL/$STACK"
        ;;
    daily|weekly)
        if [ -z "$SNAP_DATE" ]; then
            SNAP_DATE=$(on_store "ls -1 '$BACKUP_BASE/$TIER' 2>/dev/null | sort | tail -n 1" || true)
            [ -z "$SNAP_DATE" ] && { echo "❌ No $TIER snapshots found."; exit 1; }
            echo "Using most recent $TIER snapshot: $SNAP_DATE"
        fi
        REMOTE_PREFIX="$BACKUP_BASE/$TIER/$SNAP_DATE/$HOST_LABEL/$STACK"
        ;;
    *)
        usage
        ;;
esac

on_store "[ -f '${REMOTE_PREFIX}.tar.gz' ]" || {
    echo "❌ Archive not found on storage host: ${REMOTE_PREFIX}.tar.gz"
    exit 1
}

TARGET_DIR=$(docker ps -aq --filter "label=com.docker.compose.project=$STACK" |
    xargs -r docker inspect --format '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' 2>/dev/null |
    head -n 1 || true)
[ -z "$TARGET_DIR" ] && TARGET_DIR="$COMPOSE_ROOT/$STACK"

echo "⚠️  This will stop '$STACK', quarantine '$TARGET_DIR' to '$FAILED_DIR', and restore from ${REMOTE_PREFIX}.tar.gz"
read -rp "Continue? [y/N]: " CONFIRM </dev/tty
[[ "$CONFIRM" =~ ^[Yy]$ ]] || { echo "Aborted."; exit 0; }

TMP_DIR=$(mktemp -d -p /var/tmp "cg_rest_${STACK}_XXXXXX")
trap 'rm -rf "$TMP_DIR"' EXIT

echo "1. Downloading & verifying archive integrity..."
on_store "cat '${REMOTE_PREFIX}.tar.gz'" > "$TMP_DIR/files.tar.gz"
tar -tzf "$TMP_DIR/files.tar.gz" >/dev/null

HAS_VOLS=false
if on_store "[ -f '${REMOTE_PREFIX}.volumes.tar.gz' ]"; then
    on_store "cat '${REMOTE_PREFIX}.volumes.tar.gz'" > "$TMP_DIR/volumes.tar.gz"
    tar -tzf "$TMP_DIR/volumes.tar.gz" >/dev/null
    HAS_VOLS=true
fi

echo "2. Stopping running containers for '$STACK'..."
CIDS=$(docker ps -q --filter "label=com.docker.compose.project=$STACK" || true)
[ -n "$CIDS" ] && docker stop $CIDS >/dev/null

if [ -d "$TARGET_DIR" ]; then
    echo "3. Moving existing folder to $FAILED_DIR/${STACK}.pre-restore..."
    mkdir -p "$FAILED_DIR"
    rm -rf "${FAILED_DIR:?}/${STACK}.pre-restore"
    mv "$TARGET_DIR" "$FAILED_DIR/${STACK}.pre-restore"
fi

echo "4. Extracting project directory..."
mkdir -p "$(dirname "$TARGET_DIR")"
tar -xzpf "$TMP_DIR/files.tar.gz" -C "$(dirname "$TARGET_DIR")"

if [ "$HAS_VOLS" = true ]; then
    echo "5. Restoring local named volumes..."
    VOL_PATHS=$(tar -tzf "$TMP_DIR/volumes.tar.gz" | awk -F/ '/_data/ {print "/"$1"/"$2"/"$3"/"$4"/"$5}' | sort -u)
    for vp in $VOL_PATHS; do
        [[ "$vp" == */volumes/*/_data ]] && [ -d "$vp" ] && find "$vp" -mindepth 1 -delete
    done
    tar -xzpf "$TMP_DIR/volumes.tar.gz" -C /
fi

echo "6. Starting stack..."
CFG_FILES=$(docker ps -aq --filter "label=com.docker.compose.project=$STACK" |
    xargs -r docker inspect --format '{{index .Config.Labels "com.docker.compose.project.config_files"}}' 2>/dev/null |
    tr ',' '\n' | grep -v '^$' | sort -u || true)

DC_ARGS=(--project-directory "$TARGET_DIR")
if [ -n "$CFG_FILES" ]; then
    while IFS= read -r f; do [ -f "$f" ] && DC_ARGS+=(-f "$f"); done <<< "$CFG_FILES"
else
    for f in "$TARGET_DIR/docker-compose.yml" "$TARGET_DIR/compose.yml" "$TARGET_DIR/docker-compose.${STACK}.yml"; do
        [ -f "$f" ] && { DC_ARGS+=(-f "$f"); break; }
    done
fi

if [ -f "$TARGET_DIR/.env.age" ] && [ -x /usr/local/bin/dc-age ]; then
    /usr/local/bin/dc-age "$TARGET_DIR" up -d
else
    docker compose "${DC_ARGS[@]}" up -d
fi

echo "✅ Restore of '$STACK' complete!"
