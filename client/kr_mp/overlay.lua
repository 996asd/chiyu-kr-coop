-- KR-MP 42px 铁皮手绘雕花木铁战地微章 HUD（V2 精雕版 · 自适应高清缩放 + 零调试噪音 + 悬停展开校验羊皮纸条）
local proto = require("kr_mp.proto")
local ui = require("kr_mp.ui_assets")
local widgets = require("kr_mp.overlay_widgets")

local overlay = {
    visible = true,
    toast = nil,
    toast_until = 0,
    state = {},
    buttons = {},
    on_action = nil,
    _consumed_down = false,
    _ptt_btn_down = false,
    _ui_scale = 1,
    _last_bar = nil,
    _last_voice_panel = nil,
    _last_gold_panel = nil,
    _last_more_panel = nil,
    _last_toast_rect = nil,
    _wait_banner_until = 0,
    _leave_confirm_until = 0,
    _chat_enable_confirm_until = 0,
    _gold_hold_ts = nil,
    _gold_hold_opened = false,
    voice_panel_open = false,
    gold_panel_open = false,
    more_panel_open = false,
    -- Movable collapsed floating badge ("小标") state (logical HUD coordinates)
    mini_x = nil,
    mini_y = nil,
    _mini_rect = nil,
    _mini_drag = false,
    _mini_moved = false,
    _mini_start_lx = 0,
    _mini_start_ly = 0,
    _mini_orig_x = 0,
    _mini_orig_y = 0,
}

local MINI_W, MINI_H = 58, 28
local MINI_DRAG_THRESH = 5
local GOLD_LONG_PRESS_SEC = 0.40

local function hud_now()
    return (love and love.timer and love.timer.getTime and love.timer.getTime()) or 0
end

local function hit_test_hud_buttons(buttons, lx, ly, is_touch)
    if ui and type(ui.hit_test_buttons) == "function" then
        return ui.hit_test_buttons(buttons, lx, ly, is_touch)
    end
    for _, b in ipairs(buttons or {}) do
        if lx >= b.x and lx <= b.x + b.w and ly >= b.y and ly <= b.y + b.h then
            return b
        end
    end
    return nil
end

function overlay:close_all_popovers()
    self.voice_panel_open = false
    self.gold_panel_open = false
    self.more_panel_open = false
    self._gold_hold_ts = nil
    self._gold_hold_opened = false
end

function overlay:update_holds(now)
    if not self._gold_hold_ts then return false end
    local t = tonumber(now) or hud_now()
    if (t - self._gold_hold_ts) >= GOLD_LONG_PRESS_SEC then
        self._gold_hold_ts = nil
        self._gold_hold_opened = true
        self.gold_panel_open = true
        self.voice_panel_open = false
        self.more_panel_open = false
        ui.play_sfx("open")
        return true
    end
    return false
end

local PHASE_LABELS = {
    IDLE = "待机",
    LOADING = "加载关卡中",
    CATCHING_UP = "高速追帧中",
    WAIT_RECONNECT = "等待队友重连",
    RUNNING = "联机中",
    PAUSED = "已暂停",
    DESYNC = "同步异常!",
    DISCONNECTED = "已断线",
}

function overlay:init(on_action)
    self.on_action = on_action
end

function overlay:show_toast(msg, duration)
    self.toast = tostring(msg)
    self.toast_until = (love.timer and love.timer.getTime() or 0) + (duration or 2.5)
end

function overlay:clear_toast()
    self.toast = nil
    self.toast_until = 0
    self._last_toast_rect = nil
end

function overlay:dismiss_toast_at(x, y)
    local r = self._last_toast_rect
    if not r or not self.toast then return false end
    local now = love.timer and love.timer.getTime() or 0
    if (self.toast_until or 0) <= now then
        self._last_toast_rect = nil
        return false
    end
    if x >= r.x and x <= r.x + r.w and y >= r.y and y <= r.y + r.h then
        self:clear_toast()
        return true
    end
    return false
end

function overlay:set_status(state)
    self.state = state or {}
end

local function get_safe_insets(sw, sh)
    if ui and type(ui.get_safe_insets) == "function" then
        return ui.get_safe_insets(sw, sh)
    end
    sw = tonumber(sw) or 960
    sh = tonumber(sh) or 540
    return { l = 0, r = 0, t = 0, b = 0, safe_x = 0, safe_y = 0, safe_w = sw, safe_h = sh }
end

local function clamp_mini_pos(self, mx, my, vsw, vsh)
    local s = (tonumber(self._ui_scale) and self._ui_scale > 0) and self._ui_scale or 1
    local sw = (love and love.graphics and love.graphics.getWidth and love.graphics.getWidth()) or math.floor((vsw or 960) * s + 0.5)
    local sh = (love and love.graphics and love.graphics.getHeight and love.graphics.getHeight()) or math.floor((vsh or 540) * s + 0.5)
    local ins = get_safe_insets(sw, sh)
    local min_x = math.ceil((ins.l or 0) / s) + 6
    local min_y = math.ceil((ins.t or 0) / s) + 6
    local max_x = math.max(min_x, math.floor((vsw or (sw / s)) - math.ceil((ins.r or 0) / s) - MINI_W - 6))
    local max_y = math.max(min_y, math.floor((vsh or (sh / s)) - math.ceil((ins.b or 0) / s) - MINI_H - 6))
    local x = math.max(min_x, math.min(max_x, math.floor((mx or (min_x + 4)) + 0.5)))
    local y = math.max(min_y, math.min(max_y, math.floor((my or (min_y + 4)) + 0.5)))
    return x, y
