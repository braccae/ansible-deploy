# OpenBao agent configuration, rendered by Ansible.
#
# The agent authenticates with AppRole (default) or dedicated client mTLS
# (openbao_agent_auth_method = "cert"), renews its token and renders templates.
# It never holds unseal keys and cannot administer the server.
#
# Paths are variables so the same template serves both layouts:
#   container  rootless Podman quadlet under the vault user (defaults below
#              are the paths inside that container)
#   inimage    alma-bootc systemd agent (openbao-agent@host.service); paths
#              live under /etc/openbao-agent/host and /var/lib/openbao/host,
#              and the host certificate lands in the image's staging contract.
{% set openbao_agent_config_root = openbao_agent_config_root | default('/openbao/config') %}
{% set openbao_agent_config_templates_dir = openbao_agent_config_templates_dir | default(openbao_agent_config_root ~ '/templates') %}
{% set openbao_agent_config_rendered_dir = openbao_agent_config_rendered_dir | default(openbao_agent_config_root ~ '/rendered') %}
{% set openbao_agent_config_runtime_dir = openbao_agent_config_runtime_dir | default('/run/openbao-agent') %}
{% set openbao_agent_config_role_id_file = openbao_agent_config_role_id_file | default(openbao_agent_config_root ~ '/role-id') %}
{% set openbao_agent_config_secret_id_file = openbao_agent_config_secret_id_file | default(openbao_agent_config_root ~ '/secret-id') %}
{% set openbao_agent_config_pid_file = openbao_agent_config_pid_file | default(openbao_agent_config_runtime_dir ~ '/pid') %}
{% set openbao_agent_config_token_file = openbao_agent_config_token_file | default(openbao_agent_config_runtime_dir ~ '/token') %}
{% if openbao_agent_config_pid_file %}
pid_file = "{{ openbao_agent_config_pid_file }}"
{% endif %}

vault {
  address = "{{ openbao_agent_address }}"
{% if openbao_agent_ca_cert is defined and openbao_agent_ca_cert %}
  ca_cert = "{{ openbao_agent_ca_cert }}"
{% endif %}
{% if openbao_agent_tls_server_name is defined and openbao_agent_tls_server_name %}
  tls_server_name = "{{ openbao_agent_tls_server_name }}"
{% endif %}

  retry {
    num_retries = 12
  }
}

auto_auth {
{% if (openbao_agent_auth_method | default('approle')) == 'cert' %}
  method "cert" {
    mount_path = "auth/{{ openbao_cert_auth_mount | default('cert') }}"
    config = {
      name        = "{{ openbao_agent_cert_auth_role | default(inventory_hostname) }}"
      client_cert = "{{ openbao_agent_config_cert_auth_client_cert_file }}"
      client_key  = "{{ openbao_agent_config_cert_auth_client_key_file }}"
{% if openbao_agent_ca_cert is defined and openbao_agent_ca_cert %}
      ca_cert     = "{{ openbao_agent_ca_cert }}"
{% endif %}
      reload      = true
    }
  }
{% else %}
  method "approle" {
    mount_path = "auth/approle"
    config = {
      role_id_file_path                   = "{{ openbao_agent_config_role_id_file }}"
      secret_id_file_path                 = "{{ openbao_agent_config_secret_id_file }}"
      remove_secret_id_file_after_reading = false
    }
  }
{% endif %}
{% if openbao_agent_config_token_file %}
  sink "file" {
    config = {
      path = "{{ openbao_agent_config_token_file }}"
    }
  }
{% endif %}
}

template_config {
  static_secret_render_interval = "{{ openbao_agent_static_secret_render_interval | default('10m') }}"
  exit_on_retry_failure         = {{ 'true' if (openbao_agent_exit_on_retry_failure | default(true) | bool) else 'false' }}
}

# One template per secret this host consumes. Add a matching path block to
# config/policies/agent-ssh-ca.hcl (or a per-service policy) for each one.
{% if (openbao_agent_auth_method | default('approle')) == 'cert' %}
# Dedicated client-auth-only mTLS certificate auto-renewal. The bundle file
# is pkiCert's cache (0600); the template also writes client.crt and client.key
# (0600) so auto_auth method "cert" with reload = true picks up renewals.
template {
  source      = "{{ openbao_agent_config_templates_dir }}/agent-auth-cert.ctmpl"
  destination = "{{ openbao_agent_config_cert_auth_bundle_file }}"
  perms       = "0600"
  backup      = false
}
{% endif %}
template {
  source      = "{{ openbao_agent_config_templates_dir }}/ssh-user-ca.ctmpl"
  destination = "{{ openbao_agent_config_rendered_dir }}/ssh-user-ca.pub"
  perms       = "0644"
  backup      = false
}
{% if (openbao_agent_layout | default('container')) == 'inimage' %}
# The in-image certificate installer owns the host trust anchor: render the
# public root CA from KV into the staging directory it validates and installs.
template {
  source      = "{{ openbao_agent_config_templates_dir }}/root-ca.ctmpl"
  destination = "{{ openbao_agent_inimage_staging_dir }}/root-ca.pem"
  perms       = "0644"
  backup      = false
}
{% endif %}
{% if openbao_agent_pki_enabled | default(false) | bool %}
{% if (openbao_agent_layout | default('container')) == 'inimage' %}
# In-image layout: stage the leaf cert/key/chain for openbao-cert-install@host.
# The bundle file is pkiCert's cache (0600, leaf + CA + key).
template {
  source      = "{{ openbao_agent_config_templates_dir }}/host-cert-staging.ctmpl"
  destination = "{{ openbao_agent_inimage_staging_dir }}/bundle.pem"
  perms       = "0600"
  backup      = false
}
{% else %}
# Per-host PKI leaf certificate and key. One pkiCert call issues one cert/key
# pair; the bundle file is pkiCert's cache (0600), and the template also writes
# the separate host.crt (0644) and host.key (0600) files.
template {
  source      = "{{ openbao_agent_config_templates_dir }}/host-cert.ctmpl"
  destination = "{{ openbao_agent_config_rendered_dir }}/{{ openbao_agent_bundle_file | default('host-bundle.pem') }}"
  perms       = "0600"
  backup      = false
}
{% endif %}
{% endif %}
{% for openbao_agent_extra_template in openbao_agent_extra_templates | default([]) %}
{% set openbao_agent_extra_template_source = openbao_agent_extra_template.source | basename %}
{% set openbao_agent_extra_template_destination = openbao_agent_extra_template.destination if openbao_agent_extra_template.destination.startswith('/') else (openbao_agent_config_rendered_dir ~ '/' ~ openbao_agent_extra_template.destination) %}
template {
  source      = "{{ openbao_agent_config_templates_dir }}/{{ openbao_agent_extra_template_source }}"
  destination = "{{ openbao_agent_extra_template_destination }}"
  perms       = "{{ openbao_agent_extra_template.perms | default('0600') }}"
  backup      = false
}
{% endfor %}
