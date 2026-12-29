-- DBHOptimizer configuration.
-- Log location is portable: %LOCALAPPDATA%\DriveBeyondHorizons\Saved\DBHOptimizer
-- (the installer creates the folder; override with the DBHOPT_LOG_DIR env var).

local M = {}

M.VERSION = "0.1.0"

-- Where boot reports, perf summaries and logs are written.
local function computeLogDir()
    local override = os.getenv and os.getenv("DBHOPT_LOG_DIR")
    if override and override ~= "" then
        return (override:gsub("\\", "/"))
    end
    local base = os.getenv and os.getenv("LOCALAPPDATA")
    if base and base ~= "" then
        return (base:gsub("\\", "/")) .. "/DriveBeyondHorizons/Saved/DBHOptimizer"
    end
    -- Fallback: derive from UE4SS package.path (<...>/ue4ss/Mods/DBHOptimizer/Scripts/?.lua)
    local paths = package and package.path or ""
    for entry in paths:gmatch("[^;]+") do
        local scriptsDir = entry:match("^(.*)/%?%.lua$")
        if scriptsDir and scriptsDir:find("DBHOptimizer") then
            return (scriptsDir:gsub("/Scripts$", "")) .. "/logs"
        end
    end
    return "logs"
end

M.LOG_DIR   = computeLogDir()
M.TRACE_DIR = M.LOG_DIR .. "/traces"

M.DEFAULT_PERF_SECONDS = 20
M.MAX_PERF_SECONDS     = 300
M.MAX_PERF_FRAMES      = 200000

-- Thresholds (milliseconds) used for hitch counts in reports.
M.HITCH_MS       = 33.4
M.HITCH_BAD_MS   = 50.0
M.HITCH_SEVERE_MS = 100.0
M.HITCH_FREEZE_MS = 250.0

-- Presets applied automatically once the first PlayerController exists (after boot /
-- map load). Console CVars do not persist across restarts, so the mod re-applies the
-- tuned set every launch. Set to {} to disable.
M.AUTO_APPLY_PRESETS  = { "popin-tuned", "server-tuned", "fps-144" }
M.AUTO_APPLY_POLL_MS  = 1000

-- On-screen game-FPS overlay (KismetSystemLibrary.PrintString). Toggle with "dbh.fps".
-- NOTE: PrintString is a no-op in UE5 Shipping builds (compiled out), so the overlay text
-- never appears in this game. Kept off by default; the perf sampler (dbh.perf) is the
-- reliable measurement path. The UE4SS debug window's own FPS counter measures its ImGui
-- thread, not the game.
M.FPS_OVERLAY_DEFAULT_ON = false
M.FPS_OVERLAY_UPDATE_MS  = 500
M.FPS_OVERLAY_COLOR      = { R = 1.0, G = 0.9, B = 0.2, A = 1.0 }

-- Client/server session tuning (applied automatically once a NetDriver exists or when the
-- world reports a networked session; role changes host<->client are re-detected).
M.SESSION_POLL_MS        = 2000
M.SESSION_GC_INTERVAL    = 45          -- gc.TimeBetweenPurgingPendingKillObjects (game default: 15)
-- Host replication rate. The game's SteamCoreSocketsNetDriver runs NetServerMaxTickRate=60
-- and MaxNetTickRate=60; replication is the main per-client CPU cost on a listen server
-- (800+ replicated actors, ~370 bAlwaysRelevant, 100+ at NetUpdateFrequency 100 Hz).
-- Halving the net tick rate halves the per-client replication passes. Do NOT set
-- bClampListenServerTickRate (it caps the host frame rate to this value).
M.SESSION_HOST_TICK_RATE     = 30      -- NetServerMaxTickRate
M.SESSION_HOST_MAX_NET_TICK  = 30      -- MaxNetTickRate
-- Engine frame-rate smoothing: the game ships SmoothedFrameRateRange 30..120 with
-- bSmoothFrameRate=true. Below the lower bound UE clamps DeltaSeconds (1/30), i.e. the game
-- enters slow motion - on a listen server that slow motion propagates to every client.
-- Lowering the bound to 10 keeps the simulation real-time down to 10 fps (no slow-mo).
M.SESSION_SMOOTH_LOWER       = 10
M.SESSION_SMOOTH_UPPER_MIN   = 144

-- Client-side cosmetic tick throttling (OFF by default).
-- It lowered PrimaryActorTick.TickInterval to 0.25 s (4 Hz) on distant instances of the
-- classes below. Two problems made it worse than the (unmeasured, negligible) saving:
--   * it was one-way: an actor throttled once while far away stayed at 4 Hz forever, so a
--     spray can (PaintBomb_C) / door / rim updated ~15x slower once the player walked up to
--     it - spray painting became almost imperceptible;
--   * several of the classes are gameplay objects, not decoration.
-- It now restores the original TickInterval when the actor comes back within the radius,
-- and PaintBomb_C (the spray can item) is no longer in the list at all.
-- Turn it on with `dbh.session throttle on` (or set this to true).
M.COSMETIC_TICK_ENABLED = false
M.COSMETIC_TICK_CLASSES = {
    "BP_DoorLocker_C",
    "BP_InflatablePoupee_C",
    "BP_GTR_Rim_C",
    "BP_Door_Ben_C",
    "LootV2_StickerMaster_C",
}
M.COSMETIC_THROTTLE_INTERVAL = 0.25    -- seconds (4 Hz instead of every frame)
M.COSMETIC_THROTTLE_RADIUS   = 6000    -- cm (60 m)

-- Dev command bridge: drop a command line into CMD_FILE and the mod executes it
-- (dbh.* handlers or any engine console command), appending the console output to
-- CMD_RESULT. Lets you drive the mod from a terminal/editor without the game window.
M.ENABLE_CMD_BRIDGE = true
M.CMD_POLL_MS       = 400
M.CMD_FILE          = M.LOG_DIR .. "/console_cmd.txt"
M.CMD_RESULT        = M.LOG_DIR .. "/console_result.txt"

return M
