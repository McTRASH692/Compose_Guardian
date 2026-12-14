#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail

if [ "$EUID" -ne 0 ]; then
    echo "Please run as root (e.g. sudo compose-guardian-configure.sh)"
    exit 1
fi

GUARDIAN_ENV="/etc/compose-guardian/guardian.env"
NOTIFY_ENV="/etc/compose-guardian/notify.env"
NODES_CONF="/etc/compose-guardian/nodes.conf"
mkdir -p /etc/compose-guardian

ask() {
    local prompt="$1" default="$2" var
    read -rp "$prompt [$default]: " var </dev/tty
    echo "${var:-$default}"
}

echo "=========================================="
echo "   Compose Guardian Interactive Setup"
echo "=========================================="

MODE=$(ask "Setup mode? (single / multi)" "single")
DEF_HOST=$(hostname)
DEF_USER="${SUDO_USER:-deploy}"

if [ "$MODE" = "single" ]; then
    STORAGE_NODE="$DEF_HOST"
    STORAGE_HOST="127.0.0.1"
    echo "$DEF_HOST" > "$NODES_CONF"
    chmod 644 "$NODES_CONF"
else
    STORAGE_NODE=$(ask "Controller/Storage hostname" "$DEF_HOST")
    STORAGE_HOST=$(ask "Controller/Storage LAN IP or FQDN" "127.0.0.1")
    grep -qxF "$STORAGE_NODE" "$NODES_CONF" 2>/dev/null || echo "$STORAGE_NODE" >> "$NODES_CONF"
fi

SSH_USER=$(ask "Deployment SSH username (with passwordless sudo)" "$DEF_USER")
COMPOSE_ROOT=$(ask "Docker Compose root directory" "/opt/docker/compose_files")
FAILED_DIR=$(ask "Failed update quarantine directory" "/opt/docker/failed_updates")
BACKUP_BASE=$(ask "Central backup storage directory" "/srv/backups/compose-guardian")
DAILY_KEEP=$(ask "Daily backups to retain" "7")
WEEKLY_KEEP=$(ask "Weekly (Sunday) backups to retain" "4")

cat << CFG > "$GUARDIAN_ENV"
# SPDX-License-Identifier: GPL-3.0-or-later
STORAGE_NODE="$STORAGE_NODE"
STORAGE_HOST="$STORAGE_HOST"
SSH_USER="$SSH_USER"
COMPOSE_ROOT="$COMPOSE_ROOT"
FAILED_DIR="$FAILED_DIR"
BACKUP_BASE="$BACKUP_BASE"
DAILY_KEEP=$DAILY_KEEP
WEEKLY_KEEP=$WEEKLY_KEEP
PRIMARY_DNS_NODE="$STORAGE_NODE"
CFG
chmod 600 "$GUARDIAN_ENV"
echo "✅ Saved $GUARDIAN_ENV"

echo ""
SETUP_NOTIFY=$(ask "Configure notifications now? (y/n)" "n")
if [[ "$SETUP_NOTIFY" =~ ^[Yy]$ ]]; then
    DISCORD_WEBHOOK_URL=$(ask "Discord Webhook URL (leave blank to skip)" "")
    TELEGRAM_BOT_TOKEN=$(ask "Telegram Bot Token (leave blank to skip)" "")
    TELEGRAM_CHAT_ID=""
    [ -n "$TELEGRAM_BOT_TOKEN" ] && TELEGRAM_CHAT_ID=$(ask "Telegram Chat ID" "")
    NTFY_URL=$(ask "ntfy Topic URL (leave blank to skip)" "")
    NTFY_TOKEN=""
    [ -n "$NTFY_URL" ] && NTFY_TOKEN=$(ask "ntfy Access Token (optional)" "")
    GOTIFY_URL=$(ask "Gotify Server URL (leave blank to skip)" "")
    GOTIFY_TOKEN=""
    [ -n "$GOTIFY_URL" ] && GOTIFY_TOKEN=$(ask "Gotify App Token" "")
    SLACK_WEBHOOK_URL=$(ask "Slack Webhook URL (leave blank to skip)" "")
    MATRIX_URL=$(ask "Matrix Homeserver URL (leave blank to skip)" "")
    MATRIX_ROOM_ID=""
    MATRIX_TOKEN=""
    if [ -n "$MATRIX_URL" ]; then
        MATRIX_ROOM_ID=$(ask "Matrix Room ID or Alias" "")
        MATRIX_TOKEN=$(ask "Matrix Access Token" "")
    fi
    WEBHOOK_URL=$(ask "Generic JSON Webhook URL (leave blank to skip)" "")

    cat << NCFG > "$NOTIFY_ENV"
# SPDX-License-Identifier: GPL-3.0-or-later
DISCORD_WEBHOOK_URL="$DISCORD_WEBHOOK_URL"
TELEGRAM_BOT_TOKEN="$TELEGRAM_BOT_TOKEN"
TELEGRAM_CHAT_ID="$TELEGRAM_CHAT_ID"
NTFY_URL="$NTFY_URL"
NTFY_TOKEN="$NTFY_TOKEN"
GOTIFY_URL="$GOTIFY_URL"
GOTIFY_TOKEN="$GOTIFY_TOKEN"
SLACK_WEBHOOK_URL="$SLACK_WEBHOOK_URL"
MATRIX_URL="$MATRIX_URL"
MATRIX_ROOM_ID="$MATRIX_ROOM_ID"
MATRIX_TOKEN="$MATRIX_TOKEN"
WEBHOOK_URL="$WEBHOOK_URL"
NCFG
    chmod 600 "$NOTIFY_ENV"
    echo "✅ Saved $NOTIFY_ENV"
fi

echo ""
echo "🎉 Setup complete! Run 'compose-guardian-orchestrator.sh --dry-run' to verify."
