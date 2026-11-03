# reborn-cloud infrastructure

Infrastructure-as-code for the research cloud on `cloud.reborn-project.eu`
(`65.108.4.186`), deployed from a checkout at `/opt/reborn-cloud`. This repository is the authoritative source for every stack
that runs there. Nothing is configured by hand on the server.

How the pieces fit together, as built: [docs/architecture.md](docs/architecture.md).

## Stacks

| Stack | Directory | What it does | Exposure |
|---|---|---|---|
| `traefik` | [traefik](traefik) | TLS termination, HTTP→HTTPS redirect, Let's Encrypt, routing | ports 80, 443 |
| `nextcloud` | [nextcloud](nextcloud) | Nextcloud + its PostgreSQL | via Traefik, `cloud.reborn-project.eu` |
| `timescaledb` | [timescaledb](timescaledb) | PostgreSQL 17 + TimescaleDB for research data; schema and roles from [migrations](timescaledb/migrations) | none — `db-backend` internal, admin via `docker exec` |
| `api` | [api](api) | GoTrue (logins, JWTs) + PostgREST (REST API over TimescaleDB) | via Traefik, `data.reborn-project.eu/auth/` and `/api/` |
| `mosquitto` | [mosquitto](mosquitto) | MQTT broker for BMS telemetry, mutual-TLS only, plus the ingester that stores it through the API. The ingester is built from its own Dockerfile. | port 8883 (`mqtt.reborn-project.eu`), intentionally public |
| `bastion` | [bastion](bastion) | SSH server for the partner's admins: keys only, tunnel to the database only. Built from its own Dockerfile. | port 2222, intentionally public |

Traefik reaches the Docker API through `tecnativa/docker-socket-proxy` in
read-only, containers-only mode rather than mounting the socket directly.

## Networks

Three **external** networks are shared across stacks and are not created by any
compose file. On a rebuild-from-scratch they must exist first:

```bash
docker network create web
docker network create --internal db-backend
docker network create --internal api-backend
```

- `web` — Traefik and anything it routes to.
- `db-backend` — **internal** (no internet egress), for the database and the
  API (GoTrue, PostgREST). TimescaleDB has no
  published port: an internal network blocks port publishing, and admin access
  is `docker exec -it timescaledb_server psql`. Inbound from the internet is
  therefore impossible; egress is blocked too, so a compromised DB cannot
  exfiltrate.
- `api-backend` — **internal**, GoTrue, PostgREST and the MQTT ingester:
  it lets the ingester reach the API without any network path to the database.
- `docker-internal` (nextcloud) and `socket_net` (traefik) — `internal: true`,
  created by their own compose files.

`mosquitto` publishes 8883 from its own `mosquitto_default` network: a
container only on internal networks cannot publish a port. The MQTT ingester
reaches the broker on `mosquitto_ingest` (internal, created by the mosquitto
compose file) and the API on `api-backend`. `bastion` likewise
needs its own `bastion_default` network to publish 2222, plus `db-backend` for
the tunnel.

## Deploying

Deployment is pull-based: the server holds a checkout of this repo and
reconciles itself. CI validates but never deploys, so no CI system holds
credentials for the host.

```bash
make deploy
```

See [docs/runbook-deploy.md](docs/runbook-deploy.md) for the full procedure and
[docs/runbook-rollback.md](docs/runbook-rollback.md) for getting back to a known
good state.

| Target | Purpose |
|---|---|
| `make validate` | Check every stack's compose file parses. Safe anywhere, no secrets needed. |
| `make deploy` | `git pull --ff-only` then `docker compose up -d --build` per stack. Refuses a detached checkout and incomplete `.env` files. Server only. |
| `make check-env` | Fail if a stack's `.env` lacks a value listed in its `.env-example`. |
| `make status` | Container status per stack. |
| `make drift` | Fail if anything was edited directly on the server. |
| `make rollback TAG=…` | Check out a tag and reconcile. |
| `make db-migrate` | Apply new TimescaleDB migrations. See [docs/runbook-database.md](docs/runbook-database.md). |
| `make backup` | Run a backup now. Server only. |
| `make backup-status` | Fail if the newest archive is older than 48h. |
| `make backup-list` | List archives. |
| `make backup-check` | Verify repository integrity (slow). |

Restrict any target to one stack with `STACKS=nextcloud`.

## The one rule

**Never edit files on the server.** Every change goes through this repo. `make
drift` exists to catch violations; if it reports changes, reconcile them into
the repo rather than discarding them, since they may be the only record of a
fix someone made under pressure.

## Host configuration

Some things live on the host rather than in a container and are **not** applied
by `make deploy`. They are tracked here but installed once, by hand, until
host-level automation exists:

- [host/firewall/](host/firewall) — which Docker-published ports the internet
  may reach. UFW alone does **not** filter them over IPv4. Installed with
  `sudo host/firewall/apply.sh` (automatic rollback unless confirmed); check
  with `--check`. See [docs/runbook-firewall.md](docs/runbook-firewall.md).
- [host/fail2ban/reborn.local](host/fail2ban/reborn.local) — longer bans for
  password-guessing bots on host SSH. Installed as a copy in
  `/etc/fail2ban/jail.d/`.
- [traefik/logrotate.conf](traefik/logrotate.conf) — rotation for Traefik's
  access log. Installed as a root-owned **copy** in `/etc/logrotate.d/`, not a
  symlink: logrotate ignores configs writable by group or others. Re-run the
  install after editing. Rationale in
  [docs/known-issues.md](docs/known-issues.md) issue 6.
- [mosquitto/certs/](mosquitto) — MQTT CA certificate, broker key, and the
  ingester's key in `certs/ingester/`. Generated out of band, kept on the
  server only, and included in the backup. The **CA private
  key should not live on this server at all**; see
  [docs/runbook-mosquitto.md](docs/runbook-mosquitto.md).
- [bastion/keys/](bastion) — one SSH public key per partner admin, named after
  them. Server-only and not in git, so no personal names end up in the repo.
  Adding and removing people: [docs/runbook-bastion.md](docs/runbook-bastion.md).
- [backup/](backup/) — nightly Borg backup to a Hetzner Storage Box. The script
  and systemd units are installed as root-owned copies; the passphrase lives in
  `/etc/reborn-backup.env`, not in git. Full procedure, restore steps and the
  known alerting gap in [docs/runbook-backup.md](docs/runbook-backup.md).

## Secrets

Secrets are **not** in this repository. Each stack reads a `.env` that exists
only on the server; the committed `.env-example` records which variables that
file must define. See [docs/secrets.md](docs/secrets.md).

## Inspecting the server

[scripts/collect-server-state.sh](scripts/collect-server-state.sh) produces a
read-only inventory of what is actually running — images and digests, volumes,
networks, mounts, and compose config with variables left unresolved. It starts
and stops nothing. Use it to verify the repo still matches reality.

## Known issues

Defects and drift found but deliberately not yet fixed are tracked in
[docs/known-issues.md](docs/known-issues.md).
