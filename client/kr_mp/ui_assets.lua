-- KR-MP Ironhide Native Parchment & Hand-Hewn Oak Widget Library (V2)
-- Re-exports base theme, transforms, fonts, and sprite loaders from ui_sprites.lua
-- so existing callers importing this module keep the exact same public API.
local ui = require("kr_mp.ui_sprites")

local _grain_quad_cache = {}
local function get_grain_quad(iw, ih, gw, gh)
    local G = love and love.graphics
    if not (G and G.newQuad and gw > 0 and gh > 0) then return nil end
    local key = string.format("%d:%d:%d:%d", iw, ih, gw, gh)
    local q = _grain_quad_cache[key]
    if q ~= nil then return q or nil end
    local ok, nq = pcall(G.newQuad, 0, 0, iw, ih, gw, gh)
    _grain_quad_cache[key] = (ok and nq) or false
    return (ok and nq) or nil
end

-- === Ironhide V2 Parchment & Hand-Hewn Oak War-Table Shell (No Canvas — Safe on LÖVE 0.10.2 & Android GL) ===
function ui.draw_ironhide_war_table(px, py, pw, ph, banner_title, font_banner)
    local G = love.graphics
    local T = ui.THEME

    -- 1. Deep soft war-table drop shadow
    G.setColor(0, 0, 0, 88)
    G.rectangle("fill", px - 6, py + 8, pw + 12, ph + 8, 16, 16)
    G.setColor(0, 0, 0, 128)
    G.rectangle("fill", px - 2, py + 4, pw + 4, ph + 3, 14, 14)

    -- 2. Hand-Hewn Dark Oak Outer Timber Frame
    ui.draw_vgrad_rect(px, py, pw, ph, T.wood_top, T.wood_bot, 13)
    -- Subtle vertical oak grain lines
    G.setColor(255, 212, 148, 14)
    G.setLineWidth(1)
    for gx = px + 14, px + pw - 14, 16 do
        G.line(gx, py + 3, gx, py + ph - 3)
    end
    -- Upper timber bevel highlight & bottom dark groove
    G.setColor(T.wood_hi[1], T.wood_hi[2], T.wood_hi[3], T.wood_hi[4])
    G.setLineWidth(2)
    G.line(px + 12, py + 2.5, px + pw - 12, py + 2.5)
    -- Thick Ironhide comic ink outer outline
    G.setColor(T.ink_dark[1], T.ink_dark[2], T.ink_dark[3], 255)
    G.setLineWidth(3)
    G.rectangle("line", px, py, pw, ph, 13, 13)

    -- 3. Sunlit Aged Parchment Inner Spread
    local ix, iy, iw, ih = px + 11, py + 11, pw - 22, ph - 22
    ui.draw_vgrad_rect(ix, iy, iw, ih, T.parchment_top, T.parchment_bot, 9)

    -- Single-draw repeating handmade paper grain (128x128 POT texture: zero scissor flush!)
    local grain = ui.get_ext_image("parchment_grain.png", true)
    if grain then
        local gw, gh = grain:getWidth(), grain:getHeight()
        local gq = get_grain_quad(iw - 4, ih - 4, gw, gh)
        if gq then
            G.setColor(255, 255, 255, 165)
            G.draw(grain, gq, ix + 2, iy + 2)
        else
            local prev_sx, prev_sy, prev_sw, prev_sh = G.getScissor()
            ui.set_scissor_logical(ix + 2, iy + 2, iw - 4, ih - 4)
            G.setColor(255, 255, 255, 165)
            for ty = iy, iy + ih, gh do
                for tx = ix, ix + iw, gw do
                    G.draw(grain, tx, ty)
                end
            end
            if prev_sx then G.setScissor(prev_sx, prev_sy, prev_sw, prev_sh) else G.setScissor() end
        end
    end

    -- Subtle burnt sepia bottom/side inner vignette
    G.setColor(138, 86, 32, 34)
    G.setLineWidth(6)
    G.rectangle("line", ix + 3, iy + 3, iw - 6, ih - 6, 7, 7)

    -- Subtle sepia compass rose watermark in upper-right
    local compass = ui.get_ext_image("compass_rose.png")
    if compass then
        G.setColor(255, 255, 255, 26)
        G.draw(compass, ix + iw - 178, iy + 18, 0, 0.92, 0.92)
    end

    -- Hand-inked double parchment inner border
    G.setColor(T.parchment_edge[1], T.parchment_edge[2], T.parchment_edge[3], 235)
    G.setLineWidth(2)
    G.rectangle("line", ix, iy, iw, ih, 9, 9)
    G.setColor(T.parchment_line[1], T.parchment_line[2], T.parchment_line[3], T.parchment_line[4])
    G.setLineWidth(1)
    G.rectangle("line", ix + 6, iy + 6, iw - 12, ih - 12, 6, 6)

    -- 4. Four Forged Wrought-Iron Corner Brackets with Brass Rivets
    local corner = ui.get_ext_image("iron_corner.png")
    if corner then
        local cw, ch = corner:getWidth(), corner:getHeight()
        local sc = 0.86
        local dw, dh = cw * sc, ch * sc
        G.setColor(255, 255, 255, 255)
        G.draw(corner, px - 3, py - 3, 0, sc, sc)                               -- TL
        G.draw(corner, px + pw + 3, py - 3, 0, -sc, sc)                         -- TR
        G.draw(corner, px - 3, py + ph + 3, 0, sc, -sc)                         -- BL
        G.draw(corner, px + pw + 3, py + ph + 3, 0, -sc, -sc)                   -- BR
        local _ = dw + dh
    end

    -- 5. Protruding Royal Crimson Silk Banner centered cleanly across top timber edge!
    local ribbon = ui.get_ext_image("ribbon_banner.png")
    if ribbon then
        local rw, rh = ribbon:getWidth(), ribbon:getHeight()
        local rsc = math.min(0.88, (pw * 0.56) / rw)
        local drw, drh = rw * rsc, rh * rsc
        local rx = math.floor(px + (pw - drw) * 0.5)
        local ry = math.floor(py - drh * 0.44)
        G.setColor(255, 255, 255, 255)
        G.draw(ribbon, rx, ry, 0, rsc, rsc)
        if banner_title and #banner_title > 0 then
            local fh = font_banner and ui.font_h(font_banner) or 16
            -- Perfectly centered INSIDE the inner stitched gold field!
            local ty = ry + drh * 0.48 - fh * 0.5
            ui.print_shadow(banner_title, rx, ty, T.gold_bright, drw, "center", { 52, 8, 5, 235 }, font_banner)
        end
    end
