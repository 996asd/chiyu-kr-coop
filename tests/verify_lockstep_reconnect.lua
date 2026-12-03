-- Verify lockstep_reconnect.lua end-to-end: cold reconnect preparation, catch-up completion,
-- black-box replay completion, SakuraFrp hot-resume delta exchange, cold reconnect snapshot
-- generation, direct RECONNECT_DONE resume, and disconnect grace timers.
package.path = "client/?.lua;client/?/init.lua;" .. package.path

local lr = require("kr_mp.lockstep_reconnect")

local pass, fail = 0, 0
local function check(name, cond, detail)
    if cond then
        pass = pass + 1
    else
        fail = fail + 1
        print("FAIL [" .. name .. "]: " .. tostring(detail or ""))
    end
end

local function make_mock_ls(local_pid, is_online)
    local sent = {}
    local toasts = {}
    local logs = {}
    local closed_hash = 0
    local diag_reconnected = nil
    local ls = {
        active = true,
        local_pid = local_pid or 1,
        remote_pid = (local_pid == 2) and 1 or 2,
        match_id = "match_42",
        match_cfg = { level_idx = 101, seed = 12345 },
        phase = "RUNNING",
        pre_disconnect_phase = "RUNNING",
        turn_ticks = 3,
        input_delay_turns = 2,
        current_turn = 10,
        next_send_turn = 12,
        highest_complete_turn = 9,
        peer_max_sent_turn = 10,
        game_speed = 1,
        turns_received = {},
        history_nonempty = {},
        last_hash_hex = "ABCDEF01",
        hot_resume_count = 0,
        cold_reconnect_count = 0,
        reconnect_deadline = 0,
        direct_reconnect = false,
        waiting_for_peer = false,
        sent = sent,
        toasts = toasts,
        logs = logs,
        closed_hash = 0,
        transport = {
            send = function(_, msg)
                sent[#sent + 1] = msg
                return true
            end,
            is_online = function() return is_online == true end,
        },
        overlay = {
            show_toast = function(_, msg) toasts[#toasts + 1] = msg end,
        },
        boot = {
            diagnostics = {
                active_match = { id = "match_42" },
                mark_reconnect = function(_, v) diag_reconnected = v end,
            },
        },
        begin_loading = function(self, pid, cfg)
            self.local_pid = pid
            self.remote_pid = (pid == 1) and 2 or 1
            self.match_cfg = cfg
            self.turns_received = {}
            self.history_nonempty = {}
            self.phase = "LOADING"
        end,
        record_turn = function(self, tid, pid, cmds)
            if not self.turns_received[tid] then self.turns_received[tid] = {} end
            self.turns_received[tid][pid] = cmds
        end,
        send_next_turn = function(self)
            local t = self.next_send_turn
            self.next_send_turn = t + 1
            self:record_turn(t, self.local_pid, {})
            self.transport:send({ t = "TURN", turn = t, pid = self.local_pid, cmds = {} })
        end,
        close_hash_log = function(self)
            closed_hash = closed_hash + 1
            self.closed_hash = closed_hash
        end,
        log = function(_, fmt, ...)
            logs[#logs + 1] = string.format(fmt, ...)
        end,
        get_first_missing_remote_turn = lr.get_first_missing_remote_turn,
        collect_local_turns_since = lr.collect_local_turns_since,
    }
    return ls, function() return diag_reconnected end
end

local saved_game = _G.game
local saved_love = _G.love
local fake_now = 100.0
_G.love = { timer = { getTime = function() return fake_now end } }
_G.game = { store = { paused = false, tick = 30 } }

-- 1. begin_reconnect (normal online/direct mode) + finish_catchup
do
    local ls, get_diag_rc = make_mock_ls(2, false)
    local src_c1 = { { op = "BUILD", x = 10 } }
    lr.begin_reconnect(ls, 2, { level_idx = 101 }, {
        target_turn = 5,
        my_next_send_turn = 6,
        paused = true,
        game_speed = 2,
        turns = {
            { turn = 2, c1 = src_c1, c2 = {} },
            { turn = 99, c1 = { { op = "IGNORED" } }, c2 = {} },
        },
        extra_turns = {
            { turn = 6, pid = 1, cmds = { { op = "PING" } } },
        },
    })
    check("rc_marks_diag", get_diag_rc() == true)
    check("rc_target_and_speed", ls.catchup_target_turn == 5 and ls.catchup_target_tick == 18 and ls.game_speed == 2 and ls.reconnect_paused_after == true)
    check("rc_prefill_empty", type(ls.turns_received[0][1]) == "table" and type(ls.turns_received[5][2]) == "table")
    check("rc_overlay_history_deep_copy",
        #ls.turns_received[2][1] == 1 and ls.history_nonempty[2] ~= nil and ls.history_nonempty[2].c1 ~= src_c1)
    check("rc_ignores_out_of_range_turn", ls.turns_received[99] == nil)
    check("rc_extra_turns_restored", ls.turns_received[6] and #ls.turns_received[6][1] == 1)

    -- finish_catchup should flush lookahead turns 6..7 (target_turn=5 + input_delay=2) and send RECONNECT_DONE
    lr.finish_catchup(ls, 18)
    check("finish_catchup_phase_wait", ls.reconnect_mode == false and ls.phase == "WAIT_RECONNECT" and _G.game.store.paused == true)
    check("finish_catchup_flushed_lookahead", ls.next_send_turn == 8 and #ls.sent == 3, "sent=" .. tostring(#ls.sent))
    check("finish_catchup_sent_done", ls.sent[3].t == "RECONNECT_DONE" and ls.sent[3].pid == 2 and ls.sent[3].tick == 18 and ls.sent[3].hash == "ABCDEF01")
end

-- 2. begin_reconnect + finish_catchup (offline blackbox replay mode)
do
    local ls = make_mock_ls(1, false)
    lr.begin_reconnect(ls, 1, { level_idx = 90 }, {
        blackbox = true,
        target_turn = 2,
        stop_tick = 30, -- requires min_turn = ceil(30/3) + 1 = 11 > 2
        expected_hashes = { [30] = "12345678" },
    })
    check("bb_clears_active_match", ls.boot.diagnostics.active_match == nil)
    check("bb_expands_min_turn", ls.catchup_target_turn == 11 and ls.catchup_target_tick == 30)

    ls.blackbox_matched = 1
    ls.blackbox_mismatches = 0
    lr.finish_catchup(ls, 30)
    check("bb_finish_pauses_no_net", ls.phase == "PAUSED" and #ls.sent == 0 and ls.closed_hash == 1 and #ls.toasts == 1)
end

-- 3. get_first_missing_remote_turn & collect_local_turns_since (including history_nonempty fallback)
do
    local ls = make_mock_ls(1, false)
    ls.current_turn = 4
    ls.next_send_turn = 8
    ls.highest_complete_turn = 5
    ls.turns_received[4] = { [1] = { { op = "A" } }, [2] = {} }
    ls.turns_received[5] = { [2] = {} } -- local slot nil -> falls back to history_nonempty[5].c1
    ls.history_nonempty[5] = { c1 = { { op = "HIST" } }, c2 = {} }
    ls.turns_received[6] = { [1] = { { op = "B" } } } -- remote pid=2 missing here!
    ls.turns_received[7] = { [1] = {} }

    check("first_missing_remote", lr.get_first_missing_remote_turn(ls) == 6, tostring(lr.get_first_missing_remote_turn(ls)))
    local collected = lr.collect_local_turns_since(ls, 4)
    check("collect_count", #collected == 4, tostring(#collected))
    check("collect_history_fallback", collected[2].turn == 5 and collected[2].cmds[1].op == "HIST")
    check("collect_turn6", collected[3].turn == 6 and collected[3].cmds[1].op == "B")
end

-- 4. Hot-resume round-trip (P2 build_hot_resume_req -> P1 handle_hot_resume_req -> P2 handle_hot_resume_ok)
do
    local p1 = make_mock_ls(1, false)
    p1.phase = "WAIT_RECONNECT"
    p1.pre_disconnect_phase = "PAUSED"
    p1.game_speed = 2
    p1.current_turn = 10
    p1.next_send_turn = 13
    p1.turns_received[10] = { [1] = { { op = "H10" } }, [2] = {} }
    p1.turns_received[11] = { [1] = { { op = "H11" } } } -- missing P2 turn 11!
    p1.turns_received[12] = { [1] = {} }

    local p2 = make_mock_ls(2, false)
    p2.phase = "WAIT_RECONNECT"
    p2.current_turn = 10
    p2.next_send_turn = 13
    p2.turns_received[10] = { [1] = { { op = "H10" } }, [2] = {} }
    p2.turns_received[11] = { [2] = { { op = "G11" } } } -- missing P1 turn 11!
    p2.turns_received[12] = { [2] = { { op = "G12" } } }

    local req = lr.build_hot_resume_req(p2)
    check("hot_req_fields", req.t == "HOT_RESUME_REQ" and req.want_from_turn == 11 and #req.my_turns >= 3)

    -- Wrong match_id must be rejected cleanly
    check("hot_req_reject_bad_match", lr.handle_hot_resume_req(p1, { match_id = "other" }) == false)

    -- Valid hot-resume on P1
    check("hot_req_accept", lr.handle_hot_resume_req(p1, req) == true)
    check("hot_req_p1_restored_paused", p1.phase == "PAUSED" and p1.hot_resume_count == 1 and _G.game.store.paused == true)
    check("hot_req_p1_recorded_p2_turn11", p1.turns_received[11][2][1].op == "G11")
    local ok_msg = p1.sent[1]
    check("hot_ok_packet", ok_msg and ok_msg.t == "HOT_RESUME_OK" and ok_msg.paused == true and ok_msg.game_speed == 2 and #ok_msg.host_turns == 2)

    -- P2 processes HOT_RESUME_OK (and sends extra turn if peer_want_from < next_send_turn)
    ok_msg.peer_want_from = 12
    check("hot_ok_reject_bad_match", lr.handle_hot_resume_ok(p2, { match_id = "wrong" }) == false)
    check("hot_ok_accept", lr.handle_hot_resume_ok(p2, ok_msg) == true)
    check("hot_ok_p2_recorded_p1_turn11", p2.turns_received[11][1][1].op == "H11")
    check("hot_ok_p2_sent_missing_turn12", #p2.sent == 1 and p2.sent[1].t == "TURN" and p2.sent[1].turn == 12)
    check("hot_ok_p2_restored_state", p2.phase == "PAUSED" and p2.game_speed == 2 and p2.hot_resume_count == 1)
end

-- 5. Cold reconnect snapshot (P1) & direct RECONNECT_DONE
do
    local p1 = make_mock_ls(1, false)
    p1.phase = "RUNNING"
    p1.highest_complete_turn = 10
    p1.peer_max_sent_turn = 11
    p1.history_nonempty = {
        [7] = { c1 = { { op = "T7" } }, c2 = {} },
        [2] = { c1 = {}, c2 = { { op = "T2" } } },
        [12] = { c1 = { { op = "TOO_HIGH" } }, c2 = {} },
    }
    p1.turns_received[12] = { [1] = { { op = "EX12" } } }
    p1.turns_received[11] = { [2] = { { op = "EX11" } } }

    check("cold_req_accept", lr.handle_cold_reconnect_req(p1, { match_id = "match_42" }) == true)
    check("cold_req_freezes_p1", p1.phase == "WAIT_RECONNECT" and p1.pre_disconnect_phase == "RUNNING" and p1.reconnect_deadline == 280 and p1.waiting_for_peer == false)
    local st_msg = p1.sent[1]
    check("cold_state_sorted_turns",
        st_msg and st_msg.t == "RECONNECT_STATE" and st_msg.target_turn == 10
        and #st_msg.turns == 2 and st_msg.turns[1].turn == 2 and st_msg.turns[2].turn == 7)
    check("cold_state_sorted_extra",
        #st_msg.extra_turns == 2 and st_msg.extra_turns[1].turn == 11 and st_msg.extra_turns[2].turn == 12
        and st_msg.my_next_send_turn == 12)

    -- Online transport rejects direct RECONNECT_DONE
    local p1_online = make_mock_ls(1, true)
    check("direct_done_rejected_online", lr.handle_direct_reconnect_done(p1_online, { tick = 33, hash = "AA" }) == false)

    -- Direct LAN/Sakura accepts RECONNECT_DONE and resumes RUNNING
    check("direct_done_accept", lr.handle_direct_reconnect_done(p1, { tick = 33, hash = "AA" }) == true)
    check("direct_done_resumes", p1.phase == "RUNNING" and p1.cold_reconnect_count == 1 and _G.game.store.paused == false)
    check("direct_done_broadcasts_peer_rc", p1.sent[2] and p1.sent[2].t == "PEER_RECONNECTED" and p1.sent[2].paused == false)
end

-- 6. on_peer_disconnected, get_reconnect_remaining & update_timers grace window expiry
do
    local ls = make_mock_ls(1, false)
    ls.phase = "RUNNING"
    fake_now = 200.0
    lr.on_peer_disconnected(ls, "timeout", true, 60, true)
    check("disc_enters_wait", ls.phase == "WAIT_RECONNECT" and ls.direct_reconnect == true and ls.pre_disconnect_phase == "RUNNING")
    check("disc_remaining_60", lr.get_reconnect_remaining(ls) == 60)

    fake_now = 245.2
    check("disc_remaining_15", lr.get_reconnect_remaining(ls) == 15)
    lr.update_timers(ls, fake_now)
    check("disc_still_waiting", ls.phase == "WAIT_RECONNECT")

    fake_now = 260.0
    lr.update_timers(ls, fake_now)
    check("disc_expired", ls.phase == "DISCONNECTED" and ls.reconnect_deadline == 0 and ls.closed_hash == 1)
    check("disc_remaining_zero", lr.get_reconnect_remaining(ls) == 0)

    -- Hard disconnect (can_reconnect = false)
    local ls2 = make_mock_ls(2, true)
    lr.on_peer_disconnected(ls2, "kicked", false)
    check("hard_disc_immediate", ls2.phase == "DISCONNECTED" and ls2.closed_hash == 1 and _G.game.store.paused == true)
end

-- 7. P1-2 Online 0-loading hot-resume request & sparse RECONNECT_STATE handler
do
    local ls = make_mock_ls(2, true)
    ls.phase = "WAIT_RECONNECT"
    ls.current_turn = 10
    ls.next_send_turn = 13
    ls.turns_received[10] = { [1] = {}, [2] = {} }
    ls.turns_received[11] = { [2] = { { op = "P2_11" } } }
    ls.turns_received[12] = { [2] = { { op = "P2_12" } } }

    local req = lr.build_online_hot_resume_req(ls, { code = "ABCD", token = "tok123" })
    check("online_hr_req_fields",
        req.t == "RECONNECT" and req.hot_resume == true and req.code == "ABCD" and req.token == "tok123"
        and req.want_from_turn == 11 and req.match_id == "match_42" and #req.my_turns >= 2)

    -- Apply sparse hot-resume delta: turn 11 non-empty, turn 12 omitted (double-empty no-op), turn 13 in-flight
    local ok = lr.handle_online_hot_resume_state(ls, {
        t = "RECONNECT_STATE",
        hot_resume = true,
        match_id = "match_42",
        want_from_turn = 11,
        highest_complete_turn = 12,
        turns = { { turn = 11, c1 = { { op = "P1_11" } }, c2 = { { op = "P2_11" } } } },
        extra_turns = { { turn = 13, pid = 1, cmds = { { op = "P1_13" } } } },
        my_next_send_turn = 12,
        peer_ready = true,
        game_speed = 2,
        paused = false,
    })
    check("online_hr_applied", ok == true and ls.phase == "RUNNING" and ls.hot_resume_count == 1 and ls.game_speed == 2)
    check("online_hr_sparse_filled",
        ls.turns_received[11][1][1].op == "P1_11"
        and ls.turns_received[12][1] ~= nil and #ls.turns_received[12][1] == 0
        and ls.turns_received[13][1][1].op == "P1_13")
    check("online_hr_resent_missing_local", #ls.sent == 1 and ls.sent[1].t == "TURN" and ls.sent[1].turn == 12)

    -- peer_ready=false keeps WAIT_RECONNECT until peer joins
    local ls_wait = make_mock_ls(1, true)
    ls_wait.phase = "WAIT_RECONNECT"
    ls_wait.current_turn = 20
    ls_wait.next_send_turn = 22
    local ok_w = lr.handle_online_hot_resume_state(ls_wait, {
        t = "RECONNECT_STATE",
        hot_resume = true,
        match_id = "match_42",
        want_from_turn = 20,
        highest_complete_turn = 20,
        turns = {},
        extra_turns = {},
        my_next_send_turn = 22,
        peer_ready = false,
    })
    check("online_hr_wait_peer", ok_w == true and ls_wait.phase == "WAIT_RECONNECT" and ls_wait.hot_resume_count == 0)
end

_G.game = saved_game
_G.love = saved_love

print(string.format("verify_lockstep_reconnect: PASS=%d FAIL=%d", pass, fail))
assert(fail == 0, "verify_lockstep_reconnect failed!")
