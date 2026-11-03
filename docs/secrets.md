# Secrets

## Where they live

Secrets are never committed. Each stack reads a `.env` file that exists **only
on the server**, next to that stack's `docker-compose.yml`. The committed
`.env-example` is the record of which variables that file must define — it is
the only thing standing between you and an unrebuildable system, so it must stay
complete even though it holds no values.

| Stack | File on server | Holds |
|---|---|---|
| `traefik` | `traefik/.env` | `LE_MAIL`, the Let's Encrypt contact address. **Does not exist on the server yet** — create it before the first deploy. |
| `nextcloud` | `nextcloud/.env` | PostgreSQL credentials, Nextcloud admin credentials, trusted domains/proxies |
| `timescaledb` | `timescaledb/.env` | `POSTGRES_PASSWORD`; the `authenticator` and `supabase_auth_admin` login passwords |
| `api` | `api/.env` | `JWT_SECRET`; the same two login passwords as `timescaledb/.env` (copies, must match) |
| `mosquitto` | `mosquitto/.env` | `INGEST_PASSWORD`, the ingester's API service account (`ingester@service.local`). Must match the account's password in GoTrue. |

`.gitignore` blocks `.env`, `*.env`, `acme*.json`, `letsencrypt/`,
`passwords_output.csv` and `userlist.csv`. Verify before every first push to a
new remote — git history cannot be edited after the fact without a rewrite.

## Generated files

`traefik/traefik.yml` is **generated** by `make render` from
`traefik.yml.template` plus `LE_MAIL`, and is gitignored. Traefik reads its
static config from the file or from environment variables but never both, so a
value held in `.env` has to be substituted into the file before Traefik starts.
Edit the template, never the generated file.

## Other credential material on the server

Not `.env` files, but equally unrecoverable if lost and equally damaging if
leaked:

- `traefik/letsencrypt/acme.json` — the Let's Encrypt **account private
  key** plus all issued certificates. Mode `600`. Losing it means re-issuing
  every certificate; leaking it means someone else can act as your ACME account.
- `bastion/keys/` — the partner admins' SSH **public** keys. Not secret, but
  the files name people, so they stay on the server, not in git. The bastion's
  own host key (private) lives in the `bastion_hostkeys` Docker volume. Neither
  is in the backup; both can be recreated ([runbook-bastion.md](runbook-bastion.md)).
- `mosquitto/certs/` — the MQTT CA certificate, the broker's private key, and
  the ingester's private key (`certs/ingester/`).
  Losing the CA means re-issuing a certificate for every device. The CA's
  *private* key should never be copied here in the first place: whoever holds it
  can mint a certificate for any device. See
  [runbook-mosquitto.md](runbook-mosquitto.md).
The Nextcloud user-provisioning script that generated plaintext passwords into
`passwords_output.csv` is no longer in this repo, and its `.gitignore` rules
were removed with it. If it returns, restore those rules **before** running it —
its output is a file full of live user passwords sitting in the working tree.

## Backup

Because secrets are outside version control, restoring this repository is not
enough to restore the service. The nightly Borg backup covers them — every
`<stack>/.env` and `traefik/letsencrypt/acme.json` are in each archive. See
[runbook-backup.md](runbook-backup.md).

One secret is deliberately **not** in that backup: the Borg repository
passphrase in `/etc/reborn-backup.env`. Backing it up inside the repository it
unlocks would be pointless. It must live off this machine — the password
manager — or the archives are undecryptable. The runbook makes this its own
install step.

> The server-only approach puts the burden of not losing the secrets on the
> backup rather than the repository, and creates the passphrase chicken-and-egg
> above. That is the reason to revisit SOPS+age later.

## Rotation

1. Change the value in the server's `.env`.
2. `docker compose -f docker/<stack>/docker-compose.yml up -d` to recreate the
   affected containers with the new environment.
3. For database passwords, change the password **inside PostgreSQL** as well
   (`ALTER ROLE … PASSWORD …`) — the `POSTGRES_PASSWORD` variable only
   initialises the role on first run of an empty data directory. Changing it
   later has no effect on an existing volume and will lock out the application.
   The `authenticator`/`supabase_auth_admin` passwords live in two files
   (`timescaledb/.env`, `api/.env`): change both, then `ALTER ROLE`.
4. `JWT_SECRET`: changing it invalidates every issued token at once, so every
   user logs in again. That is also the emergency cut-off: see
   [runbook-api.md](runbook-api.md).

## If a secret leaks

Rotate first, investigate second. If something reached git history, rotating the
value is the fix — rewriting history does not help once the repo has been
cloned, pushed, or forked.
