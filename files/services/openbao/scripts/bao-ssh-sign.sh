#!/usr/bin/env bash
# Sign this machine's SSH public key through OpenBao and load the resulting
# certificate into ssh-agent.
#
# The host must trust the OpenBao SSH CA (TrustedUserCAKeys in sshd) for the
# certificate to be accepted. That host-side change is intentionally not made
# by this repo yet; authorized_keys keeps working meanwhile.
#
# Requires a valid OpenBao token (BAO_TOKEN, ~/.openbao-token, or a prior
# `bao login`) that can update ssh-client-signer/sign/<role>.
#
# Usage: bao-ssh-sign.sh [role] [public-key]
#   role        SSH role in OpenBao (default: homelab-user)
#   public-key  public key to sign (default: ~/.ssh/id_ed25519.pub)
set -euo pipefail

role="${1:-homelab-user}"
pubkey="${2:-$HOME/.ssh/id_ed25519.pub}"

if [[ ! -r "$pubkey" ]]; then
  echo "bao-ssh-sign: public key not readable: $pubkey" >&2
  exit 1
fi

private_key="${pubkey%.pub}"
cert="${private_key}-cert.pub"

bao write -field=signed_key "ssh-client-signer/sign/${role}" \
  public_key="$(cat "$pubkey")" >"$cert"

if ! ssh-add -l >/dev/null 2>&1; then
  eval "$(ssh-agent -s)" >/dev/null
fi
ssh-add "$private_key"

echo "bao-ssh-sign: loaded ${cert} into ssh-agent" >&2
