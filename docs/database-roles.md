# Database roles — DRAFT for discussion

**Status: draft. Nothing here is implemented.** This is a proposal to work
through with the project partner. The open questions at the end matter more than
the proposal itself — several of them change the design.

**No roles exist yet.** The `timescaledb` stack is deliberately roles-free: it
was hardened (internal network, no published port, pinned image, healthcheck)
without any `/docker-entrypoint-initdb.d` scripts, so nothing is prejudged here.
Only the built-in `postgres` superuser exists.

That includes the API plumbing (`authenticator`, `web_anon`, `authenticated`,
`gotrue_admin`) — machinery rather than people, but still deferred until the
whole picture is agreed, so it lands in one coherent change.

## Two layers, easily confused

- **Plumbing roles** (exist): PostgREST logs in as `authenticator`, which has
  `NOINHERIT` and no privileges of its own. Per request it `SET ROLE`s into a
  role named by the JWT's `role` claim, issued by GoTrue. `web_anon` is the
  unauthenticated case.
- **Domain roles** (this document): the permission sets `authenticator` switches
  *into*, plus the login roles used by services and administrators.

So the domain roles below are the useful half: they are what a JWT actually
grants, and what a direct `psql` session would connect as.

## Proposed schema layout

Privileges hang off schemas, so the schema split *is* most of the access
control. Four schemas, each with a different write story:

| Schema | Holds | Written by |
|---|---|---|
| `raw` | BMS telemetry as received via MQTT. Append-only. | ingest only |
| `derived` | Algorithm outputs, aggregates, analysis results | contributors |
| `meta` | Device registry, calibration, units, project/tenant reference data | admin (maintainer?) |
| `public` | nothing — kept empty | nobody |

Keeping `raw` append-only is the point of the split: telemetry is evidence. If
the ingest path can also `UPDATE` or `DELETE`, then a compromised BMS bridge — or
a bug in it — can silently rewrite history, and no backup schedule detects a
value that was quietly changed rather than deleted.

Note PostgreSQL 15 already removed `CREATE` on `public` for `PUBLIC` (verified:
the ACL is `pg_database_owner=UC` plus `=U` for everyone else), so no explicit
`REVOKE` is needed — but leaving `public` unused is still cleaner.

## Proposed roles

Group roles are `NOLOGIN` permission sets; principals and services get `LOGIN`
roles that are granted membership. That way privileges are edited in one place
and a departing person is a `REVOKE`, not an audit.

### `bms_admin` — "create tables etc."

Owns the schemas and all tables. Full DDL: create/alter/drop tables, create
hypertables, define continuous aggregates, add retention and compression
policies.

This must be the owner because TimescaleDB ties administrative operations to
ownership: `create_hypertable`, `add_retention_policy`,
`add_compression_policy` and continuous aggregates all require it, and
background jobs run as the job's owner.

Deliberately *not* superuser. Superuser can disable RLS and read everything
regardless of grants; there is no reason for day-to-day schema work to carry
that.

### `bms_ingest` — MQTT / BMS telemetry

`USAGE` on `raw`, `INSERT` on `raw` tables, `SELECT` on `meta` (to resolve a
device id). Nothing else — explicitly **no** `UPDATE`, `DELETE`, `TRUNCATE`, and
no access to `derived`.

Used by the MQTT→Postgres bridge service (see below), not by a human.

### `bms_analyst` — "user that consumes data"

`SELECT` on `raw`, `derived`, `meta`. No writes anywhere. The default role for
researchers reading data through PostgREST.

### `bms_contributor` — "provide data or results from algorithms back"

`SELECT` everywhere plus `INSERT` on `derived`. Whether they may `UPDATE` or
`DELETE` their own rows is an open question below — append-only results are more
defensible for reproducibility, but make iterating on an algorithm awkward.

Note this is strictly more than `bms_analyst`, so it can be granted *on top of*
it rather than duplicating the read grants.

### `bms_maintainer` — "maintain the database but not all rights"

**This is the one that does not work cleanly on PostgreSQL 15**, and it is worth
deciding deliberately rather than discovering later.

Verified on PG 15.17: the predefined roles available are `pg_monitor`,
`pg_read_all_stats`, `pg_stat_scan_tables`, `pg_read_all_data`,
`pg_write_all_data`, `pg_checkpoint`, `pg_signal_backend` and friends.
**`pg_maintain` does not exist** — it arrived in PostgreSQL 16. On PG15,
`VACUUM`, `ANALYZE` and `REINDEX` require table ownership or superuser. There is
no built-in "may maintain but may not change schema".

Four ways out, in rough order of preference:

1. **Scope the role to observation.** Grant `pg_monitor` (implies
   `pg_read_all_stats`, `pg_stat_scan_tables`, `pg_read_all_settings`) plus
   `SELECT`. Actual maintenance stays automatic: autovacuum, plus TimescaleDB
   retention/compression policies configured once by `bms_admin`. Honest answer
   for a database that mostly maintains itself.
