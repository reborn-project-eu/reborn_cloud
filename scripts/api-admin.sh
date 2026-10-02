#!/usr/bin/env bash
# Manage API users (GoTrue) on the server. See docs/runbook-api.md.
#
#   scripts/api-admin.sh list
#   scripts/api-admin.sh create <email> <role>      prompts for the password
#   scripts/api-admin.sh set-password <user-id>     prompts for the password
#   scripts/api-admin.sh set-role <user-id> <role>
#   scripts/api-admin.sh delete <user-id>
#
# <role> is one of: analyst ingest
#
# GoTrue's admin API is only reachable on the internal api-backend network, so
# requests go through a throwaway curl container. Each call signs a service_role
# token valid for 5 minutes with JWT_SECRET from api/.env. Passwords are read
# from the terminal and passed on stdin, never on a command line.

set -euo pipefail

cd "$(dirname "$0")/.."
ROLES="analyst ingest"
CURL_IMAGE=curlimages/curl:8.16.0

die() { echo "api-admin: $*" >&2; exit 1; }

usage() { sed -n '2,12p' "$0" | sed 's/^# \?//'; exit 1; }

check_role() {
    case " $ROLES " in *" $1 "*) ;; *) die "unknown role '$1' (allowed: $ROLES)" ;; esac
}

b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }

admin_token() {
    local secret now header payload sig
    secret=$(sed -n 's/^JWT_SECRET=//p' api/.env | tr -d "'\"")
    [ -n "$secret" ] || die "JWT_SECRET not found in api/.env"
    now=$(date +%s)
    header=$(printf '{"alg":"HS256","typ":"JWT"}' | b64url)
    payload=$(printf '{"role":"service_role","iat":%d,"exp":%d}' "$now" $((now + 300)) | b64url)
    sig=$(printf '%s.%s' "$header" "$payload" | openssl dgst -sha256 -hmac "$secret" -binary | b64url)
    printf '%s.%s.%s' "$header" "$payload" "$sig"
}

# api METHOD PATH [json on stdin]
api() {
    docker run --rm -i --network api-backend "$CURL_IMAGE" -sS --fail-with-body \
        -X "$1" "http://gotrue:9999$2" \
        -H "Authorization: Bearer $(admin_token)" \
        -H "Content-Type: application/json" --data-binary @- \
        || { echo; die "request failed: $1 $2"; }
    echo
}

read_password() {
    local p1 p2
    read -rsp "password: " p1; echo >&2
    read -rsp "again:    " p2; echo >&2
    [ "$p1" = "$p2" ] || die "passwords differ"
    [ ${#p1} -ge 12 ] || die "use at least 12 characters"
    # JSON-escape backslashes and double quotes.
    p1=${p1//\\/\\\\}; p1=${p1//\"/\\\"}
    printf '%s' "$p1"
}

[ $# -ge 1 ] || usage
cmd=$1; shift
case "$cmd" in
    list)
        docker exec timescaledb_server psql -X -U postgres -d postgres -c \
            "SELECT id, email, role, created_at::date AS created, last_sign_in_at::date AS last_login
               FROM auth.users ORDER BY email"
        ;;
    create)
        [ $# -eq 2 ] || usage
        check_role "$2"
        pw=$(read_password)
        printf '{"email":"%s","password":"%s","role":"%s","email_confirm":true}' "$1" "$pw" "$2" \
            | api POST /admin/users
        ;;
    set-password)
        [ $# -eq 1 ] || usage
        pw=$(read_password)
        printf '{"password":"%s"}' "$pw" | api PUT "/admin/users/$1"
        ;;
    set-role)
        [ $# -eq 2 ] || usage
        check_role "$2"
        printf '{"role":"%s"}' "$2" | api PUT "/admin/users/$1"
        ;;
    delete)
        [ $# -eq 1 ] || usage
        printf '{}' | api DELETE "/admin/users/$1"
        ;;
    *) usage ;;
esac
