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

### Reading the logs: rejected strangers are normal

A port open to the internet is found and probed within hours. Entries like these
are **internet background noise, and evidence the broker is working**:

```
New connection from <ip>:53806 on port 8883.
OpenSSL Error ...: peer did not return a certificate
Client <ip> disconnected: Protocol error.
```

- `peer did not return a certificate` — someone connected without a client
  certificate and was refused. This is `require_certificate true` doing its job.
- `unsupported protocol` / `version too low` — the caller offered an obsolete TLS
  version and the broker refused. These describe **the caller's** offer, not a
  fault in this configuration.

Check the source before concluding anything: `getent hosts <ip>`. Research
scanners identify themselves in reverse DNS (`*.censys-scanner.com`,
`*.shadowserver.org`, `*.shodan.io`) and are not an attack.

What would be worth investigating: a connection that is **accepted** without a
certificate you issued, repeated attempts from one address over hours rather than
a short burst, or connection volume high enough to rotate the logs.

Nothing here is a reason to close the port — mutual TLS is the control, and it is
holding. A source-IP allowlist in the host firewall would silence the noise, but
only once the BMS devices' addresses are known and stable.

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

### Revocation is not configured

`crlfile` is commented out in [mosquitto.conf](../mosquitto/mosquitto.conf).
Without a CRL, a stolen or decommissioned device certificate stays valid until it
expires. Acceptable while devices are few and physically controlled; a gap to
close before any device leaves your custody.

To enable it: generate a CRL, place it at `mosquitto/certs/crl.pem` with the same
`root:1883` / `640` ownership as the other files, uncomment the line, and
restart. Two things to know before you do — both cause a broker that refuses to
start or refuses connections:

- If `crlfile` is set and `crl.pem` is missing or unreadable, mosquitto fails at
  startup with the same error as a missing CA.
- A CRL has its own validity period. An **expired** CRL makes mosquitto reject
  clients, so it must be regenerated on a schedule, not only when revoking
  something.

Certificate lifetime is the complementary lever: shorter lifetimes limit the
damage from a stolen device key without needing a CRL at all, at the cost of
routine re-issuing.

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

[scripts/mqtt-test.sh](../scripts/mqtt-test.sh) does both checks that matter:

```bash
./scripts/mqtt-test.sh --host <broker-host> --certs /path/to/device-certs
```

It expects `ca.pem`, `client.pem` and `client.key` in that directory (override
with `--ca/--cert/--key`) and runs:

1. **Round trip** — subscribe, publish with the client certificate, confirm the
   exact message returns. Publishing alone is weak evidence; the round trip
   proves the broker accepted *and* routed it.
2. **Negative** — the same publish with **no** client certificate must fail.
   This is the one that matters: if it succeeds, the broker is open to the
   internet regardless of what `mosquitto.conf` says.

It exits non-zero if either check fails, so it is usable as a smoke test after
deploys and certificate rotations. It uses `mosquitto_pub`/`mosquitto_sub` if
installed and otherwise runs them from the `eclipse-mosquitto` image, so the
server needs nothing beyond Docker. It publishes only to a `test/` topic.

Both failure modes were verified against a live broker: a client certificate
signed by a different CA fails check 1, and a broker with
`require_certificate false` fails check 2.

**`--host` must match the broker certificate's CN/SAN.** TLS hostname
verification happens before authentication, so connecting to `localhost` when
the certificate names `mqtt.example.org` fails with a confusing error long
before the client certificate is considered. `--insecure` skips that check for
debugging; never use it to "fix" a real problem.

Also worth a look after any change:

```bash
docker logs mosquitto | tail -20     # expect "mosquitto version 2.x running"
```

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
