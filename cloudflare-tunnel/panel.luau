--!nonstrict
-- panel.luau — Shipyard-inspired floating UI for Cloudflare Tunnel.
-- Simple, spacious, declarative Noctalia v5 panel with:
--   * Permanent tab  — start/stop/open/copy/logs/edit/delete/create shares
--   * Temporary tab  — instant multi-port *.trycloudflare.com sharing
--   * Account tab    — login/logout, dashboard, config folder, system service

local STATE_KEY   = "cf_tunnel_state"
local COMMAND_KEY = "cf_tunnel_command"

local currentTab = "permanent"
local panelIsOpen = false
local searchQuery = ""
local tempPortInput = ""
local tempPortRev = 0
local tempPortSeeded = false
local editModal = nil
local editRev = 0
local confirmPending = nil
local cmdNonce = (function()
    local prev = noctalia.state.get(COMMAND_KEY)
    return type(prev) == "table" and (tonumber(prev._n) or 0) or 0
end)()

local render

local function tr(key, args)
    return noctalia.tr(key, args)
end

local function trim(s)
    if type(s) ~= "string" then
        return ""
    end
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function sendCommand(action, payload)
    cmdNonce += 1
    local cmd = { action = action, _n = cmdNonce }
    if type(payload) == "table" then
        for k, v in pairs(payload) do
            cmd[k] = v
        end
    end
    noctalia.state.set(COMMAND_KEY, cmd)
end

local function copyText(val)
    if type(val) == "string" and val ~= "" then
        noctalia.copyToClipboard(val, "text/plain")
        noctalia.notify("Cloudflare Tunnel", tr("copied", { value = val }))
    end
end

local function getSnapshot()
    return noctalia.state.get(STATE_KEY)
end

local function requestConfirm(kind, name, action, payload, snapshot, extra)
    local doConfirm = snapshot == nil or snapshot.confirmDestructive ~= false
    if not doConfirm and not (type(extra) == "table" and extra.alwaysConfirm) then
        sendCommand(action, payload)
        return
    end
    confirmPending = {
        kind = kind,
        name = name,
        action = action,
        payload = payload,
    }
    if type(extra) == "table" then
        for k, v in pairs(extra) do
            confirmPending[k] = v
        end
    end
    render()
end

local function requestDeleteRemote(tunnelId, name, connections)
    confirmPending = {
        kind = "delete_remote",
        name = name ~= "" and name or tunnelId,
        id = tunnelId,
        connections = tonumber(connections) or 0,
        force = false,
        action = "tunnel_delete",
        payload = {
            tunnelId = tunnelId,
            name = name ~= "" and name or tunnelId,
            force = false,
        },
    }
    render()
end

local function openCreateModal(snapshot)
    local tunnels = snapshot and snapshot.tunnels or {}
    local defaultTunnelId = ""
    local createNew = true
    for _, t in ipairs(tunnels) do
        if t.hasLocalCreds then
            defaultTunnelId = t.id
            createNew = false
            break
        end
    end
    editRev += 1
    editModal = {
        isEdit = false,
        id = "",
        label = "",
        tunnelId = defaultTunnelId,
        createNewTunnel = createNew,
        newTunnelName = "",
        hostname = "",
        port = tostring((snapshot and snapshot.defaultPort) or 3000),
        localUrl = "http://127.0.0.1:" .. tostring((snapshot and snapshot.defaultPort) or 3000),
        path = "",
        routeDns = true,
        syncConfig = (defaultTunnelId ~= "" and defaultTunnelId == (snapshot and snapshot.userConfigTunnel or "")),
        noTlsVerify = false,
        restartNow = true,
    }
    render()
end

local function openEditModal(share, snapshot)
    editRev += 1
    editModal = {
        isEdit = true,
        id = share.id,
        label = share.label or share.hostname or "",
        tunnelId = share.tunnelId or "",
        createNewTunnel = false,
        newTunnelName = "",
        hostname = share.hostname or "",
        port = share.port and tostring(share.port) or "",
        localUrl = share.localUrl or "http://127.0.0.1:3000",
        path = share.path or "",
        routeDns = false,
        syncConfig = (share.tunnelId ~= "" and share.tunnelId == (snapshot and snapshot.userConfigTunnel or "")),
        noTlsVerify = share.noTlsVerify == true,
        restartNow = true,
    }
    render()
end

-- ---------------------------------------------------------------------------
-- Shipyard-style UI primitives
-- ---------------------------------------------------------------------------

local function statusDot(color, tooltip)
    return ui.box({ width = 10, height = 10, radius = 5, fill = color, tooltip = tooltip })
end

local function pill(text, fillColor, textColor, tooltip)
    return ui.row({
        fill = fillColor,
        radius = 6,
        paddingH = 8,
        paddingV = 3,
        align = "center",
        justify = "center",
        tooltip = tooltip,
    }, {
        ui.label({ text = text, fontSize = 10, fontWeight = "medium", color = textColor }),
    })
end

-- ---------------------------------------------------------------------------
-- Modals: Logs, Confirm, Create / Edit Permanent
-- ---------------------------------------------------------------------------

local function renderLogsModal(snapshot)
    local text = snapshot.logsOutput or ""
    local displayText = text == "" and tr("logs.empty") or text
    return ui.column({ key = "modal-logs", flexGrow = 1, gap = 8, align = "stretch" }, {
        ui.row({ align = "center", justify = "space_between", gap = 8 }, {
            ui.label({
                text = tr("logs.title", { name = snapshot.logsTarget or "" }),
                fontWeight = "bold",
                fontSize = 14,
                color = "on_surface",
                flexGrow = 1,
                maxLines = 1,
            }),
            ui.button({
                key = "logs-close",
                text = tr("common.close"),
                glyph = "x",
                variant = "outline",
                controlSize = "sm",
                onClick = function()
                    sendCommand("clear_logs")
                end,
            }),
        }),
        ui.scroll({
            key = "modal-logs-scroll",
            flexGrow = 1,
            padding = 10,
            radius = 10,
            fill = "surface_container",
            align = "stretch",
        }, {
            ui.label({
                text = displayText,
                fontSize = 11,
                fontFamily = "monospace",
                color = "on_surface",
            }),
        }),
    })
