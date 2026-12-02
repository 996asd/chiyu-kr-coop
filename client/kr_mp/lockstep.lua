-- KR-MP Deterministic Lockstep Synchronization Engine (M1 LAN + M2 Online Relay & Fast-Forward Reconnect)
local proto = require("kr_mp.proto")
local commands = require("kr_mp.commands")
local state_hash = require("kr_mp.state_hash")
local prng = require("kr_mp.prng")
local ls_reconnect = require("kr_mp.lockstep_reconnect")
local win_util = require("kr_mp.win_util")

local lockstep = {
    boot = nil,
    transport = nil,
    coop = nil,
    overlay = nil,

    active = false,
    phase = "IDLE", -- "IDLE" | "LOADING" | "CATCHING_UP" | "WAIT_RECONNECT" | "RUNNING" | "PAUSED" | "DESYNC" | "DISCONNECTED"
    local_pid = 1,
    remote_pid = 2,

    turn_ticks = proto.TURN_TICKS,
    input_delay_turns = proto.INPUT_DELAY_TURNS,
    weak_net = 0,
    game_speed = 1, -- 1 or 2 (synchronized across both peers)

    current_turn = 0,
    next_send_turn = 0,
    turn_merged = {},     -- [turn] = true
    turns_received = {},  -- [turn] = { [1] = cmds, [2] = cmds }
    local_cmd_buf = {},
    local_seq = 0,

    waiting_for_peer = false,
    wait_start_ts = 0,
    _stall_ring = {},
    _last_auto_bump_ts = -999,

    local_loaded = false,
    remote_loaded = false,

    -- M2 / SakuraFrp Direct Dual-Tier Reconnect state
    match_id = nil,
    match_cfg = nil,
    history_nonempty = {},     -- [turn] = { c1 = cmds, c2 = cmds } for Direct Cold Reconnect
    highest_complete_turn = -1,
    peer_max_sent_turn = -1,
    pre_disconnect_phase = "RUNNING",
    reconnect_deadline = 0,
    direct_reconnect = false,
    hot_resume_count = 0,
    cold_reconnect_count = 0,
    reconnect_mode = false,
    blackbox_replay = false,
    blackbox_expected_hashes = nil,
    blackbox_matched = 0,
    blackbox_mismatches = 0,
    catchup_target_turn = 0,
    catchup_target_tick = 0,
    catchup_next_send = 0,
    reconnect_paused_after = false,

    -- Every-30-tick live checksum verification
    local_hashes = {},       -- [tick] = snap
    local_hash_diags = {},   -- [tick] = exact-tick compact entity digest (cleared on match)
    remote_hashes = {},      -- [tick] = hash_hex
    remote_hash_snaps = {},  -- [tick] = formatted snap string (when provided)
    pending_hash_tick = nil,
    pending_hash_hex = nil,
    pending_hash_snap = nil,
    sync_ok_count = 0,
    last_hash_hex = "--------",
    desync_info = nil,
    desync_diag_sent = false,
    hash_log_file = nil,
}

local deep_copy = proto.deep_copy

function lockstep:init(boot, transport, coop, overlay)
    self.boot = boot
    self.transport = transport
    self.coop = coop
    self.overlay = overlay
end

function lockstep:log(fmt, ...)
    if self.boot and self.boot.log then
        self.boot:log("[LOCKSTEP] " .. fmt, ...)
    end
end

function lockstep:is_active()
    return self.active
end

function lockstep:is_running()
    return self.active and self.phase == "RUNNING"
end

function lockstep:is_catching_up()
    return self.active and self.phase == "CATCHING_UP"
end

function lockstep:is_paused()
    return self.active and self.phase == "PAUSED"
end

function lockstep:get_delay_ms()
    return math.floor((self.input_delay_turns or proto.INPUT_DELAY_TURNS)
        * (self.turn_ticks or proto.TURN_TICKS) * (1000 / 60) + 0.5)
end

-- Weak-net / Campus Wi-Fi profile activates strictly at >= 450ms total input buffer (>= 27 ticks @ 60Hz)
function lockstep:is_weak_net()
    if not self.active then return false end
    return ((self.input_delay_turns or proto.INPUT_DELAY_TURNS)
        * (self.turn_ticks or proto.TURN_TICKS)) >= 27
end

function lockstep:close_hash_log()
    if self.hash_log_file then
        self.hash_log_file:flush()
        self.hash_log_file:close()
        self.hash_log_file = nil
    end
end

