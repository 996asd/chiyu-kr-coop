-- KR-MP Lobby Preferences Secondary Popover & Mouse-Wheel Modal Paging
-- Flat companion module keeping lobby_draw.lua & lobby_input.lua concise and <= 1,000 lines.
local proto = require("kr_mp.proto")
local fonts = require("kr_mp.fonts")
local catalog = require("kr_mp.catalog")
local lobby_prefs = require("kr_mp.lobby_prefs")
local ui = require("kr_mp.ui_assets")

local M = {}

local FALLBACK_FONT_THEMES = {
    { id = "official", label = "官配", desc = "FL原版官配（JIMOJW手绘标题 + 霞鹜圆体正文）" },
    { id = "rounded",  label = "圆体", desc = "铁皮漫画圆体（全套霞鹜975圆体 粗/细）" },
    { id = "xinwei",   label = "新魏", desc = "皇家战书古风（华文新魏标题 + 霞鹜圆体正文）" },
    { id = "harmony",  label = "鸿蒙", desc = "经典鸿蒙黑体（简洁现代无衬线）" },
}

local FALLBACK_SEAL_STYLES = {
    { id = "callig", label = "圆章", desc = "翡翠/琥珀大蜡封 + 官配手绘双字盖印" },
    { id = "ribbon", label = "缎带", desc = "翡翠/琥珀徽标蜡封 + 底部金边小缎带" },
    { id = "stack",  label = "双行", desc = "经典朱红/琥珀蜡封 + 图标与双字双行" },
    { id = "medal",  label = "飘带", desc = "双飘带皇家勋章 + 图标与双字" },
}

