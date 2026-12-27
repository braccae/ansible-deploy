# centraldb

Rootless database stack owned by the `db` user (`uid/gid 2500`) on `centraldb`
hosts (`the-freezer`, `chuck`), with host TCP ingress owned by systemd user
sockets (`systemd-socket-proxyd`) and all persistent state under
`%h/appdata/<service>/{data,config}`.

## Services

| Service | Image | Host TCP port | Proxy target | Appdata (`%h/appdata/<service>`) | Started by default |
| --- | --- | --- | --- | --- | --- |
| `postgres` | `ghcr.io/braccae/postgresql:hard` | `5432` | `127.0.0.2:5432` | `postgres/{data,config}` | yes |
| `documentdb-gateway` | `ghcr.io/braccae/postgresql:hard` | `10260` | `127.0.0.2:10260` | `documentdb-gateway/{data,config}` | yes |
| `influx` | `docker.io/influxdb:3-core` | `24534` | `127.0.0.2:24534` | `influx/{data,config}` | no (`centraldb_start_influx`) |
| `mariadb` | `docker.io/mariadb:lts` | `3306` | `/run/mariadb/mysqld.sock` | `mariadb/{data,config}` | no (`centraldb_start_mariadb`) |

## Why `systemd-socket-proxyd` and `127.0.0.2`

- Every external TCP port is bound in the host network namespace by a `db`
  user `.socket` unit restricted to `127.0.0.1` plus the host's private lab,
  OCI VCN, and WARP mesh addresses (`10.8.10.*`, `10.16.0.*`, `10.64.*`) —
  never `0.0.0.0`.
- **PostgreSQL** uses `127.0.0.2:5432` as its private loopback backend for
  `postgres-tcp-proxy.service` so every proxied TCP client hits `pg_hba.conf`'s
  `host ... scram-sha-256` rules and can never inherit `local` `peer` auth.
  Meanwhile, `documentdb-gateway` (which explicitly requires passwordless local
  peer auth and rejects `PGPASSWORD` / password-bearing URLs) connects over the
  bind-mounted Unix socket `/run/postgres` (`0750 db:db`), where `local all
  postgres peer` applies only to the `db` user's mapped uid `999`.
- **DocumentDB Gateway** and **InfluxDB 3 Core** do not listen on Unix domain
  sockets, so their socket proxies forward to private loopback backends on
  `127.0.0.2`.
- **MariaDB** listens only on `/run/mariadb/mysqld.sock` (`skip-networking`)
  with password authentication only (`MARIADB_MYSQL_LOCALHOST_USER` is
  deliberately not enabled) and zero published container ports.

## Rootful cleanup and data safety

Before touching any legacy rootful unit (`/etc/containers/systemd/central_db`),
the role checks whether legacy data exists at
`/var/home/db/appdata/postgres/data19` (or `/var/appdata/mariadb/data` when
MariaDB is enabled) while `%h/appdata/<service>/data` is still empty. If so, it
fails fast without stopping live rootful containers unless
`centraldb_allow_fresh_init=true` is passed.

Once data is migrated into `%h/appdata/<service>/data`, `cleanup-rootful.yml`
stops, disables, and removes all legacy rootful database units, containers,
`systemd-central-db` pod, stale unit/wants symlinks, unit masks, and
`/etc/documentdb-gateway`, then flushes system systemd reloads before starting
the rootless stack.

Pass `-e centraldb_retire_pg19=true` after consolidating any parallel `pg19`
databases (port `5433`) onto `centraldb` (port `5432`) to retire the duplicate
`pg19` user units without deleting `/var/home/db/appdata/pg19`.

## Usage

```bash
ansible-playbook db.yml --limit chuck
ansible-playbook db.yml --limit the-freezer
```
