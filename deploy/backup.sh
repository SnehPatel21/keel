#!/usr/bin/env bash
# Back up and restore the Keel database.
#
#   ./backup.sh              write a dump to ./backups/
#   ./backup.sh --restore F  restore from a dump (asks first)
#   ./backup.sh --list       what backups exist
#
# The dump is taken with pg_dump inside the database container, so nothing
# needs to be installed on the host and no port has to be opened to take it.
#
# Custom format (-Fc), not plain SQL: it is compressed, it can be restored
# selectively, and pg_restore can list its contents so you can see what is in a
# file before trusting it.

set -euo pipefail
cd "$(dirname "$0")"

COMPOSE="docker compose -p keel"
DIR="./backups"
mkdir -p "$DIR"

# shellcheck disable=SC1091
set -a; . ./.env; set +a
DB="${KEEL_DB_NAME:-keel}"
SU="${KEEL_DB_SUPERUSER:-keel_owner}"

case "${1:-}" in
  --list)
    ls -lh "$DIR" 2>/dev/null || echo "No backups yet."
    ;;

  --restore)
    file="${2:?usage: ./backup.sh --restore backups/keel-....dump}"
    [ -f "$file" ] || { echo "No such file: $file" >&2; exit 1; }

    echo "This REPLACES the contents of database '$DB'."
    echo "Everything currently in it — records, signatures, the audit trail — is lost."
    echo
    echo "What is in the file:"
    $COMPOSE exec -T db pg_restore --list < "$file" | head -15
    echo
    printf "Type the database name (%s) to confirm: " "$DB"
    read -r confirm
    [ "$confirm" = "$DB" ] || { echo "Not confirmed. Nothing changed."; exit 1; }

    # Stop the app first. Restoring underneath a running application gives it a
    # schema that changes beneath its open connections.
    $COMPOSE stop app
    $COMPOSE exec -T db pg_restore -U "$SU" -d "$DB" --clean --if-exists --no-owner < "$file"
    $COMPOSE start app
    echo "Restored. Check ./deploy.sh --status"
    ;;

  ""|--dump)
    stamp=$(date -u +%Y%m%dT%H%M%SZ)
    out="$DIR/keel-$stamp.dump"
    $COMPOSE exec -T db pg_dump -U "$SU" -d "$DB" -Fc > "$out"
    size=$(du -h "$out" | cut -f1)
    echo "Wrote $out ($size)"

    # A backup nobody has ever restored is a hope, not a backup. This at least
    # proves the file is a readable archive rather than an empty one or an
    # error message that got redirected into it.
    if $COMPOSE exec -T db pg_restore --list < "$out" >/dev/null 2>&1; then
      echo "Verified: the archive is readable."
    else
      echo "WARNING: that file is not a valid archive. Do not rely on it." >&2
      exit 1
    fi
    ;;

  *)
    sed -n '2,12p' "$0"
    ;;
esac
