# Runbook: backup and restore

Nightly encrypted backup to a Hetzner Storage Box (BX31, FSN1) using BorgBackup.

Restoring this repository does **not** restore the service — `*/.env` and
`traefik/letsencrypt/acme.json` are not in git. This backup is what covers them,
along with the Nextcloud data and both databases.

## What is in an archive

| Source | How |
|---|---|
| `nextcloud-db` | `pg_dump --format=custom` plus `pg_dumpall --globals-only` |
| `timescaledb_server` | same |
| Nextcloud volume | files from `/var/lib/docker/volumes/nextcloud_nextcloud/_data` |
| `/opt/reborn-cloud/*/.env` | files |
| `traefik/letsencrypt/acme.json` | file |
| `manifest.txt` | generated per run: git revision, image digests, Nextcloud version |

Databases are dumped, never copied as files: a live PostgreSQL data directory
copied file-by-file is not crash-consistent.

Excluded — regenerable, see [backup/borg-exclude.txt](../backup/borg-exclude.txt):
previews (`occ preview:generate-all` rebuilds them), per-user caches, and
partial chunked uploads. The trash bin is kept; it is user data.

Nextcloud is in **maintenance mode** for the dump and the file read, so the file
tree and the database describe the same instant. Downtime equals the archive
duration — short once the first archive exists, because Borg then reads only
what changed.

## Deviations from Nextcloud's official backup documentation

All five components Nextcloud requires (config, custom apps, data, theme,
database) are covered, because the whole `/var/www/html` volume is archived
rather than cherry-picked. Three deliberate differences:

1. **`--format=custom`, not plain SQL.** Nextcloud's documented restore command
   `psql -f nextcloud-sqlbkp.bak` **will not work** on these dumps. Use
   `pg_restore`. Custom format buys compression and selective restore.
2. **Previews, caches and partial uploads excluded** where the docs say "the
   data folder" unqualified.
3. **Image version pinning added.** The docs do not discuss it; it matters here
   because `nextcloud:latest` is unpinned. Restoring into whatever `latest`
   resolves to today can put an old database under a newer Nextcloud, which
   refuses to skip majors and cannot be downgraded. Hence `manifest.txt`.

Do **not** run `occ maintenance:data-fingerprint` as a routine restore step.
Nextcloud warns it "can cause conflict dialogues and difficulties deleting files
on the client" and is "only recommended to prevent dataloss if the backup was
outdated".

---

## Install (once)

### 1. Generate the backup's SSH key first

The Storage Box creation dialog asks for a public key, so the key has to exist
before you order the box. Generate a **new, dedicated** key on the server — not
your personal key:

```bash
sudo ssh-keygen -t ed25519 -N '' -f /root/.ssh/id_borg -C 'reborn-cloud borg'
sudo cat /root/.ssh/id_borg.pub    # paste this into Hetzner in step 2
```

Why dedicated and not your personal key:

- **No passphrase, because the run is unattended** (systemd, 03:00, nobody at
  the keyboard). Your personal key is passphrase-protected in an agent and
  cannot be used this way without weakening it.
- **Owned by root**, because the backup runs as root. Your personal key lives in
  your home directory; using it would re-couple the backup to your account —
  the coupling the `/opt` relocation removed.
- **Revocable in isolation.** Compromise or decommission the server and you
  delete one key from the Storage Box, affecting nothing else you own.

Give Hetzner the **public** half only (`id_borg.pub`), never the private key.
`ssh-keygen`'s default output is OpenSSH format, which is what Hetzner needs.

### 2. Storage Box

Order a BX31 in **FSN1** — a different country and datacentre from the HEL1
server, so a site incident cannot take out both.

- Use the **main account**, not a sub-account. Hetzner sub-accounts are jailed
  (their `/home` is a separate chrooted location, so a repo created under one is
  invisible to the main account), and their SSH keys can't be dropped in over
  SFTP. On a box dedicated to this one backup a sub-account also buys no
  isolation. The main account's home is `/home`, so the repo lands at
  `/home/reborn-cloud` — see `BORG_REPO` below.
