# Known issues

Defects found while building this repository, recorded rather than fixed so the
adoption of the running containers stays a clean no-op. Fix each as its own
reviewed commit **after** the cutover, so that if something breaks it is obvious
what caused it.

Status legend: `open` — not yet fixed. `unverified` — believed true from reading
the files, not yet confirmed against the running server.

---

## 1. Traefik never substitutes `${LE_MAIL}` — `unverified`, `open`

[docker/traefik/traefik.yml](../docker/traefik/traefik.yml)

```yaml
certificatesResolvers:
  le:
    env_file: ".env"        # not a valid key in Traefik's static config
    acme:
      email: ${LE_MAIL}     # Traefik does not expand env vars in the static file
```

Two problems in three lines:

- `env_file` is not part of Traefik's static configuration schema. Traefik
  ignores unknown keys here rather than failing, so this silently does nothing.
- Traefik does **not** perform environment-variable substitution in
  `traefik.yml`. The ACME contact address is therefore most likely the literal
  string `${LE_MAIL}`.
- [docker/traefik/.env-example](../docker/traefik/.env-example) declares
  `LE-MAIL` (hyphen) while the reference uses `LE_MAIL` (underscore). A hyphen
  is not a valid shell variable name, so even a working substitution mechanism
  would not have found it.

Certificates are being issued regardless, because ACME does not validate the
contact address. The cost is real but deferred: no expiry warnings and no way
for Let's Encrypt to reach you.

**Fix:** drop `env_file`, and either hardcode the address in `traefik.yml` (it
is not a secret) or move the resolver to the CLI/label form where
`--certificatesresolvers.le.acme.email=$LE_MAIL` does get expanded by Compose.
Verify with `docker exec traefik traefik version` and by checking the account
registration inside `acme.json`.

---

## 2. Floating image tags — `open`

- [docker/nextcloud/docker-compose.yml](../docker/nextcloud/docker-compose.yml): `nextcloud:latest`
- [docker/timescaledb/docker-compose.yml](../docker/timescaledb/docker-compose.yml): `timescale/timescaledb:latest-pg15`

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

[docker/timescaledb/docker-compose.yml](../docker/timescaledb/docker-compose.yml)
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

### `traefik.yml` — real drift, `open`

The repo copy is 598 bytes; the server's is 589. This file is bind-mounted, so
it never appears in `docker compose config` and the first inventory did not
capture its contents. **The repo does not currently describe what Traefik is
actually running.** Resolve before the cutover.

This also means issue 1 above is unverified in a stronger sense than stated:
the `env_file` / `${LE_MAIL}` problem is present in the *repo's* copy, but
whether it is present on the server is not yet known.

### `create_users.sh` — present on server, absent from repo, `open`

`/home/bluemke/docker/nextcloud/create_users.sh` (1775 bytes) is still on the
server. The repo's copy was deleted along with its `.gitignore` protections.
Decide deliberately: bring it back under version control together with the
`passwords_output.csv` / `userlist.csv` ignore rules, or remove it from the
server too. Leaving it only on the server is the one outcome to avoid — it is
then unversioned, unbacked-up, and writes plaintext passwords next to itself.

### Not yet captured

`docker/traefik/config/` contents and `letsencrypt/acme.json` permissions. The
collection script now captures both; re-run it.

### Cosmetic

A stopped `hello-world` container (`gracious_mestorf`, exited April 2026) is
left over on the host. Harmless, not compose-managed, safe to remove — noted,
not touched.
