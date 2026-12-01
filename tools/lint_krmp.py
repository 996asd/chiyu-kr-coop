#!/usr/bin/env python3
"""KR-MP Static Constitution & Quality Gate Linter (Zero External Dependencies).

Enforces AGENTS.md architectural invariants on Windows, Linux, and macOS:
  1. Module size guard on client/kr_mp/*.lua (>1000 lines FAIL, >950 lines WARN).
  2. Encoding guard across client/, server/, tools/, cloud_report/, tests/:
     - Valid UTF-8 everywhere
     - No UTF-8 BOM (exempts .ps1 since Windows PowerShell 5.1 requires BOM for CJK scripts)
     - No HarmonyOS-missing checkmark character (U+2713); use U+221A instead
  3. Determinism & anti-spaghetti checks:
     - No scattered legacy _kr_mp_*_wrapped markers in client/kr_mp/*.lua (exempt hooks.lua)
     - No unexempted math.random / os.clock / os.time / wall-clock / unsafe pairs in sim core
     - No dynamic loadstring / loadfile / dofile in proto.lua
  4. Single-source version & protocol consistency across proto.lua, version.json,
     manifest.json, and server/protocol.go (unless --skip-version-check).
  5. Optional full SHA-256 manifest verification for both files & assets (--check-manifest).

Usage:
  python tools/lint_krmp.py
  python tools/lint_krmp.py --skip-version-check
  python tools/lint_krmp.py --check-manifest
"""
import argparse
import hashlib
import json
import os
import pathlib
import re
import sys


REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent

FORBIDDEN_CHECKMARK = "\u2713"
MAX_LUA_LINES = 1000
WARN_LUA_LINES = 950

SCAN_DIRS = ("client", "server", "tools", "cloud_report", "tests")
SKIP_DIR_NAMES = {
    ".git",
    "__pycache__",
    ".tmp_run",
    ".ota_backup",
    ".ota_stage",
    "node_modules",
    "dist",
    "bin",
    ".android_tools",
}
TEXT_EXTS = {
    ".lua",
    ".go",
    ".py",
    ".js",
    ".mjs",
    ".cjs",
    ".json",
    ".ps1",
    ".sh",
    ".bat",
    ".md",
    ".txt",
    ".html",
    ".css",
    ".yml",
    ".yaml",
}

SIM_CORE_FILES = (
    "hooks_sim.lua",
    "hooks_determinism.lua",
    "hooks_perf.lua",
    "hooks_perf_sys.lua",
    "hooks_cross_arch.lua",
    "hooks_sim_compat.lua",
    "coop.lua",
    "commands.lua",
    "lockstep.lua",
    "state_hash.lua",
)
PURE_SIM_FILES = tuple(f for f in SIM_CORE_FILES if f != "lockstep.lua")
STRICT_ENTITY_ITER_FILES = (
    "hooks_sim.lua",
    "hooks_determinism.lua",
    "hooks_perf.lua",
    "hooks_perf_sys.lua",
    "hooks_cross_arch.lua",
    "hooks_sim_compat.lua",
    "state_hash.lua",
)

RE_ALLOW_COMMENT = re.compile(r"lint\s*:\s*(?:allow|ok)", re.IGNORECASE)
RE_LEGACY_WRAPPED = re.compile(r"\b_kr_mp_[A-Za-z0-9_]+_wrapped\b")
RE_MATH_RANDOM = re.compile(r"\bmath\.random(?:seed)?\b")
RE_OS_WALLCLOCK = re.compile(r"\bos\.(?:clock|time)\s*\(")
RE_LOVE_GETTIME = re.compile(r"\blove\.timer\.getTime\s*\(")
RE_SOCKET_GETTIME = re.compile(r"\bsocket\.gettime\s*\(")
RE_PAIRS_WAVES = re.compile(r"\bpairs\s*\(\s*store\.(?:waves_active|manual_wave_cos)\b")
RE_PAIRS_ENTITIES = re.compile(r"\bpairs\s*\(\s*store\.entities\b")
RE_PROTO_DYNAMIC_LOAD = re.compile(r"\b(?:loadstring|loadfile|dofile)\s*\(")


def _configure_stdio():
    for stream in (sys.stdout, sys.stderr):
        if hasattr(stream, "reconfigure"):
            try:
                stream.reconfigure(encoding="utf-8", errors="replace")
            except Exception:
                pass