- Paste **`id_borg.pub`** from step 1 into the main account's **SSH-keys** panel,
  in **OpenSSH format**; Hetzner rejects RFC4716. A later password prompt means
  the key isn't installed for the account you're connecting as — keys are
  per-account.
- Enable **SSH support** — that is what opens port 23. Port 22 is always on but
  offers only SCP/SFTP and will not serve Borg.
- Disable Samba/CIFS, WebDAV, FTP and HTTPS. None are needed.
- Enable **automatic snapshots**. Do this before the first archive.

**What snapshots do and do not protect against.** Borg's own append-only
protection needs `command="borg serve --append-only"` in the remote's
`authorized_keys`, and Hetzner gives no way to set a forced command. Client-side
`borg config append_only 1` can be switched off by the very host it would defend
against. Snapshots are the fallback, and they are worth enabling — but be precise
about their limits, because Hetzner's own
[snapshot documentation](https://docs.hetzner.com/storage/storage-box/snapshots)
is blunt: **"Snapshots are NOT full backups."**

- **They defend against the likely threat.** Snapshots live under `/.zfs`, which
  is read-only over SSH and managed only via the Hetzner Console/API. The Borg
  SSH key operates on repository files and cannot reach `/.zfs`. So ransomware
  or a fat-fingered `borg delete` using the *server's* credential cannot destroy
  the snapshots. This is the most probable way an offsite backup gets wiped, and
  it is covered.
- **They are not a second copy.** Snapshots sit on the *same* Storage Box and
  consume its quota. A box failure, an accidental box deletion, or a compromise
  of the Hetzner **account** (not just the server) takes the archives and every
  snapshot together. This is a single failure domain — accepted deliberately,
  recorded in [known-issues.md](known-issues.md) issue 8.
- **They are not immutable.** There is no retention lock; anyone with Console/API
  access can delete them.

So: enable automatic snapshots before the first archive — they close the
server-credential hole for free — but do not mistake them for the offsite second
copy the design still lacks.

**External Reachability** — turn it off, then test from the server:

```bash
ssh -p 23 uXXXXXX@uXXXXXX.your-storagebox.de
```

Hetzner's documentation does not say whether "internal" spans locations, so
test rather than assume. Connects → leave it off, and you have both geographic
isolation and no internet exposure. Fails → turn it back on and keep FSN1;
key-only auth on a Hetzner-managed endpoint is acceptable, and site isolation is
the property that is hard to change later.

> With External Reachability off, the backup is unreachable from a laptop. In a
> disaster you will need another Hetzner host, or must flip the setting from the
> Hetzner console first. Do not discover this during the disaster.

### 3. Server prerequisites

```bash
sudo apt-get install borgbackup
borg --version
```

Must be **1.x**. Hetzner serves borg-1.1/1.2/1.4 and Borg 2.x repositories are
not compatible with 1.x. Set `BORG_REMOTE_PATH` to match the major line, and
hold the package so an unattended upgrade cannot cross it:

```bash
sudo apt-mark hold borgbackup
```

Pre-seed the Storage Box host key so SSH never prompts mid-run. This needs the
box to exist (step 2), so it comes here, not with the key generation in step 1:

```bash
sudo ssh-keyscan -p 23 uXXXXXX.your-storagebox.de | sudo tee -a /root/.ssh/known_hosts
```

### 4. Put the passphrase somewhere else — before initialising anything

This is the circular dependency that kills backup projects: the passphrase and
key live on the machine the backup exists to replace.

Before initialising:

- Generate a strong passphrase and store it in the institutional password
  manager, **not** only on this server.
- Verify a **second person** can retrieve the passphrase.

`borg key export` comes *after* init (it reads the repo), so it is step 6. A
repository you cannot decrypt is not a backup.

> **Every manual borg command needs `--remote-path=borg-1.4`.** Hetzner has no
> plain `borg` binary, only `borg-1.1/1.2/1.4`. Omit the flag and you get
> `exec request failed on channel 0 … Is borg working on the server?` — SSH
> connected, but the remote could not launch borg. `backup.sh` adds the flag
> automatically via its `borg()` wrapper; hand-typed commands must include it.

### 5. Configure and initialise

Fill in `/etc/reborn-backup.env` first, then init against that same repo URL so
there is one source of truth. `borg init` reads `BORG_REPO`, `BORG_PASSPHRASE`
and `BORG_RSH` from the environment, so no repo argument is needed:

```bash
sudo install -o root -g root -m 600 /dev/null /etc/reborn-backup.env
sudo editor /etc/reborn-backup.env      # set BORG_REPO etc; see backup/backup.env-example
sudo bash -c 'set -a; . /etc/reborn-backup.env; set +a; \
  borg init --encryption=repokey --remote-path="$BORG_REMOTE_PATH"'
```

Source the file — do **not** try `env $(grep … | xargs)`. `BORG_RSH`'s value
contains spaces, which `xargs` word-splits and `env` then chokes on; borg never
runs and no repository is created. Sourcing is also exactly how `backup.sh` reads
the config, so if `borg init` works this way, the nightly run will too. If it
fails to source, the culprit is almost always an unquoted value — see the quoting
note in [backup.env-example](../backup/backup.env-example).

`BORG_REPO` looks like
`ssh://u123456@u123456.your-storagebox.de:23/./reborn-cloud` — see the annotated
example in [backup/backup.env-example](../backup/backup.env-example). The part
that bites: the path after `/./` is **relative to the login home** (`/home` for
the main account), so `/./reborn-cloud` resolves to `/home/reborn-cloud`. A
leading `//` would mean an absolute filesystem path instead. Two failure modes
seen in practice:

- **`Invalid location format: ""`** — `BORG_REPO` is empty. The env line is
  blank or malformed, or it was sourced without `set -a` so borg never received
  it. Check with `sudo bash -c '. /etc/reborn-backup.env; echo "[$BORG_REPO]"'`.
- **`There is already something at /home`** — the path resolved to the home root
  instead of the subdirectory. borg only initialises an empty or not-yet-existing
  directory; point it at `/./reborn-cloud`, and make sure that directory does not
  already contain Hetzner's auto-created `.hsh_history` (delete it via sftp first,
  or let borg create the directory fresh).

