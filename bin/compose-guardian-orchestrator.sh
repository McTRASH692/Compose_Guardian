#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail

source /usr/local/bin/compose-guardian-notify.sh

NODES_FILE="/etc/compose-guardian/nodes.conf"
[ -f /etc/compose-guardian/guardian.env ] && source /etc/compose-guardian/guardian.env
STORAGE_HOST="${STORAGE_HOST:-127.0.0.1}"
STORAGE_NODE="${STORAGE_NODE:-$(hostname)}"
SSH_USER="${SSH_USER:-deploy}"

load_nodes() {
    if [ -f "$NODES_FILE" ]; then
        mapfile -t NODES < <(grep -Ev '^\s*(#|$)' "$NODES_FILE")
    else
        NODES=("$(hostname)")
    fi
}

add_node() {
    local target="${1:-}"
    [ -z "$target" ] && { echo "Usage: $0 --add-node <hostname-or-ip>"; exit 1; }

    echo "=== Onboarding node: $target ==="
    echo "1. Checking SSH and passwordless sudo on ${SSH_USER:-deploy}@$target..."
    ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 "${SSH_USER:-deploy}@$target" "sudo -n true" || {
        echo "❌ Failed: Ensure '${SSH_USER:-deploy}@$target' accepts SSH keys from "${STORAGE_NODE:-node1}" and has passwordless sudo."
        exit 1
    }

    echo "2. Authorizing return SSH key from $target -> "${STORAGE_NODE:-node1}" ($STORAGE_HOST)..."
    local pubkey
    pubkey=$(ssh -o BatchMode=yes "${SSH_USER:-deploy}@$target" '
        [ -f ~/.ssh/id_ed25519.pub ] || [ -f ~/.ssh/id_rsa.pub ] || ssh-keygen -t ed25519 -N "" -f ~/.ssh/id_ed25519 >/dev/null
        cat ~/.ssh/id_ed25519.pub 2>/dev/null || cat ~/.ssh/id_rsa.pub
    ')
    mkdir -p ~/.ssh && chmod 700 ~/.ssh
    touch ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys
    grep -qxF "$pubkey" ~/.ssh/authorized_keys || echo "$pubkey" >> ~/.ssh/authorized_keys

    # Prime host key on target for STORAGE_HOST
    ssh -o BatchMode=yes "${SSH_USER:-deploy}@$target" "ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 ${SSH_USER:-deploy}@$STORAGE_HOST true"

    echo "3. Deploying homelab scripts & Matrix config to $target..."
    local tmp_env="/tmp/homelab-notify.env.$$"
    sudo cp /etc/compose-guardian/notify.env "$tmp_env" && sudo chown "${SUDO_USER:-$USER}:${SUDO_USER:-$USER}" "$tmp_env"
    scp -q /usr/local/bin/compose-guardian-backup.sh /usr/local/bin/compose-guardian-update.sh /usr/local/bin/check-image-update.py /usr/local/bin/compose-guardian-notify.sh compose-guardian-configure.sh compose-guardian-restore.sh "$tmp_env" "${SSH_USER:-deploy}@$target:/tmp/"
    rm -f "$tmp_env"

    ssh -o BatchMode=yes "${SSH_USER:-deploy}@$target" '
        sudo install -o root -g root -m 755 /tmp/compose-guardian-backup.sh /usr/local/bin/compose-guardian-backup.sh &&
        sudo install -o root -g root -m 755 /tmp/compose-guardian-update.sh /usr/local/bin/compose-guardian-update.sh &&
        sudo install -o root -g root -m 755 /tmp/check-image-update.py /usr/local/bin/check-image-update.py &&
        sudo install -o root -g root -m 755 /tmp/compose-guardian-notify.sh /usr/local/bin/compose-guardian-notify.sh &&
        sudo install -o root -g root -m 755 /tmp/compose-guardian-configure.sh /usr/local/bin/compose-guardian-configure.sh &&
        sudo install -o root -g root -m 755 /tmp/compose-guardian-restore.sh /usr/local/bin/compose-guardian-restore.sh &&
        sudo install -o root -g root -m 755 /tmp/compose-guardian-configure.sh /usr/local/bin/compose-guardian-configure.sh &&
        sudo install -o root -g root -m 755 /tmp/compose-guardian-restore.sh /usr/local/bin/compose-guardian-restore.sh &&
        sudo install -o root -g root -m 600 /tmp/homelab-notify.env.* /etc/compose-guardian/notify.env &&
        rm -f /tmp/compose-guardian-backup.sh /tmp/compose-guardian-update.sh /tmp/check-image-update.py /tmp/compose-guardian-notify.sh /tmp/compose-guardian-configure.sh /tmp/compose-guardian-restore.sh /tmp/compose-guardian-configure.sh /tmp/compose-guardian-restore.sh /tmp/homelab-notify.env.*
    '

    echo "4. Registering $target in $NODES_FILE..."
    if ! grep -qxF "$target" "$NODES_FILE" 2>/dev/null; then
        echo "$target" | sudo tee -a "$NODES_FILE" >/dev/null
    fi

    echo "5. Running verification dry-run on $target..."
    ssh -o BatchMode=yes "${SSH_USER:-deploy}@$target" "sudo /usr/local/bin/compose-guardian-update.sh all --dry-run && sudo /usr/local/bin/compose-guardian-backup.sh --dry-run"
    echo "✅ Node '$target' successfully added and verified!"
}

remove_node() {
    local target="${1:-}"
    [ -z "$target" ] && { echo "Usage: $0 --remove-node <hostname-or-ip>"; exit 1; }
    sudo sed -i "\|^${target}$|d" "$NODES_FILE"
    echo "✅ Removed '$target' from $NODES_FILE (existing backups kept on disk)."
}

DRY_FLAG=""
case "${1:-}" in
    --add-node)    add_node "${2:-}"; exit 0 ;;
    --remove-node) remove_node "${2:-}"; exit 0 ;;
    --list-nodes)  load_nodes; printf "%s\n" "${NODES[@]}"; exit 0 ;;
    --dry-run)     DRY_FLAG="--dry-run" ;;
    "")            ;;
    *)             echo "Usage: $0 [--dry-run | --add-node <host> | --remove-node <host> | --list-nodes]"; exit 1 ;;
