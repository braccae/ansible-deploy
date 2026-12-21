# Least-privilege policy for ephemeral clients that authenticate through
# Cloudflare Access (JWT auth method, role "external-ci").
#
# Keep this list empty of broad paths: every client gets only the paths it
# actually uses, and a separate role/policy if its needs differ. No policy
# here may touch sys/, auth/ configuration, or the SSH CA private key.
path "auth/token/lookup-self" {
  capabilities = ["read"]
}

path "auth/token/renew-self" {
  capabilities = ["update"]
}

# Examples - uncomment and narrow per client:
# path "kv/data/ci/github-actions" {
#   capabilities = ["read"]
# }
# path "ssh-client-signer/sign/ci" {
#   capabilities = ["create", "update"]
# }
