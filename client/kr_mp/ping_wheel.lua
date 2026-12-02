-- KR-MP LOL-Style Battlefield Smart Ping Wheel (Zero Simulation Impact)
-- Triggers:
--   1. Hold Alt + Left-Click & Drag (quick click = default ping; drag 4 directions = radial wheel)
--   2. Hold G + Slide Mouse & Release (quick tap G = default ping at cursor; hold & slide = radial wheel)
-- Directions (classic LOL muscle memory adapted for Kingdom Rush Co-op):
--   UP    = danger  (危险撤退!)   DOWN  = assist (集合协助!)
--   LEFT  = missing (注意漏怪!)   RIGHT = omw    (正在路上!)
--   CENTER = normal (注意这里!)
-- Out-of-band transport: LAN/Sakura native MAP_PING, Online reliable VOICE l=-1 !PING: envelope
-- (works instantly even while PAUSED and across ALL Go server versions v2.3.0+, zero DESYNC risk).
local fonts = require("kr_mp.fonts")
local prng = require("kr_mp.prng")
local proto = require("kr_mp.proto")
local transport = require("kr_mp.transport")
local ui = require("kr_mp.ui_assets")

local DEADZONE_PX = 24
local WHEEL_OUTER_R = 84
local WHEEL_INNER_R = 26
local PING_DURATION_SEC = 4.0
local MIN_INTERVAL_SEC = 0.25
local BURST_WINDOW_SEC = 4.0
local BURST_MAX_COUNT = 5

local PING_SPECS = {
    normal  = { kind = "normal",  label = "注意这里!", short = "标记",  col = { 92, 206, 255 }, bg = { 24, 68, 112 },  sfx = "GUIButtonCommon" },
    danger  = { kind = "danger",  label = "危险撤退!", short = "危险!", col = { 248, 82, 74 },  bg = { 132, 24, 24 },  sfx = "GUINextWaveIncoming" },
    assist  = { kind = "assist",  label = "集合协助!", short = "集合!", col = { 62, 226, 132 }, bg = { 22, 102, 54 },  sfx = "GUIPlaceRallyPoint" },
    missing = { kind = "missing", label = "注意漏怪!", short = "漏怪?", col = { 255, 204, 58 }, bg = { 134, 88, 16 },  sfx = "GUINotificationOpen" },
    omw     = { kind = "omw",     label = "正在路上!", short = "路上→", col = { 78, 188, 255 }, bg = { 22, 78, 138 },  sfx = "GUISpellSelect" },
}

local SECTORS = {
    { kind = "danger",  dx = 0,  dy = -1, a1 = -math.pi * 0.75, a2 = -math.pi * 0.25 },
    { kind = "omw",     dx = 1,  dy = 0,  a1 = -math.pi * 0.25, a2 = math.pi * 0.25 },
    { kind = "assist",  dx = 0,  dy = 1,  a1 = math.pi * 0.25,  a2 = math.pi * 0.75 },
    { kind = "missing", dx = -1, dy = 0,  a1 = math.pi * 0.75,  a2 = math.pi * 1.25 },
}

local ping_wheel = {
    PING_SPECS = PING_SPECS,
    DEADZONE_PX = DEADZONE_PX,

    boot = nil,
    transport = nil,
    lobby = nil,
    coop = nil,
    overlay = nil,

    active = false,
    trigger = nil,       -- "alt_mouse" | "key_g" | "touch" | "touch_mouse"
    touch_id = nil,
    touch_armed = false,
    open_ts = 0,
    anchor_sx = 0,
    anchor_sy = 0,
    anchor_wx = 0,
    anchor_wy = 0,
    cur_sx = 0,
    cur_sy = 0,
    selected = "normal",
    _recent_sends = {},
}

local function now_sec()
    if love and love.timer and love.timer.getTime then
        return love.timer.getTime()
    end
    return os.clock()
end

function ping_wheel.normalize_kind(kind)
    if type(kind) == "string" and PING_SPECS[kind] then
        return kind
    end
    return "normal"
end

function ping_wheel.get_spec(kind, pid)
    local k = ping_wheel.normalize_kind(kind)
    local spec = PING_SPECS[k]
    if k == "normal" and pid == 2 then
        return { kind = "normal", label = spec.label, short = spec.short, col = { 255, 108, 104 }, bg = { 122, 28, 30 }, sfx = spec.sfx }
    end
    return spec
