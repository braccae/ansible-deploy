# Least-privilege policy for Caddy's Vault storage module
# (gerolf-vent/caddy-vault-storage v1.2.4), which keeps certificate storage
# under kv/caddy.
#
# These are the exact capabilities the module's startup check requires (see
# its README). The built-in default policy attached to every OpenBao token
# supplies the token self-service paths the module also calls
# (sys/capabilities-self, auth/token/lookup-self and auth/token/renew-self).
# No access is granted to the existing secret/ mount or to any other path.
path "kv/metadata/caddy/*" {
  capabilities = ["create", "read", "update", "delete", "list"]
}

path "kv/data/caddy/*" {
  capabilities = ["create", "read", "update"]
}

path "kv/delete/caddy/*" {
  capabilities = ["create", "update"]
}
