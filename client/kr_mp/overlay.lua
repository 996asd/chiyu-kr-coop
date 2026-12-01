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
    _last_toast_rect = nil,
    _wait_banner_until = 0,
    _leave_confirm_until = 0,
    _chat_enable_confirm_until = 0,
    voice_panel_open = false,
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

local function clamp_mini_pos(self, mx, my, vsw, vsh)
    local max_x = math.max(6, math.floor((vsw or 960) - MINI_W - 6))
    local max_y = math.max(6, math.floor((vsh or 540) - MINI_H - 6))
    local x = math.max(6, math.min(max_x, math.floor((mx or 10) + 0.5)))
    local y = math.max(6, math.min(max_y, math.floor((my or 10) + 0.5)))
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
    if not self.visible then
        local mr = self._mini_rect
        return mr ~= nil and lx >= mr.x and lx <= mr.x + mr.w and ly >= mr.y and ly <= mr.y + mr.h
    end
    for _, b in ipairs(self.buttons) do
        if lx >= b.x and lx <= b.x + b.w and ly >= b.y and ly <= b.y + b.h then
            return true
        end
    end
    local bar = self._last_bar
    if bar and lx >= bar.x and lx <= bar.x + bar.w and ly >= bar.y and ly <= bar.y + bar.h then
        return true
    end
    local vp = self.voice_panel_open and self._last_voice_panel or nil
    if vp and lx >= vp.x and lx <= vp.x + vp.w and ly >= vp.y and ly <= vp.y + vp.h then
        return true
    end
    return false
end

function overlay:mousepressed(x, y, button)
    if not self.visible then
        if button ~= 1 then return false end
        local mr = self._mini_rect
        if not mr then return false end
        local s = self._ui_scale or 1
        local lx, ly = x / s, y / s
        if lx >= mr.x and lx <= mr.x + mr.w and ly >= mr.y and ly <= mr.y + mr.h then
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
    for _, b in ipairs(self.buttons) do
        if lx >= b.x and lx <= b.x + b.w and ly >= b.y and ly <= b.y + b.h then
            if button == 2 then
                if b.id == "mp_send_gold" then
                    ui.play_sfx("coin")
                    if self.on_action then self.on_action("mp_send_gold", 200) end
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
                ui.play_sfx(self.voice_panel_open and "open" or "close")
                return true
            elseif b.id == "mp_voice_panel_close" then
                self.voice_panel_open = false
                ui.play_sfx("close")
                return true
            elseif b.id == "mp_send_gold" then
                ui.play_sfx("coin")
                local shift = love and love.keyboard and love.keyboard.isDown
                    and (love.keyboard.isDown("lshift") or love.keyboard.isDown("rshift"))
                if self.on_action then self.on_action("mp_send_gold", shift and 200 or 50) end
                return true
            elseif b.id == "mp_chat" then
                if self.state and self.state.mp_chat_enabled == false then
                    local now = (love and love.timer and love.timer.getTime()) or 0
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
                local now = (love and love.timer and love.timer.getTime()) or 0
                if now < (self._leave_confirm_until or 0) then
                    self._leave_confirm_until = 0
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
                ui.play_sfx("tab")
            else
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
    end
    if button == 1 and self.voice_panel_open then
        local vp = self._last_voice_panel
        if vp and lx >= vp.x and lx <= vp.x + vp.w and ly >= vp.y and ly <= vp.y + vp.h then
            self._consumed_down = true
            return true
        end
        self.voice_panel_open = false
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

