#!/usr/bin/env bash
# Nightly backup of the reborn-cloud stacks to a Hetzner Storage Box via Borg.
#
# Runs as root from systemd (reborn-backup.service). Configuration and the
# repository passphrase come from /etc/reborn-backup.env, which is root-only.
#
#   reborn-backup            run a backup
#   reborn-backup --status   fail if the newest archive is older than MAX_AGE_H
#   reborn-backup --list     list archives
#   reborn-backup --check    borg check --verify-data (slow)
#
# Databases are dumped logically, never copied as files: a live PostgreSQL data
# directory copied file-by-file is not crash-consistent. Nextcloud is put into
# maintenance mode for the dump *and* the file read so the file tree and the
# database describe the same instant. See docs/runbook-backup.md.
#
# Nothing here may log a secret. The journal for this unit is what a future
# OnFailure= mail notification will quote, so credentials are read from each
# container's own environment rather than passed on a command line, and `set -x`
# is deliberately absent.

set -euo pipefail

CONFIG=/etc/reborn-backup.env
STACK_DIR=/opt/reborn-cloud
STAGING=/var/backups/reborn
LOCKFILE=/var/lock/reborn-backup.lock
EXCLUDES="$STACK_DIR/backup/borg-exclude.txt"

NEXTCLOUD_APP=nextcloud-app
NEXTCLOUD_DB=nextcloud-db
TIMESCALE_DB=timescaledb_server
NEXTCLOUD_VOLUME=/var/lib/docker/volumes/nextcloud_nextcloud/_data
# MQTT CA and server key. Not in git, and losing the CA means re-issuing a
# certificate for every device.
MQTT_CERTS="$STACK_DIR/mosquitto/certs"

MAX_AGE_H=48
KEEP_DAILY=14
KEEP_WEEKLY=8
KEEP_MONTHLY=6
ARCHIVE_PREFIX=reborn-cloud

die() { echo "backup: $*" >&2; exit 1; }
log() { echo "backup: $*"; }

[ -r "$CONFIG" ] || die "$CONFIG missing or unreadable (must be root:root 0600)"
set -a
# shellcheck source=/dev/null
. "$CONFIG"
set +a
: "${BORG_REPO:?not set in $CONFIG}"
: "${BORG_PASSPHRASE:?not set in $CONFIG}"
: "${BORG_REMOTE_PATH:=borg-1.4}"

# An unattended run must never wait for input: it would hang until the next
# timer firing, which flock then refuses.
export BORG_RELOCATED_REPO_ACCESS_IS_OK=no
export BORG_UNKNOWN_UNENCRYPTED_REPO_ACCESS_IS_OK=no
borg() { command borg --remote-path="$BORG_REMOTE_PATH" "$@"; }

occ() { docker exec -u www-data "$NEXTCLOUD_APP" php occ "$@"; }

# Only real nightly archives count. The one-off `seed-*` archive has a different
# name on purpose (it is not a consistent backup), so it must not satisfy a
# freshness check or its timestamp break the parser. Filtering in the shell
# avoids depending on borg's --glob-archives/--match-archives flag, which was
# renamed across borg versions. `borg list --short` is oldest-first, so tail -1
# is the newest match.
newest_archive() {
    borg list --short 2>/dev/null | grep "^${ARCHIVE_PREFIX}-" | tail -1
}

# ---------------------------------------------------------------- subcommands

cmd_list() { borg list; }

cmd_check() {
    log "borg check --verify-data (reads every chunk; slow)"
    borg check --verify-data
}

