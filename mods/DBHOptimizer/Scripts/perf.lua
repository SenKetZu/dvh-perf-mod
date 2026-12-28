-- Frame-time sampler.
-- Runs a per-frame loop on the game thread (EngineTick hook when available), measures the
-- wall-clock delta between consecutive frames with os.clock() and writes a CSV trace plus a
-- summary report into the workspace logs folder.
--
-- Note: in Shipping builds the engine's own "stat unit" family is usually compiled out, which
-- is why this sampler exists.

local config = require("config")
local log    = require("log")

local M = {}

local S = {}

local function resetState()
    S.running            = false
    S.loopHandle         = nil
    S.usingFrameLoop     = false
    S.frames             = {}
    S.startClock         = 0
    S.lastClock          = 0
    S.firstTick          = true
    S.duration           = config.DEFAULT_PERF_SECONDS
    S.stopRequested      = false
    S.secStart           = 0
    S.secFrames          = 0
    S.secWorst           = 0
    S.secHitches         = 0
    S.secRows            = {}
    S.stamp              = ""
    S.tracePath          = ""
    S.summaryPath        = ""
    S.startedWall        = 0
    S.lastPartialWrite   = 0
    S.label              = ""
    S.outputDevice       = nil
    S.watchdogHandle     = nil
end

resetState()

local function pct(sorted, p)
    local n = #sorted
    if n == 0 then return 0 end
    local idx = math.ceil(p * n)
    if idx < 1 then idx = 1 end
    if idx > n then idx = n end
    return sorted[idx]
end

local function computeStats(frames)
    local n = #frames
    local sum, maxv = 0, 0
    local c33, c50, c100, c250 = 0, 0, 0, 0
    for i = 1, n do
        local v = frames[i]
        sum = sum + v
        if v > maxv then maxv = v end
        if v > config.HITCH_MS then c33 = c33 + 1 end
        if v > config.HITCH_BAD_MS then c50 = c50 + 1 end
        if v > config.HITCH_SEVERE_MS then c100 = c100 + 1 end
        if v > config.HITCH_FREEZE_MS then c250 = c250 + 1 end
    end
    local sorted = {}
    for i = 1, n do sorted[i] = frames[i] end
    table.sort(sorted)
    local avg = n > 0 and (sum / n) or 0
    return {
        n = n,
        sum = sum,
        avg = avg,
        max = maxv,
        p50 = pct(sorted, 0.50),
        p95 = pct(sorted, 0.95),
        p99 = pct(sorted, 0.99),
        p999 = pct(sorted, 0.999),
        c33 = c33, c50 = c50, c100 = c100, c250 = c250,
    }
end

