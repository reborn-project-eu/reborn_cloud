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

Run once, to put the already-running containers under this repo's control.

The checkout goes at **`/home/bluemke/docker`** — the directory the stacks
already occupy. Every bind-mount path therefore stays identical and Compose
derives the same project names (`traefik`, `nextcloud`, `timescaledb`) from the
same directory names. Nothing about the running configuration changes, so
adoption runs **no `docker compose` command at all**. It is purely a git
operation, and the containers are never touched.

### 1. Confirm the repo still matches the server

```bash
./scripts/collect-server-state.sh
```

Diff the report's `docker compose config --no-interpolate` and
`bind-mounted config file contents` sections against this repo. Both must match
before you continue — adoption assumes the repo already describes reality, and
does nothing to make it so.

Outstanding items are tracked in [known-issues.md](known-issues.md); resolve the
ones marked as drift first.

### 2. Adopt the directory

```bash
cd /home/bluemke/docker
git init -b main
git remote add origin git@github.com:<owner>/<repo>.git
git fetch origin
git reset --mixed origin/main
```

`git reset --mixed` moves `HEAD` and the index to `origin/main` and **leaves
every file on disk untouched**. Nothing is overwritten, nothing is deleted.

### 3. Read `git status` — this is the drift report

```bash
git status
```

Three categories, and each means something different:

- **`deleted:`** — files the repo has that the server does not: `README.md`,
  `Makefile`, `docs/`, `scripts/`, `.github/`. Expected. Materialise them:
  ```bash
  git checkout -- .
  ```
  This only writes files that are absent or that differ from the repo. If any
  stack file appears in this list, **stop** — step 1 was not actually clean.
- **`modified:`** — genuine drift. The server's version differs from the repo's.
  Decide which is correct and commit that, deliberately, as its own change.
- **untracked** — `.env` files and `letsencrypt/acme.json` should *not* appear
  here at all; `.gitignore` covers them. If they do, the ignore rules are wrong
  and must be fixed before anything is committed.

### 4. Verify nothing moved

No container should have been recreated, because nothing ran against Docker:

```bash
docker ps --format '{{.Names}} {{.ID}} {{.RunningFor}}'   # unchanged
make validate                                             # all stacks parse
make drift                                                # "no drift"
curl -sI https://cloud.reborn-project.eu | head -1        # 200 or 302
```

Container IDs and uptimes must be **identical** to the inventory from step 1.

Then tag the adopted state:

```bash
git tag adopted-$(date +%F) && git push --tags
```

Log in to Nextcloud as a real user before calling it done. A valid certificate
and a 200 do not prove the database is still attached.
