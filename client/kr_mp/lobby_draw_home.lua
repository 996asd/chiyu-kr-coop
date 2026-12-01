-- KR-MP Lobby Home Screen Renderer (SakuraFrp / LAN / Online Server Tabs)
-- Extracted from lobby_draw.lua; keeps every draw section small (<120 lines) and focused.
local proto = require("kr_mp.proto")
local catalog = require("kr_mp.catalog")
local updater = require("kr_mp.updater")
local lobby_prefs = require("kr_mp.lobby_prefs")
local ui = require("kr_mp.ui_assets")

local M = {}

function M.get_stage_clean_title(level_idx)
    local short = catalog.get_stage_short(level_idx)
    local num, name = short:match("^(%d+)%s+(.+)$")
    if num and name then
        return string.format("第 %s 关 · %s", num, name)
    end
    return catalog.get_stage_label(level_idx)
end

function M.mask_if_private(lobby, addr)
    if lobby.privacy_mask and lobby.sakura and type(addr) == "string" and #addr > 0 then
        return lobby.sakura.mask_addr(addr)
    end
    return tostring(addr or "")
end

local function draw_direct_reconnect_banner(ctx, y)
    local lobby, cx, cw, add_btn = ctx.lobby, ctx.cx, ctx.cw, ctx.add_btn
    if lobby.saved_session ~= nil and lobby.saved_session.mode == "direct" then
        local s = lobby.saved_session
        local rc_addr = M.mask_if_private(lobby, tostring(s.host) .. ":" .. tostring(tonumber(s.port) or 17777))
        add_btn("reconnect_direct",
            string.format("一键高速追帧重连上次对局 (2P)  @  %s", rc_addr),
            cx, y, cw, 30, "battle", { small = true })
        return y + 36, true
    end
    return y, false
end

