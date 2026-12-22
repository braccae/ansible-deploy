# Policy for the Authentik group "{{ openbao_group.name }}", used by the
# OIDC auth method (role "{{ openbao_group.name }}") for human logins.
#
# Humans bind the username claim (preferred_username), never the email: email
# addresses change, usernames are deliberately locked down. Authorization is
# by Authentik group, so a username change only affects display.
#
# The token starts with self-service only; per-group paths come from the
# openbao_authentik_groups entry in openbao.yaml.
path "auth/token/lookup-self" {
  capabilities = ["read"]
}

path "auth/token/renew-self" {
  capabilities = ["update"]
}
{% for openbao_path in openbao_group.paths | default([]) %}
path "{{ openbao_path.path }}" {
  capabilities = {{ openbao_path.capabilities | to_json }}
}
{% endfor %}
