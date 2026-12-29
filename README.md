# Cloudflare Tunnel — Noctalia Shell Plugin

![Cloudflare Tunnel thumbnail](cloudflare-tunnel/thumbnail.webp)

A simple, Shipyard-inspired **Noctalia Shell v5+** plugin (`plugin_api = 42`, native Luau) for turning permanent and temporary Cloudflare Tunnels on and off directly from your desktop bar.

## Screenshots

| Permanent Tab | Temporary Tab |
| --- | --- |
| ![Permanent Tab](screenshots/permanent.png) | ![Temporary Tab](screenshots/temporary.png) |

## What You Need Installed

This plugin is a desktop UI wrapper — it does **not** bundle `cloudflared`.

### Always Required (even for Temporary Quick Tunnels)

- **Noctalia Shell v5+** (`plugin_api >= 42`).
- **`cloudflared`** on `PATH`:
  - **Arch Linux:** `sudo pacman -S cloudflared`
  - **Debian / Ubuntu:** install from Cloudflare's official `.deb` / apt repo
  - **Fedora:** install from Cloudflare's official `.rpm` repo
- **`systemd` user session** (`systemd-run`, `systemctl`, `journalctl`) — non-systemd distros (OpenRC, runit, etc.) are not supported.
- **`xdg-open`** (`xdg-utils`) — opens tunnel URLs and the Cloudflare dashboard in your browser.
- **Internet connection** — connects out to Cloudflare's edge. *(No Cloudflare account, domain, login, or `sudo` is needed for Temporary Quick Tunnels.)*

### Needed Only for Permanent Tunnels (Custom Domain)

- A **Cloudflare account** with a **domain managed by Cloudflare DNS**.
- A **web browser and terminal emulator** (`$TERMINAL` or Noctalia's default terminal) once to run `cloudflared tunnel login`.
- Local credentials file (`~/.cloudflared/<uuid>.json`) to start a tunnel on this PC (created automatically when you make a tunnel inside **New Permanent**).

### Optional

- **`ss`** (`iproute2`) — shows live `Listening` / `Closed` port badges.
- **`pkexec`** (`polkit`, with a polkit agent such as Noctalia's built-in agent) — only needed to start/stop, disable on boot, or sync config to the system-level `cloudflared.service`.
- **`install`** (`coreutils`, usually preinstalled) — used by **Sync to system**.

## Step-by-Step Guide

### 1. Install the Plugin

**Option A — Add as a Noctalia git source (recommended):**

```sh
noctalia msg plugins source add aayushsigdel git https://github.com/Aayush-Sigdel/cloudflare-tunnel
noctalia msg plugins enable aayushsigdel/cloudflare-tunnel
```

**Option B — Local symlink (development):**

```sh
git clone https://github.com/Aayush-Sigdel/cloudflare-tunnel.git
cd cloudflare-tunnel
./install.sh
noctalia msg plugins enable aayushsigdel/cloudflare-tunnel
```

Add **Cloudflare Tunnel** to your bar (**Settings → Bar → Add Widget**), add the Control Center toggle tile, or open the panel directly:

```sh
noctalia msg panel-toggle aayushsigdel/cloudflare-tunnel:panel
```

### 2. Share a Port Temporarily (No Login Needed)

1. Start your local server (for example on port `3000`).
2. Open the plugin panel and go to the **Temporary** tab.
3. Pick a preset port (`:3000`, `:5173`, `:8000`, `:8080`) or type any port, then click **Share Port**.
4. Wait a few seconds for your `https://*.trycloudflare.com` URL, then use **Open** or **Copy**.
5. Click **Stop** when you're done to close the tunnel. *(You can run multiple temporary ports at once.)*

### 3. Set Up a Permanent Tunnel (Custom Domain)

1. Go to the **Account** tab and click **Login (Web / CLI)**.
2. A terminal and browser window will open — sign in to Cloudflare and **pick the domain** you want to authorize (`~/.cloudflared/cert.pem` is created for that one domain).
3. Go to the **Permanent** tab and click **New Permanent**.
4. Fill in:
   - **Display name** (e.g. `API Server`)
   - **Public hostname** (e.g. `api.yourdomain.com`) — must belong to the domain you authorized in step 2
   - **Cloudflare tunnel** (pick an existing local tunnel or choose **+ Create new tunnel…**)
   - **Local port** (e.g. `3000`)
5. Leave **Create / update DNS CNAME record** turned on (and **Sync to `~/.cloudflared/config.yml`** if you want CLI parity — a one-time `config.yml.bak` backup is saved first), then click **Create Share**.
6. Use **Start**, **Stop**, **Open**, **Copy**, **Logs**, **Edit**, or **Remove** anytime.
   - To delete the tunnel from Cloudflare itself too, toggle **Also permanently delete tunnel from Cloudflare** inside the **Remove** dialog (or click **Delete** on any unassigned tunnel listed below).

> **Note about domains you don't manage:** Cloudflare blocks unauthorized DNS changes automatically, so you can't hijack someone else's domain. If you enter a hostname outside the single domain authorized in `~/.cloudflared/cert.pem`, **Create / update DNS CNAME record** fails with an error message (and you can remove the unused share/tunnel card). To auto-route a second domain you own, re-run **Login (Web / CLI)** and select that domain, or add the CNAME manually in the Cloudflare dashboard.

### 4. Stop an Always-On System Service (Optional)

If `cloudflared.service` is already running on boot and exposing a port continuously:

1. Open the **Account** tab → **System Service**.
2. Click **Stop system** and **Disable on boot** (polkit will prompt once).
3. From then on, start and stop tunnels on demand from the **Permanent** or **Temporary** tab with no password prompt.

## Documentation

See [`cloudflare-tunnel/README.md`](cloudflare-tunnel/README.md) for the plugin manifest reference, full settings table, IPC commands, and technical notes.

## License

[MIT](LICENSE)
