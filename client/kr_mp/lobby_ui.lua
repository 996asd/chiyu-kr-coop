-- KR-MP 全中文双模式联机大厅（核心状态机、偏好/会话持久化、局域网/公网房间通信）
-- 子模块：
--   lobby_input.lua       : 键盘/鼠标/剪贴板输入与表驱动按钮分发
--   lobby_draw.lua        : 皇家战桌主界面渲染
--   lobby_draw_modals.lua : 新手指南/关卡/英雄/防御塔/语音调音弹窗渲染
--   autotest.lua          : M1/M2 多进程自动化联机回归驱动
local proto = require("kr_mp.proto")
local fonts = require("kr_mp.fonts")
local catalog = require("kr_mp.catalog")
local loadout = require("kr_mp.coop_loadout")
local transport = require("kr_mp.transport")
local updater = require("kr_mp.updater")
local lobby_prefs = require("kr_mp.lobby_prefs")
local lobby_net = require("kr_mp.lobby_net")
local lobby_room = require("kr_mp.lobby_room")
local lobby_input = require("kr_mp.lobby_input")
local lobby_draw = require("kr_mp.lobby_draw")
local autotest = require("kr_mp.autotest")
local stage_flow = require("kr_mp.stage_flow")
local ime_win = require("kr_mp.ime_win")

local DELAY_LABELS = lobby_room.DELAY_LABELS
local normalize_delay_turns = lobby_room.normalize_delay_turns
local copy_array = lobby_room.copy_array
local ensure_room_defaults = lobby_room.ensure_room_defaults

local lobby = {
    DELAY_LABELS = DELAY_LABELS,
    normalize_delay_turns = normalize_delay_turns,
    copy_array = copy_array,
    ensure_room_defaults = ensure_room_defaults,

    boot = nil,
    transport = nil,
    lockstep = nil,
    coop = nil,
    overlay = nil,
    voice = nil,
    chat = nil,
    sakura = nil,
    server_host = nil,
    privacy_mask = false,
    chat_enabled = true,
    sakura_show_wizard = false,
    sakura_wizard_dismissed = false,

    open = false,
    net_tab = "sakura", -- "sakura" | "lan" | "online"
    view = "home",      -- "home" | "room"
    sub_modal = nil,    -- nil | "guide" | "sakura" | "stages" | "hero1" | "hero2" | "towers" | "voice"
    guide_tab = 1,
    seen_guide = false,
    stage_pack_idx = 1,
    stage_page = 1,
    hero_pack_idx = 1,
    tower_pack_idx = 1,
    reinf_edit_pid = 1,

    -- Input fields, IME & actionable banner state
    focused_field = nil, -- nil | "sakura_ip" | "lan_ip" | "server" | "code" | "pw" | "sakura_token" | "report_note" | "report_server"
    ime_text = "",
    ime_start = 0,
    ime_len = 0,
    ime_candidates = nil,
    _ime_poll_accum = 0,
    _prev_key_repeat = nil,
    _focus_rect_logical = nil,
    _ime_rect_key = nil,
    _select_all_field = nil,
    last_banner = nil,       -- { kind, text, actions, severity }
    clipboard_invite = nil,  -- { kind, sig, label, addr/code/server } (NEVER logged!)
    _dismissed_clip_sig = nil,
    _last_copied_invite = nil,
    sakura_ip_input = "",
    lan_ip_input = "127.0.0.1",
    ip_input = "",
    recent_addrs = {},
    server_input = "127.0.0.1:17780",
    code_input = "",
    pw_input = "",
    room_public = true,

    -- Online server & SakuraFrp direct reconnect state
    server_connected = false,
    server_handshaking = false,
    server_handshake_ts = 0,
    server_connect_silent = false,
    server_ver = nil,
    server_voice_ok = true,
    server_chat_ok = false,
    server_guest_stage_ok = false,
    server_guest_patch_ok = false,
    server_lobby_reconnect_ok = false,
    server_direct_next_ok = false,
    server_stats_flow_ok = false,
    server_report_ok = false,
    _pending_chain_stage = nil,
    online_reconnecting_room = false,
    online_reconnect_attempt = 0,
    online_reconnect_next_ts = 0,
    _pending_lobby_reconnect = false,
    _pending_session_reconnect = false,
    online_rooms = {},
    online_room_code = nil,
    online_token = nil,
    saved_session = nil,
    pending_online_action = nil,
    pending_lan_join = nil,
    last_direct_host = nil,
    last_direct_port = nil,
    direct_auto_retry = nil,

    -- Responsive UI transform cache for exact mouse hit-testing
    _ui_scale = 1,
    _ui_ox = 0,
    _ui_oy = 0,

    -- Active room role & peers
    role = "none", -- "none" | "host" | "client"
    local_pid = 1,
    peer_connected = false,
    peer_ready = false,
    local_ready = false,
    peer_name = "等待加入...",
    peer_mod_ver = nil,
    peer_os = nil,

    room = {
        name = "王国保卫战合作房",
        level_idx = 101,
        level_mode = 1,
        level_difficulty = 2,
        econ_mode = "independent",
        tower_mode = "owned",
        input_delay_turns = proto.INPUT_DELAY_TURNS,
        heroes = { [1] = catalog.DEFAULT_HERO_1 or 53, [2] = catalog.DEFAULT_HERO_2 or 54 },
        hero_skills = { p1 = { mode = "auto" }, p2 = { mode = "auto" } },
        towers = { 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 },
        tower_era = loadout.DEFAULT_TOWER_ERA,
        cataclysm = loadout.DEFAULT_CATACLYSM,
        reinforcements = { [1] = loadout.DEFAULT_REINF, [2] = loadout.DEFAULT_REINF },
        max_tech = true,
        auto_next_stage = true,
    },

    buttons = {},
    _consumed_down = false,
    font_title = nil,
    font = nil,
    font_small = nil,
    font_tiny = nil,
}

