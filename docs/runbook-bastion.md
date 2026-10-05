# Runbook: SSH bastion

The [bastion](../bastion) is the partners' way to the research database: an SSH
server on port **2222** whose only permitted action is a tunnel to
`timescaledb_server:5432`. Partners then log in to the database with their
personal database login. How partners use it: [partner-guide.md](partner-guide.md).

What it enforces ([sshd_config](../bastion/sshd_config); all tested):

- SSH keys only. No passwords, no `root`, one account (`tunnel`) for everyone.
- Only `-L` tunnels to `timescaledb_server:5432`. Forwards anywhere else
  (GoTrue, other ports, IP addresses, SOCKS `-D`, remote `-R`) are refused.
- No shell, no commands, no sftp/scp: those get a one-line hint and the
  connection closes.
- Keys are read at every login, so adding or deleting a key file needs no
  restart.
- The log records the fingerprint of the key used, i.e. which person connected.
- The container runs with a read-only filesystem and only the four
  capabilities sshd needs.

It is built here from a [Dockerfile](../bastion/Dockerfile) (Alpine + OpenSSH),
not taken from a ready-made image, so every setting is visible in the repo.

## First deploy

```bash
cd /opt/reborn-cloud
make deploy
docker logs bastion 2>&1 | grep 'host key'
```

The last line prints the server's **host key fingerprint**, created on first
start. Put it into [partner-guide.md](partner-guide.md) ("Check the server's
identity"), commit and push. Partners compare it on their first connection,
which is how they know they reached this server and not an impostor.

Check from **outside** the server (your own machine) that the port is
reachable:

```bash
ssh -p 2222 tunnel@cloud.reborn-project.eu
```

Expect `Permission denied (publickey)`: the server answered, and your key
isn't on it. A timeout means a firewall in front of the server (e.g. a Hetzner
Cloud Firewall) blocks 2222; allow it there.

## Adding a person

1. **Get their public key.** They create it as in the partner guide and send
   you the `.pub` file. A public key isn't secret, but check it really comes
   from them. Anyone can send a key with their name on it. Compare the
   fingerprint over a second channel (phone, video call):
   ```bash
   ssh-keygen -lf <file>.pub
   ```
2. **Install it** on the server, one file per person, named so you recognise
   it. The name stays on the server, not in git:
   ```bash
   cp <file>.pub /opt/reborn-cloud/bastion/keys/<name>.pub
   chmod 644 /opt/reborn-cloud/bastion/keys/<name>.pub
   ```
   Effective at their next login. Must be readable by everyone (`644`): sshd
   reads keys as an unprivileged user, and an unreadable file silently means
   "no key".
3. **Create their database login**, as described in
   [runbook-database.md](runbook-database.md), "Admin logins", **including the
   password check through the tunnel**. `docker exec` doesn't check passwords.
   Send the initial password over a different channel than the login name, and
   ask them to change it (the partner guide explains how).
4. **Send them** the [partner guide](partner-guide.md) and their login name.

## Removing a person

In this order. Each step was tested; the order matters:

```bash
cd /opt/reborn-cloud
rm bastion/keys/<name>.pub                      # no new tunnels
docker restart bastion                          # ends tunnels already open
docker exec -it timescaledb_server psql -U postgres
```
```sql
SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE usename = '<login>';
REASSIGN OWNED BY <login> TO admin;
DROP OWNED BY <login>;
DROP ROLE <login>;
```

- **Deleting the key alone doesn't end an open tunnel.** Only the restart
  does. It also drops everyone else's tunnels for a moment; their tools
  reconnect.
- **`DROP ROLE` doesn't end open database sessions either.** They keep
  running, and afterwards can no longer be found by name. So terminate them
  first, while the login still exists.
- `REASSIGN OWNED` / `DROP OWNED` handle anything they created as themselves
  instead of as `admin`. Without them, `DROP ROLE` refuses. Their work stays
  in the database, owned by `admin`.

**Emergency stop for all partner access:**
`docker compose -f bastion/docker-compose.yml stop`. Start again with `start`.

## Who connected

```bash
docker logs bastion 2>&1 | grep 'Accepted publickey'
```

Each line ends with the fingerprint of the key used. To find whose it is:

```bash
for f in /opt/reborn-cloud/bastion/keys/*.pub; do echo "$(ssh-keygen -lf "$f")  $f"; done
```

The log keeps the last 30 MB (json-file limits), i.e. it isn't a long-term
audit trail.

## Security updates

The image doesn't update itself. OpenSSH fixes arrive by rebuilding it, which
installs the newest OpenSSH package of the pinned Alpine release. Do this
monthly, and promptly when an OpenSSH security advisory appears:

```bash
cd /opt/reborn-cloud
docker compose -f bastion/docker-compose.yml build --pull --no-cache
docker compose -f bastion/docker-compose.yml up -d
docker exec bastion sshd -V
```

`make deploy` alone doesn't do this: it rebuilds only when files in
`bastion/` change. When a new Alpine release appears, raise the pin in the
[Dockerfile](../bastion/Dockerfile) through git as usual.

The host key lives in the `bastion_hostkeys` volume and survives rebuilds
(tested). If that volume is ever lost, the server gets a new fingerprint and
every partner's SSH client warns that the host key changed. Update the guide
and tell them before they connect.

## Not in the backup

Neither the key files nor the host key are in the nightly backup. Both can be
recreated: keys by asking people to send them again, the host key by
announcing a new fingerprint. On a rebuilt server, copy `bastion/keys/` over
if the old server is still reachable.
