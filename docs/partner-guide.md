# Research database: connecting

How to reach the REBORN research database.

- **Database:** PostgreSQL 17 with TimescaleDB 2.28, database `postgres`.
- **Login:** your personal database login, with full rights to create and
  manage the research structure.
- **Access:** only through an SSH tunnel: `data.reborn-project.eu`, port
  `2222`, user `tunnel`, with your own SSH key. The database isn't reachable
  from the internet directly.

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
SHA256:+0qsqXOzeNYRwHensYEKIzX5bXhoAiEODMVVv5Q98CI
```

If SSH ever later warns `REMOTE HOST IDENTIFICATION HAS CHANGED`, **don't
continue**. Contact the server administrator.

## 3. Connect

Open the tunnel and leave it running:

```bash
ssh -N -p 2222 -L 15432:timescaledb_server:5432 tunnel@data.reborn-project.eu
```

It shows nothing while it works. Stop it with Ctrl+C when you're done. While it
runs, the database is available on **your own computer** at `localhost:15432`:

```bash
psql -h localhost -p 15432 -U <your login> -d postgres
```

For any other tool (DBeaver, pgAdmin, Python, R), use host `localhost`, port
`15432`, database `postgres`, and your login and password, with no SSH settings
in the tool itself. Tested with `psql` and DBeaver.

- `-N` is required. There's no shell on this server; without `-N` you only get
  a hint and the connection closes.
- The target must be exactly `timescaledb_server:5432`. Nothing else can be
  forwarded.
- `15432` is just the port on your machine; any free one works.

## 4. First login: change your password

In `psql`:

```sql
SET ROLE NONE;
\password <your login>
```

`SET ROLE NONE` is needed because every session acts as the shared `admin`
role (below); without it, `\password` would target `admin` instead of you.
Reconnect afterwards.

## 5. Good to know

- **Every session acts as the shared `admin` role**, so everything you create
  belongs to `admin` and every admin can work on it. Objects created after
  `SET ROLE NONE` belong to you personally instead.
- **Researchers read data through a web API** at
  `https://data.reborn-project.eu/api/`, as role `analyst`. It can read everything `admin` creates. The API offers the
  schemas `raw` and `meta`; a new schema appears there after the server
  administrator adds it.
- **`raw.messages` and `meta.devices`** are written by the MQTT ingester
  (planned). Their columns are what it writes to.
- **Backups** run nightly.

## 6. Troubleshooting

| You see | Meaning |
|---|---|
| `Permission denied (publickey)` | your key isn't installed yet, or SSH uses a different key: add `-i ~/.ssh/id_ed25519` |
| `Too many authentication failures` | SSH offered other keys first and the server stopped after 3: add `-i ~/.ssh/id_ed25519 -o IdentitiesOnly=yes` |
| `This server only forwards to the database...` | `-N` is missing from the `ssh` command |
| `administratively prohibited: open failed` | the tunnel target isn't exactly `timescaledb_server:5432` |
| `connection refused` on `localhost:15432` | the tunnel isn't running |
| `password authentication failed` | wrong database login name or password |
| `REMOTE HOST IDENTIFICATION HAS CHANGED` | stop, and contact the server administrator |

**New computer or lost key:** create a new key (section 1) and send the `.pub`
file. The old key is removed.

**Leaving the project:** tell the server administrator, so your key and login
are removed.