end

function overlay:get_mini_rect(vsw, vsh)
    if self.mini_x == nil or self.mini_y == nil then
        local bar = self._last_bar
        local def_x = bar and (bar.x + bar.w - MINI_W) or 10
        local def_y = bar and (bar.y + 4) or 10
        self.mini_x, self.mini_y = clamp_mini_pos(self, def_x, def_y, vsw, vsh)
    else
        self.mini_x, self.mini_y = clamp_mini_pos(self, self.mini_x, self.mini_y, vsw, vsh)
    end
    local r = { x = self.mini_x, y = self.mini_y, w = MINI_W, h = MINI_H }
    self._mini_rect = r
    return r
end

local function normalize_screen_xy(x, y)
    if x >= 0 and x <= 1 and y >= 0 and y <= 1 and love and love.graphics then
        x = x * (love.graphics.getWidth() or 1)
        y = y * (love.graphics.getHeight() or 1)
    end
    return x, y
end

function overlay:is_point_over_hud(x, y)
    x, y = normalize_screen_xy(x, y)
    local s = self._ui_scale or 1
    local lx, ly = x / s, y / s
    local pad = proto.is_android() and 7 or 0
    if not self.visible then
        local mr = self._mini_rect
        return mr ~= nil and lx >= mr.x - pad and lx <= mr.x + mr.w + pad and ly >= mr.y - pad and ly <= mr.y + mr.h + pad
    end
    if hit_test_hud_buttons(self.buttons, lx, ly, proto.is_android()) ~= nil then
        return true
    end
    local bar = self._last_bar
    if bar and lx >= bar.x - pad and lx <= bar.x + bar.w + pad and ly >= bar.y - pad and ly <= bar.y + bar.h + pad then
        return true
    end
    for _, p in ipairs({
        self.voice_panel_open and self._last_voice_panel or nil,
        self.gold_panel_open and self._last_gold_panel or nil,
        self.more_panel_open and self._last_more_panel or nil,
    }) do
        if p and lx >= p.x - pad and lx <= p.x + p.w + pad and ly >= p.y - pad and ly <= p.y + p.h + pad then
            return true
        end
    end
    return false
end

