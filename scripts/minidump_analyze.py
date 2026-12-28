"""Analyze a UE crash minidump: exception address, module+offset, registers and a
crude stack scan (return-address candidates resolved to module+offset).

Usage: .venv\\Scripts\\python.exe scripts\\minidump_analyze.py [path-to-dmp]
"""
import glob
import os
import struct
import sys
from pathlib import Path

from minidump.minidumpfile import MinidumpFile

# Win64 CONTEXT register offsets (from winnt.h)
CTX_OFFSETS = {
    "Rax": 0x78, "Rcx": 0x80, "Rdx": 0x88, "Rbx": 0x90, "Rsp": 0x98, "Rbp": 0xA0,
    "Rsi": 0xA8, "Rdi": 0xB0, "R8": 0xB8, "R9": 0xC0, "R10": 0xC8, "R11": 0xD0,
    "R12": 0xD8, "R13": 0xE0, "R14": 0xE8, "R15": 0xF0, "Rip": 0xF8,
}


def find_module(modules, addr):
    for base, end, short, full in modules:
        if base <= addr < end:
            return short, addr - base
    return None, None


def main(argv):
    if len(argv) > 1:
        dmp_path = Path(argv[1])
    else:
        cands = glob.glob(os.path.expandvars(r"%LOCALAPPDATA%\DriveBeyondHorizons\Saved\Crashes\*\UEMinidump.dmp"))
        dmp_path = max((Path(p) for p in cands), key=lambda p: p.stat().st_mtime)
    print("dump:", dmp_path)

    mf = MinidumpFile.parse(str(dmp_path))
    modules = [(m.baseaddress, m.baseaddress + m.size, Path(m.name).name, m.name) for m in mf.modules.modules]

    exc = mf.exception.exception_records[0]
    rec = exc.ExceptionRecord
    exc_addr = rec.ExceptionAddress
    mod, off = find_module(modules, exc_addr)
    print(f"exception code    : {rec.ExceptionCode}")
    if mod:
        print(f"exception address : 0x{exc_addr:X} -> {mod}+0x{off:X}")
    else:
        print(f"exception address : 0x{exc_addr:X} (no module)")
    if rec.ExceptionInformation and len(rec.ExceptionInformation) >= 2:
        op = rec.ExceptionInformation[0]
        tgt = rec.ExceptionInformation[1]
        print(f"fault             : read/write={op} target=0x{tgt:X}")
    print(f"exception thread  : {exc.ThreadId}")

    # raw CONTEXT from file
    ctx_loc = exc.ThreadContext
    regs = {}
    with open(dmp_path, "rb") as f:
        f.seek(ctx_loc.Rva)
        raw = f.read(min(ctx_loc.DataSize, 0x400))
    for name, o in CTX_OFFSETS.items():
        if o + 8 <= len(raw):
            regs[name] = struct.unpack_from("<Q", raw, o)[0]

    for name in ("Rip", "Rsp", "Rbp", "Rax", "Rcx", "Rdx", "Rbx", "Rsi", "Rdi", "R8", "R9", "R10"):
        v = regs.get(name, 0)
        m, o = find_module(modules, v)
        extra = f"  ({m}+0x{o:X})" if m else ""
        print(f"  {name:3s} = 0x{v:016X}{extra}")

    # stack scan: read memory around RSP
    rsp = regs.get("Rsp")
    segs = mf.memory_segments_64.memory_segments if mf.memory_segments_64 else []

    def read_mem(addr, size):
        for s in segs:
            if s.start_virtual_address <= addr < s.end_virtual_address:
                avail = min(size, s.end_virtual_address - addr)
                with open(dmp_path, "rb") as f:
                    f.seek(s.start_file_address + (addr - s.start_virtual_address))
                    return f.read(avail)
        return None

    print("\n-- stack scan (candidate return addresses, first 60) --")
    if rsp and segs:
        buf = read_mem(rsp, 0x4000) or b""
        count = 0
        for i in range(0, len(buf) - 8, 8):
            v = struct.unpack_from("<Q", buf, i)[0]
            m, o = find_module(modules, v)
            if m and ("DriveBeyondHorizons" in m or "UE4SS" in m):
                print(f"  rsp+0x{i:04X}: {m}+0x{o:X}")
                count += 1
                if count >= 60:
                    break
    else:
        print("  no stack memory in dump")

    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
