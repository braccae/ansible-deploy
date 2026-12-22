# Least-privilege policy for the Authentik service account
# "{{ openbao_machine.name }}", used by the jwt-authentik auth method
# (role "{{ openbao_machine.name }}").
#
# Service accounts authenticate to Authentik with their username + app
# password (client_credentials grant) and exchange the signed JWT for an
# OpenBao token. Each machine client gets its own policy; per-client paths
# come from the openbao_authentik_m2m_clients entry in openbao.yaml.
path "auth/token/lookup-self" {
  capabilities = ["read"]
}

path "auth/token/renew-self" {
  capabilities = ["update"]
}
{% for openbao_path in openbao_machine.paths | default([]) %}
path "{{ openbao_path.path }}" {
  capabilities = {{ openbao_path.capabilities | to_json }}
}
{% endfor %}
