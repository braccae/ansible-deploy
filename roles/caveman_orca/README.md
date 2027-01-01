# caveman_orca

Installs [Caveman](https://www.npmjs.com/package/@caveman-ai/cli) idempotently
via `npx @caveman-ai/cli@latest` and wires it into Orca and
Gemini/Antigravity so Caveman is enabled for all bots and all projects by
default.

## What It Does

1. Checks for the concrete Caveman CLI (`~/.caveman/cli/bin/caveman`) and MCP
   (`~/.caveman/bin/caveman-mcp`) binaries without relying on `PATH`; runs
   `npx --yes @caveman-ai/cli@latest` only when either binary is missing (or
   `caveman_orca_force_install: true`).
2. Validates `~/.gemini/config/hooks.json` as a JSON object (failing loudly on
   invalid JSON rather than overwriting), backs it up before making changes, and
   merges only the sibling top-level `"caveman"` bundle:
   ```json
   {
     "PreToolUse": [
       {
         "matcher": "*",
         "hooks": [
           {
             "type": "command",
             "command": "<resolved caveman bin> shrink-hook",
             "timeout": 10
           }
         ]
       }
     ]
   }
   ```
   The `"orca-status"` bundle and `/home/developer/.orca/agent-hooks/antigravity-hook.sh`
   are never modified.
3. Validates and JSON-merges `{"defaultMode": "caveman"}` into
   `~/.config/caveman/config.json` without clobbering existing keys.
4. Dynamically enumerates Orca bots (`orca bot list --json`), inspects each
   bot's registered MCP servers (`orca bot tools --bot <name> --json`), and
   registers `caveman` (`orca bot tools add "<caveman-mcp>" --name caveman --bot "<name>"`)
   for any bot missing it.
5. Verifies `caveman status`, `shrink-hook` rewrite output for
   `run_shell_command`, JSON validity of `~/.gemini/config/hooks.json`,
   byte-equivalent preservation of `"orca-status"`, and
   `~/.config/caveman/config.json`.

## Bot MCP Isolation (`Your MCP servers`)

Bot-owned MCP servers registered via `orca bot tools add "<caveman-mcp>" --name caveman`
are active in bot sessions even with **Bot settings > Tools > Your MCP servers: OFF**.

That GUI toggle only controls whether host/global Antigravity MCP servers are
inherited by the bot. Leaving **Your MCP servers: OFF** is recommended to keep
bots isolated and avoid unnecessary memory usage.

## Optional CLI Auto-Wiring Flags

By default these upstream subcommands are disabled so they do not duplicate or
overwrite Orca's `~/.gemini/config/hooks.json`:

- `caveman_orca_run_hooks_install_gemini: false`
- `caveman_orca_run_mcp_install: false`
- `caveman_orca_run_enable_detected: false`

## Usage

```bash
# Dry-run with diff
ansible-playbook caveman.yaml -e target_hosts=dev-world --check --diff

# Apply
ansible-playbook caveman.yaml -e target_hosts=dev-world

# Verify idempotency (expect changed=0)
ansible-playbook caveman.yaml -e target_hosts=dev-world --check --diff
```
