--!nonstrict
-- shortcut.luau — Control Center quick-toggle tile for Cloudflare Tunnel.

local STATE_KEY   = "cf_tunnel_state"
local COMMAND_KEY = "cf_tunnel_command"

local snapshot = nil
local cmdNonce = (function()
    local prev = noctalia.state.get(COMMAND_KEY)
    return type(prev) == "table" and (tonumber(prev._n) or 0) or 0
end)()

local function sendCommand(action)
    cmdNonce += 1
    noctalia.state.set(COMMAND_KEY, { action = action, _n = cmdNonce })
end

local lastSig = ""

local function render()
    local s = snapshot
    local enabled = s ~= nil and s.cloudflaredInstalled == true and not s.busy
    local live = (s and s.activeCount) or 0
    local active = s ~= nil and s.cloudflaredInstalled == true and live > 0
    local label = "CF Off"
    if s ~= nil and s.cloudflaredInstalled then
        if live == 1 and s.temporary and #s.temporary == 1 then
            label = "CF :" .. s.temporary[1].portStr
        elseif live > 0 then
            label = "CF " .. tostring(live) .. " live"
        end
    end
    local sig = tostring(enabled) .. "|" .. tostring(active) .. "|" .. label
    if sig == lastSig then
        return
    end
    lastSig = sig
    shortcut.setIcon("cloud-check", "cloud-off")
    shortcut.setEnabled(enabled)
    shortcut.setActive(active)
    shortcut.setLabel(label)
end

function onClick()
    sendCommand("toggle-primary")
end

function onRightClick()
    noctalia.togglePanel("aayushsigdel/cloudflare-tunnel:panel")
end

noctalia.state.watch(STATE_KEY, function(val)
    if type(val) == "table" then
        snapshot = val
        render()
    end
end)

snapshot = noctalia.state.get(STATE_KEY)
render()
