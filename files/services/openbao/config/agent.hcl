# OpenBao agent configuration, rendered by Ansible.
#
# The agent authenticates with AppRole, renews its token and renders
# templates. It never holds unseal keys and cannot administer the server.
pid_file = "/run/openbao-agent/pid"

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
      role_id_file_path                   = "/openbao/config/role-id"
      secret_id_file_path                 = "/openbao/config/secret-id"
      remove_secret_id_file_after_reading = false
    }
  }

  sink "file" {
    config = {
      path = "/run/openbao-agent/token"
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
  source      = "/openbao/config/templates/ssh-user-ca.ctmpl"
  destination = "/openbao/config/rendered/ssh-user-ca.pub"
  perms       = "0644"
  backup      = false
}