### 6. Export the repository key — after init

`borg key export` reads the repo, so it runs now, not before init. It also needs
`--remote-path` like every manual borg call:

```bash
sudo bash -c 'set -a; . /etc/reborn-backup.env; set +a; \
  borg key export --remote-path="$BORG_REMOTE_PATH" :: /root/reborn-cloud.borgkey'
```

Move `/root/reborn-cloud.borgkey` to the password manager / offline store — with
the passphrase it decrypts everything — then `sudo shred -u` it from the server.

### 7. Seed run

The first archive uploads everything and will take a while. Run it **manually
and outside maintenance mode** — that archive is not a restore target, it just
seeds deduplication so the nightly runs are short. Note the sourced env and
`--remote-path`, without which this fails the same way `key export` did:

```bash
sudo bash -c 'set -a; . /etc/reborn-backup.env; set +a; \
  borg create --stats --compression zstd,3 --remote-path="$BORG_REMOTE_PATH" \
    --exclude-from /opt/reborn-cloud/backup/borg-exclude.txt \
    "::seed-{now}" /var/lib/docker/volumes/nextcloud_nextcloud/_data'
```

### 8. Install the job

```bash
cd /opt/reborn-cloud
sudo install -o root -g root -m 755 scripts/backup.sh /usr/local/sbin/reborn-backup
sudo install -o root -g root -m 644 backup/reborn-backup.service backup/reborn-backup.timer /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now reborn-backup.timer
```

