-- KR-MP War-Table Room Defaults, Guest Patch Sync & Match Lifecycle Helpers
-- Extracted from lobby_ui.lua & lobby_input.lua as single source of truth (zero circular deps).
local proto = require("kr_mp.proto")
local catalog = require("kr_mp.catalog")
local loadout = require("kr_mp.coop_loadout")
local hero_skills = require("kr_mp.hero_skills")
local transport = require("kr_mp.transport")
local autotest = require("kr_mp.autotest")
local stage_flow = require("kr_mp.stage_flow")

local M = {}

M.LOCAL_DET_TRIG = 1
M.DELAY_TIERS = { 2, 3, 4, 6, 9, 12 }

M.DELAY_LABELS = {
    [2]  = "缓冲:局域网100ms",
    [3]  = "缓冲:低抖150ms",
    [4]  = "缓冲:樱花200ms",
    [6]  = "缓冲:抗抖300ms",
    [9]  = "缓冲:校园网500ms",
    [12] = "缓冲:极限600ms",
}

function M.normalize_delay_turns(v)
    local n = tonumber(v) or proto.INPUT_DELAY_TURNS
    if n >= 12 then return 12 end
    if n >= 9 then return 9 end
    if n >= 6 then return 6 end
    if n >= 4 then return 4 end
    if n >= 3 then return 3 end
    return 2
end

