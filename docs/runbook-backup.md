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

### 1. Storage Box

Order a BX31 in **FSN1** — a different country and datacentre from the HEL1
server, so a site incident cannot take out both.

- Create a **sub-account** limited to `/home/backups/reborn-cloud`.
- Upload the server's public key in **OpenSSH format**; Hetzner rejects RFC4716.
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
ssh -p 23 uXXXXXX-subN@uXXXXXX.your-storagebox.de
```

Hetzner's documentation does not say whether "internal" spans locations, so
test rather than assume. Connects → leave it off, and you have both geographic
isolation and no internet exposure. Fails → turn it back on and keep FSN1;
key-only auth on a Hetzner-managed endpoint is acceptable, and site isolation is
the property that is hard to change later.

> With External Reachability off, the backup is unreachable from a laptop. In a
> disaster you will need another Hetzner host, or must flip the setting from the
> Hetzner console first. Do not discover this during the disaster.

### 2. Server prerequisites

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

Dedicated key, no passphrase — the run is unattended — and pre-seed the host key
so SSH never prompts mid-run:

```bash
sudo ssh-keygen -t ed25519 -N '' -f /root/.ssh/id_borg -C 'reborn-cloud borg'
sudo ssh-keyscan -p 23 uXXXXXX.your-storagebox.de | sudo tee -a /root/.ssh/known_hosts
```

### 3. Put the passphrase somewhere else — before initialising anything

This is the circular dependency that kills backup projects: the passphrase and
key live on the machine the backup exists to replace.

- Generate a strong passphrase and store it in the institutional password
  manager, **not** only on this server.
- After `borg init`, run `borg key export` and store that output separately.
- Verify a **second person** can retrieve the passphrase.

A repository you cannot decrypt is not a backup.

### 4. Configure and initialise

```bash
sudo install -o root -g root -m 600 /dev/null /etc/reborn-backup.env
sudo editor /etc/reborn-backup.env      # see backup/backup.env-example
sudo borg init --encryption=repokey --remote-path=borg-1.4 <repo>
```

### 5. Seed run

The first archive uploads everything and will take a while. Run it **manually
and outside maintenance mode** — that archive is not a restore target, it just
seeds deduplication so the nightly runs are short:

```bash
sudo borg create --stats --compression zstd,3 \
  --exclude-from /opt/reborn-cloud/backup/borg-exclude.txt \
  '::seed-{now}' /var/lib/docker/volumes/nextcloud_nextcloud/_data
```

### 6. Install the job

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

Set the environment once per shell:

```bash
sudo -i
set -a; . /etc/reborn-backup.env; set +a
borg list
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

The extension needs bracketing, or the restore silently produces a broken
database:

```bash
docker exec -i timescaledb_server psql -U postgres -c 'SELECT timescaledb_pre_restore();'
docker exec -i timescaledb_server pg_restore -U postgres -d postgres < timescaledb.dump
docker exec -i timescaledb_server psql -U postgres -c 'SELECT timescaledb_post_restore();'
```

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
