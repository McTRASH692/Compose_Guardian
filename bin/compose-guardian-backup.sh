#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Nightly cold backup of every Compose project that passes a health check.
# Restore (stack stopped): tar -xzpf <date>.files.tar.gz -C <parent of stack folder>
#                          tar -xzpf <date>.volumes.tar.gz -C /
set -uo pipefail
umask 077

source /usr/local/bin/compose-guardian-notify.sh

DRY_RUN=false
[[ "${1:-}" == "--dry-run" ]] && DRY_RUN=true
[ -f /etc/compose-guardian/guardian.env ] && source /etc/compose-guardian/guardian.env
HOST_LABEL="$(hostname)"
STORAGE_NODE="${STORAGE_NODE:-$HOST_LABEL}"
SSH_USER="${SSH_USER:-deploy}"
STORAGE_NODE="${STORAGE_NODE:-$HOST_LABEL}"
SSH_USER="${SSH_USER:-deploy}"
STORAGE_HOST="${STORAGE_HOST:-127.0.0.1}"
BASE="${BACKUP_BASE:-/srv/backups/compose-guardian}"
KEEP_DAILY=7
KEEP_WEEKLY=4
TODAY="$(date +%F)"

on_store() {
    local opts=(-o BatchMode=yes -o ConnectTimeout=10)
    if [ "$HOST_LABEL" = "$STORAGE_NODE" ] || [ "$STORAGE_HOST" = "127.0.0.1" ] || [ "$STORAGE_HOST" = "localhost" ]; then
        bash -c "$1"
    else
        sudo -u "$SSH_USER" ssh "${opts[@]}" -o StrictHostKeyChecking=accept-new "${SSH_USER}@${STORAGE_HOST}" "$1"
    fi
}

# Wait up to 5 minutes for a healthcheck to leave "starting"; prints the final state
health_of() {
    local state waited=0
    while true; do
        state=$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$1" 2>/dev/null) || state=missing
        [ "$state" = "starting" ] && [ $waited -lt 300 ] || break
        sleep 10
        waited=$((waited + 10))
    done
    echo "$state"
}

# Every container must be working. Restart counts are ignored: they build up over weeks.
project_healthy() {
    local proj="$1" cid state sablier exit_code policy health is_dns=false up=0
    [[ "${proj,,}" =~ (pihole|unbound|keepalived|adguard) ]] && is_dns=true
    for cid in $(docker ps -aq --filter "label=com.docker.compose.project=$proj"); do
        read -r state exit_code policy health sablier < <(docker inspect --format '{{.State.Status}} {{.State.ExitCode}} {{or .HostConfig.RestartPolicy.Name "no"}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}} {{index .Config.Labels "sablier.enable"}}' "$cid")
        if [ "$state" != "running" ]; then
            [ "$sablier" = "true" ] && continue                          # asleep on purpose
            [ "$exit_code" = "0" ] && [ "$policy" = "no" ] && continue   # one-shot job
            return 1
        fi
        [ "$health" = "starting" ] && health=$(health_of "$cid")
        [ "$health" = "healthy" ] || [ "$health" = "none" ] || return 1
        check_live "$cid" "$is_dns" || return 1
        up=1
    done
    # A project that is entirely asleep under sablier is fine; one that is just stopped is not
    [ $up -eq 1 ] || [ "$sablier" = "true" ]
}

check_live() {
    local ports p host port
    ports=$(docker port "$1" 2>/dev/null | awk '/\/tcp ->/ {print $NF}' | sort -u)
    for p in $ports; do
        host="${p%:*}" port="${p##*:}"
        case "$host" in 0.0.0.0|"[::]"|"::") host=127.0.0.1 ;; esac
        host="${host#\[}"; host="${host%\]}"
        python3 -c 'import socket,sys; socket.create_connection((sys.argv[1], int(sys.argv[2])), timeout=5).close()' "$host" "$port" 2>/dev/null || return 1
    done
    if [ "$2" = "true" ]; then
        python3 -c "import socket; s=socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.settimeout(4); s.sendto(b'\x12\x34\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x07example\x03com\x00\x00\x01\x00\x01', ('127.0.0.1', 53)); assert len(s.recv(512)) > 12" 2>/dev/null || return 1
    fi
}

store_put() {
    local file="$1" dest="$2"
    on_store "umask 077 && cat > '$dest.partial' && gzip -t '$dest.partial' && mv -f '$dest.partial' '$dest'" < "$file"
}

