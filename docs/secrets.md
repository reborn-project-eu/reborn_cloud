# Secrets

## Where they live

Secrets are never committed. Each stack reads a `.env` file that exists **only
on the server**, next to that stack's `docker-compose.yml`. The committed
`.env-example` is the record of which variables that file must define — it is
the only thing standing between you and an unrebuildable system, so it must stay
complete even though it holds no values.

| Stack | File on server | Holds |
|---|---|---|
| `traefik` | `docker/traefik/.env` | Let's Encrypt contact address |
| `nextcloud` | `docker/nextcloud/.env` | PostgreSQL credentials, Nextcloud admin credentials, trusted domains/proxies |
| `timescaledb` | `docker/timescaledb/.env` | `POSTGRES_PASSWORD` |

`.gitignore` blocks `.env`, `*.env`, `acme*.json`, `letsencrypt/`,
`passwords_output.csv` and `userlist.csv`. Verify before every first push to a
new remote — git history cannot be edited after the fact without a rewrite.

## Other credential material on the server

Not `.env` files, but equally unrecoverable if lost and equally damaging if
leaked:

- `docker/traefik/letsencrypt/acme.json` — the Let's Encrypt **account private
  key** plus all issued certificates. Mode `600`. Losing it means re-issuing
  every certificate; leaking it means someone else can act as your ACME account.
- `docker/nextcloud/passwords_output.csv` — generated plaintext user passwords,
  produced by the Nextcloud user-provisioning script. That script is not
  currently in this repo; if it comes back, its output must be deleted after the
  credentials have been distributed: `shred -u passwords_output.csv`. The
  `.gitignore` rules for it and for `userlist.csv` are in place either way.

## Backup

Because secrets are outside version control, restoring this repository is not
enough to restore the service. Back up separately and encrypted:

- every `docker/*/.env`
- `docker/traefik/letsencrypt/acme.json`

Without these, a rebuild produces empty stacks with no certificates and no
database access.

> This is the weak point of the server-only approach and the reason to revisit
> SOPS+age later: it puts the burden of not losing the secrets on a manual
> backup rather than on the repository.

## Rotation

1. Change the value in the server's `.env`.
2. `docker compose -f docker/<stack>/docker-compose.yml up -d` to recreate the
   affected containers with the new environment.
3. For database passwords, change the password **inside PostgreSQL** as well
   (`ALTER ROLE … PASSWORD …`) — the `POSTGRES_PASSWORD` variable only
   initialises the role on first run of an empty data directory. Changing it
   later has no effect on an existing volume and will lock out the application.

## If a secret leaks

Rotate first, investigate second. If something reached git history, rotating the
value is the fix — rewriting history does not help once the repo has been
cloned, pushed, or forked.
