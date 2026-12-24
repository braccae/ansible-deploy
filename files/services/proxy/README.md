# Per-host Caddy proxy

This role manages the transitional per-host Caddy instances on `the-freezer`
(pod), `chuck` (pod) and `likes-it-cold` (standalone, Network=host). The
consolidated public proxy `caddy-public` uses its own play/tasks
(`install-caddy-public.yml`) and is outside this role.

Entry points:

* `files/services/proxy/tasks/install.yaml` - shared install for all three
  hosts (quadlets, Caddyfile drop-ins, secrets, renewal timer).
* `files/services/proxy/quadlets/caddy.container` - shared Caddy quadlet.
* `files/services/proxy/config/prod.Caddyfile` - prod-mode Caddyfile mounted
  at `/etc/caddy/prod.Caddyfile`.
* `rootful_services.yaml` - calls `install.yaml` for the-freezer/chuck and
  `install-caddy.yml` for likes-it-cold.

## Mode `prod` and the Caddyfile

The image (`ghcr.io/braccae/caddy:latest`) runs
`caddy run --config /etc/caddy/$MODE.Caddyfile --adapter caddyfile`. The
quadlet sets `Environment=MODE=prod`, so Caddy loads the prod layout: Vault
storage under `kv/caddy` and the active CrowdSec bouncer block instead of the
`dev.Caddyfile`'s `file_system` storage and commented-out CrowdSec block.

The image's baked `/etc/caddy/prod.Caddyfile` uses `{env.VAR}` for its global
options (`VAULT_ADDR`, `EMAIL`, `CF_API_TOKEN`). Caddy 2.11.9 only substitutes
`{$VAR}` at Caddyfile parse time; `{env.VAR}` is a runtime HTTP placeholder and
stays literal in global options (verified with `caddy adapt`: the vault module
received the literal `{env.VAULT_ADDR}`, and live startup failed with
`unsupported protocol scheme ""`). The image and its baked Caddyfiles are left
untouched. `config/prod.Caddyfile` is a repo-managed copy of the baked file
with the `{$VAR}` syntax fixed; `install.yaml` installs it at
`{{ proxy_appdata_root }}/caddy/config/prod.Caddyfile` and the quadlet mounts
it at `/etc/caddy/prod.Caddyfile:ro,z`.

## OpenBao certificate storage

The Caddy containers use the vault storage module
(`gerolf-vent/caddy-vault-storage` v1.2.4) with the defaults `secrets_mount_path
= kv` and `secrets_path_prefix = caddy`:

* `VAULT_ADDR=https://10.8.10.237:8200` (the OpenBao listener on the-freezer,
  homelab internal CA).
* `VAULT_CACERT=/config/openbao-ca.pem`. The public CA certificate is committed
  as `files/services/openbao/config/ca.crt` (the same public cert as
  `/var/appdata/openbao/config/tls/ca.crt` on the-freezer) and installed to
  `{{ proxy_appdata_root }}/caddy/config/openbao-ca.pem`, mode `0644`,
  SELinux `container_file_t`. `/config` is mounted in both layouts.
* `Secret=vault_token,type=mount,target=/var/run/secrets/kubernetes.io/vault_token`.
  The token file is root-owned mode `0444`, so the container user `2600:2600`
  can read it. Podman 6.1.4 rejects `type=file` (`Error: type file is invalid:
  parsing secret`); `type=mount` (also the default) mounts it as a read-only
  file and accepts `target=`.

OpenBao provisioning is modelled in
`files/services/openbao/tasks/configure-caddy-storage.yaml` (included from
`openbao.yaml` when `openbao_caddy_storage_configure` is true): it ensures the
KV v2 mount `kv` exists and writes the least-privilege policy
`files/services/openbao/config/policies/openbao-caddy-storage.hcl` (exactly the
capabilities from the module README: metadata, data and delete under
`kv/*/caddy/*`). The built-in `default` policy supplies the token self-service
paths (`sys/capabilities-self`, `auth/token/lookup-self`,
`auth/token/renew-self`). `secret/` is untouched.