end

function ping_wheel.resolve_direction(dx, dy, deadzone)
    local dz = deadzone or DEADZONE_PX
    local dist2 = dx * dx + dy * dy
    if dist2 < (dz * dz) then
        return "normal"
    end
    if math.abs(dy) >= math.abs(dx) then
        return (dy < 0) and "danger" or "assist"
    end
    return (dx < 0) and "missing" or "omw"
end

-- Exact camera-aware world <-> screen transform matching all/game.lua:draw_game()
function ping_wheel.get_world_view_transform()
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

function ping_wheel.screen_to_world(sx, sy)
    local rox, roy, gs, ref_h = ping_wheel.get_world_view_transform()
    if not rox or not gs or gs == 0 then return nil, nil end
    return (sx - rox) / gs, ref_h - (sy - roy) / gs
end

function ping_wheel.world_to_screen(wx, wy, rox, roy, gs, ref_h)
    if not rox then
        rox, roy, gs, ref_h = ping_wheel.get_world_view_transform()
        if not rox then return nil, nil end
    end
    return rox + wx * gs, roy + (ref_h - wy) * gs
end

function ping_wheel:init(boot, transport, lobby, coop, overlay)
    self.boot = boot
    self.transport = transport
    self.lobby = lobby
    self.coop = coop
    self.overlay = overlay
    self:cancel()
    self._recent_sends = {}
end

function ping_wheel:is_open()
    return self.active == true
end

function ping_wheel:is_touch_armed()
    return self.touch_armed == true
end

function ping_wheel:toggle_touch_arm()
    if self.active then
        self:cancel()
        return false
    end
    if not self:can_trigger() then
        self.touch_armed = false
        return false
    end
    self.touch_armed = not self.touch_armed
    if self.touch_armed and self.overlay then
        self.overlay:show_toast("信号已就绪：点按或按住拖动战场即可划出四向信号轮盘！", 2.4)
    end
    return self.touch_armed
end

function ping_wheel:cancel()
    self.active = false
    self.trigger = nil
    self.touch_id = nil
    self.touch_armed = false
    self.selected = "normal"
end

function ping_wheel:can_trigger()
    if not (self.coop and self.coop:is_active()) then return false end
    if self.lobby and self.lobby.open then return false end
    if self.boot and self.boot.chat and self.boot.chat:is_typing() then return false end
    if main and main.handler and game and main.handler.active_item ~= game then return false end
    local gui = game and game.game_gui
    if gui then
        if (gui.victoryview and not gui.victoryview.hidden)
            or (gui.defeatview and not gui.defeatview.hidden)
            or (gui.pauseview and not gui.pauseview.hidden) then
            return false
        end
    end
    return true
end

local function play_ping_sfx(kind)
    local spec = PING_SPECS[ping_wheel.normalize_kind(kind)]
    if not (spec and spec.sfx) then return end
    local ok_s, S = pcall(require, "sound_db")
    if ok_s and S and S.queue then
        -- Isolate visual SFX from simulation PRNG so random sound variations never desync!
        prng:enter_visual()
        pcall(S.queue, S, spec.sfx)
        prng:exit_visual()
    end
end

function ping_wheel:play_sfx(kind)
    play_ping_sfx(kind)
end

function ping_wheel:begin_wheel(trigger, sx, sy)
    local wx, wy = ping_wheel.screen_to_world(sx, sy)
    if not wx or not wy then return false end
    self.active = true
    self.trigger = trigger
    self.open_ts = now_sec()
    self.anchor_sx = sx
    self.anchor_sy = sy
    self.anchor_wx = wx
    self.anchor_wy = wy
    self.cur_sx = sx
    self.cur_sy = sy
    self.selected = "normal"
    return true
end

function ping_wheel:update_cursor(sx, sy)
    if not self.active then return end
    self.cur_sx = sx
    self.cur_sy = sy
    local scale = self:_get_ui_scale()
    self.selected = ping_wheel.resolve_direction(sx - self.anchor_sx, sy - self.anchor_sy, DEADZONE_PX * scale)
end