esac

load_nodes
TMP_DIR="/tmp/homelab_orch_$$"
mkdir -p "$TMP_DIR"

run_node() {
    local node="$1"
    local mode="$2"
    local out_file="$TMP_DIR/${node}_${mode}.log"
    if [ "$node" = "$STORAGE_NODE" ] || [ "$STORAGE_HOST" = "127.0.0.1" ] || [ "$STORAGE_HOST" = "localhost" ]; then
        sudo /usr/local/bin/compose-guardian-update.sh "$mode" --quiet $DRY_FLAG > "$out_file" 2>&1 || true
    else
        sudo -u "${SSH_USER:-deploy}" ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15 "${SSH_USER:-deploy}@$node" "sudo /usr/local/bin/compose-guardian-update.sh $mode --quiet $DRY_FLAG" > "$out_file" 2>&1 || true
    fi
}

run_backup() {
    local node="$1"
    local out_file="$TMP_DIR/${node}_backup.log"
    if [ "$node" = "$STORAGE_NODE" ] || [ "$STORAGE_HOST" = "127.0.0.1" ] || [ "$STORAGE_HOST" = "localhost" ]; then
        sudo /usr/local/bin/compose-guardian-backup.sh $DRY_FLAG > "$out_file" 2>&1 || true
    else
        sudo -u "${SSH_USER:-deploy}" ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15 "${SSH_USER:-deploy}@$node" "sudo /usr/local/bin/compose-guardian-backup.sh $DRY_FLAG" > "$out_file" 2>&1 || true
    fi
}

for node in "${NODES[@]}"; do
    run_node "$node" "apps" &
done
wait

for node in "${NODES[@]}"; do
    run_node "$node" "dns"
done

REPORT="🌙 Nightly Homelab Maintenance${DRY_FLAG:+ [DRY-RUN]} ($(date '+%Y-%m-%d')):"
for node in "${NODES[@]}"; do
    APP_LINE=$(grep '^SUMMARY|' "$TMP_DIR/${node}_apps.log" 2>/dev/null | tail -n 1 | cut -d'|' -f2- || echo "⚠️ [$node:apps] $(tail -n 1 "$TMP_DIR/${node}_apps.log" 2>/dev/null || echo 'No summary')")
    DNS_LINE=$(grep '^SUMMARY|' "$TMP_DIR/${node}_dns.log" 2>/dev/null | tail -n 1 | cut -d'|' -f2- || echo "⚠️ [$node:dns] $(tail -n 1 "$TMP_DIR/${node}_dns.log" 2>/dev/null || echo 'No summary')")
    REPORT+=$'\n'"• $APP_LINE"
    REPORT+=$'\n'"• $DNS_LINE"
done

send_notification "$REPORT"

for node in "${NODES[@]}"; do
    run_backup "$node"
done

rm -rf "$TMP_DIR"
echo "$REPORT"
