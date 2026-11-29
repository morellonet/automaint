#!/usr/bin/env bash
# install.sh: one-liner setup for automaint (and optionally vulnscan).
#
# Quickstart:
#   curl -fsSL https://raw.githubusercontent.com/morellonet/automaint/main/install.sh | bash
#   curl -fsSL https://raw.githubusercontent.com/morellonet/automaint/main/install.sh | bash -s -- --with-vulnscan
#
# Options:
#   --stacks <dir>     parent stacks directory (default: current dir or parent of checkout)
#   --time HH:MM       nightly start time (default: 02:00)
#   --backup-dir <dir> custom backup directory (default: <stacks>/automaint/backups)
#   --no-backup        disable nightly backups (BACKUP_ENABLED=0)
#   --push             enable nightly image pushing (PUSH=1)
#   --push-stacks "..." space-separated stacks to push when --push is set
#   --ping <url>       healthchecks.io or webhook ping URL (PING_URL)
#   --cc-sh <path>     use an external cc.sh instead of the bundled one
#   --with-vulnscan    also install and start vulnscan in <stacks>/vulnscan
#   --vulnscan-port N  HTTP port for vulnscan when --with-vulnscan is set (default: 8080)
#   --reconfigure      rewrite .env even if it already exists
#   --no-start         prepare files and .env without pulling or starting
#   -h, --help         show this help

set -euo pipefail

RAW_BASE="${AUTOMAINT_RAW_BASE:-https://raw.githubusercontent.com/morellonet/automaint/main}"
VULNSCAN_INSTALL_URL="${VULNSCAN_INSTALL_URL:-https://raw.githubusercontent.com/morellonet/vulnscan/main/install.sh}"

STACKS=""
TIME="02:00"
TIME_SET=0
BACKUP_DIR=""
BACKUP_ENABLED=1
PUSH=0
PUSH_STACKS=""
PING=""
CC_SH=""
WITH_VULNSCAN=0
VULNSCAN_PORT="8080"
RECONF=0
START=1

while [[ $# -gt 0 ]]; do
    case "$1" in
        --stacks) STACKS="${2%/}"; shift ;;
        --time) TIME="$2"; TIME_SET=1; shift ;;
        --backup-dir) BACKUP_DIR="${2%/}"; shift ;;
        --no-backup) BACKUP_ENABLED=0 ;;
        --push) PUSH=1 ;;
        --push-stacks) PUSH_STACKS="$2"; shift ;;
        --ping) PING="$2"; shift ;;
        --cc-sh) CC_SH="$2"; shift ;;
        --with-vulnscan) WITH_VULNSCAN=1 ;;
        --vulnscan-port) VULNSCAN_PORT="$2"; shift ;;
        --reconfigure) RECONF=1 ;;
        --no-start) START=0 ;;
        -h|--help) awk 'NR>1 && /^#/ {sub(/^# ?/, ""); print; next} NR>1 {exit}' "$0"; exit 0 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done

ok()   { echo "  ✓ $*"; }
warn() { echo "  ! $*"; }
die()  { echo "  ✗ $*" >&2; exit 1; }

SCRIPT_DIR="$PWD"
if _resolved="$(readlink -f "$0" 2>/dev/null || echo "$0")" && _dir="$(cd "$(dirname "$_resolved")" 2>/dev/null && pwd)"; then
    SCRIPT_DIR="$_dir"
fi
if [[ -z "$STACKS" ]]; then
    if [[ -f "$SCRIPT_DIR/docker-compose.yml" && -f "$SCRIPT_DIR/env.example" ]]; then
        STACKS="$(dirname "$SCRIPT_DIR")"
    elif [[ -d "$HOME/docker" ]]; then
        STACKS="$HOME/docker"
    else
        STACKS="$PWD"
    fi
fi

echo "==> Checking host prerequisites ($(hostname -s), user $(id -un))"
[[ "$(id -u)" -ne 0 ]] || warn "running as root; consider running as your regular docker-group user"
command -v docker >/dev/null || die "docker is not installed"
docker info >/dev/null 2>&1 || die "cannot reach the Docker daemon (check docker service and group membership)"
docker compose version >/dev/null 2>&1 || die "docker compose plugin is missing"
[[ -d "$STACKS" ]] || die "stacks directory does not exist: $STACKS (use --stacks <dir>)"
ok "stacks in $STACKS"

fetch_file() {
    local rel="$1" dst="$2"
    if [[ -f "$SCRIPT_DIR/$rel" ]]; then
        if [[ "$(readlink -f "$SCRIPT_DIR/$rel")" != "$(readlink -f "$dst" 2>/dev/null || echo "$dst")" ]]; then
            cp -f "$SCRIPT_DIR/$rel" "$dst"
        fi
    else
        command -v curl >/dev/null || die "curl is required to download $rel"
        curl -fsSL "$RAW_BASE/$rel" -o "$dst" || die "failed to download $RAW_BASE/$rel"
    fi
}