function overlay:mousepressed(x, y, button, istouch)
    if not self.visible then
        if button ~= 1 then return false end
        local mr = self._mini_rect
        if not mr then return false end
        local s = self._ui_scale or 1
        local lx, ly = x / s, y / s
        local pad = (istouch or proto.is_android()) and 7 or 0
        if lx >= mr.x - pad and lx <= mr.x + mr.w + pad and ly >= mr.y - pad and ly <= mr.y + mr.h + pad then
            self._mini_drag = true
            self._mini_moved = false
            self._consumed_down = true
            self._mini_start_lx = lx
            self._mini_start_ly = ly
            self._mini_orig_x = mr.x
            self._mini_orig_y = mr.y
            return true
        end
        return false
    end
    if button ~= 1 and button ~= 2 then
        return false
    end
    local s = self._ui_scale or 1
    local lx, ly = x / s, y / s
    local b = hit_test_hud_buttons(self.buttons, lx, ly, istouch == true)
    if b then
        if button == 2 then
            if b.id == "mp_send_gold" then
                self.gold_panel_open = not self.gold_panel_open
                self.voice_panel_open = false
                self.more_panel_open = false
                ui.play_sfx(self.gold_panel_open and "open" or "close")
                return true
            elseif b.id == "mp_chat" then
                if self.state and self.state.mp_chat_enabled ~= false then
                    self._chat_enable_confirm_until = 0
                    ui.play_sfx("close")
                    if self.on_action then self.on_action("mp_chat_toggle", false) end
                    return true
                end
                return false
            end
            return false
        end
        self._consumed_down = true
        if b.id == "mp_voice_ptt" then
            self._ptt_btn_down = true
            ui.play_sfx("click")
            if self.on_action then self.on_action("mp_voice_ptt_down") end
            return true
        elseif b.id == "mp_voice_panel" then
            self.voice_panel_open = not self.voice_panel_open
            self.gold_panel_open = false
            self.more_panel_open = false
            ui.play_sfx(self.voice_panel_open and "open" or "close")
            return true
        elseif b.id == "mp_voice_panel_close" then
            self.voice_panel_open = false
            ui.play_sfx("close")
            return true
        elseif b.id == "mp_gold_panel_close" then
            self.gold_panel_open = false
            ui.play_sfx("close")
            return true
        elseif b.id == "mp_more_panel" then
            self.more_panel_open = not self.more_panel_open
            self.voice_panel_open = false
            self.gold_panel_open = false
            ui.play_sfx(self.more_panel_open and "open" or "close")
            return true
        elseif b.id == "mp_more_panel_close" then
            self.more_panel_open = false
            ui.play_sfx("close")
            return true
        elseif b.id == "mp_send_gold" then
            self._gold_hold_ts = hud_now()
            self._gold_hold_opened = false
            return true
        elseif b.id == "mp_send_gold_amt" then
            self.gold_panel_open = false
            ui.play_sfx("coin")
            if self.on_action then self.on_action("mp_send_gold", b.arg) end
            return true
        elseif b.id == "mp_chat" then
            if self.state and self.state.mp_chat_enabled == false then
                local now = hud_now()
                if now < (self._chat_enable_confirm_until or 0) then
                    self._chat_enable_confirm_until = 0
                    ui.play_sfx("open")
                    if self.on_action then self.on_action("mp_chat_toggle", true) end
                else
                    self._chat_enable_confirm_until = now + 3.0
                    ui.play_sfx("click")
                    self:show_toast("当前已屏蔽队聊（防直播误触）：再点一次「恢复?」重新开启聊天", 3.0)
                end
                return true
            end
            ui.play_sfx("click")
        elseif b.id == "mp_leave" then
            local now = hud_now()
            if now < (self._leave_confirm_until or 0) then
                self._leave_confirm_until = 0
                self.more_panel_open = false
                ui.play_sfx("close")
                if self.on_action then self.on_action("mp_leave") end
            else
                self._leave_confirm_until = now + 3.0
                ui.play_sfx("click")
                self:show_toast("再点一次「确认?」将彻底断开退出（若仅需换关请点「战桌」）", 3.0)
            end
            return true
        elseif b.id == "mp_abort_reconnect" then
            self._leave_confirm_until = 0
            ui.play_sfx("close")
            if self.on_action then self.on_action("mp_leave") end
            return true
        elseif b.id == "mp_return_lobby" then
            self._leave_confirm_until = 0
            self.more_panel_open = false
            ui.play_sfx("tab")
        else
            if b.id == "hide" or b.id == "mp_tower_marks" then self.more_panel_open = false end
            ui.play_sfx("click")
        end
        if self.on_action then
            local arg = b.arg
            if b.slider_min ~= nil and b.slider_max ~= nil then
                local frac = math.max(0, math.min(1, (lx - b.x) / math.max(1, b.w)))
                arg = b.slider_min + frac * (b.slider_max - b.slider_min)
            end
            self.on_action(b.id, arg)
        end
        return true
    end
    if button == 1 then
        local panels = {
            { flag = "voice_panel_open", rect = self._last_voice_panel },
            { flag = "gold_panel_open",  rect = self._last_gold_panel },
            { flag = "more_panel_open",  rect = self._last_more_panel },
        }
        for _, p in ipairs(panels) do
            if self[p.flag] then
                local r = p.rect
                if r and lx >= r.x and lx <= r.x + r.w and ly >= r.y and ly <= r.y + r.h then
                    self._consumed_down = true
                    return true
                end
                self[p.flag] = false
            end
        end
    end
    return false
end

function overlay:mousemoved(x, y, dx, dy)
    if not self._mini_drag then return false end
    local s = self._ui_scale or 1
    local lx, ly = x / s, y / s
    local off_x, off_y = lx - self._mini_start_lx, ly - self._mini_start_ly
    if not self._mini_moved and (math.abs(off_x) >= MINI_DRAG_THRESH or math.abs(off_y) >= MINI_DRAG_THRESH) then
        self._mini_moved = true
    end
    if self._mini_moved then
        local sw = (love and love.graphics and love.graphics.getWidth and love.graphics.getWidth()) or 960
        local sh = (love and love.graphics and love.graphics.getHeight and love.graphics.getHeight()) or 540
        local nx, ny = clamp_mini_pos(self, self._mini_orig_x + off_x, self._mini_orig_y + off_y, sw / s, sh / s)
        self.mini_x, self.mini_y = nx, ny
        if self._mini_rect then
            self._mini_rect.x, self._mini_rect.y = nx, ny
        end
    end
    return true
end

function overlay:mousereleased(x, y, button)
    if self._mini_drag and button == 1 then
        local was_moved = self._mini_moved
        self._mini_drag = false
        self._mini_moved = false
        self._consumed_down = false
        if not was_moved then
            self.visible = true
            ui.play_sfx("open")
            if self.on_action then self.on_action("show") end
        elseif self.on_action then
            self.on_action("hud_mini_moved")
        end
        return true
    end
    if self._ptt_btn_down and button == 1 then
        self._ptt_btn_down = false
        self._consumed_down = false
        if self.on_action then self.on_action("mp_voice_ptt_up") end
        return true
    end
    if (self._gold_hold_ts ~= nil or self._gold_hold_opened) and button == 1 then
        local opened = self._gold_hold_opened
        local hold_ts = self._gold_hold_ts
        self._gold_hold_ts = nil
        self._gold_hold_opened = false
        self._consumed_down = false
        if not opened and hold_ts ~= nil then
            if (hud_now() - hold_ts) >= GOLD_LONG_PRESS_SEC then
                self.gold_panel_open = true
                self.voice_panel_open = false
                self.more_panel_open = false
                ui.play_sfx("open")
            else
                ui.play_sfx("coin")
                local shift = love and love.keyboard and love.keyboard.isDown
                    and (love.keyboard.isDown("lshift") or love.keyboard.isDown("rshift"))
                if self.on_action then self.on_action("mp_send_gold", shift and 200 or 50) end
            end
        end
        return true
    end
    if self._consumed_down and button == 1 then
        self._consumed_down = false
        return true
    end
    return false
