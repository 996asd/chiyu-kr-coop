-- KR-MP 2P Co-op World-Space Visual Overlays & Transient Pulse Engine (Pure Rendering — Zero Simulation Mutation)
-- Strictly wall-clock driven (love.timer.getTime); never creates store.entities and never consumes simulation PRNG.
local fonts = require("kr_mp.fonts")
local ping_wheel = require("kr_mp.ping_wheel")
local prng = require("kr_mp.prng")
local transport = require("kr_mp.transport")
local coop_hud = require("kr_mp.coop_hud")

local M = {}

local MAX_PULSES = 24
local GOLD_GAP_TTL_SEC = 12.0
local LOCAL_FEEDBACK_DUR = 0.65
local PEER_INTENT_DUR = 2.0
local GOLD_REQ_PULSE_DUR = 6.0

M.MAX_PULSES = MAX_PULSES
M.GOLD_GAP_TTL_SEC = GOLD_GAP_TTL_SEC

-- Fixed-capacity circular pulse ring buffer (zero unbounded memory growth, zero simulation state)
local _pulses = {}
local _pulse_head = 0
local _active_gold_gap = nil

local function now_sec()
    if love and love.timer and love.timer.getTime then
        return love.timer.getTime()
    end
    return 0
end

local LOCAL_KIND_COLORS = {
    move  = { 104, 224, 255 },
    cast  = { 255, 214, 92 },
    build = { 96, 238, 152 },
    rally = { 132, 206, 255 },
}

local function sanitize_label(raw, fallback, max_bytes)
    if type(raw) ~= "string" then return fallback end
    local s = raw:gsub("[%z\1-\31]", " "):gsub("%s+", " "):match("^%s*(.-)%s*$")
    if not s or #s == 0 then return fallback end
    local limit = max_bytes or 36
    if #s > limit then
        local cut = limit
        while cut > 1 do
            local b = s:byte(cut)
            if b < 128 or b >= 192 then break end
            cut = cut - 1
        end
        s = s:sub(1, math.max(1, cut - 1))
    end
    return s
end

local function push_pulse_slot(entry)
    _pulse_head = (_pulse_head % MAX_PULSES) + 1
    local slot = _pulses[_pulse_head]
    if not slot then
        slot = {}
        _pulses[_pulse_head] = slot
    end
    slot.category = entry.category
    slot.kind = entry.kind
    slot.pid = entry.pid
    slot.wx = entry.wx
    slot.wy = entry.wy
    slot.from_wx = entry.from_wx
    slot.from_wy = entry.from_wy
    slot.label = entry.label
    slot.col = entry.col
    slot.start_ts = entry.start_ts
    slot.end_ts = entry.end_ts
    return slot
end