local function draw_battle_controls(self, G, T, font_map, s, x, y, w, is_p1, is_indep, show_marks_btn, show_voice_btn, now_hud, add_btn)
    local cx, cy = x + 17, y + 8
    ui.draw_pill(cx, cy + 2, 28, 21, is_p1 and "1P" or "2P",
        is_p1 and T.p1_top or T.p2_top,
        is_p1 and T.p1_border or T.p2_border,
        { 255, 255, 255, 255 }, font_map.tiny_bold)
    cx = cx + 33

    local gw = is_indep and 98 or 70
    G.setColor(24, 13, 6, 228)
    G.rectangle("fill", cx, cy + 1, gw, 23, 6, 6)
    G.setColor(148, 104, 48, 200)
    G.setLineWidth(1.2)
    G.rectangle("line", cx, cy + 1, gw, 23, 6, 6)
    ui.draw_coin_icon(cx + 10, cy + 12.5, 5.0)
    local g_ty = cy + 1 + (23 - ui.font_h(font_map.small_bold)) * 0.5
    if is_indep then
        ui.print_shadow(tostring(s.mp_g1 or 0), cx + 19, g_ty, T.p1_light, nil, nil, nil, font_map.small_bold)
        ui.text("|", cx + 52, g_ty, { 240, 210, 155, 110 }, font_map.small)
        ui.print_shadow(tostring(s.mp_g2 or 0), cx + 60, g_ty, T.p2_light, nil, nil, nil, font_map.small_bold)
    else
        ui.print_shadow(tostring(s.mp_g1 or 0), cx + 21, g_ty, T.gold_bright, nil, nil, nil, font_map.small_bold)
    end
    cx = cx + gw + 5

    if is_indep then
        add_btn("mp_send_gold", "转50", cx, cy, 38, 24, "wood", { tiny = true, fg = T.gold_bright })
        cx = cx + 42
    end
    local spd = s.mp_speed or 1
    add_btn("mp_speed", string.format("%dx", spd), cx, cy, 28, 24, (spd == 2) and "battle" or "wood", { tiny = true })
    cx = cx + 32
    local is_paused = (s.mp_phase == "PAUSED")
    add_btn("mp_pause", is_paused and "继续" or "暂停", cx, cy, 36, 24, is_paused and "battle" or "wood", { tiny = true })
    cx = cx + 40
    if show_marks_btn then
        local m_on = (s.mp_tower_marks ~= false)
        add_btn("mp_tower_marks", "塔标", cx, cy, 34, 24, "wood", {
            tiny = true, fg = m_on and T.ok_bright or { 196, 174, 140, 150 },
        })
        cx = cx + 38
    end

    local voice_btn_cx = nil
    if show_voice_btn then
        local v_mode = s.mp_voice_mode or "ptt"
        local my_talk = (is_p1 and s.mp_voice_p1_talk) or ((not is_p1) and s.mp_voice_p2_talk)
        local v_style = (v_mode == "mute") and "crimson" or "wood"
        local v_fg = my_talk and T.ok_bright
            or ((v_mode == "vad") and { 196, 246, 206, 255 } or ((v_mode == "mute") and { 255, 220, 216, 255 } or T.gold_bright))
        voice_btn_cx = cx + 44
        add_btn("mp_voice_mode", s.mp_voice_label or "按V麦", cx, cy, 50, 24, v_style, { tiny = true, fg = v_fg })
        cx = cx + 54
        add_btn("mp_voice_panel", "调音", cx, cy, 32, 24, self.voice_panel_open and "azure" or "wood", {
            tiny = true, fg = self.voice_panel_open and { 242, 250, 255, 255 } or T.gold_bright,
        })
        cx = cx + 36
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
    add_btn("mp_chat", ch_lbl, cx, cy, 32, 24, ch_style, { tiny = true, fg = ch_fg })
    cx = cx + 36

    add_btn("mp_return_lobby", "战桌", cx, cy, 36, 24, "azure", { tiny = true })
    cx = cx + 40
    local leave_arm = now_hud < (self._leave_confirm_until or 0)
    add_btn("mp_leave", leave_arm and "确认?" or "退出", cx, cy, 36, 24, "crimson", {
        tiny = true, fg = leave_arm and { 255, 248, 136, 255 } or nil,
    })
    cx = cx + 40
    add_btn("hide", "隐", cx, cy, 22, 24, "wood", { tiny = true })

    local rtt, d_ms = s.mp_rtt or 0, tonumber(s.mp_delay_ms) or 100
    local pill_w = 78
    local pill_x = x + w - 15 - pill_w
    G.setColor(22, 12, 5, 225)
    G.rectangle("fill", pill_x, cy + 1, pill_w, 23, 6, 6)
    if s.mp_weak_net then
        G.setColor(102, 188, 255, 225)
    else
        G.setColor(is_p1 and 188 or 136, is_p1 and 138 or 94, is_p1 and 62 or 44, 210)
    end
    G.setLineWidth(1.2)
    G.rectangle("line", pill_x, cy + 1, pill_w, 23, 6, 6)
    ui.draw_ping_dot(pill_x + 9, cy + 12.5, rtt, s.mp_phase ~= "DISCONNECTED" and s.mp_phase ~= "WAIT_RECONNECT")
    local rtt_ty = cy + 1 + (23 - ui.font_h(font_map.tiny_bold)) * 0.5
    ui.print_shadow(string.format("%d·%d", rtt, d_ms), pill_x + 16, rtt_ty, T.ok_bright, pill_w - 18, "center", nil, font_map.tiny_bold)
    add_btn("mp_cycle_delay", "", pill_x, cy, pill_w, 24, "wood", { no_draw = true })
    return voice_btn_cx
