-- One-time bootstrap for OpenBao's PostgreSQL storage backend.
--
-- Run as a PostgreSQL superuser on the instance that stores OpenBao data
-- (the local per-host pg19 on the-freezer, 127.0.0.1:5433). Never on the
-- central Postgres, which is out of scope for OpenBao.
--
--   PGPASSWORD='<pg19 superuser password>' psql -h /run/pg19 -U postgres \
--     -d postgres -v openbao_password='<new openbao password>' \
--     -f postgres-init.sql
--
-- The role owns its database, so OpenBao can create the openbao_kv_store and
-- openbao_ha_locks tables itself (skip_create_table stays false). If the role
-- is not allowed to CREATE, create the tables with the DDL in the OpenBao
-- PostgreSQL storage docs and set skip_create_table = true in server.hcl.
--
-- Keep the password in the vaulted inventory (openbao_pg_connection_url),
-- never in this file or in git.

\set ON_ERROR_STOP on

SELECT 'CREATE ROLE openbao LOGIN'
WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'openbao')\gexec

ALTER ROLE openbao PASSWORD :'openbao_password';

SELECT 'CREATE DATABASE openbao OWNER openbao'
WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = 'openbao')\gexec
