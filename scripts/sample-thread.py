"""External sampling profiler for Drive Beyond Horizons (read-only, no injection).

Suspends a target thread briefly, reads its instruction pointer (RIP) with
GetThreadContext, resumes it, and repeats. Produces a histogram of RIP addresses
(module + RVA) that can be symbolised with llvm-symbolizer against the game's PDB.

Usage:
  python scripts/sample-thread.py --pid <pid> --tid <game thread tid> --seconds 10 --rate 1000
  python scripts/sample-thread.py --pid <pid> --all-threads --seconds 10

Uses only OpenThread / SuspendThread / GetThreadContext / ResumeThread, the same
mechanics as a debugger; no code is written into the process.
"""
import argparse
import ctypes
import ctypes.wintypes as wt
import json
import time
from collections import Counter
from pathlib import Path

THREAD_SUSPEND_RESUME = 0x0002
THREAD_GET_CONTEXT = 0x0008
THREAD_QUERY_INFORMATION = 0x0040
TH32CS_SNAPMODULE = 0x00000008
TH32CS_SNAPMODULE32 = 0x00000010
CONTEXT_AMD64 = 0x00100000
CONTEXT_CONTROL = CONTEXT_AMD64 | 0x1
CONTEXT_INTEGER = CONTEXT_AMD64 | 0x2
CONTEXT_FULL = CONTEXT_CONTROL | CONTEXT_INTEGER | (CONTEXT_AMD64 | 0x8)  # + FLOATING_POINT

k32 = ctypes.WinDLL("kernel32", use_last_error=True)


class MODULEENTRY32W(ctypes.Structure):
    _fields_ = [
        ("dwSize", wt.DWORD),
        ("th32ModuleID", wt.DWORD),
        ("th32ProcessID", wt.DWORD),
        ("GlblcntUsage", wt.DWORD),
        ("ProccntUsage", wt.DWORD),
        ("modBaseAddr", ctypes.POINTER(ctypes.c_byte)),
        ("modBaseSize", wt.DWORD),
        ("hModule", wt.HMODULE),
        ("szModule", wt.WCHAR * 256),
        ("szExePath", wt.WCHAR * 260),
    ]


k32.CreateToolhelp32Snapshot.restype = wt.HANDLE
k32.CreateToolhelp32Snapshot.argtypes = [wt.DWORD, wt.DWORD]
k32.Module32FirstW.argtypes = [wt.HANDLE, ctypes.POINTER(MODULEENTRY32W)]
k32.Module32NextW.argtypes = [wt.HANDLE, ctypes.POINTER(MODULEENTRY32W)]
k32.CloseHandle.argtypes = [wt.HANDLE]
k32.OpenThread.restype = wt.HANDLE
k32.OpenThread.argtypes = [wt.DWORD, wt.BOOL, wt.DWORD]
k32.SuspendThread.argtypes = [wt.HANDLE]
k32.ResumeThread.argtypes = [wt.HANDLE]
k32.GetThreadContext.argtypes = [wt.HANDLE, ctypes.c_void_p]
k32.OpenProcess.restype = wt.HANDLE
k32.OpenProcess.argtypes = [wt.DWORD, wt.BOOL, wt.DWORD]
k32.ReadProcessMemory.argtypes = [wt.HANDLE, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_size_t, ctypes.POINTER(ctypes.c_size_t)]
PROCESS_QUERY_INFORMATION = 0x0400
PROCESS_VM_READ = 0x0010


def enumerate_modules(pid):
    snap = k32.CreateToolhelp32Snapshot(TH32CS_SNAPMODULE | TH32CS_SNAPMODULE32, pid)
    if snap == wt.HANDLE(-1).value:
        raise OSError(f"CreateToolhelp32Snapshot failed: {ctypes.get_last_error()}")
    mods = []
    try:
        me = MODULEENTRY32W()
        me.dwSize = ctypes.sizeof(MODULEENTRY32W)
        ok = k32.Module32FirstW(snap, ctypes.byref(me))
        while ok:
            base = ctypes.cast(me.modBaseAddr, ctypes.c_void_p).value or 0
            mods.append({"name": me.szModule, "path": me.szExePath, "base": base, "size": me.modBaseSize})
            ok = k32.Module32NextW(snap, ctypes.byref(me))
    finally:
        k32.CloseHandle(snap)
    mods.sort(key=lambda m: m["base"])
    return mods


def module_for(mods, addr):
    # linear scan is fine for a few hundred modules; binary search could be used
    for m in mods:
        if m["base"] <= addr < m["base"] + m["size"]:
            return m
    return None