end

-- Recessed Dark-Oak Velvet Armory Tray (for 12-tower deck or room notice board)
function ui.draw_armory_tray(x, y, w, h, radius)
    local G = love.graphics
    local T = ui.THEME
    local r = radius or 9
    -- Warm parchment catch-light under tray lip
    G.setColor(255, 248, 224, 155)
    G.rectangle("fill", x, y + 2, w, h, r, r)
    -- Dark oak interior
    ui.draw_vgrad_rect(x, y, w, h, T.armory_top, T.armory_bot, r)
    -- Recessed top drop shadow inside tray
    G.setColor(0, 0, 0, 95)
    G.rectangle("fill", x + 3, y + 2, w - 6, 7, 3, 3)
    -- Dark comic ink border
    G.setColor(T.ink_dark[1], T.ink_dark[2], T.ink_dark[3], 255)
    G.setLineWidth(2.2)
    G.rectangle("line", x, y, w, h, r, r)
end

-- Pinned Parchment Card with optional 3D Brass Thumbtack at top center
function ui.draw_parchment_card(x, y, w, h, opts)
    local G = love.graphics
    local T = ui.THEME
    opts = opts or {}
    local r = opts.radius or 8
    -- Soft drop shadow onto parchment
    G.setColor(58, 32, 10, 52)
    G.rectangle("fill", x + 1, y + 3, w, h, r, r)
    ui.draw_vgrad_rect(x, y, w, h, opts.top or T.parchment_card, opts.bot or T.parchment_card2, r)
    local bc = opts.border or { 142, 98, 44, 235 }
    G.setColor(bc[1], bc[2], bc[3], bc[4] or 235)
    G.setLineWidth(opts.border_w or 1.6)
    G.rectangle("line", x, y, w, h, r, r)

    if opts.thumbtack then
        ui.draw_brass_rivet(x + w * 0.5, y, 6.5)
    end
end

-- 3D Hammered Brass Rivet / Map Thumbtack
function ui.draw_brass_rivet(cx, cy, r)
    local G = love.graphics
    r = r or 5
    G.setColor(28, 14, 4, 140)
    G.circle("fill", cx + 0.8, cy + 2.0, r + 0.6)
    G.setColor(186, 134, 50, 255)
    G.circle("fill", cx, cy, r)
    G.setColor(246, 206, 118, 255)
    G.circle("fill", cx - r * 0.12, cy - r * 0.14, r * 0.72)
    G.setColor(255, 248, 210, 230)
    G.circle("fill", cx - r * 0.3, cy - r * 0.32, r * 0.28)
    G.setColor(44, 22, 8, 255)
    G.setLineWidth(1.3)
    G.circle("line", cx, cy, r)
end

