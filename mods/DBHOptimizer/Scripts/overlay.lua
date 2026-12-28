-- On-screen live FPS overlay.
-- Measures the real game frame time on the game thread (EngineTick per-frame loop) and
-- prints it in-game through KismetSystemLibrary.PrintString every FPS_OVERLAY_UPDATE_MS.
-- The UE4SS debug window's own FPS number is its ImGui thread rate, not the game's.

local config = require("config")
local log    = require("log")
local engine = require("engine")

local M = {}

local S = {
    enabled      = false,
    handle       = nil,
    usingFrames  = false,
    first        = true,
    lastClock    = 0,
    winStart     = 0,
    winFrames    = 0,
    winWorstMs   = 0,
    printErrors  = 0,
    lastText     = "",
}

local function cancelLoop()
    if S.handle ~= nil then
        pcall(function() CancelDelayedAction(S.handle) end)
        S.handle = nil
    end
end

local function onFrame()
    if not S.enabled then return end

    local now = os.clock()
    if S.first then
        S.first = false
        S.lastClock = now
        S.winStart = now
        return
    end

    local dt = (now - S.lastClock) * 1000
    S.lastClock = now
    if dt < 0 then dt = 0 end
    if dt > 60000 then dt = 60000 end

    S.winFrames = S.winFrames + 1
    if dt > S.winWorstMs then S.winWorstMs = dt end

    local elapsed = now - S.winStart
    local interval = math.max(config.FPS_OVERLAY_UPDATE_MS, 100) / 1000
    if elapsed >= interval then
        local fps = S.winFrames / elapsed
        local avgMs = (elapsed / S.winFrames) * 1000
        local text = string.format("FPS %.1f | %.1f ms | worst %.1f ms", fps, avgMs, S.winWorstMs)
        S.lastText = text

        local ok, err = engine.printString(text, elapsed + 0.25, config.FPS_OVERLAY_COLOR)
        if not ok then
            S.printErrors = S.printErrors + 1
            if S.printErrors == 1 or S.printErrors == 10 then
                log.warn("fps overlay printString failed: " .. tostring(err))
            end
        end

        S.winStart = now
        S.winFrames = 0
        S.winWorstMs = 0
    end
end

function M.start()
    if S.enabled then return true end

    S.enabled = true
    S.first = true
    S.winFrames = 0
    S.winWorstMs = 0
    S.printErrors = 0

    local ok, handle
    if EngineTickAvailable == true and LoopInGameThreadAfterFrames ~= nil then
        ok, handle = pcall(LoopInGameThreadAfterFrames, 1, onFrame)
        S.usingFrames = ok and handle ~= nil
    else
        ok, handle = false, nil
    end
    if not S.usingFrames then
        ok, handle = pcall(LoopInGameThreadWithDelay, 0, onFrame)
        S.usingFrames = false
    end

    if not ok or handle == nil then
        S.enabled = false
        log.error("fps overlay: could not start loop: " .. tostring(handle))
        return false, tostring(handle)
    end
    S.handle = handle
    log.info("fps overlay: on")
    return true
end

function M.stop()
    if not S.enabled then return false end
    S.enabled = false
    cancelLoop()
    log.info("fps overlay: off")
    return true
end

function M.toggle()
    if S.enabled then
        M.stop()
        return false
    end
    M.start()
    return true
end

function M.isRunning()
    return S.enabled
end

function M.statusLine()
    if not S.enabled then return "off" end
    return string.format("on (%s loop) - %s", S.usingFrames and "per-frame" or "0ms delay",
        (S.lastText ~= "" and S.lastText or "waiting for frames"))
end

return M
