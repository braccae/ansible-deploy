# Minimal token self-service policy for per-host OpenBao agents.
#
# Agent AppRoles set token_no_default_policy=true so they never receive the
# broad built-in default policy (cubbyhole, wrapping, identity, etc.). This
# policy grants only the token self-lookup and self-renewal paths required
# by OpenBao Agent's auto_auth lifecycle.
path "auth/token/lookup-self" {
  capabilities = ["read"]
}

path "auth/token/renew-self" {
  capabilities = ["update"]
}
