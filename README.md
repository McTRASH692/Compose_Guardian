<!-- SPDX-License-Identifier: GPL-3.0-or-later -->

# Compose Guardian

[![License: GPL v3](https://img.shields.io/badge/License-GPL%20v3-blue)](https://www.gnu.org/licenses/gpl-3.0)
[![Shell: Bash](https://img.shields.io/badge/Shell-Bash-4EAA25?logo=gnubash&logoColor=white)](https://www.gnu.org/software/bash/)
[![Python: 3](https://img.shields.io/badge/Python-3-3776AB?logo=python&logoColor=white)](https://www.python.org/)
[![Docker Compose](https://img.shields.io/badge/Docker-Compose-2496ED?logo=docker&logoColor=white)](https://www.docker.com/)

A multi-host cold-backup, automated image update, health-verification, and automatic rollback orchestrator for Docker Compose stacks.

## Why Compose Guardian?
Standard container auto-updaters pull and restart images blindly—meaning a broken `:latest` build or failed database migration can take down services or corrupt data. Compose Guardian wraps every update and nightly backup in strict safety gates:

- **Pre-Update & Nightly Cold Backups:** Briefly stops Compose stacks so database files are consistent, archives the stack folder and plain local named volumes atomically (`gzip -t` verified before replacing old archives), and streams them over SSH to a central storage host.
- **Multi-Host Sequencing (HA DNS Safe):** Updates standard application stacks in parallel across nodes, then steps through DNS stacks (`pihole`, `pi-hole`, `unbound`, `keepalived`, `dns`, `adguard`) **one node at a time** so Keepalived VIP failover keeps DNS alive.
- **Multi-Stage Health Verification:** Waits for Docker `HEALTHCHECK` status to settle, checks restart counts, tests TCP connections on published ports, and sends live UDP DNS queries (`example.com`) for DNS stacks.
- **Full Data + Image Rollback:** If an update fails verification, Compose Guardian stops the stack, moves the broken directory to `failed_updates/` for inspection, restores the pre-update files and named volume data, retags the previous Docker images, and restarts the stack.
- **Custom & Multi-File Compose Support:** Resolves active Compose files directly from Docker container labels (`com.docker.compose.project.config_files`), supporting split-file stacks (`-f a.yml -f b.yml`) and custom filenames (`docker-compose.<stack>.yml`).
- **Sablier & Encrypted `.env.age` Aware:** Preserves sleeping `sablier.enable=true` containers after updating and supports `dc-age` encrypted files.

## Repository Layout
```text
Compose_Guardian/
├── bin/
│   ├── compose-guardian-orchestrator.sh   # Central multi-host coordinator & node onboarding CLI
│   ├── compose-guardian-update.sh         # Per-host cold backup, image update, verification & rollback
│   ├── compose-guardian-backup.sh         # Per-host nightly cold backup with daily/weekly retention
│   └── check-image-update.py              # Registry digest & local build check helper
├── bin/compose-guardian-notify.sh         # Multi-channel notification dispatcher
├── config/
│   ├── notify.env.example                 # Notification template (Discord, Telegram, ntfy, Gotify, Slack, Matrix)
│   └── nodes.conf.example                 # Managed node list template
└── install.sh                             # Installs scripts and config templates on the controller node
```

## Installation & Quick Start

1. **Install on your primary controller / storage host:**
   ```bash
   git clone https://github.com/McTRASH692/Compose_Guardian
   cd Compose_Guardian
   sudo ./install.sh
   ```

2. **Configure notifications (optional):**
   Edit `/etc/compose-guardian/notify.env` (`chmod 600`) and fill in credentials for one or more supported channels (**Discord**, **Telegram**, **ntfy**, **Gotify**, **Slack**, **Matrix**, or **Generic JSON Webhook**).

3. **Onboard Docker hosts:**
   Each target node requires SSH key access and passwordless `sudo` for your deployment user (`SSH_USER`, default `deploy`). Run:
   ```bash
   compose-guardian-orchestrator.sh --add-node <hostname-or-ip>
   ```
   This automatically authorizes return SSH keys to the storage host, deploys the scripts, registers the node in `/etc/compose-guardian/nodes.conf`, and runs a verification dry-run.

4. **Test safely with `--dry-run`:**
   ```bash
   compose-guardian-orchestrator.sh --dry-run
   ```

5. **Schedule nightly execution via cron:**
   ```cron
   0 3 * * * /usr/local/bin/compose-guardian-orchestrator.sh >> /var/log/compose-guardian.log 2>&1
   ```

## CLI Reference
```bash
compose-guardian-orchestrator.sh                    # Run full update + backup cycle across all nodes
compose-guardian-orchestrator.sh --dry-run          # Preview pending updates & backup checks safely
compose-guardian-orchestrator.sh --add-node HOST    # Provision, authorize & register a new node
compose-guardian-orchestrator.sh --remove-node HOST # Unregister a node (keeps existing backups)
compose-guardian-orchestrator.sh --list-nodes       # List registered nodes
```

## Single-Node & Interactive Setup
- **Single-Node Default:** Running `sudo ./install.sh` automatically sets `STORAGE_NODE` and `nodes.conf` to the local hostname so Compose Guardian runs locally without SSH.
- **Interactive Wizard:** Run `sudo ./install.sh --interactive` (or `sudo compose-guardian-configure.sh`) to configure `guardian.env` and `notify.env` via prompts.

## On-Demand Restore & Systemd
- **List Snapshots:** `sudo compose-guardian-restore.sh --list`
- **Restore Stack:** `sudo compose-guardian-restore.sh <stack> [latest|daily|weekly] [YYYY-MM-DD]`
- **Systemd Timer:** Copy `systemd/compose-guardian.{service,timer}` to `/etc/systemd/system/` and run `systemctl enable --now compose-guardian.timer`.

## License
This project is licensed under the **GNU General Public License v3.0 (GPLv3)** — see the [LICENSE](LICENSE) file for details. Any derivative work or redistribution must remain open source under GPLv3.
