# Runbook: research database (TimescaleDB)

## Who changes what

| What | Who | How |
|---|---|---|
| **Research structure:** tables, hypertables, views, indexes, compression/retention policies, continuous aggregates, new schemas | the partner's admins | directly, through the SSH bastion with their personal login ([partner-guide.md](partner-guide.md)) |
| **Infrastructure:** roles, logins for services, grants the API depends on, event triggers, anything needing the superuser | you | migrations in [timescaledb/migrations/](../timescaledb/migrations), `make db-migrate` |
| **People:** personal admin logins, SSH keys | you | below, and [runbook-bastion.md](runbook-bastion.md) |
| **API exposure** of a new schema | you | `PGRST_DB_SCHEMAS` in [api/docker-compose.yml](../api/docker-compose.yml), through git |

Roles and the reasoning behind them: [database-roles.md](database-roles.md).

Because the partner works directly in the database, **the repository does not
describe the research tables**. The nightly backup is the only full record of
them. Two consequences:

- Never rebuild the database without restoring the backup afterwards (below).
- What exists right now:
  ```bash
  docker exec timescaledb_server psql -U postgres -c "SELECT schemaname AS schema, tablename AS table, tableowner AS owner FROM pg_tables WHERE schemaname NOT IN ('auth','ops','pg_catalog','information_schema') AND schemaname NOT LIKE '\_timescaledb%' ORDER BY 1,2"
  ```
  Every owner should be `admin`. Anything else was created outside the
  `admin` role. Fix it with `ALTER TABLE <table> OWNER TO admin;` as
  `postgres`.

**Good to know:** `raw.messages` and `meta.devices` are what the MQTT ingester
writes to, so a column change there stops ingestion. Messages then wait on the
broker (up to 100,000) until it's fixed. The partner guide states this as a fact; no rule has been agreed.

## Infrastructure changes (migrations)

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
repo. The full onboarding, including the SSH key:
[runbook-bastion.md](runbook-bastion.md).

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

**Check the password through the tunnel,** not with `docker exec`. Inside the
container, PostgreSQL doesn't ask for a password at all, so a login without a
password, or with a mistyped one, still "works" there (this happened):

```bash
psql -h localhost -p 15432 -U <login> -d postgres      # with the tunnel open
```

If it fails, PostgreSQL's log says why:
`docker logs timescaledb_server 2>&1 | grep -A1 'password authentication failed' | tail -2`.
The `DETAIL:` line distinguishes a wrong name, no password assigned, and a
wrong password.

**Changing their own password** works only after leaving the `admin` role for
the session (the partner guide shows it):
`SET ROLE NONE;` then `\password <login>`. Without `SET ROLE NONE`, `\password`
would target `admin`; see the next section.

**Remove:** see [runbook-bastion.md](runbook-bastion.md), "Removing a person".
In short: delete the key, restart the bastion, terminate their sessions, then
`REASSIGN OWNED BY <login> TO admin; DROP OWNED BY <login>; DROP ROLE <login>;`.
Nothing they created as `admin` is lost.

On the host, admins can also use `docker exec -it timescaledb_server psql -U <login>`.
Inside the container, the image trusts local connections without a password, so
host access is the real gate there. The password matters for connections from
other containers, i.e. through the bastion.

## Nobody logs in as `admin` itself

`admin` has `LOGIN` because TimescaleDB refuses to run background jobs
(compression, retention, continuous aggregates) for an owner that can't log in
(tested: "Hypertable owner must have LOGIN permission").

Personal logins act *as* `admin`, so they can set a password on it, deliberately
or by running `\password` without a name (tested). That would create a shared
login nobody could be held to, and it would survive removing the person.
Migration 003 therefore sets `admin`'s password expiry to the past
(`VALID UNTIL '-infinity'`): every password login as `admin` fails, even with a
password set. Partners can't change that; it needs the right to manage roles.
Background jobs and local `docker exec` don't use a password and keep working
(tested).

## The API sees new tables at once

PostgREST caches the database structure. An event trigger (migration 003) tells
it to reload after every structural change, whoever makes it, so a table the
partner creates is reachable through the API immediately, as far as
`PGRST_DB_SCHEMAS` exposes its schema. Analysts can read everything admins
create, in any schema (also migration 003). `ingest` gets nothing new: it
writes only to `raw` and `meta`.

## Rebuilding from scratch

**Since the partner manages the research tables directly, a rebuild without a
restore loses all their work.** Normally you want
[runbook-backup.md](runbook-backup.md) procedure 4, which rebuilds *and*
restores. Use the steps below only for a genuinely empty start, or as the first
half of a restore.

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
