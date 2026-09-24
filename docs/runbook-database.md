# Runbook: research database (TimescaleDB)

The schema, roles and grants live in
[timescaledb/migrations/](../timescaledb/migrations), applied by
[migrate.sh](../timescaledb/migrations/migrate.sh). The roles and the
reasoning behind them are in [database-roles.md](database-roles.md).

## Changing the schema

1. Add `timescaledb/migrations/NNN-short-name.sql`, numbered after the last one.
   Never edit a migration that has already been applied anywhere: add a new one.
2. If it creates tables, views or functions, start it with:
   ```sql
   SET LOCAL ROLE admin;
   ```
   Otherwise the superuser owns the objects, the default grants (analyst reads,
   ingest inserts) are not applied, and TimescaleDB policies run as the wrong
   role.
3. Commit, push, and on the server:
   ```bash
   make deploy
   make db-migrate
   ```

Each file runs in **one transaction** together with its entry in
`ops.schema_migrations`: it's either fully applied and recorded, or not at all.
A failing migration changes nothing and is retried on the next run. Anything
PostgreSQL refuses inside a transaction (`CREATE INDEX CONCURRENTLY`, a
continuous aggregate `WITH DATA`) needs a different approach: create a
continuous aggregate `WITH NO DATA` and let its refresh policy fill it.

`make db-migrate` is deliberately not part of `make deploy`: a schema change is
applied on purpose, not as a side effect.

What has been applied:

```bash
docker exec timescaledb_server psql -U postgres -c 'TABLE ops.schema_migrations'
```

## Admin logins

Every person gets their own login, a member of the `admin` group. `admin` owns
all research objects, so every admin can change everything, and removing a
person doesn't take any tables with them. Login names are not kept in this
repo.

**Add** (on the server; `\password` prompts, so the password never appears in
shell history or process lists):

```bash
docker exec -it timescaledb_server psql -U postgres
```
```sql
CREATE ROLE <login> LOGIN IN ROLE admin;
ALTER ROLE <login> SET role = admin;
\password <login>
```

`SET role = admin` makes every session of that login act as `admin`, so objects
they create are owned by the group, not the person. Without it, their tables
would belong to them personally, and a second admin couldn't alter them.

**Remove:**

```sql
DROP ROLE <login>;
```

Nothing they created is lost: it belongs to `admin`.

Until the SSH bastion exists, admins reach the database through the host:
`docker exec -it timescaledb_server psql -U <login>`. Inside the container, the
image trusts local connections without a password, so host access is the real
gate here. The password matters for connections from other containers, such
as the bastion later.

## `admin` itself has no password

`admin` has `LOGIN` because TimescaleDB refuses to run background jobs
(compression, retention, continuous aggregates) for an owner that can't log in
(tested: "Hypertable owner must have LOGIN permission"). It has **no
password**, so every connection over the network as `admin` is refused. Keep it
that way: people log in with their personal login.

## Rebuilding from scratch

Destroys all data in TimescaleDB. For recovering data instead, see
[runbook-backup.md](runbook-backup.md) procedure 4.

```bash
cd /opt/reborn-cloud
make drift
git pull --ff-only
```

1. Give every variable in `timescaledb/.env-example` a value in
   `timescaledb/.env` (`openssl rand -hex 32` once per password), then:
   ```bash
   make check-env     # must print "all .env files complete"
   ```
   `make deploy` runs the same check and refuses to start anything otherwise.
   If `.env-example` still lists only `POSTGRES_PASSWORD`, the `git pull` above
   didn't happen.
2. Keep a copy of the old state, then remove the container and its volume:
   ```bash
   docker exec timescaledb_server pg_dumpall -U postgres > ~/timescaledb-before-rebuild.sql
   docker compose -f timescaledb/docker-compose.yml down
   docker volume rm timescaledb_timescaledb_data
   ```
3. Start it. On an empty volume, the image installs TimescaleDB, then
   `010-migrate.sh` applies every migration:
   ```bash
   make deploy
   docker logs timescaledb_server 2>&1 | grep migrate:
   ```
   Expect one `applying` line per migration and
   `migrate: N applied, database is up to date`.
4. Create your personal admin login (above).

**If the first start fails** (e.g. a password variable was empty), it doesn't
look like a failure. The container restarts once and reports **healthy**, with
TimescaleDB installed but **no roles and no tables** (tested): the data
directory is already initialised, so the restart skips the init scripts. The
`grep migrate:` in step 3 is what catches it; a healthy container proves
nothing here. To recover: fix `.env`, run `make deploy` (recreates the container
with the new environment), then `make db-migrate` applies everything that is
missing.
