# CrowdSec on the bootc hosts

`crowdsec.yaml` deploys the **native** CrowdSec security engine and the
nftables firewall bouncer on the bootc hosts that do not run the containerized
engine:

| Host | Engine | Notes |
| --- | --- | --- |
| the-freezer | native (`crowdsec.yaml`) | proxy pod keeps Caddy + Cloudflare tunnels only; the old `crowdsec.container` quadlet was removed because it shadowed `crowdsec.service` |
| likes-it-cold | native (`crowdsec.yaml`) | LAPI on `127.0.0.1:8082`: 8080 is Nextcloud (rootless pasta) and 8081 is docker-proxy |
| larry | native (`crowdsec.yaml`) | LAPI on the default `127.0.0.1:8080` |
| chuck | container (`rootful_services.yaml`) | the container engine works; the native firewall bouncer talks to its LAPI on `127.0.0.1:8080`. Do not add it to `crowdsec_agent` |

ping/pong are out of scope.

## What the playbook configures

* the CrowdSec package repo from `tasks/init/baseline_packages.yaml`, plus
  `crowdsec` and `crowdsec-firewall-bouncer-nftables` (bootc images already
  ship them; `/usr` is read-only, so a missing package has to be added to the
  image).
* `/etc/crowdsec/acquis.d/10-sshd.yaml`: the `sshd.service` journal stream
  (OpenSSH 9 logs sessions as `sshd-session`, so the unit filter is used
  instead of `SYSLOG_IDENTIFIER=sshd`).
* `/etc/crowdsec/acquis.d/20-journald.yaml`: native journal, kernel and
  service stdout entries.
* `/etc/crowdsec/config.yaml.local`: LAPI `listen_uri` and Central API
  disabled (see below).
* a curated set of hub items (`crowdsecurity/sshd` plus the syslog, sshd and
  dateparse parsers and the ssh scenarios). The hub itself is a cache seeded
  from chuck; unrelated collections are not enabled, so their missing data
  files do not spam the log.
* the firewall bouncer (`host-firewall`) key, registered in the local LAPI.
* `crowdsec-hubupdate.timer` disabled.

The Caddy container also gets its bouncer settings from `host_vars`:
`files/services/proxy/quadlets/caddy.container` injects `CROWDSEC_API_URL`,
`CROWDSEC_APPSEC_URL`, `CROWDSEC_TICKER_INTERVAL` and the
`crowdsec_api_key` secret. Register a `caddy` bouncer in each LAPI when the
key is rotated (`cscli bouncers add caddy -o raw`). Note that the Caddy image's
`dev.Caddyfile` (the default `MODE=dev` used by the rootful proxy quadlets)
has the `crowdsec` block commented out, so the key is accepted by LAPI but
Caddy only enforces decisions once that block is enabled.

## The CloudFront 403 and hub seeding

`cdn-hub.crowdsec.net` is served by CloudFront, which answers **HTTP 403** for
the home WAN address. `crowdsec-hubupdate.service` therefore fails daily on
every host behind it (the-freezer, likes-it-cold, larry, ...), while chuck
(OCI egress) succeeds.

Workaround, implemented by `crowdsec.yaml`:

1. The hub (index + content) is copied from chuck's CrowdSec config
   (`/var/appdata/crowdsec/config/hub`) into `/etc/crowdsec/hub` on the
   affected hosts. The copy is skipped when the index checksum already
   matches.
2. `crowdsec-hubupdate.timer` is disabled on the affected hosts. chuck keeps
   it enabled.

Re-enable the timer (and drop the seeding) when the home address is no longer
blocked. Until then, new hub items have to be installed on chuck first and
then re-seeded.

## Central API credentials

The bootc image ships shared Central API credentials that the CAPI rejects
with HTTP 403. In CrowdSec 1.8 a CAPI login failure is **fatal** to LAPI
startup, so `config.yaml.local` empties `api.server.online_client.credentials_path`
and the CAPI manager is not loaded. The local API, agent and bouncers are
unaffected. If central blocklists are wanted later, register each host
separately (`cscli capi register`) and remove that override.

## Running

```sh
# host_vars/ and group_vars/ are gitignored; copy them from the main checkout.
ansible-playbook crowdsec.yaml --limit the-freezer
ansible-playbook crowdsec.yaml
```

SELinux is enforcing on these hosts; the playbook runs `restorecon -R
/etc/crowdsec` after writing configuration.