end

local function draw_battle_status_row(G, T, font_map, s, x, y, w, is_p1, has_catchup_bar, is_alert, show_wait_alert, add_btn)
    local tick = s.tick or 0
    local catchup_target = s.mp_catchup_target or 0
    local hash_hex = s.last_hash or "--------"
    if has_catchup_bar then
        local px_b, py_b, pw_b, ph_b = x + 16, y + 44, w - 32, 14
        local frac = math.max(0, math.min(1, tick / math.max(1, catchup_target)))
        G.setColor(16, 10, 5, 235)
        G.rectangle("fill", px_b, py_b, pw_b, ph_b, 4, 4)
        local fw = math.floor(pw_b * frac)
        if fw > 0 then
            ui.draw_vgrad_rect(px_b, py_b, fw, ph_b, T.emerald_top, T.emerald_bot, 4)
        end
        G.setColor(T.gold_mid[1], T.gold_mid[2], T.gold_mid[3], 210)
        G.setLineWidth(1.1)
        G.rectangle("line", px_b, py_b, pw_b, ph_b, 4, 4)
        ui.print_shadow(string.format("高速追帧重连 %d / %d 帧", tick, catchup_target),
            px_b, py_b + (ph_b - ui.font_h(font_map.tiny_bold)) * 0.5, { 255, 250, 230, 255 }, pw_b, "center", nil, font_map.tiny_bold)
    elseif is_alert then
        local phase_cn = PHASE_LABELS[s.mp_phase] or tostring(s.mp_phase)
        if s.mp_phase == "WAIT_RECONNECT" then
            local rem = tonumber(s.mp_reconnect_remain) or 0
            local rmsg
            if s.mp_direct_reconnect and not is_p1 then
                rmsg = string.format("樱花断线保护 · 每2秒自动热续传中 (剩余 %ds) · 帧 %d", rem, tick)
            elseif rem > 0 then
                rmsg = string.format("等待队友热续传/重连 (剩余 %ds) · 帧 %d", rem, tick)
            else
                rmsg = string.format("%s · 帧 %d · 校验 #%s", phase_cn, tick, hash_hex)
            end
            ui.print_shadow(rmsg, x + 16, y + 43, T.gold_bright, w - 98, "left", nil, font_map.tiny_bold)
            add_btn("mp_abort_reconnect", "放弃等待", x + w - 80, y + 39, 64, 20, "crimson", { tiny = true })
        elseif s.mp_phase == "DESYNC" then
            if s.mp_report_ok then
                ui.print_shadow(string.format("%s · 帧 %d · 校验 #%s", phase_cn, tick, hash_hex),
                    x + 16, y + 43, T.gold_bright, w - 166, "left", nil, font_map.tiny_bold)
                add_btn("mp_upload_report", "上传码", x + w - 146, y + 39, 58, 20, "battle", { tiny = true })
                add_btn("mp_export_report", "导出本地", x + w - 84, y + 39, 68, 20, "azure", { tiny = true })
            else
                ui.print_shadow(string.format("%s · 帧 %d · 校验 #%s", phase_cn, tick, hash_hex),
                    x + 16, y + 43, T.gold_bright, w - 106, "left", nil, font_map.tiny_bold)
                add_btn("mp_export_report", "导出报错", x + w - 88, y + 39, 72, 20, "azure", { tiny = true })
            end
        elseif show_wait_alert then
            local wsec = math.max(0, math.floor((tonumber(s.mp_wait_secs) or 0) + 0.5))
            local wmax = tonumber(s.mp_watchdog_sec) or (s.mp_weak_net and 22 or 12)
            local wt
            if wsec >= 2 then
                wt = s.mp_weak_net
                    and string.format("弱网缓冲中 (%ds/%ds) · 正在等队友指令", wsec, wmax)
                    or string.format("网络波动，等待队友 (%ds/%ds)", wsec, wmax)
            else
                wt = s.mp_weak_net and "弱网缓冲中，正在等待队友指令..." or "网络波动，正在等待队友指令..."
            end
            ui.print_shadow(string.format("%s · 帧 %d", wt, tick),
                x + 16, y + 43, T.gold_bright, w - 32, "center", nil, font_map.tiny_bold)
        else
            ui.print_shadow(string.format("%s · 帧 %d · 校验 #%s", phase_cn, tick, hash_hex),
                x + 16, y + 43, T.gold_bright, w - 32, "center", nil, font_map.tiny_bold)
        end
    end
end

