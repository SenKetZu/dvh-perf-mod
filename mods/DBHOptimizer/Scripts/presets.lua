-- CVar presets (Tier 1 of the optimisation plan).
-- Each preset is a list of console commands executed through engine.execConsole().
-- Baseline values below were measured live on the client (see logs/cvars_baseline.txt).

local M = {}

M.presets = {
    -- Shadow-focused presets (the #1 GPU suspect: ShadowQuality=4 at 1440p in DX11).
    ["shadows-med"] = {
        desc = "engine shadow preset -> medium (sg.ShadowQuality 2)",
        cmds = { "sg.ShadowQuality 2" },
    },
    ["shadows-low"] = {
        desc = "engine shadow preset -> low (sg.ShadowQuality 1)",
        cmds = { "sg.ShadowQuality 1" },
    },
    ["shadows-off"] = {
        desc = "engine shadow preset -> off (sg.ShadowQuality 0)",
        cmds = { "sg.ShadowQuality 0" },
    },
    ["shadows-csm"] = {
        desc = "direct CSM knobs: 1024 max CSM res, 1024 max res, 0.5 distance, 2 cascades",
        cmds = {
            "r.Shadow.MaxCSMResolution 1024",
            "r.Shadow.MaxResolution 1024",
            "r.Shadow.DistanceScale 0.5",
            "r.Shadow.CSM.MaxCascades 2",
        },
    },
    ["view-far"] = {
        desc = "shorter view distance and thinner foliage (baseline is ViewDistanceScale 0.8 / foliage 0.4)",
        cmds = {
            "r.ViewDistanceScale 0.6",
            "foliage.DensityScale 0.25",
            "grass.DensityScale 0.25",
        },
    },
    ["view-near"] = {
        desc = "very short view distance / foliage (stress test)",
        cmds = {
            "r.ViewDistanceScale 0.4",
            "foliage.DensityScale 0.1",
            "grass.DensityScale 0.1",
        },
    },
    ["stream-smooth"] = {
        desc = "GC and async loading smoothing for chunk-streaming hitches",
        cmds = {
            "gc.TimeBetweenPurgingPendingKillObjects 30",
            "s.AsyncLoadingTimeLimit 2.0",
        },
    },
    -- Asset pop-in / streaming: measured baseline was extremely conservative
    -- (FramesForFullUpdate 60, PoolSize 800 MB, MipBias 1, AsyncLoading 1 ms,
    -- LevelStreamingActorsUpdate 1 ms, UnregisterComponents 0.5 ms).
    ["popin-tuned"] = {
        desc = "streaming reactivity + pool: FramesForFullUpdate 1, PoolSize 4000, MipBias 0, faster async/level streaming",
        cmds = {
            "r.Streaming.FramesForFullUpdate 1",
            "r.Streaming.PoolSize 4000",
            "r.Streaming.MipBias 0",
            "r.Streaming.MaxNumTexturesToStreamPerFrame 40",
            "r.Streaming.NumStaticComponentsProcessedPerFrame 100",
            "s.AsyncLoadingTimeLimit 4.0",
            "s.LevelStreamingActorsUpdateTimeLimit 4.0",
            "s.UnregisterComponentsTimeLimit 2.0",
        },
    },
    -- Server/replication tuning (host side).
    ["server-tuned"] = {
        desc = "adaptive net update frequency on, dormancy on (server CPU / bandwidth)",
        cmds = {
            "net.UseAdaptiveNetUpdateFrequency 1",
            "net.DormancyEnable 1",
        },
    },
    -- FPS cap: game ships with FrameRateLimit=120 -> t.MaxFPS 120.
    ["fps-144"] = {
        desc = "raise engine fps cap to 144 (game default is 120 via GameUserSettings FrameRateLimit)",
        cmds = {
            "t.MaxFPS 144",
        },
    },
    ["resolution"] = {
        desc = "drop render resolution to 67% (tests fill-rate / shadow cost scaling)",
        cmds = { "r.ScreenPercentage 67" },
    },
    ["baseline"] = {
        desc = "restore the measured defaults (ShadowQuality 4 / CSM 3072 / default foliage etc.)",
        cmds = {
            "sg.ShadowQuality 4",
            "r.Shadow.MaxCSMResolution 3072",
            "r.Shadow.MaxResolution 3072",
            "r.Shadow.DistanceScale 1.0",
            "r.Shadow.CSM.MaxCascades 4",
            "r.ViewDistanceScale 0.8",
            "foliage.DensityScale 0.4",
            "grass.DensityScale 0.4",
            "gc.TimeBetweenPurgingPendingKillObjects 15",
            "s.AsyncLoadingTimeLimit 1.0",
            "s.LevelStreamingActorsUpdateTimeLimit 1.0",
            "s.UnregisterComponentsTimeLimit 0.5",
            "r.Streaming.FramesForFullUpdate 60",
            "r.Streaming.PoolSize 800",
            "r.Streaming.MipBias 1",
            "r.Streaming.MaxNumTexturesToStreamPerFrame 20",
            "r.Streaming.NumStaticComponentsProcessedPerFrame 50",
            "net.UseAdaptiveNetUpdateFrequency 0",
            "t.MaxFPS 120",
            "r.ScreenPercentage 84",
        },
    },
}

-- Stable ordering for listings.
M.order = {
    "popin-tuned", "server-tuned", "fps-144",
    "shadows-med", "shadows-low", "shadows-off", "shadows-csm",
    "view-far", "view-near", "resolution", "stream-smooth", "baseline",
}

return M
