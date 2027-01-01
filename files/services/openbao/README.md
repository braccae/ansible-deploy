# OpenBao rollout plan

OpenBao (the open-source Vault fork, <https://openbao.org>) becomes the
homelab's secrets manager: one server on `the-freezer`, one agent per host, and
the SSH secrets engine for SSH access.

This document is the plan plus the record of the rollout. Decisions that need
the owner are listed at the end; nothing in this directory makes a
secret-bearing decision on its own.

## Owner answers (recorded 2026-12-20, updated 2026-12-21)

| Item | Owner answer | State in this increment |
| --- | --- | --- |
| TLS ingress | `caddy-public` at `openbao.mesh.homelabb.cc` is approved, **end-to-end TLS** (no plaintext LAN hop), public issuer (ACME) | The Caddy vhost is wired behind `openbao_ingress_enabled` (default false, in `files/services/proxy/config/caddy-public/caddyfile.d/50-mesh.caddyfile`) and an optional backend CA install. It stays off until the server is initialized; the OpenBao listener TLS is wired but off while it is loopback-only |
| Host sshd auth | Switch to `TrustedUserCAKeys` signed by the OpenBao SSH CA is approved (**signed certificates**) | Staged: drop-in is installed and validated with `sshd -t` only when enabled, and the reload is a separate switch. Existing key/password auth is never disabled |
| Agent | Runs on **every host, rootless** | Agent quadlet and tasks now run rootless as the `vault` user; still gated off until AppRole credentials exist |
| Storage | Owner prefers the **Postgres instance** over Raft so it is covered by Postgres backups | **Cut over to the local pg19 on 2026-12-21**: dedicated `openbao` role/database, connection URL in a Podman secret, Raft stanza removed. The server starts on PostgreSQL, still uninitialized and sealed. pg19 backups are still the owner's next step. Details below |

## What exists today (checked 2026-12-21)

Read-only checks against the live hosts and the repo:

* OpenBao 2.7.4 runs on `the-freezer` as the dedicated rootless user `vault`
  (Quadlet under `/var/lib/vault/.config/containers/systemd`). It is
  **initialized and unsealed** (2026-12-21) with **PostgreSQL storage** on the
  local pg19 (`127.0.0.1:5433`, table `openbao_kv_store` created by OpenBao).
  The listener serves **TLS on `10.8.10.237:8200`** (homelab internal CA, see
  below), and the seal is the `static` TPM-backed auto-unseal
  (`seal_type=static`).
* The **JWT auth method** is enabled for Cloudflare Access (`jwt/` mount,
  `jwks_url` and `bound_issuer` for the `leo-banjo` team, two machine roles
  bound to the Access service token client IDs; see "External access" below).
* `the-freezer` has a TPM 2.0 (`tpm_crb`): `/dev/tpm0` is `tss:root 0660` and
  `/dev/tpmrm0` (the resource manager) is `root:tss 0660`. The host runs
  systemd 257, whose `systemd-creds` can encrypt to the TPM
  (`systemd-analyze has-tpm2` reports `yes`). Secure Boot is disabled.
* `vault`'s subordinate UID/GID range is `2802000:65536` (uid 2802 * 1000),
  migrated from the old `2300000` range that collided with `auth` with
  `podman system migrate` (2026-12-21).
* `sshd` on the hosts in scope is public-key only (`ping` also allows
  passwords). Since 2026-12-21 it also trusts the OpenBao SSH user CA
  (`TrustedUserCAKeys`) on `the-freezer`, `likes-it-cold`, `chuck`, `larry`
  and `ping`; existing key auth is still enabled everywhere as the fallback.
* `the-freezer` also runs the central Postgres (`pgvector/pgvector:pg17`, as
  the rootful `systemd-postgres` container) and the rootful proxy as Podman
  quadlets. It is the only host with central services.
* The per-host PostgreSQL 19 (`pg19` role, rootless under the `db` user) is
  live on `the-freezer`: Unix socket `/run/pg19`, TCP `127.0.0.1:5433`, data in
  `/var/home/db/appdata/pg19/data`. Its hardened image has `psql` but **no
  `pg_dump`**, and the host has no Postgres client.
* Borgmatic on `the-freezer` has `/etc/borgmatic.d/postgres_core.yaml` (dumps
  every database from the central Postgres), `auth.yaml` and `20-nocodb.yaml`.
  There is **no backup configuration for pg19**.
* `files/services/vault/` (the legacy HashiCorp Vault service) has been
  removed; see "Legacy Vault service" below.

## Architecture

```
                 mesh.homelabb.cc (public CA cert)
 users/browsers ───────────────► caddy-public (ping, 10.8.255.10)
  ephemeral clients                  │  reverse_proxy (end-to-end TLS)
 (GitHub runners,                    ▼
  Workers) ──► Cloudflare Access ─► OpenBao server (the-freezer, 10.8.10.237:8200)
                                      ▲
                                      │  AppRole + template rendering
                       OpenBao agent on each host (rootless, vault user)
```

## Storage backend

### What OpenBao 2.7 supports (verified 2026-12-20)

The PostgreSQL physical storage backend is supported and documented at
<https://openbao.org/docs/configuration/storage/postgresql>:

* **Production ready** in 2.7, with paginated lists and transactional storage.
  Minimum PostgreSQL 9.5; legacy upsert support was dropped in 2.4.
* **HA and horizontal scalability** are supported as of **2.7.0**
  (`ha_enabled = true`, an `openbao_ha_locks` table, and `cluster_addr` plus a
  listener `cluster_address` for read-enabled standbys). One active writer;
  standbys can serve reads (`disable_standby_reads` turns that off).
* OpenBao creates `openbao_kv_store` and `openbao_ha_locks` itself when the
  database role may CREATE. `skip_create_table = true` is for a restricted
  role with the DDL applied by hand.
* **Backup caveat**: there is no `bao operator` snapshot API for this
  backend. Back it up with PostgreSQL tooling - `pg_dump` (logical,
  per-database), `pg_basebackup`/WAL archiving (physical, PITR), or the
  database's own snapshots. Restore while OpenBao is stopped. The audit log
  lives outside the database, and the **barrier seal key is not in the
  database**: a dump without the unseal/seal key cannot be restored into a
  usable server. The TPM credential (and the owner's offline key copy) must be
  in the same backup scope.
* Raft instead has `bao operator raft snapshot save`, a built-in consistent
  snapshot; Raft data directories must never be copied directly.

### Which Postgres is backed up

* **Central Postgres** (`systemd-postgres` on `the-freezer`, also reachable on
  the `central-db` address): backed up. `/etc/borgmatic.d/postgres_core.yaml`
  dumps all of its databases to Borg with `pg_dump`.
* **Per-host pg19** (`127.0.0.1:5433` on `the-freezer`): **not backed up**.
  No borgmatic config references it, and neither the image nor the host has a
  `pg_dump` binary.

So the instance that already has real Postgres backups is the central one -
and it is explicitly out of scope for OpenBao: this rollout never touches the
central Postgres VM, its container or its data. Using it would also put secrets
infrastructure on the shared database that every other service uses.

### Decision (applied 2026-12-21)

* **PostgreSQL on the local pg19 is the live backend.** The owner chose it over
  Raft; the server was still uninitialized, so the cutover was a config change,
  not a data migration. `openbao_storage_backend: postgresql` is the default in
  `openbao.yaml`; `server.hcl` renders the `storage "postgresql"` stanza, the
  Quadlet passes the whole connection URL from a Podman secret as
  `BAO_PG_CONNECTION_URL` (a supported environment variable), and the data and
  snapshot volumes are only mounted for Raft.
* **Role, database and secret** were created on the-freezer: `openbao` owns the
  `openbao` database on pg19 (`127.0.0.1:5433`), and the URL
  `postgresql://openbao:...@127.0.0.1:5433/openbao?sslmode=disable` lives in the
  `vault` user's Podman secret `openbao_pg_connection`. The bootstrap SQL is
  `config/postgres-init.sql`. The role can create its own tables, so
  `openbao_kv_store` was created by OpenBao at first start.
* **The secret is never a repo value.** `openbao_pg_connection_url` may be set
  in vaulted vars to create or rotate the secret; when it is unset the role
  requires the secret to already exist on the host (as it does now).
* **Backups are still missing.** pg19 is not dumped today; the owner said
  backups come later. Give pg19 a dump of its own: the hardened image has no
  `pg_dump`, so use a matching client container (or install a 19 client on the
  host):
  ```sh
  podman run --rm --network host -e PGPASSWORD -i docker.io/library/postgres:19 \
    pg_dump -h 127.0.0.1 -p 5433 -U openbao -Fc openbao > openbao.dump
  # restore with OpenBao stopped, into an empty database:
  # podman run --rm --network host -e PGPASSWORD -i docker.io/library/postgres:19 \
  #   pg_restore -h 127.0.0.1 -p 5433 -U openbao -d openbao --clean --if-exists < openbao.dump
  ```
  The matching borgmatic stanza (needs a systemd credential `openbao_pg` and a
  `postgres:19` client image):
  ```yaml
  postgresql_databases:
    - name: openbao
      hostname: 127.0.0.1
      port: 5433
      username: openbao
      password: "{credential systemd openbao_pg}"
      format: custom
      pg_dump_command: "podman run --rm --network host -e PGPASSWORD -i docker.io/library/postgres:19 pg_dump"
  ```
* If the owner later wants to move an initialized server between backends, use
  `bao operator migrate` with `storage_source`/`storage_destination` stanzas
  (documented by OpenBao); it is not needed while the server is uninitialized.

### Raft snapshots to Borg

`config/backup-raft.yaml` is installed as `/etc/borgmatic.d/openbao.yaml` when
`openbao_backup_enabled` is true and storage is Raft. A borgmatic
`before: configuration` hook runs
`bao operator raft snapshot save /openbao/snapshots/openbao.snap` through the
`vault` user manager, the snapshot directory (`/var/appdata/openbao/snapshots`,
mounted into the container) is archived by Borg, and a post hook deletes it.
Snapshots are encrypted by the barrier; keep the TPM-sealed credential and the
offline seal key copy in the same backup scope. It is gated off until the
server is initialized, because a sealed server cannot take a snapshot. The
`{vault_helper}` constant is in `files/services/backup/config/common.yaml`, so
deploy the backup service as well when enabling this.

## TLS and caddy-public ingress

Rules: OpenBao must never serve plaintext off loopback, and tokens/secrets
must not cross the LAN in the clear. The owner approved end-to-end TLS through
`caddy-public` at `openbao.mesh.homelabb.cc`.

* `caddy-public` already terminates public TLS for `*.mesh.homelabb.cc`
  (Cloudflare DNS-01, the public ACME issuer). The `openbao.mesh.homelabb.cc`
  vhost in
  `files/services/proxy/config/caddy-public/caddyfile.d/50-mesh.caddyfile` is
  now rendered only when `openbao_ingress_enabled=true`; the disabled branch
  keeps the commented example.
* The hop from `caddy-public` to `the-freezer` is also TLS: OpenBao's listener
  serves TLS on `10.8.10.237:8200` and Caddy proxies to
  `https://10.8.10.237:8200`. `server.hcl` supports this through
  `openbao_tls_disable=false` plus cert/key paths, and the listener address is
  a variable (`openbao_listen_address`, default `127.0.0.1:8200`);
  `install-server.yaml` copies the controller-side cert/key into the server
  config directory.
* Certificate choice for the LAN hop (owner input):
  1. A publicly trusted certificate for `openbao.mesh.homelabb.cc` on
     `the-freezer` (Let's Encrypt DNS-01 needs the Cloudflare token there), or
  2. a certificate from a small homelab internal CA, with its CA certificate
     given to Caddy via `tls_trusted_ca_certs`. The proxy role installs it from
     `openbao_backend_tls_ca_src` to `openbao_backend_tls_ca` when the vhost is
     enabled.

### Ingress status (2026-12-21)

Steps 1-4 below were done live on 2026-12-21, and the Cloudflare Access JWT
side was configured on 2026-12-21 as well (see "External access" below);
step 5 is still blocked on the network.

1. ~~Initialize OpenBao~~ (done). Cloudflare Access for the hostname is **not**
   configured yet - the hostname has no public DNS record, so it is not
   publicly reachable, but do not add one before Access exists.
2. ~~Get a certificate for the listener~~ (done): homelab internal CA plus a
   server certificate with
   `subjectAltName=DNS:openbao.mesh.homelabb.cc,IP:10.8.10.237,IP:127.0.0.1`.
   Material lives root-only in `/root/openbao-seal-backup/tls/` on the
   automation host.
3. ~~Set `openbao_tls_disable=false`,
   `openbao_listen_address=10.8.10.237:8200`,
   `openbao_cluster_listen_address=10.8.10.237:8201`~~ (done live). **These
   live in the-freezer's inventory vars; the play defaults are still
   loopback/plaintext, so a run without them would move the listener back.**
4. ~~Set `openbao_ingress_enabled=true` for the caddy-public play~~ (done
   live on caddy-public: vhost added, CA at `/data/openbao-ca.pem` inside the
   container, `caddy validate` and reload).
5. **Blocked**: verify `https://openbao.mesh.homelabb.cc` from a mesh client
   and that `http://10.8.10.237:8200` is not reachable. The plaintext check
   passes (`Client sent an HTTP request to an HTTPS server`), but the vhost
   cannot reach the backend yet: the UniFi gateway filters
   `caddy-public -> the-freezer:8200` (Caddy logs `dial tcp
   10.8.10.237:8200: i/o timeout`, and SSH from caddy-public to the-freezer is
   blocked too), and there is no Technitium record for
   `openbao.mesh.homelabb.cc`. Both are owner-side network changes.

## External access: Cloudflare Access + JWT auth

Goal: ephemeral clients (GitHub Actions runners, Cloudflare Workers) must be
able to get short-lived OpenBao tokens without a long-lived AppRole secret ID
stored in CI.

### Design (owner's suggestion, verified against OpenBao 2.7)

```
client ──► Cloudflare Access (service token or SSO)
              │  validates the caller, adds Cf-Access-Jwt-Assertion
              ▼
        caddy-public (openbao.mesh.homelabb.cc)
              │  passes Cf-Access-Jwt-Assertion through
              ▼
        OpenBao JWT auth method
              │  verifies RS256 signature against Access JWKS
              │  iss == https://leo-banjo.cloudflareaccess.com
              │  aud == the Access application AUD
              │  common_name bound per client
              ▼
        short-lived token (15m, max 1h) with a least-privilege policy
```

* **Access JWKS**: `https://leo-banjo.cloudflareaccess.com/cdn-cgi/access/certs`
  (rotated by Cloudflare; keys are selected by `kid`). No static keys are
  stored in OpenBao.
* **Claims**: Access application tokens carry `aud` (application AUD tag),
  `iss` (team domain), `type` (`app` or `org`), `sub` and `exp`; service
  tokens additionally carry `common_name` (the `CF-Access-Client-Id`) and an
  empty `sub`. Human SSO tokens carry `email` instead of `common_name`.
* **Roles**: one JWT role per machine client, each bound to the shared
  OpenBao Access application AUD and to its own `common_name`, with
  `token_ttl=15m`, `token_max_ttl=1h`, `token_no_default_policy=true`, and a
  policy that contains only the paths that client needs. No shared role
  between runners and Workers.
* **Header path**: Access injects `Cf-Access-Jwt-Assertion` on every request
  to the protected hostname, and Caddy passes it through unchanged. OpenBao's
  JWT login does **not** read that header: `POST /v1/auth/jwt/login` takes the
  assertion in the body (`jwt=`). The assertion therefore has to move from the
  header into the body at the caller (or a tiny bridge):
  1. the client reads `Cf-Access-Jwt-Assertion` and posts it as `jwt`;
  2. a small Worker does the same on the client's behalf;
  3. the client presents a JWT it obtained itself (the `CF_Authorization`
     cookie value).
  No automatic header rewrite is configured in Caddy today.
* Access has one service token per client (`openbao-github-runners`,
  `openbao-workers`), so a leaked token is scoped and revocable in Cloudflare
  without touching OpenBao.

### Applied configuration (2026-12-21)

Real values, all non-secret. The service token **secrets** are not in the
repo and were not needed to configure OpenBao:

| Item | Value |
| --- | --- |
| Team domain / `bound_issuer` | `https://leo-banjo.cloudflareaccess.com` |
| `jwks_url` | `https://leo-banjo.cloudflareaccess.com/cdn-cgi/access/certs` |
| Access application | `OpenBao` |
| Application AUD | `75690fe9168b0043fa055a60cec1a02de2f86df3b4ec10e048c669aee75d15e9` |
| Service token `openbao-github-runners` | client_id `a73099f614bac708ec762c39402266ed.access` |
| Service token `openbao-workers` | client_id `7d79742d5018956a936ce4f70df99a4d.access` |

`openbao_external_access_configure` is now `true` in `openbao.yaml` and the
play carries the values above. `tasks/configure-external-access.yaml` (with
`tasks/configure-external-client.yaml` per client) enables the `jwt/` mount
only when missing, writes `auth/jwt/config` only when `jwks_url`/`bound_issuer`
differ, and writes each policy/role only when its content or bindings differ.
It runs as the `vault` user with `XDG_RUNTIME_DIR=/run/user/2802` and needs
`openbao_token` (root/sudo on the auth mount) - never commit it.

One JWT role and policy per machine client, no shared role:

| Client | JWT role | Policy | Bound `common_name` |
| --- | --- | --- | --- |
| GitHub runners | `github-runners` | `openbao-github-runners` | `a73099f614bac708ec762c39402266ed.access` |
| Workers | `workers` | `openbao-workers` | `7d79742d5018956a936ce4f70df99a4d.access` |

Each role binds the shared application `aud`, uses `common_name` as
`user_claim`, `token_ttl=900` (15m), `token_max_ttl=3600` (1h) and
`token_no_default_policy=true`. The policies start with token self-lookup and
self-renew only; per-client paths are added narrowly when a client needs them
(the commented examples in `config/policies/external-jwt.hcl`).

Verified on the-freezer on 2026-12-21 by reading back `auth list`,
`auth/jwt/config`, both roles and both policies; no token or secret was
printed. A real login still needs a service token secret, which is
deliberately not in the repo.

* The Caddy block and the Access application stay owner-gated (see above).

## Authentik identity: OIDC for people, JWT for service accounts

Goal: people log in to OpenBao with their Authentik account, and machines
(service accounts) get short-lived OpenBao tokens from an Authentik-issued
JWT. This is additive: the Cloudflare Access JWT mount (`jwt/`), the SSH CA and
the agents are unchanged.

### Design

```
 people (local or remote)                       machines / service accounts
        │                                                 │
        │  browser: OpenBao UI or `bao login -method=oidc` │  POST /application/o/token/
        ▼                                                 │  grant_type=client_credentials
  Authentik OIDC provider "openbao"                        │  client_id=<provider>, username=<svc>,
   issuer .../application/o/openbao/                       │  password=<app password>, scope=profile
        │  claims: preferred_username, groups              ▼
        ▼                                          Authentik OAuth2 provider "openbao-m2m"
  OpenBao auth mount oidc/                           issuer .../application/o/openbao-m2m/
   role per Authentik group                           │  signed JWT: iss, aud=<client ID>, sub=<username>
   bound_claims groups -> policy                     ▼
                                              OpenBao auth mount jwt-authentik/
                                               role per machine client
                                               bound aud + sub -> policy
```

Owner decisions encoded here:

* **Humans bind the username claim (`preferred_username`), never the email.**
  Emails are changeable in Authentik; usernames are deliberately locked down
  (Nextcloud depends on them). A username change therefore only affects
  display, never authorization.
* **Authorization is by Authentik group** (`groups` claim -> one OpenBao
  policy per group). Adding a group later is one entry in
  `openbao_authentik_groups`.
* **Machines are Authentik service accounts** using the OAuth2
  `client_credentials` grant: the client sends the provider's client ID, the
  service account username and its **app password** (no LDAP). Authentik
  returns a signed JWT; OpenBao validates it on a **separate** JWT mount
  (`jwt-authentik`), because the Access mount has a different issuer and JWKS.
  Each role binds `aud` (the provider client ID) and `sub` (the service
  account, subject mode "username").
* Remote users still go through Cloudflare Access and then do the OIDC login
  (double auth is accepted). The optional human JWT role bound to the Access
  email claim is **not** implemented - it is a possible follow-up.

### OpenBao side

Vars in `openbao.yaml` (the Authentik identity switches are on; the other
OpenBao sections keep their own gates):

| Group | Var | Meaning |
| --- | --- | --- |
| OIDC | `openbao_authentik_oidc_configure` | enable `oidc/` and write config + roles |
| OIDC | `openbao_authentik_oidc_discovery_url` | Authentik issuer, `https://auth.homelabb.cc/application/o/openbao/` |
| OIDC | `openbao_authentik_oidc_client_id` | provider client ID (not secret) |
| OIDC | `openbao_authentik_oidc_client_secret` | **secret**: vaulted var or `OPENBAO_AUTHENTIK_OIDC_CLIENT_SECRET` |
| OIDC | `openbao_authentik_oidc_default_role` | role preselected in the UI (`admin`, bound to Authentik group `admin`; other users pick their own role) |
| OIDC | `openbao_oidc_user_claim` | `preferred_username` |
| OIDC | `openbao_oidc_scopes` | `openid`, `profile`, `email`, `groups` |
| OIDC | `openbao_oidc_allowed_redirect_uris` | UI callback plus `http://localhost:8250/oidc/callback` |
| OIDC | `openbao_oidc_token_ttl` / `_max_ttl` | 15 min / 1 hour |
| OIDC | `openbao_authentik_groups` | list of `{name, policy, paths?}`: Authentik group -> policy |
| M2M | `openbao_authentik_m2m_configure` | enable `jwt-authentik/` and write config + roles |
| M2M | `openbao_authentik_m2m_discovery_url` / `_bound_issuer` | Authentik M2M issuer |
| M2M | `openbao_authentik_m2m_client_id` | provider client ID (the `aud` value) |
| M2M | `openbao_authentik_m2m_clients` | list of `{name, sub, policy, paths?}`: one per Authentik service account |
| M2M | `openbao_authentik_m2m_token_ttl` / `_max_ttl` | 15 min / 1 hour |
| Plugins | `openbao_plugins` | list of `{type, name, image}`: pinned OCI artifacts pulled by `plugin_auto_download` (`auth ldap`, `auth radius`) |
| LDAP | `openbao_authentik_ldap_configure` | enable `ldap/` and write config + group mappings |
| LDAP | `openbao_authentik_ldap_bind_password` | **secret**: vaulted var or `OPENBAO_AUTHENTIK_LDAP_BIND_PASSWORD` |
| LDAP | `openbao_authentik_ldap_url` / `_binddn` / `_userdn` / `_userattr` / `_groupdn` / `_groupattr` / `_groupfilter` | non-secret LDAP connection and search settings |
| LDAP | `openbao_authentik_ldap_groups` | list of `{name, policy}`: Authentik LDAP group `cn` -> OpenBao policy |
| LDAP | `openbao_authentik_ldap_config_force` | rewrite config after rotating the bind password |
| RADIUS | `openbao_authentik_radius_configure` | enable `radius/` and write config + user mappings |
| RADIUS | `openbao_authentik_radius_secret` | **secret**: vaulted var or `OPENBAO_AUTHENTIK_RADIUS_SECRET` |
| RADIUS | `openbao_authentik_radius_host` / `_port` / `_nas_identifier` | `10.8.10.61`, `18120`, `openbao` |
| RADIUS | `openbao_authentik_radius_users` | list of `{name, policy}`: RADIUS username -> OpenBao policy (RADIUS has no groups) |
| RADIUS | `openbao_authentik_radius_config_force` | rewrite config after rotating the shared secret |

Task files (all need `openbao_token` with sudo on the auth mounts, never
committed):

* `tasks/configure-authentik-oidc.yaml` enables `oidc/` when missing, writes
  `auth/oidc/config` (`oidc_discovery_url`, client ID/secret, `default_role`)
  only when a non-secret field differs (the secret cannot be read back, so a
  rotation sets `openbao_authentik_oidc_config_force=true` once), and then
  includes `tasks/configure-authentik-group.yaml` per group: policy from
  `config/policies/authentik-human.hcl`, role from
  `config/oidc-role-human.json`.
* `tasks/configure-authentik-m2m.yaml` enables `jwt-authentik/`, writes its
  `oidc_discovery_url` and `bound_issuer`, and includes
  `tasks/configure-authentik-machine.yaml` per client: policy from
  `config/policies/authentik-machine.hcl`, role from
  `config/jwt-authentik-role.json`.
* `tasks/configure-authentik-ldap.yaml` enables `ldap/`, installs the public
  Authentik LDAP certificate (`config/authentik-ldap-ca.crt`), writes
  `auth/ldap/config` (bind password over stdin), and includes
  `tasks/configure-authentik-ldap-group.yaml` per entry in
  `openbao_authentik_ldap_groups`.
* `tasks/configure-authentik-radius.yaml` enables `radius/`, writes
  `auth/radius/config` (shared secret over stdin), and includes
  `tasks/configure-authentik-radius-user.yaml` per entry in
  `openbao_authentik_radius_users`.

All secret writes set `stdin_add_newline: false`: OpenBao's CLI takes
`key=-` verbatim, so Ansible's default trailing newline would become part of
the secret (this broke the first RADIUS write).

Every role and policy is read back first and only written when a field
differs, the same pattern as the Cloudflare Access clients, so a second run
reports `changed=0`.

Apply (the client IDs are in `openbao.yaml`; the client secret is read from a
0600 file outside the repo, never from the repo):

```sh
cd /path/to/ansible-deploy
# never echo the secret; the task reads this env var
export OPENBAO_AUTHENTIK_OIDC_CLIENT_SECRET="$(cat ~/.config/openbao/authentik-oidc-client-secret)"
# openbao_token: from vaulted vars or -e; root/sudo on the auth mounts.
# Start at the Authentik task so the live server config (TLS listener) is not
# re-rendered from this play's defaults; vault is uid 2802 on the-freezer.
env -u ANSIBLE_VAULT_PASSWORD_FILE \
  ansible-playbook openbao.yaml --limit the-freezer \
  --start-at-task 'Configure Authentik OIDC authentication for people' \
  -e openbao_token='<token>' \
  -e openbao_uid=2802 \
  -e openbao_sshd_ca_enabled=false
```

Read back (never prints a secret):

```sh
podman exec -e BAO_TOKEN openbao bao auth list
podman exec -e BAO_TOKEN openbao bao read auth/oidc/config
podman exec -e BAO_TOKEN openbao bao read auth/oidc/role/openbao-admins
podman exec -e BAO_TOKEN openbao bao read auth/jwt-authentik/config
podman exec -e BAO_TOKEN openbao bao read auth/jwt-authentik/role/ci-runner
```

### Authentik objects (created 2026-12-23)

The owner supplied a temporary admin API token, so the objects were created
through the Authentik REST API (Authentik 2026.8.7 at
`https://auth.homelabb.cc`) instead of the UI. Every object was looked up by
name before creating, so the same calls are idempotent.

| Object | Kind | Name / slug | Identifier |
| --- | --- | --- | --- |
| Human OIDC provider | OAuth2/OpenID, confidential | `Provider for Openbao` | pk 20, client ID `198eFj2h0WblAZ1qbxJaqxTHk5WJJDlplWIxVKye` |
| Human application | Application | `Openbao` / `openbao` | pk `9a126855-1ecd-4bfc-99fb-363695554701` |
| M2M provider | OAuth2/OpenID, confidential | `OpenBao M2M` | pk 21, client ID `TZYw195ldkNjfJfO7hCkEPUVytaQ5VT68PL9Zp2W` |
| M2M application | Application | `OpenBao M2M` / `openbao-m2m` | pk `3c8739e3-a332-42a2-b394-0dc287f48757` |
| Machine identity | Service account | `openbao-ci` | user pk 17 |
| Authorization groups | Groups | `openbao-admins`, `openbao-operators`, `openbao-readers` | one OIDC role each |
| `groups` scope | Scope mapping | `OpenBao groups` | pk `d87b52f9-9d6d-48b2-8a05-0ccdadc07d04` |

Provider settings: signing key `authentik Self-signed Certificate`; the human
provider has the two redirect URIs above, `authorization_code` +
`refresh_token` grants, and the `openid`, `profile`, `email` and `groups`
mappings; the M2M provider has only the `client_credentials` grant,
`sub_mode: user_username`, and the `openid` + `profile` mappings. The groups
mapping expression is
`return {"groups": [group.name for group in request.user.groups.all()]}`.

Remaining owner-only steps:

1. The owner is in Authentik's `admin` group, which now maps to
   `openbao-authentik-admin` and is the UI's default role. Other people can
   still be added to the `openbao-*` groups; membership is what selects the
   OpenBao policy after login, and the group names must match
   `openbao_authentik_groups`.
2. Keep the app passwords safe and decide when to rotate them: the service
   account tokens Authentik issued expire after 360 days.

### M2M token flow

The provider client ID, service account username and app password are the
three inputs (the app password is the only secret):

```sh
curl -s -X POST https://auth.homelabb.cc/application/o/token/ \
  -d grant_type=client_credentials \
  -d client_id='<M2M client ID>' \
  -d username='openbao-ci' \
  -d password='<app password>' \
  -d scope='openid profile'
```

The response's `access_token` is the JWT. Exchange it for an OpenBao token and
use it:

```sh
BAO_TOKEN='' bao write auth/jwt-authentik/login role=ci-runner jwt="$JWT"
# with the returned token:
BAO_TOKEN="$OPENBAO_TOKEN" bao token renew
BAO_TOKEN="$OPENBAO_TOKEN" bao read <a path the policy allows>
```

The role's policy starts with token self-lookup and self-renew only; add
narrow `paths` to the `openbao_authentik_m2m_clients` entry for what the client
actually reads.

Verified on the-freezer on 2026-12-23: the `client_credentials` JWT for
`openbao-ci` carries `iss=https://auth.homelabb.cc/application/o/openbao-m2m/`,
`aud=TZYw195ldkNjfJfO7hCkEPUVytaQ5VT68PL9Zp2W` (the M2M client ID) and
`sub=openbao-ci`; `auth/jwt-authentik/login role=ci-runner` returned a
renewable 900 s token with policy `openbao-authentik-ci`, and `token renew`
plus `auth/token/lookup-self` succeeded with it. Human OIDC login cannot be
exercised headless; its config, three roles and their policies were verified
by read-back instead.

### Secret locations

No secret is in the repo:

| Secret | Path on the operator machine (0600) |
| --- | --- |
| Authentik OIDC client secret | `~/.config/openbao/authentik-oidc-client-secret` |
| `openbao-ci` service-account app password | `~/.config/openbao/authentik-app-password` |
| Authentik RADIUS shared secret | `~/.config/openbao/authentik-radius-secret` |
| Service-account app passwords (one per account, dir 0700) | `~/.config/openbao/service-accounts/<name>.app-password` |

The service-account files are:
`~/.config/openbao/service-accounts/{ansible,apps,auth,backup,db,proxy,media,virt,nextcloud,openbao-ldap}.app-password`.
No ansible vault password is available on that machine, so they are plain 0600
files outside the repo, read into the environment for a run and never printed.
The temporary OpenBao root token (`/root/.openbao-token`) and Authentik admin
token (`/root/.authentik-token`) are the owner's to revoke.

### Status

Live on the-freezer as of 2026-12-23. Authentik has the OpenBao OIDC
provider/application and the M2M provider/application/service account; OpenBao
has `oidc/` (four group roles including `admin`) and `jwt-authentik/` (roles
for `ci-runner` plus every service account) configured, and a second play run
reported `changed=0`. Remaining: the owner merges the repo change, tries the
OpenBao UI with role `admin`, and retires the temporary tokens.

## Admin login, service accounts, LDAP and RADIUS (2026-12-23)

### Owner report and root cause of the OIDC failure

The owner tried to log in to OpenBao through Authentik and got:

```
OpenBao login failed. error validating claims: claim "groups" does not match any associated bound claim values
```

All three OIDC roles (`openbao-admins`, `openbao-operators`,
`openbao-readers`) bind the `groups` claim to `openbao-*` groups, which were
empty. The owner is in Authentik group `admin` (plus `cloud`, `webtop`), and
the UI preselected `openbao-readers`, so the bound-claim check failed.

### A. Authentik `admin` group -> OpenBao admin policy

* `openbao_authentik_groups` now starts with
  `{name: admin, policy: openbao-authentik-admin}` with
  `paths: [{path: "*", capabilities: [create, read, update, delete, list, sudo]}]`.
  The template also keeps `auth/token/lookup-self` (read) and
  `auth/token/renew-self` (update).
* `openbao_authentik_oidc_default_role` is now `admin`. The role still binds
  `bound_claims.groups == ["admin"]`, so only members of Authentik's `admin`
  group can use it; other users select their own role in the OpenBao UI. The
  existing `openbao-admins`/`openbao-operators`/`openbao-readers` roles and
  policies are unchanged.
* Live read-back:
  * `auth/oidc/config.default_role = admin`
  * `auth/oidc/role/admin`: `user_claim=preferred_username`,
    `bound_claims={"groups":["admin"]}`,
    `token_policies=["openbao-authentik-admin"]`, `token_ttl=900`,
    `token_max_ttl=3600`, `token_no_default_policy=true`
  * `bao policy read openbao-authentik-admin` contains
    `path "*" { capabilities = ["create", "read", "update", "delete", "list", "sudo"] }`
* Admin-equivalence was verified with a 60 s token
  (`bao token create -policy=openbao-authentik-admin -ttl=60s -no-default-policy`):
  `bao auth list`, `bao policy list`, `bao secrets list`, and creating and
  deleting a throwaway policy all succeeded. The throwaway policy and the test
  token were removed.
* **Root token note**: this policy is the owner's intended replacement for the
  root token. In OpenBao 2.7, root-protected paths (`sys/auth/*`,
  `sys/raw/*`, `sys/audit`, `sys/plugins/catalog/*`, `sys/leases*`,
  `sys/rotate*`, `sys/remount`, PKI `root*`, `auth/token/accessors*`,
  `auth/token/revoke-orphan/*`) require the `sudo` capability
  (`RootPrivsRequired` in `internal/vault/core.go`), which the wildcard `sudo`
  grants; capabilities on `sys/raw/*`, `sys/auth/*`, `sys/audit` and a read of
  `sys/config/state/sanitized` were verified. The operation that genuinely
  needs an actual root token is creating another token with the `root` policy
  (`internal/vault/token_store.go` refuses when the parent token is not root).
  Initialization/unseal recovery are separate offline/unauthenticated
  operations.
* Human OIDC login cannot be completed headless; the role, policy and config
  were verified by read-back. The owner should try the UI with role `admin`
  (now the default).

### B. Authentik service accounts and groups

Created through the Authentik REST API (looked up by name first, idempotent).
Each service account has `type: service_account`, `is_active: true`, belongs
only to its own lowercase group, and has an app-password token:

| Group / user / token suffix | user pk | token identifier |
| --- | --- | --- |
| `ansible` | 24 | `service-account-ansible-password` |
| `apps` | 25 | `service-account-apps-password` |
| `auth` | 26 | `service-account-auth-password` |
| `backup` | 27 | `service-account-backup-password` |
| `db` | 28 | `service-account-db-password` |
| `proxy` | 29 | `service-account-proxy-password` |
| `media` | 30 | `service-account-media-password` |
| `virt` | 31 | `service-account-virt-password` |
| `nextcloud` | 32 | `service-account-nextcloud-password` |
| `openbao-ldap` | 33 | `service-account-openbao-ldap-password` |

* The 9 `service_users` match `inventory/group_vars/all.yml`: `ansible`,
  `apps`, `auth`, `backup`, `db`, `proxy`, `media`, `virt`, `nextcloud`.
  `openbao-ldap` is the dedicated LDAP bind/search account for OpenBao.
* `openbao-ci` (user pk 17, token `service-account-openbao-ci-password`) already
  existed and was left untouched.
* The existing capital-`Media` group (with Nana) was not touched; a separate
  lowercase `media` group/service account was created.
* Authentik `admin` group membership is unchanged: pk 14 `Andrew` and pk 7
  `pants_the_person`.
* App passwords were created with
  `POST /api/v3/core/tokens/` (`identifier`, `intent=app_password`, `user`,
  `expiring=true`, `expires=<now+360d>`) and the key was read once with
  `GET /api/v3/core/tokens/<identifier>/view_key/`. The tenant setting
  `/api/v3/admin/settings/` has `default_token_duration: "hours=300"`, which
  caps app-password expiry, so each new service account alone got the user
  attributes `goauthentik.io/user/token-expires: true` and
  `goauthentik.io/user/token-maximum-lifetime: days=365` to permit a 360-day
  expiry. No existing user or global setting was changed.
* Verified via the API: all 10 groups exist, each user is in exactly its own
  group, and each app-password token has `intent=app_password`, the matching
  user, `expiring=true` and expiry `2027-12-18`. The keys are only in the
  0600 files listed under "Secret locations" and were never printed.

### C. Per-service OpenBao policies and JWT roles

* `openbao_authentik_m2m_clients` keeps `ci-runner`/`openbao-ci` and adds one
  entry per service account: role `<name>`, `sub: <name>`,
  `policy: openbao-authentik-<name>` for the 9 `service_users` and
  `openbao-ldap`.
* Each policy comes from `config/policies/authentik-machine.hcl`: only
  `auth/token/lookup-self` (read), `auth/token/renew-self` (update), plus
  optional per-entry `paths`. No service account got admin or broad read.
* Verified: all 11 roles exist under `auth/jwt-authentik/role` (`ci-runner` plus
  the 10 above) and all 11 policies exist.
* End-to-end proof for `ansible`: the `client_credentials` request at
  `https://auth.homelabb.cc/application/o/token/` returned a JWT with
  `iss=https://auth.homelabb.cc/application/o/openbao-m2m/`,
  `aud=TZYw195ldkNjfJfO7hCkEPUVytaQ5VT68PL9Zp2W`, `sub=ansible`.
  `auth/jwt-authentik/login role=ansible` returned a renewable 900 s token with
  `policies=["openbao-authentik-ansible"]`; `auth/token/lookup-self` worked,
  `sys/policies/acl` was denied (403), and the token was revoked.

### D. LDAP link (OpenBao -> Authentik LDAP outpost)

#### External plugins

* OpenBao 2.7.4 does not ship `ldap` or `radius`; both are external plugins
  from `openbao/openbao-plugins`. `config/server.hcl` now declares them
  declaratively (vars in `openbao.yaml`):
  * `plugin_directory = "/openbao-plugins"`
    (`openbao_plugin_directory`)
  * `plugin_auto_download = true`, `plugin_auto_register = true`
    (`openbao_plugin_auto_download`, `openbao_plugin_auto_register`)
  * `plugin "auth" "ldap" { image = "ghcr.io/openbao/openbao-plugin-auth-ldap:v0.2.0@sha256:5558107754c107961267e62ca6c64d27faf8b7f2c3db36195393d5397a83fbb8" }`
  * `plugin "auth" "radius" { image = "ghcr.io/openbao/openbao-plugin-auth-radius:v0.2.0@sha256:047657dd7458ee1b13d2a1b9ec9b55f214e818c027ee4fbecefed9278c94d707" }`
* Host directory `/var/appdata/openbao/plugins` (vault:vault 0700, created by
  `tasks/install-server.yaml`) is mounted writable at `/openbao-plugins` in
  `quadlets/openbao.container`. `/openbao/plugins` could not be used: the
  `quay.io/openbao/openbao:2.7.4` image's `/openbao` is owned by `nobody` and
  is not writable in the rootless overlay (`crun: mkdir '/openbao/plugins':
  Permission denied`), so the plugin directory is top-level.
* `plugin_auto_register = true` is explicit: without it the OCI artifacts
  downloaded but were not registered in the catalog.
* After the server restart, `bao plugin list auth` showed `ldap` and `radius`
  at `v0.2.0`, and `bao status` showed initialized=true, sealed=false. The
  raw-release fallback was not needed.
* Also fixed in `tasks/install-server.yaml`: the listener CA copy destination
  used the container path (`openbao_tls_ca_file`, `/openbao/config/tls/ca.crt`)
  as a host path; it now writes `{{ openbao_server_root }}/config/tls/ca.crt`
  while the quadlet keeps `BAO_CACERT=/openbao/config/tls/ca.crt`.

#### Authentik LDAP provider (pk 26)

* New self-signed certificate `openbao-ldap-selfsigned` (pk
  `ac15b63e-6d1d-4aec-ad1f-99fc9191beef`) with SANs `IP:10.8.10.61`,
  `DNS:auth.homelabb.cc`, `DNS:auth.pants.place`,
  `DNS:authentik.lab.lan`; the existing `authentik Self-signed Certificate`
  used by OIDC signing was not modified. Provider 26's `certificate` now points
  to the new certificate (valid until 2036). Its public PEM is committed as
  `files/services/openbao/config/authentik-ldap-ca.crt`.
* Provider 26 `authentication_flow` was set to `default-authentication-flow`
  (`80e8e8c2-c505-4877-a748-a41990b6b65a`) as requested, and
  `authorization_flow` was also set to it. In Authentik 2026.8.7 the LDAP
  outpost's `bind_flow_slug` comes from `authorization_flow`
  (`LDAPOutpostConfigSerializer.bind_flow_slug = CharField(source="authorization_flow.slug")`,
  visible at `/api/v3/outposts/ldap/`), so setting only `authentication_flow`
  left binds running `default-provider-authorization-implicit-consent` and
  failing with `Flow does not apply to current user.` This is the one place
  where the live behavior differed from the original hypothesis in the task.
* Authentik's LDAP outpost only lets a user search the full directory with the
  `Search full LDAP directory` permission. Created Authentik role
  `openbao-ldap-search` (pk `94d48d86-cdca-4976-a1f2-e93c4d0fc4f8`),
  assigned it the object permission
  `authentik_providers_ldap.search_full_directory` on provider 26, and added
  user `openbao-ldap`. No other role or object was changed.
* Directory shape observed with `ldapsearch`: users are at
  `cn=<username>,ou=users,dc=pants,dc=place` with attribute `cn`; groups are at
  `cn=<group>,ou=groups,dc=pants,dc=place` with `member:
  cn=<username>,ou=users,dc=pants,dc=place` (no `memberUid`/`uniqueMember`).
* Verified: LDAPS bind + search as
  `cn=openbao-ldap,ou=users,dc=pants,dc=place` (certificate PEM as CA,
  `ldaps://10.8.10.61:63600`) and bind as `cn=ansible,ou=users,...` with its
  app password; `insecure_tls` is false.

#### OpenBao `ldap/` auth

* Mount `ldap/` (type `ldap`, version `v0.2.0`).
* `auth/ldap/config`: `url=ldaps://10.8.10.61:63600`, `certificate` = the
  Authentik LDAP PEM above,
  `binddn=cn=openbao-ldap,ou=users,dc=pants,dc=place`, `bindpass` (secret from
  the 0600 file),
  `userdn=ou=users,dc=pants,dc=place`, `userattr=cn`,
  `groupdn=ou=groups,dc=pants,dc=place`, `groupattr=cn`,
  `groupfilter=(member={{.UserDN}})`, `deny_null_bind=true`, `token_ttl=900`,
  `token_max_ttl=3600`, `token_no_default_policy=true`. The bind password is
  read from `openbao_authentik_ldap_bind_password` or
  `OPENBAO_AUTHENTIK_LDAP_BIND_PASSWORD` and written over stdin.
  `openbao_authentik_ldap_groupfilter` is tagged `!unsafe` in `openbao.yaml` so
  Ansible does not try to evaluate the LDAP plugin's `{{.UserDN}}` placeholder.
* Group mappings: `admin` -> `openbao-authentik-admin`; each service group
  `<name>` -> `openbao-authentik-<name>` (including `openbao-ldap`).
* End-to-end verification for `ansible` (`auth/ldap/login/ansible` with its app
  password): token policies `["openbao-authentik-ansible"]` only, TTL 900 s,
  `auth/token/lookup-self` succeeded, `sys/policies/acl` denied (403); token
  revoked.

### E. RADIUS link (OpenBao -> Authentik RADIUS outpost)

* Authentik RADIUS provider 27: `authentication_flow` and
  `authorization_flow` set to `default-authentication-flow`
  (`80e8e8c2-c505-4877-a748-a41990b6b65a`). Same detail as LDAP:
  `RadiusOutpostConfigSerializer.auth_flow_slug` is sourced from
  `authorization_flow`. A raw Python RADIUS Access-Request to
  `10.8.10.61:18120` with the shared secret returned Access-Accept for
  `ansible` with its app password.
* The RADIUS `shared_secret` was read from `GET /api/v3/providers/radius/27/`
  and written to `~/.config/openbao/authentik-radius-secret` (0600, owned by
  `developer`). It is never printed or committed; the task reads
  `openbao_authentik_radius_secret` or `OPENBAO_AUTHENTIK_RADIUS_SECRET` and
  writes it over stdin (`stdin_add_newline: false`).
* OpenBao mount `radius/` (type `radius`, version `v0.2.0`), `auth/radius/config`:
  `host=10.8.10.61`, `port=18120`, `secret` = the 0600 file,
  `nas_identifier=openbao`, `token_ttl=900`, `token_max_ttl=3600`,
  `token_no_default_policy=true`, `unregistered_user_policies` empty (no
  fallback privilege).
* User mappings: each service account `<name>` -> `openbao-authentik-<name>`;
  plus the current members of Authentik's `admin` group,
  `pants_the_person` and `Andrew`, -> `openbao-authentik-admin`. The RADIUS
  plugin lowercases storage keys, so `Andrew` is stored as
  `auth/radius/users/andrew` and looked up case-insensitively. RADIUS carries
  no group information, so changes to `admin` membership must be mirrored in
  `openbao_authentik_radius_users`.
* End-to-end verification for `ansible` (`auth/radius/login/ansible` with its
  app password): token policies `["openbao-authentik-ansible"]` only, TTL
  900 s, `auth/token/lookup-self` succeeded, `sys/policies/acl` denied (403);
  token revoked.

### Apply, read-back and verification commands

Apply with the live TLS listener values preserved (never put secrets on the
command line; the extra-vars file with `openbao_token` and the TLS source copies
are 0600 in `/tmp/opencode` and were removed afterwards):

```sh
cd /path/to/ansible-deploy-worktree
export OPENBAO_AUTHENTIK_OIDC_CLIENT_SECRET="$(cat ~/.config/openbao/authentik-oidc-client-secret)"
export OPENBAO_AUTHENTIK_LDAP_BIND_PASSWORD="$(cat ~/.config/openbao/service-accounts/openbao-ldap.app-password)"
export OPENBAO_AUTHENTIK_RADIUS_SECRET="$(cat ~/.config/openbao/authentik-radius-secret)"
env -u ANSIBLE_VAULT_PASSWORD_FILE ansible-playbook openbao.yaml --limit the-freezer \
  --start-at-task 'Install the OpenBao server' \
  -e @/tmp/opencode/bao/extra-vars.yml
```

`extra-vars.yml` held `openbao_token` plus the live listener overrides
(`openbao_tls_disable: false`, `openbao_listen_address: 10.8.10.237:8200`,
`openbao_cluster_listen_address: 10.8.10.237:8201`, and the controller-side
`openbao_tls_cert_src`/`openbao_tls_key_src`/`openbao_tls_ca_src` copies).
The rendered `/var/appdata/openbao/config/openbao.hcl` was verified to keep
`address = "10.8.10.237:8200"`, `cluster_address = "10.8.10.237:8201"`,
`tls_disable = false`, the TLS cert/key paths and `tls_min_version = "tls13"`.

Read back (no secrets printed):

```sh
bao status -format=json
bao auth list
bao plugin list auth
bao read auth/oidc/config
bao read auth/oidc/role/admin
bao policy read openbao-authentik-admin
bao list auth/jwt-authentik/role
bao policy list
bao read auth/ldap/config       # bindpass is not returned
bao list auth/ldap/groups
bao read auth/radius/config    # secret is not returned
bao list auth/radius/users
```

A second consecutive play run reported
`changed=0` (ok=236, changed=0, failed=0), and after the work the server was
initialized, unsealed, with `ldap/`, `radius/`, `oidc/`, `jwt-authentik/`,
`jwt/`, `approle/` and `token/` mounted.

### Owner steps

1. Merge the PR once CI is green.
2. Try the OpenBao UI login through Authentik with role `admin` (now the default).
3. Revoke `/root/.openbao-token` and `/root/.authentik-token`, then rotate the
   root token (owner action).
4. Keep the 0600 secret files safe; rotate via the `_config_force` flags when
   needed.

## Unseal: TPM-backed static seal

The server must unseal at boot with no human step, tied to the host TPM plus a
key file. The key file reaches the container through a Podman secret.

### What OpenBao 2.7 actually supports

* The default Shamir seal (manual unseal shares).
* The built-in **`static` seal**: a 32-byte AES-256-GCM key supplied inline,
  through `env://`, or through `file://` (documented in `server.hcl`).
* The built-in Transit and KMIP seals, and cloud KMS seals (AWS, Azure, GCP,
  OCI, ...) as external KMS provider plugins.
* **PKCS#11** as an external KMS provider plugin: it needs a PKCS#11 module
  inside the container, an HSM-enabled build/plugin, and key material created
  in the token first. There is no native TPM seal.

### Chosen design: `static` seal + `systemd-creds` TPM2 + Podman secret

```
TPM 2.0 + root-only host credential key
        │  systemd-creds encrypt --with-key=host+tpm2
        ▼
/etc/openbao/unseal.cred            (encrypted at rest, root 0600)
        │  openbao-unseal.service  (root, oneshot)
        │  LoadCredentialEncrypted=  -> systemd decrypts
        ▼
/run/openbao-unseal/unseal.key      (tmpfs, vault 0400)
        │  openbao.service ExecStartPre (vault)
        │  podman secret create openbao_unseal
        ▼
Podman secret openbao_unseal -> /run/secrets/openbao_unseal
        │  seal "static" { current_key = "file:///run/secrets/openbao_unseal" }
        ▼
OpenBao server (rootless as vault)
```

Why this design:

* `static` is built into OpenBao 2.7, so the server needs no extra plugin or
  TPM library inside the container.
* The plaintext key exists only in tmpfs and in the Podman secret while the
  container is starting; `ExecStartPost` removes the secret immediately after
  the container is running. The durable copy is the TPM-sealed credential.
* The TPM is used by the host's system manager, where the TPM stack and the
  root-only host key already exist. The workload never gets raw TPM access.

### Why the TPM stays in the host system manager

The TPM is not passed into the OpenBao container, by design:

1. **The image has no TPM stack.** OpenBao's image is Alpine with no
   `tpm2-tss`, no `tpm2-tools` and no PKCS#11 module. A TPM-backed seal inside
   the container would need a custom image with those packages plus a
   PKCS#11 provider plugin build.
2. **There is no native TPM seal.** OpenBao 2.7 supports PKCS#11 only as an
   external KMS plugin. That requires a key created in a PKCS#11 token
   (`tpm2-pkcs11`), a token PIN (another secret), and the plugin binary.
3. **Access control.** `/dev/tpmrm0` is `root:tss 0660`. Rootless Podman drops
   supplementary groups, so the `vault` user would need `tss` membership plus
   `GroupAdd=keep-groups`, a device cgroup rule and SELinux handling.
4. **Least privilege.** A container with raw TPM access can create/evict
   objects, exhaust the TPM or interfere with every other TPM user on the
   host. `systemd-creds` gives OpenBao only the decrypted 32 bytes.
5. **The key already lives in the right place.** `systemd-creds` binds the
   credential to the host installation key and the TPM, and decrypts it once
   at boot; the container gets only the unseal key it needs.

**What passing it in would take** (if the owner wants it): add `vault` to
`tss`; `GroupAdd=keep-groups` and `Device=/dev/tpmrm0` in the Quadlet (with a
device cgroup rule and SELinux label); a custom OpenBao image with
`tpm2-tss`/`tpm2-tools` and a PKCS#11 KMS plugin; initialize a `tpm2-pkcs11`
token on the host and store its PIN as another secret; configure
`seal "pkcs11"` with the token and key. That is more moving parts than the
current helper for no additional protection - the TPM still trusts root on the
host, and root can read the tmpfs key anyway.

### TPM device and rootless access

`the-freezer` exposes `/dev/tpm0` (`tss:root`) and `/dev/tpmrm0`
(`root:tss`). The resource manager `/dev/tpmrm0` is the correct device for
concurrent users; `/dev/tpm0` is single-session and not accessible to a
non-`tss` user.

This design does **not** pass either device into the container. If a future
design does (for example a PKCS#11 seal), rootless Podman needs the `vault`
user in the `tss` group, `GroupAdd=keep-groups` in the Quadlet (rootless
containers otherwise drop supplementary groups), and a device cgroup rule.
The current helper avoids all of that: only `systemd-creds` in the system
manager touches the TPM.

### Boot behaviour

1. `openbao-unseal.service` is ordered `Before=user@<uid>.service` and is
   wanted by `multi-user.target`.
2. `systemd-creds` decrypts `/etc/openbao/unseal.cred` with the TPM and the
   host key, and the helper copies the 32-byte key to
   `/run/openbao-unseal/unseal.key` (owned by `vault`, mode 0400).
3. Lingering starts the `vault` user manager, which starts the OpenBao
   Quadlet.
4. `ExecStartPre` creates the Podman secret from the key, Podman passes it to
   the container as `/run/secrets/openbao_unseal`, OpenBao reads it through the
   static seal and unseals itself, and `ExecStartPost` removes the secret.

A restart of `openbao.service` repeats step 4; a reboot repeats all of them.

### Threat model

* **Protects against offline disk or backup theft.** The credential is bound
  to this TPM and this installation's host key; copying it to another machine
  does not decrypt it.
* **Does not protect against root on `the-freezer`**, or against a process
  running as `vault`. Root can read the tmpfs key and the host credential key;
  `vault` can read the tmpfs key. TPM sealing without a PIN or PCR policy is a
  machine-identity factor, not a user-presence factor.
* **No PCR binding by default.** Secure Boot is disabled, and binding to PCRs
  would make kernel/firmware updates able to block unseal. If the owner wants
  measured-boot binding, add `--tpm2-pcrs=` to the provisioning command, test
  it after every update, and keep an offline key copy.
* **The Podman secret is not a durable store.** It is created at start and
  deleted right after; deleted database pages may linger until compaction, so
  treat the TPM credential as the only durable copy.
* **Losing the TPM or the credential loses the seal key.** Keep an offline
  copy of the 32-byte key. The recovery shares printed by `bao operator init`
  are for recovery mode and do **not** unseal a static-seal server.

### Provisioning and rotation

**Provisioned 2026-12-21** with the real 32-byte seal key (the earlier
credential was provisional). The key was generated on the-freezer, sealed with
`systemd-creds encrypt --with-key=host+tpm2` into `/etc/openbao/unseal.cred`
(root 0600), verified by decrypting it and comparing it with the source, and
the plaintext was then shredded on the-freezer. The offline copy is root-only
on the automation host:

```
/root/openbao-seal-backup/unseal.key   (root:root, 0400, 32 bytes)
```

Retrieve it with `sudo cat /root/openbao-seal-backup/unseal.key` (never paste
it into a chat, ticket or report) and move it into the owner's password
manager or a safe offline medium, then delete it from the automation host.
The TPM-sealed credential must be backed up with the host; a copy of the
credential alone is useless on another machine.

Re-provisioning (only for an uninitialized server or a planned re-key): put
the owner's key in a root-only file on the host and run

```sh
ansible-playbook openbao.yaml --limit the-freezer \
  -e openbao_seal_enabled=true \
  -e openbao_seal_provision_key_file=/root/openbao-unseal.key
```

after removing `/etc/openbao/unseal.cred` (the task uses `creates:`). For
rotation of an initialized server, the static seal accepts `previous_key_id`
plus `previous_key`, which the owner must add to `server.hcl` while re-keying.

## Dedicated `vault` user

The OpenBao server - and now the agent on every host - runs as `vault` (named
after the original project), a regular user with:

* subordinate UID/GID range `2802000:65536` in `/etc/subuid` and
  `/etc/subgid` (required by rootless Podman),
* lingering enabled, so `user@<uid>.service` and the Quadlets start at boot,
* home `/var/lib/vault`, which holds the user's Quadlets and rootless
  container storage.

`/var/appdata/openbao/{config,data,logs,snapshots}` are owned by `vault`; the
container runs as root inside the rootless namespace (mapped to `vault` on the
host), so data and audit logs are written as `vault`.

The TPM unseal helper is the one root unit. It must run as root because
`/var/lib/systemd/credential.secret` is root-only; it hands only the 32-byte
key to `vault`.

**Subuid collision (fixed 2026-12-21)**: `vault`'s range used to be
`2300000:65536`, the same as `auth`'s, so each user's rootless containers could
map the other's files. It is now `2802000:65536` (uid 2802 * 1000, the fleet
convention) and `podman system migrate` rewrote the rootless storage. The role
does this only with `openbao_subid_migrate=true`, because it stops the OpenBao
service and rewrites container storage:
`ansible-playbook openbao.yaml --limit the-freezer -e openbao_subid_migrate=true`.

**Migration**: the previous rootful server was verified uninitialized
(`initialized=false`, `sealed=true`, `storage_type=raft`) before anything was
removed. Only then were its unit, container and disposable Raft data
discarded. An initialized server makes the play fail instead.

## SSH auth method

The owner approved the SSH secrets engine in signed-certificate mode
(`ssh-client-signer`), not OTP.

* OpenBao holds the CA key; users sign their own public key for a short TTL
  (`bao write ssh-client-signer/sign/homelab-user public_key=...`) and load
  the certificate into `ssh-agent`. Script:
  `files/services/openbao/scripts/bao-ssh-sign.sh`.
* Hosts verify the certificate with `TrustedUserCAKeys` in `sshd`.
  `tasks/install-sshd-ca.yaml` stages this safely:
  * it only runs with `openbao_sshd_ca_enabled: true` (default false),
  * it installs the CA public key and a `60-openbao-user-ca.conf` drop-in,
  * it never disables password/key auth or `authorized_keys`,
  * it validates with `sshd -t` and removes the drop-in again if sshd
    rejects it,
  * it refuses to continue if the effective config would disable public key
    authentication,
  * it resolves the CA public key from the server play, or from the file the
    host's own OpenBao agent rendered, so `--limit <host>` runs work,
  * it reloads sshd only with `openbao_sshd_reload: true` (default true for
    the fleet play) and only when the staged key/drop-in checksum differs from
    the last reloaded one, recorded in `/etc/ssh/.openbao-user-ca.reloaded`.
    Re-runs are therefore no-ops, and a host staged without reload can be
    flipped later by re-running with the reload switch on.
* Rollout order: initialize OpenBao, generate the CA, distribute the CA public
  key, stage on one host, reload, prove `ssh -o CertificateFile=...` works in a
  new session **while the old session stays open**, then roll out. Rollback:
  remove the drop-in and `systemctl reload sshd`.
* The OTP mode (`vault-ssh-helper` on every host, `AuthenticationMethods` in
  sshd) stays the fallback only if the owner changes their mind.

## Per-host agent

The owner decided: the agent runs on every host, rootless.

* `quadlets/openbao-agent.container` is a user Quadlet under the `vault`
  user's systemd manager, like the server. It authenticates with AppRole
  (`role-id` and `secret-id` in `/var/lib/vault/openbao-agent`, owned by
  `vault` with mode 0600 - root can read them - delivered by Ansible from
  vaulted vars), renews its token and renders templates (initially the SSH
  user CA public key; later service env files).
* It holds no unseal keys and cannot initialize the server.
* Rendered files live in `/var/lib/vault/openbao-agent/rendered` (0750 vault),
  readable by root services such as sshd. If a non-root service needs a
  secret, add a second agent or a group-readable render path for that service
  user rather than loosening this one. When the agent talks TLS with a private
  CA, set `openbao_agent_ca_cert: /openbao/config/ca.pem` and
  `openbao_agent_ca_cert_src` (a controller-side file) so the CA is installed
  with the agent.
* AppRole roles and secret IDs do not exist until the server is initialized
  and unsealed, so the agent is gated off by default
  (`openbao_agent_enabled: false`).
* The agent play targets the `openbao_agent` group: the `init` baseline plus
  `ping` (a package-managed host that is not in the baseline and only gets the
  agent). The central-db host stays out of scope.

## Hosts in scope

| Host | Role | Notes |
| --- | --- | --- |
| the-freezer | OpenBao server + agent | bootc, `hci`, runs central services |
| likes-it-cold | agent | bootc |
| chuck | agent | bootc, aarch64 (OCI) |
| larry | agent | bootc |
| the-red-raktuber | agent later | not reachable over SSH today |
| ping | agent + sshd CA | non-bootc, runs DNS/UniFi |
| authentik | agent + sshd CA | AlmaLinux 10.3 bootc (`ghcr.io/braccae/postgresql:main`); rootless container agent until image embeds `openbao-agent@host` |
| postgres | agent + sshd CA | AlmaLinux 10.3 bootc (`ghcr.io/braccae/postgresql:main`); rootless container agent until image embeds `openbao-agent@host` |
| caddy-public | ingress + sshd CA | AlmaLinux 10.1 bootc; public TLS for `openbao.mesh.homelabb.cc`; needs bootc upgrade/reboot for in-image `openbao-agent@host` |
| proxmox-backup | agent (standalone) + sshd CA | Debian 13 LXC (`10.8.10.71`); standalone `openbao-agent.service` (`proxmox-backup-server` AppRole) renders TLS + `ssh-user-ca.pub` |
| truenas | sshd CA | TrueNAS SCALE 27.0.1 (`10.8.10.148`); `TrustedUserCAKeys /mnt/apps/openbao/ssh-user-ca.pub` via `midclt call ssh.update` |
| pong | sshd CA | Proxmox VE (Debian 13, `10.8.10.5`) |
| dev-world | sshd CA | local automation/workstation VM (`10.8.10.236`) |
| central-db | **legacy/retired** | old `192.168.8.219` entry; current Postgres VM is `postgres` (`10.8.10.60`) |

## Legacy Vault service

`files/services/vault/` was the original HashiCorp Vault service aimed at the
central Postgres VM. It was inspected before removal:

* `quadlets/vault.container` was corrupted: it contained an MCP error
  response (`Content-Length: 75` plus a JSON-RPC parse error), not a Quadlet.
* `config/config.hcl` used the Postgres storage backend with a placeholder
  database password.
* `config/vault_kv_store.sql` and `config/vault_ha_locks.sql` are the Postgres
  schema for Vault's database backend. OpenBao now uses the equivalent
  `openbao_kv_store`/`openbao_ha_locks` tables, created automatically (see
  `config/postgres-init.sql`).
* No playbook or task included the folder.

Nothing in it is useful for this OpenBao deployment, so the whole folder was
removed. Git history keeps it (`git show 2533376:files/services/vault/...`).

## Initialization and SSH CA (done 2026-12-21)

The server was initialized from the automation host with the TPM static seal
already provisioned, so `bao operator init` left it **unsealed** and the seal
key stayed the only unseal material.

* **Initialized**: `initialized=true`, `sealed=false`, `seal_type=static`,
  `storage_type=postgresql`, 5 recovery shares / threshold 3.
* **Custody**: the root token and the recovery keys are in a root-only file on
  the automation host:
  `/root/openbao-seal-backup/openbao-init.json` (root:root 0400, JSON from
  `bao operator init -format=json`). The seal key is the sibling
  `/root/openbao-seal-backup/unseal.key`. **Recovery shares do not unseal a
  static-seal server** - they are for recovery mode only; the seal key is what
  unseals. Move both files offline into the owner's password manager/safe and
  delete them from the automation host.

### SSH user CA

* `ssh-client-signer` is enabled and its CA keypair was generated **inside
  OpenBao** (the private key never leaves it). The role `homelab-user` is
  `config/ssh-role-homelab-user.json` (user certs, 30m TTL, 8h max) and the
  policy `openbao-agent-ssh-ca` lets the agent read only the CA public key.
* The CA public key is published at
  `/var/appdata/openbao/config/ssh-user-ca.pub` on the server.
* `TrustedUserCAKeys` is staged through `tasks/install-sshd-ca.yaml` and was
  reloaded on `the-freezer`, `likes-it-cold`, `chuck`, `larry` and `ping`,
  one host at a time, after `sshd -t` accepted the drop-in. A certificate
  signed for principal `core` logged in to every host, and key auth still
  logged in afterwards on every host (the fallback was proven, not assumed).
* Signing a key:
  `bao write -field=signed_key ssh-client-signer/sign/homelab-user public_key=... valid_principals=core ttl=30m`
  (or `scripts/bao-ssh-sign.sh`), then
  `ssh -i <key> -o CertificateFile=<key>-cert.pub core@<host>`.
* Rollback: remove `/etc/ssh/sshd_config.d/60-openbao-user-ca.conf` and
  `systemctl reload sshd`. `authorized_keys` is untouched the whole time.
* `ping` was rolled out on 2026-12-21 with the same procedure: it is
  AlmaLinux 10 (not bootc), its `sshd_config` includes
  `/etc/ssh/sshd_config.d/*.conf`, and the play normalized that directory from
  0700 to 0755. The play was run in two phases (`openbao_sshd_reload=false`,
  then `true`): `sshd -T` showed `trustedusercakeys` and
  `pubkeyauthentication yes`, a signed certificate logged in after the reload
  (sshd PID unchanged, so it was a reload and not a restart), key auth still
  logged in, the old session stayed open, and a third run reported no changes.

### LAN ingress (listener live, path blocked at the gateway)

* The OpenBao listener is TLS on `10.8.10.237:8200` with a server
  certificate from a **homelab internal CA** (SAN
  `DNS:openbao.mesh.homelabb.cc, IP:10.8.10.237, IP:127.0.0.1`). The CA
  certificate is installed on `caddy-public` and trusted by the
  `openbao.mesh.homelabb.cc` vhost; `caddy-public` keeps the **public ACME
  issuer** for the browser side (its existing `*.mesh.homelabb.cc` wildcard).
* Material on the automation host: `/root/openbao-seal-backup/tls/`
  (`openbao-ca.key`, `openbao-ca.crt`, `openbao-server.key`,
  `openbao-server.crt`; root-only). The CA private key belongs offline with
  the owner like the seal key.
* **Why not a public certificate for the LAN hop**: the only public
  certificate on `caddy-public` is the shared `*.mesh.homelabb.cc` wildcard,
  whose private key would then live on `the-freezer` too (any mesh service
  could be impersonated), and Caddy connects to the backend by IP, which a
  public CA cannot put in a certificate. A dedicated public cert needs the
  Cloudflare token on `the-freezer` (or a renewal/deploy pipeline), which is an
  owner decision.
* **Blocked by the network, not OpenBao**: from `caddy-public`,
  `10.8.10.237:8200` is filtered (TCP timeouts; SSH to the-freezer is blocked
  from there too, while the already-proxied backend ports 8000/8096/30000 are
  reachable), so the UniFi gateway needs an allow rule for
  `caddy-public -> the-freezer:8200`. `openbao.mesh.homelabb.cc` also has **no
  Technitium record** yet (it must point at `caddy-public`, 10.8.255.10). Both
  are owner-side network changes; the TLS listener itself answers correctly
  from `ping`/`likes-it-cold`/`larry` with the CA.

### Per-host agent (rootless)

* Live on `the-freezer`, `likes-it-cold`, `larry`, `chuck` and `ping`: one
  AppRole role per host (`openbao-agent-<host>`, policy
  `openbao-agent-ssh-ca`; `the-freezer` uses `openbao-agent`), credentials in
  `/var/lib/vault/openbao-agent/{role-id,secret-id}` (vault 0600), the agent
  rendering `ssh-user-ca.pub` into `/var/lib/vault/openbao-agent/rendered/`.
* Every host uses `https://10.8.10.237:8200` with the homelab CA at
  `/var/lib/vault/openbao-agent/ca.pem`.
* `ping` is not a bootc host and gets no baseline; it is a member of the
  `openbao_agent` group and its sshd now trusts the OpenBao user CA as well.

### WARP reachability for remote peers (2026-12-21)

`chuck` (10.16.0.174, OCI) reaches `the-freezer` over the LAN, but
`the-freezer`'s Cloudflare WARP policy routes that peer address through
`CloudflareWARP`, and its `table inet cloudflare-warp` input/output chains drop
the peer address. The narrow exception is owned by
`warp-openbao-reachability.service` (installed from
`tasks/install-warp-reachability.yaml` with
`openbao_warp_reachability_enabled=true`):

* input: `ip saddr 10.16.0.174 tcp dport 8200 accept`
* output: `ip daddr 10.16.0.174 tcp sport 8200 accept`
* route: `10.16.0.174/32 via 10.8.10.1 dev enp6s0` in WARP's policy table

The route is needed too: strict `rp_filter` drops chuck's inbound packets
because WARP's table points the reverse path at `CloudflareWARP`, and a reply
sent into the tunnel is reset by the peer. Nothing else in the WARP table or
the routing rules is touched, and `rp_filter` stays strict.

**Boot/restart race fix (2026-12-25):** the original helper only waited for the
nftables table to exist, so at boot it applied the rules/route before WARP
connected and then WARP's firewall/route reconciliation wiped them. On
2026-12-25 the helper ran at 06:30:48-51 while WARP did a firewall reset and
did not reach `Status update: Connected` / `Network: healthy` until
06:30:55. The helper now waits (up to 180s) for the table, a non-WARP default
route, WARP status `Connected`/`Network: healthy` and the policy routing table,
then applies and verifies the exact input rule, output rule and `/32` route,
with a short settle re-check. `warp-openbao-reachability.timer`
(`OnBootSec=15s`, `OnUnitInactiveSec=30s`) re-runs the idempotent helper so
any later WARP rewrite converges again, and a
`/etc/systemd/system/warp-svc.service.d/10-openbao-reachability.conf` drop-in
with `Wants=warp-openbao-reachability.service` pulls the helper into every
warp-svc start/restart. The unit remains `PartOf=warp-svc.service` and
`After=warp-svc.service network-online.target`.

Verified live on `the-freezer` on 2026-12-25: after `systemctl restart
warp-svc`, WARP recreated its table/routes, the helper waited for
`Connected`/`healthy`, re-inserted both accept rules and the route, and
converged; `the-freezer` still accepted OpenBao from `chuck`
(`https://10.8.10.237:8200/v1/sys/health` returned `http=200`), the timer was
active/enabled and `systemctl --failed` had no OpenBao/WARP units.


## What the merged OpenBao rollout (PR #2) contained

Historical record of the increment that preceded the initialization above:

* **Storage cut over to PostgreSQL** on the local pg19: `openbao` role and
  database, connection URL in the `vault` user's `openbao_pg_connection`
  Podman secret, Raft stanza and Raft-only volumes removed. Verified on
  the-freezer before initialization: `initialized=false`, `sealed=true`,
  `storage_type=postgresql`, `seal_type=static`; `openbao_kv_store` exists in
  the database.
* **Real seal key**: generated, TPM-sealed, verified against the source and
  shredded on the host. The offline copy is root-only on the automation host
  (see "Provisioning and rotation").
* **Subuid collision fixed**: `vault` now has `2802000:65536` and its rootless
  storage was migrated with `podman system migrate`.
* **TLS wiring**: the caddy-public vhost is switchable
  (`openbao_ingress_enabled`), the backend CA can be installed from the
  controller, and the listener address is a variable.
* External access: JWT policy/role templates and a gated configuration task.
* sshd: `install-sshd-ca.yaml` stages `TrustedUserCAKeys` with validation.
* Agent: rootless under `vault` on every baseline host.

Live state after that increment (now superseded by "Initialization and SSH CA
(done 2026-12-21)"): the server ran rootless as `vault` on `the-freezer`,
uninitialized and sealed, listening on loopback only, with PostgreSQL storage
and the real TPM-backed static seal.

## Caddy certificate storage (2026-12-23)

The per-host Caddy proxies (the-freezer, chuck, likes-it-cold) now store
their certmagic state in OpenBao through
`gerolf-vent/caddy-vault-storage` v1.2.4 instead of local files under `/data`.
Details and deployment notes are in
[`files/services/proxy/README.md`](../proxy/README.md).

* **KV v2 mount**: `kv` (new, alongside the existing untouched `secret/`
  mount). Caddy's defaults are `secrets_mount_path=kv`,
  `secrets_path_prefix=caddy`, so objects live under `kv/caddy/`.
* **Policy**: `openbao-caddy-storage`, from
  `config/policies/openbao-caddy-storage.hcl`, with exactly the three path
  blocks the module's startup capability check requires:
  `kv/metadata/caddy/*` (create/read/update/delete/list),
  `kv/data/caddy/*` (create/read/update), `kv/delete/caddy/*`
  (create/update). The built-in `default` policy (attached to the token)
  supplies `sys/capabilities-self`, `auth/token/lookup-self` and
  `auth/token/renew-self`, which the module's capability check and renewal
  call.
* **Token**: a periodic token bound to `openbao-caddy-storage` (never the root
  token), stored only in the gitignored host_vars as
  `caddy.secrets.VAULT_TOKEN` and delivered to each host as the rootful
  Podman secret `vault_token`. The command is in the proxy README; OpenBao
  caps the period at `max_lease_ttl` (768h), so the proxy play installs a
  weekly `caddy-vault-token-renew.timer` that calls `auth/token/renew-self`
  from a short-lived container with that secret mounted (token never written
  to the host filesystem).
* **Provisioning in repo**:
  `tasks/configure-caddy-storage.yaml` (included by `openbao.yaml` when
  `openbao_caddy_storage_configure` is true) ensures the `kv` KV v2 mount and
  writes the policy. A second run reports `changed=0`.
* **Public CA**: the homelab internal CA public certificate is committed as
  `config/ca.crt` (sha256
  `13fd190a3e8d368b62bde4f55dd37c5a74a162d0229213e73a390bfe0e9442a0`,
  subject `CN=homelab-openbao-ca, O=homelab`, expires 2036-12-18) and installed
  as `<proxy_appdata_root>/caddy/config/openbao-ca.pem` (0644,
  `container_file_t`) for `VAULT_CACERT`.
* **Certificate migration**: existing `/data` trees were backed up on each
  host (`/root/caddy-data-backup-20261223.tar.gz`, root 0600) and then
  imported into `kv/caddy` as KV v2 entries `{"base64": <file bytes>}`
  (metadata `max_versions=1`). 150 files were imported: 8 `acme`, 1 `caddy`,
  141 `certificates`; overlapping paths across hosts kept the newest copy.
  Caddy now loads them from OpenBao instead of re-issuing certificates.
* **Least-privilege check** (with the Caddy token, against
  `https://10.8.10.237:8200`): metadata/data writes under `kv/caddy` and
  listing `kv/metadata/caddy` returned 204/200/200; listing `secret/metadata`,
  reading `secret/data/audiomuse/config` and reading `sys/mounts` returned 403.
* **Baked Caddyfile caveat**: the image's baked `prod.Caddyfile` uses
  `{env.VAR}` in global options, which Caddy 2.11.9 does not substitute at
  Caddyfile parse time (only `{$VAR}` is replaced). The image and its baked
  Caddyfiles were not modified; the proxy mounts a repo-managed
  `config/prod.Caddyfile` with the same content and `{$VAR}` syntax.

## Host PKI: offline root CA + OpenBao intermediate (2026-12-24)

Each host gets a TLS leaf certificate from OpenBao. The root CA key never
leaves the automation host; OpenBao holds only an intermediate CA, and each
host's agent may only issue for that host's own auto-detected names/IPs.

```
offline root CA (automation host, root-only /root/openbao-seal-backup/pki/)
  └─ intermediate CA inside OpenBao mount pki-host (key generated in OpenBao)
       └─ leaf host-<inventory_hostname> (OpenBao agent template on each host)
```

### Offline root custody and the intermediate

* **Root CA key and certificate** live only in
  `/root/openbao-seal-backup/pki/` on the automation host (directory root
  0700): `root-ca.key` (root 0400), `root-ca.crt` (root 0444) and
  `root-ca.srl`. The key is never committed, printed, or stored in OpenBao.
  Generate/keep it with the offline helper (it is idempotent and creates the
  key/cert only when both are absent; a half-present pair is refused):
  `files/services/openbao/scripts/pki/openbao-offline-ca.sh`
  (`ensure-root`, `show-root-cert`, `sign-intermediate <csr|-> [<out|->]`,
  env `OPENBAO_PKI_ROOT_DIR`, `OPENBAO_PKI_ROOT_DAYS` (default 3650),
  `OPENBAO_PKI_INTERMEDIATE_DAYS` (default 1095)). The same helper can sign
  future intermediates (services, client/mTLS); only the host one exists now.
* **Live root certificate** (public, generated 2026-12-24): subject/issuer
  `O=homelab, CN=homelab-openbao-root-ca`, valid 2026-12-25 to 2036-12-22,
  SHA-256 fingerprint
  `D7:07:B3:D8:A1:B6:5D:B5:38:4B:49:7C:1B:B8:70:31:54:EB:CC:AA:2D:61:1C:79:37:E5:2E:2F:C8:97:A5:BF`.
  Published copies:
  * server: `{{ openbao_server_root }}/config/pki-root-ca.pem`
    (`/var/appdata/openbao/config/pki-root-ca.pem`), installed by the play;
  * repo (non-secret, for the alma-bootc image):
    `files/services/openbao/config/pki-root-ca.pem`;
  * OpenBao KV v2 for in-image/agent consumption:
    `kv/homelab/pki/root-ca`, key `certificate` (CLI
    `bao kv get kv/homelab/pki/root-ca`; API
    `/v1/kv/data/homelab/pki/root-ca`).
* **Intermediate mount `pki-host`** (PKI secrets engine,
  `openbao_pki_mount`): intermediate `CN=homelab-openbao-host-intermediate-ca`,
  signed by the offline root, valid 2026-12-25 to 2029-12-24 (3 years),
  `max_lease_ttl=26280h`. The key was generated inside OpenBao by
  `pki-host/intermediate/generate/internal` (EC P-256, key stays in OpenBao);
  only the CSR was exported, signed offline with openssl and imported with
  `pki-host/intermediate/set-signed`.
  * URLs: `issuing_certificates=https://openbao.mesh.homelabb.cc/v1/pki-host/ca`,
    `crl_distribution_points=https://openbao.mesh.homelabb.cc/v1/pki-host/crl`.
  * CRL: enabled, `expiry=72h`.
* **Idempotent, gated server play**: `openbao_pki_configure` gates
  `tasks/configure-pki.yaml` (true in `openbao.yaml`; the task asserts it and
  needs `openbao_token`). It enables the mount only when absent, reads
  `pki-host/cert/ca` first and **only** runs the offline-root/CSR/sign/import
  sequence when no intermediate exists; re-runs never re-key or overwrite the
  root or intermediate, and URLs/CRL/KV/role/policy writes are read-compared
  first. It also publishes the root cert to the server path and KV path above.

### Per-host roles, policies and AppRole attachment

For every host in the `openbao_agent` group the play configures:

* **PKI role** `host-<inventory_hostname>`: `allowed_domains` is derived from
  the host's detected DNS names (FQDN, short name and `hostname -A` aliases),
  `allow_bare_domains=true`, `allow_subdomains=false`,
  `allow_glob_domains=false`, `allow_any_name=false`,
  `allow_wildcard_certificates=false`, `allow_ip_sans=true`,
  `allow_localhost=false`, `enforce_hostnames=false`, `server_flag=true`,
  `client_flag=true`, `key_type=ec`, `key_bits=256`,
  `key_usage=DigitalSignature`, `ext_key_usage=ServerAuth,ClientAuth`,
  `no_store=true`, `generate_lease=false`, `require_cn=true`,
  `ttl=168h`, `max_ttl=720h`.
* **Policy** `openbao-agent-pki-<inventory_hostname>` from
  `config/policies/agent-pki.hcl.j2`: `update` only on
  `pki-host/issue/host-<host>` and `read` on
  `kv/data/homelab/pki/root-ca`. It cannot issue another host's role or read
  other KV paths.
* **AppRole attachment** without dropping existing policies: the play reads
  `auth/approle/role/<role>` and appends the PKI policy to `token_policies`.
  Existing names are kept:
  * `the-freezer` -> `openbao-agent`
    (`openbao-agent-audiomuse`, `openbao-agent-pki-the-freezer`,
    `openbao-agent-ssh-ca`);
  * `likes-it-cold` -> `openbao-agent-likes-it-cold`
    (`openbao-agent-pki-likes-it-cold`, `openbao-agent-ssh-ca`);
  * `larry` -> `openbao-agent-larry`
    (`openbao-agent-pki-larry`, `openbao-agent-ssh-ca`);
  * `chuck` -> `openbao-agent-chuck`
    (`openbao-agent-pki-chuck`, `openbao-agent-ssh-ca`);
  * `ping` -> `openbao-agent-ping`
    (`openbao-agent-pki-ping`, `openbao-agent-ssh-ca`).

Live role/domain check: `host-the-freezer` allows
`the-freezer.lab.mesh.homelabb.cc`, `the-freezer`, `the-freezer.lab.lan`;
`host-likes-it-cold` allows `likes-it-cold.leo-banjo.ts.net`,
`likes-it-cold`, `likes-it-cold.lab.lan`; `host-larry` allows
`larry.leo-banjo.ts.net`, `larry`, `larry.lab.lan`; `host-chuck` allows
`chuck`, `chuck.public.oci.oraclevcn.com`; `host-ping` allows `ping.vpn.lan`,
`ping`, `unifi.localdomain`.

### Auto-detected SANs and host certificate delivery

No per-host names or IPs are pinned in inventory or in the ctmpl. The helper
`files/services/openbao/scripts/openbao-agent-identity.sh` runs on each host
(as the agent user) from the agent quadlet's `ExecStartPre` and from the
`openbao-agent-identity.timer` systemd user timer (every 5 min, installed by
`tasks/install-agent-identity.yaml`). It writes
`{{ openbao_agent_identity_host_file }}` (default
`/run/user/<vault uid>/openbao-agent/identity.json`; inside the container
`/run/openbao-agent/identity.json`) with:

```json
{
  "fqdn": "hostname -f",
  "short_name": "hostname -s",
  "dns_names": ["fqdn", "short_name", "hostname -A aliases ..."],
  "ips": ["non-loopback, global-scope addresses from ip -j addr"]
}
```

`config/templates/host-cert.ctmpl` reads that file with consul-template `file`
+ `parseJSON` and calls `pkiCert` with `common_name`, `alt_names` and
`ip_sans`. The paths (agent config/templates/rendered dir, identity file,
cert/key/bundle names, container paths) are Ansible variables in
`openbao.yaml`; defaults match the current rootless quadlet layout.

* **One pkiCert call, one cert/key pair.** `pkiCert` uses its template
  destination file as its certificate cache; two separate pkiCert templates
  would fetch two different certs. The agent template writes to
  `rendered/host-bundle.pem` (0600, cache: key + cert + CA) and uses
  `writeToFile` to emit the consumer files:
  * `rendered/host.crt` (0644): leaf certificate followed by the intermediate
    chain;
  * `rendered/host.key` (0600): the private key.
  The bundle keeps `.Key` available when the agent restarts and loads a still
  valid cert from the cache.
* **Identity-file ordering caveat**: consul-template's `file` function is a
  lazy dependency that returns an empty string on the first evaluation, so the
  template guards the `pkiCert` call with `if $identity_raw`. This prevents
  registering a PKI query with nil arguments on the first render pass; once
  the file dependency resolves, the next pass calls `pkiCert` with the real
  values.
* **Renewal/caching caveat**: `pkiCert` only re-issues when the cached
  certificate is near expiry, so changes to detected hostnames/IPs take effect
  at the next certificate renewal, not immediately. The leaf TTL is bounded at
  168h (7 days), max 720h (30 days). A renewal test with `ttl=20s` on a
  temporary agent container (using `host-larry`, destination outside the live
  agent dir) changed serial at t=18s and logged two template renders; the
  temporary container/files were removed. Restarting the live agent re-renders
  from the cached bundle with the same serial and keeps working.
* **Trust anchor**: on non-bootc hosts only (detected by `/run/ostree-booted`,
  i.e. `ping`), `tasks/install-pki-trust-anchor.yaml` installs the root cert at
  `/etc/pki/ca-trust/source/anchors/openbao-root-ca.pem` (0644) and notifies
  `update-ca-trust extract`. Bootc/ostree hosts are deliberately skipped; the
  alma-bootc agent fetches the root cert from `kv/homelab/pki/root-ca` and its
  privileged installer writes the same anchor at runtime. The current OpenBao
  listener/manual homelab CA is unchanged.

### Enrollment and rotation

* The server play (`tasks/enroll-approle.yaml` /
  `enroll-approle-host.yaml`) loops over `openbao_agent`, ensures each AppRole
  exists (creating a missing one with the base `openbao-agent-ssh-ca` policy),
  reads its `role-id`, checks the host for existing
  `/var/lib/vault/openbao-agent/{role-id,secret-id}` and mints a new
  `secret-id` only when the host lacks credentials or
  `openbao_approle_rotate_secret_ids=true`. The result is held in controller
  memory as `openbao_approle_enrollment` (never written to the repo or
  controller disk) and consumed by the fleet play, which writes
  `role-id`/`secret-id` 0600 as the agent user.
* New hosts need no manually supplied vaulted secret-id. The legacy path still
  works: `openbao_agent_role_id` / `openbao_agent_secret_id` (vaulted vars)
  take precedence when set, and a host with existing credential files is left
  untouched when no new secret-id was minted.
* **Rotation**: run the play with
  `-e openbao_approle_rotate_secret_ids=true` so the server mints new secret
  IDs, the fleet play writes them, and the agent restarts. Existing secret IDs
  are not revoked (role uses unlimited uses/TTL); to revoke old ones use
  `bao list auth/approle/role/<role>/secret-id-accessor` and destroy as
  needed. Tested live on the-freezer: rotation wrote a new secret-id, restarted
  the agent, and the agent kept its cached certificate and stayed active.
* **AppRole secret-ID settings**: the in-image agent keeps its `secret-id`
  file across restarts, so each agent AppRole is ensured to have
  `secret_id_num_uses=0`, `secret_id_ttl=0` and `bind_secret_id=true`
  (reusable, non-expiring secret IDs for reauthentication; the role still has
  `token_ttl=1h`, `token_max_ttl=4h`, `token_no_default_policy=true`). The
  play reads each role and only writes the `secret-id-num-uses` /
  `secret-id-ttl` endpoints when they differ. All five live roles were read back
  with 0/0/true. Host PKI roles are `host-<short hostname>`; the play asserts
  the inventory name equals the host's detected `hostname -s` (all five
  currently match).
* **In-image contract (live on the four bootc hosts since 2026-12-25)**:
  `openbao_agent_layout` is set per host in `inventory/hosts.yml`: `inimage`
  for `the-freezer`, `likes-it-cold`, `chuck` and `larry`; `container` for
  `ping` (non-bootc, no in-image units). `tasks/install-agent.yaml` +
  `tasks/install-agent-inimage.yaml` deliver against the alma-bootc contract:
  units `openbao-agent@host.service`, `openbao-cert-install@host.service`/
  `.path`; agent user `openbao-agent-host`; config
  `/etc/openbao-agent/host/agent.hcl` (0640 root:openbao-agent-host);
  credentials `/var/lib/openbao/host/{role-id,secret-id}` (0640
  root:openbao-agent-host); templates in
  `/etc/openbao-agent/host/templates/` (0640 root:openbao-agent-host);
  staging `/var/lib/openbao/host/staging/` (0700 openbao-agent-host) and
  rendered extras in `/var/lib/openbao/host/rendered/` (0750
  openbao-agent-host). The image identity helper
  `/usr/libexec/openbao/host-identity` + `openbao-host-identity.service`
  writes `/run/openbao-agent/host/identity.json` (`fqdn`, `short_name`,
  `dns_names`, `ips`). The agent renders the public root CA from
  `kv/data/homelab/pki/root-ca` and the host leaf/chain into the staging
  directory; the image's `openbao-cert-install@host.path` validates and
  installs the root anchor (`/etc/pki/ca-trust/source/anchors/openbao-root-ca.pem`),
  updates host + container trust, and installs `/etc/pki/tls/certs/host.crt`
  (0644 root:root) and `/etc/pki/tls/private/host.key` (0600 root:root).
  The agent also renders `/var/lib/openbao/host/rendered/ssh-user-ca.pub` and
  any `openbao_agent_extra_templates` entries. After writing config/templates,
  Ansible retires the legacy container agent, starts/enables the image units,
  and handles the image unit start-limit issues described below. The image
  owns unenrollment (`/usr/sbin/openbao-unenroll-host`) and status
  (`/usr/sbin/openbao-agent-status host`); an unreadable root cert at
  `kv/data/homelab/pki/root-ca` shows as a template error in the agent
  journal.

### Live rollout evidence (2026-12-24)

* Server PKI play: root generated root-only on the automation host;
  intermediate signed and imported into `pki-host`; all five roles/policies
  written; PKI policy attached to all five AppRoles preserving existing
  policies. Second run:
  `ok=160 changed=0 unreachable=0 failed=0`.
* Fleet play on `likes-it-cold`, `larry`, `chuck`, `ping`: each agent active,
  `host.crt` 0644, `host.key` 0600, `host-bundle.pem` 0600; every cert parsed,
  verified with `openssl verify -CAfile pki-root-ca.pem -untrusted
  <intermediate> <leaf>` -> `OK`, and its public key matched `host.key`.
  Subject/SANs were the host-detected names/IPs and EKU was
  `TLS Web Server Authentication, TLS Web Client Authentication`.
  `vault` uid is 2802 on the-freezer/likes-it-cold/larry and 2801 on
  chuck/ping (the identity file and systemd units follow the real uid).
  Fleet re-run on those four: `changed=0` on all four.
* Per-host isolation check with larry's agent token: requesting
  `pki-host/issue/host-larry` with disallowed CN returned 400 from the role
  (permission granted); requesting `pki-host/issue/host-ping` returned 403;
  reading `kv/data/homelab/pki/root-ca` returned 200 with the certificate;
  reading `kv/data/media/audiomuse/postgres` returned 403.
* Short-hostname and reusable-secret-ID check: all five inventory names equal
  the hosts' detected `hostname -s`; all five AppRoles read back
  `secret_id_num_uses=0`, `secret_id_ttl=0`, `bind_secret_id=true`.
* `ansible-lint openbao.yaml` (production profile) passed with 0 failures;
  `ansible-playbook openbao.yaml --syntax-check` passed.
* Note on live drift: the-freezer's existing `agent.hcl` also had an
  unmerged AudioMuse template
  (`rendered/audiomuse-postgres.env`); the live run passed it through
  `openbao_agent_extra_templates` so it was preserved, and the-freezer's
  AppRole still has `openbao-agent-audiomuse`.
* Also restored the existing `chuck` WARP reachability exception
  (`warp-openbao-reachability.service` on the-freezer) so chuck could reach
  the TLS listener again; no repo behavior was changed for that.

### Live rollout (2026-12-25): in-image enrollment and container agent retirement

The four alma-bootc hosts (`the-freezer`, `likes-it-cold`, `chuck`, `larry`)
were enrolled on the in-image systemd agent; `ping` stayed on the rootless
container agent. The server play minted AppRole secret IDs only for the four
bootc hosts (the in-image credential directories did not exist yet); `ping`'s
existing container credentials were left untouched.

* **Inventory and configuration**: `inventory/hosts.yml` sets
  `openbao_agent_layout: inimage` on the four bootc hosts and `container` on
  `ping`, plus the-freezer's `openbao_agent_extra_templates` (source
  `/etc/openbao-agent/host/templates/audiomuse-postgres.ctmpl`, destination
  `/var/lib/openbao/host/rendered/audiomuse-postgres.env`, perms `0600`) and
  `openbao_agent_extra_template_syncs`. `openbao.yaml` no longer hardcodes
  `openbao_agent_layout: container` in either play; `config/agent.hcl` takes
  the in-image config, template, rendered, runtime and credential paths.
  In-image host leaves are staged for `openbao-cert-install@host.path` with
  `config/templates/host-cert-staging.ctmpl`; `root-ca.ctmpl` renders the KV
  root CA. `tasks/retire-agent-container.yaml` removes the legacy rootless
  `openbao-agent` container, its vault user quadlet and the vault
  `openbao-agent-identity.{service,timer}` units while leaving the-freezer's
  OpenBao server (`openbao.container`/`openbao.service`, `/var/appdata/openbao`
  and its Podman secrets) untouched.
* **AudioMuse capability preserved**: the-freezer's in-image agent renders
  `audiomuse-postgres.env` from the existing `openbao-agent-audiomuse`
  policy. `openbao-extra-env-sync-audiomuse-postgres.service`/`.path` watch
  the in-image rendered file and atomically keep
  `/var/home/media/.config/audiomuse/postgres.env` (`media:media 0600`)
  current, restarting the media AudioMuse user services only when the content
  changes. The path unit was verified live by touching the rendered file; the
  sync service ran and both files matched.
* **Image-side start-limit fixes**: on the alma-bootc image,
  `openbao-host-identity.service` was restarted rapidly at boot by the
  NetworkManager dispatcher and hit the default start limit; a drop-in sets
  `StartLimitIntervalSec=0`. `openbao-container-trust.path` and
  `openbao-cert-install@host.path` set `PathExists=` alongside `PathChanged=`;
  because their target services are `Type=oneshot` and become inactive
  immediately, `PathExists=` re-triggered them in a tight loop until the start
  limit was hit (and after staging existed, `openbao-cert-install@host.service`
  spun continuously). Drop-ins clear `PathExists=` and keep `PathChanged=` for
  the CA bundle and the staging bundle/root-CA files. Both path watchers were
  verified to trigger once on file change and then return to waiting with no
  failed units.
* **Per-host verification** (all four bootc hosts):
  `openbao-agent@host.service` active and enabled;
  `openbao-cert-install@host.path` active and enabled;
  `openbao-cert-install@host.service` inactive after installing;
  `systemctl --failed` contains no OpenBao units.
  `openbao-agent-status host` reports config and both credential files as
  `root:openbao-agent-host 640`, the trust anchor as
  `O=homelab, CN=homelab-openbao-root-ca`, and a valid host certificate.
  `openssl verify -CAfile /etc/pki/ca-trust/source/anchors/openbao-root-ca.pem
  -untrusted /var/lib/openbao/host/staging/ca-chain.pem
  /etc/pki/tls/certs/host.crt` returns `OK`;
  `/etc/pki/tls/certs/host.crt` is `root:root 644`,
  `/etc/pki/tls/private/host.key` is `root:root 600` and its public key matches
  the certificate; `rendered/ssh-user-ca.pub` matches
  `/etc/ssh/openbao_user_ca.pub`.
* **Legacy retirement**: on all four bootc hosts the vault user's
  `openbao-agent` container, `openbao-agent.container` quadlet and
  `openbao-agent-identity.{service,timer}` units are gone and
  `openbao-agent.service` is inactive. Exactly one `bao agent` process runs per
  host (the in-image `/etc/openbao-agent/host/agent.hcl` on the four; the
  container `/openbao/config/agent.hcl` on `ping`), so there are no duplicate
  token renewals. On `the-freezer`, `openbao.service`, the `openbao` container
  and its data remain active and the server still reports initialized/unsealed.
* **Ping unchanged**: `ping` keeps its rootless container agent active,
  `openbao-agent-identity.timer` active, no in-image units, and continues to
  render `/var/lib/vault/openbao-agent/rendered/{host.crt,host.key,
  host-bundle.pem,ssh-user-ca.pub}`; the rotated host leaf verifies against
  the root anchor with the intermediate from `host.crt`.

### Agent token self-renewal and audit logrotate (2026-12-26)

* **Incident**: all five host agent AppRoles (`openbao-agent` and
  `openbao-agent-{likes-it-cold,chuck,larry,ping}`) set
  `token_no_default_policy=true` and only held their workload policies
  (`openbao-agent-ssh-ca`, `openbao-agent-pki-<host>`, and
  `openbao-agent-audiomuse` on `the-freezer`). None granted
  `auth/token/renew-self` or `auth/token/lookup-self`, so when agents
  attempted token renewal OpenBao returned `403 permission denied` and the
  in-image agents spin-looped `auth/token/renew-self` at ~2,000+ req/s.
  Without log rotation on `/var/appdata/openbao/logs/audit.log`, the audit log
  grew to 456 GB and filled `/var` to 100%.
* **Least-privilege policy fix**: added
  `config/policies/agent-token-self.hcl` (policy
  `openbao-agent-token-self`), granting only `auth/token/lookup-self`
  (`read`) and `auth/token/renew-self` (`update`), matching the repo's
  `token_no_default_policy=true` convention used by the JWT/OIDC policies
  (without enabling the broader built-in `default` policy).
  `tasks/enroll-approle.yaml` / `enroll-approle-host.yaml` write the policy
  and attach it to every host in `openbao_agent` while preserving existing
  policies; `tasks/configure-pki-host.yaml` includes it when creating new
  AppRoles.
* **Audit logrotate**: `tasks/install-server.yaml` installs
  `/etc/logrotate.d/openbao` from `config/logrotate-openbao.j2`
  (`su vault vault`, `daily`, `maxsize 100M`, `rotate 14`, `nodateext`,
  `compress`, `missingok`, `notifempty`, `copytruncate`) and sets SELinux
  fcontext `var_log_t` on `/var/appdata/openbao/logs(/.*)?` (plus
  `restorecon`) so `logrotate.service` (`logrotate_t` under SELinux
  enforcing) can rotate the audit log while OpenBao (`spc_t`) continues
  writing to it.
* **Live verification**: applied via Ansible, restarted `openbao-agent@host`
  on `the-freezer`/`likes-it-cold`/`chuck`/`larry` and `openbao-agent` on
  `ping` (all five logged `agent.auth.handler: renewed auth token`), verified
  `logrotate -d` and a real `systemctl start logrotate.service` run (exit 0,
  rotated and compressed to `audit.log.1.gz`), confirmed least-privilege with a
  throwaway `openbao-agent-token-self` token (`lookup-self` and `renew-self`
  succeeded, `cubbyhole/test` denied), and verified zero
  `auth/token/renew-self` errors and zero failed systemd units.
* **Remaining image-side issues**: the alma-bootc `openbao-agent@host` runs
  the RPM `bao` 2.6.6-1.el10_3 while the server is OpenBao 2.7.4 (the agent
  logs a version-mismatch note but works). The image's own
  `openbao-container-trust.path` and `openbao-cert-install@.path` `PathExists=`
  loops and the `openbao-host-identity.service` boot start-limit still need an
  upstream alma-bootc fix; the drop-ins installed by
  `install-agent-inimage.yaml` are the workaround until then.
* **Commands used**:
  `ansible-playbook openbao.yaml --start-at-task 'Enroll OpenBao agent AppRoles'
  -e @/tmp/opencode/openbao-live-vars.yml` (extra vars: `ansible_user`,
  `ansible_ssh_private_key_file`, `openbao_token` from
  `/root/.openbao-token`, and the published SSH CA public key).
  `ansible-lint openbao.yaml` and `ansible-playbook openbao.yaml
  --syntax-check` both pass.

### Fleet SSH User CA and remaining host enrollment (2026-12-29)

* **Inventory and playbook (`openbao.yaml`, `inventory/hosts.yml`)**:
  * Added `authentik` (`10.8.10.61`, `core`) and `postgres` (`10.8.10.60`,
    `core`) to `openbao_agent` with `openbao_agent_layout: container` — both
    run `ghcr.io/braccae/postgresql:main` (AlmaLinux 10.3 bootc, built
    2026-12-19, no updates available) which does not yet embed the in-image
    `openbao-agent@host.service` units. Each received a scoped PKI role
    (`host-authentik`, `host-postgres`), policy (`openbao-agent-pki-*`),
    AppRole (`openbao-agent-*` with `openbao-agent-ssh-ca`,
    `openbao-agent-token-self`, and `openbao-agent-pki-*`), rootless container
    `openbao-agent.service` under `vault`, and `TrustedUserCAKeys`.
  * Added `openbao_sshd_ca` group and play in `openbao.yaml` for sshd-only
    hosts (`caddy-public`, `proxmox-backup`, `pong`, `dev-world`), using
    `tasks/install-sshd-ca.yaml` without disabling existing static key auth.
  * Updated `proxmox-backup` IP to `10.8.10.71` (`openbao_sshd_service:
    ssh.service`), set `openbao_sshd_service: ssh.service` on `pong`, set
    `ansible_user: core` on `ping`, and documented `truenas` (`10.8.10.148`,
    `truenas_admin`) and `dev-world` (`10.8.10.236`, `developer`).
* **`caddy-public` (`10.8.255.10`)**: booted on `ghcr.io/braccae/alma:latest`
  from `2026-01-18` (AlmaLinux 10.1 bootc) with a `cachedUpdate` from
  `2026-12-28T23:30:09Z` pending reboot and static hostname unset
  (`localhost`). Lacks in-image `openbao-agent@host.service` until upgraded/rebooted;
  enrolled `/etc/ssh/openbao_user_ca.pub` and
  `/etc/ssh/sshd_config.d/60-openbao-user-ca.conf`.
* **Proxmox Backup Server (`10.8.10.71`)**: attached `openbao-agent-ssh-ca`
  to the existing `proxmox-backup-server` AppRole (preserving
  `pbs-cert-reader`), installed `/etc/openbao-agent/templates/ssh-user-ca.ctmpl`
  and template stanza rendering `/etc/ssh/openbao_user_ca.pub` (`0644`), and
  staged `/etc/ssh/sshd_config.d/60-openbao-user-ca.conf`.
* **TrueNAS SCALE 27.0.1 (`10.8.10.148`)**: stored the CA public key at
  persistent `/mnt/apps/openbao/ssh-user-ca.pub` (`root:root 0644`) and
  configured `TrustedUserCAKeys /mnt/apps/openbao/ssh-user-ca.pub` via
  `midclt call ssh.update`, then reloaded `ssh`.
* **Skipped**: `noodle` (`10.8.10.3`, being wiped to LVM2 bootc), `cold-war`
  (`10.8.10.4`, unreachable), and `pantsquilting` (external OCI).
* **Verification**: `sshd -t` passed on all Linux hosts, `PubkeyAuthentication
  yes` confirmed, static `~/.ssh/homelab-key` fallback verified, and live
  short-lived OpenBao SSH user certificates (`ssh-client-signer/sign/homelab-user`)
  logged in successfully to all 7 newly enrolled hosts (`authentik`,
  `postgres`, `caddy-public`, `proxmox-backup`, `truenas`, `pong`, `dev-world`).

### firewalld-rest mTLS service PKI (2026-12-31)

`firewalld-rest.yaml` provisions the OpenBao PKI and the built-in alma-bootc
`firewalld-rest` OpenBao service instance used by the `firewalld-dbus-rest`
mTLS API. The contract is `braccae/firewalld-rest` README and
`braccae/alma-bootc` PR #101 (`feature/firewalld-rest`, commit `0e452ed`).
The play never edits alma-bootc or firewalld-rest; it consumes the image's
`/usr/sbin/openbao-enroll-firewalld-rest` helper and systemd units.

Targets: the `bootc` inventory group (`the-freezer`, `likes-it-cold`,
`chuck`, `larry`) - all four are the alma-bootc hosts carrying the daemon,
sysusers accounts (`fwrest`, `openbao-agent-firewalld-rest`), helper and units
added by PR #101. `the-freezer` is also the OpenBao server host where the PKI
tasks run.

#### OpenBao objects

Non-secret defaults live in
`files/services/openbao/config/firewalld-rest-defaults.yml`. The playbook needs
a short-lived `openbao_token` (vaulted vars or `-e`) for the server play only;
no persistent service-account credential file is stored on dev-world.

| Object | Details |
| --- | --- |
| `pki-service` mount | Dedicated service intermediate, `CN=homelab-openbao-service-intermediate-ca`, key generated inside OpenBao, CSR signed by the offline root in `/root/openbao-seal-backup/pki` (root key never leaves the automation host), 3-year cert, `max_lease_ttl=26280h`, URLs `https://openbao.mesh.homelabb.cc/v1/pki-service/{ca,crl}`, CRL expiry 72h. Re-runs never re-key or overwrite it. |
| Server role `firewalld-rest-<host>` | One per bootc host on `pki-service` (not one shared role). `allowed_domains` from the host identity JSON (`fqdn`, `short_name`, `dns_names`); `allowed_ip_sans_cidr` from the host identity JSON `ips` (`/32` IPv4, `/128` IPv6); `allow_ip_sans=true`, `allow_bare_domains=true`, `allow_subdomains=false`, `allow_any_name=false`, `allow_wildcard_certificates=false`, `server_flag=true`, `client_flag=false`, `ext_key_usage=ServerAuth` only, `key_usage=DigitalSignature`, EC P-256, `require_cn=true`, `no_store=true`, `ttl=168h`, `max_ttl=720h`. |
| Policy `openbao-agent-firewalld-rest-pki-<host>` | Only `update` on `pki-service/issue/firewalld-rest-<host>` (no KV or other-role access). |
| AppRole `openbao-agent-firewalld-rest-<host>` | Policies `openbao-agent-firewalld-rest-pki-<host>` plus `openbao-agent-token-self`, `token_no_default_policy=true`, `token_ttl=1h`, `token_max_ttl=4h`, `secret_id_num_uses=0`, `secret_id_ttl=0`. Role ID/secret ID are passed as temp files to the image helper, which writes them to `/var/lib/openbao/firewalld-rest/{role-id,secret-id}` (`0640 root:openbao-agent-firewalld-rest`). A secret ID is minted only when the host has no credential files or `openbao_firewalld_rest_rotate_secret_ids=true`. |
| Client role `firewalld-rest-client` | On `pki-service`, `allowed_domains` exactly `network-tools-mcp.mesh.homelabb.cc`, `allow_bare_domains=true`, `allow_subdomains=false`, `allow_any_name=false`, `allow_ip_sans=false`, `client_flag=true`, `server_flag=false`, `ext_key_usage=ClientAuth` only, EC P-256, `ttl=168h`, `max_ttl=720h`, `no_store=true`. Separate from the server roles/keys. |

The client certificate and key are issued by the server play and written
root-only on the automation host at
`/root/openbao-seal-backup/firewalld-rest-client/` (`0700 root:root`):

* `fwrest-ca.crt` - service intermediate followed by the offline root
  (used by clients to verify host server leaves, which are installed as leaf
  only);
* `fwrest-client.crt` - leaf followed by the service intermediate;
* `fwrest-client.key` - `0600 root:root`.

The server play reissues only when the files are missing, the certificate has
less than 24h left, the CN/SAN no longer matches, or
`openbao_firewalld_client_rotate=true`. No key material is committed, printed
or logged.

#### Host enrollment and verification

`files/services/openbao/tasks/enroll-firewalld-rest.yaml` runs per bootc host:

1. Verifies `/etc/pki/ca-trust/source/anchors/openbao-root-ca.pem` is a valid
   cert and `/run/openbao-agent/host/identity.json` is readable (host must
   already be enrolled through the host PKI play).
2. Requires the alma-bootc PR #101 helper and unit (or falls back to rendering
   byte-identical `agent.hcl`/`install.conf` from
   `config/templates/firewalld-rest-{agent.hcl,install.conf}.j2` when
   `openbao_firewalld_rest_allow_fallback=true` and the unit exists).
   It also ensures `/etc/openbao-agent` is `0755 root:root`: the alma-bootc
   host enrollment left it `0750 root:openbao-agent-host`, which denied the
   `openbao-agent-firewalld-rest` user traversal of
   `/etc/openbao-agent/firewalld-rest/agent.hcl` (contract mismatch reported
   upstream; the host and service instance subdirectories stay `0750`).
3. Writes the firewalld-rest AppRole credentials only when newly minted or
   rotated, then invokes the image helper with the address, bootstrap CA,
   `pki-service` mount and this host's `firewalld-rest-<host>` role. An
   enrollment digest at `/etc/openbao-agent/firewalld-rest/.ansible-enrollment`
   keeps re-runs at `changed=0` unless the address/mount/role/identity/CA changes.
   The defaults use the direct TLS listener `https://10.8.10.3:8200` with
   `--server-name openbao.mesh.homelabb.cc` (the listener certificate's DNS
   SAN; the-freezer's LAN address moved from `10.8.10.237` to `10.8.10.3`)
   and the homelab listener CA `files/services/openbao/config/ca.crt` as the
   bootstrap CA.
4. Manages a systemd drop-in for any host whose `openbao_firewalld_rest_listen_port`
   inventory variable differs from `openbao_firewalld_rest_default_port` (8443):
   `openbao_firewalld_rest_port` is resolved per host, and for 58443 the play
   writes `/etc/systemd/system/firewalld-dbus-rest.service.d/10-listen-port.conf`
   overriding `ExecStart` to use `--port 58443` and protecting
   `22/tcp,8443/tcp,58443/tcp`. For 8443 it removes any stale override. The
   drop-in is needed because alma-bootc's unit hardcodes `--port 8443`; the
   binary itself accepts `--port`.
5. Adds a firewalld rich rule in the public zone for each address in
   `openbao_firewalld_mcp_source_addresses` (default dev-world LAN
   `10.8.10.236/32` and WARP `10.64.0.2/32`) to the host's firewalld-rest port.
   When firewalld is not running (the-freezer), `ansible.posix.firewalld`
   writes the rule offline to permanent config only and does not start firewalld.
6. Starts the agent and certificate watcher, waits for the first staged
   certificate, starts `openbao-cert-install@firewalld-rest.service`, starts
   `firewalld-dbus-rest.service`, and asserts:
   `/etc/pki/tls/certs/firewalld-rest.crt` is `root:fwrest 0644` with the
   expected DNS SANs and CN, `/etc/pki/tls/private/firewalld-rest.key` is
   `root:fwrest 0640` and matches the certificate, the chain verifies against the
   root anchor, and `openbao-agent@firewalld-rest.service`,
   `openbao-cert-install@firewalld-rest.path` and
   `firewalld-dbus-rest.service` are all active and enabled.

#### network-tools-mcp consumer requirements

No change is needed in the `network-tools-mcp` repository itself; its config
expects these files (see its `firewalld-hosts.yaml.example` and quadlet):

| Consumer path (on the MCP host) | Container mount | Source on automation host |
| --- | --- | --- |
| `/etc/network-tools-mcp/certs/fwrest-ca.crt` | `/run/secrets/fwrest-ca.crt` | `/root/openbao-seal-backup/firewalld-rest-client/fwrest-ca.crt` |
| `/etc/network-tools-mcp/certs/fwrest-client.crt` | `/run/secrets/fwrest-client.crt` | `/root/openbao-seal-backup/firewalld-rest-client/fwrest-client.crt` |
| `/etc/network-tools-mcp/certs/fwrest-client.key` | `/run/secrets/fwrest-client.key` | `/root/openbao-seal-backup/firewalld-rest-client/fwrest-client.key` |

`firewalld-hosts.yaml` sets `ca_file: /run/secrets/fwrest-ca.crt`,
`client_cert: /run/secrets/fwrest-client.crt` and
`client_key: /run/secrets/fwrest-client.key`. The client identity is the exact
CN/DNS SAN `network-tools-mcp.mesh.homelabb.cc`, matching the alma-bootc unit's
`--mtls-allowed-clients`. The host daemon verifies clients against the root
anchor only, so the client must present `fwrest-client.crt` with its intermediate
chain; clients must trust `fwrest-ca.crt` because hosts install only the leaf
certificate.

#### Runbook

```bash
export ANSIBLE_VAULT_PASSWORD_FILE=/path/to/vault-pass

# Static checks
ansible-playbook firewalld-rest.yaml --syntax-check
ansible-lint firewalld-rest.yaml

# Server side only (pki-service, per-host roles/policies/AppRoles, client cert)
ansible-playbook firewalld-rest.yaml --limit the-freezer \
  -e openbao_token="$OPENBAO_TOKEN" \
  -e openbao_firewalld_rest_enabled=false

# Dry run of server + one host (after bootc hosts run an image with PR #101)
ansible-playbook firewalld-rest.yaml --check --limit the-freezer,larry \
  -e openbao_token="$OPENBAO_TOKEN"

# Full roll-out to the bootc group
ansible-playbook firewalld-rest.yaml -e openbao_token="$OPENBAO_TOKEN"

# Rotate the network-tools-mcp client certificate
ansible-playbook firewalld-rest.yaml --limit the-freezer \
  -e openbao_token="$OPENBAO_TOKEN" \
  -e openbao_firewalld_client_rotate=true

# Rotate AppRole secret IDs and force re-render on the hosts
ansible-playbook firewalld-rest.yaml -e openbao_token="$OPENBAO_TOKEN" \
  -e openbao_firewalld_rest_rotate_secret_ids=true \
  -e openbao_firewalld_rest_force_reenroll=true
```

Useful read-only verification on a bootc host (after upgrade and enrollment):

```bash
sudo openbao-agent-status firewalld-rest
sudo systemctl is-active openbao-agent@firewalld-rest.service \
  firewalld-dbus-rest.service openbao-cert-install@firewalld-rest.path
sudo systemctl is-enabled openbao-agent@firewalld-rest.service \
  firewalld-dbus-rest.service openbao-cert-install@firewalld-rest.path
sudo stat -c '%n %U:%G %a' /etc/pki/tls/certs/firewalld-rest.crt \
  /etc/pki/tls/private/firewalld-rest.key
sudo openssl verify -CAfile /etc/pki/ca-trust/source/anchors/openbao-root-ca.pem \
  -untrusted /var/lib/openbao/firewalld-rest/staging/ca-chain.pem \
  /etc/pki/tls/certs/firewalld-rest.crt
```

#### Live evidence and remaining steps (2026-12-31)

* `pki-service` was created on the-freezer with an intermediate
  (`CN=homelab-openbao-service-intermediate-ca`, serial
  `40890F51C29266A6706238F37A3D88CA6B0D4A85`, issuer `O=homelab,
  CN=homelab-openbao-root-ca`, valid 2026-12-31 to 2029-12-30) signed by the
  offline root. Its four per-host roles/policies/AppRoles and
  `firewalld-rest-client` role were created and read back; the client cert
  was issued to the root-only directory above (valid 2026-12-31 to 2027-01-07).
* Role isolation was verified with a temporary token holding larry's policy:
  issuing `pki-service/issue/firewalld-rest-larry` with larry's identity
  succeeded; larry's role with chuck's identity was rejected; another host's
  role, the client role, and `kv get homelab/pki/root-ca` were all denied.
  The client role rejects any identity other than
  `network-tools-mcp.mesh.homelabb.cc`.
* **Fleet enrollment (2026-12-31, after bootc hosts updated onto the PR #101
  image):** `firewalld-rest.yaml` ran against `the-freezer`,
  `likes-it-cold`, `larry` and `chuck` (chuck's SSH host key was verified:
  known_hosts ED25519 fingerprint matched the live key and a strict-host-key
  Ansible ping succeeded). All four now have:
  * `openbao-agent@firewalld-rest.service` active and enabled, with
    `/var/lib/openbao/firewalld-rest/{role-id,secret-id}` and
    `/etc/openbao-agent/firewalld-rest/agent.hcl` `root:openbao-agent-firewalld-rest 0640`;
  * `openbao-cert-install@firewalld-rest.path` active and enabled;
  * `/etc/pki/tls/certs/firewalld-rest.crt` issued by
    `CN=homelab-openbao-service-intermediate-ca`, valid to 2027-01-07,
    `root:fwrest 0644`, with the host identity's DNS and IP SANs, and
    `/etc/pki/tls/private/firewalld-rest.key` `root:fwrest 0640`;
  * `openssl verify -CAfile /etc/pki/ca-trust/source/anchors/openbao-root-ca.pem
    -untrusted /var/lib/openbao/firewalld-rest/staging/ca-chain.pem
    /etc/pki/tls/certs/firewalld-rest.crt` -> `OK` and matching key.
* **Per-host listen ports (inventory/hosts.yml):**
  * `likes-it-cold`, `larry`: `8443` (no drop-in)
  * `the-freezer`, `chuck`: `58443` via
    `/etc/systemd/system/firewalld-dbus-rest.service.d/10-listen-port.conf`
    (`--port 58443`, protected ports `22/tcp,8443/tcp,58443/tcp`).
  All four have `firewalld-dbus-rest.service` and
  `openbao-agent@firewalld-rest.service` active and enabled, and
  `openbao-cert-install@firewalld-rest.path` active and enabled. Re-running
  the playbook against all four reported `changed=0` on each host.
* **Firewalld ingress rules added via Ansible:**
  * the-freezer: `10.8.10.236/32` and `10.64.0.2/32` -> `58443/tcp` (written
    offline because firewalld is inactive)
  * chuck: `10.8.10.236/32` and `10.64.0.2/32` -> `58443/tcp`
  * larry, likes-it-cold: `10.8.10.236/32` and `10.64.0.2/32` -> `8443/tcp`
* **Live mTLS checks from dev-world:**
  * larry `10.8.10.38:8443`: health `200 {"status":"ok"}`, protected without
    cert `401 client certificate required`, protected with client cert
    `200 {"zone":"public","ports":[]}`.
  * likes-it-cold `10.8.10.239:8443`: health `200`, without cert `401`,
    with cert `200 {"zone":"public","ports":[{"port":443,"protocol":"tcp"}]}`.
  * chuck `10.16.0.174:58443`: health `200`, without cert `401`; with client
    cert `/v1/zones/internal/ports` -> `200 {"zone":"internal","ports":[]}`.
    `/v1/zones/public/ports` returns `502
    {"error":{"code":"firewalld_error","message":"firewalld returned invalid
    port \"50100-50200\"",...}}` because chuck's public zone contains a UDP
    port range and firewalld-rest v0.1.0 `GetPorts` parses each entry with
    `strconv.Atoi` (single ports only). This is a firewalld-rest daemon/contract
    limitation; this repo does not edit firewalld-rest and leaves the existing
    public-zone port range untouched.
  * the-freezer `10.64.0.7:58443`: health `200`, without cert `401`, with
    client cert -> `503 {"error":{"code":"firewalld_unavailable","message":"firewalld
    is not available"}}`. The daemon on the-freezer is active, but
    `firewalld.service` is disabled/inactive on that host. Because many
    existing services listen on ports not permitted by its public zone, it was
    not enabled here; final 200 on the-freezer requires enabling firewalld and
    reconciling its zone rules (owner decision).
* **Existing host agents fixed:** `openbao.yaml` now uses
  `openbao_agent_address: "https://10.8.10.3:8200"` and
  `openbao_agent_tls_server_name: "openbao.mesh.homelabb.cc"`, and
  `config/agent.hcl` renders `tls_server_name`. All seven `openbao_agent` hosts
  (`the-freezer`, `likes-it-cold`, `larry`, `chuck`, `ping`, `authentik`,
  `postgres`) were refreshed: configs carry the new address and server name,
  and each agent logged `renewed auth token` after restart (no no-route errors
  after that restart). The container-layout hosts (`ping`, `authentik`,
  `postgres`) are active as well.
* **Listener CA rotation completed (2026-12-31, owner approved):** the old
  listener CA key was missing, so a new offline internal listener CA and
  listener server certificate were generated root-only on dev-world in
  `/root/openbao-seal-backup/tls/`:
  * `openbao-ca.key` (`0400 root:root`; never committed or printed; owner
    custody path), `openbao-ca.crt` (`0444`), subject
    `O=homelab, CN=homelab-openbao-ca`, SHA-256
    `24:95:E2:8D:E7:DD:94:D1:39:20:E3:08:61:7A:A3:BB:48:32:7C:88:3F:2F:E9:27:82:6C:59:8F:43:FB:37:CE`,
    valid 2027-01-01 to 2036-12-29;
  * `openbao-server.key` (`0400 root:root`), `openbao-server.crt` (`0444`),
    subject `O=homelab, CN=openbao.mesh.homelabb.cc`, SHA-256
    `75:3E:F0:2E:B8:AF:94:A9:6A:23:50:58:31:0F:0B:1A:C7:D3:70:E2:DB:0B:E4:8D:3A:3E:A8:01:EE:FF:30:B1`,
    SANs `DNS:openbao.mesh.homelabb.cc, IP:10.8.10.3, IP:127.0.0.1`,
    valid 2027-01-01 to 2029-04-05.
  The old listener certificate (SHA-256
  `78:A9:51:BB:B8:C1:9A:6A:0E:BF:93:87:9C:B3:94:68:61:0A:3D:3D:D2:E3:EF:7A:4A:69:EA:F9:BC:41:80:C1`,
  SAN `IP:10.8.10.237`) was replaced. The overlap rollout was: (1) write an
  old+new CA bundle to `/var/appdata/openbao/config/tls/ca.crt`, all seven
  OpenBao agent CA files (`bootstrap-ca.pem`/`ca.pem`), all four
  firewalld-rest agent `bootstrap-ca.pem` files, the three proxy Caddy
  `openbao-ca.pem` files and caddy-public `/data/openbao-ca.pem`; (2) restart
  agents and confirm they still renewed tokens against the old listener;
  (3) switch `/var/appdata/openbao/config/tls/server.crt`/`.key` to the new
  pair and restart the `openbao.service` user unit; (4) replace every trust
  file and repo `files/services/openbao/config/ca.crt` with the new CA only.
  Verification from larry against `10.8.10.3:8200` with the new CA:
  `curl --cacert <new-ca> https://10.8.10.3:8200/v1/sys/health` -> `HTTP 200`;
  `curl --cacert <new-ca> --resolve openbao.mesh.homelabb.cc:8200:10.8.10.3
  https://openbao.mesh.homelabb.cc:8200/v1/sys/health` -> `HTTP 200`;
  `openssl s_client ... -verify_return_error` -> `Verify return code: 0 (ok)`;
  presented cert is the new cert above.
  `https://openbao.mesh.homelabb.cc/v1/sys/health` through caddy-public -> `200`.
* **Repo listener defaults now keep the new CA/cert:** `openbao.yaml` defaults to
  `openbao_tls_disable: false`, listener `10.8.10.3:8200` / cluster
  `10.8.10.3:8201`, `openbao_tls_cert_src:
  /root/openbao-seal-backup/tls/openbao-server.crt`, `openbao_tls_key_src:
  /root/openbao-seal-backup/tls/openbao-server.key`, and `openbao_tls_ca_src:
  files/services/openbao/config/ca.crt`. `install-server.yaml` now reads those
  controller-side root-only TLS sources through localhost become, so a future
  `openbao.yaml` run preserves the new listener certificate and CA instead of
  reverting to loopback/plaintext or the old CA.
* **Other listener-CA consumers fixed:** the rootful proxy Caddy instances on
  the-freezer and likes-it-cold still had
  `VAULT_ADDR=https://10.8.10.237:8200`; their live
  `/etc/containers/systemd/proxy/caddy.container` now uses
  `https://10.8.10.3:8200` and their `openbao-ca.pem` is the new listener CA.
  Both `caddy.service` units are active and healthy after restart. The chuck
  proxy Caddy was already on `10.8.10.3` (with `VAULT_SKIP_VERIFY=true`), and
  caddy-public was already on `10.8.10.3` with
  `tls_server_name openbao.mesh.homelabb.cc`. All seven OpenBao agents and all
  four firewalld-rest agents logged `renewed auth token` against the new
  listener after the rotation.
* **caddy-public backend target:** live
  `/var/home/core/caddy/caddyfile.d/50-mesh.caddyfile` already uses
  `reverse_proxy https://10.8.10.3:8200` with
  `tls_server_name openbao.mesh.homelabb.cc` and
  `tls_trusted_ca_certs /data/openbao-ca.pem` (the repo template/defaults in
  `files/services/proxy/config/caddy-public/caddyfile.d/50-mesh.caddyfile` now
  match this). Other unrelated vhosts in that live file still target
  `10.8.10.237`; they were not changed.
* **network-tools-mcp consumer step:** no Ansible- or repo-managed deployment
  step for network-tools-mcp exists in this repository, and
  `/etc/network-tools-mcp` is absent on the checked bootc hosts and dev-world
  (service not deployed). Remaining step: copy
  `/root/openbao-seal-backup/firewalld-rest-client/{fwrest-ca.crt,fwrest-client.crt,fwrest-client.key}`
  to `/etc/network-tools-mcp/certs/` on the host running network-tools-mcp,
  use host URLs `https://larry.leo-banjo.ts.net:8443`,
  `https://likes-it-cold.leo-banjo.ts.net:8443`,
  `https://the-freezer.lab.mesh.homelabb.cc:58443` and `https://chuck:58443`
  (or the matching IPs; ensure DNS/`/etc/hosts` resolves them), point
  `firewalld-hosts.yaml` at `/run/secrets/fwrest-{ca.crt,client.crt,client.key}`,
  unmute the three `Volume=` lines in `deploy/quadlet/network-tools-mcp.container`,
  and start it. On a future client-certificate rotation, restart the
  network-tools-mcp container after replacing the files because it builds its
  SSL context at startup.
* **Remaining owner steps:** (1) move `/root/openbao-seal-backup/tls/` (new
  listener CA key and server key; root-only on dev-world) to owner custody and
  keep only the public `ca.crt` in the repo; (2) firewalld stays disabled on
  the-freezer per owner decision, so its firewalld-dbus-rest protected
  endpoints return 503 until that host enables firewalld and reconciles its
  zones; (3) deploy network-tools-mcp with the client files and per-host URLs
  above; (4) merge this follow-up PR (`fix(openbao): rotate listener CA and
  finish firewalld-rest rollout`) and review the additive OpenBao objects;
  (5) optionally fix firewalld-rest v0.1.0's port-range parsing if chuck's
  public zone must be queried.
* `ansible-lint firewalld-rest.yaml openbao.yaml` (production profile) and
  `ansible-playbook firewalld-rest.yaml --syntax-check` pass with 0 failures.

### Rollback

1. Stop delivering host certs: set `openbao_agent_pki_enabled: false` and
   re-run the fleet play (the agent template is removed and the agent
   restarts); optionally remove
   `/var/lib/vault/openbao-agent/{templates/host-cert.ctmpl,rendered/host-bundle.pem,rendered/host.crt,rendered/host.key}`
   and the identity user units/timer.
2. Remove the non-bootc trust anchor on `ping`:
   `rm /etc/pki/ca-trust/source/anchors/openbao-root-ca.pem && update-ca-trust
   extract`.
3. Stop issuing from OpenBao: remove `openbao-agent-pki-*` from the AppRoles
   (reading/writing only the policy list, preserving the others), remove the
   policies, and if a full disable is intended run
   `bao secrets disable pki-host`. The offline root key/cert on the automation
   host and the committed public root cert are independent of the mount.
4. The existing SSH CA, JWT/OIDC/LDAP/RADIUS and KV configuration is not
   touched by the PKI tasks.

### Open follow-ups

* **Listener CA migration** (owner: later, after host certs): the OpenBao
  listener and `caddy-public` still use the manual homelab internal CA
  (`/root/openbao-seal-backup/tls/`, `config/ca.crt`) for
  `openbao.mesh.homelabb.cc`; it was deliberately not switched to this PKI
  root in this increment.
* **alma-bootc embedding**: the in-image agent is live on the four bootc
  hosts (2026-12-25). Remaining upstream image follow-ups: fix the
  `PathExists=` loop in `openbao-container-trust.path` and
  `openbao-cert-install@.path`, remove/raise the boot start limit for
  `openbao-host-identity.service`, and resolve the agent package (2.6.6)
  versus server (2.7.4) version mismatch. The Ansible drop-ins are the
  current workaround.
* **Offline root custody**: move the root key/cert directory into the owner's
  offline password manager/safe as with the seal key; keep only the public
  root certificate in the repo.
* **Intermediate renewal**: the intermediate expires 2029-12-24; the offline
  helper can sign a new CSR for `pki-host` (or future `pki-services` /
  `pki-client` mounts) using the same root at that time.

## Owner decisions

Resolved: TLS ingress at `openbao.mesh.homelabb.cc` (end-to-end, 2026-12-20),
sshd signed certificates, rootless agent on every host, Postgres storage (cut
over 2026-12-21), real seal key provisioned (2026-12-21), subuid range fixed
(2026-12-21), server initialized (2026-12-21), SSH CA live on the fleet
(2026-12-21), chuck WARP reachability and the agent on chuck and ping
(2026-12-21), Caddy certificate storage in `kv/caddy` (2026-12-23), host PKI
with offline root and OpenBao-held intermediate `pki-host` (2026-12-24),
in-image agent enrollment on the four bootc hosts and legacy container agent
retirement (2026-12-25).

Still open:

1. **Key custody** - move the offline copies from the automation host into the
   owner's password manager/safe, then delete them here:
   `/root/openbao-seal-backup/unseal.key` (seal key),
   `/root/openbao-seal-backup/openbao-init.json` (root token + recovery
   keys), `/root/openbao-seal-backup/tls/` (internal CA key and listener
   cert/key). Also decide whether to bind the seal key to TPM PCRs
   (recommended: no PCR binding until Secure Boot and measured boot are in
   place).
2. **LAN ingress reachability** - the listener, Caddy vhost and CA are in
   place, but the UniFi gateway must allow `caddy-public -> the-freezer:8200`
   and `openbao.mesh.homelabb.cc` needs a Technitium A record pointing at
   `caddy-public` (10.8.255.10). Then verify
   `https://openbao.mesh.homelabb.cc` and that plaintext `10.8.10.237:8200`
   is refused. A public listener certificate (instead of the internal CA)
   would need the Cloudflare token on `the-freezer` or a renewal/deploy
   pipeline - an owner choice.
3. **Root token** - confirm the owner keeps it and revokes it after setup, or
   designates another custodian.
4. **External access details** - the team domain, AUD, service token
   `common_name`s and the per-client roles/policies are configured (see
   "Applied configuration"). Still open: which client gets which non-empty
   policy paths, and which header handoff to build (client posts the
   assertion as `jwt`, a Worker bridge, or self-obtained JWT). Nothing is
   exposed publicly until the LAN ingress in item 2 works.
5. **Backups** - give pg19 a dump (borgmatic stanza above), enable
   `openbao_backup_enabled` for Raft only if the backend changes, and include
   the TPM-sealed credential (never the plaintext key) in host backups.
6. **Offline PKI root custody** - keep
   `/root/openbao-seal-backup/pki/root-ca.key` offline with the owner (same
   treatment as the seal key); only the public root certificate is committed.
7. **Listener CA** - migrate the OpenBao listener / `caddy-public` manual
   homelab CA to this PKI root later (owner said after host certs). The
   alma-bootc in-image agent units are now live on the four bootc hosts; see
   the remaining image-side follow-ups above.
