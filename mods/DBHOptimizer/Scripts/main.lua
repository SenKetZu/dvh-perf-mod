-- DBHOptimizer - UE4SS Lua mod for Drive Beyond Horizons
-- Entry point: boot report + console commands.

local config  = require("config")
local log     = require("log")
local engine  = require("engine")
local perf    = require("perf")
local audit   = require("audit")
local presets = require("presets")

local appliedCmds = {}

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

RegisterConsoleCommandHandler("dbh.help", guarded(function(FullCommand, Parameters, OutputDevice)
    local help = {
        "DBHOptimizer " .. config.VERSION .. " commands:",
        "  dbh.status               - engine/mod/console state",
        "  dbh.probe                - test the console-command path (read-only CVar query)",
        "  dbh.perf [secs] [label]  - sample frame times (default 20s); 'dbh.perf stop' ends early",
        "  dbh.preset [name|list]   - apply a CVar preset (gpu-light, gpu-medium, gpu-heavy, view-far, stream-smooth, baseline)",
        "  dbh.cmd <console cmd>    - run any console command through the mod (logged)",
        "  dbh.audit                - world / actor / tick / component audit -> logs/audit_*.txt",
        "  dbh.objects [topN]       - full UObject class histogram -> logs/objects_*.txt",
    }
    for _, line in ipairs(help) do
        log.toConsole(line, OutputDevice)
    end
end))

RegisterConsoleCommandHandler("dbh.status", guarded(function(FullCommand, Parameters, OutputDevice)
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
    log.toConsole("perf : " .. perf.statusLine(), OutputDevice)
    log.toConsole(string.format("console cmds applied by mod: %d | log: %s", #appliedCmds, log.logPath()), OutputDevice)
    local fileOk, fileErr = log.fileStatus()
    if not fileOk then
        log.toConsole("file logging disabled: " .. tostring(fileErr), OutputDevice)
    end
end))

RegisterConsoleCommandHandler("dbh.probe", guarded(function(FullCommand, Parameters, OutputDevice)
    -- Read-only CVar query; verifies that the mod can drive the engine console.
    local ok, err = engine.execConsole("r.Shadow.Virtual.Enable")
    if ok then
        log.toConsole("probe ok - console command executed (see console output above for the CVar value)", OutputDevice)
    else
        log.toConsole("probe FAILED: " .. tostring(err), OutputDevice)
    end
end))

RegisterConsoleCommandHandler("dbh.perf", guarded(function(FullCommand, Parameters, OutputDevice)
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
end))

RegisterConsoleCommandHandler("dbh.preset", guarded(function(FullCommand, Parameters, OutputDevice)
    local name = Parameters[1]
    if name == nil or name == "" or name == "list" then
        log.toConsole("presets:", OutputDevice)
        for _, n in ipairs(presets.order) do
            local p = presets.presets[n]
            log.toConsole(string.format("  %-13s %s", n, p.desc), OutputDevice)
            log.toConsole(string.format("  %-13s %s", "", table.concat(p.cmds, "; ")), OutputDevice)
        end
        return
    end
    local p = presets.presets[name]
    if not p then
        log.toConsole("unknown preset '" .. tostring(name) .. "' (try: dbh.preset list)", OutputDevice)
        return
    end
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
    log.toConsole(string.format("preset '%s': %d commands sent, %d failed (details in log)", name, okCount, failCount), OutputDevice)
end))

RegisterConsoleCommandHandler("dbh.cmd", guarded(function(FullCommand, Parameters, OutputDevice)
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
end))

RegisterConsoleCommandHandler("dbh.audit", guarded(function(FullCommand, Parameters, OutputDevice)
    audit.runAudit(OutputDevice)
end))

RegisterConsoleCommandHandler("dbh.objects", guarded(function(FullCommand, Parameters, OutputDevice)
    audit.runObjectHistogram(OutputDevice, Parameters[1])
end))

----------------------------------------------------------------------------
-- boot
----------------------------------------------------------------------------

bootReport()
log.info("DBHOptimizer loaded - type 'dbh.help' in the console")
