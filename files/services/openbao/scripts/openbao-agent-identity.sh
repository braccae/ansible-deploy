#!/usr/bin/env bash
# Write the OpenBao agent's host identity file (auto-detected, never
# inventory-pinned). The PKI templates read it with consul-template's `file`
# and pass common_name / alt_names / ip_sans to pkiCert.
#
# Runs as the agent user (rootless container layout: the `vault` user) from
# the agent quadlet's ExecStartPre and from the openbao-agent-identity timer.
# The schema matches the alma-bootc in-image helper where it overlaps:
#   fqdn        fully qualified hostname (hostname -f)
#   short_name  short hostname (hostname -s)
#   dns_names   fqdn, short name and hostname -A aliases (deduplicated)
#   ips          non-loopback, non-link-local addresses from `ip -j addr`
#
# Usage: openbao-agent-identity.sh [identity.json path]
set -euo pipefail

out="${1:-/run/openbao-agent/identity.json}"
dir="$(dirname "$out")"
mkdir -p "$dir"
chmod 0700 "$dir"
tmp="$(mktemp "${out}.XXXXXX")"
trap 'rm -f "$tmp"' EXIT

OPENBAO_IDENTITY_OUT="$tmp" python3 - <<'PY'
import json
import os
import subprocess


def run(args):
    try:
        return subprocess.check_output(args, text=True, stderr=subprocess.DEVNULL).strip()
    except Exception:
        return ""


fqdn = run(["hostname", "-f"]) or run(["hostname"]) or "localhost"
short_name = run(["hostname", "-s"]) or fqdn.split(".")[0]
aliases = run(["hostname", "-A"]).split()

names = []
for name in [fqdn, short_name] + aliases:
    name = name.strip().rstrip(".")
    if name and name not in names:
        names.append(name)

ips = []
try:
    interfaces = json.loads(subprocess.check_output(["ip", "-j", "addr"], text=True))
except Exception:
    interfaces = []
for iface in interfaces:
    if iface.get("ifname") == "lo":
        continue
    for addr in iface.get("addr_info", []):
        if addr.get("family") not in ("inet", "inet6"):
            continue
        # Global scope keeps loopback and link-local addresses out.
        if addr.get("scope") != "global":
            continue
        ip = addr.get("local", "").split("/")[0]
        if not ip or ip.startswith("127.") or ip == "::1":
            continue
        if ip not in ips:
            ips.append(ip)
ips.sort()

identity = {
    "fqdn": fqdn,
    "short_name": short_name,
    "dns_names": names,
    "ips": ips,
}
with open(os.environ["OPENBAO_IDENTITY_OUT"], "w", encoding="utf-8") as handle:
    json.dump(identity, handle, indent=2, sort_keys=True)
    handle.write("\n")
PY

chmod 0644 "$tmp"
mv -f "$tmp" "$out"
trap - EXIT
