-- Zero-patch crash-proof auto-loader for Kingdom Rush FL 8.2.0 (loaded by mod.lua -> director:init)
-- Self-contained OTA bootloader: ZERO dependency on kr_mp/* during rollback so even a syntax/runtime
-- break in kr_mp/proto.lua or kr_mp/win_util.lua automatically recovers on both PC and Android!
local UH = {}

local PENDING_FILE = "kr_mp_ota_pending.json"
local BAD_VER_FILE = "kr_mp_ota_bad_ver.json"
local MAX_BOOT_ATTEMPTS = 2

local function is_android()
    if IS_ANDROID == true then return true end
    if love and love.system and love.system.getOS then
        local ok, osn = pcall(love.system.getOS)
        if ok and osn == "Android" then return true end
    end
    return false
end

local function fs_exists(FS, rel)
    if not FS then return false end
    if FS.getInfo then
        local ok, info = pcall(FS.getInfo, rel)
        return ok and info ~= nil
    elseif FS.isFile then
        local ok, isf = pcall(FS.isFile, rel)
        return ok and isf == true
    end
    return false
end

-- === Self-contained Win32 Wide-Char File I/O (handles Chinese GameDir paths even if kr_mp/* is broken) ===
local _w32_ready, _ffi, _k32 = false, nil, nil

local function init_w32()
    if is_android() then return false, nil, nil end
    if _w32_ready then return _k32 ~= nil, _ffi, _k32 end
    _w32_ready = true
    local ok_f, ffi = pcall(require, "ffi")
    if not ok_f or not ffi or ffi.os ~= "Windows" then return false, nil, nil end
    for _, decl in ipairs({
        "int32_t MultiByteToWideChar(uint32_t cp, uint32_t fl, const char* src, int32_t cbs, uint16_t* dst, int32_t ccd);",
        "uint32_t GetFileAttributesW(const uint16_t* p);",
        "int32_t CreateDirectoryW(const uint16_t* p, void* sa);",
        "void* CreateFileW(const uint16_t* p, uint32_t acc, uint32_t shr, void* sa, uint32_t disp, uint32_t fl, void* tmpl);",
        "int32_t ReadFile(void* h, void* buf, uint32_t n, uint32_t* nr, void* ov);",
        "int32_t WriteFile(void* h, const void* buf, uint32_t n, uint32_t* nw, void* ov);",
        "int32_t FlushFileBuffers(void* h);",
        "int32_t CloseHandle(void* h);",
        "int32_t MoveFileExW(const uint16_t* src, const uint16_t* dst, uint32_t fl);",
        "int32_t DeleteFileW(const uint16_t* p);",
        "int32_t RemoveDirectoryW(const uint16_t* p);",
    }) do pcall(ffi.cdef, decl) end
    local ok_k, k32 = pcall(ffi.load, "kernel32")
    if ok_k and k32 then _ffi, _k32 = ffi, k32 end
    return _k32 ~= nil, _ffi, _k32
end

local function to_wide(s)
    local ok, ffi, k32 = init_w32()
    if not ok or type(s) ~= "string" then return nil end
    local n = k32.MultiByteToWideChar(65001, 0, s, -1, nil, 0)
    if n <= 0 then return nil end
    local buf = ffi.new("uint16_t[?]", n)
    if k32.MultiByteToWideChar(65001, 0, s, -1, buf, n) <= 0 then return nil end
    return buf
end

local function get_base_dir()
    if love and love.filesystem and love.filesystem.getSourceBaseDirectory then
        local ok, b = pcall(love.filesystem.getSourceBaseDirectory)
        if ok and type(b) == "string" and #b > 0 then
            return b:gsub("/", "\\"):gsub("\\+$", "")
        end
    end
    return "."
end

local function pc_path(rel)
    return get_base_dir() .. "\\" .. tostring(rel or ""):gsub("/", "\\")
end

local function win_exists(path)
    local ok, _, k32 = init_w32()
    if ok then
        local wp = to_wide(path:gsub("/", "\\"))
        if wp then
            local a = k32.GetFileAttributesW(wp)
            return a ~= 0xFFFFFFFF and (math.floor(a / 16) % 2) == 0
        end
    end
    local f = io.open(path, "rb")
    if f then f:close(); return true end
    return false
end

local function win_ensure_dir(dir)
    local ok, _, k32 = init_w32()
    if not ok or type(dir) ~= "string" or #dir == 0 then return end
    local norm = dir:gsub("/", "\\"):gsub("\\+$", "")
    local prefix, rest = "", norm
    local drv, tail = norm:match("^(%a:)[\\/](.*)$")
    if drv then prefix, rest = drv, tail end
    for seg in rest:gmatch("[^\\]+") do
        prefix = (prefix ~= "") and (prefix .. "\\" .. seg) or seg
        local wp = to_wide(prefix)
        if wp then pcall(k32.CreateDirectoryW, wp, nil) end
    end
end

local function win_read(path)
    local ok, ffi, k32 = init_w32()
    if ok then
        local wp = to_wide(path:gsub("/", "\\"))
        if wp then
            local h = k32.CreateFileW(wp, 0x80000000, 3, nil, 3, 0x80, nil)
            if h ~= nil and h ~= ffi.cast("void*", -1) then
                local buf = ffi.new("uint8_t[8192]")
                local nr = ffi.new("uint32_t[1]")
                local chunks = {}
                while true do
                    nr[0] = 0
                    local r = k32.ReadFile(h, buf, 8192, nr, nil)
                    local n = tonumber(nr[0]) or 0
                    if r == 0 or n <= 0 then break end
                    chunks[#chunks + 1] = ffi.string(buf, n)
                end
                k32.CloseHandle(h)
                return table.concat(chunks)
            end
        end
        return nil
    end
    local f = io.open(path, "rb")
    if not f then return nil end
    local d = f:read("*a")
    f:close()
    return d
end

local function win_write_atomic(path, bytes)
    local ok, ffi, k32 = init_w32()
    if ok then
        local norm = path:gsub("/", "\\")
        local dir = norm:match("^(.+)\\[^\\]+$")
        if dir then win_ensure_dir(dir) end
        local tmp = norm .. ".uh_tmp"
        local wt, wd = to_wide(tmp), to_wide(norm)
        if wt and wd then
            local h = k32.CreateFileW(wt, 0x40000000, 0, nil, 2, 0x80, nil)
            if h ~= nil and h ~= ffi.cast("void*", -1) then
                local ptr = ffi.cast("const uint8_t*", bytes)
                local nw = ffi.new("uint32_t[1]")
                local off, tot, wok = 0, #bytes, true
                while off < tot do
                    nw[0] = 0
                    local r = k32.WriteFile(h, ptr + off, math.min(65536, tot - off), nw, nil)
                    local n = tonumber(nw[0]) or 0
                    if r == 0 or n <= 0 then wok = false; break end
                    off = off + n
                end
                if wok then pcall(k32.FlushFileBuffers, h) end
                k32.CloseHandle(h)
                if wok and k32.MoveFileExW(wt, wd, 0x09) ~= 0 then return true end
                pcall(k32.DeleteFileW, wt)
            end
        end
        return false
    end
    local tmp = path .. ".uh_tmp"
    local f = io.open(tmp, "wb")
    if not f then return false end
    f:write(bytes); f:flush(); f:close()
    return os.rename(tmp, path) == true
end

local function win_move(src, dst)
    local ok, _, k32 = init_w32()
    if ok then
        local dn = dst:gsub("/", "\\")
        local dir = dn:match("^(.+)\\[^\\]+$")
        if dir then win_ensure_dir(dir) end
        local ws, wd = to_wide(src:gsub("/", "\\")), to_wide(dn)
        if ws and wd then return k32.MoveFileExW(ws, wd, 0x09) ~= 0 end
        return false
    end
    return os.rename(src, dst) == true
end

local function win_delete(path)
    local ok, _, k32 = init_w32()
    if ok then
        local wp = to_wide(path:gsub("/", "\\"))
        if wp and k32.DeleteFileW(wp) ~= 0 then return true end
    end
    return os.remove(path) == true
end

local function win_rmdir(path)
    local ok, _, k32 = init_w32()
    if ok then
        local wp = to_wide(path:gsub("/", "\\"))
        if wp and k32.RemoveDirectoryW(wp) ~= 0 then return true end
    end
    return os.remove(path) == true
end

-- === Self-contained Minimal JSON Codec (handles flat objects + string arrays for OTA markers) ===
local function json_esc(s)
    return '"' .. tostring(s or ""):gsub('\\', '\\\\'):gsub('"', '\\"'):gsub('\r', '\\r'):gsub('\n', '\\n'):gsub('\t', '\\t') .. '"'
end

local function encode_simple_json(tbl)
    local keys = {}
    for k in pairs(tbl) do if type(k) == "string" then keys[#keys + 1] = k end end
    table.sort(keys)
    local parts = {}
    for _, k in ipairs(keys) do
        local v = tbl[k]
        local vt = type(v)
        if vt == "string" then
            parts[#parts + 1] = json_esc(k) .. ":" .. json_esc(v)
        elseif vt == "number" then
            parts[#parts + 1] = json_esc(k) .. ":" .. tostring(v)
        elseif vt == "boolean" then
            parts[#parts + 1] = json_esc(k) .. ":" .. (v and "true" or "false")
        elseif vt == "table" then
            local arr = {}
            for i = 1, #v do arr[i] = json_esc(v[i]) end
            parts[#parts + 1] = json_esc(k) .. ":[" .. table.concat(arr, ",") .. "]"
        end
    end
    return "{" .. table.concat(parts, ",") .. "}"
end

local function parse_simple_json(str)
    if type(str) ~= "string" then return nil end
    local pos, len = 1, #str
    local function skip_ws()
        while pos <= len do
            local c = str:byte(pos)
            if c == 32 or c == 9 or c == 10 or c == 13 then pos = pos + 1 else break end
        end
    end
    local function parse_str()
        if str:byte(pos) ~= 34 then return nil end
        pos = pos + 1
        local out = {}
        while pos <= len do
            local ch = str:sub(pos, pos)
            if ch == '"' then pos = pos + 1; return table.concat(out) end
            if ch == '\\' then
                pos = pos + 1
                local e = str:sub(pos, pos)
                if e == 'n' then out[#out + 1] = '\n'
                elseif e == 'r' then out[#out + 1] = '\r'
                elseif e == 't' then out[#out + 1] = '\t'
                else out[#out + 1] = e end
                pos = pos + 1
            else
                out[#out + 1] = ch
                pos = pos + 1
            end
        end
        return nil
    end
    local parse_val, parse_obj
    parse_obj = function(depth)
        if depth > 16 then return nil, false end
        skip_ws()
        if str:sub(pos, pos) ~= '{' then return nil, false end
        pos = pos + 1
        local obj = {}
        skip_ws()
        if str:sub(pos, pos) == '}' then pos = pos + 1; return obj, true end
        while pos <= len do
            skip_ws()
            local k = parse_str()
            if not k then return nil, false end
            skip_ws()
            if str:sub(pos, pos) ~= ':' then return nil, false end
            pos = pos + 1
            local v, ok_v = parse_val(depth + 1)
            if not ok_v then return nil, false end
            obj[k] = v
            skip_ws()
            local sep = str:sub(pos, pos)
            if sep == ',' then pos = pos + 1
            elseif sep == '}' then pos = pos + 1; return obj, true
            else return nil, false end
        end
        return nil, false
    end
    parse_val = function(depth)
        if depth > 16 then return nil, false end
        skip_ws()
        local ch = str:sub(pos, pos)
        if ch == '"' then
            local s = parse_str()
            return s, s ~= nil
        elseif ch == '{' then
            return parse_obj(depth)
        elseif ch == '[' then
            pos = pos + 1
            local arr = {}
            skip_ws()
            if str:sub(pos, pos) == ']' then pos = pos + 1; return arr, true end
            while pos <= len do
                local v, ok_v = parse_val(depth + 1)
                if not ok_v then return nil, false end
                arr[#arr + 1] = v
                skip_ws()
                local sep = str:sub(pos, pos)
                if sep == ',' then pos = pos + 1
                elseif sep == ']' then pos = pos + 1; return arr, true
                else return nil, false end
            end
            return nil, false
        elseif str:sub(pos, pos + 3) == "true" then
            pos = pos + 4; return true, true
        elseif str:sub(pos, pos + 4) == "false" then
            pos = pos + 5; return false, true
        elseif str:sub(pos, pos + 3) == "null" then
            pos = pos + 4; return nil, true
        else
            local start = pos
            while pos <= len do
                local c = str:byte(pos)
                if (c >= 48 and c <= 57) or c == 45 or c == 43 or c == 46 or c == 101 or c == 69 then
                    pos = pos + 1
                else
                    break
                end
            end
            if pos > start then
                local n = tonumber(str:sub(start, pos - 1))
                if n ~= nil then return n, true end
            end
        end
        return nil, false
    end
    local obj, ok = parse_obj(0)
    if not ok then return nil end
    return obj
end

UH._parse_simple_json = parse_simple_json
UH._encode_simple_json = encode_simple_json

-- === OTA Pending Marker, Bad-Version Blacklist & Dual-Platform Rollback ===

local function purge_kr_mp_loaded()
    for k in pairs(package.loaded) do
        if type(k) == "string" and (k == "kr_mp" or k:sub(1, 6) == "kr_mp.") then
            package.loaded[k] = nil
        end
    end
end

local function fs_rm_tree(FS, dir)
    if not FS or not dir or #dir == 0 then return end
    local ok, items = pcall(FS.getDirectoryItems, dir)
    if ok and type(items) == "table" then
        for _, name in ipairs(items) do
            local p = dir .. "/" .. name
            local is_dir = false
            if FS.getInfo then
                local ok_i, info = pcall(FS.getInfo, p)
                is_dir = ok_i and type(info) == "table" and info.type == "directory"
            elseif FS.isDirectory then
                local ok_d, d = pcall(FS.isDirectory, p)
                is_dir = ok_d and d == true
            end
            if is_dir then fs_rm_tree(FS, p) else pcall(FS.remove, p) end
        end
    end
    pcall(FS.remove, dir)
end

local function remove_ota_overrides()
    local FS = love and love.filesystem
    if not FS then return false end
    local has_marker = fs_exists(FS, "kr_mp_ota_active.txt") or fs_exists(FS, PENDING_FILE)
    if not has_marker then return false end
    fs_rm_tree(FS, "kr_mp")
    fs_rm_tree(FS, "kr_mp_ota_stage")
    fs_rm_tree(FS, "kr_mp_ota_backup")
    pcall(FS.remove, "kr_mp_ota_active.txt")
    pcall(FS.remove, PENDING_FILE)
    return true
end

local function read_pending()
    local FS = love and love.filesystem
    if FS and FS.read and fs_exists(FS, PENDING_FILE) then
        local ok, raw = pcall(FS.read, PENDING_FILE)
        if ok and type(raw) == "string" and #raw > 0 then
            local obj = parse_simple_json(raw)
            if type(obj) == "table" then return obj, "savedir" end
        end
    end
    if not is_android() then
        local raw = win_read(pc_path("kr_mp/" .. PENDING_FILE))
        if type(raw) == "string" and #raw > 0 then
            local obj = parse_simple_json(raw)
            if type(obj) == "table" then return obj, "pc_gamedir" end
        end
    end
    return nil, nil
end

local function write_pending(pending, loc)
    local payload = encode_simple_json(pending)
    if loc == "savedir" then
        local FS = love and love.filesystem
        if FS and FS.write then pcall(FS.write, PENDING_FILE, payload) end
    else
        win_write_atomic(pc_path("kr_mp/" .. PENDING_FILE), payload)
    end
end

local function write_bad_version(pending, loc, reason)
    local ver = tostring((pending and pending.version) or "")
    if #ver == 0 then return end
    local payload = encode_simple_json({
        version = ver,
        prev_version = tostring((pending and pending.prev_version) or ""),
        reason = tostring(reason or "boot_failed"):sub(1, 180),
        rolled_back_at = os.time(),
    })
    if loc == "savedir" then
        local FS = love and love.filesystem
        if FS and FS.write then pcall(FS.write, BAD_VER_FILE, payload) end
    else
        win_write_atomic(pc_path("kr_mp/" .. BAD_VER_FILE), payload)
    end
end

local function safe_rel(rel)
    return type(rel) == "string" and rel:sub(1, 6) == "kr_mp/" and (not rel:find("..", 1, true))
end

local function rollback_pending(pending, loc)
    if type(pending) ~= "table" then return false end
    if loc == "savedir" then
        local FS = love and love.filesystem
        if not FS then return false end
        local bdir = tostring(pending.backup_dir or "kr_mp_ota_backup")
        local restored_any = false
        if pending.had_prior_ota == true and type(pending.files) == "table" and #pending.files > 0 then
            for _, rel in ipairs(pending.files) do
                if safe_rel(rel) then
                    local ok_r, data = pcall(FS.read, bdir .. "/" .. rel)
                    if ok_r and type(data) == "string" then
                        local d = rel:match("^(.+)/[^/]+$")
                        if d then pcall(FS.createDirectory, d) end
                        pcall(FS.write, rel, data)
                        restored_any = true
                    end
                end
            end
            for _, rel in ipairs(pending.added_files or {}) do
                if safe_rel(rel) then pcall(FS.remove, rel) end
            end
            pcall(FS.write, "kr_mp_ota_active.txt", tostring(pending.prev_version or "rollback") .. "\n" .. tostring(os.time()))
            pcall(FS.remove, PENDING_FILE)
            fs_rm_tree(FS, bdir)
            fs_rm_tree(FS, "kr_mp_ota_stage")
            if restored_any then return true end
        end
        return remove_ota_overrides()
    end

    -- PC GameDir rollback: restore backed-up files from kr_mp/.ota_backup/ & remove newly added files
    local bdir = tostring(pending.backup_dir or "kr_mp/.ota_backup")
    local restored = 0
    for _, rel in ipairs(pending.files or {}) do
        if safe_rel(rel) then
            local src = pc_path(bdir .. "/" .. rel:sub(7))
            local dst = pc_path(rel)
            if win_exists(src) and win_move(src, dst) then
                restored = restored + 1
            end
        end
    end
    for _, rel in ipairs(pending.added_files or {}) do
        if safe_rel(rel) then
            win_delete(pc_path(rel))
        end
    end
    win_delete(pc_path("kr_mp/" .. PENDING_FILE))
    win_rmdir(pc_path(bdir .. "/assets"))
    win_rmdir(pc_path(bdir))
    win_rmdir(pc_path("kr_mp/.ota_stage/assets"))
    win_rmdir(pc_path("kr_mp/.ota_stage"))
    return restored > 0 or #(pending.added_files or {}) > 0
end

UH._read_pending = read_pending
UH._write_bad_version = write_bad_version
UH._rollback_pending = rollback_pending

local function try_boot(tag)
    local ok_req, boot = pcall(require, "kr_mp.boot")
    if not ok_req or type(boot) ~= "table" then
        return false, "require(kr_mp.boot): " .. tostring(boot)
    end
    local ok_init, err = pcall(boot.init, boot, tag)
    if not ok_init then
        return false, "boot:init: " .. tostring(err)
    end
    if type(boot.is_healthy) == "function" then
        local healthy, cerrs = boot:is_healthy()
        if not healthy then
            local msg = (type(cerrs) == "table" and #cerrs > 0) and table.concat(cerrs, "; ") or "unhealthy"
            return false, "boot_unhealthy: " .. msg
        end
    end
    return true, nil
end

local function perform_rollback_and_reboot(pending, loc, reason)
    print(string.format("[KR-MP] Auto-rolling back OTA v%s (%s) -> v%s [reason=%s]",
        tostring(pending.version or "?"), tostring(loc), tostring(pending.prev_version or "prev"), tostring(reason)))
    rollback_pending(pending, loc)
    write_bad_version(pending, loc, reason)
    _G.KR_MP_OTA_ROLLED_BACK = {
        version = tostring(pending.version or "?"),
        prev_version = tostring(pending.prev_version or ""),
        reason = tostring(reason or "boot_failed"),
    }
    purge_kr_mp_loaded()
    local ok2, err2 = try_boot("UH_ROLLBACK")
    if ok2 then return true end
    print("[KR-MP] Fallback boot after OTA rollback failed: " .. tostring(err2))
    if loc == "savedir" and remove_ota_overrides() then
        print("[KR-MP] Wiping SaveDir overrides completely to recover built-in version...")
        purge_kr_mp_loaded()
        local ok3, err3 = try_boot("UH_ROLLBACK_BUILTIN")
        if not ok3 then
            print("[KR-MP] Built-in fallback boot also failed: " .. tostring(err3))
        end
        return ok3
    end
    return false
end

function UH:init()
    local pending, loc = read_pending()
    if pending then
        pending.attempts = (tonumber(pending.attempts) or 0) + 1
        write_pending(pending, loc)
        if pending.attempts > MAX_BOOT_ATTEMPTS then
            perform_rollback_and_reboot(pending, loc, "attempts_exceeded")
            return
        end
    end

    local ok, err = try_boot("UH")
    if ok then return end

    print("[KR-MP] Boot error: " .. tostring(err))
    if pending then
        perform_rollback_and_reboot(pending, loc, err)
    elseif remove_ota_overrides() then
        print("[KR-MP] Rolled back SaveDir OTA overrides; retrying built-in version...")
        purge_kr_mp_loaded()
        local ok2, err2 = try_boot("UH_ROLLBACK")
        if not ok2 then
            print("[KR-MP] Fallback boot also failed: " .. tostring(err2))
        end
    end
end

return UH