def strip_lua_strings_and_comments(text):
    """Yield (line_no, code_only_str, has_allow_comment) for each Lua line.

    Correctly ignores Lua single-quoted/double-quoted strings, single-line -- comments,
    and block comments --[[ ... ]] / --[=[ ... ]=].
    """
    lines = text.splitlines()
    in_block_comment = False
    block_eq = ""
    for lineno, raw_line in enumerate(lines, 1):
        code_chars = []
        comment_parts = []
        i = 0
        n = len(raw_line)
        while i < n:
            if in_block_comment:
                close_tok = "]" + block_eq + "]"
                end_idx = raw_line.find(close_tok, i)
                if end_idx == -1:
                    comment_parts.append(raw_line[i:])
                    i = n
                else:
                    comment_parts.append(raw_line[i:end_idx])
                    i = end_idx + len(close_tok)
                    in_block_comment = False
                continue

            ch = raw_line[i]
            if ch == "-" and i + 1 < n and raw_line[i + 1] == "-":
                # Check for block comment --[=*[
                j = i + 2
                if j < n and raw_line[j] == "[":
                    k = j + 1
                    while k < n and raw_line[k] == "=":
                        k += 1
                    if k < n and raw_line[k] == "[":
                        in_block_comment = True
                        block_eq = "=" * (k - j - 1)
                        i = k + 1
                        continue
                comment_parts.append(raw_line[i + 2 :])
                break
            elif ch in ('"', "'"):
                quote = ch
                code_chars.append(" ")
                i += 1
                while i < n:
                    if raw_line[i] == "\\" and i + 1 < n:
                        i += 2
                        continue
                    if raw_line[i] == quote:
                        i += 1
                        break
                    i += 1
                continue
            else:
                code_chars.append(ch)
                i += 1

        code_str = "".join(code_chars)
        comment_str = " ".join(comment_parts)
        has_allow = bool(RE_ALLOW_COMMENT.search(comment_str))
        yield lineno, code_str, has_allow


def check_line_limits(root, errors, warnings):
    kr_mp_dir = root / "client" / "kr_mp"
    if not kr_mp_dir.is_dir():
        errors.append(f"[LINE_LIMIT] Missing directory: {kr_mp_dir}")
        return 0
    lua_files = sorted(kr_mp_dir.glob("*.lua"))
    for p in lua_files:
        raw = p.read_bytes()
        n_lines = len(raw.splitlines())
        rel = p.relative_to(root).as_posix()
        if n_lines > MAX_LUA_LINES:
            errors.append(f"[LINE_LIMIT] {rel}: {n_lines} lines (exceeds hard limit {MAX_LUA_LINES})")
        elif n_lines > WARN_LUA_LINES:
            warnings.append(f"[LINE_LIMIT] {rel}: {n_lines} lines (approaching limit {MAX_LUA_LINES})")
    return len(lua_files)


def check_encoding_and_glyphs(root, errors):
    scanned = 0
    for dirname in SCAN_DIRS:
        base = root / dirname
        if not base.is_dir():
            continue
        for dirpath, dirnames, filenames in os.walk(base):
            dirnames[:] = sorted(d for d in dirnames if d not in SKIP_DIR_NAMES)
            for fn in sorted(filenames):
                p = pathlib.Path(dirpath) / fn
                ext = p.suffix.lower()
                if ext not in TEXT_EXTS:
                    continue
                scanned += 1
                rel = p.relative_to(root).as_posix()
                raw = p.read_bytes()
                is_ps1 = ext == ".ps1"
                has_bom = raw.startswith(b"\xef\xbb\xbf")
                if has_bom and not is_ps1:
                    errors.append(f"[UTF8_BOM] {rel}: UTF-8 BOM is forbidden (save as UTF-8 without BOM)")
                try:
                    text = raw.decode("utf-8-sig" if (is_ps1 and has_bom) else "utf-8")
                except UnicodeDecodeError as exc:
                    errors.append(f"[UTF8_INVALID] {rel}: invalid UTF-8 ({exc})")
                    continue
                if FORBIDDEN_CHECKMARK in text:
                    for lineno, line in enumerate(text.splitlines(), 1):
                        if FORBIDDEN_CHECKMARK in line:
                            if dirname != "client" and RE_ALLOW_COMMENT.search(line):
                                continue
                            errors.append(
                                f"[FORBIDDEN_GLYPH] {rel}:{lineno}: contains U+2713 checkmark "
                                "(missing in HarmonyOS font; replace with U+221A)"
                            )
    return scanned