# Returns 0 ok, 1 failed, 2 not enough space
backup_project() {
    local proj="$1" dir="$2" tmp cid mp need free_tmp free_store rc=0
    local dest="$BASE/daily/$HOST_LABEL/$proj"
    local vols=() rel=() running=()

    for cid in $(docker ps -aq --filter "label=com.docker.compose.project=$proj"); do
        while read -r mp; do
            [ -n "$mp" ] && vols+=("$mp")
        done < <(docker inspect --format '{{range .Mounts}}{{if eq .Type "volume"}}{{.Name}}{{println}}{{end}}{{end}}' "$cid" |
            while read -r name; do
                [ -n "$name" ] && [ "$(docker volume inspect --format '{{.Driver}} {{len .Options}}' "$name")" = "local 0" ] &&
                    docker volume inspect --format '{{.Mountpoint}}' "$name"
            done)
        # Report data this backup does not cover
        docker inspect --format '{{range .Mounts}}{{if eq .Type "bind"}}{{.Source}}{{println}}{{end}}{{end}}' "$cid" |
            while read -r mp; do
                case "$mp" in ""|"$dir"|"$dir"/*|/var/run/*|/run/*|/etc/localtime|/etc/timezone|/proc*|/sys*|/dev*) ;;
                    *) echo "[$proj] NOT BACKED UP: $mp" ;;
                esac
            done
    done
    [ ${#vols[@]} -gt 0 ] && mapfile -t vols < <(printf '%s\n' "${vols[@]}" | sort -u)

    on_store "mkdir -p '$dest'" || return 1
    local tar_excludes=()
    if [ "$proj" = "pihole-suite" ] && [ "$HOST_LABEL" != "${PRIMARY_DNS_NODE:-node1}" ]; then
        tar_excludes=(--exclude='gravity*.db' --exclude='listsCache' --exclude='pihole-FTL.db*')
    fi
    need=$(du -skc "${tar_excludes[@]}" "$dir" "${vols[@]}" 2>/dev/null | tail -n 1 | cut -f1)
    free_tmp=$(df -Pk /var/tmp | awk 'NR==2 {print $4}')
    free_store=$(on_store "df -Pk '$dest'" | awk 'NR==2 {print $4}')
    [ -n "$free_store" ] || return 1
    [ "$need" -lt "$free_tmp" ] && [ "$need" -lt "$free_store" ] || return 2

    tmp=$(mktemp -d -p /var/tmp "hbd_${proj}_XXXXXX") || return 1
    mapfile -t running < <(docker ps -q --filter "label=com.docker.compose.project=$proj" |
        xargs -r docker inspect --format '{{index .Config.Labels "com.docker.compose.service"}}' | sort -u)

    if [ "$DRY_RUN" = "true" ]; then
        echo "[DRY-RUN][$proj] dir=$dir vols=${#vols[@]} need=${need}KB free_tmp=${free_tmp}KB free_store=${free_store}KB"
        return 0
    fi
    if [ ${#running[@]} -gt 0 ]; then docker compose -p "$proj" stop >/dev/null 2>&1 || rc=1; fi
    [ $rc -eq 0 ] && { tar "${tar_excludes[@]}" -czpf "$tmp/files.tar.gz" -C "$(dirname "$dir")" "$(basename "$dir")" || rc=1; }
    if [ $rc -eq 0 ] && [ ${#vols[@]} -gt 0 ]; then
        for mp in "${vols[@]}"; do rel+=("${mp#/}"); done
        tar -czpf "$tmp/volumes.tar.gz" -C / "${rel[@]}" || rc=1
    fi
    if [ ${#running[@]} -gt 0 ]; then docker compose -p "$proj" start "${running[@]}" >/dev/null 2>&1 || rc=1; fi

    [ $rc -eq 0 ] && { store_put "$tmp/files.tar.gz" "$dest/$TODAY.files.tar.gz" || rc=1; }
    if [ $rc -eq 0 ] && [ ${#vols[@]} -gt 0 ]; then
        store_put "$tmp/volumes.tar.gz" "$dest/$TODAY.volumes.tar.gz" || rc=1
    fi
    rm -rf "$tmp"
    [ $rc -eq 0 ] || return 1

    # Sunday copies go to weekly; old copies are pruned only after a successful backup
    local weekly="$BASE/weekly/$HOST_LABEL/$proj"
    if [ "$(date +%u)" = "7" ]; then
        on_store "mkdir -p '$weekly' && cp -alf '$dest/$TODAY'.*.tar.gz '$weekly/'" || return 1
    fi
    for kind in files volumes; do
        on_store "ls -1r '$dest'/*.$kind.tar.gz 2>/dev/null | tail -n +$((KEEP_DAILY + 1)) | xargs -r rm -f; ls -1r '$weekly'/*.$kind.tar.gz 2>/dev/null | tail -n +$((KEEP_WEEKLY + 1)) | xargs -r rm -f"
    done
    return 0
}

exec 9>/run/lock/compose-guardian.lock
flock -w 3600 9 || { send_notification "⚠️ [$HOST_LABEL] Backup skipped: update still running"; exit 1; }
cd /   # so 'compose -p' works from container labels, not a local compose file

OK=0
PROBLEMS=()
mapfile -t PROJECTS < <(docker ps -aq --filter label=com.docker.compose.project |
    xargs -r docker inspect --format '{{index .Config.Labels "com.docker.compose.project"}}|{{index .Config.Labels "com.docker.compose.project.working_dir"}}' | sort -u)

for entry in "${PROJECTS[@]}"; do
    proj="${entry%%|*}" dir="${entry#*|}"
    if [ ! -d "$dir" ]; then PROBLEMS+=("$proj (folder missing)"); continue; fi
    if ! project_healthy "$proj"; then PROBLEMS+=("$proj (unhealthy, kept old backups)"); continue; fi
    backup_project "$proj" "$dir"
    case $? in
        0) if [ "$DRY_RUN" = "true" ] || { sleep 60 && project_healthy "$proj"; }; then OK=$((OK + 1)); else PROBLEMS+=("$proj (backed up, but unhealthy after restart)"); fi ;;
        2) PROBLEMS+=("$proj (not enough space)") ;;
        *) PROBLEMS+=("$proj (backup FAILED)") ;;
    esac
done

if [ ${#PROBLEMS[@]} -gt 0 ] || [ ${#PROJECTS[@]} -eq 0 ]; then
    MSG="⚠️ [$HOST_LABEL] Backup: $OK/${#PROJECTS[@]} ok. Problems: ${PROBLEMS[*]:-no projects found}"
else
    MSG="✅ [$HOST_LABEL] Backup: $OK/${#PROJECTS[@]} ok"
fi
echo "$MSG"
send_notification "$MSG"
