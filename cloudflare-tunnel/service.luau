--!nonstrict
-- service.luau — backend controller for Cloudflare Tunnel (v0.2.0).
--
-- Manages:
-- * Multiple permanent port shares (persisted in pluginDataDir/permanent.json,
--   auto-imported from ~/.cloudflared/config.yml, optionally synced back).
-- * Multiple simultaneous temporary port shares (noctalia-cf-temp-<port>.service).
-- * System service (cloudflared.service) start/stop/enable/disable/sync/logs.
-- * Cloudflare CLI login/logout, tunnel creation, and DNS CNAME routing.
-- * Live logs viewer via journalctl.
--
-- All subprocesses run via direct argv (plugin_api >= 24). Never reads cert.pem
-- or tunnel credentials JSON contents.

local STATE_KEY   = "cf_tunnel_state"
local COMMAND_KEY = "cf_tunnel_command"

local DASHBOARD_URL = "https://one.dash.cloudflare.com"
local CLOUDFLARED_DIR = noctalia.expandPath("~/.cloudflared")
local CERT_PATH = CLOUDFLARED_DIR .. "/cert.pem"
local USER_CONFIG_PATH = CLOUDFLARED_DIR .. "/config.yml"
local USER_CONFIG_BACKUP = CLOUDFLARED_DIR .. "/config.yml.bak"
local TUNNEL_LIST_INTERVAL_MS = 30000
local MAX_JOURNAL_ATTEMPTS = 30

local dataDir = (function()
    local dir = noctalia.pluginDataDir()
    if type(dir) == "string" and dir ~= "" then
        noctalia.mkdirAll(dir)
        noctalia.mkdirAll(dir .. "/configs")
        return dir
    end
    return nil
end)()

local PERMANENT_PATH    = dataDir and (dataDir .. "/permanent.json") or nil
local QUICK_EMPTY_CFG   = dataDir and (dataDir .. "/quick-empty.yml") or nil
local CONFIGS_DIR       = dataDir and (dataDir .. "/configs") or nil
local SYS_SYNC_TMP_PATH = dataDir and (dataDir .. "/system-sync.yml") or nil

local function tr(key, args)
    return noctalia.tr(key, args)
end

local function trim(s)
    if type(s) ~= "string" then
        return ""
    end
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function parsePort(raw)
    if raw == nil then
        return nil
    end
    local s = trim(tostring(raw))
    if s == "" or s:match("^%d+$") == nil then
        return nil
    end
    local n = tonumber(s)
    if n == nil or n < 1 or n > 65535 or n ~= math.floor(n) then
        return nil
    end
    return n
end

local function isValidUnitName(name)
    return type(name) == "string" and name ~= "" and #name <= 128 and name:match("^[%w][%w%._@%-]*$") ~= nil
end

local function isValidTunnelRef(ref)
    return type(ref) == "string" and ref ~= "" and #ref <= 128 and ref:match("^[%w][%w%._%-]*$") ~= nil
end

local function isValidHostname(host)
    if type(host) ~= "string" then
        return false
    end
    local h = trim(host)
    if h == "" or #h > 253 or h:find("..", 1, true) then
        return false
    end
    if not h:find(".", 1, true) then
        return false
    end
    return h:match("^[%w][%w%.%-]*[%w]$") ~= nil
end

local function isValidLocalUrl(url)
    if type(url) ~= "string" then
        return false
    end
    local u = trim(url)
    if u == "" or #u > 512 or u:find("[%c]") then
        return false
    end
    return u:match("^https?://[%w%.%-:%[%]]+/?[%w%.%-_/%?=&#]*$") ~= nil
end

local function isValidIngressPath(pathVal)
    if pathVal == "" then
        return true
    end
    if type(pathVal) ~= "string" or #pathVal > 256 or pathVal:find("[%c]") then
        return false
    end
    if pathVal:sub(1, 1) ~= "/" then
        return false
    end
    return pathVal:match("^[%w%.%-_/%*%+%?%(%)%[%]%^%$:=@]+$") ~= nil
end

local function isValidAbsolutePath(p)
    if type(p) ~= "string" or p == "" or #p > 512 then
        return false
    end
    if p:sub(1, 1) ~= "/" or p:find("[%c]") then
        return false
    end
    if p:find("/%.%./") or p:match("/%.%.$") then
        return false
    end
    return true
end

local function isUuid(s)
    return type(s) == "string"
        and #s == 36
        and s:match("^[a-fA-F0-9%-]+$") ~= nil
        and s:match("^%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x$") ~= nil
end

local function yamlScalar(val)
    local s = tostring(val or "")
    s = s:gsub("[\r\n]", "")
    if s:match("^[%w%.%-%_/:@]+$") then
        return s
    end
    s = s:gsub("\\", "\\\\"):gsub('"', '\\"')
    return '"' .. s .. '"'
end

local function slugify(s)
    local out = string.lower(trim(tostring(s or "")))
    out = out:gsub("[^a-z0-9]+", "-")
    out = out:gsub("^-+", ""):gsub("-+$", "")
    if out == "" then
        out = "share"
    end
    return out:sub(1, 36)
end

local function splitTokens(s)
    local out = {}
    if type(s) ~= "string" then
        return out
    end
    for tok in s:gmatch("%S+") do
        table.insert(out, tok)
    end
    return out
end

local function extractPortFromUrl(url)
    if type(url) ~= "string" then
        return nil
    end
    local p = url:match(":(%d+)/") or url:match(":(%d+)$")
    return parsePort(p)
end

local function applyPortToUrl(baseUrl, port)
    local u = trim(baseUrl or "")
    if u == "" then
        return "http://127.0.0.1:" .. tostring(port)
    end
    local scheme, host, rest = u:match("^(https?://)([^:/]+):?%d*(.*)$")
    if scheme ~= nil and host ~= nil then
        return scheme .. host .. ":" .. tostring(port) .. (rest or "")
    end
    return "http://127.0.0.1:" .. tostring(port)
end

local function permUnitForTunnel(tunnelId)
    local short = slugify(tunnelId):sub(1, 16)
    return "noctalia-cf-perm-" .. short .. ".service"
end

local function tempUnitForPort(port)
    return "noctalia-cf-temp-" .. tostring(port) .. ".service"
end

local function readCfg()
    local defaultPort = parsePort(noctalia.getConfig("default_port")) or 3000
    local presetRaw = noctalia.getConfig("preset_ports")
    local presets = {}
    local seen = {}
    if type(presetRaw) == "string" then
        for part in presetRaw:gmatch("[^,]+") do
            local p = parsePort(part)
            if p ~= nil and not seen[p] then
                seen[p] = true
                table.insert(presets, p)
            end
        end
    end
    if #presets == 0 then
        presets = { 3000, 5173, 8000, 8080 }
    end

    local sysUnit = trim(noctalia.getConfig("system_service") or "cloudflared.service")
    if sysUnit == "" then
        sysUnit = "cloudflared.service"
    elseif not sysUnit:match("%.service$") and isValidUnitName(sysUnit) then
        sysUnit = sysUnit .. ".service"
    end

    local sysConfigPath = trim(noctalia.getConfig("system_config_path") or "/etc/cloudflared/config.yml")
    if sysConfigPath == "" then
        sysConfigPath = "/etc/cloudflared/config.yml"
    end

    local privCmd = trim(noctalia.getConfig("privilege_command") or "pkexec")
    local refreshSec = tonumber(noctalia.getConfig("refresh_interval")) or 3
    refreshSec = math.max(1, math.min(60, math.floor(refreshSec)))

    return {
        defaultPort = defaultPort,
        presets = presets,
        systemService = sysUnit,
        systemConfigPath = sysConfigPath,
        privilegeCommand = privCmd,
        pollMs = refreshSec * 1000,
        confirmDestructive = noctalia.getConfig("confirm_destructive") ~= false,
    }
end