end

local function renderConfirmModal(pending)
    local isRemoteDelete = pending.kind == "delete_remote"
    local isPermDelete = pending.kind == "delete_permanent"
    local canDeleteTunnel = isPermDelete and pending.tunnelId ~= nil and pending.tunnelId ~= "" and pending.loggedIn == true
    local willDeleteTunnel = isRemoteDelete or (canDeleteTunnel and pending.deleteTunnel == true)

    local msg = tr("confirm." .. pending.kind, { name = pending.name or "", id = pending.id or "" })
    local body = {
        ui.row({ gap = 8, align = "center" }, {
            ui.glyph({ name = "alert-triangle", size = 18, color = "error" }),
            ui.label({ text = tr("confirm.title"), fontWeight = "bold", fontSize = 15, color = "on_surface" }),
        }),
        ui.label({ text = msg, fontSize = 13, color = "on_surface_variant", maxLines = 4 }),
    }

    if canDeleteTunnel then
        table.insert(body, ui.row({ gap = 10, align = "center" }, {
            ui.toggle({
                key = "confirm-also-delete-tunnel",
                checked = pending.deleteTunnel == true,
                onChange = function(v)
                    pending.deleteTunnel = (v == "true")
                    pending.payload.deleteTunnel = pending.deleteTunnel
                    if not pending.deleteTunnel then
                        pending.force = false
                        pending.payload.force = false
                    end
                    render()
                end,
            }),
            ui.label({
                text = tr("confirm.also_delete_tunnel", {
                    tunnel = pending.tunnelName ~= "" and pending.tunnelName or pending.tunnelId,
                }),
                fontSize = 12,
                color = "on_surface",
            }),
        }))
        if pending.deleteTunnel == true and (pending.sharedCount or 1) > 1 then
            table.insert(body, ui.row({
                gap = 8,
                paddingH = 10,
                paddingV = 8,
                radius = 8,
                fill = "error_container/0.35",
                align = "center",
            }, {
                ui.glyph({ name = "alert-circle", size = 15, color = "error" }),
                ui.label({
                    text = tr("confirm.delete_shared_routes", { count = tostring(pending.sharedCount) }),
                    fontSize = 11,
                    color = "on_surface",
                    flexGrow = 1,
                    maxLines = 2,
                }),
            }))
        end
    end

    if willDeleteTunnel then
        if (pending.connections or 0) > 0 then
            table.insert(body, ui.row({
                gap = 8,
                paddingH = 10,
                paddingV = 8,
                radius = 8,
                fill = "error_container/0.35",
                align = "center",
            }, {
                ui.glyph({ name = "alert-circle", size = 15, color = "error" }),
                ui.label({
                    text = tr("confirm.delete_remote_conns", { count = tostring(pending.connections) }),
                    fontSize = 11,
                    color = "on_surface",
                    flexGrow = 1,
                    maxLines = 2,
                }),
            }))
        end
        table.insert(body, ui.row({ gap = 10, align = "center" }, {
            ui.toggle({
                key = "confirm-force-delete",
                checked = pending.force == true,
                onChange = function(v)
                    pending.force = (v == "true")
                    pending.payload.force = pending.force
                    render()
                end,
            }),
            ui.label({ text = tr("confirm.force_delete"), fontSize = 12, color = "on_surface" }),
        }))
    end

    table.insert(body, ui.row({ justify = "end", gap = 8 }, {
        ui.button({
            key = "confirm-no",
            text = tr("confirm.no"),
            variant = "outline",
            controlSize = "sm",
            onClick = function()
                confirmPending = nil
                render()
            end,
        }),
        ui.button({
            key = "confirm-yes",
            text = willDeleteTunnel and tr("confirm.yes_delete_remote") or tr("confirm.yes"),
            variant = "destructive",
            controlSize = "sm",
            onClick = function()
                local action = pending.action
                local payload = pending.payload
                confirmPending = nil
                sendCommand(action, payload)
                render()
            end,
        }),
    }))
    return ui.column({
        key = "modal-confirm",
        fill = "surface_container",
        radius = 14,
        padding = 20,
        gap = 14,
        align = "stretch",
    }, body)
end

