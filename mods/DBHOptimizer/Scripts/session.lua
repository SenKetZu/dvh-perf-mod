-- Client/server session tuning for Drive Beyond Horizons.
--
-- The client-server case is the worst-performing one (measured 20.6 fps / 48.6 ms on a
-- client connected to a friend's host, vs 120 fps in menus). This module reacts when a
-- networked session is detected and applies host-side and client-side optimizations.
--
-- Host-FPS investigation (2026-12-28, logged in docs/FINDINGS.md):
--   * The game's NetDriver is /Script/SteamCoreSockets.SteamCoreSocketsNetDriver with
--     NetServerMaxTickRate=60, MaxNetTickRate=60 and bClampListenServerTickRate=false.
--     Replication therefore runs 60x/s over the live actor set: 800+ replicated actors,
--     of which ~370 bAlwaysRelevant (fences, hay, cows...), 100+ at NetUpdateFrequency
--     100 Hz (PCG landscape, cows, roads, weather, player...). Per net tick the server
--     does a relevancy + dormancy + property-diff pass for every connection, so host
--     CPU cost scales linearly with the number of clients -> each client costs host FPS.
--   * Engine bSmoothFrameRate is on with SmoothedFrameRateRange LowerBound=30. Below
--     30 fps the engine clamps DeltaSeconds to 1/30, i.e. the game runs in slow motion.
--     When the host slows down, every client follows (server-authoritative sim/clock),
--     which matches the reported "clients move at the host's speed".
--
--   Host (HasAuthority=true + NetDriver):
--     * NetServerMaxTickRate / MaxNetTickRate -> 30 (halves replication work per second)
--       NOTE: we intentionally do NOT enable bClampListenServerTickRate - with a 30 Hz
--       net tick rate it caps the host's own frame rate at 30 fps.
--     * net.UseAdaptiveNetUpdateFrequency 1 + net.DormancyEnable 1 (server CPU/bandwidth)
--
--   Both sides:
--     * gc.TimeBetweenPurgingPendingKillObjects 45 (game ships 15 = very aggressive GC)
--     * lower the engine frame-rate smoothing lower bound (30 -> 10) so a session running
--       below 30 fps does not enter slow motion (slow motion on a listen server makes
--       every client move in slow motion too).
--
--   Client:
--     * throttle every-frame ticking on cosmetic-only decorative actors that are far
--       from the local pawn (TickInterval 0.25s). Purely local/visual; never touches
--       replicated gameplay state.
--
-- Every step is guarded with pcall and logged once, so a property that doesn't exist on
-- this build can never break the mod or the game.

local config = require("config")
local log    = require("log")
local engine = require("engine")

local M = {}

local S = {
    started         = false,
    handle          = nil,
    sessionSeen     = false,
    sessionApplied  = false,
    role            = "none",
    driverKey       = "",
    netDriverName   = "",
    hostApplied     = false,
    hostTickRate    = nil,
    throttleTimer   = 0,
    throttledTotal  = 0,
    cosmeticSet     = {},
}

for _, name in ipairs(config.COSMETIC_TICK_CLASSES or {}) do
    S.cosmeticSet[name] = true
end

----------------------------------------------------------------------------
-- NetDriver discovery / host tuning
----------------------------------------------------------------------------

local function findNetDriver()
    -- Preferred: the world's NetDriver property (works for subclass drivers such as
    -- /Script/SteamCoreSockets.SteamCoreSocketsNetDriver, which the game uses).
    local world = engine.getWorld()
    if engine.isValid(world) then
        local ok, nd = pcall(function() return world.NetDriver end)
        if ok and engine.isValid(nd) then
            local okc, cn = pcall(function() return nd:GetClass():GetFName():ToString() end)
            return nd, (okc and cn or "NetDriver")
        end
    end
    local candidates = { "NetDriver", "IpNetDriver", "DemoNetDriver", "SteamCoreSocketsNetDriver" }
    for _, shortName in ipairs(candidates) do
        local ok, obj = pcall(FindFirstOf, shortName)
        if ok and engine.isValid(obj) then
            return obj, shortName
        end
    end
    return nil, nil
end

local function readProp(obj, name)
    local ok, v = pcall(function() return obj[name] end)
    if ok then return v end
    return nil
end

