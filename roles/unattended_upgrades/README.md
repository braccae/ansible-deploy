# unattended_upgrades

Configures Debian/Proxmox hosts for unattended APT upgrades across all enabled
repositories, with automatic service restarts (`needrestart`) and scheduled
automatic reboots when `/var/run/reboot-required` is set.

## Key Defaults

See `defaults/main.yml`:

- `unattended_upgrades_origins_patterns`: `["origin=*", "site=*"]` (matches all
  enabled APT repositories, including Debian, Debian-Security, Debian updates,
  Proxmox, Tailscale, and any additional repos).
- `unattended_upgrades_automatic_reboot`: `true`
- `unattended_upgrades_automatic_reboot_with_users`: `true`
- `unattended_upgrades_automatic_reboot_time`: `"04:00"`
- `unattended_upgrades_needrestart_mode`: `"a"` (automatic service restarts)
- `unattended_upgrades_needrestart_proxmox_protect`: `true` (prevents
  `needrestart` from restarting `pve-guests`, `pve-cluster`, `corosync`,
  `pve-container@`, `pve-ha-*`, and `watchdog-mux` units directly).

## Verification

```bash
unattended-upgrades --dry-run --debug
needrestart -r l
systemctl status apt-daily.timer apt-daily-upgrade.timer
```
