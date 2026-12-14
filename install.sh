#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail

if [ "$EUID" -ne 0 ]; then
    echo "Please run as root (e.g. sudo ./install.sh [--interactive])"
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE}")" && pwd)"

echo "Installing Compose Guardian scripts to /usr/local/bin..."
for f in "$SCRIPT_DIR"/bin/*; do
    install -o root -g root -m 755 "$f" "/usr/local/bin/$(basename "$f")"
done

mkdir -p /etc/compose-guardian
chmod 750 /etc/compose-guardian

if [ "${1:-}" = "--interactive" ] || [ "${1:-}" = "-i" ]; then
    /usr/local/bin/compose-guardian-configure.sh
    exit 0
fi

if [ ! -f /etc/compose-guardian/guardian.env ]; then
    install -o root -g root -m 600 "$SCRIPT_DIR/config/guardian.env.example" /etc/compose-guardian/guardian.env
    sed -i "s/^STORAGE_NODE=.*/STORAGE_NODE=\"$(hostname)\"/" /etc/compose-guardian/guardian.env
    echo "  -> Created /etc/compose-guardian/guardian.env (single-node mode)"
fi

if [ ! -f /etc/compose-guardian/notify.env ]; then
    install -o root -g root -m 600 "$SCRIPT_DIR/config/notify.env.example" /etc/compose-guardian/notify.env
    echo "  -> Created /etc/compose-guardian/notify.env"
fi

if [ ! -f /etc/compose-guardian/nodes.conf ]; then
    hostname > /etc/compose-guardian/nodes.conf
    chmod 644 /etc/compose-guardian/nodes.conf
    echo "  -> Created /etc/compose-guardian/nodes.conf with $(hostname)"
fi

echo ""
echo "Installation complete."
echo "  - Run 'sudo compose-guardian-configure.sh' for interactive setup"
echo "  - Run 'compose-guardian-orchestrator.sh --dry-run' to test"
