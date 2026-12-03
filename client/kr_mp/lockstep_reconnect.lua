-- KR-MP Lockstep Reconnect, Hot-Resume, Bidirectional Hysteresis Pacing & Offline Black-Box Catch-Up
-- Extracted from lockstep.lua to keep lockstep core <= 950 lines and cohesive.
local proto = require("kr_mp.proto")
local state_hash = require("kr_mp.state_hash")
local prng = require("kr_mp.prng")
local deep_copy = proto.deep_copy

local M = {}

local DELAY_TIERS_3 = { 2, 3, 4, 6, 9, 12 } -- 100/150/200/300/450/600ms @ 20Hz (turn_ticks=3)
local DELAY_TIERS_6 = { 2, 3, 5, 6 }        -- 200/300/500/600ms @ 10Hz macro-turns (turn_ticks=6)

M.STALL_UPSHIFT_MS = 180        -- Stall threshold counted toward fast upshift
M.STALL_UPSHIFT_WINDOW = 20.0   -- Sliding window (s) for stall-driven upshift
M.STALL_UPSHIFT_COUNT = 2       -- >= 2 notable stalls within 20s triggers upshift
M.UPSHIFT_SUSTAIN_SEC = 6.0     -- Sustained srtt+3*rttvar >= 85% buffer before proactive upshift
M.UPSHIFT_COOLDOWN_SEC = 25.0   -- Minimum interval between consecutive auto-upshifts
M.DOWNSHIFT_STABLE_SEC = 30.0   -- Continuous zero-stall & low-RTT duration required to step down
M.DOWNSHIFT_COOLDOWN_SEC = 30.0 -- At most 1 tier drop per 30s (anti-flapping guarantee)

function M.clamp_delay_turns(v, turn_ticks)
    local tt = tonumber(turn_ticks) or proto.TURN_TICKS
    local n = tonumber(v) or proto.INPUT_DELAY_TURNS
    if tt >= 6 then
        if n >= 6 then return 6 end
        if n >= 5 then return 5 end
        if n >= 3 then return 3 end
        return 2
    end
    if n >= 12 then return 12 end
    if n >= 9 then return 9 end
    if n >= 6 then return 6 end
    if n >= 4 then return 4 end
    if n >= 3 then return 3 end
    return 2
end

function M.delay_turns_to_ms(delay_turns, turn_ticks)
    local tt = tonumber(turn_ticks) or proto.TURN_TICKS
    local d = M.clamp_delay_turns(delay_turns, tt)
    return math.floor(d * tt * (1000 / 60) + 0.5)
end