function ping_wheel:_allow_send(now)
    local rec = self._recent_sends
    local n = #rec
    if n > 0 and (now - rec[n]) < MIN_INTERVAL_SEC then
        return false, "cooldown"
    end
    local w = 0
    for i = 1, n do
        if (now - rec[i]) <= BURST_WINDOW_SEC then
            w = w + 1
            rec[w] = rec[i]
        end
    end
    for i = w + 1, n do rec[i] = nil end
    if w >= BURST_MAX_COUNT then
        return false, "burst_limit"
    end
    rec[w + 1] = now
    return true
end

function ping_wheel:send_ping(kind, wx, wy)
    if not (self.coop and self.coop:is_active()) then return false, "inactive" end
    if not wx or not wy then return false, "no_pos" end
    local now = now_sec()
    local allowed, reason = self:_allow_send(now)
    if not allowed then
        if reason == "burst_limit" and self.overlay then
            self.overlay:show_toast("发信号过于频繁，请稍等 1 秒！", 1.8)
        end
        return false, reason
    end

    local k = ping_wheel.normalize_kind(kind)
    local qx = math.floor(wx * 10 + 0.5) / 10
    local qy = math.floor(wy * 10 + 0.5) / 10
    local pid = self.coop.local_pid or 1

    self.coop:add_map_ping(pid, qx, qy, k)
    play_ping_sfx(k)

    local tr = self.transport
    if tr and tr:is_connected() then
        if tr:is_online() then
            if not self.lobby or self.lobby.server_voice_ok ~= false then
                transport.send_compat(tr, "ping", { kind = k, wx = qx, wy = qy })
            end
        else
            tr:send({ t = "MAP_PING", pid = pid, kind = k, wx = qx, wy = qy })
        end
    end
    return true
end

function ping_wheel:commit()
    if not self.active then return false end
    local kind, wx, wy = self.selected, self.anchor_wx, self.anchor_wy
    self:cancel()
    return self:send_ping(kind, wx, wy)
end

function ping_wheel:on_remote_ping(msg)
    if type(msg) ~= "table" or not (self.coop and self.coop:is_active()) then return false end
    local wx, wy = tonumber(msg.wx), tonumber(msg.wy)
    if not wx or not wy then return false end
    local pid = tonumber(msg.pid) or (3 - (self.coop.local_pid or 1))
    local kind = ping_wheel.normalize_kind(msg.kind)
    self.coop:add_map_ping(pid, wx, wy, kind)
    play_ping_sfx(kind)
    return true
end

function ping_wheel:try_handle_voice_ping(msg)
    local kind, data = transport.decode_compat(msg)
    if kind ~= "ping" then return false end
    if data then self:on_remote_ping(data) end
    return true
end

-- === Input Handlers (wired in boot.lua before FL 8.2.0 game callbacks) ===

local function normalize_touch_xy(x, y)
    local px, py = tonumber(x) or 0, tonumber(y) or 0
    if px >= 0 and px <= 1 and py >= 0 and py <= 1 and love and love.graphics then
        px = px * (love.graphics.getWidth() or 1)
        py = py * (love.graphics.getHeight() or 1)
    end
    return px, py
end

function ping_wheel:touchpressed(id, x, y)
    local px, py = normalize_touch_xy(x, y)
    if self.active then
        if self.touch_id == id then
            self:update_cursor(px, py)
        end
        return true
    end
    if not self.touch_armed or not self:can_trigger() then return false end
    self.touch_armed = false
    if self:begin_wheel("touch", px, py) then
        self.touch_id = id
        return true
    end
    return false
end

function ping_wheel:touchmoved(id, x, y)
    if not self.active or self.trigger ~= "touch" then return false end
    if self.touch_id ~= nil and self.touch_id ~= id then return false end
    local px, py = normalize_touch_xy(x, y)
    self:update_cursor(px, py)
    return true
end

function ping_wheel:touchreleased(id, x, y)
    if not self.active or self.trigger ~= "touch" then return false end
    if self.touch_id ~= nil and self.touch_id ~= id then return false end
    local px, py = normalize_touch_xy(x, y)
    self:update_cursor(px, py)
    self._touch_consumed_until = now_sec() + 0.15
    self:commit()
    return true
