// DBHNative - hooks on the hot Unreal reflection calls (docs/NATIVE-PLUGIN-PLAN.md).
//
// Design rules (learned the hard way, see the INCIDENT note in the plan):
//   1. Positive results only. A "not found" / "does not implement" answer can be
//      transient while Blueprint classes are still loading, so it is NEVER cached.
//   2. Everything cached is validated before it is returned:
//        * FindFunctionByName : the cached UFunction's FName must equal the request
//        * FindComponentByClass / GetComponentsByInterface : the cached component's
//          Outer must still be the actor that owns the cache entry
//      plus a global epoch that advances on world change and on a TTL timer.
//   3. Actor-scoped data is cached per-frame only (frame id bumped from UWorld::Tick),
//      so a hit can never be older than the current frame.
//   4. Caches are per-thread (heap block fetched through TLS): no locks and no atomics
//      on the hit path. Counters live in the per-thread block too and are summed by
//      the worker thread for the periodic report.
//   5. Nothing is timed on the hot path: only 1 call in 256 is measured with %rdtsc
//      to estimate the average cost per function for the report.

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

namespace dbh
{
    // UObjectBase field offsets (this build: UE4SS prints them at startup)
    constexpr uintptr_t kOffsetName  = 0x18; // FName NamePrivate (8 bytes)
    constexpr uintptr_t kOffsetOuter = 0x20; // UObject* OuterPrivate

    namespace
    {
        enum Slot : int
        {
            kSlotFindFunctionByName = 0,
            kSlotImplementsInterface,
            kSlotGetComponentsByInterface,
            kSlotForEachAttachedActors,
            kSlotFindComponentByClass,
            kSlotGetQuadTreeAtLocation,
            kSlotTickComponent,
            kSlotForEachComponentInternal,
            kSlotWorldTick,
            kSlotMemoryMalloc,
            kSlotCount
        };

        // Hooks that are installed. The rest are only prologue-verified (and FMemory::Malloc
        // is kept as a resolved call target).
        constexpr bool kHookable[kSlotCount] = {
            true,  // UClass::FindFunctionByName            (cached)
            true,  // UClass::ImplementsInterface           (counted only)
            true,  // AActor::GetComponentsByInterface      (cached, per frame)
            true,  // AActor::ForEachAttachedActors         (cached, per frame)
            true,  // AActor::FindComponentByClass          (cached, per frame)
            false, // USLLandscapeComponent::GetQuadTreeAtLocation  (5-9 M calls/s: never instrument)
            false, // USLLandscapeComponent::TickComponent
            false, // AActor::ForEachComponent_Internal<UVehicleWheelBase>
            true,  // UWorld::Tick                          (frame counter, not measured)
            false, // FMemory::Malloc                       (resolved for allocations)
        };

        struct SlotCounters
        {
            uint64_t calls{};
            uint64_t orig{};
            uint64_t hits{};
            uint64_t sampled_cycles{};
            uint64_t sampled_calls{};
        };

        constexpr uint32_t kFindFnSlots    = 1024; // (UClass*, FName, includeSuper) -> UFunction*
        constexpr uint32_t kComponentSlots = 512;  // (actor, class) -> UActorComponent*  [per frame]
        constexpr uint32_t kCompListSlots  = 128;  // (actor, iface) -> component list   [per frame]
        constexpr uint32_t kActorListSlots = 64;   // actor -> attached actors           [per frame]
        constexpr uint32_t kCompListCap    = 16;
        constexpr uint32_t kActorListCap   = 24;
        constexpr uint32_t kCallerSlots    = 64; // per-thread caller histogram size

        struct ThreadCache
        {
            // registry (guarded by g_cache_lock; only touched when the block is created)
            ThreadCache* next{};

            struct FindFn
            {
                uintptr_t self{};
                uint64_t name{};
                void* result{};
                uint32_t epoch{};
                uint32_t include_super{};
            };
            struct Component
            {
                uintptr_t actor{};
                uintptr_t cls{};
                void* result{};
                uint64_t frame{};
            };
            struct CompList
            {
                uintptr_t actor{};
                uintptr_t iface{};
                uint64_t frame{};
                uint32_t count{};
                uint32_t valid{};
                void* items[kCompListCap]{};
            };
            struct ActorList
            {
                uintptr_t actor{};
                uint64_t frame{};
                uint32_t count{};
                uint32_t valid{};
                void* items[kActorListCap]{};
            };