function M.next_delay_turns(cur, turn_ticks, bump_only)
    local tt = tonumber(turn_ticks) or proto.TURN_TICKS
    local tiers = (tt >= 6) and DELAY_TIERS_6 or DELAY_TIERS_3
    local clamped = M.clamp_delay_turns(cur, tt)
    for i = 1, #tiers do
        if tiers[i] == clamped then
            if bump_only then
                return tiers[i + 1] -- nil if already at highest tier
            end
            return tiers[(i % #tiers) + 1]
        end
    end
    return bump_only and nil or tiers[1]
end

function M.prev_delay_turns(cur, turn_ticks)
    local tt = tonumber(turn_ticks) or proto.TURN_TICKS
    local tiers = (tt >= 6) and DELAY_TIERS_6 or DELAY_TIERS_3
    local clamped = M.clamp_delay_turns(cur, tt)
    for i = 1, #tiers do
        if tiers[i] == clamped then
            return (i > 1) and tiers[i - 1] or nil
        end
    end
    return nil
end

function M.reset_pacing(self, floor_delay_turns)
    self._stall_ring = {}
    self._last_auto_bump_ts = -999
    self._last_auto_drop_ts = -999
    self._last_stall_ts = -999
    self._pacing_srtt = nil
    self._pacing_rttvar = 0
    self._pacing_samples = 0
    self._pacing_high_since = nil
    self._pacing_stable_since = nil
    self._last_backend_rtt_samples = 0
    self._min_auto_delay_turns = M.clamp_delay_turns(
        floor_delay_turns or self.input_delay_turns or proto.INPUT_DELAY_TURNS,
        self.turn_ticks
    )
end

local function is_auto_pacing_allowed(self)
    if not self or not self.active or self.phase ~= "RUNNING" or self.local_pid ~= 1 then
        return false
    end
    if not self._allow_auto_bump_in_test
        and (os.getenv("KR_MP_AUTO_COOP") or os.getenv("KR_MP_AUTO_M2") or os.getenv("KR_MP_AUTO_SAKURA")) then
        return false
    end
    return true
end

-- Jacobson/Karels EMA SRTT & RTTVAR feed (alpha=1/8, beta=1/4)
function M.feed_rtt_sample(self, rtt_ms, now_t)
    local r = tonumber(rtt_ms)
    if not self or not r or r ~= r then return false end
    if r < 0 then r = 0 end
    local n = (self._pacing_samples or 0) + 1
    self._pacing_samples = n
    if n == 1 or self._pacing_srtt == nil then
        self._pacing_srtt = r
        self._pacing_rttvar = 0
    else
        local diff = math.abs(r - self._pacing_srtt)
        self._pacing_rttvar = (self._pacing_rttvar or 0) * 0.75 + diff * 0.25
        self._pacing_srtt = self._pacing_srtt * 0.875 + r * 0.125
    end
    if now_t ~= nil then
        return M.evaluate_pacing(self, now_t)
    end
    return false
end

local function sync_pacing_from_transport(self)
    local tr = self.transport
    local b = tr and tr.backend
    if not b then return end
    local b_samples = b.rtt_samples or 0
    if b_samples > 0 and b_samples ~= (self._last_backend_rtt_samples or 0) and b.srtt_ms ~= nil then
        self._last_backend_rtt_samples = b_samples
        self._pacing_srtt = b.srtt_ms
        self._pacing_rttvar = b.rttvar_ms or 0
        self._pacing_samples = b_samples
    end
end

-- Asymmetric hysteresis bidirectional dynamic buffer controller (Host P1 authoritative):
--   Fast-Up  : srtt + 3*rttvar >= 85% of current buffer continuously for 6s -> step up 1 tier (25s cooldown).
--   Slow-Down: zero notable stalls for >=30s AND srtt + 3*rttvar <= 65% of next-lower tier (plus 4*rttvar <= 70%)
--              continuously for 30s -> gently step down 1 tier (never below floor, max 1 drop per 30s).
function M.evaluate_pacing(self, now_t)
    if not is_auto_pacing_allowed(self) then
        return false
    end
    sync_pacing_from_transport(self)
    local samples = self._pacing_samples or 0
    local srtt = self._pacing_srtt
    if samples < 3 or srtt == nil then
        return false
    end
    local rttvar = self._pacing_rttvar or 0
    local now = tonumber(now_t) or 0
    local eff_ms = srtt + 3.0 * rttvar
    local cur_ms = M.delay_turns_to_ms(self.input_delay_turns, self.turn_ticks)

    -- 1. Proactive fast upshift when smoothed RTT + 3*jitter approaches current buffer ceiling
    if eff_ms >= cur_ms * 0.85 then
        self._pacing_stable_since = nil
        if not self._pacing_high_since then
            self._pacing_high_since = now
        elseif (now - self._pacing_high_since) >= M.UPSHIFT_SUSTAIN_SEC
            and (now - (self._last_auto_bump_ts or -999)) >= M.UPSHIFT_COOLDOWN_SEC then
            local nxt = M.next_delay_turns(self.input_delay_turns, self.turn_ticks, true)
            if nxt then
                self._last_auto_bump_ts = now
                self._last_auto_drop_ts = now
                self._pacing_high_since = nil
                self._pacing_stable_since = nil
                self._stall_ring = {}
                self:log("Host proactive auto-bump %d -> %d (srtt=%.1f rttvar=%.1f eff=%.1f >= 85%% of %dms)",
                    self.input_delay_turns or 2, nxt, srtt, rttvar, eff_ms, cur_ms)
                return self:queue_local_command({ op = "SYNC_DELAY", delay = nxt, auto = true })
            end
        end
        return false
    else
        self._pacing_high_since = nil
    end

    -- 2. Gentle slow downshift with wide deadband (65% vs 85%) & 30s stability/cooldown gate
    local floor_d = M.clamp_delay_turns(self._min_auto_delay_turns or self.input_delay_turns, self.turn_ticks)
    local cur_d = M.clamp_delay_turns(self.input_delay_turns, self.turn_ticks)
    local prev_d = M.prev_delay_turns(cur_d, self.turn_ticks)
    if not prev_d or prev_d < floor_d or samples < 5 or self.waiting_for_peer then
        self._pacing_stable_since = nil
        return false
    end
    local prev_ms = M.delay_turns_to_ms(prev_d, self.turn_ticks)
    local stall_quiet = (now - (self._last_stall_ts or -999)) >= M.DOWNSHIFT_STABLE_SEC
    local clearly_below = (eff_ms <= prev_ms * 0.65) and ((srtt + 4.0 * rttvar) <= prev_ms * 0.70)
    if stall_quiet and clearly_below then
        if not self._pacing_stable_since then
            self._pacing_stable_since = now
        elseif (now - self._pacing_stable_since) >= M.DOWNSHIFT_STABLE_SEC
            and (now - (self._last_auto_drop_ts or -999)) >= M.DOWNSHIFT_COOLDOWN_SEC
            and (now - (self._last_auto_bump_ts or -999)) >= M.DOWNSHIFT_COOLDOWN_SEC then
            self._last_auto_drop_ts = now
            self._pacing_stable_since = nil
            self:log("Host gentle auto-drop %d -> %d (srtt=%.1f rttvar=%.1f eff=%.1f <= 65%% of %dms for 30s)",
                cur_d, prev_d, srtt, rttvar, eff_ms, prev_ms)
            return self:queue_local_command({ op = "SYNC_DELAY", delay = prev_d, auto = true })
        end
    else
        self._pacing_stable_since = nil
    end
    return false
end

-- Host-side automatic anti-stall protection: if >=2 notable stalls (>=180ms) occur within 20s,
-- queue a deterministic SYNC_DELAY bump (25s cooldown) so both peers step up cleanly together.
function M.on_net_stall_ended(self, now_t, stall_ms)
    if not is_auto_pacing_allowed(self) then
        return false
    end
    local ms = tonumber(stall_ms) or 0
    if ms < M.STALL_UPSHIFT_MS then
        return false
    end
    local now = tonumber(now_t) or 0
    self._last_stall_ts = now
    self._pacing_stable_since = nil
    local ring = self._stall_ring or {}
    local kept = {}
    for i = 1, #ring do
        if (now - ring[i]) <= M.STALL_UPSHIFT_WINDOW then
            kept[#kept + 1] = ring[i]
        end
    end
    kept[#kept + 1] = now
    self._stall_ring = kept

    if #kept >= M.STALL_UPSHIFT_COUNT and (now - (self._last_auto_bump_ts or -999)) >= M.UPSHIFT_COOLDOWN_SEC then
        local nxt = M.next_delay_turns(self.input_delay_turns, self.turn_ticks, true)
        if nxt then
            self._last_auto_bump_ts = now
            self._last_auto_drop_ts = now
            self._pacing_high_since = nil
            self._stall_ring = {}
            self:log("Host auto-bumping input_delay_turns %d -> %d (%d stalls >=%dms in %.0fs)",
                self.input_delay_turns or 2, nxt, #kept, M.STALL_UPSHIFT_MS, M.STALL_UPSHIFT_WINDOW)
            return self:queue_local_command({ op = "SYNC_DELAY", delay = nxt, auto = true })
        end
    end
    return false
end

function M.begin_reconnect(self, local_pid, cfg, rc)
    self:begin_loading(local_pid, cfg)
    self.reconnect_mode = true
    self.blackbox_replay = (rc.blackbox == true)
    if self.blackbox_replay then
        self.blackbox_expected_hashes = rc.expected_hashes or {}
        self.blackbox_matched = 0
        self.blackbox_mismatches = 0
        if self.boot and self.boot.diagnostics then
            self.boot.diagnostics.active_match = nil
        end
    elseif self.boot and self.boot.diagnostics then
        self.boot.diagnostics:mark_reconnect(true)
    end
    local target_turn = tonumber(rc.target_turn) or (self.input_delay_turns - 1)
    local stop_tick = (self.blackbox_replay and tonumber(rc.stop_tick)) or ((target_turn + 1) * self.turn_ticks)
    if self.blackbox_replay then
        local min_turn = math.ceil(stop_tick / math.max(1, self.turn_ticks)) + 1
        if min_turn > target_turn then target_turn = min_turn end
    end
    self.catchup_target_turn = target_turn
    self.catchup_target_tick = stop_tick
    self.catchup_next_send = tonumber(rc.my_next_send_turn) or self.input_delay_turns
    self.reconnect_paused_after = (rc.paused == true)
    self.game_speed = (tonumber(rc.game_speed) == 2) and 2 or 1

    -- Pre-fill all finalized turns [0 .. target_turn] as empty, then overlay non-empty command turns
    for t = 0, target_turn do
        self.turns_received[t] = { [1] = {}, [2] = {} }
    end
    for _, ht in ipairs(rc.turns or {}) do
        local tid = tonumber(ht.turn)
        if tid and tid >= 0 and tid <= target_turn then
            local c1 = ht.c1 or {}
            local c2 = ht.c2 or {}
            self.turns_received[tid] = { [1] = c1, [2] = c2 }
            if #c1 > 0 or #c2 > 0 then
                self.history_nonempty[tid] = { c1 = deep_copy(c1), c2 = deep_copy(c2) }
            end
        end
    end
    self.highest_complete_turn = target_turn
    -- Restore any in-flight turns > target_turn already transmitted by either peer
    for _, et in ipairs(rc.extra_turns or {}) do
        local tid = tonumber(et.turn)
        local pid = tonumber(et.pid)
        if tid and pid then
            self:record_turn(tid, pid, et.cmds or {})
        end
    end

    self:log("RECONNECT prepared for P%d: target_turn=%d (target_tick=%d) next_send=%d non_empty=%d extra=%d",
        local_pid, target_turn, self.catchup_target_tick, self.catchup_next_send,
        #(rc.turns or {}), #(rc.extra_turns or {}))
end

function M.finish_catchup(self, tick, store)
    if self.blackbox_replay then
        self:log("BLACKBOX_REPLAY_COMPLETE tick=%d target=%d hash=%s matched=%d diffs=%d",
            tick, self.catchup_target_tick, tostring(self.last_hash_hex),
            self.blackbox_matched or 0, self.blackbox_mismatches or 0)
        self:close_hash_log()
        self.reconnect_mode = false
        self.phase = "PAUSED"
        if game and game.store then game.store.paused = true end
        if self.overlay then
            self.overlay:show_toast(string.format("黑匣子复现完成！停在第 %d 帧（匹配 %d / 差异 %d），详见日志",
                tick, self.blackbox_matched or 0, self.blackbox_mismatches or 0), 10.0)
        end
        if os.getenv("KR_MP_BLACKBOX_AUTO_EXIT") == "1" and love and love.event and love.event.quit then
            love.event.quit()
        end
        return
    end
    -- Compute the authoritative final checkpoint hash once upon arriving at target_tick
    -- (intermediate hashes during headless catch-up are intentionally skipped to save CPU & RAM).
    local st = store or (game and game.store)
    local already_logged_tick = (self.explicit_hash_log == true and self.hash_log_file ~= nil and tick > 0 and tick % 30 == 0 and self.local_hashes[tick] ~= nil)
    if st and type(st.entities) == "table" then
        local snap = already_logged_tick and self.local_hashes[tick] or state_hash.compute(st, prng, self.coop)
        if snap and snap.hash then
            self.last_hash_hex = snap.hash
            if tick > 0 and tick % 30 == 0 then
                self.local_hashes[tick] = snap
            end
            if self.hash_log_file and not already_logged_tick then
                self.hash_log_file:write(state_hash.format_line(snap) .. "\n")
            end
        end
    end
    self:log("Fast-forward catch-up COMPLETE at tick=%d (target=%d) hash=%s! Flushing lookahead turns...",
        tick, self.catchup_target_tick, tostring(self.last_hash_hex))
    if self.hash_log_file then
        self.hash_log_file:flush()
    end
    self.reconnect_mode = false
    self.next_send_turn = self.catchup_next_send

    -- Flush any missing lookahead turns up through (catchup_target_turn + input_delay_turns)
    local want_through = self.catchup_target_turn + self.input_delay_turns
    while self.next_send_turn <= want_through do
        self:send_next_turn()
    end

    -- Hold briefly until server confirms both peers are ready and broadcasts PEER_RECONNECTED
    self.phase = "WAIT_RECONNECT"
    if game and game.store then
        game.store.paused = true
    end
    self.transport:send({
        t = "RECONNECT_DONE",
        pid = self.local_pid,
        tick = tick,
        hash = self.last_hash_hex,
    })
end

function M.get_first_missing_remote_turn(self)
    local start_t = math.max(0, self.current_turn)
    local win = (self.is_weak_net and self:is_weak_net()) and 96 or 32
    local limit_t = math.max(start_t + win, self.next_send_turn + 8)
    for t = start_t, limit_t do
        local b = self.turns_received[t]
        if not b or b[self.remote_pid] == nil then
            return t
        end
    end
    return limit_t + 1
end

function M.collect_local_turns_since(self, from_turn)
    local out = {}
    local start_t = math.max(0, tonumber(from_turn) or 0)
    local end_t = self.next_send_turn - 1
    for t = start_t, end_t do
        local b = self.turns_received[t]
        local cmds = b and b[self.local_pid]
        if cmds == nil and t <= self.highest_complete_turn then
            local h = self.history_nonempty[t]
            cmds = h and (self.local_pid == 1 and h.c1 or h.c2) or {}
        end
        out[#out + 1] = { turn = t, cmds = cmds or {} }
    end
    return out
end

function M.build_hot_resume_req(self)
    return {
        t = "HOT_RESUME_REQ",
        match_id = self.match_id,
        pid = self.local_pid,
        proto = proto.PROTOCOL_VER,
        fl_ver = tostring(KR_FL_VERSION or "8.2.0"),
        script_hash = proto.compute_script_hash(),
        current_turn = self.current_turn,
        next_send_turn = self.next_send_turn,
        want_from_turn = self:get_first_missing_remote_turn(),
        my_turns = self:collect_local_turns_since(math.max(0, self.current_turn - 2)),
        tick = (game and game.store and game.store.tick) or 0,
        hash = self.last_hash_hex,
    }
end

function M.handle_hot_resume_req(self, msg)
    if not self.active or self.local_pid ~= 1 then return false end
    if not self.match_id or msg.match_id ~= self.match_id then return false end
    if self.phase ~= "WAIT_RECONNECT" and self.phase ~= "RUNNING" and self.phase ~= "PAUSED" then
        return false
    end
    for _, item in ipairs(msg.my_turns or {}) do
        local tid = tonumber(item.turn)
        if tid then self:record_turn(tid, 2, item.cmds or {}) end
    end
    local want_from = tonumber(msg.want_from_turn) or math.max(0, self.current_turn)
    local host_turns = self:collect_local_turns_since(want_from)
    local peer_want = self:get_first_missing_remote_turn()
    local was_paused = (self.pre_disconnect_phase == "PAUSED")

    self.transport:send({
        t = "HOT_RESUME_OK",
        match_id = self.match_id,
        host_turns = host_turns,
        peer_want_from = peer_want,
        game_speed = self.game_speed,
        paused = was_paused,
    })

    self.phase = was_paused and "PAUSED" or "RUNNING"
    self.reconnect_deadline = 0
    self.direct_reconnect = false
    self.waiting_for_peer = false
    self.hot_resume_count = self.hot_resume_count + 1
    if game and game.store then game.store.paused = was_paused end
    self:log("DIRECT HOT_RESUME_OK! Sent %d missing P1 turns (from %d), peer_want=%d -> resuming %s",
        #host_turns, want_from, peer_want, self.phase)
    if self.boot and self.boot.diagnostics and self.boot.diagnostics.add_breadcrumb then
        self.boot.diagnostics:add_breadcrumb("net", string.format("hot_resume_ok P1 sent=%d -> %s", #host_turns, self.phase),
            (game and game.store and game.store.tick) or 0)
    end
    if self.overlay then
        self.overlay:show_toast("2P 无感热续传成功（0 读条），恢复实时联机！", 3.5)
    end
    return true
end

function M.build_online_hot_resume_req(self, sess)
    local want_from = self:get_first_missing_remote_turn()
    return {
        t = "RECONNECT",
        code = sess and sess.code or nil,
        pid = self.local_pid,
        token = sess and sess.token or nil,
        hot_resume = true,
        match_id = self.match_id,
        current_turn = self.current_turn,
        want_from_turn = want_from,
        my_turns = self:collect_local_turns_since(math.max(0, self.current_turn - 2)),
        proto = proto.PROTOCOL_VER,
        mod_ver = proto.MOD_VERSION,
        os = proto.get_os_name(),
        fl_ver = tostring(KR_FL_VERSION or "8.2.0"),
        script_hash = proto.compute_script_hash(),
        tick_len = TICK_LENGTH or (1 / 60),
    }
end

-- Apply Go server 0-loading hot-resume delta (sparse finalized r.History + in-flight r.Turns).
function M.handle_online_hot_resume_state(self, msg)
    if not self.active or type(msg) ~= "table" or msg.hot_resume ~= true then
        return false
    end
    if msg.match_id and self.match_id and msg.match_id ~= self.match_id then
        return false
    end
    local want_from = math.max(0, tonumber(msg.want_from_turn) or self:get_first_missing_remote_turn())
    local highest = tonumber(msg.highest_complete_turn) or tonumber(msg.target_turn) or -1

    -- 1. Overlay sparse non-empty finalized turns in [want_from .. highest]
    local sparse_n = 0
    for _, ht in ipairs(msg.turns or {}) do
        local tid = tonumber(ht.turn)
        if tid and tid >= want_from and tid <= highest then
            sparse_n = sparse_n + 1
            self:record_turn(tid, 1, ht.c1 or {})
            self:record_turn(tid, 2, ht.c2 or {})
        end
    end
    -- 2. All omitted turns in [want_from .. highest] are deterministically double-empty ([], [])
    for t = want_from, highest do
        local b = self.turns_received[t]
        if not b or b[1] == nil then
            self:record_turn(t, 1, {})
        end
        b = self.turns_received[t]
        if not b or b[2] == nil then
            self:record_turn(t, 2, {})
        end
    end
    -- 3. Overlay in-flight turns > highest from r.Turns
    local extra_n = 0
    for _, et in ipairs(msg.extra_turns or {}) do
        local tid = tonumber(et.turn)
        local ep = tonumber(et.pid)
        if tid and ep then
            extra_n = extra_n + 1
            self:record_turn(tid, ep, et.cmds or {})
        end
    end
    -- 4. Re-transmit any already-committed local turns the server missed before the drop
    local mns = tonumber(msg.my_next_send_turn)
    local resent_n = 0
    if mns and mns < self.next_send_turn then
        local resend = self:collect_local_turns_since(mns)
        for i = 1, #resend do
            resent_n = resent_n + 1
            self.transport:send({ t = "TURN", turn = resend[i].turn, pid = self.local_pid, cmds = resend[i].cmds })
        end
    end

    self.game_speed = (tonumber(msg.game_speed) == 2) and 2 or 1
    local was_paused = (msg.paused == true)
    if msg.peer_ready == true then
        self.phase = was_paused and "PAUSED" or "RUNNING"
        self.reconnect_deadline = 0
        self.direct_reconnect = false
        self.waiting_for_peer = false
        self.hot_resume_count = (self.hot_resume_count or 0) + 1
        self._just_online_hot_resumed = true
        if game and game.store then game.store.paused = was_paused end
        self:log("ONLINE HOT_RESUME complete (P%d)! range=[%d..%d] sparse=%d extra=%d resent=%d -> %s",
            self.local_pid, want_from, highest, sparse_n, extra_n, resent_n, self.phase)
        if self.boot and self.boot.diagnostics and self.boot.diagnostics.add_breadcrumb then
            self.boot.diagnostics:add_breadcrumb("net",
                string.format("online_hot_resume P%d [%d..%d] -> %s", self.local_pid, want_from, highest, self.phase),
                (game and game.store and game.store.tick) or 0)
        end
        if self.overlay then
            self.overlay:show_toast("公网无感热续传成功（0 读条），继续战斗！", 3.5)
        end
    else
        self._just_online_hot_resumed = false
        self:log("ONLINE HOT_RESUME synced delta [%d..%d] (sparse=%d extra=%d resent=%d); waiting for peer...",
            want_from, highest, sparse_n, extra_n, resent_n)
        if self.overlay then
            self.overlay:show_toast("已重连公网服（0 读条补帧完成），等待队友重新接入...", 5.0)
        end
    end
    return true
end

function M.handle_hot_resume_ok(self, msg)
    if not self.active or self.local_pid ~= 2 then return false end
    if not self.match_id or msg.match_id ~= self.match_id then return false end
    for _, item in ipairs(msg.host_turns or {}) do
        local tid = tonumber(item.turn)
        if tid then self:record_turn(tid, 1, item.cmds or {}) end
    end
    local pwf = tonumber(msg.peer_want_from)
    if pwf and pwf < self.next_send_turn then
        local extra = self:collect_local_turns_since(pwf)
        for i = 1, #extra do
            self.transport:send({ t = "TURN", turn = extra[i].turn, pid = self.local_pid, cmds = extra[i].cmds })
        end
    end
    self.game_speed = (tonumber(msg.game_speed) == 2) and 2 or 1
    local was_paused = (msg.paused == true)
    self.phase = was_paused and "PAUSED" or "RUNNING"
    self.reconnect_deadline = 0
    self.direct_reconnect = false
    self.waiting_for_peer = false
    self.hot_resume_count = self.hot_resume_count + 1
    if game and game.store then game.store.paused = was_paused end
    self:log("DIRECT HOT_RESUME complete on P2! Received %d host turns -> resuming %s",
        #(msg.host_turns or {}), self.phase)
    if self.boot and self.boot.diagnostics and self.boot.diagnostics.add_breadcrumb then
        self.boot.diagnostics:add_breadcrumb("net", string.format("hot_resume_ok P2 recv=%d -> %s", #(msg.host_turns or {}), self.phase),
            (game and game.store and game.store.tick) or 0)
    end
    if self.overlay then
        self.overlay:show_toast("樱花无感热续传成功（0 读条），继续战斗！", 3.5)
    end
    return true
end

function M.handle_cold_reconnect_req(self, msg)
    if not self.active or self.local_pid ~= 1 or not self.match_cfg then return false end
    if not self.match_id or msg.match_id ~= self.match_id then return false end
    if self.phase ~= "WAIT_RECONNECT" and self.phase ~= "RUNNING" and self.phase ~= "PAUSED" then
        return false
    end
    if self.phase == "RUNNING" or self.phase == "PAUSED" then
        self.pre_disconnect_phase = self.phase
    end
    self.phase = "WAIT_RECONNECT"
    self.waiting_for_peer = false
    if game and game.store then game.store.paused = true end

    local target_turn = math.max(self.input_delay_turns - 1, self.highest_complete_turn)
    local hkeys = {}
    for tid in pairs(self.history_nonempty) do
        if type(tid) == "number" and tid >= 0 and tid <= target_turn then
            hkeys[#hkeys + 1] = tid
        end
    end
    table.sort(hkeys)
    local turns = {}
    for i = 1, #hkeys do
        local tid = hkeys[i]
        local h = self.history_nonempty[tid]
        turns[#turns + 1] = { turn = tid, c1 = h.c1, c2 = h.c2 }
    end

    local ekeys = {}
    for tid in pairs(self.turns_received) do
        if type(tid) == "number" and tid > target_turn then
            ekeys[#ekeys + 1] = tid
        end
    end
    table.sort(ekeys)
    local extra = {}
    for i = 1, #ekeys do
        local tid = ekeys[i]
        local b = self.turns_received[tid]
        for p = 1, 2 do
            if b and b[p] ~= nil then
                extra[#extra + 1] = { turn = tid, pid = p, cmds = b[p] }
            end
        end
    end

    local my_next_send = math.max(self.input_delay_turns, self.peer_max_sent_turn + 1)
    local now = (love and love.timer and love.timer.getTime()) or os.clock()
    self.reconnect_deadline = now + 180
    self:log("DIRECT COLD_RECONNECT accepted! target_turn=%d non_empty=%d extra=%d peer_next_send=%d",
        target_turn, #turns, #extra, my_next_send)
    self.transport:send({
        t = "RECONNECT_STATE",
        direct = true,
        match_id = self.match_id,
        pid = 2,
        cfg = self.match_cfg,
        target_turn = target_turn,
        turns = turns,
        extra_turns = extra,
        my_next_send_turn = my_next_send,
        game_speed = self.game_speed,
        paused = (self.pre_disconnect_phase == "PAUSED"),
    })
    if self.overlay then
        self.overlay:show_toast("2P 已重新接入，正在高速追帧追赶战局...", 8.0)
    end
    return true
end

function M.handle_direct_reconnect_done(self, msg)
    if not self.active or self.local_pid ~= 1 then return false end
    if self.transport and self.transport:is_online() then return false end
    local rtick = tonumber(msg.tick)
    local rhash = (type(msg.hash) == "string" and msg.hash ~= "") and msg.hash or nil
    local verify_tag = "unverified"
    if rtick and rhash then
        local loc = self.local_hashes and self.local_hashes[rtick]
        local st = game and game.store
        if not loc and st and st.tick == rtick and type(st.entities) == "table" then
            loc = state_hash.compute(st, prng, self.coop)
            if loc and loc.hash and self.local_hashes then
                self.local_hashes[rtick] = loc
            end
        end
        if loc and loc.hash then
            if loc.hash ~= rhash then
                self.reconnect_deadline = 0
                self.direct_reconnect = false
                self.waiting_for_peer = false
                if st then st.paused = true end
                self:log("!!! DIRECT RECONNECT HASH MISMATCH AT TICK %d !!! local=%s remote=%s (refusing silent resume)",
                    rtick, tostring(loc.hash), tostring(rhash))
                self:on_remote_hash(rtick, rhash)
                return true
            end
            verify_tag = "verified=OK"
        end
    end
    local was_paused = (self.pre_disconnect_phase == "PAUSED")
    self.transport:send({
        t = "PEER_RECONNECTED",
        pid = 2,
        paused = was_paused,
        game_speed = self.game_speed,
    })
    self.phase = was_paused and "PAUSED" or "RUNNING"
    self.reconnect_deadline = 0
    self.direct_reconnect = false
    self.waiting_for_peer = false
    self.cold_reconnect_count = self.cold_reconnect_count + 1
    if game and game.store then game.store.paused = was_paused end
    self:log("DIRECT RECONNECT_DONE from P2 at tick=%s hash=%s (%s) -> resuming %s!",
        tostring(msg.tick), tostring(msg.hash), verify_tag, self.phase)
    if self.overlay then
        self.overlay:show_toast("2P 追帧重连成功，恢复实时联机！", 4.0)
    end
    return true
end

function M.get_reconnect_remaining(self)
    if self.phase ~= "WAIT_RECONNECT" or (self.reconnect_deadline or 0) <= 0 then
        return 0
    end
    local now = (love and love.timer and love.timer.getTime()) or os.clock()
    return math.max(0, math.ceil(self.reconnect_deadline - now))
end

function M.update_timers(self, now)
    if not self.active then return end
    if self.phase == "RUNNING" then
        M.evaluate_pacing(self, now)
        return
    end
    if self.phase ~= "WAIT_RECONNECT" then return end
    if (self.reconnect_deadline or 0) > 0 and now >= self.reconnect_deadline then
        self.phase = "DISCONNECTED"
        self.reconnect_deadline = 0
        self.direct_reconnect = false
        if game and game.store then game.store.paused = true end
        self:close_hash_log()
        self:log("WAIT_RECONNECT grace window expired; match ended.")
        if self.boot and self.boot.diagnostics and self.boot.diagnostics.add_breadcrumb then
            self.boot.diagnostics:add_breadcrumb("net", "wait_reconnect_timeout", (game and game.store and game.store.tick) or 0)
        end
        if self.overlay then
            self.overlay:show_toast("等待重连已超时，对局已结束，请点顶部「退出」返回大厅。", 10.0)
        end
    end
end

function M.on_peer_disconnected(self, reason, can_reconnect, timeout_sec, is_direct, is_online_self_drop)
    if not self.active then return end
    self.waiting_for_peer = false
    if self.boot and self.boot.diagnostics and self.boot.diagnostics.record_disconnect then
        local mode = (self.transport and self.transport:is_online()) and "online"
            or ((self.boot.lobby and self.boot.lobby.net_tab) or (is_direct and "direct" or "lan"))
        self.boot.diagnostics:record_disconnect(reason, {
            tick = (game and game.store and game.store.tick) or 0,
            mode = mode,
            phase = self.phase,
        })
    end
    if can_reconnect then
        if self.phase == "RUNNING" or self.phase == "PAUSED" then
            self.pre_disconnect_phase = self.phase
        end
        local grace = tonumber(timeout_sec) or (is_direct and 180 or 300)
        local now = (love and love.timer and love.timer.getTime()) or os.clock()
        self.phase = "WAIT_RECONNECT"
        self.direct_reconnect = (is_direct == true)
        self.reconnect_deadline = now + grace
        if game and game.store then
            game.store.paused = true
        end
        self:log("Peer dropped (%s); holding match in WAIT_RECONNECT (%ds grace, direct=%s, online_self=%s)",
            tostring(reason), grace, tostring(is_direct == true), tostring(is_online_self_drop == true))
        if self.overlay then
            if is_direct then
                local msg = (self.local_pid == 1)
                    and string.format("连接中断（樱花波动/掉线），原地冻结等待 2P 热续传（保留 %d 秒）...", grace)
                    or string.format("连接中断（樱花波动），已原地冻结并每 2 秒自动重连房主（保留 %d 秒）...", grace)
                self.overlay:show_toast(msg, 10)
            elseif is_online_self_drop then
                self.overlay:show_toast(string.format("公网连接闪断，已原地冻结并自动 0 读条热续传（保留 %d 秒）...", grace), 10)
            else
                self.overlay:show_toast(string.format("队友已掉线，冻结保局等待重连（保留 %d 秒）...", grace), 15)
            end
        end
        return
    end

    self.phase = "DISCONNECTED"
    self.reconnect_deadline = 0
    self.direct_reconnect = false
    if game and game.store then
        game.store.paused = true
    end
    self:close_hash_log()
    self:log("Peer disconnected during match: %s", tostring(reason))
    if self.overlay then
        self.overlay:show_toast("联机连接已断开，请点击顶部「退出」返回大厅。", 10)
    end
end

return M