local function writeProp(obj, name, value)
    local ok, err = pcall(function() obj[name] = value end)
    if ok then return true end
    -- fallback to SetPropertyValue
    local ok2, err2 = pcall(function() return obj:SetPropertyValue(name, value) end)
    if ok2 then return true end
    return false, tostring(err) .. " | " .. tostring(err2)
end

local function tuneHost(netDriver, driverName)
    local before = {
        NetServerMaxTickRate       = readProp(netDriver, "NetServerMaxTickRate"),
        MaxNetTickRate             = readProp(netDriver, "MaxNetTickRate"),
        bClampListenServerTickRate = readProp(netDriver, "bClampListenServerTickRate"),
        MaxClientRate              = readProp(netDriver, "MaxClientRate"),
        MaxInternetClientRate      = readProp(netDriver, "MaxInternetClientRate"),
    }

    log.info(string.format("session host tune: %s before -> NetServerMaxTickRate=%s MaxNetTickRate=%s bClampListenServerTickRate=%s MaxClientRate=%s MaxInternetClientRate=%s",
        tostring(driverName), tostring(before.NetServerMaxTickRate), tostring(before.MaxNetTickRate),
        tostring(before.bClampListenServerTickRate), tostring(before.MaxClientRate), tostring(before.MaxInternetClientRate)))

    local function lowerIfNeeded(prop, target)
        local cur = tonumber(readProp(netDriver, prop)) or 0
        if cur == 0 or cur > target then
            local ok, err = writeProp(netDriver, prop, target)
            if not ok then
                log.warn(string.format("session host: %s write failed: %s", prop, tostring(err)))
            end
        end
    end

    lowerIfNeeded("NetServerMaxTickRate", config.SESSION_HOST_TICK_RATE)
    lowerIfNeeded("MaxNetTickRate", config.SESSION_HOST_MAX_NET_TICK)

    -- Deliberately NOT setting bClampListenServerTickRate=true: on a listen server that
    -- clamps the host's own frame rate to NetServerMaxTickRate (30 fps cap).

    local after = {
        NetServerMaxTickRate       = readProp(netDriver, "NetServerMaxTickRate"),
        MaxNetTickRate             = readProp(netDriver, "MaxNetTickRate"),
        bClampListenServerTickRate = readProp(netDriver, "bClampListenServerTickRate"),
    }
    S.hostTickRate = tonumber(after.NetServerMaxTickRate)
    log.info(string.format("session host tune: after -> NetServerMaxTickRate=%s MaxNetTickRate=%s bClampListenServerTickRate=%s",
        tostring(after.NetServerMaxTickRate), tostring(after.MaxNetTickRate), tostring(after.bClampListenServerTickRate)))
end

----------------------------------------------------------------------------
-- Client-side cosmetic tick throttling
----------------------------------------------------------------------------

local function actorLocation(actor)
    local ok, loc = pcall(function() return actor.RootComponent:K2_GetComponentLocation() end)
    if ok and loc ~= nil then
        local x, y, z = tonumber(loc.X), tonumber(loc.Y), tonumber(loc.Z)
        if x and y and z then return x, y, z end
    end
    -- fallback: AActor:K2_GetActorLocation() UFunction (GetActorLocation is not callable)
    local ok2, loc2 = pcall(function() return actor:K2_GetActorLocation() end)
    if ok2 and loc2 ~= nil then
        local x, y, z = tonumber(loc2.X), tonumber(loc2.Y), tonumber(loc2.Z)
        if x and y and z then return x, y, z end
    end
    return nil
end

local function throttleCosmeticTicks()
    local pc = engine.getPlayerController()
    local pawn = nil
    if pc then
        local ok, p = pcall(function() return pc.Pawn end)
        if ok and engine.isValid(p) then pawn = p end
    end
    local px, py, pz = nil, nil, nil
    if pawn then px, py, pz = actorLocation(pawn) end
    if not px then return 0 end

    local r2 = config.COSMETIC_THROTTLE_RADIUS * config.COSMETIC_THROTTLE_RADIUS
    local interval = config.COSMETIC_THROTTLE_INTERVAL
    local changed = 0

    for className in pairs(S.cosmeticSet) do
        local ok, actors = pcall(FindAllOf, className)
        if ok and type(actors) == "table" then
            for i = 1, #actors do
                local actor = actors[i]
                if engine.isValid(actor) then
                    local ax, ay, az = actorLocation(actor)
                    if ax then
                        local dx, dy, dz = ax - px, ay - py, az - pz
                        if (dx * dx + dy * dy + dz * dz) > r2 then
                            local okTick, cur = pcall(function()
                                local t = actor.PrimaryActorTick
                                if t == nil then return nil end
                                return t.TickInterval
                            end)
                            local curInterval = tonumber(cur) or 0
                            if curInterval < interval then
                                local okSet = pcall(function() actor.PrimaryActorTick.TickInterval = interval end)
                                if okSet then changed = changed + 1 end
                            end
                        end
                    end
                end
            end
        end
    end
    if changed > 0 then
        S.throttledTotal = S.throttledTotal + changed
        log.info(string.format("session client: throttled %d cosmetic actors to %.2fs (total %d)", changed, interval, S.throttledTotal))
    end
    return changed