-- Extract only non-secret routing metadata from a cloudflared YAML config.
local function parseConfigYml(path)
    local result = {
        exists = false,
        tunnel = "",
        credentialsFile = "",
        ingress = {},
    }
    if type(path) ~= "string" or path == "" then
        return result
    end
    local raw = noctalia.readFile(path)
    if type(raw) ~= "string" then
        return result
    end
    result.exists = true

    local inIngress = false
    local current = nil
    local inOrigin = false

    local function flushCurrent()
        if current ~= nil then
            if current.hostname ~= "" or current.service ~= "" then
                table.insert(result.ingress, current)
            end
            current = nil
            inOrigin = false
        end
    end

    local function unquote(v)
        return trim(v):gsub('^"(.*)"$', "%1"):gsub("^'(.*)'$", "%1")
    end

    for line in (raw .. "\n"):gmatch("([^\r\n]*)\r?\n") do
        local stripped = line:gsub("#.*$", "")
        local t = trim(stripped)
        if t ~= "" then
            if not inIngress then
                local tun = t:match("^tunnel:%s*(.+)$")
                if tun ~= nil then
                    result.tunnel = unquote(tun)
                else
                    local cred = t:match("^credentials%-file:%s*(.+)$")
                    if cred ~= nil then
                        result.credentialsFile = unquote(cred)
                    elseif t:match("^ingress:%s*$") then
                        inIngress = true
                    end
                end
            else
                if stripped:match("^%S") then
                    flushCurrent()
                    inIngress = false
                else
                    local dash = t:match("^%-%s*(.*)$")
                    if dash ~= nil then
                        flushCurrent()
                        current = { hostname = "", service = "", path = "", noTlsVerify = false }
                        if dash ~= "" then
                            local h = dash:match("^hostname:%s*(.+)$")
                            local s = dash:match("^service:%s*(.+)$")
                            local p = dash:match("^path:%s*(.+)$")
                            if h ~= nil then
                                current.hostname = unquote(h)
                            elseif s ~= nil then
                                current.service = unquote(s)
                            elseif p ~= nil then
                                current.path = unquote(p)
                            end
                        end
                    elseif current ~= nil then
                        if t:match("^originRequest:%s*$") then
                            inOrigin = true
                        elseif inOrigin then
                            local nv = t:match("^noTLSVerify:%s*(.+)$")
                            if nv ~= nil then
                                current.noTlsVerify = string.lower(unquote(nv)) == "true"
                            elseif t:match("^hostname:") or t:match("^service:") or t:match("^path:") then
                                inOrigin = false
                            end
                        end
                        if not inOrigin then
                            local h = t:match("^hostname:%s*(.+)$")
                            local s = t:match("^service:%s*(.+)$")
                            local p = t:match("^path:%s*(.+)$")
                            if h ~= nil then
                                current.hostname = unquote(h)
                            elseif s ~= nil then
                                current.service = unquote(s)
                            elseif p ~= nil then
                                current.path = unquote(p)
                            end
                        end
                    end
                end
            end
        end
    end
    flushCurrent()
    return result
end

local function parseKeyValues(text)
    local map = {}
    for line in (text .. "\n"):gmatch("([^\r\n]*)\r?\n") do
        local k, v = line:match("^([%w_]+)=(.*)$")
        if k ~= nil then
            map[k] = v
        end
    end
    return map
end

local function parseSystemctlBlocks(text)
    local blocks = {}
    local cur = {}
    for line in ((text or "") .. "\n"):gmatch("([^\r\n]*)\r?\n") do
        if trim(line) == "" then
            if cur.Id ~= nil then
                blocks[cur.Id] = cur
            end
            cur = {}
        else
            local k, v = line:match("^([%w_]+)=(.*)$")
            if k ~= nil then
                cur[k] = v
            end
        end
    end
    if cur.Id ~= nil then
        blocks[cur.Id] = cur
    end
    return blocks
end

local function parseListeningPorts(text)
    local ports = {}
    for line in (text .. "\n"):gmatch("([^\r\n]*)\r?\n") do
        local localAddr = line:match("^%S+%s+%S+%s+%S+%s+(%S+)")
        if localAddr ~= nil then
            local p = localAddr:match(":(%d+)$")
            local n = parsePort(p)
            if n ~= nil then
                ports[tostring(n)] = true
            end
        end
    end
    return ports
end

local function extractTryCloudflareUrl(text)
    if type(text) ~= "string" then
        return ""
    end
    local url = ""
    for match in text:gmatch("https://[a-zA-Z0-9%-]+%.trycloudflare%.com") do
        url = match
    end
    return url
end

local function extractAuthError(res)
    if res == nil then
        return nil
    end
    local stderr = string.lower(res.stderr or "")
    if res.exitCode == 126
        or res.exitCode == 127
        or stderr:find("dismiss", 1, true)
        or stderr:find("cancel", 1, true)
        or stderr:find("authorization failed", 1, true)
    then
        return tr("err.auth_dismissed")
    end
    return nil
end

local function primaryRoute(cfgInfo)
    if cfgInfo == nil or type(cfgInfo.ingress) ~= "table" then
        return nil
    end
    for _, rule in ipairs(cfgInfo.ingress) do
        if rule.hostname ~= "" and rule.service ~= "" and not rule.service:match("^http_status:") then
            return rule
        end
    end
    return nil
end

-- Persistence for user permanent shares
local function loadStoredShares()
    if PERMANENT_PATH == nil then
        return {}, false
    end
    if not noctalia.fileExists(PERMANENT_PATH) then
        return {}, false
    end
    local raw = noctalia.readFile(PERMANENT_PATH)
    if type(raw) ~= "string" or raw == "" then
        return {}, true
    end
    local decoded = noctalia.json.decode(raw)
    if type(decoded) ~= "table" then
        return {}, true
    end
    local out = {}
    for _, item in ipairs(decoded) do
        if type(item) == "table" and type(item.id) == "string" and type(item.hostname) == "string" then
            table.insert(out, {
                id = item.id,
                label = type(item.label) == "string" and item.label ~= "" and item.label or item.hostname,
                tunnelId = type(item.tunnelId) == "string" and item.tunnelId or "",
                tunnelName = type(item.tunnelName) == "string" and item.tunnelName or "",
                hostname = item.hostname,
                localUrl = type(item.localUrl) == "string" and item.localUrl or "http://127.0.0.1:3000",
                path = type(item.path) == "string" and item.path or "",
                noTlsVerify = item.noTlsVerify == true,
            })
        end
    end
    return out, true
end

local function saveStoredShares(list)
    if PERMANENT_PATH == nil then
        return
    end
    if type(list) ~= "table" or #list == 0 then
        noctalia.writeFile(PERMANENT_PATH, "[]")
        return
    end
    local encoded = noctalia.json.encode(list, true)
    if type(encoded) == "string" then
        noctalia.writeFile(PERMANENT_PATH, encoded)
    end
end

local function hasLocalCredsFor(tunnelId, userCfg, sysCfg)
    if type(tunnelId) == "string" and tunnelId ~= "" then
        if noctalia.fileExists(CLOUDFLARED_DIR .. "/" .. tunnelId .. ".json") then
            return true
        end
    end
    if userCfg ~= nil and userCfg.credentialsFile ~= "" and (userCfg.tunnel == tunnelId or tunnelId == "") then
        if noctalia.fileExists(noctalia.expandPath(userCfg.credentialsFile)) then
            return true
        end
    end
    if sysCfg ~= nil and sysCfg.credentialsFile ~= "" and sysCfg.tunnel == tunnelId then
        if noctalia.fileExists(noctalia.expandPath(sysCfg.credentialsFile)) then
            return true
        end
    end
    return false
end

local function resolveCredsPath(tunnelId, userCfg, sysCfg)
    if type(tunnelId) == "string" and tunnelId ~= "" then
        local direct = CLOUDFLARED_DIR .. "/" .. tunnelId .. ".json"
        if noctalia.fileExists(direct) then
            return direct
        end
    end
    if userCfg ~= nil and userCfg.credentialsFile ~= "" and (userCfg.tunnel == tunnelId or tunnelId == "") then
        local exp = noctalia.expandPath(userCfg.credentialsFile)
        if noctalia.fileExists(exp) then
            return exp
        end
    end
    if sysCfg ~= nil and sysCfg.credentialsFile ~= "" and sysCfg.tunnel == tunnelId then
        local exp = noctalia.expandPath(sysCfg.credentialsFile)
        if noctalia.fileExists(exp) then
            return exp
        end
    end
    return nil