end

function ping_wheel:mousepressed(x, y, button, istouch)
    if self.active then
        if self.trigger == "touch" or self.touch_id ~= nil then
            return true
        end
        if button == 2 then
            self:cancel()
            return true
        elseif button == 1 then
            self:update_cursor(x, y)
            self:commit()
            return true
        end
        return true
    end
    if button ~= 1 or not self:can_trigger() then return false end
    if self.touch_armed then
        if istouch then return true end
        self.touch_armed = false
        return self:begin_wheel("touch_mouse", x, y)
    end
    local is_down = love and love.keyboard and love.keyboard.isDown
    local alt = is_down and (is_down("lalt") or is_down("ralt")) or false
    local g_down = is_down and is_down("g") or false
    if alt or (g_down and not (self.boot and self.boot.is_game_shortcut_conflict and self.boot.is_game_shortcut_conflict("g"))) then
        return self:begin_wheel("alt_mouse", x, y)
    end
    return false
end

function ping_wheel:mousemoved(x, y)
    if not self.active then return false end
    if self.trigger == "touch" or self.touch_id ~= nil then return true end
    self:update_cursor(x, y)
    return true
end

function ping_wheel:mousereleased(x, y, button, istouch)
    if not self.active then
        if istouch and self._touch_consumed_until and now_sec() <= self._touch_consumed_until then
            return true
        end
        return false
    end
    if self.trigger == "touch" or self.touch_id ~= nil then return true end
    if (self.trigger == "alt_mouse" or self.trigger == "touch_mouse") and button == 1 then
        self:update_cursor(x, y)
        self:commit()
        return true
    end
    return true
end

function ping_wheel:keypressed(key, isrepeat)
    if self.active then
        if key == "escape" or key == "acback" then
            self:cancel()
            return true
        end
        return false
    end
    if isrepeat or key ~= "g" or not self:can_trigger() then return false end
    local is_down = love and love.keyboard and love.keyboard.isDown
    local mod = is_down and (is_down("lctrl") or is_down("rctrl") or is_down("lalt") or is_down("ralt")
        or is_down("lshift") or is_down("rshift")) or false
    if mod then return false end
    if self.boot and self.boot.is_game_shortcut_conflict and self.boot.is_game_shortcut_conflict("g") then
        return false
    end
    local mx, my = 0, 0
    if love and love.mouse and love.mouse.getPosition then
        mx, my = love.mouse.getPosition()
    end
    return self:begin_wheel("key_g", mx, my)
end

function ping_wheel:keyreleased(key)
    if not self.active then return false end
    if self.trigger == "key_g" and key == "g" then
        if love and love.mouse and love.mouse.getPosition then
            local mx, my = love.mouse.getPosition()
            self:update_cursor(mx, my)
        end
        self:commit()
        return true
    end
    return false
end

-- === Vector Icon Renderer (Shared by Wheel Sectors & World Beacons — Zero Font Glyph Dependency) ===

local function draw_ping_glyph(G, kind, cx, cy, sz, col, alpha)
    alpha = alpha or 255
    G.setColor(col[1], col[2], col[3], alpha)
    G.setLineWidth(math.max(1.8, sz * 0.22))
    if kind == "danger" then
        -- Bold warning triangle + exclamation mark
        local h = sz * 0.92
        G.polygon("line", cx, cy - h, cx - sz * 0.95, cy + h * 0.72, cx + sz * 0.95, cy + h * 0.72)
        G.line(cx, cy - h * 0.35, cx, cy + h * 0.16)
        G.circle("fill", cx, cy + h * 0.44, math.max(1.6, sz * 0.14))
    elseif kind == "assist" then
        -- Rally beacon diamond + inward chevron arrows
        local r = sz * 0.85
        G.polygon("line", cx, cy - r, cx + r, cy, cx, cy + r, cx - r, cy)
        G.circle("fill", cx, cy, math.max(2.2, sz * 0.26))
    elseif kind == "missing" then
        -- Crisp curved question-mark stroke + dot
        local r = sz * 0.48
        G.arc("line", "open", cx, cy - sz * 0.22, r, -math.pi * 0.95, math.pi * 0.35, 12)
        G.line(cx + r * 0.45, cy + sz * 0.02, cx, cy + sz * 0.24)
        G.circle("fill", cx, cy + sz * 0.62, math.max(1.8, sz * 0.16))
    elseif kind == "omw" then
        -- Double forward chevrons (On My Way!)
        local s = sz * 0.52
        G.line(cx - s * 1.15, cy - s, cx - s * 0.25, cy, cx - s * 1.15, cy + s)
        G.line(cx + s * 0.05, cy - s, cx + s * 0.95, cy, cx + s * 0.05, cy + s)
    else
        -- Target crosshair reticle
        local r = sz * 0.72
        G.circle("line", cx, cy, r)
        G.circle("fill", cx, cy, math.max(2.0, sz * 0.22))
    end
