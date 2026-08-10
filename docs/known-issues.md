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

Fill in from the diff in step 2 of [runbook-deploy.md](runbook-deploy.md).
Nothing recorded yet: the server inventory has not been collected.
