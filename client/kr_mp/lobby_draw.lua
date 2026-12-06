-- KR-MP Lobby Main Renderer (V2 Ironhide Native Parchment & Hand-Hewn Oak War-Table)
-- Delegates home tabs to lobby_draw_home.lua and modals to lobby_draw_*.lua.
local proto = require("kr_mp.proto")
local catalog = require("kr_mp.catalog")
local loadout = require("kr_mp.coop_loadout")
local hero_skills = require("kr_mp.hero_skills")
local lobby_room = require("kr_mp.lobby_room")
local lobby_prefs = require("kr_mp.lobby_prefs")
local ime_win = require("kr_mp.ime_win")
local ui = require("kr_mp.ui_assets")
local home_view = require("kr_mp.lobby_draw_home")
local prefs_ui = require("kr_mp.lobby_prefs_ui")
local modals = require("kr_mp.lobby_draw_modals")
local skills_modal = require("kr_mp.lobby_draw_skills")
local sakura_modal = require("kr_mp.lobby_draw_sakura")
local server_modal = require("kr_mp.lobby_draw_server")
local report_modal = require("kr_mp.lobby_draw_report")

local get_stage_clean_title = home_view.get_stage_clean_title
local mask_if_private = home_view.mask_if_private

local M = {}

local PACK_TAG_STYLES = {
    kr6 = { bg = { 24, 54, 108, 230 }, border = { 136, 198, 255, 225 }, fg = { 228, 246, 255, 255 }, era = "6代·创世" },
    kr5 = { bg = { 46, 26, 12, 220 },  border = { 218, 166, 78, 220 },  fg = { 255, 232, 164, 255 }, era = "5代·联盟" },
    kr4 = { bg = { 76, 22, 64, 225 },  border = { 224, 128, 212, 215 }, fg = { 255, 226, 250, 255 }, era = "4代·复仇" },
    kr3 = { bg = { 30, 64, 38, 225 },  border = { 132, 214, 148, 210 }, fg = { 232, 255, 236, 255 }, era = "3代·起源" },
    kr2 = { bg = { 98, 56, 18, 225 },  border = { 242, 186, 94, 215 },  fg = { 255, 240, 204, 255 }, era = "2代·前线" },
    kr1 = { bg = { 96, 30, 30, 225 },  border = { 236, 132, 126, 210 }, fg = { 255, 230, 226, 255 }, era = "1代·初代" },
}

local DIFF_STYLES = {
    [1] = { name = "休闲",   stars = "★☆☆",  col = { 42, 118, 56, 255 },  star_col = { 255, 236, 172, 255 } },
    [2] = { name = "普通",   stars = "★★☆",  col = { 168, 92, 24, 255 },  star_col = { 255, 236, 172, 255 } },
    [3] = { name = "老兵",   stars = "★★★",  col = { 158, 32, 32, 255 },  star_col = { 255, 236, 172, 255 } },
    [4] = { name = "不可能", stars = "★★★★", col = { 126, 24, 148, 255 }, star_col = { 242, 168, 255, 255 } },
}

local function get_stage_pack_info(level_idx)
    local info = catalog.get_stage_info(level_idx)
    if info and info.pack_id then return info.pack_id end
    local idx = tonumber(level_idx) or 101
    if idx >= 251 then return "kr6"
    elseif idx >= 150 then return "kr4"
    elseif idx >= 101 then return "kr5"
    elseif idx <= 22 or idx == 86 then return "kr3"
    elseif idx <= 44 or idx >= 77 then return "kr2"
    else return "kr1" end
end

local GLOBAL_MODAL_TITLES = {
    guide = "新手指南 · 1分钟开黑",
    sakura = "樱花映射助手 · SakuraFrp",
    server_host = "一键开服助手 · 自建公网大厅",
    report = "报错诊断与反馈 · 黑匣子工具",
}

local ROOM_MODAL_TITLES = {
    stages = "战役舆图 · 选择关卡",
    hero1 = "英雄殿 · 选 1P 主将",
    hero2 = "英雄殿 · 选 2P 队友",
    skills1 = "英雄殿 · 1P 技能加点",
    skills2 = "英雄殿 · 2P 技能加点",
    towers = "皇家军械库 · 59选12",
    powers = "战前军械 · 天灾 / 援军 / 科技",
    voice = "语音调音 · 麦克风设置",
}

local function resolve_banner_title(lobby)
    local global_t = GLOBAL_MODAL_TITLES[lobby.sub_modal]
    if global_t then return global_t end
    if lobby.view == "home" then return "联机酒馆 · 冒险驿站" end
    return ROOM_MODAL_TITLES[lobby.sub_modal] or "双人同盟 · 皇家战桌"
end