def check_determinism_and_hooks(root, errors):
    kr_mp_dir = root / "client" / "kr_mp"
    if not kr_mp_dir.is_dir():
        return
    sim_set = set(SIM_CORE_FILES)
    pure_sim_set = set(PURE_SIM_FILES)
    strict_ent_set = set(STRICT_ENTITY_ITER_FILES)

    for p in sorted(kr_mp_dir.glob("*.lua")):
        fname = p.name
        rel = p.relative_to(root).as_posix()
        try:
            text = p.read_text(encoding="utf-8")
        except UnicodeDecodeError:
            continue

        for lineno, code, has_allow in strip_lua_strings_and_comments(text):
            if has_allow or not code.strip():
                continue

            if fname != "hooks.lua" and RE_LEGACY_WRAPPED.search(code):
                errors.append(
                    f"[HOOK_REGISTRY] {rel}:{lineno}: scattered legacy _kr_mp_*_wrapped tag "
                    "(register via hooks.wrap_once / hooks.wrap_local_ui)"
                )

            if fname == "proto.lua" and RE_PROTO_DYNAMIC_LOAD.search(code):
                errors.append(
                    f"[PROTO_SECURITY] {rel}:{lineno}: dynamic loader call forbidden in proto.lua"
                )

            if fname in sim_set:
                if RE_MATH_RANDOM.search(code):
                    errors.append(
                        f"[DETERMINISM] {rel}:{lineno}: bare math.random/randomseed in sim core "
                        "(use kr_mp.prng or mark -- lint:allow)"
                    )
                if RE_OS_WALLCLOCK.search(code):
                    errors.append(
                        f"[DETERMINISM] {rel}:{lineno}: os.clock()/os.time() forbidden in sim core "
                        "(mark -- lint:allow if strictly non-sim telemetry)"
                    )
                if RE_PAIRS_WAVES.search(code):
                    errors.append(
                        f"[DETERMINISM] {rel}:{lineno}: bare pairs(store.waves_active/manual_wave_cos) in sim core"
                    )

            if fname in pure_sim_set:
                if RE_LOVE_GETTIME.search(code):
                    errors.append(
                        f"[DETERMINISM] {rel}:{lineno}: love.timer.getTime() forbidden in pure sim core "
                        "(mark -- lint:allow if pure visual/UI)"
                    )
                if RE_SOCKET_GETTIME.search(code):
                    errors.append(
                        f"[DETERMINISM] {rel}:{lineno}: socket.gettime() forbidden in pure sim core"
                    )

            if fname in strict_ent_set and RE_PAIRS_ENTITIES.search(code):
                errors.append(
                    f"[DETERMINISM] {rel}:{lineno}: bare pairs(store.entities) in engine/hook/hash core "
                    "(use hooks:iter_entities or canonical sorted IDs)"
                )


def check_version_consistency(root, errors):
    proto_path = root / "client" / "kr_mp" / "proto.lua"
    ver_path = root / "version.json"
    mf_path = root / "client" / "kr_mp" / "manifest.json"
    go_proto_path = root / "server" / "protocol.go"

    proto_ver = None
    proto_num = None
    if not proto_path.is_file():
        errors.append("[VERSION] Missing client/kr_mp/proto.lua")
    else:
        ptxt = proto_path.read_text(encoding="utf-8")
        m_ver = re.search(r'\b(?:MOD_)?VERSION\s*=\s*"([^"]+)"', ptxt)
        m_p = re.search(r"\bPROTOCOL_VER\s*=\s*(\d+)", ptxt)
        if m_ver:
            proto_ver = m_ver.group(1)
        else:
            errors.append("[VERSION] Could not parse MOD_VERSION in client/kr_mp/proto.lua")
        if m_p:
            proto_num = int(m_p.group(1))
        else:
            errors.append("[VERSION] Could not parse PROTOCOL_VER in client/kr_mp/proto.lua")

    vj = None
    if not ver_path.is_file():
        errors.append("[VERSION] Missing version.json")
    else:
        try:
            vj = json.loads(ver_path.read_text(encoding="utf-8"))
        except Exception as exc:
            errors.append(f"[VERSION] Invalid JSON in version.json: {exc}")

    mf = None
    if not mf_path.is_file():
        errors.append("[VERSION] Missing client/kr_mp/manifest.json")
    else:
        try:
            mf = json.loads(mf_path.read_text(encoding="utf-8"))
        except Exception as exc:
            errors.append(f"[VERSION] Invalid JSON in client/kr_mp/manifest.json: {exc}")

    if vj is not None and proto_ver is not None:
        v_ver = vj.get("version")
        if v_ver != proto_ver:
            errors.append(
                f"[VERSION] Mismatch: proto.lua ({proto_ver}) != version.json ({v_ver})"
            )
    if mf is not None and vj is not None:
        m_ver = mf.get("version")
        if m_ver != vj.get("version"):
            errors.append(
                f"[VERSION] Mismatch: manifest.json ({m_ver}) != version.json ({vj.get('version')})"
            )
    if proto_num is not None and vj is not None:
        if vj.get("protocol") != proto_num:
            errors.append(
                f"[VERSION] Protocol mismatch: proto.lua ({proto_num}) != version.json ({vj.get('protocol')})"
            )
    if proto_num is not None and mf is not None:
        if mf.get("protocol") != proto_num:
            errors.append(
                f"[VERSION] Protocol mismatch: proto.lua ({proto_num}) != manifest.json ({mf.get('protocol')})"
            )

    if vj is not None and vj.get("server_version"):
        want_srv_ver = str(vj["server_version"])
        if not go_proto_path.is_file():
            errors.append("[VERSION] Missing server/protocol.go")
        else:
            gtxt = go_proto_path.read_text(encoding="utf-8")
            m_sv = re.search(r'\bServerVersion\s*=\s*"([^"]+)"', gtxt)
            m_gp = re.search(r"\bProtocolVer\s*=\s*(\d+)", gtxt)
            if not m_sv:
                errors.append("[VERSION] Could not parse ServerVersion in server/protocol.go")
            elif m_sv.group(1) != want_srv_ver:
                errors.append(
                    f"[VERSION] Mismatch: server/protocol.go ServerVersion ({m_sv.group(1)}) "
                    f"!= version.json server_version ({want_srv_ver})"
                )
            if m_gp and proto_num is not None and int(m_gp.group(1)) != proto_num:
                errors.append(
                    f"[VERSION] Protocol mismatch: server/protocol.go ({m_gp.group(1)}) != proto.lua ({proto_num})"
                )