-- Crisp vector icons for wax seals
local function draw_seal_check(cx, cy, sz, col, sh)
    local G = love.graphics
    local x1, y1 = cx - sz * 0.48, cy + sz * 0.02
    local x2, y2 = cx - sz * 0.12, cy + sz * 0.38
    local x3, y3 = cx + sz * 0.52, cy - sz * 0.36
    G.setLineJoin("bevel")
    G.setLineWidth(sz * 0.28)
    G.setColor(sh[1], sh[2], sh[3], sh[4] or 220)
    G.line(x1, y1 + 1.1, x2, y2 + 1.1, x3, y3 + 1.1)
    G.setColor(col[1], col[2], col[3], col[4] or 255)
    G.line(x1, y1, x2, y2, x3, y3)
end

local function draw_seal_dots(cx, cy, r, col, sh)
    local G = love.graphics
    for i = -1, 1 do
        local dx = cx + i * r * 3.1
        G.setColor(sh[1], sh[2], sh[3], sh[4] or 210)
        G.circle("fill", dx, cy + 1, r)
        G.setColor(col[1], col[2], col[3], col[4] or 255)
        G.circle("fill", dx, cy, r)
    end
end

-- Precomputed 36-vertex scalloped royal wax seal trig table (zero per-frame trig & table GC)
local SEAL_N = 36
local SEAL_COS, SEAL_SIN, SEAL_PTS = {}, {}, {}
for i = 0, SEAL_N - 1 do
    local a = (i / SEAL_N) * math.pi * 2
    local m = (i % 2 == 0) and 1.0 or 0.87
    SEAL_COS[i + 1] = math.cos(a) * m
    SEAL_SIN[i + 1] = math.sin(a) * m
end

-- Smooth high-segment scalloped royal wax seal (emerald for ready, rich amber-gold for waiting/joined)
local function draw_scalloped_vector_seal(cx, cy, rad, is_emerald)
    local G = love.graphics
    for i = 1, SEAL_N do
        SEAL_PTS[i * 2 - 1] = cx + SEAL_COS[i] * rad
        SEAL_PTS[i * 2] = cy + SEAL_SIN[i] * rad
    end
    local pts = SEAL_PTS
    local body_c = is_emerald and { 34, 146, 62, 255 } or { 166, 102, 28, 255 }
    local ink_c  = is_emerald and { 12, 54, 24, 255 }  or { 62, 32, 8, 255 }
    local disc_c = is_emerald and { 22, 108, 46, 255 } or { 126, 74, 16, 255 }
    local gloss_c = is_emerald and { 200, 255, 206, 155 } or { 255, 236, 186, 155 }

    -- Soft drop shadow
    G.setColor(14, 7, 3, 155)
    G.circle("fill", cx + 1.2, cy + 2.6, rad * 0.96, 48)
    -- Scalloped wax body + dark comic ink contour
    G.setColor(body_c[1], body_c[2], body_c[3], body_c[4])
    G.polygon("fill", pts)
    G.setColor(ink_c[1], ink_c[2], ink_c[3], ink_c[4])
    G.setLineWidth(2.0)
    G.polygon("line", pts)
    -- Recessed inner seal bed (smooth 48 segments!)
    G.setColor(disc_c[1], disc_c[2], disc_c[3], disc_c[4])
    G.circle("fill", cx, cy, rad * 0.74, 48)
    -- Subtle inner shadow ring for stamped depth
    G.setColor(ink_c[1], ink_c[2], ink_c[3], 90)
    G.setLineWidth(1.5)
    G.circle("line", cx, cy, rad * 0.69, 48)
    -- Specular glossy highlight arc on upper-left rim
    G.setColor(gloss_c[1], gloss_c[2], gloss_c[3], gloss_c[4])
    G.setLineWidth(2.2)
    G.arc("line", "open", cx, cy, rad * 0.80, -math.pi * 0.84, -math.pi * 0.36, 24)
    -- Smooth embossed gold inner circle (48 segments, generous clearance around text!)
    G.setColor(248, 224, 146, 242)
    G.setLineWidth(1.6)
    G.circle("line", cx, cy, rad * 0.72, 48)
end

local function draw_scalloped_emerald_seal(cx, cy, rad)
    draw_scalloped_vector_seal(cx, cy, rad, true)
end

local function draw_png_seal(cx, cy, rad, is_red)
    local G = love.graphics
    local img = ui.get_ext_image(is_red and "wax_seal_red.png" or "wax_seal_amber.png")
    local sz = rad * 2
    if img then
        local sc = sz / img:getWidth()
        G.setColor(255, 255, 255, 255)
        G.draw(img, cx - rad, cy - rad, 0, sc, sc)
    else
        G.setColor(is_red and 172 or 136, is_red and 32 or 88, is_red and 32 or 40, 255)
        G.circle("fill", cx, cy, rad)
        G.setColor(64, 12, 10, 255)
        G.setLineWidth(1.8)
        G.circle("line", cx, cy, rad)
    end
