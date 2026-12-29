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

This plugin is a UI wrapper and does **not** bundle `cloudflared`.

### Always Required (including Temporary Quick Tunnels)

- **Noctalia Shell v5+** (`plugin_api >= 42`).
- **`cloudflared`** on `PATH` (for example `sudo pacman -S cloudflared` on Arch Linux, or Cloudflare's official `.deb`/`.rpm` packages).
- **`systemd` with an active user session** providing:
  - `systemd-run` — runs rootless transient tunnel units (`noctalia-cf-temp-<port>.service` and `noctalia-cf-perm-<id>.service`).
  - `systemctl` — checks status and stops units.
  - `journalctl` — extracts `*.trycloudflare.com` URLs and powers the in-panel logs viewer.
  *(Non-systemd init systems such as OpenRC or runit are not supported.)*
- **`xdg-open`** (`xdg-utils`) — opens tunnel URLs and the Cloudflare dashboard in your default browser.
- **Internet connection** — connects outbound to Cloudflare's edge (no Cloudflare account, domain, or login is needed for Temporary Quick Tunnels).

### Required Only for Permanent Tunnels

- A **Cloudflare account** and a **domain managed by Cloudflare DNS**.
- A **web browser and terminal emulator** (`$TERMINAL` or Noctalia's default terminal) once for **Login** (`cloudflared tunnel login`, which creates `~/.cloudflared/cert.pem`).
- A **local tunnel credentials JSON** (`~/.cloudflared/<uuid>.json`) to start a tunnel on this PC (created automatically via **New Permanent**). Unassigned tunnels without local credentials can still be viewed or permanently deleted.

### Optional

- **`ss`** (`iproute2`) — enables live `Listening` / `Closed` port badges.
- **`pkexec`** (`polkit`, with a polkit agent such as Noctalia's built-in agent) — only needed to control or sync config to the system-level `cloudflared.service`.
- **`install`** (`coreutils`, usually preinstalled) — used by **Sync to system** to copy `~/.cloudflared/config.yml` to `system_config_path`.

## Usage

### 1. Open the Panel

Add the **Cloudflare Tunnel** widget (`aayushsigdel/cloudflare-tunnel:bar`) from **Settings → Bar → Add Widget**, add the Control Center toggle tile (`aayushsigdel/cloudflare-tunnel:toggle`), or run:

```sh
noctalia msg panel-toggle aayushsigdel/cloudflare-tunnel:panel
```

- **Bar widget** (`bar`): left-click opens the floating panel (`760 × 560`), right-click toggles a temporary share on `default_port`, middle-click opens widget settings.
- **Control Center shortcut** (`toggle`): left-click toggles a temporary share on `default_port`, right-click opens the panel.

### 2. Share a Port Temporarily (No Login Needed)

1. Start your local app (for example on port `3000`).
2. Open the **Temporary** tab.
3. Choose a preset port (`:3000`, `:5173`, `:8000`, `:8080`) or type any port, then click **Share Port**.
4. Wait a few seconds for the `https://*.trycloudflare.com` URL and click **Open** or **Copy**.
5. Click **Stop** when finished. Multiple temporary ports can run at the same time, isolated from `~/.cloudflared/config.yml`.

### 3. Set Up a Permanent Tunnel (Custom Domain)

1. Open the **Account** tab and click **Login (Web / CLI)**.
2. Finish login in the terminal and browser, picking the **single domain (zone)** you want `~/.cloudflared/cert.pem` to authorize.
3. Open the **Permanent** tab and click **New Permanent**.
4. Enter a **Display name**, **Public hostname** (under the authorized domain), **Cloudflare tunnel** (existing local tunnel or **+ Create new tunnel…**), and **Local port**.
5. Keep **Create / update DNS CNAME record** enabled and click **Create Share**.
6. Manage routes with **Start / Stop**, **Open**, **Copy**, **Logs**, **Edit**, and **Remove** (toggle **Also permanently delete tunnel from Cloudflare** inside the confirmation dialog to delete the tunnel itself from Cloudflare, or click **Delete** on any unassigned tunnel listed under **Other tunnels in your account**).

> If you enter a domain not authorized by `~/.cloudflared/cert.pem`, Cloudflare rejects the DNS CNAME request and the plugin shows an error (you cannot hijack another account's domain). You'll just need to remove the unused share/tunnel card, or re-run **Login (Web / CLI)** for another domain you own.

### 4. Control an Existing System Service (Optional)

In the **Account** tab under **System Service**, click **Stop system** and **Disable on boot** (prompts once via `pkexec`) to switch from always-on boot exposure to rootless on-demand control.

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

- **Processes spawned**: `cloudflared`, `systemd-run`, `systemctl`, `journalctl`, `ss`, `xdg-open`, `install`, and `privilege_command` (only when explicitly clicking system service controls). All `noctalia.runAsync` calls use direct argv arrays (`plugin_api >= 24`) with no shell interpolation; `login` launches the static command `cloudflared tunnel login` via `noctalia.runInTerminal`.
- **Network access**: Only performed by `cloudflared` itself. The plugin makes no telemetry or third-party HTTP calls.
- **Filesystem reads/writes**:
  - Reads non-secret routing keys (`tunnel`, `credentials-file`, `ingress`) from `~/.cloudflared/config.yml` and `system_config_path`.
  - Never reads `~/.cloudflared/cert.pem` or tunnel credentials JSON contents (existence checks only).
  - Writes `permanent.json`, `quick-empty.yml`, `configs/<tunnel-id>.yml`, and `system-sync.yml` inside `noctalia.pluginDataDir()`.
  - Writes `~/.cloudflared/config.yml` (creating a one-time `config.yml.bak` backup first) when saving with **Sync to `~/.cloudflared/config.yml`** enabled, and removes `~/.cloudflared/config.yml` (backing it up first if needed) plus `~/.cloudflared/<uuid>.json` (strict UUID validation) on confirmed permanent tunnel deletion.
  - Note: `cloudflared tunnel delete` removes the tunnel from Cloudflare's dashboard, but any DNS CNAME records created earlier must be removed in Cloudflare DNS manually if no longer needed.
- **Compositor support**: Any Wayland compositor running Noctalia Shell v5+ (`plugin_api >= 42`) with a `systemd` user session.
