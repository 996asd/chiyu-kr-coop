#!/usr/bin/env python3
"""KR-MP Unified LuaJIT Lint, Syntax & Unit Test Runner (Windows + Linux/macOS).

Runs:
  1. Static constitution & version linter (tools/lint_krmp.py), unless --no-lint.
  2. Full LuaJIT syntax check across client/UH.lua and all client/kr_mp/*.lua.
  3. Every tests/verify_*.lua suite inside a fresh LuaJIT state.

Backend auto-discovery:
  - Windows: prefers FL 8.2.0 lua51.dll (ctypes) or falls back to `luajit` on PATH.
  - Linux/macOS CI: uses `luajit` CLI subprocess (or explicit --lua-dll / KR_MP_LUA_DLL).

Usage:
  python tools/run_unit_tests.py
  python tools/run_unit_tests.py --no-lint
  python tools/run_unit_tests.py --filter proto_fuzz
  python tools/run_unit_tests.py --lua-dll D:\\FL8.2.0\\lua51.dll
  python tools/run_unit_tests.py --luajit /usr/bin/luajit
"""
import argparse
import ctypes
import glob
import os
import shutil
import subprocess
import sys


REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
REPO_POSIX = REPO_ROOT.replace("\\", "/")
IS_WINDOWS = sys.platform == "win32"

# Suites that inherently depend on Windows Win32 FFI or local FL 8.2.0 3GB assets
WINDOWS_FFI_ONLY_SUITES = {
    "verify_diagnostics_layer12.lua": "requires Windows Win32 CreateDirectoryW/GetFileAttributesW FFI",
}
LOCAL_FL_ASSETS_SUITES = {
    "verify_powers_tech.lua": r"D:\FL8.2.0\all\power_upgrades_6.lua",
}


def _configure_stdio():
    for stream in (sys.stdout, sys.stderr):
        if hasattr(stream, "reconfigure"):
            try:
                stream.reconfigure(encoding="utf-8", errors="replace")
            except Exception:
                pass


def find_lua_dll(explicit_path):
    candidates = []
    if explicit_path:
        candidates.append(explicit_path)
    env_dll = os.environ.get("KR_MP_LUA_DLL")
    if env_dll:
        candidates.append(env_dll)
    if IS_WINDOWS:
        candidates.extend([
            r"D:\FL8.2.0\lua51.dll",
            os.path.join(os.path.dirname(REPO_ROOT), "FL8.2.0", "lua51.dll"),
            os.path.join(REPO_ROOT, "game-sandbox", "lua51.dll"),
        ])
    for p in candidates:
        if p and os.path.isfile(p):
            return p
    return None


def find_luajit_bin(explicit_path):
    if explicit_path:
        if os.path.isfile(explicit_path):
            return explicit_path
        found = shutil.which(explicit_path)
        if found:
            return found
        return None
    env_bin = os.environ.get("KR_MP_LUAJIT")
    if env_bin:
        if os.path.isfile(env_bin):
            return env_bin
        found = shutil.which(env_bin)
        if found:
            return found
    return shutil.which("luajit")


def resolve_backend(lua_dll_arg, luajit_arg):
    """Return ('dll', path) or ('cli', path), or (None, None) if unavailable."""
    if luajit_arg:
        b = find_luajit_bin(luajit_arg)
        return ("cli", b) if b else (None, None)
    if lua_dll_arg:
        d = find_lua_dll(lua_dll_arg)
        return ("dll", d) if d else (None, None)

    if IS_WINDOWS:
        d = find_lua_dll("")
        if d:
            return ("dll", d)
        b = find_luajit_bin("")
        if b:
            return ("cli", b)
    else:
        b = find_luajit_bin("")
        if b:
            return ("cli", b)
        d = find_lua_dll("")
        if d:
            return ("dll", d)
    return (None, None)


def load_luajit_dll(dll_path):
    dll = ctypes.CDLL(dll_path)
    dll.luaL_newstate.restype = ctypes.c_void_p
    dll.luaL_openlibs.argtypes = [ctypes.c_void_p]
    dll.luaL_loadfile.argtypes = [ctypes.c_void_p, ctypes.c_char_p]
    dll.luaL_loadfile.restype = ctypes.c_int
    dll.lua_pcall.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_int, ctypes.c_int]
    dll.lua_pcall.restype = ctypes.c_int
    dll.lua_tolstring.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_void_p]
    dll.lua_tolstring.restype = ctypes.c_char_p
    dll.lua_close.argtypes = [ctypes.c_void_p]
    return dll