end

-- Redesigned Embossed Scalloped Wax Seal (supports 4 live-switchable styles: ribbon / callig / stack / medal)
-- status: "ready" | "joined" | "waiting"
function ui.draw_wax_seal(cx, cy, radius, status, font_map, style_override)
    local G = love.graphics
    local style = style_override or ui.seal_style or "ribbon"
    local is_ready = (status == "ready" or status == true)
    local is_joined = (status == "joined")
    local fm = type(font_map) == "table" and font_map or {}

    if style == "ribbon" then
        -- 方案 A：徽标蜡封 + 底部金边小缎带（已就绪 / 等待中 / 已入房）
        local rad = math.max(20, (radius or 24) - 2)
        if is_ready then
            draw_scalloped_emerald_seal(cx, cy - 2, rad)
            draw_seal_check(cx, cy - 2, 13.5, { 255, 248, 214, 255 }, { 14, 52, 22, 235 })
        else
            draw_png_seal(cx, cy - 2, rad, false)
            draw_seal_dots(cx + 0.5, cy - 1, 2.2, { 255, 244, 206, 255 }, { 54, 24, 6, 235 })
        end
        local rw, rh = 52, 16
        local rx, ry = cx - rw * 0.5, cy + 11
        local rc1 = is_ready and { 42, 152, 64, 255 } or { 166, 98, 24, 255 }
        local rc2 = is_ready and { 24, 96, 38, 255 } or { 112, 60, 12, 255 }
        G.setColor(18, 8, 4, 155)
        G.rectangle("fill", rx - 1, ry + 2, rw + 2, rh + 1, 4, 4)
        ui.draw_vgrad_rect(rx, ry, rw, rh, rc1, rc2, 4)
        G.setColor(246, 214, 134, 245)
        G.setLineWidth(1.3)
        G.rectangle("line", rx, ry, rw, rh, 4, 4)
        local lbl = is_ready and "已就绪" or (is_joined and "已入房" or "等待中")
        local tf = fm.seal or fm.tiny_bold
        ui.print_shadow(lbl, rx, ry + (rh - ui.font_h(tf)) * 0.5, { 255, 250, 230, 255 }, rw, "center", { 24, 12, 4, 235 }, tf)

    elseif style == "callig" then
        -- 方案 1 精修：大号平滑翡翠/琥珀皇家蜡封圆章 + 官配 JIMOJW 双字居中（内环留白充足、绝不穿模）
        local rad = math.max(27, radius or 28)
        draw_scalloped_vector_seal(cx, cy, rad, is_ready)
        local lbl = is_ready and "就绪" or (is_joined and "已入" or "等待")
        local tf = fm.seal_disp or fm.small_bold
        ui.print_shadow(lbl, cx - rad, cy - ui.font_h(tf) * 0.5,
            { 255, 248, 214, 255 }, rad * 2, "center",
            is_ready and { 10, 44, 18, 245 } or { 50, 22, 5, 245 }, tf)

    elseif style == "stack" then
        -- 方案 C：原版朱红/琥珀蜡封 + 内圈图标双行精排（√ 就绪 / ••• 等待）
        local rad = (radius or 24) + 1
        draw_png_seal(cx, cy, rad, is_ready)
        local tf = fm.seal or fm.tiny_bold
        if is_ready then
            draw_seal_check(cx + 0.5, cy - 6.5, 9.5, { 255, 236, 156, 255 }, { 54, 10, 8, 240 })
            ui.print_shadow("就绪", cx - rad + 0.5, cy + 1.5, { 255, 246, 214, 255 }, rad * 2, "center", { 54, 10, 8, 240 }, tf)
        else
            draw_seal_dots(cx + 0.5, cy - 6, 1.9, { 255, 236, 166, 255 }, { 54, 24, 6, 240 })
            ui.print_shadow(is_joined and "已入" or "等待", cx - rad + 0.5, cy + 1.5, { 255, 246, 214, 255 }, rad * 2, "center", { 54, 24, 6, 240 }, tf)
        end

    else
        -- 方案 D：双飘带皇家勋章 + 图标与主字体双行
        local rad = radius or 24
        local tc1 = is_ready and { 38, 134, 58, 255 } or { 158, 94, 24, 255 }
        local tbd = is_ready and { 16, 56, 24, 255 } or { 68, 36, 8, 255 }
        G.setColor(tc1[1], tc1[2], tc1[3], 255)
        G.polygon("fill", cx - 11, cy + 12, cx - 2, cy + 14, cx - 5, cy + 36, cx - 10, cy + 30, cx - 15, cy + 34)
        G.polygon("fill", cx + 2, cy + 14, cx + 11, cy + 12, cx + 15, cy + 34, cx + 10, cy + 30, cx + 5, cy + 36)
        G.setColor(tbd[1], tbd[2], tbd[3], 255)
        G.setLineWidth(1.4)
        G.polygon("line", cx - 11, cy + 12, cx - 2, cy + 14, cx - 5, cy + 36, cx - 10, cy + 30, cx - 15, cy + 34)
        G.polygon("line", cx + 2, cy + 14, cx + 11, cy + 12, cx + 15, cy + 34, cx + 10, cy + 30, cx + 5, cy + 36)
        if is_ready then
            draw_scalloped_emerald_seal(cx, cy, rad)
            draw_seal_check(cx, cy - 6.5, 9.5, { 255, 242, 168, 255 }, { 14, 52, 22, 240 })
            local tf = fm.seal_small or fm.seal
            ui.print_shadow("就绪", cx - rad, cy + 1.5, { 255, 250, 224, 255 }, rad * 2, "center", { 14, 52, 22, 240 }, tf)
        else
            draw_png_seal(cx, cy, rad, false)
            draw_seal_dots(cx + 0.5, cy - 6, 1.9, { 255, 238, 174, 255 }, { 54, 24, 6, 240 })
            local tf = fm.seal_small or fm.seal
            ui.print_shadow(is_joined and "已入" or "等待", cx - rad + 0.5, cy + 1.5, { 255, 246, 214, 255 }, rad * 2, "center", { 54, 24, 6, 240 }, tf)
        end
    end
