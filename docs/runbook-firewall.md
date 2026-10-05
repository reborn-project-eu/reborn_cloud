# Runbook: host firewall and fail2ban

## What is reachable from the internet

| Port | What | IPv4 | IPv6 |
|---|---|---|---|
| 22 | host SSH (key-only) | open | open |
| 80, 443 | Traefik: Nextcloud, later the API | open | open |
| 2222 | SSH bastion | open | **closed** |
| 8883 | MQTT broker (client certificates) | open | **closed** |
| anything else | | closed | closed |

Nothing uses IPv6 today: the domain has no IPv6 (AAAA) record. 2222 and 8883
stay closed there on purpose. Open them together with adding such a record
(below).

## How it works: two layers, because of Docker

**UFW** (Ubuntu's firewall, already active on the server) filters traffic **to
the host itself**: `sshd` on 22, and, over IPv6, also Docker's ports, because
Docker hands IPv6 connections to a helper process on the host. Its rules:
`sudo ufw status`. Default deny incoming, allow 22, 80, 443.

**Docker's IPv4 ports bypass UFW.** Docker redirects those connections before
UFW's rules see them. `ufw status` therefore does **not** show what's open over
IPv4: 2222 and 8883 appear nowhere in it, yet they're reachable (tested), and
so would be any port a compose file ever publishes. The fix is the allowlist in
[host/firewall/docker-allowlist.rules](../host/firewall/docker-allowlist.rules),
loaded into Docker's `DOCKER-USER` chain: only the listed public ports get
through, everything else arriving from the internet for a container is
dropped. Traffic between containers, and from containers outward, is
unaffected.

The allowlist sits in `/etc/ufw/after.rules`, between
`# BEGIN reborn-cloud docker allowlist` and `# END …`, so UFW loads it at boot
and on every `ufw reload`, and Docker leaves it alone. Tested: Docker restarts,
`ufw reload`, and real reboots in both start orders.

## Installing and changing the allowlist

[host/firewall/apply.sh](../host/firewall/apply.sh) installs the repo's version.

```bash
cd /opt/reborn-cloud
sudo host/firewall/apply.sh --check      # does the server match the repo?
sudo host/firewall/apply.sh              # install or update
```

How `apply.sh` protects you:

1. It refuses to run if UFW wouldn't survive a reboot (see the next section),
   or if the rules file has a syntax error. Nothing changes in either case.
2. It saves the current file, then **arms a timer that restores it after 3
   minutes**, before changing anything. The timer runs independently of your
   SSH session.
3. It loads the new rules and checks they're active. If not, it restores the
   old ones at once.
4. You test from **outside** the server. Type `keep` to keep the rules;
   anything else, or no answer, restores the old ones. If your session dies
   meanwhile, the timer restores them (tested).

What to test in those 3 minutes, from your own machine:

```bash
ssh <you>@cloud.reborn-project.eu true && echo "ssh ok"            # a NEW login
curl -sI https://cloud.reborn-project.eu | head -1                 # Nextcloud
ssh -p 2222 tunnel@cloud.reborn-project.eu 2>&1 | tail -1          # bastion answers
```

**To open another Docker port:** add a line to `docker-allowlist.rules`,
commit, pull on the server, run `apply.sh`. Publishing a port in a compose file
alone is no longer enough for it to be reachable from outside; that's the
point.

**Undo the last apply:** `sudo host/firewall/apply.sh --rollback`.
Backups are kept in `/var/backups/reborn-firewall/`.

## The trap: UFW active now, gone after a reboot

UFW has two notions of "on":

- **`ufw status`** reports the rules loaded right now.
- **`ENABLED=` in `/etc/ufw/ufw.conf`** decides whether UFW starts at boot, and
  whether `ufw reload` does anything at all.

**A failed `ufw reload` silently sets `ENABLED=no`**, without an error message,
while `ufw status` keeps saying "active" (tested). The next reboot then comes up
**without a firewall**, and every later `ufw reload` is skipped. Check:

```bash
grep ENABLED /etc/ufw/ufw.conf     # must say ENABLED=yes
```

Repair with `sudo ufw --force enable`. `apply.sh` checks this before and after
every change.

## Proving it from outside

A port scan from your own machine should list exactly 22, 80, 443, 2222, 8883:

```bash
nmap -Pn -p 1-10000,8883 cloud.reborn-project.eu
```

The decisive test publishes a port that is **not** on the list, and shows it
can't be reached. On the server:

```bash
docker run -d --rm --name fw-probe -p 9999:8000 busybox:1.37 httpd -f -p 8000
```

From your machine (expect a timeout, i.e. blocked):

```bash
nc -zv -w 5 cloud.reborn-project.eu 9999
```

Then remove it on the server: `docker rm -f fw-probe`.

Blocked attempts are logged (rate-limited):
`sudo journalctl -k | grep 'UFW DOCKER BLOCK' | tail`.

## Opening 2222 and 8883 over IPv6

Only when the domain gets an IPv6 (AAAA) record. Over IPv6, Docker's ports go
through UFW like host services, so:

```bash
sudo ufw allow 2222/tcp
sudo ufw allow 8883/tcp
```

This also adds IPv4 rules for them in UFW, which are harmless: over IPv4 the
allowlist decides.

## fail2ban

Host SSH (port 22) sees thousands of password attempts a week. They can't
succeed, since logins are key-only, but fail2ban bans the addresses.
[host/fail2ban/reborn.local](../host/fail2ban/reborn.local) tightens Ubuntu's
defaults:

- 5 failures within 10 minutes → banned for 1 hour.
- Repeat offenders get banned longer each time (at least doubling, tested), up
  to a week.

**Install or update** (a copy, like the other host files):

```bash
cd /opt/reborn-cloud
sudo install -m 644 -o root -g root host/fail2ban/reborn.local /etc/fail2ban/jail.d/reborn.local
sudo fail2ban-client reload
sudo fail2ban-client get sshd bantime       # expect 3600
```

`reload` may print `WARNING 'allowipv6' not defined`. That comes from Ubuntu's
own fail2ban configuration and is harmless.

**Status and bans:**
```bash
sudo fail2ban-client status sshd
sudo fail2ban-client get sshd banip --with-time
```

**If you ban yourself** (5 failed attempts from your address, e.g. with the
wrong key), wait an hour, or log in from another address and run
`sudo fail2ban-client set sshd unbanip <your address>`. Unbanning also clears
that address's ban history.

The bastion (2222) isn't covered: its own limits (3 attempts per connection,
keys only) apply, and fail2ban's bans act on the host's own ports only.

## If you lock yourself out anyway

Hetzner Robot gives you access that doesn't depend on the server's network:
the **rescue system** (boot it, mount the disk, fix `/etc/ufw/`) or a **remote
console** (KVM) for a normal login. On the console, `sudo ufw disable` removes
the host firewall until you've fixed the cause.