cmd_status() {
    local name stamp epoch age
    name=$(newest_archive) || true
    [ -n "$name" ] || die "no ${ARCHIVE_PREFIX}-* archives yet (a seed archive does not count) - run a real backup first"

    # The archive name carries the timestamp, so this needs no JSON parser.
    stamp=${name#"$ARCHIVE_PREFIX"-}
    epoch=$(date -d "${stamp/T/ }" +%s) \
        || die "cannot parse a timestamp out of archive name '$name'"
    age=$(( ( $(date +%s) - epoch ) / 3600 ))

    echo "newest archive: $name (${age}h old)"
    [ "$age" -le "$MAX_AGE_H" ] \
        || die "STALE: newest archive is ${age}h old, limit is ${MAX_AGE_H}h"
    log "ok"
}

# --------------------------------------------------------------------- backup

MAINTENANCE_ON=0

cleanup() {
    local rc=$?
    trap - EXIT INT TERM
    # This must happen on every exit path, including SIGTERM from a systemd
    # timeout. A crashed backup that leaves Nextcloud in maintenance mode is an
    # outage that lasts until somebody happens to notice.
    if [ "$MAINTENANCE_ON" = 1 ]; then
        if occ maintenance:mode --off; then
            log "maintenance mode off"
        else
            echo "backup: CRITICAL: could not leave maintenance mode -" \
                 "Nextcloud is still down, fix by hand" >&2
            rc=1
        fi
    fi
    rm -rf "$STAGING"
    exit "$rc"
}

image_digest() {
    local ref
    ref=$(docker inspect -f '{{.Config.Image}}' "$1" 2>/dev/null) || return 0
    docker image inspect -f \
        '{{if .RepoDigests}}{{index .RepoDigests 0}}{{else}}{{.Id}} (untagged){{end}}' \
        "$ref" 2>/dev/null || echo unknown
}

write_manifest() {
    # Without this a restore cannot pin the image the archive came from, and
    # nextcloud:latest may since have crossed a major version. Nextcloud does
    # not support downgrades, so that is not a recoverable mistake.
    {
        echo "taken:   $(date -Is)"
        echo "host:    $(hostname)"
        echo "git:     $(git -C "$STACK_DIR" rev-parse HEAD 2>/dev/null || echo unknown)"
        echo "git-tag: $(git -C "$STACK_DIR" describe --tags --always 2>/dev/null || echo unknown)"
        echo "borg:    $(command borg --version 2>/dev/null || echo unknown)"
        echo
        echo "nextcloud-status: $(occ status --output=json 2>/dev/null || echo unknown)"
        echo
        echo "images:"
        for c in "$NEXTCLOUD_APP" "$NEXTCLOUD_DB" "$TIMESCALE_DB" traefik; do
            printf '  %-22s %s\n' "$c" "$(image_digest "$c")"
        done
    } > "$STAGING/manifest.txt"
}

dump_db() {
    # $1 container, $2 output basename, $3 default superuser
    local container=$1 out=$2 default_user=$3
    log "dumping $container"
    docker exec "$container" sh -c \
        "pg_dump -U \"\${POSTGRES_USER:-$default_user}\" -d \"\${POSTGRES_DB:-$default_user}\" --format=custom" \
        > "$STAGING/$out.dump"
    docker exec "$container" sh -c \
        "pg_dumpall -U \"\${POSTGRES_USER:-$default_user}\" --globals-only" \
        > "$STAGING/$out-globals.sql"
    # A zero-byte dump that reaches the archive is a silent disaster: the
    # backup looks healthy and restores nothing.
    [ -s "$STAGING/$out.dump" ] || die "$container produced an empty dump"
    [ -s "$STAGING/$out-globals.sql" ] || die "$container produced empty globals"
}

cmd_backup() {
    command -v docker >/dev/null || die "docker not found"
    [ -d "$NEXTCLOUD_VOLUME" ] || die "$NEXTCLOUD_VOLUME missing"
    [ -r "$EXCLUDES" ] || die "$EXCLUDES missing"

    rm -rf "$STAGING"
    mkdir -p "$STAGING"
    chmod 700 "$STAGING"
    trap cleanup EXIT INT TERM

    log "maintenance mode on"
    occ maintenance:mode --on
    MAINTENANCE_ON=1

    dump_db "$NEXTCLOUD_DB" nextcloud-db postgres
    dump_db "$TIMESCALE_DB" timescaledb postgres
    write_manifest

    # Paths that exist only once a given stack is deployed. borg fails on a
    # missing path, so include them conditionally rather than letting the whole
    # backup break on a server where that stack is not up yet.
    local -a optional=()
    [ -d "$MQTT_CERTS" ] && optional+=("$MQTT_CERTS")

    log "creating archive"
    borg create --stats --compression zstd,3 --exclude-from "$EXCLUDES" \
        "::${ARCHIVE_PREFIX}-{now:%Y-%m-%dT%H:%M:%S}" \
        "$STAGING" \
        "$NEXTCLOUD_VOLUME" \
        "$STACK_DIR"/*/.env \
        "$STACK_DIR/traefik/letsencrypt/acme.json" \
        "${optional[@]}"

    # Maintenance mode ends here: prune and compact touch only the repository.
    occ maintenance:mode --off
    MAINTENANCE_ON=0
    log "maintenance mode off"

    log "pruning"
    borg prune --glob-archives "${ARCHIVE_PREFIX}-*" \
        --keep-daily "$KEEP_DAILY" \
        --keep-weekly "$KEEP_WEEKLY" \
        --keep-monthly "$KEEP_MONTHLY"
    borg compact

    log "done: $(newest_archive)"
}

# ------------------------------------------------------------------------ main

exec 9>"$LOCKFILE"
flock -n 9 || die "another run holds $LOCKFILE"

case "${1:---backup}" in
    --backup) cmd_backup ;;
    --status) cmd_status ;;
    --list)   cmd_list ;;
    --check)  cmd_check ;;
    *)        die "usage: $(basename "$0") [--backup|--status|--list|--check]" ;;
esac