-- === Preferences, Clipboard & Reconnect Session Persistence (delegated to lobby_prefs.lua) ===

function lobby:load_prefs() return lobby_prefs.load_prefs(self) end
function lobby:save_prefs() return lobby_prefs.save_prefs(self) end
function lobby:paste_into_field(field_name) return lobby_prefs.paste_into_field(self, field_name) end
function lobby:copy_to_clipboard(text, toast_msg) return lobby_prefs.copy_to_clipboard(self, text, toast_msg) end
function lobby:load_saved_session() return lobby_prefs.load_saved_session(self) end
function lobby:save_session(code, pid, token) return lobby_prefs.save_online_session(self, code, pid, token) end
function lobby:save_direct_session(host, port, match_id, level_idx) return lobby_prefs.save_direct_session(self, host, port, match_id, level_idx) end
function lobby:clear_saved_session() return lobby_prefs.clear_saved_session(self) end

-- === Lifecycle & Navigation ===

function lobby:init(boot, transport, lockstep, coop, overlay)
    self.boot = boot
    self.transport = transport
    self.lockstep = lockstep
    self.coop = coop
    self.overlay = overlay

    local srv_env = os.getenv("KR_MP_SERVER")
    if srv_env and srv_env ~= "" then self.server_input = srv_env end
    local def_tab = os.getenv("KR_MP_DEFAULT_TAB")
    if def_tab == "online" or def_tab == "lan" or def_tab == "sakura" then
        self.net_tab = def_tab
    end

    self.font_title = fonts.get(17)
    self.font = fonts.get(13)
    self.font_small = fonts.get(12)
    self.font_tiny = fonts.get(11)

    self:load_prefs()
    self:load_saved_session()
    updater:init(boot, overlay)

    if os.getenv("KR_MP_OPEN_LOBBY") == "1" then
        self.open = true
        self:check_clipboard_invite()
        if self.net_tab == "lan" then
            self.transport:start_lan_scan()
        elseif self.net_tab == "sakura" and self.sakura then
            self.sakura:scan_local(true)
        end
        if not updater.checked_once then updater:start_check(false) end
    end

    autotest:init(self)
end

function lobby:set_banner(kind, text, actions, severity)
    if type(text) ~= "string" or #text == 0 then self.last_banner = nil; return end
    self.last_banner = {
        kind = tostring(kind or "info"), text = text,
        actions = (type(actions) == "table") and actions or {}, severity = severity or "warn",
    }
end

function lobby:clear_banner(kind_filter)
    if self.last_banner and (kind_filter == nil or self.last_banner.kind == kind_filter) then
        self.last_banner = nil
    end
end

function lobby:clear_selftest_ui()
    self:clear_banner("selftest_fail")
    self:clear_banner("selftest_ok")
    if self.sakura and self.sakura.clear_host_selftest then
        self.sakura:clear_host_selftest()
    end
end

-- Local read-only clipboard peek for Sakura / KRMP# invite links (STRICTLY NEVER LOGGED!)
function lobby:check_clipboard_invite()
    if autotest:is_active() or os.getenv("KR_MP_AUTO_COOP") or os.getenv("KR_MP_AUTO_M2") or os.getenv("KR_MP_AUTO_SAKURA") then
        return nil
    end
    if not (love and love.system and love.system.getClipboardText) then return nil end
    local ok, raw = pcall(love.system.getClipboardText)
    if not ok or type(raw) ~= "string" or #raw == 0 then self.clipboard_invite = nil; return nil end
    local inv = lobby_prefs.detect_clipboard_invite(raw, self)
    self.clipboard_invite = (inv and inv.sig ~= self._dismissed_clip_sig) and inv or nil
    return self.clipboard_invite
end

function lobby:dismiss_clipboard_invite()
    if self.clipboard_invite and self.clipboard_invite.sig then self._dismissed_clip_sig = self.clipboard_invite.sig end
    self.clipboard_invite = nil
end

