# OpenBao rollout plan

OpenBao (the open-source Vault fork, <https://openbao.org>) becomes the
homelab's secrets manager: one server on `the-freezer`, one agent per host, and
the SSH secrets engine for SSH access.

This document is the plan plus the record of the rollout. Decisions that need
the owner are listed at the end; nothing in this directory makes a
secret-bearing decision on its own.

## What exists today (checked 2026-12-20)

Read-only checks against the live hosts and the repo:

* OpenBao 2.7.4 runs on `the-freezer` as the dedicated rootless user `vault`
  (Quadlet under `/var/lib/vault/.config/containers/systemd`). It is
  **uninitialized and sealed**, uses integrated Raft storage and listens on
  `127.0.0.1:8200` only.
* `the-freezer` has a TPM 2.0 (`tpm_crb`): `/dev/tpm0` is `tss:root 0660` and
  `/dev/tpmrm0` (the resource manager) is `root:tss 0660`. The host runs
  systemd 257, whose `systemd-creds` can encrypt to the TPM
  (`systemd-analyze has-tpm2` reports `yes`). Secure Boot is disabled.
* `sshd` on the hosts in scope is public-key only (`ping` also allows
  passwords), with no `TrustedUserCAKeys` and no Vault/OpenBao integration.
* `the-freezer` also runs the central Postgres (`pgvector/pgvector:pg17`) and
  the rootful proxy as Podman quadlets. It is the only host with central
  services.
* `files/services/vault/` (the legacy HashiCorp Vault service) has been
  removed; see "Legacy Vault service" below.

## Architecture

```
                 mesh.homelabb.cc (public CA cert)
 users/browsers ───────────────► caddy-public (ping, 10.8.255.10)
                                      │  reverse_proxy (see TLS below)
                                      ▼
                                 OpenBao server (the-freezer, 10.8.10.237:8200)
                                      ▲
                                      │  AppRole + template rendering
                       OpenBao agent on each host (systemd quadlet)
```

### Storage backend

**Recommendation: integrated Raft storage (`storage "raft"`).**

* One node today in `/var/appdata/openbao/data`; Raft supports HA later by
  adding nodes, and is the OpenBao-recommended production backend.
* It has no dependency on Postgres, so this work does not touch the central
  Postgres VM and does not wait for the per-server Postgres rollout.
* Back it up with `bao operator raft snapshot save`, not by copying files, and
  store the snapshot in Borg (a borgmatic pre-hook can produce it).

If the owner prefers a database backend, it must be the-freezer's own new
Postgres under the per-server policy - never the central VM. The Postgres
storage backend is supported but adds a dependency and does not give Raft's
simple HA/backup story.

### TLS and caddy-public ingress

Rules: OpenBao must never serve plaintext off loopback, and tokens/secrets
must not cross the LAN in the clear.

* `caddy-public` already terminates public TLS for `*.mesh.homelabb.cc`
  (Cloudflare DNS-01). Add `openbao.mesh.homelabb.cc` to
  `files/services/proxy/config/caddy-public/caddyfile.d/50-mesh.caddyfile`.
* The hop from `caddy-public` to `the-freezer` should also be TLS. Recommended
  end state: OpenBao's listener serves TLS with a certificate for
  `openbao.mesh.homelabb.cc` (Let's Encrypt via the existing Cloudflare token,
  renewed by a timer), and Caddy verifies it as `reverse_proxy
  https://10.8.10.237:8200`. DNS can stay pointed at `caddy-public`.
* Interim option, only with the owner's agreement: Caddy terminates TLS and
  proxies plain HTTP to OpenBao on the trusted LAN. This is simpler but sends
  tokens in the clear across the homelab network.
* **Today**: the listener is bound to `127.0.0.1:8200` with TLS off (loopback
  only) and no Caddy block is added, because an uninitialized OpenBao must not
  be reachable - whoever reaches the init screen first would own the root
  token. Ingress is wired only after initialization.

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

A restart of `openbao.service` repeats steps 4; a reboot repeats all of them.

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

The owner's key is never a variable value and never enters the repo:

```sh
# on the host, root-only
openssl rand -out /root/openbao-unseal.key 32
```

```sh
ansible-playbook openbao.yaml --limit the-freezer \
  -e openbao_seal_enabled=true \
  -e openbao_seal_provision_key_file=/root/openbao-unseal.key
```

`systemd-creds encrypt --with-key=host+tpm2` writes
`/etc/openbao/unseal.cred`; delete that file (or set a new key file) to
re-provision. For rotation, the static seal accepts `previous_key_id` plus
`previous_key`, which the owner must add to `server.hcl` while re-keying.
Move the plaintext key into the owner's password manager/safe and delete it
from the host.

## Dedicated `vault` user

The OpenBao server runs as `vault` (named after the original project), a
regular user with:

* subordinate UID/GID range `2300000:65536` in `/etc/subuid` and
  `/etc/subgid` (required by rootless Podman),
* lingering enabled, so `user@<uid>.service` and the Quadlet start at boot,
* home `/var/lib/vault`, which holds the user's Quadlet and rootless
  container storage.

`/var/appdata/openbao/{config,data,logs}` are owned by `vault`; the container
runs as root inside the rootless namespace (mapped to `vault` on the host), so
Raft data and audit logs are written as `vault`.

The TPM unseal helper is the one root unit. It must run as root because
`/var/lib/systemd/credential.secret` is root-only; it hands only the 32-byte
key to `vault`.

**Migration**: the previous rootful server was verified uninitialized
(`initialized=false`, `sealed=true`, `storage_type=raft`) before anything was
removed. Only then were its unit, container and disposable Raft data
discarded. An initialized server makes the play fail instead.

## SSH auth method

**Recommendation: SSH secrets engine in signed-certificate mode
(`ssh-client-signer`), not OTP.**

* OpenBao holds the CA key; users sign their own public key for a short TTL
  (`bao write ssh-client-signer/sign/homelab-user public_key=...`) and load
  the certificate into `ssh-agent`. Script:
  `files/services/openbao/scripts/bao-ssh-sign.sh`.
* Hosts verify the certificate with `TrustedUserCAKeys` in `sshd`. **That sshd
  change is deliberately not made in this increment** - it is a host auth
  change and needs the owner's approval. Keep `authorized_keys` working until
  certificate login is proven on every host, to avoid lockout.
* The OTP mode (`vault-ssh-helper` on every host, `AuthenticationMethods` in
  sshd) is more invasive and needs a helper installed on each host; it is the
  fallback only if the owner prefers it.

## Per-host agent

**Recommendation: OpenBao Agent as a systemd quadlet, one per host.**

* It authenticates with AppRole (`role-id` in `/etc/openbao-agent`, secret-id
  delivered by Ansible and stored root-only), keeps the token renewed, and
  renders templates (initially the SSH user CA public key; later service env
  files).
* It holds no unseal keys and cannot initialize the server.
* The scaffold runs it as a rootful system service because it must read
  root-only credentials and may write files consumed by root services. If the
  owner wants app-level secrets under service users, add a second, rootless
  agent per service user later.
* AppRole roles and secret-ids do not exist until the server is initialized
  and unsealed, so the agent play is gated off by default
  (`openbao_agent_enabled: false`).

## Hosts in scope

| Host | Role | Notes |
| --- | --- | --- |
| the-freezer | OpenBao server + agent | bootc, `hci`, runs central services |
| likes-it-cold | agent | bootc |
| chuck | agent | bootc, aarch64 (OCI) |
| larry | agent | bootc |
| the-red-raktuber | agent later | not reachable over SSH today |
| ping | optional agent | non-bootc, runs DNS/UniFi |
| caddy-public | ingress only | public TLS for `openbao.mesh.homelabb.cc` |
| central-db / Postgres VM | **out of scope** | must not be touched |

## Legacy Vault service

`files/services/vault/` was the original HashiCorp Vault service aimed at the
central Postgres VM. It was inspected before removal:

* `quadlets/vault.container` was corrupted: it contained an MCP error
  response (`Content-Length: 75` plus a JSON-RPC parse error), not a Quadlet.
* `config/config.hcl` used the Postgres storage backend with a placeholder
  database password.
* `config/vault_kv_store.sql` and `config/vault_ha_locks.sql` are the Postgres
  schema for Vault's database backend. They are not used by the Raft-based
  OpenBao server; the Postgres backend is explicitly out of scope here.
* No playbook or task included the folder.

Nothing in it is useful for this OpenBao deployment, so the whole folder was
removed. Git history keeps it (`git show 2533376:files/services/vault/...`).

## What this increment contains

* `quadlets/openbao.container` - rootless server Quadlet for `the-freezer`
  (`vault` user, `Network=host`, pinned image, no auto-update, static seal via
  a Podman secret).
* `config/server.hcl` - Raft storage, loopback listener, file audit device,
  optional `seal "static"` block.
* `tasks/install-user.yaml` - the `vault` user, subordinate IDs and linger.
* `tasks/install-server.yaml` - idempotent install/start and the guarded
  migration from the old rootful service; it never initializes or unseals.
* `tasks/install-tpm-unseal.yaml`, `systemd/openbao-unseal.service`,
  `scripts/openbao-tpm-unseal.sh`, `scripts/openbao-podman-secret.sh` - the
  TPM-backed key path.
* `quadlets/openbao-agent.container`, `config/agent.hcl`,
  `config/templates/ssh-user-ca.ctmpl`, `tasks/install-agent.yaml` - per-host
  agent scaffold, gated off.
* `tasks/configure-ssh.yaml`, `config/ssh-role-homelab-user.json`,
  `config/policies/agent-ssh-ca.hcl` - post-initialization SSH engine setup,
  gated off.
* `scripts/bao-ssh-sign.sh` - client helper that signs a key and loads it into
  `ssh-agent`.
* `openbao.yaml` - the playbook tying the above together.

Live state after this increment: the server runs rootless as `vault` on
`the-freezer`, **uninitialized and sealed**, listening on loopback only. The
TPM static seal was exercised with a provisional key (an initialized
throwaway instance auto-unsealed across a restart); the owner must provision
the real seal key before initialization. No root token exists and no sshd
change was made.

## Owner decisions

1. **Seal key custody** - provide/confirm the 32-byte static seal key, keep an
   offline copy, and decide whether to bind it to TPM PCRs (recommended: no
   PCR binding until Secure Boot and measured boot are in place).
2. **Storage backend** - Raft on `the-freezer` (recommended) or the-freezer's
   future local Postgres. The central Postgres VM is not an option.
3. **TLS/ingress** - approve `openbao.mesh.homelabb.cc` on caddy-public and
   choose end-to-end TLS to OpenBao (recommended) vs Caddy-terminated TLS with
   a plaintext LAN hop.
4. **Root token** - confirm the owner keeps it and revokes it after setup, or
   designates another custodian.
5. **SSH CA in sshd** - approve adding `TrustedUserCAKeys` (signed certs,
   recommended) or choose OTP mode. This is the blocker for actually using
   certificate login.
6. **Agent scope** - confirm the host list and the rootful agent; decide
   whether to add rootless per-user agents.
7. **Backups** - approve Raft snapshots through Borg/borgmatic, and include
   the TPM-sealed credential (never the plaintext key) in host backups.