end

----------------------------------------------------------------------------
-- Session watcher
----------------------------------------------------------------------------

local function tuneSmoothing()
    local eng = engine.getEngine()
    if not engine.isValid(eng) then return end
    local okSf, sf = pcall(function() return eng.SmoothedFrameRateRange end)
    if not okSf or sf == nil then return end
    local okL, low = pcall(function() return sf.LowerBound.Value end)
    local okU, up = pcall(function() return sf.UpperBound.Value end)
    if not okL or not okU then return end
    local lower = tonumber(low) or 0
    local upper = tonumber(up) or 0

    local wantLower = config.SESSION_SMOOTH_LOWER
    local wantUpper = upper
    if upper > 0 and upper < config.SESSION_SMOOTH_UPPER_MIN then
        wantUpper = config.SESSION_SMOOTH_UPPER_MIN
    end
    if lower <= wantLower and wantUpper == upper then return end

    local ok, err = pcall(function()
        eng.SmoothedFrameRateRange = {
            LowerBound = { Type = 1, Value = wantLower },
            UpperBound = { Type = 1, Value = wantUpper },
        }
    end)
    if not ok then
        log.warn("session: frame smoothing write failed: " .. tostring(err))
        return
    end
    local okL2, low2 = pcall(function() return eng.SmoothedFrameRateRange.LowerBound.Value end)
    local okU2, up2 = pcall(function() return eng.SmoothedFrameRateRange.UpperBound.Value end)
    log.info(string.format("session: frame smoothing range %s..%s -> %s..%s (slow-motion below lower bound removed)",
        tostring(lower), tostring(upper), tostring(okL2 and low2 or "?"), tostring(okU2 and up2 or "?")))
end

local function applyBothSides()
    local gcOk, gcErr = engine.execConsole("gc.TimeBetweenPurgingPendingKillObjects " .. tostring(config.SESSION_GC_INTERVAL))
    if not gcOk then
        log.warn("session: gc interval set failed: " .. tostring(gcErr))
    end
    tuneSmoothing()
end

local function poll()
    local world = engine.getWorld()
    if not engine.isValid(world) then return end

    local netDriver, driverName = findNetDriver()
    local authority = false
    local okAuth, a = pcall(function() return world:HasAuthority() end)
    if okAuth and a ~= nil then authority = a == true end

    -- A networked session exists when a NetDriver is present (menus/standalone have none).
    local inSession = netDriver ~= nil
    local role = inSession and (authority and "host" or "client") or "none"
    local driverKey = inSession and (tostring(driverName) .. ":" .. tostring(netDriver:GetAddress())) or ""

    if role == S.role and driverKey == S.driverKey and S.sessionApplied then
        return
    end

    local changed = (S.role ~= role)
    S.role = role
    S.driverKey = driverKey
    S.netDriverName = driverName or ""

    if not inSession then
        S.sessionApplied = false
        S.hostApplied = false
        return
    end

    S.sessionSeen = true
    log.info(string.format("session detected: role=%s world=%s netDriver=%s%s",
        S.role, tostring(world:GetFullName()), tostring(driverName), changed and " (role changed)" or ""))

    applyBothSides()

    S.hostApplied = false
    if authority then
        if netDriver then
            tuneHost(netDriver, driverName)
            S.hostApplied = true
        else
            log.info("session host: no NetDriver object found yet (authority only)")
        end
    end

    S.sessionApplied = true
    S.throttleTimer = 0
    log.info("session tuning applied (role=" .. S.role .. ")")
end