local function renderEditModal(m, snapshot)
    local localTunnels = {}
    for _, t in ipairs(snapshot.tunnels or {}) do
        if t.hasLocalCreds then
            table.insert(localTunnels, t)
        end
    end

    local tunnelOpts = {}
    local selectedIdx = 0
    for i, t in ipairs(localTunnels) do
        table.insert(tunnelOpts, t.name .. " (" .. t.id:sub(1, 8) .. ")")
        if not m.createNewTunnel and t.id == m.tunnelId then
            selectedIdx = i - 1
        end
    end
    table.insert(tunnelOpts, tr("permanent.create_new_tunnel_opt"))
    local createOptIdx = #tunnelOpts - 1
    if m.createNewTunnel then
        selectedIdx = createOptIdx
    end

    local portPresetRow = {}
    for _, p in ipairs(snapshot.presetPorts or {}) do
        local ps = tostring(p)
        table.insert(portPresetRow, ui.button({
            key = "edit-preset-" .. ps,
            text = ":" .. ps,
            variant = (m.port == ps) and "secondary" or "outline",
            controlSize = "sm",
            fontSize = 11,
            onClick = function()
                m.port = ps
                local scheme, host, rest = (m.localUrl or ""):match("^(https?://)([^:/]+):?%d*(.*)$")
                if scheme ~= nil and host ~= nil then
                    m.localUrl = scheme .. host .. ":" .. ps .. (rest or "")
                else
                    m.localUrl = "http://127.0.0.1:" .. ps
                end
                editRev += 1
                render()
            end,
        }))
    end

    local fields = {
        ui.row({ gap = 10, align = "center" }, {
            ui.column({ gap = 4, flexGrow = 1 }, {
                ui.label({ text = tr("permanent.field_label"), fontSize = 11, color = "on_surface_variant" }),
                ui.input({
                    key = "edit-label-" .. tostring(editRev),
                    value = m.label,
                    placeholder = tr("permanent.field_label_ph"),
                    controlSize = "sm",
                    onChange = function(v) m.label = v end,
                }),
            }),
            ui.column({ gap = 4, flexGrow = 1 }, {
                ui.label({ text = tr("permanent.field_hostname"), fontSize = 11, color = "on_surface_variant" }),
                ui.input({
                    key = "edit-host-" .. tostring(editRev),
                    value = m.hostname,
                    placeholder = tr("permanent.field_hostname_ph"),
                    controlSize = "sm",
                    onChange = function(v) m.hostname = v end,
                }),
            }),
        }),
        ui.row({ gap = 10, align = "center" }, {
            ui.column({ gap = 4, flexGrow = 1 }, {
                ui.label({ text = tr("permanent.field_tunnel"), fontSize = 11, color = "on_surface_variant" }),
                ui.select({
                    key = "edit-tunnel-select",
                    options = tunnelOpts,
                    selectedIndex = selectedIdx,
                    controlSize = "sm",
                    onChange = function(idxStr)
                        local idx = tonumber(idxStr) or 0
                        if idx == createOptIdx then
                            m.createNewTunnel = true
                        else
                            m.createNewTunnel = false
                            local chosen = localTunnels[idx + 1]
                            if chosen ~= nil then
                                m.tunnelId = chosen.id
                            end
                        end
                        render()
                    end,
                }),
            }),
            ui.column({ gap = 4, width = 140 }, {
                ui.label({ text = tr("permanent.field_port"), fontSize = 11, color = "on_surface_variant" }),
                ui.input({
                    key = "edit-port-" .. tostring(editRev),
                    value = m.port,
                    placeholder = tr("permanent.field_port_ph"),
                    controlSize = "sm",
                    onChange = function(v) m.port = trim(v) end,
                }),
            }),
        }),
    }

    if m.createNewTunnel then
        table.insert(fields, ui.column({ gap = 4 }, {
            ui.label({ text = tr("permanent.field_new_tunnel_name"), fontSize = 11, color = "on_surface_variant" }),
            ui.input({
                key = "edit-new-tunnel-" .. tostring(editRev),
                value = m.newTunnelName,
                placeholder = tr("permanent.field_new_tunnel_ph"),
                controlSize = "sm",
                onChange = function(v) m.newTunnelName = trim(v) end,
            }),
        }))
    end

    table.insert(fields, ui.row({ gap = 6, align = "center" }, portPresetRow))

    table.insert(fields, ui.row({ gap = 10, align = "center" }, {
        ui.column({ gap = 4, flexGrow = 1 }, {
            ui.label({ text = tr("permanent.field_local_url"), fontSize = 11, color = "on_surface_variant" }),
            ui.input({
                key = "edit-url-" .. tostring(editRev),
                value = m.localUrl,
                placeholder = tr("permanent.field_local_url_ph"),
                controlSize = "sm",
                onChange = function(v) m.localUrl = trim(v) end,
            }),
        }),
        ui.column({ gap = 4, flexGrow = 1 }, {
            ui.label({ text = tr("permanent.field_path"), fontSize = 11, color = "on_surface_variant" }),
            ui.input({
                key = "edit-path-" .. tostring(editRev),
                value = m.path,
                placeholder = tr("permanent.field_path_ph"),
                controlSize = "sm",
                onChange = function(v) m.path = trim(v) end,
            }),
        }),
    }))

    local function toggleRow(key, label, checked, onChange)
        return ui.row({ gap = 10, align = "center" }, {
            ui.toggle({ key = key, checked = checked, onChange = onChange }),
            ui.label({ text = label, fontSize = 12, color = "on_surface" }),
        })
    end

    table.insert(fields, ui.column({ gap = 8, paddingV = 4 }, {
        toggleRow("edit-dns", tr("permanent.field_route_dns"), m.routeDns, function(v)
            m.routeDns = (v == "true")
            render()
        end),
        toggleRow("edit-sync", tr("permanent.field_sync_config"), m.syncConfig, function(v)
            m.syncConfig = (v == "true")
            render()
        end),
        toggleRow("edit-tls", tr("permanent.field_no_tls_verify"), m.noTlsVerify, function(v)
            m.noTlsVerify = (v == "true")
            render()
        end),
    }))

    if m.isEdit and m.tunnelId ~= "" then
        local conns = 0
        for _, t in ipairs(snapshot.tunnels or {}) do
            if t.id == m.tunnelId then
                conns = t.connections or 0
                break
            end
        end
        table.insert(fields, ui.separator({ spacing = 4 }))
        table.insert(fields, ui.row({ gap = 10, align = "center", justify = "space_between" }, {
            ui.label({
                text = tr("permanent.delete_from_cf_hint"),
                fontSize = 11,
                color = "on_surface_variant",
                flexGrow = 1,
            }),
            ui.button({
                key = "edit-delete-remote",
                text = tr("permanent.delete_from_cf"),
                glyph = "trash",
                variant = "destructive",
                controlSize = "sm",
                enabled = not snapshot.busy and snapshot.auth and snapshot.auth.loggedIn,
                onClick = function()
                    local tId = m.tunnelId
                    local tName = m.label ~= "" and m.label or tId
                    for _, t in ipairs(snapshot.tunnels or {}) do
                        if t.id == tId then
                            tName = t.name
                            break
                        end
                    end
                    editModal = nil
                    requestDeleteRemote(tId, tName, conns)
                end,
            }),
        }))
    end

    return ui.column({ key = "modal-edit", flexGrow = 1, gap = 10, align = "stretch" }, {
        ui.row({ align = "center", justify = "space_between", gap = 8 }, {
            ui.row({ align = "center", gap = 8 }, {
                ui.button({
                    key = "edit-back",
                    glyph = "arrow-left",
                    variant = "ghost",
                    controlSize = "sm",
                    onClick = function()
                        editModal = nil
                        render()
                    end,
                }),
                ui.label({
                    text = m.isEdit and tr("permanent.edit_title") or tr("permanent.create_title"),
                    fontWeight = "bold",
                    fontSize = 15,
                    color = "on_surface",
                }),
            }),
            ui.row({ gap = 8 }, {
                ui.button({
                    key = "edit-cancel",
                    text = tr("common.cancel"),
                    variant = "outline",
                    controlSize = "sm",
                    onClick = function()
                        editModal = nil
                        render()
                    end,
                }),
                ui.button({
                    key = "edit-save",
                    text = m.isEdit and tr("permanent.save_edit") or tr("permanent.save_create"),
                    glyph = "device-floppy",
                    variant = "primary",
                    controlSize = "sm",
                    enabled = not snapshot.busy,
                    onClick = function()
                        local payload = {
                            id = m.isEdit and m.id or "",
                            label = m.label,
                            tunnelId = m.tunnelId,
                            createNewTunnel = m.createNewTunnel,
                            newTunnelName = m.newTunnelName,
                            hostname = m.hostname,
                            port = m.port,
                            localUrl = m.localUrl,
                            path = m.path,
                            routeDns = m.routeDns,
                            syncConfig = m.syncConfig,
                            noTlsVerify = m.noTlsVerify,
                            restartNow = m.restartNow,
                        }
                        editModal = nil
                        sendCommand("perm_save", payload)
                        render()
                    end,
                }),
            }),
        }),
        ui.scroll({
            key = "edit-scroll",
            flexGrow = 1,
            gap = 10,
            padding = 14,
            radius = 12,
            fill = "surface_container",
            align = "stretch",
        }, fields),
    })