            FindFn findfn[kFindFnSlots]{};
            Component components[kComponentSlots]{};
            CompList compLists[kCompListSlots]{};
            ActorList actorLists[kActorListSlots]{};

            SlotCounters counters[kSlotCount]{};
            uint64_t sample_seq[kSlotCount]{};

            // return-address histogram (1-in-256 sampled calls): names the caller
            // of each hooked function, e.g. the Blueprint that polls FindComponentByClass
            struct CallerEntry
            {
                uint64_t rva{};
                uint32_t slot{};
                uint32_t count{};
            };
            CallerEntry callers[kCallerSlots]{};
        };

        struct TargetState
        {
            void* addr{};
            void* orig{};
            bool created{};
        };

        TargetState g_t[kSlotCount];

        std::atomic<bool> g_enabled{false};
        std::atomic<bool> g_cache_functions{false};
        std::atomic<bool> g_cache_components{false};
        std::atomic<bool> g_cache_attached{false};
        std::atomic<uint64_t> g_frame{0};
        std::atomic<uint32_t> g_epoch{1};
        std::atomic<uintptr_t> g_world{0};
        std::atomic<int> g_enabled_state{0};

        // per-thread cache blocks
        DWORD g_tls_index = TLS_OUT_OF_INDEXES;
        SRWLOCK g_cache_lock = SRWLOCK_INIT;
        ThreadCache* g_cache_list = nullptr;

        double g_tsc_per_us = 3000.0;
        int g_installed = 0;
        uintptr_t g_module_base = 0;

        using FnMalloc = void* (*)(size_t, uint32_t);
        FnMalloc g_fmalloc = nullptr;

        inline uint64_t mix64(uint64_t x)
        {
            x ^= x >> 33;
            x *= 0xff51afd7ed558ccdULL;
            x ^= x >> 33;
            x *= 0xc4ceb9fe1a85ec53ULL;
            return x ^ (x >> 33);
        }

        inline uint32_t hash_pair(uint64_t a, uint64_t b)
        {
            return static_cast<uint32_t>(mix64(a ^ (mix64(b) * 0x9E3779B97F4A7C15ULL)));
        }

        ThreadCache* get_cache()
        {
            if (g_tls_index == TLS_OUT_OF_INDEXES)
            {
                return nullptr;
            }
            auto* cache = static_cast<ThreadCache*>(TlsGetValue(g_tls_index));
            if (!cache)
            {
                cache = static_cast<ThreadCache*>(HeapAlloc(GetProcessHeap(), HEAP_ZERO_MEMORY, sizeof(ThreadCache)));
                if (!cache)
                {
                    return nullptr;
                }
                TlsSetValue(g_tls_index, cache);
                AcquireSRWLockExclusive(&g_cache_lock);
                cache->next = g_cache_list;
                g_cache_list = cache;
                ReleaseSRWLockExclusive(&g_cache_lock);
            }
            return cache;
        }

        // --- sampled timing (1 call in 256) -------------------------------------
        inline bool should_sample(ThreadCache* cache, int slot, uint64_t& seq)
        {
            seq = ++cache->sample_seq[slot];
            return (seq & 0xFF) == 0;
        }

        inline void note_orig(ThreadCache* cache, int slot, uint64_t cycles, bool sampled)
        {
            SlotCounters& c = cache->counters[slot];
            ++c.calls;
            ++c.orig;
            if (sampled)
            {
                c.sampled_cycles += cycles;
                ++c.sampled_calls;
            }
        }

        inline void note_hit(ThreadCache* cache, int slot)
        {
            SlotCounters& c = cache->counters[slot];
            ++c.calls;
            ++c.hits;
        }

        inline void note_plain(ThreadCache* cache, int slot)
        {
            if (cache)
            {
                ++cache->counters[slot].calls;
            }
        }

