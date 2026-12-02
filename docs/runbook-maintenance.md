# Runbook: routine administration

What to do daily, weekly and monthly to keep the server healthy and up to date.
Event-driven tasks (adding a person, revoking a device, restoring) are in the
other runbooks, listed in [architecture.md](architecture.md), "Operations".

Nothing on this server alerts anyone ([known-issues.md](known-issues.md),
issue 7). These checks are the alerting: a failed backup or a full disk is
noticed only when someone looks.

All commands run on the server, in `/opt/reborn-cloud`, unless marked "from
your machine".

| When | What | Time |
|---|---|---|
| [Daily](#daily) | containers up, last night's backup, disk, websites | 2 min |
| [Weekly](#weekly) | Ubuntu updates, drift, Nextcloud warnings, who logged in | 15 min |
| [Monthly](#monthly) | backup verification, container updates, firewall, certificates, disk usage | 1–2 h |
| [Quarterly](#quarterly) | restore drill, access review, offline copies | 1 h |
| [Yearly](#yearly) | certificate and support end dates | 5 min |

## Daily

```bash
cd /opt/reborn-cloud
docker ps -a --format 'table {{.Names}}\t{{.Status}}'
make backup-status
systemctl is-failed reborn-backup.service
df -h / | tail -1
curl -s https://cloud.reborn-project.eu/status.php; echo
curl -s -o /dev/null -w 'auth %{http_code}\n' https://data.reborn-project.eu/auth/health
curl -s -o /dev/null -w 'api  %{http_code}\n' https://data.reborn-project.eu/api/
```

| Check | Good | If not |
|---|---|---|
| containers | all 10 `Up`, `timescaledb_server` `(healthy)`. An exited `hello-world` container is an old leftover (known issue 4): `docker rm` it. | `docker logs --tail 50 <name>`; a stopped one comes back with `make deploy` |
| `backup-status` | `newest archive: … (Nh old)`, then `ok` | `journalctl -u reborn-backup.service -n 50`, fix, then `make backup` |
| `is-failed` | `inactive`: last night's run succeeded | `failed`: same as above. `backup-status` alone tolerates one missed night (48 h). |
| disk | `Use%` below 80 % | [Disk and logs](#6-disk-and-logs) |
| `status.php` | `"maintenance":false` | a backup that crashed can leave it on: see below |
| `auth` | `200` | `docker logs --tail 50 gotrue` |
| `api` | `401` (up, and no token sent) | `502`/`504`: `docker logs --tail 50 postgrest` |

**Nextcloud stuck in maintenance mode:** first make sure no backup is running
(`systemctl is-active reborn-backup.service` must say `inactive`), then
`docker exec -u www-data nextcloud-app php occ maintenance:mode --off`.

**Once devices send data,** also look at the ingester. No output means no
problems; `storing … failed` lines mean the API or database is down, and
messages wait on the broker until it's back:

```bash
docker logs --since 24h mqtt-ingester 2>&1 | grep -v '^stored' | tail -5
```

## Weekly

### 1. Ubuntu updates

```bash
sudo apt update
apt list --upgradable
sudo apt upgrade
```

- **`borgbackup` stays behind** ("kept back"). It's held on purpose, so an
  upgrade can't move it to Borg 2, which can't read this repository
  ([runbook-backup.md](runbook-backup.md)). Check: `apt-mark showhold`.
- **"deferred due to phasing"**: Ubuntu rolls some updates out gradually. They
  arrive in a later week; nothing to do.
- **A question about a modified configuration file** (e.g. `sshd_config`,
  which was changed for key-only logins): keep the installed version, which is
  the default.
- **If the list includes Docker** (`docker-ce`, `containerd.io`, …): upgrading
  restarts Docker, and with it every container. Everything is down for about a
  minute. Do it outside working hours and not around 03:00 (backup), then run
  the checks under [After a reboot](#after-a-reboot).

Then check whether the updates need a reboot (usually a new kernel):

```bash
cat /var/run/reboot-required.pkgs 2>/dev/null || echo "no reboot needed"
```

If it lists packages, reboot within the next days: [Rebooting](#rebooting).

### 2. Drift

```bash
make drift
```

Must say `no drift`. Anything else means a file was edited on the server; see
[README.md](../README.md), "The one rule".

### 3. Nextcloud warnings and app updates

```bash
docker exec -u www-data nextcloud-app php occ setupchecks
docker exec -u www-data nextcloud-app php occ app:update --showonly
```

`setupchecks` shows the same warnings as Administration settings → Overview.
Apply app updates with `occ app:update --all`. Nextcloud itself is updated
monthly (below).

### 4. Who logged in

```bash
sudo fail2ban-client status sshd
docker logs --since 168h bastion 2>&1 | grep 'Accepted publickey'
docker logs --since 168h mosquitto 2>&1 | grep -c 'verify failed'
```

- **fail2ban:** it runs if this answers. Banned addresses are normal (bots).
- **Bastion:** every fingerprint should belong to a key you installed. Matching
  fingerprints to people: [runbook-bastion.md](runbook-bastion.md), "Who
  connected".
- **MQTT:** `verify failed` means a client presented a certificate the broker
  rejects: a revoked device still trying, or one from another CA. `0` is
  normal. Scanners without any certificate show up differently and are noise
  ([runbook-mosquitto.md](runbook-mosquitto.md), "Reading the logs").

## Monthly

Pick a quiet time: updating a container interrupts its service for a few
seconds to a minute.

### 1. Verify the backup

Start this first; it reads every chunk of the repository and can take hours.
Run it inside `tmux`, so a dropped SSH connection doesn't stop it, and start it
early enough to finish before the 03:00 backup, which needs the repository too:

```bash
tmux
cd /opt/reborn-cloud && make backup-check
```

Success is no output after `backup: borg check --verify-data …`, and
`echo $?` printing `0`. Any error: [runbook-backup.md](runbook-backup.md).
Leave `tmux` running with Ctrl+B, then D; get back with `tmux attach`.

In the **Hetzner console**, check the Storage Box: usage well below its quota,
snapshots present, and snapshot retention no longer than six months (see
"Retention and GDPR" in the backup runbook).

### 2. Update the containers

How each image gets updates depends on how its version is set:

| Container | Image | Updated by |
|---|---|---|
| `traefik` | `traefik:v3.6` | pulling: newest 3.6.x |
| `traefik-socket-proxy-1` | `tecnativa/docker-socket-proxy` (no tag, i.e. `latest`) | pulling |
| `nextcloud-db` | `postgres:15-alpine` | pulling: newest 15.x |
| `mosquitto` | `eclipse-mosquitto:2` | pulling: newest 2.x |
| `bastion`, `mqtt-ingester` | built here from a pinned base image | rebuilding |
| `gotrue`, `postgrest`, `timescaledb_server` | exact versions | changing the version in git |
| `nextcloud-app` | `nextcloud:latest` | its own procedure, [below](#3-update-nextcloud) |

**a) Pull, rebuild, apply:**

```bash
cd /opt/reborn-cloud
make drift
docker compose -f traefik/docker-compose.yml pull
docker compose -f mosquitto/docker-compose.yml pull --ignore-buildable
docker compose -f nextcloud/docker-compose.yml pull nextcloud-db
docker compose -f bastion/docker-compose.yml build --pull --no-cache
docker compose -f mosquitto/docker-compose.yml build --pull --no-cache ingester
make deploy
make status
docker image prune -f
```

- `pull` only downloads. `make deploy` then recreates exactly the containers
  whose image changed; the others aren't touched.
- **Never pull the whole `nextcloud` stack** here: that would also download a
  new `nextcloud:latest`, and the next `make deploy` would install it.
- `--ignore-buildable` skips the ingester, which is built here; without it,
  `pull` tries to download it from Docker Hub and prints an error (tested).
- The rebuilds bring OpenSSH fixes into the bastion and Debian security fixes
  into the ingester's Python image. `make deploy` alone rebuilds only when
  their files change.
- `docker image prune -f` removes the replaced images.

Then run the [daily checks](#daily) and `./scripts/mqtt-test.sh` from your
machine (see [runbook-mosquitto.md](runbook-mosquitto.md), "Verify").

**b) Look for new versions of the pinned images.** Their release pages:
GoTrue (`supabase/auth` on GitHub), PostgREST, TimescaleDB, Alpine (bastion
Dockerfile) and Python (ingester Dockerfile). To update one: change the version
in the compose file or Dockerfile, read the release notes for breaking changes,
`make validate`, commit, push, `make deploy`. Security releases right away,
others when convenient. For GoTrue and PostgREST, test a major version locally
first, as was done when the API was built.

**TimescaleDB:** change only the TimescaleDB part of the tag
(`2.28.3-pg17` → `2.x.y-pg17`). Changing `pg17` is a PostgreSQL major
upgrade, which needs a dump and restore, not a new tag. Run `make backup`
before the deploy, and afterwards update the extension. It must be the first
command of a fresh session, hence `-X` and a separate call:

```bash
docker exec timescaledb_server psql -X -U postgres -c 'ALTER EXTENSION timescaledb UPDATE'
docker exec timescaledb_server psql -U postgres -tAc "SELECT extversion FROM pg_extension WHERE extname = 'timescaledb'"
```

The second line must print the new version.

### 3. Update Nextcloud

`nextcloud:latest` is not pinned ([known-issues.md](known-issues.md),
issue 2), so a pull can jump several major versions. Nextcloud upgrades only
one major version at a time: the container refuses to start otherwise (it
says "It is only possible to upgrade one major version at a time"). It can't
be downgraded either. So compare first:

```bash
docker exec -u www-data nextcloud-app php occ status | grep versionstring
docker buildx imagetools inspect nextcloud:latest --format '{{range (index .Image "linux/amd64").Config.Env}}{{println .}}{{end}}' | grep NEXTCLOUD_VERSION
```

The first line is what runs; the second is what `latest` is now, read from
Docker Hub without downloading it (tested).

**Same major version, or one higher:** update.

```bash
make backup
docker compose -f nextcloud/docker-compose.yml pull nextcloud-app
make deploy
docker logs -f nextcloud-app
```

The log shows `Upgrading nextcloud from …`, possibly `The following apps have
been disabled:` (note them), and is done at Apache's `resuming normal
operations`. Stop following it with Ctrl+C, then:

```bash
docker exec -u www-data nextcloud-app php occ status
docker exec -u www-data nextcloud-app php occ app:update --all
docker exec -u www-data nextcloud-app php occ setupchecks
```

Run what `setupchecks` asks for (typically `occ db:add-missing-indices`), then
log in with a browser.

**Two or more major versions higher:** don't pull. Pin the next major version
in git (`image: nextcloud:<running major + 1>` in
[nextcloud/docker-compose.yml](../nextcloud/docker-compose.yml)), deploy, and
let it upgrade as above. Repeat one major at a time. Keep it pinned to a major
afterwards: that closes issue 2, and later major upgrades become a deliberate
one-line change.

> **Don't pull `nextcloud-app` without upgrading right away.** `make deploy`
> recreates a container whenever its tag points to a newer image, so a
> downloaded `latest` is installed by the next deploy, whoever runs it.

### 4. Firewall

```bash
sudo host/firewall/apply.sh --check
grep ENABLED /etc/ufw/ufw.conf
```

Expect `firewall: matches the repo` and `ENABLED=yes`. From your machine, the
open ports must be exactly 22, 80, 443, 2222, 8883:

```bash
nmap -Pn -p 1-10000 cloud.reborn-project.eu
```

Details and fixes: [runbook-firewall.md](runbook-firewall.md).

### 5. TLS certificates

```bash
for h in cloud.reborn-project.eu data.reborn-project.eu; do echo -n "$h: "; echo | openssl s_client -connect $h:443 -servername $h 2>/dev/null | openssl x509 -noout -enddate; done
```

Traefik renews Let's Encrypt certificates by itself about 30 days before they
expire. Fewer than 20 days left means renewal is failing:
`docker logs traefik 2>&1 | grep -i acme | tail`.

The MQTT certificates are the project's own, not Let's Encrypt: see
[Yearly](#yearly).

### 6. Disk and logs

```bash
df -h /
docker system df
for c in $(docker ps -aq); do echo "$(sudo du -h "$(docker inspect -f '{{.LogPath}}' $c)" | cut -f1) $(docker inspect -f '{{.Name}}' $c)"; done | sort -h
journalctl --disk-usage
sudo du -sh /opt/reborn-cloud/traefik/logs
docker exec timescaledb_server psql -U postgres -c "SELECT pg_size_pretty(pg_database_size('postgres'))"
```

- **Container logs:** the `api`, `bastion`, `mosquitto` and `timescaledb`
  stacks cap theirs at 30 MB. The `traefik` and `nextcloud` stacks have no cap
  (known issue 6, "Related, not fixed"). If one of their logs grows large,
  empty it with `sudo truncate -s 0 <path>`, where `<path>` comes from
  `docker inspect -f '{{.LogPath}}' <name>`.
- **`docker system df`:** a large "reclaimable" build cache comes from the
  monthly rebuilds: `docker builder prune -f`.
- **Database size:** note it and compare with last month. Growth is the
  telemetry; whether old raw data is deleted or compressed is an open decision.

### 7. Database background jobs

```bash
docker exec timescaledb_server psql -U postgres -c "SELECT j.job_id, j.proc_name, j.hypertable_name, s.last_run_status, s.total_failures FROM timescaledb_information.jobs j JOIN timescaledb_information.job_stats s USING (job_id) WHERE j.proc_name <> 'policy_telemetry' AND s.last_run_status = 'Failed'"
```

Expect no rows. A failed compression or retention policy is usually the
partner's (they create them); tell them. `policy_telemetry` is excluded because
it always fails: it reports to Timescale over the internet, which the database
can't reach.

### 8. Automatic security updates

```bash
cat /etc/apt/apt.conf.d/20auto-upgrades
sudo tail -5 /var/log/unattended-upgrades/unattended-upgrades.log
```

Both lines in the first file set to `"1"` means Ubuntu installs security
updates daily by itself; the log shows the last runs. The weekly round covers
everything else. Neither reboots on its own.

## Quarterly

- **Restore drill**, as in [runbook-backup.md](runbook-backup.md), "Ongoing",
  and record it in the drill log there.
- **Access review:** remove whoever no longer needs access
  ([runbook-bastion.md](runbook-bastion.md), [runbook-api.md](runbook-api.md)):
  ```bash
  ls bastion/keys/
  docker exec timescaledb_server psql -U postgres -c '\du'
  scripts/api-admin.sh list
  docker exec -u www-data nextcloud-app php occ user:list
  ```
- **Offline copies:** the CA folder (`mosquitto/certs/` on your machine, see
  [runbook-mosquitto.md](runbook-mosquitto.md), "The PKI") and the Borg
  passphrase and key in the password manager. A second person must be able to
  retrieve the passphrase.

## Yearly

- **MQTT certificates:** the broker's and the ingester's expire in February
  2029, the CA and the revocation list in 2036. Re-issue three months ahead.
  Check on the server:
  ```bash
  openssl x509 -noout -enddate -in mosquitto/certs/cert.pem
  openssl crl -noout -nextupdate -in mosquitto/config/crl.pem
  ```
- **Ubuntu 24.04** gets standard security updates until April 2029. Plan the
  move to the next LTS release well before.

## Rebooting

Not while a backup runs:

```bash
systemctl is-active reborn-backup.service     # must say "inactive"
sudo reboot
```

A dedicated server takes a few minutes to come back. If it isn't reachable
after 10 minutes, use the Hetzner Robot console or rescue system
([runbook-firewall.md](runbook-firewall.md), "If you lock yourself out").

### After a reboot

```bash
cd /opt/reborn-cloud
make status
grep ENABLED /etc/ufw/ufw.conf
sudo host/firewall/apply.sh --check
systemctl list-timers reborn-backup.timer
```

All containers start by themselves, except one stopped on purpose with
`docker stop` (`restart: unless-stopped`). Then run the [daily
checks](#daily).