function lobby:set_focus(field)
    local prev = self.focused_field
    self.focused_field = field
    if prev ~= field then
        local had_ime = (type(self.ime_text) == "string" and #self.ime_text > 0) or (self.ime_candidates ~= nil)
        self.ime_text, self.ime_start, self.ime_len, self.ime_candidates = "", 0, 0, nil
        self._ime_rect_key, self._select_all_field = nil, nil
        if field == nil then self._focus_rect_logical = nil end
        if had_ime then ime_win.clear_composition() end
    end
    if field ~= nil and self.chat and self.chat:is_typing() then self.chat:close_input(true) end
    local want = (field ~= nil and self.open == true)
        or (self.chat ~= nil and self.chat:is_typing() and not self.chat._defer_textinput)
    if love and love.keyboard then
        if field ~= nil and self.open == true then
            if self._prev_key_repeat == nil and love.keyboard.hasKeyRepeat then
                local ok_kr, cur_kr = pcall(love.keyboard.hasKeyRepeat)
                if ok_kr then self._prev_key_repeat = cur_kr end
            end
            if love.keyboard.setKeyRepeat then pcall(love.keyboard.setKeyRepeat, true) end
        elseif self._prev_key_repeat ~= nil and not (self.chat and self.chat:is_typing()) then
            if love.keyboard.setKeyRepeat then pcall(love.keyboard.setKeyRepeat, self._prev_key_repeat) end
            self._prev_key_repeat = nil
        end
    end
    if want or prev ~= field then
        ime_win.set_text_input(want)
    else
        ime_win.enforce_state(false, false)
    end
end

function lobby:toggle()
    if self.coop and self.coop:is_active() then
        self.open = false
        self:set_focus(nil)
        return
    end
    self.open = not self.open
    self.sub_modal = nil
    if self.chat and self.chat:is_typing() then self.chat:close_input(true) end
    if not self.open then self:set_focus(nil) end
    if self.open and self.view == "home" then
        self:load_saved_session()
        self:check_clipboard_invite()
        if self.sakura then self.sakura:scan_local(true) end
        if not updater.checked_once then updater:start_check(false) end
        if self.net_tab == "lan" then
            self.transport:start_lan_scan()
        elseif self.net_tab == "online" and self.server_connected then
            self:refresh_online_rooms()
        end
    elseif not self.open and self.role == "none" then
        self.transport:stop_lan_scan()
    end
end

function lobby:switch_tab(tab)
    if self.view ~= "home" or self.net_tab == tab then return end
    self:set_focus(nil)
    self.sub_modal = nil
    self.pending_online_action = nil
    self.pending_lan_join = nil
    if self.last_banner and self.last_banner.kind ~= "version_mismatch" then
        self.last_banner = nil
    end
    local prev = self.net_tab
    self.net_tab = tab
    if tab == "sakura" then
        if prev == "online" then
            self.transport:close()
            self.server_connected = false
            self.server_handshaking = false
            self.server_connect_silent = false
            self.transport:switch_mode("lan")
        end
        self.transport:stop_lan_scan()
        if self.sakura then self.sakura:scan_local(true) end
    elseif tab == "lan" then
        if prev == "online" then
            self.transport:close()
            self.server_connected = false
            self.server_handshaking = false
            self.server_connect_silent = false
            self.transport:switch_mode("lan")
        end
        self.transport:start_lan_scan()
    else
        self.transport:stop_lan_scan()
        self.transport:switch_mode("online")
        self:load_saved_session()
        if not self.server_connected and not self.transport:is_connecting() then
            self:connect_online_server(self.server_input, true)
        end
    end
end

-- === LAN / Sakura / Online Connection Actions (delegated to lobby_net.lua) ===

function lobby:is_room_link_alive() return lobby_net.is_room_link_alive(self) end
function lobby:exit_dead_online_room(reason_toast) return lobby_net.exit_dead_online_room(self, reason_toast) end
function lobby:broadcast_room_state() return lobby_net.broadcast_room_state(self) end
function lobby:host_lan_room() return lobby_net.host_lan_room(self) end
function lobby:on_lan_connected(target_ip, target_port) return lobby_net.on_lan_connected(self, target_ip, target_port) end
function lobby:reconnect_direct_session(sess) return lobby_net.reconnect_direct_session(self, sess) end
function lobby:join_lan_room(ip, port) return lobby_net.join_lan_room(self, ip, port) end
function lobby:on_online_connected() return lobby_net.on_online_connected(self) end
function lobby:flush_pending_online_action() return lobby_net.flush_pending_online_action(self) end
function lobby:connect_online_server(addr, silent_fail) return lobby_net.connect_online_server(self, addr, silent_fail) end
function lobby:ensure_online_connected(action) return lobby_net.ensure_online_connected(self, action) end
function lobby:refresh_online_rooms() return lobby_net.refresh_online_rooms(self) end
function lobby:send_create_online_room(password, is_public) return lobby_net.send_create_online_room(self, password, is_public) end
function lobby:create_online_room(password, is_public) return lobby_net.create_online_room(self, password, is_public) end
function lobby:send_join_online_room(clean_code, password) return lobby_net.send_join_online_room(self, clean_code, password) end
function lobby:join_online_room(code, password) return lobby_net.join_online_room(self, code, password) end
function lobby:send_reconnect_online(sess, silent) return lobby_net.send_reconnect_online(self, sess, silent) end
function lobby:reconnect_online_session(sess) return lobby_net.reconnect_online_session(self, sess) end
function lobby:leave_room() return lobby_net.leave_room(self) end

function lobby:return_to_lobby() return lobby_room.return_to_lobby(self) end
function lobby:on_return_lobby(by_pid, room_data, msg) return lobby_room.on_return_lobby(self, by_pid, room_data, msg) end
function lobby:launch_chain_stage(target_level_idx, reason, requested_by_pid, target_level_mode)
    return lobby_room.launch_chain_stage(self, target_level_idx, reason, requested_by_pid, target_level_mode)
end
function lobby:host_start_match(is_chain) return lobby_room.host_start_match(self, is_chain) end
function lobby:toggle_ready(force_ready) return lobby_room.toggle_ready(self, force_ready) end

-- === Incoming Network Message Router (Table-Driven) ===

local function record_peer_telemetry(self, msg, role_label)
    if type(msg) ~= "table" then return false end
    local mv = msg.mod_ver or msg.peer_mod_ver or msg.host_mod_ver or msg.guest_mod_ver
    local pos = msg.os or msg.peer_os or msg.host_os or msg.guest_os
    if type(mv) == "string" and #mv > 0 then
        self.peer_mod_ver = mv
    end
    if type(pos) == "string" and #pos > 0 then
        self.peer_os = pos
    end
    if self.boot and self.boot.log then
        self.boot:log("[LOBBY] Peer telemetry (%s): name=%s mod_ver=%s os=%s (local=v%s/%s)",
            tostring(role_label or "peer"), tostring(self.peer_name),
            tostring(self.peer_mod_ver or "?"), tostring(self.peer_os or "?"),
            tostring(proto.MOD_VERSION), proto.get_os_name())
    end
    if self.boot and self.boot.diagnostics and self.boot.diagnostics.add_breadcrumb then
        self.boot.diagnostics:add_breadcrumb("net",
            string.format("peer_join(%s) v%s/%s", tostring(role_label or "peer"),
                tostring(self.peer_mod_ver or "?"), tostring(self.peer_os or "?")), 0)
    end
    if self.peer_mod_ver and self.peer_mod_ver ~= proto.MOD_VERSION then
        if self.boot and self.boot.log then
            self.boot:log("[LOBBY] WARNING: mod_ver mismatch local=v%s peer=v%s",
                tostring(proto.MOD_VERSION), tostring(self.peer_mod_ver))
        end
        local vmsg = string.format(
            "双方补丁版本不同（本机 v%s vs 队友 v%s），建议先统一更新以防不同步！",
            tostring(proto.MOD_VERSION), tostring(self.peer_mod_ver))
        if self.set_banner then
            self:set_banner("version_mismatch", vmsg, {
                { label = "一键检查更新", act = "check_update", style = "battle" },
            }, "warn")
        end
        if self.overlay and self.overlay.show_toast then
            self.overlay:show_toast("注意：" .. vmsg, 6.0)
        end
        return true
    end
    return false
end

local MSG_HANDLERS = {}

local COMPAT_VOICE_HANDLERS = {
    stage = function(self, _, lvl) if lvl then lobby_input.apply_guest_stage(self, lvl) end end,
    patch = function(self, _, patch)
        if type(patch) == "table" and self.role == "host" and self.view == "room"
            and not (self.coop and self.coop:is_active()) and lobby_input.apply_guest_patch(self, patch) then
            self:broadcast_room_state()
        end
    end,
    ping  = function(self, _, data) if data and self.boot and self.boot.ping_wheel then self.boot.ping_wheel:on_remote_ping(data) end end,
    chat  = function(self, msg, text) if text and self.chat then self.chat:on_remote_message(msg.pid, text) end end,
}

function MSG_HANDLERS.VOICE(self, msg)
    local kind, payload = transport.decode_compat(msg)
    if kind then
        local fn = COMPAT_VOICE_HANDLERS[kind]
        if fn then fn(self, msg, payload) end
        return
    end
    if self.voice then self.voice:on_voice_message(msg) end
end

function MSG_HANDLERS.MAP_PING(self, msg)
    if self.boot and self.boot.ping_wheel then
        self.boot.ping_wheel:on_remote_ping(msg)
    end
end

function MSG_HANDLERS.CHAT(self, msg)
    if self.chat and type(msg.text) == "string" then
        self.chat:on_remote_message(msg.pid, msg.text)
    end
end

function MSG_HANDLERS.SERVER_HELLO(self, msg)
    self.server_connected = true
    self.server_handshaking = false
    self.server_connect_silent = false
    self.server_ver = msg.server_ver
    self.server_voice_ok = (msg.voice_ok == true)
    self.server_chat_ok = (msg.chat_ok == true)
    self.server_guest_stage_ok = (msg.guest_stage_ok == true)
    self.server_guest_patch_ok = (msg.guest_patch_ok == true)
    self.server_lobby_reconnect_ok = (msg.lobby_reconnect_ok == true)
    self.server_direct_next_ok = (msg.direct_next_ok == true)
    self.server_stats_flow_ok = (msg.stats_flow_ok == true)
    self.server_report_ok = (msg.report_ok == true)
    self.online_rooms = msg.rooms or {}
    self:clear_banner("wrong_tab")
    self:clear_banner("connect_failed")
    updater:note_server_version(msg.server_ver)
    self.boot:log("[LOBBY] Server hello OK (ver=%s, voice_ok=%s, chat_ok=%s, guest_stage=%s, direct_next=%s, stats_flow=%s, report_ok=%s, rooms=%d)",
        tostring(msg.server_ver), tostring(self.server_voice_ok), tostring(self.server_chat_ok), tostring(self.server_guest_stage_ok),
        tostring(self.server_direct_next_ok), tostring(self.server_stats_flow_ok), tostring(self.server_report_ok), #self.online_rooms)
    self:flush_pending_online_action()
end

function MSG_HANDLERS.BUG_REPORT_OK(self, msg)
    if self.boot and self.boot.diagnostics then
        self.boot.diagnostics:on_cloud_upload_ok(msg)
    end
end

function MSG_HANDLERS.BUG_REPORT_ERR(self, msg)
    if self.boot and self.boot.diagnostics then
        self.boot.diagnostics:on_cloud_upload_err(msg and msg.msg or "服务端拒绝接收")
    end
end

function MSG_HANDLERS.ROOM_LIST(self, msg)
    self.online_rooms = msg.rooms or {}
end

function MSG_HANDLERS.ROOM_CREATED(self, msg)
    self.role = "host"
    self.local_pid = 1
    self.online_room_code = msg.code
    self.online_token = msg.token
    self._det_trig_announced_key = nil
    self.peer_connected = false
    self.peer_ready = false
    self.local_ready = true
    if msg.room then self.room = msg.room end
    if self.room then
        self.room.host_det_trig = lobby_room.LOCAL_DET_TRIG
        self.room.guest_det_trig = nil
        self.room.det_trig = nil
    end
    ensure_room_defaults(self.room)
    self.peer_name = "等待 2P 加入..."
    self.peer_mod_ver = nil
    self.peer_os = nil
    self.view = "room"
    self.sub_modal = nil
    self:set_focus(nil)
    self.clipboard_invite = nil
    self:clear_banner()
    self:save_session(msg.code, 1, msg.token)
    self.boot:log("[LOBBY] Created Online Room #%s (token saved)", tostring(msg.code))
    self.overlay:show_toast("公网房间 #" .. tostring(msg.code) .. " 已创建！把房间码发给好友即可加入！", 2.8)
end

function MSG_HANDLERS.ROOM_JOINED(self, msg)
    self.role = "client"
    self.local_pid = tonumber(msg.pid) or 2
    self.online_room_code = msg.code
    self.online_token = msg.token
    self._det_trig_announced_key = nil
    if msg.room then self.room = msg.room end
    ensure_room_defaults(self.room)
    self.peer_connected = true
    self.local_ready = true
    self.peer_ready = true
    self.peer_name = tostring(msg.host_name or "1P 房主")
    self.view = "room"
    self.sub_modal = nil
    self:set_focus(nil)
    self.clipboard_invite = nil
    self:clear_banner()
    self:save_session(msg.code, self.local_pid, msg.token)
    self.boot:log("[LOBBY] Joined Online Room #%s as P%d", tostring(msg.code), self.local_pid)
    if not record_peer_telemetry(self, msg, "online_host") then
        self.overlay:show_toast("已加入公网房间 #" .. tostring(msg.code) .. "（你是 2P 红方）！", 2.2)
    end
end

function MSG_HANDLERS.PEER_JOINED(self, msg)
    if msg.room then self.room = msg.room end
    local had_stale_det = self.room ~= nil and (self.room.guest_det_trig ~= nil or self.room.det_trig ~= nil)
    if self.room then
        self.room.guest_det_trig = nil
        self.room.det_trig = nil
    end
    self.peer_connected = true
    self.peer_ready = (msg.peer_ready ~= false)
    self.peer_name = tostring(msg.name or "2P 队友")
    self:clear_selftest_ui()
    if self.room then ensure_room_defaults(self.room) end
    if had_stale_det and self.role == "host" and self:is_room_link_alive() then
        self:broadcast_room_state()
    end
    if not record_peer_telemetry(self, msg, "online_guest") then
        self.overlay:show_toast("2P 队友已加入房间 #" .. tostring(self.online_room_code) .. "，可以开局了！", 2.2)
    end
end

function MSG_HANDLERS.PEER_LEFT(self)
    self.peer_connected = false
    self.peer_ready = false
    self.peer_name = "等待 2P 加入..."
    self.peer_mod_ver = nil
    self.peer_os = nil
    if self.room then
        self.room.guest_det_trig = nil
        self.room.det_trig = nil
    end
    if self.role == "host" and self.transport and self.transport:is_online() and self:is_room_link_alive() then
        self:broadcast_room_state()
    end
    self.overlay:show_toast("2P 队友离开了房间。", 3.5)
end

function MSG_HANDLERS.ROOM_REJOINED(self, msg)
    self.online_reconnecting_room = false
    self.online_reconnect_attempt = 0
    self._pending_lobby_reconnect = false
    self._pending_session_reconnect = false
    self.local_pid = tonumber(msg.pid) or self.local_pid
    self.role = (self.local_pid == 1) and "host" or "client"
    self.online_room_code = msg.code or self.online_room_code
    self.online_token = msg.token or self.online_token
    if self.role == "client" then self._det_trig_announced_key = nil end
    self.peer_connected = (msg.peer_connected == true)
    self.peer_ready = (msg.peer_ready == true)
    if self.peer_connected then self:clear_selftest_ui() end
    if msg.room then self.room = msg.room; ensure_room_defaults(self.room) end
    if self.role == "host" and msg.guest_name then self.peer_name = msg.guest_name
    elseif self.role == "client" and msg.host_name then self.peer_name = msg.host_name end
    self.view = "room"; self:set_focus(nil)
    self:save_session(self.online_room_code, self.local_pid, self.online_token)
    self.boot:log("[LOBBY] Auto-rejoined online room #%s as P%d (peer=%s)",
        tostring(self.online_room_code), self.local_pid, tostring(self.peer_connected))
    self.overlay:show_toast("公网房间 #" .. tostring(self.online_room_code) .. " 已自动重连恢复 √", 2.8)
end

function MSG_HANDLERS.ROOM_CLOSED(self, msg)
    self.online_reconnecting_room = false
    self.online_reconnect_attempt = 0
    self._pending_lobby_reconnect = false
    self._pending_session_reconnect = false
    self._pending_chain_stage = nil
    self._det_trig_announced_key = nil
    if self.room then
        self.room.guest_det_trig = nil
        self.room.det_trig = nil
    end
    stage_flow:reset()
    if self.chat then self.chat:reset() end
    self:clear_saved_session()
    if self.coop and self.coop:is_active() then self.coop:leave_match() end
    self.role = "none"
    self.peer_connected = false
    self.peer_mod_ver = nil
    self.peer_os = nil
    self.online_room_code = nil
    self.online_token = nil
    self.view = "home"
    self.sub_modal = nil
    self.open = true; self:set_focus(nil)
    self:refresh_online_rooms()
    self.overlay:show_toast("房间已关闭：" .. tostring(msg.reason or "房主退出"), 5)
end

function MSG_HANDLERS.RECONNECT_STATE(self, msg)
    if not msg.cfg then return end
    self._pending_session_reconnect = false
    self.local_pid = tonumber(msg.pid) or self.local_pid
    self.role = (self.local_pid == 1) and "host" or "client"
    self.peer_connected = true
    self.direct_auto_retry = nil
    if msg.direct then
        if self.last_direct_host and msg.match_id then
            self:save_direct_session(self.last_direct_host, self.last_direct_port or proto.DEFAULT_TCP_PORT, msg.match_id, msg.cfg.level_idx)
        end
        self.boot:log("[LOBBY] Received direct RECONNECT_STATE match_id=%s pid=%d target_turn=%s",
            tostring(msg.match_id), self.local_pid, tostring(msg.target_turn))
    else
        self.online_room_code = msg.code
        self.online_token = msg.token
        self:save_session(msg.code, self.local_pid, msg.token)
        self.boot:log("[LOBBY] Received RECONNECT_STATE room=%s pid=%d target_turn=%s",
            tostring(msg.code), self.local_pid, tostring(msg.target_turn))
    end
    if self.chat then self.chat:close_input(true) end
    self.open = false
    self.sub_modal = nil; self:set_focus(nil)
    self.coop:prepare_match(self.local_pid, msg.cfg, msg)
end

local function validate_direct_guest_compat(self, msg, require_version_fields)
    local my_fl = tostring(KR_FL_VERSION or "8.2.0")
    local my_hash = proto.compute_script_hash()
    local check_ver = require_version_fields or (msg.proto ~= nil) or (msg.fl_ver ~= nil)
    if check_ver and (msg.proto ~= proto.PROTOCOL_VER or msg.fl_ver ~= my_fl) then
        self.transport:send({
            t = "ERROR",
            msg = string.format("版本不匹配！房主 FL=%s 协议=%d，客机 FL=%s 协议=%s",
                my_fl, proto.PROTOCOL_VER, tostring(msg.fl_ver), tostring(msg.proto)),
        })
        self.overlay:show_toast("已拒绝客机：游戏或补丁版本不一致！", 4)
        return false
    end
    if msg.script_hash and msg.script_hash ~= my_hash then
        self.transport:send({
            t = "ERROR",
            msg = string.format("核心脚本哈希不一致！房主=%s 客机=%s", my_hash, tostring(msg.script_hash)),
        })
        self.overlay:show_toast("已拒绝客机：游戏核心脚本不一致！", 4)
        return false
    end
    if msg.tick_len and math.abs(msg.tick_len - (TICK_LENGTH or 1 / 60)) > 1e-4 then
        self.transport:send({ t = "ERROR", msg = "帧率设置不一致！请双方统一以 60 FPS 启动。" })
        return false
    end
    return true
end

local function accept_direct_guest_into_room(self, msg, fallback_from_reconnect)
    if self.room then
        self.room.guest_det_trig = nil
        self.room.det_trig = nil
    end
    self.peer_connected = false
    ensure_room_defaults(self.room)
    self.peer_connected = true
    self.peer_ready = true
    self.peer_name = tostring(msg.name or "2P 队友")
    self:clear_selftest_ui()
    self.transport:send({
        t = "WELCOME",
        pid = 2,
        room = self.room,
        mod_ver = proto.MOD_VERSION,
        os = proto.get_os_name(),
        fallback_from_reconnect = (fallback_from_reconnect == true) or nil,
    })
    self:broadcast_room_state()
    local ver_warn = record_peer_telemetry(self, msg, "direct_guest")
    if fallback_from_reconnect then
        self.boot:log("[LOBBY] Accepted reconnecting P2 seamlessly into host War Table (prev match ended)")
        if not ver_warn then
            self.overlay:show_toast("2P 队友重连上局（已结束），已自动同步接入当前战桌！", 3.5)
        end
    elseif not ver_warn then
        self.overlay:show_toast("2P 队友已加入局域网房间，可以开局了！", 2.2)
    end
end

function MSG_HANDLERS.HOT_RESUME_REQ(self, msg)
    if self.role ~= "host" or self.transport:is_online() then return end
    if self.lockstep and self.lockstep:handle_hot_resume_req(msg) then
        self.peer_connected = true
        self.peer_ready = true
        if autotest.on_hot_resumed then autotest:on_hot_resumed() end
    elseif not (self.coop and self.coop:is_active()) and self.view == "room" then
        -- Host crashed/restarted and is already waiting on the War Table: seamlessly pull P2 into
        -- the host's current lobby room instead of kicking P2 into a 180s disconnect loop!
        if validate_direct_guest_compat(self, msg, false) then
            accept_direct_guest_into_room(self, msg, true)
        else
            self.transport:drop_peer_socket("hot_resume_compat_mismatch", true)
        end
    else
        self.transport:send({ t = "ERROR", msg = "房主当前对局已结束或局号不匹配，无法热续传。" })
        self.transport:drop_peer_socket("hot_resume_mismatch", true)
    end
end

function MSG_HANDLERS.HOT_RESUME_OK(self, msg)
    if self.role ~= "client" or self.transport:is_online() then return end
    if self.lockstep and self.lockstep:handle_hot_resume_ok(msg) then
        self.peer_connected = true
        self.direct_auto_retry = nil
        if autotest.on_hot_resumed then autotest:on_hot_resumed() end
    end
end

function MSG_HANDLERS.COLD_RECONNECT(self, msg)
    if self.role ~= "host" or self.transport:is_online() then return end
    local my_hash = proto.compute_script_hash()
    if msg.script_hash and msg.script_hash ~= my_hash then
        self.transport:send({ t = "ERROR", msg = "重连失败：核心脚本哈希不一致！" })
        self.transport:drop_peer_socket("cold_reconnect_hash_mismatch", true)
        return
    end
    if self.lockstep and self.lockstep:handle_cold_reconnect_req(msg) then
        self.peer_connected = true
    elseif not (self.coop and self.coop:is_active()) and self.view == "room" then
        -- Host restarted and opened a fresh War Table room: accept P2 directly into the room!
        if validate_direct_guest_compat(self, msg, true) then
            accept_direct_guest_into_room(self, msg, true)
        else
            self.transport:drop_peer_socket("cold_reconnect_compat_mismatch", true)
        end
    else
        self.transport:send({ t = "ERROR", msg = "直连追帧重连失败：房主对局已结束或局号不匹配。" })
        self.transport:drop_peer_socket("cold_reconnect_reject", true)
    end
end

function MSG_HANDLERS.RETURN_LOBBY(self, msg)
    self:on_return_lobby(msg.pid, msg.room, msg)
end

function MSG_HANDLERS.HELLO(self, msg)
    if self.role ~= "host" or self.transport:is_online() then return end
    if self.coop and self.coop:is_active() then
        self.transport:send({ t = "ERROR", msg = "房主正在对局等待原队友重连，请稍候再试！" })
        self.transport:drop_peer_socket("busy_in_match", true)
        return
    end
    if not validate_direct_guest_compat(self, msg, true) then
        self.transport:drop_peer_socket("hello_compat_mismatch", true)
        return
    end
    accept_direct_guest_into_room(self, msg, false)
end

function MSG_HANDLERS.WELCOME(self, msg)
    if self.role ~= "client" then return end
    self._pending_session_reconnect = false
    self.direct_auto_retry = nil
    self.local_pid = tonumber(msg.pid) or 2
    if msg.fallback_from_reconnect and self.coop and self.coop:is_active() then
        self.coop:leave_match()
    end
    if not self.transport:is_online() then
        self:clear_saved_session()
    end
    self._det_trig_announced_key = nil
    if msg.room then self.room = msg.room; ensure_room_defaults(self.room) end
    self.peer_connected = true
    self.local_ready = true
    self.view = "room"
    self.sub_modal = nil
    self.open = true; self:set_focus(nil)
    self.clipboard_invite = nil
    self:clear_banner()
    local ver_warn = record_peer_telemetry(self, msg, "direct_host")
    if msg.fallback_from_reconnect then
        self.boot:log("[LOBBY] Reconnect seamlessly fell back into Host War Table (level=%s)",
            tostring(self.room and self.room.level_idx))
        if not ver_warn then
            self.overlay:show_toast("上局已结束，已自动为你同步并进入房主当前战桌！", 3.8)
        end
    elseif not ver_warn then
        self.overlay:show_toast("已加入局域网房间（你是 2P 红方）！", 2.0)
    end
end

function MSG_HANDLERS.ROOM_STATE(self, msg)
    local prev_lvl = self.room and self.room.level_idx
    if msg.room then self.room = msg.room; ensure_room_defaults(self.room) end
    if msg.peer_connected ~= nil then self.peer_connected = msg.peer_connected end
    if msg.peer_ready ~= nil then self.peer_ready = msg.peer_ready end
    if self.role == "host" and msg.guest_name then
        self.peer_name = msg.guest_name
    elseif self.role == "client" and msg.host_name then
        self.peer_name = msg.host_name
    end
    if prev_lvl and self.room and self.room.level_idx and prev_lvl ~= self.room.level_idx and self.view == "room" then
        if self.role == "host" then
            self:save_prefs()
            self.overlay:show_toast("2P 队友已切换关卡：" .. catalog.get_stage_label(self.room.level_idx), 2.5)
        elseif self.role == "client" then
            self.overlay:show_toast("房主已切换关卡：" .. catalog.get_stage_label(self.room.level_idx), 2.2)
        end
    end
end

function MSG_HANDLERS.SET_GUEST(self, msg)
    if self.role ~= "host" or self.transport:is_online() then return end
    ensure_room_defaults(self.room)
    if msg.ready ~= nil then self.peer_ready = msg.ready end
    if msg.hero_idx then
        local nh2 = catalog.sanitize_hero_idx(msg.hero_idx, self.room.heroes[2])
        if nh2 ~= self.room.heroes[2] then
            self.room.heroes[2] = nh2
            if self.room.hero_skills then self.room.hero_skills.p2 = { mode = "auto" } end
        end
    end
    if type(msg.room_patch) == "table" then
        lobby_input.apply_guest_patch(self, msg.room_patch)
    elseif type(msg.hero_skills_p2) == "table" then
        lobby_input.apply_guest_patch(self, { hero_skills_p2 = msg.hero_skills_p2 })
    end
    if msg.det_trig == 1 or msg.det_trig == true then
        lobby_input.apply_guest_patch(self, { det_trig = 1 })
    end
    if type(msg.reinf) == "string" and #msg.reinf > 0 then
        self.room.reinforcements[2] = loadout.normalize_reinf(msg.reinf)
    end
    local req_lvl = tonumber(msg.level_idx)
    if req_lvl then
        req_lvl = math.floor(req_lvl)
        if req_lvl >= 1 and req_lvl <= 999 and req_lvl ~= self.room.level_idx then
            self.room.level_idx = req_lvl
            self:save_prefs()
            self.overlay:show_toast("2P 队友已切换关卡：" .. catalog.get_stage_label(req_lvl), 2.5)
        end
    end
    self:broadcast_room_state()
end

function MSG_HANDLERS.MATCH_FLOW(self, msg)
    stage_flow:on_message(msg)
end

function MSG_HANDLERS.START_MATCH(self, msg)
    if not msg.cfg then return end
    local req_tl = tonumber(msg.cfg.tick_len)
    if req_tl and math.abs(req_tl - (1 / 60)) > 1e-4 then
        self.boot:log("[LOBBY] Host START_MATCH had non-60Hz tick_len=%.6f; forcing canonical 60Hz!", req_tl)
        msg.cfg.tick_len = 1 / 60
        if self.overlay then
            self.overlay:show_toast("检测到房主帧率步长异常，已自动锁定 60Hz 同步！", 3.5)
        end
    end
    self._pending_chain_stage = nil
    if self.room then
        if tonumber(msg.cfg.level_idx) then
            self.room.level_idx = math.floor(tonumber(msg.cfg.level_idx))
        end
        if tonumber(msg.cfg.level_mode) then
            self.room.level_mode = catalog.sanitize_level_mode(self.room.level_idx, msg.cfg.level_mode)
        end
        if msg.cfg.auto_next_stage ~= nil then
            self.room.auto_next_stage = (msg.cfg.auto_next_stage == true)
        end
    end
    self.boot:log("[LOBBY] Received START_MATCH (pid=%d, level=%d, seed=%d, match_id=%s)",
        self.local_pid, msg.cfg.level_idx or 0, msg.cfg.seed or 0, tostring(msg.cfg.match_id))
    if msg.code and self.online_token then
        self:save_session(msg.code, self.local_pid, self.online_token)
    elseif not self.transport:is_online() and self.local_pid == 2 and self.last_direct_host and msg.cfg.match_id then
        self:save_direct_session(self.last_direct_host, self.last_direct_port or proto.DEFAULT_TCP_PORT, msg.cfg.match_id, msg.cfg.level_idx)
    end
    if self.chat then self.chat:close_input(true) end
    self.open = false
    self.sub_modal = nil; self:set_focus(nil)
    self.coop:prepare_match(self.local_pid, msg.cfg)
end

function MSG_HANDLERS.ERROR(self, msg)
    self.boot:log("[LOBBY] Server/Host ERROR: %s", tostring(msg.msg))
    if self._pending_lobby_reconnect then
        self._pending_lobby_reconnect = false
        self:exit_dead_online_room("公网房间已失效（" .. tostring(msg.msg) .. "），已返回公网大厅，请重新建房或进房！")
        return
    end
    if self._pending_session_reconnect then
        self._pending_session_reconnect = false
        self:clear_saved_session()
        if not (self.coop and self.coop:is_active()) and self.view == "home" then
            self.role = "none"
            self.peer_connected = false
            self.online_room_code = nil
            self.online_token = nil
            if self.transport and not self.transport:is_online() then
                self.transport:close()
            end
        end
        self.overlay:show_toast("上次对局已失效（" .. tostring(msg.msg) .. "），已清理旧记录，请重新加入房主战桌！", 5.5)
        return
    end
    local emsg = tostring(msg.msg or "")
    if (emsg:find("版本", 1, true) or emsg:find("哈希", 1, true)) and self.set_banner then
        self:set_banner("version_mismatch", emsg, {
            { label = "一键检查更新", act = "check_update", style = "battle" },
        }, "error")
    end
    self.overlay:show_toast("提示：" .. emsg, 5)
end

function lobby:on_message(msg)
    if not msg or not msg.t then return end
    if self.lockstep and self.lockstep:on_message(msg) then
        if msg.t == "PEER_RECONNECTED" or (msg.t == "RECONNECT_DONE" and self.local_pid == 1 and not self.transport:is_online()) then
            self.peer_connected = true
            autotest:on_peer_reconnected()
        end
        return
    end
    local fn = MSG_HANDLERS[msg.t]
    if fn then fn(self, msg) end
end

function lobby:update(dt)
    updater:update(dt)
    local now = (love and love.timer and love.timer.getTime()) or os.clock()
    if self.lockstep and self.lockstep.update_timers then
        self.lockstep:update_timers(now)
    end
    lobby_net.tick_reconnect_timers(self, now)
    lobby_net.dispatch_transport_events(self, self.transport:poll(), now)
    if autotest:is_active() then
        autotest:update(self, dt)
    end
    if self.open and self.focused_field then
        local spec = lobby_prefs.FIELD_SPECS[self.focused_field]
        if (spec and spec.utf8) or (type(self.ime_text) == "string" and #self.ime_text > 0) then
            self._ime_poll_accum = (self._ime_poll_accum or 0) + (tonumber(dt) or 0)
            if self._ime_poll_accum >= 0.03 then
                self._ime_poll_accum = 0
                local res = ime_win.poll_candidates()
                local has_comp = (type(self.ime_text) == "string" and #self.ime_text > 0)
                    or (res and type(res.reading) == "string" and #res.reading > 0)
                self.ime_candidates = (res and (not res.native_shown) and has_comp) and res or nil
            end
        else
            self.ime_candidates = nil
        end
    end
end

-- === Delegated Input & Rendering Entrypoints ===

function lobby:handle_button(btn) return lobby_input.handle_button(self, btn) end
function lobby:textedited(text, start, length) return lobby_input.textedited(self, text, start, length) end
function lobby:textinput(t) return lobby_input.textinput(self, t) end
function lobby:keypressed(key) return lobby_input.keypressed(self, key) end
function lobby:mousepressed(x, y, button, istouch) return lobby_input.mousepressed(self, x, y, button, istouch) end
function lobby:mousereleased(x, y, button) return lobby_input.mousereleased(self, x, y, button) end
function lobby:draw() return lobby_draw.draw(self) end

return lobby
