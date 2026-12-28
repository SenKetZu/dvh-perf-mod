#include "hooks.hpp"

#include "logging.hpp"
#include "targets.hpp"

#include <Windows.h>
#include <intrin.h>

#include <atomic>
#include <cstdint>
#include <cstdio>
#include <cstring>

#include <MinHook.h>

// ---------------------------------------------------------------------------------
// Verified ABI notes (from the Shipping exe disassembly, see docs/NATIVE-PLUGIN-PLAN.md):
//   x64 MSVC: member functions take `this` in RCX. A struct return value uses a hidden
//   buffer pointer supplied by the caller in RDX, after `this`
//   (AActor::GetComponentsByInterface: rcx=this, rdx=retbuf, r8=interface UClass*).
//   Float arguments are positional (UWorld::Tick: rcx=this, edx=TickType, xmm2=DeltaSeconds).
//   Non-trivially-copyable parameters are passed by pointer
//   (AActor::ForEachAttachedActors: rcx=this, rdx=&TFunctionRef).
// ---------------------------------------------------------------------------------

namespace dbh
{
    enum Slot : int
    {
        kSlotFindFunctionByName = 0,
        kSlotImplementsInterface,
        kSlotGetComponentsByInterface,
        kSlotForEachAttachedActors,
        kSlotFindComponentByClass,
        kSlotGetQuadTreeAtLocation,
        kSlotTickComponent,             // reserved: not hooked
        kSlotForEachComponentInternal,  // reserved: not hooked
        kSlotWorldTick,
        kSlotMemoryMalloc,              // resolved only (used to allocate TArrays)
        kSlotCount
    };

    namespace
    {
        struct TargetState
        {
            void* addr = nullptr;
            void* orig = nullptr;
            bool verified = false;
            bool created = false;
            bool enabled = false;

            std::atomic<uint64_t> calls{0};     // detour invocations
            std::atomic<uint64_t> orig_calls{0}; // calls that actually ran the original
            std::atomic<uint64_t> hits{0};      // served from cache
            std::atomic<uint64_t> cycles{0};    // TSC cycles inside the original
            std::atomic<uint64_t> max_cycles{0};
        };

        TargetState g_t[kSlotCount];

        constexpr bool kHookable[kSlotCount] = {
            true,  // FindFunctionByName
            true,  // ImplementsInterface
            true,  // GetComponentsByInterface
            true,  // ForEachAttachedActors
            true,  // FindComponentByClass
            true,  // GetQuadTreeAtLocation
            false, // TickComponent
            false, // ForEachComponent_Internal<UVehicleWheelBase>
            true,  // UWorld::Tick
            false, // FMemory::Malloc
        };

        std::atomic<bool> g_cache_functions{false};
        std::atomic<bool> g_cache_components{false};
        std::atomic<uint64_t> g_frame{0};
        std::atomic<uintptr_t> g_world{0};
        std::atomic<uint32_t> g_epoch{1};
        std::atomic<int> g_enabled_state{0};
        int g_installed = 0;

        double g_tsc_per_us = 3000.0;

        // -------------------------------------------------------------------------
        // helpers
        // -------------------------------------------------------------------------
        inline uint64_t mix64(uint64_t x)
        {
            x ^= x >> 33;
            x *= 0xff51afd7ed558ccdULL;
            x ^= x >> 33;
            x *= 0xc4ceb9fe1a85ec53ULL;
            x ^= x >> 33;
            return x;
        }