local function onTick()
    if not S.started then return end
    pcall(poll)
    -- client: re-run cosmetic throttling periodically (new actors stream in as you drive)
    if S.sessionApplied and S.role == "client" then
        S.throttleTimer = S.throttleTimer + config.SESSION_POLL_MS
        if S.throttleTimer >= 10000 then
            S.throttleTimer = 0
            pcall(throttleCosmeticTicks)
        end
    end
end

function M.start()
    if S.started then return true end
    S.started = true
    local ok, handle = pcall(LoopInGameThreadWithDelay, config.SESSION_POLL_MS, onTick)
    if not ok or handle == nil then
        S.started = false
        log.warn("session watcher not started: " .. tostring(handle))
        return false
    end
    S.handle = handle
    log.info("session watcher armed (poll " .. tostring(config.SESSION_POLL_MS) .. "ms)")
    return true
end

function M.statusLine()
    if not S.started then return "stopped" end
    if not S.sessionApplied then
        return "waiting for session"
    end
    return string.format("role=%s driver=%s gc=%s hostApplied=%s tick=%s throttled=%d",
        S.role, (S.netDriverName ~= "" and S.netDriverName or "-"),
        tostring(config.SESSION_GC_INTERVAL), tostring(S.hostApplied),
        tostring(S.hostTickRate or "-"), S.throttledTotal)
end

-- Manual re-application (dbh.session apply).
function M.applyNow()
    S.sessionApplied = false
    S.hostApplied = false
    poll()
    if S.role == "client" then pcall(throttleCosmeticTicks) end
    return M.statusLine()
end

function M.role()
    return S.role
end

----------------------------------------------------------------------------
-- Host-side replication trimming (world-generation actors replicated at 100 Hz)
----------------------------------------------------------------------------
-- Measured on the host: 833 replicated actors, 373 bAlwaysRelevant, SLLandscapePCG
-- (444-1202 instances) and PRRoad at NetUpdateFrequency=100 Hz. Those are static world
-- geometry/worldgen actors; replicating them at 100 Hz to every client is pure waste.
-- Only allowed on the authority (host); purely a replication-rate change (no sim change).

local REP_TRIM = {
    { class = "SLLandscapePCG", hz = 1 },
    { class = "PRRoad", hz = 1 },
    { class = "PRRoadState", hz = 1 },
    { class = "BP_Fence_Wire_C", hz = 2 },
    { class = "BP_Fence_E_C", hz = 2 },
    { class = "BP_Fence_G_C", hz = 2 },
    { class = "BP_Paille_A_C", hz = 2 },
    { class = "BP_Paille_B_C", hz = 2 },
    { class = "BP_PoopCow_A_C", hz = 2 },
    { class = "BP_PoopCow_B_C", hz = 2 },
    { class = "BP_Cow_C", hz = 5 },
    { class = "GasBarrelGaz_C", hz = 2 },
    { class = "SmallGasBarrel_C", hz = 2 },
    { class = "WaterTank_C", hz = 2 },
}

function M.trimReplication()
    local world = engine.getWorld()
    local authority = false
    local okAuth, a = pcall(function() return world and world:HasAuthority() end)
    if okAuth and a ~= nil then authority = a == true end
    if not authority then
        return "replication trim skipped: only the host (HasAuthority) may trim replication"
    end

    local changedFreq, changedAlways, total = 0, 0, 0
    for _, entry in ipairs(REP_TRIM) do
        local ok, actors = pcall(FindAllOf, entry.class)
        if ok and type(actors) == "table" then
            for i = 1, #actors do
                local actor = actors[i]
                if engine.isValid(actor) then
                    total = total + 1
                    local okF, curF = pcall(function() return actor.NetUpdateFrequency end)
                    local cur = tonumber(curF)
                    if okF and cur and cur > entry.hz then
                        local okSet = pcall(function() actor.NetUpdateFrequency = entry.hz end)
                        if okSet then changedFreq = changedFreq + 1 end
                    end
                    local okA, curA = pcall(function() return actor.bAlwaysRelevant end)
                    if okA and curA == true then
                        local okSet2 = pcall(function() actor.bAlwaysRelevant = false end)
                        if okSet2 then changedAlways = changedAlways + 1 end
                    end
                end
            end
        end
    end
    local msg = string.format("replication trim: %d actors matched, %d NetUpdateFrequency lowered, %d bAlwaysRelevant cleared",
        total, changedFreq, changedAlways)
    log.info(msg)
    return msg
end

return M