end

local function uniqueShareId(base, existing)
    local slug = slugify(base)
    local used = {}
    for _, s in ipairs(existing) do
        used[s.id] = true
    end
    if not used[slug] then
        return slug
    end
    for i = 2, 99 do
        local cand = slug .. "-" .. tostring(i)
        if not used[cand] then
            return cand
        end
    end
    return slug .. "-" .. tostring(math.floor(noctalia.nowMs() % 10000))
end

local function importInitialShares(sysConfigPath)
    local stored, existed = loadStoredShares()
    if existed then
        return stored
    end
    local userCfg = parseConfigYml(USER_CONFIG_PATH)
    local sysCfg = parseConfigYml(sysConfigPath or "/etc/cloudflared/config.yml")
    local seedCfg = userCfg.exists and userCfg or sysCfg
    if seedCfg.exists and seedCfg.tunnel ~= "" then
        for _, rule in ipairs(seedCfg.ingress) do
            if rule.hostname ~= "" and rule.service ~= "" and not rule.service:match("^http_status:") then
                local id = uniqueShareId(rule.hostname, stored)
                table.insert(stored, {
                    id = id,
                    label = rule.hostname,
                    tunnelId = seedCfg.tunnel,
                    tunnelName = "",
                    hostname = rule.hostname,
                    localUrl = rule.service,
                    path = rule.path or "",
                    noTlsVerify = rule.noTlsVerify == true,
                })
            end
        end
        if #stored > 0 then
            saveStoredShares(stored)
        end
    end
    return stored
end

-- Runtime state
local cfg = readCfg()
local storedShares = importInitialShares(cfg.systemConfigPath)

local lastNonce = (function()
    local prev = noctalia.state.get(COMMAND_KEY)
    if type(prev) == "table" then
        return tonumber(prev._n) or 0
    end
    return 0
end)()

local state = {
    cloudflaredInstalled = noctalia.commandExists("cloudflared"),
    hasSystemdRun = noctalia.commandExists("systemd-run"),
    hasSystemctl = noctalia.commandExists("systemctl"),
    hasJournalctl = noctalia.commandExists("journalctl"),
    dashboardUrl = DASHBOARD_URL,
    configDir = CLOUDFLARED_DIR,
    userConfigTunnel = "",
    defaultPort = cfg.defaultPort,
    presetPorts = cfg.presets,
    confirmDestructive = cfg.confirmDestructive,
    auth = {
        loggedIn = false,
        awaiting = false,
    },
    system = {
        unit = cfg.systemService,
        configPath = cfg.systemConfigPath,
        installed = false,
        active = false,
        activeState = "unknown",
        enabled = false,
        unitFileState = "unknown",
        tunnel = "",
        route = "",
        hostname = "",
        port = nil,
    },
    tunnels = {},         -- all tunnels from cloudflared tunnel list
    remoteTunnels = {},   -- tunnels without local creds
    permanent = {},       -- enriched view models for Permanent tab
    temporary = {},       -- active temporary shares ({ port, unit, active, url, starting, listening })
    listeningPorts = {},
    activeCount = 0,
    busy = false,
    busyLabel = "",
    error = nil,
    logsTarget = nil,
    logsOutput = nil,
    updatedAt = 0,
}

local userUnitStates = {}   -- unitName -> { active, activeState, subState }
local tempUrls = {}         -- portStr -> url
local tempStartTimes = {}   -- portStr -> nowMs
local tempNotified = {}     -- portStr -> url
local tempPortsActive = {}  -- portStr -> true
local tempJournalTries = {} -- portStr -> attempt count
local polling = {
    sys = false,
    user = false,
    ports = false,
    tunnels = false,
    journals = {},
    logs = false,
}
local lastTunnelFetchMs = 0
local wasLoggedIn = false
local userCfgCache = { exists = false, tunnel = "", credentialsFile = "", ingress = {} }
local sysCfgCache = { exists = false, tunnel = "", credentialsFile = "", ingress = {} }
local cfgFileSig = {}       -- path -> "mtime:size" (or "missing")
local localCredsCache = {}  -- tunnelId -> bool
local lastPublishedSig = ""

local function readConfigYmlCached(path, prev)
    if type(path) ~= "string" or path == "" then
        return { exists = false, tunnel = "", credentialsFile = "", ingress = {} }, false
    end
    local info = noctalia.fileInfo(path)
    local sig = info and (tostring(info.mtime or 0) .. ":" .. tostring(info.size or 0)) or "missing"
    if cfgFileSig[path] == sig and prev ~= nil then
        return prev, false
    end
    cfgFileSig[path] = sig
    return parseConfigYml(path), true
end

local function hasLocalCredsCached(tunnelId)
    if type(tunnelId) ~= "string" or tunnelId == "" then
        return false
    end
    local cached = localCredsCache[tunnelId]
    if cached ~= nil then
        return cached
    end
    local ok = hasLocalCredsFor(tunnelId, userCfgCache, sysCfgCache)
    localCredsCache[tunnelId] = ok
    return ok
end

local function invalidateCaches()
    cfgFileSig = {}
    localCredsCache = {}
end

local function findTunnel(ref)
    if type(ref) ~= "string" or ref == "" then
        return nil
    end
    for _, t in ipairs(state.tunnels) do
        if t.id == ref or t.name == ref then
            return t
        end
    end
    return nil
end

local function tunnelDisplayName(tunnelId, fallbackName)
    local t = findTunnel(tunnelId)
    if t ~= nil and t.name ~= "" then
        return t.name
    end
    if fallbackName ~= nil and fallbackName ~= "" then
        return fallbackName
    end
    if type(tunnelId) == "string" and #tunnelId > 12 then
        return tunnelId:sub(1, 8)
    end
    return tunnelId or ""
end

local function rebuildView()
    local userChanged, sysChanged
    userCfgCache, userChanged = readConfigYmlCached(USER_CONFIG_PATH, userCfgCache)
    sysCfgCache, sysChanged = readConfigYmlCached(cfg.systemConfigPath, sysCfgCache)
    if userChanged or sysChanged then
        localCredsCache = {}
    end
    state.userConfigTunnel = userCfgCache.tunnel

    local sysRoute = primaryRoute(sysCfgCache)
    state.system.tunnel = sysCfgCache.tunnel
    state.system.hostname = sysRoute and sysRoute.hostname or ""
    state.system.port = sysRoute and extractPortFromUrl(sysRoute.service) or nil
    state.system.route = sysRoute and (sysRoute.hostname .. " → " .. sysRoute.service) or ""

    -- Count how many stored shares share each tunnelId.
    local tunnelShareCounts = {}
    for _, s in ipairs(storedShares) do
        if s.tunnelId ~= "" then
            tunnelShareCounts[s.tunnelId] = (tunnelShareCounts[s.tunnelId] or 0) + 1
        end
    end

    -- Enrich permanent shares.
    local permList = {}
    local runningUnits = {}
    for _, s in ipairs(storedShares) do
        local tObj = findTunnel(s.tunnelId)
        local tId = tObj and tObj.id or s.tunnelId
        local tName = tunnelDisplayName(tId, s.tunnelName)
        if s.tunnelName == "" and tObj ~= nil then
            s.tunnelName = tObj.name
        end
        local unitName = permUnitForTunnel(tId)
        local uState = userUnitStates[unitName]
        local userRunning = uState ~= nil and uState.active == true
        local sysRunning = state.system.active
            and state.system.tunnel ~= ""
            and (state.system.tunnel == tId or state.system.tunnel == tName)
        local running = userRunning or sysRunning
        local runningVia = sysRunning and "system" or (userRunning and "user" or "")
        local activeUnit = sysRunning and state.system.unit or unitName
        local port = extractPortFromUrl(s.localUrl)
        local listening = port ~= nil and state.listeningPorts[tostring(port)] == true

        if running then
            runningUnits[activeUnit] = true
        end

        table.insert(permList, {
            id = s.id,
            label = s.label,
            tunnelId = tId,
            tunnelName = tName,
            hostname = s.hostname,
            localUrl = s.localUrl,
            port = port,
            path = s.path or "",
            noTlsVerify = s.noTlsVerify == true,
            hasLocalCreds = hasLocalCredsCached(tId),
            sharedCount = tunnelShareCounts[s.tunnelId] or 1,
            unit = activeUnit,
            userUnit = unitName,
            running = running,
            runningVia = runningVia,
            conflictWithSystem = sysRunning,
            systemBootEnabled = sysRunning and state.system.enabled or false,
            listening = listening,
            connections = tObj and tObj.connections or 0,
        })
    end
    state.permanent = permList

    -- Build unassigned account tunnels list (both local-creds and remote-only
    -- tunnels not currently mapped to any permanent share, so orphaned local
    -- tunnels remain visible and deletable).
    local usedTunnelIds = {}
    for _, s in ipairs(permList) do
        if s.tunnelId ~= "" then
            usedTunnelIds[s.tunnelId] = true
        end
    end
    local remotes = {}
    for _, t in ipairs(state.tunnels) do
        if not usedTunnelIds[t.id] then
            table.insert(remotes, t)
        end
    end
    state.remoteTunnels = remotes

    -- Build temporary shares list sorted by port.
    local tempList = {}
    for portStr, _ in pairs(tempPortsActive) do
        local portNum = tonumber(portStr)
        local unitName = tempUnitForPort(portStr)
        local uState = userUnitStates[unitName]
        local active = uState ~= nil and uState.active == true
        local url = tempUrls[portStr] or ""
        table.insert(tempList, {
            port = portNum,
            portStr = portStr,
            unit = unitName,
            active = active,
            url = url,
            starting = active and url == "",
            listening = state.listeningPorts[portStr] == true,
        })
        if active then
            runningUnits[unitName] = true
        end
    end
    table.sort(tempList, function(a, b)
        return (a.port or 0) < (b.port or 0)
    end)
    state.temporary = tempList

    -- Count distinct live tunnel units.
    local live = 0
    for _ in pairs(runningUnits) do
        live += 1
    end
    state.activeCount = live
