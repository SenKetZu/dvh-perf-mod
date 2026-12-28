"""Compile-only Lua syntax check for the mod scripts (uses lupa's bundled Lua 5.4).

Usage:  .venv\\Scripts\\python.exe scripts\\lua_syntax_check.py [paths...]
Exit code 0 when every file compiles, 1 otherwise.
"""
import sys
from pathlib import Path

from lupa import LuaRuntime


def main(argv):
    default_dir = Path(__file__).resolve().parent.parent / "mods" / "DBHOptimizer" / "Scripts"
    targets = [Path(p) for p in argv[1:]] or sorted(default_dir.glob("*.lua"))
    lua = LuaRuntime(unpack_returned_tuples=True)
    failed = 0
    for path in targets:
        source = path.read_text(encoding="utf-8")
        try:
            lua.compile(source, name=str(path))
        except Exception as exc:  # LuaSyntaxError
            failed += 1
            print(f"FAIL {path.name}: {exc}")
        else:
            print(f"ok   {path.name}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
