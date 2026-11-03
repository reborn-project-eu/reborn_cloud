# Runbook: rollback

## When a deploy goes wrong

```bash
git fetch --tags                     # tags are created off the server
git tag --list 'deployed-*' 'adopted-*' --sort=creatordate   # last known good is at the bottom
make rollback TAG=deployed-2026-08-10
make status
```

`rollback` checks out the tag and runs `docker compose up -d` for every stack,
which reverts container configuration to what that tag describes.

It doesn't restart what reads its config only at startup. If the rolled-back
change touched `mosquitto/config/`, run `docker restart mosquitto`; if it
touched `traefik/traefik.yml.template`, run `make render` and
`docker compose -f traefik/docker-compose.yml restart traefik`.

A rollback to a tag from before an MQTT certificate revocation lets that device
in again once the broker restarts. Check with
`git log --oneline <tag>..HEAD -- mosquitto/config/crl.pem` before rolling back;
if it lists anything, don't roll back that far.

You are now on a **detached HEAD**. Get back onto a branch before making further
changes, or the next commit will be unreachable:

```bash
git checkout main
```

## What rollback does not undo

This is the important part, and the reason a rollback is not automatically safe:

- **Data.** Volumes are untouched. A schema migration, a Nextcloud
  `occ upgrade`, or a database write that already happened stays happened.
- **Image versions.** `nextcloud:latest` and other floating tags mean the tag
  you roll back to does not pin what actually gets pulled. Rolling back the
  compose file does not roll back the image. See
  [known-issues.md](known-issues.md).
- **Nextcloud major upgrades.** Nextcloud does not support downgrades. If the
  container came up on a newer major version and migrated the database, going
  back to the old image will not work — restore from backup instead.
- **Anything outside the repo.** `.env` values, `acme.json`, host firewall
  rules.

## Emergency: stop serving

Taking Traefik down removes all public access while leaving data and the other
containers alone.

```bash
docker compose -f traefik/docker-compose.yml down
```

Bring it back with `docker compose -f traefik/docker-compose.yml up -d`.
`acme.json` persists across this, so certificates are not re-requested.

## After any rollback

Record what happened and why in [known-issues.md](known-issues.md) — a rollback
that leaves no trace tends to get re-deployed by the next person.