2. **`SECURITY DEFINER` wrapper functions.** `bms_admin` owns functions like
   `maint.vacuum_table(regclass)`, and `bms_maintainer` gets `EXECUTE`. Precise,
   works on PG15, and the allowed operations are explicit and auditable. Costs a
   little code.
3. **Upgrade to PostgreSQL 16+** and use `pg_maintain` as intended. Worth
   considering anyway while the database is still empty — a major-version
   upgrade later, with research data in it, is real work.
4. **Grant `bms_admin` membership.** Simple, and gives away DDL — which defeats
   the reason for having the role.

## The ingest path — and the piece that does not exist

The working reference (`securityinmobility/marbel-bms-cloud`) runs
`eclipse-mosquitto:2` with mTLS: `allow_anonymous false`,
`require_certificate true`, `use_identity_as_username true`. Device identity
therefore comes from the client certificate CN, established at the MQTT layer.

The important gap: **that reference publishes and subscribes, but nothing writes
to a database.** Something has to sit between them:

```
BMS device --(mTLS, MQTT)--> mosquitto --(subscribe)--> bridge --(INSERT)--> TimescaleDB
                                                          ^
                                              connects as bms_ingest
```

That bridge is a new component to design — a small subscriber service, or an
off-the-shelf collector such as Telegraf with its MQTT input and PostgreSQL
output. Either way it is the only thing holding `bms_ingest` credentials.

This also means the database sees **one** ingest identity, not one per device.
Per-device attribution has to be carried in the data — from the topic or the
certificate CN — and validated against `meta`. Worth agreeing explicitly, because
it determines whether one compromised device can write rows attributed to
another.

Two consequences for infrastructure:

- A **new `mosquitto/` stack** joins the repo, following the existing pattern.
  It needs a certificate/PKI story: the reference uses `easyrsa` and a
  `setup-certificates.sh`, and those keys are secrets — same handling as
  `acme.json` and `.env`, i.e. gitignored and in the backup.
- Mosquitto listens on **8883** and must be reachable by the BMS devices, so
  unlike the database it *does* need exposure. Whether that is a published port
  or Traefik TCP routing is a design question.

## Default privileges — the trap worth pre-empting

Grants apply to tables that exist *now*. Without default privileges, every new
table silently has no grants and the API returns empty results or permission
errors, usually noticed much later:

```sql
ALTER DEFAULT PRIVILEGES FOR ROLE bms_admin IN SCHEMA raw
  GRANT SELECT ON TABLES TO bms_analyst;
ALTER DEFAULT PRIVILEGES FOR ROLE bms_admin IN SCHEMA raw
  GRANT INSERT ON TABLES TO bms_ingest;
```

These must be set per schema, per role, and per owner — they are attached to the
role that *creates* the object, which is another reason for a single owner.

## Open questions for the partner

1. **Isolation.** Is all research data visible to every analyst, or do
   projects/devices need separation? If separation is needed, that means Row
   Level Security and a tenant column, which is far easier to design in now than
   to retrofit.
2. **Maintainer.** Does that role need to *perform* maintenance, or is
   monitoring plus automatic policies enough? This is what decides whether
   PostgreSQL 16+ is worth adopting now.
3. **Results mutability.** Append-only `derived`, or may a contributor correct
   and re-run? Reproducibility versus convenience.
4. **Bridge design.** Custom subscriber or Telegraf? Direct `INSERT` as
   `bms_ingest`, or push through PostgREST so there is one write path?
5. **Device identity.** How does the certificate CN map to a device row in
   `meta`, and is that mapping enforced at write time?
6. **Retention.** How long is raw telemetry kept? This drives storage, the
   TimescaleDB retention policy, and backup sizing.
7. **Human access.** Do people ever connect with `psql` directly, or is the API
   the only path? The database has no published port, so direct access means
   `docker exec` on the host — deliberately awkward.
8. **Naming.** `bms_*` is a placeholder. If the platform outgrows battery
   telemetry, a neutral prefix ages better.

## What happens once this is agreed

A new `timescaledb/init-db/01-roles.sh` creates the schemas, roles, grants and
default privileges. Role passwords come from `timescaledb/.env` and are never
committed — which is why it must be a **shell** script: `.sql` files in
`initdb.d` cannot read environment variables, so a SQL role file would force the
passwords into git.

Mount it as a **file**, not a directory:
`./init-db/01-roles.sh:/docker-entrypoint-initdb.d/01-roles.sh`. The image ships
its own `000_install_timescaledb.sh` and `001_timescaledb_tune.sh` there, and
mounting a directory over that path masks both — leaving a plain PostgreSQL with
no TimescaleDB extension, which still starts and reports healthy. See
[known-issues.md](known-issues.md) issue 3.

One caveat on timing. `/docker-entrypoint-initdb.d` runs only when the data
directory is first created, so **while the database is empty this is free to
iterate** — recreate the volume and the script re-runs. That freedom ends when
real telemetry lands: from then on, changes need a migration path, and this
project does not have one yet. Deciding whether to adopt a migration tool
(sqitch, Flyway, plain numbered SQL) is a follow-up question that becomes urgent
at the same moment.
