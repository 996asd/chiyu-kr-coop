-- KR-MP Lobby Input & Table-Driven Button Action Dispatcher
local proto = require("kr_mp.proto")
local fonts = require("kr_mp.fonts")
local catalog = require("kr_mp.catalog")
local loadout = require("kr_mp.coop_loadout")
local hero_skills = require("kr_mp.hero_skills")
local lobby_room = require("kr_mp.lobby_room")
local transport = require("kr_mp.transport")
local updater = require("kr_mp.updater")
local lobby_prefs = require("kr_mp.lobby_prefs")
local prefs_ui = require("kr_mp.lobby_prefs_ui")
local ui = require("kr_mp.ui_assets")
local sakura_modal = require("kr_mp.lobby_draw_sakura")
local server_modal = require("kr_mp.lobby_draw_server")
local report_modal = require("kr_mp.lobby_draw_report")
local skills_modal = require("kr_mp.lobby_draw_skills")
local ime_win = require("kr_mp.ime_win")

local M = {}

local function register_handlers(dst, src)
    if type(src) ~= "table" then return end
    for k, fn in pairs(src) do dst[k] = fn end
end

local INPUT_BOX_IDS = {
    sakura_ip_box = true, lan_ip_box = true, ip_box = true,
    server_box = true, code_box = true, pw_box = true,
    sakura_token_box = true, report_note_box = true, report_server_box = true,
}

local function utf8_pop_char(s)
    if type(s) ~= "string" or #s == 0 then return "" end
    local i = #s
    while i > 1 do
        local b = s:byte(i)
        if b < 128 or b >= 192 then break end
        i = i - 1
    end
    return s:sub(1, i - 1)
end

local TAB_SFX_IDS = {
    tab_sakura = true, tab_lan = true, tab_online = true,
    stage_pack = true, hero_pack = true, tower_pack = true,
    open_stages = true, open_hero1 = true, open_hero2 = true, open_skills1 = true, open_skills2 = true,
    open_towers = true, open_powers = true,
    powers_reinf_target = true,
    open_guide = true, guide_tab = true, open_sakura = true, open_server_host = true,
    sakura_toggle_wizard = true, sakura_nodes_prev = true, sakura_nodes_next = true,
}

