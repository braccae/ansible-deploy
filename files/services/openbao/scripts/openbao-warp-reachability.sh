#!/bin/bash
# Managed by Ansible (ansible-deploy openbao).
#
# The Cloudflare WARP client owns table inet cloudflare-warp and its policy
# routing table, and recreates both whenever warp-svc starts. This helper
# re-adds the single OpenBao exception after WARP has done so.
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
table=cloudflare-warp

# warp-svc creates the nftables table asynchronously at boot.
for _ in $(seq 1 60); do
  nft list table inet "$table" >/dev/null 2>&1 && break
  sleep 2
done
if ! nft list table inet "$table" >/dev/null 2>&1; then
  echo "table inet $table did not appear" >&2
  exit 1
fi

# Wait for the default route too; at boot this unit can run before the LAN
# interface has its address and `ip route replace ... via <gateway>` would
# fail with "Network is unreachable".
for _ in $(seq 1 60); do
  ip route show default | grep -q . && break
  sleep 2
done
if ! ip route show default | grep -q .; then
  echo "no default route; cannot add the OpenBao exception" >&2
  exit 1
fi

if ! nft list chain inet "$table" input | grep -qF "ip saddr $peer tcp dport $port accept"; then
  nft insert rule inet "$table" input ip saddr "$peer" tcp dport "$port" accept
fi

if ! nft list chain inet "$table" output | grep -qF "ip daddr $peer tcp sport $port accept"; then
  nft insert rule inet "$table" output ip daddr "$peer" tcp sport "$port" accept
fi

# The WARP policy table that currently handles the peer (empty when the peer
# is already routed by the main table).
warp_table="$(ip route get "$peer" | awk '{for (i = 1; i < NF; i++) if ($i == "table") { print $(i + 1); exit }}')"
if [ -n "$warp_table" ] && [ "$warp_table" != main ]; then
  default_route="$(ip route show default)"
  lan_dev="$(awk '{for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit }}' <<<"$default_route")"
  lan_gw="$(awk '{for (i = 1; i < NF; i++) if ($i == "via") { print $(i + 1); exit }}' <<<"$default_route")"
  if [ -z "$lan_dev" ] || [ -z "$lan_gw" ]; then
    echo "no default route; cannot point $peer at the LAN" >&2
    exit 1
  fi
  ip route replace "$peer/32" via "$lan_gw" dev "$lan_dev" table "$warp_table"
fi
