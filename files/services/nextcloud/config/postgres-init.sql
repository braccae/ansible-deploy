-- Euro-Office database bootstrap.
-- Mounted at /docker-entrypoint-initdb.d/10-eurooffice.sql and executed once,
-- only when the Postgres cluster is first initialized (empty pgdata).

CREATE ROLE eurooffice LOGIN PASSWORD 'CHANGE_ME_EUROOFFICE_DB_PASSWORD';
CREATE DATABASE eurooffice OWNER eurooffice;