        // Record the return address of a sampled call: names the direct caller
        // (must be called with _ReturnAddress() taken inside the detour itself).
        inline void record_caller(ThreadCache* cache, int slot, uint64_t rva)
        {
            uint32_t idx = static_cast<uint32_t>(mix64(rva ^ (static_cast<uint64_t>(slot) << 56))) & (kCallerSlots - 1);
            for (uint32_t i = 0; i < kCallerSlots; ++i)
            {
                ThreadCache::CallerEntry& e = cache->callers[(idx + i) & (kCallerSlots - 1)];
                if (e.count == 0)
                {
                    e.rva = rva;
                    e.slot = static_cast<uint32_t>(slot);
                    e.count = 1;
                    return;
                }
                if (e.rva == rva && e.slot == static_cast<uint32_t>(slot))
                {
                    ++e.count;
                    return;
                }
            }
            // table full: drop (the window reset keeps it small in practice)
        }

        inline void note_caller(ThreadCache* cache, int slot, const void* ret)
        {
            if (g_module_base != 0 && ret)
            {
                const uint64_t rva = static_cast<uint64_t>(reinterpret_cast<uintptr_t>(ret) - g_module_base);
                if (rva < 0x08000000ULL)
                {
                    record_caller(cache, slot, rva);
                }
            }
        }

        template <typename Fn>
        inline Fn orig_fn(int slot)
        {
            return reinterpret_cast<Fn>(g_t[slot].orig);
        }

        // -------------------------------------------------------------------------
        // function pointers / ABI
        // -------------------------------------------------------------------------
        using FnFindFunctionByName = void* (*)(void*, uint64_t, uint32_t);
        using FnImplementsInterface = bool (*)(void*, void*);
        using FnGetComponentsByInterface = void* (*)(void*, void*, void*);
        using FnForEachAttachedActors = void (*)(void*, void*);
        using FnFindComponentByClass = void* (*)(void*, void*);
        using FnWorldTick = void (*)(void*, int, float);

        // TArray<UActorComponent*> layout in this build
        struct RawArray
        {
            void* data;
            int32_t num;
            int32_t max;
        };

        // TFunctionRef<bool(AActor*)> layout as used by AActor::ForEachAttachedActors:
        //   [0] invoke(ctx, &actor_slot) -> bool (true = stop iterating)
        //   [8] ctx
        struct FunctionRef
        {
            bool (*invoke)(void* ctx, void* const* actor_slot);
            void* ctx;
        };

        // -------------------------------------------------------------------------
        // UClass::FindFunctionByName(FName, EIncludeSuperFlag) -> UFunction*
        // -------------------------------------------------------------------------
        void* Detour_FindFunctionByName(void* self, uint64_t name, uint32_t include_super)
        {
            const auto orig = orig_fn<FnFindFunctionByName>(kSlotFindFunctionByName);
            ThreadCache* cache = get_cache();
            if (!g_cache_functions.load(std::memory_order_relaxed) || !cache)
            {
                note_plain(cache, kSlotFindFunctionByName);
                return orig(self, name, include_super);
            }

            const uint32_t epoch = g_epoch.load(std::memory_order_relaxed);
            const uint32_t idx = hash_pair(reinterpret_cast<uintptr_t>(self), name ^ (static_cast<uint64_t>(include_super) << 61)) & (kFindFnSlots - 1);
            ThreadCache::FindFn& s = cache->findfn[idx];

            if (s.result && s.self == reinterpret_cast<uintptr_t>(self) && s.name == name &&
                s.include_super == include_super && s.epoch == epoch &&
                *reinterpret_cast<const uint64_t*>(static_cast<const char*>(s.result) + kOffsetName) == name)
            {
                note_hit(cache, kSlotFindFunctionByName);
                return s.result;
            }

            uint64_t seq = 0;
            const bool sampled = should_sample(cache, kSlotFindFunctionByName, seq);
            if (sampled)
            {
                note_caller(cache, kSlotFindFunctionByName, _ReturnAddress());
            }
            const uint64_t t0 = sampled ? __rdtsc() : 0;
            void* const result = orig(self, name, include_super);
            note_orig(cache, kSlotFindFunctionByName, sampled ? (__rdtsc() - t0) : 0, sampled);

            // positive results only: a miss can be transient while a Blueprint class loads
            if (result)
            {
                s.self = reinterpret_cast<uintptr_t>(self);
                s.name = name;
                s.result = result;
                s.epoch = epoch;
                s.include_super = include_super;
            }
            return result;
        }