local function draw_room_hero_card(ctx, pid, x, y, w, h, is_host)
    local lobby, G, T, fm, add_btn = ctx.lobby, ctx.G, ctx.T, ctx.font_map, ctx.add_btn
    local is_p1 = (pid == 1)
    local top_c = is_p1 and T.p1_top or T.p2_top
    local bot_c = is_p1 and T.p1_bot or T.p2_bot
    local brd_c = is_p1 and T.p1_border or T.p2_border
    local lgt_c = is_p1 and T.p1_light or T.p2_light
    local hero_idx = lobby.room.heroes[pid]

    G.setColor(34, 18, 6, 72)
    G.rectangle("fill", x + 2, y + 4, w, h, 10, 10)
    ui.draw_vgrad_rect(x, y, w, h, top_c, bot_c, 10)
    G.setColor(is_p1 and 168 or 255, is_p1 and 222 or 180, is_p1 and 255 or 175, is_p1 and 78 or 76)
    G.setLineWidth(1.5)
    G.line(x + 10, y + 2, x + w - 10, y + 2)
    G.setColor(brd_c[1], brd_c[2], brd_c[3], 255)
    G.setLineWidth(2.2)
    G.rectangle("line", x, y, w, h, 10, 10)

    ui.print_shadow(is_p1 and "1P 蓝方主将" or "2P 红方协防", x + 10, y + 6, lgt_c, nil, nil, nil, fm.tiny_bold)
    if is_p1 then
        ui.draw_pill(x + w - 44, y + 4, 36, 17, "房主", { 12, 26, 48, 175 }, nil, T.gold_bright, fm.tiny_bold)
    end

    local hp_x, hp_y, hp_w, hp_h = x + 8, y + 24, w - 16, 152
    ui.draw_hero_big_portrait(hero_idx, hp_x, hp_y, hp_w, hp_h, {
        radius = 7, pad = 2,
        bg = is_p1 and { 16, 34, 58, 255 } or { 44, 12, 14, 255 },
        border = T.gold_mid, border_w = 2,
    })
    ui.draw_vgrad_rect(hp_x + 2, hp_y + hp_h - 46, hp_w - 4, 44,
        is_p1 and { 10, 22, 38, 0 } or { 36, 8, 10, 0 },
        is_p1 and { 8, 18, 32, 232 } or { 32, 6, 8, 232 }, 4)
    ui.print_shadow(catalog.get_hero_label(hero_idx), hp_x + 8, hp_y + hp_h - 36, T.gold_bright, nil, nil, nil, fm.hero)
    local r_info = loadout.get_player_reinf_spec(lobby.room and lobby.room.reinforcements, pid)
    local r_short = (r_info and r_info.short) or "默认援军"
    ui.print_shadow("#" .. tostring(hero_idx) .. " · " .. r_short, hp_x + 8, hp_y + hp_h - 17, lgt_c, nil, nil, nil, fm.tiny)

    if lobby.voice and lobby.voice.supported then
        local v_talk, v_lvl = lobby.voice:get_seat_state(pid, lobby.local_pid)
        if v_talk or (lobby.local_pid == pid and v_lvl > 0.06 and lobby.voice.mode ~= "mute") then
            G.setColor(is_p1 and 10 or 44, is_p1 and 26 or 12, is_p1 and 44 or 14, 215)
            G.rectangle("fill", hp_x + hp_w - 44, hp_y + hp_h - 24, 38, 18, 5, 5)
            if is_p1 then
                G.setColor(v_talk and 92 or 120, v_talk and 242 or 178, v_talk and 148 or 230, 220)
            else
                G.setColor(v_talk and 106 or 236, v_talk and 244 or 162, v_talk and 148 or 156, 220)
            end
            G.setLineWidth(1.2)
            G.rectangle("line", hp_x + hp_w - 44, hp_y + hp_h - 24, 38, 18, 5, 5)
            ui.draw_voice_eq(hp_x + hp_w - 40, hp_y + hp_h - 22, 30, 14, v_lvl, v_talk,
                is_p1 and { 118, 255, 168, 255 } or { 255, 226, 118, 255 },
                is_p1 and { 84, 206, 255, 230 } or { 255, 132, 128, 235 })
        end
        if v_talk then
            ui.draw_speaking_glow(x, y, w, h, 10,
                is_p1 and { 92, 242, 152, 255 } or { 112, 244, 148, 255 }, v_lvl)
        end
    end

    local sk_badge = hero_skills.get_summary_badge(lobby.room and lobby.room.hero_skills, pid, hero_idx)
    if sk_badge then
        ui.draw_pill(hp_x + 5, hp_y + 5, 76, 17, sk_badge,
            (sk_badge == "技能全关" or sk_badge == "已关大招") and { 154, 38, 34, 232 } or { 168, 102, 22, 232 },
            T.gold_mid, { 255, 250, 236, 255 }, fm.tiny_bold)
    end
    local sk_lbl = sk_badge and "技能·已调" or "技能加点"
    local bw_l = math.floor((w - 22) * 0.54)
    local bw_r = (w - 22) - bw_l
    if is_p1 then
        if is_host then
            add_btn("open_hero1", "换 1P 英雄", x + 8, y + 182, bw_l, 26, "azure", { tiny = true })
            add_btn("open_skills1", sk_lbl, x + 14 + bw_l, y + 182, bw_r, 26, sk_badge and "battle" or "parchment", { tiny = true })
        else
            ui.draw_pill(x + 8, y + 184, bw_l, 22, "房主主控主将",
                { 14, 34, 62, 185 }, { 112, 178, 238, 130 }, T.p1_light, fm.tiny_bold)
            add_btn("open_skills1", "看1P技能", x + 14 + bw_l, y + 182, bw_r, 26, "parchment", { tiny = true })
        end
    else
        add_btn("open_hero2", "换 2P 英雄", x + 8, y + 182, bw_l, 26, "crimson", { tiny = true })
        add_btn("open_skills2", sk_lbl, x + 14 + bw_l, y + 182, bw_r, 26, sk_badge and "battle" or "parchment", { tiny = true })
        local rdy_ok = lobby.peer_connected and ((is_host and lobby.peer_ready) or (not is_host and lobby.local_ready))
        local seal_st = (not lobby.peer_connected) and "waiting" or (rdy_ok and "ready" or "joined")
        ui.draw_wax_seal(x + w - 28, y + 28, 28, seal_st, fm)
    end
