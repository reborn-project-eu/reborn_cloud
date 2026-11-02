# Runbook: API (GoTrue + PostgREST)

The [api](../api) stack runs two services:

- **GoTrue** (`gotrue:9999`): users, passwords, logins. It issues JWTs.
- **PostgREST** (`postgrest:3000`): a REST API over the `raw` and `meta`
  schemas. Every request needs a GoTrue JWT; the token's `role` claim decides
  what the request may do (`analyst` reads, `ingest` appends). Roles:
  [database-roles.md](database-roles.md).

Traefik makes both public (HTTPS, Let's Encrypt):

| Public URL | Goes to | Notes |
|---|---|---|
| `https://data.reborn-project.eu/auth/…` | GoTrue | 10 requests a minute per client address, after a burst of 10; more get `429` |
| `https://data.reborn-project.eu/api/…` | PostgREST | every request needs a token; 50 requests a second per client address, after a burst of 100; at most 10,000 rows per response (below) |
| `https://data.reborn-project.eu/auth/admin/…` | nothing (`404`) | user administration stays internal: [scripts/api-admin.sh](../scripts/api-admin.sh) on the server |

Containers on `api-backend` (the MQTT ingester) reach them directly as
`gotrue:9999` and `postgrest:3000`. GoTrue and PostgREST reach the database on
`db-backend`.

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
must be at least 12 characters. GoTrue demands the same when users change
their own password.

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

From any computer with `curl`. Run the three blocks **one at a time**. Pasted
together, `read` would take the next pasted line as the password.

1. Prompt for the password (kept out of shell history):
   ```bash
   c() { curl -s "$@"; }; AUTH=https://data.reborn-project.eu/auth; API=https://data.reborn-project.eu/api
   read -rsp 'password: ' PW; echo
   ```
   On the server, to bypass the internet, use the internal addresses instead:
   ```bash
   c() { docker run --rm -i --network api-backend curlimages/curl:8.16.0 -s "$@"; }; AUTH=http://gotrue:9999; API=http://postgrest:3000
   read -rsp 'password: ' PW; echo
   ```
2. Log in. It prints `logged in`, or GoTrue's reason for refusing:
   ```bash
   PWJ=${PW//\\/\\\\}; PWJ=${PWJ//\"/\\\"}
   RESP=$(printf '{"email":"%s","password":"%s"}' "<email>" "$PWJ" \
     | c -X POST "$AUTH/token?grant_type=password" \
         -H 'Content-Type: application/json' --data-binary @-)
   TOKEN=$(printf '%s' "$RESP" | sed -n 's/.*"access_token":"\([^"]*\)".*/\1/p')
   [ -n "$TOKEN" ] && echo "logged in" || echo "login failed: $RESP"
   ```
3. Query, e.g. the newest 5 raw messages:
   ```bash
   c "$API/messages?order=received_at.desc&limit=5" \
     -H 'Accept-Profile: raw' -H "Authorization: Bearer $TOKEN"
   ```

`$API/` with a token returns the API's OpenAPI description: every table and
column the token's role can see.

**At most 10,000 rows per response** (`PGRST_DB_MAX_ROWS`). Larger results are
cut off **without an error**: the status is still `200`, only the
`Content-Range` header (`0-9999/*`) shows it. Fetch more in pages with
`limit` and `offset`, e.g. `&limit=10000&offset=10000`, until a page comes
back with fewer rows. With `-H 'Prefer: count=exact'`, a cut-off response is
`206` and states the total (`0-9999/10005`).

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
| `404` on `/auth/admin/…` | intended: user administration isn't public. Use `api-admin.sh` on the server. |
| `422` "weak_password" | the new password is shorter than 12 characters |
| `429` Too Many Requests | over the rate limit from your address: `/auth` more than 10 a minute (wait a minute), `/api` more than 50 a second (slow down) |

GoTrue's admin token (`service_role`, minted by the script) works only against
GoTrue. PostgREST rejects it because no database role of that name exists.
Never create one: it would turn the admin token into full data access.
