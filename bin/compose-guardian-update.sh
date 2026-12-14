#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail

MODE="${1:-all}"
QUIET="${2:-}"
DRY_RUN=false
[[ "$*" == *"--dry-run"* ]] && DRY_RUN=true
source /usr/local/bin/compose-guardian-notify.sh

[ -f /etc/compose-guardian/guardian.env ] && source /etc/compose-guardian/guardian.env
HOST_LABEL="$(hostname)"
STORAGE_NODE="${STORAGE_NODE:-$HOST_LABEL}"
SSH_USER="${SSH_USER:-deploy}"
STORAGE_NODE="${STORAGE_NODE:-$HOST_LABEL}"
SSH_USER="${SSH_USER:-deploy}"
STORAGE_HOST="${STORAGE_HOST:-127.0.0.1}"
BACKUP_BASE="${BACKUP_BASE:-/srv/backups/compose-guardian}"
BACKUP_DIR="$BACKUP_BASE/latest/$HOST_LABEL"
COMPOSE_ROOT="${COMPOSE_ROOT:-/opt/docker/compose_files}"
FAILED_DIR="${FAILED_DIR:-/opt/docker/failed_updates}"   # must stay outside COMPOSE_ROOT
VOLS=()                                        # named volumes of the stack being updated
RUNNING=()
DC_ARGS=()                                     # services running before the backup

# Run a command on the backup host (locally when we are "${STORAGE_NODE:-node1}")
on_store() {
    local opts=(-o BatchMode=yes -o ConnectTimeout=10)
    if [ "$HOST_LABEL" = "$STORAGE_NODE" ] || [ "$STORAGE_HOST" = "127.0.0.1" ] || [ "$STORAGE_HOST" = "localhost" ]; then
        bash -c "$1"
    else
        sudo -u "$SSH_USER" ssh "${opts[@]}" -o StrictHostKeyChecking=accept-new "${SSH_USER}@${STORAGE_HOST}" "$1"
    fi
}

