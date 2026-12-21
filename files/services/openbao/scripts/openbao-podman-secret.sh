#!/usr/bin/env bash
# Create or remove the Podman secret that carries the OpenBao static seal key.
#
# Runs as the OpenBao service user from the quadlet's ExecStartPre/Post. The
# secret is created right before the container starts and removed right after
# it is running, so the rootless Podman database does not keep a durable copy
# of the key. The durable copy is the TPM-sealed credential on the host.
set -euo pipefail

action="${1:-}"
secret="{{ openbao_seal_secret_name | default('openbao_unseal') }}"
key="/run/openbao-unseal/unseal.key"

case "$action" in
  create)
    # The root helper and this user service start in parallel at boot; wait
    # briefly for the tmpfs key instead of racing it.
    for _ in $(seq 1 60); do
      [[ -r "$key" ]] && break
      sleep 1
    done
    if [[ ! -r "$key" ]]; then
      echo "openbao-podman-secret: $key was not provided by openbao-unseal.service" >&2
      exit 1
    fi
    size="$(stat -c %s "$key")"
    if [[ "$size" -ne 32 ]]; then
      echo "openbao-podman-secret: expected a 32-byte key, got $size bytes" >&2
      exit 1
    fi
    podman secret rm "$secret" >/dev/null 2>&1 || true
    podman secret create "$secret" "$key" >/dev/null
    ;;
  remove)
    podman secret rm "$secret" >/dev/null 2>&1 || true
    ;;
  *)
    echo "usage: $0 create|remove" >&2
    exit 2
    ;;
esac