end

local function publish(force)
    rebuildView()
    local sig = noctalia.json.encode({
        c = state.cloudflaredInstalled,
        a = state.auth,
        s = state.system,
        t = state.tunnels,
        p = state.permanent,
        q = state.temporary,
        l = state.listeningPorts,
        n = state.activeCount,
        b = state.busy,
        bl = state.busyLabel,
        e = state.error,
        lt = state.logsTarget,
        lo = state.logsOutput,
        ut = state.userConfigTunnel,
        pr = state.presetPorts,
        dp = state.defaultPort,
        cd = state.confirmDestructive,
    })
    if not force and sig ~= nil and sig == lastPublishedSig then
        return
    end
    lastPublishedSig = sig or ""
    state.updatedAt = noctalia.nowMs()
    noctalia.state.set(STATE_KEY, state)
end

local function setBusy(label)
    state.busy = true
    state.busyLabel = label or tr("common.working")
    state.error = nil
    publish()
end

local function finishBusy()
    state.busy = false
    state.busyLabel = ""
    publish()
end

local function writeTunnelConfigFile(tunnelId, credsPath, destPath)
    local lines = {
        "tunnel: " .. yamlScalar(tunnelId),
        "credentials-file: " .. yamlScalar(credsPath),
        "ingress:",
    }
    local routeCount = 0
    for _, s in ipairs(storedShares) do
        if s.tunnelId == tunnelId and s.hostname ~= "" and s.localUrl ~= "" then
            routeCount += 1
            table.insert(lines, "  - hostname: " .. yamlScalar(s.hostname))
            if s.path ~= nil and s.path ~= "" then
                table.insert(lines, "    path: " .. yamlScalar(s.path))
            end
            table.insert(lines, "    service: " .. yamlScalar(s.localUrl))
            if s.noTlsVerify then
                table.insert(lines, "    originRequest:")
                table.insert(lines, "      noTLSVerify: true")
            end
        end
    end
    table.insert(lines, "  - service: http_status:404")
    if routeCount == 0 then
        return false, tr("err.missing_fields")
    end
    local ok, err = noctalia.writeFile(destPath, table.concat(lines, "\n") .. "\n")
    if not ok then
        return false, err or tr("err.data_dir")
    end
    return true, nil
end

local function syncUserConfigYml(tunnelId, credsPath)
    if noctalia.fileExists(USER_CONFIG_PATH) and not noctalia.fileExists(USER_CONFIG_BACKUP) then
        local existing = noctalia.readFile(USER_CONFIG_PATH)
        if type(existing) == "string" and existing ~= "" then
            noctalia.writeFile(USER_CONFIG_BACKUP, existing)
        end
    end
    return writeTunnelConfigFile(tunnelId, credsPath, USER_CONFIG_PATH)
end

local function ensureQuickEmptyConfig()
    if QUICK_EMPTY_CFG == nil then
        return nil
    end
    local ok = noctalia.writeFile(QUICK_EMPTY_CFG, "# Empty config to isolate temporary quick tunnels from ~/.cloudflared/config.yml\n")
    if not ok then
        return nil
    end
    return QUICK_EMPTY_CFG
end

-- Polling
local function fetchTunnels(force)
    if not state.cloudflaredInstalled or not state.auth.loggedIn then
        state.tunnels = {}
        publish()
        return
    end
    local now = noctalia.nowMs()
    if polling.tunnels then
        return
    end
    if not force and lastTunnelFetchMs > 0 and (now - lastTunnelFetchMs) < TUNNEL_LIST_INTERVAL_MS then
        return
    end
    polling.tunnels = true
    lastTunnelFetchMs = now

    noctalia.runAsync({ "cloudflared", "tunnel", "list", "--output", "json" }, function(res)
        polling.tunnels = false
        if res == nil or res.exitCode ~= 0 then
            return
        end
        local decoded = noctalia.json.decode(res.stdout or "")
        if type(decoded) ~= "table" then
            return
        end
        local userCfg = parseConfigYml(USER_CONFIG_PATH)
        local sysCfg = parseConfigYml(cfg.systemConfigPath)
        local list = {}
        for _, row in ipairs(decoded) do
            if type(row) == "table" and type(row.id) == "string" and row.id ~= "" then
                table.insert(list, {
                    id = row.id,
                    name = type(row.name) == "string" and row.name or row.id,
                    connections = type(row.connections) == "table" and #row.connections or 0,
                    hasLocalCreds = hasLocalCredsFor(row.id, userCfg, sysCfg),
                })
            end
        end
        table.sort(list, function(a, b)
            if a.hasLocalCreds ~= b.hasLocalCreds then
                return a.hasLocalCreds
            end
            return a.name < b.name
        end)
        localCredsCache = {}
        state.tunnels = list
        publish()
    end, 10000)
end

local function pollTempJournal(portStr)
    if not state.hasJournalctl or polling.journals[portStr] then
        return
    end
    local tries = (tempJournalTries[portStr] or 0) + 1
    if tries > MAX_JOURNAL_ATTEMPTS then
        return
    end
    tempJournalTries[portStr] = tries
    polling.journals[portStr] = true
    local unit = tempUnitForPort(portStr)
    noctalia.runAsync(
        { "journalctl", "--user", "-u", unit, "-n", "80", "--no-pager", "-o", "cat" },
        function(res)
            polling.journals[portStr] = false
            if res == nil or res.exitCode ~= 0 then
                return
            end
            local url = extractTryCloudflareUrl(res.stdout or "")
            if url ~= "" then
                tempUrls[portStr] = url
                tempJournalTries[portStr] = nil
                if tempNotified[portStr] ~= url then
                    tempNotified[portStr] = url
                    noctalia.notify("Cloudflare Tunnel", tr("notify.temp_ready", { url = url }))
                end
                publish()
            end
        end,
        4000
    )
end