# Stacks with encrypted env files must be started through dc-age
resolve_dc_args() {
    local dir="$1" stack="$2" cfg_csv f
    DC_ARGS=(--project-directory "$dir")
    cfg_csv=$(docker ps -aq --filter "label=com.docker.compose.project.working_dir=$dir" |
        xargs -r docker inspect --format '{{index .Config.Labels "com.docker.compose.project.config_files"}}' 2>/dev/null |
        tr ',' '\n' | grep -v '^$' | sort -u | paste -sd, - || true)
    if [ -n "$cfg_csv" ]; then
        IFS=',' read -ra cfg_files <<< "$cfg_csv"
        for f in "${cfg_files[@]}"; do
            [ -f "$f" ] && DC_ARGS+=(-f "$f")
        done
        [ ${#DC_ARGS[@]} -gt 2 ] && return 0
    fi
    for f in "$dir/docker-compose.yml" "$dir/compose.yml" "$dir/docker-compose.${stack}.yml"; do
        if [ -f "$f" ]; then
            DC_ARGS+=(-f "$f")
            return 0
        fi
    done
    return 1
}

compose_up() {
    local dir="$1"
    shift
    if [ -f "$dir/.env.age" ]; then
        /usr/local/bin/dc-age "$dir" up "$@"
    else
        docker compose "${DC_ARGS[@]}" up "$@"
    fi
}

# Upload, verify, then rename, so a bad copy never replaces a good one
store_put() {
    local file="$1" dest="$BACKUP_DIR/$2"
    on_store "mkdir -p '$BACKUP_DIR' && cat > '$dest.partial' && gzip -t '$dest.partial' && mv -f '$dest.partial' '$dest'" < "$file"
}

# Plain local volumes only: NFS or bind-backed volumes have options and are skipped
stack_volumes() {
    local cid name opts
    for cid in $(docker compose "${DC_ARGS[@]}" ps -a -q); do
        docker inspect --format '{{range .Mounts}}{{if eq .Type "volume"}}{{.Name}}{{println}}{{end}}{{end}}' "$cid"
    done | sort -u | while read -r name; do
        [ -n "$name" ] || continue
        opts=$(docker volume inspect --format '{{.Driver}} {{len .Options}}' "$name")
        [ "$opts" = "local 0" ] && docker volume inspect --format '{{.Mountpoint}}' "$name"
        true
    done
}

# Cold backup: stop the stack so database files are consistent, copy, restart
backup_stack() {
    local dir="$1" stack="$2" tmp list rc=0 mp
    local rel=()
    RUNNING=()
    tmp=$(mktemp -d -p /var/tmp "hb_${stack}_XXXXXX") || return 1
    list=$(stack_volumes) || { rm -rf "$tmp"; return 1; }
    VOLS=()
    [ -n "$list" ] && mapfile -t VOLS <<< "$list"
    list=$(docker compose "${DC_ARGS[@]}" ps --services --status running) || { rm -rf "$tmp"; return 1; }
    [ -n "$list" ] && mapfile -t RUNNING <<< "$list"

    docker compose "${DC_ARGS[@]}" stop >/dev/null 2>&1 || rc=1
    if [ $rc -eq 0 ]; then
        tar -czpf "$tmp/files.tar.gz" -C "$(dirname "$dir")" "$(basename "$dir")" || rc=1
    fi
    if [ $rc -eq 0 ] && [ ${#VOLS[@]} -gt 0 ]; then
        for mp in "${VOLS[@]}"; do rel+=("${mp#/}"); done
        tar -czpf "$tmp/volumes.tar.gz" -C / "${rel[@]}" || rc=1
    fi
    if [ ${#RUNNING[@]} -gt 0 ]; then
        docker compose "${DC_ARGS[@]}" start "${RUNNING[@]}" >/dev/null 2>&1 || rc=1
    fi

    if [ $rc -eq 0 ]; then
        store_put "$tmp/files.tar.gz" "${stack}.tar.gz" || rc=1
    fi
    if [ $rc -eq 0 ] && [ ${#VOLS[@]} -gt 0 ]; then
        store_put "$tmp/volumes.tar.gz" "${stack}.volumes.tar.gz" || rc=1
    fi
    rm -rf "$tmp"
    return $rc
}

# Call with the stack stopped. Nothing is touched until the archives check out.
restore_stack() {
    local dir="$1" stack="$2" tmp mp
    tmp=$(mktemp -d -p /var/tmp "hbrest_${stack}_XXXXXX") || return 1

    on_store "cat '$BACKUP_DIR/${stack}.tar.gz'" > "$tmp/files.tar.gz" &&
        tar -tzf "$tmp/files.tar.gz" >/dev/null || { rm -rf "$tmp"; return 1; }
    if [ ${#VOLS[@]} -gt 0 ]; then
        on_store "cat '$BACKUP_DIR/${stack}.volumes.tar.gz'" > "$tmp/volumes.tar.gz" &&
            tar -tzf "$tmp/volumes.tar.gz" >/dev/null || { rm -rf "$tmp"; return 1; }
    fi

    # Keep the failed state for inspection, then restore into a clean folder
    mkdir -p "$FAILED_DIR" && rm -rf "${FAILED_DIR:?}/${stack:?}" &&
        mv "$dir" "$FAILED_DIR/$stack" || { rm -rf "$tmp"; return 1; }
    if ! tar -xzpf "$tmp/files.tar.gz" -C "$(dirname "$dir")"; then
        rm -rf "${dir:?}"
        mv "$FAILED_DIR/$stack" "$dir"
        rm -rf "$tmp"
        return 1
    fi

    if [ ${#VOLS[@]} -gt 0 ]; then
        for mp in "${VOLS[@]}"; do
            [[ "$mp" == */volumes/*/_data ]] && find "$mp" -mindepth 1 -delete
        done
        tar -xzpf "$tmp/volumes.tar.gz" -C / || { rm -rf "$tmp"; return 1; }
    fi
    rm -rf "$tmp"
}

is_dns_stack() {
    local name_low
    name_low=$(echo "$1" | tr '[:upper:]' '[:lower:]')
    [[ "$name_low" =~ (pihole|pi-hole|unbound|keepalived|dns|adguard) ]]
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

test_container_working() {
    local cid="$1"
    local is_dns="$2"
    local running restarts health ports
    running=$(docker inspect --format '{{.State.Running}}' "$cid" 2>/dev/null || echo "false")
    [ "$running" != "true" ] && return 1

    restarts=$(docker inspect --format '{{.RestartCount}}' "$cid" 2>/dev/null || echo "99")
    [ "$restarts" -gt 1 ] && return 1

    health=$(health_of "$cid")
    [ "$health" = "healthy" ] || [ "$health" = "none" ] || return 1

    ports=$(docker port "$cid" 2>/dev/null | awk '/\/tcp ->/ {print $NF}' | sort -u)
    for p in $ports; do
        local host="${p%:*}" port="${p##*:}"
        case "$host" in 0.0.0.0|"[::]"|"::") host=127.0.0.1 ;; esac
        host="${host#\[}"; host="${host%\]}"
        python3 -c 'import socket,sys; socket.create_connection((sys.argv[1], int(sys.argv[2])), timeout=5).close()' "$host" "$port" 2>/dev/null || return 1
    done

    if [ "$is_dns" = "true" ]; then
        python3 -c "import socket; s=socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.settimeout(4); s.sendto(b'\x12\x34\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x07example\x03com\x00\x00\x01\x00\x01', ('127.0.0.1', 53)); assert len(s.recv(512)) > 12" 2>/dev/null || return 1
    fi
    return 0
}

retag_images() {
    local pair
    for pair in "$@"; do
        docker tag "${pair%%|*}" "${pair##*|}" 2>/dev/null || true
    done
}

# Never run at the same time as compose-guardian-backup.sh
exec 9>/run/lock/compose-guardian.lock
flock -w 3600 9 || { echo "SUMMARY|⚠️ [$HOST_LABEL:$MODE] Skipped: backup still running"; exit 1; }

UPDATED=()
ROLLED_BACK=()
CHECKED=0

ALL_DIRS=$( { ls -d "$COMPOSE_ROOT"/* 2>/dev/null || true; docker ps -q | xargs -r docker inspect --format '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' 2>/dev/null || true; } | grep -v '^$' | sort -u )
for dir in $ALL_DIRS; do
    [ -d "$dir" ] || continue
    STACK="$(basename "$dir")"
    [[ "$STACK" == *.old ]] && continue
    if resolve_dc_args "$dir" "$STACK"; then
        DNS_FLAG="false"
        is_dns_stack "$STACK" && DNS_FLAG="true"

        [ "$MODE" = "apps" ] && [ "$DNS_FLAG" = "true" ] && continue
        [ "$MODE" = "dns" ] && [ "$DNS_FLAG" = "false" ] && continue
        CHECKED=$((CHECKED + 1))

        PULL_SVCS=()
        BUILD_SVCS=()
        SNAP_LIST=()

        for cid in $(docker compose "${DC_ARGS[@]}" ps -a -q); do
            IMG_ID=$(docker inspect --format '{{.Image}}' "$cid" 2>/dev/null || true)
            IMG_NAME=$(docker inspect --format '{{.Config.Image}}' "$cid" 2>/dev/null || true)
            CNAME=$(docker inspect --format '{{.Name}}' "$cid" 2>/dev/null | tr -d '/')
            SVC=$(docker inspect --format '{{index .Config.Labels "com.docker.compose.service"}}' "$cid" 2>/dev/null || true)
            [ -z "$IMG_NAME" ] || [ -z "$SVC" ] && continue

            set +e
            /usr/local/bin/check-image-update.py "$dir" "$IMG_NAME"
            RC=$?
            set -e

            if [ "$RC" -eq 0 ] || [ "$RC" -eq 2 ]; then
                RB_TAG="rollback-${CNAME}:prev"
                docker tag "$IMG_ID" "$RB_TAG" 2>/dev/null || true
                SNAP_LIST+=("$RB_TAG|$IMG_NAME")
                [ "$RC" -eq 0 ] && PULL_SVCS+=("$SVC")
                [ "$RC" -eq 2 ] && BUILD_SVCS+=("$SVC")
            fi
        done

        if [ ${#PULL_SVCS[@]} -eq 0 ] && [ ${#BUILD_SVCS[@]} -eq 0 ]; then
            continue
        fi

        if [ "$DRY_RUN" = "true" ]; then
            UPDATED+=("$STACK(dry-run: pull=[${PULL_SVCS[*]}] build=[${BUILD_SVCS[*]}])")
            for pair in "${SNAP_LIST[@]}"; do docker rmi "${pair%%|*}" >/dev/null 2>&1 || true; done
            continue
        fi

        # Safe copy first. No good backup, no update.
        if ! backup_stack "$dir" "$STACK"; then
            ROLLED_BACK+=("$STACK (backup failed, not updated)")
            continue
        fi

        BEFORE_IDS=$(docker compose "${DC_ARGS[@]}" images -q | sort -u)
        UPDATE_OK=true
        if [ ${#PULL_SVCS[@]} -gt 0 ]; then
            docker compose "${DC_ARGS[@]}" pull -q "${PULL_SVCS[@]}" || UPDATE_OK=false
        fi
        if [ "$UPDATE_OK" = true ] && [ ${#BUILD_SVCS[@]} -gt 0 ]; then
            docker compose "${DC_ARGS[@]}" build -q --pull "${BUILD_SVCS[@]}" 2>/dev/null || UPDATE_OK=false
        fi

        # Nothing has run on a new image yet, so only the tags need putting back
        if [ "$UPDATE_OK" = false ]; then
            retag_images "${SNAP_LIST[@]}"
            ROLLED_BACK+=("$STACK (pull/build error)")
            continue
        fi

        TARGET_SVCS=("${PULL_SVCS[@]}" "${BUILD_SVCS[@]}")
        STACK_OK=true
        CHANGED=false
        if compose_up "$dir" -d --no-deps --remove-orphans "${TARGET_SVCS[@]}" >/dev/null 2>&1; then
            AFTER_IDS=$(docker compose "${DC_ARGS[@]}" images -q | sort -u)
            if [ "$BEFORE_IDS" != "$AFTER_IDS" ]; then
                CHANGED=true
                echo "[$STACK] Updated (${TARGET_SVCS[*]}); waiting 120s for stability verification..."
                sleep 120
                for cid in $(docker compose "${DC_ARGS[@]}" ps -q); do
                    if ! test_container_working "$cid" "$DNS_FLAG"; then
                        STACK_OK=false
                        break
                    fi
                done
            fi
        else
            STACK_OK=false
        fi

        if [ "$STACK_OK" = true ]; then
            [ "$CHANGED" = true ] && UPDATED+=("$STACK(${TARGET_SVCS[*]})")
            for pair in "${SNAP_LIST[@]}"; do
                docker rmi "${pair%%|*}" >/dev/null 2>&1 || true
            done
            for cid in $(docker compose "${DC_ARGS[@]}" ps -q); do
                if [ "$(docker inspect --format '{{index .Config.Labels "sablier.enable"}}' "$cid" 2>/dev/null)" = "true" ]; then
                    docker stop "$cid" >/dev/null 2>&1 || true
                fi
            done
        else
            docker compose "${DC_ARGS[@]}" stop >/dev/null 2>&1 || true
            RESULT=""
            restore_stack "$dir" "$STACK" || RESULT=" [DATA RESTORE FAILED]"
            retag_images "${SNAP_LIST[@]}"
            compose_up "$dir" -d --no-build --no-deps --force-recreate "${TARGET_SVCS[@]}" >/dev/null 2>&1 || RESULT+=" [RESTART FAILED]"
            if [ ${#RUNNING[@]} -gt 0 ]; then
                docker compose "${DC_ARGS[@]}" start "${RUNNING[@]}" >/dev/null 2>&1 || RESULT+=" [RESTART FAILED]"
            fi
            ROLLED_BACK+=("$STACK(${TARGET_SVCS[*]})$RESULT")
        fi
    fi
done

docker image prune -f >/dev/null 2>&1 || true

if [ ${#ROLLED_BACK[@]} -gt 0 ]; then
    MSG="⚠️ [$HOST_LABEL:$MODE] Update FAILED & ROLLED BACK: ${ROLLED_BACK[*]} | Verified: ${UPDATED[*]:-none}"
elif [ ${#UPDATED[@]} -gt 0 ]; then
    MSG="✅ [$HOST_LABEL:$MODE] Updated & backed up (${#UPDATED[@]}/$CHECKED): ${UPDATED[*]}"
else
    MSG="ℹ️ [$HOST_LABEL:$MODE] Checked $CHECKED stacks: all up to date."
fi

echo "SUMMARY|$MSG"
if [ "$QUIET" != "--quiet" ]; then
    send_notification "$MSG"
fi