def run_lint_gate(skip_version_check):
    lint_script = os.path.join(REPO_ROOT, "tools", "lint_krmp.py")
    if not os.path.isfile(lint_script):
        print(f"[WARN] Lint script not found, skipping: {lint_script}")
        return True
    cmd = [sys.executable, lint_script]
    if skip_version_check:
        cmd.append("--skip-version-check")
    print("=== Running KR-MP Static Constitution Lint ===")
    sys.stdout.flush()
    res = subprocess.run(cmd, cwd=REPO_ROOT)
    return res.returncode == 0


def run_syntax_check_dll(dll, lua_files):
    L = dll.luaL_newstate()
    dll.luaL_openlibs(L)
    errs = 0
    for f in lua_files:
        rc = dll.luaL_loadfile(L, f.encode("utf-8"))
        if rc != 0:
            err = dll.lua_tolstring(L, -1, None)
            msg = err.decode("utf-8", errors="replace") if err else str(rc)
            print(f"[SYNTAX FAIL] {os.path.relpath(f, REPO_ROOT)}: {msg}")
            errs += 1
    dll.lua_close(L)
    print(f"LuaJIT syntax check: {len(lua_files) - errs}/{len(lua_files)} OK")
    return errs == 0


def run_syntax_check_cli(luajit_bin, lua_files):
    errs = 0
    for f in lua_files:
        res = subprocess.run(
            [luajit_bin, "-bl", f],
            cwd=REPO_ROOT,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
            text=True,
            encoding="utf-8",
            errors="replace",
        )
        if res.returncode != 0:
            msg = (res.stderr or "").strip() or f"exit {res.returncode}"
            print(f"[SYNTAX FAIL] {os.path.relpath(f, REPO_ROOT)}: {msg}")
            errs += 1
    print(f"LuaJIT syntax check: {len(lua_files) - errs}/{len(lua_files)} OK")
    return errs == 0


def skip_reason_for_suite(name):
    if not IS_WINDOWS and name in WINDOWS_FFI_ONLY_SUITES:
        return WINDOWS_FFI_ONLY_SUITES[name]
    if name in LOCAL_FL_ASSETS_SUITES:
        req_file = LOCAL_FL_ASSETS_SUITES[name]
        if not IS_WINDOWS or not os.path.isfile(req_file):
            return "requires Windows + local FL 8.2.0 game assets"
    return None


def build_lua_env(tmp_dir):
    env = os.environ.copy()
    env["KR_MP_REPO_ROOT"] = REPO_POSIX
    env["KR_MP_TEST_TMP"] = tmp_dir.replace("\\", "/")
    base_lp = f"{REPO_POSIX}/client/?.lua;{REPO_POSIX}/client/?/init.lua"
    existing_lp = env.get("LUA_PATH", "")
    env["LUA_PATH"] = f"{base_lp};{existing_lp}" if existing_lp else f"{base_lp};;"
    return env