end

local function resolve_room_mode(room)
    local mode_id = tonumber(room and room.level_mode) or 1
    if type(lobby_room.get_level_mode) == "function" then
        local ok_m, res_m = pcall(lobby_room.get_level_mode, room)
        if ok_m and tonumber(res_m) then mode_id = math.floor(tonumber(res_m)) end
    end
    local mode_lbl = nil
    if type(lobby_room.get_level_mode_label) == "function" then
        local ok_l, res_l = pcall(lobby_room.get_level_mode_label, room)
        if ok_l and type(res_l) == "string" and #res_l > 0 then mode_lbl = res_l end
    end
    if not mode_lbl then
        local idx = tonumber(room and room.level_idx) or 101
        local fb = { [1] = "战役", [2] = (idx >= 251) and "闪电战" or "英雄", [3] = "钢铁" }
        mode_lbl = fb[mode_id] or "战役"
    end
    return mode_id, mode_lbl
end

local function draw_room_center_column(ctx, mid_x, y, mid_w, is_host)
    local lobby, T, fm, add_btn = ctx.lobby, ctx.T, ctx.font_map, ctx.add_btn
    ui.draw_parchment_card(mid_x, y, mid_w, 148, {
        top = { 255, 250, 238, 255 }, bot = { 238, 218, 174, 255 },
        border = { 138, 94, 40, 245 }, border_w = 2, thumbtack = true, radius = 9,
    })
    local mp_x, mp_y, mp_w, mp_h = mid_x + 8, y + 10, mid_w - 16, 128
    ui.draw_stage_thumb(lobby.room.level_idx, mp_x, mp_y, mp_w, mp_h, {
        radius = 6, pad = 1, bg = { 42, 26, 12, 255 }, border = { 88, 56, 24, 255 }, border_w = 1.8,
    })
    ui.draw_vgrad_rect(mp_x + 1, mp_y + mp_h - 52, mp_w - 2, 51, { 24, 12, 4, 0 }, { 22, 10, 4, 235 }, 4)
    local pks = PACK_TAG_STYLES[get_stage_pack_info(lobby.room.level_idx)] or PACK_TAG_STYLES.kr5
    ui.draw_pill(mp_x + 7, mp_y + 7, 66, 19, pks.era, pks.bg, pks.border, pks.fg, fm.tiny_bold)
    local auto_on = (lobby.room.auto_next_stage ~= false)
    add_btn("toggle_auto_next", auto_on and "自动下一关:开" or "自动下一关:关",
        mp_x + 79, mp_y + 6, 108, 22, auto_on and "battle" or "parchment", { tiny = true })
    add_btn("open_stages", string.format("切换地图 (%d关)", catalog.TOTAL_STAGES or 201),
        mp_x + mp_w - 114, mp_y + 6, 108, 22, "wood", { tiny = true })
    local mode_id, mode_lbl = resolve_room_mode(lobby.room)
    local mode_style = (mode_id == 3) and "crimson" or ((mode_id == 2) and "azure" or "parchment")
    add_btn("mode_cycle", "模式:" .. mode_lbl, mp_x + mp_w - 98, mp_y + 32, 92, 22, mode_style, { tiny = true })
    local df_info = DIFF_STYLES[lobby.room.level_difficulty] or DIFF_STYLES[2]
    ui.print_shadow("出征战役目标", mp_x + 10, mp_y + mp_h - 40, { 255, 224, 152, 245 }, nil, nil, nil, fm.tiny)
    ui.print_shadow(get_stage_clean_title(lobby.room.level_idx), mp_x + 10, mp_y + mp_h - 23, { 255, 248, 224, 255 }, nil, nil, nil, fm.hero)
    ui.print_shadow(df_info.stars, mp_x + mp_w - 72, mp_y + mp_h - 22, df_info.star_col or T.gold_bright, 64, "right", nil, fm.small_bold)

    local ry_rules, rh_rules = y + 158, 56
    local rw_rule = math.floor((mid_w - 14) / 3)
    local econ_short = (lobby.room.econ_mode == "independent") and "独立 50/50" or "共享金库"
    local tower_short = (lobby.room.tower_mode == "owned") and "红蓝保护" or "自由共享"

    add_btn("diff_cycle", "战役难度\n" .. df_info.name, mid_x, ry_rules, rw_rule, rh_rules, "parchment", { small = true, fg = df_info.col })
    add_btn("econ_toggle", "军费账本\n" .. econ_short, mid_x + rw_rule + 7, ry_rules, rw_rule, rh_rules, "parchment", { small = true })
    add_btn("tower_toggle", "防御塔权\n" .. tower_short, mid_x + (rw_rule + 7) * 2, ry_rules, rw_rule, rh_rules, "parchment", { small = true })
