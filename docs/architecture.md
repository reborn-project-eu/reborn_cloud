# Architecture

What runs on the server `65.108.4.186`, **as built**. The target is the
reference architecture diagram. Components not built yet are drawn dashed and
marked *planned*. Updated with every build phase.

Last updated: MQTT certificate revocation (CRL).

| Name (all point to `65.108.4.186`) | Used for |
|---|---|
| `cloud.reborn-project.eu` | Nextcloud |
| `data.reborn-project.eu` | the API (`/auth/`, `/api/`) and the SSH bastion (2222) |
| `mqtt.reborn-project.eu` | the MQTT broker (8883); also its name inside Docker, for the ingester |

## Overview

```mermaid
flowchart TB
    internet(["Internet<br/>web users + BMS devices"])
    admins(["Partner admins"])

    subgraph host["Host 65.108.4.186"]
        traefik["Traefik v3.6<br/>TLS, Let's Encrypt<br/>:80 :443"]
        proxy["docker-socket-proxy<br/>read-only"]
        nc["nextcloud-app"]
        ncdb[("nextcloud-db<br/>postgres 15")]
        mqtt["Mosquitto 2<br/>mTLS :8883"]
        tsdb[("TimescaleDB 2.28.3<br/>PostgreSQL 17")]

        gotrue["GoTrue v2.197.0<br/>users, logins, JWTs"]
        postgrest["PostgREST v16.4<br/>REST API, JWT-authorised"]
        ingester["MQTT ingester<br/>Python, role ingest"]
        publisher["MQTT publisher<br/><i>later</i>"]
        bastion["SSH bastion :2222<br/>keys only, DB tunnel only"]
    end

    internet -- "HTTPS 443" --> traefik
    internet <-- "MQTT 8883, client cert<br/>mqtt.reborn-project.eu" --> mqtt
    traefik -- "cloud.reborn-project.eu" --> nc
    traefik --> proxy
    nc -- SQL --> ncdb

    traefik -- "data.reborn-project.eu/auth/" --> gotrue
    traefik -- "data.reborn-project.eu/api/" --> postgrest
    gotrue -- "SQL, schema auth" --> tsdb
    postgrest -- "SQL as authenticator" --> tsdb
    gotrue -. "issues JWT" .- postgrest
    mqtt -- "subscribe bms/+/telemetry/#, 8883 mTLS" --> ingester
    ingester -- "HTTP + JWT (ingest)" --> postgrest
    publisher -. "publish, 8883 mTLS" .-> mqtt
    admins -- "SSH 2222, personal key" --> bastion
    bastion -- "tunnel to 5432, personal DB login" --> tsdb

    classDef planned stroke-dasharray: 5 5,color:#888
    class publisher planned
```

## Networks

A container appears in every network it's attached to. **Internal** networks
have no gateway: no internet egress, and no port can be published from them.

| Network | Internal | Members | Purpose |
|---|---|---|---|
| `web` (external) | no | traefik, nextcloud-app, gotrue, postgrest | everything Traefik routes to |
| `traefik_socket_net` | yes | traefik, socket-proxy | Traefik's read-only view of the Docker API |
| `nextcloud_docker-internal` | yes | nextcloud-app, nextcloud-db | Nextcloud's database, reachable by nothing else |
| `mosquitto_default` | no | mosquitto | broker, published on 8883 |
| `mosquitto_ingest` | yes | mosquitto, mqtt-ingester | the ingester reaches the broker, with no internet access |
| `bastion_default` | no | bastion | publishes 2222 |
| `db-backend` (external) | yes | timescaledb, gotrue, postgrest, bastion | research database and its clients |
| `api-backend` (external) | yes | gotrue, postgrest, mqtt-ingester | lets the ingester reach the API without any path to the database |

Nextcloud's database and the research database share no network: nothing
built for the research stack can reach Nextcloud's data.

## Trust boundaries

| Exposed to the internet | Port | Authentication |
|---|---|---|
| Traefik | 80 (redirect only), 443 | Nextcloud's own login. `/auth/`: GoTrue login, rate-limited; user administration (`/auth/admin`) not routed. `/api/`: a GoTrue JWT on every request. |
| Mosquitto | 8883 | mutual TLS: a client certificate signed by the project CA. No anonymous or password access. Revoked certificates (CRL) are refused. Access rules: a device publishes only its own telemetry. |
| Host SSH | 22 | SSH keys only; fail2ban bans password-guessing bots |
| SSH bastion | 2222 | personal SSH keys only; the only thing allowed is a tunnel to the database, then a personal database login |