local function pollSystemUnit()
    if not state.hasSystemctl or polling.sys or not isValidUnitName(cfg.systemService) then
        return
    end
    polling.sys = true
    noctalia.runAsync(
        {
            "systemctl",
            "show",
            cfg.systemService,
            "--property=LoadState,ActiveState,SubState,UnitFileState",
            "--no-pager",
        },
        function(res)
            polling.sys = false
            if res ~= nil and res.exitCode == 0 then
                local kv = parseKeyValues(res.stdout or "")
                state.system.installed = (kv.LoadState or "") ~= "not-found" and (kv.LoadState or "") ~= ""
                state.system.activeState = kv.ActiveState or "unknown"
                state.system.active = state.system.activeState == "active" or state.system.activeState == "activating"
                state.system.unitFileState = kv.UnitFileState or "unknown"
                state.system.enabled = state.system.unitFileState == "enabled"
                    or state.system.unitFileState == "enabled-runtime"
                publish()
            end
        end,
        4000
    )
end

local function pollUserUnits()
    if not state.hasSystemctl or polling.user then
        return
    end
    polling.user = true
    noctalia.runAsync(
        { "systemctl", "--user", "list-units", "noctalia-cf-*.service", "--all", "--no-pager", "--no-legend" },
        function(res)
            polling.user = false
            if res == nil or res.exitCode ~= 0 then
                return
            end
            local nextStates = {}
            local nextTempActive = {}
            for line in ((res.stdout or "") .. "\n"):gmatch("([^\r\n]*)\r?\n") do
                local t = trim(line)
                if t ~= "" then
                    -- Strip optional status glyph prefix (e.g. "● ").
                    t = t:gsub("^[^%w]+", "")
                    local unit, loadState, activeState, subState = t:match("^(%S+)%s+(%S+)%s+(%S+)%s+(%S+)")
                    if unit ~= nil and loadState ~= "not-found" then
                        local active = activeState == "active" or activeState == "activating"
                        nextStates[unit] = {
                            active = active,
                            activeState = activeState,
                            subState = subState,
                        }
                        local portStr = unit:match("^noctalia%-cf%-temp%-(%d+)%.service$")
                        if portStr ~= nil and active then
                            nextTempActive[portStr] = true
                        end
                    end
                end
            end

            -- Detect temp units that crashed/exited before reporting URL.
            for portStr, _ in pairs(tempPortsActive) do
                if not nextTempActive[portStr] then
                    local startedAt = tempStartTimes[portStr] or 0
                    if (tempUrls[portStr] or "") == "" and startedAt > 0 and (noctalia.nowMs() - startedAt) < 15000 then
                        state.error = tr("err.quick_failed", { port = portStr })
                    end
                    tempUrls[portStr] = nil
                    tempNotified[portStr] = nil
                    tempStartTimes[portStr] = nil
                    tempJournalTries[portStr] = nil
                end
            end

            userUnitStates = nextStates
            tempPortsActive = nextTempActive

            for portStr, _ in pairs(tempPortsActive) do
                if (tempUrls[portStr] or "") == "" then
                    pollTempJournal(portStr)
                end
            end

            publish()
        end,
        4000
    )
end

local function pollListeningPorts()
    if polling.ports or not noctalia.commandExists("ss") then
        return
    end
    polling.ports = true
    noctalia.runAsync({ "ss", "-tlnH" }, function(res)
        polling.ports = false
        if res ~= nil and res.exitCode == 0 then
            state.listeningPorts = parseListeningPorts(res.stdout or "")
            publish()
        end
    end, 3000)
end

local function pollAll(forceTunnels)
    state.cloudflaredInstalled = noctalia.commandExists("cloudflared")
    local loggedIn = noctalia.fileExists(CERT_PATH)
    state.auth.loggedIn = loggedIn
    if loggedIn and not wasLoggedIn then
        if state.auth.awaiting then
            state.auth.awaiting = false
            noctalia.notify("Cloudflare Tunnel", tr("notify.login_done"))
        end
        forceTunnels = true
    end
    wasLoggedIn = loggedIn

    publish()
    pollSystemUnit()
    pollUserUnits()
    pollListeningPorts()
    fetchTunnels(forceTunnels == true)
end

-- Actions
local function startTempPort(rawPort)
    if not state.cloudflaredInstalled then
        state.error = tr("no_cloudflared")
        publish()
        return
    end
    if not state.hasSystemdRun then
        state.error = tr("err.spawn", { cmd = "systemd-run" })
        publish()
        return
    end
    local port = parsePort(rawPort or cfg.defaultPort)
    if port == nil then
        state.error = tr("err.invalid_port")
        publish()
        return
    end
    local emptyCfg = ensureQuickEmptyConfig()
    if emptyCfg == nil then
        state.error = tr("err.data_dir")
        publish()
        return
    end
    local portStr = tostring(port)
    local unit = tempUnitForPort(portStr)
    if userUnitStates[unit] and userUnitStates[unit].active then
        noctalia.notify("Cloudflare Tunnel", tr("notify.temp_started", { port = portStr }))
        return
    end

    setBusy(tr("common.starting"))
    tempUrls[portStr] = ""
    tempNotified[portStr] = nil
    tempStartTimes[portStr] = noctalia.nowMs()
    tempJournalTries[portStr] = 0

    local argv = {
        "systemd-run",
        "--user",
        "--unit=" .. unit,
        "--collect",
        "--property=Description=Noctalia Cloudflare Temporary Share (:" .. portStr .. ")",
        "cloudflared",
        "tunnel",
        "--no-autoupdate",
        "--config",
        emptyCfg,
        "--metrics",
        "localhost:0",
        "--url",
        "http://127.0.0.1:" .. portStr,
    }

    local ok = noctalia.runAsync(argv, function(res)
        if res == nil or res.exitCode ~= 0 then
            local msg = res and trim(res.stderr or "") or ""
            tempStartTimes[portStr] = nil
            state.error = msg ~= "" and msg or tr("err.unit_start")
            finishBusy()
            return
        end
        tempPortsActive[portStr] = true
        userUnitStates[unit] = { active = true, activeState = "active", subState = "running" }
        noctalia.notify("Cloudflare Tunnel", tr("notify.temp_started", { port = portStr }))
        finishBusy()
        pollUserUnits()
        pollTempJournal(portStr)
    end, 8000)

    if not ok then
        tempStartTimes[portStr] = nil
        state.error = tr("err.spawn", { cmd = "systemd-run" })
        finishBusy()
    end
end

local function stopTempPort(rawPort)
    local port = parsePort(rawPort)
    if port == nil then
        return
    end
    local portStr = tostring(port)
    local unit = tempUnitForPort(portStr)
    setBusy(tr("common.working"))
    local ok = noctalia.runAsync({ "systemctl", "--user", "stop", unit }, function(res)
        if res == nil or res.exitCode ~= 0 then
            local msg = res and trim(res.stderr or "") or ""
            if not msg:find("not loaded", 1, true) then
                state.error = msg ~= "" and msg or tr("err.unit_stop")
                finishBusy()
                return
            end
        end
        tempPortsActive[portStr] = nil
        tempUrls[portStr] = nil
        tempNotified[portStr] = nil
        tempStartTimes[portStr] = nil
        tempJournalTries[portStr] = nil
        userUnitStates[unit] = nil
        noctalia.notify("Cloudflare Tunnel", tr("notify.temp_stopped", { port = portStr }))
        finishBusy()
        pollUserUnits()
    end, 8000)
    if not ok then
        state.error = tr("err.spawn", { cmd = "systemctl" })
        finishBusy()
    end
end

local function runSystemctlPrivileged(action, successKey)
    if not isValidUnitName(cfg.systemService) then
        state.error = tr("err.invalid_unit")
        publish()
        return
    end
    local argv = splitTokens(cfg.privilegeCommand)
    if #argv == 0 then
        state.error = tr("err.invalid_privilege_cmd")
        publish()
        return
    end
    table.insert(argv, "systemctl")
    table.insert(argv, action)
    table.insert(argv, cfg.systemService)

    setBusy(tr("common.working"))
    local ok = noctalia.runAsync(argv, function(res)
        if res == nil or res.exitCode ~= 0 then
            local authErr = extractAuthError(res)
            local msg = res and trim(res.stderr or "") or ""
            state.error = authErr or (msg ~= "" and msg or tr("err.system_service", { unit = cfg.systemService }))
            finishBusy()
            return
        end
        noctalia.notify("Cloudflare Tunnel", tr(successKey, { unit = cfg.systemService }))
        finishBusy()
        pollSystemUnit()
        fetchTunnels(true)
    end, 30000)
    if not ok then
        state.error = tr("err.spawn", { cmd = argv[1] or "systemctl" })
        finishBusy()
    end
