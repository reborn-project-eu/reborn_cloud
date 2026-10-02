#!/usr/bin/env bash
# Apply database migrations: every migrations/NNN-name.sql not yet recorded in
# ops.schema_migrations, in order, each in its own transaction.
#
# Runs inside the container, in two ways:
#   - automatically on an empty data directory, mounted as a FILE at
#     /docker-entrypoint-initdb.d/010-migrate.sh (after the image's own
#     000_/001_ scripts, which a directory mount would hide)
#   - on the live database via `make db-migrate`, from /migrations/migrate.sh.
#     That path is a directory mount, so it always sees the version git pulled.
#     A single-file bind mount keeps the file it was started with.
#
# Passwords arrive as psql variables (:'authenticator_password'), taken from the
# container environment, so no secret is ever written into a migration.
#
# A migration that creates research objects starts with `SET LOCAL ROLE admin;`
# so `admin` owns them - see docs/runbook-database.md.

set -euo pipefail

DIR=/migrations
DB_USER=${POSTGRES_USER:-postgres}
DB_NAME=${POSTGRES_DB:-$DB_USER}

die() { echo "migrate: $*" >&2; exit 1; }

: "${AUTHENTICATOR_PASSWORD:?not set - see timescaledb/.env-example}"
: "${SUPABASE_AUTH_ADMIN_PASSWORD:?not set - see timescaledb/.env-example}"

psql_() {
    psql -X -q -v ON_ERROR_STOP=1 -U "$DB_USER" -d "$DB_NAME" \
        -v authenticator_password="$AUTHENTICATOR_PASSWORD" \
        -v supabase_auth_admin_password="$SUPABASE_AUTH_ADMIN_PASSWORD" \
        "$@"
}

psql_ -c "SET client_min_messages = warning;
          CREATE SCHEMA IF NOT EXISTS ops;
          CREATE TABLE IF NOT EXISTS ops.schema_migrations (
              name       text PRIMARY KEY,
              applied_at timestamptz NOT NULL DEFAULT now());"

applied=0
for f in "$DIR"/*.sql; do
    [ -e "$f" ] || break
    name=$(basename "$f")
    [[ $name =~ ^[0-9]{3}-[a-z0-9-]+\.sql$ ]] || die "bad migration name: $name"

    done_=$(psql_ -tA -c "SELECT 1 FROM ops.schema_migrations WHERE name = '$name'")
    [ -z "$done_" ] || continue

    echo "migrate: applying $name"
    # -1 wraps the file AND the bookkeeping in one transaction: a migration is
    # either fully applied and recorded, or neither. RESET ROLE undoes a
    # migration's SET LOCAL ROLE so the record is written as the superuser.
    psql_ -1 -f "$f" \
        -c "RESET ROLE" \
        -c "INSERT INTO ops.schema_migrations (name) VALUES ('$name')"
    applied=$((applied + 1))
done

# PostgREST caches the schema: without this, new tables stay invisible to the
# API (404) until it restarts. Harmless when PostgREST isn't running.
[ "$applied" -eq 0 ] || psql_ -c "NOTIFY pgrst, 'reload schema'"

echo "migrate: $applied applied, database is up to date"
