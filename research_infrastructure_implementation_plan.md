# AI Implementation Plan: Research Cloud Infrastructure

## Context
This document is a machine-readable implementation plan for an AI agent to deploy a scalable, open-source data infrastructure for a research project. The environment runs on an Ubuntu-based server using Docker. A Nextcloud instance and Traefik reverse proxy are already running and must not be disrupted. 

## Target Architecture (Supabase-lite Stack)
- **Edge Routing / SSL:** Traefik (Existing)
- **Database:** PostgreSQL + TimescaleDB
- **API Layer:** PostgREST
- **Authentication Layer:** Supabase GoTrue
- **Host Security:** Fail2ban, UFW, SSH Key-Only Authentication

## Infrastructure as Code (IaC) & Deployment Strategy
- **Container Orchestration:** Docker Compose (`docker-compose.yml`). 
- **Configuration Management:** `.env` files for secrets (JWT secrets, DB passwords).
- **Database Initialization:** `init-scripts/` directory mounted to `/docker-entrypoint-initdb.d/` in PostgreSQL.
- **Host Configuration:** Declarative shell commands or Ansible playbooks for UFW and Fail2ban.
- **Networks:** 
  - `web` (existing Traefik network, external)
  - `db-backend` (internal Docker network, no internet access)

---

## Phase 1: Core Database Layer (PostgreSQL + TimescaleDB) & Security

### Objective
Deploy the primary time-series database with strict network isolation and configure administrative roles.

### Actionable Steps
1. **Network Configuration:** Define an internal network `db-backend`.
2. **Container Definition:**
   ```yaml
   services:
     timescaledb:
       image: timescale/timescaledb-ha:pg15-latest
       container_name: timescaledb
       restart: unless-stopped
       environment:
         POSTGRES_PASSWORD: ${POSTGRES_PASSWORD}
       volumes:
         - pg_data:/var/lib/postgresql/data
         - ./init-db:/docker-entrypoint-initdb.d
       ports:
         # Restrict exposure strictly to localhost for SSH tunneling
         - "127.0.0.1:5432:5432"
       networks:
         - db-backend
   ```
3. **Database Initialization (`init-db/01-roles.sql`):**
   ```sql
   -- Create required roles
   CREATE ROLE authenticator NOINHERIT LOGIN PASSWORD 'auth_password';
   CREATE ROLE web_anon NOLOGIN;
   CREATE ROLE authenticated NOLOGIN;
   CREATE ROLE gotrue_admin NOINHERIT LOGIN PASSWORD 'gotrue_password';
   
   -- Grant privileges
   GRANT web_anon TO authenticator;
   GRANT authenticated TO authenticator;
   ```
4. **SSH Hardening (Host Level):**
   - Ensure `/etc/ssh/sshd_config` has `PasswordAuthentication no`.
   - Reload SSH daemon: `systemctl reload sshd`.

### Verification (AI Action)
- Run: `docker exec timescaledb psql -U postgres -c "\du"` to verify roles.
- Run: `nc -zv <public_ip> 5432`. It MUST fail (Connection refused).
- Run: `nc -zv 127.0.0.1 5432`. It MUST succeed.

> **Superseded — see [docs/known-issues.md](docs/known-issues.md) issue 3.**
> The last check no longer holds. Docker refuses to publish a port for a
> container on an `internal` network, so "internal, no internet access" and
> `127.0.0.1:5432` are mutually exclusive (verified). The internal network was
> chosen; TimescaleDB therefore has **no published port** and both `nc` checks
> now fail by design. Admin access is `docker exec -it timescaledb_server psql`.
> The `timescaledb:5432` URIs in Phases 2–3 below remain correct — that is
> container-to-container on the shared network, which is unaffected.
> The role SQL below is also superseded: see
> [docs/database-roles.md](docs/database-roles.md).

---

## Phase 2: Identity & Authentication (GoTrue)

### Objective
Deploy the GoTrue authentication service to manage users and issue JWTs.

### Actionable Steps
1. **Generate Secrets:** Generate a 32+ character string for `JWT_SECRET`.
2. **Container Definition:**
   ```yaml
   services:
     gotrue:
       image: supabase/gotrue:latest
       container_name: gotrue
       restart: unless-stopped
       depends_on:
         - timescaledb
       environment:
         GOTRUE_API_HOST: 0.0.0.0
         GOTRUE_API_PORT: 9999
         GOTRUE_DB_DRIVER: postgres
         GOTRUE_DB_DATABASE_URL: postgres://gotrue_admin:${GOTRUE_DB_PASSWORD}@timescaledb:5432/postgres
         GOTRUE_SITE_URL: https://example.com
         GOTRUE_JWT_SECRET: ${JWT_SECRET}
         GOTRUE_JWT_EXP: 3600
         # SMTP Settings needed here for prod
       networks:
         - web
         - db-backend
       labels:
         # Traefik routing covered in Phase 4
   ```

