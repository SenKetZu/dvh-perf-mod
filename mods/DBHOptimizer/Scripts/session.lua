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

-- Authority detection.
-- NOTE: UWorld has no HasAuthority(); it lives on AActor/UWorld::GetNetMode(). Using
-- world:HasAuthority() inside pcall silently returned false, so the host was classified as a
-- client and host tuning never ran. We now check the PlayerController first, then NetMode.
local function isAuthority(world)
    local pc = engine.getPlayerController()
    if engine.isValid(pc) then
        local ok, a = pcall(function() return pc:HasAuthority() end)
        if ok and a ~= nil then return a == true end
    end
    if engine.isValid(world) then
        local ok, mode = pcall(function() return world:GetNetMode() end)
        if ok and mode ~= nil then
            -- ENetMode: 0 Standalone, 1 DedicatedServer, 2 ListenServer, 3 Client
            local nm = tonumber(mode)
            if nm ~= nil then return nm ~= 3 end
        end
        local okGm, gm = pcall(function() return world.AuthorityGameMode end)
        if okGm and engine.isValid(gm) then return true end
    end
    return false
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
    local authority = isAuthority(world)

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
-- REMOVED (2026-12-28): host-side replication trim
----------------------------------------------------------------------------
-- Lowering NetUpdateFrequency / clearing bAlwaysRelevant on world-generation actors
-- (PRRoad, PRRoadState, SLLandscapePCG, fences...) BROKE the clients: they stopped seeing
-- the road, because road state is replicated from the host and needs its normal update
-- rate / relevancy. The trim only bought ~1.9 fps (+2.4 ms) on the host anyway.
-- It is intentionally NOT part of the mod: never lower replication of worldgen actors on
-- a listen server. `dbh.reptrim` is gone; do not reintroduce it without a per-class safe
-- list that excludes road/landscape state.
--
-- For reference, the measured host cost was:
--   physics off (p.Chaos.Simulation.Enable 0): 44.7 -> 50.1 fps (+5.4 fps / ~2.4 ms)
--   769 actor ticks off: no gain (40.7 vs 46.4 fps) - actor ticks are not the bottleneck
--   res 50%: +0.33 ms only - the host is CPU (game-thread) bound, not fill-rate bound
--   render presets (shadows/AA/SSR/AO/bloom/cloud/DF/foliage/grass/detail/view): all
--     within noise on the host
--   NetServerMaxTickRate/MaxNetTickRate 60 -> 30: kept (helps per-client host replication)

return M