Like `logrotate.conf`, these are **copies**. After editing them in the repo,
re-run the `install` commands — `make deploy` does not.

---

## Daily operation

| Command | Purpose |
|---|---|
| `make backup-status` | Fails if the newest archive is older than 48h |
| `make backup-list` | List archives |
| `make backup` | Run now |
| `make backup-check` | `borg check --verify-data`, slow |
| `systemctl list-timers reborn-backup.timer` | When it last ran and next runs |
| `journalctl -u reborn-backup.service -n 50` | Last run's output |

**There is no alerting.** A backup that stops running looks exactly like one
that is working. `make backup-status` is the manual substitute and someone has
to choose to run it — monthly at minimum. See "Closing the alerting gap".

---

## Restore procedures

Borg stores paths **without the leading slash**. `/opt/reborn-cloud/traefik/.env`
is `opt/reborn-cloud/traefik/.env` inside an archive. Extraction is always
relative to the current directory, so `cd` somewhere safe first — never extract
straight over a live tree.

Set the environment once per shell. The `set -a` matters: it **exports**
`BORG_REPO`, `BORG_PASSPHRASE` and `BORG_REMOTE_PATH`, so every bare `borg`
command below inherits them — including the remote path Hetzner requires. Skip it
(or open a fresh shell) and the commands fail with `exec request failed on
channel 0 … Is borg working on the server?`.

```bash
sudo -i
set -a; . /etc/reborn-backup.env; set +a
borg list          # if this works, the rest of the section will too
```

### 1. A user deleted a file — the common case

No downtime, nothing stopped.

```bash
mkdir -p /mnt/borg && borg mount ::ARCHIVE /mnt/borg
ls /mnt/borg/var/lib/docker/volumes/nextcloud_nextcloud/_data/data/<user>/files/
cp /mnt/borg/.../thefile /var/lib/docker/volumes/nextcloud_nextcloud/_data/data/<user>/files/
borg umount /mnt/borg
```

Fix ownership afterwards (`chown www-data:www-data`) and run
`occ files:scan --path=<user>/files` so Nextcloud notices.

### 2. Nextcloud database only

```bash
cd /opt/reborn-cloud
docker compose -f nextcloud/docker-compose.yml stop nextcloud-app
cd /tmp && borg extract ::ARCHIVE var/backups/reborn/nextcloud-db.dump
docker exec -i nextcloud-db sh -c 'dropdb -U "$POSTGRES_USER" "$POSTGRES_DB" && createdb -U "$POSTGRES_USER" -O "$POSTGRES_USER" "$POSTGRES_DB"'
docker exec -i nextcloud-db sh -c 'pg_restore -U "$POSTGRES_USER" -d "$POSTGRES_DB"' < /tmp/var/backups/reborn/nextcloud-db.dump
docker compose -f nextcloud/docker-compose.yml start nextcloud-app
```

Dropping first is required — Nextcloud's docs: "you need to make sure to delete
all existing database tables."

`POSTGRES_PASSWORD` only initialises a role on an *empty* data directory. The
restored role keeps whatever password it had when dumped; if that differs from
the current `.env`, restore the matching `.env` from the same archive too.

### 3. Full Nextcloud — files and database together

Nextcloud is explicit: "You must restore the database, data directory, and
configuration files. You cannot complete restoration without all three." Use
**one archive** for all of it.

```bash
borg extract --stdout ::ARCHIVE var/backups/reborn/manifest.txt   # read the version first
```

Pin `nextcloud/docker-compose.yml` to the image in the manifest before starting.
Restoring into a newer major version is not recoverable — Nextcloud does not
downgrade.

```bash
cd /opt/reborn-cloud
docker compose -f nextcloud/docker-compose.yml down
cd /tmp && borg extract ::ARCHIVE var/lib/docker/volumes/nextcloud_nextcloud
rsync -aAX --delete /tmp/var/lib/docker/volumes/nextcloud_nextcloud/_data/ \
                    /var/lib/docker/volumes/nextcloud_nextcloud/_data/
# then the database as in procedure 2, then:
docker compose -f nextcloud/docker-compose.yml up -d
```

