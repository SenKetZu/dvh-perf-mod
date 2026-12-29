# Native plugin plan — DBHOptimizer Phase 2 (handoff for a new chat)

Read this together with `docs/FINDINGS.md` (all measurements) and `AGENTS.md` (install/usage for
the Lua mod). Everything below is verified against the live game unless marked "to verify".

## STATUS (2026-12-28, end of session) — v0.2 rewrite of the caching layer

**Current state: DBHNative v0.2 is implemented, built and tested outside the game; it still has
to be installed (the DLL can only be replaced with the game closed).** `config\mods.txt` ships
`DBHNative : 0`; install with `scripts\deploy-mod.ps1 -IncludeNative` and set `DBHNative : 1`.
`native.ini` defaults to `observe_only=1` (hooks only count calls).

### v0.2 design (rules learned from the INCIDENT below)

- **Positive results only.** A cached `UFunction*` / component / attached-actor list is only
  stored when the original returned something. "Not found" is never cached (Blueprint classes
  fill their tables while loading).
- **Validated on every hit** (cheap, 1–2 loads):
  - `FindFunctionByName`: the cached `UFunction`'s `NamePrivate` (UObject+0x18) must equal the
    requested FName; plus `epoch` (bumped on world change + TTL) in the key.
  - `FindComponentByClass` / `GetComponentsByInterface`: every cached component's
    `OuterPrivate` (UObject+0x20) must still be the actor of the entry.
- **Per-frame scope** for actor-scoped data (`FindComponentByClass`, `GetComponentsByInterface`,
  `ForEachAttachedActors`): a frame id is bumped by a `UWorld::Tick` hook, so a hit is never
  older than the current frame. When `UWorld::Tick` is not available (`frame == 0`) the
  per-frame caches bypass themselves.
- **Per-thread caches** (heap block fetched through `TlsAlloc`): no locks and no atomics on the
  hit path; counters also live in the block and are summed by the worker thread for the 5 s
  report. Direct-mapped tables: 1024 entries (FindFunctionByName), 512 (FindComponentByClass),
  128 (component lists, cap 16 items), 64 (attached-actor lists, cap 24 items).
- **`ForEachAttachedActors` is a snapshot + replay**: the first call in a frame runs the
  original with a forwarding callback that records the actor pointers; later calls in the same
  frame invoke the caller's `TFunctionRef` for the recorded pointers (same ABI: `{invoke,ctx}`,
  `invoke(ctx, &actor)` returning true to stop). The list is recorded on the stack and only
  published if the whole list fit (an incomplete list is never cached, and the replay copies
  the list before invoking so a re-entrant call cannot corrupt the iteration).
- **No per-call timing**: only 1 call in 256 is measured with `%rdtsc` and used to estimate
  `avg` / `total` in the report. `USLLandscapeComponent::GetQuadTreeAtLocation` is **never
  hooked** (5–9 M calls/s: the instrumentation itself cost ~0.2 core, and it is recursive so
  its measured "total" was inflated by nesting). `ImplementsInterface` is counted but not
  cached (`GetComponentsByInterface` cache already removes most of its calls).
- Toggles (re-read every 250 ms, live): `cache_functions`, `cache_components`, `cache_attached`
  (all require `observe_only=0`). A/B harness: `scripts\native-ab.ps1` (observe → +functions →
  +components → +attached, each with a `dbh.perf` sample, then back to observe).
