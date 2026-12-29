// DBHNative - DBHOptimizer's native plugin, loaded by UE4SS as a C++ mod
// (Mods\DBHNative\dlls\main.dll). See docs/NATIVE-PLUGIN-PLAN.md.
//
// exports required by UE4SS: start_mod() / uninstall_mod(CppUserModBase*).
// Everything else runs from a worker thread we own, so the UE4SS game-thread
// callbacks stay free of heavy work.

#include <Windows.h>

#include <atomic>
#include <cstdio>
#include <string>

#include "config.hpp"
#include "hooks.hpp"
#include "logging.hpp"
#include "ue4ss_abi.hpp"

namespace
{
    constexpr const char* kVersion = "0.1.0";

    // The object handed back to UE4SS must keep the CppUserModBase layout, so this
    // class adds no data members (static storage: it outlives any UE4SS reload).
    class DbhNativeMod final : public CppUserModBaseAbi
    {
    public:
        DbhNativeMod()
        {
            ModName = L"DBHNative";
            ModVersion = L"0.1.0";
            ModDescription = L"DBHOptimizer native plugin (MinHook memoisation of hot UE reflection calls)";
            ModAuthors = L"DBHOptimizer";
        }
    };

    DbhNativeMod g_mod;

    std::wstring g_logs_dir;
    HANDLE g_worker = nullptr;
    std::atomic<bool> g_stop{false};

    BOOL CALLBACK FindOwnWindowProc(HWND hwnd, LPARAM lparam)
    {
        DWORD pid = 0;
        GetWindowThreadProcessId(hwnd, &pid);
        if (pid != GetCurrentProcessId())
        {
            return TRUE;
        }
        wchar_t cls[64]{};
        GetClassNameW(hwnd, cls, ARRAYSIZE(cls));
        if (wcscmp(cls, L"UnrealWindow") == 0)
        {
            *reinterpret_cast<bool*>(lparam) = true;
            return FALSE;
        }
        return TRUE;
    }

    bool has_game_window()
    {
        bool found = false;
        EnumWindows(&FindOwnWindowProc, reinterpret_cast<LPARAM>(&found));
        return found;
    }

    // UE4SS starts C++ mods very early in process init. Wait for the game window
    // (the engine is well into startup by then) so we never patch code that is
    // still being set up, then give the process a few more seconds to settle.
    void wait_until_game_is_ready()
    {
        for (int i = 0; i < 240 && !g_stop.load(std::memory_order_relaxed); ++i)
        {
            if (has_game_window())
            {
                dbh::log_printf("game window found after %.1f s", i * 0.5);
                break;
            }
            Sleep(500);
        }
        for (int i = 0; i < 10 && !g_stop.load(std::memory_order_relaxed); ++i)
        {
            Sleep(500);
        }
    }

    DWORD WINAPI WorkerProc(void*)
    {
        wait_until_game_is_ready();
        if (g_stop.load(std::memory_order_relaxed))
        {
            return 0;
        }

        const HMODULE exe = GetModuleHandleW(nullptr);
        dbh::log_printf("game module base 0x%p", reinterpret_cast<void*>(exe));
        dbh::hooks_calibrate();

        const int installed = dbh::hooks_install(reinterpret_cast<void*>(exe));
        if (installed == 0)
        {
            dbh::log_printf("no hooks installed - worker idle");
            return 0;
        }

        bool enabled = false;
        ULONGLONG last_stats = GetTickCount64();
        ULONGLONG last_epoch = GetTickCount64();

        // last effective cache state, so the log tells the user when a toggle actually kicked in
        bool last_fns = false;
        bool last_comps = false;
        bool last_attached = false;
        bool last_observe = false; // forces one "config change" line with the starting state

        for (;;)
        {
            if (g_stop.load(std::memory_order_relaxed))
            {
                break;
            }

            const dbh::NativeConfig cfg = dbh::load_config(g_logs_dir, false);
            dbh::log_set_enabled(cfg.log);
            dbh::hooks_set_config(cfg);

            const bool eff_fns = !cfg.observe_only && cfg.cache_functions && cfg.enabled;
            const bool eff_comps = !cfg.observe_only && cfg.cache_components && cfg.enabled;
            const bool eff_attached = !cfg.observe_only && cfg.cache_attached && cfg.enabled;
            if (eff_fns != last_fns || eff_comps != last_comps || eff_attached != last_attached || cfg.observe_only != last_observe)
            {
                dbh::log_printf("config change: observe_only=%d -> cache_functions=%d cache_components=%d cache_attached=%d",
                                cfg.observe_only ? 1 : 0, eff_fns ? 1 : 0, eff_comps ? 1 : 0, eff_attached ? 1 : 0);
                last_fns = eff_fns;
                last_comps = eff_comps;
                last_attached = eff_attached;
                last_observe = cfg.observe_only;
            }

            if (!enabled && cfg.enabled)
            {
                dbh::hooks_set_enabled(true);
                enabled = true;
                last_stats = GetTickCount64();
            }
            else if (enabled && !cfg.enabled)
            {
                dbh::hooks_set_enabled(false);
                enabled = false;
            }

            const ULONGLONG now = GetTickCount64();
            if (cfg.cache_ttl_seconds > 0 && now - last_epoch >= static_cast<ULONGLONG>(cfg.cache_ttl_seconds) * 1000ULL)
            {
                dbh::hooks_bump_epoch();
                last_epoch = now;
            }

            if (enabled && now - last_stats >= static_cast<ULONGLONG>(cfg.stats_interval_seconds) * 1000ULL)
            {
                dbh::hooks_log_stats(static_cast<double>(now - last_stats) / 1000.0);
                last_stats = now;
            }

            Sleep(250);
        }

        return 0;
    }

    void native_start()
    {
        g_logs_dir = dbh::get_logs_dir();
        dbh::log_set_path(g_logs_dir);

        const dbh::NativeConfig cfg = dbh::load_config(g_logs_dir, /*create_if_missing*/ true);
        dbh::log_set_enabled(cfg.log);

        dbh::log_printf("DBHNative %s loaded (logs: %ls)", kVersion, g_logs_dir.c_str());
        dbh::log_printf("config: enabled=%d observe_only=%d cache_functions=%d cache_components=%d cache_attached=%d stats_interval_s=%d cache_ttl_s=%d",
                        cfg.enabled ? 1 : 0, cfg.observe_only ? 1 : 0, cfg.cache_functions ? 1 : 0, cfg.cache_components ? 1 : 0,
                        cfg.cache_attached ? 1 : 0, cfg.stats_interval_seconds, cfg.cache_ttl_seconds);

        if (!cfg.enabled)
        {
            dbh::log_printf("disabled by config (enabled=0) - staying idle");
            return;
        }

        g_stop.store(false);
        g_worker = CreateThread(nullptr, 0, &WorkerProc, nullptr, 0, nullptr);
        if (!g_worker)
        {
            dbh::log_printf("CreateThread failed (%lu)", GetLastError());
        }
    }

    void native_stop()
    {
        g_stop.store(true);
        if (g_worker)
        {
            WaitForSingleObject(g_worker, 2000);
            CloseHandle(g_worker);
            g_worker = nullptr;
        }
        dbh::hooks_shutdown();
        dbh::log_printf("DBHNative stopped");
    }
}

extern "C" __declspec(dllexport) CppUserModBaseAbi* start_mod()
{
    native_start();
    return &g_mod;
}

extern "C" __declspec(dllexport) void uninstall_mod(CppUserModBaseAbi*)
{
    native_stop();
}
