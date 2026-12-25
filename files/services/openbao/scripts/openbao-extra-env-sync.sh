#!/usr/bin/env bash
# Install an OpenBao-agent-rendered environment file for a service user.
# Runs as root from openbao-extra-env-sync-<name>.service. It only replaces
# the destination when the rendered content changed, keeps the destination
# owned by the service user, and optionally restarts that user's units
# (passed as positional arguments).
set -euo pipefail

src="${OPENBAO_SYNC_SOURCE:?OPENBAO_SYNC_SOURCE is required}"
dest="${OPENBAO_SYNC_DESTINATION:?OPENBAO_SYNC_DESTINATION is required}"
owner="${OPENBAO_SYNC_OWNER:-root}"
group="${OPENBAO_SYNC_GROUP:-$owner}"
mode="${OPENBAO_SYNC_MODE:-0600}"
restart_user="${OPENBAO_SYNC_RESTART_USER:-}"

[ -s "$src" ] || exit 0

dest_dir="$(dirname "$dest")"
install -d -o "$owner" -g "$group" -m 0700 "$dest_dir"

tmp="$(mktemp "${dest_dir}/.${dest##*/}.XXXXXX")"
trap 'rm -f -- "$tmp"' EXIT
cat -- "$src" > "$tmp"
chown -- "${owner}:${group}" "$tmp"
chmod -- "$mode" "$tmp"

if [ -f "$dest" ] && cmp -s -- "$tmp" "$dest"; then
    exit 0
fi

mv -f -- "$tmp" "$dest"
trap - EXIT

if [ -n "$restart_user" ] && [ "$#" -gt 0 ]; then
    uid="$(id -u "$restart_user")"
    runuser -u "$restart_user" -- env \
        XDG_RUNTIME_DIR="/run/user/${uid}" \
        DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/${uid}/bus" \
        systemctl --user try-restart "$@" || true
fi
