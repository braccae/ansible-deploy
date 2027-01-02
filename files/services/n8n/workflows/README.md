# n8n Workflows

## `rotate-github-cf-access.json`

Scheduled (every 21 days) and manual workflow that rotates 30-day (`720h`)
Cloudflare Access service tokens stored in GitHub Actions secrets
(`CF_ACCESS_CLIENT_ID`, `CF_ACCESS_CLIENT_SECRET`).

### Prerequisites

1. **OpenBao engines & auth (applied live by Ansible Abby):**
   - `cf-access/` (`baokeygen-cf-access`) configured with `kv/engines/cf-access`.
   - `github/` (`vault-plugin-secrets-github`) configured with `kv/engines/github`.
   - `auth/jwt-authentik/role/n8n-cf-access-rotator` with policy
     `n8n-cf-access-rotator` (`files/services/openbao/config/policies/n8n-cf-access-rotator.hcl.j2`).
2. **Authentik M2M service account:**
   - Create service account `n8n-cf-access-rotator` with an app password (claim `sub: n8n-cf-access-rotator`).
   - Configure an **HTTP Basic Auth** credential on the `Authentik M2M Token`
     node in n8n (username = `n8n-cf-access-rotator`, password = app password).
3. **No external runner packages required:**
   - The `Encrypt Secrets (Pure-JS SealedBox)` Code node implements libsodium
     `crypto_box_seal` using only Node.js built-in `crypto` (X25519 keypair +
     Diffie-Hellman) and pure-JS BLAKE2b-192, HSalsa20, XSalsa20, and Poly1305.
   - `NODE_FUNCTION_ALLOW_BUILTIN=*` is already enabled in both `n8n.container`
     and `n8n-runner.container`.

### Verification

The sealed-box implementation was verified locally against:
- RFC 7693 BLAKE2b-512(`"abc"`) and BLAKE2b-192(`"abc"`, cross-checked against Python `hashlib.blake2b`)
- RFC 7748 X25519 shared-secret vector
- NaCl `crypto_box_beforenm` (`HSalsa20(X25519)`) vector
- NaCl `crypto_secretbox` / `crypto_box` XSalsa20-Poly1305 MAC vector
- Full `crypto_box_seal` / `crypto_box_seal_open` round-trip and tamper detection (13 sizes, 0–1000 bytes)

### Orphan Token Lease Lifecycle

OpenBao revokes dynamic `cf-access/creds/<role>` leases when the parent token
that requested them expires. This workflow therefore:

1. Logs in via `auth/jwt-authentik/login` (short-lived 15m token).
2. Calls `auth/token/create-orphan` (`ttl: "744h"`, `renewable: false`).
3. Requests `cf-access/creds/<role>` using the **orphan** token.
4. Stores `lease_id`, `orphan_accessor`, `cf_token_id`, and `expires_at` in
   `kv/ansible/cf_access_leases/github/<repo>`.
5. Revokes the previous lease (`sys/leases/revoke`) and orphan token accessor
   (`auth/token/revoke-accessor`) after the new GitHub secrets are written.