-- 2A<->2B Contract: Pure-visual immediate confirmation pulse (local latency-hiding ring).
-- kind: "move" | "cast" | "build" | "rally"
function M.push_local_feedback(kind, x, y, label)
    if type(x) ~= "number" or type(y) ~= "number" then return nil end
    local k = (type(kind) == "string" and LOCAL_KIND_COLORS[kind]) and kind or "move"
    local now = now_sec()
    return push_pulse_slot({
        category = "local",
        kind = k,
        pid = 0,
        wx = x,
        wy = y,
        from_wx = nil,
        from_wy = nil,
        label = (type(label) == "string" and #label > 0) and sanitize_label(label, nil, 24) or nil,
        col = LOCAL_KIND_COLORS[k],
        start_ts = now,
        end_ts = now + LOCAL_FEEDBACK_DUR,
    })
end

-- Pure-visual teammate operational intent pulse (2s blue 1P / red 2P ring + optional motion arrow + tag).
function M.push_peer_intent(pid, kind, wx, wy, label, from_wx, from_wy)
    if type(wx) ~= "number" or type(wy) ~= "number" then return nil end
    local p = (tonumber(pid) == 2) and 2 or 1
    local now = now_sec()
    local col = (p == 1) and { 78, 190, 255 } or { 255, 98, 92 }
    local clean_lbl = sanitize_label(label, "行动", 24)
    return push_pulse_slot({
        category = "peer",
        kind = tostring(kind or "peer_move"),
        pid = p,
        wx = wx,
        wy = wy,
        from_wx = (type(from_wx) == "number") and from_wx or nil,
        from_wy = (type(from_wy) == "number") and from_wy or nil,
        label = string.format("%dP %s", p, clean_lbl),
        col = col,
        start_ts = now,
        end_ts = now + PEER_INTENT_DUR,
    })
end

-- Pure-visual gold-gap request beacon + optional active gap state (12s TTL for top-bar 1-click fill).
function M.push_gold_req_pulse(from_pid, wx, wy, needed, tower_name, record_gap)
    local amt = math.floor(tonumber(needed) or 0)
    if amt < 1 then return nil end
    local p = (tonumber(from_pid) == 2) and 2 or 1
    local tname = sanitize_label(tower_name, "防御塔", 30)
    local now = now_sec()
    if record_gap ~= false then
        _active_gold_gap = {
            needed = amt,
            tower_name = tname,
            from_pid = p,
            wx = tonumber(wx) or 0,
            wy = tonumber(wy) or 0,
            expires_at = now + GOLD_GAP_TTL_SEC,
        }
    end
    if type(wx) == "number" and type(wy) == "number" then
        return push_pulse_slot({
            category = "gold_req",
            kind = "gold_req",
            pid = p,
            wx = wx,
            wy = wy,
            from_wx = nil,
            from_wy = nil,
            label = string.format("%dP 差%d金·%s", p, amt, tname),
            col = { 255, 206, 68 },
            start_ts = now,
            end_ts = now + GOLD_REQ_PULSE_DUR,
        })
    end
    return nil
end

-- 2A<->2B Contract: Returns active teammate gold-gap request within 12s, else nil.
function M.get_active_gold_gap()
    if not _active_gold_gap then return nil end
    local now = now_sec()
    local rem = (_active_gold_gap.expires_at or 0) - now
    if rem <= 0 or (_active_gold_gap.needed or 0) <= 0 then
        _active_gold_gap = nil
        return nil
    end
    return {
        needed = _active_gold_gap.needed,
        tower_name = _active_gold_gap.tower_name,
        from_pid = _active_gold_gap.from_pid,
        expires_in = rem,
    }
end

function M.on_local_gold_sent(amount)
    if not _active_gold_gap then return end
    local sent = math.floor(tonumber(amount) or 0)
    if sent <= 0 then return end
    local left = (_active_gold_gap.needed or 0) - sent
    if left <= 0 then
        _active_gold_gap = nil
    else
        _active_gold_gap.needed = left
    end
end

function M.clear_active_gold_gap()
    _active_gold_gap = nil
end

function M.reset_visuals()
    for i = 1, MAX_PULSES do
        _pulses[i] = nil
    end
    _pulse_head = 0
    _active_gold_gap = nil
    coop_hud.reset()
end

function M.get_active_pulses(now)
    now = now or now_sec()
    local out = {}
    for i = 1, MAX_PULSES do
        local p = _pulses[i]
        if p and now < (p.end_ts or 0) then
            out[#out + 1] = p
        end
    end
    return out
end

function M.get_pulse_count(now)
    return #M.get_active_pulses(now)
end

-- Receive remote teammate gold-gap request (via VOICE l=-1 !PATCH:gold_req, !GOLDREQ:, or native GOLD_REQ).
function M.on_remote_gold_req(req, coop, overlay)
    if type(req) ~= "table" then return false end
    if coop and coop.is_active and not coop:is_active() then return false end
    local needed = math.floor(tonumber(req.needed) or 0)
    if needed < 1 or needed > 99999 then return false end
    local local_pid = (coop and coop.local_pid) or 1
    local from_pid = tonumber(req.pid) or (3 - local_pid)
    if from_pid ~= 1 and from_pid ~= 2 then
        from_pid = 3 - local_pid
    end
    local wx = tonumber(req.wx) or 0
    local wy = tonumber(req.wy) or 0
    local tname = sanitize_label(req.tower_name, "防御塔", 30)

    M.push_gold_req_pulse(from_pid, wx, wy, needed, tname, true)

    local ok_s, S = pcall(require, "sound_db")
    if ok_s and S and S.queue then
        prng:enter_visual()
        pcall(S.queue, S, "GUINotificationOpen")
        prng:exit_visual()
    end
    local ov = overlay or (coop and coop.overlay)
    if ov and ov.show_toast then
        ov:show_toast(string.format("%dP 求援：差 %d 金（%s），点顶栏「转金」可一键凑齐！", from_pid, needed, tname), 4.0)
    end
    return true
end

function M.try_handle_gold_req_msg(msg, coop, overlay)
    if type(msg) ~= "table" then return false end
    if msg.t == "GOLD_REQ" then
        return M.on_remote_gold_req(msg, coop, overlay)
    end
    if msg.t == "VOICE" and msg.l == transport.COMPAT_VOICE_L and type(msg.d) == "string" then
        local d = msg.d
        if d:sub(1, 9) == "!GOLDREQ:" then
            local ns, wxs, wys, tname = d:match("^!GOLDREQ:(%d+):([%-]?%d+%.?%d*):([%-]?%d+%.?%d*):(.*)$")
            if ns then
                return M.on_remote_gold_req({
                    pid = msg.pid,
                    needed = tonumber(ns),
                    wx = tonumber(wxs),
                    wy = tonumber(wys),
                    tower_name = tname,
                }, coop, overlay)
            end
            return true
        end
        local kind, payload = transport.decode_compat(msg)
        if kind == "patch" and type(payload) == "table" and type(payload.gold_req) == "table" then
            local gr = payload.gold_req
            if gr.pid == nil then gr.pid = msg.pid end
            M.on_remote_gold_req(gr, coop, overlay)
            return true
        end
    end
    return false
end

-- === Camera-Aware World -> Screen Transform (matches all/game.lua:draw_game()) ===

local function get_world_view_transform()
    if not game or not game.game_scale or not game.game_ref_origin then
        return nil
    end
    local gs = game.game_scale
    local rox, roy
    if game.camera then
        local c = game.camera
        local vcx = (c.view_left or 0) + (c.view_w or game.screen_w or 0) * 0.5
        local vcy = (c.view_top or 0) + (c.view_h or game.screen_h or 0) * 0.5
        local z = c.zoom or 1
        rox = -(c.x * z - vcx)
        roy = -(c.y * z - vcy)
        gs = gs * z
    else
        rox = game.game_ref_origin.x
        roy = game.game_ref_origin.y
    end
    if game.store and game.store.world_offset then
        rox = rox + (game.store.world_offset.x or 0)
        roy = roy + (game.store.world_offset.y or 0)
    end
    return rox, roy, gs, (game.ref_h or REF_H or 768)
end

local function world_to_screen(wx, wy, rox, roy, gs, ref_h)
    if not rox then
        rox, roy, gs, ref_h = get_world_view_transform()
        if not rox then return nil, nil end
    end
    return rox + wx * gs, roy + (ref_h - wy) * gs
end

-- Precomputed 19-point lower pedestal crescent (zero per-frame trig & zero table GC)
local ARC_SEGS = 18
local ARC_COS, ARC_SIN = {}, {}
for i = 0, ARC_SEGS do
    local a = math.pi * (0.14 + 0.72 * (i / ARC_SEGS))
    ARC_COS[i + 1] = math.cos(a)
    ARC_SIN[i + 1] = math.sin(a)
end
local ARC_PTS = {}
local RAW_PAIRS = pairs

local function draw_tower_marks(coop, G, rox, roy, scale, ref_h, sw_scr, sh_scr, bs, badge_font)
    if not (coop.show_tower_marks and coop.tower_mode == "owned") then return end
    local mini_font = fonts.get(10.5 * bs, "bold") or badge_font
    local mfh = mini_font and mini_font:getHeight() or math.floor(11 * bs)
    local iter_pairs = coop._raw_pairs or RAW_PAIRS
    for _, e in iter_pairs(game.store.entities) do
        if e and e.tower and e._mp_owner and e.pos and not e._kr_mp_local then
            local sx, sy = world_to_screen(e.pos.x, e.pos.y, rox, roy, scale, ref_h)
            if sx and sx >= -90 and sx <= sw_scr + 90 and sy >= -90 and sy <= sh_scr + 90 then
                local is_p1 = (e._mp_owner == 1)
                local cx, cy = sx, sy - 7 * scale
                local rx, ry = 31 * scale, 13 * scale
                for i = 1, ARC_SEGS + 1 do
                    ARC_PTS[i * 2 - 1] = cx + ARC_COS[i] * rx
                    ARC_PTS[i * 2] = cy + ARC_SIN[i] * ry
                end

                G.setLineWidth(4.0 * bs)
                if is_p1 then G.setColor(55, 165, 255, 60) else G.setColor(255, 78, 78, 60) end
                G.line(ARC_PTS)

                G.setLineWidth(1.6 * bs)
                if is_p1 then G.setColor(95, 198, 255, 215) else G.setColor(255, 110, 105, 215) end
                G.line(ARC_PTS)

                local pw = math.floor(23 * bs + 0.5)
                local ph = math.floor(14 * bs + 0.5)
                local bx = math.floor(cx - pw / 2 + 0.5)
                local by = math.floor(cy + ry - 5 * bs + 0.5)
                G.setColor(10, 16, 26, 200)
                G.rectangle("fill", bx, by, pw, ph, 5 * bs, 5 * bs)
                G.setLineWidth(1.2 * bs)
                if is_p1 then G.setColor(95, 198, 255, 235) else G.setColor(255, 110, 105, 235) end
                G.rectangle("line", bx, by, pw, ph, 5 * bs, 5 * bs)
                if mini_font then G.setFont(mini_font) end
                G.setColor(is_p1 and 155 or 255, is_p1 and 220 or 165, is_p1 and 255 or 165, 255)
                G.printf(is_p1 and "1P" or "2P", bx, math.floor(by + (ph - mfh) * 0.5 + 0.5), pw, "center")
            end
        end
    end
    if badge_font then G.setFont(badge_font) end
end

local function draw_dashed_arrow(G, x1, y1, x2, y2, col, alpha, bs)
    local dx, dy = x2 - x1, y2 - y1
    local dist = math.sqrt(dx * dx + dy * dy)
    if dist < 24 * bs then return end
    local ux, uy = dx / dist, dy / dist
    local dash, gap = 10 * bs, 7 * bs
    local pos = 10 * bs
    local end_pos = dist - 14 * bs
    G.setLineWidth(2.0 * bs)
    G.setColor(col[1], col[2], col[3], math.floor(alpha * 0.65))
    while pos < end_pos do
        local seg_end = math.min(end_pos, pos + dash)
        G.line(x1 + ux * pos, y1 + uy * pos, x1 + ux * seg_end, y1 + uy * seg_end)
        pos = seg_end + gap
    end
    -- Arrowhead chevron near destination
    local ah = 7.5 * bs
    local tx, ty = x1 + ux * end_pos, y1 + uy * end_pos
    local px, py = -uy, ux
    G.setColor(col[1], col[2], col[3], math.floor(alpha * 0.85))
    G.line(tx - ux * ah + px * ah * 0.55, ty - uy * ah + py * ah * 0.55, tx, ty,
        tx - ux * ah - px * ah * 0.55, ty - uy * ah - py * ah * 0.55)
end

local function draw_label_pill(G, sx, sy, text, col, alpha, bs, pill_font, pfh)
    if not text or #text == 0 then return end
    if pill_font then G.setFont(pill_font) end
    local tw = (pill_font and pill_font.getWidth) and pill_font:getWidth(text) or (#text * 6.5 * bs)
    local pw = math.floor(tw + 14 * bs + 0.5)
    local ph = math.floor(18 * bs + 0.5)
    local bx = math.floor(sx - pw * 0.5 + 0.5)
    local by = math.floor(sy - ph + 0.5)
    G.setColor(12, 14, 20, math.floor(205 * alpha))
    G.rectangle("fill", bx, by, pw, ph, 5 * bs, 5 * bs)
    G.setLineWidth(1.3 * bs)
    G.setColor(col[1], col[2], col[3], math.floor(235 * alpha))
    G.rectangle("line", bx, by, pw, ph, 5 * bs, 5 * bs)
    G.setColor(255, 250, 234, math.floor(255 * alpha))
    G.printf(text, bx, math.floor(by + (ph - pfh) * 0.5 + 0.5), pw, "center")
end

local function draw_pulses(G, rox, roy, scale, ref_h, sw_scr, sh_scr, bs, badge_font)
    local now = now_sec()
    local pill_font = fonts.get(11 * bs, "bold") or badge_font
    local pfh = pill_font and pill_font:getHeight() or math.floor(12 * bs)

    for i = 1, MAX_PULSES do
        local p = _pulses[i]
        if p and now < (p.end_ts or 0) then
            local sx, sy = world_to_screen(p.wx, p.wy, rox, roy, scale, ref_h)
            if sx and sy then
                local dur = math.max(0.05, (p.end_ts or now) - (p.start_ts or now))
                local age = math.max(0, now - (p.start_ts or now))
                local frac = math.min(1.0, age / dur)
                local col = p.col or { 120, 220, 255 }
                local on_screen = (sx >= -40 and sx <= sw_scr + 40 and sy >= -40 and sy <= sh_scr + 40)

                if p.category == "local" then
                    if on_screen then
                        local fade = 1.0 - frac
                        local r_outer = (9 + frac * 24) * scale
                        G.setLineWidth(2.4 * bs)
                        G.setColor(col[1], col[2], col[3], math.floor(220 * fade))
                        G.circle("line", sx, sy, r_outer)
                        local r_inner = math.max(2 * scale, (14 - frac * 9) * scale)
                        G.setLineWidth(1.4 * bs)
                        G.setColor(255, 255, 255, math.floor(175 * fade))
                        G.circle("line", sx, sy, r_inner)
                        G.setColor(col[1], col[2], col[3], math.floor(210 * fade))
                        G.circle("fill", sx, sy, 3.2 * scale)
                        if p.label then
                            draw_label_pill(G, sx, sy - 16 * bs, p.label, col, fade, bs, pill_font, pfh)
                        end
                    end
                elseif p.category == "peer" then
                    local fade = math.min(1.0, math.max(0, (p.end_ts - now) / 0.45))
                    if p.from_wx and p.from_wy then
                        local fx, fy = world_to_screen(p.from_wx, p.from_wy, rox, roy, scale, ref_h)
                        if fx and fy then
                            draw_dashed_arrow(G, fx, fy, sx, sy, col, 210 * fade, bs)
                        end
                    end
                    if on_screen then
                        local cyc = (age * 1.4) % 1.0
                        local r1 = (10 + cyc * 30) * scale
                        G.setLineWidth(2.4 * bs)
                        G.setColor(col[1], col[2], col[3], math.floor((1 - cyc) * 215 * fade))
                        G.circle("line", sx, sy, r1)
                        G.setColor(col[1], col[2], col[3], math.floor(190 * fade))
                        G.setLineWidth(1.6 * bs)
                        G.circle("line", sx, sy, 14 * scale)
                        G.circle("fill", sx, sy, 3.8 * scale)
                        draw_label_pill(G, sx, sy - 18 * bs, p.label, col, fade, bs, pill_font, pfh)
                    end
                elseif p.category == "gold_req" then
                    local fade = math.min(1.0, math.max(0, (p.end_ts - now) / 0.6))
                    if on_screen then
                        local cyc = (age * 1.8) % 1.0
                        local r1 = (14 + cyc * 38) * scale
                        local cyc2 = (cyc + 0.5) % 1.0
                        local r2 = (14 + cyc2 * 38) * scale
                        G.setLineWidth(3.0 * bs)
                        G.setColor(col[1], col[2], col[3], math.floor((1 - cyc) * 240 * fade))
                        G.circle("line", sx, sy, r1)
                        G.setLineWidth(2.0 * bs)
                        G.setColor(255, 236, 130, math.floor((1 - cyc2) * 180 * fade))
                        G.circle("line", sx, sy, r2)
                        local bounce = math.sin(age * 6.5) * 3.0 * bs
                        draw_label_pill(G, sx, sy - 26 * bs + bounce, p.label, col, fade, bs, pill_font, pfh)
                    else
                        local pad_e = 62 * bs
                        local ex = math.max(pad_e, math.min(sw_scr - pad_e, sx))
                        local ey = math.max(pad_e, math.min(sh_scr - pad_e, sy))
                        draw_label_pill(G, ex, ey + 9 * bs, p.label, col, fade, bs, pill_font, pfh)
                    end
                end
            end
        end
    end
    if badge_font then G.setFont(badge_font) end
end

local function draw_hero_badges(coop, G, rox, roy, scale, ref_h, sw_scr, sh_scr, bs, bfh)
    local hpos = {}
    for pid = 1, 2 do
        local hid = coop.hero_ids[pid]
        local he = hid and game.store.entities[hid]
        if he and he.pos and he.health and not he.health.dead then
            local sx, sy = world_to_screen(he.pos.x, he.pos.y, rox, roy, scale, ref_h)
            if sx and sx >= -90 and sx <= sw_scr + 90 and sy >= -90 and sy <= sh_scr + 120 then
                hpos[pid] = { sx = sx, sy = sy }
            end
        end
    end
    local stacked = hpos[1] and hpos[2]
        and math.abs(hpos[1].sx - hpos[2].sx) < 42 * bs
        and math.abs(hpos[1].sy - hpos[2].sy) < 28 * bs
    for pid = 1, 2 do
        local p = hpos[pid]
        if p then
            local tag = (pid == coop.local_pid) and (pid .. "P (你)") or (pid .. "P")
            local bw = math.floor(((pid == coop.local_pid) and 56 or 30) * bs + 0.5)
            local bh = math.floor(17 * bs + 0.5)
            local bx = math.floor(p.sx - bw / 2 + 0.5)
            local by = math.floor(p.sy - 58 * scale - ((stacked and pid == 1) and (20 * bs) or 0) + 0.5)
            G.setColor(0, 0, 0, 195)
            G.rectangle("fill", bx, by, bw, bh, 4 * bs, 4 * bs)
            if pid == 1 then G.setColor(70, 180, 255, 255) else G.setColor(255, 90, 90, 255) end
            G.setLineWidth(1.5 * bs)
            G.rectangle("line", bx, by, bw, bh, 4 * bs, 4 * bs)
            G.printf(tag, bx, math.floor(by + (bh - bfh) * 0.5 + 0.5), bw, "center")
        end
    end
end

local function draw_map_pings(coop, G, rox, roy, scale, ref_h, sw_scr, sh_scr, bs, bfh)
    ping_wheel.draw_world_pings(coop, G, rox, roy, scale, ref_h, sw_scr, sh_scr, bs, bfh)
end

function M.draw_world_overlays(coop)
    if not coop.active or not game or not game.store or not game.store.entities or not love.graphics then
        return
    end
    if not main or not main.handler or main.handler.active_item ~= game then
        return
    end
    local gui = game.game_gui
    if gui and ((gui.victoryview and not gui.victoryview.hidden) or (gui.defeatview and not gui.defeatview.hidden)) then
        return
    end

    local rox, roy, scale, ref_h = get_world_view_transform()
    if not rox then return end

    local G = love.graphics
    local sw_scr = G.getWidth and G.getWidth() or (game.screen_w or 1280)
    local sh_scr = G.getHeight and G.getHeight() or (game.screen_h or 720)
    local base_scale = game.game_scale or 1
    local bs = math.max(1.0, math.min(2.4, math.floor((base_scale * (1 + ((scale / math.max(0.01, base_scale)) - 1) * 0.35)) * 10 + 0.5) / 10))

    G.push("all")
    G.origin()
    G.setScissor()
    G.setShader()
    G.setBlendMode("alpha")
    local badge_font = fonts.get(12 * bs, "bold")
    if badge_font then G.setFont(badge_font) end
    local bfh = badge_font and badge_font:getHeight() or math.floor(13 * bs)

    draw_tower_marks(coop, G, rox, roy, scale, ref_h, sw_scr, sh_scr, bs, badge_font)
    draw_pulses(G, rox, roy, scale, ref_h, sw_scr, sh_scr, bs, badge_font)
    draw_hero_badges(coop, G, rox, roy, scale, ref_h, sw_scr, sh_scr, bs, bfh)
    draw_map_pings(coop, G, rox, roy, scale, ref_h, sw_scr, sh_scr, bs, bfh)
    coop_hud.draw_teammate_hud(coop, G, sw_scr, sh_scr, bs, badge_font)

    G.pop()
end

return M