- Expected gain (from the earlier per-call timings, not yet A/B'd): `FindFunctionByName` ≈ 3 % of
  the game thread, actor lookups ≈ 1–2 %, attached-actors ≈ 1 %. ≈ +3–6 % fps in total.
- **Measured A/B (2026-12-28 21:20, host, in world, interleaved off/on/off/on, 10 s each):**
  caches OFF 28.8 fps (34.72 ms/frame), caches ON 28.9 fps (34.61 ms) → **delta −0.11 ms (+0.1 fps)**
  — inside the ±3 ms run-to-run noise. The caches do what they claim in the counters
  (`FindFunctionByName` 87–96 % hits, `ForEachAttachedActors` 24 %, `GetComponentsByInterface`
  40–68 %, `FindComponentByClass` 0–50 % depending on area) but are not measurable in fps.
  The 44 → 29 fps decline in that session was **streaming/area**, not the caches: audits 90 s apart
  showed SLLandscapePCG 1095 → 67 → 176, AudioComponent 8304 → 1210, UObjects 398 k → 195 k.

### Caller map (return-address sampler, 1-in-256 sampled calls, in `native.log`)

Added to `hooks.cpp` in v0.3: each detour records `_ReturnAddress()` (as module RVA) for 1-in-256
calls into a per-thread 64-entry table, aggregated per slot and logged every stats window
(`callers of <fn> (sampled calls): +0x… xN`). Symbolize with
`llvm-symbolizer --relative-address`. Sampled totals over the session (relative, not ms):

| hooked fn | caller (RVA) | samples | share |
|---|---|---|---|
| `FindComponentByClass` | `UDBHCameraSequencerComponent::UpdateKeyProxies` 0x026715B0 | 41 | 41 % |
| | `AActor::execGetComponentByClass` (BP VM node) 0x0435CCF2 | 23 | 23 % |
| | `AItemSaverState::Tick` 0x0266CE19/0x0266CF08 | 18 | 18 % |
| | `AItemSaverState::GetRealActorTransform` 0x02653618 | 9 | 9 % |
| | rest (DBH components, small) | 9 | 9 % |
| `ForEachAttachedActors` | `AActor::GetAttachedActors` 0x04348C33 | 3755 | ~100 % |
| `GetComponentsByInterface` | `UActorSoundParameterInterface::GetImplementers` 0x044C2B80 | 2111 | ~99 % |
| `ImplementsInterface` | `AActor::GetComponentsByInterface` (internal call) | 42297 | 90 % |
| | `UActorSoundParameterInterface::GetImplementers` | 3158 | 7 % |
| | `UObject::execObjectToInterface` (BP cast) | 573 | 1.2 % |
| | `UObjectBaseUtility::GetInterfaceAddress` | 423 | 0.9 % |
| | `UReplicatePhysicsGlobal::TickComponent` | 267 | 0.6 % |
| `FindFunctionByName` | `UObject::FindFunctionChecked` 0x029BD4CD | 1795 | 88 % |
| | self-recursion (UClass parent walk) 0x028E3592 | 27 | 1.3 % |
| | `IReplicatePhysicsGlobalInterface::Execute_CheckIsAttached` | 16 | 0.8 % |
| | `FTimerManager::Tick`, `FRepLayout::InitFromClass`, `UDBHNitroComponent::FindMountedVehicle`, delegate dispatch | ≤ 11 each | small |

Interpretation: no single Blueprint loop dominates. `FindComponentByClass` is spread over four
game C++ sites + the generic BP VM "Get Component By Class" node. The heaviest attributable
slice is `UpdateKeyProxies` (~41 % of a 0.87 ms function ≈ 0.35 ms/frame ≈ 1.2 %), and the
`GetAttachedActors` wrapper (~100 % of 0.58 ms ≈ 0.58 ms) and `GetImplementers` audio wrapper
(~100 % of 0.34 ms ≈ 0.3 ms). Total ceiling if all three wrappers were free: ~1.2 ms → ~+4 % fps.

- `native\DBHNative\` builds to `build\DBHNative.dll` (MSVC 14.51, /MD, ~60 KB, exports only
  `start_mod` / `uninstall_mod`). UE4SS's release ships no C++ headers and its Unreal header
  submodule (`UEPseudo`) is not public, so `src\ue4ss_abi.hpp` is a hand-written ABI stub for
  `RC::CppUserModBase` verified against UE4SS v4.0.0 source + its vtable (192 bytes, 16 slots:
  deleting dtor + 15 no-op virtuals). The plugin does its work on its own worker thread.
- **RVAs in the table below were WRONG** (they came from the `llvm-pdbutil` record-offset column,
  not the `addr = 0001:NNNN` field). Correct values = 0x1000 (`.text` VA) + that offset, verified
  with `llvm-symbolizer --relative-address`:
  `FindFunctionByName@UClass 0x028E3370`, `ImplementsInterface@UClass 0x028E6BE0`,
  `GetComponentsByInterface@AActor 0x04349130`, `ForEachAttachedActors@AActor 0x04347DD0`,
  `FindComponentByClass@AActor 0x04346020` (shared non-template helper, found in the publics),
  `GetQuadTreeAtLocation 0x01878A40`, `TickComponent@USLLandscapeComponent 0x0187FB00`,
  `ForEachComponent_Internal<UVehicleWheelBase> 0x01354700`, `UWorld::Tick 0x048573C0`,
  `FMemory::Malloc 0x027438E0`. Use `scripts\resolve-rvas.ps1` to regenerate (`logs\target_rvas.json`)
  and `scripts\gen-native-targets.ps1` to write `src\targets.hpp` (RVAs + 16-byte prologues).
- Implemented: prologue verification before hooking; MinHook hooks on the 6 reflection targets +
  `UWorld::Tick` (frame counter + world-change cache epoch); `observe_only=1` default = timing
  only (calls/orig/hits/cycles per 5 s to `native.log`); opt-in caches for
  `FindFunctionByName` (direct-mapped, epoch-based TTL 30 s), `ImplementsInterface` (same),
  `GetComponentsByInterface` (per-frame, pooled `TArray` copy built with `FMemory::Malloc`).
  Config `native.ini` re-read every 250 ms; worker waits for the `UnrealWindow` window (+5 s)
  before hooking, so nothing is patched while the engine is still initialising.
- Verify next (user must restart the game): `native.log` should show `hook ... ready` for the 7
  hooked targets, `verified (not hooked)` for TickComponent / ForEachComponent_Internal / Malloc,
  then 5 s stats lines. Then A/B `observe_only -> cache_functions -> cache_components` with
  `logs\ab_gt.ps1` (only when the user is host with a client, same as the plan).
- ABI notes confirmed from disassembly: MSVC x64 member functions, hidden struct-return pointer in
  RDX (so `GetComponentsByInterface` is `rcx=this, rdx=retbuf, r8=UInterface*)`), `TArray` = {
  data, num(int32), max(int32) }, `TFunctionRef` passed by pointer (`rdx`), `UWorld::Tick` =
  `rcx=this, edx=TickType, xmm2=DeltaSeconds`.
- **INCIDENT 2026-12-28 20:29:38–20:31:14 — never cache negative results.** `cache_functions=1`
  was turned on live in-world; ~90 s later the user reported "no objects spawn, no fuel
  dispenser". Cause: the first version cached `nullptr` from `FindFunctionByName` and `false`
  from `ImplementsInterface`; blueprint classes populate their function/interface tables while
  they load/construct, so an early "not found" stuck for up to the 30 s epoch and made Blueprint
  spawn logic silently skip. The save was NOT touched (last autosave 17:13, nothing written in
  the window). Fixed: both caches now store POSITIVE results only (`result != nullptr` / `true`),
  `cache_components` already only stored non-empty arrays. Hooks were disabled live within
  seconds of the report and `native.ini` now ships `enabled=0` after that; re-enable only for
  `observe_only` runs. Also: `scripts\native.ps1` takes `-Set "k=v,k=v"`, and
  `scripts\deploy-mod.ps1` leaves `main.dll.pending` + a warning when the game has the DLL open.
- Measured with the hooks in observe mode (menu, no client): `FindFunctionByName` ~70k/s,
  `ImplementsInterface` ~4k/s, `FindComponentByClass` ~450/s, `GetComponentsByInterface` ~4/s,
  `ForEachAttachedActors` ~12/s, `GetQuadTreeAtLocation` **5–9 M/s** (0.11 µs each = 0.5–1 s per
  5 s of wall time, menu included!), `UWorld::Tick` ~90/s (inclusive ~8 ms each).

## Honest gain estimate (what the numbers actually support)

The simple caches were never A/B'd end to end (the only run with `cache_functions=1` hit the
negative-cache bug and was disabled 90 s later), so "does it help" is still OPEN. What the
per-call timings do say:

- `FindFunctionByName`: 69k calls/s × 0.49 µs ≈ 34 ms/s = **~3% of the game thread** in the
  menu. Caching 94% of it saves ~3% of the game thread ≈ ~0.5 ms/frame at 15 ms/frame → +3% fps.
- `ImplementsInterface` / `FindComponentByClass` / `GetComponentsByInterface` /
  `ForEachAttachedActors` in the menu: 0.04–0.06% each → **negligible**. They only matter in
  a live world with a client (the sampler: reflection/component lookup 18.1% of in-exe samples).
- `GetQuadTreeAtLocation` at 5–9 M calls/s is the one genuinely big item — and note the
  measured 0.11 µs/call includes our `__rdtsc()` pair + atomic increments. At 8 M/s that wrapper
  alone is ~10–20% of a core, so **observe-mode on this function is not free**; any future
  attempt must count without timing (or sample 1 in N) and must memoise/throttle the recursion
  (per component + quantised query cell), which is riskier than the reflection caches.
- Sum of everything that is both cheap and safe to cache ≈ **+3–6% fps**, not the +10% hoped for.
  Reaching the larger part of the 18.1% needs `ForEachAttachedActors` /
  `ForEachComponent_Internal<UVehicleWheelBase>` replay (lambda ABI) or the Blueprint fix
  (Option 2), both high-risk.

If this is ever picked up again, the order to try is: (1) observe mode WITHOUT per-call rdtsc on
`GetQuadTreeAtLocation`, (2) `cache_functions` positive-only A/B in a host+client session using
`logs\ab_gt.ps1`, (3) only then `cache_components`, (4) quadtree memoisation last.

## TL;DR / decision

- Lua + CVar tuning is exhausted (see "What is already done" and "Bottleneck"). No Lua-toggleable
  system is the bottleneck: actor ticks, SLLandscape ticks, weather ticks, net tick rate, render
  CVars — none of them move the host frame time.
- **Do Option 1 first**: a C++ UE4SS plugin (MinHook) that memoizes / amortizes the hot
  *reflection* calls on the game thread. Expected: ≈24% of the game-thread in-exe samples →
  realistically +5–10% fps (≈ +2–5 fps at 45–68). NOT 200 fps.
- **Then Option 2**: fix the Blueprint(s) that call those reflection functions every frame,
  identified from caller chains: `UActorSoundParameterInterface::GetImplementers`
  (`GetComponentsByInterface`) and `UDBHFlightRigSubsystem::GetFlightParts`
  (`ForEachComponent<UVehicleWheelBase>`). Harder (UE 5.2 IoStore + cooked bytecode).

## Environment (verified)

| Item | Value |
|---|---|
| Repo | https://github.com/SenKetZu/dvh-perf-mod (public, branch `master`), workspace `F:\dvh-perf-mod` |
| Game | Drive Beyond Horizons, **UE 5.2 Shipping**, Steam AppID 2625420, launched `-dx11` |
| Game dir | `C:\Program Files (x86)\Steam\steamapps\common\Drive Beyond Horizons` |
| Binaries | `...\DriveBeyondHorizons\Binaries\Win64` |
| Exe | `DriveBeyondHorizons-Win64-Shipping.exe` (module base = `GetModuleHandle(NULL)`) |
| PDB | `DriveBeyondHorizons-Win64-Shipping.pdb` (168 MB, **public symbols available**) |
| UE4SS | v4.0.0 in `Binaries\Win64\` (`dwmapi.dll` + `ue4ss\`), debug window OFF, auto-reload ON |
| Lua mod | `ue4ss\Mods\DBHOptimizer\Scripts\*.lua` (deployed from `mods\DBHOptimizer\Scripts\`) |
| Logs / bridge | `%LOCALAPPDATA%\DriveBeyondHorizons\Saved\DBHOptimizer\` (override `DBHOPT_LOG_DIR`) |
| Compiler | MSVC 14.51 (VS 18 Community) `cl.exe` 19.51; `vcvars64.bat` at `C:\Program Files\Microsoft Visual Studio\18\Community\VC\Auxiliary\Build\vcvars64.bat`; Windows SDK 10.0.26100 |
| LLVM tools | `C:\blood-ci-tools\llvm-21.1.8\bin\` (`llvm-pdbutil.exe`, `llvm-symbolizer.exe`, `llvm-objdump.exe`) |
| Python | `f:\dvh-perf-mod\.venv\Scripts\python.exe` (has `lupa` for Lua compile checks) |

UE4SS v4.0.0 **release zip does NOT ship C++ headers/SDK** (`vendor\ue4ss\extracted` only has
`dwmapi.dll` + `ue4ss\{UE4SS.dll, UE4SS-settings.ini, Mods, UE4SS_SDK_Backends}`).
To build a C++ mod: download `zDEV-UE4SS_v4.0.0.zip` (39 MB release asset) or clone the UE4SS
v4.0.0 source; then confirm in its source how C++ mods are loaded in v4 (the C++ mod API:
`RC::Mod`, `start_mod()`, placed under `Mods\<Name>\dlls\main.dll` — **to verify** in the zDEV
package / `UE4SS/src/Mod` loader before writing code).

## Hard safety rules (learned the hard way — DO NOT VIOLATE)

1. **Never** call `pc.ConsoleCommand(...)` or `pc:CallFunction(...)` from UE4SS Lua. It crashed the
   client at `UE4SS.dll+0x2D3822` (`call qword ptr [rax+0x80]`, target `0xFFFFFFFFFFFFFFFF`).
   Use `engine.execConsole()` → `KismetSystemLibrary.ExecuteConsoleCommand(nil, cmd, pc)`.
2. **Never** toggle `p.Chaos.Simulation.Enable` or Chaos solver iteration/friction CVars at runtime.
   Even restored, the Chaos solver stays broken: loose objects lose friction/drag and host drops
   to 17 fps; only a full game restart fixes it. (`physics-light` preset + A/B test removed.)
3. **Never** lower `NetUpdateFrequency` / clear `bAlwaysRelevant` on worldgen actors. `PRRoad` /
   `PRRoadState` broke road visibility on clients. (`dbh.reptrim` removed.)
4. **Never** inject a foreign DLL with a D3D11 Present vtable hook: the previous ImGui overlay DLL
   crashed with `EXCEPTION_STACK_OVERFLOW` (recursive hook) and the project was deleted. The C++
   plugin must be loaded by UE4SS itself (Mods dir), not by external injection.
5. Do not edit `Engine.ini` / `GameUserSettings.ini` for persistence (game rewrites them on exit);
   persistence = mod auto-apply at session start.
6. Ask the user before closing/restarting the game (user requirement).
7. Test hooks on the host with a client connected using `dbh.perf` + the GT-ms metric below, and
   make every native feature toggleable via config file (off by default on first run).

## What is already done (Lua mod + tooling)

Mod scripts (`mods/DBHOptimizer/Scripts/`):
- `config.lua` — portable log dir (`%LOCALAPPDATA%\DriveBeyondHorizons\Saved\DBHOptimizer` or
  `DBHOPT_LOG_DIR`), `AUTO_APPLY_PRESETS = { popin-tuned, server-tuned, fps-144 }`, session params
  (`SESSION_GC_INTERVAL=45`, `SESSION_HOST_TICK_RATE=30`, `SESSION_HOST_MAX_NET_TICK=30`,
  `SESSION_SMOOTH_LOWER=10`, `SESSION_SMOOTH_UPPER_MIN=144`), cosmetic tick throttle list
  (BP_DoorLocker_C, BP_InflatablePoupee_C, BP_GTR_Rim_C, PaintBomb_C, BP_Door_Ben_C,
  LootV2_StickerMaster_C; interval 0.25 s; radius 60 m), file-bridge paths, FPS overlay off.
- `engine.lua` — world/PC helpers, `execConsole` (KismetSystemLibrary), CVar int/float/string
  getters, `probeNet`, `findFunction` (ForEachFunction).
- `perf.lua` — per-frame sampler (EngineTick) → `perf_YYYYMMDD_HHMMSS.txt` + `traces\*.csv`
  (avg fps, p50/p95/p99/max, hitch counts, per-second rows).
- `audit.lua` — world/actor/tick/component audit + UObject histogram.
- `presets.lua` — `popin-tuned` (streaming: FramesForFullUpdate 1, PoolSize 4000, MipBias 0,
  MaxNumTexturesToStreamPerFrame 40, NumStaticComponentsProcessedPerFrame 100,
  s.AsyncLoadingTimeLimit 4.0, s.LevelStreamingActorsUpdateTimeLimit 4.0,
  s.UnregisterComponentsTimeLimit 2.0), `server-tuned` (net.UseAdaptiveNetUpdateFrequency 1,
  net.DormancyEnable 1), `fps-144` (t.MaxFPS 144), render presets (`aa-off`, `post-off`,
  `shadow-min`, `grass-off`, `foliage-min`, `detail-0`, `res-50`, `render-min`, `shadows-*`,
  `view-*`, `resolution`), `pcg-fast`, `stream-smooth`, `baseline`. **No physics presets.**
- `session.lua` — session detection via `world.NetDriver` (SteamCoreSocketsNetDriver);
  role host/client via `PlayerController:HasAuthority()` (UWorld has no HasAuthority) with
  `world:GetNetMode()` (0 Standalone,1 DedicatedServer,2 ListenServer,3 Client) /
  `world.AuthorityGameMode` fallback; re-evaluates every 2 s; host: `NetServerMaxTickRate` and
  `MaxNetTickRate` → 30 (**not** `bClampListenServerTickRate`: caps host FPS to 30); both:
  `gc.TimeBetweenPurgingPendingKillObjects 45`, `SmoothedFrameRateRange` 30..120 → 10..144
  (removes slow-motion below 30 fps: writes `{LowerBound={Type=1,Value=10},UpperBound={Type=1,Value=144}}`
  on UEngine — verified writable); client: throttle distant cosmetic actors' `PrimaryActorTick.TickInterval`
  to 0.25 s.
- `main.lua` — `dbh.help|status|net|session [status|apply]|fps|probe|cvars|cvar <name>|deepstats|
  ticks off\|on|perf [secs] [label]|preset [name\|list]|apply [preset]|cmd <console>|audit|
  objects [topN]|eval <lua>`; file bridge (`console_cmd.txt` → `console_result.txt`, poll 400 ms);
  auto-apply once a PlayerController exists + re-enforces `t.MaxFPS 144` every second (engine
  resets it to `GameUserSettings.FrameRateLimit` 120); `session.start()`.
- `overlay.lua` — `dbh.fps` (KismetSystemLibrary.PrintString is a no-op in Shipping; off).

Scripts (`scripts/`): `common.ps1`, `fetch-ue4ss.ps1`, `install-ue4ss.ps1`, `deploy-mod.ps1`,
`uninstall-ue4ss.ps1`, `status.ps1`, `bridge.ps1`, `ab-test.ps1` (interleaved-baseline A/B:
B1 → test → B2, groups `render`, `pcg`), `sample-thread.py` (external read-only sampling profiler
with stack chains; `--pid --tid --seconds --rate --out`).

Docs: `README.md`, `AGENTS.md`, `docs/FINDINGS.md`.

Local-only scratch files (git-ignored, fine to reuse): `logs\ab_gt.ps1` (perf + game-thread ms
per frame harness: `-LogsDir <dir> -TargetPid <pid> -GtTid <tid> -Seconds 6 -Steps "B1-base;ticks-off;T-ticks-off;B2-base"`),
`logs\target_rvas.txt` (partial RVA extraction), `logs\sample_profile*.json`.

## Bottleneck (measured 2026-12-28, host with 1 client)

- Host fps swings **45–68** with location/activity (85–93 right after restart, 20.6–40.7 as client).
- Threads: **game thread 75–83%** (TID = `GetGameThreadId()`, e.g. 2636), **render thread 70–78%**
  (e.g. 24128), **GPU 46–53%**. Not GPU-bound.
- Game thread busy **13–18 ms/frame**; 20.8% of samples in `NtWaitForSingleObject` (frame sync),
  ~41% in other modules / long tail.
- Game thread in-exe breakdown (10 000 samples; 3 382 in exe):
  - Blueprint VM 14.5%: `execLocalVariable` 4.3, `ProcessLocalScriptFunction` 3.3,
    `ProcessScriptFunction` 2.9, `execInstanceVariable` 2.7, `execCallMathFunction` 1.2,
    `execLocalVirtualFunction` 1.2, `ProcessContextOpcode` 1.2, `execDynamicCast` 0.9,
    `UFunction::Invoke` 1.0, `execLet`/`execLetBool` 1.4, `CallFunction` 0.8.
  - Reflection / component lookup 18.1%: `AActor::ForEachAttachedActors` 4.5,
    `AActor::FindComponentByClass` 3.3, `AActor::GetComponentsByInterface` 2.5,
    `AActor::ForEachComponent_Internal<UVehicleWheelBase>` 2.5, `UClass::FindFunctionByName` 2.0,
    `UClass::ImplementsInterface` 1.8, `StaticFindObjectFastInternalThreadSafe` 1.2,
    `TSet<UObjectBase*>` 1.1, `FWeakObjectPtr::IsValid` 0.8.
  - Landscape (SantorLand plugin) 5.4%: `USLLandscapeComponent::GetQuadTreeAtLocation` 4.2
    (recursive), `DrawPMC` (inside `TickComponent`), `DrawQuadTree` (uses `TMap<FString>` format).
  - Chaos 4.x%: `TAABBTree` 1.9+0.7, `FPerShapeData::UpdateShapeBounds` 1.5,
    `FPhysicsSolverBase::AdvanceAndDispatch_External`, `FDirtyRigidParticleData`.
  - Tick machinery: `QueueTickFunction` 2.7, `TGraphTask<FTickFunctionTask>::ExecuteTask` 2.6,
    sequencer, `FGraphEvent::DispatchSubsequents`, `FStallingTaskQueue::Pop`.
  - Transforms 3.4%: `UpdateChildTransforms` 2.1, `UpdateComponentToWorld*`.
  - Allocator 6.2%: `FMallocBinned2` Realloc 2.9 / Free 1.5 / Malloc 0.9.
  - Caller chains: `UActorSoundParameterInterface::GetImplementers → AActor::GetComponentsByInterface`
    (84 samples), `UDBHFlightRigSubsystem::GetFlightParts → ForEachComponent_Internal<UVehicleWheelBase>`
    (29), recursive `GetQuadTreeAtLocation`.
- Render thread: 31.5% wait, 11.7% `nvwgf2umx.dll` (D3D11 UMD), 3.0% `d3d11.dll`, 13.7% exe
  (RHI `SetResourcesFromTables`/`SetShaderUniformBuffer`/`SetStreamSource`/`LockBuffer`,
  `FHierarchicalStaticMeshSceneProxy::GetDynamicMeshElements`, `FInstanceSceneShaderData::Build`,
  `FConvexVolume::IntersectBox`, `FRDGBuilder::Execute`).
- A/B (interleaved, game-thread busy ms/frame): base 13.2 / 13.0; **all 487 actor ticks off**
  16.2 (worse); **SLLandscapeComponent ticks off** 16.6 vs base 18.0 / 16.6 (same);
  **Ultra Dynamic Weather+Sky ticks off** 17.4 vs 18.0 / 17.1 (same); **net tick rate 1**:
  40.7 vs 39.8 fps (same). Render CVars all within ±1 ms. Physics sim off gave +5.4 fps once, but
  cannot be toggled cleanly at runtime (rule 2).
- Conclusion: cost is spread; only native memoisation (Option 1) or Blueprint fixes (Option 2)
  can move it.

## Target RVAs from the PDB (module-relative; add exe base at runtime)

Regenerate with `llvm-pdbutil dump -publics <pdb>` and parse lines
`^\s*(\d+)\s*\|\s*S_PUB32.*?`(.+?)`` (the number is the RVA). Verified values:

```
FindFunctionByName  (UClass)                        0x03424184  ?FindFunctionByName@UClass@@QEBAPEAVUFunction@@VFName@@W4Type@EIncludeSuperFlag@@@Z
GetComponentsByInterface (AActor)                   0x03F94800  ?GetComponentsByInterface@AActor@@QEBA?AV?$TArray@PEAVUActorComponent@@V?$TSizedDefaultAllocator@$0CA@@@@@V?$TSubclassOf@VUInterface@@@@@Z
ImplementsInterface (UClass)                        0x046B7D60  ?ImplementsInterface@UClass@@QEBA_NPEBV1@@Z
ForEachAttachedActors (AActor)                      0x03C94498  ?ForEachAttachedActors@AActor@@QEBAXV?$TFunctionRef@$$A6A_NPEAVAActor@@@Z@@@Z
GetQuadTreeAtLocation (USLLandscapeComponent)       0x01B44F14  ?GetQuadTreeAtLocation@USLLandscapeComponent@@QEAAPEAUFSLQuadTree@@AEAU2@U?$TVector@N@Math@UE@@@Z
TickComponent (USLLandscapeComponent)               0x0581A000  ?TickComponent@USLLandscapeComponent@@UEAAXMW4ELevelTick@@PEAUFActorComponentTickFunction@@@Z
FindComponentByClass<UVehicleWheelBase>? (see below)
ForEachComponent_Internal<UVehicleWheelBase> lambda_99b0...  0x02B76E04   (the one in GetFlightParts chain)
ForEachComponent_Internal<UVehicleWheelBase> lambda_9eb6...  0x02D615B4
FindComponentByClass<USplineComponent>              0x02366CF4
FindComponentByClass<UDBHFlightPartComponent>       0x02C2FF84
FindComponentByClass<UMovementComponent>            0x030A2050
FindComponentByClass<UMassAgentComponent>           0x023BC710
FindComponentByClass<UPathFollowingComponent>       0x00E3CEF8
FindComponentByClass (ACharacter override)          0x0136E614
```

Also extract the non-template helper `AActor::FindComponentByClass(TSubclassOf<UActorComponent>) const`
(not extracted yet — search the publics dump). Note template instantiations have per-lambda hash
names; you may hook the specific hot ones or find the shared non-template helper.

## Plan

### Phase A — C++ UE4SS plugin scaffold
1. Download `zDEV-UE4SS_v4.0.0.zip` (release asset of UE4SS v4.0.0) into `vendor\ue4ss\` and
   inspect: does it ship headers (`UE4SS/include`) and an import lib / `UE4SS.lib`? If yes, build
   against them. If not, clone UE4SS v4.0.0 source and build the scaffold headers (or link by
   exporting calls via `UE4SS.dll` exports / use UE4SS's own C++ mod template).
2. Confirm from UE4SS source/docs how a C++ mod DLL is discovered and started in v4.0.0
   (`Mods\<ModName>\dlls\main.dll`, `RC::Mod` subclass with `start_mod()`, enabled via
   `Mods\<ModName>\enabled.txt` + `mods.txt`). Do NOT use external injection (rule 4).
3. Get MinHook (https://github.com/TsudaKageyu/minhook, BSD-2) and compile it into the DLL
   (`src/hde/hde64.c`, `src/trampoline.c`, `src/buffer.c`, `src/hook.c`).
4. Create `native\DBHNative\` in the repo with `build.ps1` (calls `vcvars64.bat`, `cl /nologo /O2
   /MT /std:c++17 /EHsc /LD ...`), sources, and deployment in `scripts\deploy-mod.ps1` (copy DLL to
   `ue4ss\Mods\DBHNative\dlls\main.dll`; add `DBHNative : 1` to `config\mods.txt`).
5. Config in `%LOCALAPPDATA%\DriveBeyondHorizons\Saved\DBHOptimizer\native.ini` (keys: `enabled`,
   `observe_only`, `cache_functions`, `log`) and log to `native.log` in the same folder.
6. On DLL load: `GetModuleHandleW(nullptr)` = exe base; verify the 16 prologue bytes at each target
   RVA against the expected values (log them) so a game update is detected safely (if mismatch:
   log + skip hook, never crash).

### Phase B — observation only (no behaviour change)
Hook the targets with `MH_CreateHook` and call the original from the detour, wrapping the call
with `QueryPerformanceCounter` to accumulate calls + total µs per target. Log a summary every 5 s
to `native.log`. This validates the hook ABI (especially templates / TArray returns) and gives
real time-per-function numbers to compare against the sampler percentages. Run 60 s, check no
crash, then `MH_DisableHook` via a config/toggle.

### Phase C — memoisation (the actual win, opt-in)
Implement in increasing order of safety/risk:
1. `UClass::FindFunctionByName(FName, EIncludeSuperFlag)` → global cache keyed by
   `(UClass*, FName comparison index, include-super flag)` → `UFunction*`. Classes/functions are
   static after load; clear cache on level change (e.g. compare `UWorld` pointer every second).
2. `UClass::ImplementsInterface(UClass*)` → global cache keyed by `(UClass*, UClass*)` → bool.
3. `AActor::GetComponentsByInterface(TSubclassOf<UInterface>)` → per-frame cache keyed by
   `(AActor*, UInterface class)`. Return by value `TArray<UActorComponent*>` — ABI: check calling
   convention (return object pointer hidden arg on x64 MSVC). Invalidate all entries at frame end
   (track a frame id incremented from a hook on a per-frame function or from
   `GFrameCounter`/`FPlatformTime`; simplest: read the game's frame counter via UE4SS API
   `RC::Unreal::UObjectGlobals::...` or a `GetWorld()->TickCount` if available).
4. `AActor::ForEachAttachedActors(TFunctionRef<bool(AActor*)>)` → deferred results: run the
   original once and cache the vector of attached actors per `(AActor*)` for one frame, or only
   cache when the actor has no children? (attachments change rarely but can change; per-frame
   cache safest). Note TFunctionRef ABI — must pass the ref through to the original.
5. `USLLandscapeComponent::GetQuadTreeAtLocation(FSLQuadTree&, FVector const&)` (recursive) —
   memoise per `(component, quantised location cell)` per frame, or throttle
   `USLLandscapeComponent::TickComponent` to every Nth frame (check visual impact first).
6. `FindComponentByClass` instantiations — only if the shared non-template helper can't be hooked;
   careful: components can be added/removed at runtime, so per-frame invalidation is mandatory.

Every cache must have a size cap and be cleared on world change; log hit-rate and time saved per
5 s. All features behind `native.ini` toggles; default OFF until validated.

### Phase D — validation (host, 1 client)
- Build + deploy DLL (`scripts\deploy-mod.ps1`), restart game (ask user).
- Verify `native.log` shows hooks installed and no prologue mismatch.
- Measure with `scripts\sample-thread.py` (game thread TID from
  `dbh.eval return GetGameThreadId():ToString()`) and `dbh.perf`, plus `logs\ab_gt.ps1` with
  `native.ini` toggles (observe → cache functions → cache components) as interleaved A/B.
- Success criterion: game thread busy ms/frame drops (baseline 13–18 ms), no crash for 10+ min,
  client unaffected.

### Phase E — Option 2 (only if needed)
Blueprint fixes for `UActorSoundParameterInterface::GetImplementers` and
`UDBHFlightRigSubsystem::GetFlightParts` (call `GetComponentsByInterface` /
`ForEachComponent<UVehicleWheelBase>` every Tick). UE 5.2 uses IoStore (`.utoc/.ucas`), not plain
`.pak`: needs FModel/ZenTools to inspect, UAssetAPI (experimental for Blueprints) to edit cooked
bytecode, UE 5.2 editor matching the game to cook, then repack with correct chunk IDs. High risk
in multiplayer (both sides must run it). Treat as a later research phase.

## Useful commands (copy/paste)

```powershell
# bridge command (game running; no debug window needed)
powershell -File scripts\bridge.ps1 -Cmd "dbh.status"
powershell -File scripts\bridge.ps1 -Cmd "dbh.perf 10 label"       # -> perf_*.txt in logs dir
powershell -File scripts\bridge.ps1 -Cmd "dbh.eval return GetGameThreadId():ToString()"
$dl = Join-Path $env:LOCALAPPDATA 'DriveBeyondHorizons\Saved\DBHOptimizer'