        // -------------------------------------------------------------------------
        // UClass::ImplementsInterface(const UClass*) -> bool
        // Measured only: a positive hit cannot be validated cheaply, and the call is
        // mostly made from GetComponentsByInterface which we already cache.
        // -------------------------------------------------------------------------
        bool Detour_ImplementsInterface(void* self, void* other)
        {
            const auto orig = orig_fn<FnImplementsInterface>(kSlotImplementsInterface);
            ThreadCache* cache = get_cache();
            uint64_t seq = 0;
            const bool sampled = cache && should_sample(cache, kSlotImplementsInterface, seq);
            if (sampled)
            {
                note_caller(cache, kSlotImplementsInterface, _ReturnAddress());
            }
            const uint64_t t0 = sampled ? __rdtsc() : 0;
            const bool result = orig(self, other);
            if (cache)
            {
                note_orig(cache, kSlotImplementsInterface, sampled ? (__rdtsc() - t0) : 0, sampled);
            }
            return result;
        }

        // -------------------------------------------------------------------------
        // AActor::FindComponentByClass(TSubclassOf<UActorComponent>) -> UActorComponent*
        // -------------------------------------------------------------------------
        void* Detour_FindComponentByClass(void* self, void* component_class)
        {
            const auto orig = orig_fn<FnFindComponentByClass>(kSlotFindComponentByClass);
            ThreadCache* cache = get_cache();
            const uint64_t frame = g_frame.load(std::memory_order_relaxed);
            if (!g_cache_components.load(std::memory_order_relaxed) || !cache || frame == 0)
            {
                note_plain(cache, kSlotFindComponentByClass);
                return orig(self, component_class);
            }

            const uint32_t idx = hash_pair(reinterpret_cast<uintptr_t>(self), reinterpret_cast<uintptr_t>(component_class)) & (kComponentSlots - 1);
            ThreadCache::Component& s = cache->components[idx];

            if (s.result && s.frame == frame && s.actor == reinterpret_cast<uintptr_t>(self) &&
                s.cls == reinterpret_cast<uintptr_t>(component_class) &&
                *reinterpret_cast<const uintptr_t*>(static_cast<const char*>(s.result) + kOffsetOuter) == reinterpret_cast<uintptr_t>(self))
            {
                note_hit(cache, kSlotFindComponentByClass);
                return s.result;
            }

            uint64_t seq = 0;
            const bool sampled = should_sample(cache, kSlotFindComponentByClass, seq);
            if (sampled)
            {
                note_caller(cache, kSlotFindComponentByClass, _ReturnAddress());
            }
            const uint64_t t0 = sampled ? __rdtsc() : 0;
            void* const result = orig(self, component_class);
            note_orig(cache, kSlotFindComponentByClass, sampled ? (__rdtsc() - t0) : 0, sampled);

            if (result)
            {
                s.actor = reinterpret_cast<uintptr_t>(self);
                s.cls = reinterpret_cast<uintptr_t>(component_class);
                s.result = result;
                s.frame = frame;
            }
            return result;
        }

