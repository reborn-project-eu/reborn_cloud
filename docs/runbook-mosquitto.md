# Runbook: MQTT broker (mosquitto) and ingester

Eclipse Mosquitto 2 with **mutual TLS**: every client must present a certificate
signed by our CA, and the certificate's CN becomes its MQTT username. There is
no anonymous access and no username/password path.

Adapted from the project's working reference,
`securityinmobility/marbel-bms-cloud`.

## Where this sits

```
BMS device --(mTLS, mqtt.reborn-project.eu:8883)--> mosquitto
mosquitto --(subscribe, mTLS)--> mqtt-ingester --(HTTP, role ingest)--> PostgREST --> raw.messages
```

| Container | Networks | Why |
|---|---|---|
| `mosquitto` | `mosquitto_default`, `mosquitto_ingest` | the first publishes 8883 for the devices; the second reaches the ingester |
| `mqtt-ingester` | `mosquitto_ingest`, `api-backend` | both internal: no internet, and no way to the database except the API |

Inside Docker the broker also answers to `mqtt.reborn-project.eu` (a network
alias), so the ingester checks the broker's certificate exactly like a device.

## Topics and access rules

Set in [config/acl](../mosquitto/config/acl). The username is the CN of the
client's certificate.

| Topic | Who | May |
|---|---|---|
| `bms/<CN>/telemetry/…` | each device, under its own CN only | publish |
| `bms/+/telemetry/#` | `ingester` | subscribe |
| `test/<CN>/…` | every client, under its own CN only | publish, subscribe (smoke tests) |
| `bms/<CN>/cmd/…` | reserved for commands from the cloud (later) | nobody yet |
| anything else | nobody | |

- **No device can send data in another device's name.** The ingester takes the
  device name from the topic, and the broker allows each device only its own.