def check_manifest_hashes(root, errors):
    mf_path = root / "client" / "kr_mp" / "manifest.json"
    if not mf_path.is_file():
        errors.append("[MANIFEST] Missing client/kr_mp/manifest.json")
        return
    try:
        mf = json.loads(mf_path.read_text(encoding="utf-8"))
    except Exception as exc:
        errors.append(f"[MANIFEST] Invalid JSON: {exc}")
        return

    files_map = mf.get("files") or {}
    actual_files = {}
    uh = root / "client" / "UH.lua"
    if uh.is_file():
        actual_files["UH.lua"] = uh
    for p in sorted((root / "client" / "kr_mp").glob("*.lua")):
        actual_files[f"kr_mp/{p.name}"] = p

    for rel, p in sorted(actual_files.items()):
        actual_sha = hashlib.sha256(p.read_bytes()).hexdigest().upper()
        want_sha = str(files_map.get(rel, "")).upper()
        if want_sha != actual_sha:
            errors.append(f"[MANIFEST] SHA-256 mismatch for {rel}: manifest={want_sha or '<missing>'} actual={actual_sha}")
    for rel in sorted(files_map):
        if rel not in actual_files:
            errors.append(f"[MANIFEST] Stale file entry in manifest.json: {rel}")

    assets_map = mf.get("assets") or {}
    actual_assets = {}
    asset_dir = root / "client" / "kr_mp" / "assets"
    if asset_dir.is_dir():
        for p in sorted(asset_dir.iterdir()):
            if p.is_file():
                actual_assets[f"kr_mp/assets/{p.name}"] = p

    for rel, p in sorted(actual_assets.items()):
        actual_sha = hashlib.sha256(p.read_bytes()).hexdigest().upper()
        want_sha = str(assets_map.get(rel, "")).upper()
        if want_sha != actual_sha:
            errors.append(f"[MANIFEST] Asset SHA-256 mismatch for {rel}: manifest={want_sha or '<missing>'} actual={actual_sha}")
    for rel in sorted(assets_map):
        if rel not in actual_assets:
            errors.append(f"[MANIFEST] Stale asset entry in manifest.json: {rel}")


def run_lint(root, skip_version_check=False, check_manifest=False):
    errors = []
    warnings = []
    lua_count = check_line_limits(root, errors, warnings)
    text_count = check_encoding_and_glyphs(root, errors)
    check_determinism_and_hooks(root, errors)
    if not skip_version_check:
        check_version_consistency(root, errors)
    if check_manifest:
        check_manifest_hashes(root, errors)
    return {
        "lua_count": lua_count,
        "text_count": text_count,
        "errors": errors,
        "warnings": warnings,
    }


def main(argv=None):
    _configure_stdio()
    parser = argparse.ArgumentParser(description="KR-MP static constitution & version consistency linter.")
    parser.add_argument("--root", default=str(REPO_ROOT), help="Repository root directory")
    parser.add_argument("--skip-version-check", action="store_true", help="Skip version/protocol consistency checks")
    parser.add_argument("--check-manifest", action="store_true", help="Also verify manifest.json SHA-256 for files & assets")
    args = parser.parse_args(argv)

    root = pathlib.Path(args.root).resolve()
    res = run_lint(root, skip_version_check=args.skip_version_check, check_manifest=args.check_manifest)

    for w in res["warnings"]:
        print(f"[WARN] {w}")
    for e in res["errors"]:
        print(f"[FAIL] {e}")

    status = "PASS" if not res["errors"] else "FAIL"
    print(
        f"[LINT {status}] Checked {res['lua_count']} client/kr_mp/*.lua modules & "
        f"{res['text_count']} text files: {len(res['errors'])} error(s), {len(res['warnings'])} warning(s)."
    )
    return 0 if not res["errors"] else 1


if __name__ == "__main__":
    sys.exit(main())