end

-- Sleek Pill Badge
function ui.draw_pill(x, y, w, h, text, bg, border, fg, font)
    local G = love.graphics
    local r = math.floor(h * 0.5)
    G.setColor(bg[1], bg[2], bg[3], bg[4] or 235)
    G.rectangle("fill", x, y, w, h, r, r)
    if border then
        G.setColor(border[1], border[2], border[3], border[4] or 220)
        G.setLineWidth(1.2)
        G.rectangle("line", x, y, w, h, r, r)
    end
    if text and #text > 0 then
        local fh = font and ui.font_h(font) or 11
        local ty = y + (h - fh) * 0.5
        ui.text(text, x, ty, fg, font, w, "center")
    end
end

-- Crisp Vector Gold Coin Icon
function ui.draw_coin_icon(cx, cy, r)
    local G = love.graphics
    r = r or 5.5
    G.setColor(44, 22, 6, 220)
    G.circle("fill", cx, cy + 1, r + 0.8)
    G.setColor(178, 118, 22, 255)
    G.circle("fill", cx, cy, r)
    G.setColor(252, 210, 82, 255)
    G.circle("fill", cx, cy, r - 1.3)
    G.setColor(255, 246, 186, 235)
    G.circle("fill", cx - r * 0.25, cy - r * 0.25, r * 0.34)
    G.setColor(98, 56, 12, 235)
    G.setLineWidth(1.1)
    G.circle("line", cx, cy, r)
end

-- Live Latency Crystal Dot
function ui.draw_ping_dot(cx, cy, rtt, connected)
    local G = love.graphics
    local cr, cg, cb
    if connected == false then
        cr, cg, cb = 236, 168, 48
    elseif (rtt or 0) <= 55 then
        cr, cg, cb = 52, 216, 122
    elseif (rtt or 0) <= 130 then
        cr, cg, cb = 244, 184, 56
    else
        cr, cg, cb = 238, 76, 72
    end
    G.setColor(cr, cg, cb, 78)
    G.circle("fill", cx, cy, 6.2)
    G.setColor(cr, cg, cb, 255)
    G.circle("fill", cx, cy, 3.6)
    G.setColor(255, 255, 255, 155)
    G.circle("fill", cx - 1, cy - 1, 1.2)
end

-- === Tactile Ironhide Button Renderer ===
-- Supports styles: "battle" (3D glossy emerald CTA), "wood", "crimson", "parchment", "azure", "input", "hero_tile", "tower_tile"
local function draw_input_button(G, T, b, hover, font_map, r)
    local focused = b.focused == true
    G.setColor(255, 252, 242, 252)
    G.rectangle("fill", b.x, b.y, b.w, b.h, r, r)
    G.setColor(96, 62, 24, 52)
    G.rectangle("fill", b.x + 2, b.y + 1, b.w - 4, 4, 2, 2)
    local bc = focused and { 196, 118, 22, 255 } or (hover and { 156, 102, 42, 255 } or { 138, 96, 46, 225 })
    G.setColor(bc[1], bc[2], bc[3], bc[4])
    G.setLineWidth(focused and 2.2 or 1.6)
    G.rectangle("line", b.x, b.y, b.w, b.h, r, r)

    local f = (b.small and font_map.small) or font_map.main
    local fh = f and ui.font_h(f) or 13
    ui.text(b.label or "", b.x + 9, b.y + (b.h - fh) * 0.5, b.placeholder and T.ink_muted or T.ink_text, f, b.w - 18, "left")
