# Database roles

**Status: decided with the project partner, implemented** in
[migration 001](../timescaledb/migrations/001-roles-and-schemas.sql). How to add
or remove an admin: [runbook-database.md](runbook-database.md).

## Roles

| Role | Kind | Used by | Privileges |
|---|---|---|---|
| `admin` | group; LOGIN without password | owns all research objects | full: DDL, hypertables, continuous aggregates, compression/retention policies |
| personal login | LOGIN, member of `admin`, one per person | admins, via the SSH bastion (planned) | acts as `admin` (`ALTER ROLE <login> SET role = admin`) |
| `ingest` | NOLOGIN, entered via PostgREST | MQTT ingester | `INSERT` on `raw`; `SELECT`/`INSERT` on `meta`. No `UPDATE`, `DELETE` or `TRUNCATE` anywhere. |
| `analyst` | NOLOGIN, entered via PostgREST | researchers | `SELECT` on `raw` and `meta`; no writes |
| `authenticator` | LOGIN NOINHERIT | PostgREST | none of its own; may switch into `ingest` or `analyst`, never `admin` |
| `supabase_auth_admin` | LOGIN | GoTrue | owns schema `auth` only |

| Schema | Holds | Owner |
|---|---|---|
| `raw` | telemetry as received; append-only | `admin` |
| `meta` | devices and other reference data | `admin` |
| `auth` | GoTrue's users and sessions | `supabase_auth_admin` |
| `ops` | bookkeeping (`schema_migrations`) | `postgres` |
| `public` | nothing, kept empty | |

## Why it looks like this

- **Append-only raw data.** Telemetry is evidence. If the ingest path could
  `UPDATE` or `DELETE`, a bug or a compromised ingester could rewrite history
  unnoticed; no backup detects a value that was quietly changed.
- **Ingest goes through PostgREST**, not straight to PostgreSQL, to reduce
  attack surface. The ingester holds a GoTrue token instead of a database
  password, and has no network path to the database at all.
- **Per-person admin logins in one owner group.** PostgreSQL gives every table
  exactly one owner, and only the owner can alter it. With `admin` as the
  single owner, every admin can change everything, and a departing admin is one
  `DROP ROLE` without losing what they built.
- **`admin` has LOGIN but no password.** TimescaleDB runs background jobs as
  the object owner and refuses owners without LOGIN (tested: "Hypertable owner
  must have LOGIN permission to run background tasks"). Without a password,
  nobody can log in as `admin` over the network.
- **Analysts read everything.** No separation by project or device (decided).
- **API roles are NOLOGIN.** They exist only inside a PostgREST request, after
  it has verified a GoTrue JWT naming the role. There is no anonymous role.
- **Default privileges** attach grants to tables created *later*, per schema,
  for tables created by `admin`. That's why every migration creating research
  objects starts with `SET LOCAL ROLE admin;`. Consequence: every future `meta`
  table is insertable by `ingest` too. Revoke it on a specific table if that's
  too broad.

## Later

- **Contributor**, postponed until results are written back. It will likely be
  per company: a `derived` schema, a `company_id`/`owner_id` column, and Row
  Level Security so a contributor changes only their own rows. Scripts use
  ordinary GoTrue users (service accounts) with that role.
- **Raw telemetry retention**: not decided, so there is no retention policy.
  Once it is, it's one migration with `add_retention_policy`.
- A role for the planned MQTT publisher (cloud→device), once its trigger logic
  is defined.
