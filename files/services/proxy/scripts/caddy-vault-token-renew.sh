#!/bin/bash
# Renew the periodic OpenBao token that Caddy uses for Vault certificate
# storage. The token is mounted from the rootful Podman secret inside a
# short-lived container, so it never touches the host filesystem.
set -euo pipefail

proxy_config_dir="{{ proxy_appdata_root | default('/var/home/proxy/appdata') }}/caddy/config"
vault_addr="{{ proxy_openbao_addr | default('https://openbao.homelabb.cc') }}"

exec podman run --rm --network host \
  --secret vault_token,type=mount,target=/var/run/secrets/kubernetes.io/vault_token \
  --volume "${proxy_config_dir}:${proxy_config_dir}:ro,z" \
  --env "VAULT_ADDR=${vault_addr}" \
  --env "VAULT_CACERT=${proxy_config_dir}/openbao-ca.pem" \
  --entrypoint /bin/sh \
  ghcr.io/braccae/caddy:latest -c '
set -eu
token="$(cat /var/run/secrets/kubernetes.io/vault_token)"
curl -fsS --cacert "$VAULT_CACERT" \
  --request POST \
  --header "X-Vault-Token: $token" \
  --output /dev/null \
  "$VAULT_ADDR/v1/auth/token/renew-self"
echo "Caddy OpenBao token renewed"
'
