# dvh-perf-mod — DBHOptimizer for Drive Beyond Horizons

Performance mod/diagnostic toolkit for **Drive Beyond Horizons** (UE 5.2, AppID 2625420),
built on **RE-UE4SS v4.0.0**.

## Layout
- `mods/DBHOptimizer/` — UE4SS Lua mod (source; deployed to `<game>/DriveBeyondHorizons/Binaries/Win64/ue4ss/Mods/DBHOptimizer/`).
  - `config.lua` — paths, thresholds, command-bridge, auto-apply preset list.
  - `engine.lua` — world/PC helpers, CVar get/set (safe `KismetSystemLibrary` path), net-role probe.
  - `perf.lua` — per-frame frame-time sampler (EngineTick), CSV + summary with p50/p95/p99/hitches.
  - `audit.lua` — world/actor/tick/component audit + UObject histogram.
  - `presets.lua` — CVar presets (pop-in, server, fps-144, shadow/view experiments, baseline).
  - `main.lua` — `dbh.*` console commands, file command bridge, auto-apply on load.
- `config/` — UE4SS-settings.ini (console + auto-reload enabled), mods.txt.
- `scripts/` — install/deploy/uninstall, bridge helper, screenshot/window helpers, Lua syntax check, minidump analyzer.
- `logs/` — runtime output (perf CSV/txt, audit, cvar dumps, config backups).
- `docs/FINDINGS.md` — measured findings + what was applied.

## Install / update
```powershell
powershell -File scripts\install-ue4ss.ps1     # UE4SS + config + mod -> game folder
powershell -File scripts\deploy-mod.ps1         # only re-deploy the Lua mod (auto-reloads live)
```

## Console commands (in-game `~` console, or file bridge)
- `logs\console_cmd.txt` — write one command line, it is consumed and the output appended to
  `logs\console_result.txt` (also runnable via `scripts\bridge.ps1 -Cmd "dbh.status"`).
- `dbh.help`, `dbh.status`, `dbh.net`, `dbh.probe`, `dbh.cvars`
- `dbh.apply [preset]`, `dbh.preset [name|list]`
- `dbh.cmd <console command>`
- `dbh.perf [secs] [label]` / `dbh.perf stop` / `dbh.perf status`
- `dbh.audit`, `dbh.objects [topN]`, `dbh.eval <lua>`

## Safety notes
- **Never** call `pc.ConsoleCommand(...)` or `pc:CallFunction(...)` from UE4SS Lua on this game:
  it crashed the client in `UE4SS.dll+0x2D3822` (non-UFunction accessed via the UFunction path).
  Use `engine.execConsole()` (`KismetSystemLibrary.ExecuteConsoleCommand(nil, cmd, pc)`).
- Do not throttle ticks / physics on replicated actors from a client (desync risk); cosmetic-only.