end

local function findShareById(id)
    for idx, s in ipairs(storedShares) do
        if s.id == id then
            return s, idx
        end
    end
    return nil, nil
end

local function startPermanentShare(shareId, restartAfter)
    local share = findShareById(shareId)
    if share == nil then
        return
    end
    if not state.cloudflaredInstalled then
        state.error = tr("no_cloudflared")
        publish()
        return
    end
    if not state.hasSystemdRun then
        state.error = tr("err.spawn", { cmd = "systemd-run" })
        publish()
        return
    end
    local tunnelId = share.tunnelId
    if tunnelId == "" then
        state.error = tr("err.no_tunnel")
        publish()
        return
    end
    local tName = tunnelDisplayName(tunnelId, share.tunnelName)

    -- If the system service already runs this tunnel, avoid spawning a duplicate connector.
    if state.system.active and (state.system.tunnel == tunnelId or state.system.tunnel == tName) then
        if not restartAfter then
            state.error = nil
            publish()
            return
        end
        runSystemctlPrivileged("restart", "notify.sys_started")
        return
    end

    local credsPath = resolveCredsPath(tunnelId, userCfgCache, sysCfgCache)
    if credsPath == nil then
        state.error = tr("err.no_creds", { name = tName })
        publish()
        return
    end
    if CONFIGS_DIR == nil then
        state.error = tr("err.data_dir")
        publish()
        return
    end
    local cfgPath = CONFIGS_DIR .. "/" .. slugify(tunnelId) .. ".yml"
    local wrote, wErr = writeTunnelConfigFile(tunnelId, credsPath, cfgPath)
    if not wrote then
        state.error = wErr
        publish()
        return
    end

    local unit = permUnitForTunnel(tunnelId)
    setBusy(tr("common.starting"))

    local function launchUnit()
        local argv = {
            "systemd-run",
            "--user",
            "--unit=" .. unit,
            "--collect",
            "--property=Description=Noctalia Cloudflare Tunnel (" .. tName .. ")",
            "cloudflared",
            "--no-autoupdate",
            "--config",
            cfgPath,
            "--metrics",
            "localhost:0",
            "tunnel",
            "run",
            tunnelId,
        }
        local ok = noctalia.runAsync(argv, function(res)
            if res == nil or res.exitCode ~= 0 then
                local msg = res and trim(res.stderr or "") or ""
                state.error = msg ~= "" and msg or tr("err.unit_start")
                finishBusy()
                return
            end
            userUnitStates[unit] = { active = true, activeState = "active", subState = "running" }
            noctalia.notify("Cloudflare Tunnel", tr("notify.perm_started", { name = share.label }))
            finishBusy()
            pollUserUnits()
            fetchTunnels(true)
        end, 8000)
        if not ok then
            state.error = tr("err.spawn", { cmd = "systemd-run" })
            finishBusy()
        end
    end

    if restartAfter or (userUnitStates[unit] and userUnitStates[unit].active) then
        noctalia.runAsync({ "systemctl", "--user", "stop", unit }, function()
            launchUnit()
        end, 6000)
    else
        launchUnit()
    end
end

local function stopPermanentShare(shareId)
    local share = findShareById(shareId)
    if share == nil then
        return
    end
    local tName = tunnelDisplayName(share.tunnelId, share.tunnelName)
    if state.system.active and (state.system.tunnel == share.tunnelId or state.system.tunnel == tName) then
        runSystemctlPrivileged("stop", "notify.sys_stopped")
        return
    end
    local unit = permUnitForTunnel(share.tunnelId)
    setBusy(tr("common.working"))
    local ok = noctalia.runAsync({ "systemctl", "--user", "stop", unit }, function(res)
        if res == nil or res.exitCode ~= 0 then
            local msg = res and trim(res.stderr or "") or ""
            if not msg:find("not loaded", 1, true) then
                state.error = msg ~= "" and msg or tr("err.unit_stop")
                finishBusy()
                return
            end
        end
        userUnitStates[unit] = nil
        noctalia.notify("Cloudflare Tunnel", tr("notify.perm_stopped", { name = share.label }))
        finishBusy()
        pollUserUnits()
        fetchTunnels(true)
    end, 8000)
    if not ok then
        state.error = tr("err.spawn", { cmd = "systemctl" })
        finishBusy()
    end
end

local function routeDnsForShare(tunnelId, hostname, onDone)
    noctalia.runAsync(
        { "cloudflared", "tunnel", "route", "dns", "--overwrite-dns", tunnelId, hostname },
        function(res)
            if res ~= nil and res.exitCode == 0 then
                noctalia.notify("Cloudflare Tunnel", tr("notify.dns_routed", { host = hostname }))
                onDone(true, nil)
            else
                local detail = res and trim(res.stderr or res.stdout or "") or "unknown error"
                onDone(false, detail)
            end
        end,
        15000
    )
end

local function savePermanentShare(payload)
    if type(payload) ~= "table" then
        return
    end
    local isEdit = type(payload.id) == "string" and payload.id ~= ""
    local hostname = trim(payload.hostname or "")
    local localUrl = trim(payload.localUrl or "")
    local portVal = parsePort(payload.port)
    local pathVal = trim(payload.path or "")
    local noTlsVerify = payload.noTlsVerify == true
    local syncConfig = payload.syncConfig == true
    local routeDns = payload.routeDns == true
    local restartNow = payload.restartNow ~= false
    local createNew = payload.createNewTunnel == true
    local newTunnelName = trim(payload.newTunnelName or "")
    local tunnelId = trim(payload.tunnelId or "")
    local label = trim(payload.label or "")

    if not isValidHostname(hostname) then
        state.error = tr("err.invalid_hostname")
        publish()
        return
    end
    if portVal ~= nil then
        localUrl = applyPortToUrl(localUrl, portVal)
    elseif not isValidLocalUrl(localUrl) then
        state.error = tr("err.invalid_port")
        publish()
        return
    end
    if not isValidLocalUrl(localUrl) then
        state.error = tr("err.invalid_local_url")
        publish()
        return
    end
    if not isValidIngressPath(pathVal) then
        state.error = tr("err.invalid_path")
        publish()
        return
    end
    if label == "" then
        label = hostname
    end

    local function commitShare(resolvedTunnelId, resolvedTunnelName)
        local share
        if isEdit then
            share = findShareById(payload.id)
        end
        local oldTunnelId = share and share.tunnelId or ""
        local wasRunningUser = oldTunnelId ~= ""
            and userUnitStates[permUnitForTunnel(oldTunnelId)]
            and userUnitStates[permUnitForTunnel(oldTunnelId)].active

        if share == nil then
            share = {
                id = uniqueShareId(label, storedShares),
                label = label,
                tunnelId = resolvedTunnelId,
                tunnelName = resolvedTunnelName,
                hostname = hostname,
                localUrl = localUrl,
                path = pathVal,
                noTlsVerify = noTlsVerify,
            }
            table.insert(storedShares, share)
        else
            share.label = label
            share.tunnelId = resolvedTunnelId
            share.tunnelName = resolvedTunnelName
            share.hostname = hostname
            share.localUrl = localUrl
            share.path = pathVal
            share.noTlsVerify = noTlsVerify
        end
        saveStoredShares(storedShares)

        local credsPath = resolveCredsPath(resolvedTunnelId, userCfgCache, sysCfgCache)
        if syncConfig and credsPath ~= nil then
            syncUserConfigYml(resolvedTunnelId, credsPath)
        end

        local function afterDns()
            noctalia.notify(
                "Cloudflare Tunnel",
                tr(isEdit and "notify.perm_saved" or "notify.perm_created", { name = share.label })
            )
            finishBusy()
            if wasRunningUser and restartNow then
                startPermanentShare(share.id, true)
            else
                fetchTunnels(true)
            end
        end

        if routeDns then
            routeDnsForShare(resolvedTunnelId, hostname, function(ok, errDetail)
                if not ok then
                    state.error = tr("err.route_dns", { detail = errDetail })
                end
                afterDns()
            end)
        else
            afterDns()
        end
    end

    if createNew then
        if not state.auth.loggedIn then
            state.error = tr("err.not_logged_in")
            publish()
            return
        end
        if not isValidTunnelRef(newTunnelName) then
            state.error = tr("err.invalid_tunnel_name")
            publish()
            return
        end
        setBusy(tr("common.working"))
        noctalia.runAsync(
            { "cloudflared", "tunnel", "create", "--output", "json", newTunnelName },
            function(res)
                if res == nil or res.exitCode ~= 0 then
                    local msg = res and trim(res.stderr or res.stdout or "") or ""
                    state.error = msg ~= "" and msg or tr("err.create_tunnel")
                    finishBusy()
                    return
                end
                local decoded = noctalia.json.decode(res.stdout or "")
                local createdId = type(decoded) == "table" and tostring(decoded.id or "") or ""
                if createdId == "" then
                    state.error = tr("err.create_tunnel")
                    finishBusy()
                    return
                end
                noctalia.notify("Cloudflare Tunnel", tr("notify.tunnel_created", { name = newTunnelName }))
                commitShare(createdId, newTunnelName)
            end,
            15000
        )
        return
    end

    if tunnelId == "" or not isValidTunnelRef(tunnelId) then
        state.error = tr("err.no_tunnel")
        publish()
        return
    end
    setBusy(tr("common.working"))
    commitShare(tunnelId, tunnelDisplayName(tunnelId, ""))
