-- KR-MP HUD Secondary Widgets & Toast Renderer
-- Extracted from overlay.lua: collapsed mini badge, voice mixer popover, speaking indicators,
-- idle/replay bar, and contextual lobby/HUD toast notifications.
local proto = require("kr_mp.proto")
local ui = require("kr_mp.ui_assets")
local voice = require("kr_mp.voice")

local M = {}
local WRAPPED_ON_ACTION = setmetatable({}, { __mode = "k" })

local function get_safe_insets(sw, sh)
    if ui and type(ui.get_safe_insets) == "function" then
        return ui.get_safe_insets(sw, sh)
    end
    sw = tonumber(sw) or 960
    sh = tonumber(sh) or 540
    return { l = 0, r = 0, t = 0, b = 0, safe_x = 0, safe_y = 0, safe_w = sw, safe_h = sh }
end

local function clamp_popover_x(px, pw, vsw, ins, sc)
    local min_x = math.max(8, math.floor(((ins and ins.l) or 0) / sc) + 4)
    local max_x = math.max(min_x, math.floor(vsw - pw - math.max(8, math.floor(((ins and ins.r) or 0) / sc) + 4)))
    return math.max(min_x, math.min(max_x, px))
end

local function trunc_label(s, max_bytes)
    local clean = tostring(s or "")
    if #clean == 0 then return "系统默认" end
    if ui and type(ui.utf8_trunc_head) == "function" then
        return ui.utf8_trunc_head(clean, max_bytes or 16, "..")
    end
    return (#clean > (max_bytes or 16)) and (clean:sub(1, (max_bytes or 16) - 2) .. "..") or clean
end

local function status_colors(sev)
    if sev == "error" then return { 176, 42, 36, 240 }, { 255, 224, 218, 255 } end
    if sev == "warn" then return { 178, 114, 24, 240 }, { 255, 242, 206, 255 } end
    if sev == "ok" then return { 38, 128, 62, 235 }, { 226, 255, 232, 255 } end
    return { 46, 98, 152, 235 }, { 232, 246, 255, 255 }
end

function M.handle_voice_popover_action(overlay_obj, action_id, arg)
    if not voice then return false end
    local toast = nil
    if action_id == "mp_voice_in_dev" then
        local _, lbl = voice:cycle_input_device()
        toast = "麦克风已切至：" .. tostring(lbl or "系统默认")
    elseif action_id == "mp_voice_out_dev" then
        local _, lbl = voice:cycle_output_device()
        toast = "扬声器已切至：" .. tostring(lbl or "系统默认")
    elseif action_id == "mp_voice_redetect" then
        local devs = voice:redetect_devices()
        toast = string.format("已重检音频设备（麦:%d / 扬声器:%d）",
            tonumber(devs and devs.in_count) or 0, tonumber(devs and devs.out_count) or 0)
    elseif action_id == "mp_voice_echo_toggle" then
        local on = voice:toggle_echo_suppress()
        toast = on and "已开启外放防回声压制" or "已关闭外放防回声（戴耳机可更自由插话）"
    elseif action_id == "mp_voice_vad_set" then
        if tonumber(arg) then
            local th = voice:set_vad_threshold(tonumber(arg))
            toast = string.format("自由麦触发门限已设为 %.0f%%", th * 500)
        end
    else
        return false
    end
    if toast and overlay_obj and overlay_obj.show_toast then
        overlay_obj:show_toast(toast, 2.4)
    end
    return true
end

local function ensure_voice_action_hook(overlay_obj)
    if type(overlay_obj) ~= "table" or type(overlay_obj.on_action) ~= "function" then return end
    if WRAPPED_ON_ACTION[overlay_obj.on_action] then return end
    local orig = overlay_obj.on_action
    local wrapped = function(action_id, arg)
        if M.handle_voice_popover_action(overlay_obj, action_id, arg) then
            return
        end
        return orig(action_id, arg)
    end
    WRAPPED_ON_ACTION[wrapped] = true
    overlay_obj.on_action = wrapped
end

local MODE_LABELS = {
    IDLE = "单机待机",
    RECORDING = "录制中",
    REPLAYING = "回放校验中",
    VERIFIED_OK = "校验100%通过",
    DESYNC = "回放分叉!",
}

function M.draw_collapsed_badge(self, G, T, font_map, s, vsw, vsh, mx, my)
    if self._mini_drag and (not proto.is_android()) and love and love.mouse and love.mouse.isDown and not love.mouse.isDown(1) then
        self._mini_drag, self._mini_moved, self._consumed_down = false, false, false
    end
    local mr = self:get_mini_rect(vsw, vsh)
    local bx, by, bw, bh = mr.x, mr.y, mr.w, mr.h
    local hover = (not proto.is_android()) and (mx >= bx and mx <= bx + bw and my >= by and my <= by + bh)
    local drag_on = self._mini_drag and self._mini_moved

    local top_c, bot_c = T.wood_top, T.wood_bot
    local rim_c = (hover or drag_on) and T.gold_bright or T.gold_mid
    if s.mp_active then
        if s.mp_phase == "DESYNC" or s.mp_phase == "DISCONNECTED" then
            top_c, bot_c, rim_c = { 172, 36, 34, 246 }, { 102, 18, 18, 246 }, { 255, 168, 152, 255 }
        elseif s.mp_phase == "WAIT_RECONNECT" then
            top_c, bot_c = { 166, 102, 24, 246 }, { 102, 58, 12, 246 }
        elseif s.mp_phase == "CATCHING_UP" then
            top_c, bot_c = { 30, 96, 142, 246 }, { 16, 56, 92, 246 }
        elseif s.mp_phase == "PAUSED" then
            top_c, bot_c = { 48, 92, 54, 244 }, { 28, 58, 32, 244 }
        end
    end

    G.setColor(0, 0, 0, drag_on and 145 or 106)
    G.rectangle("fill", bx - 1, by + (drag_on and 4 or 3), bw + 2, bh + 1, 9, 9)
    ui.draw_vgrad_rect(bx, by, bw, bh, top_c, bot_c, 8)
    G.setColor(255, 224, 166, (hover or drag_on) and 126 or 78)
    G.setLineWidth(1.2)
    G.line(bx + 8, by + 2, bx + bw - 8, by + 2)
    G.setColor(rim_c[1], rim_c[2], rim_c[3], (hover or drag_on) and 255 or 218)
    G.setLineWidth((hover or drag_on) and 2.0 or 1.6)
    G.rectangle("line", bx, by, bw, bh, 8, 8)

    local ty = by + (bh - ui.font_h(font_map.tiny_bold)) * 0.5
    if s.mp_active then
        local ok_link = (s.mp_phase ~= "DISCONNECTED" and s.mp_phase ~= "WAIT_RECONNECT" and s.mp_phase ~= "DESYNC")
        ui.draw_ping_dot(bx + 12, by + bh * 0.5, s.mp_rtt or 0, ok_link)
        local is_p1 = (s.mp_pid == 1)
        local lbl = (s.mp_phase == "PAUSED") and "暂停" or (is_p1 and "1P" or "2P")
        local fg = (s.mp_phase == "DESYNC" or s.mp_phase == "DISCONNECTED") and { 255, 236, 176, 255 }
            or (is_p1 and T.p1_light or T.p2_light)
        ui.print_shadow(lbl, bx + 20, ty, fg, bw - 24, "center", nil, font_map.tiny_bold)
    else
        G.setColor(T.ok_bright[1], T.ok_bright[2], T.ok_bright[3], 230)
        G.circle("fill", bx + 11, by + bh * 0.5, 3.2)
        ui.print_shadow("联机", bx + 17, ty, T.gold_bright, bw - 20, "center", nil, font_map.tiny_bold)
    end
    self.buttons = {}
end

function M.draw_voice_popover(self, G, T, font_map, s, vsw, x, y, w, h, voice_btn_cx, ptt_btn_offset_y, is_mob, add_btn, ins, scale)
    ensure_voice_action_hook(self)
    local sc = (tonumber(scale) and scale > 0) and scale or (font_map and font_map.scale) or 1
    local pw_v, ph_v = 304, 212
    local px_v = clamp_popover_x(math.floor((voice_btn_cx or (x + w * 0.6)) - pw_v * 0.5), pw_v, vsw, ins, sc)
    local py_v = y + h + 6 + ptt_btn_offset_y
    self._last_voice_panel = { x = px_v, y = py_v, w = pw_v, h = ph_v }

    G.setColor(0, 0, 0, 128)
    G.rectangle("fill", px_v - 2, py_v + 4, pw_v + 4, ph_v + 3, 10, 10)
    ui.draw_vgrad_rect(px_v, py_v, pw_v, ph_v, T.wood_top, T.wood_bot, 9)
    G.setColor(255, 218, 156, 82)
    G.setLineWidth(1.3)
    G.line(px_v + 10, py_v + 2, px_v + pw_v - 10, py_v + 2)
    G.setColor(T.ink_dark[1], T.ink_dark[2], T.ink_dark[3], 255)
    G.setLineWidth(2.0)
    G.rectangle("line", px_v, py_v, pw_v, ph_v, 9, 9)

    local v_mode = s.mp_voice_mode or (voice and voice.mode) or "ptt"
    local vad_base_pos, vad_eff_pos = 0.09, 0.09
    if tonumber(s.mp_voice_vad_threshold) then
        vad_base_pos = math.max(0.02, math.min(0.98, tonumber(s.mp_voice_vad_threshold) * 5.0))
        vad_eff_pos = vad_base_pos
    elseif voice and voice.get_vad_meter_pos then
        vad_base_pos, vad_eff_pos = voice:get_vad_meter_pos()
    end

    ui.print_shadow("语音调音台", px_v + 12, py_v + 7, T.gold_bright, nil, nil, nil, font_map.small_bold)
    local loc_lvl = math.max(0, math.min(1, tonumber(s.mp_voice_local_lvl) or (voice and voice.local_level) or 0))
    local mtr_x, mtr_y, mtr_w, mtr_h = px_v + 92, py_v + 11, 146, 9
    G.setColor(20, 11, 5, 225)
    G.rectangle("fill", mtr_x, mtr_y, mtr_w, mtr_h, 4, 4)
    if loc_lvl > 0.015 then
        local over_vad = (v_mode ~= "vad") or (loc_lvl >= vad_base_pos)
        if over_vad then G.setColor(94, 242, 146, 242) else G.setColor(64, 162, 112, 212) end
        G.rectangle("fill", mtr_x + 1, mtr_y + 1, math.max(2, math.floor((mtr_w - 2) * loc_lvl)), mtr_h - 2, 3, 3)
    end
    G.setColor(148, 104, 48, 175)
    G.setLineWidth(1)
    G.rectangle("line", mtr_x, mtr_y, mtr_w, mtr_h, 4, 4)
    -- Free-mic VAD threshold vertical tick line on the live green meter
    local vad_x = mtr_x + 1 + math.floor((mtr_w - 2) * vad_base_pos)
    if v_mode == "vad" then
        G.setColor(255, 224, 92, 255)
        G.setLineWidth(2.0)
        G.line(vad_x, mtr_y - 2, vad_x, mtr_y + mtr_h + 2)
        if (vad_eff_pos - vad_base_pos) >= 0.02 then
            local ex = mtr_x + 1 + math.floor((mtr_w - 2) * vad_eff_pos)
            G.setColor(255, 164, 78, 210)
            G.setLineWidth(1.3)
            G.line(ex, mtr_y - 1, ex, mtr_y + mtr_h + 1)
        end
        add_btn("mp_voice_vad_set", "", mtr_x, mtr_y - 4, mtr_w, mtr_h + 8, "slider_hit", {
            slider_min = 0.0, slider_max = 0.20, no_draw = true,
        })
    else
        G.setColor(232, 192, 108, 130)
        G.setLineWidth(1.2)
        G.line(vad_x, mtr_y, vad_x, mtr_y + mtr_h)
    end
    add_btn("mp_voice_panel_close", "×", px_v + pw_v - 28, py_v + 5, 20, 20, "crimson", { tiny = true, radius = 5 })

    local function draw_vol_row(ry, label, val, vmin, vmax, muted_flag, id_down, id_set, id_up, fill_top, fill_bot, extra_w)
        ui.print_shadow(label, px_v + 12, ry + 4, { 244, 224, 186, 255 }, nil, nil, nil, font_map.tiny_bold)
        local bx0 = px_v + 60
        add_btn(id_down, "-", bx0, ry, 22, 22, "wood", { tiny = true, radius = 5 })
        local bar_x = bx0 + 26
        local bar_w = pw_v - 60 - 26 - 26 - 12 - (extra_w or 0)
        local bar_y, bar_h = ry + 3, 16
        local frac = muted_flag and 0 or math.max(0, math.min(1, (val - vmin) / math.max(0.01, vmax - vmin)))
        G.setColor(22, 12, 5, 235)
        G.rectangle("fill", bar_x, bar_y, bar_w, bar_h, 5, 5)
        local fw = math.floor((bar_w - 2) * frac)
        if fw > 1 then
            ui.draw_vgrad_rect(bar_x + 1, bar_y + 1, fw, bar_h - 2, fill_top, fill_bot, 4)
        end
        G.setColor(168, 122, 56, 205)
        G.setLineWidth(1.1)
        G.rectangle("line", bar_x, bar_y, bar_w, bar_h, 5, 5)
        local pct_txt = muted_flag and "已静音" or string.format("%d%%", math.floor(val * 100 + 0.5))
        ui.print_shadow(pct_txt, bar_x, bar_y + (bar_h - ui.font_h(font_map.tiny_bold)) * 0.5,
            { 255, 250, 234, 255 }, bar_w, "center", nil, font_map.tiny_bold)
        add_btn(id_set, "", bar_x, ry, bar_w, 22, "slider_hit", {
            slider_min = vmin, slider_max = vmax, no_draw = true,
        })
        add_btn(id_up, "+", bar_x + bar_w + 4, ry, 22, 22, "wood", { tiny = true, radius = 5 })
        return bar_x + bar_w + 30
    end

    draw_vol_row(py_v + 33, "我的麦", tonumber(s.mp_voice_mic_gain) or 1.0, 0.4, 2.0, v_mode == "mute",
        "mp_voice_mic_down", "mp_voice_mic_set", "mp_voice_mic_up", T.emerald_top, T.emerald_bot, 0)
    local peer_m = (s.mp_voice_peer_muted == true)
    local mute_x = draw_vol_row(py_v + 61, "队友音", tonumber(s.mp_voice_peer_vol) or 1.0, 0.0, 1.8, peer_m,
        "mp_voice_peer_down", "mp_voice_peer_set", "mp_voice_peer_up",
        { 84, 186, 255, 255 }, { 34, 112, 188, 255 }, 44)
    add_btn("mp_voice_peer_mute", peer_m and "恢复" or "静音", mute_x, py_v + 61, 40, 22,
        peer_m and "crimson" or "wood", { tiny = true, radius = 5 })

    local mx0, mw0 = px_v + 60, 74
    ui.print_shadow("收音", px_v + 12, py_v + 94, { 244, 224, 186, 255 }, nil, nil, nil, font_map.tiny_bold)
    local m_items = { { "ptt", is_mob and "按住讲" or "按V麦" }, { "vad", "自由麦" }, { "mute", "闭麦" } }
    for i, mi in ipairs(m_items) do
        local mst = (v_mode == mi[1]) and ((mi[1] == "mute") and "crimson" or "battle") or "wood"
        add_btn("mp_voice_set_mode", mi[2], mx0 + (i - 1) * (mw0 + 5), py_v + 90, mw0, 23, mst, { tiny = true, arg = mi[1], radius = 5 })
    end
    local v_ind = s.mp_voice_style or "compact"
    ui.print_shadow("说话标", px_v + 12, py_v + 123, { 244, 224, 186, 255 }, nil, nil, nil, font_map.tiny_bold)
    local s_items = { { "compact", "极简微标" }, { "off", "关闭提示" }, { "card", "醒目大卡" } }
    for i, si in ipairs(s_items) do
        add_btn("mp_voice_style_set", si[2], mx0 + (i - 1) * (mw0 + 5), py_v + 119, mw0, 23,
            (v_ind == si[1]) and "azure" or "wood", { tiny = true, arg = si[1], radius = 5 })
    end

    -- Status diagnostics strip + Redetect button
    local st_d = type(s.mp_voice_status) == "table" and s.mp_voice_status
        or (voice and voice.get_status_detail and voice:get_status_detail())
        or { code = "ok", label = "正常", hint = "音频设备就绪", severity = "ok" }
    local st_bg, st_fg = status_colors(st_d.severity)
    local ry_st = py_v + 148
    ui.draw_pill(px_v + 12, ry_st + 1, 76, 20, tostring(st_d.label or "正常"), st_bg, T.ink_dark, st_fg, font_map.tiny_bold)
    local hint_txt = (st_d.severity == "ok" and v_mode == "vad")
        and "点绿条可调黄线门限"
        or trunc_label(st_d.hint or "", 28)
    ui.print_shadow(hint_txt, px_v + 92, ry_st + 4,
        (st_d.severity == "error") and { 255, 194, 184, 255 } or { 236, 218, 184, 235 },
        pw_v - 152, "left", nil, font_map.tiny)
    add_btn("mp_voice_redetect", "重检", px_v + pw_v - 54, ry_st, 42, 22,
        (st_d.severity == "error" or st_d.severity == "warn") and "battle" or "wood", { tiny = true, radius = 5 })

    -- Audio device quick-switch row (Mic / Speaker / Echo suppression)
    local devs = (voice and voice.get_devices) and voice:get_devices() or nil
    local in_lbl = trunc_label((devs and devs.selected_in ~= "" and devs.selected_in) or "默认", 10)
    local out_lbl = trunc_label((devs and devs.selected_out ~= "" and devs.selected_out) or "默认", 10)
    local echo_on = (voice == nil) or (voice.echo_suppress ~= false)
    local ry_dev = py_v + 178
    if is_mob then
        add_btn("mp_voice_in_dev", "切麦:" .. in_lbl, px_v + 12, ry_dev, 134, 23, "wood", { tiny = true, radius = 5 })
        add_btn("mp_voice_echo_toggle", echo_on and "外放防回声:开" or "外放防回声:关",
            px_v + 152, ry_dev, pw_v - 164, 23, echo_on and "azure" or "wood", { tiny = true, radius = 5 })
    else
        add_btn("mp_voice_in_dev", "麦:" .. in_lbl, px_v + 12, ry_dev, 112, 23, "wood", { tiny = true, radius = 5 })
        add_btn("mp_voice_out_dev", "音:" .. out_lbl, px_v + 129, ry_dev, 108, 23, "wood", { tiny = true, radius = 5 })
        add_btn("mp_voice_echo_toggle", echo_on and "防回声" or "原声", px_v + 242, ry_dev, 50, 23,
            echo_on and "azure" or "wood", { tiny = true, radius = 5 })
    end
end

-- Compact wood-framed Gold Transfer popover (reuses voice mixer style, NEVER widens the top HUD bar!)
function M.draw_gold_popover(self, G, T, font_map, s, vsw, x, y, w, h, gold_btn_cx, ptt_btn_offset_y, add_btn, ins, scale)
    local gap = type(s.mp_gold_gap) == "table" and tonumber(s.mp_gold_gap.needed) and tonumber(s.mp_gold_gap.needed) > 0
        and s.mp_gold_gap or nil
    local sc = (tonumber(scale) and scale > 0) and scale or (font_map and font_map.scale) or 1
    local pw_g = 216
    local ph_g = gap and 96 or 64
    local px_g = clamp_popover_x(math.floor((gold_btn_cx or (x + 170)) - pw_g * 0.5), pw_g, vsw, ins, sc)
    local py_g = y + h + 6 + (ptt_btn_offset_y or 0)
    self._last_gold_panel = { x = px_g, y = py_g, w = pw_g, h = ph_g }

    G.setColor(0, 0, 0, 128)
    G.rectangle("fill", px_g - 2, py_g + 4, pw_g + 4, ph_g + 3, 10, 10)
    ui.draw_vgrad_rect(px_g, py_g, pw_g, ph_g, T.wood_top, T.wood_bot, 9)
    G.setColor(255, 218, 156, 82)
    G.setLineWidth(1.3)
    G.line(px_g + 10, py_g + 2, px_g + pw_g - 10, py_g + 2)
    G.setColor(T.ink_dark[1], T.ink_dark[2], T.ink_dark[3], 255)
    G.setLineWidth(2.0)
    G.rectangle("line", px_g, py_g, pw_g, ph_g, 9, 9)

    ui.print_shadow("快捷转金（短点50 · 长按展开）", px_g + 10, py_g + 6, T.gold_bright, nil, nil, nil, font_map.tiny_bold)
    add_btn("mp_gold_panel_close", "×", px_g + pw_g - 26, py_g + 4, 20, 18, "crimson", { tiny = true, radius = 5 })

    local bw3 = math.floor((pw_g - 20 - 10) / 3)
    local by1 = py_g + 28
    add_btn("mp_send_gold_amt", "转 50", px_g + 10, by1, bw3, 26, "wood", { tiny = true, arg = 50, fg = T.gold_bright, radius = 5 })
    add_btn("mp_send_gold_amt", "转 200", px_g + 10 + bw3 + 5, by1, bw3, 26, "wood", { tiny = true, arg = 200, fg = T.gold_bright, radius = 5 })
    add_btn("mp_send_gold_amt", "转一半", px_g + 10 + (bw3 + 5) * 2, by1, (pw_g - 20) - (bw3 + 5) * 2, 26, "azure", { tiny = true, arg = "half", radius = 5 })

    if gap then
        local need_n = math.floor(tonumber(gap.needed) or 0)
        local tname = tostring(gap.tower_name or "")
        if #tname > 12 and ui.utf8_trunc_head then tname = ui.utf8_trunc_head(tname, 10, "..") end
        local lbl = (#tname > 0)
            and string.format("一键凑齐 %d金 (%s)", need_n, tname)
            or string.format("一键凑齐队友差额 (%d金)", need_n)
        add_btn("mp_send_gold_amt", lbl, px_g + 10, py_g + 60, pw_g - 20, 26, "battle", {
            tiny = true, arg = "gap", radius = 5,
        })
    end
end

-- Mobile low-frequency / destructive fold-out popover (prevents accidental tap on Exit/Hide on phone screens!)
function M.draw_more_popover(self, G, T, font_map, s, vsw, x, y, w, h, more_btn_cx, ptt_btn_offset_y, show_marks_btn, show_voice_btn, now_hud, add_btn, ins, scale)
    local items = {}
    if show_voice_btn then
        items[#items + 1] = { id = "mp_voice_panel", label = "语音调音", style = "azure" }
    end
    if show_marks_btn then
        local m_on = (s.mp_tower_marks ~= false)
        items[#items + 1] = {
            id = "mp_tower_marks",
            label = m_on and "塔标:开" or "塔标:关",
            style = "wood",
            fg = m_on and T.ok_bright or { 196, 174, 140, 180 },
        }
    end
    items[#items + 1] = { id = "mp_return_lobby", label = "返回战桌", style = "azure" }
    local leave_arm = now_hud < (self._leave_confirm_until or 0)
    items[#items + 1] = {
        id = "mp_leave",
        label = leave_arm and "确认退出?" or "退出联机",
        style = "crimson",
        fg = leave_arm and { 255, 248, 136, 255 } or nil,
    }
    items[#items + 1] = { id = "hide", label = "收起顶栏", style = "wood" }

    local cols = 2
    local rows = math.ceil(#items / cols)
    local btn_w, btn_h, gap_x, gap_y = 84, 30, 8, 8
    local pw_m = cols * btn_w + (cols - 1) * gap_x + 20
    local ph_m = 28 + rows * btn_h + (rows - 1) * gap_y + 10
    local sc = (tonumber(scale) and scale > 0) and scale or (font_map and font_map.scale) or 1
    local px_m = clamp_popover_x(math.floor((more_btn_cx or (x + w - 100)) - pw_m * 0.5), pw_m, vsw, ins, sc)
    local py_m = y + h + 6 + (ptt_btn_offset_y or 0)
    self._last_more_panel = { x = px_m, y = py_m, w = pw_m, h = ph_m }

    G.setColor(0, 0, 0, 128)
    G.rectangle("fill", px_m - 2, py_m + 4, pw_m + 4, ph_m + 3, 10, 10)
    ui.draw_vgrad_rect(px_m, py_m, pw_m, ph_m, T.wood_top, T.wood_bot, 9)
    G.setColor(T.ink_dark[1], T.ink_dark[2], T.ink_dark[3], 255)
    G.setLineWidth(2.0)
    G.rectangle("line", px_m, py_m, pw_m, ph_m, 9, 9)
    ui.print_shadow("更多功能", px_m + 10, py_m + 6, T.gold_bright, nil, nil, nil, font_map.tiny_bold)
    add_btn("mp_more_panel_close", "×", px_m + pw_m - 26, py_m + 4, 20, 18, "crimson", { tiny = true, radius = 5 })

    for idx, it in ipairs(items) do
        local col = (idx - 1) % cols
        local row = math.floor((idx - 1) / cols)
        local bx = px_m + 10 + col * (btn_w + gap_x)
        local by = py_m + 28 + row * (btn_h + gap_y)
        add_btn(it.id, it.label, bx, by, btn_w, btn_h, it.style, { tiny = true, fg = it.fg, radius = 6 })
    end
end

function M.draw_voice_speaking_indicators(G, T, font_map, s, x, y, w, h, ptt_btn_offset_y)
    local v_ind = s.mp_voice_style or "compact"
    local show1 = (s.mp_voice_p1_talk == true)
    local show2 = (s.mp_voice_p2_talk == true)
    local count = (show1 and 1 or 0) + (show2 and 1 or 0)
    if count <= 0 then return end

    if v_ind == "compact" then
        local chip_y = y + h + 4 + ptt_btn_offset_y
        local cw_c, ch_c, gap_c = 56, 17, 6
        local cx_c = math.floor(x + (w - (count * cw_c + (count - 1) * gap_c)) * 0.5)
        local t_now = love.timer and love.timer.getTime() or 0

        local function draw_compact_chip(px_c, pid_c, lvl_c)
            local p1 = (pid_c == 1)
            local dot_col = p1 and { 104, 206, 255, 220 } or { 255, 134, 130, 220 }
            local txt_col = p1 and { 188, 232, 255, 230 } or { 255, 204, 202, 230 }
            G.setColor(16, 12, 9, 148)
            G.rectangle("fill", px_c, chip_y, cw_c, ch_c, 8, 8)
            G.setColor(dot_col[1], dot_col[2], dot_col[3], 130)
            G.setLineWidth(1.0)
            G.rectangle("line", px_c, chip_y, cw_c, ch_c, 8, 8)
            G.setColor(dot_col[1], dot_col[2], dot_col[3], 225)
            G.circle("fill", px_c + 8, chip_y + ch_c * 0.5, 2.5)
            ui.text(p1 and "1P" or "2P", px_c + 14, chip_y + (ch_c - ui.font_h(font_map.tiny_bold)) * 0.5,
                txt_col, font_map.tiny_bold)
            local lv = math.max(0.15, math.min(1.0, tonumber(lvl_c) or 0.4))
            for bi = 1, 3 do
                local wave = 0.55 + 0.45 * math.abs(math.sin(t_now * 9.0 + bi * 1.4))
                local bh_b = math.max(2, math.floor((ch_c - 6) * lv * wave + 0.5))
                G.setColor(dot_col[1], dot_col[2], dot_col[3], 200)
                G.rectangle("fill", px_c + 36 + (bi - 1) * 5, chip_y + math.floor((ch_c - bh_b) * 0.5), 2.5, bh_b, 1, 1)
            end
        end

        if show1 then draw_compact_chip(cx_c, 1, s.mp_voice_p1_lvl or 0.5); cx_c = cx_c + cw_c + gap_c end
        if show2 then draw_compact_chip(cx_c, 2, s.mp_voice_p2_lvl or 0.5) end
    elseif v_ind == "card" then
        local bubble_y = y + h + 6 + ptt_btn_offset_y
        local bw, bh, gap = 166, 34, 12
        local bx = math.floor(x + (w - (count * bw + (count - 1) * gap)) * 0.5)

        local function draw_speaker_bubble(px_b, pid_b, hero_idx, lvl)
            local p1 = (pid_b == 1)
            local top_col = p1 and { 26, 62, 108, 238 } or { 112, 26, 28, 238 }
            local bot_col = p1 and { 16, 38, 68, 242 } or { 68, 14, 16, 242 }
            local rim_col = p1 and { 104, 214, 255, 245 } or { 255, 142, 136, 245 }
            G.setColor(0, 0, 0, 118)
            G.rectangle("fill", px_b - 1, bubble_y + 3, bw + 2, bh + 1, 9, 9)
            ui.draw_vgrad_rect(px_b, bubble_y, bw, bh, top_col, bot_col, 8)
            ui.draw_speaking_glow(px_b, bubble_y, bw, bh, 8, { 98, 246, 152, 255 }, lvl)
            G.setColor(rim_col[1], rim_col[2], rim_col[3], 220)
            G.setLineWidth(1.4)
            G.rectangle("line", px_b, bubble_y, bw, bh, 8, 8)
            ui.draw_hero_big_portrait(hero_idx, px_b + 5, bubble_y + 3, 28, 28, {
                radius = 5, pad = 1, border = T.gold_mid, border_w = 1.4,
            })
            ui.print_shadow(p1 and "1P 蓝方" or "2P 红方", px_b + 38, bubble_y + 4,
                p1 and T.p1_light or T.p2_light, nil, nil, nil, font_map.tiny_bold)
            ui.print_shadow("正在语音...", px_b + 38, bubble_y + 18,
                { 216, 255, 224, 240 }, nil, nil, nil, font_map.tiny)
            ui.draw_voice_eq(px_b + bw - 38, bubble_y + 7, 30, 20, lvl, true,
                { 122, 255, 168, 255 }, p1 and { 84, 206, 255, 235 } or { 255, 206, 108, 235 })
        end

        if show1 then draw_speaker_bubble(bx, 1, s.mp_hero1 or 53, s.mp_voice_p1_lvl or 0.6); bx = bx + bw + gap end
        if show2 then draw_speaker_bubble(bx, 2, s.mp_hero2 or 54, s.mp_voice_p2_lvl or 0.6) end
    end
end

function M.draw_idle_or_replay_hud(G, T, font_map, s, vsw, add_btn, ins, scale)
    local mode = s.mode or "IDLE"
    local tick, max_tick = s.tick or 0, s.max_tick or 0
    local sock_txt = s.socket_ok and "网络正常" or "网络异常"
    local extra = s.extra or ""
    local has_replay_bar = (mode == "REPLAYING" and max_tick > 0)
    local sc = (tonumber(scale) and scale > 0) and scale or (font_map and font_map.scale) or 1
    if not ins then
        local sw = (G and G.getWidth and G.getWidth()) or math.floor((vsw or 960) * sc + 0.5)
        local sh = (G and G.getHeight and G.getHeight()) or math.floor(540 * sc + 0.5)
        ins = get_safe_insets(sw, sh)
    end
    local x = math.max(10, math.floor((ins.l or 0) / sc) + 6)
    local y = math.max(10, math.floor((ins.t or 0) / sc) + 6)
    local right_pad = math.max(10, math.floor((ins.r or 0) / sc) + 6)
    local w = math.min(448, math.max(200, math.floor(vsw - x - right_pad)))
    local h = has_replay_bar and 88 or 72

    G.setColor(0, 0, 0, 102)
    G.rectangle("fill", x - 2, y + 4, w + 4, h + 3, 11, 11)
    ui.draw_vgrad_rect(x, y, w, h, T.wood_top, T.wood_bot, 10)
    G.setColor(255, 218, 156, 82)
    G.setLineWidth(1.5)
    G.line(x + 10, y + 2, x + w - 10, y + 2)
    G.setColor(T.ink_dark[1], T.ink_dark[2], T.ink_dark[3], 255)
    G.setLineWidth(2.4)
    G.rectangle("line", x, y, w, h, 10, 10)
    ui.draw_brass_rivet(x + 9, y + 10, 3)
    ui.draw_brass_rivet(x + w - 9, y + 10, 3)

    local m_cn = MODE_LABELS[mode] or mode
    ui.draw_pill(x + 18, y + 7, 84, 19, "KR-MP v" .. proto.MOD_VERSION,
        { 152, 34, 28, 245 }, T.gold_mid, T.gold_bright, font_map.tiny_bold)
    local st_ty = y + 7 + (19 - ui.font_h(font_map.tiny)) * 0.5
    ui.print_shadow(string.format("%s · %s %s", m_cn, sock_txt, extra), x + 108, st_ty, { 255, 242, 206, 245 }, nil, nil, nil, font_map.tiny)
    if mode == "IDLE" then
        local ch_en = (s.mp_chat_enabled ~= false)
        add_btn("mp_chat_toggle", ch_en and "队聊:开" or "队聊:关", x + w - 74, y + 7, 58, 19,
            ch_en and "wood" or "crimson", {
                tiny = true, radius = 5,
                fg = ch_en and { 226, 255, 218, 255 } or { 255, 236, 230, 255 },
            })
    end

    local bx, by = x + 16, y + 34
    if mode == "RECORDING" then
        add_btn("stop", "停止并保存 (F8)", bx, by, 128, 26, "crimson", { small = true })
        add_btn("hide", "隐藏 (F9)", bx + 136, by, 76, 26, "wood", { small = true })
    elseif mode == "REPLAYING" then
        local sp = s.replay_speed or 1
        add_btn("speed", string.format("倍速:%dx (F5)", sp), bx, by, 106, 26, (sp > 1) and "battle" or "azure", { small = true })
        add_btn("stop", "停止回放 (F8)", bx + 114, by, 104, 26, "crimson", { small = true })
        add_btn("hide", "隐藏 (F9)", bx + 226, by, 76, 26, "wood", { small = true })
    elseif mode == "VERIFIED_OK" or mode == "DESYNC" then
        add_btn("stop", "返回游戏 (F8)", bx, by, 114, 26, "battle", { small = true })
        add_btn("replay", "重放 (F7)", bx + 122, by, 86, 26, "azure", { small = true })
        add_btn("record", "重录 (F6)", bx + 216, by, 86, 26, "crimson", { small = true })
    else
        local is_mob = proto.is_android()
        local bh, rw, hw = is_mob and 28 or 26, is_mob and 72 or 78, is_mob and 72 or 74
        add_btn("lobby", is_mob and "联机大厅" or "联机大厅 (F10)", bx, by, 134, bh, "battle", { small = true })
        add_btn("record", is_mob and "录制" or "录制 (F6)", bx + 142, by, rw, bh, "crimson", { small = true })
        local nx = bx + 150 + rw
        if s.has_replay then
            add_btn("replay", is_mob and "回放" or "回放 (F7)", nx, by, rw, bh, "azure", { small = true })
            nx = nx + rw + 8
        end
        add_btn("hide", is_mob and "隐藏" or "隐藏 (F9)", nx, by, hw, bh, "wood", { small = true })
    end

    if has_replay_bar then
        local px_b, py_b, pw_b, ph_b = x + 16, y + 68, w - 32, 11
        local frac = math.max(0, math.min(1, tick / math.max(1, max_tick)))
        G.setColor(16, 10, 5, 235)
        G.rectangle("fill", px_b, py_b, pw_b, ph_b, 4, 4)
        local fw = math.floor(pw_b * frac)
        if fw > 0 then
            ui.draw_vgrad_rect(px_b, py_b, fw, ph_b, { 84, 212, 255, 255 }, { 38, 128, 198, 255 }, 4)
        end
        G.setColor(T.gold_mid[1], T.gold_mid[2], T.gold_mid[3], 200)
        G.setLineWidth(1)
        G.rectangle("line", px_b, py_b, pw_b, ph_b, 4, 4)
    end
    return x, y, w, h
end

local function classify_toast_colors(msg)
    if msg:find("失败", 1, true) or msg:find("拒绝", 1, true) or msg:find("超时", 1, true)
        or msg:find("异常", 1, true) or msg:find("断开", 1, true) or msg:find("未找到", 1, true)
        or msg:find("为空", 1, true) or msg:find("请先", 1, true) or msg:find("请等待", 1, true)
        or msg:find("至少", 1, true) or msg:find("最多", 1, true) or msg:find("不匹配", 1, true)
        or msg:find("警告", 1, true) or msg:find("被占用", 1, true) then
        return { 226, 74, 68, 255 }, { 176, 54, 48, 255 }
    elseif msg:find("已连接", 1, true) or msg:find("已创建", 1, true) or msg:find("已加入", 1, true)
        or msg:find("已粘贴", 1, true) or msg:find("就绪", 1, true) or msg:find("已开启", 1, true)
        or msg:find("已恢复", 1, true) or msg:find("已切至", 1, true) or msg:find("已是最新", 1, true) then
        return { 62, 198, 108, 255 }, { 54, 138, 72, 255 }
    end
    return { 234, 174, 58, 255 }, { 164, 114, 42, 255 }
end

local function sanitize_text(s)
    if ui and type(ui.utf8_sanitize) == "function" then
        return ui.utf8_sanitize(s)
    end
    return tostring(s or "")
end

local function draw_lobby_toast(self, G, lobby, msg, accent, border_col, alpha_mul, ca)
    local sw, sh = G.getWidth(), G.getHeight()
    local scale = lobby._ui_scale or ui.compute_lobby_scale(sw, sh)
    local ox = lobby._ui_ox or math.floor((sw - 780 * scale) * 0.5)
    local oy = lobby._ui_oy or math.floor((sh - 486 * scale) * 0.5 + 12 * scale)
    local font_map = ui.make_font_map(scale)
    local tf = font_map.small_bold or font_map.small

    ui.begin_transform(scale, ox, oy)
    local safe_msg = sanitize_text(msg)
    local max_w, pad_x, dot_space = 640, 18, 16
    local text_w = ui.font_w(tf, safe_msg)
    local tw = math.max(240, math.min(max_w, math.ceil(text_w + pad_x * 2 + dot_space + 10)))
    local inner_tw = tw - pad_x * 2 - dot_space

    local nlines = 1
    if tf and tf.getWrap then
        local _, wrapped = tf:getWrap(safe_msg, math.max(80, math.floor(inner_tw * scale)))
        if type(wrapped) == "table" and #wrapped > 1 then nlines = #wrapped end
    end
    local fh = ui.font_h(tf)
    local th = math.max(28, math.ceil(nlines * fh + 11))
    local ins = get_safe_insets(sw, sh)
    local tx = math.floor((780 - tw) * 0.5)
    local ty = math.min(476, math.floor((sh - math.max(6, (ins.b or 0) + 4) - oy) / scale - th))
    self._last_toast_rect = { x = ox + tx * scale, y = oy + ty * scale, w = tw * scale, h = th * scale }

    G.setColor(0, 0, 0, math.floor(138 * alpha_mul))
    G.rectangle("fill", tx - 2, ty + 4, tw + 4, th + 3, 10, 10)
    ui.draw_vgrad_rect(tx, ty, tw, th, ca({ 56, 33, 16, 248 }), ca({ 34, 19, 9, 250 }), 9)
    G.setColor(255, 226, 174, math.floor(72 * alpha_mul))
    G.setLineWidth(1.2)
    G.line(tx + 9, ty + 2, tx + tw - 9, ty + 2)
    G.setColor(border_col[1], border_col[2], border_col[3], math.floor(245 * alpha_mul))
    G.setLineWidth(2.0)
    G.rectangle("line", tx, ty, tw, th, 9, 9)

    local dx, dy = tx + pad_x + 3, ty + th * 0.5
    G.setColor(accent[1], accent[2], accent[3], math.floor(78 * alpha_mul))
    G.circle("fill", dx, dy, 6.2)
    G.setColor(accent[1], accent[2], accent[3], math.floor(255 * alpha_mul))
    G.circle("fill", dx, dy, 3.6)

    ui.print_shadow(msg, tx + pad_x + dot_space, ty + (th - nlines * fh) * 0.5,
        ca({ 255, 246, 222, 255 }), inner_tw, (nlines == 1) and "center" or "left", ca({ 16, 8, 3, 220 }), tf)
    ui.end_transform()
end

local function draw_hud_toast(self, G, T, msg, border_col, ca)
    local bar = self.visible and self._last_bar or nil
    local sw, sh = G.getWidth(), G.getHeight()
    local scale = (bar and bar.scale) or self._ui_scale or ui.compute_hud_scale(sw, sh)
    local ins = get_safe_insets(sw, sh)
    local vsw = sw / scale
    local safe_l = (ins.l or 0) / scale
    local safe_vw = math.max(1, (ins.safe_w or sw) / scale)
    local w = (bar and bar.w) or math.min(448, math.max(200, safe_vw - 20))
    local x = (bar and bar.x) or math.max(10, math.floor(safe_l + (safe_vw - w) * 0.5))
    local y = (bar and (bar.y + bar.h + 8)) or math.max(10, math.floor((ins.t or 0) / scale) + 6)
    local font_map = ui.make_font_map(scale)
    local tf = font_map.small

    ui.begin_transform(scale, 0, 0)
    local safe_msg = sanitize_text(msg)
    local nlines = 1
    if tf and tf.getWrap then
        local _, wrapped = tf:getWrap(safe_msg, math.max(60, math.floor((w - 20) * scale)))
        if type(wrapped) == "table" and #wrapped > 1 then nlines = #wrapped end
    end
    local fh = ui.font_h(tf)
    local th = math.max(28, math.ceil(nlines * fh + 12))
    self._last_toast_rect = { x = x * scale, y = y * scale, w = w * scale, h = th * scale }
    ui.draw_parchment_card(x, y, w, th, {
        top = ca(T.parchment_card),
        bot = ca(T.parchment_card2),
        radius = 7,
        border = ca(border_col, 255),
        border_w = 1.8,
    })
    ui.text(msg, x + 10, y + (th - nlines * fh) * 0.5, ca(T.ink_text), tf, w - 20, "center")
    ui.end_transform()
end

function M.draw_toast(self, lobby)
    if not self.toast or not love.graphics then
        self._last_toast_rect = nil
        return
    end
    local now = love.timer and love.timer.getTime() or 0
    local remain = (self.toast_until or 0) - now
    if remain <= 0 then
        self._last_toast_rect = nil
        return
    end

    local G, T = love.graphics, ui.THEME
    local prev_font = G.getFont()
    local r, g, b, a = G.getColor()
    local prev_blend = G.getBlendMode()
    local alpha_mul = math.max(0, math.min(1, remain / 0.25))
    local function ca(col, override_a)
        return { col[1], col[2], col[3], math.floor((override_a or col[4] or 255) * alpha_mul) }
    end

    local msg = sanitize_text(self.toast)
    local accent, border_col = classify_toast_colors(msg)
    G.push("all")
    G.origin()
    G.setScissor()
    G.setShader()
    G.setBlendMode("alpha")

    if lobby ~= nil and lobby.open == true then
        draw_lobby_toast(self, G, lobby, msg, accent, border_col, alpha_mul, ca)
    else
        draw_hud_toast(self, G, T, msg, border_col, ca)
    end

    G.pop()
    if prev_font then G.setFont(prev_font) end
    G.setColor(r, g, b, a)
    G.setBlendMode(prev_blend)
end

return M
