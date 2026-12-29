# Cloudflare Tunnel — Noctalia Shell Plugin

![Cloudflare Tunnel thumbnail](cloudflare-tunnel/thumbnail.webp)

A simple, Shipyard-inspired **Noctalia Shell v5+** plugin (`plugin_api = 42`, native Luau) for managing permanent and temporary Cloudflare Tunnels from your desktop bar, Control Center, or CLI.

## Features

- **Permanent Port Sharing**: start, stop, open, copy, view logs, edit, create, and remove named Cloudflare Tunnel routes (`~/.cloudflared/config.yml` auto-import & optional sync with one-time `config.yml.bak` backup).
- **Create & Permanently Delete Tunnels**: create new named tunnels (`cloudflared tunnel create --output json`), route DNS CNAMEs (`cloudflared tunnel route dns --overwrite-dns`), and permanently delete remote or local tunnels (`cloudflared tunnel delete [--force]`) with mandatory confirmation.
- **Temporary Port Sharing**: run **multiple** simultaneous `*.trycloudflare.com` quick tunnels without login or root — isolated from `~/.cloudflared/config.yml`.
- **System Service Control**: monitor `cloudflared.service`, start/stop it, enable/disable it on boot, sync config, and inspect `journalctl` logs.
- **Account & CLI**: one-click browser/CLI login (`cloudflared tunnel login`), Zero Trust dashboard shortcut, config folder shortcut, and 2-step logout.

## Screenshots

| Permanent Tab | Temporary Tab |
| --- | --- |
| ![Permanent Tab](screenshots/permanent.png) | ![Temporary Tab](screenshots/temporary.png) |

## Install

### Option 1: Add as a Noctalia Git Plugin Source (Recommended)

```sh
noctalia msg plugins source add aayushsigdel git https://github.com/Aayush-Sigdel/cloudflare-tunnel
noctalia msg plugins enable aayushsigdel/cloudflare-tunnel
```

### Option 2: Local Symlink (Development)

```sh
git clone https://github.com/Aayush-Sigdel/cloudflare-tunnel.git
cd cloudflare-tunnel
./install.sh
noctalia msg plugins enable aayushsigdel/cloudflare-tunnel
```

Open the floating panel anytime with:

```sh
noctalia msg panel-toggle aayushsigdel/cloudflare-tunnel:panel
```

## Security & Performance Audit (v1.0.0)

### Security Checks & Fixes Applied
- **No shell injection**: every subprocess uses direct argv arrays (`noctalia.runAsync({...})`, `plugin_api >= 24`); only `cloudflared tunnel login` uses a static string in `noctalia.runInTerminal`.
- **Strict input validation**:
  - Ports restricted to integers `1..65535`.
  - Hostnames validated against `^[%w][%w%.%-]*[%w]$` (no leading `-`, no `..`, max 253 chars).
  - Tunnel refs and systemd unit names validated before spawning commands.
  - Ingress `path` validated (empty or leading `/`, no CR/LF/control chars, max 256 chars) to prevent YAML injection.
  - `system_config_path` validated as an absolute path without `..` segments or control chars.
  - `privilege_command` checked for non-empty token list before spawning privileged commands.
  - `open_url` rejects control characters and non-`http(s)` schemes.
  - Local credential JSON deletion requires a strict 36-char UUID match.
- **YAML escaping**: `writeTunnelConfigFile` quotes/escapes scalars and strips newlines before writing config files.
- **System config sync guard**: `sys_sync` validates that `~/.cloudflared/config.yml` parses with a tunnel ID and at least one non-catch-all ingress rule before copying to `system_config_path`.
- **Zero secret reading**: the plugin never reads `~/.cloudflared/cert.pem` or credential JSON contents (existence checks only).
- **Mandatory confirmation**: permanent Cloudflare tunnel deletion always prompts with the tunnel name, UUID, active connection count, and an opt-in `--force` toggle.

### Performance Checks & Fixes Applied
- **Config YAML caching**: `readConfigYmlCached` checks `noctalia.fileInfo(path)` (`mtime:size`) instead of re-reading and re-parsing both YAML files 4 times per poll cycle.
- **Credential existence caching**: `localCredsCache` avoids redundant `fileExists` checks on every poll, invalidated when configs or tunnel lists change.
- **Snapshot dirty-checking**: `publish()` computes a deterministic JSON signature and skips broadcasting unchanged state snapshots.
- **Idle UI efficiency**: `panel.luau` skips all `state.watch` re-renders while the panel is closed; `widget.luau` and `shortcut.luau` deduplicate renders via state signatures.
- **Bounded journal polling**: `pollTempJournal` caps retries at 30 attempts per starting temporary tunnel so failing tunnels never poll `journalctl` indefinitely.

## Documentation

See [`cloudflare-tunnel/README.md`](cloudflare-tunnel/README.md) for full requirements, settings, and IPC commands.

## License

[MIT](LICENSE)