- **A refused publish is dropped silently.** The device gets no error (MQTT
  3.1.1 can't report it) and nothing is stored. When a device's data doesn't
  arrive, compare its topic with its certificate's CN first.
- After `telemetry/` the topic is free, e.g. `bms/<CN>/telemetry/cells`. The
  full topic is stored with every message.
- **Devices must publish with QoS 1.** The broker keeps QoS 0 messages for no
  one, so they are lost while the ingester is away.

**Changing the rules or `mosquitto.conf`:** edit [config/](../mosquitto/config),
commit, `make deploy`. The broker reads its config only at startup, so the
deploy restarts it when a file there is newer than the running broker
(tested). Connected devices reconnect.

## The ingester

[ingester/](../mosquitto/ingester) is a small Python service.

- It subscribes with a persistent session (client id `ingester`, QoS 1) and
  stores each message in `raw.messages`: receive time, device, topic, the
  payload as received, and `payload_json` when the payload is valid JSON. New
  devices go into `meta.devices`.
- It writes through PostgREST as the GoTrue service account
  `ingester@service.local`, role `ingest`: it may append, nothing else.
- **It acknowledges a message only once it is stored.** While GoTrue,
  PostgREST or the database is down, it retries (backing off to once a minute),
  and the broker keeps the messages, up to 100,000 (`max_queued_messages`).
  Beyond that, new messages are dropped. Tested: API down, ingester restarted,
  broker restarted, nothing lost.
- **At least once:** if the connection drops between storing and
  acknowledging, a message is stored twice, with identical topic and payload.
- Tested with 3000 messages: stored within about 3 seconds.

Logs: `docker logs mqtt-ingester`. Connection changes, a count of stored
messages once a minute while there's traffic, and every failed attempt with
its reason.

### First deploy

1. **Its certificate** (CN `ingester`, see "Issuing certificates") goes into
   `mosquitto/certs/ingester/` on the server. On the CA machine, in
   `mosquitto/certs/`:
   ```bash
   scp pki/ca.crt pki/issued/ingester.crt pki/private/ingester.key <you>@cloud.reborn-project.eu:~
   ```
   On the server:
   ```bash
   sudo install -d -m 750 -o root -g 1883 /opt/reborn-cloud/mosquitto/certs/ingester
   ```
   ```bash
   cd /opt/reborn-cloud/mosquitto/certs/ingester && sudo install -m 640 -o root -g 1883 ~/ca.crt ca.pem && sudo install -m 640 -o root -g 1883 ~/ingester.crt client.pem && sudo install -m 640 -o root -g 1883 ~/ingester.key client.key && rm ~/ca.crt ~/ingester.crt ~/ingester.key
   ```
2. **Its service account and `mosquitto/.env`**, with the same generated
   password, which is never shown:
   ```bash
   cd /opt/reborn-cloud && P=$(openssl rand -hex 24) && printf 'INGEST_PASSWORD=%s\n' "$P" > mosquitto/.env && chmod 600 mosquitto/.env && printf '%s\n%s\n' "$P" "$P" | scripts/api-admin.sh create ingester@service.local ingest; unset P
   ```
3. `make deploy`.

To change the password later: `scripts/api-admin.sh set-password <id>`, the
same value into `mosquitto/.env`, then `make deploy`.

## The PKI

These files must exist in `mosquitto/certs/` on the server. None are in git:

| File | What it is |
|---|---|
| `ca.pem` | CA certificate. Distributed to every device so it can verify the broker. |
| `cert.pem` | Broker's server certificate for `mqtt.reborn-project.eu`, signed by the CA. |
| `key.pem` | Broker's private key. |
| `ingester/ca.pem`, `ingester/client.pem`, `ingester/client.key` | the CA certificate, and the ingester's certificate (CN `ingester`) and key |

The list of revoked certificates is the exception: it is public and in git as
`config/crl.pem`. See "Revoking a certificate".

**The CA private key is the crown jewel and does not belong on this server.**
Whoever holds it can mint a certificate for any device. Generate it somewhere
you control, keep it offline, and copy only the signed broker certificate onto
the host. This is the same reasoning as the Borg passphrase: the thing that
grants access should not live only on the machine it protects.

The CA lives in `mosquitto/certs/` (gitignored) of the administrator's own
checkout, built once with [setup-certificates.sh](../mosquitto/setup-certificates.sh)
(`apt install easy-rsa`). It is in no backup of the server, so keep an offline
copy of that folder: without it, no new certificate can be issued, and a new CA
means a new `ca.pem` on every device.

### Issuing certificates

On the CA machine, in `mosquitto/certs/` (Easy-RSA 3.0.8). A **device**: its
name becomes its CN, its MQTT username and the `<CN>` in its topics, so use
letters, digits and `-` only:

```bash
./easyrsa --batch --passin=file:ca_passfile build-client-full <device> nopass
```

The device gets `pki/ca.crt`, `pki/issued/<device>.crt` and
`pki/private/<device>.key`.

The **broker** and **ingester** certificates were issued the same way, valid
until February 2029:

```bash
./easyrsa --batch --passin=file:ca_passfile --subject-alt-name="DNS:mqtt.reborn-project.eu" build-server-full mqtt.reborn-project.eu nopass
./easyrsa --batch --passin=file:ca_passfile build-client-full ingester nopass
```

If the passphrase is kept in a password manager instead of `ca_passfile`, leave
out `--passin=…`; Easy-RSA then asks for it.

Copy certificates to the server, then set ownership. The broker drops privileges to the
`mosquitto` user — **uid/gid 1883** inside the container — so root-owned `600`
files, which is what a PKI tool or a plain `cp` as root produces, are unreadable
to it. The ingester runs as the same uid:

```bash
sudo chown root:1883 /opt/reborn-cloud/mosquitto/certs/*.pem /opt/reborn-cloud/mosquitto/certs/ingester/*
sudo chmod 640       /opt/reborn-cloud/mosquitto/certs/*.pem /opt/reborn-cloud/mosquitto/certs/ingester/*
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
start. A missing `config/crl.pem` stops it the same way, with
`No such file or directory`.

### Revoking a certificate

A certificate stays valid until it expires, even after a new one is issued
under the same name. To withdraw one, it goes on the CRL,
[config/crl.pem](../mosquitto/config/crl.pem): a list of serial numbers
signed by the CA. The broker refuses every certificate on it. The list holds
no keys and no names, so it is in git and arrives with `make deploy`, which
restarts the broker. The restart matters: the broker reads the list only at
startup, and only a restart cuts a revoked device's open connection; a reload
signal leaves it up (tested).

On the CA machine, in `mosquitto/certs/`:

```bash
./easyrsa --passin=file:ca_passfile revoke <device> keyCompromise
```
```bash
EASYRSA_CRL_DAYS=3650 ./easyrsa --passin=file:ca_passfile gen-crl && install -m 644 pki/crl.pem ../config/crl.pem
```

`install -m 644`, not `cp`: Easy-RSA writes the list readable only by you, and
the broker must be able to read it. Then commit `mosquitto/config/crl.pem`,
push, `make deploy`, and tag. The device's attempts then show in the broker
log as `certificate verify failed`.

- `revoke` asks you to type `yes`. The reason is `keyCompromise` (stolen or
  lost), `cessationOfOperation` (decommissioned) or `superseded` (replaced).
- `revoke` moves the certificate's files from `pki/issued/` and `pki/private/`
  to `pki/revoked/`. A replacement under the same name is a new
  `build-client-full <device> nopass`: new serial, same topics.
- **Refresh the offline copy of the CA folder.** The revocations are recorded
  in its `pki/index.txt`; a CRL generated from an older copy lets them back in.
- What's on the list: `openssl crl -in mosquitto/config/crl.pem -noout -text`;
  a certificate's serial: `openssl x509 -in <cert> -noout -serial`.

Things to know:

- **Always `EASYRSA_CRL_DAYS=3650`.** A CRL has an expiry date, and after it
  the broker refuses **every** client, the ingester too (tested). Easy-RSA's
  default is 180 days, and Easy-RSA 3.0.8 on Ubuntu ignores the `vars` file in
  this folder (it looks in `/usr/share/easy-rsa/`), so the setting must be on
  the command line. Ten years outlasts the CA itself (2036). A short lifetime
  would only guard against an older list being put back, and whoever can do
  that can also remove the `crlfile` line. Check:
  `openssl crl -in mosquitto/config/crl.pem -noout -nextupdate`.
- **Rollback:** rolling back to a tag from before a revocation lets that
  device in again at the next broker restart. Tag every revocation deploy.
- Only the broker checks the list. It guards against device certificates, not
  against a fake broker: devices check no CRL.
- Data the device already sent stays in the database.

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
./scripts/mqtt-test.sh --certs /path/to/device-certs
```

It expects `ca.pem`, `client.pem` and `client.key` in that directory (override
with `--ca/--cert/--key`), connects to `mqtt.reborn-project.eu` (`--host`) and
runs:

1. **Round trip** — subscribe, publish with the client certificate, confirm the
   exact message returns. Publishing alone is weak evidence; the round trip
   proves the broker accepted *and* routed it.
2. **Negative** — the same publish with **no** client certificate must fail.
   This is the one that matters: if it succeeds, the broker is open to the
   internet regardless of what `mosquitto.conf` says.

It exits non-zero if either check fails, so it is usable as a smoke test after
deploys and certificate rotations. It uses `mosquitto_pub`/`mosquitto_sub` if
installed and otherwise runs them from the `eclipse-mosquitto` image, so the
server needs nothing beyond Docker. It publishes only to
`test/<CN>/mqtt-test`, the one test topic the access rules allow that
certificate.

Both failure modes were verified against a live broker: a client certificate
signed by a different CA fails check 1, and a broker with
`require_certificate false` fails check 2.

**`--host` must match the broker certificate's CN/SAN.** TLS hostname
verification happens before authentication, so connecting to `localhost` when
the certificate names `mqtt.reborn-project.eu` fails with a confusing error long
before the client certificate is considered. The default name works from
anywhere, including the server itself. `--insecure` skips that check for
debugging; never use it to "fix" a real problem.

**End to end, device to database:** publish one telemetry message with a
device certificate, then look for it in the database. The `-q 1` matters: see
"Topics and access rules".

```bash
mosquitto_pub -h mqtt.reborn-project.eu -p 8883 --cafile ca.pem --cert client.pem --key client.key -q 1 -t bms/<CN>/telemetry/test -m '{"test": 1}'
```
```bash
docker exec timescaledb_server psql -U postgres -c "SELECT received_at, device, topic, payload_json FROM raw.messages ORDER BY received_at DESC LIMIT 5"
```

Also worth a look after any change:

```bash
docker logs mosquitto | tail -20     # expect "mosquitto version 2.x running"
docker logs mqtt-ingester | tail -5  # expect "connected to mqtt.reborn-project.eu"
```

## Backups

`mosquitto/certs/` (the broker's and the ingester's keys) and `mosquitto/.env`
are included in the nightly Borg archive. The certificates are picked up
conditionally, so the backup does not fail on a host where this stack is not
deployed. The CA's private key isn't on the server and so isn't in this
backup: its offline copy is the only one (see "The PKI").

Retained messages and queued QoS>0 messages live in the `mosquitto_data` volume
and are **not** backed up: they are transient by nature, and a restored broker
should not replay stale telemetry.

## Operational notes

- **Log volume.** The reference sets `log_type all`, which logs every packet.
  This config drops to `error warning notice`; combined with the json-file
  limits (10m x 3) the broker cannot fill the disk. If you need packet-level
  debugging, raise it temporarily and put it back.
- **Persistence.** `mosquitto_data` holds retained messages, the ingester's
  session and the messages queued for it. The broker writes it to disk on
  shutdown and every 30 minutes. Removing it loses telemetry not yet stored.
