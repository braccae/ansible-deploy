#!/bin/bash
# Managed by Ansible (ansible-deploy openbao).
#
# The Cloudflare WARP client owns table inet cloudflare-warp and its policy
# routing table, and recreates both whenever warp-svc starts or reconnects.
# This helper re-adds the single OpenBao exception after WARP has done so, and
# is safe to run repeatedly (systemd timer + PartOf=warp-svc.service).
#
# Why the route override: WARP's policy routes the peer address through the
# CloudflareWARP interface, but the peer reaches this host over the LAN. With
# strict rp_filter the kernel drops the inbound packet (its reverse path points
# at CloudflareWARP), and a reply sent into the tunnel is reset by the peer.
# Pointing that one /32 back at the LAN gateway restores the symmetric path
# without loosening rp_filter or touching any other route.
set -euo pipefail

peer="${OPENBAO_WARP_PEER:-10.16.0.174}"
port="${OPENBAO_WARP_PORT:-8200}"
table="${OPENBAO_WARP_NFT_TABLE:-cloudflare-warp}"
wait_seconds="${OPENBAO_WARP_WAIT_SECONDS:-180}"
settle_seconds="${OPENBAO_WARP_SETTLE_SECONDS:-2}"
settle_checks="${OPENBAO_WARP_SETTLE_CHECKS:-2}"

log() {
  printf 'openbao-warp-reachability: %s\n' "$*"
}

nft_table_exists() {
  nft list table inet "$table" >/dev/null 2>&1
}

warp_connected() {
  if ! command -v warp-cli >/dev/null 2>&1; then
    return 0
  fi
  local status
  status="$(timeout 5s warp-cli --accept-tos status 2>/dev/null || true)"
  grep -q '^Status update: Connected$' <<<"$status" &&
    grep -q '^Network: healthy$' <<<"$status"
}

lan_default_route() {
  ip route show default 2>/dev/null | awk '$0 !~ /dev CloudflareWARP/ { print; exit }'
}

find_warp_table() {
  local table_id
  table_id="$(ip route get "$peer" 2>/dev/null |
    awk '{for (i = 1; i < NF; i++) if ($i == "table") { print $(i + 1); exit }}')"
  if [ -n "$table_id" ] &&
    [ "$table_id" != main ] &&
    [ "$table_id" != local ] &&
    [ "$table_id" != default ]; then
    printf '%s\n' "$table_id"
    return 0
  fi

  # Fallback before the peer route is installed: find the policy table that
  # carries WARP's own routes.
  table_id="$(ip route show table all 2>/dev/null | awk '
    /dev CloudflareWARP/ {
      for (i = 1; i < NF; i++) if ($i == "table") { print $(i + 1); exit }
    }')"
  if [ -n "$table_id" ] && [ "$table_id" != main ] && [ "$table_id" != local ]; then
    printf '%s\n' "$table_id"
    return 0
  fi
  return 1
}

apply_rules() {
  if ! nft list chain inet "$table" input 2>/dev/null |
    grep -qF "ip saddr $peer tcp dport $port accept"; then
    nft insert rule inet "$table" input ip saddr "$peer" tcp dport "$port" accept
    log "inserted input accept rule for $peer tcp dport $port"
  fi

  if ! nft list chain inet "$table" output 2>/dev/null |
    grep -qF "ip daddr $peer tcp sport $port accept"; then
    nft insert rule inet "$table" output ip daddr "$peer" tcp sport "$port" accept
    log "inserted output accept rule for $peer tcp sport $port"
  fi
}

apply_route() {
  local warp_table="$1"
  local default_route lan_dev lan_gw
  [ -n "$warp_table" ] || return 0
  default_route="$(lan_default_route)"
  if [ -z "$default_route" ]; then
    log "no non-WARP default route; cannot point $peer at the LAN"
    return 1
  fi
  lan_dev="$(awk '{for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit }}' <<<"$default_route")"
  lan_gw="$(awk '{for (i = 1; i < NF; i++) if ($i == "via") { print $(i + 1); exit }}' <<<"$default_route")"
  if [ -z "$lan_dev" ] || [ -z "$lan_gw" ]; then
    log "non-WARP default route has no gateway/device: $default_route"
    return 1
  fi

  if ip route show table "$warp_table" "$peer/32" 2>/dev/null |
    grep -qF "$peer via $lan_gw dev $lan_dev"; then
    return 0
  fi
  ip route replace "$peer/32" via "$lan_gw" dev "$lan_dev" table "$warp_table"
  log "set $peer/32 via $lan_gw dev $lan_dev in table $warp_table"
}

verify_converged() {
  local warp_table="$1"
  local default_route lan_dev lan_gw
  nft list chain inet "$table" input 2>/dev/null |
    grep -qF "ip saddr $peer tcp dport $port accept" || return 1
  nft list chain inet "$table" output 2>/dev/null |
    grep -qF "ip daddr $peer tcp sport $port accept" || return 1
  if [ -n "$warp_table" ]; then
    default_route="$(lan_default_route)"
    lan_dev="$(awk '{for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit }}' <<<"$default_route")"
    lan_gw="$(awk '{for (i = 1; i < NF; i++) if ($i == "via") { print $(i + 1); exit }}' <<<"$default_route")"
    ip route show table "$warp_table" "$peer/32" 2>/dev/null |
      grep -qF "$peer via $lan_gw dev $lan_dev" || return 1
  fi
  return 0
}

# Wait for WARP to have created its table, connected its tunnel and populated
# its policy routes. Applying before that races with WARP's firewall reset and
# route reconciliation at boot (the old helper ran at 06:30:51, before WARP
# reached Connected at 06:30:55).
deadline=$((SECONDS + wait_seconds))
warp_table=""
while ((SECONDS < deadline)); do
  if nft_table_exists &&
    [ -n "$(lan_default_route)" ] &&
    warp_connected &&
    warp_table="$(find_warp_table)"; then
    break
  fi
  warp_table=""
  sleep 2
done

if ! nft_table_exists; then
  echo "openbao-warp-reachability: table inet $table did not appear within ${wait_seconds}s" >&2
  exit 1
fi
if [ -z "$(lan_default_route)" ]; then
  echo "openbao-warp-reachability: no non-WARP default route within ${wait_seconds}s" >&2
  exit 1
fi
if [ -z "$warp_table" ]; then
  log "WARP is not Connected/healthy yet (or has no policy table after ${wait_seconds}s); applying nft rules and letting the timer retry the route"
  warp_table="$(find_warp_table || true)"
fi

apply_rules
apply_route "$warp_table"

# Re-apply after a short settle window in case WARP finishes its connected
# firewall/route reconciliation just after the status flips.
for _ in $(seq 1 "$settle_checks"); do
  sleep "$settle_seconds"
  if ! nft_table_exists; then
    echo "openbao-warp-reachability: table inet $table disappeared during settle" >&2
    exit 1
  fi
  apply_rules
  current_table="$(find_warp_table || true)"
  if [ -n "$current_table" ]; then
    warp_table="$current_table"
  fi
  apply_route "$warp_table"
done

if ! verify_converged "$warp_table"; then
  echo "openbao-warp-reachability: convergence check failed" >&2
  exit 1
fi
log "converged (table inet $table; warp policy table ${warp_table:-none})"