end

function ping_wheel:_get_ui_scale()
    local sw = (love and love.graphics and love.graphics.getWidth and love.graphics.getWidth()) or 1280
    local sh = (love and love.graphics and love.graphics.getHeight and love.graphics.getHeight()) or 720
    return ui.compute_hud_scale(sw, sh)
end

-- === Radial Ping Wheel Overlay Renderer ===

function ping_wheel:draw()
    if not self.active or not love or not love.graphics then return end
    if not self:can_trigger() then self:cancel(); return end

    local G = love.graphics
    local sw, sh = G.getWidth(), G.getHeight()
    local scale = self:_get_ui_scale()
    local age = math.max(0, now_sec() - (self.open_ts or 0))
    local pop = math.min(1.0, 0.55 + age * 6.5)
    local r_out = WHEEL_OUTER_R * scale * pop
    local r_in = WHEEL_INNER_R * scale * pop
    local pad = r_out + 22 * scale
    local cx = math.max(pad, math.min(sw - pad, self.anchor_sx))
    local cy = math.max(pad, math.min(sh - pad, self.anchor_sy))
    local f_lbl = fonts.get(11.5 * scale, "bold")
    local f_hub = fonts.get(10.5 * scale, "bold")
    local fh = f_lbl and f_lbl:getHeight() or math.floor(12 * scale)

    G.push("all")
    G.origin()
    G.setScissor()
    G.setShader()
    G.setBlendMode("alpha")

    -- Dark backdrop disk
    G.setColor(16, 12, 8, 198)
    G.circle("fill", cx, cy, r_out + 4 * scale)

    -- 4 directional sectors
    for i = 1, #SECTORS do
        local sec = SECTORS[i]
        local spec = PING_SPECS[sec.kind]
        local is_sel = (self.selected == sec.kind)
        if is_sel then
            G.setColor(spec.bg[1], spec.bg[2], spec.bg[3], 228)
        else
            G.setColor(34, 24, 16, 185)
        end
        G.arc("fill", "pie", cx, cy, r_out, sec.a1, sec.a2, 20)
        if is_sel then
            G.setColor(spec.col[1], spec.col[2], spec.col[3], 245)
            G.setLineWidth(2.6 * scale)
            G.arc("line", "open", cx, cy, r_out, sec.a1, sec.a2, 20)
        end
        local mid_r = (r_in + r_out) * 0.54
        local ix, iy = cx + sec.dx * mid_r, cy + sec.dy * mid_r
        draw_ping_glyph(G, sec.kind, ix, iy - 7 * scale, (is_sel and 11.5 or 9.5) * scale,
            is_sel and { 255, 252, 238 } or spec.col, is_sel and 255 or 220)
        if f_lbl then G.setFont(f_lbl) end
        G.setColor(is_sel and 255 or spec.col[1], is_sel and 252 or spec.col[2], is_sel and 236 or spec.col[3], is_sel and 255 or 230)
        G.printf(spec.short, ix - 34 * scale, iy + 6 * scale, 68 * scale, "center")
    end

    -- Outer golden ring + 4 diagonal divider spokes
    G.setColor(198, 152, 74, 225)
    G.setLineWidth(1.8 * scale)
    G.circle("line", cx, cy, r_out)
    G.setLineWidth(1.2 * scale)
    G.setColor(186, 142, 68, 155)
    for k = 0, 3 do
        local ang = math.pi * (0.25 + 0.5 * k)
        G.line(cx + math.cos(ang) * r_in, cy + math.sin(ang) * r_in,
            cx + math.cos(ang) * r_out, cy + math.sin(ang) * r_out)
    end

    -- Center hub (default ping)
    local sel_norm = (self.selected == "normal")
    local hub_spec = ping_wheel.get_spec("normal", self.coop and self.coop.local_pid or 1)
    G.setColor(sel_norm and hub_spec.bg[1] or 22, sel_norm and hub_spec.bg[2] or 16, sel_norm and hub_spec.bg[3] or 11, 240)
    G.circle("fill", cx, cy, r_in)
    G.setColor(sel_norm and hub_spec.col[1] or 184, sel_norm and hub_spec.col[2] or 142, sel_norm and hub_spec.col[3] or 72, 245)
    G.setLineWidth((sel_norm and 2.2 or 1.4) * scale)
    G.circle("line", cx, cy, r_in)
    if f_hub then G.setFont(f_hub) end
    G.setColor(255, 248, 228, 250)
    G.printf("标记", cx - r_in, cy - fh * 0.48, r_in * 2, "center")

    -- Pointer beam from anchor to cursor
    local dx, dy = self.cur_sx - self.anchor_sx, self.cur_sy - self.anchor_sy
    local dist = math.sqrt(dx * dx + dy * dy)
    if dist >= 8 * scale then
        local active_spec = ping_wheel.get_spec(self.selected, self.coop and self.coop.local_pid or 1)
        local cap = math.min(dist, r_out + 10 * scale)
        local px, py = cx + (dx / dist) * cap, cy + (dy / dist) * cap
        G.setColor(active_spec.col[1], active_spec.col[2], active_spec.col[3], 220)
        G.setLineWidth(2.4 * scale)
        G.line(cx, cy, px, py)
        G.circle("fill", px, py, 4.2 * scale)
    end

    -- Bottom hint strip
    local act_spec = ping_wheel.get_spec(self.selected, self.coop and self.coop.local_pid or 1)
    if f_hub then G.setFont(f_hub) end
    local tip_w = 186 * scale
    local tip_h = 20 * scale
    local tip_x = cx - tip_w * 0.5
    local tip_y = math.min(sh - tip_h - 6, cy + r_out + 8 * scale)
    G.setColor(16, 11, 6, 218)
    G.rectangle("fill", tip_x, tip_y, tip_w, tip_h, 5 * scale, 5 * scale)
    G.setColor(act_spec.col[1], act_spec.col[2], act_spec.col[3], 210)
    G.setLineWidth(1.2 * scale)
    G.rectangle("line", tip_x, tip_y, tip_w, tip_h, 5 * scale, 5 * scale)
    G.setColor(255, 250, 232, 255)
    local hint_txt = (self.trigger == "touch" or proto.is_android())
        and ("松开发送: " .. act_spec.label)
        or ("松开发送: " .. act_spec.label .. " · 右键取消")
    G.printf(hint_txt, tip_x, tip_y + (tip_h - fh) * 0.5, tip_w, "center")

    G.pop()
