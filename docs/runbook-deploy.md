# Runbook: deploy

## Routine change

1. Edit the compose file or config in this repo, on your machine.
2. `make validate` — catches YAML and schema errors before they reach the server.
3. Commit, push, open a PR if someone else should see it.
4. On the server, in the checkout:
   ```bash
   make drift    # must report "no drift" before you pull
   make deploy
   make status
   ```
5. Tag the result once it is confirmed healthy:
   ```bash
   git tag deployed-$(date +%F) && git push --tags
   ```

`make drift` first is not ceremony. If someone edited a file on the server,
`git pull --ff-only` will either fail or silently bury their change; you want to
know which before you start.

## First-time adoption (cutover)

Run once, to put the already-running containers under this repo's control
without disrupting them. Nextcloud is live — every step before the last is
read-only.

### 1. Capture what is actually running

```bash
./scripts/collect-server-state.sh
```

Read the report. The value you need from it is each stack's
`com.docker.compose.project` and `working_dir` labels. Do not guess these.

### 2. Reconcile the repo against reality

Diff the report's `docker compose config --no-interpolate` sections against this
repo. Every difference is either a stale repo file (update the repo) or drift on
the server (record it in [known-issues.md](known-issues.md)).

**Do not fix drift during the cutover.** If adoption then fails you will not be
able to tell a bad adoption from a config change.

### 3. Choose the cutover shape

This is the decision the whole procedure turns on, and it depends on where the
stacks currently live on disk.

Compose identifies containers by **project name**, which it derives from the
directory name unless the compose file sets `name:`. It treats a container as
needing recreation when the resolved config changes — and **bind-mount source
paths are part of that config**.

Traefik bind-mounts `./config`, `./letsencrypt` and `./logs`. So:

- **Named volumes** (`nextcloud`, `db`, `timescaledb_data`) are project-scoped
  names. They survive a path change untouched.
- **Traefik's bind mounts** are absolute paths. Moving the stack to a new
  directory changes them, and Traefik **will be recreated**.

**Preferred: adopt in place.** Make the existing directories the git checkout so
no path changes at all, and every container is genuinely untouched:

```bash
# in a scratch dir on the server
git clone <repo-url> /tmp/adopt
# verify /tmp/adopt matches the live dirs, then move the git metadata in
mv /tmp/adopt/.git /path/to/live/checkout/
cd /path/to/live/checkout && git status   # should show only expected differences
```

This only works if the live layout can be made to match the repo's
`docker/<stack>/` layout. The report from step 1 tells you whether it can.

**Fallback: clone to a new path.** Accept that Traefik gets recreated, and
before starting anything, copy its state across — an empty `letsencrypt/` makes
Traefik re-request every certificate and Let's Encrypt rate-limits duplicate
certificates to 5 per week:

```bash
cp -a /old/path/letsencrypt/acme.json /new/path/docker/traefik/letsencrypt/
cp -a /old/path/config/.            /new/path/docker/traefik/config/
chmod 600 /new/path/docker/traefik/letsencrypt/acme.json
```

Either way, pin the project name in each compose file to the value from step 1
so Compose adopts the running containers instead of creating a second set
alongside them:

```yaml
name: nextcloud    # must equal com.docker.compose.project from the report
```

### 4. Copy the secrets across

Server to server — the `.env` files must not transit your workstation.

```bash
cp /old/path/<stack>/.env /new/path/docker/<stack>/.env
```

### 5. Prove it is a no-op before it runs

```bash
(cd /old/path/<stack> && docker compose config) > /tmp/old.yml
(cd /new/path/docker/<stack> && docker compose config) > /tmp/new.yml
diff /tmp/old.yml /tmp/new.yml
```

Empty diff, or a diff you have explained line by line, or **stop**. Both files
contain resolved secrets: `shred -u` them afterwards.

### 6. Reconcile

```bash
docker ps --format '{{.Names}} {{.ID}} {{.RunningFor}}' > /tmp/before.txt
make deploy
docker ps --format '{{.Names}} {{.ID}} {{.RunningFor}}' > /tmp/after.txt
diff /tmp/before.txt /tmp/after.txt
```

Expected: **no difference** — same container IDs, same uptime. If you took the
fallback path, Traefik alone will differ; nothing else may.

### 7. Verify and tag

```bash
curl -sI https://cloud.reborn-project.eu | head -1     # 200 or 302
curl -sI https://cloud.reborn-project.eu 2>&1 | grep -i strict-transport   # HSTS present
docker volume ls                                       # unchanged from step 1
git tag adopted-$(date +%F) && git push --tags
```

Log in to Nextcloud as a real user before you call it done. A valid certificate
and a 200 do not prove the database is still attached.
