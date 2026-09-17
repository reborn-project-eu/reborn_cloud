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
5. Once it is confirmed healthy, tag what is running. On the server:
   ```bash
   git log -1 --oneline   # the commit to tag
   make drift             # "no drift": the checkout is exactly that commit
   ```
   Then **on your machine**, because the server only pulls and should not hold
   write access to the repo:
   ```bash
   git fetch
   git tag -a deployed-YYYY-MM-DD <commit> -m "<what this deploy changed>"
   git push origin deployed-YYYY-MM-DD
   ```
   - Tag the hash from the server, not your local `HEAD`, which may be ahead.
   - Push the one tag, not `--tags`, which pushes every local tag.
   - A second deploy on the same day gets a suffix: `deployed-YYYY-MM-DD-2`.

To see what the server runs:

```bash
git -C /opt/reborn-cloud describe --tags --match 'deployed-*' --match 'adopted-*'
```

A bare tag name means the server is exactly on it. Output ending in
`-<n>-g<hash>` means the server runs commit `<hash>`, `n` untagged commits past
that tag. The server receives new tags
on its next `git pull`. A tag pins the repo version only — not floating image
tags or `.env` values.

`make drift` first is not ceremony. If someone edited a file on the server,
`git pull --ff-only` will either fail or silently bury their change; you want to
know which before you start.

## First-time adoption (cutover)

Run once, to put the already-running containers under this repo's control.

The checkout goes at **`/opt/reborn-cloud`** — the directory the stacks
occupy. Every bind-mount path therefore stays identical and Compose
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
cd /opt/reborn-cloud
git init -b main
git remote add origin git@github.com:<owner>/<repo>.git
git fetch origin
git reset --mixed origin/main
git branch --set-upstream-to=origin/main main
```

`git reset --mixed` moves `HEAD` and the index to `origin/main` and **leaves
every file on disk untouched**. Nothing is overwritten, nothing is deleted.

The `--set-upstream-to` line is not optional. `git reset` does not write
`branch.main.remote` or `branch.main.merge`, so without it `git pull` has no
upstream to resolve and `make deploy` fails at its first command with
*"There is no tracking information for the current branch"*. The adoption is
otherwise fine when this happens — it is missing config, not a bad checkout.

### 3. Read `git status` — this is the drift report

Order matters here, and getting it wrong destroys evidence.

**First materialise `.gitignore`.** It does not exist on the server yet, so
until it does, every `.env` and `letsencrypt/acme.json` shows up as untracked
and buries the real signal:

```bash
git checkout -- .gitignore
git status --short
```

**Then materialise only the files git reports as deleted** — the repo-only
tooling (`README.md`, `Makefile`, `docs/`, `scripts/`, `.github/`) that the
server has never had:

```bash
git ls-files --deleted -z | xargs -0 --no-run-if-empty git checkout --
```

> Do **not** use `git checkout -- .` here. It restores every tracked path,
> including ones that differ, and would silently overwrite a drifted server file
> with the repo's version — destroying the only record of what is actually
> running. Verified: with a drifted `traefik.yml`, `git checkout -- .` clobbers
> it; the `--deleted` form preserves it.

What remains in `git status` is the genuine picture:

- **`modified:`** — real drift. The server's version differs from the repo's.
  Inspect with `git diff`, decide which is correct, and commit that
  deliberately as its own change.
- **untracked** — files on the server that the repo does not know about. Either
  add them or remove them; leaving them is how things get lost.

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
