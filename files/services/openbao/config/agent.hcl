# OpenBao agent configuration, rendered by Ansible.
#
# The agent authenticates with AppRole, renews its token and renders
# templates. It never holds unseal keys and cannot administer the server.
#
# Container paths are variables so a future in-image systemd agent can keep
# the same template with different paths; defaults match the rootless
# container quadlet layout.
{% set openbao_agent_container_config_root = openbao_agent_container_config_root | default('/openbao/config') %}
{% set openbao_agent_container_templates_dir = openbao_agent_container_templates_dir | default(openbao_agent_container_config_root ~ '/templates') %}
{% set openbao_agent_container_rendered_dir = openbao_agent_container_rendered_dir | default(openbao_agent_container_config_root ~ '/rendered') %}
{% set openbao_agent_container_runtime_dir = openbao_agent_container_runtime_dir | default('/run/openbao-agent') %}
pid_file = "{{ openbao_agent_container_runtime_dir }}/pid"

vault {
  address = "{{ openbao_agent_address }}"
{% if openbao_agent_ca_cert is defined and openbao_agent_ca_cert %}
  ca_cert = "{{ openbao_agent_ca_cert }}"
{% endif %}

  retry {
    num_retries = 12
  }
}

auto_auth {
  method "approle" {
    mount_path = "auth/approle"
    config = {
      role_id_file_path                   = "{{ openbao_agent_container_config_root }}/role-id"
      secret_id_file_path                 = "{{ openbao_agent_container_config_root }}/secret-id"
      remove_secret_id_file_after_reading = false
    }
  }

  sink "file" {
    config = {
      path = "{{ openbao_agent_container_runtime_dir }}/token"
    }
  }
}

template_config {
  static_secret_render_interval = "10m"
  exit_on_retry_failure         = true
}

# One template per secret this host consumes. Add a matching path block to
# config/policies/agent-ssh-ca.hcl (or a per-service policy) for each one.
template {
  source      = "{{ openbao_agent_container_templates_dir }}/ssh-user-ca.ctmpl"
  destination = "{{ openbao_agent_container_rendered_dir }}/ssh-user-ca.pub"
  perms       = "0644"
  backup      = false
}
{% if openbao_agent_pki_enabled | default(false) | bool %}
# Per-host PKI leaf certificate and key. One pkiCert call issues one cert/key
# pair; the bundle file is pkiCert's cache (0600), and the template also writes
# the separate host.crt (0644) and host.key (0600) files.
template {
  source      = "{{ openbao_agent_container_templates_dir }}/host-cert.ctmpl"
  destination = "{{ openbao_agent_container_rendered_dir }}/{{ openbao_agent_bundle_file | default('host-bundle.pem') }}"
  perms       = "0600"
  backup      = false
}
{% endif %}
{% for openbao_agent_extra_template in openbao_agent_extra_templates | default([]) %}
template {
  source      = "{{ openbao_agent_container_templates_dir }}/{{ openbao_agent_extra_template.source }}"
  destination = "{{ openbao_agent_container_rendered_dir }}/{{ openbao_agent_extra_template.destination }}"
  perms       = "{{ openbao_agent_extra_template.perms | default('0600') }}"
  backup      = false
}
{% endfor %}
