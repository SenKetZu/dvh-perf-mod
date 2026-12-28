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

## Client-server measurements and session tuning (2026-12-28, later)

- Client connected to friend's host (`HasAuthority=false`, `LocalRole=2`):
  **20.6 fps avg / 48.6 ms / worst 56 ms** (`dbh.status` overlay loop) — vs 120 fps in menus.
  This is the worst case and the target of `session.lua`.
- NetDriver class defaults (CDO, read live): `NetServerMaxTickRate=0`, `MaxNetTickRate=0`,
  `MaxInternetClientRate=10000`, `MaxClientRate=15000`, `bClampListenServerTickRate=false`;
  `Actor.NetUpdateFrequency=100`, `MinNetUpdateFrequency=2`, `NetCullDistanceSquared=225000000`
  (15000 cm = 150 m), `NetPriority=1.0`, `PlayerController.NetUpdateFrequency=100`, priority 3.
  `net.DormancyEnable=1` (already on). `net.UseAdaptiveNetUpdateFrequency=0` originally → now 1.
  `net.MaxNetUpdateFrequency` / `NetServerMaxTickRate` / `net.MaxTickRate` do NOT exist as CVars
  in this build (only config/UPROPERTY), so they can only be changed on the live NetDriver object.
- Game ships `gc.TimeBetweenPurgingPendingKillObjects=15` (engine default 60) → aggressive GC,
  likely source of periodic hitches.
- `session.lua` (new):
  - Host: lowers `NetServerMaxTickRate` and `MaxNetTickRate` to 30 on the live NetDriver
    (60 -> 30), logs before/after. `net.UseAdaptiveNetUpdateFrequency=1` already auto-applied.
    NOTE: it deliberately does NOT set `bClampListenServerTickRate=true` (see below).
  - Both: `gc.TimeBetweenPurgingPendingKillObjects=45` and frame-rate smoothing lower bound
    30 -> 10 (removes slow motion below 30 fps).
  - Client: throttles `PrimaryActorTick.TickInterval` to 0.25 s for cosmetic every-frame classes
    (BP_DoorLocker_C, BP_InflatablePoupee_C, BP_GTR_Rim_C, PaintBomb_C, BP_Door_Ben_C,
    LootV2_StickerMaster_C) farther than 60 m from the local pawn. Local/visual only.
  - Commands: `dbh.session [status|apply]`.

## Host-FPS phenomenon investigation (2026-12-28 ~17:05)

User report: "FPS depends a lot on the host; each client costs the host ~20 fps, and clients
move at the host's speed."

Measured live on the host (Ryzen 5 3600 / RTX 3060):
- **Host with 0 clients**: **54.5 fps avg** (546 frames, p50 17 ms, p95 26 ms, p99 40 ms,
  max 50 ms, 11 hitches >33 ms). Already below 60 fps with no clients in that area.
- **NetDriver**: class `/Script/SteamCoreSockets.SteamCoreSocketsNetDriver` (Steam P2P sockets
  plugin, not vanilla IpNetDriver). Live values: `NetServerMaxTickRate=60`, `MaxNetTickRate=60`,
  `bClampListenServerTickRate=false`, `MaxClientRate=100000000`, `MaxInternetClientRate=100000000`.
- **Replication load** (world streaming 663 -> 833 actors during the sample, 1202 PCG at peak):
  - 833 actors with `bReplicates=true` (grows with streaming).
  - **373 `bAlwaysRelevant=true`** (e.g. BP_Fence_Wire_C 78, BP_Fence_E_C 44, BP_Paille_B_C 26,
    BP_Cow_C 12, BP_PoopCow_A/B 22, PRRoad 11, gas barrels, WorldSettings...) — replicated to
    every connection regardless of distance. 37 of those run at ≥60 Hz (BP_Cow_C 12, PRRoad 11,
    zombies 6, weather, slot machine...). One `SLLandscapePCG` sample:
    `bReplicates=true, bAlwaysRelevant=false, NetUpdateFrequency=100, NetCullDistanceSquared=225000000
    (=150 m), NetDormancy=1`.
  - **SLLandscapePCG**: 444 -> 1202 actors, all `bReplicates=true`, `NetUpdateFrequency=100`.
  - All replicated actors sampled were **DORM_Awake** (NetDormancy=1) -> `net.DormancyEnable` has
    nothing to sleep in practice.
  - Within 150 m of the host pawn: 40 replicated actors (4 at 100 Hz, 36 at ~1 Hz).
