#pragma once
// Tiny append-only logger: <logs dir>\native.log (one line per call, thread-safe).

#include <string>

namespace dbh
{
    void log_set_path(const std::wstring& logs_dir);
    const std::wstring& log_path();
    void log_set_enabled(bool enabled);
    bool log_is_enabled();

    // printf-style (truncated at ~1000 chars). Adds a "[HH:MM:SS.mmm] " prefix + CRLF.
    void log_printf(const char* fmt, ...);
}
