-- Regression tests for:
-- 1. Android feedback modal crash (UTF-8 mid-character byte slicing -> LÖVE2D printf "Not enough space")
-- 2. Cross-architecture (Windows x86_64 <-> Android ARM64) Level 90 tick 8790 DESYNC:
--    - path_db:predict_enemy_node_advance 1-ULP math.ceil cliff (9.0000000000000018 vs 9.0)
--    - U.walk pure IEEE-754 direction (no platform-dependent atan2/cos/sin in movement integration)
--    - Canonical tie-breakers on path_db:nearest_nodes and U.find_foremost_enemy

package.path = "./client/?.lua;./client/?/init.lua;" .. package.path

local pass, fail = 0, 0
local function check(cond, msg)
    if cond then
        pass = pass + 1
    else
        fail = fail + 1
        io.stderr:write("FAIL: " .. tostring(msg) .. "\n")
    end
end

-- Helper: strict UTF-8 validator (mirrors LÖVE2D / utf8cpp rules)
local function is_valid_utf8(s)
    if type(s) ~= "string" then return false end
    local i, n = 1, #s
    while i <= n do
        local b1 = s:byte(i)
        if b1 < 0x80 then
            i = i + 1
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
            if b1 == 0xF0 and (b2 < 0x90 or b2 > 0xBF) then return false end
            if b1 == 0xF4 and (b2 < 0x80 or b2 > 0x8F) then return false end
            if b1 > 0xF0 and b1 < 0xF4 and (b2 < 0x80 or b2 > 0xBF) then return false end
            i = i + 4
        else
            return false
        end
    end
    return true
end