end

local function draw_tile_checkmark(G, font_map, x, y, bg_col, rim_col)
    G.setColor(bg_col[1], bg_col[2], bg_col[3], 255)
    G.rectangle("fill", x, y, 14, 14, 4, 4)
    G.setColor(rim_col[1], rim_col[2], rim_col[3], rim_col[4] or 240)
    G.setLineWidth(1)
    G.rectangle("line", x, y, 14, 14, 4, 4)
    local cf = font_map.tiny_bold or font_map.tiny
    local cfh = cf and ui.font_h(cf) or 11
    ui.text("√", x, y + (14 - cfh) * 0.5, { 255, 255, 255, 255 }, cf, 14, "center")
end

local function draw_hero_tile_button(G, T, b, hover, font_map, r)
    local sel = b.selected == true
    local top_c = sel and (b.is_p1 and { 210, 232, 252, 255 } or { 252, 218, 218, 255 })
        or (hover and { 255, 248, 228, 255 } or { 248, 236, 206, 250 })
    local bot_c = sel and (b.is_p1 and { 182, 214, 248, 255 } or { 244, 194, 196, 255 })
        or (hover and { 244, 224, 180, 255 } or { 234, 212, 168, 250 })
    G.setColor(48, 26, 8, 55)
    G.rectangle("fill", b.x + 1, b.y + 2, b.w, b.h, r, r)
    ui.draw_vgrad_rect(b.x, b.y, b.w, b.h, top_c, bot_c, r)

    local bc = sel and (b.is_p1 and T.p1_border or T.p2_border)
        or (hover and { 126, 76, 26, 255 } or { 164, 124, 68, 225 })
    G.setColor(bc[1], bc[2], bc[3], bc[4])
    G.setLineWidth(sel and 2.4 or (hover and 1.8 or 1.3))
    G.rectangle("line", b.x, b.y, b.w, b.h, r, r)

    local isz = b.icon_size or (b.h - 10)
    ui.draw_hero_portrait(b.hero_idx, b.x + 5, b.y + math.floor((b.h - isz) * 0.5), isz, isz, {
        radius = 5, pad = 1, border = sel and bc or { 112, 74, 34, 235 }, border_w = 1.5,
    })
    local tx = b.x + isz + 9
    local tw = math.max(10, b.x + b.w - tx - (sel and 19 or 4))
    local lbl = b.label or ""
    local f = font_map.small_bold or font_map.small or font_map.main
    if f and font_map.tiny and ui.font_w(f, lbl) > tw then f = font_map.tiny end
    local fh = f and ui.font_h(f) or 12
    ui.text(lbl, tx, b.y + b.h * 0.5 - fh - 1, T.ink_text, f)
    if b.sub_label and font_map.tiny then
        ui.text(b.sub_label, tx, b.y + b.h * 0.5 + 3, T.ink_sub, font_map.tiny)
    end
    if sel then
        draw_tile_checkmark(G, font_map, b.x + b.w - 17, b.y + 4, b.is_p1 and T.p1_top or T.p2_top, { 255, 240, 190, 240 })
    end
end

local function draw_tower_tile_button(G, T, b, hover, font_map, r)
    local sel = b.selected == true
    local top_c = sel and { 222, 242, 206, 255 } or (hover and { 255, 248, 228, 255 } or { 246, 232, 198, 245 })
    local bot_c = sel and { 196, 228, 174, 255 } or (hover and { 242, 220, 174, 255 } or { 232, 210, 164, 245 })
    G.setColor(48, 26, 8, 48)
    G.rectangle("fill", b.x + 1, b.y + 2, b.w, b.h, r, r)
    ui.draw_vgrad_rect(b.x, b.y, b.w, b.h, top_c, bot_c, r)

    local bc = sel and { 42, 122, 52, 255 } or (hover and { 126, 76, 26, 255 } or { 166, 126, 70, 220 })
    G.setColor(bc[1], bc[2], bc[3], bc[4])
    G.setLineWidth(sel and 2.2 or (hover and 1.7 or 1.3))
    G.rectangle("line", b.x, b.y, b.w, b.h, r, r)

    local isz = b.icon_size or (b.h - 10)
    ui.draw_tower_icon(b.tower_idx, b.x + 5, b.y + math.floor((b.h - isz) * 0.5), isz, isz, {
        radius = 5, pad = 1, bg = { 34, 19, 9, 250 },
        border = sel and T.gold_mid or { 118, 82, 42, 230 }, border_w = 1.4,
    })
    local tx = b.x + isz + 10
    local tw = math.max(10, b.x + b.w - tx - (sel and 19 or 4))
    local lbl = b.label or ""
    local f = font_map.small_bold or font_map.small or font_map.main
    if f and font_map.tiny and ui.font_w(f, lbl) > tw then f = font_map.tiny end
    local fh = f and ui.font_h(f) or 12
    ui.text(lbl, tx, b.y + b.h * 0.5 - fh, T.ink_text, f, tw, "left")
    if b.sub_label and font_map.tiny then
        ui.text(b.sub_label, tx, b.y + b.h * 0.5 + 2, sel and { 34, 108, 42, 255 } or T.ink_muted, font_map.tiny, tw, "left")
    end
    if sel then
        draw_tile_checkmark(G, font_map, b.x + b.w - 17, b.y + 4, { 44, 138, 56, 255 }, { 255, 248, 220, 240 })
    end