def run_suites(backend_kind, backend_obj, filter_substr):
    tests_dir = os.path.join(REPO_ROOT, "tests")
    suites = sorted(glob.glob(os.path.join(tests_dir, "verify_*.lua")))
    if filter_substr:
        fl = filter_substr.lower()
        suites = [s for s in suites if fl in os.path.basename(s).lower()]
    if not suites:
        print(f"[ERROR] No matching test suites found under {tests_dir}")
        return False

    tmp_dir = os.path.join(tests_dir, ".tmp_run")
    shutil.rmtree(tmp_dir, ignore_errors=True)
    os.makedirs(tmp_dir, exist_ok=True)

    env = build_lua_env(tmp_dir)
    os.environ["KR_MP_REPO_ROOT"] = env["KR_MP_REPO_ROOT"]
    os.environ["KR_MP_TEST_TMP"] = env["KR_MP_TEST_TMP"]
    os.environ["LUA_PATH"] = env["LUA_PATH"]

    chat_tmp_dir = os.path.join(REPO_ROOT, "logs", "_test_chat_prefs")
    created_chat_dir = False

    passed = 0
    skipped = []
    failed = []
    try:
        for suite_path in suites:
            name = os.path.basename(suite_path)
            reason = skip_reason_for_suite(name)
            if reason:
                print(f"[SKIP] {name} ({reason})")
                skipped.append(name)
                continue

            if not IS_WINDOWS and name == "verify_chat.lua" and not os.path.isdir(chat_tmp_dir):
                os.makedirs(chat_tmp_dir, exist_ok=True)
                created_chat_dir = True

            print(f"--- Running {name} ---")
            sys.stdout.flush()

            if backend_kind == "dll":
                dll = backend_obj
                L = dll.luaL_newstate()
                dll.luaL_openlibs(L)
                rc = dll.luaL_loadfile(L, suite_path.encode("utf-8"))
                if rc != 0:
                    err = dll.lua_tolstring(L, -1, None)
                    msg = err.decode("utf-8", errors="replace") if err else str(rc)
                    print(f"[LOAD ERR] {name}: {msg}")
                    failed.append(name)
                else:
                    rc2 = dll.lua_pcall(L, 0, 0, 0)
                    if rc2 != 0:
                        err = dll.lua_tolstring(L, -1, None)
                        msg = err.decode("utf-8", errors="replace") if err else str(rc2)
                        print(f"[RUN ERR] {name}: {msg}")
                        failed.append(name)
                    else:
                        passed += 1
                dll.lua_close(L)
            else:
                res = subprocess.run([backend_obj, suite_path], cwd=REPO_ROOT, env=env)
                if res.returncode != 0:
                    print(f"[RUN ERR] {name}: exited with code {res.returncode}")
                    failed.append(name)
                else:
                    passed += 1
    finally:
        shutil.rmtree(tmp_dir, ignore_errors=True)
        if created_chat_dir:
            shutil.rmtree(chat_tmp_dir, ignore_errors=True)
            logs_dir = os.path.join(REPO_ROOT, "logs")
            try:
                if os.path.isdir(logs_dir) and not os.listdir(logs_dir):
                    os.rmdir(logs_dir)
            except OSError:
                pass
        strays = [
            os.path.join(REPO_ROOT, "kr_mp_prefs.json"),
            os.path.join(REPO_ROOT, "kr_mp_last_session.json"),
        ]
        if not IS_WINDOWS:
            strays.append(os.path.join(REPO_ROOT, "nul"))
        for stray in strays:
            if os.path.exists(stray):
                try:
                    os.remove(stray)
                except OSError:
                    pass

    ran = passed + len(failed)
    skip_note = f", {len(skipped)} SKIPPED" if skipped else ""
    print(f"\n=== KR-MP LUAJIT UNIT SUITES: {passed}/{ran} PASSED{skip_note} ===")
    if failed:
        print("FAILED SUITES:", ", ".join(failed))
        return False
    if ran == 0:
        print("[ERROR] Zero suites were executed.")
        return False
    return True


def main():
    _configure_stdio()
    parser = argparse.ArgumentParser(description="Run KR-MP static lint, LuaJIT syntax checks, and unit suites.")
    parser.add_argument("--lua-dll", default="", help="Path to FL 8.2.0 lua51.dll (ctypes backend)")
    parser.add_argument("--luajit", default="", help="Path to luajit binary (CLI subprocess backend)")
    parser.add_argument("--filter", default="", help="Substring filter for suite filenames")
    parser.add_argument("--no-lint", action="store_true", help="Skip tools/lint_krmp.py pre-check")
    parser.add_argument("--skip-version-check", action="store_true", help="Forward --skip-version-check to lint_krmp.py")
    args = parser.parse_args()

    os.chdir(REPO_ROOT)

    if not args.no_lint:
        if not run_lint_gate(args.skip_version_check):
            sys.exit(1)

    kind, path = resolve_backend(args.lua_dll, args.luajit)
    if not kind or not path:
        print(
            "[ERROR] Could not locate LuaJIT runtime "
            "(install `luajit`, pass --luajit/--lua-dll, or set KR_MP_LUAJIT / KR_MP_LUA_DLL)"
        )
        sys.exit(2)

    print(f"[LuaJIT Backend] {kind}: {path}")
    lua_files = sorted(
        [os.path.join(REPO_ROOT, "client", "UH.lua")]
        + glob.glob(os.path.join(REPO_ROOT, "client", "kr_mp", "*.lua"))
    )

    if kind == "dll":
        backend_obj = load_luajit_dll(path)
        ok_syn = run_syntax_check_dll(backend_obj, lua_files)
    else:
        backend_obj = path
        ok_syn = run_syntax_check_cli(backend_obj, lua_files)

    if not ok_syn:
        sys.exit(1)

    ok_suites = run_suites(kind, backend_obj, args.filter)
    sys.exit(0 if ok_suites else 1)


if __name__ == "__main__":
    main()