**Nothing else is reachable.** UFW filters the host; an allowlist in Docker's
`DOCKER-USER` chain filters Docker's published ports, which UFW doesn't see
over IPv4. A port published by mistake in a compose file stays unreachable.
Over IPv6, 2222 and 8883 are closed (no IPv6 DNS record exists). See
[runbook-firewall.md](runbook-firewall.md).

The database has **no published port** and no internet egress. The partner's
admins reach it only through the bastion's tunnel, with their own SSH key and
their own database login; the server administrator also through `docker exec`
on the host.

## Data flows

**Uplink: device → database**

1. A device publishes to `bms/<certificate CN>/telemetry/...` on
   `mqtt.reborn-project.eu:8883`, with QoS 1.
2. The broker's access rules let a device publish only under its own CN, so
   the topic reliably names the sender. Anything else is dropped.
3. The ingester subscribes (QoS 1, persistent session) and posts batches to
   PostgREST as the service account `ingester@service.local`, role `ingest`. It
   acknowledges a message only after PostgREST stored it, so nothing is lost
   while the API is down: the broker keeps up to 100,000 messages meanwhile.
   Delivery is at least once; a rare reconnect can store a message twice.
4. Rows land in `raw.messages`, a hypertable: payload as received, plus
   `payload_json` when it is valid JSON. New devices appear in `meta.devices`.
   The payload format is not defined yet. See
   [runbook-mosquitto.md](runbook-mosquitto.md).

**API access: user → data**

1. A user or program logs in at `https://data.reborn-project.eu/auth/` with
   email and password. Users are created by admins only: no self-signup, no
   email is ever sent. Traefik limits each client address to 10 login
   requests a minute.
2. GoTrue returns a JWT, valid for 1 hour, whose `role` claim is the user's
   role (`analyst` or `ingest`).
3. PostgREST checks the signature, then runs the request as that database
   role, so the grants in [database-roles.md](database-roles.md) decide what
   it may do. Requests without a valid token are refused; there is no
   anonymous role.

Because tokens are checked only by signature and expiry, deleting a user takes
effect when their token expires (at most 1 hour). Changing `JWT_SECRET` cuts
everyone off at once; see [runbook-api.md](runbook-api.md).

**Downlink: cloud → device** (*later*): commands and parameter updates on
`bms/<CN>/cmd/...`, sent by an MQTT publisher from an outbox table. Not
designed in detail until the trigger logic is defined.

## Database

- **Roles**, decided with the project partner: `admin` (owner group) with one
  personal login per admin, `ingest`, `analyst`, and the infrastructure logins
  `authenticator` (PostgREST) and `supabase_auth_admin` (GoTrue). Details and
  reasons: [database-roles.md](database-roles.md).
- **Schemas**: `raw` (append-only telemetry), `meta` (devices, reference
  data), `auth` (GoTrue), `ops` (migration bookkeeping).
- **Tables**: `raw.messages` (hypertable), `meta.devices`; GoTrue's own
  tables in `auth`, created by GoTrue on first start.
- **Who changes what**: the partner's admins create and change research
  tables directly. Roles, service logins and anything needing the superuser
  are migrations in [timescaledb/migrations/](../timescaledb/migrations),
  applied on first start and by `make db-migrate`. The repository therefore
  doesn't describe the research tables; the nightly backup is their only full
  record. See [runbook-database.md](runbook-database.md).
- **Analysts read everything** admins create, in any schema, and new tables
  appear in the API immediately (as far as its schemas are exposed).

## Operations

| Topic | Where |
|---|---|
| Routine administration: daily, weekly, monthly checks and updates | [runbook-maintenance.md](runbook-maintenance.md) |
| Deploying, tags | [runbook-deploy.md](runbook-deploy.md) |
| Rollback | [runbook-rollback.md](runbook-rollback.md) |
| Backup and restore (nightly Borg to a Hetzner Storage Box) | [runbook-backup.md](runbook-backup.md) |
| Database: migrations, admin logins, rebuild | [runbook-database.md](runbook-database.md) |
| API: users, service accounts, revocation | [runbook-api.md](runbook-api.md) |
| SSH bastion: adding and removing people, updates | [runbook-bastion.md](runbook-bastion.md) |
| For the partner's admins: connecting | [partner-guide.md](partner-guide.md) |
| MQTT broker, ingester, certificates and revoking them, topics | [runbook-mosquitto.md](runbook-mosquitto.md) |
| Firewall, fail2ban | [runbook-firewall.md](runbook-firewall.md) |
| Secrets | [secrets.md](secrets.md) |
| Known issues | [known-issues.md](known-issues.md) |