        // -------------------------------------------------------------------------
        // AActor::GetComponentsByInterface(TSubclassOf<UInterface>) -> TArray<UActorComponent*>
        // retbuf is passed in RDX (hidden return pointer); the function returns the retbuf pointer.
        // -------------------------------------------------------------------------
        void* Detour_GetComponentsByInterface(void* self, void* out_array, void* iface_class)
        {
            const auto orig = orig_fn<FnGetComponentsByInterface>(kSlotGetComponentsByInterface);
            ThreadCache* cache = get_cache();
            const uint64_t frame = g_frame.load(std::memory_order_relaxed);
            if (!g_cache_components.load(std::memory_order_relaxed) || !cache || frame == 0 ||
                !self || !out_array || !iface_class)
            {
                note_plain(cache, kSlotGetComponentsByInterface);
                return orig(self, out_array, iface_class);
            }

            const uint32_t idx = hash_pair(reinterpret_cast<uintptr_t>(self), reinterpret_cast<uintptr_t>(iface_class)) & (kCompListSlots - 1);
            ThreadCache::CompList& s = cache->compLists[idx];

            if (s.valid && s.frame == frame && s.actor == reinterpret_cast<uintptr_t>(self) &&
                s.iface == reinterpret_cast<uintptr_t>(iface_class))
            {
                bool owned = true;
                for (uint32_t i = 0; i < s.count; ++i)
                {
                    void* p = s.items[i];
                    if (!p || *reinterpret_cast<const uintptr_t*>(static_cast<const char*>(p) + kOffsetOuter) != reinterpret_cast<uintptr_t>(self))
                    {
                        owned = false;
                        break;
                    }
                }
                if (owned)
                {
                    RawArray* out = static_cast<RawArray*>(out_array);
                    if (s.count == 0)
                    {
                        out->data = nullptr;
                        out->num = 0;
                        out->max = 0;
                        note_hit(cache, kSlotGetComponentsByInterface);
                        return out_array;
                    }
                    if (g_fmalloc)
                    {
                        void* mem = g_fmalloc(static_cast<size_t>(s.count) * sizeof(void*), 8);
                        if (mem)
                        {
                            memcpy(mem, s.items, static_cast<size_t>(s.count) * sizeof(void*));
                            out->data = mem;
                            out->num = static_cast<int32_t>(s.count);
                            out->max = static_cast<int32_t>(s.count);
                            note_hit(cache, kSlotGetComponentsByInterface);
                            return out_array;
                        }
                    }
                }
                s.valid = 0; // stale entry: recompute
            }

            uint64_t seq = 0;
            const bool sampled = should_sample(cache, kSlotGetComponentsByInterface, seq);
            if (sampled)
            {
                note_caller(cache, kSlotGetComponentsByInterface, _ReturnAddress());
            }
            const uint64_t t0 = sampled ? __rdtsc() : 0;
            void* const result = orig(self, out_array, iface_class);
            note_orig(cache, kSlotGetComponentsByInterface, sampled ? (__rdtsc() - t0) : 0, sampled);

            const RawArray* out = static_cast<const RawArray*>(out_array);
            if (out->num >= 0 && out->num <= static_cast<int32_t>(kCompListCap))
            {
                const uint32_t count = static_cast<uint32_t>(out->num);
                if (count == 0 || out->data)
                {
                    s.actor = reinterpret_cast<uintptr_t>(self);
                    s.iface = reinterpret_cast<uintptr_t>(iface_class);
                    s.frame = frame;
                    s.count = count;
                    for (uint32_t i = 0; i < count; ++i)
                    {
                        s.items[i] = static_cast<void**>(out->data)[i];
                    }
                    s.valid = 1;
                }
            }
            return result;
        }

        // -------------------------------------------------------------------------
        // AActor::ForEachAttachedActors(TFunctionRef<bool(AActor*)>)
        // The first call in a frame records the attached-actor list while forwarding to
        // the caller's callback; later calls in the same frame replay the list.
        // The recording buffer is on the stack so that a recursive call made from inside
        // the original (it descends into children) can never overwrite the outer list.
        // -------------------------------------------------------------------------
        struct Recorder
        {
            FunctionRef* user;
            void* items[kActorListCap];
            uint32_t count;
            bool overflow;
        };

        bool RecordingInvoke(void* ctx, void* const* actor_slot)
        {
            auto* r = static_cast<Recorder*>(ctx);
            if (r->count < kActorListCap)
            {
                r->items[r->count++] = *actor_slot;
            }
            else
            {
                r->overflow = true;
            }
            return r->user->invoke(r->user->ctx, actor_slot);
        }