end

local deleteRemoteTunnel

local function deletePermanentShare(payload)
    local shareId = type(payload) == "table" and payload.id or tostring(payload or "")
    local share, idx = findShareById(shareId)
    if share == nil or idx == nil then
        return
    end
    if type(payload) == "table" and payload.deleteTunnel == true and share.tunnelId ~= "" then
        deleteRemoteTunnel({
            tunnelId = share.tunnelId,
            name = tunnelDisplayName(share.tunnelId, share.tunnelName),
            force = payload.force == true,
        })
        return
    end
    local tunnelId = share.tunnelId
    local removedLabel = share.label

    table.remove(storedShares, idx)
    saveStoredShares(storedShares)

    -- Check if any remaining share uses this same tunnelId.
    local stillUsed = false
    for _, s in ipairs(storedShares) do
        if s.tunnelId == tunnelId then
            stillUsed = true
            break
        end
    end

    -- Sync ~/.cloudflared/config.yml if this tunnel owns it.
    if userCfgCache.tunnel == tunnelId then
        local credsPath = resolveCredsPath(tunnelId, userCfgCache, sysCfgCache)
        if credsPath ~= nil and stillUsed then
            syncUserConfigYml(tunnelId, credsPath)
        end
    end

    local unit = permUnitForTunnel(tunnelId)
    if not stillUsed and userUnitStates[unit] and userUnitStates[unit].active then
        noctalia.runAsync({ "systemctl", "--user", "stop", unit }, function()
            userUnitStates[unit] = nil
            noctalia.notify("Cloudflare Tunnel", tr("notify.perm_removed", { name = removedLabel }))
            pollUserUnits()
        end, 6000)
    else
        noctalia.notify("Cloudflare Tunnel", tr("notify.perm_removed", { name = removedLabel }))
        publish()
    end
end

deleteRemoteTunnel = function(payload)
    if not state.cloudflaredInstalled then
        state.error = tr("no_cloudflared")
        publish()
        return
    end
    if not state.auth.loggedIn then
        state.error = tr("err.not_logged_in")
        publish()
        return
    end
    local tunnelId = trim(type(payload) == "table" and (payload.tunnelId or payload.id or "") or tostring(payload or ""))
    local force = type(payload) == "table" and payload.force == true or false
    if tunnelId == "" or not isValidTunnelRef(tunnelId) then
        state.error = tr("err.no_tunnel")
        publish()
        return
    end
    local displayName = tunnelDisplayName(tunnelId, type(payload) == "table" and payload.name or "")

    -- Warn/refuse if this tunnel is currently held by the running system service without force.
    if state.system.active and (state.system.tunnel == tunnelId or state.system.tunnel == displayName) and not force then
        state.error = tr("err.delete_tunnel") .. " (" .. cfg.systemService .. " is active — stop it or enable Force delete)"
        publish()
        return
    end

    setBusy(tr("common.working"))

    local function runDelete()
        local argv = { "cloudflared", "tunnel", "delete" }
        if force then
            table.insert(argv, "--force")
        end
        table.insert(argv, tunnelId)

        noctalia.runAsync(argv, function(res)
            if res == nil or res.exitCode ~= 0 then
                local msg = res and trim(res.stderr or res.stdout or "") or ""
                state.error = msg ~= "" and msg or tr("err.delete_tunnel")
                finishBusy()
                return
            end

            -- Clean up local share records matching this tunnel.
            local remaining = {}
            local removedAny = false
            for _, s in ipairs(storedShares) do
                if s.tunnelId == tunnelId or s.tunnelName == tunnelId then
                    removedAny = true
                else
                    table.insert(remaining, s)
                end
            end
            if removedAny then
                storedShares = remaining
                saveStoredShares(storedShares)
            end

            -- Clean up local credential JSON (strict UUID check), dangling user config, and generated runtime config if present.
            if isUuid(tunnelId) then
                local localCreds = CLOUDFLARED_DIR .. "/" .. tunnelId .. ".json"
                if noctalia.fileExists(localCreds) then
                    noctalia.removeFile(localCreds)
                end
            end
            if userCfgCache.tunnel == tunnelId and noctalia.fileExists(USER_CONFIG_PATH) then
                if not noctalia.fileExists(USER_CONFIG_BACKUP) then
                    local existing = noctalia.readFile(USER_CONFIG_PATH)
                    if type(existing) == "string" and existing ~= "" then
                        noctalia.writeFile(USER_CONFIG_BACKUP, existing)
                    end
                end
                noctalia.removeFile(USER_CONFIG_PATH)
            end
            invalidateCaches()
            if CONFIGS_DIR ~= nil then
                local genCfg = CONFIGS_DIR .. "/" .. slugify(tunnelId) .. ".yml"
                if noctalia.fileExists(genCfg) then
                    noctalia.removeFile(genCfg)
                end
            end

            -- Drop deleted tunnel from cached list right away before refetching.
            local nextTunnels = {}
            for _, t in ipairs(state.tunnels) do
                if t.id ~= tunnelId then
                    table.insert(nextTunnels, t)
                end
            end
            state.tunnels = nextTunnels

            noctalia.notify("Cloudflare Tunnel", tr("notify.tunnel_deleted", { name = displayName }))
            finishBusy()
            pollUserUnits()
            fetchTunnels(true)
        end, 20000)
    end

    local unit = permUnitForTunnel(tunnelId)
    if userUnitStates[unit] and userUnitStates[unit].active then
        noctalia.runAsync({ "systemctl", "--user", "stop", unit }, function()
            userUnitStates[unit] = nil
            runDelete()
        end, 6000)
    else
        runDelete()
    end
end