        bool range_is_readable(const void* p, size_t n)
        {
            MEMORY_BASIC_INFORMATION mbi{};
            if (VirtualQuery(p, &mbi, sizeof(mbi)) == 0 || mbi.State != MEM_COMMIT)
            {
                return false;
            }
            const DWORD prot = mbi.Protect & 0xFF;
            switch (prot)
            {
            case PAGE_READONLY:
            case PAGE_READWRITE:
            case PAGE_WRITECOPY:
            case PAGE_EXECUTE_READ:
            case PAGE_EXECUTE_READWRITE:
            case PAGE_EXECUTE_WRITECOPY:
                break;
            default:
                return false;
            }
            // the whole range must live inside the same committed region
            const uintptr_t start = reinterpret_cast<uintptr_t>(p);
            const uintptr_t region_end = reinterpret_cast<uintptr_t>(mbi.BaseAddress) + mbi.RegionSize;
            return start + n <= region_end;
        }

        // SizeOfImage of the main module (0 if the PE headers do not look right).
        size_t module_image_size(void* module_base)
        {
            const auto* bytes = reinterpret_cast<const uint8_t*>(module_base);
            MEMORY_BASIC_INFORMATION mbi{};
            if (VirtualQuery(module_base, &mbi, sizeof(mbi)) == 0 || mbi.State != MEM_COMMIT || !range_is_readable(module_base, 0x100))
            {
                return 0;
            }
            const auto* dos = reinterpret_cast<const IMAGE_DOS_HEADER*>(bytes);
            if (dos->e_magic != IMAGE_DOS_SIGNATURE || dos->e_lfanew <= 0 || dos->e_lfanew > 0x1000)
            {
                return 0;
            }
            if (!range_is_readable(bytes + dos->e_lfanew, sizeof(IMAGE_NT_HEADERS64)))
            {
                return 0;
            }
            const auto* nt = reinterpret_cast<const IMAGE_NT_HEADERS64*>(bytes + dos->e_lfanew);
            if (nt->Signature != IMAGE_NT_SIGNATURE)
            {
                return 0;
            }
            return nt->OptionalHeader.SizeOfImage;
        }

        inline void record_orig(int slot, uint64_t dt)
        {
            TargetState& t = g_t[slot];
            t.calls.fetch_add(1, std::memory_order_relaxed);
            t.orig_calls.fetch_add(1, std::memory_order_relaxed);
            t.cycles.fetch_add(dt, std::memory_order_relaxed);
            if (dt > t.max_cycles.load(std::memory_order_relaxed))
            {
                t.max_cycles.store(dt, std::memory_order_relaxed);
            }
        }

        inline void record_hit(int slot)
        {
            TargetState& t = g_t[slot];
            t.calls.fetch_add(1, std::memory_order_relaxed);
            t.hits.fetch_add(1, std::memory_order_relaxed);
        }

        template <typename Fn>
        inline Fn orig_fn(int slot)
        {
            return reinterpret_cast<Fn>(g_t[slot].orig);
        }

        // -------------------------------------------------------------------------
        // cache: UClass::FindFunctionByName(FName, EIncludeSuperFlag) -> UFunction*
        // Direct-mapped table keyed by (UClass*, FName bits, flag); entries expire
        // when the epoch bumps (TTL / world change).
        //
        // POSITIVE RESULTS ONLY (result != nullptr). Caching a "not found" is NOT
        // safe: blueprint classes are still populating their function maps while
        // they load / are constructed, so a null cached early would keep being
        // returned and silently skip Blueprint code (seen live 2026-12-28: in-game
        // objects stopped spawning, fuel dispenser missing).
        // -------------------------------------------------------------------------
        constexpr uint32_t kFindFnSlots = 1024;
        struct FindFnEntry
        {
            uintptr_t self;
            uint64_t name;
            void* result;
            uint32_t include_super;
            uint32_t epoch;
        };
        FindFnEntry g_findfn[kFindFnSlots];
        SRWLOCK g_findfn_lock = SRWLOCK_INIT;

        // -------------------------------------------------------------------------
        // cache: UClass::ImplementsInterface(const UClass*) -> bool
        // POSITIVE RESULTS ONLY (true): a class that does not implement an interface
        // yet may implement it once its interface array is linked.
        // -------------------------------------------------------------------------
        constexpr uint32_t kIfaceSlots = 512;
        struct IfaceEntry
        {
            uintptr_t cls;
            uintptr_t iface;
            uint32_t result;
            uint32_t epoch;
        };
        IfaceEntry g_iface[kIfaceSlots];
        SRWLOCK g_iface_lock = SRWLOCK_INIT;

