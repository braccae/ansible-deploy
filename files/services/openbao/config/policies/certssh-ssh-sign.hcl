# Minimal policy for workstation certssh AppRole authentication.
#
# Grants only SSH user certificate signing for the homelab-user role,
# reading the SSH user CA public key, and self-service token lifecycle
# operations required by certssh. Pair with token_no_default_policy=true
# so the AppRole never receives broad built-in default capabilities.
path "ssh-client-signer/sign/homelab-user" {
  capabilities = ["update"]
}

path "ssh-client-signer/config/ca" {
  capabilities = ["read"]
}

path "auth/token/lookup-self" {
  capabilities = ["read"]
}

path "auth/token/renew-self" {
  capabilities = ["update"]
}

path "auth/token/revoke-self" {
  capabilities = ["update"]
}
