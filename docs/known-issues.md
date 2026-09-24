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

## 3. `timescaledb` stack hardening — `resolved`

> **Update (Phase 1):** applied on the server (`2.28.3-pg15`, `db-backend`
> `Internal=true`, both confirmed). The database was then rebuilt on
> PostgreSQL 17 with the decided roles, loaded from
> [timescaledb/migrations/](../timescaledb/migrations) through a runner mounted
> as a single file, as this entry demands below. Current procedures:
> [runbook-database.md](runbook-database.md). The rest of this entry is the
> original record.

Hardening only. **No roles**: they are undecided and are being designed with the
project partner in [database-roles.md](database-roles.md). Nothing is mounted
into `/docker-entrypoint-initdb.d`, so there are no init scripts and **no volume
rebuild is required** — this is an ordinary container recreate that preserves the
data directory.

- **`db-backend` network** — external and `internal: true`
  (`docker network create --internal db-backend`), so the database has no
  internet egress. It was on the default bridge with a route out.
- **No published port.** Docker refuses to publish a port for a container on an
  internal network (verified), so "internal, no internet access" and
  `127.0.0.1:5432` are mutually exclusive. Admin access is
  `docker exec -it timescaledb_server psql`; the backup uses `docker exec
  pg_dump`; application access is container-to-container on `db-backend`. None
  are affected.
- **Image pinned** to `timescale/timescaledb:2.28.3-pg15`, matching the
  extension version reported by the server (`2.28.3`). Unpinned `latest-pg15`
  can cross a TimescaleDB or PostgreSQL major on any pull, and neither is
  downgradable. Staying on non-HA, which is sufficient for a single node. Digest
  pinning remains issue 2.
- **Healthcheck** (`pg_isready`, 60s start period), **`stop_grace_period: 1m`**
  so PostgreSQL shuts down cleanly rather than being SIGKILLed into crash
  recovery, and **json-file log limits** (10m x 3, part of issue 6). Traefik and
  Nextcloud still need their own maintenance window for the log limits.

> **When roles are added later, mount the init script as a FILE, not the
> directory.** `timescale/timescaledb` ships its own
> `000_install_timescaledb.sh` (which runs `CREATE EXTENSION timescaledb`) and
> `001_timescaledb_tune.sh` in `/docker-entrypoint-initdb.d`. Bind-mounting a
> directory over that path masks both and yields a plain PostgreSQL with no
> TimescaleDB extension and no tuning — while starting cleanly and reporting
> healthy, so the container gives no hint anything is wrong. Mount
> `./init-db/xx-name.sh` to a single path inside the directory instead, with a
> prefix sorting after `000_`/`001_`.

### Server apply

```bash
docker network create --internal db-backend
docker network inspect -f '{{.Internal}}' db-backend    # MUST print true
cd /opt/reborn-cloud && make deploy
```

The network must exist first or the stack will not come up, and **`--internal`
is not optional**. `external: true` in the compose file only means "Compose does
not manage this network"; the isolation itself is a property set when the
network is created. Omit `--internal` and everything still starts, the stack
looks correct, `make drift` stays clean — and the database quietly has internet
egress again. That guarantee lives outside the repo, so it has to be checked
rather than assumed.

Then verify — note that a healthy container is not sufficient evidence on its
own:

```bash
# extension present and functional
docker exec timescaledb_server psql -U postgres -tAc \
  "select extname, extversion from pg_extension where extname='timescaledb'"
docker exec timescaledb_server psql -U postgres -c \
  "create table _smoke(t timestamptz not null); select create_hypertable('_smoke','t'); drop table _smoke;"
# no internet egress
docker exec timescaledb_server sh -c 'timeout 5 wget -q -O- https://example.com' && echo BAD || echo "egress blocked"
# no published port
docker inspect -f '{{.HostConfig.PortBindings}}' timescaledb_server   # expect map[]
# backup still works through docker exec
sudo /usr/local/sbin/reborn-backup --backup
```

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

`su root docker` is required because `logs/` is group-writable and not owned by
root; logrotate refuses to rotate such a directory without it. The postrotate
hook (`docker kill -s USR1 traefik`) needs Docker access, which the `docker`
group provides. (Before the relocation this was `su bluemke bluemke`; the tree
is now owned `root:docker` — see [runbook-relocate.md](runbook-relocate.md).)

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

---

## 7. Backups have no alerting — `accepted risk`

The nightly Borg backup ([docs/runbook-backup.md](runbook-backup.md)) has no
notification channel. A backup that stops running looks identical to one that is
working, and the discovery event is a restore that cannot happen.

Accepted knowingly: there is no mail server available, and there won't be one
(confirmed September 2026). The msmtp route below therefore needs a different
transport: the same `OnFailure=` drop-in can call any notifier, e.g. a Nextcloud
Talk bot on this server. The mitigations in
place are pull, not push, so someone has to choose to look:

- `make backup-status` fails if the newest archive is older than 48h. Run it
  monthly at minimum; it is also the exact check a future dead-man's switch will
  call.
- The quarterly restore drill in the runbook would surface a long-dead backup.

**How to close it** is written up in the runbook's "Closing the alerting gap":
msmtp plus a templated `notify-email@.service`, driven by systemd `OnFailure=`.
The non-obvious part — and the reason it is documented rather than left to
memory — is that `OnFailure=` alone is not a dead-man's switch: it fires only
when the unit runs and fails. A second daily timer running
`reborn-backup --status` with the same drop-in converts it into one, because a
stale archive fails the check whatever the cause, including the backup timer
never having fired.

---

## 8. Backups have a single failure domain — `accepted risk`

The offsite backup is one Hetzner Storage Box. Its snapshots
([Hetzner docs](https://docs.hetzner.com/storage/storage-box/snapshots)) live on
the *same* box and are not immutable, so they are not a second copy. What is and
is not covered:

- **Covered:** the server's Borg credential being misused to delete archives
  (ransomware, `borg delete` error). The Borg SSH channel cannot reach the
  `/.zfs` snapshot tree, which is Console/API-managed only.
- **Not covered:** loss or accidental deletion of the Storage Box, or compromise
  of the Hetzner **account** — either takes the archives and all snapshots at
  once.

In 3-2-1 terms the design has two copies (production + repo) in two places, and
snapshots are not a genuine third. Accepted for now: this is the first working
backup for a two-admin research server, and a single well-run offsite target is a
large step up from none.

**How to close it**, in rough order of effort: a second Borg target on a
different provider/box (a real third copy in a second failure domain); or move
the offsite target to a provider with server-enforced append-only and retention
locks (rsync.net, BorgBase) so the server genuinely cannot delete history; or
pull-based replication so the server never holds credentials that can destroy the
second copy. None built today.

Two operational interactions with snapshots, detailed in the runbook, that are
easy to miss:

- **Snapshot rollback is destructive** — restoring the box to a snapshot deletes
  every newer archive and snapshot. Prefer restoring individual archives.
- **Snapshots pin "pruned" data** until they expire, so real retention is the
  longer of the Borg window and the snapshot window. Keep snapshot retention
  ≤ the six-month Borg window, or the GDPR retention claim is fiction.
