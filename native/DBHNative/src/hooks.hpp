#pragma once
// MinHook-based hooks on the hot UE reflection calls (see docs/NATIVE-PLUGIN-PLAN.md).
// All behaviour changes are opt-in through native.ini; with observe_only=1 the hooks
// only measure (call count + TSC cycles) and pass straight through.

#include <Windows.h>
#include <cstdint>

#include "config.hpp"

namespace dbh
{
    // Verifies the prologue bytes of every target and MH_CreateHook()s the hookable
    // ones. Returns the number of hooks created. Never touches memory on a mismatch.
    int hooks_install(void* module_base);

    // MinHook enable/disable of every created hook.
    void hooks_set_enabled(bool enabled);
    bool hooks_are_enabled();

    // Live cache toggles + TTL from native.ini.
    void hooks_set_config(const NativeConfig& cfg);

    // Calibrates the TSC (cycles per microsecond) - call once before activating.
    void hooks_calibrate();

    // Logs one stats window and resets the counters.
    void hooks_log_stats(double seconds);

    // Bumps the cache epoch (invalidates all cached results).
    void hooks_bump_epoch();

    // Disables + removes every hook.
    void hooks_shutdown();

    int hooks_installed_count();
}