- **Slow-motion coupling (`SmoothedFrameRateRange`)**: Engine `bSmoothFrameRate=true`,
  `SmoothedFrameRateRange` = **LowerBound 30.0 .. UpperBound 120.0**. Below 30 fps UE clamps
  `DeltaSeconds` to 1/30, i.e. the game enters **slow motion**. On a listen server the host runs
  the server simulation, so when the host drops below 30 fps everything replicated
  (vehicle/movement/clock) slows down -> **clients "move at the host's speed"**. A client below
  30 fps also slow-motions itself (measured client was 20.6 fps < 30).
- **t.MaxFPS regression**: the mod sets `t.MaxFPS 144` at start, but the engine resets it to
  `GameUserSettings.FrameRateLimit=120` (observed 120 in the host). Fixed: the auto-apply loop now
  re-checks `t.MaxFPS` every second and restores 144, logging `restored t.MaxFPS 120 -> 144`.

Bugs found and fixed during this investigation:
1. `session.lua` applied once and never re-evaluated the role (it had detected `client` at
   17:02:36, then the user hosted; `role=client`, `hostApplied=false`, so host tuning never ran).
   Now role + NetDriver are re-checked every poll and re-applied on host<->client change.
2. NetDriver discovery now prefers `world.NetDriver` (finds the SteamCoreSocketsNetDriver
   subclass); `FindFirstOf("NetDriver")` is kept as fallback.
3. Earlier host tuning set `bClampListenServerTickRate=true`, which caps the listen server's own
   frame rate to `NetServerMaxTickRate` (30 fps cap for the host). Removed: only
   `NetServerMaxTickRate`/`MaxNetTickRate` are lowered to 30.
4. `SmoothedFrameRateRange` is now lowered at runtime on session (30..120 -> 10..144, verified
   writable from Lua and read back; game stays alive), so a session at 15–30 fps no longer
   slow-motions.
5. `session.lua` cosmetic-throttle location fallback used `GetActorLocation()` (not callable in
   UE4SS Lua) -> now `K2_GetActorLocation()`.

Why "each client costs host ~20 fps" is plausible: per net tick the server iterates every
replicated actor for every connection (relevancy, dormancy, update-frequency due checks) and
serialises due ones (373 always-relevant + ~100 Hz actors + 1200 PCG actors at 100 Hz when
relevant). Cost scales with replicated-actor count x net tick rate x connections; halving
60 -> 30 net ticks/s halves those replication passes per client. Measurement with 1 client
connected is still needed to confirm the exact fps delta.

Remaining lever (not applied by default, opt-in if still needed): host-side trim of
always-relevant decorative replication (e.g. bAlwaysRelevant=false + NetUpdateFrequency=1 for
fences/hay/PRRoad/gas barrels classes), since those are sent to every connection regardless of
distance.

## Overlay attempt (failed, removed)
- `KismetSystemLibrary.PrintString` is compiled out in UE5 Shipping → no on-screen text.
- `AHUD:ReceiveDrawHUD` hook registered but never fires: the game's HUD is base
  `/Script/Engine.HUD` and its `Canvas` is never valid (UMG game), so `DrawText` is unusable.
- Native D3D11 Present-hook + ImGui DLL crashed the game with `EXCEPTION_STACK_OVERFLOW`
  (recursive Present hook after patching the swapchain vtable). Native project and injector were
  deleted; the Lua overlay is off by default. Measurement uses `dbh.perf` (CSV + p50/p95/p99).

## Next (needs an in-game session)
1. Host with 1 client: run `dbh.perf 30 host-1client` and compare against the 0-client
   baseline (54.5 fps / 18.3 ms avg) — confirms the ~20 fps per-client claim.
   Check `DBHOptimizer.log` for `session host tune: after -> NetServerMaxTickRate=30 ...`.
2. Client connected: `dbh.perf 60 in-session` -> compare p99/hitches/1.6 s freeze and check
   whether the slow-motion below 30 fps disappeared (`session: frame smoothing range ...`).
3. If host still loses lots of fps per client after tick rate 30: opt-in host trim of
   always-relevant decorative replication (fences / hay / PRRoad / barrels).
