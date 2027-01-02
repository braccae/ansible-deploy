# OpenBao server configuration, rendered by Ansible.
#
# Storage is either integrated Raft (default) or PostgreSQL.
#   Raft:       the data directory holds the encrypted barrier, the Raft log
#               and snapshots. Back it up with
#                 bao operator raft snapshot save <file>
#               rather than by copying files.
#   PostgreSQL: all state lives in the database. Back it up with pg_dump (or
#               pg_basebackup/WAL archiving). See README.md.
ui           = true
cluster_name = "{{ openbao_cluster_name | default('homelab-openbao') }}"
{% if openbao_plugins | default([]) | length > 0 %}
# External plugins (OpenBao 2.7 does not ship LDAP or RADIUS built in).
# They are pulled from pinned OCI artifacts into the writable plugin volume.
plugin_directory      = "{{ openbao_plugin_directory | default('/openbao-plugins') }}"
plugin_auto_download = {{ 'true' if (openbao_plugin_auto_download | default(true) | bool) else 'false' }}
plugin_auto_register = {{ 'true' if (openbao_plugin_auto_register | default(true) | bool) else 'false' }}
{% for openbao_plugin in openbao_plugins %}
plugin "{{ openbao_plugin.type }}" "{{ openbao_plugin.name }}" {
{% if openbao_plugin.image is defined %}
  image = "{{ openbao_plugin.image }}"
{% endif %}
{% if openbao_plugin.command is defined %}
  command = "{{ openbao_plugin.command }}"
{% endif %}
{% if openbao_plugin.version is defined %}
  version = "{{ openbao_plugin.version }}"
{% endif %}
{% if openbao_plugin.sha256sum is defined %}
  sha256sum = "{{ openbao_plugin.sha256sum }}"
{% endif %}
{% if openbao_plugin.args is defined %}
  args = {{ openbao_plugin.args | to_json }}
{% endif %}
}
{% endfor %}
{% endif %}

api_addr     = "{{ openbao_api_addr | default((('https' if not (openbao_tls_disable | default(true) | bool) else 'http')) ~ '://' ~ (openbao_listen_address | default('127.0.0.1:8200'))) }}"
cluster_addr = "{{ openbao_cluster_addr | default((('https' if not (openbao_tls_disable | default(true) | bool) else 'http')) ~ '://' ~ (openbao_cluster_listen_address | default('127.0.0.1:8201'))) }}"

{% if (openbao_storage_backend | default('raft')) == 'postgresql' %}
# PostgreSQL storage (OpenBao 2.7 is production-ready on it and supports HA
# since 2.7.0). The connection URL - including the password - is NOT in this
# file: it is passed in the environment as BAO_PG_CONNECTION_URL from a Podman
# secret. The database, role and tables are documented in README.md and
# config/postgres-init.sql.
storage "postgresql" {
  ha_enabled           = {{ 'true' if (openbao_pg_ha_enabled | default(false) | bool) else 'false' }}
  max_parallel         = {{ openbao_pg_max_parallel | default(128) }}
  max_idle_connections = {{ openbao_pg_max_idle_connections | default(16) }}
  # Uncomment when the role may not CREATE tables and they were created with
  # postgres-init.sql by hand:
  # skip_create_table = true
}
{% else %}
storage "raft" {
  path    = "/openbao/data"
  node_id = "{{ openbao_node_id | default(inventory_hostname) }}"
}
{% endif %}

{% if openbao_seal_enabled | default(false) | bool %}
# Auto-unseal with a 32-byte static key. The key file is a Podman secret
# created at service start from the TPM-sealed credential on the host; it is
# never stored in this repo or on disk in plaintext. See README.md.
seal "static" {
  current_key_id = "{{ openbao_seal_key_id | default('tpm-1') }}"
  current_key    = "file://{{ openbao_seal_key_path | default('/run/secrets/openbao_unseal') }}"
}
{% endif %}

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
  # Keep client certificates optional so auth/cert mTLS works on :443 and :8200
  # without rejecting browsers, OIDC, AppRole, or JWT clients.
  tls_disable_client_certs           = false
  tls_require_and_verify_client_cert = {{ 'true' if (openbao_tls_require_and_verify_client_cert | default(false) | bool) else 'false' }}
{% if openbao_tls_client_ca_file | default('') | length > 0 %}
  tls_client_ca_file = "{{ openbao_tls_client_ca_file }}"
{% endif %}
{% endif %}
}
{% for extra_addr in openbao_extra_listen_addresses | default([]) %}

listener "tcp" {
  address         = "{{ extra_addr }}"
  cluster_address = "127.0.0.1:{{ 8201 + loop.index }}"
  tls_disable     = {{ 'true' if (openbao_tls_disable | default(true) | bool) else 'false' }}
{% if not (openbao_tls_disable | default(true) | bool) %}
  tls_cert_file   = "{{ openbao_tls_cert_file }}"
  tls_key_file    = "{{ openbao_tls_key_file }}"
  tls_min_version = "tls13"
  tls_disable_client_certs           = false
  tls_require_and_verify_client_cert = {{ 'true' if (openbao_tls_require_and_verify_client_cert | default(false) | bool) else 'false' }}
{% if openbao_tls_client_ca_file | default('') | length > 0 %}
  tls_client_ca_file = "{{ openbao_tls_client_ca_file }}"
{% endif %}
{% endif %}
}
{% endfor %}

# Every request and response is recorded; sensitive values are HMAC'd, not
# stored in the clear. The log directory is a bind mount owned by the
# container user.
audit "file" "default" {
  options {
    file_path = "/openbao/logs/audit.log"
  }
}