end

local function draw_room_armory_tray(ctx, y, is_host)
    local lobby, G, T, cx, cw, mx, my, fm, add_btn = ctx.lobby, ctx.G, ctx.T, ctx.cx, ctx.cw, ctx.mx, ctx.my, ctx.font_map, ctx.add_btn
    local tray_h = 92
    ui.draw_armory_tray(cx, y, cw, tray_h, 9)
    local deck = lobby.room.towers or catalog.DEFAULT_TOWERS
    local icon_sz, icon_gap = 50, 9
    local total_tw = 12 * icon_sz + 11 * icon_gap
    local row_x = cx + math.floor((cw - total_tw) * 0.5)
    local row_y = y + 34
    local hovered_tw_name = nil

    for i = 1, 12 do
        local tid = deck[i]
        local ix = row_x + (i - 1) * (icon_sz + icon_gap)
        local is_hov = (tid ~= nil and mx >= ix and mx <= ix + icon_sz and my >= row_y and my <= row_y + icon_sz)
        local dy_lift = is_hov and -3 or 0
        if is_hov then hovered_tw_name = catalog.get_tower_name(tid) end

        G.setColor(22, 12, 6, 245)
        G.rectangle("fill", ix, row_y + dy_lift, icon_sz, icon_sz, 7, 7)
        if tid then
            ui.draw_tower_icon(tid, ix, row_y + dy_lift, icon_sz, icon_sz, {
                radius = 7, pad = 2, bg = { 32, 18, 9, 250 },
                border = is_hov and T.gold_bright or { 128, 86, 42, 235 },
                border_w = is_hov and 2.2 or 1.4,
            })
        else
            G.setColor(92, 62, 32, 125)
            G.setLineWidth(1.2)
            G.rectangle("line", ix, row_y, icon_sz, icon_sz, 7, 7)
        end
    end

    local era_id = loadout.normalize_tower_era(lobby.room.tower_era)
    local era_info = loadout.get_tower_era_info(era_id)
    local era_lbl = (era_info and era_info.short) or "前3代塔:开"
    ui.print_shadow(string.format("防御塔盘 (%d/12)", #deck), cx + 14, y + 8, T.gold_bright, nil, nil, nil, fm.small_bold)
    local era_style = (era_id == "modern") and "battle" or ((era_id == "classic") and "azure" or "parchment")
    add_btn("toggle_tower_era", era_lbl, cx + 118, y + 5, 92, 23, era_style, { tiny = true })
    ui.draw_pill(cx + 216, y + 7, 132, 19,
        hovered_tw_name and ("检阅：" .. hovered_tw_name)
            or (proto.is_android() and "点右上角配置防御塔" or "悬停图标查看防御塔"),
        { 18, 10, 4, 175 }, { 196, 148, 72, 115 },
        hovered_tw_name and T.gold_bright or { 228, 202, 154, 215 }, fm.tiny)

    local tech_tag = (lobby.room.max_tech ~= false) and "法术与满级科技" or "法术与科技"
    if is_host and (not lobby.transport:is_online()) and (not proto.is_android()) then
        add_btn("open_powers", tech_tag, cx + cw - 376, y + 5, 108, 23, "azure", { tiny = true })
        add_btn("open_sakura", "樱花助手", cx + cw - 262, y + 5, 68, 23, "parchment", { tiny = true })
        add_btn("open_guide", "教程", cx + cw - 188, y + 5, 62, 23, "parchment", { tiny = true, tab = 2 })
        add_btn("open_towers", string.format("配置%d选12", catalog.TOTAL_TOWERS or 59), cx + cw - 120, y + 5, 108, 23, "wood", { tiny = true })
    else
        add_btn("open_powers", is_host and tech_tag or "选2P援军 / 科技", cx + cw - 310, y + 5, 112, 23, "azure", { tiny = true })
        add_btn("open_guide", "新手教程", cx + cw - 192, y + 5, 66, 23, "parchment", { tiny = true, tab = 2 })
        add_btn("open_towers", string.format("配置%d选12", catalog.TOTAL_TOWERS or 59), cx + cw - 120, y + 5, 108, 23, "wood", { tiny = true })
    end
    return tray_h
end

local function draw_room_footer(ctx, y, is_host, link_ok)
    local lobby, cx, cw, add_btn = ctx.lobby, ctx.cx, ctx.cw, ctx.add_btn
    local cta_h, close_w, rep_w, chat_w = 42, 104, 88, 78
    local diag = lobby.boot and lobby.boot.diagnostics
    local has_issue = (diag ~= nil and (diag.has_unread_issue == true or diag.prev_issue_fname ~= nil))
    local chat_on = (lobby.chat_enabled ~= false)
    if lobby.chat and lobby.chat.is_enabled then chat_on = lobby.chat:is_enabled() end
    local chat_open = chat_on and (lobby.chat ~= nil and lobby.chat:is_typing())
    local chat_unread = chat_on and ((lobby.chat and lobby.chat:get_unread_count()) or 0) or 0
    local chat_lbl = (not chat_on) and "已禁聊"
        or (chat_open and "收起聊天" or (chat_unread > 0 and string.format("聊天(%d)", chat_unread) or "聊天"))
    local chat_style = (not chat_on) and "parchment"
        or (chat_open and "azure" or (chat_unread > 0 and "battle" or "wood"))
    local sw_w = (not chat_on) and 76 or 0
    local main_w = cw - close_w - rep_w - chat_w - (sw_w > 0 and (sw_w + 32) or 24)
    local sw_x = cx + main_w + 8
    local chat_x = sw_w > 0 and (sw_x + sw_w + 8) or (cx + main_w + 8)
    local rep_x = chat_x + chat_w + 8
    local disc_lbl
    if lobby.transport:is_online() then
        disc_lbl = lobby.online_reconnecting_room and "公网连接断开 · 重连中..." or "已与服务器断开连接"
    elseif is_host then
        disc_lbl = "房间监听已关闭"
    else
        disc_lbl = "已与房主断开连接"
    end
    if is_host then
        local can_start = link_ok and lobby.peer_connected
        if not link_ok then
            add_btn("start_match", disc_lbl, cx, y, main_w, cta_h, "battle", { large = true, disabled = true, radius = 9 })
        elseif can_start then
            add_btn("start_match", "出征守关！", cx, y, main_w, cta_h, "battle", { large = true, radius = 9 })
        else
            local port = lobby.transport and lobby.transport.get_port and lobby.transport:get_port() or proto.DEFAULT_TCP_PORT
            local sk_disp = (not lobby.transport:is_online()) and lobby.sakura and lobby.sakura:get_host_share_addr(port) or nil
            local wait_lbl, wait_style, cta_act
            if lobby.transport:is_online() then
                wait_lbl, wait_style, cta_act = "等待 2P · 点此复制邀请口令", "azure", "copy_net_info"
            elseif sk_disp then
                wait_lbl, wait_style, cta_act = "等待 2P · 点此复制樱花地址", "azure", "copy_net_info"
            elseif lobby.net_tab == "sakura" and not proto.is_android() then
                wait_lbl, wait_style, cta_act = "未开樱花隧道 · 点此开樱花助手", "wood", "open_sakura"
            else
                wait_lbl, wait_style, cta_act = "等待 2P · 点此复制局域网地址", "azure", "copy_net_info"
            end
            add_btn("host_wait_cta", wait_lbl, cx, y, main_w, cta_h, wait_style, { small = false, radius = 9, cta_act = cta_act })
        end
    else
        local ready_lbl = (not link_ok) and disc_lbl
            or (lobby.local_ready and "已就绪 · 等待房主开局" or "点击准备就绪！")
        add_btn("toggle_ready", ready_lbl,
            cx, y, main_w, cta_h, "battle", { large = true, disabled = not link_ok, radius = 9 })
    end
    if sw_w > 0 then
        add_btn("toggle_chat_enabled", "队聊:关", sw_x, y, sw_w, cta_h, "crimson", {
            small = true, radius = 9, fg = { 255, 240, 234, 255 },
        })
    end
    add_btn("toggle_room_chat", chat_lbl, chat_x, y, chat_w, cta_h, chat_style, {
        small = true, radius = 9, disabled = not chat_on,
    })
    add_btn("export_report", has_issue and "报错反馈!" or "报错反馈",
        rep_x, y, rep_w, cta_h, has_issue and "crimson" or "parchment", { small = true, radius = 9 })
    add_btn("leave_room", is_host and "关闭房间" or "离开房间", cx + cw - close_w, y, close_w, cta_h, "crimson", { radius = 9 })
end

local function draw_room(ctx)
    local lobby, G, T, cx, cw, py, fm, add_btn = ctx.lobby, ctx.G, ctx.T, ctx.cx, ctx.cw, ctx.py, ctx.font_map, ctx.add_btn
    lobby.ensure_room_defaults(lobby.room)
    local is_host = (lobby.role == "host")
    local rtt = lobby.transport:get_rtt_ms()
    local d_turns = lobby.normalize_delay_turns(lobby.room.input_delay_turns)
    local delay_lbl = lobby.DELAY_LABELS[d_turns] or "缓冲:局域网100ms"
    local marks_on = (lobby.coop == nil) or (lobby.coop.show_tower_marks ~= false)

    -- Row 1: Top Status, Voice Strip, Delay & Tower Marks
    local y = py + 40
    local link_ok = (lobby.is_room_link_alive == nil) or lobby:is_room_link_alive()
    local status_txt, status_col
    if lobby.online_reconnecting_room then
        status_txt = string.format("公网重连中 (%d/4)", math.max(1, tonumber(lobby.online_reconnect_attempt) or 1))
        status_col = { 176, 62, 24, 255 }
    elseif lobby.transport:is_online() and not link_ok then
        status_txt = "公网已断开"
        status_col = { 166, 36, 36, 255 }
    else
        status_txt = lobby.peer_connected and "同盟已集结 (2/2)" or "等待 2P 入阵 (1/2)"
        status_col = T.ink_text
    end
    ui.draw_ping_dot(cx + 8, y + 12, rtt, link_ok and lobby.peer_connected)
    ui.text(status_txt, cx + 20, y + 5, status_col, fm.small_bold)

    local net_info, net_style, net_fg
    local port_drifted = is_host and (not lobby.transport:is_online()) and lobby.transport:is_port_drifted()
    local sk_disp = nil
    if is_host and (not lobby.transport:is_online()) and (not port_drifted) and lobby.sakura then
        sk_disp = lobby.sakura:get_host_share_addr(lobby.transport:get_port())
    end
    if lobby.transport:is_online() then
        net_info = string.format("#%s (点复制) · %dms", tostring(lobby.online_room_code or "----"), rtt)
        net_style = "parchment"
    elseif port_drifted then
        net_info = string.format("警告!端口:%d!", lobby.transport:get_port())
        net_style = "crimson"
        net_fg = { 255, 244, 218, 255 }
    elseif is_host and sk_disp then
        local shown = mask_if_private(lobby, sk_disp)
        if #shown > 14 then shown = ui.utf8_trunc_head(shown, 13, "..") end
        net_info = "樱花:" .. shown
        net_style = "battle"
        net_fg = { 255, 252, 236, 255 }
    elseif is_host then
        net_info = string.format("TCP:%d(复制)·%dms", lobby.transport:get_port(), rtt)
        net_style = "parchment"
    else
        net_info = string.format("直连(复制)·%dms", rtt)
        net_style = "parchment"
    end
    local info_w = is_host and 166 or 154
    add_btn("copy_net_info", net_info, cx + 136, y, info_w, 24, net_style, {
        tiny = true, fg = net_fg or T.ink_sub,
    })

    if lobby.voice then
        local v_ok, v_mode, v_talk = lobby.voice.supported, lobby.voice.mode, lobby.voice.local_talking
        local v_style = (v_ok and v_talk) and "battle" or ((v_ok and v_mode ~= "mute") and "wood" or "parchment")
        local v_fg = (v_mode == "mute" or not v_ok) and { 158, 42, 42, 255 }
            or ((v_mode == "vad") and { 196, 255, 206, 255 } or { 255, 240, 198, 255 })
        local vx = cx + 136 + info_w + 6
        add_btn("voice_cycle", lobby.voice:get_mode_lobby_label(), vx, y, 98, 24, v_style, {
            tiny = true, fg = v_talk and { 255, 255, 242, 255 } or v_fg,
        })
        add_btn("open_voice_mixer", "调音", vx + 102, y, 42, 24, "azure", { tiny = true })
        local aux_lbl, aux_style, aux_fg
        if lobby.peer_connected then
            local pm = lobby.voice.peer_muted
            aux_lbl = pm and "已静" or "听筒"
            aux_style = pm and "crimson" or "parchment"
            aux_fg = pm and { 255, 236, 232, 255 } or { 42, 118, 56, 255 }
        else
            local st = lobby.voice.self_test
            aux_lbl = st and "试麦√" or "试麦"
            aux_style = st and "battle" or "parchment"
            aux_fg = st and { 255, 255, 238, 255 } or T.ink_text
        end
        add_btn("voice_aux", aux_lbl, vx + 148, y, 46, 24, aux_style, { tiny = true, fg = aux_fg })
    end

    local delay_style = (d_turns >= 9) and "azure" or "parchment"
    local pref_lbl, pref_style = prefs_ui.get_prefs_btn_appearance(lobby)
    local pref_w = 64
    add_btn("delay_cycle", delay_lbl, cx + cw - pref_w - 6 - 130, y, 130, 24, delay_style, { tiny = true, active = (d_turns >= 4 and d_turns < 9) })
    add_btn("toggle_prefs_panel", pref_lbl, cx + cw - pref_w, y, pref_w, 24, pref_style, { tiny = true })

    y = y + 29
    G.setColor(T.parchment_line[1], T.parchment_line[2], T.parchment_line[3], 145)
    G.setLineWidth(1)
    G.line(cx, y, cx + cw, y)
    y = y + 7

    -- Row 2: 3-Column Heroic Stage
    local hero_w, stage_h = 190, 216
    local mid_w = cw - hero_w * 2 - 24
    local mid_x = cx + hero_w + 12
    local c2x = mid_x + mid_w + 12

    draw_room_hero_card(ctx, 1, cx, y, hero_w, stage_h, is_host)
    draw_room_center_column(ctx, mid_x, y, mid_w, is_host)
    draw_room_hero_card(ctx, 2, c2x, y, hero_w, stage_h, is_host)

    y = y + stage_h + 10
    local tray_h = draw_room_armory_tray(ctx, y, is_host)
    y = y + tray_h + 11

    draw_room_footer(ctx, y, is_host, link_ok)
    if lobby.last_banner then
        home_view.draw_inline_banner(ctx, py + ctx.ph - 34, 25)
    end
end

local function update_lobby_ime_rect(lobby, scale, ox, oy)
    if not (lobby.open and lobby.focused_field and lobby._focus_rect_logical) then return end
    local fr = lobby._focus_rect_logical
    local ix = math.max(0, math.floor(ox + fr.x * scale + 0.5))
    local iy = math.max(0, math.floor(oy + fr.y * scale + 0.5))
    local iw = math.max(20, math.floor(fr.w * scale + 0.5))
    local ih = math.max(18, math.floor(fr.h * scale + 0.5))
    local key = string.format("%d,%d,%d,%d", ix, iy, iw, ih)
    if lobby._ime_rect_key ~= key then
        lobby._ime_rect_key = key
        ime_win.set_text_input(true, ix, iy, iw, ih)
    end
end

function M.draw(lobby)
    if not lobby.open or not love.graphics then return end

    local G = love.graphics
    local T = ui.THEME
    local sw, sh = G.getWidth(), G.getHeight()
    local ins = (ui and type(ui.get_safe_insets) == "function")
        and ui.get_safe_insets(sw, sh)
        or { l = 0, r = 0, t = 0, b = 0, safe_x = 0, safe_y = 0, safe_w = sw, safe_h = sh }
    local scale = ui.compute_lobby_scale(sw, sh)
    local pw, ph = 780, 486
    local ox = math.floor(ins.safe_x + (ins.safe_w - pw * scale) * 0.5)
    local close_overhang_r = math.ceil(10 * scale)
    if (ins.l > 0 or ins.r > 0) and (ox + pw * scale + close_overhang_r) > (ins.safe_x + ins.safe_w) then
        ox = math.max(ins.safe_x, math.floor(ins.safe_x + ins.safe_w - pw * scale - close_overhang_r))
    end
    local oy = math.max(ins.safe_y + math.floor(28 * scale),
        math.floor(ins.safe_y + (ins.safe_h - ph * scale) * 0.5 + 12 * scale))
    local focus_ly = lobby._focus_rect_logical and lobby._focus_rect_logical.y or nil
    oy = ime_win.compute_android_lobby_oy(oy, scale, sh, lobby.focused_field, focus_ly)
    local px, py = 0, 0

    lobby._ui_scale = scale
    lobby._ui_ox = ox
    lobby._ui_oy = oy

    local font_map = ui.make_font_map(scale)
    local raw_mx, raw_my = 0, 0
    if love.mouse and love.mouse.getPosition then
        raw_mx, raw_my = love.mouse.getPosition()
    end
    local mx, my = (raw_mx - ox) / scale, (raw_my - oy) / scale

    local btns = {}
    local function add_btn(id, label, x, y, w, h, style, extra)
        local b = { id = id, label = label, x = x, y = y, w = w, h = h, style = style or "wood" }
        if extra then
            for k, v in pairs(extra) do b[k] = v end
        end
        btns[#btns + 1] = b
    end

    G.push("all")
    G.origin()
    G.setScissor()
    G.setShader()
    G.setBlendMode("alpha")

    G.setColor(T.backdrop[1], T.backdrop[2], T.backdrop[3], T.backdrop[4])
    G.rectangle("fill", 0, 0, sw, sh)

    ui.begin_transform(scale, ox, oy)
    ui.draw_ironhide_war_table(px, py, pw, ph, resolve_banner_title(lobby), font_map.banner)
    add_btn("close", "×", px + pw - 22, py - 10, 32, 30, "crimson", { large = true, radius = 8 })

    local ctx = {
        lobby = lobby, G = G, T = T,
        px = px, py = py, pw = pw, ph = ph,
        cx = px + 25, cw = pw - 50,
        mx = mx, my = my,
        font_map = font_map, add_btn = add_btn,
    }

    local global_drawers = {
        guide = modals.draw_guide,
        sakura = sakura_modal.draw,
        server_host = server_modal.draw,
        report = report_modal.draw,
    }
    local room_drawers = {
        stages = modals.draw_stages,
        hero1 = modals.draw_heroes,
        hero2 = modals.draw_heroes,
        skills1 = skills_modal.draw,
        skills2 = skills_modal.draw,
        towers = modals.draw_towers,
        powers = modals.draw_powers,
    }

    if lobby.sub_modal ~= nil then
        lobby.prefs_panel_open = false
    end
    local g_draw = global_drawers[lobby.sub_modal]
    if g_draw then
        g_draw(ctx)
    elseif lobby.view == "home" then
        home_view.draw_home(ctx)
        ui.text("赤羽的王国保卫战联机器 · 永久免费开源（仅适配 FL 8.2.0 · 严禁倒卖，如付费购买请立刻退款）",
            ctx.cx, py + ph - 33, { 146, 42, 28, 250 }, font_map.small_bold, ctx.cw, "center")
    elseif lobby.sub_modal == "voice" and lobby.voice then
        modals.draw_voice(ctx)
    elseif room_drawers[lobby.sub_modal] then
        room_drawers[lobby.sub_modal](ctx)
    else
        draw_room(ctx)
    end

    local focus_box_id = lobby.focused_field and (lobby.focused_field .. "_box") or nil
    local found_focus_rect = nil
    local allow_hover = (not proto.is_android()) and (not lobby.prefs_panel_open)
    for _, b in ipairs(btns) do
        if focus_box_id and b.id == focus_box_id then
            found_focus_rect = { x = b.x, y = b.y, w = b.w, h = b.h }
        end
        if not b.no_draw then
            local hover = allow_hover and (mx >= b.x and mx <= b.x + b.w and my >= b.y and my <= b.y + b.h)
            ui.draw_button(b, hover, font_map)
        end
    end
    if lobby.prefs_panel_open == true and lobby.sub_modal == nil then
        lobby.buttons = prefs_ui.draw_popover(ctx)
        lobby._focus_rect_logical = nil
    else
        lobby._prefs_panel_rect = nil
        lobby.buttons = btns
        if found_focus_rect then
            lobby._focus_rect_logical = found_focus_rect
            update_lobby_ime_rect(lobby, scale, ox, oy)
            local fspec = lobby.focused_field and lobby_prefs.FIELD_SPECS[lobby.focused_field]
            if (fspec and fspec.utf8 or (type(lobby.ime_text) == "string" and #lobby.ime_text > 0))
                and lobby.ime_candidates then
                ime_win.draw_candidate_bar(G, T, ui, font_map, lobby.ime_candidates,
                    found_focus_rect.x, found_focus_rect.y, 400, { input_h = found_focus_rect.h })
            end
        elseif not lobby.focused_field then
            lobby._focus_rect_logical = nil
        end
    end

    ui.end_transform()
    G.pop()
end

return M