DEST="$STACKS/automaint"
echo "==> Installing automaint into $DEST"
mkdir -p "$DEST/config" "$DEST/state" "$DEST/tmp" "$DEST/logs" "$DEST/backups"
fetch_file "docker-compose.yml" "$DEST/docker-compose.yml"
fetch_file "env.example" "$DEST/env.example"
fetch_file "config/automaint.conf.example" "$DEST/config/automaint.conf.example"
chmod 644 "$DEST/docker-compose.yml" "$DEST/env.example"

DOCKER_CFG="$DEST/config/docker-config.json"
if [[ -f "$HOME/.docker/config.json" ]]; then
    DOCKER_CFG="$HOME/.docker/config.json"
elif [[ ! -f "$DOCKER_CFG" ]]; then
    echo '{}' > "$DOCKER_CFG"
    chmod 600 "$DOCKER_CFG"
fi

if [[ -f "$DEST/.env" && "$RECONF" -eq 0 ]]; then
    ok "keeping existing .env (--reconfigure to overwrite)"
else
    node="$(hostname -s)"
    puid="$(id -u)"
    pgid="$(id -g)"
    dgid="$(stat -c %g /var/run/docker.sock 2>/dev/null || getent group docker | cut -d: -f3 || echo 999)"
    tz="$(timedatectl show -p Timezone --value 2>/dev/null || cat /etc/timezone 2>/dev/null || echo UTC)"
    [[ -n "$tz" ]] || tz="UTC"
    sed -e "s|^NODE=.*|NODE=$node|" \
        -e "s|^PUID=.*|PUID=$puid|" \
        -e "s|^PGID=.*|PGID=$pgid|" \
        -e "s|^HOST_HOME=.*|HOST_HOME=$HOME|" \
        -e "s|^DOCKER_GID=.*|DOCKER_GID=$dgid|" \
        -e "s|^STACKS_DIR=.*|STACKS_DIR=$STACKS|" \
        -e "s|^TZ=.*|TZ=$tz|" \
        -e "s|^DOCKER_CONFIG_FILE=.*|DOCKER_CONFIG_FILE=$DOCKER_CFG|" \
        -e "s|^AUTOMAINT_TIME=.*|AUTOMAINT_TIME=$TIME|" \
        -e "s|^BACKUP_ENABLED=.*|BACKUP_ENABLED=$BACKUP_ENABLED|" \
        -e "s|^PUSH=.*|PUSH=$PUSH|" \
        -e "s|^PUSH_STACKS=.*|PUSH_STACKS=$PUSH_STACKS|" \
        -e "s|^PING_URL=.*|PING_URL=$PING|" \
        "$DEST/env.example" > "$DEST/.env"
    [[ -n "$BACKUP_DIR" ]] && echo "BACKUP_DIR=$BACKUP_DIR" >> "$DEST/.env"
    [[ -n "$CC_SH" ]] && echo "CC_SH=$CC_SH" >> "$DEST/.env"
    chmod 600 "$DEST/.env"
    ok "wrote .env (node=$node time=$TIME $tz backup=$BACKUP_ENABLED push=$PUSH)"
fi

if [[ "$TIME_SET" -eq 1 ]] && ! grep -q "^AUTOMAINT_TIME=$TIME\$" "$DEST/.env"; then
    sed -i "s|^AUTOMAINT_TIME=.*|AUTOMAINT_TIME=$TIME|" "$DEST/.env"
    ok "AUTOMAINT_TIME=$TIME set"
fi
if [[ -n "$PING" ]] && ! grep -q "^PING_URL=$PING\$" "$DEST/.env"; then
    sed -i "s|^PING_URL=.*|PING_URL=$PING|" "$DEST/.env"
    ok "PING_URL set"
fi

if [[ "$WITH_VULNSCAN" -eq 1 ]]; then
    echo "==> Setting up sibling vulnscan stack"
    vs_args=(--dir "$STACKS/vulnscan" --stacks "$STACKS" --port "$VULNSCAN_PORT")
    [[ "$RECONF" -eq 1 ]] && vs_args+=(--reconfigure)
    [[ "$START" -eq 0 ]] && vs_args+=(--no-start)
    if [[ -x "$SCRIPT_DIR/../vulnscan/install.sh" ]]; then
        bash "$SCRIPT_DIR/../vulnscan/install.sh" "${vs_args[@]}"
    else
        curl -fsSL "$VULNSCAN_INSTALL_URL" | bash -s -- "${vs_args[@]}"
    fi
fi

if [[ "$START" -eq 1 ]]; then
    echo "==> Pulling and starting automaint"
    cd "$DEST"
    docker compose pull -q
    docker compose run --rm --no-deps automaint check-config
    docker compose up -d
    sleep 1
    docker logs --tail 5 automaint || true
fi

echo ""
echo "==> Done."
echo "    Run now:       docker exec automaint automaint run"
echo "    Last status:   docker exec automaint automaint status"
echo "    Validate cfg:  docker exec automaint automaint check-config"
echo "    Restore test:  docker exec automaint automaint restore-test"
echo "    Logs:          docker logs -f automaint"
