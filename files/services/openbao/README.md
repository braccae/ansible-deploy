# OpenBao rollout plan

OpenBao (the open-source Vault fork, <https://openbao.org>) becomes the
homelab's secrets manager: one server on `the-freezer`, one agent per host, and
the SSH secrets engine for SSH access.

This document is the plan plus the record of the first increment. Decisions
that need the owner are listed at the end; nothing in this directory makes a
secret-bearing decision on its own.

## What exists today (checked 2026-12-20)

Read-only checks against the live hosts and the repo:

* No OpenBao or Vault package, binary, container image or listener exists on
  `the-freezer`, `likes-it-cold`, `chuck`, `larry` or `ping` (no `bao`/`vault`
  command, nothing on 8200/8201, no matching podman image).
* `sshd` on those hosts is public-key only (`ping` also allows passwords), with
  no `TrustedUserCAKeys` and no Vault/OpenBao integration.
* `the-freezer` runs the central Postgres (`pgvector/pgvector:pg17`) and the
  rootful proxy as Podman quadlets. It is the only host with central services.
* No host in scope has a *local* Postgres yet; the per-server Postgres policy
  has not landed. `central-db` is untouched by this work.
* `files/services/vault/` in this repo is legacy HashiCorp Vault aimed at the
  central Postgres VM. It is not included by any playbook, its
  `quadlets/vault.container` is corrupted (it contains an MCP error response
  instead of a quadlet), and its `config.hcl` embeds a placeholder DB password.
  It must not be reused for OpenBao; retiring it is a separate cleanup.
* `the-red-raktuber` did not answer SSH; `caddy-public` is not reachable over
  SSH from this machine (key not authorized). Neither blocks this increment.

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
* **This increment**: the listener is bound to `127.0.0.1:8200` with TLS off
  (loopback only) and no Caddy block is added, because an uninitialized
  OpenBao must not be reachable - whoever reaches the init screen first would
  own the root token. Ingress is wired only after initialization.

### Unseal keys and root token custody

**Recommendation: Shamir, 5 shares, threshold 3, manual unseal, no auto-unseal
for now.**

* `bao operator init` prints 5 unseal keys and the root token exactly once.
  The owner stores the shares offline (password manager plus a paper copy in
  the safe), not in this repo, not on any host and not in chat.
* Revoke the initial root token once policies, AppRoles and the SSH engine are
  configured; generate a new short-lived root token on demand
  (`bao token create -policy=root -ttl=1h`).
* Every restart seals OpenBao. A restart is a deliberate, announced action.
* Later, if the owner wants automatic unseal, OpenBao's `seal "static"` with a
  key in `systemd-creds` (encrypted by the host key) is the least-bad option.
  It reduces the security boundary to "root on the-freezer", so it is an
  explicit owner decision, not a default.

### SSH auth method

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

### Per-host agent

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

### Hosts in scope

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

## What this increment contains

* `quadlets/openbao.container` - server quadlet for `the-freezer` (rootful,
  `Network=host`, pinned image, no auto-update).
* `config/server.hcl` - Raft storage, loopback listener, file audit device.
  TLS fields exist but are off while the listener is on loopback.
* `tasks/install-server.yaml` - idempotent install/start; never initializes or
  unseals.
* `quadlets/openbao-agent.container`, `config/agent.hcl`,
  `config/templates/ssh-user-ca.ctmpl`, `tasks/install-agent.yaml` - per-host
  agent scaffold, gated off.
* `tasks/configure-ssh.yaml`, `config/ssh-role-homelab-user.json`,
  `config/policies/agent-ssh-ca.hcl` - post-initialization SSH engine setup,
  gated off.
* `scripts/bao-ssh-sign.sh` - client helper that signs a key and loads it into
  `ssh-agent`.
* `openbao.yaml` - the playbook tying the above together.

Live state after this increment: the server container runs on `the-freezer`,
**uninitialized and sealed**, listening on loopback only. No secrets, no
unseal keys, no root token, no sshd changes.

## Owner decisions

1. **Storage backend** - Raft on `the-freezer` (recommended) or the-freezer's
   future local Postgres. The central Postgres VM is not an option.
2. **TLS/ingress** - approve `openbao.mesh.homelabb.cc` on caddy-public and
   choose end-to-end TLS to OpenBao (recommended) vs Caddy-terminated TLS with
   a plaintext LAN hop.
3. **Unseal custody** - who holds the 5 Shamir shares (recommended: owner, 3 of
   5), and whether auto-unseal via `systemd-creds` is acceptable later.
4. **Root token** - confirm the owner keeps it and revokes it after setup, or
   designates another custodian.
5. **SSH CA in sshd** - approve adding `TrustedUserCAKeys` (signed certs,
   recommended) or choose OTP mode. This is the blocker for actually using
   certificate login.
6. **Agent scope** - confirm the host list and the rootful agent; decide
   whether to add rootless per-user agents.
7. **Backups** - approve Raft snapshots through Borg/borgmatic.
8. **Legacy Vault** - approve deleting/retiring `files/services/vault/`.