local function compute_battle_bar_width(is_indep, show_marks_btn, show_voice_btn, is_mob)
    -- Left margin (17) + 1P pill (33) + Gold box + gap (5)
    local need = 17 + 33 + (is_indep and 98 or 70) + 5
    local gap = is_mob and 6 or 4
    if is_indep then need = need + (is_mob and 44 or 38) + gap end
    if is_mob then
        need = need + 42 + gap -- dedicated mobile "信号" touch ping wheel button
        need = need + 32 + gap -- speed
        need = need + 40 + gap -- pause
        if show_voice_btn then need = need + 52 + gap end
        need = need + 36 + gap -- chat
        need = need + 42 + gap -- "更多" low-frequency fold-out
    else
        need = need + 28 + gap -- speed
        need = need + 36 + gap -- pause
        if show_marks_btn then need = need + 34 + gap end
        if show_voice_btn then need = need + 50 + gap + 32 + gap end
        need = need + 32 + gap -- chat
        need = need + 36 + gap -- return lobby
        need = need + 36 + gap -- leave
        need = need + 22 + gap -- hide
    end
    -- Right RTT pill (78) + clear gap (8) + right margin (15)
    return need + 8 + 78 + 15
end

local function draw_battle_controls(self, G, T, font_map, s, x, y, w, is_p1, is_indep, show_marks_btn, show_voice_btn, is_mob, now_hud, add_btn)
    local cx, cy = x + 17, y + (is_mob and 9 or 8)
    local bh = is_mob and 28 or 24
    local gap = is_mob and 6 or 4
    local box_h = is_mob and 26 or 23
    ui.draw_pill(cx, cy + math.floor((bh - 21) * 0.5), 28, 21, is_p1 and "1P" or "2P",
        is_p1 and T.p1_top or T.p2_top,
        is_p1 and T.p1_border or T.p2_border,
        { 255, 255, 255, 255 }, font_map.tiny_bold)
    cx = cx + 33

    local gw = is_indep and 98 or 70
    local box_y = cy + math.floor((bh - box_h) * 0.5)
    G.setColor(24, 13, 6, 228)
    G.rectangle("fill", cx, box_y, gw, box_h, 6, 6)
    G.setColor(148, 104, 48, 200)
    G.setLineWidth(1.2)
    G.rectangle("line", cx, box_y, gw, box_h, 6, 6)
    ui.draw_coin_icon(cx + 10, box_y + box_h * 0.5, 5.0)
    local g_ty = box_y + (box_h - ui.font_h(font_map.small_bold)) * 0.5
    if is_indep then
        ui.print_shadow(tostring(s.mp_g1 or 0), cx + 19, g_ty, T.p1_light, nil, nil, nil, font_map.small_bold)
        ui.text("|", cx + 52, g_ty, { 240, 210, 155, 110 }, font_map.small)
        ui.print_shadow(tostring(s.mp_g2 or 0), cx + 60, g_ty, T.p2_light, nil, nil, nil, font_map.small_bold)
    else
        ui.print_shadow(tostring(s.mp_g1 or 0), cx + 21, g_ty, T.gold_bright, nil, nil, nil, font_map.small_bold)
    end
    cx = cx + gw + 5

    local gold_btn_cx, voice_btn_cx, more_btn_cx = nil, nil, nil
    if is_indep then
        local gbw = is_mob and 44 or 38
        local has_gap = (type(s.mp_gold_gap) == "table" and tonumber(s.mp_gold_gap.needed) and tonumber(s.mp_gold_gap.needed) > 0)
        local g_lbl = has_gap and "凑金!" or "转金"
        local g_style = (has_gap or self.gold_panel_open) and "battle" or "wood"
        gold_btn_cx = cx + gbw * 0.5
        add_btn("mp_send_gold", g_lbl, cx, cy, gbw, bh, g_style, { tiny = true, fg = has_gap and { 255, 252, 224, 255 } or T.gold_bright })
        cx = cx + gbw + gap
    end
    if is_mob then
        local p_arm = (s.mp_ping_armed == true)
        add_btn("mp_ping", p_arm and "点地图" or "信号", cx, cy, 42, bh, p_arm and "azure" or "wood", {
            tiny = true, fg = p_arm and { 242, 250, 255, 255 } or { 126, 218, 255, 255 },
        })
        cx = cx + 42 + gap
    end
    local spd = s.mp_speed or 1
    local sp_w = is_mob and 32 or 28
    add_btn("mp_speed", string.format("%dx", spd), cx, cy, sp_w, bh, (spd == 2) and "battle" or "wood", { tiny = true })
    cx = cx + sp_w + gap
    local is_paused = (s.mp_phase == "PAUSED")
    local pa_w = is_mob and 40 or 36
    add_btn("mp_pause", is_paused and "继续" or "暂停", cx, cy, pa_w, bh, is_paused and "battle" or "wood", { tiny = true })
    cx = cx + pa_w + gap
    if (not is_mob) and show_marks_btn then
        local m_on = (s.mp_tower_marks ~= false)
        add_btn("mp_tower_marks", "塔标", cx, cy, 34, bh, "wood", {
            tiny = true, fg = m_on and T.ok_bright or { 196, 174, 140, 150 },
        })
        cx = cx + 34 + gap
    end

    if show_voice_btn then
        local v_mode = s.mp_voice_mode or "ptt"
        local my_talk = (is_p1 and s.mp_voice_p1_talk) or ((not is_p1) and s.mp_voice_p2_talk)
        local v_style = (v_mode == "mute") and "crimson" or "wood"
        local v_fg = my_talk and T.ok_bright
            or ((v_mode == "vad") and { 196, 246, 206, 255 } or ((v_mode == "mute") and { 255, 220, 216, 255 } or T.gold_bright))
        local vw = is_mob and 52 or 50
        voice_btn_cx = cx + (is_mob and (vw * 0.5) or 44)
        add_btn("mp_voice_mode", s.mp_voice_label or "按V麦", cx, cy, vw, bh, v_style, { tiny = true, fg = v_fg })
        cx = cx + vw + gap
        if not is_mob then
            add_btn("mp_voice_panel", "调音", cx, cy, 32, bh, self.voice_panel_open and "azure" or "wood", {
                tiny = true, fg = self.voice_panel_open and { 242, 250, 255, 255 } or T.gold_bright,
            })
            cx = cx + 32 + gap
        end
    end

    local ch_en = (s.mp_chat_enabled ~= false)
    local ch_un = ch_en and (tonumber(s.mp_chat_unread) or 0) or 0
    local ch_on = ch_en and (s.mp_chat_open == true)
    local ch_arm = (not ch_en) and (now_hud < (self._chat_enable_confirm_until or 0))
    local ch_lbl = ch_en and (ch_un > 0 and ("聊" .. tostring(math.min(9, ch_un))) or "聊")
        or (ch_arm and "恢复?" or "禁聊")
    local ch_style = (not ch_en) and "crimson" or (ch_on and "azure" or (ch_un > 0 and "battle" or "wood"))
    local ch_fg = ch_arm and { 255, 248, 136, 255 }
        or ((not ch_en) and { 255, 224, 218, 255 }
            or ((ch_on or ch_un > 0) and { 255, 252, 236, 255 } or T.gold_bright))
    local cw_ch = is_mob and 36 or 32
    add_btn("mp_chat", ch_lbl, cx, cy, cw_ch, bh, ch_style, { tiny = true, fg = ch_fg })
    cx = cx + cw_ch + gap

    if is_mob then
        more_btn_cx = cx + 21
        add_btn("mp_more_panel", self.more_panel_open and "收起" or "更多", cx, cy, 42, bh,
            self.more_panel_open and "azure" or "wood", { tiny = true })
    else
        add_btn("mp_return_lobby", "战桌", cx, cy, 36, bh, "azure", { tiny = true })
        cx = cx + 36 + gap
        local leave_arm = now_hud < (self._leave_confirm_until or 0)
        add_btn("mp_leave", leave_arm and "确认?" or "退出", cx, cy, 36, bh, "crimson", {
            tiny = true, fg = leave_arm and { 255, 248, 136, 255 } or nil,
        })
        cx = cx + 36 + gap
        add_btn("hide", "隐", cx, cy, 22, bh, "wood", { tiny = true })
    end

    local rtt, d_ms = s.mp_rtt or 0, tonumber(s.mp_delay_ms) or 100
    local pill_w = 78
    local pill_x = x + w - 15 - pill_w
    G.setColor(22, 12, 5, 225)
    G.rectangle("fill", pill_x, box_y, pill_w, box_h, 6, 6)
    if s.mp_weak_net then
        G.setColor(102, 188, 255, 225)
    else
        G.setColor(is_p1 and 188 or 136, is_p1 and 138 or 94, is_p1 and 62 or 44, 210)
    end
    G.setLineWidth(1.2)
    G.rectangle("line", pill_x, box_y, pill_w, box_h, 6, 6)
    ui.draw_ping_dot(pill_x + 9, box_y + box_h * 0.5, rtt, s.mp_phase ~= "DISCONNECTED" and s.mp_phase ~= "WAIT_RECONNECT")
    local rtt_ty = box_y + (box_h - ui.font_h(font_map.tiny_bold)) * 0.5
    ui.print_shadow(string.format("%d·%d", rtt, d_ms), pill_x + 16, rtt_ty, T.ok_bright, pill_w - 18, "center", nil, font_map.tiny_bold)
    add_btn("mp_cycle_delay", "", pill_x, cy, pill_w, bh, "wood", { no_draw = true })
    return voice_btn_cx, gold_btn_cx, more_btn_cx
