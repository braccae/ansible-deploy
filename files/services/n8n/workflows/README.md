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
   - Create service account `n8n-cf-access-rotator` with an app password.
   - Configure an **HTTP Basic Auth** credential on the `Authentik M2M Token`
     node in n8n (username = `n8n-cf-access-rotator`, password = app password).
3. **PyNaCl in `ghcr.io/braccae/n8n-runner`:**
   - GitHub Actions secrets require libsodium sealed-box encryption
     (X25519 + XSalsa20-Poly1305 + BLAKE2b nonce).
   - Verified `braccae/n8n-runner`'s `Containerfile` currently installs neither
     `pynacl` nor `libsodium-wrappers`/`tweetnacl`.
   - Add `pynacl` to the Python runner install line in `braccae/n8n-runner/Containerfile`:
     ```dockerfile
     RUN cd /opt/runners/task-runner-python && uv pip install numpy pandas polars beautifulsoup4 lxml pydantic selectolax python-dateutil pynacl
     ```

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
