# pg19

Per-host PostgreSQL 19 for the AlmaLinux bootc hosts: the hardened
`ghcr.io/braccae/postgresql:hard` image as a **rootless Podman container owned by
the `db` user**, with TCP ingress through a **systemd socket proxy** and a
**host-bind-mounted Unix socket**.

Run it with `pg19.yaml`:

```bash
# canary
ansible-playbook pg19.yaml --limit the-freezer

# rollout
ansible-playbook pg19.yaml
```

First initialization needs `pg19_superuser_password` in vaulted host/group vars
(`inventory/` is gitignored). Nothing secret is stored in this role.

### Where the superuser password lives

`inventory/` is gitignored, so the value never enters git. It is stored
ansible-vault encrypted **inline** in the host's vars file, under the same
`pg19_superuser_password` name the role reads (shared values could go to
`inventory/group_vars/all.yml`, host-specific ones to
`inventory/host_vars/<host>.yaml`):

```yaml
# inventory/host_vars/<host>.yaml
pg19_superuser_password: !vault |
          $ANSIBLE_VAULT;1.1;AES256
          ...
```

Encrypt it in place instead of pasting a plaintext value (the prompt reads the
secret from stdin so it is not kept in shell history):

```bash
ansible-vault encrypt_string --stdin-name pg19_superuser_password \
  --vault-password-file "$ANSIBLE_VAULT_PASSWORD_FILE"
```

The vault password is supplied through `ANSIBLE_VAULT_PASSWORD_FILE`
(see `ansible.cfg`); it is never committed. With the value vaulted, the role
needs no change: it still reads `pg19_superuser_password`, on the first
`initdb` and for the deployment checks. Changing the secret later does not
change the database password.

## Design

```
client ──TCP──▶ pg19-tcp.socket (systemd, host netns)
                     │  fd 3
                     ▼
              pg19-tcp-proxy.service (systemd-socket-proxyd)
                     │
                     ▼
       /run/pg19/.s.PGSQL.5432  (bind mount)
                     │
                     ▼
              pg19.service (rootless Podman, db user)
                     │
              /var/home/db/appdata/pg19/data
```

* **No published container port.** The container keeps `Network=pasta` for
  egress only. The TCP listener is created by systemd in the host network
  namespace, so ingress never traverses pasta.
* **The proxy runs on the host, not in the container.** The hardened image is
  `scratch`-based: it has no bash, `ss`, `systemd-socket-proxyd` or systemd, so
  the usual in-container shim cannot run there. A host user unit
  (`pg19-tcp-proxy.service`, owned by `db`) forwards each connection to the
  bind-mounted Unix socket with `systemd-socket-proxyd`.
* **`Accept=no`** (the default) with `Service=pg19-tcp-proxy.service` in the
  socket unit. The proxy has an `ExecStartPre` that waits up to 14 minutes for
  the PostgreSQL socket to exist, so a cold start (first `initdb`) keeps the
  client queued in the listen backlog instead of dropping it.
* **Cold-start tuning**: `TimeoutStartSec=900` on both the container and the
  proxy. The container has no `Restart=` (the socket activation model restarts
  it on the next connection) and the socket has no `FlushPending=`.
* **Rootless mapping**: `UserNS=keep-id:uid=999,gid=999` maps the image's
  `postgres` (999) to the host `db` user, so the persistent data directory and
  the socket directory stay owned by `db` on the host.
* **Hardening**: read-only root filesystem, `DropCapability=ALL`,
  `NoNewPrivileges=true`, a `tmpfs` on `/tmp`, no port publishing.

## Authentication

`pg_hba.conf` is templated into the config directory and passed with
`PG_CONF_HBA_FILE`; every connection uses `scram-sha-256`.

Peer authentication is deliberately **not** used. The TCP proxy runs as `db`,
which inside the container is the `postgres` user, so a `peer` rule would let
anyone who can reach the TCP port in as superuser without a password.

The TCP listener binds only the host's own addresses in the lab LAN
(`10.8.10.0/24`), the WARP mesh (`10.64.0.0/24`) and loopback - never
`0.0.0.0`, so the podman/docker bridges, libvirt and any public interface are
not reachable at all. `pg_hba.conf` uses the same lab network list for its
host rules and keeps `scram-sha-256` everywhere. Because the proxy terminates
TCP and talks to PostgreSQL over the Unix socket, proxied clients appear as
`local` connections to PostgreSQL; the bound addresses are the real network
restriction. When firewalld is running, the role opens `5433/tcp` for the same
lab networks only.