-- Mock strict LÖVE2D graphics that throws "UTF-8 decoding error: Not enough space" on invalid UTF-8!
local printed_strings = {}
local mock_font = {
    getHeight = function() return 14 end,
    getWidth = function(_, s)
        assert(is_valid_utf8(s), "UTF-8 decoding error: Not enough space (getWidth)")
        return #s * 5
    end,
}
_G.love = {
    system = {
        getOS = function() return "Android" end,
        getClipboardText = function() return "" end,
    },
    timer = { getTime = function() return 1.0 end },
    graphics = {
        push = function() end,
        pop = function() end,
        origin = function() end,
        translate = function() end,
        scale = function() end,
        setColor = function() end,
        setFont = function() end,
        getFont = function() return mock_font end,
        setLineWidth = function() end,
        rectangle = function() end,
        circle = function() end,
        line = function() end,
        polygon = function() end,
        draw = function() end,
        setScissor = function() end,
        printf = function(s)
            assert(is_valid_utf8(s), "UTF-8 decoding error: Not enough space (printf)")
            printed_strings[#printed_strings + 1] = s
        end,
        print = function(s)
            assert(is_valid_utf8(s), "UTF-8 decoding error: Not enough space (print)")
            printed_strings[#printed_strings + 1] = s
        end,
    },
}

-- =========================================================================
-- PART 1: UTF-8 sanitization, truncation, and report modal rendering
-- =========================================================================
local ui = require("kr_mp.ui_assets")
local report_modal = require("kr_mp.lobby_draw_report")
local lobby_prefs = require("kr_mp.lobby_prefs")
local diag_cloud = require("kr_mp.diagnostics_cloud")

local cn_long = "第90关三管炮打着打着突然不同步了，反馈窗口打字超过十五个字就会闪退报错怎么回事啊！"
check(is_valid_utf8(cn_long), "test fixture is valid UTF-8")
check(#cn_long > 100, "test fixture is >100 bytes")

-- Construct deliberately broken UTF-8 strings (exact failure mode of string.sub on Chinese)
local broken_tail = "..." .. cn_long:sub(-40)
local broken_head = cn_long:sub(1, 44)
check(not is_valid_utf8(broken_tail) or not is_valid_utf8(broken_head), "raw byte sub breaks Chinese UTF-8")

-- Sanitizer must produce valid UTF-8 without throwing, and preserve valid UTF-8 untouched
check(ui.utf8_sanitize(cn_long) == cn_long, "utf8_sanitize fast-path keeps valid string intact")
check(is_valid_utf8(ui.utf8_sanitize(broken_tail)), "utf8_sanitize repairs broken tail")
check(is_valid_utf8(ui.utf8_sanitize(broken_head)), "utf8_sanitize repairs broken head")
check(is_valid_utf8(ui.utf8_sanitize("\xE4\xB8\xAD\xE6\x96")), "utf8_sanitize strips trailing truncated 3-byte char")
check(is_valid_utf8(ui.utf8_sanitize("\x80\xBFok\xF0\x9F\x98")), "utf8_sanitize strips stray continuations & truncated 4-byte char")

-- Truncation helpers must ALWAYS produce valid UTF-8 across every byte length 1..60
local all_head_ok, all_tail_ok = true, true
for lim = 1, 60 do
    local h = ui.utf8_trunc_head(cn_long, lim, "..")
    local t = ui.utf8_trunc_tail(cn_long, lim, "...")
    if not is_valid_utf8(h) then all_head_ok = false end
    if not is_valid_utf8(t) then all_tail_ok = false end
end
check(all_head_ok, "utf8_trunc_head yields valid UTF-8 for all byte limits 1..60")
check(all_tail_ok, "utf8_trunc_tail yields valid UTF-8 for all byte limits 1..60")

-- Pixel-width fit_tail must yield valid UTF-8 and fit within max_w
local fitted = ui.utf8_fit_tail(mock_font, cn_long, 260, "...")
check(is_valid_utf8(fitted), "utf8_fit_tail produces valid UTF-8")
check(ui.font_w(mock_font, fitted) <= 260, "utf8_fit_tail respects pixel width budget")
check(fitted:sub(1, 3) == "...", "utf8_fit_tail prepends ellipsis when truncated")

-- ui.text must never crash LÖVE2D printf even if handed corrupted bytes
local ok_draw_broken = pcall(ui.text, broken_tail, 10, 10, { 255, 255, 255, 255 }, mock_font, 200, "left")
check(ok_draw_broken, "ui.text survives corrupted UTF-8 without crashing printf")

-- Render report_modal with long Chinese note (the exact Android crash scenario!)
local fake_btns = {}
local fake_upload = { state = "idle", note = cn_long, server_addr = "127.0.0.1:17780" }
local fake_lobby = {
    focused_field = "report_note",
    privacy_mask = false,
    server_connected = false,
    server_report_ok = false,
    transport = {
        is_online = function() return false end,
        is_connected = function() return false end,
        get_server_addr = function() return "" end,
    },
    boot = {
        diagnostics = {
            upload = fake_upload,
            sync_modal_defaults = function() end,
            get_preview_summary = function()
                return { kind = "desync", urgent = true, has_blackbox = true, title = "L90 T8790 不同步", detail = "v2.5.6" }
            end,
        },
    },
    overlay = { show_toast = function() end },
}
local font_map = {
    banner = mock_font, title = mock_font, hero = mock_font,
    main = mock_font, main_bold = mock_font,
    small = mock_font, small_bold = mock_font,
    tiny = mock_font, tiny_bold = mock_font,
}
local ok_report_draw, err_report_draw = pcall(report_modal.draw, {
    lobby = fake_lobby, G = love.graphics, T = ui.THEME,
    px = 0, py = 0, pw = 780, ph = 486, cx = 25, cw = 730,
    font_map = font_map,
    add_btn = function(id, label, x, y, w, h, style, opts)
        local b = { id = id, label = label, x = x, y = y, w = w, h = h, style = style }
        if opts then for k, v in pairs(opts) do b[k] = v end end
        fake_btns[#fake_btns + 1] = b
    end,
})
check(ok_report_draw, "report_modal.draw succeeds with long Chinese note: " .. tostring(err_report_draw))
local note_btn_ok = true
for _, b in ipairs(fake_btns) do
    local ok_b = pcall(ui.draw_button, b, false, font_map)
    if not ok_b or not is_valid_utf8(b.label or "") then
        note_btn_ok = false
    end
end
check(note_btn_ok and #fake_btns > 0, "all report_modal buttons render with strictly valid UTF-8")

-- Paste huge 200-byte Chinese string into report_note -> must truncate cleanly on UTF-8 boundary <= 150 bytes
local huge_cn = string.rep("测试中文报错备注", 10) -- 240 bytes
local pasted_ok = lobby_prefs.FIELD_SPECS.report_note.paste(fake_lobby, huge_cn)
check(pasted_ok and #fake_upload.note <= 150 and is_valid_utf8(fake_upload.note),
    "report_note paste truncates Chinese cleanly on UTF-8 boundary")

-- Cloud upload note truncation (>180 bytes) must stay valid UTF-8
local fake_diag = {
    _collect_secrets = function() return {} end,
    sanitize_text = function(s) return s end,
    _resolve_or_build_report = function()
        return { match = { level_name = "L90", last_tick = 8790 }, reason = "desync" }, false
    end,
}
local _, clean_note = diag_cloud.prepare_upload_report(fake_diag, fake_lobby, string.rep("不同步中文说明", 15), "desync")
check(#clean_note <= 180 and is_valid_utf8(clean_note), "diagnostics_cloud note truncation preserves UTF-8")

-- =========================================================================
-- PART 2: Cross-architecture determinism guards (PC x86_64 <-> Android ARM64)
-- =========================================================================
local compat = require("kr_mp.hooks_sim_compat")

local wrapped_tags = {}
local sync_active = true
local fake_hooks = {
    is_sync_active = function() return sync_active end,
    wrap_once = function(tbl, key, tag, builder)
        local tkey = tostring(tbl) .. ":" .. tostring(key) .. ":" .. tostring(tag)
        if wrapped_tags[tkey] then return end
        wrapped_tags[tkey] = true
        tbl[key] = builder(tbl[key])
    end,
}

-- Mock path_db & utils_5 mirroring exact FL 8.2.0 Level 90 tick 8762 data
local mock_path_db = {
    average_node_dist = 6,
    path = function(_, pi)
        local p = {}
        for i = 1, 129 do p[i] = { x = i, y = i } end
        return p
    end,
    nodes_to_goal = function(_, pi, spi, ni)
        return 129 - ni
    end,
    predict_enemy_node_advance = function(self_p, e, ft)
        if not ft then return 0 elseif ft == true then ft = 1 end
        local spd = math.sqrt(e.motion.speed.x ^ 2 + e.motion.speed.y ^ 2)
        return math.ceil(ft * spd / self_p.average_node_dist)
    end,
    nearest_nodes = function()
        -- Deliberately unsorted distance ties (diff = 1e-13)
        return {
            { 2, 1, 40, 10.0000000000001 },
            { 1, 3, 20, 10.0 },
            { 1, 1, 25, 10.0000000000002 },
            { 3, 1, 10, 5.0 },
        }
    end,
}

local cos_sin_calls = 0
local orig_cos, orig_sin = math.cos, math.sin
local mock_utils5 = {
    walk = function() error("should be replaced in sync mode") end,
    find_foremost_enemy = function()
        -- Deliberately return tied enemies (#4146 before #4144, both ntg=56)
        local e4146 = { id = 4146, __ffe_ntg = 56, __ffe_pos = { x = 383, y = 300 }, nav_path = { pi = 2, spi = 3, ni = 73 } }
        local e4144 = { id = 4144, __ffe_ntg = 56, __ffe_pos = { x = 402, y = 303 }, nav_path = { pi = 2, spi = 1, ni = 73 } }
        local e3760 = { id = 3760, __ffe_ntg = 63, __ffe_pos = { x = 365, y = 345 }, nav_path = { pi = 2, spi = 3, ni = 66 } }
        return e4146, { e4146, e4144, e3760 }, e4146.__ffe_pos
    end,
}
local mock_utils6 = {
    walk = function() error("should be replaced in sync mode") end,
    find_foremost_enemy = function()
        -- utils_6 does NOT populate __ffe_ntg; wrapper must compute via path_db
        local e2 = { id = 200, __ffe_pos = { x = 20, y = 20 }, nav_path = { pi = 1, spi = 1, ni = 73 } }
        local e1 = { id = 100, __ffe_pos = { x = 10, y = 10 }, nav_path = { pi = 1, spi = 1, ni = 73 } }
        return e2, { e2, e1 }, e2.__ffe_pos
    end,
}

package.loaded["path_db"] = mock_path_db
package.loaded["utils_5"] = mock_utils5
package.loaded["utils_6"] = mock_utils6

compat.install_cross_arch_determinism_guards(fake_hooks)

-- Exact Level 90 tick 8762 reproduction:
-- P1 (Windows x86_64): vx=30.599916868639131, vy=-44.493202712688316 -> sqrt = 54.000000000000007 -> /6 = 9.0000000000000018
-- P2 (Android ARM64):  vx=30.599916868639166, vy=-44.493202712688287 -> sqrt = 54.0               -> /6 = 9.0
local e_win = { motion = { speed = { x = 30.599916868639131, y = -44.493202712688316 } }, nav_path = { pi = 2, ni = 59 } }
local e_arm = { motion = { speed = { x = 30.599916868639166, y = -44.493202712688287 } }, nav_path = { pi = 2, ni = 59 } }
local e_sub = { motion = { speed = { x = 53.999999999999993, y = 0 } }, nav_path = { pi = 2, ni = 59 } }
local e_ovr = { motion = { speed = { x = 54.01, y = 0 } }, nav_path = { pi = 2, ni = 59 } }
local e_zero = { motion = { speed = { x = 0, y = 0 } }, nav_path = { pi = 2, ni = 59 } }

local off_win = mock_path_db:predict_enemy_node_advance(e_win, true)
local off_arm = mock_path_db:predict_enemy_node_advance(e_arm, true)
local off_sub = mock_path_db:predict_enemy_node_advance(e_sub, true)
local off_ovr = mock_path_db:predict_enemy_node_advance(e_ovr, true)
local off_zero = mock_path_db:predict_enemy_node_advance(e_zero, true)

check(off_win == 9, "Windows +1 ULP (9.0000000000000018) predicts exact 9 instead of 10 (got " .. tostring(off_win) .. ")")
check(off_arm == 9, "Android exact 9.0 predicts 9 (got " .. tostring(off_arm) .. ")")
check(off_sub == 9, "ARM64 -1 ULP (8.9999999999999982) predicts 9 (got " .. tostring(off_sub) .. ")")
check(off_ovr == 10, "genuinely >9.0 (54.01/6) still rounds up to 10 (got " .. tostring(off_ovr) .. ")")
check(off_zero == 0, "zero speed predicts 0 (got " .. tostring(off_zero) .. ")")

-- nearest_nodes tie-breaking
local nn = mock_path_db:nearest_nodes(0, 0)
check(nn[1][1] == 3 and nn[2][1] == 1 and nn[2][2] == 1 and nn[3][1] == 1 and nn[3][2] == 3 and nn[4][1] == 2,
    "nearest_nodes breaks 1e-13 distance ties deterministically by (pi, spi, ni)")

-- find_foremost_enemy tie-breaking (utils_5 & utils_6)
local f5, list5, p5 = mock_utils5.find_foremost_enemy()
check(f5.id == 4144 and list5[1].id == 4144 and list5[2].id == 4146 and list5[3].id == 3760 and p5.x == 402,
    "utils_5 find_foremost_enemy breaks equal-ntg ties by ascending e.id")

local f6, list6, p6 = mock_utils6.find_foremost_enemy()
check(f6.id == 100 and list6[1].id == 100 and list6[2].id == 200 and p6.x == 10,
    "utils_6 find_foremost_enemy populates ntg and breaks ties by ascending e.id")

-- U.walk pure IEEE-754 direction (must NOT call math.cos / math.sin!)
math.cos = function(x) cos_sin_calls = cos_sin_calls + 1; return orig_cos(x) end
math.sin = function(x) cos_sin_calls = cos_sin_calls + 1; return orig_sin(x) end

local unit = {
    pos = { x = 100, y = 200 },
    motion = { dest = { x = 130, y = 240 }, speed = { x = 0, y = 0 }, max_speed = 54, arrived = false },
    heading = { angle = 0 },
}
local arrived1 = mock_utils5.walk(unit, 1 / 60, nil, false)
math.cos, math.sin = orig_cos, orig_sin

check(not arrived1, "U.walk steps toward dest without premature arrival")
check(cos_sin_calls == 0, "U.walk uses ZERO math.cos/math.sin calls in sync mode")
check(math.abs(unit.pos.x - 100.54) < 1e-12 and math.abs(unit.pos.y - 200.72) < 1e-12,
    "U.walk moves exact 3-4-5 triangle delta (0.54, 0.72)")
check(math.abs(unit.motion.speed.x - 32.4) < 1e-11 and math.abs(unit.motion.speed.y - 43.2) < 1e-11,
    "U.walk computes exact velocity (32.4, 43.2)")

-- Arrival snapping check
unit.pos.x, unit.pos.y = 129.8, 239.9
local arrived2 = mock_utils5.walk(unit, 1 / 60, nil, false)
check(arrived2 and unit.motion.arrived and unit.pos.x == 130 and unit.pos.y == 240 and unit.motion.speed.x == 0,
    "U.walk snaps cleanly on arrival")

print(string.format("verify_utf8_and_cross_arch: PASS=%d FAIL=%d", pass, fail))
assert(fail == 0, "verify_utf8_and_cross_arch failed")
