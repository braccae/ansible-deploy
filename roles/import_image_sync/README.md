# import_image_sync

Deploys an `rclone`-backed sync script and systemd service + timer to keep a
Proxmox `import` storage directory synchronized with a remote.

## Prerequisites

- The `rclone` configuration file (`import_image_sync_rclone_config`, default
  `/etc/rclone.conf`) must already exist on the host with the configured remote
  (`import_image_sync_rclone_remote`, default `ppc-iso-hashed:`). It holds
  credentials and is intentionally not managed in git.

## Defaults

See `defaults/main.yml`. Key settings:

- `import_image_sync_rclone_config`: `/etc/rclone.conf`
- `import_image_sync_rclone_remote`: `ppc-iso-hashed:`
- `import_image_sync_dest_dir`: `/HDD/templates/import`
- `import_image_sync_on_calendar`: `hourly`
- `import_image_sync_randomized_delay`: `5m`

## Verification

```bash
systemctl status sync-import-images.timer
/usr/local/bin/sync-import-images.sh --dry-run
systemctl start sync-import-images.service
journalctl -u sync-import-images.service -n 50 --no-pager
```
