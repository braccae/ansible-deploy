#!/usr/bin/env bash
# Materialize the OpenBao static seal key from its TPM-sealed credential.
#
# Runs as root from openbao-unseal.service. systemd has already decrypted the
# credential (LoadCredentialEncrypted=) into $CREDENTIALS_DIRECTORY using this
# host's TPM 2.0 and the host credential key. The plaintext key is copied to a
# tmpfs file owned by the OpenBao service user and never written to disk.
set -euo pipefail

src="${CREDENTIALS_DIRECTORY:?systemd did not provide a credentials directory}/openbao-unseal"
dst="/run/openbao-unseal/unseal.key"

if [[ ! -r "$src" ]]; then
  echo "openbao-tpm-unseal: credential $src is not readable" >&2
  exit 1
fi

size="$(stat -c %s "$src")"
if [[ "$size" -ne 32 ]]; then
  echo "openbao-tpm-unseal: expected a 32-byte key, got $size bytes" >&2
  exit 1
fi

install -o {{ openbao_user | default('vault') }} -g {{ openbao_user | default('vault') }} \
  -m 0400 "$src" "$dst"