local function draw_sakura_host_guest_cards(ctx, y, has_direct_rc, sk_disp, sk_p2p)
    local lobby, T, cx, cw, fm, add_btn = ctx.lobby, ctx.T, ctx.cx, ctx.cw, ctx.font_map, ctx.add_btn
    local sk = lobby.sakura
    local card_w = math.floor((cw - 14) / 2)
    local card_h = has_direct_rc and 144 or 154
    local main_btn_h = has_direct_rc and 31 or 32
    local main_btn_y = y + card_h - (has_direct_rc and 38 or 40)

    -- Left Contract: 1P Host
    ui.draw_parchment_card(cx, y, card_w, card_h, {
        top = { 236, 240, 232, 250 }, bot = { 228, 214, 178, 250 },
        border = T.p1_border, border_w = 2, thumbtack = true,
    })
    ui.draw_pill(cx + 14, y + 10, 142, 20, "1P 房主 · 蓝方旗帜", T.p1_top, T.p1_border, { 242, 250, 255, 255 }, fm.tiny_bold)
    if sk_disp then
        ui.draw_pill(cx + card_w - 110, y + 10, 96, 20, "已识别隧道 √", { 38, 128, 62, 240 }, { 26, 86, 40, 255 }, { 248, 255, 244, 255 }, fm.tiny_bold)
    else
        ui.draw_pill(cx + card_w - 102, y + 10, 88, 20, "180s 热续传", { 72, 54, 34, 215 }, { 148, 114, 62, 200 }, T.gold_bright, fm.tiny_bold)
    end
    ui.text("设立樱花直连战桌", cx + 14, y + 35, T.ink_text, fm.hero)
    if sk_disp then
        local s_line = "已自动抓取隧道：" .. M.mask_if_private(lobby, sk_disp)
        if #s_line > 34 then s_line = ui.utf8_trunc_head(s_line, 33, "..") end
        ui.text(s_line, cx + 14, y + 59, { 34, 108, 48, 255 }, fm.small_bold, card_w - 28, "left")
        ui.text(sk_p2p and "已启用免费 P2P 优先，2.6 秒不通自动回退樱花中继；点下方「复制地址」发给队友。"
            or "在下方控制中心一键复制地址发给队友，点下方绿按钮即可开房备战。",
            cx + 14, y + 80, T.ink_muted, fm.tiny, card_w - 28, "left")
    else
        ui.text("在下方启动樱花并开启 TCP 17777 隧道，再点下方建房；内置 180 秒闪断无感热续传与追帧重连。",
            cx + 14, y + 58, T.ink_sub, fm.tiny, card_w - 28, "left")
    end
    add_btn("host_lan", "创建樱花房间并备战", cx + 14, main_btn_y, card_w - 28, main_btn_h, "battle", { small = false })

    -- Right Contract: 2P Guest
    local rx = cx + card_w + 14
    ui.draw_parchment_card(rx, y, card_w, card_h, {
        top = { 250, 238, 226, 250 }, bot = { 234, 212, 176, 250 },
        border = T.p2_border, border_w = 2, thumbtack = true,
    })
    ui.draw_pill(rx + 14, y + 10, 148, 20, "2P 队友 · 樱花一键直连", T.p2_top, T.p2_border, { 255, 244, 244, 255 }, fm.tiny_bold)
    add_btn("toggle_privacy", lobby.privacy_mask and "防窥:开" or "防窥:关", rx + card_w - 76, y + 9, 62, 22,
        lobby.privacy_mask and "azure" or "parchment", { tiny = true })
    ui.text("粘贴樱花地址加入战桌", rx + 14, y + 35, T.ink_text, fm.hero)

    local sk_raw_in = lobby.sakura_ip_input or ""
    local sk_empty = (#sk_raw_in == 0)
    local sk_focused = (lobby.focused_field == "sakura_ip")
    local sk_shown = sk_empty and "粘贴樱花地址 (如 frp-xxx.com:12345)"
        or (sk_focused and sk_raw_in or M.mask_if_private(lobby, sk_raw_in))
    if not sk_empty and #sk_shown > 30 then sk_shown = ui.utf8_trunc_tail(sk_shown, 27, "...") end
    local ip_w = card_w - 28 - 64
    add_btn("sakura_ip_box", sk_shown .. (sk_focused and "|" or ""), rx + 14, y + 55, ip_w, 24, "input", {
        small = true, placeholder = sk_empty and (not sk_focused), focused = sk_focused,
    })
    add_btn("paste_sakura_ip", "粘贴", rx + 14 + ip_w + 6, y + 55, 58, 24, "wood", { small = true })

    if lobby_prefs.supports_sakura_carrier(sk_raw_in) then
        local cur_c = lobby_prefs.get_sakura_carrier(sk_raw_in)
        local cw4 = math.floor((card_w - 28 - 15) / 4)
        local cy4 = y + 82
        local carriers = {
            { id = "default", lbl = "默认线" },
            { id = "dx",      lbl = "电信dx" },
            { id = "yd",      lbl = "移动yd" },
        }
        for ci, cinfo in ipairs(carriers) do
            local act = (cur_c == cinfo.id)
            local lbl = sk and sk:get_probe_label(sk_raw_in, cinfo.id, cinfo.lbl) or cinfo.lbl
            add_btn("sakura_carrier", lbl, rx + 14 + (ci - 1) * (cw4 + 5), cy4, cw4, 20,
                act and "azure" or "parchment", { tiny = true, carrier = cinfo.id })
        end
        local pb_lbl = (sk and sk.probe_running) and "测速中.." or "三线测速"
        add_btn("sakura_probe", pb_lbl, rx + 14 + 3 * (cw4 + 5), cy4, (card_w - 28) - 3 * (cw4 + 5), 20,
            (sk and sk.probe_running) and "wood" or "battle", { tiny = true })
    elseif select(2, proto.split_fallback_addr(sk_raw_in)) ~= nil then
        ui.text("已识别 P2P + 樱花中继双地址：优先直连，不通自动切中继！", rx + 14, y + 84, { 34, 108, 48, 255 }, fm.tiny, card_w - 28, "left")
    elseif lobby_prefs.is_sakura_addr(sk_raw_in) then
        ui.text("已识别樱花免费子域 (.nyat.app)，支持 180 秒热续传与追帧！", rx + 14, y + 84, { 34, 108, 48, 255 }, fm.tiny, card_w - 28, "left")
    else
        ui.text("整行樱花日志点「粘贴」自动提取，识别后可一键三线测速！", rx + 14, y + 84, T.ink_muted, fm.tiny, card_w - 28, "left")
    end

    local lan_connecting = (not lobby.transport:is_online()) and lobby.transport:is_connecting()
    add_btn("join_sakura_ip", lan_connecting and "正在连接房主..." or "立即直连房主战桌", rx + 14, main_btn_y, card_w - 28, main_btn_h, "crimson", { small = false })
    return y + card_h + 10
end

local function draw_sakura_control_tray(ctx, y, has_direct_rc, sk_disp, sk_copy, sk_p2p)
    local lobby, T, cx, cw, py, ph, fm, add_btn = ctx.lobby, ctx.T, ctx.cx, ctx.cw, ctx.py, ctx.ph, ctx.font_map, ctx.add_btn
    local sk = lobby.sakura
    local tray_h = (py + ph - 36) - y
    ui.draw_armory_tray(cx, y, cw, tray_h, 9)
    local sk_alive = (sk ~= nil and (sk.managed_proc ~= nil or sk.frpc_running == true))
    ui.draw_ping_dot(cx + 18, y + 17, sk_alive and 15 or 999, sk_alive)
    ui.print_shadow("本机樱花控制中心", cx + 30, y + 10, T.gold_bright, nil, nil, nil, fm.small_bold)
    add_btn("tab_lan", "同Wi-Fi免装樱花→", cx + 158, y + 6, 122, 22, "parchment", { tiny = true })
    add_btn("sakura_rescan", "刷新", cx + cw - 208, y + 6, 54, 22, "parchment", { tiny = true })
    add_btn("open_sakura", "樱花助手 (建/启隧道)", cx + cw - 148, y + 6, 136, 22, "azure", { tiny = true })

    local st_y, st_h = y + 34, 48
    ui.draw_parchment_card(cx + 12, st_y, cw - 24, st_h, { radius = 6 })
    local inst_s = (sk and sk.installed) and "官方启动器：已安装" or "官方启动器：未安装"
    local proc_s = (sk and sk.managed_proc) and (sk.managed_proc.confirmed and "独立 frpc 运行中 √" or "独立 frpc 连接中...")
        or ((sk and sk.frpc_running) and "官方 frpc 运行中 √"
            or ((sk and sk.service_running) and "后台服务待机" or "未运行"))
    local spd_s = (sk and sk.log_speed_text) and ("  ·  " .. sk.log_speed_text) or ""
    local text_w = (sk and sk.managed_proc) and (cw - 196) or (cw - 144)
    ui.text(string.format("%s  ·  状态：%s%s", inst_s, proc_s, spd_s),
        cx + 22, st_y + 7, sk_alive and { 32, 108, 48, 255 } or T.ink_text, fm.small_bold, text_w, "left")

    local line2, line2_col
    local sk_warn = (sk and sk.get_active_warning) and sk:get_active_warning(lobby) or nil
    if sk and sk.dl_busy then
        line2 = string.format("正在从樱花官方源下载启动器 v%s（%d%%），下完将自动校验并拉起安装...",
            tostring(sk.dl_ver or ""), sk:get_download_pct())
        line2_col = { 34, 108, 48, 255 }
    elseif sk and sk.frpc_dl_busy then
        local fp = (sk.get_frpc_download_pct and sk:get_frpc_download_pct()) or 0
        line2 = string.format("正在从樱花官方源下载独立版 frpc v%s（%d%%），校验完立即自动启动隧道...",
            tostring(sk.frpc_dl_ver or ""), fp)
        line2_col = { 34, 108, 48, 255 }
    elseif sk and (sk.managed_last_error or sk.frpc_dl_error) then
        line2 = "独立版 frpc：" .. tostring(sk.managed_last_error or sk.frpc_dl_error)
        line2_col = { 166, 46, 36, 255 }
    elseif sk_warn then
        line2, line2_col = sk_warn, { 166, 46, 36, 255 }
    elseif sk_disp then
        line2 = "已自动识别地址：" .. M.mask_if_private(lobby, sk_disp) .. (sk_p2p and "  [P2P优先]" or "")
        line2_col = { 34, 108, 48, 255 }
    elseif sk and not sk.installed then
        line2 = "仅房主需要安装樱花（队友不用装）；点右「一键装樱花」或进「樱花助手」看 4 步向导。"
        line2_col = T.ink_muted
    else
        line2 = "开启 TCP 17777 隧道后自动识别；或点右上「樱花助手」游戏内建/启隧道。"
        line2_col = T.ink_muted
    end
    ui.text(line2, cx + 22, st_y + 27, line2_col, fm.tiny, text_w, "left")

    if sk and sk.managed_proc then
        add_btn("sakura_copy_detected", "复制地址", cx + cw - 166, st_y + 11, 70, 26, "battle", { tiny = true, copy_addr = sk_copy })
        add_btn("sakura_stop_frpc", "停止隧道", cx + cw - 90, st_y + 11, 68, 26, "crimson", { tiny = true })
    elseif sk_disp then
        add_btn("sakura_copy_detected", "复制地址", cx + cw - 114, st_y + 11, 92, 26, "battle", { tiny = true, copy_addr = sk_copy })
    elseif sk and sk.installed then
        add_btn("sakura_launch_app", "启动樱花", cx + cw - 114, st_y + 11, 92, 26, "wood", { tiny = true })
    elseif sk and sk.dl_busy then
        add_btn("sakura_download_official", string.format("下载 %d%%", sk:get_download_pct()), cx + cw - 114, st_y + 11, 92, 26, "wood", { tiny = true })
    else
        add_btn("sakura_download_official", "一键装樱花", cx + cw - 114, st_y + 11, 92, 26, "battle", { tiny = true })
    end

    local r2_y = st_y + st_h + 10
    local rec = lobby.recent_addrs or {}
    if #rec > 0 then
        ui.print_shadow("最近联机樱花地址（点击直接直连）：", cx + 14, r2_y, { 238, 214, 168, 235 }, nil, nil, nil, fm.tiny_bold)
        local chip_y = r2_y + 20
        local chip_h = math.min(68, math.max(40, (y + tray_h - 12) - chip_y))
        local count = math.min(#rec, 3)
        local gap = 8
        local chip_w = math.floor((cw - 24 - (count - 1) * gap) / count)
        for ri = 1, count do
            local addr = rec[ri]
            local rx_c = cx + 12 + (ri - 1) * (chip_w + gap)
            local shown = M.mask_if_private(lobby, addr)
            local disp = (#shown > 24) and ui.utf8_trunc_tail(shown, 21, "...") or shown
            local tag = lobby_prefs.is_sakura_addr(addr) and "樱花专线" or "直连地址"
            add_btn("use_recent_addr", tag .. "\n" .. disp, rx_c, chip_y, chip_w, chip_h, "wood", {
                tiny = true, addr = addr,
            })
        end
    else
        local step_h = math.min(106, math.max(70, (y + tray_h - 12) - r2_y))
        local gap = 8
        local sw3 = math.floor((cw - 24 - gap * 2) / 3)
        local steps = {
            {
                badge = "1. 房主开隧道建房", bg = T.p1_top, rim = T.p1_border,
                body = has_direct_rc
                    and "开 TCP 17777 隧道后建房，设置请关「强制TLS」。"
                    or "在樱花开 TCP 17777 隧道后点上方建房；建议关「强制TLS」和「自动HTTPS」降延迟。",
            },
            {
                badge = "2. 自动识别一键复制", bg = { 38, 128, 62, 245 }, rim = { 26, 86, 40, 255 },
                body = has_direct_rc
                    and "自动抓活跃地址；直播开防窥并选「多线」节点。"
                    or "本机自动抓取活跃隧道地址，点复制发给队友；直播/大群招人请开防窥并选「多线」节点。",
            },
            {
                badge = "3. 队友粘贴三线测速", bg = T.p2_top, rim = T.p2_border,
                body = has_direct_rc
                    and "点粘贴自动提取，三线测速选最快线，180s 热续传。"
                    or "队友复制整行日志点「粘贴」自动提取，可三线测速挑最快线，闪断享 180 秒无感热续传。",
            },
        }
        for si, st in ipairs(steps) do
            local sx = cx + 12 + (si - 1) * (sw3 + gap)
            ui.draw_parchment_card(sx, r2_y, sw3, step_h, {
                top = { 246, 236, 208, 246 }, bot = { 232, 214, 174, 246 },
                border = { 132, 94, 48, 220 }, border_w = 1.4, radius = 7,
            })
            ui.draw_pill(sx + 10, r2_y + 8, sw3 - 20, 20, st.badge, st.bg, st.rim, { 255, 252, 240, 255 }, fm.tiny_bold)
            ui.text(st.body, sx + 10, r2_y + 34, T.ink_sub, fm.tiny, sw3 - 20, "left")
        end
    end
end

local function draw_home_sakura(ctx, y)
    local sk = ctx.lobby.sakura
    local has_direct_rc
    y, has_direct_rc = draw_direct_reconnect_banner(ctx, y)
    local sk_disp, sk_copy, sk_p2p = nil, nil, false
    if sk then sk_disp, sk_copy, sk_p2p = sk:get_host_share_addr(proto.DEFAULT_TCP_PORT) end
    y = draw_sakura_host_guest_cards(ctx, y, has_direct_rc, sk_disp, sk_p2p)
    draw_sakura_control_tray(ctx, y, has_direct_rc, sk_disp, sk_copy, sk_p2p)
end

local function draw_home_lan(ctx, y)
    local lobby, T, cx, cw, py, ph, fm, add_btn = ctx.lobby, ctx.T, ctx.cx, ctx.cw, ctx.py, ctx.ph, ctx.font_map, ctx.add_btn
    local has_direct_rc
    y, has_direct_rc = draw_direct_reconnect_banner(ctx, y)

    local card_w = math.floor((cw - 14) / 2)
    local card_h = has_direct_rc and 144 or 154
    local main_btn_h = has_direct_rc and 31 or 32
    local main_btn_y = y + card_h - (has_direct_rc and 38 or 40)

    ui.draw_parchment_card(cx, y, card_w, card_h, {
        top = { 236, 240, 232, 250 }, bot = { 228, 214, 178, 250 },
        border = T.p1_border, border_w = 2, thumbtack = true,
    })
    ui.draw_pill(cx + 14, y + 10, 150, 20, "1P 房主 · 蓝方旗帜 (局域网)", T.p1_top, T.p1_border, { 242, 250, 255, 255 }, fm.tiny_bold)
    add_btn("join_local", "本机双开 (127.0.0.1)", cx + card_w - 134, y + 9, 120, 22, "parchment", { tiny = true })
    ui.text("设立同 Wi-Fi / 局域网战桌", cx + 14, y + 35, T.ink_text, fm.hero)
    ui.text("监听 TCP 17777 并自动向同 Wi-Fi / 宿舍网广播房间，队友在下方布告栏点击「揭榜加入」即可开玩。",
        cx + 14, y + 58, T.ink_sub, fm.tiny, card_w - 28, "left")
    add_btn("host_lan", "创建局域网房间并备战", cx + 14, main_btn_y, card_w - 28, main_btn_h, "battle", { small = false })

    local rx = cx + card_w + 14
    ui.draw_parchment_card(rx, y, card_w, card_h, {
        top = { 250, 238, 226, 250 }, bot = { 234, 212, 176, 250 },
        border = T.p2_border, border_w = 2, thumbtack = true,
    })
    ui.draw_pill(rx + 14, y + 10, 146, 20, "2P 队友 · 局域网 IP 直连", T.p2_top, T.p2_border, { 255, 244, 244, 255 }, fm.tiny_bold)
    ui.text("手动输入局域网 IP 直连", rx + 14, y + 35, T.ink_text, fm.hero)

    local lan_in = lobby.lan_ip_input or "127.0.0.1"
    local lan_focused = (lobby.focused_field == "lan_ip")
    local ip_disp = (#lan_in > 30) and ui.utf8_trunc_tail(lan_in, 27, "...") or lan_in
    local ip_w = card_w - 28 - 64
    add_btn("lan_ip_box", ip_disp .. (lan_focused and "|" or ""), rx + 14, y + 55, ip_w, 24, "input", {
        small = true, focused = lan_focused,
    })
    add_btn("paste_lan_ip", "粘贴", rx + 14 + ip_w + 6, y + 55, 58, 24, "wood", { small = true })
    ui.text("适合同宿舍手输内网 IP，或用 Radmin VPN / 蒲公英 / ZeroTier 异地免实名直连。",
        rx + 14, y + 84, T.ink_muted, fm.tiny, card_w - 28, "left")

    local lan_connecting = (not lobby.transport:is_online()) and lobby.transport:is_connecting()
    add_btn("join_lan_ip", lan_connecting and "正在连接主机..." or "连接该局域网主机", rx + 14, main_btn_y, card_w - 28, main_btn_h, "crimson", { small = false })

    y = y + card_h + 10
    local tray_h = (py + ph - 36) - y
    ui.draw_armory_tray(cx, y, cw, tray_h, 9)
    local rooms = lobby.transport:get_lan_rooms()
    ui.draw_ping_dot(cx + 18, y + 18, 12, #rooms > 0)
    ui.print_shadow(string.format("酒馆布告栏 · 自动扫描附近局域网战桌 (UDP 17778 · %d 个房间)", #rooms),
        cx + 30, y + 11, T.gold_bright, nil, nil, nil, fm.small_bold)

    local list_top = y + 34
    if #rooms == 0 then
        local empty_y = list_top + math.max(8, math.floor((y + tray_h - list_top - 24) * 0.42))
        ui.text("暂未扫描到同 Wi-Fi 房间 · 请等待房主点「创建局域网房间」并允许 Windows 防火墙；异地开黑请切回顶部「樱花联机」。",
            cx + 22, empty_y, { 232, 206, 158, 220 }, fm.small, cw - 44, "center")
    else
        local max_lan = math.max(1, math.floor((y + tray_h - list_top - 6) / 46))
        for idx = 1, math.min(#rooms, max_lan) do
            local r = rooms[idx]
            local ry = list_top + (idx - 1) * 46
            ui.draw_parchment_card(cx + 12, ry, cw - 24, 41, { radius = 6 })
            ui.draw_stage_thumb(r.level_idx, cx + 18, ry + 4, 56, 33, { radius = 4, pad = 1, border = { 108, 72, 32, 235 } })
            ui.text(string.format("%s  ·  %s", tostring(r.name), M.get_stage_clean_title(r.level_idx)), cx + 84, ry + 5, T.ink_text, fm.main_bold)
            ui.text(string.format("%s:%d  ·  %d/2 勇士等待中", tostring(r.ip), tonumber(r.port) or 17777, tonumber(r.players) or 1), cx + 84, ry + 23, T.ink_sub, fm.tiny)
            add_btn("join_lan_room", "揭榜加入", cx + cw - 110, ry + 6, 86, 28, "battle", { small = true, room = r })
        end
    end
end

local function draw_home_online(ctx, y)
    local lobby, T, cx, cw, py, ph, fm, add_btn = ctx.lobby, ctx.T, ctx.cx, ctx.cw, ctx.py, ctx.ph, ctx.font_map, ctx.add_btn
    local is_handshaking = (lobby.server_handshaking == true and not lobby.server_connected)
    local is_connecting = (lobby.transport:is_online() and lobby.transport:is_connecting()) or is_handshaking

    if lobby.saved_session and lobby.saved_session.mode ~= "direct" then
        local s = lobby.saved_session
        add_btn("reconnect_last",
            string.format("一键高速追帧重连：房间 #%s (%dP)  @  %s", tostring(s.code), tonumber(s.pid) or 2, tostring(s.server)),
            cx, y, cw, 32, "battle", { small = true })
        y = y + 40
    end

    ui.draw_parchment_card(cx, y, cw, 44, { radius = 7 })
    ui.text("服务器：", cx + 12, y + 14, T.ink_text, fm.small_bold)
    local sx = cx + 64
    local sw_in = cw - 64 - 224
    local srv_disp = lobby.server_input
    if #srv_disp > 40 then srv_disp = ui.utf8_trunc_tail(srv_disp, 37, "...") end
    add_btn("server_box", srv_disp .. (lobby.focused_field == "server" and "|" or ""), sx, y + 7, sw_in, 28, "input", {
        small = true, focused = (lobby.focused_field == "server"),
    })
    add_btn("paste_server", "粘贴", sx + sw_in + 6, y + 7, 48, 28, "wood", { small = true })
    local conn_lbl = lobby.server_connected and ("已连 " .. lobby.transport:get_rtt_ms() .. "ms")
        or (is_handshaking and "握手中..." or (is_connecting and "连接中..." or "连接"))
    add_btn("connect_server", conn_lbl, sx + sw_in + 60, y + 7, 86, 28,
        lobby.server_connected and "battle" or (is_connecting and "wood" or "azure"), { small = true })
    add_btn("refresh_online", "刷新", sx + sw_in + 152, y + 7, 58, 28, "parchment", { small = true })
    y = y + 52

    local lw = math.floor(cw * 0.54)
    local rw = cw - lw - 12
    local rx = cx + lw + 12

    ui.draw_parchment_card(cx, y, lw, 92, { border = T.p1_border, border_w = 1.8, thumbtack = true })
    ui.text("1P 房主 · 创建公网合作房", cx + 12, y + 8, T.p1_border, fm.small_bold)
    local pw_empty = (#lobby.pw_input == 0)
    local pw_disp = (pw_empty and "房间密码(选填)" or lobby.pw_input) .. (lobby.focused_field == "pw" and "|" or "")
    local pw_w = lw - 122
    add_btn("pw_box", pw_disp, cx + 12, y + 28, pw_w, 25, "input", {
        small = true, placeholder = pw_empty and (lobby.focused_field ~= "pw"), focused = (lobby.focused_field == "pw"),
    })
    add_btn("toggle_public", lobby.room_public and "公开大厅" or "仅房间码", cx + 18 + pw_w, y + 28, 92, 25, "parchment", { tiny = true })
    add_btn("create_online", "创建公网房间", cx + 12, y + 58, lw - 24, 26, "azure", { small = true })

    ui.draw_parchment_card(rx, y, rw, 92, { border = T.p2_border, border_w = 1.8, thumbtack = true })
    ui.text("2P 队友 · 凭房间码加入", rx + 12, y + 8, T.p2_border, fm.small_bold)
    local code_empty = (#lobby.code_input == 0)
    local code_disp = (code_empty and "输入4位房间码(如 A1B2)" or lobby.code_input) .. (lobby.focused_field == "code" and "|" or "")
    add_btn("code_box", code_disp, rx + 12, y + 28, rw - 24, 25, "input", {
        small = true, placeholder = code_empty and (lobby.focused_field ~= "code"), focused = (lobby.focused_field == "code"),
    })
    add_btn("join_code", "凭房间码进房", rx + 12, y + 58, rw - 24, 26, "crimson", { small = true })
    y = y + 100

    local tray_h = (py + ph - 36) - y
    ui.draw_armory_tray(cx, y, cw, tray_h, 9)
    ui.draw_ping_dot(cx + 18, y + 17, lobby.transport:get_rtt_ms(), lobby.server_connected)
    ui.print_shadow(string.format("公开在线房间大厅 (%d 个房间)", #lobby.online_rooms), cx + 30, y + 10, T.gold_bright, nil, nil, nil, fm.small_bold)
    local sh = lobby.server_host
    local srv_btn_lbl = (sh and sh.running) and "本机服运行中 √ (管理)" or "一键自建公网服"
    local srv_btn_w = (sh and sh.running) and 142 or 116
    add_btn("open_server_host", srv_btn_lbl, cx + cw - srv_btn_w - 10, y + 6, srv_btn_w, 22, "battle", { tiny = true })

    if is_connecting then
        ui.text("正在连接并校验公网中继服协议（不卡界面），也可直接修改上方地址后点「连接」。",
            cx + 22, y + math.floor(tray_h * 0.44), { 246, 224, 174, 225 }, fm.small, cw - 44, "center")
    elseif not lobby.server_connected then
        ui.text("尚未连接公网中继服 · 樱花 17777 直连请切回「樱花联机」页；想零成本自建水友大厅请点右上绿色「一键自建公网服」！",
            cx + 22, y + math.floor(tray_h * 0.44), { 232, 206, 158, 220 }, fm.small, cw - 44, "center")
    elseif #lobby.online_rooms == 0 then
        ui.text("已连接服务器！当前暂无公开房间，可点左上「创建公网房间」或「刷新」。",
            cx + 22, y + math.floor(tray_h * 0.46), { 232, 206, 158, 220 }, fm.small, cw - 44, "center")
    else
        local max_show = math.max(1, math.floor((tray_h - 34) / 38))
        for idx = 1, math.min(#lobby.online_rooms, max_show) do
            local r = lobby.online_rooms[idx]
            local ry = y + 32 + (idx - 1) * 38
            ui.draw_parchment_card(cx + 12, ry, cw - 24, 33, { radius = 5 })
            ui.draw_pill(cx + 18, ry + 6, 56, 20, "#" .. tostring(r.code), T.wood_mid, T.ink_dark, T.gold_bright, fm.tiny_bold)
            local pw_tag = r.has_password and " [需密码]" or ""
            ui.text(string.format("%s  ·  %s  (%d/2)%s",
                tostring(r.name), M.get_stage_clean_title(r.level_idx), tonumber(r.players) or 1, pw_tag),
                cx + 82, ry + 9, T.ink_text, fm.small_bold)
            add_btn("join_online_room", "加入", cx + cw - 92, ry + 4, 70, 24, "battle", { small = true, room = r })
        end
    end
end

function M.draw_home(ctx)
    local lobby, G, T, cx, cw, py, fm, add_btn = ctx.lobby, ctx.G, ctx.T, ctx.cx, ctx.cw, ctx.py, ctx.font_map, ctx.add_btn
    local y = py + 42
    local tab = lobby.net_tab or "sakura"
    local is_sakura, is_lan, is_online = (tab == "sakura"), (tab == "lan"), (tab == "online")
    add_btn("tab_sakura", "樱花联机", cx, y, 96, 28, is_sakura and "wood" or "parchment", { small = true, active = is_sakura })
    add_btn("tab_lan", "局域网", cx + 102, y, 76, 28, is_lan and "wood" or "parchment", { small = true, active = is_lan })
    add_btn("tab_online", "公网服务器", cx + 184, y, 100, 28, is_online and "wood" or "parchment", { small = true, active = is_online })

    local upd_lbl, upd_w, upd_style
    if updater.ota_applied then
        upd_lbl, upd_w, upd_style = "重启生效 √", 92, "battle"
    elseif updater.ota_updating then
        upd_lbl, upd_w, upd_style = updater.ota_progress_text or "热更新中...", 98, "azure"
    elseif updater.ota_ready then
        local nchg = updater.ota_changed_files and #updater.ota_changed_files or 0
        upd_lbl = (updater.latest_version and updater.is_newer(updater.latest_version, proto.MOD_VERSION))
            and ("热更新 v" .. tostring(updater.latest_version))
            or string.format("一键热更(%d)", nchg)
        upd_w, upd_style = 108, "battle"
    elseif updater.has_update then
        upd_lbl, upd_w, upd_style = "下载新版 v" .. tostring(updater.latest_version), 112, "battle"
    elseif updater.checking then
        upd_lbl, upd_w, upd_style = "检查中...", 76, "parchment"
    else
        upd_lbl, upd_w, upd_style = "检查更新", 76, "parchment"
    end
    local upd_x = cx + cw - upd_w
    add_btn("check_update", upd_lbl, upd_x, y + 1, upd_w, 26, upd_style, { tiny = true })
    local guide_w = 74
    local guide_x = upd_x - 6 - guide_w
    add_btn("open_guide", "新手教程", guide_x, y + 1, guide_w, 26,
        (not lobby.seen_guide) and "azure" or "parchment", { tiny = true, tab = 1 })
    local diag = lobby.boot and lobby.boot.diagnostics
    local has_issue = (diag ~= nil and (diag.has_unread_issue == true or diag.prev_issue_fname ~= nil))
    local rep_w = has_issue and 78 or 72
    local rep_x = guide_x - 6 - rep_w
    add_btn("export_report", has_issue and "报错反馈!" or "报错反馈", rep_x, y + 1, rep_w, 26,
        has_issue and "crimson" or "parchment", { tiny = true })
    local chat_on = (lobby.chat_enabled ~= false)
    if lobby.chat and lobby.chat.is_enabled then chat_on = lobby.chat:is_enabled() end
    local chat_sw_w = 62
    local chat_sw_x = rep_x - 6 - chat_sw_w
    add_btn("toggle_chat_enabled", chat_on and "队聊:开" or "队聊:关", chat_sw_x, y + 1, chat_sw_w, 26,
        chat_on and "parchment" or "crimson", {
            tiny = true,
            fg = (not chat_on) and { 255, 240, 234, 255 } or { 38, 102, 48, 255 },
        })
    local ver_x = cx + 288
    local ver_w = chat_sw_x - ver_x - 8
    if ver_w >= 64 then
        local ver_txt = (ver_w >= 146)
            and string.format("FL %s · v%s · F10", tostring(KR_FL_VERSION), proto.MOD_VERSION)
            or string.format("v%s · F10", tostring(proto.MOD_VERSION))
        ui.text(ver_txt, ver_x, y + 7, T.ink_muted, fm.tiny, ver_w, "right")
    end

    y = y + 36
    G.setColor(T.parchment_line[1], T.parchment_line[2], T.parchment_line[3], 130)
    G.setLineWidth(1)
    G.line(cx, y, cx + cw, y)
    y = y + 10

    if is_sakura then
        draw_home_sakura(ctx, y)
    elseif is_lan then
        draw_home_lan(ctx, y)
    else
        draw_home_online(ctx, y)
    end
end

return M