end

-- ---------------------------------------------------------------------------
-- Tab: Permanent Port Shares
-- ---------------------------------------------------------------------------

local function renderPermanentTab(snapshot)
    local all = snapshot.permanent or {}
    local remotes = snapshot.remoteTunnels or {}
    local q = string.lower(trim(searchQuery))

    local visible = {}
    for _, s in ipairs(all) do
        local match = q == ""
            or string.lower(s.label or ""):find(q, 1, true)
            or string.lower(s.hostname or ""):find(q, 1, true)
            or string.lower(s.tunnelName or ""):find(q, 1, true)
            or string.lower(s.localUrl or ""):find(q, 1, true)
        if match then
            table.insert(visible, s)
        end
    end

    local toolbar = ui.row({ key = "perm-toolbar", align = "center", gap = 8, paddingV = 2 }, {
        ui.input({
            key = "perm-search",
            placeholder = tr("permanent.search_placeholder"),
            value = searchQuery,
            controlSize = "sm",
            flexGrow = 1,
            onChange = function(v)
                searchQuery = v
                render()
            end,
        }),
        ui.label({
            text = tr("permanent.count", { count = tostring(#all) }),
            fontSize = 11,
            color = "on_surface_variant",
        }),
        ui.button({
            key = "perm-new-btn",
            text = tr("permanent.new_btn"),
            glyph = "plus",
            variant = "primary",
            controlSize = "sm",
            enabled = snapshot.cloudflaredInstalled and not snapshot.busy,
            onClick = function()
                openCreateModal(snapshot)
            end,
        }),
    })

    local children = { toolbar }

    -- Friendly notice when system cloudflared.service is enabled on boot.
    if snapshot.system and snapshot.system.installed and snapshot.system.active and snapshot.system.enabled then
        table.insert(children, ui.row({
            key = "perm-sys-notice",
            fill = "error_container/0.3",
            radius = 10,
            paddingH = 12,
            paddingV = 8,
            align = "center",
            gap = 8,
        }, {
            ui.glyph({ name = "alert-triangle", size = 15, color = "error" }),
            ui.label({
                text = tr("permanent.sys_boot_banner", { unit = snapshot.system.unit }),
                fontSize = 11,
                color = "on_surface",
                flexGrow = 1,
                maxLines = 2,
            }),
            ui.button({
                key = "perm-disable-boot",
                text = tr("permanent.disable_boot"),
                variant = "outline",
                controlSize = "sm",
                enabled = not snapshot.busy,
                onClick = function()
                    sendCommand("sys_disable_boot")
                end,
            }),
        }))
    end

    if #all == 0 and #remotes == 0 then
        table.insert(children, ui.column({
            align = "center",
            justify = "center",
            gap = 10,
            padding = 36,
            flexGrow = 1,
        }, {
            ui.glyph({ name = "server", size = 38, color = "on_surface_variant" }),
            ui.label({ text = tr("permanent.empty"), fontWeight = "semibold", color = "on_surface" }),
            ui.label({ text = tr("permanent.empty_hint"), fontSize = 12, color = "on_surface_variant" }),
            ui.button({
                key = "perm-empty-new",
                text = tr("permanent.new_btn"),
                glyph = "plus",
                variant = "primary",
                controlSize = "sm",
                onClick = function()
                    openCreateModal(snapshot)
                end,
            }),
        }))
        return ui.column({ key = "tab-permanent-empty", flexGrow = 1, gap = 8, align = "stretch" }, children)
    end

    if #visible == 0 and q ~= "" then
        table.insert(children, ui.column({
            align = "center",
            justify = "center",
            gap = 10,
            padding = 32,
            flexGrow = 1,
        }, {
            ui.glyph({ name = "search", size = 34, color = "on_surface_variant" }),
            ui.label({ text = tr("permanent.no_search_results", { query = searchQuery }), color = "on_surface_variant" }),
            ui.button({
                text = tr("common.clear"),
                glyph = "x",
                variant = "ghost",
                controlSize = "sm",
                onClick = function()
                    searchQuery = ""
                    render()
                end,
            }),
        }))
        return ui.column({ key = "tab-permanent-no-match", flexGrow = 1, gap = 8, align = "stretch" }, children)
    end

    local rows = {}
    for _, s in ipairs(visible) do
        local isRunning = s.running == true
        local publicUrl = "https://" .. s.hostname
        local titleRow = {
            ui.label({ text = s.label, fontWeight = "bold", fontSize = 13, color = "on_surface", maxLines = 1 }),
        }
        if s.tunnelName ~= "" then
            table.insert(titleRow, pill(s.tunnelName, "surface_container_highest", "on_surface_variant"))
        end
        if isRunning then
            local modeLabel = s.runningVia == "system" and tr("common.system") or tr("common.user")
            table.insert(titleRow, pill(modeLabel, "primary/0.2", "primary"))
            if s.runningVia == "system" and s.systemBootEnabled then
                table.insert(titleRow, pill(tr("common.on_boot"), "tertiary/0.2", "tertiary"))
            end
        elseif not s.hasLocalCreds then
            table.insert(titleRow, pill(tr("common.remote"), "error/0.15", "error", tr("permanent.creds_missing")))
        end

        local subtitle = s.hostname .. "  →  " .. s.localUrl
        if s.sharedCount and s.sharedCount > 1 then
            subtitle = subtitle .. "  ·  " .. tr("permanent.shared_tunnel_note", {
                tunnel = s.tunnelName,
                count = tostring(s.sharedCount),
            })
        end

        local actionRow = {
            isRunning
                and ui.button({
                    key = "perm-stop-" .. s.id,
                    text = tr("common.stop"),
                    glyph = "player-stop",
                    variant = "outline",
                    controlSize = "sm",
                    enabled = not snapshot.busy,
                    onClick = function()
                        if s.runningVia == "system" then
                            requestConfirm("stop_system", s.unit, "perm_stop", { id = s.id }, snapshot)
                        else
                            sendCommand("perm_stop", { id = s.id })
                        end
                    end,
                })
                or ui.button({
                    key = "perm-start-" .. s.id,
                    text = tr("common.start"),
                    glyph = "player-play",
                    variant = "primary",
                    controlSize = "sm",
                    enabled = not snapshot.busy and s.hasLocalCreds,
                    onClick = function()
                        sendCommand("perm_start", { id = s.id })
                    end,
                }),
            ui.button({
                key = "perm-open-" .. s.id,
                glyph = "external-link",
                variant = "outline",
                controlSize = "sm",
                tooltip = tr("common.open") .. " " .. publicUrl,
                onClick = function()
                    sendCommand("open_url", { url = publicUrl })
                end,
            }),
            ui.button({
                key = "perm-copy-" .. s.id,
                glyph = "copy",
                variant = "outline",
                controlSize = "sm",
                tooltip = tr("common.copy") .. " " .. publicUrl,
                onClick = function()
                    copyText(publicUrl)
                end,
            }),
            ui.button({
                key = "perm-logs-" .. s.id,
                glyph = "file-text",
                variant = "outline",
                controlSize = "sm",
                tooltip = tr("common.logs"),
                onClick = function()
                    sendCommand("view_logs", {
                        unit = s.unit,
                        isSystem = s.runningVia == "system",
                        label = s.label,
                    })
                end,
            }),
            ui.button({
                key = "perm-edit-" .. s.id,
                text = tr("common.edit"),
                glyph = "edit",
                variant = "outline",
                controlSize = "sm",
                enabled = not snapshot.busy,
                onClick = function()
                    openEditModal(s, snapshot)
                end,
            }),
            ui.spacer({ flexGrow = 1 }),
            ui.button({
                key = "perm-del-" .. s.id,
                glyph = "trash",
                variant = "destructive",
                controlSize = "sm",
                tooltip = tr("common.delete"),
                enabled = not snapshot.busy,
                onClick = function()
                    requestConfirm(
                        "delete_permanent",
                        s.label,
                        "perm_delete",
                        { id = s.id, deleteTunnel = false, force = false },
                        snapshot,
                        {
                            tunnelId = s.tunnelId,
                            tunnelName = s.tunnelName,
                            connections = s.connections or 0,
                            sharedCount = s.sharedCount or 1,
                            loggedIn = snapshot.auth and snapshot.auth.loggedIn or false,
                            deleteTunnel = false,
                            force = false,
                        }
                    )
                end,
            }),
        }

        local rightPills = {}
        if s.port ~= nil then
            table.insert(rightPills, pill(":" .. tostring(s.port), "surface_container_highest", "on_surface"))
            table.insert(rightPills, pill(
                s.listening and tr("common.listening") or tr("common.closed"),
                s.listening and "primary/0.15" or "surface_container_highest",
                s.listening and "primary" or "on_surface_variant"
            ))
        end

        table.insert(rows, ui.column({
            key = "perm-card-" .. s.id,
            fill = "surface_container",
            radius = 12,
            padding = 12,
            gap = 8,
            align = "stretch",
        }, {
            ui.row({ align = "center", justify = "space_between", gap = 10 }, {
                ui.row({ align = "center", gap = 10, flexGrow = 1 }, {
                    statusDot(
                        isRunning and "primary" or "on_surface_variant/0.45",
                        isRunning and tr("common.running") or tr("common.stopped")
                    ),
                    ui.column({ gap = 2, flexGrow = 1 }, {
                        ui.row({ align = "center", gap = 6 }, titleRow),
                        ui.label({
                            text = subtitle,
                            fontSize = 11,
                            color = "on_surface_variant",
                            maxLines = 1,
                        }),
                    }),
                }),
                ui.row({ align = "center", gap = 6 }, rightPills),
            }),
            ui.row({ align = "center", gap = 6 }, actionRow),
        }))
    end

    -- Remote-only account tunnels (informational, no local credentials).
    if #remotes > 0 and q == "" then
        table.insert(rows, ui.row({ key = "remote-hdr", paddingV = 6, align = "center", gap = 8 }, {
            ui.label({
                text = tr("permanent.remote_section"),
                fontSize = 11,
                fontWeight = "semibold",
                color = "on_surface_variant",
            }),
        }))
        for _, rt in ipairs(remotes) do
            table.insert(rows, ui.row({
                key = "remote-" .. rt.id,
                fill = "surface_container/0.6",
                radius = 10,
                paddingH = 12,
                paddingV = 8,
                align = "center",
                justify = "space_between",
                gap = 8,
            }, {
                ui.row({ align = "center", gap = 8, flexGrow = 1 }, {
                    statusDot(
                        rt.connections > 0 and "primary" or "on_surface_variant/0.4",
                        rt.connections > 0 and tr("common.running") or tr("common.stopped")
                    ),
                    ui.label({ text = rt.name, fontSize = 12, fontWeight = "medium", color = "on_surface" }),
                    ui.label({ text = rt.id:sub(1, 8), fontSize = 10, color = "on_surface_variant" }),
                }),
                ui.row({ align = "center", gap = 6 }, {
                    rt.hasLocalCreds
                        and pill(tr("common.local"), "primary/0.15", "primary", tr("permanent.creds_local"))
                        or pill(tr("common.remote"), "surface_container_highest", "on_surface_variant", tr("permanent.creds_missing")),
                    ui.button({
                        key = "remote-del-" .. rt.id,
                        text = tr("permanent.delete_remote_btn"),
                        glyph = "trash",
                        variant = "destructive",
                        controlSize = "sm",
                        tooltip = tr("permanent.delete_remote_tip"),
                        enabled = not snapshot.busy and snapshot.auth and snapshot.auth.loggedIn,
                        onClick = function()
                            requestDeleteRemote(rt.id, rt.name, rt.connections)
                        end,
                    }),
                }),
            }))
        end
    end

    table.insert(children, ui.scroll({ key = "perm-scroll", flexGrow = 1, gap = 8, align = "stretch" }, rows))
    return ui.column({ key = "tab-permanent", flexGrow = 1, gap = 8, align = "stretch" }, children)
end

-- ---------------------------------------------------------------------------
-- Tab: Temporary Port Sharing
-- ---------------------------------------------------------------------------

local function renderTemporaryTab(snapshot)
    local temps = snapshot.temporary or {}

    local presetButtons = {}
    for _, p in ipairs(snapshot.presetPorts or {}) do
        local ps = tostring(p)
        table.insert(presetButtons, ui.button({
            key = "tmp-preset-" .. ps,
            text = ":" .. ps,
            variant = (tempPortInput == ps) and "secondary" or "outline",
            controlSize = "sm",
            fontSize = 11,
            onClick = function()
                tempPortInput = ps
                tempPortRev += 1
                render()
            end,
        }))
    end

    local toolbar = ui.row({ key = "tmp-toolbar", align = "center", gap = 8, paddingV = 2 }, {
        ui.label({ text = tr("temporary.port_label"), fontSize = 12, color = "on_surface_variant" }),
        ui.input({
            key = "tmp-port-input-" .. tostring(tempPortRev),
            value = tempPortInput,
            placeholder = tr("temporary.port_ph"),
            controlSize = "sm",
            width = 104,
            onChange = function(v)
                tempPortInput = trim(v)
            end,
            onSubmit = function(v)
                tempPortInput = trim(v)
                sendCommand("temp_start", { port = tempPortInput })
            end,
        }),
        ui.row({ gap = 4, align = "center" }, presetButtons),
        ui.spacer({ flexGrow = 1 }),
        ui.button({
            key = "tmp-share-btn",
            text = tr("temporary.share_btn"),
            glyph = "plus",
            variant = "primary",
            controlSize = "sm",
            enabled = snapshot.cloudflaredInstalled and not snapshot.busy,
            onClick = function()
                sendCommand("temp_start", { port = tempPortInput })
            end,
        }),
    })

    local children = { toolbar }

    if #temps == 0 then
        table.insert(children, ui.column({
            align = "center",
            justify = "center",
            gap = 10,
            padding = 40,
            flexGrow = 1,
        }, {
            ui.glyph({ name = "bolt", size = 38, color = "on_surface_variant" }),
            ui.label({ text = tr("temporary.empty"), fontWeight = "semibold", color = "on_surface" }),
            ui.label({ text = tr("temporary.empty_hint"), fontSize = 12, color = "on_surface_variant" }),
        }))
        return ui.column({ key = "tab-temp-empty", flexGrow = 1, gap = 8, align = "stretch" }, children)
    end

    local rows = {}
    for _, t in ipairs(temps) do
        local hasUrl = t.url ~= nil and t.url ~= ""
        local subtitle = hasUrl and t.url or (t.starting and tr("temporary.waiting_url") or tr("temporary.no_url"))

        table.insert(rows, ui.column({
            key = "tmp-card-" .. t.portStr,
            fill = "surface_container",
            radius = 12,
            padding = 12,
            gap = 8,
            align = "stretch",
        }, {
            ui.row({ align = "center", justify = "space_between", gap = 10 }, {
                ui.row({ align = "center", gap = 10, flexGrow = 1 }, {
                    statusDot(hasUrl and "primary" or "secondary", hasUrl and tr("common.running") or tr("common.starting")),
                    ui.column({ gap = 2, flexGrow = 1 }, {
                        ui.row({ align = "center", gap = 6 }, {
                            ui.label({ text = "Port :" .. t.portStr, fontWeight = "bold", fontSize = 13, color = "on_surface" }),
                            pill(tr("temporary.pill"), "primary/0.15", "primary"),
                            pill(
                                t.listening and tr("common.listening") or tr("common.closed"),
                                t.listening and "primary/0.15" or "surface_container_highest",
                                t.listening and "primary" or "on_surface_variant"
                            ),
                        }),
                        ui.label({
                            text = subtitle,
                            fontSize = 11,
                            color = hasUrl and "primary" or "on_surface_variant",
                            maxLines = 1,
                        }),
                    }),
                }),
                ui.row({ align = "center", gap = 6 }, {
                    ui.button({
                        key = "tmp-stop-" .. t.portStr,
                        text = tr("common.stop"),
                        glyph = "player-stop",
                        variant = "outline",
                        controlSize = "sm",
                        enabled = not snapshot.busy,
                        onClick = function()
                            sendCommand("temp_stop", { port = t.portStr })
                        end,
                    }),
                    ui.button({
                        key = "tmp-open-" .. t.portStr,
                        glyph = "external-link",
                        variant = "outline",
                        controlSize = "sm",
                        enabled = hasUrl,
                        tooltip = tr("common.open"),
                        onClick = function()
                            sendCommand("open_url", { url = t.url })
                        end,
                    }),
                    ui.button({
                        key = "tmp-copy-" .. t.portStr,
                        glyph = "copy",
                        variant = "outline",
                        controlSize = "sm",
                        enabled = hasUrl,
                        tooltip = tr("common.copy"),
                        onClick = function()
                            copyText(t.url)
                        end,
                    }),
                    ui.button({
                        key = "tmp-logs-" .. t.portStr,
                        glyph = "file-text",
                        variant = "outline",
                        controlSize = "sm",
                        tooltip = tr("common.logs"),
                        onClick = function()
                            sendCommand("view_logs", {
                                unit = t.unit,
                                isSystem = false,
                                label = "Temporary :" .. t.portStr,
                            })
                        end,
                    }),
                }),
            }),
        }))
    end

    table.insert(children, ui.scroll({ key = "tmp-scroll", flexGrow = 1, gap = 8, align = "stretch" }, rows))
    return ui.column({ key = "tab-temporary", flexGrow = 1, gap = 8, align = "stretch" }, children)
end

-- ---------------------------------------------------------------------------
-- Tab: Account & System Service
-- ---------------------------------------------------------------------------

local function renderAccountTab(snapshot)
    local loggedIn = snapshot.auth and snapshot.auth.loggedIn
    local sys = snapshot.system or {}

    local authCard = ui.column({
        key = "acc-auth-card",
        fill = "surface_container",
        radius = 12,
        padding = 14,
        gap = 10,
        align = "stretch",
    }, {
        ui.row({ align = "center", gap = 10 }, {
            ui.glyph({ name = loggedIn and "shield-check" or "key", size = 18, color = loggedIn and "primary" or "on_surface_variant" }),
            ui.column({ gap = 2, flexGrow = 1 }, {
                ui.label({ text = tr("account.auth_title"), fontSize = 13, fontWeight = "bold", color = "on_surface" }),
                ui.label({
                    text = loggedIn
                        and tr("account.auth_signed_in", { count = tostring(#(snapshot.tunnels or {})) })
                        or tr("account.auth_signed_out"),
                    fontSize = 11,
                    color = "on_surface_variant",
                }),
            }),
            pill(
                loggedIn and tr("header.signed_in") or tr("header.signed_out"),
                loggedIn and "primary/0.2" or "surface_container_highest",
                loggedIn and "primary" or "on_surface_variant"
            ),
        }),
        ui.row({ gap = 8, align = "center" }, {
            ui.button({
                key = "acc-login",
                text = tr("account.login_btn"),
                glyph = "login-2",
                variant = loggedIn and "outline" or "primary",
                controlSize = "sm",
                onClick = function()
                    sendCommand("login")
                end,
            }),
            ui.button({
                key = "acc-dash",
                text = tr("account.dashboard_btn"),
                glyph = "external-link",
                variant = "outline",
                controlSize = "sm",
                onClick = function()
                    sendCommand("open_dashboard")
                end,
            }),
            ui.button({
                key = "acc-dir",
                text = tr("account.config_dir_btn"),
                glyph = "folder",
                variant = "outline",
                controlSize = "sm",
                onClick = function()
                    sendCommand("open_config_dir")
                end,
            }),
            ui.spacer({ flexGrow = 1 }),
            loggedIn and ui.button({
                key = "acc-logout",
                text = tr("account.logout_btn"),
                glyph = "logout-2",
                variant = "destructive",
                controlSize = "sm",
                onClick = function()
                    requestConfirm("logout", "cert.pem", "logout", {}, snapshot)
                end,
            }) or nil,
        }),
    })

    local sysChildren = {
        ui.row({ align = "center", gap = 10 }, {
            ui.glyph({ name = sys.active and "server-bolt" or "server", size = 18, color = sys.active and "primary" or "on_surface_variant" }),
            ui.column({ gap = 2, flexGrow = 1 }, {
                ui.label({ text = tr("account.sys_title") .. " — " .. (sys.unit or "cloudflared.service"), fontSize = 13, fontWeight = "bold", color = "on_surface" }),
                ui.label({
                    text = sys.installed
                        and (sys.route ~= "" and tr("account.sys_route", { route = sys.route }) or (sys.configPath or ""))
                        or tr("account.sys_not_found", { unit = sys.unit or "cloudflared.service" }),
                    fontSize = 11,
                    color = "on_surface_variant",
                }),
            }),
        }),
    }

    if sys.installed then
        table.insert(sysChildren, ui.row({ gap = 6, align = "center" }, {
            pill(
                sys.active and tr("common.running") or tr("common.stopped"),
                sys.active and "primary/0.2" or "surface_container_highest",
                sys.active and "primary" or "on_surface_variant"
            ),
            pill(
                sys.enabled and tr("common.on_boot") or tr("common.manual"),
                sys.enabled and "tertiary/0.2" or "surface_container_highest",
                sys.enabled and "tertiary" or "on_surface_variant"
            ),
        }))
        table.insert(sysChildren, ui.row({ gap = 8, align = "center" }, {
            sys.active
                and ui.button({
                    key = "sys-stop",
                    text = tr("permanent.stop_sys"),
                    glyph = "player-stop",
                    variant = "outline",
                    controlSize = "sm",
                    enabled = not snapshot.busy,
                    onClick = function()
                        requestConfirm("stop_system", sys.unit, "sys_stop", {}, snapshot)
                    end,
                })
                or ui.button({
                    key = "sys-start",
                    text = tr("permanent.start_sys"),
                    glyph = "player-play",
                    variant = "primary",
                    controlSize = "sm",
                    enabled = not snapshot.busy,
                    onClick = function()
                        sendCommand("sys_start")
                    end,
                }),
            ui.button({
                key = "sys-boot",
                text = sys.enabled and tr("permanent.disable_boot") or tr("permanent.enable_boot"),
                glyph = sys.enabled and "power" or "bolt",
                variant = "outline",
                controlSize = "sm",
                enabled = not snapshot.busy,
                onClick = function()
                    sendCommand(sys.enabled and "sys_disable_boot" or "sys_enable_boot")
                end,
            }),
            ui.button({
                key = "sys-sync",
                text = tr("permanent.sync_sys"),
                glyph = "upload",
                variant = "outline",
                controlSize = "sm",
                enabled = not snapshot.busy,
                onClick = function()
                    sendCommand("sys_sync")
                end,
            }),
            ui.button({
                key = "sys-logs",
                text = tr("common.logs"),
                glyph = "file-text",
                variant = "outline",
                controlSize = "sm",
                onClick = function()
                    sendCommand("view_logs", {
                        unit = sys.unit,
                        isSystem = true,
                        label = sys.unit,
                    })
                end,
            }),
        }))
    end

    local sysCard = ui.column({
        key = "acc-sys-card",
        fill = "surface_container",
        radius = 12,
        padding = 14,
        gap = 10,
        align = "stretch",
    }, sysChildren)

    return ui.column({ key = "tab-account", flexGrow = 1, gap = 10, align = "stretch" }, {
        authCard,
        sysCard,
    })
end

-- ---------------------------------------------------------------------------
-- Master Render (Shipyard-style Header + Tabs + Body)
-- ---------------------------------------------------------------------------

function render()
    local snapshot = getSnapshot()
    if snapshot == nil then
        panel.render(ui.column({ flexGrow = 1, padding = 16, gap = 10, align = "center", justify = "center" }, {
            ui.glyph({ name = "brand-cloudflare", size = 32, color = "primary" }),
            ui.label({ text = tr("loading"), color = "on_surface_variant" }),
        }))
        return
    end

    if not tempPortSeeded then
        tempPortSeeded = true
        tempPortInput = tostring(snapshot.defaultPort or 3000)
        tempPortRev += 1
    end

    local liveCount = snapshot.activeCount or 0
    local loggedIn = snapshot.auth and snapshot.auth.loggedIn

    local header = ui.row({ key = "panel-header", align = "center", justify = "space_between", gap = 8 }, {
        ui.row({ align = "center", gap = 8, flexGrow = 1 }, {
            ui.glyph({ name = "brand-cloudflare", size = 20, color = "primary" }),
            ui.label({ text = tr("title"), fontSize = 15, fontWeight = "bold", color = "on_surface" }),
            pill(
                liveCount > 0 and tr("header.live", { count = tostring(liveCount) }) or tr("header.idle"),
                liveCount > 0 and "primary/0.2" or "surface_container_highest",
                liveCount > 0 and "primary" or "on_surface_variant"
            ),
            pill(
                loggedIn and tr("header.signed_in") or tr("header.signed_out"),
                loggedIn and "surface_container_highest" or "error/0.15",
                loggedIn and "on_surface_variant" or "error"
            ),
        }),
        ui.row({ align = "center", gap = 6 }, {
            ui.button({
                key = "hdr-refresh",
                text = tr("header.refresh"),
                glyph = snapshot.busy and "loader" or "refresh",
                variant = "outline",
                controlSize = "sm",
                enabled = not snapshot.busy,
                onClick = function()
                    sendCommand("refresh")
                end,
            }),
            ui.button({
                key = "hdr-settings",
                glyph = "settings",
                variant = "ghost",
                controlSize = "sm",
                tooltip = tr("header.settings"),
                onClick = function()
                    noctalia.openSettings()
                end,
            }),
            ui.button({
                key = "hdr-close",
                glyph = "x",
                variant = "ghost",
                controlSize = "sm",
                tooltip = tr("header.close"),
                onClick = function()
                    panel.close()
                end,
            }),
        }),
    })

    local tabs = {
        { id = "permanent", label = tr("tabs.permanent"), glyph = "server" },
        { id = "temporary", label = tr("tabs.temporary"), glyph = "bolt" },
        { id = "account",   label = tr("tabs.account"),   glyph = "key" },
    }
    local tabButtons = {}
    for _, t in ipairs(tabs) do
        local selected = (currentTab == t.id) and editModal == nil and confirmPending == nil and snapshot.logsOutput == nil
        table.insert(tabButtons, ui.button({
            key = "tab-" .. t.id,
            text = t.label,
            glyph = t.glyph,
            variant = selected and "primary" or "ghost",
            controlSize = "sm",
            onClick = function()
                currentTab = t.id
                editModal = nil
                confirmPending = nil
                if snapshot.logsOutput ~= nil then
                    sendCommand("clear_logs")
                end
                render()
            end,
        }))
    end

    local body
    if snapshot.logsOutput ~= nil then
        body = renderLogsModal(snapshot)
    elseif confirmPending ~= nil then
        body = renderConfirmModal(confirmPending)
    elseif editModal ~= nil then
        body = renderEditModal(editModal, snapshot)
    elseif currentTab == "temporary" then
        body = renderTemporaryTab(snapshot)
    elseif currentTab == "account" then
        body = renderAccountTab(snapshot)
    else
        body = renderPermanentTab(snapshot)
    end

    local main = { header }

    if not snapshot.cloudflaredInstalled then
        table.insert(main, ui.row({
            fill = "error/0.15",
            radius = 10,
            paddingH = 12,
            paddingV = 8,
            align = "center",
            gap = 8,
        }, {
            ui.glyph({ name = "alert-triangle", size = 16, color = "error" }),
            ui.label({ text = tr("no_cloudflared"), fontSize = 12, color = "error", flexGrow = 1 }),
        }))
    end

    if snapshot.error ~= nil and snapshot.error ~= "" then
        table.insert(main, ui.row({
            fill = "error/0.15",
            radius = 10,
            paddingH = 12,
            paddingV = 8,
            align = "center",
            gap = 8,
        }, {
            ui.glyph({ name = "alert-circle", size = 15, color = "error" }),
            ui.label({ text = snapshot.error, fontSize = 11, color = "error", flexGrow = 1, maxLines = 2 }),
            ui.button({
                key = "err-dismiss",
                glyph = "x",
                variant = "ghost",
                controlSize = "sm",
                tooltip = tr("common.dismiss"),
                onClick = function()
                    sendCommand("dismiss_error")
                end,
            }),
        }))
    end

    table.insert(main, ui.row({ key = "panel-tabs", align = "center", gap = 4 }, tabButtons))
    table.insert(main, body)

    panel.render(ui.column({ key = "panel-root", flexGrow = 1, gap = 10, padding = 14, align = "stretch" }, main))
end

function onOpen(context)
    panelIsOpen = true
    confirmPending = nil
    editModal = nil
    local ctx = tostring(context or "")
    if ctx == "temporary" or ctx == "temp" then
        currentTab = "temporary"
    elseif ctx == "account" then
        currentTab = "account"
    elseif ctx == "permanent" then
        currentTab = "permanent"
    end
    sendCommand("refresh")
    render()
end

function onClose()
    panelIsOpen = false
end

noctalia.state.watch(STATE_KEY, function()
    if panelIsOpen then
        render()
    end
end)

render()