function M.next_delay_tier(v)
    local cur = M.normalize_delay_turns(v)
    for i = 1, #M.DELAY_TIERS do
        if M.DELAY_TIERS[i] == cur then
            return M.DELAY_TIERS[(i % #M.DELAY_TIERS) + 1]
        end
    end
    return M.DELAY_TIERS[1]
end

-- Map lobby delay tier into authoritative match turn cadence (10Hz macro-turns for 500ms/600ms weak-net tiers).
-- Standard 100ms-300ms tiers remain 100% untouched at 20Hz (turn_ticks = 3).
function M.resolve_match_timing(room_delay)
    local d = M.normalize_delay_turns(room_delay)
    if d >= 12 then
        return 6, 6, 2 -- 600ms buffer @ 10 pkt/s (extreme weak-net)
    elseif d >= 9 then
        return 6, 5, 1 -- 500ms buffer @ 10 pkt/s (campus Wi-Fi packet-saver)
    end
    return proto.TURN_TICKS, d, 0
end

function M.copy_array(t)
    local out = {}
    for i = 1, #(t or {}) do out[i] = t[i] end
    return out
end

local function unwrap_room(target)
    if type(target) == "table" and type(target.room) == "table" and target.level_idx == nil then
        return target.room, target
    end
    return target, nil
end

function M.get_level_mode(room)
    local r = unwrap_room(room)
    if type(r) ~= "table" then return 1 end
    local lvl = tonumber(r.level_idx) or catalog.DEFAULT_LEVEL or 101
    return catalog.sanitize_level_mode(lvl, r.level_mode)
end

function M.get_level_mode_label(room)
    local r = unwrap_room(room)
    local lvl = (type(r) == "table" and tonumber(r.level_idx)) or catalog.DEFAULT_LEVEL or 101
    local m = M.get_level_mode(r)
    return catalog.get_mode_label(lvl, m)
end

function M.cycle_level_mode(target, maybe_lobby)
    local r, lobby = unwrap_room(target)
    if maybe_lobby then lobby = maybe_lobby end
    if type(r) ~= "table" then return 1, "战役" end
    if not lobby then
        local loaded_lb = package.loaded["kr_mp.lobby_ui"]
        if type(loaded_lb) == "table" and loaded_lb.room == r then
            lobby = loaded_lb
        end
    end
    M.ensure_room_defaults(r)
    local modes = catalog.get_supported_modes(r.level_idx)
    if #modes <= 1 then
        r.level_mode = 1
        local lbl = (modes[1] and modes[1].label) or "战役"
        if lobby and lobby.overlay and lobby.overlay.show_toast then
            lobby.overlay:show_toast("当前关卡仅支持【" .. lbl .. "】模式。", 2.2)
        end
        return 1, lbl
    end
    local cur = M.get_level_mode(r)
    local cur_i = 1
    for i = 1, #modes do
        if modes[i].id == cur then
            cur_i = i
            break
        end
    end
    local nxt = modes[(cur_i % #modes) + 1]
    r.level_mode = nxt.id
    local lbl = nxt.label or catalog.get_mode_label(r.level_idx, nxt.id)
    if lobby then
        local msg = "已切换关卡模式：【" .. lbl .. "】"
        if lobby.role == "host" then
            if lobby.save_prefs then lobby:save_prefs() end
            if lobby.broadcast_room_state then lobby:broadcast_room_state() end
            if lobby.overlay and lobby.overlay.show_toast then lobby.overlay:show_toast(msg, 2.2) end
        elseif lobby.role == "client" then
            M.send_guest_room_patch(lobby, { level_mode = nxt.id }, msg)
        end
    end
    return nxt.id, lbl
end

function M.resolve_room_det_trig(lobby, r)
    if type(r) ~= "table" then return nil end
    if lobby and lobby.role == "host" and lobby.peer_connected == false then
        return nil
    end
    if r.det_trig == 1 or r.det_trig == true then
        return 1
    end
    if (r.host_det_trig == 1 or r.host_det_trig == true)
        and (r.guest_det_trig == 1 or r.guest_det_trig == true) then
        return 1
    end
    return nil
end

function M.announce_guest_det_trig(lobby)
    if type(lobby) ~= "table" or lobby.role ~= "client" or type(lobby.transport) ~= "table" then return false end
    if lobby._in_det_trig_announce or lobby._in_send_guest_update then return false end
    if type(lobby.transport.is_connected) ~= "function" then return false end
    if lobby.is_room_link_alive and not lobby:is_room_link_alive() then return false end
    if not lobby.transport:is_connected() then return false end
    local key = tostring(lobby.online_room_code or lobby.last_direct_host or "lan") .. ":" .. tostring(lobby.transport)
    if lobby._det_trig_announced_key == key then return false end
    lobby._det_trig_announced_key = key
    lobby._in_det_trig_announce = true
    local sent = false
    if type(lobby.transport.is_online) == "function" and lobby.transport:is_online() then
        if lobby.server_voice_ok == true then
            sent = transport.send_compat(lobby.transport, "patch", { det_trig = M.LOCAL_DET_TRIG }) == true
        end
    else
        sent = M.send_guest_update(lobby, { room_patch = { det_trig = M.LOCAL_DET_TRIG } }) == true
    end
    lobby._in_det_trig_announce = false
    if not sent then lobby._det_trig_announced_key = nil end
    return sent
end

function M.ensure_room_defaults(r)
    if not r then return end
    if not r.heroes then r.heroes = { catalog.DEFAULT_HERO_1 or 53, catalog.DEFAULT_HERO_2 or 54 } end
    r.heroes[1] = catalog.sanitize_hero_idx(r.heroes[1], catalog.DEFAULT_HERO_1 or 53)
    r.heroes[2] = catalog.sanitize_hero_idx(r.heroes[2], catalog.DEFAULT_HERO_2 or 54)
    if not r.towers or #r.towers == 0 then
        r.towers = M.copy_array(catalog.DEFAULT_TOWERS)
    end
    r.level_idx = tonumber(r.level_idx) or 101
    r.level_mode = catalog.sanitize_level_mode(r.level_idx, r.level_mode)
    local d = tonumber(r.level_difficulty) or 2
    if d < 1 or d > 4 then d = 2 end
    r.level_difficulty = math.floor(d)
    r.econ_mode = r.econ_mode or "independent"
    r.tower_mode = r.tower_mode or "owned"
    r.input_delay_turns = M.normalize_delay_turns(r.input_delay_turns)
    if r.auto_next_stage == nil then r.auto_next_stage = true end
    loadout.normalize_room_loadout(r)
    local loaded_lb = package.loaded["kr_mp.lobby_ui"]
    if type(loaded_lb) == "table" and loaded_lb.room == r then
        if loaded_lb.role == "host" then
            r.host_det_trig = M.LOCAL_DET_TRIG
            if not loaded_lb.peer_connected then
                r.guest_det_trig = nil
                r.det_trig = nil
            elseif r.guest_det_trig == 1 then
                r.det_trig = 1
            end
        elseif loaded_lb.role == "client" and r.host_det_trig == 1 and r.guest_det_trig ~= 1 and r.det_trig ~= 1 then
            M.announce_guest_det_trig(loaded_lb)
        end
    end
end

-- === Guest Configuration Sync (Native SET_GUEST + Legacy Online Compat Relay) ===

function M.send_guest_update(lobby, extra)
    if lobby.is_room_link_alive and not lobby:is_room_link_alive() then
        if lobby.overlay then lobby.overlay:show_toast("与房间连接已断开，请等待自动重连或退出重进！", 3.5) end
        return false
    end
    lobby._in_send_guest_update = true
    M.ensure_room_defaults(lobby.room)
    lobby._in_send_guest_update = false
    local pkt = {
        t = "SET_GUEST",
        hero_idx = lobby.room and lobby.room.heroes and lobby.room.heroes[2] or (catalog.DEFAULT_HERO_2 or 54),
        reinf = lobby.room and lobby.room.reinforcements and lobby.room.reinforcements[2] or loadout.DEFAULT_REINF,
        ready = lobby.local_ready,
        det_trig = M.LOCAL_DET_TRIG,
    }
    if extra and extra.level_idx then pkt.level_idx = extra.level_idx end
    if extra and extra.hero_skills_p2 then pkt.hero_skills_p2 = extra.hero_skills_p2 end
    if extra and extra.room_patch then pkt.room_patch = extra.room_patch end
    local ok = lobby.transport:send(pkt)
    if not ok and lobby.overlay then
        lobby.overlay:show_toast("同步房间设置失败：网络连接已中断！", 3.5)
    end
    return ok == true
end

function M.send_guest_room_patch(lobby, patch, toast_msg, extra_fields)
    if lobby.role ~= "client" then return false end
    if lobby.is_room_link_alive and not lobby:is_room_link_alive() then
        if lobby.overlay then lobby.overlay:show_toast("与房间连接已断开，改动未能同步！", 3.2) end
        return false
    end
    local sent = false
    if lobby.transport and lobby.transport:is_online() and lobby.server_guest_patch_ok ~= true then
        if lobby.server_voice_ok == true then
            sent = transport.send_compat(lobby.transport, "patch", patch)
        else
            if lobby.overlay then
                lobby.overlay:show_toast("当前公网中继服版本过旧，暂不支持同步该设置；请房主更新服务端或由房主修改！", 4.0)
            end
            return false
        end
    else
        local extra = { room_patch = patch }
        if type(extra_fields) == "table" then
            for k, v in pairs(extra_fields) do extra[k] = v end
        end
        sent = M.send_guest_update(lobby, extra)
    end
    if sent and toast_msg and lobby.overlay then
        lobby.overlay:show_toast(toast_msg, 2.4)
    end
    return sent == true
end

-- Apply whitelisted guest room_patch updates on Host (LAN/Sakura SET_GUEST & legacy online !PATCH: relay).
-- Everything EXCEPT Host-controlled Cataclysm (and P1 seat hero/reinf/skills) is freely configurable by 2P.
function M.apply_guest_patch(lobby, patch)
    if type(patch) ~= "table" or not lobby or not lobby.room then return false end
    M.ensure_room_defaults(lobby.room)
    local r = lobby.room
    local changed, pref_changed, toast = false, false, nil

    if patch.det_trig == 1 or patch.det_trig == true then
        if r.guest_det_trig ~= 1 or r.det_trig ~= 1 then
            r.host_det_trig = M.LOCAL_DET_TRIG
            r.guest_det_trig = 1
            r.det_trig = 1
            changed = true
        end
    end

    if type(patch.hero_skills_p2) == "table" then
        r.hero_skills.p2 = hero_skills.normalize_seat_config(patch.hero_skills_p2, r.heroes[2])
        changed, pref_changed = true, true
        local b = hero_skills.get_summary_badge(r.hero_skills, 2, r.heroes[2])
        toast = "2P 队友已调整英雄技能：" .. (b or "默认自动成长")
    end
    if tonumber(patch.level_idx) then
        local lv = math.floor(tonumber(patch.level_idx))
        if lv >= 1 and lv <= 999 and lv ~= r.level_idx then
            r.level_idx = lv
            r.level_mode = catalog.sanitize_level_mode(lv, r.level_mode)
            changed = true
            toast = "2P 队友已切换关卡：" .. catalog.get_stage_label(lv)
        end
    end
    if tonumber(patch.level_mode) then
        local lm = catalog.sanitize_level_mode(r.level_idx, tonumber(patch.level_mode))
        if lm ~= r.level_mode then
            r.level_mode = lm; changed = true
            toast = "2P 队友已切换模式：【" .. catalog.get_mode_label(r.level_idx, lm) .. "】"
        end
    end
    if tonumber(patch.level_difficulty) then
        local d = math.floor(tonumber(patch.level_difficulty))
        if d >= 1 and d <= 4 and d ~= r.level_difficulty then
            r.level_difficulty = d; changed = true
            local dn = { "休闲", "普通", "老兵", "不可能" }
            toast = "2P 队友已切换难度：" .. (dn[d] or tostring(d))
        end
    end
    if (patch.econ_mode == "independent" or patch.econ_mode == "shared") and patch.econ_mode ~= r.econ_mode then
        r.econ_mode = patch.econ_mode; changed = true
        toast = "2P 队友已切换军费：" .. (patch.econ_mode == "independent" and "独立 50/50" or "共享金库")
    end
    if (patch.tower_mode == "owned" or patch.tower_mode == "open") and patch.tower_mode ~= r.tower_mode then
        r.tower_mode = patch.tower_mode; changed = true
        toast = "2P 队友已切换塔权：" .. (patch.tower_mode == "owned" and "红蓝保护" or "自由共享")
    end
    if type(patch.auto_next_stage) == "boolean" and patch.auto_next_stage ~= (r.auto_next_stage ~= false) then
        r.auto_next_stage = patch.auto_next_stage; changed = true
        toast = "2P 队友已" .. (patch.auto_next_stage and "开启" or "关闭") .. "【自动下一关】"
    end
    if type(patch.max_tech) == "boolean" and patch.max_tech ~= (r.max_tech ~= false) then
        r.max_tech = patch.max_tech; changed = true
        toast = "2P 队友已切为：" .. (patch.max_tech and "全满级科技" or "跟随房主存档科技")
    end
    if type(patch.tower_era) == "string" then
        local ne = loadout.normalize_tower_era(patch.tower_era)
        if ne ~= loadout.normalize_tower_era(r.tower_era) then
            r.tower_era = ne; changed = true
            local info = loadout.get_tower_era_info(ne)
            toast = "2P 队友已切建塔菜单：" .. (info and info.name or ne)
        end
    end
    if tonumber(patch.input_delay_turns) then
        local nd = M.normalize_delay_turns(patch.input_delay_turns)
        if nd ~= M.normalize_delay_turns(r.input_delay_turns) then
            r.input_delay_turns = nd; changed = true
            toast = "2P 队友已调整缓冲：" .. (M.DELAY_LABELS[nd] or tostring(nd))
        end
    end
    if type(patch.towers) == "table" and #patch.towers >= 1 then
        local max_tid = catalog.MAX_TOWER_ID or 59
        local deck, seen = {}, {}
        for i = 1, math.min(#patch.towers, 12) do
            local tid = tonumber(patch.towers[i])
            if tid then
                tid = math.floor(tid)
                if tid >= 1 and tid <= max_tid and not seen[tid] then
                    seen[tid] = true
                    deck[#deck + 1] = tid
                end
            end
        end
        if #deck >= 1 then
            r.towers = deck; changed = true
            toast = string.format("2P 队友已更新防御塔盘 (%d/12)", #deck)
        end
    end

    if changed then
        if (pref_changed or toast ~= nil) and lobby.save_prefs then
            lobby:save_prefs()
        end
        if toast and lobby.overlay then lobby.overlay:show_toast(toast, 2.4) end
    end
    return changed
end

function M.apply_guest_stage(lobby, req_lvl)
    if lobby.role == "host" and lobby.view == "room" and not (lobby.coop and lobby.coop:is_active()) then
        local lvl = math.floor(tonumber(req_lvl) or 0)
        if lvl >= 1 and lvl <= 999 and lvl ~= lobby.room.level_idx then
            lobby.room.level_idx = lvl
            lobby.room.level_mode = catalog.sanitize_level_mode(lvl, lobby.room.level_mode)
            lobby:save_prefs()
            lobby:broadcast_room_state()
            lobby.overlay:show_toast("2P 队友已切换关卡：" .. catalog.get_stage_label(lvl), 2.5)
            return true
        end
    end
    return false
end

function M.try_handle_voice_relay(lobby, msg)
    local kind, payload = transport.decode_compat(msg)
    if kind == "stage" then
        if payload then M.apply_guest_stage(lobby, payload) end
        return true
    elseif kind == "patch" then
        if type(payload) == "table" and lobby.role == "host" and lobby.view == "room"
            and not (lobby.coop and lobby.coop:is_active()) then
            if M.apply_guest_patch(lobby, payload) then
                lobby:broadcast_room_state()
            end
        end
        return true
    end
    return false
end

-- === War-Table / Match Lifecycle Transitions ===

function M.return_to_lobby(self)
    if not self.transport or not self.transport:is_connected()
        or (self.lockstep and self.lockstep.phase == "DISCONNECTED") then
        self:leave_room()
        self.open = true
        return false
    end
    local sent = self.transport:send({ t = "RETURN_LOBBY", pid = self.local_pid })
    if not sent then
        self:leave_room()
        self.open = true
        return false
    end
    if not self.transport:is_online() then
        self:on_return_lobby(self.local_pid)
    end
    return true
end

function M.on_return_lobby(self, by_pid, room_data, msg)
    self.direct_auto_retry = nil
    self.online_match_auto_retry = nil
    self._pending_online_hot_resume = false
    self.online_reconnecting_room = false
    self._pending_lobby_reconnect = false
    if self.overlay then self.overlay.voice_panel_open = false end
    if self.role == "host" and self._pending_chain_stage then
        local pending = self._pending_chain_stage
        self._pending_chain_stage = nil
        if room_data then self.room = room_data; M.ensure_room_defaults(self.room) end
        self.room.level_idx = pending.level_idx
        self.room.level_mode = catalog.sanitize_level_mode(pending.level_idx, pending.level_mode or self.room.level_mode)
        M.ensure_room_defaults(self.room)
        local peer_ok = (msg == nil or msg.peer_connected == nil) and true or (msg.peer_connected == true)
        self.peer_connected = peer_ok
        self.local_ready = true
        self.peer_ready = peer_ok
        if self.chat then self.chat:close_input(true) end
        self.open = false
        self.sub_modal = nil
        if self.set_focus then self:set_focus(nil) end
        self:save_prefs()
        if peer_ok and self.clear_selftest_ui then self:clear_selftest_ui() end
        if peer_ok and self:is_room_link_alive() then
            self:broadcast_room_state()
            if self:host_start_match(true) then return end
        end
    end
    self._pending_chain_stage = nil
    stage_flow:reset()
    if self.coop and self.coop:is_active() then
        self.coop:leave_match()
    end
    if not self.transport:is_online() then
        self:clear_saved_session()
    end
    if room_data then
        self.room = room_data
        M.ensure_room_defaults(self.room)
    end
    if main and main.handler and main.handler.active_item then
        local ai = main.handler.active_item
        local nm = ai.item_name
        if ai == game or (nm ~= "slots" and nm ~= "splash" and not ai.is_transition) then
            main.handler.next_item_name = "slots"
            main.handler.next_item_args = {}
        end
    end
    local peer_ok = (msg == nil or msg.peer_connected == nil) and true or (msg.peer_connected == true)
    local rdy_ok = (msg and msg.peer_ready ~= nil) and (peer_ok and msg.peer_ready == true) or peer_ok
    self.peer_connected = peer_ok
    self.local_ready = true
    self.peer_ready = rdy_ok
    if peer_ok and self.clear_selftest_ui then
        self:clear_selftest_ui()
    end
    if not peer_ok and self.room then
        self.room.guest_det_trig = nil
        self.room.det_trig = nil
    end
    self.view = "room"
    self.sub_modal = nil
    self.open = true
    if self.set_focus then self:set_focus(nil) end
    if self.role == "host" and not self.transport:is_online() then
        self:broadcast_room_state()
    end
    self.boot:log("[LOBBY] Returned to War Table without disconnecting (by P%d, peer=%s)", tonumber(by_pid) or 0, tostring(peer_ok))
    self.overlay:show_toast(string.format("%dP 返回战桌（连接保持不断），可直接换关或再次出征！", tonumber(by_pid) or 0), 3.0)
end

function M.launch_chain_stage(self, target_level_idx, reason, requested_by_pid, target_level_mode)
    if self.role ~= "host" then return false end
    local target = math.floor(tonumber(target_level_idx) or 0)
    if target < 1 or target > 999 then return false end
    if self.transport:is_online() and not self:is_room_link_alive() then
        self.overlay:show_toast("与公网服务器连接已断开，无法切换关卡！", 3.5)
        return false
    end
    if not self.peer_connected then
        self.overlay:show_toast("2P 队友未在线，无法切换关卡！", 3.5)
        return false
    end
    M.ensure_room_defaults(self.room)
    local req_mode = tonumber(target_level_mode)
        or (self.coop and self.coop.cfg and tonumber(self.coop.cfg.level_mode))
        or self.room.level_mode or 1
    local safe_mode = catalog.sanitize_level_mode(target, req_mode)
    self.room.level_idx = target
    self.room.level_mode = safe_mode
    local label = catalog.get_stage_label(target)
    if safe_mode > 1 then
        label = label .. "【" .. catalog.get_mode_label(target, safe_mode) .. "】"
    end
    local prefix = (reason == "restart") and "正在原地重开：" or "正在自动进入下一关："
    if self.overlay then self.overlay:show_toast(prefix .. label, 2.5) end
    if self.transport:is_online() and self.server_direct_next_ok ~= true then
        self._pending_chain_stage = { level_idx = target, level_mode = safe_mode, reason = reason or "next" }
        self.boot:log("[LOBBY] Old online server -> silent chain bounce to level=%d mode=%d (reason=%s)", target, safe_mode, tostring(reason))
        local sent = self.transport:send({ t = "RETURN_LOBBY", pid = 1 })
        if not sent then self._pending_chain_stage = nil; return false end
        return true
    end
    self.boot:log("[LOBBY] Direct chaining to level=%d mode=%d (reason=%s, by=P%d, online=%s)",
        target, safe_mode, tostring(reason), tonumber(requested_by_pid) or 1, tostring(self.transport:is_online()))
    return self:host_start_match(true)
end

-- Read Jacobson/Karels smoothed SRTT & jitter from active transport backend, falling back cleanly to get_rtt_ms().
function M.get_smoothed_rtt(tr)
    local b = tr and tr.backend
    if b and (b.rtt_samples or 0) > 0 and b.srtt_ms ~= nil then
        return b.srtt_ms, b.rttvar_ms or 0, b.rtt_ms or b.srtt_ms, b.rtt_samples
    end
    local raw = (tr and tr.get_rtt_ms and tr:get_rtt_ms()) or 0
    return raw, 0, raw, (raw > 0) and 1 or 0
end

function M.host_start_match(self, is_chain)
    if self.role ~= "host" then return false end
    if self.transport:is_online() and not self:is_room_link_alive() then
        self.overlay:show_toast("与公网服务器连接已断开，无法发车！请等待自动重连或关闭重开房间。", 4.0)
        return false
    end
    if not self.peer_connected then
        self.overlay:show_toast("请等待 2P 队友加入后再开局！", 3)
        return false
    end
    M.ensure_room_defaults(self.room)
    if #self.room.towers < 1 then
        self.overlay:show_toast("请至少选择 1 座防御塔！", 3)
        return false
    end

    local seed = (os.time() % 900000) + 100000
    local match_id = string.format("%06d-%06d", os.time() % 1000000, math.random(100000, 999999))
    local slot_snap = self.coop:build_host_slot_snapshot(self.room.heroes, self.room.towers, self.room)
    local delay_turns = M.normalize_delay_turns(self.room.input_delay_turns)
    local user_floor_delay = delay_turns
    local srtt, rttvar, raw_rtt, samples = M.get_smoothed_rtt(self.transport)
    local measured_rtt = (samples > 0) and math.floor(srtt + 2.0 * rttvar + 0.5) or raw_rtt
    if not autotest:is_active() then
        if delay_turns < 9 and measured_rtt >= 220 then
            delay_turns = 9
            self.room.input_delay_turns = 9
            self.overlay:show_toast(string.format("检测到极高延迟 (%dms)，已自动启用【校园网500ms·省包】缓冲！", measured_rtt), 3.0)
        elseif delay_turns < 6 and measured_rtt >= 110 then
            delay_turns = 6
            self.room.input_delay_turns = 6
            self.overlay:show_toast(string.format("检测到较高延迟 (%dms)，已自动启用【抗抖300ms】缓冲！", measured_rtt), 2.8)
        elseif delay_turns < 4 and measured_rtt >= 25 then
            delay_turns = 4
            self.room.input_delay_turns = 4
            self.overlay:show_toast(string.format("检测到跨网延迟 (%dms)，已自动启用【樱花200ms】防卡顿缓冲！", measured_rtt), 2.8)
        end
    end
    local turn_ticks, match_delay_turns, weak_net = M.resolve_match_timing(delay_turns)
    local _, floor_match_delay = M.resolve_match_timing(user_floor_delay)
    if turn_ticks >= 6 and user_floor_delay < 9 then
        floor_match_delay = 2
    end
    local det_trig_on = M.resolve_room_det_trig(self, self.room)
    local cfg = {
        match_id = match_id,
        level_idx = self.room.level_idx,
        level_mode = M.get_level_mode(self.room),
        level_difficulty = self.room.level_difficulty or 2,
        seed = seed,
        tick_len = 1 / 60,
        det_trig = det_trig_on,
        turn_ticks = turn_ticks,
        input_delay_turns = match_delay_turns,
        floor_delay_turns = floor_match_delay,
        weak_net = weak_net,
        econ_mode = self.room.econ_mode,
        tower_mode = self.room.tower_mode,
        heroes = { self.room.heroes[1], self.room.heroes[2] },
        hero_skills = proto.deep_copy(self.room.hero_skills),
        towers = M.copy_array(self.room.towers),
        tower_era = loadout.normalize_tower_era(self.room.tower_era),
        cataclysm = self.room.cataclysm,
        reinforcements = { self.room.reinforcements[1], self.room.reinforcements[2] },
        max_tech = (self.room.max_tech ~= false),
        auto_next_stage = (self.room.auto_next_stage ~= false),
        slot_snapshot = slot_snap,
    }

    self.boot:log("[LOBBY] Host launching 2P Co-op match (online=%s, chain=%s, level=%d, seed=%d, tt=%d, delay=%d, weak=%d, econ=%s, tower=%s, deck=%d)",
        tostring(self.transport:is_online()), tostring(is_chain == true), cfg.level_idx, cfg.seed, cfg.turn_ticks, cfg.input_delay_turns, cfg.weak_net or 0, cfg.econ_mode, cfg.tower_mode, #cfg.towers)
    local sent_ok = self.transport:send({ t = "START_MATCH", cfg = cfg, direct_chain = (is_chain == true) })
    if not sent_ok then
        self.overlay:show_toast("发送开局指令失败：网络连接已断开！请等待重连或退出重开房间。", 4.0)
        return false
    end
    self:save_prefs()
    if self.clear_selftest_ui then self:clear_selftest_ui() end

    if not self.transport:is_online() then
        if self.chat then self.chat:close_input(true) end
        self.open = false
        self.sub_modal = nil
        if self.set_focus then self:set_focus(nil) end
        self.coop:prepare_match(1, cfg)
    end
    return true
end

function M.toggle_ready(self, force_ready)
    if self.view ~= "room" or self.role ~= "client" then return false end
    if not self:is_room_link_alive() then
        self.overlay:show_toast("与房间连接已断开，请等待自动重连或退出重新进房！", 3.5)
        return false
    end
    local next_state = (type(force_ready) == "boolean") and force_ready or (not self.local_ready)
    if self.local_ready == next_state then return self.local_ready end
    self.local_ready = next_state
    local sent_ok = self.transport:send({
        t = "SET_GUEST",
        ready = self.local_ready,
        hero_idx = self.room and self.room.heroes and self.room.heroes[2] or (catalog.DEFAULT_HERO_2 or 54),
        reinf = self.room and self.room.reinforcements and self.room.reinforcements[2] or loadout.DEFAULT_REINF,
        det_trig = M.LOCAL_DET_TRIG,
    })
    if not sent_ok then
        self.local_ready = not next_state
        self.overlay:show_toast("同步准备状态失败：网络连接已中断！", 3.5)
        return false
    end
    return self.local_ready
end

return M
