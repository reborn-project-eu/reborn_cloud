# Research database: guide for partner admins

You manage the research data structure of the REBORN research cloud: tables,
hypertables, views, policies. This guide explains how to reach the database,
what you can do there, and the few rules that keep it working for everyone.

**What you get**

- A **personal database login**. Everything you create belongs to the shared
  `admin` role, so all admins can work on everything.
- Access through an **SSH tunnel**: `cloud.reborn-project.eu`, port `2222`,
  user `tunnel`, with your own SSH key. The tunnel is the only way in; the
  database isn't reachable from the internet directly.
- **PostgreSQL 17 with TimescaleDB 2.28**, database `postgres`.

## 1. Get access (once)

1. **Create an SSH key** on your computer. On Linux, macOS and Windows
   (PowerShell; OpenSSH is built in):
   ```bash
   ssh-keygen -t ed25519 -C "<your name>"
   ```
   Protect it with a passphrase when asked. This creates two files in
   `~/.ssh/`: `id_ed25519` (private, never share it) and `id_ed25519.pub`
   (public).
2. **Send `id_ed25519.pub`** to the server administrator. They will confirm it
   with you over a second channel (phone or video call) by comparing its
   fingerprint, which you can show with:
   ```bash
   ssh-keygen -lf ~/.ssh/id_ed25519.pub
   ```
3. **You receive** your database login name and, separately, an initial
   password.

## 2. Check the server's identity

On your first connection, SSH shows the server's fingerprint and asks whether to
trust it. Continue only if it matches:

```
SHA256:<filled in by the server administrator after setup>
```

If SSH ever later warns `REMOTE HOST IDENTIFICATION HAS CHANGED`, **don't
continue**. Contact the server administrator.

## 3. Connect

### With the command-line tunnel (works with every tool)

Open the tunnel and leave it running:

```bash
ssh -N -p 2222 -L 15432:timescaledb_server:5432 tunnel@cloud.reborn-project.eu
```

It shows nothing while it works. Stop it with Ctrl+C when you're done. While it
runs, the database is available on **your own computer** at `localhost:15432`:

```bash
psql -h localhost -p 15432 -U <your login> -d postgres
```

Point any tool there: DBeaver, pgAdmin, Python, R. Use host `localhost`, port
`15432`, database `postgres`, and your login and password, with no SSH settings
in the tool itself.

- `-N` is required. Without it, the server only replies with a hint and closes
  the connection: there's no shell on this server.
- The target must be written exactly `timescaledb_server:5432`. Anything else
  is refused (`administratively prohibited`).
- `15432` is just the port on your machine; any free port works. It avoids a
  clash with a PostgreSQL you may run locally on 5432.

### With a tool's built-in SSH tunnel (e.g. DBeaver)

- **Main tab:** host `timescaledb_server`, port `5432`, database `postgres`,
  your login and password.
- **SSH tab:** host `cloud.reborn-project.eu`, port `2222`, user `tunnel`,
  authentication "Public key" with your private key file.

This hasn't been tested from our side. If it doesn't connect, use the
command-line tunnel above.

### From Python

With the tunnel running:

```python
import psycopg
conn = psycopg.connect(host="localhost", port=15432, dbname="postgres",
                       user="<your login>", password="...")
```

## 4. First login: change your password

In `psql`:

```sql
SET ROLE NONE;
\password <your login>
```

`\password` asks for the new password twice, without showing it.
`SET ROLE NONE` matters: every session acts as `admin` (section 5), and
without it, the command would target `admin` instead of you, and your own
password would stay unchanged. Reconnect afterwards; the next session acts as
`admin` again automatically.

In tools without `\password`, run `SET ROLE NONE;` and then
`ALTER ROLE <your login> PASSWORD '<new password>';`. Note that such tools
usually save executed SQL in their history.

## 5. How the database is organised

| Schema | Contains | You can |
|---|---|---|
| `raw` | telemetry as received from the battery systems via MQTT, in `raw.messages` (a hypertable) | read, add tables; **talk to us before changing `raw.messages`** (section 6) |
| `meta` | devices (`meta.devices`) and other reference data | read, add and change tables; **talk to us before changing `meta.devices`** |
| new schemas, e.g. `derived` | whatever you create: algorithm results, aggregates, experiments | everything |
| `auth`, `ops` | user accounts of the API, bookkeeping | no access (by design) |

