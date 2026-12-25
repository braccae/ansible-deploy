#!/usr/bin/env bash
# Offline root CA helper for the OpenBao PKI hierarchy.
#
# This script is the ONLY place that touches the offline root CA private key.
# It runs on the automation host (usually as root through Ansible's
# delegate_to: localhost / become), keeps the key in a root-only directory and
# never prints the key or writes it into the repo. Only the public root
# certificate is published (server config, KV, repo).
#
# Usage:
#   openbao-offline-ca.sh [--root-dir DIR] ensure-root
#   openbao-offline-ca.sh [--root-dir DIR] show-root-cert
#   openbao-offline-ca.sh [--root-dir DIR] sign-intermediate <csr-file|-> [<out-cert-file|->]
#
# For sign-intermediate, "-" as the CSR reads the PEM CSR from stdin; "-" (or an
# omitted output) writes the signed PEM certificate to stdout. The same
# command can sign future intermediate CSRs (services, client/mTLS) because it
# does not assume anything beyond a PEM CSR.
#
# Environment:
#   OPENBAO_PKI_ROOT_DIR              default /root/openbao-seal-backup/pki
#   OPENBAO_PKI_ROOT_CN               default homelab-openbao-root-ca
#   OPENBAO_PKI_ROOT_ORG              default homelab
#   OPENBAO_PKI_ROOT_DAYS             default 3650 (about 10 years)
#   OPENBAO_PKI_INTERMEDIATE_DAYS     default 1095 (about 3 years)
#   OPENBAO_PKI_INTERMEDIATE_PATHLEN  default 0 (intermediate may only sign leaves)
set -euo pipefail

root_dir="${OPENBAO_PKI_ROOT_DIR:-/root/openbao-seal-backup/pki}"
if [[ "${1:-}" == "--root-dir" ]]; then
  root_dir="${2:?--root-dir needs a value}"
  shift 2
fi
root_cn="${OPENBAO_PKI_ROOT_CN:-homelab-openbao-root-ca}"
root_org="${OPENBAO_PKI_ROOT_ORG:-homelab}"
root_days="${OPENBAO_PKI_ROOT_DAYS:-3650}"
intermediate_days="${OPENBAO_PKI_INTERMEDIATE_DAYS:-1095}"
intermediate_pathlen="${OPENBAO_PKI_INTERMEDIATE_PATHLEN:-0}"

root_key="${root_dir}/root-ca.key"
root_cert="${root_dir}/root-ca.crt"
root_serial="${root_dir}/root-ca.srl"

ensure_root() {
  if [[ -s "$root_key" && -s "$root_cert" ]]; then
    return 0
  fi
  if [[ -e "$root_key" || -e "$root_cert" ]]; then
    echo "openbao-offline-ca: refusing to continue: only one of $root_key and $root_cert exists" >&2
    exit 1
  fi
  install -d -m 0700 -o root -g root "$root_dir"
  echo "openbao-offline-ca: generating offline root CA key and certificate in $root_dir" >&2
  (
    umask 077
    openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-384 -out "$root_key"
  )
  chmod 0400 "$root_key"
  openssl req -x509 -new -key "$root_key" -sha384 -days "$root_days" \
    -subj "/O=${root_org}/CN=${root_cn}" \
    -addext "basicConstraints=critical,CA:TRUE,pathlen:1" \
    -addext "keyUsage=critical,keyCertSign,cRLSign" \
    -addext "subjectKeyIdentifier=hash" \
    -out "$root_cert"
  chmod 0444 "$root_cert"
  chown root:root "$root_dir" "$root_key" "$root_cert"
}

show_root_cert() {
  if [[ ! -s "$root_cert" ]]; then
    echo "openbao-offline-ca: root CA certificate $root_cert does not exist" >&2
    exit 1
  fi
  cat "$root_cert"
}

sign_intermediate() {
  local csr_in="${1:?-missing CSR file}"
  local cert_out="${2:--}"
  ensure_root

  local tmpdir
  tmpdir="$(mktemp -d "${root_dir}/.sign-intermediate.XXXXXX")"
  trap 'rm -rf "$tmpdir"' RETURN
  local csr_file="$tmpdir/intermediate.csr"
  local out_file="$cert_out"
  local stdout_out=false

  if [[ "$csr_in" == "-" ]]; then
    cat > "$csr_file"
  else
    cp "$csr_in" "$csr_file"
  fi
  if [[ ! -s "$csr_file" ]]; then
    echo "openbao-offline-ca: empty CSR" >&2
    exit 1
  fi
  openssl req -in "$csr_file" -noout -verify >/dev/null

  if [[ "$cert_out" == "-" ]]; then
    stdout_out=true
    out_file="$tmpdir/intermediate.crt"
  fi

  cat > "$tmpdir/extensions.cnf" <<EOF
basicConstraints = critical,CA:TRUE,pathlen:${intermediate_pathlen}
keyUsage = critical,keyCertSign,cRLSign
subjectKeyIdentifier = hash
authorityKeyIdentifier = keyid,issuer
EOF

  openssl x509 -req -in "$csr_file" \
    -CA "$root_cert" -CAkey "$root_key" \
    -CAserial "$root_serial" -CAcreateserial \
    -days "$intermediate_days" -sha384 \
    -extfile "$tmpdir/extensions.cnf" \
    -out "$out_file"

  openssl verify -CAfile "$root_cert" "$out_file" >/dev/null

  if [[ "$stdout_out" == true ]]; then
    cat "$out_file"
  else
    chmod 0444 "$out_file"
  fi
  trap - RETURN
  rm -rf "$tmpdir"
}

command="${1:-}"
case "$command" in
  ensure-root)
    ensure_root
    ;;
  show-root-cert)
    show_root_cert
    ;;
  sign-intermediate|sign-csr)
    shift
    sign_intermediate "$@"
    ;;
  *)
    echo "usage: $0 [--root-dir DIR] {ensure-root|show-root-cert|sign-intermediate <csr|-> [<out|->]}" >&2
    exit 2
    ;;
esac
