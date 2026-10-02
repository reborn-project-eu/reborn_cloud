# Runbook: API (GoTrue + PostgREST)

The [api](../api) stack runs two services:

- **GoTrue** (`gotrue:9999`): users, passwords, logins. It issues JWTs.
- **PostgREST** (`postgrest:3000`): a REST API over the `raw` and `meta`
  schemas. Every request needs a GoTrue JWT; the token's `role` claim decides
  what the request may do (`analyst` reads, `ingest` appends). Roles:
  [database-roles.md](database-roles.md).

Both are **internal only** for now: no published port, no Traefik route. They
are reachable from containers on `api-backend` (and GoTrue/PostgREST reach the
database on `db-backend`). Public access under `data.reborn-project.eu` comes
with DNS.

## First deploy

```bash
cd /opt/reborn-cloud
docker network create --internal api-backend
docker network inspect -f '{{.Internal}}' api-backend     # must print true
```

Create `api/.env` from `api/.env-example`:

- `JWT_SECRET`: new, `openssl rand -hex 32`
- `AUTHENTICATOR_PASSWORD`, `SUPABASE_AUTH_ADMIN_PASSWORD`: **copied** from
  `timescaledb/.env`, not new. They are the database logins' passwords.

```bash
make check-env      # must print "all .env files complete"
make deploy
docker ps --filter name=gotrue --filter name=postgrest --format '{{.Names}}: {{.Status}}'
docker logs gotrue 2>&1 | grep 'migrations applied'
```

Expect both `(healthy)` within a minute. The log line should report GoTrue's
own migrations as applied: it creates its tables in schema `auth` on first
start.

## Users

All administration goes through [scripts/api-admin.sh](../scripts/api-admin.sh)
on the server. Passwords are prompted, never typed on the command line, and
must be at least 12 characters.

```bash
scripts/api-admin.sh list
scripts/api-admin.sh create <email> <role>        # role: analyst | ingest
scripts/api-admin.sh set-password <user-id>
scripts/api-admin.sh set-role <user-id> <role>
scripts/api-admin.sh delete <user-id>
```

`list` shows the user ids the other commands need.

- **No email is ever sent.** There is no mail server. The email address is only
  a login name; users are confirmed at creation. Forgotten passwords are reset
  by an admin with `set-password`.
- **Nobody can sign up.** Only `create` adds users.
- **Service accounts** (programs, e.g. the MQTT ingester) are ordinary users
  with the role the program needs. Use an address that says what it is, e.g.
  `ingester@service.local`, and store its password in that program's `.env`.

### Changes take effect at the next login, not immediately

A JWT is valid until it expires, and PostgREST checks only its signature and
expiry. Tokens last **1 hour** (`GOTRUE_JWT_EXP`). So:

- `set-role`: the user keeps the old role until their current token expires.
- `delete`: **the user keeps API access for up to 1 hour** (tested: a deleted
  user's token was still accepted by PostgREST).

**Emergency cut-off**, e.g. a leaked token or a compromised account: delete
the user, then invalidate every token at once by changing `JWT_SECRET` in
`api/.env` and running `make deploy`. Everyone has to log in again. Programs
using a service account log in again by themselves.

## Using the API

From the internet, once DNS is set up (not yet):
`https://data.reborn-project.eu/auth/...` and `https://data.reborn-project.eu/api/...`.
Until then, from a container on `api-backend`:

Run the three blocks **one at a time**. Pasted together, `read` would take the
next pasted line as the password.

1. Prompt for the password (kept out of shell history):
   ```bash
   c() { docker run --rm -i --network api-backend curlimages/curl:8.16.0 -s "$@"; }
   read -rsp 'password: ' PW; echo
   ```
2. Log in. It prints `logged in`, or GoTrue's reason for refusing:
   ```bash
   PWJ=${PW//\\/\\\\}; PWJ=${PWJ//\"/\\\"}
   RESP=$(printf '{"email":"%s","password":"%s"}' "<email>" "$PWJ" \
     | c -X POST 'http://gotrue:9999/token?grant_type=password' \
         -H 'Content-Type: application/json' --data-binary @-)
   TOKEN=$(printf '%s' "$RESP" | sed -n 's/.*"access_token":"\([^"]*\)".*/\1/p')
   [ -n "$TOKEN" ] && echo "logged in" || echo "login failed: $RESP"
   ```
3. Query, e.g. the newest 5 raw messages:
   ```bash
   c "http://postgrest:3000/messages?order=received_at.desc&limit=5" \
     -H 'Accept-Profile: raw' -H "Authorization: Bearer $TOKEN"
   ```

`Accept-Profile` (reads) and `Content-Profile` (writes) select the schema:
`raw` or `meta`.

## Troubleshooting

| Response | Meaning |
|---|---|
| `401` "Anonymous access is disabled" | no token sent |
| `401` "No suitable key" / "JWT expired" | token signed with another secret, or older than 1 hour: log in again |
| `401` "role … does not exist" | the user's role has no database role. Fix it with `set-role`. |
| `403` "permission denied for table" | the role may not do this, e.g. an analyst writing. As `ingest`, also any write without `Prefer: return=minimal`: returning the row would need read access. |
| `404` for a table that exists | should not happen: `make db-migrate` tells PostgREST to reload its schema. If it does, restart it: `docker restart postgrest`. |

GoTrue's admin token (`service_role`, minted by the script) works only against
GoTrue. PostgREST rejects it because no database role of that name exists.
Never create one: it would turn the admin token into full data access.
