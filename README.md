# DBHOptimizer — performance mod & toolkit for Drive Beyond Horizons

UE 5.2 (AppID 2625420), Windows x64, built on **RE-UE4SS v4.0.0** (Lua mod, no C++ build needed).

What it does on launch (automatic, once you're in the game):
- **Streaming / pop-in:** makes the very conservative streaming settings responsive
  (`r.Streaming.FramesForFullUpdate 60→1`, `PoolSize 800→4000 MB`, `MipBias 1→0`,
  faster async / level-streaming budgets).
- **FPS cap:** raises the 120 fps cap to 144 (`t.MaxFPS 144`).
- **Client/server session tuning** (when a NetDriver / networked session is detected; role
  host/client re-detected if it changes):
  host replication rate `NetServerMaxTickRate`/`MaxNetTickRate` 60→30,
  `net.UseAdaptiveNetUpdateFrequency=1`, `net.DormancyEnable=1`,
  less aggressive GC (`gc.TimeBetweenPurgingPendingKillObjects 15→45`),
  engine frame-rate smoothing lower bound 30→10 fps (removes the slow-motion below 30 fps
  that made clients "move at the host's speed").
  `t.MaxFPS` is re-enforced to 144 because the engine resets it to `GameUserSettings.FrameRateLimit` (120).
- **Optional** (`dbh.session throttle on`, off by default): client-side lowering of the tick
  rate of distant purely-cosmetic actors to 4 Hz. Off by default since 2026-12-29: the old
  version never restored the original `TickInterval`, so an actor throttled while far away
  stayed at 4 Hz (this included the spray can `PaintBomb_C` and made spray painting almost
  imperceptible). It now restores the original value when the actor is back within the radius.
- **Diagnostics:** `dbh.status`, `dbh.cvars`, `dbh.perf` (frame-time sampler with p50/p95/p99
  and hitch counts → CSV + txt), `dbh.audit` (actors/ticks/components), `dbh.objects`.

The UE4SS debug window/console is **not** needed for the mod to work (it is off by default).
Console commands can be driven without the game window via the file bridge (see below).

## Requirements
- Windows 10/11, PowerShell 5.1+.
- Drive Beyond Horizons installed via Steam (auto-detected from Steam libraries; or set
  `DBH_GAME_DIR` to the game folder, e.g. `D:\SteamLibrary\steamapps\common\Drive Beyond Horizons`).
- Internet access on first install (downloads RE-UE4SS v4.0.0 from GitHub).

## Install (one command)
```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\install-ue4ss.ps1
```
This downloads RE-UE4SS v4.0.0 into `vendor\ue4ss\`, copies `dwmapi.dll` + the `ue4ss\` folder
into `<game>\DriveBeyondHorizons\Binaries\Win64\`, installs the tuned UE4SS settings and the
`DBHOptimizer` mod, and creates the reports folder:
`%LOCALAPPDATA%\DriveBeyondHorizons\Saved\DBHOptimizer\`.

Then launch the game normally. If the game was running during install, restart it once.

Other scripts:
- `scripts\deploy-mod.ps1` — only re-deploy the Lua mod (hot-reloads live via UE4SS).
- `scripts\status.ps1` — install state + log tails.
- `scripts\uninstall-ue4ss.ps1` — removes UE4SS from the game folder.

## Driving the mod without the UE4SS window (file bridge)
With the game running, write **one line** to:
```
%LOCALAPPDATA%\DriveBeyondHorizons\Saved\DBHOptimizer\console_cmd.txt
```
The mod executes it (any `dbh.*` command or any engine console command) and appends the output
to `console_result.txt` in the same folder. From PowerShell:
```powershell
powershell -File scripts\bridge.ps1 -Cmd "dbh.status"
powershell -File scripts\bridge.ps1 -Cmd "dbh.perf 30 baseline"
powershell -File scripts\bridge.ps1 -Cmd "dbh.audit"
```
Set `DBHOPT_LOG_DIR` if you want logs elsewhere (both the mod and the scripts honor it).

## Commands
- `dbh.help`, `dbh.status`, `dbh.net`, `dbh.session [status|apply|throttle on|off|restore]`
- `dbh.cvars`, `dbh.probe`
- `dbh.apply [preset]`, `dbh.preset [name|list]`
- `dbh.cmd <console command>`
- `dbh.perf [secs] [label]` / `dbh.perf stop` / `dbh.perf status`
- `dbh.audit`, `dbh.objects [topN]`, `dbh.eval <lua>`

Presets: `popin-tuned`, `server-tuned`, `fps-144`, `shadows-med|low|off|csm`, `view-far`,
`view-near`, `resolution`, `stream-smooth`, `baseline` (restores the game's measured defaults).

## Layout
- `mods/DBHOptimizer/` — UE4SS Lua mod source (deployed to `ue4ss\Mods\DBHOptimizer\`).
- `native/DBHNative/` — C++ UE4SS mod (MinHook reflection hook/memoisation plugin).
- `config/` — `UE4SS-settings.ini` (debug window off, auto-reload on), `mods.txt`.
- `scripts/` — install / deploy / uninstall / status / bridge / UE4SS downloader / RVA resolver
  (`resolve-rvas.ps1`, `gen-native-targets.ps1`), native toggles (`native.ps1`).
- `docs/FINDINGS.md` — measurements, crash analysis and what was applied.
- `docs/NATIVE-PLUGIN-PLAN.md` — Phase 2 handoff: native C++ plugin plan (MinHook, target RVAs,
  safety rules, measured game-thread profile).
- `AGENTS.md` — step-by-step install/usage guide for an AI assistant.

## Native plugin (optional Phase 2: DBHNative)
`native/DBHNative` is a C++ UE4SS mod (MinHook) that hooks the hot Unreal reflection calls the
sampler identified (`UClass::FindFunctionByName` / `ImplementsInterface`,
`AActor::GetComponentsByInterface` / `ForEachAttachedActors` / `FindComponentByClass`,
`USLLandscapeComponent::GetQuadTreeAtLocation`). It is deployed as
`ue4ss\Mods\DBHNative\dlls\main.dll` (built DLL, no compiler needed on the player's PC).

- `native.ini` in the logs folder controls it: `enabled`, `observe_only` (default 1 =
  hooks only count calls, no caching), `cache_functions`, `cache_components`, `cache_attached`
  (opt-in memoisation, default off and experimental), `log`, `stats_interval_seconds`,
  `cache_ttl_seconds`. The file is re-read every `stats_interval_seconds`, so toggles apply
  without restarting the game. `enabled=0` installs no hooks at all.
- The caches only ever memoise **positive** results (a function that exists, components that
  exist, a recorded actor list) and every hit is validated before it is returned: the cached
  `UFunction`'s name must match the request, and a cached component's outer must still be the
  actor. Actor-scoped caches live for **one frame** only (frame id bumped from `UWorld::Tick`).
  Caching "not found" is unsafe — blueprint classes fill their function/interface tables while
  they load, and a cached miss silently breaks Blueprint code (observed live 2026-12-28: in-game
  objects stopped spawning).
- `native.log` in the logs folder: one line per hook plus a 5 s stats line per function
  (`calls= orig= hits= total= ms avg= us`).
- Before hooking, every target's 16-byte prologue is compared with the captured bytes
  (`native/DBHNative/src/targets.hpp`, generated by `scripts/gen-native-targets.ps1` from the
  RVAs in `logs/target_rvas.json`, resolved by `scripts/resolve-rvas.ps1` from the game PDB).
  On mismatch (game update) the hook is skipped and logged - never crashes.
- Tools: `powershell -File scripts\native.ps1 [-Set key=value] [-Reset]` to inspect/toggle,
  `powershell -File native\DBHNative\build.ps1` to rebuild (MSVC + `vcvars64.bat`).

## Safety notes
- **Never** call `pc.ConsoleCommand(...)` or `pc:CallFunction(...)` from UE4SS Lua on this game:
  it crashes the client (`UE4SS.dll+0x2D3822`). Use `engine.execConsole()`
  (`KismetSystemLibrary.ExecuteConsoleCommand(nil, cmd, pc)`).
- The cosmetic tick throttle is opt-in (`dbh.session throttle on`), never touches
  `PaintBomb_C` (the spray can item) and restores the original `TickInterval` when an actor
  comes back near the player; host-side net tuning is only applied by a listen-server host.
- `dbh.fps` (on-screen overlay) is a no-op in UE5 Shipping builds (`PrintString` is compiled
  out); use `dbh.perf` for measurements.