function lockstep:reset()
    if self.active and not self.blackbox_replay and self.boot and self.boot.diagnostics then
        self.boot.diagnostics:on_match_end(self.phase, self)
    end
    self:close_hash_log()
    self.active = false
    self.phase = "IDLE"
    self.weak_net = 0
    self.game_speed = 1
    self.current_turn = 0
    self.next_send_turn = 0
    self.turn_merged = {}
    self.turns_received = {}
    self.local_cmd_buf = {}
    self.local_seq = 0
    self.waiting_for_peer = false
    self.wait_start_ts = 0
    ls_reconnect.reset_pacing(self, proto.INPUT_DELAY_TURNS)
    self._just_online_hot_resumed = false
    self.local_loaded = false
    self.remote_loaded = false
    self.match_id = nil
    self.match_cfg = nil
    self.history_nonempty = {}
    self.highest_complete_turn = -1
    self.peer_max_sent_turn = -1
    self.pre_disconnect_phase = "RUNNING"
    self.reconnect_deadline = 0
    self.direct_reconnect = false
    self.hot_resume_count = 0
    self.cold_reconnect_count = 0
    self.reconnect_mode = false
    self.blackbox_replay = false
    self.explicit_hash_log = false
    self.blackbox_expected_hashes = nil
    self.blackbox_matched = 0
    self.blackbox_mismatches = 0
    self.catchup_target_turn = 0
    self.catchup_target_tick = 0
    self.catchup_next_send = 0
    self.reconnect_paused_after = false
    self.local_hashes = {}
    self.local_hash_diags = {}
    self.remote_hashes = {}
    self.remote_hash_snaps = {}
    self.pending_hash_tick = nil
    self.pending_hash_hex = nil
    self.pending_hash_snap = nil
    self.sync_ok_count = 0
    self.last_hash_hex = "--------"
    self.desync_info = nil
    self.desync_diag_sent = false
end

