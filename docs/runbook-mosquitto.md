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

Copy to the server, and make them readable by the broker (uid 1883 inside the
container) without being world-readable:

```bash
sudo install -o root -g root -m 644 ca.pem   /opt/reborn-cloud/mosquitto/certs/ca.pem
sudo install -o root -g root -m 644 cert.pem /opt/reborn-cloud/mosquitto/certs/cert.pem
sudo install -o root -g 1883   -m 640 key.pem /opt/reborn-cloud/mosquitto/certs/key.pem
```

If mosquitto cannot read `key.pem` it exits immediately at startup; check
`docker logs mosquitto` before suspecting anything subtler.

### Revocation is not configured

`crlfile` is commented out in [mosquitto.conf](../mosquitto/mosquitto.conf).
Without a CRL, a stolen or decommissioned device certificate stays valid until
it expires. That is acceptable while devices are few and physically controlled,
but it is a gap to close before any device leaves your custody: generate a CRL,
mount it, uncomment the line, and reload. Certificate lifetime is the only other
lever — short lifetimes limit the damage but mean routine re-issuing.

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
