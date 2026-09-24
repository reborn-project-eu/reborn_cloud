-- Roles and schemas, as decided with the project partner.
-- See docs/database-roles.md for the reasoning; docs/architecture.md for where
-- each role is used.

-- admin: owns every research object. Nobody logs in as admin; each person has a
-- personal login that is a member of it (docs/runbook-database.md), so everyone
-- can alter everything and a departing admin is a single DROP ROLE.
--
-- LOGIN but no password: TimescaleDB refuses to run background jobs
-- (compression, retention, continuous aggregates) for an owner without LOGIN.
-- With no password, every network login as admin fails; only the container's
-- local socket (docker exec) could use it.
CREATE ROLE admin LOGIN;
GRANT CREATE ON DATABASE postgres TO admin;

-- API roles. NOLOGIN: they are only ever entered by PostgREST switching into
-- the role named in a GoTrue JWT.
CREATE ROLE ingest  NOLOGIN;   -- MQTT ingester: append telemetry, nothing else
CREATE ROLE analyst NOLOGIN;   -- researchers: read everything, write nothing

-- PostgREST's login. NOINHERIT: no privileges of its own, only the roles it may
-- switch into. admin is deliberately not among them.
CREATE ROLE authenticator LOGIN NOINHERIT PASSWORD :'authenticator_password';
GRANT ingest, analyst TO authenticator;

-- GoTrue's login. Owns its own schema and nothing else.
CREATE ROLE supabase_auth_admin LOGIN NOINHERIT PASSWORD :'supabase_auth_admin_password';
CREATE SCHEMA auth AUTHORIZATION supabase_auth_admin;
ALTER ROLE supabase_auth_admin SET search_path = auth;

-- Research schemas.
CREATE SCHEMA raw  AUTHORIZATION admin;   -- telemetry as received, append-only
CREATE SCHEMA meta AUTHORIZATION admin;   -- devices and other reference data

GRANT USAGE ON SCHEMA raw, meta TO ingest, analyst;

-- Grants for tables that do not exist yet. They attach to the role that CREATES
-- the table, which is why every research table must be created as admin.
ALTER DEFAULT PRIVILEGES FOR ROLE admin IN SCHEMA raw  GRANT SELECT         ON TABLES TO analyst;
ALTER DEFAULT PRIVILEGES FOR ROLE admin IN SCHEMA meta GRANT SELECT         ON TABLES TO analyst;
-- No UPDATE or DELETE for ingest, anywhere: history cannot be altered.
ALTER DEFAULT PRIVILEGES FOR ROLE admin IN SCHEMA raw  GRANT INSERT         ON TABLES TO ingest;
ALTER DEFAULT PRIVILEGES FOR ROLE admin IN SCHEMA meta GRANT SELECT, INSERT ON TABLES TO ingest;
