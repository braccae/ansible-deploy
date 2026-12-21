# Minimal policy for the per-host OpenBao agent.
#
# It may only read the SSH user CA public key that it renders. Add one path
# block per new template, scoped as narrowly as possible.
path "ssh-client-signer/config/ca" {
  capabilities = ["read"]
}
