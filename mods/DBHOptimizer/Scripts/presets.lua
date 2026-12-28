-- CVar presets (Tier 1 of the optimisation plan).
-- Each preset is a list of console commands executed through engine.execConsole().
-- Values mirror the UE5 CVars described in docs/PROFILING.md.

local M = {}

M.presets = {
    ["gpu-light"] = {
        desc = "Lumen GI off, Lumen reflections off, virtual shadow maps off (biggest GPU win)",
        cmds = {
            "r.DynamicGlobalIlluminationMethod 0",
            "r.ReflectionMethod 0",
            "r.Shadow.Virtual.Enable 0",
        },
    },
    ["gpu-medium"] = {
        desc = "SSGI + SSR + standard cascaded shadow maps",
        cmds = {
            "r.DynamicGlobalIlluminationMethod 2",
            "r.ReflectionMethod 2",
            "r.Shadow.Virtual.Enable 0",
        },
    },
    ["gpu-heavy"] = {
        desc = "keep Lumen GI, Lumen reflections off, virtual shadow maps off",
        cmds = {
            "r.DynamicGlobalIlluminationMethod 1",
            "r.ReflectionMethod 0",
            "r.Shadow.Virtual.Enable 0",
        },
    },
    ["view-far"] = {
        desc = "shorter view distance and thinner foliage",
        cmds = {
            "r.ViewDistanceScale 0.6",
            "foliage.DensityScale 0.5",
        },
    },
    ["stream-smooth"] = {
        desc = "GC and async loading smoothing for chunk-streaming hitches",
        cmds = {
            "gc.TimeBetweenPurgingPendingKillObjects 30",
            "s.AsyncLoadingTimeLimit 2.0",
        },
    },
    ["baseline"] = {
        desc = "restore engine defaults for every CVar touched by the presets above",
        cmds = {
            "r.DynamicGlobalIlluminationMethod 1",
            "r.ReflectionMethod 1",
            "r.Shadow.Virtual.Enable 1",
            "r.ViewDistanceScale 1",
            "foliage.DensityScale 1",
            "gc.TimeBetweenPurgingPendingKillObjects 60",
            "s.AsyncLoadingTimeLimit 5.0",
        },
    },
}

-- Stable ordering for listings.
M.order = { "gpu-light", "gpu-medium", "gpu-heavy", "view-far", "stream-smooth", "baseline" }

return M