        // -------------------------------------------------------------------------
        // cache: AActor::GetComponentsByInterface(TSubclassOf<UInterface>) -> TArray
        // Per-frame, keyed by (AActor*, interface UClass*). The component pointer list
        // is copied into a pool reset on every frame.
        // -------------------------------------------------------------------------
        struct RawArray
        {
            void* data;
            int32_t num;
            int32_t max;
        };

        constexpr uint32_t kCompSlots = 512;
        constexpr uint32_t kCompPoolSize = 2048;
        struct CompEntry
        {
            uintptr_t actor;
            uintptr_t iface;
            uint32_t off;
            uint32_t count;
            uint64_t frame;
            uint32_t epoch;
            uint32_t pad;
        };
        CompEntry g_comp[kCompSlots];
        void* g_comp_pool[kCompPoolSize];
        uint32_t g_comp_pool_used = 0;
        uint64_t g_comp_pool_frame = 0;
        SRWLOCK g_comp_lock = SRWLOCK_INIT;

        // -------------------------------------------------------------------------
        // detours
        // -------------------------------------------------------------------------
        using FnFindFunctionByName = void* (*)(void*, uint64_t, uint32_t);
        using FnImplementsInterface = bool (*)(void*, void*);
        using FnGetComponentsByInterface = void* (*)(void*, void*, void*);
        using FnForEachAttachedActors = void (*)(void*, void*);
        using FnFindComponentByClass = void* (*)(void*, void*);
        using FnGetQuadTreeAtLocation = void* (*)(void*, void*, void*);
        using FnWorldTick = void (*)(void*, int, float);
        using FnMalloc = void* (*)(size_t, uint32_t);

        void* Detour_FindFunctionByName(void* self, uint64_t name, uint32_t include_super)
        {
            TargetState& t = g_t[kSlotFindFunctionByName];
            const FnFindFunctionByName orig = orig_fn<FnFindFunctionByName>(kSlotFindFunctionByName);

            if (g_cache_functions.load(std::memory_order_relaxed))
            {
                const uintptr_t key = reinterpret_cast<uintptr_t>(self);
                const uint32_t epoch = g_epoch.load(std::memory_order_relaxed);
                const uint32_t idx = static_cast<uint32_t>(mix64(key * 0x9E3779B97F4A7C15ULL ^ mix64(name ^ (uint64_t(include_super) << 56)))) & (kFindFnSlots - 1);

                FindFnEntry e;
                AcquireSRWLockShared(&g_findfn_lock);
                e = g_findfn[idx];
                ReleaseSRWLockShared(&g_findfn_lock);

                if (e.epoch == epoch && e.self == key && e.name == name && e.include_super == include_super && e.result != nullptr)
                {
                    record_hit(kSlotFindFunctionByName);
                    return e.result;
                }

                const uint64_t c0 = __rdtsc();
                void* const result = orig(self, name, include_super);
                record_orig(kSlotFindFunctionByName, __rdtsc() - c0);

                // never memoise "not found": the class may simply not have its
                // function table populated yet (blueprint classes loading)
                if (result)
                {
                    AcquireSRWLockExclusive(&g_findfn_lock);
                    FindFnEntry& slot = g_findfn[idx];
                    slot.self = key;
                    slot.name = name;
                    slot.result = result;
                    slot.include_super = include_super;
                    slot.epoch = epoch;
                    ReleaseSRWLockExclusive(&g_findfn_lock);
                }
                return result;
            }

            const uint64_t c0 = __rdtsc();
            void* const result = orig(self, name, include_super);
            record_orig(kSlotFindFunctionByName, __rdtsc() - c0);
            return result;
        }

