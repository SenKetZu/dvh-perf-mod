-- World / actor / component audit. Helps decide what to throttle or strip.
-- Everything here runs on demand from the console (it stalls the game thread while it scans).

local config = require("config")
local log    = require("log")
local engine = require("engine")

local M = {}

local COMPONENT_CLASSES = {
    "StaticMeshComponent",
    "InstancedStaticMeshComponent",
    "HierarchicalInstancedStaticMeshComponent",
    "SkeletalMeshComponent",
    "SplineMeshComponent",
    "NiagaraComponent",
    "ParticleSystemComponent",
    "DecalComponent",
    "PointLightComponent",
    "SpotLightComponent",
    "RectLightComponent",
    "DirectionalLightComponent",
    "SkyLightComponent",
    "ExponentialHeightFogComponent",
    "PostProcessComponent",
    "VolumetricCloudComponent",
    "PCGComponent",
    "AudioComponent",
    "BoxComponent",
    "CapsuleComponent",
    "SphereComponent",
    "LandscapeComponent",
    "WidgetComponent",
    "TextRenderComponent",
}

local function sortedPairs(hist)
    local list = {}
    for name, count in pairs(hist) do
        list[#list + 1] = { name = name, count = count }
    end
    table.sort(list, function(a, b)
        if a.count == b.count then return a.name < b.name end
        return a.count > b.count
    end)
    return list
end

local function classNameOf(obj)
    local ok, name = pcall(function()
        return obj:GetClass():GetFName():ToString()
    end)
    if ok and type(name) == "string" then return name end
    return "<unknown>"
end

local function safeFindAllOf(shortClassName)
    local ok, res = pcall(FindAllOf, shortClassName)
    if ok and type(res) == "table" then return res end
    if not ok then
        log.warn(string.format("FindAllOf('%s') failed: %s", shortClassName, tostring(res)))
    end
    return {}
end

local function getActors()
    local t0 = os.clock()
    local actors = safeFindAllOf("Actor")
    local elapsed = os.clock() - t0
    if #actors > 0 then
        return actors, elapsed, "FindAllOf('Actor')"
    end

    -- fallback: scan every UObject
    t0 = os.clock()
    local list = {}
    local actorClass = StaticFindObject("/Script/Engine.Actor")
    if engine.isValid(actorClass) then
        ForEachUObject(function(obj)
            local ok, isA = pcall(function() return obj:IsA(actorClass) end)
            if ok and isA then list[#list + 1] = obj end
        end)
    end
    return list, os.clock() - t0, "ForEachUObject + IsA(Actor)"
end

local function countUObjects()
    local t0 = os.clock()
    local count = 0
    ForEachUObject(function() count = count + 1 end)
    return count, os.clock() - t0
end

-- Reads PrimaryActorTick.{bCanEverTick, TickInterval} for every actor.
local function analyzeTicks(actors)
    local hist = {}
    local readable = 0
    local unreadable = 0
    local canEver = 0
    local everyFrame = 0
    local throttled = 0

    local t0 = os.clock()
    for i = 1, #actors do
        local actor = actors[i]
        local cls = classNameOf(actor)
        local rec = hist[cls]
        if not rec then
            rec = { total = 0, canEver = 0, everyFrame = 0, throttled = 0 }
            hist[cls] = rec
        end
        rec.total = rec.total + 1

        local ok, ce, interval = pcall(function()
            local tick = actor.PrimaryActorTick
            if tick == nil then return nil, nil end
            return tick.bCanEverTick, tick.TickInterval
        end)

        if ok and type(ce) == "boolean" then
            readable = readable + 1
            if ce then
                canEver = canEver + 1
                rec.canEver = rec.canEver + 1
                local iv = tonumber(interval) or 0
                if iv <= 0 then
                    everyFrame = everyFrame + 1
                    rec.everyFrame = rec.everyFrame + 1
                else
                    throttled = throttled + 1
                    rec.throttled = rec.throttled + 1
                end
            end
        else
            unreadable = unreadable + 1
        end
    end
    local elapsed = os.clock() - t0

    return {
        hist = hist,
        readable = readable,
        unreadable = unreadable,
        canEver = canEver,
        everyFrame = everyFrame,
        throttled = throttled,
        elapsed = elapsed,
    }
end

-- Fast audit: world, actor classes, tick flags, component counts.
function M.runAudit(outputDevice)
    local lines = {}
    local function add(fmt, ...) lines[#lines + 1] = string.format(fmt, ...) end

    local world = engine.getWorld()
    local pc = engine.getPlayerController()
    local worldName = "<none>"
    if world then
        local ok, n = pcall(function() return world:GetFullName() end)
        if ok then worldName = tostring(n) end
    end
    local pcName = "<none>"
    if pc then
        local ok, n = pcall(function() return pc:GetFullName() end)
        if ok then pcName = tostring(n) end
    end

    add("== DBHOptimizer audit ==")
    add("when         : %s", os.date("%Y-%m-%d %H:%M:%S"))
    add("world        : %s", worldName)
    add("controller   : %s", pcName)
    add("net          : %s", table.concat(engine.probeNet(pc, world), " | "))
    add("engine       : %s | UE4SS %s | EngineTickAvailable=%s",
        engine.getUnrealVersion(), engine.getUe4ssVersion(), tostring(EngineTickAvailable))

    local ucount, utime = countUObjects()
    add("UObjects     : %d (counted in %.2fs)", ucount, utime)

    local actors, atime, asrc = getActors()
    add("actors       : %d (%s, %.2fs)", #actors, asrc, atime)

    local actorHist = {}
    for i = 1, #actors do
        local cls = classNameOf(actors[i])
        actorHist[cls] = (actorHist[cls] or 0) + 1
    end
    local sortedActors = sortedPairs(actorHist)
    add("")
    add("-- actor classes (top %d of %d) --", math.min(40, #sortedActors), #sortedActors)
    for i = 1, math.min(40, #sortedActors) do
        add("  %6d  %s", sortedActors[i].count, sortedActors[i].name)
    end

    if #actors > 0 then
        local ticks = analyzeTicks(actors)
        add("")
        add("-- actor tick flags (%.2fs) --", ticks.elapsed)
        add("  readable=%d unreadable=%d | bCanEverTick=%d | every-frame(interval<=0)=%d | throttled(interval>0)=%d",
            ticks.readable, ticks.unreadable, ticks.canEver, ticks.everyFrame, ticks.throttled)

        local tickList = {}
        for name, rec in pairs(ticks.hist) do
            if rec.everyFrame > 0 then
                tickList[#tickList + 1] = { name = name, everyFrame = rec.everyFrame, canEver = rec.canEver, total = rec.total }
            end
        end
        table.sort(tickList, function(a, b)
            if a.everyFrame == b.everyFrame then return a.name < b.name end
            return a.everyFrame > b.everyFrame
        end)
        add("  -- classes with every-frame ticking actors (top 25) --")
        for i = 1, math.min(25, #tickList) do
            local r = tickList[i]
            add("    %6d every-frame | %6d canEverTick | %6d instances | %s", r.everyFrame, r.canEver, r.total, r.name)
        end
    end

    add("")
    add("-- component instances (FindAllOf short class name) --")
    for i = 1, #COMPONENT_CLASSES do
        local cls = COMPONENT_CLASSES[i]
        local objs = safeFindAllOf(cls)
        add("  %7d  %s", #objs, cls)
    end

    local stamp = os.date("%Y%m%d_%H%M%S")
    local path = string.format("%s/audit_%s.txt", config.LOG_DIR, stamp)
    local text = table.concat(lines, "\n") .. "\n"
    local ok, err = log.writeFile(path, text)
    log.info("audit report written to " .. path .. (ok and "" or (" (FAILED: " .. tostring(err) .. ")")))

    if outputDevice ~= nil then
        log.toConsole(string.format("audit done: %d UObjects, %d actors -> full report: %s", ucount, #actors, path), outputDevice)
    end
    return path
end

-- Heavy audit: histogram of every loaded UObject by class name.
function M.runObjectHistogram(outputDevice, topN)
    topN = tonumber(topN) or 60
    local hist = {}
    local total = 0
    local t0 = os.clock()
    ForEachUObject(function(obj)
        total = total + 1
        local ok, name = pcall(function() return obj:GetClass():GetFName():ToString() end)
        if ok and type(name) == "string" then
            hist[name] = (hist[name] or 0) + 1
        end
    end)
    local elapsed = os.clock() - t0

    local sorted = sortedPairs(hist)
    local lines = {}
    lines[#lines + 1] = "== DBHOptimizer UObject class histogram =="
    lines[#lines + 1] = string.format("when: %s | total UObjects: %d | classes: %d | scan: %.2fs",
        os.date("%Y-%m-%d %H:%M:%S"), total, #sorted, elapsed)
    for i = 1, math.min(topN, #sorted) do
        lines[#lines + 1] = string.format("  %8d  %s", sorted[i].count, sorted[i].name)
    end
    local stamp = os.date("%Y%m%d_%H%M%S")
    local path = string.format("%s/objects_%s.txt", config.LOG_DIR, stamp)
    log.writeFile(path, table.concat(lines, "\n") .. "\n")
    log.info(string.format("object histogram: %d UObjects in %.2fs -> %s", total, elapsed, path))
    if outputDevice ~= nil then
        log.toConsole(string.format("object histogram: %d UObjects, %d classes in %.2fs -> %s", total, #sorted, elapsed, path), outputDevice)
    end
    return path
end

return M
