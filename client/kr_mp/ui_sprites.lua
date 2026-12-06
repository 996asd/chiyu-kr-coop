-- KR-MP Ironhide Native Parchment & Hand-Hewn Oak UI Engine (V2)
-- Features:
--   1. Isolated lazy loader for FL 8.2.0 native art:
--      - 105/105 Hero Portraits (screen_map_123 / rebborn / room_hero / kr4_hero_room / kr6_hero_room_big ...)
--      - 59/59 Tower Medallions (gui_common_5 / kr4_map_towerroom / kr6_ui_icons with exact a_size UV scaling)
--      - 201/201 Stage Postcards (kr6/zeta/kr4/kr5/rebborn level thumbs & screen_map_123)
--   2. External 4x-supersampled Ironhide hardware PNGs (client/kr_mp/assets/*.png) loaded cleanly via io.open+FileData
--   3. Smooth GPU Mesh gradients + comic-inked tactile Oak/Parchment/Wax/3D-Emerald components
--   4. Safe native Ironhide UI Sound trigger (never touches sim or PRNG!)
local ui = {}

ui.THEME = {
    backdrop        = { 14, 9, 5, 192 },
    ink_dark        = { 26, 12, 4, 255 },
    wood_top        = { 107, 67, 38, 255 },
    wood_mid        = { 76, 45, 22, 255 },
    wood_bot        = { 46, 24, 10, 255 },
    wood_hi         = { 255, 220, 160, 88 },
    parchment_top   = { 248, 236, 206, 255 },
    parchment_bot   = { 226, 197, 142, 255 },
    parchment_edge  = { 130, 88, 38, 255 },
    parchment_line  = { 150, 108, 54, 118 },
    parchment_card  = { 252, 244, 222, 248 },
    parchment_card2 = { 237, 217, 174, 248 },
    ink_text        = { 54, 31, 14, 255 },
    ink_sub         = { 108, 72, 36, 245 },
    ink_muted       = { 134, 98, 56, 225 },
    gold_bright     = { 255, 236, 172, 255 },
    gold_mid        = { 234, 188, 98, 255 },
    gold_rim        = { 188, 138, 54, 245 },
    armory_top      = { 44, 25, 12, 255 },
    armory_bot      = { 60, 35, 18, 255 },
    p1_top          = { 42, 92, 150, 255 },
    p1_bot          = { 26, 62, 106, 255 },
    p1_border       = { 28, 72, 122, 255 },
    p1_light        = { 176, 226, 255, 255 },
    p2_top          = { 154, 42, 42, 255 },
    p2_bot          = { 106, 26, 26, 255 },
    p2_border       = { 118, 28, 28, 255 },
    p2_light        = { 255, 192, 196, 255 },
    emerald_top     = { 108, 222, 82, 255 },
    emerald_mid     = { 62, 178, 48, 255 },
    emerald_bot     = { 38, 126, 28, 255 },
    emerald_ink     = { 22, 62, 14, 255 },
    crimson_top     = { 222, 82, 72, 255 },
    crimson_bot     = { 146, 32, 28, 255 },
    crimson_ink     = { 72, 14, 12, 255 },
    ok_green        = { 48, 168, 86, 255 },
    ok_bright       = { 108, 238, 158, 255 },
    warn_amber      = { 224, 142, 32, 255 },
    err_red         = { 218, 54, 52, 255 },
}

-- FL 8.2.0 exact 59-tower icon index table (all-desktop/screen_map.lua global_icon_idx + KR6 44..59)
-- 1..21: KR5/Alliance towers (gui_common_5 main_icons_00XX); 22..43: KR4 towers (kr4_map_towerroom 401..423)
local TOWER_ICON_IDX = {
    1,   2,   3,   4,   -- 1..4   圣骑士/皇弓/奥术/三管
    6,   7,   8,   9,   -- 5..8   树灵/恶魔/观星/火箭
    10,  11,  12,  13,  -- 9..12  巨弩/死灵/喷火/沙丘
    16,  17,  18,  32,  -- 13..16 幽冥/酒桶/诡术/暮光
    34,  39,  42,  49,  -- 17..20 沼泽/炮兵/巨像/竹宗三侠
    51,                 -- 21     龙之孵育所
    417, 414, 421, 408, 411, -- 22..26 骚扰/红钻/火山/黑弓/黑骑
    407, 409, 404, 423, 410, -- 27..31 火法/熔炉/回旋/沉船/幽灵墓
    415, 419, 420, 416, 406, -- 32..36 腐森/少林/沼巨/女巫/飞艇
    413, 403, 402, 405, 412, -- 37..41 掷骨/兽人/萨满/火骑/墓地
    418, 422,                -- 42..43 鱼人/沙虫
}

local KR6_TOWER_NAMES = {
    [44] = "archers", [45] = "knights", [46] = "wizard", [47] = "catapult",
    [48] = "ranger", [49] = "culverine", [50] = "sunray_master", [51] = "light_priestess",
    [52] = "tree", [53] = "wildcat", [54] = "alchemist", [55] = "forger",
    [56] = "crossbows", [57] = "miners", [58] = "sniper", [59] = "owl",
}

local catalog = require("kr_mp.catalog")
local fonts = require("kr_mp.fonts")
local proto = require("kr_mp.proto")

local _tf = { s = 1, ox = 0, oy = 0 }

-- Safe-area insets (physical screen px): 0 on desktop; Android merges love.window.getSafeArea()
-- cutout bounds with rounded-corner floor margins (LÖVE Android APK lacks getRoundedCorner).
function ui.get_safe_insets(sw, sh, opts)
    if not (tonumber(sw) and tonumber(sh)) then
        local G = love and love.graphics
        local dw, dh
        if G and G.getDimensions then dw, dh = G.getDimensions()
        elseif G then dw, dh = G.getWidth and G.getWidth(), G.getHeight and G.getHeight() end
        sw, sh = tonumber(sw) or dw, tonumber(sh) or dh
    end
    sw = math.max(1, math.floor((tonumber(sw) or 960) + 0.5))
    sh = math.max(1, math.floor((tonumber(sh) or 540) + 0.5))
    local o = (type(opts) == "table") and opts or nil
    local is_and
    if o and o.is_android ~= nil then
        is_and = (o.is_android == true)
    else
        local ok_o, osn = (not proto.is_android()) and love and love.system and love.system.getOS and pcall(love.system.getOS)
        is_and = proto.is_android() or (ok_o == true and osn == "Android")
    end
    if not is_and then return { l = 0, r = 0, t = 0, b = 0, safe_x = 0, safe_y = 0, safe_w = sw, safe_h = sh } end
    local cut_l, cut_r, cut_t, cut_b, ok_sa, sx, sy, rw, rh = 0, 0, 0, 0, false, nil, nil, nil, nil
    if o and type(o.safe_area) == "table" then
        ok_sa, sx, sy, rw, rh = true, o.safe_area[1], o.safe_area[2], o.safe_area[3], o.safe_area[4]
    elseif love and love.window and love.window.getSafeArea then
        ok_sa, sx, sy, rw, rh = pcall(love.window.getSafeArea)
    end
    sx, sy, rw, rh = tonumber(sx), tonumber(sy), tonumber(rw), tonumber(rh)
    if ok_sa and sx and sy and rw and rh and sx == sx and sy == sy and rw == rw and rh == rh
        and rw > 0 and rh > 0 and rw <= sw + 2 and rh <= sh + 2
        and sx >= -2 and sy >= -2 and (sx + rw) <= sw + 2 and (sy + rh) <= sh + 2 then
        cut_l, cut_t = math.max(0, math.floor(sx + 0.5)), math.max(0, math.floor(sy + 0.5))
        cut_r, cut_b = math.max(0, math.floor(sw - (sx + rw) + 0.5)), math.max(0, math.floor(sh - (sy + rh) + 0.5))
    end
    local wide = (sw / sh) >= 1.85
    local min_x = wide and math.floor(math.max(24, math.min(sw * 0.032, 48))) or math.floor(math.min(sw * 0.012, 16))
    local min_y = wide and math.floor(math.max(8, math.min(sh * 0.018, 18))) or math.floor(math.min(sh * 0.010, 10))
    local l, r = math.max(cut_l, min_x), math.max(cut_r, min_x)
    local t, b = math.max(cut_t, min_y), math.max(cut_b, min_y)
    local max_lr, max_tb = math.floor(sw * 0.35), math.floor(sh * 0.35)
    if (l + r) > max_lr and (l + r) > 0 then local k = max_lr / (l + r); l, r = math.floor(l * k), math.floor(r * k) end
    if (t + b) > max_tb and (t + b) > 0 then local k = max_tb / (t + b); t, b = math.floor(t * k), math.floor(b * k) end
    return { l = l, r = r, t = t, b = b, safe_x = l, safe_y = t, safe_w = sw - l - r, safe_h = sh - t - b }
end

-- Responsive scale for the 780x486 Ironhide War-Table Lobby (scales cleanly from phone HD to 1080p/2K/4K)
function ui.compute_lobby_scale(sw, sh)
    sw = tonumber(sw) or 960
    sh = tonumber(sh) or 540
    local ins = ui.get_safe_insets(sw, sh)
    local eff_w, eff_h = ins.safe_w, ins.safe_h
    local s = math.min((eff_w * 0.88) / 780, (eff_h * 0.86) / 486)
    if not proto.is_android() then
        s = math.min((eff_w * 0.86) / 780, (eff_h * 0.84) / 486)
    end
    if s < 1.0 and eff_w >= 812 and eff_h >= 526 then
        s = 1.0
    end
    s = math.floor(s * 20 + 0.5) / 20
    local min_s = proto.is_android() and 0.50 or 0.75
    return math.max(min_s, math.min(3.2, s))
end

-- Responsive scale for the top Battle HUD & Title Toolbar (leaves generous clearance for KR native corners
-- and prevents narrow-screen RTT pill / button overlap whenever sw < required logical bar width)
function ui.compute_hud_scale(sw, sh, min_logical_w)
    sw = tonumber(sw) or 960
    sh = tonumber(sh) or 540
    local ins = ui.get_safe_insets(sw, sh)
    local eff_w, eff_h = ins.safe_w, ins.safe_h
    local need_w = tonumber(min_logical_w) or 664
    local s = proto.is_android()
        and math.min(eff_w / 1060, eff_h / 570)
        or math.min(eff_w / 1180, eff_h / 660)
    if s < 1.0 and eff_w >= need_w and eff_h >= 420 then
        s = 1.0
    end
    if need_w > 0 and eff_w > 0 and (eff_w / math.max(0.01, s)) < need_w then
        s = eff_w / need_w
    end
    s = math.floor(s * 20 + 0.5) / 20
    if need_w > 0 and eff_w > 0 and (eff_w / math.max(0.01, s)) < need_w then
        s = math.floor((eff_w / need_w) * 100) / 100
    end
    local min_s = (need_w > 0 and eff_w < need_w) and 0.50 or (proto.is_android() and 0.65 or 0.8)
    return math.max(min_s, math.min(2.6, s))
end

-- Shared button hit-tester: exact interior match first, then (on touch/Android) 7px invisible hitbox padding
-- resolved by nearest button center so small mobile controls remain effortless without cluttering layout.
function ui.hit_test_buttons(buttons, lx, ly, is_touch, pad_override)
    if type(buttons) ~= "table" then return nil end
    local exact_best, exact_d2 = nil, nil
    for i = 1, #buttons do
        local b = buttons[i]
        if b and not b.no_hit and not b.disabled and lx >= b.x and lx <= b.x + b.w and ly >= b.y and ly <= b.y + b.h then
            local cx, cy = b.x + b.w * 0.5, b.y + b.h * 0.5
            local d2 = (lx - cx) * (lx - cx) + (ly - cy) * (ly - cy)
            if not exact_best or d2 < exact_d2 then
                exact_best, exact_d2 = b, d2
            end
        end
    end
    if exact_best then return exact_best end
    if not (is_touch or proto.is_android()) then return nil end

    local best, best_d2 = nil, nil
    for i = 1, #buttons do
        local b = buttons[i]
        if b and not b.no_hit and not b.disabled then
            local pad = tonumber(pad_override) or tonumber(b.touch_pad) or 7
            if lx >= b.x - pad and lx <= b.x + b.w + pad and ly >= b.y - pad and ly <= b.y + b.h + pad then
                local cx, cy = b.x + b.w * 0.5, b.y + b.h * 0.5
                local d2 = (lx - cx) * (lx - cx) + (ly - cy) * (ly - cy)
                if not best or d2 < best_d2 then
                    best, best_d2 = b, d2
                end
            end
        end
    end
    return best
end

function ui.begin_transform(scale, ox, oy)
    local G = love.graphics
    _tf.s = scale or 1
    _tf.ox = math.floor((ox or 0) + 0.5)
    _tf.oy = math.floor((oy or 0) + 0.5)
    G.push()
    G.translate(_tf.ox, _tf.oy)
    G.scale(_tf.s, _tf.s)
end

function ui.end_transform()
    love.graphics.pop()
    _tf.s = 1
    _tf.ox = 0
    _tf.oy = 0
end

function ui.get_transform()
    return _tf.s, _tf.ox, _tf.oy
end

-- Set LÖVE scissor in logical coordinates (automatically mapped to raw screen pixels)
function ui.set_scissor_logical(x, y, w, h)
    local G = love.graphics
    local s, ox, oy = _tf.s, _tf.ox, _tf.oy
    local sx = math.floor(ox + x * s)
    local sy = math.floor(oy + y * s)
    local ex = math.ceil(ox + (x + w) * s)
    local ey = math.ceil(oy + (y + h) * s)
    G.setScissor(sx, sy, math.max(0, ex - sx), math.max(0, ey - sy))
end

-- Wax Seal style default: "callig" (Large smooth emerald/amber royal wax seal with JIMOJW 2-char stamp)
ui.seal_style = "callig"
ui.SEAL_STYLES = {
    { id = "callig", label = "圆章", desc = "翡翠/琥珀大蜡封 + 官配手绘双字盖印" },
    { id = "ribbon", label = "缎带", desc = "翡翠/琥珀徽标蜡封 + 底部金边小缎带" },
    { id = "stack",  label = "双行", desc = "经典朱红/琥珀蜡封 + 图标与双字双行" },
    { id = "medal",  label = "飘带", desc = "双飘带皇家勋章 + 图标与双字" },
}

function ui.get_seal_style_info(id)
    id = id or ui.seal_style
    for i = 1, #ui.SEAL_STYLES do
        if ui.SEAL_STYLES[i].id == id then return ui.SEAL_STYLES[i], i end
    end
    return ui.SEAL_STYLES[1], 1
end

function ui.set_seal_style(id)
    local info = ui.get_seal_style_info(id)
    ui.seal_style = info.id
    return info
end

function ui.cycle_seal_style()
    local _, idx = ui.get_seal_style_info(ui.seal_style)
    local next_info = ui.SEAL_STYLES[(idx % #ui.SEAL_STYLES) + 1]
    ui.seal_style = next_info.id
    return next_info
end

-- Cached physical-pixel font map keyed by (theme, disp_scale, scale) -> zero per-frame table churn
local _font_map_cache, _font_map_count = {}, 0
local MAX_FONT_MAP_CACHE = 32

function ui.make_font_map(scale)
    local s = tonumber(scale) or 1
    local tinfo = (type(fonts.get_theme_info) == "function") and fonts.get_theme_info() or nil
    local theme_id = tostring((tinfo and tinfo.id) or fonts.theme or "official")
    local ds = (tinfo and tonumber(tinfo.disp_scale)) or 1.0
    local ckey = string.format("%s:%d:%d", theme_id, math.floor(ds * 1000 + 0.5), math.floor(s * 1000 + 0.5))
    local cached = _font_map_cache[ckey]
    if cached then return cached end
    local fm = {
        scale      = s,
        banner     = fonts.get(16.5 * ds * s, "display"),
        title      = fonts.get(16 * ds * s, "display"),
        hero       = fonts.get(15 * ds * s, "display"),
        main       = fonts.get(13 * s, "regular"),
        main_bold  = fonts.get(13 * ds * s, "display"),
        small      = fonts.get(12 * s, "regular"),
        small_bold = fonts.get(12 * s, "bold"),
        tiny       = fonts.get(11 * s, "regular"),
        tiny_bold  = fonts.get(11 * s, "bold"),
        seal       = fonts.get(10.2 * s, "bold"),
        seal_disp  = fonts.get(11.0 * ds * s, "display"),
        seal_small = fonts.get(9.6 * ds * s, "display"),
    }
    if fm.main ~= nil or fm.tiny ~= nil then
        if _font_map_count >= MAX_FONT_MAP_CACHE then _font_map_cache, _font_map_count = {}, 0 end
        _font_map_cache[ckey] = fm
        _font_map_count = _font_map_count + 1
    end
    return fm
end

-- Bounded O(1) LRU cache for font:getWrap (cap 256) — eliminates 60Hz wrap allocations & enforces UTF-8 safety
local WRAP_CACHE_CAP = 256
ui.WRAP_CACHE_CAP = WRAP_CACHE_CAP
local _wrap_map, _wrap_head, _wrap_tail, _wrap_size = {}, nil, nil, 0
local _wrap_hits, _wrap_misses = 0, 0
local _font_id_map, _next_font_id = setmetatable({}, { __mode = "k" }), 0

local function wrap_lru_detach(node)
    if node.prev then node.prev.next = node.next else _wrap_head = node.next end
    if node.next then node.next.prev = node.prev else _wrap_tail = node.prev end
    node.prev, node.next = nil, nil
end

local function wrap_lru_push_head(node)
    node.prev, node.next = nil, _wrap_head
    if _wrap_head then _wrap_head.prev = node else _wrap_tail = node end
    _wrap_head = node
end

function ui.wrap_lines_cached(font, text, max_w, scale)
    local safe = ui.utf8_sanitize(text)
    if not font or not font.getWrap then return { safe } end
    local pw = math.max(40, math.floor((tonumber(max_w) or 200) * (tonumber(scale) or 1) + 0.5))
    local fid = _font_id_map[font]
    if not fid then _next_font_id = _next_font_id + 1; fid = _next_font_id; _font_id_map[font] = fid end
    local key = tostring(fid) .. ":" .. tostring(pw) .. ":" .. safe
    local node = _wrap_map[key]
    if node then
        _wrap_hits = _wrap_hits + 1
        if node ~= _wrap_head then wrap_lru_detach(node); wrap_lru_push_head(node) end
        return node.lines
    end
    _wrap_misses = _wrap_misses + 1
    local _, lines = font:getWrap(safe, pw)
    if type(lines) ~= "table" or #lines == 0 then lines = { safe } end
    local entry = { key = key, lines = lines }
    _wrap_map[key] = entry
    wrap_lru_push_head(entry)
    _wrap_size = _wrap_size + 1
    if _wrap_size > WRAP_CACHE_CAP and _wrap_tail then
        local old = _wrap_tail
        wrap_lru_detach(old)
        _wrap_map[old.key] = nil
        _wrap_size = _wrap_size - 1
    end
    return lines
end

function ui.get_wrap_cache_stats()
    return { size = _wrap_size, cap = WRAP_CACHE_CAP, hits = _wrap_hits, misses = _wrap_misses }
end

function ui.clear_wrap_cache()
    _wrap_map, _wrap_head, _wrap_tail, _wrap_size, _wrap_hits, _wrap_misses = {}, nil, nil, 0, 0, 0
end

function ui.clear_render_caches()
    _font_map_cache, _font_map_count = {}, 0
    ui.clear_wrap_cache()
end

local function utf8_char_len(s, i, n)
    local b1 = s:byte(i)
    if not b1 then return 0 end
    if b1 < 0x80 then return 1 end
    if b1 >= 0xC2 and b1 <= 0xDF then
        local b2 = s:byte(i + 1)
        if b2 and b2 >= 0x80 and b2 <= 0xBF then return 2 end
    elseif b1 >= 0xE0 and b1 <= 0xEF then
        local b2, b3 = s:byte(i + 1, i + 2)
        if b2 and b3 and b3 >= 0x80 and b3 <= 0xBF then
            if (b1 == 0xE0 and b2 >= 0xA0 and b2 <= 0xBF)
                or (b1 == 0xED and b2 >= 0x80 and b2 <= 0x9F)
                or (b1 ~= 0xE0 and b1 ~= 0xED and b2 >= 0x80 and b2 <= 0xBF) then
                return 3
            end
        end
    elseif b1 >= 0xF0 and b1 <= 0xF4 then
        local b2, b3, b4 = s:byte(i + 1, i + 3)
        if b2 and b3 and b4 and b3 >= 0x80 and b3 <= 0xBF and b4 >= 0x80 and b4 <= 0xBF then
            if (b1 == 0xF0 and b2 >= 0x90 and b2 <= 0xBF)
                or (b1 == 0xF4 and b2 >= 0x80 and b2 <= 0x8F)
                or (b1 > 0xF0 and b1 < 0xF4 and b2 >= 0x80 and b2 <= 0xBF) then
                return 4
            end
        end
    end
    return 0
end

-- Zero-alloc fast-path UTF-8 sanitizer: prevents LÖVE2D printf/print/getWidth "UTF-8 decoding error: Not enough space".
function ui.utf8_sanitize(str)
    local s = tostring(str or "")
    local n = #s
    if n == 0 then return s end
    local i = 1
    while i <= n do
        local clen = utf8_char_len(s, i, n)
        if clen == 0 then
            local out = {}
            if i > 1 then out[1] = s:sub(1, i - 1) end
            i = i + 1
            local seg_start = i
            while i <= n do
                local cl = utf8_char_len(s, i, n)
                if cl > 0 then
                    i = i + cl
                else
                    if i > seg_start then out[#out + 1] = s:sub(seg_start, i - 1) end
                    i = i + 1
                    seg_start = i
                end
            end
            if seg_start <= n then out[#out + 1] = s:sub(seg_start, n) end
            return table.concat(out)
        end
        i = i + clen
    end
    return s
end

-- UTF-8 codepoint-safe head truncation (never splits a multi-byte character).
function ui.utf8_trunc_head(str, max_bytes, suffix)
    local s = ui.utf8_sanitize(str)
    local lim = tonumber(max_bytes) or 32
    if #s <= lim then return s end
    local cut, i, n = 0, 1, #s
    while i <= n do
        local clen = utf8_char_len(s, i, n)
        if clen <= 0 then break end
        if (i + clen - 1) > lim then break end
        cut = i + clen - 1
        i = i + clen
    end
    return s:sub(1, cut) .. (suffix or "..")
end

-- UTF-8 codepoint-safe tail truncation (keeps up to max_bytes from the end, advancing to a char start).
function ui.utf8_trunc_tail(str, max_bytes, prefix)
    local s = ui.utf8_sanitize(str)
    local lim = tonumber(max_bytes) or 32
    local n = #s
    if n <= lim then return s end
    local start = math.max(1, n - lim + 1)
    while start <= n do
        local b = s:byte(start)
        if b < 0x80 or b >= 0xC0 then break end
        start = start + 1
    end
    return (prefix or "...") .. s:sub(start)
end

-- UTF-8 codepoint-safe pixel-width tail truncation (for single-line editable input boxes).
function ui.utf8_fit_tail(font, str, max_w, prefix)
    local s = ui.utf8_sanitize(str):gsub("[\r\n]+", " ")
    if not font or not max_w or ui.font_w(font, s) <= max_w then
        return s
    end
    local pre = prefix or "..."
    local i, n = 1, #s
    while i <= n do
        local clen = utf8_char_len(s, i, n)
        i = i + ((clen > 0) and clen or 1)
        local cand = pre .. s:sub(i)
        if ui.font_w(font, cand) <= max_w then
            return cand
        end
    end
    return pre
end

function ui.font_h(f)
    if not f then return 13 end
    return f:getHeight() / (_tf.s > 0 and _tf.s or 1)
end

function ui.font_w(f, text)
    if not f then return 0 end
    return f:getWidth(ui.utf8_sanitize(text)) / (_tf.s > 0 and _tf.s or 1)
end

-- Crisp 1:1 physical-pixel text draw (snapped to exact integer screen pixels, never bilinear-stretched)
function ui.text(text, x, y, col, font, align_w, align)
    local G = love.graphics
    local s, ox, oy = _tf.s, _tf.ox, _tf.oy
    local f = font or G.getFont()
    if f then G.setFont(f) end
    local px = math.floor(ox + x * s + 0.5)
    local py = math.floor(oy + y * s + 0.5)
    local safe_text = ui.utf8_sanitize(text)
    G.push()
    G.origin()
    if col then
        G.setColor(col[1], col[2], col[3], col[4] or 255)
    end
    if align_w then
        local pw = math.max(1, math.floor(align_w * s + 0.5))
        G.printf(safe_text, px, py, pw, align or "left")
    else
        G.print(safe_text, px, py)
    end
    G.pop()
end

local _base_dir, _hero_data, _hero_data_tried, _sound_db, _sound_tried = nil, nil, false, nil, false
local _atlas_meta, _img_cache, _sprite_cache, _ext_cache, _grad_cache = {}, {}, {}, {}, {}

local function get_source_base_dir()
    if love and love.filesystem and love.filesystem.getSourceBaseDirectory then
        return love.filesystem.getSourceBaseDirectory()
    end
    return "."
end

local function get_atlas_base_dir()
    if _base_dir then return _base_dir end
    local candidates = { "kr3-desktop/assets/images/fullhd" }
    if type(KR_PATH_ASSETS_GAME_TARGET) == "string" then
        candidates[#candidates + 1] = KR_PATH_ASSETS_GAME_TARGET .. "/images/fullhd"
    end
    local FS = love and love.filesystem
    if FS and FS.isFile then
        for _, dir in ipairs(candidates) do
            if FS.isFile(dir .. "/room_hero.lua") or FS.isFile(dir .. "/room_tower.lua") then
                _base_dir = dir
                return _base_dir
            end
        end
    end
    _base_dir = candidates[1]
    return _base_dir
end

local function get_hero_data()
    if not _hero_data_tried then
        _hero_data_tried = true
        local ok, md = pcall(require, "data.map_data")
        if ok and type(md) == "table" and type(md.hero_data) == "table" then
            _hero_data = md.hero_data
        end
    end
    return _hero_data
end

-- Safe native Ironhide UI Sound trigger (visual/UI feedback only, never touches sim/PRNG)
function ui.play_sfx(kind)
    if not _sound_tried then
        _sound_tried = true
        local ok, sdb = pcall(require, "sound_db")
        if ok and type(sdb) == "table" and type(sdb.queue) == "function" then
            _sound_db = sdb
        end
    end
    if not _sound_db then return end
    local map = {
        click = "GUIButtonCommon", tab = "GUINotificationPaperOver", open = "GUINotificationOpen",
        close = "GUINotificationClose", coin = "GUICoins", stamp = "GUIButtonCommon", start = "GUINextWaveReady",
    }
    local sid = map[kind] or kind
    if sid then pcall(_sound_db.queue, _sound_db, sid) end
end

-- Load external 4x-supersampled PNG plate from kr_mp/assets/<name> (supports both Android game.love & PC loose files)
function ui.get_ext_image(fname, wrap_repeat)
    local cached = _ext_cache[fname]
    if cached ~= nil then
        return cached or nil
    end
    local G = love and love.graphics
    local FS = love and love.filesystem
    if not G then
        _ext_cache[fname] = false
        return nil
    end
    local img = nil
    local rel = "kr_mp/assets/" .. fname
    -- Prefer love.filesystem (works natively inside Android game.love AND mounted PC folders!)
    if FS and ((FS.getInfo and FS.getInfo(rel)) or (FS.isFile and FS.isFile(rel))) then
        local ok_im, im = pcall(G.newImage, rel)
        if ok_im and im then img = im end
    end
    -- Fallback to raw io.open relative to source base directory (PC loose patch outside mounted root)
    if not img and FS and FS.newFileData then
        local full = get_source_base_dir() .. "/kr_mp/assets/" .. fname
        local f = io.open(full, "rb")
        if f then
            local bytes = f:read("*a")
            f:close()
            if bytes and #bytes > 0 then
                local ok_fd, fd = pcall(FS.newFileData, bytes, fname)
                if ok_fd and fd then
                    local ok_im, im = pcall(G.newImage, fd)
                    if ok_im and im then img = im end
                end
            end
        end
    end
    if not img then
        _ext_cache[fname] = false
        return nil
    end
    pcall(img.setFilter, img, "linear", "linear")
    if wrap_repeat then
        pcall(img.setWrap, img, "repeat", "repeat")
    end
    _ext_cache[fname] = img
    return img
end

-- Load FL 8.2.0 internal atlas metadata (.lua)
local function load_atlas_meta(atlas_name)
    local cached = _atlas_meta[atlas_name]
    if cached ~= nil then
        return cached or nil
    end
    local FS = love and love.filesystem
    if not FS or not FS.load then
        _atlas_meta[atlas_name] = false
        return nil
    end
    local path = get_atlas_base_dir() .. "/" .. atlas_name .. ".lua"
    local ok_c, chunk = pcall(FS.load, path)
    if not ok_c or type(chunk) ~= "function" then
        _atlas_meta[atlas_name] = false
        return nil
    end
    local ok_r, tbl = pcall(chunk)
    if not ok_r or type(tbl) ~= "table" then
        _atlas_meta[atlas_name] = false
        return nil
    end
    _atlas_meta[atlas_name] = tbl
    return tbl
end

-- Load FL 8.2.0 internal texture (.png / .jpg / .dds / .pkm / .ktx)
local function load_atlas_image(tex_name)
    local cached = _img_cache[tex_name]
    if cached ~= nil then
        return cached or nil
    end
    local G = love and love.graphics
    local LI = love and love.image
    if not G or not G.newImage then
        _img_cache[tex_name] = false
        return nil
    end
    local path = get_atlas_base_dir() .. "/" .. tex_name
    local img = nil
    local lower = tex_name:lower()
    if (lower:match("%.dds$") or lower:match("%.pkm$") or lower:match("%.ktx$") or lower:match("%.lz4$"))
        and LI and LI.newCompressedData then
        local ok_cd, cd = pcall(LI.newCompressedData, path)
        if ok_cd and cd then
            local ok_im, im = pcall(G.newImage, cd)
            if ok_im and im then img = im end
        end
    else
        local ok_im, im = pcall(G.newImage, path)
        if ok_im and im then img = im end
    end
    if not img then
        _img_cache[tex_name] = false
        return nil
    end
    pcall(img.setFilter, img, "linear", "linear")
    _img_cache[tex_name] = img
    return img
end

-- Retrieve cached sprite using exact FL 8.2.0 a_size reference coordinates!
local function get_sprite(atlas_name, sprite_name)
    local key = atlas_name .. ":" .. sprite_name
    local cached = _sprite_cache[key]
    if cached ~= nil then
        return cached or nil
    end
    local meta = load_atlas_meta(atlas_name)
    if not meta then
        _sprite_cache[key] = false
        return nil
    end
    local rec = meta[sprite_name]
    if not rec or not rec.a_name or not rec.f_quad then
        _sprite_cache[key] = false
        return nil
    end
    local img = load_atlas_image(rec.a_name)
    if not img then
        _sprite_cache[key] = false
        return nil
    end
    local fq = rec.f_quad
    local qw, qh = tonumber(fq[3]) or 0, tonumber(fq[4]) or 0
    if qw <= 0 or qh <= 0 then
        _sprite_cache[key] = false
        return nil
    end
    -- CRITICAL: Use rec.a_size just like lib/klove/image_db.lua (handles scaled atlases like kr4_map_towerroom & kr4_herogui!)
    local ref_w = (rec.a_size and tonumber(rec.a_size[1])) or img:getWidth()
    local ref_h = (rec.a_size and tonumber(rec.a_size[2])) or img:getHeight()
    local ok_q, quad = pcall(love.graphics.newQuad, fq[1], fq[2], qw, qh, ref_w, ref_h)
    if not ok_q or not quad then
        _sprite_cache[key] = false
        return nil
    end
    local entry = { img = img, quad = quad, qw = qw, qh = qh }
    _sprite_cache[key] = entry
    return entry
end

local function resolve_hero_tpl(idx)
    local hd_tbl = get_hero_data()
    local hd = hd_tbl and hd_tbl[idx]
    local hname = hd and hd.name
    if not hname then
        local info = catalog.get_hero_info(idx)
        hname = info and info.tpl
    end
    -- #71 hero_douzhanshengfo shares Wukong's portrait atlas in FL 8.2.0
    if hname == "hero_douzhanshengfo" then
        return "hero_wukong", hd
    end
    return hname, hd
end

-- Square crisp hero thumb (105/105 verified across KR1/2/3/Rebborn/KR5/KR4/KR6!)
function ui.get_hero_sprite(hero_idx)
    local idx = tonumber(hero_idx) or catalog.DEFAULT_HERO_1 or 53
    local hname, hd = resolve_hero_tpl(idx)

    if idx <= 47 then
        local thumb = (hd and tonumber(hd.thumb)) or idx
        local sp = string.format("heroroom_portraits_%04d", thumb)
        return get_sprite("screen_map_123", sp)
    elseif idx >= 48 and idx <= 52 then
        if not hname then return nil end
        local sp = string.format("hero_room_portraits_small_thumb_%s_0001", hname)
        return get_sprite("rebborn_heroes_gui", sp) or get_sprite("rebborn_heroes_room", "hero_room_portraits_big_" .. hname .. "_0001")
    elseif idx >= 53 and idx <= 72 then
        if not hname then return nil end
        local sp = string.format("hero_room_portraits_small_thumb_%s_0001", hname)
        return get_sprite("room_hero", sp) or get_sprite("room_hero", "hero_room_portraits_big_" .. hname .. "_0001")
    elseif idx >= 73 and idx <= 90 then
        if not hname then return nil end
        local sp = string.format("hero_room_portraits_small_thumb_%s_0001", hname)
        return get_sprite("kr4_hero_room", sp)
            or get_sprite("kr4_hero_room", "hero_room_portraits_big_" .. hname .. "_0001")
    else
        -- KR6 Genesis heroes (91..105, incl. hero_silent)
        if not hname then return nil end
        local short = hname:gsub("^hero_", ""):gsub("_g6$", "")
        local th_sp = string.format("hero_room_portraits_small_thumb_%s_0001", hname)
        return get_sprite("kr6_hero_portraits", "kr6_hero_portraits_" .. short)
            or get_sprite("kr6_hero_silent_portraits", th_sp)
            or get_sprite("kr6_hero_silent_portraits", "kr6_hero_portraits_" .. short)
            or get_sprite("kr6_update1_ui", th_sp)
            or get_sprite("kr6_hero_room_big", "hero_room_portraits_big_" .. hname .. "_0001")
    end
end

-- Full vertical hero standing portrait (105/105 verified across KR1/2/3/Rebborn/KR5/KR4/KR6!)
function ui.get_hero_big_sprite(hero_idx)
    local idx = tonumber(hero_idx) or catalog.DEFAULT_HERO_1 or 53
    local hname, hd = resolve_hero_tpl(idx)

    if idx <= 47 then
        local pnum = (hd and tonumber(hd.portrait)) or (hd and tonumber(hd.thumb)) or idx
        local sp = string.format("portrait_notxt_%04d", pnum)
        return get_sprite("screen_map_123", sp) or ui.get_hero_sprite(idx)
    elseif not hname then
        return ui.get_hero_sprite(idx)
    end

    local big_sp = string.format("hero_room_portraits_big_%s_0001", hname)
    if idx >= 48 and idx <= 52 then
        return get_sprite("rebborn_heroes_room", big_sp) or ui.get_hero_sprite(idx)
    elseif idx >= 53 and idx <= 72 then
        return get_sprite("room_hero", big_sp) or ui.get_hero_sprite(idx)
    elseif idx >= 73 and idx <= 90 then
        return get_sprite("kr4_hero_room", big_sp) or ui.get_hero_sprite(idx)
    else
        return get_sprite("kr6_hero_room_big", big_sp)
            or get_sprite("kr6_hero_silent_portraits", big_sp)
            or get_sprite("kr6_update1_ui", big_sp)
            or ui.get_hero_sprite(idx)
    end
end

-- Crisp tower medallion (59/59 verified: KR5 gui_common_5 + KR4 kr4_map_towerroom + KR6 kr6_ui_icons/kr6_update1_ui!)
function ui.get_tower_sprite(tower_idx)
    local idx = tonumber(tower_idx) or 1
    local k6 = KR6_TOWER_NAMES[idx]
    if k6 then
        local sp = "kr6_icon_room_tower_" .. k6
        return get_sprite("kr6_ui_icons", sp) or get_sprite("kr6_update1_ui", sp)
    end
    local gi = TOWER_ICON_IDX[idx]
    if not gi then return nil end
    if gi > 400 then
        local sp = string.format("towerselect_quickmenu_icons_%04d", gi - 400)
        return get_sprite("kr4_map_towerroom", sp)
    else
        local sp_kra = string.format("kra_main_icons_%04d", gi)
        local spr = get_sprite("gui_common_5", sp_kra)
        if spr then return spr end
        local sp5 = string.format("main_icons_%04d", gi)
        spr = get_sprite("gui_common_5", sp5)
        if spr then return spr end
        local sp_rt = string.format("quickmenu_main_icons_main_icons_0%03d_0001", gi)
        return get_sprite("room_tower", sp_rt)
    end
end

-- Official hand-painted stage thumbnail postcard (all 6 generations + Rebborn/Zeta!)
function ui.get_stage_sprite(level_idx)
    local idx = tonumber(level_idx) or 101
    -- FL 8.2.0 screen_map.lua maps level 142 preview to 122
    local preview_idx = (idx == 142) and 122 or idx
    local sp = string.format("stage_thumbs_%04d", preview_idx)
    if preview_idx >= 251 then
        return get_sprite("kr6_level_thumbs", sp) or get_sprite("screen_map_123", sp)
    elseif preview_idx >= 193 and preview_idx <= 201 then
        return get_sprite("zeta_level_thumbs", sp) or get_sprite("kr4_level_thumbs", sp)
    elseif preview_idx >= 149 and preview_idx <= 201 then
        return get_sprite("kr4_level_thumbs", sp) or get_sprite("kr5_level_thumbs", sp)
    elseif preview_idx >= 101 and preview_idx <= 148 then
        return get_sprite("kr5_level_thumbs", sp) or get_sprite("screen_map_123", sp)
    elseif preview_idx >= 88 and preview_idx <= 90 then
        return get_sprite("rebborn_level_thumbs", sp) or get_sprite("screen_map_123", sp)
    elseif preview_idx == 91 then
        return get_sprite("stage91_level_thumb", sp) or get_sprite("screen_map_123", sp)
    else
        return get_sprite("screen_map_123", sp) or get_sprite("kr5_level_thumbs", sp)
    end
end

-- === Cached GPU Vertical Gradient Mesh (LÖVE 0.10 & LÖVE 11/12 Android safe, zero banding) ===
local function get_vgrad_mesh(c1, c2)
    local key = string.format("%d_%d_%d_%d|%d_%d_%d_%d",
        c1[1], c1[2], c1[3], c1[4] or 255,
        c2[1], c2[2], c2[3], c2[4] or 255)
    local m = _grad_cache[key]
    if m ~= nil then return m or nil end
    local G = love and love.graphics
    if not G or not G.newMesh then
        _grad_cache[key] = false
        return nil
    end
    local div = proto.is_love11_plus() and 255.0 or 1.0
    local r1, g1, b1, a1 = c1[1] / div, c1[2] / div, c1[3] / div, (c1[4] or 255) / div
    local r2, g2, b2, a2 = c2[1] / div, c2[2] / div, c2[3] / div, (c2[4] or 255) / div
    local ok, mesh = pcall(G.newMesh, {
        { 0, 0, 0, 0, r1, g1, b1, a1 },
        { 1, 0, 1, 0, r1, g1, b1, a1 },
        { 1, 1, 1, 1, r2, g2, b2, a2 },
        { 0, 1, 0, 1, r2, g2, b2, a2 },
    }, "fan", "static")
    if ok and mesh then
        _grad_cache[key] = mesh
        return mesh
    end
    _grad_cache[key] = false
    return nil
end

function ui.draw_vgrad_rect(x, y, w, h, c1, c2, radius)
    local G = love.graphics
    local r = radius or 0
    -- Base rounded fill (guarantees crisp rounded corners!)
    local mr = math.floor((c1[1] + c2[1]) * 0.5)
    local mg = math.floor((c1[2] + c2[2]) * 0.5)
    local mb = math.floor((c1[3] + c2[3]) * 0.5)
    local ma = math.floor(((c1[4] or 255) + (c2[4] or 255)) * 0.5)
    G.setColor(mr, mg, mb, ma)
    G.rectangle("fill", x, y, w, h, r, r)

    local mesh = get_vgrad_mesh(c1, c2)
    if mesh and w > 6 and h > 6 then
        local ins = math.min(math.floor(r * 0.45), 4)
        G.setColor(255, 255, 255, 255)
        G.draw(mesh, x + ins, y + ins, 0, w - ins * 2, h - ins * 2)
    end
end

-- Crisp shadow text helper (exact 1:1 physical pixel alignment + integer drop shadow)
function ui.print_shadow(text, x, y, col, align_w, align, shadow_col, font)
    local G = love.graphics
    local s, ox, oy = _tf.s, _tf.ox, _tf.oy
    local f = font or G.getFont()
    if f then G.setFont(f) end
    local px = math.floor(ox + x * s + 0.5)
    local py = math.floor(oy + y * s + 0.5)
    local sh_dy = math.max(1, math.floor(s * 0.85 + 0.5))
    local sc = shadow_col or { 20, 10, 4, 210 }
    local str = ui.utf8_sanitize(text)

    G.push()
    G.origin()
    if align_w then
        local pw = math.max(1, math.floor(align_w * s + 0.5))
        G.setColor(sc[1], sc[2], sc[3], sc[4] or 210)
        G.printf(str, px, py + sh_dy, pw, align or "left")
        G.setColor(col[1], col[2], col[3], col[4] or 255)
        G.printf(str, px, py, pw, align or "left")
    else
        G.setColor(sc[1], sc[2], sc[3], sc[4] or 210)
        G.print(str, px, py + sh_dy)
        G.setColor(col[1], col[2], col[3], col[4] or 255)
        G.print(str, px, py)
    end
    G.pop()
end

-- Draw sprite cleanly inside (x, y, w, h) with optional cover/top-align crop & frame
function ui.draw_sprite_box(sp, x, y, w, h, opts)
    local G = love.graphics
    opts = opts or {}
    local r = opts.radius or 6
    local pad = opts.pad or 2
    local bg = opts.bg or { 26, 15, 8, 245 }
    local border = opts.border or ui.THEME.gold_rim
    local border_w = opts.border_w or 1.6

    if not opts.no_frame then
        G.setColor(bg[1], bg[2], bg[3], bg[4] or 245)
        G.rectangle("fill", x, y, w, h, r, r)
    end

    if sp and sp.img and sp.quad then
        local inner_w = math.max(1, w - pad * 2)
        local inner_h = math.max(1, h - pad * 2)
        local sc = opts.cover
            and math.max(inner_w / sp.qw, inner_h / sp.qh)
            or math.min(inner_w / sp.qw, inner_h / sp.qh)
        local dw = sp.qw * sc
        local dh = sp.qh * sc
        local dx = x + (w - dw) * 0.5
        local dy
        if opts.align_top then
            dy = y + pad
        else
            dy = y + (h - dh) * 0.5
        end

        local overflows = (dw > inner_w + 0.25) or (dh > inner_h + 0.25)
            or (dx < x + pad - 0.25) or (dy < y + pad - 0.25)
            or ((dx + dw) > (x + pad + inner_w) + 0.25) or ((dy + dh) > (y + pad + inner_h) + 0.25)
        local need_clip = (opts.clip ~= false) and inner_w > 0 and inner_h > 0
            and (opts.cover == true or opts.clip == true or overflows)
        local prev_sx, prev_sy, prev_sw, prev_sh
        if need_clip then
            prev_sx, prev_sy, prev_sw, prev_sh = G.getScissor()
            ui.set_scissor_logical(x + pad, y + pad, inner_w, inner_h)
        end
        G.setColor(255, 255, 255, opts.alpha or 255)
        G.draw(sp.img, sp.quad, dx, dy, 0, sc, sc)
        if need_clip then
            if prev_sx then G.setScissor(prev_sx, prev_sy, prev_sw, prev_sh)
            else G.setScissor() end
        end
    else
        G.setColor(64, 44, 24, 220)
        G.circle("fill", x + w * 0.5, y + h * 0.5, math.min(w, h) * 0.32)
    end

    if not opts.no_frame then
        G.setColor(border[1], border[2], border[3], border[4] or 240)
        G.setLineWidth(border_w)
        G.rectangle("line", x, y, w, h, r, r)
    end
end

function ui.draw_hero_portrait(hero_idx, x, y, w, h, opts) ui.draw_sprite_box(ui.get_hero_sprite(hero_idx), x, y, w, h, opts) end
function ui.draw_tower_icon(tower_idx, x, y, w, h, opts) ui.draw_sprite_box(ui.get_tower_sprite(tower_idx), x, y, w, h, opts) end

function ui.draw_hero_big_portrait(hero_idx, x, y, w, h, opts)
    local o = {}
    for k, v in pairs(opts or {}) do o[k] = v end
    if o.cover == nil then o.cover = true end
    if o.align_top == nil then o.align_top = true end
    ui.draw_sprite_box(ui.get_hero_big_sprite(hero_idx), x, y, w, h, o)
end

function ui.draw_stage_thumb(level_idx, x, y, w, h, opts)
    local o = {}
    for k, v in pairs(opts or {}) do o[k] = v end
    if o.cover == nil then o.cover = true end
    ui.draw_sprite_box(ui.get_stage_sprite(level_idx), x, y, w, h, o)
end

return ui