        bool Detour_ImplementsInterface(void* self, void* other)
        {
            const FnImplementsInterface orig = orig_fn<FnImplementsInterface>(kSlotImplementsInterface);

            if (g_cache_functions.load(std::memory_order_relaxed))
            {
                const uintptr_t k1 = reinterpret_cast<uintptr_t>(self);
                const uintptr_t k2 = reinterpret_cast<uintptr_t>(other);
                const uint32_t epoch = g_epoch.load(std::memory_order_relaxed);
                const uint32_t idx = static_cast<uint32_t>(mix64(k1 * 0x9E3779B97F4A7C15ULL ^ mix64(k2))) & (kIfaceSlots - 1);

                IfaceEntry e;
                AcquireSRWLockShared(&g_iface_lock);
                e = g_iface[idx];
                ReleaseSRWLockShared(&g_iface_lock);

                if (e.epoch == epoch && e.cls == k1 && e.iface == k2 && e.result != 0)
                {
                    record_hit(kSlotImplementsInterface);
                    return true;
                }

                const uint64_t c0 = __rdtsc();
                const bool result = orig(self, other);
                record_orig(kSlotImplementsInterface, __rdtsc() - c0);

                // positive results only: "does not implement (yet)" must not stick
                if (result)
                {
                    AcquireSRWLockExclusive(&g_iface_lock);
                    IfaceEntry& slot = g_iface[idx];
                    slot.cls = k1;
                    slot.iface = k2;
                    slot.result = 1u;
                    slot.epoch = epoch;
                    ReleaseSRWLockExclusive(&g_iface_lock);
                }
                return result;
            }

            const uint64_t c0 = __rdtsc();
            const bool result = orig(self, other);
            record_orig(kSlotImplementsInterface, __rdtsc() - c0);
            return result;
        }

        void* Detour_GetComponentsByInterface(void* self, void* out_array, void* iface_class)
        {
            const FnGetComponentsByInterface orig = orig_fn<FnGetComponentsByInterface>(kSlotGetComponentsByInterface);

            if (g_cache_components.load(std::memory_order_relaxed) && out_array && self && iface_class)
            {
                const uintptr_t k1 = reinterpret_cast<uintptr_t>(self);
                const uintptr_t k2 = reinterpret_cast<uintptr_t>(iface_class);
                const uint64_t frame = g_frame.load(std::memory_order_relaxed);
                const uint32_t epoch = g_epoch.load(std::memory_order_relaxed);
                const uint32_t idx = static_cast<uint32_t>(mix64(k1 * 0x9E3779B97F4A7C15ULL ^ mix64(k2))) & (kCompSlots - 1);

                CompEntry e;
                AcquireSRWLockShared(&g_comp_lock);
                e = g_comp[idx];
                if (e.actor == k1 && e.iface == k2 && e.frame == frame && e.epoch == epoch)
                {
                    // build the returned TArray from the pooled pointers while holding the lock
                    RawArray* out = reinterpret_cast<RawArray*>(out_array);
                    out->num = static_cast<int32_t>(e.count);
                    out->max = static_cast<int32_t>(e.count);
                    if (e.count == 0)
                    {
                        out->data = nullptr;
                        ReleaseSRWLockShared(&g_comp_lock);
                        record_hit(kSlotGetComponentsByInterface);
                        return out;
                    }
                    void* mem = nullptr;
                    if (e.count <= kCompPoolSize)
                    {
                        mem = orig_fn<FnMalloc>(kSlotMemoryMalloc)(static_cast<size_t>(e.count) * sizeof(void*), 8);
                    }
                    if (mem)
                    {
                        memcpy(mem, &g_comp_pool[e.off], static_cast<size_t>(e.count) * sizeof(void*));
                        out->data = mem;
                    }
                    else
                    {
                        out->data = nullptr;
                        out->num = 0;
                        out->max = 0;
                    }
                    ReleaseSRWLockShared(&g_comp_lock);
                    record_hit(kSlotGetComponentsByInterface);
                    return out;
                }
                ReleaseSRWLockShared(&g_comp_lock);

                const uint64_t c0 = __rdtsc();
                void* const result = orig(self, out_array, iface_class);
                record_orig(kSlotGetComponentsByInterface, __rdtsc() - c0);

                const RawArray* arr = reinterpret_cast<const RawArray*>(out_array);
                if (arr->data && arr->num > 0)
                {
                    const uint32_t count = static_cast<uint32_t>(arr->num);
                    AcquireSRWLockExclusive(&g_comp_lock);
                    if (frame != g_comp_pool_frame)
                    {
                        g_comp_pool_frame = frame;
                        g_comp_pool_used = 0;
                    }
                    if (g_comp_pool_used + count <= kCompPoolSize)
                    {
                        const uint32_t off = g_comp_pool_used;
                        memcpy(&g_comp_pool[off], arr->data, static_cast<size_t>(count) * sizeof(void*));
                        g_comp_pool_used += count;

                        CompEntry& slot = g_comp[idx];
                        slot.actor = k1;
                        slot.iface = k2;
                        slot.off = off;
                        slot.count = count;
                        slot.frame = frame;
                        slot.epoch = epoch;
                    }
                    ReleaseSRWLockExclusive(&g_comp_lock);
                }
                return result;
            }

            const uint64_t c0 = __rdtsc();
            void* const result = orig(self, out_array, iface_class);
            record_orig(kSlotGetComponentsByInterface, __rdtsc() - c0);
            return result;
        }

