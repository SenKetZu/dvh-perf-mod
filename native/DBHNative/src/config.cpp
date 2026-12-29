#include "config.hpp"

#include <Windows.h>

#include <cstdio>
#include <cstdlib>
#include <string>
#include <vector>

namespace dbh
{
    namespace
    {
        std::wstring get_env_w(const wchar_t* name)
        {
            wchar_t buf[1024];
            const DWORD n = GetEnvironmentVariableW(name, buf, ARRAYSIZE(buf));
            if (n == 0 || n >= ARRAYSIZE(buf))
            {
                return {};
            }
            return std::wstring(buf, n);
        }

        std::string trim(const std::string& s)
        {
            const char* ws = " \t\r\n";
            const size_t a = s.find_first_not_of(ws);
            if (a == std::string::npos)
            {
                return {};
            }
            const size_t b = s.find_last_not_of(ws);
            return s.substr(a, b - a + 1);
        }

        bool parse_bool(const std::string& v, bool fallback)
        {
            if (v == "1" || v == "true" || v == "yes" || v == "on")
            {
                return true;
            }
            if (v == "0" || v == "false" || v == "no" || v == "off")
            {
                return false;
            }
            return fallback;
        }

        const char* kDefaultIni =
            "; DBHNative (DBHOptimizer native plugin) - created automatically on first run.\r\n"
            "; The file is re-read every stats_interval_seconds, so toggles apply without a restart.\r\n"
            ";\r\n"
            "; enabled         : master switch. 0 = plugin does nothing.\r\n"
            "; observe_only    : 1 = hooks only count calls (no caching at all). Keep this at 1 unless\r\n"
            ";                   you are deliberately testing the caches.\r\n"
            "; cache_functions : memoise UClass::FindFunctionByName (positive results only, validated).\r\n"
            "; cache_components: per-frame memoise AActor::FindComponentByClass +\r\n"
            ";                   AActor::GetComponentsByInterface.\r\n"
            "; cache_attached  : per-frame snapshot + replay for AActor::ForEachAttachedActors.\r\n"
            "enabled=1\r\n"
            "observe_only=1\r\n"
            "cache_functions=0\r\n"
            "cache_components=0\r\n"
            "cache_attached=0\r\n"
            "log=1\r\n"
            "stats_interval_seconds=5\r\n"
            "cache_ttl_seconds=30\r\n";

        void write_default_ini(const std::wstring& path)
        {
            FILE* f = nullptr;
            if (_wfopen_s(&f, path.c_str(), L"wb") == 0 && f)
            {
                fwrite(kDefaultIni, 1, strlen(kDefaultIni), f);
                fclose(f);
            }
        }
    }

    std::wstring get_logs_dir()
    {
        std::wstring dir = get_env_w(L"DBHOPT_LOG_DIR");
        if (dir.empty())
        {
            const std::wstring local = get_env_w(L"LOCALAPPDATA");
            dir = local + L"\\DriveBeyondHorizons\\Saved\\DBHOptimizer";
        }
        CreateDirectoryW(dir.c_str(), nullptr);
        return dir;
    }

    NativeConfig load_config(const std::wstring& logs_dir, bool create_if_missing)
    {
        NativeConfig cfg{};

        const std::wstring path = logs_dir + L"\\native.ini";

        if (GetFileAttributesW(path.c_str()) == INVALID_FILE_ATTRIBUTES)
        {
            if (create_if_missing)
            {
                write_default_ini(path);
            }
            return cfg;
        }

        FILE* f = nullptr;
        if (_wfopen_s(&f, path.c_str(), L"rb") != 0 || !f)
        {
            return cfg;
        }

        std::string text;
        char buf[4096];
        size_t n = 0;
        while ((n = fread(buf, 1, sizeof(buf), f)) > 0)
        {
            text.append(buf, n);
        }
        fclose(f);

        size_t pos = 0;
        while (pos < text.size())
        {
            size_t eol = text.find('\n', pos);
            if (eol == std::string::npos)
            {
                eol = text.size();
            }
            std::string line = trim(text.substr(pos, eol - pos));
            pos = eol + 1;

            // strip BOM on the very first line
            if (line.size() >= 3 && static_cast<unsigned char>(line[0]) == 0xEF)
            {
                line = trim(line.substr(3));
            }
            if (line.empty() || line[0] == ';' || line[0] == '#')
            {
                continue;
            }
            const size_t eq = line.find('=');
            if (eq == std::string::npos)
            {
                continue;
            }

            std::string key = trim(line.substr(0, eq));
            for (char& c : key)
            {
                c = static_cast<char>(::tolower(static_cast<unsigned char>(c)));
            }
            const std::string val = trim(line.substr(eq + 1));

            if (key == "enabled") cfg.enabled = parse_bool(val, cfg.enabled);
            else if (key == "observe_only") cfg.observe_only = parse_bool(val, cfg.observe_only);
            else if (key == "cache_functions") cfg.cache_functions = parse_bool(val, cfg.cache_functions);
            else if (key == "cache_components") cfg.cache_components = parse_bool(val, cfg.cache_components);
            else if (key == "cache_attached") cfg.cache_attached = parse_bool(val, cfg.cache_attached);
            else if (key == "log") cfg.log = parse_bool(val, cfg.log);
            else if (key == "stats_interval_seconds")
            {
                const int v = atoi(val.c_str());
                if (v >= 1 && v <= 60) cfg.stats_interval_seconds = v;
            }
            else if (key == "cache_ttl_seconds")
            {
                const int v = atoi(val.c_str());
                if (v >= 0 && v <= 600) cfg.cache_ttl_seconds = v;
            }
        }
        return cfg;
    }
}