4. If the 1.6 s freeze persists, capture a trace (`-trace=cpu,gpu,frame,loadtime`) — needs a
   restart with launch args.

## Deep A/B on the host (interleaved baseline, 2026-12-28 19:13-19:25)

Host was the listen server with 1 client connected (`clients=1`), actors 583, UObject 441,630.
Per-thread CPU: game thread 85% (TID 22488 = GetCurrentThreadId), render thread 74%, GPU 53% / 109 W.
=> the host is **CPU / game-thread bound**, not GPU / fill-rate bound.

Interleaved-baseline results (delta = test - avg(B1,B2); noise ~ +-1 ms):
- `res-50` (half render resolution): **+0.33 ms only**  -> not fill-rate bound.
- `res-67`: +0.23 ms; `aa-off`: +0.93 ms; `grass-off` +1.3; `detail-0` +1.2;
  `foliage-low` +1.0; `view-0.5` +1.9 (but base itself was 40 fps then -> drift);
  `shadow-512/1casc`, `ao-off`, `df-off`: ~0 (noise); `ssr-off` -1.8, `bloom-mb` -2.5,
  `cloud-fog` -3.4 (negative = run-to-run drift, not real cost).
  => **render CVars give essentially nothing on the host** (they would help a GPU-bound client).
- `physics-light` CVars: no effect. `p.Chaos.Simulation.Enable 0`: 44.7 -> **50.1 fps** (+5.4 fps,
  ~2.4 ms) -> Chaos physics costs ~2.4 ms/frame on the host.
- All 769 actor ticks disabled (except pawn/PC): 40.7 fps vs 46.4 fps restored -> **no gain**
  (actor ticks are not the bottleneck).
- `pcg-fast` CVars: no effect.
- Lowering streaming budgets (AsyncLoading / LevelStreamingActors / Unregister 4/4/2 -> 0.5/0.5/0.25):
  no gain.
- Replication trim (NetUpdateFrequency 100->1/2, bAlwaysRelevant false for PRRoad, SLLandscapePCG,
  fences, cows...): +1.9 fps (~2.4 ms) on host **but BROKE the clients: they stopped seeing the
  road** (PRRoad/PRRoadState state is replicated and needs its update rate/relevancy).
  -> REVERTED and the command was removed from the mod (never trim worldgen replication).

Host FPS also drifts a lot over time in a live session (50 -> 35 -> 45 fps within minutes depending
on location/streaming/player activity), so any CVar A/B on the host must use an interleaved
baseline (`scripts/ab-test.ps1` now does B1 -> test -> B2 and reuses B2 as the next B1).
## Physics incident (2026-12-28 19:21-19:33) - DO NOT toggle Chaos at runtime

During the host A/B tests, `dbh.cmd p.Chaos.Simulation.Enable 0` then `1` and the
`physics-light` CVars (`p.Chaos.Solver.Iterations.Position/Velocity 2/1`,
`p.Chaos.Solver.Collision.PositionFrictionIterations/VelocityFrictionIterations 0`,
`p.MaxPhysicsDeltaTime 0.05`, `p.IterationsPerTimeSlice 4`, `p.AsyncCharacterMovement 1`)
were applied and restored. Even after restoring the CVars to their previous values
(`-1` / `0`), the running game stayed broken:
- loose objects slid on the floor with **no friction/drag** (gamma/friction solver lost);
- host collapsed to **17.3 fps / 57.9 ms** (p50 57, p99 83) with **game thread 55% and GPU 26%**
  (threads mostly waiting on the corrupted physics state).

Only a **full game restart** fixed it (after restart the host is back to 93.5 fps / 10.7 ms at
log-in and physics works again). Conclusion: never toggle `p.Chaos.Simulation.Enable` or Chaos
solver iteration/friction CVars on a live world; the Chaos solve stack caches its config and does
not re-initialise. The `physics-light` preset and the `physics-light` A/B test entry were
removed from the mod and from `scripts/ab-test.ps1`.
## External sampling profile of the host (2026-12-28 19:38-19:49)

Method: `scripts/sample-thread.py` (read-only: OpenThread/SuspendThread/GetThreadContext/
ResumeThread + ReadProcessMemory of the stack; no injection, no hooks), 1 kHz, 10-12 s, then
symbolised against `DriveBeyondHorizons-Win64-Shipping.pdb` with llvm-symbolizer
(`--relative-address --output-style=JSON`).

