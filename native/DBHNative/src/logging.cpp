#include "logging.hpp"

#include <Windows.h>

#include <atomic>
#include <cstdarg>
#include <cstdio>
#include <cstring>
#include <mutex>

namespace dbh
{
    namespace
    {
        std::wstring g_path;
        std::mutex g_mutex;
        std::atomic<bool> g_enabled{true};
    }

    void log_set_path(const std::wstring& logs_dir)
    {
        std::lock_guard<std::mutex> lock(g_mutex);
        g_path = logs_dir;
        if (!g_path.empty() && g_path.back() != L'\\' && g_path.back() != L'/')
        {
            g_path += L'\\';
        }
        g_path += L"native.log";
    }

    const std::wstring& log_path()
    {
        return g_path;
    }

    void log_set_enabled(bool enabled)
    {
        g_enabled.store(enabled, std::memory_order_relaxed);
    }

    bool log_is_enabled()
    {
        return g_enabled.load(std::memory_order_relaxed);
    }

    void log_printf(const char* fmt, ...)
    {
        if (!g_enabled.load(std::memory_order_relaxed))
        {
            return;
        }

        char msg[1024];
        va_list args;
        va_start(args, fmt);
        _vsnprintf_s(msg, sizeof(msg), _TRUNCATE, fmt, args);
        va_end(args);

        SYSTEMTIME st;
        GetLocalTime(&st);

        char line[1200];
        _snprintf_s(line, sizeof(line), _TRUNCATE, "[%02u:%02u:%02u.%03u] %s\r\n", st.wHour, st.wMinute, st.wSecond, st.wMilliseconds, msg);

        std::lock_guard<std::mutex> lock(g_mutex);
        if (g_path.empty())
        {
            return;
        }
        FILE* f = nullptr;
        if (_wfopen_s(&f, g_path.c_str(), L"ab") == 0 && f)
        {
            fwrite(line, 1, strlen(line), f);
            fclose(f);
        }
    }
}
