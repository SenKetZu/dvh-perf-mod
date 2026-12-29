-- DBHOptimizer - UE4SS Lua mod for Drive Beyond Horizons
-- Entry point: boot report + console commands.

local config  = require("config")
local log     = require("log")
local engine  = require("engine")
local perf    = require("perf")
local audit   = require("audit")
local presets = require("presets")
local overlay = require("overlay")
local session = require("session")

local appliedCmds = {}
local handlers = {}

----------------------------------------------------------------------------
-- helpers
----------------------------------------------------------------------------

local function joinParams(Parameters, from)
    local parts = {}
    if Parameters then
        for i = from or 1, #Parameters do
            parts[#parts + 1] = Parameters[i]
        end
    end
    return table.concat(parts, " ")
end

-- Wraps a console command handler body so a Lua error never breaks the console.
local function guarded(handler)
    return function(FullCommand, Parameters, OutputDevice)
        local ok, err = pcall(handler, FullCommand or "", Parameters or {}, OutputDevice)
        if not ok then
            log.error("console handler error: " .. tostring(err))
            if OutputDevice ~= nil then
                log.toConsole("internal error: " .. tostring(err), OutputDevice)
            end
        end
        return true
    end
end

-- Registers a dbh.* console command and makes it reachable from the command bridge.
local function command(name, handler)
    handlers[string.lower(name)] = handler
    RegisterConsoleCommandHandler(name, guarded(handler))
end

-- Runs one command line: dbh.* goes to the matching handler, anything else goes to the
-- engine console (CVar assignment, exec function, engine command).
local function dispatchCommand(line, outputDevice)
    local name, rest = line:match("^(%S+)%s*(.*)$")
    if not name then return end
    local h = handlers[string.lower(name)]
    if h then
        local params = {}
        for tok in rest:gmatch("%S+") do params[#params + 1] = tok end
        h(line, params, outputDevice)
        return
    end
    local ok, err = engine.execConsole(line)
    if ok then
        log.toConsole("ran: " .. line, outputDevice)
    else
        log.toConsole("unknown command and engine console exec failed: " .. tostring(err), outputDevice)
    end
end

----------------------------------------------------------------------------
-- boot report
----------------------------------------------------------------------------

local function bootReport()
    local lines = {}
    local function add(k, v) lines[#lines + 1] = string.format("%-30s %s", k, tostring(v)) end

    add("DBHOptimizer", config.VERSION)
    add("time", os.date("%Y-%m-%d %H:%M:%S"))
    add("UE4SS", engine.getUe4ssVersion())
    add("Unreal version", engine.getUnrealVersion())
    add("EngineTickAvailable", tostring(EngineTickAvailable))
    add("ProcessEventAvailable", tostring(ProcessEventAvailable))
    add("LoopInGameThreadAfterFrames", tostring(LoopInGameThreadAfterFrames ~= nil))
    add("LoopInGameThreadWithDelay", tostring(LoopInGameThreadWithDelay ~= nil))
    add("ExecuteInGameThreadWithDelay", tostring(ExecuteInGameThreadWithDelay ~= nil))
    add("os.clock (s)", string.format("%.3f", os.clock()))

    local text = table.concat(lines, "\n")
    log.info("boot report:\n" .. text)

    local ok, err = log.writeFile(config.LOG_DIR .. "/last_boot.txt", text .. "\n")
    if not ok then
        log.warn("cannot write last_boot.txt: " .. tostring(err))
    end
end

----------------------------------------------------------------------------
-- console commands
----------------------------------------------------------------------------

command("dbh.help", function(FullCommand, Parameters, OutputDevice)
    local help = {
        "DBHOptimizer " .. config.VERSION .. " commands:",
        "  dbh.status               - engine/mod/console/net-role state",
        "  dbh.probe                - read-back of key CVar values (read-only)",
        "  dbh.cvars                - print a table of optimisation-relevant CVars",
        "  dbh.perf [secs] [label]  - sample frame times (default 20s); 'dbh.perf stop' ends early",
        "  dbh.fps [on|off|status]  - on-screen game FPS overlay (toggle with no args)",
        "  dbh.preset [name|list]   - apply a CVar preset (popin-tuned, server-tuned, fps-144, shadows-*, view-*, resolution, stream-smooth, baseline)",
        "  dbh.apply [preset]       - apply the auto-apply tuned set (or a named preset)",
        "  dbh.cmd <console cmd>    - run any console command through the mod (logged)",
        "  dbh.audit                - world / actor / tick / component audit -> logs/audit_*.txt",
        "  dbh.objects [topN]       - full UObject class histogram -> logs/objects_*.txt",
        "  dbh.eval <lua>           - run a Lua snippet in the mod's environment",
        "  dbh.net                  - net role probes (client vs listen-server host)",
        "  dbh.session [status|apply|throttle on|off|restore] - client/server tuner (host tick rate, GC, cosmetic ticks)",
        "  dbh.deepstats            - counts: simulated bodies, PCG, lights, decals, instanced meshes",
        "  dbh.ticks off|on         - test only: disable/re-enable actor ticks (A/B attribution)",
        "  dbh.cvar <name>          - read one CVar value",
        "  bridge: write a command into logs/console_cmd.txt -> output in logs/console_result.txt",
    }
    for _, line in ipairs(help) do
        log.toConsole(line, OutputDevice)
    end
end)

command("dbh.status", function(FullCommand, Parameters, OutputDevice)
    local world = engine.getWorld()
    local pc = engine.getPlayerController()
    local worldName, pcName = "<none>", "<none>"
    if world then
        local ok, n = pcall(function() return world:GetFullName() end)
        if ok then worldName = tostring(n) end
    end
    if pc then
        local ok, n = pcall(function() return pc:GetFullName() end)
        if ok then pcName = tostring(n) end
    end

    log.toConsole(string.format("DBHOptimizer %s | UE %s | UE4SS %s | EngineTickAvailable=%s",
        config.VERSION, engine.getUnrealVersion(), engine.getUe4ssVersion(), tostring(EngineTickAvailable)), OutputDevice)
    log.toConsole("world: " .. worldName, OutputDevice)
    log.toConsole("pc   : " .. pcName, OutputDevice)
    log.toConsole("net  : " .. table.concat(engine.probeNet(pc, world), " | "), OutputDevice)

    if pc then
        local okPawn, pawn = pcall(function() return pc.Pawn end)
        if okPawn and pawn ~= nil then
            local okN, n = pcall(function() return pawn:GetFullName() end)
            if okN then log.toConsole("pawn : " .. tostring(n), OutputDevice) end
        end
        local okPs, ps = pcall(function() return pc.PlayerState end)
        if okPs and ps ~= nil then
            local okN, n = pcall(function() return ps:GetPlayerName() end)
            if okN then log.toConsole("state: player=" .. tostring(n), OutputDevice) end
        end
    end

    log.toConsole("perf : " .. perf.statusLine(), OutputDevice)
    log.toConsole("fps  : " .. overlay.statusLine(), OutputDevice)
    log.toConsole("sess : " .. session.statusLine(), OutputDevice)
    log.toConsole(string.format("console cmds applied by mod: %d | log: %s", #appliedCmds, log.logPath()), OutputDevice)
    local fileOk, fileErr = log.fileStatus()
    if not fileOk then
        log.toConsole("file logging disabled: " .. tostring(fileErr), OutputDevice)
    end
end)

command("dbh.net", function(FullCommand, Parameters, OutputDevice)
    local pc = engine.getPlayerController()
    local world = engine.getWorld()
    log.toConsole("net: " .. table.concat(engine.probeNet(pc, world), " | "), OutputDevice)
end)

command("dbh.session", function(FullCommand, Parameters, OutputDevice)
    local arg = Parameters[1]
    if arg == "apply" then
        log.toConsole("session: " .. session.applyNow(), OutputDevice)
    elseif arg == "throttle" then
        local sub = Parameters[2]
        if sub == "on" then
            log.toConsole("session: " .. session.setThrottle(true), OutputDevice)
        elseif sub == "off" then
            log.toConsole("session: " .. session.setThrottle(false), OutputDevice)
        else
            log.toConsole("session: throttle " .. session.statusLine(), OutputDevice)
        end
    elseif arg == "restore" then
        log.toConsole(string.format("session: restored %d throttled actors", session.restoreAll()), OutputDevice)
    else
        log.toConsole("session: " .. session.statusLine(), OutputDevice)
    end
end)

command("dbh.fps", function(FullCommand, Parameters, OutputDevice)
    local arg = Parameters[1]
    if arg == "on" then
        local ok, err = overlay.start()
        log.toConsole("fps overlay: " .. (ok and "on" or ("failed: " .. tostring(err))), OutputDevice)
    elseif arg == "off" then
        overlay.stop()
        log.toConsole("fps overlay: off", OutputDevice)
    elseif arg == "status" then
        log.toConsole("fps overlay: " .. overlay.statusLine(), OutputDevice)
    else
        local on = overlay.toggle()
        log.toConsole("fps overlay: " .. (on and "on" or "off"), OutputDevice)
    end
end)

command("dbh.probe", function(FullCommand, Parameters, OutputDevice)
    -- Read-only check: reads CVars through KismetSystemLibrary (no game state change).
    local shadowRes = engine.getCVarInt("r.Shadow.MaxCSMResolution")
    local vsm = engine.getCVarInt("r.Shadow.Virtual.Enable")
    local vds = engine.getCVarFloat("r.ViewDistanceScale")
    log.toConsole(string.format("probe: r.Shadow.MaxCSMResolution=%s r.Shadow.Virtual.Enable=%s r.ViewDistanceScale=%s",
        tostring(shadowRes), tostring(vsm), tostring(vds)), OutputDevice)
end)

-- CVars worth watching in A/B tests (read-back after each preset).
local CVARS_INT = {
    "t.MaxFPS",
    "r.Shadow.MaxCSMResolution",
    "r.Shadow.MaxResolution",
    "r.Shadow.Virtual.Enable",
    "r.Shadow.CSM.MaxCascades",
    "r.DynamicGlobalIlluminationMethod",
    "r.ReflectionMethod",
    "r.DetailMode",
    "r.ScreenPercentage",
    "gc.TimeBetweenPurgingPendingKillObjects",
    "r.Streaming.PoolSize",
    "r.Streaming.FramesForFullUpdate",
    "r.Streaming.MaxNumTexturesToStreamPerFrame",
    "r.Streaming.NumStaticComponentsProcessedPerFrame",
    "net.UseAdaptiveNetUpdateFrequency",
    "net.DormancyEnable",
}
local CVARS_FLOAT = {
    "r.ViewDistanceScale",
    "foliage.DensityScale",
    "grass.DensityScale",
    "r.Shadow.DistanceScale",
    "s.AsyncLoadingTimeLimit",
    "s.LevelStreamingActorsUpdateTimeLimit",
    "s.UnregisterComponentsTimeLimit",
    "r.Streaming.MipBias",
    "r.StaticMeshLODDistanceScale",
}

command("dbh.cvars", function(FullCommand, Parameters, OutputDevice)
    local parts = {}
    for _, name in ipairs(CVARS_INT) do
        local v = engine.getCVarInt(name)
        parts[#parts + 1] = string.format("%s=%s", name, tostring(v))
    end
    for _, name in ipairs(CVARS_FLOAT) do
        local v = engine.getCVarFloat(name)
        parts[#parts + 1] = string.format("%s=%s", name, tostring(v))
    end
    local line = table.concat(parts, " ")
    log.info("cvars: " .. line)
    log.toConsole("cvars: " .. line, OutputDevice)
end)

-- Read one CVar as a string (works for int/float/bool CVars; empty when the CVar does not exist).
command("dbh.cvar", function(FullCommand, Parameters, OutputDevice)
    local name = Parameters[1]
    if not name or name == "" then
        log.toConsole("usage: dbh.cvar <cvar name>", OutputDevice)
        return
    end
    local s = engine.getCVarString(name)
    if s == nil or s == "" then
        local v = engine.getCVarFloat(name)
        s = tostring(v)
    end
    log.toConsole(string.format("%s=%s", name, tostring(s)), OutputDevice)
end)

-- Counts the heavy scene objects: simulated physics bodies, PCG components, lights, decals,
-- instanced meshes. Tells us where the world-gen / physics / render cost actually sits.
command("dbh.deepstats", function(FullCommand, Parameters, OutputDevice)
    local lines = {}
    local function add(k, v) lines[#lines + 1] = string.format("%-28s %s", k, tostring(v)) end

    local actors = FindAllOf("Actor") or {}
    local n = #actors
    add("actors", n)

    local sim = 0
    local comps = 0
    for i = 1, n do
        local a = actors[i]
        if engine.isValid(a) then
            local okRoot, root = pcall(function() return a.RootComponent end)
            if okRoot and engine.isValid(root) then
                local ok, isSim = pcall(function() return root.IsSimulatingPhysics end)
                if ok and isSim == true then sim = sim + 1 end
                comps = comps + 1
            end
        end
    end
    add("simulating root primitives", sim)
    add("root components readable", comps)

    local classes = {
        "PCGComponent", "PCGPartitionActor", "PCGWorldActor", "SLLandscapePCG",
        "StaticMeshComponent", "InstancedStaticMeshComponent", "HierarchicalInstancedStaticMeshComponent",
        "SkeletalMeshComponent", "NiagaraComponent", "ParticleSystemComponent",
        "DecalComponent", "PointLightComponent", "SpotLightComponent", "RectLightComponent",
        "DirectionalLightComponent", "SkyLightComponent", "PostProcessComponent",
        "ExponentialHeightFogComponent", "VolumetricCloudComponent", "LandscapeComponent",
        "StaticMeshActor", "FoliageInstancedStaticMeshComponent", "InstancedFoliageActor",
    }
    for _, cls in ipairs(classes) do
        local ok, list = pcall(FindAllOf, cls)
        local count = (ok and type(list) == "table") and #list or -1
        add(cls, count)
    end

    local text = table.concat(lines, "\n")
    log.info("deepstats:\n" .. text)
    log.toConsole("deepstats: " .. table.concat(lines, " | "), OutputDevice)
end)

command("dbh.perf", function(FullCommand, Parameters, OutputDevice)
    local p1 = Parameters[1]
    if p1 == "stop" then
        if perf.requestStop() then
            log.toConsole("perf: stopping on next frame", OutputDevice)
        else
            log.toConsole("perf: no sample running", OutputDevice)
        end
        return
    end
    if p1 == "status" then
        log.toConsole("perf: " .. perf.statusLine(), OutputDevice)
        return
    end
    local seconds = tonumber(p1) or config.DEFAULT_PERF_SECONDS
    local label = (#Parameters >= 2) and joinParams(Parameters, 2) or ""
    perf.start(seconds, label, OutputDevice)
end)

-- Applies a preset by name; returns okCount, failCount (0, nil if unknown).
local function applyPreset(name)
    local p = presets.presets[name]
    if not p then return nil end
    local okCount, failCount = 0, 0
    for _, c in ipairs(p.cmds) do
        local ok, err = engine.execConsole(c)
        if ok then
            okCount = okCount + 1
            appliedCmds[#appliedCmds + 1] = c
            log.info(string.format("preset '%s': ran '%s'", name, c))
        else
            failCount = failCount + 1
            log.warn(string.format("preset '%s': FAILED '%s' -> %s", name, c, tostring(err)))
        end
    end
    return okCount, failCount
end

local function listPresets(outputDevice)
    log.toConsole("presets:", outputDevice)
    for _, n in ipairs(presets.order) do
        local p = presets.presets[n]
        log.toConsole(string.format("  %-13s %s", n, p.desc), outputDevice)
        log.toConsole(string.format("  %-13s %s", "", table.concat(p.cmds, "; ")), outputDevice)
    end
end

command("dbh.preset", function(FullCommand, Parameters, OutputDevice)
    local name = Parameters[1]
    if name == nil or name == "" or name == "list" then
        listPresets(OutputDevice)
        return
    end
    if not presets.presets[name] then
        log.toConsole("unknown preset '" .. tostring(name) .. "' (try: dbh.preset list)", OutputDevice)
        return
    end
    local okCount, failCount = applyPreset(name)
    log.toConsole(string.format("preset '%s': %d commands sent, %d failed (details in log)", name, okCount, failCount), OutputDevice)
end)

-- Applies the auto-apply set (or a named preset).
command("dbh.apply", function(FullCommand, Parameters, OutputDevice)
    local name = Parameters[1]
    if name and name ~= "" then
        if not presets.presets[name] then
            log.toConsole("unknown preset '" .. tostring(name) .. "'", OutputDevice)
            return
        end
        local okCount, failCount = applyPreset(name)
        log.toConsole(string.format("applied '%s': %d ok, %d failed", name, okCount, failCount), OutputDevice)
        return
    end
    local totalOk, totalFail = 0, 0
    for _, n in ipairs(config.AUTO_APPLY_PRESETS) do
        local ok, fail = applyPreset(n)
        if ok then totalOk = totalOk + ok; totalFail = totalFail + (fail or 0) end
    end
    log.toConsole(string.format("applied auto-apply set (%s): %d ok, %d failed",
        table.concat(config.AUTO_APPLY_PRESETS, ","), totalOk, totalFail), OutputDevice)
end)

command("dbh.cmd", function(FullCommand, Parameters, OutputDevice)
    local cmd = FullCommand:match("^%S+%s+(.+)$")
    if not cmd or cmd == "" then
        log.toConsole("usage: dbh.cmd <console command>", OutputDevice)
        return
    end
    local ok, err = engine.execConsole(cmd)
    if ok then
        appliedCmds[#appliedCmds + 1] = cmd
        log.info("dbh.cmd ran: " .. cmd)
        log.toConsole("ran: " .. cmd, OutputDevice)
    else
        log.warn("dbh.cmd failed: " .. cmd .. " -> " .. tostring(err))
        log.toConsole("failed: " .. tostring(err), OutputDevice)
    end
end)

command("dbh.audit", function(FullCommand, Parameters, OutputDevice)
    audit.runAudit(OutputDevice)
end)

command("dbh.objects", function(FullCommand, Parameters, OutputDevice)
    audit.runObjectHistogram(OutputDevice, Parameters[1])
end)

-- Test-only: disable / re-enable actor ticks (all actors except the local PlayerController
-- and its pawn). Used for A/B attribution of the game-thread cost; always restore with 'on'.
local ticksSaved = nil
command("dbh.ticks", function(FullCommand, Parameters, OutputDevice)
    local arg = Parameters[1]
    if arg == "off" then
        if ticksSaved then
            log.toConsole("ticks already off (" .. #ticksSaved .. " actors)", OutputDevice)
            return
        end
        local pc = engine.getPlayerController()
        local pawn = nil
        if pc then
            local ok, p = pcall(function() return pc.Pawn end)
            if ok and engine.isValid(p) then pawn = p end
        end
        local saved = {}
        local okList, actors = pcall(FindAllOf, "Actor")
        if not okList or type(actors) ~= "table" then actors = {} end
        for i = 1, #actors do
            local a = actors[i]
            if engine.isValid(a) and a ~= pc and a ~= pawn then
                local okT, can = pcall(function() return a.PrimaryActorTick.bCanEverTick end)
                if okT and can == true then
                    local okSet = pcall(function() a:SetActorTickEnabled(false) end)
                    if okSet then saved[#saved + 1] = a end
                end
            end
        end
        ticksSaved = saved
        log.toConsole("ticks off: " .. #saved .. " actors disabled (PC/pawn kept)", OutputDevice)
    elseif arg == "on" then
        if not ticksSaved then
            log.toConsole("ticks were not off", OutputDevice)
            return
        end
        local n = 0
        for i = 1, #ticksSaved do
            local a = ticksSaved[i]
            if engine.isValid(a) then
                local okSet = pcall(function() a:SetActorTickEnabled(true) end)
                if okSet then n = n + 1 end
            end
        end
        ticksSaved = nil
        log.toConsole("ticks restored: " .. n, OutputDevice)
    else
        log.toConsole("usage: dbh.ticks off|on (state: " .. (ticksSaved and ("off, " .. #ticksSaved .. " actors") or "on") .. ")", OutputDevice)
    end
end)

command("dbh.eval", function(FullCommand, Parameters, OutputDevice)
    local code = FullCommand:match("^%S+%s+(.+)$")
    if not code or code == "" then
        log.toConsole("usage: dbh.eval <lua code>", OutputDevice)
        return
    end
    local env = setmetatable({}, { __index = _ENV or _G })
    local chunk, compileErr = load(code, "=dbh.eval", "t", env)
    if not chunk then
        log.toConsole("eval compile error: " .. tostring(compileErr), OutputDevice)
        return
    end
    local results = table.pack(pcall(chunk))
    if not results[1] then
        log.toConsole("eval error: " .. tostring(results[2]), OutputDevice)
        return
    end
    local parts = {}
    for i = 2, results.n do parts[#parts + 1] = tostring(results[i]) end
    log.toConsole("eval: " .. table.concat(parts, " | "), OutputDevice)
end)

----------------------------------------------------------------------------
-- dev command bridge: logs/console_cmd.txt -> logs/console_result.txt
----------------------------------------------------------------------------

local function startCmdBridge()
    if not config.ENABLE_CMD_BRIDGE then return end

    local function poll()
        local raw = log.readFile(config.CMD_FILE)
        if raw == nil then return end
        pcall(os.remove, config.CMD_FILE)
        local line = raw:match("^%s*(.-)%s*$")
        if line == nil or line == "" then return end

        local sink = { lines = {} }
        function sink:Log(text) self.lines[#self.lines + 1] = tostring(text) end

        local ok, err = pcall(dispatchCommand, line, sink)
        if not ok then
            sink.lines[#sink.lines + 1] = "internal error: " .. tostring(err)
        end

        local head = string.format("[%s] > %s\n", os.date("%Y-%m-%d %H:%M:%S"), line)
        local body = "(no console output)\n"
        if #sink.lines > 0 then body = table.concat(sink.lines, "\n") .. "\n" end
        log.appendFile(config.CMD_RESULT, head .. body .. "\n")
    end

    local ok, handle = pcall(LoopInGameThreadWithDelay, config.CMD_POLL_MS, poll)
    if ok then
        log.info("command bridge listening: " .. config.CMD_FILE)
    else
        log.warn("command bridge not started: " .. tostring(handle))
    end
end

----------------------------------------------------------------------------
-- auto-apply tuned CVars once the game world/player exists
----------------------------------------------------------------------------

local autoApplyHandle = nil

local function startAutoApply()
    if #config.AUTO_APPLY_PRESETS == 0 then return end

    local fpsTarget = nil
    for _, n in ipairs(config.AUTO_APPLY_PRESETS) do
        if n == "fps-144" then fpsTarget = 144 end
    end

    local applied = false
    local attempts = 0

    local function enforceFpsCap()
        if not fpsTarget then return end
        local cur = engine.getCVarFloat("t.MaxFPS")
        if cur == nil or math.abs(cur - fpsTarget) > 0.5 then
            local ok, err = engine.execConsole("t.MaxFPS " .. tostring(fpsTarget))
            if ok then
                log.info(string.format("auto-apply: restored t.MaxFPS %s -> %d (game resets it from GameUserSettings.FrameRateLimit)", tostring(cur), fpsTarget))
            else
                log.warn("auto-apply: t.MaxFPS restore failed: " .. tostring(err))
            end
        end
    end

    local function poll()
        if applied then
            enforceFpsCap()
            return
        end
        attempts = attempts + 1
        if engine.getPlayerController() == nil then
            if attempts > 900 then   -- ~15 min; stop polling in menus
                log.warn("auto-apply: no player controller after 15 min, giving up")
                if autoApplyHandle then pcall(CancelDelayedAction, autoApplyHandle) end
            end
            return
        end
        applied = true
        local totalOk, totalFail = 0, 0
        for _, n in ipairs(config.AUTO_APPLY_PRESETS) do
            local ok, fail = applyPreset(n)
            if ok then totalOk = totalOk + ok; totalFail = totalFail + (fail or 0) end
        end
        log.info(string.format("auto-applied (%s): %d ok, %d failed",
            table.concat(config.AUTO_APPLY_PRESETS, ","), totalOk, totalFail))
    end

    local ok, handle = pcall(LoopInGameThreadWithDelay, config.AUTO_APPLY_POLL_MS, poll)
    if ok then
        autoApplyHandle = handle
        log.info("auto-apply armed: " .. table.concat(config.AUTO_APPLY_PRESETS, ","))
    else
        log.warn("auto-apply not armed: " .. tostring(handle))
    end
end

----------------------------------------------------------------------------
-- boot
----------------------------------------------------------------------------

bootReport()
startCmdBridge()
startAutoApply()
session.start()
if config.FPS_OVERLAY_DEFAULT_ON then
    overlay.start()
end
log.info("DBHOptimizer loaded - type 'dbh.help' in the console")
