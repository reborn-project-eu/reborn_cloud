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

> Historical record from the adoption. The tree was later relocated to
> `/opt/reborn-cloud` — see [runbook-relocate.md](runbook-relocate.md). Project
> names are unchanged, because they derive from the stack subdirectory names.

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

## 6. Traefik access log grows without bound — `fixed, needs install`

`logs/access.log` reached 12,998,076 bytes (~13 MB) since April with no
rotation. Traefik does not rotate it, and an unbounded log fills the disk, which
takes down every stack on the host — Nextcloud and the databases included — not
just Traefik.

[traefik/logrotate.conf](../traefik/logrotate.conf) fixes it. Verified against
Traefik v3.6 rather than assumed:

- on `SIGUSR1`, Traefik closes and reopens the access log — a renamed file is
  replaced by a fresh one at the live path
- **without** the signal, Traefik keeps writing to the renamed file and the live
  path stays empty indefinitely

So the `postrotate` hook is load-bearing, and `copytruncate` — which has a
data-loss window between copy and truncate — is not needed.

`su bluemke bluemke` is required because `logs/` is group-writable and not owned
by root; logrotate refuses to rotate such a directory without it. The postrotate
hook needs Docker access, which `bluemke` already has via the `docker` group.

**Install once** (host configuration — `make deploy` does not apply it):

```bash
sudo rm -f /etc/logrotate.d/traefik
sudo install -o root -g root -m 644 \
  /opt/reborn-cloud/traefik/logrotate.conf /etc/logrotate.d/traefik
sudo logrotate --debug /etc/logrotate.d/traefik    # dry run, changes nothing
sudo logrotate --force /etc/logrotate.d/traefik    # first real rotation
```

**Install a copy, not a symlink.** When run as root, logrotate refuses any
config in `/etc/logrotate.d` that is writable by group or others, and it
evaluates the symlink's *target* — the repo file, mode `0664`:

```
error: Ignoring /etc/logrotate.d/traefik because it is writable by group or others.
```

`chmod` on the repo file does not survive: git records only the executable bit,
so the next clone or checkout recreates it under the server's umask. Hence
`install`, which sets owner, group and mode atomically.

The trade-off is that this is a copy: **after changing `logrotate.conf` in the
repo, re-run the `install` command.** `make deploy` will not do it. This is
exactly the class of host configuration that the planned Ansible stage exists to
automate.

The dry run is worth doing: logrotate reports permission and syntax problems
there rather than failing silently at 03:00. After the forced run, check that
`access.log` exists again and that a new request appends to it.

Retention is 14 days, compressed. That is deliberately short: access logs
contain client IP addresses, which are personal data under GDPR, so keeping them
longer needs a stated purpose. Fail2ban (Phase 5 of the implementation plan)
reads the live path, which rotation preserves, and follows the file across
rotation by inode.

### Related, not fixed

Traefik runs at `log.level: "DEBUG"` and that output goes to the container's
stdout, into Docker's `json-file` driver, which has **no size limit by default**.
That log grows unbounded too, at a path outside this repo. Fixing it means
either lowering the log level or adding `logging.options.max-size` /
`max-file` to the compose file — both change the resolved config and therefore
recreate the Traefik container, so it needs a deliberate maintenance window
rather than being folded in here.