end

local function draw_battle_hud(self, G, T, font_map, s, vsw, mx, my, req_w, is_mob, add_btn, ins, scale)
    local catchup_target = s.mp_catchup_target or 0
    local has_catchup_bar = (s.mp_phase == "CATCHING_UP" and catchup_target > 0)
    -- Debounce brief 16~450ms network micro-jitter so the Battle HUD NEVER flashes/strobes!
    local now_hud = hud_now()
    self:update_holds(now_hud)
    if s.mp_waiting and (s.mp_wait_secs or 0) >= 0.50 then
        self._wait_banner_until = now_hud + 0.35
    elseif not s.mp_waiting and (self._wait_banner_until or 0) <= now_hud then
        self._wait_banner_until = 0
    end
    local show_wait_alert = (s.mp_waiting and (s.mp_wait_secs or 0) >= 0.50) or (now_hud < (self._wait_banner_until or 0))
    local is_alert = (s.mp_phase == "DESYNC" or s.mp_phase == "DISCONNECTED" or s.mp_phase == "WAIT_RECONNECT" or show_wait_alert)
    local is_indep = (s.mp_econ == "independent")
    local show_marks_btn = (s.mp_tower_mode == "owned")
    local show_voice_btn = (s.mp_voice_ok == true)
    if not show_voice_btn then self.voice_panel_open = false end
    if not is_indep then self.gold_panel_open = false end

    local sc = (tonumber(scale) and scale > 0) and scale or (self._ui_scale or 1)
    local safe_l = (ins and (ins.l or 0) or 0) / sc
    local safe_r = vsw - ((ins and (ins.r or 0) or 0) / sc)
    local safe_vw = math.max(1, safe_r - safe_l)
    local base_w = math.max(req_w or 548, show_voice_btn and 640 or 548)
    local w = math.min(base_w, math.max(req_w or 480, safe_vw - 16))
    local min_x = math.max(8, math.ceil(safe_l) + 4)
    local max_x = math.max(min_x, math.floor(safe_r - w - 4))
    local x = math.max(min_x, math.min(max_x, math.floor(safe_l + (safe_vw - w) * 0.5)))
    local clear_l = math.max(180, math.ceil(safe_l) + 180)
    if safe_vw >= 920 and x < clear_l and (clear_l + w + 8) <= safe_r then x = clear_l end
    local y = math.max(7, math.floor((ins and (ins.t or 0) or 0) / sc) + 4)
    local base_h = is_mob and 46 or 42
    local h = has_catchup_bar and (base_h + 24) or (is_alert and (base_h + 22) or base_h)

    -- Hanging chains + drop shadow + carved oak plaque
    G.setColor(24, 22, 20, 235)
    G.rectangle("fill", x + 32, 0, 4, y + 2)
    G.rectangle("fill", x + w - 36, 0, 4, y + 2)
    G.setColor(126, 134, 144, 210)
    G.rectangle("fill", x + 33, 0, 2, y + 1)
    G.rectangle("fill", x + w - 35, 0, 2, y + 1)
    G.setColor(0, 0, 0, 112)
    G.rectangle("fill", x - 2, y + 4, w + 4, h + 3, 11, 11)

    local top_c, bot_c = T.wood_top, T.wood_bot
    if s.mp_phase == "DESYNC" or s.mp_phase == "DISCONNECTED" then
        top_c, bot_c = { 164, 34, 32, 248 }, { 96, 18, 18, 248 }
    elseif s.mp_phase == "WAIT_RECONNECT" then
        top_c, bot_c = { 162, 98, 24, 248 }, { 98, 56, 12, 248 }
    elseif s.mp_phase == "CATCHING_UP" then
        top_c, bot_c = { 28, 92, 136, 248 }, { 16, 54, 88, 248 }
    end
    ui.draw_vgrad_rect(x, y, w, h, top_c, bot_c, 10)
    G.setColor(255, 218, 156, 86)
    G.setLineWidth(1.5)
    G.line(x + 10, y + 2, x + w - 10, y + 2)
    G.setColor(T.ink_dark[1], T.ink_dark[2], T.ink_dark[3], 255)
    G.setLineWidth(2.4)
    G.rectangle("line", x, y, w, h, 10, 10)
    ui.draw_brass_rivet(x + 9, y + math.floor(base_h * 0.5), 3.2)
    ui.draw_brass_rivet(x + w - 9, y + math.floor(base_h * 0.5), 3.2)

    local is_p1 = (s.mp_pid == 1)
    local voice_btn_cx, gold_btn_cx, more_btn_cx = draw_battle_controls(
        self, G, T, font_map, s, x, y, w, is_p1, is_indep, show_marks_btn, show_voice_btn, is_mob, now_hud, add_btn)
    draw_battle_status_row(G, T, font_map, s, x, y + (is_mob and 4 or 0), w, is_p1, has_catchup_bar, is_alert, show_wait_alert, add_btn)

    local hud_hover = (not is_mob) and (mx >= x and mx <= x + w and my >= y and my <= y + h)
    local ptt_btn_offset_y = 0
    if is_mob and s.mp_voice_ok and s.mp_voice_mode == "ptt" and not has_catchup_bar and not is_alert then
        local ptt_w, ptt_h = 114, 28
        add_btn("mp_voice_ptt", s.mp_voice_ptt and "正在讲话..." or "按住说话",
            math.floor(x + (w - ptt_w) * 0.5), y + h + 6, ptt_w, ptt_h,
            s.mp_voice_ptt and "battle" or "azure", { small = true, radius = 8 })
        ptt_btn_offset_y = ptt_h + 6
    end

    self._last_voice_panel = nil
    self._last_gold_panel = nil
    self._last_more_panel = nil
    if self.voice_panel_open and show_voice_btn then
        widgets.draw_voice_popover(self, G, T, font_map, s, vsw, x, y, w, h, voice_btn_cx, ptt_btn_offset_y, is_mob, add_btn, ins, sc)
    elseif self.gold_panel_open and is_indep then
        widgets.draw_gold_popover(self, G, T, font_map, s, vsw, x, y, w, h, gold_btn_cx, ptt_btn_offset_y, add_btn, ins, sc)
    elseif self.more_panel_open and is_mob then
        widgets.draw_more_popover(self, G, T, font_map, s, vsw, x, y, w, h, more_btn_cx, ptt_btn_offset_y, show_marks_btn, show_voice_btn, now_hud, add_btn, ins, sc)
    elseif hud_hover and not has_catchup_bar and not is_alert then
        local tip_y = y + h + 5
        ui.draw_parchment_card(x + 12, tip_y, w - 24, 24, { radius = 6 })
        local net_lbl = s.mp_online and ("公网 #" .. tostring(s.mp_room_code or "----")) or "樱花/局域网"
        local phase_cn = PHASE_LABELS[s.mp_phase] or tostring(s.mp_phase)
        local chat_tip = (s.mp_chat_enabled == false) and "已禁聊(双击恢复)" or "T打字(右禁聊)"
        ui.text(string.format("%s · %s · √%d · %s · Alt/G信号 · P暂停 · Space英雄 · 转金(长按/右展开)",
            net_lbl, phase_cn, s.mp_sync_ok or 0, chat_tip),
            x + 16, tip_y + (24 - ui.font_h(font_map.tiny)) * 0.5, T.ink_text, font_map.tiny, w - 32, "center")
    elseif s.mp_voice_ok and (s.mp_voice_p1_talk or s.mp_voice_p2_talk) then
        widgets.draw_voice_speaking_indicators(G, T, font_map, s, x, y, w, h, ptt_btn_offset_y)
    end
    return x, y, w, h