local function buildCsv(frames)
    local out = { "frame,time_s,dt_ms" }
    local t = 0
    for i = 1, #frames do
        t = t + frames[i] / 1000
        out[#out + 1] = string.format("%d,%.4f,%.3f", i, t, frames[i])
    end
    return table.concat(out, "\n") .. "\n"
end

local function closeSecondBucket()
    local secIndex = #S.secRows + 1
    S.secRows[secIndex] = {
        frames  = S.secFrames,
        worst   = S.secWorst,
        hitches = S.secHitches,
        partial = false,
    }
    S.secFrames  = 0
    S.secWorst   = 0
    S.secHitches = 0
    S.secStart   = S.secStart + 1.0
end

local finish  -- forward declaration

local function onFrame()
    if not S.running then return end

    local now = os.clock()

    if S.firstTick then
        S.firstTick  = false
        S.startClock = now
        S.lastClock  = now
        S.secStart   = now
        return
    end

    local dt = (now - S.lastClock) * 1000
    S.lastClock = now
    if dt < 0 then dt = 0 end
    if dt > 60000 then dt = 60000 end

    local elapsed = now - S.startClock
    S.frames[#S.frames + 1] = dt

    S.secFrames = S.secFrames + 1
    if dt > S.secWorst then S.secWorst = dt end
    if dt > config.HITCH_MS then S.secHitches = S.secHitches + 1 end

    -- close any whole seconds that passed (usually exactly one per frame)
    local guard = 0
    while (now - S.secStart) >= 1.0 and guard < 600 do
        closeSecondBucket()
        guard = guard + 1
    end

    -- partial write every 5 seconds of sampling as crash insurance
    if elapsed - S.lastPartialWrite >= 5.0 then
        S.lastPartialWrite = elapsed
        log.writeFile(S.tracePath, buildCsv(S.frames))
    end

    if S.stopRequested or elapsed >= S.duration or #S.frames >= config.MAX_PERF_FRAMES then
        finish()
    end
end

local function buildReport(stats, meta)
    local lines = {}
    local function add(fmt, ...) lines[#lines + 1] = string.format(fmt, ...) end

    add("== DBHOptimizer frame-time report ==")
    add("when        : %s", meta.when)
    add("label       : %s", (meta.label ~= nil and meta.label ~= "") and meta.label or "(none)")
    add("loop        : %s", meta.loop)
    add("duration    : %.2f s (os.clock) | %d s (os.time wall)", meta.clockDuration, meta.wallDuration)
    add("frames      : %d", stats.n)
    if stats.n > 0 then
        add("avg fps     : %.1f   (avg frame %.2f ms)", 1000 / math.max(stats.avg, 0.001), stats.avg)
        add("1%% low     : %.1f fps (p99 frame %.2f ms)",   1000 / math.max(stats.p99, 0.001), stats.p99)
        add("0.1%% low   : %.1f fps (p99.9 frame %.2f ms)", 1000 / math.max(stats.p999, 0.001), stats.p999)
        add("frame ms    : p50 %.2f | p95 %.2f | p99 %.2f | max %.2f", stats.p50, stats.p95, stats.p99, stats.max)
        add("hitches     : >33.4ms %d | >50ms %d | >100ms %d | >250ms %d", stats.c33, stats.c50, stats.c100, stats.c250)
        add("")
        add("per-second detail (1 = first full second of the sample):")
        for i = 1, #meta.secRows do
            local r = meta.secRows[i]
            if r.frames > 0 then
                add("  t=%3ds frames=%4d fps=%5.1f worst=%7.1fms hitches(>33ms)=%d%s",
                    i, r.frames, r.frames, r.worst, r.hitches, r.partial and " (partial)" or "")
            else
                add("  t=%3ds frames=   0 (no ticks)", i)
            end
        end
        if #meta.secRows > 1 then
            local worstSec, worstFps, bestFps = 1, 1e9, 0
            for i = 1, #meta.secRows do
                local r = meta.secRows[i]
                if r.frames > 0 then
                    if r.frames < worstFps then worstFps = r.frames; worstSec = i end
                    if r.frames > bestFps then bestFps = r.frames end
                end
            end
            add("")
            add("per-second fps: best %d | worst %d (second #%d incl. partial seconds)", bestFps, worstFps, worstSec)
        end
    end
    return table.concat(lines, "\n") .. "\n"
end

finish = function()
    if not S.running then return end
    S.running = false

    local handle = S.loopHandle
    S.loopHandle = nil
    if handle ~= nil then
        pcall(function() CancelDelayedAction(handle) end)
    end
    if S.watchdogHandle ~= nil then
        pcall(function() CancelDelayedAction(S.watchdogHandle) end)
        S.watchdogHandle = nil
    end

    local now = os.clock()
    local wallNow = os.time()

    -- close the trailing partial second
    S.secRows[#S.secRows + 1] = {
        frames  = S.secFrames,
        worst   = S.secWorst,
        hitches = S.secHitches,
        partial = true,
    }

    local frames = S.frames
    local stats = computeStats(frames)
    local clockDuration = 0
    if not S.firstTick and S.startClock > 0 then
        clockDuration = now - S.startClock
    end
    local meta = {
        when = os.date("%Y-%m-%d %H:%M:%S", S.startedWall),
        label = S.label,
        loop = S.usingFrameLoop and "per-frame (EngineTick / LoopInGameThreadAfterFrames)" or "fallback (LoopInGameThreadWithDelay 0ms)",
        clockDuration = clockDuration,
        wallDuration = math.max(0, wallNow - S.startedWall),
        secRows = S.secRows,
    }

    local csvOk, csvErr = log.writeFile(S.tracePath, buildCsv(frames))
    local report = buildReport(stats, meta)
    local txtOk, txtErr = log.writeFile(S.summaryPath, report)

    log.info(string.format("perf sample finished: %d frames, avg %.1f fps, p95 %.2f ms, p99 %.2f ms, max %.2f ms, hitches>50ms %d",
        stats.n, stats.n > 0 and (1000 / math.max(stats.avg, 0.001)) or 0, stats.p95, stats.p99, stats.max, stats.c50))
    log.info("trace:   " .. S.tracePath .. (csvOk and "" or (" (write failed: " .. tostring(csvErr) .. ")")))
    log.info("summary: " .. S.summaryPath .. (txtOk and "" or (" (write failed: " .. tostring(txtErr) .. ")")))

    local out = S.outputDevice
    if out ~= nil then
        log.toConsole(string.format("sampled %d frames | avg %.1f fps | p95 %.1fms | p99 %.1fms | max %.1fms | hitches>33ms %d >50ms %d",
            stats.n, stats.n > 0 and (1000 / math.max(stats.avg, 0.001)) or 0, stats.p95, stats.p99, stats.max, stats.c33, stats.c50), out)
        log.toConsole("summary -> " .. S.summaryPath, out)
    end

    S.outputDevice = nil
end

-- Start a sample. Returns true when the loop was started.
function M.start(seconds, label, outputDevice)
    if S.running then
        if outputDevice ~= nil then
            log.toConsole("already sampling, use 'dbh.perf stop' or wait", outputDevice)
        end
        return false
    end

    seconds = tonumber(seconds) or config.DEFAULT_PERF_SECONDS
    if seconds <= 0 then seconds = config.DEFAULT_PERF_SECONDS end
    if seconds > config.MAX_PERF_SECONDS then seconds = config.MAX_PERF_SECONDS end

    S.running        = true
    S.stopRequested  = false
    S.firstTick      = true
    S.frames         = {}
    S.secRows        = {}
    S.secFrames      = 0
    S.secWorst       = 0
    S.secHitches     = 0
    S.duration       = seconds
    S.startedWall    = os.time()
    S.lastPartialWrite = 0
    S.label          = tostring(label or "")
    S.outputDevice   = outputDevice
    S.stamp          = os.date("%Y%m%d_%H%M%S")
    S.tracePath      = string.format("%s/perf_%s.csv", config.TRACE_DIR, S.stamp)
    S.summaryPath    = string.format("%s/perf_%s.txt", config.LOG_DIR, S.stamp)

    local useFrameLoop = (EngineTickAvailable == true) and (LoopInGameThreadAfterFrames ~= nil)
    S.usingFrameLoop = useFrameLoop

    local ok, handle
    if useFrameLoop then
        ok, handle = pcall(LoopInGameThreadAfterFrames, 1, onFrame)
    else
        ok, handle = pcall(LoopInGameThreadWithDelay, 0, onFrame)
    end

    if not ok or handle == nil then
        S.running = false
        log.error("could not start per-frame loop: " .. tostring(handle))
        if outputDevice ~= nil then
            log.toConsole("failed to start sampler (see log): " .. tostring(handle), outputDevice)
        end
        return false
    end

    S.loopHandle = handle

    -- watchdog: complain if the loop never fires
    if ExecuteInGameThreadWithDelay ~= nil then
        local wok, whandle = pcall(ExecuteInGameThreadWithDelay, 5000, function()
            if S.running and #S.frames == 0 then
                log.error("watchdog: per-frame loop produced no ticks in 5s (loop handle " .. tostring(S.loopHandle) .. ")")
            end
        end)
        S.watchdogHandle = wok and whandle or nil
    end

    log.info(string.format("perf sample started: duration %ds, label '%s', loop=%s", seconds, S.label, S.usingFrameLoop and "frames" or "delay0"))
    if outputDevice ~= nil then
        log.toConsole(string.format("sampling %ds of frame times (%s loop)... results will be printed and saved when done",
            seconds, S.usingFrameLoop and "per-frame" or "fallback"), outputDevice)
    end
    return true
end

function M.requestStop()
    if S.running then
        S.stopRequested = true
        return true
    end
    return false
end

function M.isRunning()
    return S.running
end

function M.statusLine()
    if not S.running then return "idle" end
    return string.format("sampling %ds (%.1fs elapsed, %d frames)", S.duration, os.clock() - S.startClock, #S.frames)
end

return M