### Token creation and renewal

The Caddy storage token is a **periodic** token bound to
`openbao-caddy-storage` (not the root token). It is created once on the
the-freezer and stored in the gitignored host_vars as
`caddy.secrets.VAULT_TOKEN`:

```sh
sudo /root/bao.sh token create \
  -policy=openbao-caddy-storage \
  -period=8760h \
  -display-name=caddy-storage \
  -field=token
```

OpenBao caps the effective period at its mount `max_lease_ttl` (768h today),
so the token must be renewed before that. The play installs
`caddy-vault-token-renew.timer` (weekly, `Persistent=true`) and
`caddy-vault-token-renew.service`, which runs
`/etc/caddy/scripts/caddy-vault-token-renew.sh`. The script runs a short-lived
Caddy image container with the rootful Podman secret mounted at the same path
and calls `POST /v1/auth/token/renew-self`; the token never touches the host
filesystem and is never printed. Because it is periodic, each successful
renewal resets its TTL.

If the timer fails for longer than the period the token expires; create a new
one with the command above, update `caddy.secrets.VAULT_TOKEN` in the
gitignored host_vars, re-run the play (the `podman_secret` task detects the
change and the proxy restarts).

## CrowdSec bouncer

The prod Caddyfile's `crowdsec` block is active. Each host's `host_vars`
provides `CROWDSEC_API_URL`, `CROWDSEC_APPSEC_URL`,
`CROWDSEC_TICKER_INTERVAL`, `CROWDSEC_ENABLE_HARD_FAILS` and the
`CROWDSEC_API_KEY` secret:

| Host | LAPI |
| --- | --- |
| the-freezer | native `crowdsec.service`, `127.0.0.1:8080` |
| chuck | container engine in the proxy pod, host port `8080` |
| likes-it-cold | native `crowdsec.service`, `127.0.0.1:8082` |

A `caddy` bouncer must be registered in each host's own LAPI
(`cscli bouncers add caddy -o raw`); its key is stored as
`caddy.secrets.CROWDSEC_API_KEY` in the gitignored host_vars.

## Running

```sh
# host_vars/ is gitignored and carries the real secrets.
ansible-playbook rootful_services.yaml --limit chuck
ansible-playbook rootful_services.yaml --limit likes-it-cold

# the-freezer still fails after the proxy tasks at the pre-existing undefined
# `cloudflare` secret variable; the proxy quadlets/drop-ins/CA/secrets and the
# renewal timer are written before that failure, then restart manually:
ansible-playbook rootful_services.yaml --limit the-freezer
ssh core@192.168.122.1 'sudo systemctl restart proxy-pod.service'
```

On the pod hosts, restart `proxy-pod.service`, not `caddy.service`: the
generated pod uses `--exit-policy stop` and caddy is its only container on
the-freezer, so stopping caddy alone stops the pod and the caddy unit then
fails its dependency on the inactive pod.

likes-it-cold's `install-caddy.yml` removes the legacy units at
`/etc/containers/systemd/{caddy.container,proxy.pod}` (superseded by
`/etc/containers/systemd/proxy/`), and sets `proxy_cf_tunnel: false` because
its existing `cloudflared` unit is outside this role and must not be
duplicated. The-freezer's `cloudflared` tunnels stay as they were.

## Verification

```sh
systemctl is-active caddy.service proxy-pod.service caddy-vault-token-renew.timer
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1/healthz
journalctl -u caddy.service -n 100 --no-pager -o cat | grep -E 'storage.vault|crowdsec|error'
podman exec systemd-caddy ls -la /var/run/secrets/kubernetes.io/vault_token \
  /config/openbao-ca.pem /etc/caddy/prod.Caddyfile
```
