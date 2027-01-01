# certssh_profiles

Deploys `/etc/certssh/profiles.yaml` (`certssh` `version: 1` site profile file)
listing the homelab hosts whose `sshd` trusts the OpenBao SSH user CA
(`TrustedUserCAKeys /etc/ssh/openbao_user_ca.pub`).

## Key Defaults

See `defaults/main.yml`:

- `certssh_profiles_path`: `/etc/certssh/profiles.yaml`
- `certssh_profiles_owner` / `certssh_profiles_group`: `root` / `root`
- `certssh_profiles_dir_mode`: `"0755"`
- `certssh_profiles_mode`: `"0644"`
- `certssh_profiles_version`: `1`
- `certssh_profiles_list`: 13 OpenBao-enrolled hosts with principals and verified
  non-Tailscale hostnames/IPs.
- `certssh_profiles_install_binary`: `false` (opt-in for non-bootc workstations such as
  `dev-world`; installs pinned `certssh_profiles_version_pin` with SHA256 verification).
- `certssh_profiles_manage_config`: `false` (opt-in for non-bootc workstations; deploys
  `/etc/certssh/config.yaml` pointing at `certssh_profiles_openbao_address` and
  `certssh_profiles_path`).

## Usage

```bash
# Default target group (`workstations`)
ansible-playbook certssh.yaml

# Explicit host override
ansible-playbook certssh.yaml -e target_hosts=dev-pc
```

## Policy Notes

- Only hosts with OpenBao `TrustedUserCAKeys` live are included because
  `/etc/certssh/config.yaml` enforces `agent.offer_upstream_on_match: false`.
- Tailscale addresses (`100.x` / `*.ts.net`), shared reverse proxy service
  hostnames (`*.mesh.homelabb.cc` pointing to `10.8.255.10`), and local-only
  libvirt bridge IPs (`192.168.122.1`) are excluded.