end

local function draw_battle_hud(self, G, T, font_map, s, vsw, mx, my, add_btn)
    local catchup_target = s.mp_catchup_target or 0
    local has_catchup_bar = (s.mp_phase == "CATCHING_UP" and catchup_target > 0)
    -- Debounce brief 16~450ms network micro-jitter so the Battle HUD NEVER flashes/strobes!
    local now_hud = (love.timer and love.timer.getTime()) or 0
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

    local w = math.min(show_voice_btn and 640 or 548, vsw - 16)
    local x = math.max(8, math.floor((vsw - w) / 2))
    if vsw >= 920 and x < 180 then x = 180 end
    local y = 7
    local h = has_catchup_bar and 66 or (is_alert and 64 or 42)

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
    ui.draw_brass_rivet(x + 9, y + 21, 3.2)
    ui.draw_brass_rivet(x + w - 9, y + 21, 3.2)

    local is_p1 = (s.mp_pid == 1)
    local voice_btn_cx = draw_battle_controls(self, G, T, font_map, s, x, y, w, is_p1, is_indep, show_marks_btn, show_voice_btn, now_hud, add_btn)
    draw_battle_status_row(G, T, font_map, s, x, y, w, is_p1, has_catchup_bar, is_alert, show_wait_alert, add_btn)

    local is_mob = proto.is_android()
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
    if self.voice_panel_open and show_voice_btn then
        widgets.draw_voice_popover(self, G, T, font_map, s, vsw, x, y, w, h, voice_btn_cx, ptt_btn_offset_y, is_mob, add_btn)
    elseif hud_hover and not has_catchup_bar and not is_alert then
        local tip_y = y + h + 5
        ui.draw_parchment_card(x + 12, tip_y, w - 24, 24, { radius = 6 })
        local net_lbl = s.mp_online and ("公网 #" .. tostring(s.mp_room_code or "----")) or "樱花/局域网"
        local phase_cn = PHASE_LABELS[s.mp_phase] or tostring(s.mp_phase)
        local chat_tip = (s.mp_chat_enabled == false) and "已禁聊(双击恢复)" or "T打字(右禁聊)"
        ui.text(string.format("%s · %s · √%d · %s · Alt/G信号 · P暂停 · Space英雄 · 转50(右200)",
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
    local scale = ui.compute_hud_scale(sw, sh)
    self._ui_scale = scale
    local vsw, vsh = sw / scale, sh / scale
    local font_map = ui.make_font_map(scale)
    local s = self.state or {}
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
        x, y, w, h = draw_battle_hud(self, G, T, font_map, s, vsw, mx, my, add_btn)
    else
        x, y, w, h = widgets.draw_idle_or_replay_hud(G, T, font_map, s, vsw, add_btn)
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