        void Detour_ForEachAttachedActors(void* self, void* fn_ref)
        {
            const uint64_t c0 = __rdtsc();
            orig_fn<FnForEachAttachedActors>(kSlotForEachAttachedActors)(self, fn_ref);
            record_orig(kSlotForEachAttachedActors, __rdtsc() - c0);
        }

        void* Detour_FindComponentByClass(void* self, void* component_class)
        {
            const uint64_t c0 = __rdtsc();
            void* const result = orig_fn<FnFindComponentByClass>(kSlotFindComponentByClass)(self, component_class);
            record_orig(kSlotFindComponentByClass, __rdtsc() - c0);
            return result;
        }

        void* Detour_GetQuadTreeAtLocation(void* self, void* quad_tree, void* location)
        {
            const uint64_t c0 = __rdtsc();
            void* const result = orig_fn<FnGetQuadTreeAtLocation>(kSlotGetQuadTreeAtLocation)(self, quad_tree, location);
            record_orig(kSlotGetQuadTreeAtLocation, __rdtsc() - c0);
            return result;
        }

        void Detour_WorldTick(void* self, int tick_type, float delta_seconds)
        {
            // Frame boundary + world-change detection for the per-frame caches.
            const uintptr_t w = reinterpret_cast<uintptr_t>(self);
            if (g_world.load(std::memory_order_relaxed) != w)
            {
                if (g_world.exchange(w, std::memory_order_relaxed) != 0)
                {
                    g_epoch.fetch_add(1, std::memory_order_relaxed); // world changed: drop caches
                }
            }
            g_frame.fetch_add(1, std::memory_order_relaxed);

            const uint64_t c0 = __rdtsc();
            orig_fn<FnWorldTick>(kSlotWorldTick)(self, tick_type, delta_seconds);
            record_orig(kSlotWorldTick, __rdtsc() - c0);
        }

        void* const kDetours[kSlotCount] = {
            reinterpret_cast<void*>(&Detour_FindFunctionByName),
            reinterpret_cast<void*>(&Detour_ImplementsInterface),
            reinterpret_cast<void*>(&Detour_GetComponentsByInterface),
            reinterpret_cast<void*>(&Detour_ForEachAttachedActors),
            reinterpret_cast<void*>(&Detour_FindComponentByClass),
            reinterpret_cast<void*>(&Detour_GetQuadTreeAtLocation),
            nullptr,
            nullptr,
            reinterpret_cast<void*>(&Detour_WorldTick),
            nullptr,
        };
    }