The superuser password is set by `initdb` on the first start only
(`PG_PASSWORD`, delivered from the Podman secret
`pg19_superuser_password`). Changing the secret later does not change the
database password.

## Variables

| Variable | Default | Notes |
| --- | --- | --- |
| `pg19_user` / `pg19_group` | `db` / `db` | Fleet uid/gid 2500. Created if missing. |
| `pg19_uid` / `pg19_gid` | `2500` | Must match an existing user, or the role fails. |
| `pg19_subid_start` / `pg19_subid_count` | `2500000` / `65536` | `uid * 1000`, matching `tasks/init/users.yaml`. |
| `pg19_image` | `ghcr.io/braccae/postgresql:hard` | Hardened variant from braccae/databases. |
| `pg19_auto_update` | `false` | Enable only once the registry tag exists. |
| `pg19_data_dir` | `/var/home/db/appdata/pg19/data` | Persistent cluster. Never removed by the role. |
| `pg19_conf_dir` | `/var/home/db/appdata/pg19/config` | `pg_hba.conf`. |
| `pg19_socket_dir` | `/run/pg19` | Recreated at boot by `/etc/tmpfiles.d/pg19.conf`. |
| `pg19_pg_port` | `5432` | PostgreSQL port inside the container/socket name. |
| `pg19_tcp_addresses` | loopback + host addresses in `pg19_tcp_address_prefixes` | Addresses bound by the TCP ingress socket. |
| `pg19_tcp_address_prefixes` | `10.8.10.`, `10.64.` | Which host addresses count as lab addresses (mirrors `pg19_lab_networks`). |
| `pg19_tcp_port` | `5433` | Host listener port. 5433 avoids the central-db pod on 5432. |
| `pg19_lab_networks` | `10.8.10.0/24`, `10.64.0.0/24` | Allowed in `pg_hba.conf` and opened in firewalld. |
| `pg19_configure_firewalld` | `true` | Open the TCP port for the lab networks when firewalld runs. |
| `pg19_superuser_password` | `""` | Required for a new cluster; put it in vaulted vars. |
| `pg19_settings` | `{}` | Extra `PG_CONF_*` settings, e.g. `shared_buffers: 512MB`. |
| `pg19_verify` | `true` | Run the functional checks after deploying. |

## Host layout

```
/var/home/db/.config/containers/systemd/pg19.container
/var/home/db/.config/systemd/user/pg19-tcp.socket
/var/home/db/.config/systemd/user/pg19-tcp-proxy.service
/var/home/db/appdata/pg19/data          # PGDATA, mode 0700, db:db
/var/home/db/appdata/pg19/config/pg_hba.conf
/run/pg19                              # Unix socket, mode 0750, db:db
/etc/tmpfiles.d/pg19.conf
```

Host clients connect over the Unix socket as a member of the `db` group (or as
`db` itself), or over TCP with a database password:

```bash
psql -h /run/pg19 -U postgres
psql -h 127.0.0.1 -p 5433 -U postgres
```

## Verification

The role checks the socket file, the TCP listener, the container's
`PortBindings`/`keep-id` annotation/read-only root, and runs `psql` from a
throwaway container over both the Unix socket and the TCP proxy.

Manual checks:

```bash
sudo -u db -H sh -c 'cd /tmp && systemctl --user status pg19-tcp.socket pg19.service'
sudo -u db -H sh -c 'cd /tmp && podman inspect pg19 --format "{{.HostConfig.PortBindings}} {{.HostConfig.Annotations}}"' # no ports, keep-id
journalctl --user-unit=pg19.service -n 50   # as db
```

## Notes for the owner

* `ghcr.io/braccae/postgresql:hard` is the documented hardened tag, but the
  braccae/databases CI currently fails at the push step, so the tag may not be
  in the registry yet. Load the image on the host (or fix the workflow) before
  running; `pg19_auto_update` stays `false` until then.
* The role does not touch the central-db pod, existing PostgreSQL packages,
  sshd, or any application configuration.
* Port `5433` is a default because the central-db pod owns `5432`. The
  listener binds only the host's lab addresses and loopback, `pg_hba.conf`
  host rules and the firewalld rich rules allow only the lab LAN and mesh,
  and PostgreSQL still requires a password (`scram-sha-256`).