# external sampler (read-only) + symbols
& f:\dvh-perf-mod\.venv\Scripts\python.exe scripts\sample-thread.py --pid <pid> --tid <tid> --seconds 10 --rate 1000 --out logs\sample_profile.json
#   then symbolize chains with C:\blood-ci-tools\llvm-21.1.8\bin\llvm-symbolizer.exe --obj=<exe> --relative-address --output-style=JSON

# A/B harness (interleaved baseline)
powershell -File scripts\ab-test.ps1 -Seconds 8 -Group render

# GT-ms harness (local scratch file in logs\ab_gt.ps1)
powershell -File logs\ab_gt.ps1 -LogsDir $dl -TargetPid <pid> -GtTid <tid> -Seconds 6 -Steps "B1-base;ticks-off;T-ticks-off;B2-base"

# Lua syntax check (lupa)
& f:\dvh-perf-mod\.venv\Scripts\python.exe -c "import glob; from lupa import LuaRuntime; l=LuaRuntime(); [l.compile(open(p,encoding='utf-8').read(),name=p) for p in glob.glob(r'f:\dvh-perf-mod\mods\DBHOptimizer\Scripts\*.lua')]; print('ok')"
```

## Pitfalls / gotchas (from this session)

- PowerShell: variables are case-insensitive (`$Tests` == `$tests`), `$pid` is read-only (use
  `$TargetPid`), `Measure` is an alias for `Measure-Object` (rename functions), avoid long
  here-strings on the command line (write `.ps1` with `create_file`); empty pipe into `Out-String`
  fails; `Join-String` does not exist in PS 5.1.
- `FindFirstOf("NetDriver")` does not find `SteamCoreSocketsNetDriver`; use `world.NetDriver`.
- UE4SS Lua: `UWorld:HasAuthority()` does not exist; use `PlayerController:HasAuthority()` or
  `world:GetNetMode()`. `AActor:GetActorLocation()` is not callable; use `K2_GetActorLocation()` or
  `RootComponent:K2_GetComponentLocation()`. `FindAllOf("Actor")` returns all actors.
- `KismetSystemLibrary.PrintString` is compiled out in Shipping (silent no-op).
- Unreal Insights is not usable in this build (no `Trace.Start` exec commands).
- `Engine.ini` `[SystemSettings]` edits are overwritten by the game on exit; the mod re-applies
  CVars at runtime (`AUTO_APPLY_PRESETS`) and re-enforces `t.MaxFPS 144` every second.
- Game must be relaunched after UE4SS install (dwmapi proxy loads at launch).
- `dwmapi.dll` may be quarantined by Defender; installer creates the logs folder.
- Python module `minidump` is installed in `.venv`; the crash minidump analyzer script was removed
  (recreate if needed: parse `%LOCALAPPDATA%\DriveBeyondHorizons\Saved\Crashes\*\UEMinidump.dmp`,
  Win64 CONTEXT offsets Rip 0xF8/Rsp 0x98, exception record `e.ExceptionRecord`).
- Process PIDs change on restart; re-read `Get-Process -Name DriveBeyondHorizons-Win64-Shipping`.