end

local SPECIAL_BUTTON_DRAWERS = {
    input = draw_input_button,
    hero_tile = draw_hero_tile_button,
    tower_tile = draw_tower_tile_button,
}

local function resolve_sculpted_palette(style, b, hover, disabled, T)
    if style == "battle" then
        if disabled then
            return 4, { 132, 124, 110, 235 }, { 96, 88, 76, 235 }, { 62, 56, 48, 240 }, { 56, 48, 38, 240 }, { 226, 220, 206, 210 }, { 30, 24, 16, 160 }
        end
        return 4, hover and { 122, 234, 96, 255 } or T.emerald_top, hover and { 46, 144, 34, 255 } or T.emerald_bot,
            { 24, 66, 16, 255 }, T.emerald_ink, { 255, 254, 244, 255 }, { 12, 46, 8, 235 }
    elseif style == "crimson" then
        return 3, hover and { 236, 98, 86, 255 } or T.crimson_top, hover and { 164, 42, 36, 255 } or T.crimson_bot,
            { 76, 16, 14, 255 }, T.crimson_ink, { 255, 244, 238, 255 }, { 54, 8, 6, 225 }
    elseif style == "azure" then
        return 3, hover and { 62, 128, 204, 255 } or { 46, 108, 178, 255 }, hover and { 36, 84, 144, 255 } or { 28, 68, 120, 255 },
            { 16, 40, 74, 255 }, { 18, 42, 76, 255 }, { 244, 250, 255, 255 }, { 10, 24, 48, 225 }
    elseif style == "parchment" then
        local act = b.active or b.selected
        return 2,
            act and { 222, 242, 206, 255 } or (hover and { 255, 250, 234, 255 } or { 252, 242, 218, 255 }),
            act and { 192, 226, 170, 255 } or (hover and { 244, 224, 182, 255 } or { 234, 210, 162, 255 }),
            act and { 42, 104, 46, 255 } or { 126, 86, 38, 255 },
            act and { 38, 114, 48, 255 } or { 138, 96, 44, 255 },
            b.fg or T.ink_text, nil
    end
    local act = b.active or b.selected
    return 3,
        act and { 162, 104, 46, 255 } or (hover and { 150, 98, 56, 255 } or { 132, 85, 50, 255 }),
        act and { 114, 68, 26, 255 } or (hover and { 92, 54, 28, 255 } or { 74, 42, 20, 255 }),
        { 34, 17, 6, 255 }, { 34, 17, 6, 255 }, { 255, 240, 202, 255 }, { 22, 10, 3, 220 }
end