local function syncToSystemService()
    if SYS_SYNC_TMP_PATH == nil then
        state.error = tr("err.data_dir")
        publish()
        return
    end
    if not isValidAbsolutePath(cfg.systemConfigPath) then
        state.error = tr("err.invalid_config_path")
        publish()
        return
    end
    if not noctalia.fileExists(USER_CONFIG_PATH) then
        state.error = tr("err.sync_sys", { path = cfg.systemConfigPath })
        publish()
        return
    end
    local parsedUser = parseConfigYml(USER_CONFIG_PATH)
    if parsedUser.tunnel == "" or primaryRoute(parsedUser) == nil then
        state.error = tr("err.sync_sys", { path = cfg.systemConfigPath })
        publish()
        return
    end
    local raw = noctalia.readFile(USER_CONFIG_PATH)
    if type(raw) ~= "string" or raw == "" then
        state.error = tr("err.sync_sys", { path = cfg.systemConfigPath })
        publish()
        return
    end
    local argv = splitTokens(cfg.privilegeCommand)
    if #argv == 0 then
        state.error = tr("err.invalid_privilege_cmd")
        publish()
        return
    end
    noctalia.writeFile(SYS_SYNC_TMP_PATH, raw)
    table.insert(argv, "install")
    table.insert(argv, "-m")
    table.insert(argv, "0644")
    table.insert(argv, SYS_SYNC_TMP_PATH)
    table.insert(argv, cfg.systemConfigPath)

    setBusy(tr("common.working"))
    noctalia.runAsync(argv, function(res)
        if res == nil or res.exitCode ~= 0 then
            local authErr = extractAuthError(res)
            local msg = res and trim(res.stderr or "") or ""
            state.error = authErr or (msg ~= "" and msg or tr("err.sync_sys", { path = cfg.systemConfigPath }))
            finishBusy()
            return
        end
        local rArgv = splitTokens(cfg.privilegeCommand)
        table.insert(rArgv, "systemctl")
        table.insert(rArgv, "restart")
        table.insert(rArgv, cfg.systemService)
        noctalia.runAsync(rArgv, function(rRes)
            if rRes == nil or rRes.exitCode ~= 0 then
                local msg = rRes and trim(rRes.stderr or "") or ""
                state.error = extractAuthError(rRes) or (msg ~= "" and msg or tr("err.system_service", { unit = cfg.systemService }))
            else
                noctalia.notify("Cloudflare Tunnel", tr("notify.sys_synced", {
                    path = cfg.systemConfigPath,
                    unit = cfg.systemService,
                }))
            end
            finishBusy()
            pollSystemUnit()
        end, 30000)
    end, 30000)
end

local function fetchLogs(unitName, isSystem, label)
    if not isValidUnitName(unitName) or polling.logs then
        return
    end
    polling.logs = true
    state.logsTarget = label or unitName
    state.logsOutput = ""
    publish()

    local argv
    if isSystem then
        argv = { "journalctl", "-u", unitName, "-n", "120", "--no-pager", "-o", "short-iso" }
    else
        argv = { "journalctl", "--user", "-u", unitName, "-n", "120", "--no-pager", "-o", "short-iso" }
    end

    noctalia.runAsync(argv, function(res)
        polling.logs = false
        if res ~= nil then
            local out = trim(res.stdout or "")
            if out == "" then
                out = trim(res.stderr or "")
            end
            state.logsOutput = out
        else
            state.logsOutput = ""
        end
        publish()
    end, 6000)
end

local function startLogin()
    if not state.cloudflaredInstalled then
        state.error = tr("no_cloudflared")
        publish()
        return
    end
    state.auth.awaiting = true
    state.error = nil
    publish()
    local ok = noctalia.runInTerminal("cloudflared tunnel login")
    if ok then
        noctalia.notify("Cloudflare Tunnel", tr("notify.login_started"))
    else
        state.auth.awaiting = false
        state.error = tr("err.spawn", { cmd = "terminal" })
        publish()
    end
end

local function doLogout()
    if noctalia.fileExists(CERT_PATH) then
        local ok, err = noctalia.removeFile(CERT_PATH)
        if not ok then
            state.error = err or tr("err.logout")
            publish()
            return
        end
    end
    state.auth.loggedIn = false
    state.auth.awaiting = false
    state.tunnels = {}
    wasLoggedIn = false
    noctalia.notify("Cloudflare Tunnel", tr("notify.logout_done"))
    publish()
end

local function togglePrimary()
    -- If any temporary share is running on defaultPort, stop it; otherwise start one.
    local portStr = tostring(cfg.defaultPort)
    if tempPortsActive[portStr] then
        stopTempPort(cfg.defaultPort)
    else
        startTempPort(cfg.defaultPort)
    end
end

local function handleCommand(action, payload)
    if action == "dismiss_error" or action == "dismiss-error" then
        state.error = nil
        publish()
        return
    end
    if action == "clear_logs" then
        state.logsOutput = nil
        state.logsTarget = nil
        publish()
        return
    end
    if action == "refresh" then
        state.error = nil
        invalidateCaches()
        pollAll(true)
        return
    end
    if action == "open_dashboard" or action == "open-dashboard" then
        noctalia.runAsync({ "xdg-open", DASHBOARD_URL })
        return
    end
    if action == "open_url" or action == "open-url" then
        local url = type(payload) == "table" and payload.url or tostring(payload or "")
        url = trim(url)
        if not url:find("[%c]") and url:match("^https?://[%w%.%-:%[%]/%?&=_%+~#@%%]+$") then
            noctalia.runAsync({ "xdg-open", url })
        end
        return
    end
    if action == "open_config_dir" or action == "open-config-dir" then
        noctalia.mkdirAll(CLOUDFLARED_DIR)
        noctalia.openPath(CLOUDFLARED_DIR)
        return
    end
    if action == "view_logs" then
        if type(payload) == "table" then
            fetchLogs(payload.unit, payload.isSystem == true, payload.label)
        end
        return
    end
    if action == "login" then
        startLogin()
        return
    end
    if action == "logout" then
        doLogout()
        return
    end

    if state.busy then
        return
    end

    if action == "temp_start" or action == "quick-start" then
        local port = type(payload) == "table" and payload.port or payload
        startTempPort(port)
    elseif action == "temp_stop" or action == "quick-stop" then
        local port = type(payload) == "table" and payload.port or payload
        stopTempPort(port)
    elseif action == "quick-toggle" then
        local p = parsePort(payload) or cfg.defaultPort
        if tempPortsActive[tostring(p)] then
            stopTempPort(p)
        else
            startTempPort(p)
        end
    elseif action == "perm_start" then
        local id = type(payload) == "table" and payload.id or tostring(payload or "")
        startPermanentShare(id, false)
    elseif action == "perm_restart" then
        local id = type(payload) == "table" and payload.id or tostring(payload or "")
        startPermanentShare(id, true)
    elseif action == "perm_stop" then
        local id = type(payload) == "table" and payload.id or tostring(payload or "")
        stopPermanentShare(id)
    elseif action == "perm_save" then
        savePermanentShare(payload)
    elseif action == "perm_delete" then
        deletePermanentShare(payload)
    elseif action == "tunnel_delete" or action == "tunnel-delete" then
        deleteRemoteTunnel(payload)
    elseif action == "tunnel-delete-force" then
        deleteRemoteTunnel({ tunnelId = tostring(payload or ""), force = true })
    elseif action == "sys_start" or action == "sys-start" then
        runSystemctlPrivileged("start", "notify.sys_started")
    elseif action == "sys_stop" or action == "sys-stop" then
        runSystemctlPrivileged("stop", "notify.sys_stopped")
    elseif action == "sys_enable_boot" or action == "sys-enable-boot" then
        runSystemctlPrivileged("enable", "notify.sys_enabled")
    elseif action == "sys_disable_boot" or action == "sys-disable-boot" then
        runSystemctlPrivileged("disable", "notify.sys_disabled")
    elseif action == "sys_sync" then
        syncToSystemService()
    elseif action == "toggle-primary" then
        togglePrimary()
    end
end

noctalia.state.watch(COMMAND_KEY, function(cmd)
    if type(cmd) ~= "table" then
        return
    end
    local nonce = tonumber(cmd._n) or 0
    if nonce <= lastNonce then
        return
    end
    lastNonce = nonce
    handleCommand(cmd.action, cmd)
end)

function onIpc(event, payload)
    handleCommand(tostring(event or ""), payload)
end

function onConfigChanged()
    cfg = readCfg()
    state.defaultPort = cfg.defaultPort
    state.presetPorts = cfg.presets
    state.confirmDestructive = cfg.confirmDestructive
    state.system.unit = cfg.systemService
    state.system.configPath = cfg.systemConfigPath
    invalidateCaches()
    noctalia.setUpdateInterval(cfg.pollMs)
    pollAll(true)
end

function update()
    local waitingTemp = false
    for portStr, _ in pairs(tempPortsActive) do
        if (tempUrls[portStr] or "") == "" then
            waitingTemp = true
            break
        end
    end
    if waitingTemp then
        noctalia.setUpdateInterval(1000)
    elseif state.auth.awaiting then
        noctalia.setUpdateInterval(1500)
    else
        noctalia.setUpdateInterval(cfg.pollMs)
    end
    pollAll(false)
end

noctalia.setUpdateInterval(cfg.pollMs)
pollAll(true)
