# Runbook: MQTT broker (mosquitto)

Eclipse Mosquitto 2 with **mutual TLS**: every client must present a certificate
signed by our CA, and the certificate's CN becomes its MQTT username. There is
no anonymous access and no username/password path.

Adapted from the project's working reference,
`securityinmobility/marbel-bms-cloud`.

## Where this sits

```
BMS device --(mTLS, 8883)--> mosquitto --(subscribe)--> bridge --> TimescaleDB
```

The **bridge does not exist yet** — the reference publishes and subscribes but
never writes to a database. Until it is built, telemetry arrives at the broker
and goes nowhere. Designing it (custom subscriber vs Telegraf) is part of the
open questions in [database-roles.md](database-roles.md), because it needs a
table to write into and a role to write as.

Note the broker is **not** on `db-backend`. That network is internal, and Docker
refuses to publish a port for a container on an internal network — the same
constraint the database ran into. The bridge is what will span both.

## The PKI

Three files must exist in `mosquitto/certs/` on the server. None are in git:

| File | What it is |
|---|---|
| `ca.pem` | CA certificate. Distributed to every device so it can verify the broker. |
| `cert.pem` | Broker's server certificate, signed by the CA. |
| `key.pem` | Broker's private key. |

**The CA private key is the crown jewel and does not belong on this server.**
Whoever holds it can mint a certificate for any device. Generate it somewhere
you control, keep it offline, and copy only the signed broker certificate onto
the host. This is the same reasoning as the Borg passphrase: the thing that
grants access should not live only on the machine it protects.

The reference uses `easyrsa` and ships a `setup-certificates.sh`. On a Debian
machine:

```bash
apt update && apt install easy-rsa
# follow the reference's setup-certificates.sh to build the CA,
# the broker certificate, and one certificate per device
```

Copy them to the server, then set ownership. The broker drops privileges to the
`mosquitto` user — **uid/gid 1883** inside the container — so root-owned `600`
files, which is what a PKI tool or a plain `cp` as root produces, are unreadable
to it:

```bash
sudo chown root:1883 /opt/reborn-cloud/mosquitto/certs/*.pem
sudo chmod 640       /opt/reborn-cloud/mosquitto/certs/*.pem
```

`640 root:1883` is readable by the broker and by nobody else. The CA and server
certificates are public and would be harmless at `644`, but a uniform mode is
one less thing to get wrong, and the private key must not be world-readable.

> **Re-apply this after every certificate change.** The repository tree is
> setgid `root:docker`, so a file copied in later inherits group `docker`, not
> `1883`, and the broker stops being able to read it. A cert rotation that
> "worked" until the next restart is this.

### Startup failure: `Unable to load CA certificates`

```
Error: Unable to load CA certificates. Check cafile "/mosquitto/certs/ca.pem".
OpenSSL Error [0]: error:8000000D:system library::Permission denied
```

`Permission denied` here is a **file mode** problem, not a missing or malformed
certificate — run the `chown`/`chmod` above. Mosquitto exits immediately and
`restart: unless-stopped` puts it into a restart loop, so check
`docker logs mosquitto` rather than assuming the container is merely slow to
start. The same failure occurs if `crlfile` is enabled but `crl.pem` is absent
or unreadable.

### Revocation

`crlfile /mosquitto/certs/crl.pem` is enabled in
[mosquitto.conf](../mosquitto/mosquitto.conf), so `crl.pem` **must exist and be
readable by uid 1883** — otherwise the broker refuses to start, with the same
error as a missing CA.

A CRL is not fire-and-forget: it has its own validity period, and an expired CRL
makes mosquitto reject connections. Re-generate and redeploy it before it lapses,
and reload the broker after revoking a device. Certificate lifetime is the
complementary lever — shorter lifetimes limit the damage from a stolen device
key but mean routine re-issuing.

## Deploy

```bash
cd /opt/reborn-cloud
make deploy STACKS=mosquitto
```

Note `8883` is published on **all** interfaces — devices connect from outside,
so unlike the database this exposure is intentional. Authentication is mutual
TLS, so an open port is not an open broker, but narrowing the source range
belongs in the host-firewall work.

## Verify

A running container proves very little here; the interesting cases are the ones
that must *fail*.

```bash
# 1. broker came up and is listening
docker logs mosquitto | tail -20          # expect "mosquitto version 2.x running"
docker exec mosquitto sh -c 'netstat -lnt 2>/dev/null || ss -lnt' | grep 8883

# 2. anonymous connection is REFUSED (this must fail)
docker exec mosquitto mosquitto_sub -h localhost -p 8883 -t '#' -C 1 \
  && echo "BAD: anonymous accepted" || echo "good: refused"

# 3. a valid client certificate works (run from a machine holding one)
mosquitto_sub -h <host> -p 8883 --cafile ca.pem \
  --cert client.pem --key client.key -t 'test/#' -C 1

# 4. publish/subscribe round trip with the demo client from the reference
```

Check 2 matters most: if anonymous access succeeds, `require_certificate` or
`allow_anonymous` is not doing what you think, and the broker is open to the
internet.

## Backups

`mosquitto/certs/` is included in the nightly Borg archive — losing the CA means
re-issuing a certificate for every device. It is picked up conditionally, so the
backup does not fail on a host where this stack is not deployed.

Retained messages and queued QoS>0 messages live in the `mosquitto_data` volume
and are **not** backed up: they are transient by nature, and a restored broker
should not replay stale telemetry.

## Operational notes

- **Log volume.** The reference sets `log_type all`, which logs every packet.
  This config drops to `error warning notice`; combined with the json-file
  limits (10m x 3) the broker cannot fill the disk. If you need packet-level
  debugging, raise it temporarily and put it back.
- **Persistence.** `mosquitto_data` holds retained messages and subscriptions.
  Removing it loses retained state but nothing durable.
- **Topic structure** is not enforced by the broker. Mosquitto 2 can restrict
  which topics a username may publish to via an ACL file — worth adding once the
  topic scheme is agreed, so a compromised device cannot publish as another.
