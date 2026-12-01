-- Unit test for P0-7 (Windows Wide-Char UTF-8 I/O, Real Desktop, UTF-8 UI Guards)
-- and Agent A <-> Agent C WinINet POST contract (extra_headers + PRECONFIG -> DIRECT fallback).
local _KR_REPO = (os.getenv("KR_MP_REPO_ROOT") or "."):gsub("\\", "/")
package.path = _KR_REPO .. "/client/?.lua;" .. _KR_REPO .. "/client/?/init.lua;" .. package.path

local proto = require("kr_mp.proto")
local win_util = require("kr_mp.win_util")

local pass, fail = 0, 0
local function check(name, cond, detail)
    if cond then
        pass = pass + 1
    else
        fail = fail + 1
        io.stderr:write(string.format("[FAIL] %s: %s\n", tostring(name), tostring(detail or "false")))
    end
end

-- === 1. Agent A <-> Agent C WinINet POST contract (4-arg & legacy 5/6-arg + PRECONFIG -> DIRECT) ===
do
    local post_loader, perr = loadstring(
        win_util.WININET_THREAD_POST_SRC .. "\nreturn kr_wininet_post, kr_wininet_post_headers"
    )
    check("wininet_post_src_compiles", type(post_loader) == "function", tostring(perr))
    local kr_wininet_post, kr_wininet_post_headers = post_loader()

    local want_gzip_hdr = "Content-Type: application/json\r\nContent-Encoding: gzip\r\nAccept: application/json\r\n"
    local h1 = kr_wininet_post_headers(nil, "Content-Encoding: gzip\r\n")
    check("post_hdr_gzip_crlf", h1 == want_gzip_hdr, tostring(h1))

    local h2 = kr_wininet_post_headers(nil, "Content-Encoding: gzip")
    check("post_hdr_auto_crlf", h2 == want_gzip_hdr, tostring(h2))

    local h3 = kr_wininet_post_headers("application/json; charset=UTF-8", nil)
    check("post_hdr_legacy_ct",
        h3:find("Content-Type: application/json; charset=UTF-8\r\n", 1, true) == 1
        and h3:find("Accept: application/json\r\n", 1, true) ~= nil,
        tostring(h3))

    if win_util.is_windows() then
        -- Verify kr_wininet_post dispatches both 4-arg contract and legacy 5-arg + retries DIRECT on proxy failure
        local ffi = require("ffi")
        local orig_load = ffi.load
        local calls = {}
        ffi.load = function(lib)
            if lib ~= "wininet" then return orig_load(lib) end
            return {
                InternetOpenA = function(_, mode)
                    calls[#calls + 1] = { fn = "open", mode = tonumber(mode) }
                    return ffi.cast("void*", 0x1000 + tonumber(mode))
                end,
                InternetSetOptionA = function() return 1 end,
                InternetConnectA = function(hNet)
                    -- Simulate PRECONFIG (0x1000) failing due to stale system proxy; DIRECT (0x1001) succeeds!
                    if hNet == ffi.cast("void*", 0x1000) then return nil end
                    return ffi.cast("void*", 0x2000)
                end,
                HttpOpenRequestA = function() return ffi.cast("void*", 0x3000) end,
                HttpSendRequestA = function(_, hdrs, hlen)
                    calls[#calls + 1] = { fn = "send", hdrs = hdrs, hlen = hlen }
                    return 1
                end,
                HttpQueryInfoA = function(_, _, code_buf)
                    code_buf[0] = 200
                    return 1
                end,
                InternetReadFile = function(_, buf, _, bread)
                    if not calls._read_done then
                        calls._read_done = true
                        local resp = '{"ok":true,"code":"R-ABCD"}'
                        ffi.copy(buf, resp, #resp)
                        bread[0] = #resp
                        return 1
                    end
                    bread[0] = 0
                    return 1
                end,
                InternetCloseHandle = function() return 1 end,
            }
        end
        local rbody, rtag, rstatus = kr_wininet_post("https://example.com/report", "gzbytes", 13000, "Content-Encoding: gzip")
        ffi.load = orig_load

        check("post_contract_4arg_direct_fallback",
            rstatus == 200 and rtag == "wininet_direct" and rbody == '{"ok":true,"code":"R-ABCD"}',
            string.format("status=%s tag=%s body=%s", tostring(rstatus), tostring(rtag), tostring(rbody)))
        local sent_hdr = nil
        local saw_preconfig, saw_direct = false, false
        for _, c in ipairs(calls) do
            if c.fn == "open" and c.mode == 0 then saw_preconfig = true end
            if c.fn == "open" and c.mode == 1 then saw_direct = true end
            if c.fn == "send" then sent_hdr = c.hdrs end
        end
        check("post_tried_preconfig_then_direct", saw_preconfig and saw_direct)
        check("post_sent_gzip_header",
            type(sent_hdr) == "string" and sent_hdr:find("Content-Type: application/json\r\nContent-Encoding: gzip\r\n", 1, true) == 1,
            tostring(sent_hdr))
    else
        local b, tag, st = kr_wininet_post("https://example.com/report", "x", 13000, nil)
        check("post_non_windows_degrades", b == nil and tag == "non_windows" and st == 0, tostring(tag))
    end
end

-- === 2. Windows Wide-Char UTF-8 I/O on Chinese + Square-Bracket Path + Desktop Dir ===
if win_util.is_windows() then
    local base_tmp = (win_util.get_env_utf8("TEMP") or "C:\\Windows\\Temp")
        .. "\\KRMP_中文路径_[FL8.2.0]_测试_" .. tostring(os.time())
    check("win_ensure_chinese_bracket_dir", win_util.ensure_dir(base_tmp) and win_util.dir_exists(base_tmp))
    check("win_file_exists_false_on_dir", not win_util.file_exists(base_tmp))

    local fpath = base_tmp .. "\\日志_测试.txt"
    check("win_write_atomic_cn", win_util.write_file_atomic_utf8(fpath, "line1\n"))
    check("win_file_exists_true_cn", win_util.file_exists(fpath))
    check("win_append_cn", win_util.append_file_utf8(fpath, "第二行中文\n"))
    check("win_read_after_append", win_util.read_file_utf8(fpath) == "line1\n第二行中文\n")

    -- open_writer_utf8 (overwrite + append)
    local wpath = base_tmp .. "\\kr_mp_hashes.log"
    local w = win_util.open_writer_utf8(wpath, false)
    check("win_open_writer_cn", w ~= nil)
    if w then
        w:write("# 头行\n")
        w:write("tick=30 hash=ABCD1234\n")
        w:flush()
        w:close()
    end
    local w2 = win_util.open_writer_utf8(wpath, true)
    if w2 then
        w2:write("tick=60 hash=5678EF90\n")
        w2:close()
    end
    check("win_writer_content",
        win_util.read_file_utf8(wpath) == "# 头行\ntick=30 hash=ABCD1234\ntick=60 hash=5678EF90\n")

    -- copy_file_utf8 + move_file_utf8
    local cpath = base_tmp .. "\\sub\\copy_中文.txt"
    local mpath = base_tmp .. "\\sub\\moved_中文.txt"
    check("win_copy_cn", win_util.copy_file_utf8(fpath, cpath) and win_util.read_file_utf8(cpath) == "line1\n第二行中文\n")
    check("win_move_cn", win_util.move_file_utf8(cpath, mpath) and not win_util.file_exists(cpath) and win_util.file_exists(mpath))

    -- get_desktop_dir resolves real Desktop (SHGetKnownFolderPath / fallback)
    local desk = win_util.get_desktop_dir()
    check("win_get_desktop_dir_valid", type(desk) == "string" and #desk > 0 and win_util.dir_exists(desk), tostring(desk))

    -- lobby_prefs + saved_session on Chinese + bracket path
    local saved_love = _G.love
    _G.love = {
        system = { getOS = function() return "Windows" end },
        filesystem = { getSourceBaseDirectory = function() return base_tmp end },
    }
    local lobby_prefs = require("kr_mp.lobby_prefs")
    local fake_lobby = {
        sakura_ip_input = "frp-foo.com:12345",
        lan_ip_input = "192.168.1.9",
        server_input = "127.0.0.1:17780",
        recent_addrs = { "frp-foo.com:12345" },
        room = { level_idx = 105, level_difficulty = 3, econ_mode = "shared", tower_mode = "open", input_delay_turns = 4 },
        normalize_delay_turns = function(v) return tonumber(v) or 2 end,
        ensure_room_defaults = function() end,
        transport = { get_server_addr = function() return "127.0.0.1:17780" end },
    }
    lobby_prefs.save_prefs(fake_lobby)
    local loaded_lobby = {
        room = {},
        normalize_delay_turns = function(v) return tonumber(v) or 2 end,
        ensure_room_defaults = function() end,
    }
    lobby_prefs.load_prefs(loaded_lobby)
    check("lobby_prefs_chinese_path_roundtrip",
        loaded_lobby.sakura_ip_input == "frp-foo.com:12345" and loaded_lobby.room.level_idx == 105
        and loaded_lobby.room.econ_mode == "shared",
        tostring(loaded_lobby.sakura_ip_input) .. "/" .. tostring(loaded_lobby.room.level_idx))

    lobby_prefs.save_online_session(fake_lobby, "A1B2", 2, "tok_secret_99")
    loaded_lobby.saved_session = nil
    local s_on = lobby_prefs.load_saved_session(loaded_lobby)
    check("session_online_chinese_path_roundtrip",
        s_on and s_on.code == "A1B2" and s_on.token == "tok_secret_99" and s_on.pid == 2)

    lobby_prefs.save_direct_session(fake_lobby, "frp-bar.com", 55555, "match_xyz", 108)
    loaded_lobby.saved_session = nil
    local s_dir = lobby_prefs.load_saved_session(loaded_lobby)
    check("session_direct_chinese_path_roundtrip",
        s_dir and s_dir.mode == "direct" and s_dir.host == "frp-bar.com" and s_dir.match_id == "match_xyz")
    lobby_prefs.clear_saved_session(loaded_lobby)
    check("session_clear_chinese_path", lobby_prefs.load_saved_session(loaded_lobby) == nil)

    -- replay save + has_saved_replay + load_replay_file on Chinese + bracket path
    package.loaded["hump.signal"] = package.loaded["hump.signal"] or { emit = function() end, register = function() end }
    package.loaded["grid_db"] = package.loaded["grid_db"] or {}
    package.loaded["entity_db"] = package.loaded["entity_db"] or {}
    local replay = require("kr_mp.replay")
    replay.boot = { log = function() end }
    replay.overlay = { show_toast = function() end }
    replay.meta = { level_idx = 101, seed = 424242, max_tick = 120 }
    replay.recorded_cmds = { { tick = 10, op = "SEND_WAVE" } }
    replay.recorded_hashes = { [30] = { hash = "DEADBEEF" } }
    replay._has_saved_cached = nil
    check("replay_save_chinese_path", replay:save_recording(120) == true)
    replay._has_saved_cached = nil
    check("replay_has_saved_chinese_path", replay:has_saved_replay() == true)
    local rdata, rerr = replay:load_replay_file()
    check("replay_load_chinese_path",
        rdata and rdata.meta and rdata.meta.seed == 424242 and #rdata.commands == 1,
        tostring(rerr))

    -- Cleanup temp Chinese directory
    for _, rel in ipairs({
        "\\日志_测试.txt", "\\kr_mp_hashes.log", "\\sub\\moved_中文.txt",
        "\\kr_mp_prefs.json", "\\kr_mp_last_session.json", "\\replays\\last.rep", "\\kr_mp_last.rep",
    }) do win_util.delete_file_utf8(base_tmp .. rel) end
    for _, sub in ipairs({ "\\sub", "\\replays", "" }) do win_util.remove_dir_utf8(base_tmp .. sub) end
    _G.love = saved_love
end

-- === 3. P0-7: ui_sprites.print_shadow & overlay_widgets.draw_toast UTF-8 crash guards ===
do
    local function is_valid_utf8(s)
        local i, n = 1, #s
        while i <= n do
            local b1 = s:byte(i)
            if b1 < 0x80 then i = i + 1
            elseif b1 >= 0xC2 and b1 <= 0xDF then
                local b2 = s:byte(i + 1)
                if not b2 or b2 < 0x80 or b2 > 0xBF then return false end
                i = i + 2
            elseif b1 >= 0xE0 and b1 <= 0xEF then
                local b2, b3 = s:byte(i + 1, i + 2)
                if not b2 or not b3 or b3 < 0x80 or b3 > 0xBF then return false end
                if b1 == 0xE0 and (b2 < 0xA0 or b2 > 0xBF) then return false end
                if b1 == 0xED and (b2 < 0x80 or b2 > 0x9F) then return false end
                if b1 ~= 0xE0 and b1 ~= 0xED and (b2 < 0x80 or b2 > 0xBF) then return false end
                i = i + 3
            elseif b1 >= 0xF0 and b1 <= 0xF4 then
                local b2, b3, b4 = s:byte(i + 1, i + 3)
                if not b2 or not b3 or not b4 or b3 < 0x80 or b3 > 0xBF or b4 < 0x80 or b4 > 0xBF then return false end
                i = i + 4
            else
                return false
            end
        end
        return true
    end

    local strict_font = {
        getHeight = function() return 14 end,
        getWidth = function(_, s) assert(is_valid_utf8(s), "bad utf8 in getWidth"); return #s * 5 end,
        getWrap = function(_, s) assert(is_valid_utf8(s), "bad utf8 in getWrap"); return 100, { s } end,
    }
    local saved_love = _G.love
    _G.love = {
        system = { getOS = function() return "Windows" end },
        timer = { getTime = function() return 10.0 end },
        graphics = {
            getWidth = function() return 1280 end,
            getHeight = function() return 720 end,
            push = function() end, pop = function() end, origin = function() end,
            translate = function() end, scale = function() end,
            setColor = function() end, getColor = function() return 255, 255, 255, 255 end,
            setFont = function() end, getFont = function() return strict_font end,
            setBlendMode = function() end, getBlendMode = function() return "alpha" end,
            setScissor = function() end, setShader = function() end,
            setLineWidth = function() end, rectangle = function() end,
            circle = function() end, line = function() end, draw = function() end,
            print = function(s) assert(is_valid_utf8(s), "bad utf8 in print") end,
            printf = function(s) assert(is_valid_utf8(s), "bad utf8 in printf") end,
        },
    }
    package.loaded["kr_mp.fonts"] = {
        get_path = function() return "mock" end,
        get = function() return strict_font end,
        get_theme_info = function() return { disp_scale = 1.0 } end,
    }
    local ui = require("kr_mp.ui_sprites")
    local widgets = require("kr_mp.overlay_widgets")
    local broken = "正常中文\xE4\xB8非法截断\x80\xFF尾"

    local ok_ps, err_ps = pcall(ui.print_shadow, broken, 10, 10, { 255, 255, 255, 255 }, 200, "left", nil, strict_font)
    check("print_shadow_survives_broken_utf8", ok_ps == true, tostring(err_ps))

    local fake_ov = { toast = broken, toast_until = 15.0, visible = false }
    local ok_t1, err_t1 = pcall(widgets.draw_toast, fake_ov, { open = true })
    local ok_t2, err_t2 = pcall(widgets.draw_toast, fake_ov, { open = false })
    check("toast_lobby_getWrap_survives_broken_utf8", ok_t1 == true, tostring(err_t1))
    check("toast_hud_getWrap_survives_broken_utf8", ok_t2 == true, tostring(err_t2))
    _G.love = saved_love
end

print(string.format("verify_win_utf8_io: PASS=%d FAIL=%d", pass, fail))
assert(fail == 0, "verify_win_utf8_io failed!")
