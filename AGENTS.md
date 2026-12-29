# AGENTS.md — instructions for an AI agent installing this on a user's PC

You are helping a player install and use **DBHOptimizer** for *Drive Beyond Horizons* (UE 5.2,
Steam AppID 2625420) on Windows. You do NOT need to write code. Follow these steps in order.

## 1. Install (one command, no compiler needed)
From the repo root in PowerShell:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\install-ue4ss.ps1
```

What it does: downloads RE-UE4SS v4.0.0 (`vendor\ue4ss\`), copies `dwmapi.dll` and the `ue4ss\`
folder into `<game>\DriveBeyondHorizons\Binaries\Win64\`, applies the tuned `UE4SS-settings.ini`
(debug window OFF), deploys `mods\DBHOptimizer`, and creates the logs folder
`%LOCALAPPDATA%\DriveBeyondHorizons\Saved\DBHOptimizer\`.

Notes:
- If the game is not auto-detected from Steam libraries, set `DBH_GAME_DIR` to the game folder
  (the folder that contains `DriveBeyondHorizons.exe`) and re-run.
- If the game was running during install, ask the user to restart it once (UE4SS loads on launch).
- Antivirus (Defender) may quarantine `dwmapi.dll` (it is a DLL proxy used by UE4SS). If the
  folder is missing after install, add an exclusion for `<game>\DriveBeyondHorizons\Binaries\Win64`
  and re-run the installer. Do this only with the user's permission.
- To update the mod later without touching UE4SS: `powershell -File scripts\deploy-mod.ps1`.

## 2. Verify the install (game must be running and past the main menu for 30+ s)
The mod does not need the UE4SS window. Check the boot log:
```powershell
Get-Content "$env:LOCALAPPDATA\DriveBeyondHorizons\Saved\DBHOptimizer\last_boot.txt"
```
Expected lines: `DBHOptimizer 0.1.0`, `UE4SS 4.0.0`, `Unreal version 5.2`, `EngineTickAvailable true`.
If the file is missing, check `ue4ss\UE4SS.log` in `<game>\DriveBeyondHorizons\Binaries\Win64\`
for load errors and confirm `ue4ss\Mods\mods.txt` contains `DBHOptimizer : 1`.

## 3. Drive the mod via the file bridge (no debug window needed)
While the game is running:
```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\bridge.ps1 -Cmd "dbh.status"
```
This writes the command to `console_cmd.txt` in the logs folder and prints the output the mod
appends to `console_result.txt`.

Useful commands:
- `dbh.status` — world, net role (host/client), perf state, session tuning state.
- `dbh.session` — client/server tuning status; `dbh.session apply` forces re-apply.
- `dbh.cvars` — read back the key CVars (streaming, net, t.MaxFPS).
- `dbh.perf 30 label` — sample frame times for 30 s (writes CSV + txt report in the logs folder
  and in `traces\`); `dbh.perf stop` ends early.
- `dbh.audit` — actor/tick/component report.
- `dbh.apply` — re-apply the tuned presets; `dbh.preset baseline` restores game defaults.

## 4. What is applied automatically
On launch, once a PlayerController exists, the mod applies `popin-tuned`, `server-tuned` and
`fps-144` (streaming reactivity/pool, adaptive net update + dormancy, `t.MaxFPS 144`). The
fps cap is re-enforced every second because the engine resets `t.MaxFPS` to
`GameUserSettings.FrameRateLimit` (120). Once a networked session is detected (role host/client
is re-checked on every poll) it applies GC interval 45, lowers the engine frame-rate smoothing
lower bound 30→10 fps (removes slow-motion below 30 fps) and, if the user is the host, lowers
`NetServerMaxTickRate`/`MaxNetTickRate` to 30 on the live NetDriver (replication cost per client
is linear in net tick rate). A client can optionally lower purely cosmetic distant actors to
4 Hz (`dbh.session throttle on`; off by default, and it restores the original tick rate when
the actor is near again).
Everything is logged to `DBHOptimizer.log` in the logs folder.

## 5. Native plugin: DBHNative (optional, C++ UE4SS mod) — DISABLED BY DEFAULT
`native\DBHNative` is a small C++ mod (MinHook) that UE4SS loads from `ue4ss\Mods\DBHNative\dlls\main.dll`.
It is **not installed by default**: `scripts\deploy-mod.ps1` removes `Mods\DBHNative` unless you pass
`-IncludeNative`, and `config\mods.txt` ships `DBHNative : 0`. On 2026-12-28 it was parked after an
incident (see `docs\NATIVE-PLUGIN-PLAN.md`, "INCIDENT"); the v0.2 rewrite (positive-only, validated,
per-frame caches) is what the repo now contains. Do not re-enable it without the user asking.
If you do:

- Config: `%LOCALAPPDATA%\DriveBeyondHorizons\Saved\DBHOptimizer\native.ini` (defaults to
  `observe_only=1`: hooks only count calls, no caching; `enabled=0` installs no hooks).
- Log: `%LOCALAPPDATA%\DriveBeyondHorizons\Saved\DBHOptimizer\native.log`.
- Inspect / toggle without a restart: `powershell -File scripts\native.ps1`;
  e.g. `powershell -File scripts\native.ps1 -Set "observe_only=0,cache_functions=1"`.
  **Leave `observe_only=1`.** The `cache_*` toggles are experimental: on 2026-12-28 enabling
  `cache_functions` in a live world made objects stop spawning (fuel dispenser missing) because
  the first build cached "not found" / "does not implement" results; v0.2 caches positive
  results only and validates them, but every cache test must still be checked in-game.
- A/B harness (game running, native.ini active): `powershell -File scripts\native-ab.ps1`
  (observe → +cache_functions → +cache_components → +cache_attached, back to observe).
- Expected log lines after a launch: `DBHNative 0.1.0 loaded`, `game window found`, `hook ... ready`
  and every 5 s a `  <function> calls=.. orig=.. hits=.. total=.. ms` line.
- If the game updates, the prologue check fails and logs `SKIP <fn> @+0x... prologue mismatch`
  (no hook is created, the game keeps running untouched).
- Rebuild (dev only): `powershell -File native\DBHNative\build.ps1`, then
  `powershell -File scripts\deploy-mod.ps1 -IncludeNative` (and set `DBHNative : 1` in
  `config\mods.txt`); restart the game (C++ mods load at launch).

## 6. Rules / safety
- Never call `pc.ConsoleCommand(...)` or `pc:CallFunction(...)` from UE4SS Lua on this game — it
  crashes the client. Use `engine.execConsole()` (already the only path the mod uses).
- Do not modify `Engine.ini` / `GameUserSettings.ini` directly: the game rewrites them on exit.
  Use `dbh.preset` / `dbh.cmd` (runtime CVars) or edit `mods\DBHOptimizer\Scripts\presets.lua`.
- Do not enable the native cache toggles (`observe_only=0` + `cache_*`) before the observe-only run
  has been checked: they change what the engine sees.
- Uninstall: `powershell -File scripts\uninstall-ue4ss.ps1` (removes `dwmapi.dll` + `ue4ss\`
  from the game folder).