Only if the restored backup is **older than what clients hold**, and accepting
the client-side conflicts Nextcloud warns about:

```bash
docker exec -u www-data nextcloud-app php occ maintenance:data-fingerprint
```

### 4. TimescaleDB

Restore into a **fresh volume**. On first start it builds itself from the
migrations (roles, schemas, empty tables); the restore then replaces all of
that with the dumped state.

```bash
cd /tmp && borg extract ::ARCHIVE var/backups/reborn/timescaledb.dump var/backups/reborn/timescaledb-globals.sql
cd /opt/reborn-cloud
docker compose -f api/docker-compose.yml stop
docker compose -f timescaledb/docker-compose.yml down
docker volume rm timescaledb_timescaledb_data
docker compose -f timescaledb/docker-compose.yml up -d     # wait for "healthy"
B=/tmp/var/backups/reborn
docker exec -i timescaledb_server psql -X -q -U postgres < $B/timescaledb-globals.sql
docker exec -i timescaledb_server psql -U postgres -c 'SELECT timescaledb_pre_restore();'
docker exec -i timescaledb_server pg_restore -U postgres -d postgres --clean --if-exists < $B/timescaledb.dump
docker exec -i timescaledb_server psql -U postgres -c 'SELECT timescaledb_post_restore();'
make db-migrate      # applies migrations newer than the backup, if any
docker compose -f api/docker-compose.yml start
```

- **API stopped during the restore:** GoTrue's users and sessions live in this
  database (schema `auth`) and are restored with it. A running GoTrue would
  create its own tables on the fresh volume while the restore replaces them.
  Tested: users restored, and an existing user's login works afterwards.

- **Globals first:** they bring back the personal admin logins, which no
  migration creates. `role "…" already exists` errors for the migration-made
  roles are expected and harmless. Their passwords are set to the dumped
  values, which match the `.env` from the same archive.
- **`--clean --if-exists` is not optional.** Without it, `pg_restore` finds the
  migration-built tables already present, skips them, and the hypertable comes
  back **empty** while small tables restore fine (tested: 0 of 2000 rows,
  `meta.devices` complete). It looks like a partial success.
- `pre_restore`/`post_restore` bracket the restore so TimescaleDB's catalog
  and background jobs are handled correctly.

Every TimescaleDB dump, including the nightly one, prints this. It's
**expected and harmless**:

```
pg_dump: warning: there are circular foreign-key constraints on this table:
pg_dump: detail: continuous_agg
```

It's about TimescaleDB's own catalog (`_timescaledb_catalog.continuous_agg`
has a foreign key to itself), not our tables, and the hint only concerns
`--data-only` dumps. The backup takes a full dump; a dump that printed this
warning was restored with the procedure above and checked: all rows present,
identical checksum.

Check the result: row counts per table against what you expect, and
`SELECT proc_name, last_run_status FROM timescaledb_information.jobs JOIN
timescaledb_information.job_stats USING (job_id);` shows the jobs running
again.

### Storage Box snapshot rollback — last resort, read first

If the Borg repository itself is damaged (not the server), a Storage Box
snapshot can roll the box back to an earlier state via the Hetzner Console.
**This is destructive in a way that is easy to miss:** restoring a snapshot
deletes everything created after it, *including every newer archive and newer
snapshot*. You trade all backups since that point for the one you are
recovering. Prefer restoring individual files/archives with `borg` over rolling
back the box, and only roll back if the repository is genuinely unusable.

### 5. Whole server gone

The only procedure that proves repo plus backup are together sufficient.

1. Provision a host, install Docker and borgbackup (1.x).
2. If External Reachability is off, the Storage Box is unreachable from outside
   Hetzner — use a Hetzner host, or enable it from the console.
