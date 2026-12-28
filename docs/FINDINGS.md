# DBHOptimizer — findings (2026-12-28)

## Environment
- Game: Drive Beyond Horizons, **UE 5.2** (UE4SS `UnrealVersion`), Shipping, launched `-dx11`.
- Hardware: RTX 3060 12 GB, Ryzen 5 3600 (6C/12T), 32 GB RAM, 2560x1440.
- UE4SS v4.0.0 installed in `Binaries/Win64/` (`dwmapi.dll` + `ue4ss/`), mod `DBHOptimizer` in `ue4ss/Mods/`.
- Client sample at 16:16 (connected to friend, `HasAuthority=false`, `LocalRole=2`):
  33.5 fps avg, p50 29 ms, p95 38 ms, p99 45 ms, max 54 ms — GPU 99%, ~74 W, CPU 35% of 12 threads.

## Crash found and fixed (16:17)
- Calling `pc.ConsoleCommand(cmd, true)` from Lua **crashed the client**:
  minidump `UECC-Windows-8D7C05A74769A79C6197E89378EF8447`, `EXCEPTION_ACCESS_VIOLATION` at
  `UE4SS.dll+0x2D3822` (`call qword ptr [rax+0x80]`, target `0xFFFFFFFFFFFFFFFF`).
  `ConsoleCommand` is not a UFunction, so indexing it yields an invalid object and UE4SS 4.0.0's
  Lua UFunction-call path dereferences garbage (`call_ufunction_from_lua`).
- `pc:ProcessConsoleExec(cmd, nil, pc)` is safe but only dispatches exec-UFUNCTIONs (returns false
  for CVar assignments).
- **Working safe path** (verified live): `Default__KismetSystemLibrary.ExecuteConsoleCommand(nil, cmd, pc)`.
  The leading `nil` matters: UE4SS's UFunction binding discards a leading UObject argument.
- Rule: never call `obj.FunctionName(...)` / `CallFunction` for functions that are not UFunctions
  (like `ConsoleCommand`). Check `ForEachFunction` first.

## What actually limits the frame rate (measured)

### Streaming / pop-in knobs were extremely stingy (measured live via `dbh.cvars`)
| CVar | Game default | Tuned |
|---|---|---|
| `r.Streaming.FramesForFullUpdate` | **60** (default UE is 5) | 1 |
| `r.Streaming.PoolSize` | **800 MB** (12 GB VRAM, 6.7 GB used) | 4000 |
| `r.Streaming.MipBias` | **1** (blurrier mips) | 0 |
| `r.Streaming.MaxNumTexturesToStreamPerFrame` | 20 | 40 |
| `r.Streaming.NumStaticComponentsProcessedPerFrame` | 50 | 100 |
| `s.AsyncLoadingTimeLimit` | **1.0 ms** | 4.0 |
| `s.LevelStreamingActorsUpdateTimeLimit` | **1.0 ms** | 4.0 |
| `s.UnregisterComponentsTimeLimit` | **0.5 ms** | 2.0 |

`FramesForFullUpdate=60` means the texture streaming manager only re-evaluates what to stream once
per 60 frames — at ~45 fps that's **1.3 s of delay before streaming reacts** → pop-in.
Pool of 800 MB on a 12 GB card forces aggressive mip dropping/streaming churn.
`s.AsyncLoadingTimeLimit=1` / `s.LevelStreamingActorsUpdateTimeLimit=1` integrate only 1 ms/frame of
async/level-streaming work → late spawns and late materialisation.

### Server / replication
- Only these net CVars exist in this build: `net.UseAdaptiveNetUpdateFrequency` (was 0 → 1),
  `net.DormancyEnable` (already 1).
- `NetServerMaxTickRate`, `net.MaxNetUpdateFrequency`, etc. are NOT console variables here
  (config properties / not registered) — `GetConsoleVariableStringValue` returns empty.
- In the menu there is no `NetDriver`; while hosting a listen session `HasAuthority=true,
  LocalRole=3`; as a client `HasAuthority=false, LocalRole=2`.
- **`t.MaxFPS=120`** — the game ships `FrameRateLimit=120` in `GameUserSettings.ini`.
  144 fps is impossible until that is raised (set to 144 in GameUserSettings + `t.MaxFPS 144`).

### World audit (in garage at 16:31, host, `L_MainLevel`)
- 209,380 UObjects; 2,612 actors (415 classes).
- Top classes: 1042 StaticMeshActor, 179 BP_Props_Light_C, 177 CircuitPaintableWall_01_C,
  158 DecalActor, 67 SLLandscapePCG, 55 CircuitPaintableWall_02_C, 54 PlotExhaust5_C, ...
- Tick flags: 861 actors `bCanEverTick`, **156 every-frame (TickInterval<=0)**, 705 throttled.
- Every-frame classes: BP_DoorLocker_C(9), BP_InflatablePoupee_C(9), BP_GTR_Rim_C(8),
  PaintBomb_C(8), BP_Door_Ben_C(6), LootV2_StickerMaster_C(5)...
- Perf sample in that session: 67.7 fps avg, p99 26 ms — but a **1639 ms freeze** (0.1% low 0.6 fps).
- Frame cost scales with resolution: 35.3 fps @84% → 43.3 fps @50% (12 ms → 23 ms) = ~10 ms
  resolution-dependent; shadows off gained ~10 ms more (45 fps). Remaining ceiling after that is
  game-thread (one thread ~73% of a core, render thread ~46%, third ~35%).

## Applied (persisted in `%LOCALAPPDATA%\DriveBeyondHorizons\Saved\Config\Windows\Engine.ini` `[SystemSettings]`)
- Streaming/pop-in: 8 CVars above.
- Server: `net.UseAdaptiveNetUpdateFrequency=1`, `net.DormancyEnable=1`.
- FPS: `t.MaxFPS=144`, `GameUserSettings.ini FrameRateLimit=144`.
- Backups in `logs/backup_config_20261228/`.
- The mod also auto-applies `popin-tuned, server-tuned, fps-144` on launch once a PlayerController
  exists, so it survives config rewrites by the game.

## Next (needs an in-game session)
1. Join/host and drive 60–90 s with `dbh.perf 60 in-session` → compare p99/hitches/1.6 s freeze.
2. If the 1.6 s freeze persists, capture a trace (`-trace=cpu,gpu,frame,loadtime`) — needs a
   restart with launch args.
3. Server side: once a NetDriver exists, read `NetServerMaxTickRate` etc. and consider lowering;
   measure host CPU with a connected client.
