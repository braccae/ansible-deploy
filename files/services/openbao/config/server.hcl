# OpenBao server configuration, rendered by Ansible.
#
# Storage is integrated Raft: the data directory holds the encrypted barrier,
# the Raft log and snapshots. Back it up with
#   bao operator raft snapshot save <file>
# rather than by copying files.
ui           = true
cluster_name = "{{ openbao_cluster_name | default('homelab-openbao') }}"

api_addr     = "{{ openbao_api_addr | default('http://127.0.0.1:8200') }}"
cluster_addr = "{{ openbao_cluster_addr | default('http://127.0.0.1:8201') }}"

storage "raft" {
  path    = "/openbao/data"
  node_id = "{{ openbao_node_id | default(inventory_hostname) }}"
}

listener "tcp" {
  address         = "{{ openbao_listen_address | default('127.0.0.1:8200') }}"
  cluster_address = "{{ openbao_cluster_listen_address | default('127.0.0.1:8201') }}"
  # TLS stays off only while the listener is bound to loopback. Before the
  # listener moves to a non-loopback address, set openbao_tls_disable=false
  # and provide the certificate paths (see README.md in this directory).
  tls_disable = {{ 'true' if (openbao_tls_disable | default(true) | bool) else 'false' }}
{% if not (openbao_tls_disable | default(true) | bool) %}
  tls_cert_file   = "{{ openbao_tls_cert_file }}"
  tls_key_file    = "{{ openbao_tls_key_file }}"
  tls_min_version = "tls13"
{% endif %}
}

# Every request and response is recorded; sensitive values are HMAC'd, not
# stored in the clear. The log directory is a bind mount owned by the
# container user.
audit "file" "default" {
  options {
    file_path = "/openbao/logs/audit.log"
  }
}