function ui.draw_button(b, hover, font_map)
    local G, T = love.graphics, ui.THEME
    local r = b.radius or 7
    local style = b.style or "wood"
    local special = SPECIAL_BUTTON_DRAWERS[style]
    if special then
        special(G, T, b, hover, font_map, r)
        return
    end

    local disabled = b.disabled == true
    local bevel_h, top_c, bot_c, lip_c, rim_c, fg_c, sh_c = resolve_sculpted_palette(style, b, hover, disabled, T)
    if b.fg then fg_c = b.fg end

    G.setColor(0, 0, 0, 72)
    G.rectangle("fill", b.x + 1, b.y + bevel_h + 2, b.w, b.h, r, r)
    G.setColor(lip_c[1], lip_c[2], lip_c[3], lip_c[4])
    G.rectangle("fill", b.x, b.y + bevel_h, b.w, b.h, r, r)
    ui.draw_vgrad_rect(b.x, b.y, b.w, b.h, top_c, bot_c, r)

    if not disabled then
        if style == "battle" then
            G.setColor(238, 255, 208, 76)
            G.rectangle("fill", b.x + 8, b.y + 3, b.w - 16, math.max(5, math.floor(b.h * 0.30)), r - 2, r - 2)
            if b.w >= 200 and b.rivets ~= false then
                ui.draw_brass_rivet(b.x + 22, b.y + b.h * 0.5, 4.5)
                ui.draw_brass_rivet(b.x + b.w - 22, b.y + b.h * 0.5, 4.5)
            end
        elseif style == "parchment" then
            G.setColor(255, 255, 255, 130)
            G.line(b.x + 6, b.y + 1.5, b.x + b.w - 6, b.y + 1.5)
        else
            G.setColor(255, 232, 185, hover and 56 or 38)
            G.rectangle("fill", b.x + 4, b.y + 2, b.w - 8, math.max(4, math.floor(b.h * 0.32)), r - 2, r - 2)
        end
    end

    G.setColor(rim_c[1], rim_c[2], rim_c[3], rim_c[4])
    G.setLineWidth(style == "battle" and 2.4 or 1.8)
    G.rectangle("line", b.x, b.y, b.w, b.h, r, r)

    local use_bold = (style ~= "parchment")
    local f
    if b.large and font_map.title then
        f = font_map.title
    elseif b.tiny then
        f = (use_bold and font_map.tiny_bold) or font_map.tiny
    elseif b.small then
        f = (use_bold and font_map.small_bold) or font_map.small
    else
        f = (use_bold and font_map.main_bold) or font_map.main
    end

    local lbl = b.label or ""
    local lines = 1
    for _ in lbl:gmatch("\n") do lines = lines + 1 end
    local fh = f and ui.font_h(f) or 13
    local ty = b.y + (b.h - (fh * lines + (lines - 1) * 2)) * 0.5
    if sh_c then
        ui.print_shadow(lbl, b.x + 4, ty, fg_c, b.w - 8, "center", sh_c, f)
    else
        ui.text(lbl, b.x + 4, ty, fg_c, f, b.w - 8, "center")
    end
end

local EQ_WEIGHTS = { 0.62, 0.94, 1.0, 0.86, 0.58 }
local EQ_FREQS   = { 13.5, 17.2, 11.8, 15.6, 19.1 }
local EQ_PHASES  = { 0.0, 1.4, 2.7, 0.8, 3.9 }

-- Animated 5-bar broadcast voice equalizer (purely visual, driven by wall clock; never touches sim/PRNG)
function ui.draw_voice_eq(x, y, w, h, level, active, col_hi, col_lo)
    local G = love.graphics
    local n = 5
    local gap = 2
    local bw = math.max(2, math.floor((w - (n - 1) * gap) / n))
    local total_w = bw * n + gap * (n - 1)
    local sx = x + math.floor((w - total_w) * 0.5)
    local t = (love.timer and love.timer.getTime and love.timer.getTime()) or 0
    local lvl = math.max(0, math.min(1, tonumber(level) or 0))
    local hi = col_hi or { 104, 244, 152, 255 }
    local lo = col_lo or { 52, 186, 98, 220 }

    for i = 1, n do
        local bx = sx + (i - 1) * (bw + gap)
        local bh
        if active then
            local wave = 0.55 + 0.45 * math.sin(t * EQ_FREQS[i] + EQ_PHASES[i])
            local amp = math.max(0.20, math.min(1.0, (0.28 + lvl * 0.92) * EQ_WEIGHTS[i] * wave))
            bh = math.max(3, math.floor(h * amp + 0.5))
            local c = (amp > 0.62) and hi or lo
            G.setColor(c[1], c[2], c[3], c[4] or 255)
        else
            bh = 2
            G.setColor(lo[1], lo[2], lo[3], 95)
        end
        local by = y + (h - bh) * 0.5
        G.rectangle("fill", bx, by, bw, bh, 1.2, 1.2)
    end
end

-- Pulsing emerald/gold livestream speaking highlight around a card or portrait frame
function ui.draw_speaking_glow(x, y, w, h, radius, col, level)
    local G = love.graphics
    local t = (love.timer and love.timer.getTime and love.timer.getTime()) or 0
    local pulse = 0.65 + 0.35 * math.sin(t * 9.5)
    local lvl = math.max(0.25, math.min(1.0, tonumber(level) or 0.5))
    local r = radius or 10
    local c = col or { 96, 242, 146, 255 }
    G.setColor(c[1], c[2], c[3], math.floor(78 * pulse * lvl))
    G.setLineWidth(5.5)
    G.rectangle("line", x - 2, y - 2, w + 4, h + 4, r + 2, r + 2)
    G.setColor(c[1], c[2], c[3], math.floor(235 * (0.75 + 0.25 * pulse)))
    G.setLineWidth(2.4)
    G.rectangle("line", x, y, w, h, r, r)
end

return ui
