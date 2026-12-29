--!nonstrict
-- widget.luau — Shipyard-style minimal bar widget for Cloudflare Tunnel.

local STATE_KEY = "cf_tunnel_state"
local snapshot = noctalia.state.get(STATE_KEY)

local function formatLabel(s)
    local live = s.activeCount or 0
    if live == 0 then
        return ""
    end
    -- If exactly one temporary share is active, show its port; otherwise count.
    if live == 1 and s.temporary and #s.temporary == 1 then
        return ":" .. tostring(s.temporary[1].portStr)
    end
    return tostring(live)
end

local function buildTooltip(s)
    local lines = {}
    for _, p in ipairs(s.permanent or {}) do
        if p.running then
            table.insert(lines, {
                key = p.label,
                value = (p.runningVia == "system" and "System" or "User") .. " → " .. p.localUrl,
            })
        end
    end
    for _, t in ipairs(s.temporary or {}) do
        if t.active then
            table.insert(lines, {
                key = "Temp :" .. t.portStr,
                value = t.url ~= "" and t.url or "Starting…",
            })
        end
    end
    if #lines == 0 then
        return "Cloudflare Tunnel: 0 live (Left: Panel · Right: Toggle temp port)"
    end
    return lines
end

local lastSig = ""

local function render()
    local s = snapshot
    local glyphName = noctalia.getConfig("glyph") or "brand-cloudflare"
    local showLabel = noctalia.getConfig("show_label") ~= false
    local live = (s and s.activeCount) or 0
    local busy = s and s.busy == true
    local text = (showLabel and s ~= nil) and (busy and "…" or formatLabel(s)) or ""
    local tipKey = s ~= nil and (tostring(live) .. ":" .. tostring(s.updatedAt or 0)) or "init"
    local sig = table.concat({ glyphName, tostring(showLabel), tostring(live), tostring(busy), text, tipKey, tostring(barWidget.isVertical()) }, "|")
    if sig == lastSig then
        return
    end
    lastSig = sig

    local children = {
        ui.glyph({
            name = busy and "loader" or glyphName,
            size = 16,
            color = live > 0 and "primary" or (busy and "secondary" or "on_surface_variant"),
        }),
    }

    if text ~= "" then
        table.insert(children, ui.label({
            text = text,
            fontWeight = "bold",
            color = "on_surface",
        }))
    end

    local container = barWidget.isVertical() and ui.column or ui.row
    barWidget.render(container({ gap = 5, align = "center" }, children))
    if s ~= nil then
        barWidget.setTooltip(buildTooltip(s))
    else
        barWidget.setTooltip("Cloudflare Tunnel")
    end
end

noctalia.state.watch(STATE_KEY, function(val)
    if type(val) == "table" then
        snapshot = val
        render()
    end
end)

render()