### Verification (AI Action)
- Run: `docker logs gotrue` and check for successful database migrations (creation of `auth` schema).
- Run: `curl -X POST http://localhost:9999/signup -d '{"email": "test@example.com", "password": "password123"}'`

---

## Phase 3: REST API Layer (PostgREST)

### Objective
Expose database tables as a REST API and enforce Row Level Security (RLS).

### Actionable Steps
1. **Container Definition:**
   ```yaml
   services:
     postgrest:
       image: postgrest/postgrest:latest
       container_name: postgrest
       restart: unless-stopped
       depends_on:
         - timescaledb
       environment:
         PGRST_DB_URI: postgres://authenticator:${AUTH_DB_PASSWORD}@timescaledb:5432/postgres
         PGRST_DB_SCHEMA: public
         PGRST_DB_ANON_ROLE: web_anon
         PGRST_JWT_SECRET: ${JWT_SECRET}
       networks:
         - web
         - db-backend
   ```
2. **Setup RLS (Execute in DB):**
   ```sql
   CREATE TABLE public.research_data (
       id SERIAL PRIMARY KEY,
       user_id UUID NOT NULL,
       data_value NUMERIC,
       created_at TIMESTAMPTZ DEFAULT NOW()
   );
   ALTER TABLE public.research_data ENABLE ROW LEVEL SECURITY;
   CREATE POLICY "Users can only select their own data" 
       ON public.research_data FOR SELECT 
       USING (auth.uid() = user_id);
   GRANT SELECT ON public.research_data TO authenticated;
   ```

### Verification (AI Action)
- Ensure PostgREST connects to DB: `docker logs postgrest | grep "Listening on port 3000"`.

---

## Phase 4: Edge Routing & Rate Limiting (Traefik)

### Objective
Expose API and Auth endpoints safely via HTTPS using the existing Traefik instance.

### Actionable Steps
1. **Apply Traefik Labels to PostgREST:**
   ```yaml
       labels:
         - "traefik.enable=true"
         - "traefik.http.routers.api.rule=Host(`data.example.com`) && PathPrefix(`/api`)"
         - "traefik.http.routers.api.entrypoints=websecure"
         - "traefik.http.routers.api.tls.certresolver=letsencrypt"
         - "traefik.http.middlewares.api-strip.stripprefix.prefixes=/api"
         - "traefik.http.routers.api.middlewares=api-strip, ratelimit"
   ```
2. **Apply Traefik Labels to GoTrue:**
   ```yaml
       labels:
         - "traefik.enable=true"
         - "traefik.http.routers.auth.rule=Host(`data.example.com`) && PathPrefix(`/auth`)"
         - "traefik.http.routers.auth.entrypoints=websecure"
         - "traefik.http.routers.auth.tls.certresolver=letsencrypt"
         - "traefik.http.middlewares.auth-strip.stripprefix.prefixes=/auth"
         - "traefik.http.routers.auth.middlewares=auth-strip, ratelimit"
   ```
3. **Define Global Rate Limiting Middleware (can be attached to any service):**
   ```yaml
         - "traefik.http.middlewares.ratelimit.ratelimit.average=10"
         - "traefik.http.middlewares.ratelimit.ratelimit.burst=50"
   ```

### Verification (AI Action)
- Send requests to `https://data.example.com/api/` and `https://data.example.com/auth/` and verify appropriate responses (e.g., PostgREST Swagger JSON or GoTrue health check).

---

## Phase 5: Host-Level Security (Fail2ban)

### Objective
Automatically block IPs exhibiting malicious behavior at the firewall level.

### Actionable Steps
1. **Install Fail2ban:** `apt-get install fail2ban -y`
2. **Configure Traefik Jail (`/etc/fail2ban/jail.local`):**
   ```ini
   [traefik-auth]
   enabled = true
   port = http,https
   filter = traefik-auth
   logpath = /path/to/traefik/access.log
   maxretry = 5
   findtime = 600
   bantime = 3600
   action = iptables-multiport[name=Traefik, port="http,https", protocol=tcp]
   ```
3. **Configure Filter (`/etc/fail2ban/filter.d/traefik-auth.conf`):**
   ```ini
   [Definition]
   failregex = ^<HOST> \- \- \[.*\] "(GET|POST|PUT|DELETE) \/auth\/.*" (401|403|429) .*$
   ```
4. **Restart Service:** `systemctl restart fail2ban`

### Verification (AI Action)
- Execute brute-force simulation (e.g., multiple invalid logins).
- Verify IP is banned: `fail2ban-client status traefik-auth`.
