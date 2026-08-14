# Runbook: relocate the deployment to `/opt/reborn-cloud`

One-time migration off `/home/bluemke/docker`. Kept after the fact because the
verification steps are the same ones a future move would need.

## Why

The deployment lived inside a personal home directory. That couples production
to one account: delete or rename it and Traefik loses its certificates, config
and logs. Home directories are also typically `0700`, so a second admin cannot
read the tree without `sudo`. When the administrator changes, the path becomes a
liability rather than an inconvenience.

`/opt` is where FHS puts add-on software packages. Group ownership by `docker`
lets any admin deploy without the tree belonging to a person. Since membership
of the `docker` group is already root-equivalent, this grants no new privilege.

## What it costs

**Every container is recreated.** Absolute paths are part of Compose's resolved
config — Traefik's bind mounts, and the `env_file:` path for the Nextcloud
stack — so changing the parent directory changes the config hash. Verified by
experiment before doing this, not assumed.

Named volumes (`nextcloud_nextcloud`, `nextcloud_db`,
`timescaledb_timescaledb_data`) are project-scoped and untouched, so no data
moves and none is at risk. Project names are also unchanged: Compose derives
them from the stack subdirectory names, which are the same before and after.

Expect a few minutes with the site down. Do it deliberately, not at 17:00 on a
Friday.

## Procedure

There is no backup system yet, so take a throwaway one first. It captures
`.env` and `acme.json`, which exist nowhere else:

```bash
sudo tar czf /root/pre-move-$(date +%F).tar.gz -C /home/bluemke docker
```

Record what is running, so "unchanged afterwards" is checkable:

```bash
docker ps --format '{{.Names}} {{.Image}} {{.Status}}' | tee /root/pre-move-containers.txt
docker volume ls | tee /root/pre-move-volumes.txt
```

Stop the stacks, move the tree, hand it to the `docker` group:

```bash
cd /home/bluemke/docker
for s in nextcloud timescaledb traefik; do docker compose -f $s/docker-compose.yml down; done
cd /
sudo mv /home/bluemke/docker /opt/reborn-cloud
sudo chown -R root:docker /opt/reborn-cloud
sudo find /opt/reborn-cloud -type d -exec chmod 2775 {} +
sudo chmod -R g+w /opt/reborn-cloud
sudo chmod 600 /opt/reborn-cloud/traefik/letsencrypt/acme*.json
sudo chmod 640 /opt/reborn-cloud/*/.env
```

`2775` sets the setgid bit so files created later inherit the `docker` group
rather than the creator's primary group. Without it the tree drifts back to
being one person's property the first time someone adds a file.

`chmod -R g+w` is not redundant with it. Setgid on directories lets the group
create and delete entries; it does **not** make existing files writable. Without
this, `git pull` cannot rewrite `.git/index` and `make render` cannot truncate
`traefik/traefik.yml` — both fail with permission denied *after* passing every
other check. The two `chmod` lines after it re-tighten the files that must not
be group-writable: Traefik refuses an ACME store looser than `600`.

Now tell git the repository is trusted and shared. Both are needed and they fix
different things:

```bash
sudo git config --system --add safe.directory /opt/reborn-cloud
sudo git -C /opt/reborn-cloud config core.sharedRepository group
```

Note the second line: `-C` is a *git* option and must precede the subcommand.
`git config -C <path>` fails with ``unknown switch `C'``.

- **`safe.directory`** — git refuses to operate on a repository owned by a
  different user than the caller (CVE-2022-24765), which is now always the case:
  the tree is root-owned and admins are not root. `--system` writes
  `/etc/gitconfig` so it holds for every admin, instead of each one repeating
  `--global`. Safe here precisely because the owner is root — the attack it
  guards against is wandering into a repository planted by a *less* privileged
  user.
- **`core.sharedRepository=group`** — makes git create its own metadata
  group-writable, so the *next* admin can pull after this one has. Verified:
  without it `.git/index` is written `rw-r--r--`, with it `rw-rw-r--`.

The alternative is to skip both and always deploy as the owning user
(`sudo -u <owner> make deploy`). That trades a one-time host setting for
permanent sudo friction, which is the wrong way round for something run weekly.

Bring it back up. `make deploy` pulls the commit that repoints
`logrotate.conf` at the new path, then recreates the containers:

```bash
cd /opt/reborn-cloud
make deploy
```

Reinstall the logrotate config — it is a copy, so the repo change does not
reach `/etc` on its own, and it now needs `su root docker` to match the new
ownership:

```bash
sudo install -o root -g root -m 644 /opt/reborn-cloud/traefik/logrotate.conf /etc/logrotate.d/traefik
sudo logrotate --debug /etc/logrotate.d/traefik
```

## Verification

- `docker ps` shows all five containers up, with **new** IDs — recreation is
  expected here, unlike during adoption
- Compare against `/root/pre-move-containers.txt`: same names, same images
- `docker volume ls` identical to `/root/pre-move-volumes.txt` — no volume was
  created or orphaned
- `curl -sI https://cloud.reborn-project.eu | head -1` returns 200 or 302, and
  the certificate is the existing one, not a freshly issued replacement. If
  Traefik re-requested certificates, `acme.json` did not survive the move
- Log into Nextcloud as a real user and open a file. A running container proves
  less than it appears to
- `make drift` reports no drift
- `make render` reproduces `traefik/traefik.yml` unchanged — this also proves
  the group can write files in the tree, not merely read them
- `git pull --ff-only` succeeds as a normal admin, without `sudo` and without a
  per-user `--global` exception
- `sudo logrotate --debug /etc/logrotate.d/traefik` reports no permission
  complaint about the new directory ownership
- Secrets readable by the `docker` group and by nobody else. Check **both**
  directions — a `.env` nobody can read breaks deploys just as surely as one
  everybody can read:

  ```bash
  getent passwd 1001   # expect empty; if it names a docker-group user, pick another uid
  sudo -u '#1001'  test -r /opt/reborn-cloud/traefik/.env \
    && echo "FAIL: readable by a non-docker user" || echo "OK: not readable"
  sudo -u bluemke test -r /opt/reborn-cloud/traefik/.env \
    && echo "OK: docker group can read" || echo "FAIL: deploys will break"
  ```

  `test` prints nothing and only sets an exit code, so without the `&&`/`||` the
  command is silent whatever the answer and tells you nothing.

Once verified, delete the safety tarball, or keep it until the real backup runs
and is checked. Do not leave it indefinitely: it is an unencrypted copy of every
secret on the machine.

## Still bound to a person

The directory was the biggest piece, not the whole story. Also person-bound:
the GitHub deploy key, the SSH keys used to reach the server, and `bluemke`'s
membership of the `docker` group. A dedicated service account would close the
rest; the move gets most of the benefit for a fraction of the work.
