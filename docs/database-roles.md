# Database roles

**Status: decided with the project partner, implemented** in migrations
[001](../timescaledb/migrations/001-roles-and-schemas.sql) and
[003](../timescaledb/migrations/003-partner-managed-structure.sql). Adding or
removing an admin: [runbook-bastion.md](runbook-bastion.md).

**Who changes what:** the partner's admins create and change the research
structure directly, through the SSH bastion. Roles, service logins and
everything needing the superuser stay with the server administrator, as
migrations. Details: [runbook-database.md](runbook-database.md), "Who changes
what".

## Roles

| Role | Kind | Used by | Privileges |
|---|---|---|---|
| `admin` | group; LOGIN, but password logins always fail | owns all research objects | full: DDL, hypertables, continuous aggregates, compression/retention policies, new schemas |
| personal login | LOGIN, member of `admin`, one per person | the partner's admins, via the SSH bastion | acts as `admin` (`ALTER ROLE <login> SET role = admin`) |
| `ingest` | NOLOGIN, entered via PostgREST | MQTT ingester | `INSERT` on `raw`; `SELECT`/`INSERT` on `meta`. No `UPDATE`, `DELETE` or `TRUNCATE` anywhere. |
| `analyst` | NOLOGIN, entered via PostgREST | researchers | `SELECT` on everything admins create, in any schema; no writes |
| `authenticator` | LOGIN NOINHERIT | PostgREST | none of its own; may switch into `ingest` or `analyst`, never `admin` |
| `supabase_auth_admin` | LOGIN | GoTrue | owns schema `auth` only |

| Schema | Holds | Owner |
|---|---|---|
| `raw` | telemetry as received; append-only for the ingest path | `admin` |
| `meta` | devices and other reference data | `admin` |
| `auth` | GoTrue's users and sessions | `supabase_auth_admin` |
| `ops` | bookkeeping (`schema_migrations`) | `postgres` |
| `public` | nothing, kept empty | |

## Why it looks like this

- **Append-only raw data.** Telemetry is evidence. If the ingest path could
  `UPDATE` or `DELETE`, a bug or a compromised ingester could rewrite history
  unnoticed; no backup detects a value that was quietly changed.
  **Admins are not bound by this:** `admin` owns `raw.messages` and can update,
  delete or empty it. Whether that table gets extra protection (e.g. owned by an
  infrastructure role, readable but not changeable by admins) is **not decided
  yet**. The partner's admins are trusted to handle it; the partner guide only
  notes that the ingester writes to `raw.messages` and `meta.devices`.
- **Ingest goes through PostgREST**, not straight to PostgreSQL, to reduce
  attack surface. The ingester holds a GoTrue token instead of a database
  password, and has no network path to the database at all.
- **Per-person admin logins in one owner group.** PostgreSQL gives every table
  exactly one owner, and only the owner can alter it. With `admin` as the
  single owner, every admin can change everything, and a departing admin is one
  `DROP ROLE` without losing what they built.
- **`admin` has LOGIN, but nobody can log in as it.** TimescaleDB runs
  background jobs as the object owner and refuses owners without LOGIN (tested:
  "Hypertable owner must have LOGIN permission to run background tasks").
  Personal logins act as `admin`, so they could set a password on it (tested).
  Its password expiry is therefore set to the past (migration 003): every
  password login as `admin` fails, and only the superuser could change that.
- **Analysts read everything.** No separation by project or device (decided).
  Migration 003 extends this to schemas and tables the partner creates later,
  so nobody has to grant it by hand.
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