local function get_font_themes()
    return (type(fonts.THEMES) == "table" and #fonts.THEMES > 0) and fonts.THEMES or FALLBACK_FONT_THEMES
end

local function get_seal_styles()
    return (type(ui.SEAL_STYLES) == "table" and #ui.SEAL_STYLES > 0) and ui.SEAL_STYLES or FALLBACK_SEAL_STYLES
end

local function get_active_font_theme()
    local cur = (type(fonts.theme) == "string" and #fonts.theme > 0) and fonts.theme
        or (lobby_prefs.data and lobby_prefs.data.font_theme) or "official"
    local list = get_font_themes()
    for i = 1, #list do
        if list[i].id == cur then return list[i], i end
    end
    return list[1], 1
end

local function get_active_seal_style()
    local cur = (type(ui.seal_style) == "string" and #ui.seal_style > 0) and ui.seal_style
        or (lobby_prefs.data and lobby_prefs.data.seal_style) or "callig"
    local list = get_seal_styles()
    for i = 1, #list do
        if list[i].id == cur then return list[i], i end
    end
    return list[1], 1
end

local function is_chat_enabled(lobby)
    if lobby and lobby.chat and type(lobby.chat.is_enabled) == "function" then
        return lobby.chat:is_enabled()
    end
    return not lobby or lobby.chat_enabled ~= false
end

function M.get_prefs_btn_appearance(lobby)
    local open = (lobby and lobby.prefs_panel_open == true)
    local priv = (lobby and lobby.privacy_mask == true)
    local chat_off = not is_chat_enabled(lobby)
    local marks_off = (lobby and lobby.coop ~= nil and lobby.coop.show_tower_marks == false)
    if open then
        return "偏好▲", "wood"
    elseif priv then
        return "偏好·隐", "azure"
    elseif chat_off or marks_off then
        return "偏好●", "azure"
    end
    return "偏好", "parchment"
end

function M.draw_popover(ctx)
    local lobby, G, T, fm = ctx.lobby, ctx.G, ctx.T, ctx.font_map
    local pw, ph = 352, 294
    local px = ctx.cx + ctx.cw - pw
    local py = ctx.py + 76
    lobby._prefs_panel_rect = { x = px, y = py, w = pw, h = ph }

    -- Subtle dim scrim over the War Table interior so the popover pops clearly
    G.setColor(16, 9, 4, 86)
    G.rectangle("fill", ctx.px + 11, ctx.py + 11, ctx.pw - 22, ctx.ph - 22, 9, 9)

    G.setColor(0, 0, 0, 118)
    G.rectangle("fill", px - 2, py + 4, pw + 4, ph + 4, 11, 11)
    ui.draw_parchment_card(px, py, pw, ph, {
        top = { 255, 249, 232, 255 },
        bot = { 236, 214, 168, 255 },
        border = T.wood_top,
        border_w = 2.4,
        radius = 10,
    })

    local btns = {}
    local function add_pbtn(id, label, x, y, w, h, style, extra)
        local b = { id = id, label = label, x = x, y = y, w = w, h = h, style = style or "parchment" }
        if extra then for k, v in pairs(extra) do b[k] = v end end
        btns[#btns + 1] = b
    end

    -- Header
    ui.draw_pill(px + 12, py + 9, 178, 21, "偏好设置 · 界面与直播", T.wood_mid, T.ink_dark, T.gold_bright, fm.tiny_bold)
    ui.text("点外部/ESC收起", px + 196, py + 13, T.ink_muted, fm.tiny, 116, "right")
    add_pbtn("close_prefs_panel", "×", px + pw - 32, py + 8, 22, 22, "crimson", { tiny = true })

    local ix, iw = px + 12, pw - 24
    local y = py + 38

    -- Section 1: 4 Font Themes
    local cur_font = get_active_font_theme()
    local f_list = get_font_themes()
    ui.text("字体风格（4 套手绘/圆体实时切换）", ix, y, T.ink_text, fm.small_bold)
    ui.text(cur_font.desc or "", ix, y + 17, T.ink_muted, fm.tiny, iw, "left")
    local gap4 = 6
    local bw4 = math.floor((iw - gap4 * 3) / 4)
    for i = 1, math.min(#f_list, 4) do
        local th = f_list[i]
        local act = (cur_font.id == th.id)
        local bx = ix + (i - 1) * (bw4 + gap4)
        add_pbtn("set_font_theme", act and (th.label .. " √") or th.label,
            bx, y + 34, bw4, 25, act and "azure" or "parchment", {
                tiny = true, theme_id = th.id, active = act,
            })
    end
    y = y + 67

    -- Section 2: 4 Wax Seal Styles
    local cur_seal = get_active_seal_style()
    local s_list = get_seal_styles()
    ui.text("备战蜡封样式（4 套皇家印章）", ix, y, T.ink_text, fm.small_bold)
    ui.text(cur_seal.desc or "", ix, y + 17, T.ink_muted, fm.tiny, iw, "left")
    for i = 1, math.min(#s_list, 4) do
        local st = s_list[i]
        local act = (cur_seal.id == st.id)
        local bx = ix + (i - 1) * (bw4 + gap4)
        add_pbtn("set_seal_style", act and (st.label .. " √") or st.label,
            bx, y + 34, bw4, 25, act and "azure" or "parchment", {
                tiny = true, style_id = st.id, active = act,
            })
    end
    y = y + 68

    -- Divider
    G.setColor(T.parchment_line[1], T.parchment_line[2], T.parchment_line[3], 150)
    G.setLineWidth(1)
    G.line(ix, y, ix + iw, y)
    y = y + 8

    -- Section 3: Low-frequency & Streamer Switches
    local sw_w = 114
    local sw_x = ix + iw - sw_w

    local priv = (lobby.privacy_mask == true)
    ui.text("主播防窥打码（隐藏连接地址）", ix, y + 5, T.ink_text, fm.small)
    add_pbtn("toggle_privacy", priv and "防窥:开 √" or "防窥:关", sw_x, y, sw_w, 25,
        priv and "azure" or "parchment", { tiny = true })
    y = y + 32

    local chat_on = is_chat_enabled(lobby)
    ui.text("双人文字队聊（主播可一键禁聊）", ix, y + 5, T.ink_text, fm.small)
    add_pbtn("toggle_chat_enabled", chat_on and "队聊:开 √" or "队聊:关 (已屏蔽)", sw_x, y, sw_w, 25,
        chat_on and "battle" or "crimson", { tiny = true })
    y = y + 32

    local marks_on = (lobby.coop == nil) or (lobby.coop.show_tower_marks ~= false)
    ui.text("防御塔底座红蓝归属徽记", ix, y + 5, T.ink_text, fm.small)
    add_pbtn("toggle_tower_marks", marks_on and "塔底徽记:开 √" or "塔底徽记:关", sw_x, y, sw_w, 25,
        marks_on and "wood" or "parchment", { tiny = true })

    local allow_hover = not proto.is_android()
    for _, b in ipairs(btns) do
        local hover = allow_hover and (ctx.mx >= b.x and ctx.mx <= b.x + b.w and ctx.my >= b.y and ctx.my <= b.y + b.h)
        ui.draw_button(b, hover, fm)
    end
    return btns
end

-- === Button Handlers (registered into lobby_input.lua BTN_HANDLERS) ===

local H = {}

function H.toggle_prefs_panel(lobby)
    lobby.prefs_panel_open = not (lobby.prefs_panel_open == true)
    if lobby.prefs_panel_open and lobby.set_focus then
        lobby:set_focus(nil)
    end
end

function H.close_prefs_panel(lobby)
    lobby.prefs_panel_open = false
end

local function apply_font_theme(lobby, info)
    if not info then return end
    if type(lobby_prefs.set_pref) == "function" then
        lobby_prefs.set_pref("font_theme", info.id)
    end
    if lobby.save_prefs then lobby:save_prefs() end
    if lobby.overlay and lobby.overlay.show_toast then
        lobby.overlay:show_toast("已切换字体风格：" .. tostring(info.desc or info.label), 2.6)
    end
end

local function apply_seal_style(lobby, info)
    if not info then return end
    if type(lobby_prefs.set_pref) == "function" then
        lobby_prefs.set_pref("seal_style", info.id)
    end
    if lobby.save_prefs then lobby:save_prefs() end
    if lobby.overlay and lobby.overlay.show_toast then
        lobby.overlay:show_toast("已切换蜡封样式：" .. tostring(info.desc or info.label), 2.6)
    end
end

function H.set_font_theme(lobby, btn)
    local id = btn and btn.theme_id
    if not id then return end
    local info = (type(fonts.set_theme) == "function") and fonts.set_theme(id) or nil
    if not info then
        fonts.theme = id
        info = get_active_font_theme()
    end
    apply_font_theme(lobby, info)
end

function H.cycle_font_theme(lobby)
    local info
    if type(fonts.cycle_theme) == "function" then
        info = fonts.cycle_theme()
    else
        local _, idx = get_active_font_theme()
        local list = get_font_themes()
        info = list[(idx % #list) + 1]
        fonts.theme = info.id
    end
    apply_font_theme(lobby, info)
end

function H.set_seal_style(lobby, btn)
    local id = btn and btn.style_id
    if not id then return end
    local info = (type(ui.set_seal_style) == "function") and ui.set_seal_style(id) or nil
    if not info then
        ui.seal_style = id
        info = get_active_seal_style()
    end
    apply_seal_style(lobby, info)
end

function H.cycle_seal_style(lobby)
    local info
    if type(ui.cycle_seal_style) == "function" then
        info = ui.cycle_seal_style()
    else
        local _, idx = get_active_seal_style()
        local list = get_seal_styles()
        info = list[(idx % #list) + 1]
        ui.seal_style = info.id
    end
    apply_seal_style(lobby, info)
end

M.BTN_HANDLERS = H

-- === Mouse-Wheel Modal Paging (201 Stages / Sakura Nodes / Guide) ===

function M.wheelmoved(lobby, dx, dy)
    if not (lobby and lobby.open) then return false end
    local wdy = tonumber(dy) or 0
    if wdy == 0 then return true end
    local step = (wdy > 0) and -1 or 1
    local sm = lobby.sub_modal

    if sm == "stages" then
        local packs = catalog.STAGE_PACKS or {}
        local pack = packs[lobby.stage_pack_idx] or packs[1]
        local total_pages = (pack and pack.stages) and math.max(1, math.ceil(#pack.stages / 30)) or 1
        local cur = math.max(1, math.min(total_pages, tonumber(lobby.stage_page) or 1))
        local nxt = math.max(1, math.min(total_pages, cur + step))
        if nxt ~= cur then
            lobby.stage_page = nxt
            ui.play_sfx("tab")
        end
        return true
    elseif sm == "sakura" and lobby.sakura then
        local sk = lobby.sakura
        local show_wizard = (lobby.sakura_show_wizard == true)
            or (not sk.user_info and lobby.sakura_wizard_dismissed ~= true)
        if not show_wizard then
            local total_pages = nil
            for _, b in ipairs(lobby.buttons or {}) do
                if (b.id == "sakura_nodes_next" or b.id == "sakura_nodes_prev") and tonumber(b.total_pages) then
                    total_pages = math.max(1, math.floor(tonumber(b.total_pages)))
                    break
                end
            end
            if not total_pages then
                local nlist = sk.recommended_nodes or {}
                total_pages = math.max(1, math.ceil(#nlist / 5))
            end
            local cur = math.max(1, math.min(total_pages, tonumber(sk.node_page) or 1))
            local nxt = math.max(1, math.min(total_pages, cur + step))
            if nxt ~= cur then
                sk.node_page = nxt
                ui.play_sfx("tab")
            end
        end
        return true
    elseif sm == "guide" then
        local cur = math.max(1, math.min(4, tonumber(lobby.guide_tab) or 1))
        local nxt = math.max(1, math.min(4, cur + step))
        if nxt ~= cur then
            lobby.guide_tab = nxt
            ui.play_sfx("tab")
        end
        return true
    end
    return true
end

return M