function lockstep:begin_loading(local_pid, cfg)
    self:reset()
    self.active = true
    self.phase = "LOADING"
    self.local_pid = local_pid
    self.remote_pid = (local_pid == 1) and 2 or 1
    self.turn_ticks = (cfg and cfg.turn_ticks) or proto.TURN_TICKS
    self.input_delay_turns = (cfg and cfg.input_delay_turns) or proto.INPUT_DELAY_TURNS
    self.weak_net = (cfg and tonumber(cfg.weak_net)) or 0
    ls_reconnect.reset_pacing(self, (cfg and cfg.floor_delay_turns) or self.input_delay_turns)
    self.game_speed = 1
    self.match_id = cfg and cfg.match_id or nil
    if local_pid == 1 and not (self.transport and self.transport:is_online()) and cfg then
        self.match_cfg = deep_copy(cfg)
    end

    -- Pre-seed initial empty turns 0 .. (input_delay_turns - 1) for both peers
    for t = 0, self.input_delay_turns - 1 do
        self.turns_received[t] = { [1] = {}, [2] = {} }
    end
    self.highest_complete_turn = self.input_delay_turns - 1
    self.peer_max_sent_turn = self.input_delay_turns - 1
    self.current_turn = 0
    self.next_send_turn = self.input_delay_turns

    -- Open per-player hash log for post-match verification & community bug-report collection
    local log_file = os.getenv("KR_MP_LOG_FILE")
    local base_dir = proto.get_writable_dir()
    local log_dir = (log_file and log_file:match("^(.*)[/\\][^/\\]+$")) or base_dir
    local default_hpath = log_file
        and proto.path_join(log_dir, string.format("mp_p%d_hashes.log", self.local_pid))
        or proto.path_join(base_dir, "kr_mp_hashes.log")
    local env_hpath = os.getenv("KR_MP_HASH_LOG_FILE")
    self.explicit_hash_log = (type(env_hpath) == "string" and #env_hpath > 0)
    local hpath = (self.explicit_hash_log and env_hpath) or default_hpath
    self.hash_log_file = win_util.open_writer_utf8(hpath, false)
    if self.hash_log_file then
        self.hash_log_file:write(string.format("# MP P%d seed=%d level=%d econ=%s tower=%s tick_length=%.12f\n",
            self.local_pid, cfg.seed or 0, cfg.level_idx or 0, tostring(cfg.econ_mode), tostring(cfg.tower_mode), TICK_LENGTH or 0))
        self.hash_log_file:flush()
    end

    self:log("Loading match as P%d (turn_ticks=%d, delay_turns=%d, seed=%d, online=%s)",
        self.local_pid, self.turn_ticks, self.input_delay_turns, cfg.seed or 0,
        tostring(self.transport and self.transport:is_online()))
    if self.boot and self.boot.diagnostics then
        local net_mode = (self.transport and self.transport:is_online()) and "online"
            or ((self.boot.lobby and self.boot.lobby.net_tab) or "lan")
        self.boot.diagnostics:on_match_start(local_pid, cfg, false, net_mode)
    end
end

function lockstep:begin_reconnect(local_pid, cfg, rc)
    return ls_reconnect.begin_reconnect(self, local_pid, cfg, rc)
end

function lockstep:on_local_loaded()
    if not self.active or self.phase ~= "LOADING" then return end
    if self.local_loaded then return end
    self.local_loaded = true

    if self.reconnect_mode then
        self.phase = "CATCHING_UP"
        self.waiting_for_peer = false
        if game and game.store then
            game.store.paused = false
        end
        self:log("Reconnect sim initialized (P%d). Fast-forwarding to tick %d...", self.local_pid, self.catchup_target_tick)
        if self.overlay then
            self.overlay:show_toast(string.format("断线重连中：正在高速追帧至第 %d 帧...", self.catchup_target_tick), 5.0)
        end
        return
    end

    self:log("Local sim initialized (P%d). Sending LOAD_DONE.", self.local_pid)
    self.transport:send({ t = "LOAD_DONE", pid = self.local_pid, match_id = self.match_id })
    self:try_start_running()
end

function lockstep:on_remote_loaded(pid)
    if not self.active or self.phase ~= "LOADING" then return end
    self.remote_loaded = true
    self:log("Remote peer P%d finished loading.", tonumber(pid) or self.remote_pid)
    self:try_start_running()
end

function lockstep:try_start_running()
    if self.phase ~= "LOADING" then return end
    -- In Online mode, the Go server is the authoritative load barrier and broadcasts BEGIN_SIM to both peers
    if self.transport and self.transport:is_online() then
        return
    end
    if self.local_pid == 1 and self.local_loaded and self.remote_loaded then
        self:log("Both peers loaded! Broadcasting BEGIN_SIM.")
        self.transport:send({ t = "BEGIN_SIM", match_id = self.match_id })
        self:start_running()
    end
end

function lockstep:start_running()
    if not self.active or self.phase ~= "LOADING" then return end
    self.phase = "RUNNING"
    self.waiting_for_peer = false
    if game and game.store then
        game.store.paused = false
    end
    self:log("LOCKSTEP RUNNING! (P%d)", self.local_pid)
    if self.boot and self.boot.diagnostics and self.boot.diagnostics.add_breadcrumb then
        self.boot.diagnostics:add_breadcrumb("flow", string.format("lockstep_running P%d", self.local_pid), 0)
    end
    if self.overlay then
        self.overlay:show_toast(string.format("双人合作开局！你是 %dP（%s）",
            self.local_pid, self.local_pid == 1 and "蓝方" or "红方"), 4.5)
    end
end

function lockstep:finish_catchup(tick, store)
    return ls_reconnect.finish_catchup(self, tick, store)
end

local IDEMPOTENT_OPS = {
    HERO_RALLY = true,
    TW_RALLY = true,
    REINF_RALLY = true,
    SEND_WAVE = true,
    TW_SELL = true,
    TW_UPGRADE = true,
}

local function is_same_idempotent_target(a, b)
    if not (a and b and a.op == b.op and IDEMPOTENT_OPS[a.op]) then
        return false
    end
    if a.op == "SEND_WAVE" then
        return true
    elseif a.op == "TW_UPGRADE" then
        return a.id == b.id and a.arg == b.arg
    elseif a.op == "REINF_RALLY" then
        if a.sid ~= nil or b.sid ~= nil then
            return a.sid == b.sid
        end
        return a.id == b.id
    end
    return a.id == b.id
end

function lockstep:queue_local_command(cmd)
    if not self.active then
        return false
    end
    if self.phase == "PAUSED" then
        if cmd and cmd.op ~= "MAP_PING" then
            if self.overlay then
                self.overlay:show_toast("对局已暂停，请先点击顶部「继续」或按空格恢复后再操作！", 2.0)
            end
            return false
        end
    elseif self.phase ~= "RUNNING" then
        return false
    end
    self.local_seq = self.local_seq + 1
    local c = deep_copy(cmd)
    c.player = self.local_pid
    c.seq = self.local_seq
    if c.wx then c.wx = commands.quantize(c.wx) end
    if c.wy then c.wy = commands.quantize(c.wy) end
    if IDEMPOTENT_OPS[c.op] then
        for i = #self.local_cmd_buf, 1, -1 do
            if is_same_idempotent_target(self.local_cmd_buf[i], c) then
                table.remove(self.local_cmd_buf, i)
                break
            end
        end
    end
    self.local_cmd_buf[#self.local_cmd_buf + 1] = c
    self:log("QUEUE LOCAL op=%s pid=%d seq=%d (for turn %d)",
        tostring(c.op), c.player, c.seq, self.next_send_turn)
    return true
end

function lockstep:request_toggle_pause()
    if not self.active then return end
    if self.phase == "RUNNING" then
        self:queue_local_command({ op = "SYNC_PAUSE" })
    elseif self.phase == "PAUSED" then
        self.transport:send({ t = "SYNC_RESUME", pid = self.local_pid })
        self:on_sync_resume(self.local_pid)
    end
end

function lockstep:request_toggle_speed()
    if not self.active then return end
    if self.phase ~= "RUNNING" and self.phase ~= "PAUSED" then return end
    local new_speed = (self.game_speed == 1) and 2 or 1
    self.transport:send({ t = "SYNC_SPEED", pid = self.local_pid, speed = new_speed })
    if not (self.transport and self.transport:is_online()) then
        self:on_sync_speed(new_speed, self.local_pid)
    end
end

function lockstep:on_sync_speed(speed, by_pid)
    local spd = (tonumber(speed) == 2) and 2 or 1
    self.game_speed = spd
    self:log("Match speed set to %dx by P%d", spd, tonumber(by_pid) or 0)
    if self.boot and self.boot.diagnostics and self.boot.diagnostics.add_breadcrumb then
        self.boot.diagnostics:add_breadcrumb("sync", string.format("speed=%dx by P%d", spd, tonumber(by_pid) or 0),
            (game and game.store and game.store.tick) or 0)
    end
    if self.overlay then
        if spd == 2 and self:is_weak_net() then
            self.overlay:show_toast(string.format("同步倍速已切换为 2x（由 %dP 触发 · 弱网档开 2x 易加重卡顿，建议保持 1x）", tonumber(by_pid) or 0), 3.6)
        else
            self.overlay:show_toast(string.format("同步倍速已切换为 %dx（由 %dP 触发）", spd, tonumber(by_pid) or 0), 2.5)
        end
    end
end

function lockstep:on_sync_pause_exec(by_pid)
    if not self.active then return end
    -- Never freeze during historical fast-forward catch-up
    if self.phase == "CATCHING_UP" then return end
    if self.phase ~= "RUNNING" then return end
    self.phase = "PAUSED"
    if game and game.store then
        game.store.paused = true
    end
    self:log("Match PAUSED by P%d at tick %d", tonumber(by_pid) or 0, (game and game.store and game.store.tick) or 0)
    if self.overlay then
        self.overlay:show_toast(string.format("对局已暂停（由 %dP 触发，点击“继续对局”恢复）", tonumber(by_pid) or 0), 4)
    end
end

function lockstep:on_sync_resume(by_pid)
    if not self.active or self.phase ~= "PAUSED" then return end
    self.phase = "RUNNING"
    if game and game.store then
        game.store.paused = false
    end
    self:log("Match RESUMED by P%d", tonumber(by_pid) or 0)
    if self.overlay then
        self.overlay:show_toast(string.format("对局已恢复（由 %dP 触发）", tonumber(by_pid) or 0), 2.5)
    end
end

function lockstep:record_turn(turn_id, pid, cmds)
    if turn_id == nil or pid == nil then return end
    local bucket = self.turns_received[turn_id]
    if not bucket then
        bucket = {}
        self.turns_received[turn_id] = bucket
    end
    -- Preserve first canonical turn submission for determinism
    if bucket[pid] == nil then
        bucket[pid] = cmds or {}
    end
    if pid == self.remote_pid and turn_id > self.peer_max_sent_turn then
        self.peer_max_sent_turn = turn_id
    end
    while true do
        local nxt = self.highest_complete_turn + 1
        local b = self.turns_received[nxt]
        if b and b[1] ~= nil and b[2] ~= nil then
            self.highest_complete_turn = nxt
            if (type(b[1]) == "table" and #b[1] > 0) or (type(b[2]) == "table" and #b[2] > 0) then
                self.history_nonempty[nxt] = { c1 = deep_copy(b[1]), c2 = deep_copy(b[2]) }
            end
        else
            break
        end
    end
end

function lockstep:request_cycle_delay()
    if not self.active or self.local_pid ~= 1 then
        if self.overlay and self.local_pid ~= 1 then
            self.overlay:show_toast("仅 1P 房主可在局内切换输入缓冲档位。", 2.0)
        end
        return false
    end
    if self.phase ~= "RUNNING" then return false end
    local nxt = ls_reconnect.next_delay_turns(self.input_delay_turns, self.turn_ticks, false)
    return self:queue_local_command({ op = "SYNC_DELAY", delay = nxt })
end

function lockstep:on_sync_delay_exec(delay_turns, by_pid, is_auto)
    if not self.active then return end
    local prev_d = self.input_delay_turns or proto.INPUT_DELAY_TURNS
    local d = ls_reconnect.clamp_delay_turns(delay_turns, self.turn_ticks)
    self.input_delay_turns = d
    if not is_auto then
        self._min_auto_delay_turns = d
    end
    local ms = self:get_delay_ms()
    local tk = (game and game.store and game.store.tick) or 0
    self:log("Live input_delay_turns changed to %d (%dms, weak=%s, auto=%s) by P%d at tick %d",
        d, ms, tostring(self:is_weak_net()), tostring(is_auto == true), tonumber(by_pid) or 0, tk)
    if self.boot and self.boot.diagnostics and self.boot.diagnostics.add_breadcrumb then
        self.boot.diagnostics:add_breadcrumb("sync",
            string.format("delay=%d (%dms%s) by P%d", d, ms, is_auto and " auto" or "", tonumber(by_pid) or 0), tk)
    end
    if self.phase ~= "CATCHING_UP" and self.overlay then
        local msg
        if is_auto and d < prev_d then
            msg = string.format("网络已恢复平稳，自动降档至 %dms（%d 回合 · 操作更跟手）", ms, d)
        elseif is_auto then
            msg = string.format("检测到连续网络波动，已自动升档至 %dms（%d 回合 · 防卡顿保护）", ms, d)
        elseif self:is_weak_net() then
            msg = string.format("输入缓冲已热切为 %dms（%d 回合 · 弱网省包与 22s 保活已启用）", ms, d)
        else
            msg = string.format("输入缓冲已热切为 %dms（%d 回合 · 晚高峰防卡顿）", ms, d)
        end
        self.overlay:show_toast(msg, 3.0)
    end
end

-- === Reconnect, Hot-Resume & Grace Timer Methods (delegated to lockstep_reconnect.lua) ===

function lockstep:get_first_missing_remote_turn() return ls_reconnect.get_first_missing_remote_turn(self) end
function lockstep:collect_local_turns_since(from_turn) return ls_reconnect.collect_local_turns_since(self, from_turn) end
function lockstep:build_hot_resume_req() return ls_reconnect.build_hot_resume_req(self) end
function lockstep:build_online_hot_resume_req(sess) return ls_reconnect.build_online_hot_resume_req(self, sess) end
function lockstep:handle_hot_resume_req(msg) return ls_reconnect.handle_hot_resume_req(self, msg) end
function lockstep:handle_hot_resume_ok(msg) return ls_reconnect.handle_hot_resume_ok(self, msg) end
function lockstep:handle_online_hot_resume_state(msg) return ls_reconnect.handle_online_hot_resume_state(self, msg) end
function lockstep:handle_cold_reconnect_req(msg) return ls_reconnect.handle_cold_reconnect_req(self, msg) end
function lockstep:handle_direct_reconnect_done(msg) return ls_reconnect.handle_direct_reconnect_done(self, msg) end
function lockstep:feed_rtt_sample(rtt_ms, now) return ls_reconnect.feed_rtt_sample(self, rtt_ms, now) end
function lockstep:get_reconnect_remaining() return ls_reconnect.get_reconnect_remaining(self) end
function lockstep:update_timers(now) return ls_reconnect.update_timers(self, now) end

function lockstep:send_next_turn()
    local turn_id = self.next_send_turn
    self.next_send_turn = turn_id + 1

    local cmds = self.local_cmd_buf
    self.local_cmd_buf = {}

    self:record_turn(turn_id, self.local_pid, cmds)

    local weak = self:is_weak_net()
    local pkt = {
        t = "TURN",
        turn = turn_id,
        pid = self.local_pid,
    }
    -- Compact weak-net TURN: omit empty cmds & verbose hs text (receiver defaults cmds={} and full DESYNC_DIAG still fires on mismatch)
    if not weak or #cmds > 0 then
        pkt.cmds = cmds
    end
    if self.pending_hash_tick and self.pending_hash_hex then
        pkt.ht = self.pending_hash_tick
        pkt.hh = self.pending_hash_hex
        if self.pending_hash_snap and not weak then
            pkt.hs = self.pending_hash_snap
        end
        self.pending_hash_tick = nil
        self.pending_hash_hex = nil
        self.pending_hash_snap = nil
    end
    self.transport:send(pkt)
end

local MSG_HANDLERS = {}

function MSG_HANDLERS.LOAD_DONE(self, msg)
    if msg.match_id and self.match_id and msg.match_id ~= self.match_id then
        return true
    end
    self:on_remote_loaded(msg.pid)
    return true
end

function MSG_HANDLERS.BEGIN_SIM(self, msg)
    if msg.match_id and self.match_id and msg.match_id ~= self.match_id then
        return true
    end
    self:start_running()
    return true
end

function MSG_HANDLERS.SYNC_RESUME(self, msg)
    if self.phase ~= "LOADING" then self:on_sync_resume(msg.pid) end
    return true
end

function MSG_HANDLERS.SYNC_SPEED(self, msg)
    if self.phase ~= "LOADING" then self:on_sync_speed(msg.speed, msg.pid) end
    return true
end

function MSG_HANDLERS.PEER_DISCONNECTED(self, msg)
    self:on_peer_disconnected("peer_dropped", msg.can_reconnect == true, msg.timeout)
    return true
end

function MSG_HANDLERS.PEER_RECONNECTING(self, msg)
    self:log("Peer P%d reconnecting & fast-forwarding (target_turn=%s)...",
        tonumber(msg.pid) or self.remote_pid, tostring(msg.target_turn))
    if self.overlay then
        self.overlay:show_toast(string.format("%dP 队友正在高速追帧重连中...", tonumber(msg.pid) or self.remote_pid), 8)
    end
    return true
end

function MSG_HANDLERS.RECONNECT_STATE(self, msg)
    if msg.hot_resume == true then
        return ls_reconnect.handle_online_hot_resume_state(self, msg)
    end
    return false
end

function MSG_HANDLERS.PEER_RECONNECTED(self, msg)
    self.game_speed = (tonumber(msg.game_speed) == 2) and 2 or 1
    self.reconnect_deadline = 0
    self.direct_reconnect = false
    if msg.paused then
        self.phase = "PAUSED"
        if game and game.store then game.store.paused = true end
    else
        self.phase = "RUNNING"
        if game and game.store then game.store.paused = false end
    end
    self.waiting_for_peer = false
    if msg.hot_resume == true then
        local already_resumed = self._just_online_hot_resumed
        self._just_online_hot_resumed = false
        if not already_resumed then
            self.hot_resume_count = (self.hot_resume_count or 0) + 1
            self:log("PEER_RECONNECTED (hot_resume)! Resuming live 60Hz lockstep (phase=%s speed=%dx)", self.phase, self.game_speed)
            if self.overlay then
                self.overlay:show_toast(string.format("%dP 公网无感热续传成功（0 读条），恢复实时联机！", tonumber(msg.pid) or 0), 3.5)
            end
        end
        return true
    end
    self._just_online_hot_resumed = false
    self.cold_reconnect_count = self.cold_reconnect_count + 1
    self:log("PEER_RECONNECTED! Resuming live 60Hz lockstep (phase=%s speed=%dx)", self.phase, self.game_speed)
    if self.overlay then
        self.overlay:show_toast(string.format("%dP 重连追帧成功，恢复实时联机！", tonumber(msg.pid) or 0), 4.5)
    end
    return true
end

function MSG_HANDLERS.RECONNECT_DONE(self, msg)
    if self.local_pid == 1 and not (self.transport and self.transport:is_online()) then
        return self:handle_direct_reconnect_done(msg)
    end
    return false
end

function MSG_HANDLERS.VOICE(self, msg)
    if msg.l == -1 and type(msg.d) == "string" then
        local ok_d, cd = pcall(require, "kr_mp.coop_draw")
        if ok_d and cd and cd.try_handle_gold_req_msg
            and cd.try_handle_gold_req_msg(msg, self.coop, self.overlay) then
            return true
        end
    end
    return false
end

function MSG_HANDLERS.GOLD_REQ(self, msg)
    local ok_d, cd = pcall(require, "kr_mp.coop_draw")
    if ok_d and cd and cd.try_handle_gold_req_msg then
        return cd.try_handle_gold_req_msg(msg, self.coop, self.overlay) == true
    end
    return false
end

function MSG_HANDLERS.TURN(self, msg)
    if self.phase == "LOADING" then return true end
    local turn_id = tonumber(msg.turn)
    local pid = tonumber(msg.pid)
    if turn_id ~= nil and pid ~= nil then
        self:record_turn(turn_id, pid, msg.cmds or {})
        if msg.ht and msg.hh then
            self:on_remote_hash(tonumber(msg.ht), tostring(msg.hh), msg.hs)
        end
    end
    return true
end

function MSG_HANDLERS.DESYNC_DIAG(self, msg)
    if self.phase == "LOADING" then return true end
    local rtick = tonumber(msg.tick)
    local rpid = tonumber(msg.pid) or self.remote_pid
    self:log("  REMOTE DIAG (P%s tick=%s): %s", tostring(rpid), tostring(rtick or "?"), tostring(msg.snap or ""))
    if type(msg.sub) == "table" then
        self:log("  REMOTE SUB : %s", state_hash.format_sub(msg.sub))
    end
    if msg.ents and msg.ents ~= "" then
        self:log("  REMOTE ENTS: %s", tostring(msg.ents))
    end
    if self.boot and self.boot.diagnostics then
        self.boot.diagnostics:on_desync({
            tick = rtick,
            remote_hash = msg.hash,
            remote_snap = msg.snap,
            remote_ents = msg.ents,
            remote_sub = type(msg.sub) == "table" and msg.sub or nil,
            detected_by = "peer",
        }, self)
    end
    if self.phase ~= "DESYNC" then
        self.phase = "DESYNC"
        local st = game and game.store
        if st then st.paused = true end
        local loc_snap = (rtick and self.local_hashes[rtick]) or (st and state_hash.compute(st, prng, self.coop))
        local loc_line = loc_snap and state_hash.format_line(loc_snap) or ""
        local ents_summary = (rtick and self.local_hash_diags[rtick]) or (st and state_hash.build_diag_summary(st, 24) or "")
        local loc_hex = loc_snap and loc_snap.hash or tostring(self.last_hash_hex)
        local loc_sub = loc_snap and loc_snap.sub or nil
        self.desync_info = {
            tick = rtick or (st and st.tick) or 0,
            local_hash = loc_hex,
            remote_hash = tostring(msg.hash or "?"),
            snap = loc_snap,
            remote_snap = msg.snap,
        }
        self:close_hash_log()
        self:log("!!! MP DESYNC REPORTED BY PEER AT TICK %s !!! local=%s", tostring(rtick or "?"), loc_hex)
        if loc_line ~= "" then self:log("  LOCAL  SNAP: %s", loc_line) end
        if loc_sub then self:log("  LOCAL  SUB : %s", state_hash.format_sub(loc_sub)) end
        if ents_summary ~= "" then self:log("  LOCAL  ENTS: %s", ents_summary) end
        if self.boot and self.boot.diagnostics then
            self.boot.diagnostics:on_desync({
                tick = rtick or (st and st.tick) or 0,
                local_hash = loc_hex,
                remote_hash = tostring(msg.hash or "?"),
                local_snap = loc_line,
                remote_snap = msg.snap,
                local_ents = ents_summary,
                remote_ents = msg.ents,
                local_sub = loc_sub,
                remote_sub = type(msg.sub) == "table" and msg.sub or nil,
                detected_by = "peer",
            }, self)
        end
        if not self.desync_diag_sent and self.transport and self.transport:is_connected() then
            self.desync_diag_sent = true
            pcall(self.transport.send, self.transport, {
                t = "DESYNC_DIAG",
                pid = self.local_pid,
                tick = rtick or (st and st.tick) or 0,
                hash = loc_hex,
                snap = loc_line,
                ents = ents_summary,
                sub = loc_sub,
            })
        end
        if self.overlay then
            self.overlay:show_toast(string.format("画面同步异常（第 %s 帧，队友先检出）· 已暂停保护，请双方点「退出」重开", tostring(rtick or "?")), 20)
        end
    end
    return true
end

function lockstep:on_message(msg)
    if not self.active or not msg then return false end
    local handler = MSG_HANDLERS[msg.t]
    if handler then return handler(self, msg) end
    return false
end

function lockstep:on_peer_disconnected(reason, can_reconnect, timeout_sec, is_direct, is_online_self_drop)
    return ls_reconnect.on_peer_disconnected(self, reason, can_reconnect, timeout_sec, is_direct, is_online_self_drop)
end

function lockstep:merge_turn_into_commands(turn_id)
    if self.turn_merged[turn_id] then return end
    self.turn_merged[turn_id] = true

    local bucket = self.turns_received[turn_id]
    if not bucket then return end
    local exec_tick = turn_id * self.turn_ticks + 1

    -- Strictly deterministic merge order: P1 commands first, then P2 commands
    for pid = 1, 2 do
        local list = bucket[pid]
        if list then
            for i = 1, #list do
                local c = deep_copy(list[i])
                c.player = pid
                commands:enqueue(exec_tick, c)
            end
        end
    end

    -- Keep 32-turn sliding window (expanded to 96 turns in weak-net mode) so in-flight turns survive hot-resume
    local keep_win = self:is_weak_net() and 96 or 32
    local old = turn_id - keep_win
    if old >= 0 then
        self.turns_received[old] = nil
        self.turn_merged[old] = nil
    end
end

-- Called by sim.update before executing tick `next_tick` (= store.tick + 1)
function lockstep:can_step_tick(next_tick)
    if not self.active then return true end
    if self.phase ~= "RUNNING" and self.phase ~= "CATCHING_UP" then return false end

    local turn_id = math.floor((next_tick - 1) / self.turn_ticks)
    local is_turn_start = ((next_tick - 1) % self.turn_ticks == 0)

    if is_turn_start then
        local bucket = self.turns_received[turn_id]
        if not bucket or bucket[1] == nil or bucket[2] == nil then
            if not self.waiting_for_peer then
                local now_t = love.timer and love.timer.getTime() or 0
                self.waiting_for_peer = true
                self.wait_start_ts = now_t
                if self.boot and self.boot.diagnostics and self.boot.diagnostics.begin_net_stall then
                    self.boot.diagnostics:begin_net_stall(now_t, next_tick)
                end
            end
            return false
        end
        if self.waiting_for_peer then
            self.waiting_for_peer = false
            local now_t = love and love.timer and love.timer.getTime and love.timer.getTime() or 0
            local stall_ms = (self.wait_start_ts or 0) > 0 and math.max(0, (now_t - self.wait_start_ts) * 1000) or 0
            if self.boot and self.boot.diagnostics and self.boot.diagnostics.end_net_stall then
                self.boot.diagnostics:end_net_stall(now_t, next_tick)
            end
            ls_reconnect.on_net_stall_ended(self, now_t, stall_ms)
        end
        self.current_turn = turn_id
        self:merge_turn_into_commands(turn_id)
    end
    return true
end

-- Called inside sim:do_tick() right after all systems ran (while store.player_gold is still canonical!)
function lockstep:on_tick_end(store)
    if not self.active then return end
    local tick = store.tick or 0

    -- 1. Every 30 ticks compute deterministic checksum & schedule transmission to peer.
    -- Skip redundant intermediate hashes during normal headless catch-up (computed once at finish_catchup)
    -- while preserving full 30-tick verification for offline blackbox replay & KR_MP_HASH_LOG_FILE captures.
    local is_headless_catchup = (self.phase == "CATCHING_UP" and not self.blackbox_replay and not self.explicit_hash_log)
    if tick > 0 and tick % 30 == 0 and not is_headless_catchup then
        local snap = state_hash.compute(store, prng, self.coop)
        self.last_hash_hex = snap.hash
        self.local_hashes[tick] = snap
        self.local_hash_diags[tick] = state_hash.build_diag_summary(store, 24)
        local stale_cutoff = tick - 300
        if stale_cutoff > 0 then
            for dtick in pairs(self.local_hash_diags) do
                if type(dtick) == "number" and dtick <= stale_cutoff then
                    self.local_hash_diags[dtick] = nil
                end
            end
        end
        self.pending_hash_tick = tick
        self.pending_hash_hex = snap.hash
        self.pending_hash_snap = state_hash.format_line(snap)
        if self.boot and self.boot.diagnostics and not self.blackbox_replay then
            self.boot.diagnostics:on_hash_checkpoint(snap, self.pending_hash_snap)
        end
        if self.blackbox_replay and self.blackbox_expected_hashes and self.blackbox_expected_hashes[tick] then
            local exp_h = self.blackbox_expected_hashes[tick]
            if snap.hash == exp_h then
                self.blackbox_matched = (self.blackbox_matched or 0) + 1
            else
                self.blackbox_mismatches = (self.blackbox_mismatches or 0) + 1
                self:log("!!! BLACKBOX HASH DIFF AT TICK %d !!! replay=%s report=%s", tick, snap.hash, exp_h)
                self:log("  REPLAY SNAP: %s", self.pending_hash_snap)
                self:log("  REPLAY ENTS: %s", tostring(self.local_hash_diags[tick] or ""))
                if os.getenv("KR_MP_TRACE_ENTITIES") == "1" and store and store.entities then
                    local nc_list = {}
                    for eid, ee in pairs(store.entities) do
                        if type(eid) == "number" and eid < 100000000 and ee and not ee._kr_mp_local then
                            local is_c = ee.enemy or ee.soldier or ee.hero or ee.tower or ee.bullet or ee.modifier or ee.health
                            if not is_c and not ee.particle_system then
                                nc_list[#nc_list + 1] = { id = eid, e = ee }
                            end
                        end
                    end
                    table.sort(nc_list, function(a, b) return a.id < b.id end)
                    local parts = {}
                    for i = 1, #nc_list do
                        local item = nc_list[i]
                        local ee = item.e
                        if item.id > 200 or ee.timed or ee.tween or ee.aura or ee.main_script then
                            parts[#parts + 1] = string.format("#%d:%s(t=%s,tw=%s,a=%s,ms=%s)",
                                item.id, tostring(ee.template_name),
                                ee.timed and "1" or "0", ee.tween and "1" or "0",
                                ee.aura and "1" or "0", ee.main_script and "1" or "0")
                        end
                    end
                    self:log("  REPLAY NC_ALL (%d total, %d dynamic): %s", #nc_list, #parts, table.concat(parts, " "))
                end
            end
        end

        if self.hash_log_file then
            self.hash_log_file:write(self.pending_hash_snap .. "\n")
            if tick % 300 == 0 then
                self.hash_log_file:flush()
            end
        end

        if self.remote_hashes[tick] then
            self:verify_hash_pair(tick)
        end
    end

    -- 2. At the end of each turn boundary, either finish catch-up or maintain dynamic lookahead window
    if tick > 0 and tick % self.turn_ticks == 0 then
        if self.phase == "CATCHING_UP" then
            if tick >= self.catchup_target_tick then
                self:finish_catchup(tick, store)
            end
        elseif self.phase == "RUNNING" then
            local completed_turn = math.floor(tick / self.turn_ticks) - 1
            local want_through = completed_turn + self.input_delay_turns
            while self.next_send_turn <= want_through do
                self:send_next_turn()
            end
        end
    end
end

function lockstep:on_remote_hash(tick, remote_hex, remote_snap)
    if not tick or not remote_hex then return end
    self.remote_hashes[tick] = remote_hex
    if type(remote_snap) == "string" and remote_snap ~= "" then
        self.remote_hash_snaps[tick] = remote_snap
    end
    if self.local_hashes[tick] then
        self:verify_hash_pair(tick)
    end
end

function lockstep:verify_hash_pair(tick)
    local loc = self.local_hashes[tick]
    local rem = self.remote_hashes[tick]
    if not loc or not rem then return end

    if loc.hash == rem then
        self.sync_ok_count = self.sync_ok_count + 1
        self.local_hashes[tick] = nil
        self.local_hash_diags[tick] = nil
        self.remote_hashes[tick] = nil
        self.remote_hash_snaps[tick] = nil
    else
        self.phase = "DESYNC"
        local loc_line = state_hash.format_line(loc)
        local rem_line = self.remote_hash_snaps[tick]
        self.desync_info = { tick = tick, local_hash = loc.hash, remote_hash = rem, snap = loc, remote_snap = rem_line }
        local st = game and game.store
        if st then
            st.paused = true
        end
        local ents_summary = self.local_hash_diags[tick] or (st and state_hash.build_diag_summary(st, 24) or "")
        self:close_hash_log()
        self:log("!!! MP DESYNC DETECTED AT TICK %d !!! local=%s remote=%s", tick, loc.hash, rem)
        self:log("  LOCAL  SNAP: %s", loc_line)
        if loc.sub then
            self:log("  LOCAL  SUB : %s", state_hash.format_sub(loc.sub))
        end
        if rem_line then
            self:log("  REMOTE SNAP: %s", rem_line)
        end
        if ents_summary ~= "" then
            self:log("  LOCAL  ENTS: %s", ents_summary)
        end
        if self.boot and self.boot.diagnostics then
            self.boot.diagnostics:on_desync({
                tick = tick,
                local_hash = loc.hash,
                remote_hash = rem,
                local_snap = loc_line,
                remote_snap = rem_line,
                local_ents = ents_summary,
                local_sub = loc.sub,
                detected_by = "local",
            }, self)
        end
        if not self.desync_diag_sent and self.transport and self.transport:is_connected() then
            self.desync_diag_sent = true
            pcall(self.transport.send, self.transport, {
                t = "DESYNC_DIAG",
                pid = self.local_pid,
                tick = tick,
                hash = loc.hash,
                snap = loc_line,
                ents = ents_summary,
                sub = loc.sub,
            })
        end
        if self.overlay then
            self.overlay:show_toast(string.format("画面同步异常（第 %d 帧，非掉线）· 已暂停保护，请双方点「退出」重开 (本地:%s 队友:%s)", tick, loc.hash, rem), 20)
        end
    end
end

return lockstep
