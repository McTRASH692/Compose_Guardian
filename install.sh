#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail

if [ "$EUID" -ne 0 ]; then
    echo "Please run as root (e.g. sudo ./install.sh)"
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo "Installing Compose Guardian scripts to /usr/local/bin..."
install -o root -g root -m 755 "$SCRIPT_DIR/bin/compose-guardian-orchestrator.sh" /usr/local/bin/compose-guardian-orchestrator.sh
install -o root -g root -m 755 "$SCRIPT_DIR/bin/compose-guardian-update.sh"       /usr/local/bin/compose-guardian-update.sh
install -o root -g root -m 755 "$SCRIPT_DIR/bin/compose-guardian-backup.sh"       /usr/local/bin/compose-guardian-backup.sh
install -o root -g root -m 755 "$SCRIPT_DIR/bin/compose-guardian-notify.sh"       /usr/local/bin/compose-guardian-notify.sh
install -o root -g root -m 755 "$SCRIPT_DIR/bin/check-image-update.py"            /usr/local/bin/check-image-update.py

echo "Setting up /etc/compose-guardian templates..."
mkdir -p /etc/compose-guardian
chmod 750 /etc/compose-guardian

if [ ! -f /etc/compose-guardian/notify.env ]; then
    install -o root -g root -m 600 "$SCRIPT_DIR/config/notify.env.example" /etc/compose-guardian/notify.env
    echo "  -> Created /etc/compose-guardian/notify.env (edit this with your notification credentials)"
else
    echo "  -> Kept existing /etc/compose-guardian/notify.env"
fi

if [ ! -f /etc/compose-guardian/nodes.conf ]; then
    install -o root -g root -m 644 "$SCRIPT_DIR/config/nodes.conf.example" /etc/compose-guardian/nodes.conf
    echo "  -> Created /etc/compose-guardian/nodes.conf (edit or use --add-node)"
else
    echo "  -> Kept existing /etc/compose-guardian/nodes.conf"
fi

echo ""
echo "Installation complete."
echo "Next steps:"
echo "  1. Edit /etc/compose-guardian/notify.env with your preferred notification channel(s)."
echo "  2. Onboard worker nodes: compose-guardian-orchestrator.sh --add-node <hostname-or-ip>"
echo "  3. Run a dry-run test:   compose-guardian-orchestrator.sh --dry-run"
