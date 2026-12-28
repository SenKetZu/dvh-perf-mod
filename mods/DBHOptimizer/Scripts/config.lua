-- DBHOptimizer configuration.
-- Paths point into the modding workspace so results are easy to inspect from the repo.

local M = {}

M.VERSION = "0.1.0"

-- Where boot reports, perf summaries and logs are written.
M.LOG_DIR   = "F:/dvh-perf-mod/logs"
M.TRACE_DIR = "F:/dvh-perf-mod/logs/traces"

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

-- Dev command bridge: drop a command line into CMD_FILE and the mod executes it
-- (dbh.* handlers or any engine console command), appending the console output to
-- CMD_RESULT. Lets you drive the mod from a terminal/editor without the game window.
M.ENABLE_CMD_BRIDGE = true
M.CMD_POLL_MS       = 400
M.CMD_FILE          = M.LOG_DIR .. "/console_cmd.txt"
M.CMD_RESULT        = M.LOG_DIR .. "/console_result.txt"

return M