3. Retrieve the passphrase from the password manager. Without it, stop: nothing
   below is possible.
4. `docker network create web`
5. Clone the repo to `/opt/reborn-cloud`, then apply the ownership and git
   settings from [runbook-relocate.md](runbook-relocate.md).
6. Extract `*/.env` and `traefik/letsencrypt/acme.json` from the newest archive.
   `chmod 600` the acme file or Traefik refuses it.
7. Restore the Nextcloud volume and both databases (procedures 3 and 4).
8. `make deploy`, then verify as below.

---

## Verification

**At install** — each must be *observed*, not merely run:

- `borg info` reports the repository; `borg list` shows the archive
- A restored file is byte-identical to the original: compare `sha256sum`
- `pg_restore --list` on the dump parses and lists expected tables
- **Kill the script mid-run and confirm `occ maintenance:mode` reports off.**
  If the trap does not hold, nothing else here matters
- A second run is markedly faster — deduplication is working
- `make backup-status` passes; then confirm it **fails** against a stale
  repository. A check that cannot fail is not a check
- Snapshots visible in the Hetzner console
- `occ files:external:list --all` confirms no external or S3 primary storage
  outside the data directory. If there is, this backup is incomplete
- The passphrase is retrievable by a second person

**Ongoing:**

- **Monthly** — `make backup-check` and confirm the newest archive is recent.
  With no alerting this is the only thing between a broken backup and finding
  out at restore time.
- **Quarterly — restore drill.** Restore the newest archive into a throwaway
  location, bring up a scratch Postgres, restore the dump, log in. Record the
  date below. An untested backup is a hypothesis.

### Restore drill log

| Date | By | Result |
|---|---|---|
| _(none yet)_ | | |

---

## Retention and GDPR

14 daily, 8 weekly, 6 monthly — roughly six months, then archives expire.

Archives contain Nextcloud user files and client IP addresses, which are
personal data. Six months is the stated maximum. Erasure requests are satisfied
by expiry rather than by editing archives: Borg archives are immutable by
design, and rewriting them to remove one user's data would invalidate the
deduplication every other archive depends on. Document this position if asked.

**Snapshots extend the real retention window — reconcile the two.** `borg prune`
plus `borg compact` free chunks in the repository, but a Storage Box snapshot
that predates the prune still *references* those chunks, so the data physically
remains on the box until the snapshot itself expires. Two consequences:

- **Space.** Actual box usage exceeds what `borg info` reports, by the amount of
  "pruned" data still pinned by snapshots. Harmless on a 10 TB box with modest
  data, but do not be surprised by the gap.
- **GDPR.** Data you consider erased at six months is not gone from the box until
  the snapshots covering it have also rotated out. Set the Storage Box snapshot
  retention **no longer than the six-month Borg window**, or the stated maximum
  is fiction. This is the one place the snapshot schedule and the Borg retention
  policy must be checked against each other.

## Closing the alerting gap

Deferred deliberately; the risk is accepted. When a mail account exists, the
cheapest fix is msmtp plus a templated systemd notifier:

```ini
# /etc/systemd/system/reborn-backup.service.d/override.conf
[Unit]
OnFailure=notify-email@%N.service
```

Two things to get right:

- **`OnFailure=` is not a dead-man's switch.** It fires only when the unit runs
  and fails. A timer that was never enabled, or a machine that was off, produces
  silence — the exact failure this is meant to catch. The fix is a **second
  daily timer** running `reborn-backup --status` with the same `OnFailure=`
  drop-in: it fails when the newest archive is older than 48h for *any* reason,
  including the backup never having run.
- **The journal gets emailed.** `backup.sh` is written for this — no `set -x`,
  and credentials come from each container's environment rather than a command
  line. Keep it that way.

Use system units under `/etc/systemd/system/` and `journalctl -u` (not
`--user`): this backup runs as root. `/etc/msmtprc` holds SMTP credentials and
must be `root:root 0600`.
