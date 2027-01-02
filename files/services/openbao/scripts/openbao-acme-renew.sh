#!/bin/bash
# Renew Let's Encrypt DNS-01 certificate for openbao.homelabb.cc using
# containerized goacme/lego (v5) and reload OpenBao (SIGHUP) if active.
set -euo pipefail

DOMAIN="${OPENBAO_ACME_DOMAIN:-openbao.homelabb.cc}"
EMAIL="${OPENBAO_ACME_EMAIL:-me@andrewscaccetti.com}"
LEGO_DIR="/var/lib/openbao-acme"
TLS_DIR="/var/appdata/openbao/config/tls"
VAULT_USER="${OPENBAO_USER:-vault}"
LEGO_IMAGE="${OPENBAO_ACME_IMAGE:-docker.io/goacme/lego:latest}"

mkdir -p "${LEGO_DIR}" "${TLS_DIR}"
chmod 0700 "${LEGO_DIR}"

CF_TOKEN="$(systemd-creds decrypt --name=cf-dns-token /etc/openbao/cf-dns-token.cred -)"
trap 'unset CF_TOKEN' EXIT

podman run --rm \
  --env "CLOUDFLARE_DNS_API_TOKEN=${CF_TOKEN}" \
  --env "CLOUDFLARE_POLLING_INTERVAL=5" \
  --env "CLOUDFLARE_PROPAGATION_TIMEOUT=180" \
  --volume "${LEGO_DIR}:/.lego:Z" \
  "${LEGO_IMAGE}" \
  run \
  --accept-tos \
  --email "${EMAIL}" \
  --dns cloudflare \
  --dns.resolvers 1.1.1.1:53 \
  --dns.resolvers 8.8.8.8:53 \
  --domains "${DOMAIN}" \
  --key-type EC256 \
  --renew-days 30

SRC_CRT="${LEGO_DIR}/certificates/${DOMAIN}.crt"
SRC_KEY="${LEGO_DIR}/certificates/${DOMAIN}.key"
UPDATED=0

if ! cmp -s "${SRC_CRT}" "${TLS_DIR}/server.crt" 2>/dev/null; then
  install -o "${VAULT_USER}" -g "${VAULT_USER}" -m 0644 "${SRC_CRT}" "${TLS_DIR}/server.crt"
  UPDATED=1
fi
if ! cmp -s "${SRC_KEY}" "${TLS_DIR}/server.key" 2>/dev/null; then
  install -o "${VAULT_USER}" -g "${VAULT_USER}" -m 0600 "${SRC_KEY}" "${TLS_DIR}/server.key"
  UPDATED=1
fi

if [ "${UPDATED}" -eq 1 ] && id "${VAULT_USER}" >/dev/null 2>&1; then
  VAULT_UID="$(id -u "${VAULT_USER}")"
  if runuser -u "${VAULT_USER}" -- env XDG_RUNTIME_DIR="/run/user/${VAULT_UID}" podman container exists openbao 2>/dev/null; then
    runuser -u "${VAULT_USER}" -- env XDG_RUNTIME_DIR="/run/user/${VAULT_UID}" podman kill --signal HUP openbao || true
  fi
fi
