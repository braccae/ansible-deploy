# Ansible Homelab Deployment

This project contains Ansible playbooks and configurations for deploying a variety of services in a homelab environment. The services are deployed as Podman containers, and the deployment is managed by Ansible.

## Services

The following services are deployed by this project:

*   **Arr Stack**: The *arr media stack (lidarr, prowlarr, radarr, sonarr, bazarr, deemix, caddy, tailscale) on the-freezer.
*   **Auth**: An authentication service based on Authentik.
*   **Backup**: Borgmatic backup configuration and drop-ins.
*   **CentralDB**: Rootless database stack (`roles/centraldb`, `db.yml`) owned by the `db` user with `systemd-socket-proxyd` TCP ingress and `%h/appdata/<service>/{data,config}` storage for PostgreSQL 19 (with DocumentDB gateway), InfluxDB 3 Core, and MariaDB.
*   **Crafty Controller**: Minecraft server manager.
*   **Fanfic**: Fanfiction inbox/subscription stack (AutomatedFanfic, Calibre-Web-NextGen, Dashy, Caddy).
*   **FlareSolverr**: Proxy server to bypass Cloudflare protection.
*   **I2P**: i2p border router.
*   **it-tools**: A collection of useful online tools for developers.
*   **Jellyfin**: Media server.
*   **Matrix**: Tuwunel homeserver with bridges, LiveKit, ntfy, Hookshot, maubot, Unbound and Valkey. maubot uses chuck's central PostgreSQL (`host.containers.internal:5432`) instead of an in-pod postgres.
*   **Matterbridge**: A bridge between a variety of chat protocols.
*   **n8n**: A workflow automation tool.
*   **Nextcloud**: Nextcloud pod (FrankenPHP, Valkey, RabbitMQ, Euro-Office, Postgres, supporting services).
*   **OpenWebUI**: A user-friendly web interface for LLMs.
*   **Proxy**: Caddy reverse proxy with Crowdsec and Cloudflare tunnels. The
    consolidated public proxy is **caddy-public** (a libvirt VM on ping, VLAN
    255, managed by `files/services/proxy/tasks/install-caddy-public.yml`).
    The rootful proxy layouts on the-freezer (pod), chuck (pod) and
    likes-it-cold (standalone Caddy) are **transitional** and stay modelled
    until they are retired - they are not the target state. They run in
    `MODE=prod` with CrowdSec enabled and Vault-backed certificate storage in
    OpenBao (`kv/caddy`); see `files/services/proxy/README.md`.
*   **CrowdSec**: Native security engine + nftables firewall bouncer on the
    bootc hosts (`crowdsec.yaml`); chuck keeps the container engine. See
    `files/services/crowdsec/README.md` for the hub-seeding workaround.
*   **Searx-ng**: A privacy-respecting, hackable metasearch engine.
*   **Technitium**: DNS server.
*   **Trilium Next**: Notes.
*   **Unifi**: The Unifi Network Application (legacy; ping now runs the manually installed UniFi OS Server).
*   **OpenBao**: A secrets management tool (the open-source Vault fork), running rootless on the-freezer with TPM-backed auto-unseal. See `files/services/openbao/README.md`.
*   **Vaultwarden**: An unofficial Bitwarden server implementation.
*   **Webtop / Webtop Alma**: Browser-in-a-container desktops.
*   **Windmill**: An open-source developer platform to build production-grade workflows and UIs from scripts.

### Work in Progress (WIP)

The following services are still under development and may not be fully functional:

*   **Audiomuse-AI**
*   **Changedetection.io**
*   **Feedcord**
*   **Music-Stack**
*   **Ollama**
*   **Shorts-Bot**
*   **Warrior**

## Ansible Roles and Playbooks

The main playbook is `rootless_services.yaml`, which includes the playbooks for each service. The `init.yaml` playbook is used to initialize the servers and install the necessary dependencies.

The project also includes a number of Ansible roles, which are used to configure the services. The roles are located in the `roles/` directory.

## Directory Structure

The directory structure of the project is as follows:

```
.
├── files
│   └── services
│       ├── <service-name>
│       │   ├── config
│       │   ├── quadlets
│       │   └── tasks
├── inventory
├── roles
└── templates
```

*   `files/services`: Contains the quadlet files and Ansible tasks for each service.
*   `inventory`: Contains the Ansible inventory topology (`hosts.yml`).
*   `plugins/vars/openbao_kv.py`: Ansible vars plugin that loads `group_vars/<group>` and `host_vars/<host>` from OpenBao KV v2 (`kv/ansible/group_vars/*` and `kv/ansible/host_vars/*`).
*   `scripts/migrate_vars_to_openbao.py`: Migration and parity-verification script for moving local YAML `group_vars`/`host_vars` files into OpenBao KV v2 (supports `--dry-run` and `--verify`, never prints secret values, refuses to touch `service_tokens`).
*   `roles`: Contains the Ansible roles.
*   `templates`: Contains universal Jinja2 templates that can be reused for multiple services.

## Variables and Secrets (OpenBao KV v2)

Host and group variables are loaded automatically by `plugins/vars/openbao_kv.py`
(enabled in `ansible.cfg` via `vars_plugins_enabled = host_group_vars,openbao_kv`).
This preserves standard Ansible precedence (`host_vars` > `group_vars` > `group_vars/all`)
and nested YAML structures across all playbooks, `ansible-inventory`, and ad-hoc runs.

*   OpenBao paths: `kv/ansible/group_vars/<group>` and `kv/ansible/host_vars/<host>`.
*   Reserved (untouched): `kv/ansible/service_tokens`.
*   Auth/config env vars: `BAO_ADDR`/`VAULT_ADDR` (default `https://openbao.mesh.homelabb.cc`),
    `BAO_TOKEN`/`VAULT_TOKEN` (falls back to `~/.openbao-token`, `~/.vault-token`),
    `BAO_CACERT`/`VAULT_CACERT`, `OPENBAO_KV_MOUNT` (default `kv`),
    `OPENBAO_KV_PREFIX` (default `ansible`), `ANSIBLE_OPENBAO_KV_ENABLED` (default `true`),
    `ANSIBLE_OPENBAO_KV_STRICT` (default `false`; set `true` for live runs that must fail if OpenBao is unreachable).

To migrate local YAML files once authenticated to OpenBao:

```sh
export BAO_ADDR=https://openbao.mesh.homelabb.cc
export BAO_TOKEN=<valid-token>
python3 scripts/migrate_vars_to_openbao.py --source <inventory-dir> --dry-run
python3 scripts/migrate_vars_to_openbao.py --source <inventory-dir>
```

## Templates

Most of the templates in this project do not have the `.j2` extension. This is to allow linters and other tools to continue to work while writing and tweaking the configs.