        void Detour_ForEachAttachedActors(void* self, void* fn_ref)
        {
            const auto orig = orig_fn<FnForEachAttachedActors>(kSlotForEachAttachedActors);
            ThreadCache* cache = get_cache();
            const uint64_t frame = g_frame.load(std::memory_order_relaxed);
            if (!g_cache_attached.load(std::memory_order_relaxed) || !cache || frame == 0 || !fn_ref)
            {
                note_plain(cache, kSlotForEachAttachedActors);
                orig(self, fn_ref);
                return;
            }

            auto* ref = static_cast<FunctionRef*>(fn_ref);
            const uint32_t idx = static_cast<uint32_t>(mix64(reinterpret_cast<uintptr_t>(self))) & (kActorListSlots - 1);

            {
                ThreadCache::ActorList& s = cache->actorLists[idx];
                if (s.valid && s.frame == frame && s.actor == reinterpret_cast<uintptr_t>(self))
                {
                    // copy first: the callback may re-enter this function (a colliding key
                    // would rewrite the slot while we iterate)
                    void* items[kActorListCap];
                    const uint32_t count = s.count;
                    if (count > 0)
                    {
                        memcpy(items, s.items, static_cast<size_t>(count) * sizeof(void*));
                    }
                    note_hit(cache, kSlotForEachAttachedActors);
                    for (uint32_t i = 0; i < count; ++i)
                    {
                        void* actor = items[i];
                        if (ref->invoke(ref->ctx, &actor))
                        {
                            break;
                        }
                    }
                    return;
                }
            }

            // record while forwarding the callback to the real caller
            const bool sampled = ((cache->sample_seq[kSlotForEachAttachedActors]++ & 0xFF) == 0);
            if (sampled)
            {
                note_caller(cache, kSlotForEachAttachedActors, _ReturnAddress());
            }
            Recorder rec{};
            rec.user = ref;
            FunctionRef local{&RecordingInvoke, &rec};

            const uint64_t t0 = sampled ? __rdtsc() : 0;
            orig(self, &local);
            note_orig(cache, kSlotForEachAttachedActors, sampled ? (__rdtsc() - t0) : 0, sampled);

            // publish the snapshot only when the whole list fit: an incomplete list would
            // hide attached actors from the later calls in this frame
            if (!rec.overflow)
            {
                ThreadCache::ActorList& s = cache->actorLists[idx];
                s.actor = reinterpret_cast<uintptr_t>(self);
                s.frame = frame;
                s.count = rec.count;
                if (rec.count > 0)
                {
                    memcpy(s.items, rec.items, static_cast<size_t>(rec.count) * sizeof(void*));
                }
                s.valid = 1;
            }
        }

        // -------------------------------------------------------------------------
        // UWorld::Tick(ELevelTick, float) - frame boundary + world change detection
        // -------------------------------------------------------------------------
        void Detour_WorldTick(void* self, int tick_type, float delta_seconds)
        {
            const uintptr_t world = reinterpret_cast<uintptr_t>(self);
            if (g_world.load(std::memory_order_relaxed) != world)
            {
                if (g_world.exchange(world, std::memory_order_relaxed) != 0)
                {
                    g_epoch.fetch_add(1, std::memory_order_relaxed); // world changed: drop class-level caches
                }
            }
            g_frame.fetch_add(1, std::memory_order_relaxed);
            orig_fn<FnWorldTick>(kSlotWorldTick)(self, tick_type, delta_seconds);
        }

        void* const kDetours[kSlotCount] = {
            reinterpret_cast<void*>(&Detour_FindFunctionByName),
            reinterpret_cast<void*>(&Detour_ImplementsInterface),
            reinterpret_cast<void*>(&Detour_GetComponentsByInterface),
            reinterpret_cast<void*>(&Detour_ForEachAttachedActors),
            reinterpret_cast<void*>(&Detour_FindComponentByClass),
            nullptr,
            nullptr,
            nullptr,
            reinterpret_cast<void*>(&Detour_WorldTick),
            nullptr,
        };

        bool range_is_readable(const void* p, size_t n)
        {
            MEMORY_BASIC_INFORMATION mbi{};
            if (VirtualQuery(p, &mbi, sizeof(mbi)) == 0 || mbi.State != MEM_COMMIT)
            {
                return false;
            }
            switch (mbi.Protect & 0xFF)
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
            const uintptr_t start = reinterpret_cast<uintptr_t>(p);
            const uintptr_t end = reinterpret_cast<uintptr_t>(mbi.BaseAddress) + mbi.RegionSize;
            return start + n <= end;
        }

        size_t module_image_size(void* module_base)
        {
            if (!range_is_readable(module_base, 0x100))
            {
                return 0;
            }
            const auto* bytes = static_cast<const uint8_t*>(module_base);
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
        log_printf("TSC calibrated: %.3f cycles/us", g_tsc_per_us);
    }

