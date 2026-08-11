#!/usr/bin/env bash
# Deploy Keel onto a server that is already doing something else.
#
#   ./deploy.sh              build, migrate, start, wait for health
#   ./deploy.sh --no-build   restart the current image without rebuilding
#   ./deploy.sh --rollback   go back to the previous image
#   ./deploy.sh --status     what is running, without changing anything
#   ./deploy.sh --logs       follow the application log
#   ./deploy.sh --down       stop Keel (data is kept)
#
# WHAT THIS DOES NOT DO, on purpose:
#
#   * It never runs `docker system prune`, `docker container prune`, or
#     anything else that reaches beyond this project. On a shared host those
#     commands delete somebody else's work, and the person running the deploy
#     is rarely the person who finds out.
#   * It never touches a container, image, network or volume that is not part
#     of the `keel` compose project.
#   * It never publishes the database.
#   * It never edits nginx, systemd, firewall rules or DNS. Whatever already
#     fronts that server keeps doing so; this only offers a port.
#
# Everything it does create is prefixed `keel`, so `docker compose -p keel
# down -v` removes all of it and nothing else.

set -euo pipefail

cd "$(dirname "$0")"

COMPOSE="docker compose -p keel"
ENV_FILE=".env"

c_ok()   { printf '\033[32m%s\033[0m\n' "$*"; }
c_warn() { printf '\033[33m%s\033[0m\n' "$*"; }
c_err()  { printf '\033[31m%s\033[0m\n' "$*" >&2; }
step()   { printf '\n\033[36m== %s\033[0m\n' "$*"; }

require() {
    command -v "$1" >/dev/null 2>&1 || { c_err "$1 is not installed."; exit 1; }
}

preflight() {
    require docker
    docker compose version >/dev/null 2>&1 || {
        c_err "The docker compose plugin is not available (docker-compose v1 will not do)."
        exit 1
    }

    if [ ! -f "$ENV_FILE" ]; then
        c_err "No .env here. Copy .env.example to .env and fill it in first."
        exit 1
    fi

    # A deploy that silently uses a default password is worse than one that
    # refuses to start.
    # shellcheck disable=SC1090
    set -a; . "./$ENV_FILE"; set +a
    : "${KEEL_DB_SUPERUSER_PASSWORD:?missing in .env}"
    : "${KEEL_APP_PASSWORD:?missing in .env}"
    for v in KEEL_DB_SUPERUSER_PASSWORD KEEL_APP_PASSWORD; do
        val="${!v}"
        case "$val" in
            change-me*|keel_dev_only_pw|password|"")
                c_err "$v is still a placeholder. Set a real one."; exit 1 ;;
        esac
        if [ "${#val}" -lt 16 ]; then
            c_err "$v is shorter than 16 characters."; exit 1
        fi
    done

    # A port already in use is the one way this stack can disturb something
    # that was there first, so it is checked before anything is started.
    local port="${KEEL_PORT:-8090}" bind="${KEEL_BIND:-127.0.0.1}"
    if command -v ss >/dev/null 2>&1 && ss -ltn 2>/dev/null | grep -qE "[^0-9]${port}\b"; then
        if ! $COMPOSE ps --format '{{.Service}}' 2>/dev/null | grep -q app; then
            c_err "Port ${port} is already in use by something that is not Keel."
            c_err "Set KEEL_PORT in .env to a free port."
            exit 1
        fi
    fi
    c_ok "preflight ok — will bind ${bind}:${port}"
}

record_current_image() {
    # Remembered before the new image is built, so --rollback has somewhere to
    # go back to. An image id, not a tag: tags move, ids do not.
    local id
    id=$(docker image inspect "keel-api:${KEEL_TAG:-latest}" --format '{{.Id}}' 2>/dev/null || true)
    if [ -n "$id" ]; then
        echo "$id" > .previous-image
        c_ok "current image remembered for rollback (${id:7:12})"
    fi
}

wait_healthy() {
    local port="${KEEL_PORT:-8090}" tries=60
    step "waiting for health"
    for _ in $(seq 1 $tries); do
        if curl -fsS "http://127.0.0.1:${port}/health" >/dev/null 2>&1; then
            c_ok "healthy — the app is up and its database connection works"
            return 0
        fi
        sleep 2
    done
    c_err "Not healthy after $((tries * 2))s. Last 40 lines:"
    $COMPOSE logs --tail 40 app >&2 || true
    return 1
}

do_deploy() {
    local build=$1
    preflight

    if [ "$build" = yes ]; then
        record_current_image
        step "building"
        $COMPOSE build app
    fi

    step "starting the database"
    $COMPOSE up -d db

    step "applying migrations"
    # --profile tools keeps this out of the default `up`: migrations run when a
    # deploy runs them, not whenever the stack happens to restart.
    if ! $COMPOSE --profile tools run --rm migrate; then
        c_err "Migrations failed. The application has NOT been started, so the"
        c_err "old version is still serving if there was one."
        exit 1
    fi

    step "starting the application"
    $COMPOSE up -d app

    if ! wait_healthy; then
        c_warn "Rolling back to the previous image."
        do_rollback || c_err "Rollback failed too. Check 'deploy.sh --logs'."
        exit 1
    fi

    step "done"
    $COMPOSE ps
    echo
    c_ok "Keel is on http://127.0.0.1:${KEEL_PORT:-8090}"
    echo "Point your reverse proxy or tunnel at that. It is not public by itself."
}

do_rollback() {
    if [ ! -f .previous-image ]; then
        c_err "No previous image recorded — nothing to roll back to."
        return 1
    fi
    local prev; prev=$(cat .previous-image)
    step "rolling back to ${prev:7:12}"
    docker tag "$prev" "keel-api:${KEEL_TAG:-latest}"
    $COMPOSE up -d app
    wait_healthy
}

case "${1:-}" in
    ""|--build)  do_deploy yes ;;
    --no-build)  do_deploy no ;;
    --rollback)  preflight; do_rollback ;;
    --status)    $COMPOSE ps; echo; docker volume ls --filter name=keel ;;
    --logs)      $COMPOSE logs -f --tail 200 app ;;
    --down)      c_warn "Stopping Keel. Its database volume is kept."
                 $COMPOSE down ;;
    --help|-h)   sed -n '2,30p' "$0" ;;
    *)           c_err "Unknown option: $1"; sed -n '2,12p' "$0"; exit 1 ;;
esac