end

-- === World-Space Battlefield Ping Beacon Renderer (called by coop_draw.lua) ===

function ping_wheel.draw_world_pings(coop, G, rox, roy, scale, ref_h, sw_scr, sh_scr, bs, bfh)
    local now = now_sec()
    for i = #coop.pings, 1, -1 do
        local p = coop.pings[i]
        if now >= (p.end_ts or 0) then
            table.remove(coop.pings, i)
        else
            local sx, sy = ping_wheel.world_to_screen(p.wx, p.wy, rox, roy, scale, ref_h)
            if sx and sy then
                local kind = ping_wheel.normalize_kind(p.kind)
                local spec = ping_wheel.get_spec(kind, p.pid)
                local col, bg = spec.col, spec.bg
                local age = math.max(0, now - (p.start_ts or now))
                local remain = math.max(0, (p.end_ts or now) - now)
                local fade = math.min(1.0, remain / 0.45)
                local on_screen = (sx >= -30 and sx <= sw_scr + 30 and sy >= -30 and sy <= sh_scr + 30)

                if on_screen then
                    -- Animated ground rings (inward for assist, fast double for danger, outward sonar otherwise)
                    local rate = (kind == "danger") and 2.3 or 1.65
                    local cyc = (age * rate) % 1.0
                    local r1 = (kind == "assist") and ((52 - cyc * 40) * scale) or ((10 + cyc * 46) * scale)
                    local a1 = math.floor((1 - cyc) * 235 * fade)
                    G.setColor(col[1], col[2], col[3], a1)
                    G.setLineWidth(3.0 * bs)
                    G.circle("line", sx, sy, r1)
                    if kind == "danger" or kind == "assist" then
                        local cyc2 = (cyc + 0.5) % 1.0
                        local r2 = (kind == "assist") and ((52 - cyc2 * 40) * scale) or ((10 + cyc2 * 46) * scale)
                        G.setColor(col[1], col[2], col[3], math.floor((1 - cyc2) * 165 * fade))
                        G.setLineWidth(2.0 * bs)
                        G.circle("line", sx, sy, r2)
                    end

                    -- Soft beacon pillar + floating icon emblem
                    local bounce = math.sin(age * 7.5) * 3.5 * bs
                    local icon_y = sy - 24 * bs + bounce
                    G.setColor(col[1], col[2], col[3], math.floor(95 * fade))
                    G.setLineWidth(3.0 * bs)
                    G.line(sx, sy, sx, icon_y + 11 * bs)
                    G.setColor(col[1], col[2], col[3], math.floor(245 * fade))
                    G.circle("fill", sx, sy, 4.5 * scale)

                    -- Circular emblem badge behind icon
                    local er = 13.5 * bs
                    G.setColor(bg[1], bg[2], bg[3], math.floor(230 * fade))
                    G.circle("fill", sx, icon_y, er)
                    G.setColor(col[1], col[2], col[3], math.floor(250 * fade))
                    G.setLineWidth(1.8 * bs)
                    G.circle("line", sx, icon_y, er)
                    draw_ping_glyph(G, kind, sx, icon_y, 7.6 * bs, { 255, 252, 238 }, math.floor(255 * fade))

                    -- Label pill above emblem
                    local txt = string.format("%dP %s", tonumber(p.pid) or 1, spec.label)
                    local pbw = math.floor(88 * bs + 0.5)
                    local pbh = math.floor(19 * bs + 0.5)
                    local pbx = math.floor(sx - pbw * 0.5 + 0.5)
                    local pby = math.floor(icon_y - er - pbh - 4 * bs + 0.5)
                    G.setColor(12, 10, 8, math.floor(210 * fade))
                    G.rectangle("fill", pbx, pby, pbw, pbh, 5 * bs, 5 * bs)
                    G.setColor(col[1], col[2], col[3], math.floor(230 * fade))
                    G.setLineWidth(1.3 * bs)
                    G.rectangle("line", pbx, pby, pbw, pbh, 5 * bs, 5 * bs)
                    G.setColor(255, 250, 230, math.floor(255 * fade))
                    G.printf(txt, pbx, math.floor(pby + (pbh - bfh) * 0.5 + 0.5), pbw, "center")
                else
                    -- Clamped screen-edge pointer when camera is zoomed/panned away from ping
                    local pad_e = 54 * bs
                    local ex = math.max(pad_e, math.min(sw_scr - pad_e, sx))
                    local ey = math.max(pad_e, math.min(sh_scr - pad_e, sy))
                    local ew, eh = math.floor(86 * bs + 0.5), math.floor(22 * bs + 0.5)
                    G.setColor(bg[1], bg[2], bg[3], math.floor(220 * fade))
                    G.rectangle("fill", ex - ew * 0.5, ey - eh * 0.5, ew, eh, 6 * bs, 6 * bs)
                    G.setColor(col[1], col[2], col[3], math.floor(245 * fade))
                    G.setLineWidth(1.6 * bs)
                    G.rectangle("line", ex - ew * 0.5, ey - eh * 0.5, ew, eh, 6 * bs, 6 * bs)
                    G.setColor(255, 250, 232, math.floor(255 * fade))
                    G.printf(string.format("%dP %s", tonumber(p.pid) or 1, spec.short),
                        ex - ew * 0.5, ey - bfh * 0.5, ew, "center")
                end
            end
        end
    end
end

ping_wheel.PING_DURATION_SEC = PING_DURATION_SEC

return ping_wheel
