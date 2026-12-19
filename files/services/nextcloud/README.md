# Nextcloud (rootless Podman Quadlet pod)

Nextcloud **35.0.4** migrated from Nextcloud AIO (Docker) to a rootless Podman
Quadlet pod managed by Ansible. The data directory stays at the AIO-compatible
container path: host `/var/srv/nextcloud/data` (btrfs subvolume
`@ncdata-podman`) mounted at `/mnt/ncdata` in the app container, so no SQL path
rewrite is needed.

## Layout

```
files/services/nextcloud/
├── README.md
├── config/
│   └── nextcloud.caddyfile            # nc-dev / office-dev staging vhosts
├── quadlets/
│   ├── nextcloud.pod                 # publishes 127.0.0.1:8080, 8088, 9205, 7867
│   ├── nextcloud-app.container       # ghcr.io/braccae/nextcloud:35, FrankenPHP :8080
│   ├── nextcloud-valkey.container    # valkey 8-alpine, :6379, named volume
│   ├── nextcloud-rabbitmq.container  # rabbitmq 4-alpine, :5672, named volume
│   ├── nextcloud-eurooffice-docservice.container   # cluster-docs 9.3.7, :8000
│   ├── nextcloud-eurooffice-converter.container    # cluster-docs 9.3.7
│   ├── nextcloud-eurooffice-proxy.container        # nginx front, :8088 in pod
│   ├── nextcloud-eurooffice-schema-init.container  # cluster-utils 9.3.7, one-shot
│   ├── nextcloud-notify-push.container             # :7867
│   ├── nextcloud-imaginary.container               # :9000
│   ├── nextcloud-whiteboard.container              # :3002
│   ├── nextcloud-clamav.container                  # :3310
│   ├── nextcloud-exporter.container                # :9205
│   ├── nextcloud-cron.service       # podman exec systemd-nextcloud-app php cron.php
│   └── nextcloud-cron.timer         # every 5 min, DISABLED until Phase 3
└── tasks/
    ├── install.yaml
    └── storage.yaml                  # btrfs subvolume, fstab/mount, SELinux, sysctl
```

`nextcloud-cron.service`/`.timer` are copied to `~/.config/systemd/user/`; the
rest go to `~/.config/containers/systemd/nextcloud/`.

## Wiring

`rootless_services.yaml` includes this service on `likes-it-cold`. The install
task expects the same variables as n8n:

| Variable | Meaning |
| --- | --- |
| `user` | Rootless service user: `nextcloud` (uid/gid 2900) |
| `uid`, `gid` | ids from the `service_users` entry |
| `nextcloud_data_dir` | optional, defaults to `/var/srv/nextcloud/data` |
| `nextcloud_start` | optional, defaults to `false` (pod not started until cutover) |

The `nextcloud` service user (uid/gid 2900, linger enabled) is registered in
`inventory/group_vars/all.yml` under `service_users`.

## Open values (CHANGE_ME)

### Owner decisions

- ~~Rootless user~~: resolved - `nextcloud`, uid/gid 2900. The task and
  quadlets still take `user` as a variable, exactly like the other services.
- ~~Target host~~: resolved - `likes-it-cold`.
- **Domain**: `<domain>` in `config/nextcloud.caddyfile` (e.g. `pants.place`).

### Secrets

- Central Postgres host/db/user/password for Nextcloud.
- Central Postgres (18) host/db/user/password for Euro-Office.
- Valkey `requirepass` password (shared by Nextcloud, notify_push).
- RabbitMQ default user/password and vhost (leading `/`).
- Nextcloud admin user/password (first install only; remove afterwards).
- Whiteboard JWT secret.
- Exporter user + app password.
- Trusted domain / overwrite host.

Prefer `Secret=...,type=env` (podman secrets) over plain `Environment=` for
all of these at cutover; the current `CHANGE_ME_*` entries are placeholders.

### Images

- `ghcr.io/braccae/nextcloud:35` floats on the major channel; target is
  35.0.4 - pin a tag/digest before cutover.
- Euro-Office `cluster-docs`/`cluster-utils` 9.3.7: role entrypoints
  (`docservice`, `converter`, `proxy`) and env names must be confirmed against
  the image docs.
- `notify_push` and `whiteboard` image names/tags are unconfirmed.
- `imaginary`, `clamav`, `rabbitmq`, `valkey`, `exporter` use upstream tags.

### Euro-Office

- Custom Microsoft school fonts: uncomment the font volume in the docservice
  quadlet and place the `.ttf` files in `%h/appdata/nextcloud/fonts`.
- `nextcloud-eurooffice-schema-init.container` applies
  `/schema/createdb.sql` after a `pg_isready` loop; the `eurooffice` database
  and user must already exist in Postgres.

## Design notes

- **User namespace**: `UserNS=keep-id:uid=33,gid=33` is set on
  `nextcloud.pod`, not on `nextcloud-app.container`. Podman rejects
  `--userns` on a container that joins a pod
  (`cannot set user namespace mode when joining pod`), so the pod carries it.
  The data volume has no `:U`/`:Z`.
- **Cron**: the timer has an `[Install]` section but `install.yaml` never
  enables or starts it. It stays stopped until the Phase 3 cutover
  (`systemctl --user enable --now nextcloud-cron.timer`).
- **Container name**: no `ContainerName=` is set, so Quadlet generates
  `systemd-nextcloud-app`; the cron unit execs that name.
- **Ports**: only 8080, 8088, 9205 and 7867 are published on loopback.
  Everything else stays inside the pod network namespace.
- **Storage**: `tasks/storage.yaml` ensures the `@ncdata-podman` btrfs
  subvolume on `/dev/mapper/cached-data_main` (temporary `subvolid=5` mount),
  the fstab entry
  `UUID=<uuid> /var/srv/nextcloud/data btrfs defaults,subvol=@ncdata-podman 0 0`,
  the mount, `nextcloud:nextcloud` 0750 ownership, the `container_file_t`
  fcontext for `/var/srv/nextcloud(/.*)?` plus restorecon, and asserts
  `vm.max_map_count >= 262144` (the host already has 1048576). It was applied
  by hand on likes-it-cold, so these tasks are no-ops there.

## Local validation

Quadlet files are not plain systemd units, so `systemd-analyze verify` is run
on the units generated by Podman's own generator:

```sh
# generate units from the quadlets (Jinja-free; dummy dirs only)
mkdir -p /tmp/opencode/nc-gen
QUADLET_UNIT_DIRS=$PWD/files/services/nextcloud/quadlets \
  /usr/lib/systemd/user-generators/podman-user-generator \
  /tmp/opencode/nc-gen /tmp/opencode/nc-gen /tmp/opencode/nc-gen

# verify generated units and the hand-written timer/service
systemd-analyze verify /tmp/opencode/nc-gen/*.service
systemd-analyze verify files/services/nextcloud/quadlets/nextcloud-cron.service \
  files/services/nextcloud/quadlets/nextcloud-cron.timer

# task and Caddy syntax
yamllint files/services/nextcloud/tasks/install.yaml \
  files/services/nextcloud/tasks/storage.yaml
ansible-playbook --syntax-check rootless_services.yaml
caddy validate --config files/services/nextcloud/config/nextcloud.caddyfile
```

`systemd-analyze verify` reports `podman-user-wait-network-online.service` as
missing on machines that do not ship Podman's user units; that is an
environment warning, not a unit error.