    // -----------------------------------------------------------------------------
    // public API
    // -----------------------------------------------------------------------------
    void hooks_calibrate()
    {
        LARGE_INTEGER freq, t0, t1;
        QueryPerformanceFrequency(&freq);
        QueryPerformanceCounter(&t0);
        const uint64_t c0 = __rdtsc();
        do
        {
            QueryPerformanceCounter(&t1);
        } while ((t1.QuadPart - t0.QuadPart) * 1000 / freq.QuadPart < 50);
        const uint64_t c1 = __rdtsc();
        const double secs = static_cast<double>(t1.QuadPart - t0.QuadPart) / static_cast<double>(freq.QuadPart);
        if (secs > 0.0)
        {
            g_tsc_per_us = static_cast<double>(c1 - c0) / (secs * 1.0e6);
        }
        log_printf("TSC calibrated: %.3f cycles/us (%.3f GHz)", g_tsc_per_us, g_tsc_per_us / 1000.0);
    }

    int hooks_install(void* module_base)
    {
        const MH_STATUS init = MH_Initialize();
        if (init != MH_OK && init != MH_ERROR_ALREADY_INITIALIZED)
        {
            log_printf("MH_Initialize failed (%d) - native hooks disabled", static_cast<int>(init));
            return 0;
        }

        const size_t image_size = module_image_size(module_base);
        log_printf("module base 0x%p, SizeOfImage 0x%zX", module_base, image_size);

        int created = 0;
        for (int i = 0; i < kSlotCount; ++i)
        {
            const TargetSpec& spec = kTargets[i];
            TargetState& t = g_t[i];
            t.addr = reinterpret_cast<void*>(reinterpret_cast<uintptr_t>(module_base) + spec.rva);

            if (image_size == 0 || static_cast<size_t>(spec.rva) + sizeof(spec.prologue) > image_size)
            {
                log_printf("SKIP %-52s @+0x%08X right of the module image (%zX bytes) - not the game?",
                           spec.name, spec.rva, image_size);
                continue;
            }
            if (!range_is_readable(t.addr, sizeof(spec.prologue)))
            {
                log_printf("SKIP %-52s @+0x%08X not readable", spec.name, spec.rva);
                continue;
            }

            if (memcmp(t.addr, spec.prologue, sizeof(spec.prologue)) != 0)
            {
                const uint8_t* live = reinterpret_cast<const uint8_t*>(t.addr);
                log_printf("SKIP %-52s @+0x%08X prologue mismatch (game updated?): live %02X %02X %02X %02X %02X %02X %02X %02X, want %02X %02X %02X %02X %02X %02X %02X %02X",
                           spec.name, spec.rva,
                           live[0], live[1], live[2], live[3], live[4], live[5], live[6], live[7],
                           spec.prologue[0], spec.prologue[1], spec.prologue[2], spec.prologue[3],
                           spec.prologue[4], spec.prologue[5], spec.prologue[6], spec.prologue[7]);
                continue;
            }
            t.verified = true;

            if (!kHookable[i])
            {
                log_printf("addr %-52s @+0x%08X verified (not hooked)", spec.name, spec.rva);
                continue;
            }

            const MH_STATUS st = MH_CreateHook(t.addr, kDetours[i], &t.orig);
            if (st != MH_OK)
            {
                log_printf("MH_CreateHook(%s) failed (%d)", spec.name, static_cast<int>(st));
                continue;
            }
            t.created = true;
            ++created;
            log_printf("hook %-52s @+0x%08X ready", spec.name, spec.rva);
        }

        g_installed = created;
        log_printf("hooks installed: %d", created);
        return created;
    }

