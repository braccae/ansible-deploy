# Matrix stack (rootless Podman Quadlet pod)

Tuwunel homeserver with bridges, LiveKit, ntfy, Hookshot, maubot, Unbound and
Valkey, running rootless as user `apps` on chuck.

## Layout

```
files/services/matrix/
├── README.md
├── quadlets/
│   ├── matrix.pod
│   ├── tuwunel.container
│   ├── valkey.container
│   ├── unbound.container
│   ├── ntfy.container
│   ├── hookshot.container
│   ├── maubot.container
│   ├── mautrix-discord.container
│   ├── mautrix-gmessages.container
│   ├── eturnal.container
│   ├── livekit.container
│   └── lk-jwt.container
└── tasks/
    └── install.yaml
```

Runtime configuration (`tuwunel.toml`, `livekit.yaml`, `ntfy/server.yml`,
`unbound.conf`, maubot `config.yaml`, bridge configs) lives in
`/var/home/apps/appdata/matrix/` and is not managed by this repo.

## Database

The stack has **no in-pod PostgreSQL container**. maubot uses the central
PostgreSQL on chuck (`central-db.pod`, `systemd-postgres`, published on
`0.0.0.0:5432`):

- Role: `matrix`
- Database: `matrix` (owner `matrix`)
- Password: `matrix.secrets.POSTGRES_PASSWORD` in the gitignored inventory
  (the same value the `Ensure Matrix database user` task applies).
- Ansible provisions the role and database idempotently through the host's
  `/run/postgres` socket, with the centraldb admin credentials
  (`central_db.secrets.POSTGRES_ROOT_PASS`), following the same pattern as
  auth, n8n, nocodb and shorts.
- The maubot connection string is always TCP via the pod's host gateway:

  ```
  postgresql://matrix:<password>@host.containers.internal:5432/matrix
  ```

  Never use `localhost`, `127.0.0.1` or a bind-mounted Unix socket: inside the
  rootless pod those refer to the pod itself, not chuck. `host.containers.internal`
  resolves to `169.254.1.2` in the `matrix` pod and reaches the central
  PostgreSQL listener on `:5432`.

maubot's config lives at `/var/home/apps/appdata/matrix/maubot/config.yaml`
(mode `0600`, owned by `apps`). The old in-pod postgres quadlet
(`/var/home/apps/.config/containers/systemd/matrix/postgres.container`), its
podman secret and its data directory under
`/var/home/apps/appdata/matrix/postgres/` were retired after backing up the
pod data.

### Data ownership

- **maubot**: its room/client state was migrated from
  `/var/home/apps/appdata/matrix/maubot/maubot.db` (SQLite) into the central
  `matrix` database. The SQLite files are kept for reference/rollback.
- **mautrix-discord / mautrix-gmessages**: stay on `sqlite3-fk-wal` under
  their appdata directories; they were not migrated.
- **Tuwunel**: stays on its local RocksDB store.

## Healthchecks

Podman healthchecks are declared in the quadlets (`HealthCmd`,
`HealthInterval`, `HealthTimeout`, `HealthRetries`, `HealthStartPeriod`).
`podman ps` should show every container in the pod as `Up ... (healthy)`.