    int hooks_install(void* module_base)
    {
        const MH_STATUS init = MH_Initialize();
        if (init != MH_OK && init != MH_ERROR_ALREADY_INITIALIZED)
        {
            log_printf("MH_Initialize failed (%d) - native hooks disabled", static_cast<int>(init));
            return 0;
        }

        if (g_tls_index == TLS_OUT_OF_INDEXES)
        {
            g_tls_index = TlsAlloc();
            if (g_tls_index == TLS_OUT_OF_INDEXES)
            {
                log_printf("TlsAlloc failed (%lu)", GetLastError());
                return 0;
            }
        }

        const size_t image_size = module_image_size(module_base);
        g_module_base = reinterpret_cast<uintptr_t>(module_base);
        log_printf("module base 0x%p, SizeOfImage 0x%zX", module_base, image_size);

        int created = 0;
        for (int i = 0; i < kSlotCount; ++i)
        {
            const TargetSpec& spec = kTargets[i];
            TargetState& t = g_t[i];
            t.addr = reinterpret_cast<void*>(reinterpret_cast<uintptr_t>(module_base) + spec.rva);

            if (image_size == 0 || static_cast<size_t>(spec.rva) + sizeof(spec.prologue) > image_size)
            {
                log_printf("SKIP %-52s @+0x%08X outside the module image (%zX bytes) - not the game?", spec.name, spec.rva, image_size);
                continue;
            }
            if (!range_is_readable(t.addr, sizeof(spec.prologue)))
            {
                log_printf("SKIP %-52s @+0x%08X not readable", spec.name, spec.rva);
                continue;
            }
            if (memcmp(t.addr, spec.prologue, sizeof(spec.prologue)) != 0)
            {
                const auto* live = static_cast<const uint8_t*>(t.addr);
                log_printf("SKIP %-52s @+0x%08X prologue mismatch (game updated?): live %02X %02X %02X %02X %02X %02X %02X %02X",
                           spec.name, spec.rva, live[0], live[1], live[2], live[3], live[4], live[5], live[6], live[7]);
                continue;
            }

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

        g_fmalloc = reinterpret_cast<FnMalloc>(g_t[kSlotMemoryMalloc].addr);
        g_installed = created;
        log_printf("hooks installed: %d (FMemory::Malloc at 0x%p)", created, reinterpret_cast<void*>(g_fmalloc));
        return created;
    }

    void hooks_set_enabled(bool enabled)
    {
        for (int i = 0; i < kSlotCount; ++i)
        {
            if (!g_t[i].created)
            {
                continue;
            }
            const MH_STATUS st = enabled ? MH_EnableHook(g_t[i].addr) : MH_DisableHook(g_t[i].addr);
            if (st != MH_OK)
            {
                log_printf("%s hook %s failed (%d)", enabled ? "enable" : "disable", kTargets[i].name, static_cast<int>(st));
            }
        }
        g_enabled_state.store(enabled ? 1 : 0, std::memory_order_relaxed);
        g_enabled.store(enabled, std::memory_order_relaxed);
        log_printf("hooks %s", enabled ? "ENABLED" : "disabled");
    }

    bool hooks_are_enabled()
    {
        return g_enabled_state.load(std::memory_order_relaxed) != 0;
    }

    void hooks_set_config(const NativeConfig& cfg)
    {
        const bool on = cfg.enabled && !cfg.observe_only;
        g_cache_functions.store(on && cfg.cache_functions, std::memory_order_relaxed);
        g_cache_components.store(on && cfg.cache_components, std::memory_order_relaxed);
        g_cache_attached.store(on && cfg.cache_attached, std::memory_order_relaxed);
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
            log_printf("stats: window since last report; avg from 1-in-256 sampled calls; total = avg x orig");
            logged_header = true;
        }

        SlotCounters sum[kSlotCount]{};
        AcquireSRWLockShared(&g_cache_lock);
        for (ThreadCache* c = g_cache_list; c; c = c->next)
        {
            for (int i = 0; i < kSlotCount; ++i)
            {
                sum[i].calls += c->counters[i].calls;
                sum[i].orig += c->counters[i].orig;
                sum[i].hits += c->counters[i].hits;
                sum[i].sampled_cycles += c->counters[i].sampled_cycles;
                sum[i].sampled_calls += c->counters[i].sampled_calls;
                c->counters[i] = SlotCounters{};
            }
        }
        ReleaseSRWLockShared(&g_cache_lock);

        for (int i = 0; i < kSlotCount; ++i)
        {
            if (!g_t[i].created || sum[i].calls == 0)
            {
                continue;
            }
            const double hit_pct = 100.0 * static_cast<double>(sum[i].hits) / static_cast<double>(sum[i].calls);
            if (sum[i].sampled_calls > 0)
            {
                const double avg_us = (static_cast<double>(sum[i].sampled_cycles) / static_cast<double>(sum[i].sampled_calls)) / g_tsc_per_us;
                const double total_ms = avg_us * static_cast<double>(sum[i].orig) / 1000.0;
                log_printf("  %-46s calls=%9llu (%7.0f/s) hits=%9llu (%5.1f%%) orig=%9llu avg=%6.2f us total=%8.2f ms",
                           kTargets[i].name,
                           static_cast<unsigned long long>(sum[i].calls), sum[i].calls / (seconds > 0.0 ? seconds : 1.0),
                           static_cast<unsigned long long>(sum[i].hits), hit_pct,
                           static_cast<unsigned long long>(sum[i].orig), avg_us, total_ms);
            }
            else
            {
                log_printf("  %-46s calls=%9llu (%7.0f/s) hits=%9llu (%5.1f%%) orig=%9llu",
                           kTargets[i].name,
                           static_cast<unsigned long long>(sum[i].calls), sum[i].calls / (seconds > 0.0 ? seconds : 1.0),
                           static_cast<unsigned long long>(sum[i].hits), hit_pct,
                           static_cast<unsigned long long>(sum[i].orig));
            }
        }

        // caller histogram (1-in-256 sampled calls), aggregated across threads
        struct CallerAgg
        {
            uint64_t rva;
            uint32_t slot;
            uint32_t count;
        };
        static constexpr uint32_t kAggCallers = 32;
        CallerAgg agg[kSlotCount][kAggCallers]{};
        uint32_t agg_n[kSlotCount]{};

        AcquireSRWLockShared(&g_cache_lock);
        for (ThreadCache* c = g_cache_list; c; c = c->next)
        {
            for (uint32_t i = 0; i < kCallerSlots; ++i)
            {
                ThreadCache::CallerEntry& e = c->callers[i];
                if (e.count == 0)
                {
                    continue;
                }
                const uint32_t slot = e.slot < kSlotCount ? e.slot : 0;
                // linear search / insert into the per-slot aggregate
                bool merged = false;
                for (uint32_t k = 0; k < agg_n[slot]; ++k)
                {
                    if (agg[slot][k].rva == e.rva)
                    {
                        agg[slot][k].count += e.count;
                        merged = true;
                        break;
                    }
                }
                if (!merged && agg_n[slot] < kAggCallers)
                {
                    agg[slot][agg_n[slot]] = CallerAgg{e.rva, e.slot, e.count};
                    ++agg_n[slot];
                }
                e = ThreadCache::CallerEntry{};
            }
        }
        ReleaseSRWLockShared(&g_cache_lock);

        for (int i = 0; i < kSlotCount; ++i)
        {
            if (agg_n[i] == 0)
            {
                continue;
            }
            // sort descending by count (insertion sort, <= 32 entries)
            for (uint32_t a = 1; a < agg_n[i]; ++a)
            {
                CallerAgg v = agg[i][a];
                uint32_t b = a;
                while (b > 0 && agg[i][b - 1].count < v.count)
                {
                    agg[i][b] = agg[i][b - 1];
                    --b;
                }
                agg[i][b] = v;
            }
            log_printf("  callers of %s (sampled calls):", kTargets[i].name);
            const uint32_t show = agg_n[i] < 8 ? agg_n[i] : 8;
            for (uint32_t k = 0; k < show; ++k)
            {
                log_printf("      +0x%08llX  x%u", static_cast<unsigned long long>(agg[i][k].rva), agg[i][k].count);
            }
        }
    }

    void hooks_shutdown()
    {
        MH_DisableHook(MH_ALL_HOOKS);
        MH_Uninitialize();
        g_enabled_state.store(0, std::memory_order_relaxed);
        g_enabled.store(false, std::memory_order_relaxed);
    }

    int hooks_installed_count()
    {
        return g_installed;
    }
}
