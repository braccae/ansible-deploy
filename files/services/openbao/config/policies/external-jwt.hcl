# Least-privilege policy for {{ openbao_client.name }}, authenticated through
# Cloudflare Access and the JWT auth method (role "{{ openbao_client.name }}").
#
# Access service tokens are machine credentials: this policy starts with the
# token self-service paths only. Every client gets its own policy, so a new
# need is added here (or in a separate policy) without widening another
# client. No policy here may touch sys/, auth/ configuration, or the SSH CA
# private key.
path "auth/token/lookup-self" {
  capabilities = ["read"]
}

path "auth/token/renew-self" {
  capabilities = ["update"]
}

# Per-client paths: uncomment and narrow when {{ openbao_client.name }} needs
# them.
# path "kv/data/ci/{{ openbao_client.name }}" {
#   capabilities = ["read"]
# }
