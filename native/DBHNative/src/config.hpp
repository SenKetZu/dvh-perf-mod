#pragma once
// Config for DBHNative: <logs dir>\native.ini (same folder the Lua mod uses).
// Written with defaults on first run; re-read every stats interval so the user can
// flip toggles without restarting the game.

#include <string>

namespace dbh
{
    struct NativeConfig
    {
        bool enabled = true;            // master switch (read once at startup)
        bool observe_only = true;       // 1 = count calls only, no caching
        bool cache_functions = false;   // memoise UClass::FindFunctionByName (positive results only)
        bool cache_components = false;  // per-frame memoise AActor::FindComponentByClass + GetComponentsByInterface
        bool cache_attached = false;    // per-frame snapshot + replay for AActor::ForEachAttachedActors
        bool log = true;                // write native.log
        int stats_interval_seconds = 5; // how often the worker logs + reloads the config
        int cache_ttl_seconds = 30;     // stale-after for the function caches
    };

    // %DBHOPT_LOG_DIR% or %LOCALAPPDATA%\DriveBeyondHorizons\Saved\DBHOptimizer (created if missing).
    std::wstring get_logs_dir();

    // Reads <logs_dir>\native.ini; writes the default file first if it does not exist.
    NativeConfig load_config(const std::wstring& logs_dir, bool create_if_missing);
}
