-- Euro-Office database bootstrap.
-- Mounted at /docker-entrypoint-initdb.d/10-eurooffice.sql and executed on the
-- first Postgres init; nextcloud-eurooffice-schema-init re-runs it before
-- applying the Euro-Office schema, so it must be idempotent.

-- Create the role once, then always sync its password with the placeholder
-- used by the Euro-Office containers.
DO $$
BEGIN
    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'eurooffice') THEN
        CREATE ROLE eurooffice LOGIN;
    END IF;
END
$$;

ALTER ROLE eurooffice PASSWORD 'CHANGE_ME_EUROOFFICE_DB_PASSWORD';

-- CREATE DATABASE cannot run in a transaction, so use psql's \gexec.
SELECT 'CREATE DATABASE eurooffice OWNER eurooffice'
WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'eurooffice')\gexec
