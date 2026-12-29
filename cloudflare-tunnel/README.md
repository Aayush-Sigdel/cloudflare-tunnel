# Cloudflare Tunnel

Manage permanent and temporary Cloudflare Tunnels directly from Noctalia Shell without leaving your desktop or keeping local ports permanently exposed on boot.

![Cloudflare Tunnel Permanent tab](https://raw.githubusercontent.com/Aayush-Sigdel/cloudflare-tunnel/main/screenshots/permanent.png)

## Plugin

| Field | Value |
| --- | --- |
| ID | `aayushsigdel/cloudflare-tunnel` |
| Entries | Bar widget: `bar`; panel: `panel`; service: `service`; shortcut: `toggle` |
| Plugin API | `42` |

## Requirements

Ensure these commands are installed on `PATH`:

- `cloudflared` — Cloudflare Tunnel CLI client (required for Quick Tunnels, Named Tunnels, login, DNS routing, and tunnel creation/deletion).
- `systemd-run` — from `systemd`, used to run rootless transient user tunnel units (`noctalia-cf-temp-<port>.service` and `noctalia-cf-perm-<id>.service`).
- `systemctl` — from `systemd`, used to inspect and control user and system units.
- `journalctl` — from `systemd`, used to extract `*.trycloudflare.com` URLs and populate the in-panel logs viewer.
- `xdg-open` — used to open tunnel URLs and the Cloudflare Zero Trust dashboard in your default browser.

Optional:

- `ss` (`iproute2`) — enables local port `Listening` / `Closed` badges.
- `pkexec` (`polkit`) — default `privilege_command` for starting, stopping, enabling/disabling on boot, or syncing config to the system-level `cloudflared.service`.

## Usage

### Open the Panel

Add the **Cloudflare Tunnel** widget (`aayushsigdel/cloudflare-tunnel:bar`) from **Settings → Bar → Add Widget**, add the Control Center toggle tile (`aayushsigdel/cloudflare-tunnel:toggle`), or run:

```sh
noctalia msg panel-toggle aayushsigdel/cloudflare-tunnel:panel
```

### Bar Widget & Shortcut Actions

- **Bar widget** (`bar`): left-click opens the floating panel (`760 × 560`), right-click toggles a temporary share on `default_port`, middle-click opens widget settings.
- **Control Center shortcut** (`toggle`): left-click toggles a temporary share on `default_port`, right-click opens the panel.

### Tabs

- **Permanent**: Search and manage named Cloudflare port shares. Auto-imports existing routes from `~/.cloudflared/config.yml` (or `system_config_path`) on first run. Click **New Permanent** to map a hostname to a local port using an existing tunnel or a newly created tunnel (`cloudflared tunnel create --output json`), optionally creating/updating the DNS CNAME record (`cloudflared tunnel route dns --overwrite-dns`) and syncing to `~/.cloudflared/config.yml`. Each card supports **Start / Stop**, **Open**, **Copy**, **Logs**, **Edit**, and **Remove** (removes only the local share entry). Tunnels without local credentials appear separately as **Remote** with a permanent **Delete** action (always confirmed, with an explicit **Force delete** toggle).
- **Temporary**: Share multiple local ports simultaneously via `*.trycloudflare.com` with no Cloudflare login or root required. Each share runs in isolation with an empty runtime config so it never conflicts with `~/.cloudflared/config.yml`.
- **Account**: Sign in via `cloudflared tunnel login` (in terminal + browser), open the Zero Trust dashboard, open `~/.cloudflared`, or remove `~/.cloudflared/cert.pem` (2-step confirmed logout). Also manages the optional system-level `cloudflared.service` (**Start / Stop**, **Enable / Disable on boot**, **Sync to system**, and **Logs**).

## Settings

| Setting | Type | Default | Description |
| --- | --- | --- | --- |
| `default_port` | `int` | `3000` | Default port pre-filled for temporary shares and targeted by `toggle-primary`. Range `1..65535`. |
| `preset_ports` | `string` | `"3000,5173,8000,8080"` | Comma-separated quick port buttons shown in the Temporary tab and Edit modal. |
| `system_service` | `string` | `"cloudflared.service"` | System-level `cloudflared` systemd unit monitored and controlled. Advanced setting. |
| `system_config_path` | `string` | `"/etc/cloudflared/config.yml"` | Absolute path to the system `cloudflared` config file. Advanced setting. |
| `privilege_command` | `string` | `"pkexec"` | Command prefix used for privileged system service actions and config sync. Advanced setting. |
| `refresh_interval` | `int` | `3` | Polling interval in seconds for unit states and local listening ports. Range `1..60`. |
| `confirm_destructive` | `bool` | `true` | Require confirmation before removing local permanent shares, logging out, or stopping the system service. Permanent Cloudflare tunnel deletion always requires confirmation. |
| `show_label` | `bool` | `true` | Widget setting: show the active count or single temporary `:port` next to the icon. |
| `glyph` | `glyph` | `"brand-cloudflare"` | Widget setting: icon name shown in the bar. |

## IPC

```sh
noctalia msg plugin aayushsigdel/cloudflare-tunnel:service all refresh
noctalia msg plugin aayushsigdel/cloudflare-tunnel:service all quick-start 3000
noctalia msg plugin aayushsigdel/cloudflare-tunnel:service all quick-stop 3000
noctalia msg plugin aayushsigdel/cloudflare-tunnel:service all quick-toggle 3000
noctalia msg plugin aayushsigdel/cloudflare-tunnel:service all sys-start
noctalia msg plugin aayushsigdel/cloudflare-tunnel:service all sys-stop
noctalia msg plugin aayushsigdel/cloudflare-tunnel:service all sys-disable-boot
noctalia msg plugin aayushsigdel/cloudflare-tunnel:service all sys-enable-boot
noctalia msg plugin aayushsigdel/cloudflare-tunnel:service all tunnel-delete <uuid>
noctalia msg plugin aayushsigdel/cloudflare-tunnel:service all tunnel-delete-force <uuid>
noctalia msg plugin aayushsigdel/cloudflare-tunnel:service all login
noctalia msg plugin aayushsigdel/cloudflare-tunnel:service all toggle-primary
```

## Notes

- **Processes spawned**: `cloudflared`, `systemd-run`, `systemctl`, `journalctl`, `ss`, `xdg-open`, and `privilege_command` (only when explicitly clicking system service controls). All subprocesses use direct argv execution (`noctalia.runAsync({...})`, `plugin_api >= 24`) with no shell interpolation; `login` launches the static command `cloudflared tunnel login` via `noctalia.runInTerminal`.
- **Network access**: Only performed by `cloudflared` itself (Cloudflare Tunnel edge connections, `tunnel list`, `tunnel create`, `tunnel delete`, `tunnel route dns`, and `tunnel login`). The plugin makes no telemetry or third-party HTTP calls.
- **Filesystem reads/writes**:
  - Reads non-secret routing keys (`tunnel`, `credentials-file`, `ingress`) from `~/.cloudflared/config.yml` and `system_config_path`.
  - Never reads `~/.cloudflared/cert.pem` or tunnel credentials JSON file contents; only checks existence via `noctalia.fileExists`.
  - Writes `permanent.json`, `quick-empty.yml`, `configs/<tunnel-id>.yml`, and `system-sync.yml` inside Noctalia's per-plugin data directory (`noctalia.pluginDataDir()`).
  - Writes `~/.cloudflared/config.yml` (creating a one-time `config.yml.bak` backup first) only when saving a share with **Sync to ~/.cloudflared/config.yml** enabled.
  - Removes `~/.cloudflared/cert.pem` only on confirmed **Logout**; removes `~/.cloudflared/<uuid>.json` (strict UUID validation) only on confirmed permanent Cloudflare tunnel deletion.
- **Performance**: Config YAML files are cached by `mtime:size` via `noctalia.fileInfo`, local credential checks are cached and invalidated on changes, `publish()` skips broadcasts when the state snapshot fingerprint is unchanged, `panel.luau` pauses re-renders while closed, `widget.luau` and `shortcut.luau` deduplicate renders, and temporary tunnel `journalctl` polling is capped at 30 attempts per start.
- **Compositor support**: Works on any Wayland compositor running Noctalia Shell v5+ with `plugin_api >= 42` and systemd user sessions.
