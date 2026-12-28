# import_image_sync

Deploys an `rclone`-backed sync script and systemd service + timer to keep a
Proxmox `import` storage directory synchronized with a remote.

Proxmox's `import` content scanner only reads top-level files directly under
`import_image_sync_dest_dir` and ignores subdirectories. The sync script
recursively enumerates files in `import_image_sync_rclone_remote`, copies each
file flat into `import_image_sync_dest_dir` via `rclone copyto` (skipping
unchanged files and disambiguating any colliding basenames by flattening the
relative path), and removes stale local files or leftover subdirectories only
after all transfers succeed.

## Prerequisites

- The `rclone` configuration file (`import_image_sync_rclone_config`, default
  `/etc/rclone.conf`) must already exist on the host with the configured remote
  (`import_image_sync_rclone_remote`, default `ppc-isos:/Scratch/import`). It
  holds credentials and is intentionally not managed in git.

## Defaults

See `defaults/main.yml`. Key settings:

- `import_image_sync_rclone_config`: `/etc/rclone.conf`
- `import_image_sync_rclone_remote`: `ppc-isos:/Scratch/import`
- `import_image_sync_dest_dir`: `/HDD/templates/import`
- `import_image_sync_on_calendar`: `hourly`
- `import_image_sync_randomized_delay`: `5m`

## Verification

```bash
systemctl status sync-import-images.timer
/usr/local/bin/sync-import-images.sh --dry-run
systemctl start sync-import-images.service
journalctl -u sync-import-images.service -n 50 --no-pager
pvesm list templates --content import
```