**Roles you'll see:**
- **`admin`:** every session of yours acts as `admin` automatically, so
  everything you create belongs to it. Any other admin can change it, and
  nothing breaks when someone leaves.
- **`analyst`:** researchers reading data through the web API. They can
  **automatically read everything** admins create, in any schema.
- **`ingest`:** the service that writes MQTT telemetry. It can only append to
  `raw` and `meta`.

**The web API** (being set up) offers the schemas `raw` and `meta` to
researchers. New tables there appear in the API automatically. A **new schema**
appears only after the server administrator adds it, so tell them when you
create one that researchers should reach through the API.

## 6. Rules

1. **Keep things owned by `admin`.** That happens automatically. Don't use
   `SET ROLE NONE` except to change your password: objects created then belong
   to you personally, and other admins can't change them.
2. **`raw.messages` and `meta.devices` feed the data intake.** The MQTT
   ingester writes exactly these columns. Renaming or dropping columns stops
   new telemetry from arriving, so talk to the server administrator first. For
   anything new, prefer new tables or views over altering these two.
3. **Deleting telemetry is permanent.** Backups run nightly. A restore brings
   back the **whole database** to that night, undoing everyone's work since
   then, so it's a last resort and goes through the server administrator.
4. **Use hypertables for time series** (`create_hypertable`).
   Compression, retention policies and continuous aggregates run in the
   background automatically.
5. **Be considerate with heavy queries.** The database also takes in live
   telemetry. Cancel a runaway query with
   `SELECT pg_cancel_backend(<pid>);` (find the pid in `pg_stat_activity`).

**What you can't do, and who does it:** creating logins or roles, changing
server settings, installing extensions that aren't marked "trusted", making a
new schema reachable through the API. Ask the server administrator. Trusted
extensions such as `pgcrypto` you can install yourself.

## 7. Examples

A schema and a hypertable for algorithm results:

```sql
CREATE SCHEMA derived;
CREATE TABLE derived.soc_estimates (
    time       timestamptz      NOT NULL,
    device     text             NOT NULL,
    soc        double precision,
    algorithm  text             NOT NULL
);
SELECT create_hypertable('derived.soc_estimates', by_range('time'));

-- compress data older than 30 days
ALTER TABLE derived.soc_estimates SET (timescaledb.compress,
    timescaledb.compress_segmentby = 'device');
SELECT add_compression_policy('derived.soc_estimates', INTERVAL '30 days');

-- check: should say admin
SELECT tableowner FROM pg_tables WHERE tablename = 'soc_estimates';
```

The latest raw messages, with JSON payloads unpacked:

```sql
SELECT received_at, device, topic, payload_json
FROM raw.messages
ORDER BY received_at DESC
LIMIT 10;
```

Background jobs and whether they run:

```sql
SELECT j.job_id, j.proc_name, j.hypertable_name, s.last_run_status, s.next_start
FROM timescaledb_information.jobs j
JOIN timescaledb_information.job_stats s USING (job_id);
```

## 8. Troubleshooting

| You see | Meaning |
|---|---|
| `Permission denied (publickey)` | your key isn't installed yet, or SSH uses a different key: add `-i ~/.ssh/id_ed25519` |
| `This server only forwards to the database...` | `-N` is missing from the `ssh` command |
| `administratively prohibited: open failed` | the tunnel target isn't exactly `timescaledb_server:5432` |
| `connection refused` on `localhost:15432` | the tunnel isn't running |
| `password authentication failed` | wrong database password, or you used the login `admin` (not possible; use your own) |
| `permission denied for schema auth` / `ops` | expected: infrastructure, not research data |
| `must be owner of table ...` | the table was created outside the `admin` role (rule 1). The server administrator can fix the ownership. |
| `REMOTE HOST IDENTIFICATION HAS CHANGED` | stop, and contact the server administrator |

**New computer or lost key:** create a new key (section 1) and send the `.pub`
file. The old key is removed.

**Leaving the project:** tell the server administrator, so your key and login
are removed. Everything you built stays.