    void hooks_set_enabled(bool enabled)
    {
        for (int i = 0; i < kSlotCount; ++i)
        {
            TargetState& t = g_t[i];
            if (!t.created)
            {
                continue;
            }
            const MH_STATUS st = enabled ? MH_EnableHook(t.addr) : MH_DisableHook(t.addr);
            if (st != MH_OK)
            {
                log_printf("%s hook %s failed (%d)", enabled ? "enable" : "disable", kTargets[i].name, static_cast<int>(st));
                continue;
            }
            t.enabled = enabled;
        }
        g_enabled_state.store(enabled ? 1 : 0, std::memory_order_relaxed);
        log_printf("hooks %s", enabled ? "ENABLED" : "disabled");
    }

    bool hooks_are_enabled()
    {
        return g_enabled_state.load(std::memory_order_relaxed) != 0;
    }

    void hooks_set_config(const NativeConfig& cfg)
    {
        const bool fns = !cfg.observe_only && cfg.cache_functions && cfg.enabled;
        const bool comps = !cfg.observe_only && cfg.cache_components && cfg.enabled;
        g_cache_functions.store(fns, std::memory_order_relaxed);
        g_cache_components.store(comps, std::memory_order_relaxed);
    }

    void hooks_bump_epoch()
    {
        g_epoch.fetch_add(1, std::memory_order_relaxed);
    }

    void hooks_log_stats(double seconds)
    {
        static bool logged_header = false;
        if (!logged_header)
        {
            log_printf("stats: (avg/max are per call that ran the original; hit%% is the cache hit rate)");
            logged_header = true;
        }

        bool any = false;
        for (int i = 0; i < kSlotCount; ++i)
        {
            TargetState& t = g_t[i];
            if (!t.created)
            {
                continue;
            }
            const uint64_t calls = t.calls.exchange(0, std::memory_order_relaxed);
            const uint64_t orig_calls = t.orig_calls.exchange(0, std::memory_order_relaxed);
            const uint64_t hits = t.hits.exchange(0, std::memory_order_relaxed);
            const uint64_t cycles = t.cycles.exchange(0, std::memory_order_relaxed);
            t.max_cycles.store(0, std::memory_order_relaxed);
            if (calls == 0)
            {
                continue;
            }
            any = true;

            const double total_ms = static_cast<double>(cycles) / (g_tsc_per_us * 1000.0);
            const double avg_us = orig_calls ? (static_cast<double>(cycles) / static_cast<double>(orig_calls)) / g_tsc_per_us : 0.0;
            if (orig_calls > 0)
            {
                log_printf("  %-48s calls=%9llu (%7.0f/s) orig=%9llu hits=%9llu (%5.1f%%) total=%8.2f ms avg=%7.2f us",
                           kTargets[i].name,
                           static_cast<unsigned long long>(calls), calls / (seconds > 0.0 ? seconds : 1.0),
                           static_cast<unsigned long long>(orig_calls),
                           static_cast<unsigned long long>(hits),
                           calls ? 100.0 * static_cast<double>(hits) / static_cast<double>(calls) : 0.0,
                           total_ms, avg_us);
            }
            else
            {
                log_printf("  %-48s calls=%9llu (%7.0f/s) orig=%9llu hits=%9llu (%5.1f%%)",
                           kTargets[i].name,
                           static_cast<unsigned long long>(calls), calls / (seconds > 0.0 ? seconds : 1.0),
                           static_cast<unsigned long long>(orig_calls),
                           static_cast<unsigned long long>(hits),
                           calls ? 100.0 * static_cast<double>(hits) / static_cast<double>(calls) : 0.0);
            }
        }
        (void)any;
    }

    void hooks_shutdown()
    {
        MH_DisableHook(MH_ALL_HOOKS);
        MH_Uninitialize();
        g_enabled_state.store(0, std::memory_order_relaxed);
    }

    int hooks_installed_count()
    {
        return g_installed;
    }
}
