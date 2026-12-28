-- DBHOptimizer - UE4SS Lua mod for Drive Beyond Horizons
-- Entry point: boot report + console commands.

local config  = require("config")
local log     = require("log")
local engine  = require("engine")
local perf    = require("perf")
local audit   = require("audit")
local presets = require("presets")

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
        "  dbh.probe                - test the console-command path (read-only CVar query)",
        "  dbh.perf [secs] [label]  - sample frame times (default 20s); 'dbh.perf stop' ends early",
        "  dbh.preset [name|list]   - apply a CVar preset (gpu-light, gpu-medium, gpu-heavy, view-far, stream-smooth, baseline)",
        "  dbh.cmd <console cmd>    - run any console command through the mod (logged)",
        "  dbh.audit                - world / actor / tick / component audit -> logs/audit_*.txt",
        "  dbh.objects [topN]       - full UObject class histogram -> logs/objects_*.txt",
        "  dbh.eval <lua>           - run a Lua snippet in the mod's environment",
        "  dbh.net                  - net role probes (client vs listen-server host)",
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

command("dbh.probe", function(FullCommand, Parameters, OutputDevice)
    -- Read-only CVar query; verifies that the mod can drive the engine console.
    local ok, err = engine.execConsole("r.Shadow.Virtual.Enable")
    if ok then
        log.toConsole("probe ok - console command executed (see console output above for the CVar value)", OutputDevice)
    else
        log.toConsole("probe FAILED: " .. tostring(err), OutputDevice)
    end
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

command("dbh.preset", function(FullCommand, Parameters, OutputDevice)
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
-- boot
----------------------------------------------------------------------------

bootReport()
startCmdBridge()
log.info("DBHOptimizer loaded - type 'dbh.help' in the console")