local function toggle_tower_in_deck(deck, tid)
    for i = 1, #deck do
        if deck[i] == tid then
            if #deck <= 1 then
                return false, "至少保留 1 座防御塔！"
            end
            table.remove(deck, i)
            return true
        end
    end
    if #deck >= 12 then
        return false, "最多携带 12 座防御塔！请先点掉 1 座已选塔。"
    end
    deck[#deck + 1] = tid
    table.sort(deck)
    return true
end

local BTN_HANDLERS = {}

function BTN_HANDLERS.close(lobby)
    if lobby.chat and lobby.chat:is_typing() then lobby.chat:close_input(true) end
    lobby.open = false
    lobby.sub_modal = nil
    lobby.prefs_panel_open = false
    lobby._active_slider = nil
    if lobby.set_focus then lobby:set_focus(nil) end
    if lobby.overlay then lobby.overlay:clear_toast() end
end

-- Merge co-located modal handlers (SakuraFrp / 1-Click Server Host / Bug Report / Hero Skills / Prefs Popover)
register_handlers(BTN_HANDLERS, sakura_modal.BTN_HANDLERS)
register_handlers(BTN_HANDLERS, server_modal.BTN_HANDLERS)
register_handlers(BTN_HANDLERS, report_modal.BTN_HANDLERS)
register_handlers(BTN_HANDLERS, skills_modal.BTN_HANDLERS)
register_handlers(BTN_HANDLERS, prefs_ui.BTN_HANDLERS)

function BTN_HANDLERS.check_update() updater:request_update_action() end
function BTN_HANDLERS.modal_back(lobby)
    lobby.sub_modal = nil
    lobby._active_slider = nil
    if lobby.overlay then lobby.overlay:clear_toast() end
end
function BTN_HANDLERS.open_guide(lobby, btn)
    if lobby.overlay then lobby.overlay:clear_toast() end
    if not lobby.seen_guide then lobby.seen_guide = true; lobby:save_prefs() end
    lobby.guide_tab = tonumber(btn.tab) or ((lobby.view == "room") and 2 or 1)
    lobby.sub_modal = "guide"
end
function BTN_HANDLERS.guide_tab(lobby, btn)
    if btn.tab then lobby.guide_tab = math.max(1, math.min(4, tonumber(btn.tab) or 1)) end
end
function BTN_HANDLERS.guide_prev(lobby) lobby.guide_tab = math.max(1, (lobby.guide_tab or 1) - 1) end
function BTN_HANDLERS.guide_next(lobby) lobby.guide_tab = math.min(4, (lobby.guide_tab or 1) + 1) end
function BTN_HANDLERS.tab_sakura(lobby) if lobby.overlay then lobby.overlay:clear_toast() end; lobby:switch_tab("sakura") end
function BTN_HANDLERS.tab_lan(lobby) if lobby.overlay then lobby.overlay:clear_toast() end; lobby:switch_tab("lan") end
function BTN_HANDLERS.tab_online(lobby) if lobby.overlay then lobby.overlay:clear_toast() end; lobby:switch_tab("online") end

-- SakuraFrp & LAN Home
function BTN_HANDLERS.host_lan(lobby) lobby:host_lan_room() end
function BTN_HANDLERS.join_local(lobby) lobby:join_lan_room("127.0.0.1", proto.DEFAULT_TCP_PORT) end
function BTN_HANDLERS.sakura_ip_box(lobby) lobby:set_focus("sakura_ip") end
function BTN_HANDLERS.paste_sakura_ip(lobby) lobby:paste_into_field("sakura_ip") end
function BTN_HANDLERS.join_sakura_ip(lobby)
    local clean = proto.sanitize_addr(lobby.sakura_ip_input or ""):sub(1, 96)
    lobby.sakura_ip_input = clean
    lobby.ip_input = clean
    if #clean == 0 then
        lobby.overlay:show_toast("请先粘贴房主的樱花映射地址（如 frp-xxx.com:12345）！", 3.0)
        return
    end
    lobby_prefs.record_recent_addr(lobby, clean)
    lobby:save_prefs()
    lobby:join_lan_room(clean)
end
function BTN_HANDLERS.lan_ip_box(lobby) lobby:set_focus("lan_ip") end
function BTN_HANDLERS.paste_lan_ip(lobby) lobby:paste_into_field("lan_ip") end
function BTN_HANDLERS.join_lan_ip(lobby)
    local clean = proto.sanitize_addr(lobby.lan_ip_input or ""):sub(1, 80)
    if #clean == 0 then clean = "127.0.0.1" end
    lobby.lan_ip_input = clean
    lobby:save_prefs()
    lobby:join_lan_room(clean)
end
function BTN_HANDLERS.ip_box(lobby) lobby:set_focus("sakura_ip") end
function BTN_HANDLERS.paste_ip(lobby) lobby:paste_into_field("sakura_ip") end
function BTN_HANDLERS.join_ip(lobby) BTN_HANDLERS.join_sakura_ip(lobby) end
function BTN_HANDLERS.toggle_privacy(lobby)
    lobby.privacy_mask = not lobby.privacy_mask
    lobby:save_prefs()
    lobby.overlay:show_toast(
        lobby.privacy_mask and "已开启主播防窥打码：界面自动隐藏樱花地址与端口，点复制依然复制完整地址！"
            or "已关闭防窥打码：恢复明文显示连接地址。",
        2.8
    )
end
function BTN_HANDLERS.use_recent_addr(lobby, btn)
    if type(btn.addr) == "string" and #btn.addr > 0 then
        lobby.sakura_ip_input = btn.addr
        lobby.ip_input = btn.addr
        lobby_prefs.record_recent_addr(lobby, btn.addr)
        lobby:save_prefs()
        lobby:join_lan_room(btn.addr)
    end
end
function BTN_HANDLERS.reconnect_direct(lobby) lobby:reconnect_direct_session(lobby.saved_session) end
function BTN_HANDLERS.join_lan_room(lobby, btn)
    if btn.room then lobby:join_lan_room(btn.room.ip, btn.room.port) end
end
function BTN_HANDLERS.copy_net_info(lobby)
    if lobby.transport:is_online() then
        local code = tostring(lobby.online_room_code or "")
        if #code > 0 then
            local srv = (lobby.transport.get_server_addr and lobby.transport:get_server_addr()) or lobby.server_input or ""
            local invite = lobby_prefs.format_online_invite(code, srv)
            lobby._last_copied_invite = invite
            local shown = (lobby.privacy_mask and lobby.sakura and invite:find("@", 1, true))
                and ("KRMP#" .. code .. "@" .. lobby.sakura.mask_addr(srv))
                or invite
            lobby:copy_to_clipboard(invite, "已复制邀请口令：" .. shown .. "（好友复制后进大厅可一键加入！）")
        end
    elseif lobby.role == "host" then
        local port = lobby.transport:get_port()
        local sk_disp, sk_copy, sk_p2p = nil, nil, false
        if lobby.sakura and not lobby.transport:is_port_drifted() then
            sk_disp, sk_copy, sk_p2p = lobby.sakura:get_host_share_addr(port)
        end
        if sk_disp and sk_copy then
            lobby._last_copied_invite = sk_copy
            local msg
            if lobby.privacy_mask then
                msg = sk_p2p and "已复制免费 P2P + 樱花中继双地址（防窥隐藏），发给队友粘贴即可！"
                    or "已复制本机樱花公网联机地址（防窥隐藏），发给队友粘贴即可！"
            else
                msg = (sk_p2p and "已复制 P2P+樱花双地址：" or "已复制本机樱花公网地址：") .. sk_copy
            end
            lobby:copy_to_clipboard(sk_copy, msg)
        elseif lobby.net_tab == "sakura" then
            lobby.overlay:show_toast(string.format(
                "尚未检测到活跃樱花隧道！127.0.0.1 仅限本机，发给异地队友必连不上！请先点「樱花助手」开启 TCP %d 隧道。",
                port), 4.8)
        else
            local lan_ip = (lobby.server_host and lobby.server_host.lan_ip)
                or (lobby.server_host and lobby.server_host.detect_lan_ip and lobby.server_host:detect_lan_ip())
                or nil
            if lan_ip and #lan_ip > 0 then
                local addr = lan_ip .. ":" .. tostring(port)
                lobby._last_copied_invite = addr
                local shown = (lobby.privacy_mask and lobby.sakura) and lobby.sakura.mask_addr(addr) or addr
                lobby:copy_to_clipboard(addr, "已复制局域网直连地址：" .. shown .. "（同 Wi-Fi / 宿舍网队友可粘贴直连）")
            else
                lobby:copy_to_clipboard("127.0.0.1:" .. tostring(port),
                    string.format("已复制本机端口 127.0.0.1:%d（仅限本机双开；局域网请查看本机内网 IP）", port))
            end
        end
    else
        local addr = tostring(lobby.last_direct_host or lobby.ip_input or "127.0.0.1")
        if lobby.last_direct_port and not addr:find(":", 1, true) then
            addr = addr .. ":" .. tostring(lobby.last_direct_port)
        end
        lobby._last_copied_invite = addr
        local shown = (lobby.privacy_mask and lobby.sakura) and lobby.sakura.mask_addr(addr) or addr
        lobby:copy_to_clipboard(addr, "已复制房主地址：" .. shown)
    end
end

-- Inline Actionable Banner & Clipboard Invite Quick-Join Handlers
function BTN_HANDLERS.banner_dismiss(lobby)
    if lobby.clear_banner then lobby:clear_banner() else lobby.last_banner = nil end
end
function BTN_HANDLERS.banner_clip_dismiss(lobby)
    if lobby.dismiss_clipboard_invite then lobby:dismiss_clipboard_invite() else lobby.clipboard_invite = nil end
end
function BTN_HANDLERS.banner_clip_join(lobby)
    local inv = lobby.clipboard_invite
    if not inv then return end
    if lobby.dismiss_clipboard_invite then lobby:dismiss_clipboard_invite() else lobby.clipboard_invite = nil end
    if inv.kind == "sakura_addr" and inv.addr then
        if lobby.net_tab ~= "sakura" then lobby:switch_tab("sakura") end
        lobby.sakura_ip_input = inv.addr
        lobby.ip_input = inv.addr
        lobby_prefs.record_recent_addr(lobby, inv.addr)
        lobby:save_prefs()
        lobby:join_lan_room(inv.addr)
    elseif inv.kind == "online_invite" and inv.code and inv.server then
        local srv_changed = (lobby.server_input ~= inv.server)
        lobby.server_input = inv.server
        lobby.code_input = inv.code
        lobby:save_prefs()
        if lobby.net_tab ~= "online" then lobby:switch_tab("online") end
        if srv_changed and lobby.transport and lobby.transport:is_online() then
            lobby.transport:close()
            lobby.server_connected = false
            lobby.server_handshaking = false
        end
        lobby:join_online_room(inv.code, lobby.pw_input or "")
    end
end
local BANNER_ACTIONS = {
    switch_sakura_join = function(lobby, btn)
        local target = tostring((btn and btn.arg) or lobby.server_input or "")
        if lobby.clear_banner then lobby:clear_banner() end
        if lobby.net_tab ~= "sakura" then lobby:switch_tab("sakura") end
        if #target > 0 then
            lobby.sakura_ip_input, lobby.ip_input = target, target
            lobby_prefs.record_recent_addr(lobby, target)
            lobby:save_prefs()
            lobby:join_lan_room(target)
        end
    end,
    open_sakura   = function(lobby) if BTN_HANDLERS.open_sakura then BTN_HANDLERS.open_sakura(lobby) end end,
    check_update  = function(lobby) BTN_HANDLERS.check_update(lobby) end,
    sakura_probe  = function(lobby) if BTN_HANDLERS.sakura_probe then BTN_HANDLERS.sakura_probe(lobby) end end,
    retry_sakura  = function(lobby) BTN_HANDLERS.join_sakura_ip(lobby) end,
    retry_lan     = function(lobby) BTN_HANDLERS.join_lan_ip(lobby) end,
    retry_online  = function(lobby) BTN_HANDLERS.connect_server(lobby) end,
    host_selftest = function(lobby) if BTN_HANDLERS.sakura_host_selftest then BTN_HANDLERS.sakura_host_selftest(lobby) end end,
    copy_net_info = function(lobby) BTN_HANDLERS.copy_net_info(lobby) end,
    tab_sakura    = function(lobby) BTN_HANDLERS.tab_sakura(lobby) end,
}
function BTN_HANDLERS.banner_action(lobby, btn)
    local fn = btn and btn.act and BANNER_ACTIONS[btn.act]
    if fn then fn(lobby, btn) end
end
function BTN_HANDLERS.host_wait_cta(lobby, btn)
    if btn and btn.cta_act == "open_sakura" and BTN_HANDLERS.open_sakura then
        BTN_HANDLERS.open_sakura(lobby)
    else
        BTN_HANDLERS.copy_net_info(lobby)
    end
end

-- Online Home (1-click server host modal handlers live in lobby_draw_server.lua)
function BTN_HANDLERS.server_box(lobby) lobby:set_focus("server") end
function BTN_HANDLERS.paste_server(lobby) lobby:paste_into_field("server") end
function BTN_HANDLERS.connect_server(lobby)
    lobby.server_input = proto.sanitize_addr(lobby.server_input):sub(1, 80)
    lobby:save_prefs()
    lobby:connect_online_server(lobby.server_input, false)
end
function BTN_HANDLERS.refresh_online(lobby) lobby:refresh_online_rooms() end
function BTN_HANDLERS.code_box(lobby) lobby:set_focus("code") end
function BTN_HANDLERS.pw_box(lobby) lobby:set_focus("pw") end
function BTN_HANDLERS.toggle_public(lobby) lobby.room_public = not lobby.room_public end
function BTN_HANDLERS.create_online(lobby) lobby:create_online_room(lobby.pw_input, lobby.room_public) end
function BTN_HANDLERS.join_code(lobby) lobby:join_online_room(lobby.code_input, lobby.pw_input) end
function BTN_HANDLERS.join_online_room(lobby, btn)
    if btn.room then lobby:join_online_room(btn.room.code, lobby.pw_input) end
end
function BTN_HANDLERS.reconnect_last(lobby) lobby:reconnect_online_session(lobby.saved_session) end

-- Room View
function BTN_HANDLERS.leave_room(lobby) lobby:leave_room() end
function BTN_HANDLERS.start_match(lobby) lobby:host_start_match() end

function BTN_HANDLERS.open_stages(lobby)
    if lobby.role ~= "host" and lobby.role ~= "client" then return end
    if lobby.overlay then lobby.overlay:clear_toast() end
    lobby.sub_modal = "stages"
end
function BTN_HANDLERS.open_hero1(lobby)
    if lobby.role ~= "host" then return end
    if lobby.overlay then lobby.overlay:clear_toast() end
    lobby.sub_modal = "hero1"
end
function BTN_HANDLERS.open_hero2(lobby)
    if lobby.overlay then lobby.overlay:clear_toast() end
    lobby.sub_modal = "hero2"
end
function BTN_HANDLERS.open_towers(lobby)
    if lobby.role ~= "host" and lobby.role ~= "client" then return end
    if lobby.overlay then lobby.overlay:clear_toast() end
    lobby.ensure_room_defaults(lobby.room)
    lobby.sub_modal = "towers"
end
local send_guest_update = lobby_room.send_guest_update
local send_guest_room_patch = lobby_room.send_guest_room_patch

function BTN_HANDLERS.open_powers(lobby)
    if lobby.overlay then lobby.overlay:clear_toast() end
    lobby.ensure_room_defaults(lobby.room)
    lobby.reinf_edit_pid = (lobby.role == "host") and 1 or 2
    lobby.sub_modal = "powers"
end

function BTN_HANDLERS.pick_cataclysm(lobby, btn)
    if lobby.role ~= "host" then
        lobby.overlay:show_toast("1号槽天灾仅由 1P 房主选择与控制！", 2.2)
        return
    end
    if not btn.cat_id then return end
    lobby.ensure_room_defaults(lobby.room)
    lobby.room.cataclysm = loadout.normalize_cataclysm(btn.cat_id)
    lobby:save_prefs()
    lobby:broadcast_room_state()
    local info = loadout.get_cataclysm_info(lobby.room.cataclysm)
    lobby.overlay:show_toast("1号槽天灾已设为：" .. (info and info.name or lobby.room.cataclysm), 2.0)
end

function BTN_HANDLERS.powers_reinf_target(lobby, btn)
    if lobby.role == "host" then lobby.reinf_edit_pid = (tonumber(btn.pid) == 2) and 2 or 1 end
end

function BTN_HANDLERS.pick_reinf(lobby, btn)
    if not btn.reinf_id then return end
    lobby.ensure_room_defaults(lobby.room)
    local norm = loadout.normalize_reinf(btn.reinf_id)
    local info = loadout.get_reinf_info(norm)
    if lobby.role == "host" then
        local pid = (tonumber(btn.pid) == 2) and 2 or 1
        lobby.room.reinforcements[pid] = norm
        lobby:save_prefs()
        lobby:broadcast_room_state()
        lobby.overlay:show_toast(string.format("%dP 援军已设为：%s", pid, info and info.name or norm), 2.0)
    elseif lobby.role == "client" then
        lobby.room.reinforcements[2] = norm
        send_guest_update(lobby)
        lobby.overlay:show_toast("已选择你的 2P 援军：" .. (info and info.name or norm), 2.0)
    end
end

function BTN_HANDLERS.set_max_tech(lobby, btn)
    if lobby.role ~= "host" and lobby.role ~= "client" then return end
    lobby.ensure_room_defaults(lobby.room)
    local val = (btn.val == true)
    lobby.room.max_tech = val
    local msg = val and "已开启【1~6代全满级科技】：仅本局内存生效，不改单机存档！"
        or "已切为【跟随房主存档科技】：按房主本地 1 号存档科技出战。"
    if lobby.role == "host" then
        lobby:save_prefs()
        lobby:broadcast_room_state()
        lobby.overlay:show_toast(msg, 2.5)
    else
        send_guest_room_patch(lobby, { max_tech = val }, msg)
    end
end

function BTN_HANDLERS.powers_default(lobby)
    lobby.ensure_room_defaults(lobby.room)
    if lobby.role == "host" then
        lobby.room.cataclysm = loadout.DEFAULT_CATACLYSM
        lobby.room.reinforcements = { loadout.DEFAULT_REINF, loadout.DEFAULT_REINF }
        lobby.room.max_tech = true
        lobby:save_prefs()
        lobby:broadcast_room_state()
        lobby.overlay:show_toast("已恢复默认天灾、援军与全满级科技！", 2.0)
    elseif lobby.role == "client" then
        lobby.room.reinforcements[2] = loadout.DEFAULT_REINF
        lobby.room.max_tech = true
        if lobby.transport and lobby.transport:is_online() and lobby.server_guest_patch_ok ~= true then
            send_guest_update(lobby)
        end
        send_guest_room_patch(lobby, { max_tech = true }, "已重置 2P 援军与全满级科技！")
    end
end

function BTN_HANDLERS.mode_cycle(lobby)
    if lobby.role ~= "host" and lobby.role ~= "client" then return end
    lobby.ensure_room_defaults(lobby.room)
    if type(lobby_room.cycle_level_mode) == "function" then
        local ok = pcall(lobby_room.cycle_level_mode, lobby.room, lobby)
        if ok then return end
    end
    local prev_mode = tonumber(lobby.room.level_mode) or 1
    local modes = (type(catalog.get_supported_modes) == "function")
        and select(2, pcall(catalog.get_supported_modes, lobby.room.level_idx)) or nil
    local new_mode, new_lbl = (prev_mode % 3) + 1, nil
    if type(modes) == "table" and #modes > 0 then
        local next_i = 1
        for i = 1, #modes do
            if modes[i].id == prev_mode then next_i = (i % #modes) + 1; break end
        end
        new_mode, new_lbl = modes[next_i].id, modes[next_i].label
    end
    lobby.room.level_mode = new_mode
    if type(new_lbl) ~= "string" or #new_lbl == 0 then
        local idx = tonumber(lobby.room.level_idx) or 101
        new_lbl = ({ [1] = "战役", [2] = (idx >= 251) and "闪电战" or "英雄", [3] = "钢铁" })[new_mode] or "战役"
    end
    if new_mode == prev_mode then
        if lobby.overlay then lobby.overlay:show_toast("当前关卡仅支持「" .. new_lbl .. "」模式。", 2.0) end
        return
    end
    if lobby.role == "host" then
        lobby:save_prefs()
        lobby:broadcast_room_state()
        if lobby.overlay then lobby.overlay:show_toast("已切换关卡模式：" .. new_lbl, 2.0) end
    else
        send_guest_room_patch(lobby, { level_mode = new_mode }, "已切换关卡模式：" .. new_lbl)
    end
end

function BTN_HANDLERS.diff_cycle(lobby)
    if lobby.role ~= "host" and lobby.role ~= "client" then return end
    lobby.room.level_difficulty = (lobby.room.level_difficulty % 4) + 1
    if lobby.role == "host" then
        lobby:save_prefs()
        lobby:broadcast_room_state()
    else
        local dnames = { "休闲", "普通", "老兵", "不可能" }
        send_guest_room_patch(lobby, { level_difficulty = lobby.room.level_difficulty },
            "已切换战役难度：" .. (dnames[lobby.room.level_difficulty] or ""))
    end
end

function BTN_HANDLERS.econ_toggle(lobby)
    if lobby.role ~= "host" and lobby.role ~= "client" then return end
    lobby.room.econ_mode = (lobby.room.econ_mode == "independent") and "shared" or "independent"
    if lobby.role == "host" then
        lobby:save_prefs()
        lobby:broadcast_room_state()
    else
        send_guest_room_patch(lobby, { econ_mode = lobby.room.econ_mode },
            "已切换军费账本：" .. (lobby.room.econ_mode == "independent" and "独立 50/50" or "共享金库"))
    end
end

function BTN_HANDLERS.tower_toggle(lobby)
    if lobby.role ~= "host" and lobby.role ~= "client" then return end
    lobby.room.tower_mode = (lobby.room.tower_mode == "owned") and "open" or "owned"
    if lobby.role == "host" then
        lobby:save_prefs()
        lobby:broadcast_room_state()
    else
        send_guest_room_patch(lobby, { tower_mode = lobby.room.tower_mode },
            "已切换防御塔权：" .. (lobby.room.tower_mode == "owned" and "红蓝保护" or "自由共享"))
    end
end

function BTN_HANDLERS.toggle_auto_next(lobby)
    if lobby.role ~= "host" and lobby.role ~= "client" then return end
    lobby.room.auto_next_stage = not (lobby.room.auto_next_stage ~= false)
    local msg = lobby.room.auto_next_stage and "已开启【自动下一关】：通关后免返回战桌，倒计时自动连战下一关！"
        or "已关闭【自动下一关】：通关后可手动点「进入下一关」或返回战桌调整阵容。"
    if lobby.role == "host" then
        lobby:save_prefs()
        lobby:broadcast_room_state()
        lobby.overlay:show_toast(msg, 2.6)
    else
        send_guest_room_patch(lobby, { auto_next_stage = lobby.room.auto_next_stage }, msg)
    end
end

function BTN_HANDLERS.delay_cycle(lobby)
    if lobby.role ~= "host" and lobby.role ~= "client" then return end
    lobby.room.input_delay_turns = lobby_room.next_delay_tier(lobby.room.input_delay_turns)
    local tips = {
        [2]  = "已切至【局域网 100ms 缓冲】：同 Wi-Fi / 低延迟最跟手",
        [3]  = "已切至【低抖动 150ms 缓冲】：适合同省低延迟樱花节点",
        [4]  = "已切至【樱花映射 200ms 缓冲】：免费 FRP / 跨省联机更丝滑不卡顿！",
        [6]  = "已切至【高延迟抗抖 300ms 缓冲】：适合晚高峰波动 / 热点联机",
        [9]  = "已切至【校园网 500ms 省包】：发包减半(10Hz)+22秒防掉线+语音降频，专治晚高峰抖动！",
        [12] = "已切至【极限弱网 600ms】：最大抗抖+省包模式+22秒保活，适合极差校园网/跨运营商！",
    }
    if lobby.role == "host" then
        lobby:save_prefs()
        lobby:broadcast_room_state()
        lobby.overlay:show_toast(tips[lobby.room.input_delay_turns], 2.8)
    else
        send_guest_room_patch(lobby, { input_delay_turns = lobby.room.input_delay_turns },
            tips[lobby.room.input_delay_turns])
    end
end

function BTN_HANDLERS.toggle_tower_marks(lobby)
    if not lobby.coop then return end
    lobby.coop.show_tower_marks = not lobby.coop.show_tower_marks
    lobby:save_prefs()
    lobby.overlay:show_toast(
        lobby.coop.show_tower_marks and "已开启本地防御塔底座红蓝标志（仅对自己生效）" or "已关闭本地防御塔归属标志（纯净画面）",
        2.0
    )
end

-- Voice Controls & Mixer
function BTN_HANDLERS.voice_cycle(lobby)
    if not lobby.voice then return end
    if not lobby.voice.supported then
        lobby.overlay:show_toast("当前环境未检测到可用语音音频接口。", 2.2)
    else
        lobby.voice:cycle_mode()
        lobby:save_prefs()
        lobby.overlay:show_toast(lobby.voice:get_mode_toast(), 2.4)
    end
end

function BTN_HANDLERS.open_voice_mixer(lobby)
    if not lobby.voice then return end
    if not lobby.voice.supported then
        lobby.overlay:show_toast("当前环境未检测到可用语音音频接口。", 2.2)
    else
        if lobby.overlay then lobby.overlay:clear_toast() end
        lobby.sub_modal = "voice"
    end
end

function BTN_HANDLERS.voice_set_mode(lobby, btn) if lobby.voice and btn.mode then lobby.voice:set_mode(btn.mode); lobby:save_prefs() end end
function BTN_HANDLERS.voice_mic_step(lobby, btn) if lobby.voice and btn.delta then lobby.voice:step_mic_gain(btn.delta); lobby:save_prefs() end end
function BTN_HANDLERS.voice_mic_set(lobby, btn) if lobby.voice and tonumber(btn.val) then lobby.voice:set_mic_gain(tonumber(btn.val)); if not btn._dragging then lobby:save_prefs() end end end
function BTN_HANDLERS.voice_peer_step(lobby, btn) if lobby.voice and btn.delta then lobby.voice:step_peer_volume(btn.delta); lobby:save_prefs() end end
function BTN_HANDLERS.voice_peer_set(lobby, btn) if lobby.voice and tonumber(btn.val) then lobby.voice:set_peer_volume(tonumber(btn.val)); if not btn._dragging then lobby:save_prefs() end end end
function BTN_HANDLERS.voice_peer_mute(lobby) if lobby.voice then lobby.voice:toggle_peer_mute(); lobby:save_prefs() end end
function BTN_HANDLERS.voice_self_test(lobby)
    if not lobby.voice then return end
    local testing = lobby.voice:toggle_self_test()
    lobby.overlay:show_toast(testing and "试麦已开启：现在说话可实时听见自己回放（请戴耳机，再点关闭）" or "已关闭本地试麦回放。", 2.4)
end
function BTN_HANDLERS.voice_style_set(lobby, btn) if lobby.voice and btn.style_id then lobby.voice:set_indicator_style(btn.style_id); lobby:save_prefs() end end

function BTN_HANDLERS.voice_aux(lobby)
    if not lobby.voice then return end
    if not lobby.voice.supported then
        lobby.overlay:show_toast("当前环境未检测到可用语音音频接口。", 2.2)
    elseif lobby.peer_connected then
        local muted = lobby.voice:toggle_peer_mute()
        lobby:save_prefs()
        lobby.overlay:show_toast(muted and "已静音队友语音（听筒关闭）" or "已恢复收听队友语音（听筒开启）", 1.8)
    else
        local testing = lobby.voice:toggle_self_test()
        lobby.overlay:show_toast(
            testing and "试麦已开启：现在说话可实时听见自己回放（请戴耳机，再点关闭）" or "已关闭本地试麦回放。",
            2.4
        )
    end
end

function BTN_HANDLERS.toggle_ready(lobby)
    if lobby.role == "client" then lobby:toggle_ready() end
end

function BTN_HANDLERS.toggle_room_chat(lobby)
    if lobby.chat then lobby.chat:toggle_input("lobby") end
end

function BTN_HANDLERS.toggle_chat_enabled(lobby)
    local cur = (lobby.chat_enabled ~= false)
    if lobby.chat and lobby.chat.is_enabled then cur = lobby.chat:is_enabled() end
    local next_on = not cur
    lobby.chat_enabled = next_on
    if lobby.chat and lobby.chat.set_enabled then
        lobby.chat:set_enabled(next_on)
    elseif lobby.overlay then
        lobby.overlay:show_toast(
            next_on and "已开启双人队聊：可按 T / Enter 收发文字消息。"
                or "已关闭双人队聊（直播安全模式）：已清屏并彻底屏蔽一切聊天消息！",
            3.0
        )
    end
    lobby:save_prefs()
end

-- Sub-Modal Pickers
function BTN_HANDLERS.stage_pack(lobby, btn)
    if btn.pack_idx then
        lobby.stage_pack_idx = btn.pack_idx
        lobby.stage_page = 1
    end
end

function BTN_HANDLERS.stage_page_prev(lobby)
    lobby.stage_page = math.max(1, (lobby.stage_page or 1) - 1)
end

function BTN_HANDLERS.stage_page_next(lobby)
    lobby.stage_page = (lobby.stage_page or 1) + 1
end

function BTN_HANDLERS.pick_stage(lobby, btn)
    if not btn.level_idx then return end
    if lobby.role == "host" then
        lobby.room.level_idx = btn.level_idx
        lobby.sub_modal = nil
        lobby:save_prefs()
        if lobby:broadcast_room_state() ~= false then
            lobby.overlay:show_toast("已切换关卡：" .. catalog.get_stage_label(btn.level_idx), 2.0)
        end
    elseif lobby.role == "client" then
        if lobby.transport and lobby.transport:is_online() and lobby.server_guest_stage_ok ~= true then
            if lobby.server_voice_ok == true then
                if lobby.is_room_link_alive and not lobby:is_room_link_alive() then
                    lobby.overlay:show_toast("与房间连接已断开，切关请求未能同步！", 3.5)
                    return
                end
                local sent = transport.send_compat(lobby.transport, "stage", btn.level_idx)
                if sent then
                    lobby.sub_modal = nil
                    lobby.overlay:show_toast("已同步切关至房主：" .. catalog.get_stage_label(btn.level_idx), 2.4)
                else
                    lobby.overlay:show_toast("发送切关请求失败：网络连接已中断！", 3.2)
                end
                return
            end
            lobby.overlay:show_toast(
                "当前公网中继服为旧版 (v" .. tostring(lobby.server_ver or "旧") .. ")，暂不支持 2P 换关；请房主重启更新服务端或由房主切关！", 4.5)
            return
        end
        local prev_lvl = lobby.room.level_idx
        lobby.room.level_idx = btn.level_idx
        lobby.sub_modal = nil
        if send_guest_update(lobby, { level_idx = btn.level_idx }) then
            lobby.overlay:show_toast("已切换关卡：" .. catalog.get_stage_label(btn.level_idx) .. "（已同步房主）", 2.2)
        else
            lobby.room.level_idx = prev_lvl
        end
    end
end

function BTN_HANDLERS.hero_pack(lobby, btn)
    if btn.pack_idx then lobby.hero_pack_idx = btn.pack_idx end
end

function BTN_HANDLERS.pick_hero(lobby, btn)
    if not btn.hero_idx then return end
    lobby.ensure_room_defaults(lobby.room)
    if lobby.sub_modal == "hero1" and lobby.role == "host" then
        if lobby.room.heroes[1] ~= btn.hero_idx then
            lobby.room.heroes[1] = btn.hero_idx
            lobby.room.hero_skills.p1 = { mode = "auto" }
        end
        lobby.sub_modal = nil
        lobby:save_prefs()
        lobby:broadcast_room_state()
    elseif lobby.sub_modal == "hero2" then
        if lobby.room.heroes[2] ~= btn.hero_idx then
            lobby.room.heroes[2] = btn.hero_idx
            lobby.room.hero_skills.p2 = { mode = "auto" }
        end
        lobby.sub_modal = nil
        if lobby.role == "host" then
            lobby:save_prefs()
            lobby:broadcast_room_state()
        elseif lobby.role == "client" then
            send_guest_update(lobby)
        end
    end
end

function BTN_HANDLERS.tower_pack(lobby, btn)
    if btn.pack_idx then lobby.tower_pack_idx = btn.pack_idx end
end

function BTN_HANDLERS.pick_tower(lobby, btn)
    if not btn.tower_idx or (lobby.role ~= "host" and lobby.role ~= "client") then return end
    lobby.ensure_room_defaults(lobby.room)
    local ok, msg = toggle_tower_in_deck(lobby.room.towers, btn.tower_idx)
    if not ok and msg then
        lobby.overlay:show_toast(msg, 2.5)
    elseif lobby.role == "host" then
        lobby:save_prefs()
        lobby:broadcast_room_state()
    else
        send_guest_room_patch(lobby, { towers = lobby.copy_array(lobby.room.towers) })
    end
end

function BTN_HANDLERS.towers_default(lobby)
    if lobby.role ~= "host" and lobby.role ~= "client" then return end
    lobby.room.towers = lobby.copy_array(catalog.DEFAULT_TOWERS)
    if lobby.role == "host" then
        lobby:save_prefs()
        lobby:broadcast_room_state()
        lobby.overlay:show_toast("已恢复默认 5 代 12 座防御塔！", 2.0)
    else
        send_guest_room_patch(lobby, { towers = lobby.copy_array(lobby.room.towers) }, "已恢复默认 5 代 12 座防御塔！")
    end
end

function BTN_HANDLERS.set_tower_era(lobby, btn)
    if (lobby.role ~= "host" and lobby.role ~= "client") or not (btn and btn.era_id) then return end
    lobby.ensure_room_defaults(lobby.room)
    lobby.room.tower_era = loadout.normalize_tower_era(btn.era_id)
    local info = loadout.get_tower_era_info(lobby.room.tower_era)
    local msg = "局内建塔菜单：" .. (info and info.desc or lobby.room.tower_era)
    if lobby.role == "host" then
        lobby:save_prefs()
        lobby:broadcast_room_state()
        lobby.overlay:show_toast(msg, 2.8)
    else
        send_guest_room_patch(lobby, { tower_era = lobby.room.tower_era }, msg)
    end
end

function BTN_HANDLERS.toggle_tower_era(lobby)
    if lobby.role ~= "host" and lobby.role ~= "client" then return end
    lobby.ensure_room_defaults(lobby.room)
    lobby.room.tower_era = loadout.cycle_tower_era(lobby.room.tower_era)
    local info = loadout.get_tower_era_info(lobby.room.tower_era)
    local msg = "局内建塔菜单：" .. (info and info.desc or lobby.room.tower_era)
    if lobby.role == "host" then
        lobby:save_prefs()
        lobby:broadcast_room_state()
        lobby.overlay:show_toast(msg, 2.8)
    else
        send_guest_room_patch(lobby, { tower_era = lobby.room.tower_era }, msg)
    end
end

-- Re-export guest patch / stage / compat relay helpers from lobby_room.lua (backward API compatibility)
M.apply_guest_patch = lobby_room.apply_guest_patch
M.apply_guest_stage = lobby_room.apply_guest_stage
M.try_handle_voice_relay = lobby_room.try_handle_voice_relay

function M.handle_button(lobby, btn)
    local id = btn.id
    if not INPUT_BOX_IDS[id] then
        lobby:set_focus(nil)
    end

    if id == "close" or id == "leave_room" then
        ui.play_sfx("close")
    elseif id == "start_match" or id == "toggle_ready" then
        ui.play_sfx("start")
    elseif TAB_SFX_IDS[id] then
        ui.play_sfx("tab")
    elseif id == "econ_toggle" then
        ui.play_sfx("coin")
    elseif not INPUT_BOX_IDS[id] then
        ui.play_sfx("click")
    end

    local fn = BTN_HANDLERS[id]
    if fn then
        fn(lobby, btn)
    end
end

function M.textedited(lobby, text, start, length)
    if not lobby.open or not lobby.focused_field then return false end
    lobby.ime_text = (type(text) == "string") and text or ""
    lobby.ime_start = tonumber(start) or 0
    lobby.ime_len = tonumber(length) or 0
    local res = ime_win.poll_candidates()
    local has_comp = (#lobby.ime_text > 0) or (res and type(res.reading) == "string" and #res.reading > 0)
    lobby.ime_candidates = (res and (not res.native_shown) and has_comp) and res or nil
    return true
end

function M.textinput(lobby, t)
    if not lobby.open or not lobby.focused_field or type(t) ~= "string" then return false end
    lobby.ime_text = ""
    lobby.ime_start = 0
    lobby.ime_len = 0
    lobby.ime_candidates = nil
    local spec = lobby_prefs.FIELD_SPECS[lobby.focused_field]
    if not spec then return true end
    local cur = (lobby._select_all_field == lobby.focused_field) and "" or spec.get(lobby)
    lobby._select_all_field = nil
    if spec.utf8 then
        local clean_n = t:gsub("[%z\1-\31]", "")
        if #clean_n > 0 and (#cur + #clean_n) <= spec.max_len then
            spec.set(lobby, cur .. clean_n)
        end
        return true
    end
    -- Auto-correct fullwidth Chinese punctuation (。->., ：->:, ｜->|, －->-) in address/port fields
    local clean_t = lobby_prefs.normalize_addr_punct(t)
    for i = 1, #clean_t do
        local c = clean_t:sub(i, i)
        if c:match(spec.char_pat) and #cur < spec.max_len then
            cur = cur .. (spec.upper and c:upper() or c)
        end
    end
    spec.set(lobby, cur)
    return true
end

function M.keypressed(lobby, key)
    if key == "f10" then
        lobby:toggle()
        return true
    end
    if not lobby.open then return false end
    local has_ime = (lobby.focused_field ~= nil) and (
        (type(lobby.ime_text) == "string" and #lobby.ime_text > 0)
        or (lobby.ime_candidates ~= nil and lobby.ime_candidates.candidates ~= nil and #lobby.ime_candidates.candidates > 0)
    )
    if key == "escape" or key == "acback" then
        lobby._active_slider = nil
        if has_ime then
            lobby.ime_text = ""
            lobby.ime_candidates = nil
            ime_win.clear_composition()
        elseif lobby.focused_field then
            lobby:set_focus(nil)
        elseif lobby.prefs_panel_open then
            lobby.prefs_panel_open = false
        elseif lobby.sub_modal then
            lobby.sub_modal = nil
        else
            lobby.open = false
            lobby:set_focus(nil)
        end
        return true
    end
    local f = lobby.focused_field
    if f then
        local ctrl = love and love.keyboard and love.keyboard.isDown
            and (love.keyboard.isDown("lctrl") or love.keyboard.isDown("rctrl"))
        local spec = lobby_prefs.FIELD_SPECS[f]
        if ctrl and key == "a" and spec then
            lobby._select_all_field = f
            return true
        elseif ctrl and key == "v" then
            lobby._select_all_field = nil
            lobby:paste_into_field(f)
            return true
        elseif key == "backspace" and spec then
            if has_ime then return true end
            if lobby._select_all_field == f then
                lobby._select_all_field = nil
                spec.set(lobby, "")
            else
                local cur = spec.get(lobby)
                spec.set(lobby, spec.utf8 and utf8_pop_char(cur) or cur:sub(1, -2))
            end
            return true
        elseif (key == "return" or key == "kpenter") then
            if has_ime then return true end
            lobby._select_all_field = nil
            lobby:set_focus(nil)
            if spec then
                if spec.on_enter then
                    spec.on_enter(lobby)
                elseif spec.enter_btn and BTN_HANDLERS[spec.enter_btn] then
                    BTN_HANDLERS[spec.enter_btn](lobby)
                end
            end
            return true
        end
    end
    return true
end

local function compute_slider_val(btn, lx)
    local frac = math.max(0, math.min(1, (lx - btn.x) / math.max(1, btn.w)))
    return btn.slider_min + frac * (btn.slider_max - btn.slider_min)
end

function M.mousepressed(lobby, x, y, button, istouch)
    if not lobby.open then return false end
    if button == 1 then
        local s = lobby._ui_scale or 1
        local lx = (x - (lobby._ui_ox or 0)) / s
        local ly = (y - (lobby._ui_oy or 0)) / s
        local hit
        if type(ui.hit_test_buttons) == "function" then
            hit = ui.hit_test_buttons(lobby.buttons, lx, ly, istouch == true)
        else
            for i = #lobby.buttons, 1, -1 do
                local b = lobby.buttons[i]
                if not b.disabled and lx >= b.x and lx <= b.x + b.w and ly >= b.y and ly <= b.y + b.h then
                    hit = b; break
                end
            end
        end
        if hit then
            lobby._consumed_down = true
            if hit.slider_min ~= nil and hit.slider_max ~= nil then
                hit.val = compute_slider_val(hit, lx)
                hit._dragging = true
                lobby._active_slider = { btn = hit, last_val = hit.val }
            end
            if lobby.handle_button then lobby:handle_button(hit) else M.handle_button(lobby, hit) end
            return true
        end
        if lobby.prefs_panel_open then
            local pr = lobby._prefs_panel_rect
            local inside = pr and lx >= pr.x and lx <= pr.x + pr.w and ly >= pr.y and ly <= pr.y + pr.h
            if not inside then
                lobby.prefs_panel_open = false
                lobby._consumed_down = true
                ui.play_sfx("close")
            end
            return true
        end
        if lobby.overlay and lobby.overlay.dismiss_toast_at and lobby.overlay:dismiss_toast_at(x, y) then
            return true
        end
        if lobby.set_focus then lobby:set_focus(nil) end
    end
    return true
end

function M.mousemoved(lobby, x, y)
    if not (lobby and lobby.open and lobby._active_slider) then return false end
    local sl = lobby._active_slider
    local btn = sl.btn
    if not (btn and btn.slider_min ~= nil and btn.slider_max ~= nil) then
        lobby._active_slider = nil
        return false
    end
    local s = lobby._ui_scale or 1
    local lx = (x - (lobby._ui_ox or 0)) / s
    local val = compute_slider_val(btn, lx)
    if math.abs(val - (sl.last_val or -999)) >= 1e-4 then
        sl.last_val = val
        btn.val = val
        btn._dragging = true
        local fn = BTN_HANDLERS[btn.id]
        if fn then fn(lobby, btn) end
    end
    return true
end

function M.mousereleased(lobby, x, y, button)
    if button == 1 and lobby._active_slider then
        local btn = lobby._active_slider.btn
        if btn then btn._dragging = nil end
        lobby._active_slider = nil
        lobby._consumed_down = false
        if lobby.save_prefs then lobby:save_prefs() end
        return true
    end
    if lobby._consumed_down and button == 1 then
        lobby._consumed_down = false
        return true
    end
    return lobby.open
end

M.wheelmoved = prefs_ui.wheelmoved

return M
