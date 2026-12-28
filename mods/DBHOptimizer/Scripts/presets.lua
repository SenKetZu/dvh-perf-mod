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
    -- DEEP optimisations (render / physics / world generation). Use with ab-test.
    ["aa-off"] = {
        desc = "anti-aliasing off (r.AntiAliasingMethod 0 + PostProcessAAQuality 0)",
        cmds = {
            "r.AntiAliasingMethod 0",
            "r.PostProcessAAQuality 0",
            "r.TSR.WaveOps 0",
        },
    },
    ["post-off"] = {
        desc = "post-processing heavy passes off: SSR/AO/bloom/motion blur/DOF/light shafts/contact shadows/DFAO/DF shadows/volumetric cloud+fog/skylight realtime capture",
        cmds = {
            "r.SSR.Quality 0",
            "r.AmbientOcclusionLevels 0",
            "r.AmbientOcclusion.Method 0",
            "r.BloomQuality 0",
            "r.MotionBlurQuality 0",
            "r.DepthOfFieldQuality 0",
            "r.LightShaftQuality 0",
            "r.LightShaftDownSampleFactor 4",
            "r.ContactShadows 0",
            "r.DistanceFieldAO 0",
            "r.DistanceFieldShadowing 0",
            "r.VolumetricCloud 0",
            "r.VolumetricFog 0",
            "r.SkyLight.RealTimeReflectionCapture 0",
            "r.LightCulling.Quality 0",
            "r.LightMaxDrawDistanceScale 0.5",
            "r.SceneColorFringeQuality 0",
            "r.PostProcessAAQuality 0",
            "r.Decals 0",
            "r.Decal.StencilSizeThreshold 1",
        },
    },
    ["shadow-min"] = {
        desc = "minimal cascaded shadows: 512 res, 1 cascades, 0.3 distance, radius threshold, no far cascades",
        cmds = {
            "r.Shadow.MaxCSMResolution 512",
            "r.Shadow.MaxResolution 512",
            "r.Shadow.CSM.MaxCascades 1",
            "r.Shadow.DistanceScale 0.3",
            "r.Shadow.RadiusThreshold 0.03",
            "r.Shadow.MinResolution 32",
            "r.Shadow.MaxNumFarShadowCascades 0",
            "r.Shadow.CSM.TransitionScale 0.5",
        },
    },
    ["grass-off"] = {
        desc = "grass off / minimal: grass.DensityScale 0, no dynamic shadows, cull distance 0.5",
        cmds = {
            "grass.DensityScale 0",
            "grass.CullDistanceScale 0.5",
            "grass.DisableDynamicShadows 1",
        },
    },
    ["foliage-min"] = {
        desc = "foliage density 0.1, LOD distance 0.5, min screen size 0.05, tri cap 500k",
        cmds = {
            "foliage.DensityScale 0.1",
            "foliage.LODDistanceScale 0.5",
            "foliage.MinimumScreenSize 0.05",
            "foliage.MaxTrianglesToRender 500000",
        },
    },
    ["detail-0"] = {
        desc = "r.DetailMode 0 (no small props/decals/particles) + light draw distance scale 0.5",
        cmds = {
            "r.DetailMode 0",
            "r.LightMaxDrawDistanceScale 0.5",
        },
    },
    ["physics-light"] = {
        desc = "Chaos solver: fewer iterations, deferred narrow phase, larger max delta",
        cmds = {
            "p.Chaos.Solver.Iterations.Position 2",
            "p.Chaos.Solver.Iterations.Velocity 1",
            "p.Chaos.Solver.Collision.PositionFrictionIterations 0",
            "p.Chaos.Solver.Collision.VelocityFrictionIterations 0",
            "p.Chaos.Solver.Collision.DeferNarrowPhase 1",
            "p.MaxPhysicsDeltaTime 0.05",
            "p.IterationsPerTimeSlice 4",
            "p.AsyncCharacterMovement 1",
        },
    },
    ["pcg-fast"] = {
        desc = "PCG world generation: multithreading on, more tasks, larger chunk, memory budget, reuse",
        cmds = {
            "pcg.GraphMultithreading 1",
            "pcg.MaxConcurrentTasks 8",
            "pcg.MaxPercentageOfThreadsToUse 100",
            "pcg.AsyncOverrideChunkSize 8192",
            "pcg.DisableAsyncTimeSlicing 0",
            "pcg.Cache.EnableMemoryBudget 1",
            "pcg.Cache.MemoryBudgetMB 512",
            "pcg.Actor.AllowReuse 1",
            "pcg.ISM.AllowReuse 1",
            "pcg.LandscapeCacheGCFrequency 100",
        },
    },
    ["res-50"] = {
        desc = "render resolution 50% (fill-rate stress test)",
        cmds = { "r.ScreenPercentage 50" },
    },
    ["render-min"] = {
        desc = "everything rendering-heavy off at once (post + AA + shadows min + grass off + foliage min + detail 0 + res 67)",
        cmds = {
            "r.SSR.Quality 0",
            "r.AmbientOcclusionLevels 0",
            "r.BloomQuality 0",
            "r.MotionBlurQuality 0",
            "r.DepthOfFieldQuality 0",
            "r.LightShaftQuality 0",
            "r.ContactShadows 0",
            "r.DistanceFieldAO 0",
            "r.DistanceFieldShadowing 0",
            "r.VolumetricCloud 0",
            "r.VolumetricFog 0",
            "r.SkyLight.RealTimeReflectionCapture 0",
            "r.LightCulling.Quality 0",
            "r.LightMaxDrawDistanceScale 0.5",
            "r.SceneColorFringeQuality 0",
            "r.AntiAliasingMethod 0",
            "r.PostProcessAAQuality 0",
            "r.Shadow.MaxCSMResolution 512",
            "r.Shadow.MaxResolution 512",
            "r.Shadow.CSM.MaxCascades 1",
            "r.Shadow.DistanceScale 0.3",
            "r.Shadow.RadiusThreshold 0.03",
            "r.Shadow.MinResolution 32",
            "r.Shadow.MaxNumFarShadowCascades 0",
            "grass.DensityScale 0",
            "grass.DisableDynamicShadows 1",
            "foliage.DensityScale 0.1",
            "foliage.LODDistanceScale 0.5",
            "foliage.MinimumScreenSize 0.05",
            "foliage.MaxTrianglesToRender 500000",
            "r.DetailMode 0",
            "r.ScreenPercentage 67",
        },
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
    "render-min", "post-off", "aa-off", "shadow-min", "grass-off", "foliage-min",
    "detail-0", "resolution", "res-50", "physics-light", "pcg-fast",
    "shadows-med", "shadows-low", "shadows-off", "shadows-csm",
    "view-far", "view-near", "stream-smooth", "baseline",
}

return M
