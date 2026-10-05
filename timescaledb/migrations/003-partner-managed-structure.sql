-- The partner's admins create and change research tables directly (through
-- the SSH bastion), not through migrations. Two things make that work without
-- the server admin's help. Migrations stay for roles and infrastructure.
-- See docs/database-roles.md.

-- 1. Analysts read everything (decided), including schemas and tables admins
--    create later. 001 covered only raw and meta; these apply to every schema
--    admin creates. ingest deliberately gets nothing new: it writes only where
--    001 says.
ALTER DEFAULT PRIVILEGES FOR ROLE admin GRANT USAGE  ON SCHEMAS TO analyst;
ALTER DEFAULT PRIVILEGES FOR ROLE admin GRANT SELECT ON TABLES  TO analyst;

-- 2. PostgREST caches the database structure. Tell it to reload after every
--    structural change, whoever makes it; otherwise a table created directly
--    stays invisible to the API (404) until PostgREST restarts. Creating event
--    triggers needs the superuser, which is why this is a migration.
CREATE FUNCTION ops.pgrst_reload() RETURNS event_trigger
    LANGUAGE plpgsql AS $$
BEGIN
    NOTIFY pgrst, 'reload schema';
END
$$;

CREATE EVENT TRIGGER pgrst_reload_on_ddl  ON ddl_command_end EXECUTE FUNCTION ops.pgrst_reload();
CREATE EVENT TRIGGER pgrst_reload_on_drop ON sql_drop        EXECUTE FUNCTION ops.pgrst_reload();

-- 3. Nobody logs in AS admin over the network, even if a password gets set.
--    Personal logins act as admin, so `ALTER ROLE CURRENT_USER PASSWORD ...`
--    (or psql's \password without a name) sets admin's password - tested. That
--    would create a shared, anonymous login that survives removing the person.
--    An expired password date makes every password login as admin fail, and
--    changing it needs CREATEROLE, which admins don't have. Background jobs and
--    local `docker exec` don't use a password and are unaffected (tested).
ALTER ROLE admin VALID UNTIL '-infinity';