Host state: listen server with 1 client connected, ~45-68 fps (it swings a lot with location),
GPU 46-53%, game thread (TID 2636 = GetGameThreadId) 75-83%, render thread (TID 24128) 70-78%.

Game thread (10000 samples):
- 20.8% ntdll+0x166474 = NtWaitForSingleObject (frame sync wait).
- 33.8% own exe code, spread across many functions (no single dominant one):
  - Blueprint VM: UObject::execLocalVariable 4.3%, ProcessLocalScriptFunction 3.3%,
    ProcessScriptFunction 2.9%, execInstanceVariable 2.7%, execCallMathFunction 1.2%,
    execLocalVirtualFunction 1.2%, ProcessContextOpcode 1.2%, execDynamicCast 0.9%,
    UFunction::Invoke 1.0%, execLet/execLetBool 1.4%, CallFunction 0.8% ...
  - Reflection / component lookup: AActor::ForEachAttachedActors 4.5%,
    AActor::FindComponentByClass 3.3%, AActor::GetComponentsByInterface 2.5% (top caller:
    UActorSoundParameterInterface::GetImplementers), AActor::ForEachComponent_Internal<UVehicleWheelBase>
    2.5% (caller: UDBHFlightRigSubsystem::GetFlightParts), UClass::FindFunctionByName 2.0%,
    UClass::ImplementsInterface 1.8%, StaticFindObjectFastInternalThreadSafe 1.2%,
    TSet<UObjectBase*> inserts 1.1%, FWeakObjectPtr::IsValid 0.8%.
  - Landscape (SantorLand plugin): USLLandscapeComponent::GetQuadTreeAtLocation 4.2% (recursive),
    USLLandscapeComponent::DrawPMC (component tick) and DrawQuadTree (with FString-format TMap).
  - Chaos: TAABBTree traversal 1.9% + 0.7%, FPerShapeData::UpdateShapeBounds 1.5%,
    FPhysicsSolverBase::AdvanceAndDispatch, FDirtyRigidParticleData.
  - Tick machinery: FTickFunction::QueueTickFunction 2.7%, TGraphTask<FTickFunctionTask>::ExecuteTask
    2.6%, FTickTaskSequencer, FGraphEvent::DispatchSubsequents, FStallingTaskQueue::Pop.
  - Transforms: USceneComponent::UpdateChildTransforms 2.1%, UpdateComponentToWorld*.
  - Allocator churn: FMallocBinned2 Realloc 2.9% / Free 1.5% / Malloc 0.9%.
- ~41% of samples are in other modules / long tail (<0.1% each).

Render thread (10000 samples): 31.5% ntdll wait, nvwgf2umx (D3D11 driver) 11.7%,
d3d11.dll 3.0%, own exe 13.7% (FMallocBinned2 Free/Malloc/Realloc, FD3D11DynamicRHI
SetResourcesFromTables / RHISetShaderUniformBuffer / RHISetStreamSource / LockBuffer,
FHierarchicalStaticMeshSceneProxy::GetDynamicMeshElements, FInstanceSceneShaderData::Build,
FConvexVolume::IntersectBox, FRDGBuilder::Execute).

A/B attribution on the host (interleaved, game-thread busy ms/frame = GT CPU ms / frames):
| step | fps | GT ms/frame |
|---|---|---|
| base | 68.1 | 13.2 |
| all 487 actor ticks off (dbh.ticks off) | 55.9 | 16.2 |
| base again | 67.7 | 13.0 |
| base | 46.2 | 18.0 |
| SLLandscapeComponent ticks off (10 comps) | 43.8 | 16.6 |
| base | 45.6 | 16.6 |
| base | 45.6 | 18.0 |
| Ultra Dynamic Weather + Sky ticks off | 46.0 | 17.4 |
| base | 48.6 | 17.1 |

=> Disabling actor ticks, SLLandscapeComponent ticks, weather/sky ticks or lowering the net
tick rate to 1 (40.7 vs 39.8 fps) did NOT improve the host frame time. The game-thread cost is
spread across Blueprint VM + per-frame reflection/component lookups + engine tick machinery,
not concentrated in one Lua-togglable system.

New mod command: `dbh.ticks off|on` (test-only; disables/re-enables actor PrimaryActorTick,
keeps PlayerController/pawn). New tool: `scripts/sample-thread.py` (external sampler).