# Known issues

Defects found while building this repository, recorded rather than fixed so the
adoption of the running containers stays a clean no-op. Fix each as its own
reviewed commit **after** the cutover, so that if something breaks it is obvious
what caused it.

Status legend: `open` — not yet fixed. `unverified` — believed true from reading
the files, not yet confirmed against the running server.

---

## 1. ACME contact address — `resolved`

The repo carried a `traefik.yml` with `env_file: ".env"` and `email: ${LE_MAIL}`.
The server's copy had **neither**: it hardcoded a real address. The defect was in
the repo, not in production — certificates were always issued against a valid
contact, and the repo was the thing describing reality incorrectly.

Verified against Traefik v3.6.25 that static configuration comes from the file
**or** from environment variables, never both. With `traefik.yml` mounted, both
`--certificatesresolvers.le.acme.email=...` and
`TRAEFIK_CERTIFICATESRESOLVERS_LE_ACME_EMAIL` were silently ignored; remove the
file and the env var takes effect. So `${LE_MAIL}` inside `traefik.yml` can
never work, by design.

The address now lives in `traefik/.env` and is substituted by `make render`
before deploy. The repo tracks `traefik/traefik.yml.template`;
`traefik/traefik.yml` is generated and gitignored. Rendering with the current
address reproduces the running file byte-for-byte, so this changed nothing about
what Traefik runs.

**Server action required:** `traefik/.env` does not exist on the server yet. It
must be created with `LE_MAIL=` set before the first `make deploy`, or `render`
will fail (loudly — verified).

---

## 2. Floating image tags — `open`

- [nextcloud/docker-compose.yml](../nextcloud/docker-compose.yml): `nextcloud:latest`
- [timescaledb/docker-compose.yml](../timescaledb/docker-compose.yml): `timescale/timescaledb:latest-pg15`

A `docker compose pull` can cross a Nextcloud major version. Nextcloud does not
support downgrades and refuses to skip major versions, so an unattended jump can
leave the instance unbootable with no way back except a restore. It also means
a rollback to a git tag does not restore the image that tag was tested with.

`traefik:v3.6` and `postgres:15-alpine` are pinned to a minor/major line, which
is the sane middle ground.

**Fix:** pin to explicit versions, then to digests once the versions are known
from the server inventory.

---

## 3. `timescaledb` stack does not match its own plan — `open`

[timescaledb/docker-compose.yml](../timescaledb/docker-compose.yml)
is a first draft. Against Phase 1 of
[research_infrastructure_implementation_plan.md](../research_infrastructure_implementation_plan.md)
it is missing:

- the `db-backend` internal network — the container currently sits on the
  default bridge with a route to the internet
- the `init-db/` mount for `/docker-entrypoint-initdb.d`, which creates the
  `authenticator`, `web_anon`, `authenticated` and `gotrue_admin` roles

The init-script gap has a deadline attached: `/docker-entrypoint-initdb.d` only
runs when the data directory is **empty**. The database is empty today, so the
mount can still be added for free. Once it holds data, those roles have to be
created by hand and the repo stops describing how the database was built.

The plan also specifies `timescale/timescaledb-ha:pg15-latest` while the compose
file uses `timescale/timescaledb:latest-pg15` — a different image, not just a
different tag. Decide which is intended.

---

## 4. Drift found during adoption

From the inventory taken 2026-08-11 against `reborn-cloud` (`65.108.4.186`).

### Compose files: no drift

All three `docker-compose.yml` files match the repo byte-for-byte, and the
resolved `docker compose config` output is **semantically identical** for all
three stacks (compared as parsed YAML, after normalising the project path). The
only textual difference was line-wrapping of one long Traefik label, caused by
the server running Compose v5.4.0 against v5.1.4 locally.

Server layout, confirmed from the compose labels:

| Stack | Project name | Directory |
|---|---|---|
| traefik | `traefik` | `/home/bluemke/docker/traefik` |
| nextcloud | `nextcloud` | `/home/bluemke/docker/nextcloud` |
| timescaledb | `timescaledb` | `/home/bluemke/docker/timescaledb` |

The project names already equal the repo's directory names, so Compose will
derive the same names from a checkout using this layout. Adding an explicit
`name:` to each compose file leaves the resolved config unchanged and removes
the risk of a differently-named checkout directory creating a duplicate set of
containers — cheap insurance, worth doing.

### `traefik.yml` — resolved

The repo's copy (598 bytes) differed from the server's (589). The second
inventory captured the contents: the server's version is correct and the repo's
was the broken one. The repo now tracks a template that renders to the server's
exact bytes (sha256 `271b73a4…`). See issue 1.

### `create_users.sh` — server-only, to be removed

`nextcloud/create_users.sh` (1775 bytes, sha256 `1910d71a…`) exists only on the
server. Decision taken: remove it from the server so repo and server agree.
Until that happens it remains unversioned and unbacked-up.

### Everything else matches

Confirmed by sha256 against the repo: all three `docker-compose.yml` files and
`traefik/config/tls.yml` are byte-identical. `logs/access.log` is runtime output,
correctly ignored.

### Cosmetic

A stopped `hello-world` container (`gracious_mestorf`, exited April 2026) is
left over on the host. Harmless, not compose-managed, safe to remove — noted,
not touched.

---

## 5. Stale ACME credential copy on the server — `open`

`letsencrypt/acme_old.json` (13,218 bytes, mode 600) sits beside the live
`acme.json` (15,982 bytes, mode 600). It is a second copy of a Let's Encrypt
account private key and issued certificates, serving no purpose. Delete it: an
unused private key is pure liability, and it is not covered by any backup or
rotation process.

Live `acme.json` permissions are correct at `600`.

---

## 6. Traefik access log grows without bound — `open`

`logs/access.log` is 12,998,076 bytes (~13 MB) and rising. Traefik does not
rotate it. Left alone it fills the disk, which takes down every stack on the
host — Nextcloud and the database included — not just Traefik.

Fix with logrotate using `copytruncate`, or by sending the access log to stdout
and letting Docker's json-file driver rotate it via `max-size` / `max-file`.

Note the constraint: Phase 5 of the implementation plan points a Fail2ban jail
at this file, so whichever option is chosen must keep a readable path on disk.