end

function overlay:draw()
    if not love.graphics then return end

    local G, T = love.graphics, ui.THEME
    local prev_font = G.getFont()
    local r, g, b, a = G.getColor()
    local prev_blend = G.getBlendMode()
    local sw = (G.getWidth and G.getWidth()) or 960
    local sh = (G.getHeight and G.getHeight()) or 540
    local s = self.state or {}
    local is_mob = proto.is_android()
    local ins = get_safe_insets(sw, sh)
    local req_w = nil
    if s.mp_active then
        req_w = compute_battle_bar_width(s.mp_econ == "independent", s.mp_tower_mode == "owned", s.mp_voice_ok == true, is_mob)
    end
    local scale = ui.compute_hud_scale(sw, sh, req_w and (req_w + 16) or nil)
    if req_w and (ins.safe_w / math.max(0.01, scale)) < (req_w + 16) then
        scale = math.max(0.45, (ins.safe_w - 4) / (req_w + 16))
    end
    self._ui_scale = scale
    local vsw, vsh = sw / scale, sh / scale
    local font_map = ui.make_font_map(scale)
    local raw_mx, raw_my = 0, 0
    if love.mouse and love.mouse.getPosition then raw_mx, raw_my = love.mouse.getPosition() end
    local mx, my = raw_mx / scale, raw_my / scale

    G.push("all")
    G.origin()
    G.setScissor()
    G.setShader()
    G.setBlendMode("alpha")
    ui.begin_transform(scale, 0, 0)

    if not self.visible then
        widgets.draw_collapsed_badge(self, G, T, font_map, s, vsw, vsh, mx, my)
        ui.end_transform()
        G.pop()
        if prev_font then G.setFont(prev_font) end
        G.setColor(r, g, b, a)
        G.setBlendMode(prev_blend)
        return
    end

    local btns = {}
    local function add_btn(id, label, bx, by, bw, bh, style, extra_b)
        local btn = { id = id, label = label, x = bx, y = by, w = bw, h = bh, style = style or "wood", radius = 6 }
        if extra_b then for k, v in pairs(extra_b) do btn[k] = v end end
        btns[#btns + 1] = btn
    end

    local x, y, w, h
    if s.mp_active then
        x, y, w, h = draw_battle_hud(self, G, T, font_map, s, vsw, mx, my, req_w, is_mob, add_btn, ins, scale)
    else
        x, y, w, h = widgets.draw_idle_or_replay_hud(G, T, font_map, s, vsw, add_btn, ins, scale)
    end

    self.buttons = btns
    local allow_hover = not proto.is_android()
    for _, btn in ipairs(btns) do
        if not btn.no_draw then
            local hover = allow_hover and (mx >= btn.x and mx <= btn.x + btn.w and my >= btn.y and my <= btn.y + btn.h)
            ui.draw_button(btn, hover, font_map)
        end
    end

    self._last_bar = { x = x, y = y, w = w, h = h, scale = scale }
    ui.end_transform()

    G.pop()
    if prev_font then G.setFont(prev_font) end
    G.setColor(r, g, b, a)
    G.setBlendMode(prev_blend)
end

function overlay:draw_toast(lobby)
    return widgets.draw_toast(self, lobby)
end

return overlay
