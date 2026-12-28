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

return M