def sample_thread(tid, seconds, rate, hproc=None, stack_words=24):
    h = k32.OpenThread(THREAD_SUSPEND_RESUME | THREAD_GET_CONTEXT | THREAD_QUERY_INFORMATION, False, tid)
    if not h:
        raise OSError(f"OpenThread({tid}) failed: {ctypes.get_last_error()}")
    ctx = (ctypes.c_ubyte * 0x4D0)()  # CONTEXT for x64 is 1232 bytes
    ctx_addr = ctypes.addressof(ctx)
    ctypes.memmove(ctx_addr + 0x30, ctypes.byref(ctypes.c_uint32(CONTEXT_FULL)), 4)
    samples = []
    stack_buf = (ctypes.c_ubyte * (stack_words * 8))()
    period = 1.0 / rate
    start = time.perf_counter()
    next_t = start
    try:
        while True:
            now = time.perf_counter()
            if now - start >= seconds:
                break
            if now < next_t:
                time.sleep(0)
                continue
            next_t += period
            k32.SuspendThread(h)
            ok = k32.GetThreadContext(h, ctx_addr)
            rip = int.from_bytes(ctx[0xF8:0x100], "little") if ok else 0
            rsp = int.from_bytes(ctx[0x98:0xA0], "little") if ok else 0
            stack = ()
            if ok and hproc and rsp:
                got = ctypes.c_size_t(0)
                if k32.ReadProcessMemory(hproc, ctypes.c_void_p(rsp), stack_buf, len(stack_buf), ctypes.byref(got)) and got.value >= 8:
                    n = got.value // 8
                    stack = tuple(int.from_bytes(stack_buf[i * 8:(i + 1) * 8], "little") for i in range(n))
            k32.ResumeThread(h)
            if ok:
                samples.append((rip, stack))
    finally:
        k32.CloseHandle(h)
    return samples


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--pid", type=int, required=True)
    ap.add_argument("--tid", type=int, action="append", default=[])
    ap.add_argument("--all-threads", action="store_true")
    ap.add_argument("--seconds", type=float, default=10.0)
    ap.add_argument("--rate", type=int, default=1000)
    ap.add_argument("--out", default="sample_profile.json")
    args = ap.parse_args()

    mods = enumerate_modules(args.pid)
    print(f"modules: {len(mods)}")
    hproc = k32.OpenProcess(PROCESS_QUERY_INFORMATION | PROCESS_VM_READ, False, args.pid)
    if not hproc:
        print("warning: OpenProcess failed, no stack capture:", ctypes.get_last_error())
    exe_base = None
    exe_size = 0
    for m in mods:
        if m["name"].lower().startswith("drivebeyondhorizons"):
            exe_base = m["base"]
            exe_size = m["size"]
            break

    tids = args.tid
    if not tids:
        raise SystemExit("pass --tid <id> (repeatable)")

    def exe_rva(addr):
        if exe_base is not None and exe_base <= addr < exe_base + exe_size:
            return addr - exe_base
        return None

    result = {"pid": args.pid, "seconds": args.seconds, "threads": {}}
    for tid in tids:
        s = sample_thread(tid, args.seconds, args.rate, hproc)
        hist = Counter()
        chains = Counter()
        for rip, stack in s:
            m = module_for(mods, rip)
            if m:
                hist[(m["name"], rip - m["base"])] += 1
            else:
                hist[("<unknown>", rip)] += 1
            leaf = exe_rva(rip)
            if leaf is not None and stack:
                st = []
                for w in stack[:24]:
                    c = exe_rva(w)
                    if c is not None:
                        st.append(c)
                    if len(st) >= 6:
                        break
                chains[(leaf, tuple([leaf] + st))] += 1
        items = sorted(hist.items(), key=lambda kv: -kv[1])
        top_chains = sorted(chains.items(), key=lambda kv: -kv[1])
        result["threads"][str(tid)] = {
            "samples": len(s),
            "top": [{"module": k[0], "rva": k[1], "count": v} for k, v in items[:400]],
            "chains": [{"addrs": list(k[1]), "count": v} for k, v in top_chains[:400]],
        }
        print(f"thread {tid}: {len(s)} samples")
        for (mod, rva), cnt in items[:20]:
            print(f"  {cnt:6d}  {mod}+0x{rva:X}")
    if hproc:
        k32.CloseHandle(hproc)

    Path(args.out).write_text(json.dumps(result, indent=1), encoding="utf-8")
    print("wrote", args.out)


if __name__ == "__main__":
    main()
