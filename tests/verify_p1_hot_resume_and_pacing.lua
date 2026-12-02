-- P1-2 Comprehensive Verification Suite:
--   1) Online Relay In-Match 0-Loading Hot-Resume (lobby_net + lockstep + lockstep_reconnect)
--   2) Jacobson/Karels EMA SRTT/RTTVAR + Asymmetric Hysteresis Bidirectional Dynamic Buffer
--   3) 12ms Time-Budgeted Headless Catch-Up (hooks_sim + sound_db mute + lockstep mid-catchup hash skip)
--   4) Zero-Closure 60Hz Hot-Path & 16KB TCP Write Coalescing + Line-Count/Glyph Guard
local _KR_REPO = (os.getenv("KR_MP_REPO_ROOT") or "."):gsub("\\", "/")
package.path = _KR_REPO .. "/client/?.lua;" .. _KR_REPO .. "/client/?/init.lua;" .. package.path

local PASS, FAIL = 0, 0
local function check(name, cond, detail)
    if cond then
        PASS = PASS + 1
    else
        FAIL = FAIL + 1
        io.stderr:write(string.format("[FAIL] %s: %s\n", tostring(name), tostring(detail or "false")))
    end
end

local fake_now = 1000.0
_G.TICK_LENGTH = 1 / 60
_G.KR_FL_VERSION = "8.2.0"
_G.love = {
    timer = { getTime = function() return fake_now end },
    system = { getOS = function() return "Windows" end },
    filesystem = { getSaveDirectory = function() return "." end },
}
_G.main = { handler = { active_item = nil } }
_G.game = { store = { paused = false, tick = 0, entities = {} } }
_G.main.handler.active_item = _G.game

package.loaded["socket"] = {
    gettime = function() return fake_now end,
    tcp = function() return nil, "stub" end,
    udp = function() return nil end,
    select = function() return {}, {} end,
    dns = { toip = function(h) return h end },
}
package.loaded["entity_db"] = { loaded = true, entities = {}, ensure_loaded = function() end, get_template = function() return nil end }
package.loaded["grid_db"] = {}
package.loaded["data.map_data"] = { hero_data = {} }
package.loaded["hump.signal"] = { register = function() end, emit = function() end }
package.loaded["klua.macros"] = { clamp = function(a, b, x) return math.max(a, math.min(b, x)) end, round = function(x) return math.floor(x + 0.5) end }
package.loaded["kr_mp.fonts"] = { get = function() return {} end }
package.loaded["kr_mp.ui_assets"] = { play_sfx = function() end }
package.loaded["kr_mp.lobby_prefs"] = { FIELD_SPECS = {} }
package.loaded["kr_mp.autotest"] = {
    is_active = function() return false end,
    on_server_connect_failed = function() end,
    on_lan_connect_failed = function() end,
    on_peer_reconnected = function() end,
}
package.loaded["kr_mp.stage_flow"] = { reset = function() end }

local lockstep = require("kr_mp.lockstep")
local ls_reconnect = require("kr_mp.lockstep_reconnect")
local lobby_net = require("kr_mp.lobby_net")
local lobby_room = require("kr_mp.lobby_room")
local tcp_stream = require("kr_mp.tcp_stream")
local net_lan = require("kr_mp.net_lan")
local net_online = require("kr_mp.net_online")
local hooks = require("kr_mp.hooks")
local hooks_sim = require("kr_mp.hooks_sim")

-- ============================================================================
-- 1. Online Relay In-Match 0-Loading Hot-Resume (End-to-End State Machine)
-- ============================================================================
do
    local sent_pkts = {}
    local connect_calls = {}
    local cold_prepare_calls = 0
    local toasts = {}
    local is_conn = true

    local mock_tr = {
        is_online = function() return true end,
        is_connected = function() return is_conn end,
        is_connecting = function() return false end,
        get_server_addr = function() return "relay.example.com:17780" end,
        connect_online = function(_, addr, port, silent)
            connect_calls[#connect_calls + 1] = { addr = addr, port = port, silent = silent }
            is_conn = true
            return true, "connected"
        end,
        send = function(_, pkt)
            sent_pkts[#sent_pkts + 1] = pkt
            return true
        end,
        close = function() is_conn = false end,
    }
    local mock_ov = { show_toast = function(_, msg) toasts[#toasts + 1] = msg end }
    local mock_boot = { log = function() end }

    lockstep:init(mock_boot, mock_tr, nil, mock_ov)
    lockstep:begin_loading(2, { match_id = "online-m1", seed = 77, level_idx = 101, turn_ticks = 3, input_delay_turns = 2 })
    lockstep.phase = "RUNNING"
    lockstep.current_turn = 10
    lockstep.next_send_turn = 13
    lockstep.turns_received[10] = { [1] = {}, [2] = {} }
    lockstep.turns_received[11] = { [2] = { { op = "HERO_RALLY", wx = 200, wy = 300 } } }
    lockstep.turns_received[12] = { [2] = {} }

    local fake_lobby = {
        boot = mock_boot,
        transport = mock_tr,
        lockstep = lockstep,
        overlay = mock_ov,
        coop = {
            is_active = function() return true end,
            prepare_match = function() cold_prepare_calls = cold_prepare_calls + 1 end,
            leave_match = function() end,
        },
        role = "client",
        local_pid = 2,
        view = "room",
        server_connected = true,
        server_handshaking = false,
        server_input = "relay.example.com:17780",
        online_room_code = "ABCD",
        online_token = "tok_xyz",
        peer_connected = true,
        clear_saved_session = function() end,
    }
    function fake_lobby:on_online_connected() return lobby_net.on_online_connected(self) end
    function fake_lobby:connect_online_server(a, s) return lobby_net.connect_online_server(self, a, s) end
    function fake_lobby:flush_pending_online_action() return lobby_net.flush_pending_online_action(self) end
    function fake_lobby:on_message(msg)
        if self.lockstep and self.lockstep:on_message(msg) then return end
        if msg.t == "SERVER_HELLO" then
            self.server_connected = true
            self.server_handshaking = false
            self:flush_pending_online_action()
        elseif msg.t == "RECONNECT_STATE" and msg.cfg then
            self.coop:prepare_match(self.local_pid, msg.cfg, msg)
        end
    end

    -- 1a. Mid-match server_disconnected MUST hold WAIT_RECONNECT and arm auto-retry (NOT kill match!)
    is_conn = false
    lobby_net.dispatch_transport_events(fake_lobby, { { type = "server_disconnected", reason = "closed" } }, 100.0)
    check("hr_enters_wait_reconnect", lockstep.phase == "WAIT_RECONNECT" and _G.game.store.paused == true,
        tostring(lockstep.phase))
    check("hr_arms_auto_retry",
        fake_lobby.online_match_auto_retry ~= nil
        and fake_lobby.online_match_auto_retry.code == "ABCD"
        and fake_lobby.online_match_auto_retry.next_try_ts == 101.0)

    -- Before 1s backoff elapses: no retry yet
    lobby_net.tick_reconnect_timers(fake_lobby, 100.5)
    check("hr_waits_for_1s_backoff", #connect_calls == 0)

    -- At 101.0s: silent auto-retry connects -> sends HELLO
    sent_pkts = {}
    lobby_net.tick_reconnect_timers(fake_lobby, 101.0)
    check("hr_attempt1_connects_silently", #connect_calls == 1 and connect_calls[1].silent == true)
    check("hr_attempt1_sent_hello", #sent_pkts == 1 and sent_pkts[1].t == "HELLO")
    check("hr_backoff_advanced_to_2s", fake_lobby.online_match_auto_retry.next_try_ts == 103.0)

    -- 1b. SERVER_HELLO(hot_resume_ok=true) flushes pending hot_resume -> sends RECONNECT{hot_resume=true}
    sent_pkts = {}
    lobby_net.dispatch_transport_events(fake_lobby, {
        { type = "msg", msg = { t = "SERVER_HELLO", server_ver = "2.5.13", proto = 3, hot_resume_ok = true } },
    }, 101.1)
    check("hr_records_server_hot_resume_ok", fake_lobby.server_hot_resume_ok == true)
    check("hr_sends_hot_resume_reconnect",
        #sent_pkts == 1 and sent_pkts[1].t == "RECONNECT" and sent_pkts[1].hot_resume == true
        and sent_pkts[1].want_from_turn == 11 and sent_pkts[1].match_id == "online-m1",
        sent_pkts[1] and tostring(sent_pkts[1].t) or "none")

    -- 1c. Server responds with compact RECONNECT_STATE{hot_resume=true} + PEER_RECONNECTED{hot_resume=true}
    sent_pkts = {}
    lobby_net.dispatch_transport_events(fake_lobby, {
        {
            type = "msg",
            msg = {
                t = "RECONNECT_STATE",
                hot_resume = true,
                code = "ABCD",
                pid = 2,
                token = "tok_xyz",
                match_id = "online-m1",
                want_from_turn = 11,
                highest_complete_turn = 12,
                turns = { { turn = 11, c1 = { { op = "BUILD_TOWER", id = 5 } }, c2 = { { op = "HERO_RALLY", wx = 200, wy = 300 } } } },
                extra_turns = { { turn = 13, pid = 1, cmds = { { op = "SEND_WAVE" } } } },
                my_next_send_turn = 12,
                peer_ready = true,
                game_speed = 1,
                paused = false,
            },
        },
        {
            type = "msg",
            msg = { t = "PEER_RECONNECTED", pid = 2, hot_resume = true, paused = false, game_speed = 1 },
        },
    }, 101.2)
    check("hr_zero_loading_no_cold_prepare", cold_prepare_calls == 0, "cold_prepare=" .. tostring(cold_prepare_calls))
    check("hr_resumed_running_no_double_count",
        lockstep.phase == "RUNNING" and _G.game.store.paused == false and lockstep.hot_resume_count == 1,
        string.format("phase=%s count=%d", tostring(lockstep.phase), lockstep.hot_resume_count))
    check("hr_filled_sparse_and_inflight",
        lockstep.turns_received[11][1][1].op == "BUILD_TOWER"
        and #lockstep.turns_received[12][1] == 0
        and lockstep.turns_received[13][1][1].op == "SEND_WAVE")
    check("hr_resent_missing_local_turn_12", #sent_pkts == 1 and sent_pkts[1].t == "TURN" and sent_pkts[1].turn == 12)
    check("hr_cleared_auto_retry", fake_lobby.online_match_auto_retry == nil and fake_lobby._pending_online_hot_resume == false)

    -- 1d. Cold fallback: if old server returns standard RECONNECT_STATE (no hot_resume, has cfg), falls through to prepare_match
    lockstep.phase = "WAIT_RECONNECT"
    lobby_net.dispatch_transport_events(fake_lobby, {
        { type = "msg", msg = { t = "RECONNECT_STATE", code = "ABCD", pid = 2, cfg = { level_idx = 101 }, target_turn = 12 } },
    }, 102.0)
    check("hr_old_server_cold_fallback", cold_prepare_calls == 1, "cold_prepare=" .. tostring(cold_prepare_calls))
end

-- ============================================================================
-- 2. Jacobson/Karels EMA SRTT/RTTVAR + Asymmetric Hysteresis Bidirectional Buffer
-- ============================================================================
do
    -- 2a. Pre-match lobby_room.host_start_match uses EMA SRTT+jitter so 1 single 280ms spike on 20ms LAN doesn't lock 500ms!
    local fake_backend = {}
    tcp_stream.reset_io_buffers(fake_backend)
    for _ = 1, 10 do tcp_stream.record_rtt_sample(fake_backend, 20) end
    tcp_stream.record_rtt_sample(fake_backend, 280) -- transient single spike; raw rtt_ms=280, srtt~52.5, rttvar~65
    -- Follow with 2 normal 20ms pings so jitter settles slightly: raw=20, srtt~44.9, rttvar~42
    tcp_stream.record_rtt_sample(fake_backend, 20)
    local cfgs = {}
    local host_lobby = {
        role = "host", view = "room", peer_connected = true,
        room = { input_delay_turns = 2, towers = { 1, 2 }, heroes = { 53, 54 } },
        transport = {
            backend = fake_backend,
            is_online = function() return false end,
            get_rtt_ms = function() return 280 end, -- raw spike would have forced 500ms 10Hz!
            send = function(_, pkt) if pkt.t == "START_MATCH" then cfgs[#cfgs + 1] = pkt.cfg end return true end,
        },
        coop = { build_host_slot_snapshot = function() return {} end, prepare_match = function() end },
        boot = { log = function() end },
        overlay = { show_toast = function() end },
        save_prefs = function() end,
        is_room_link_alive = function() return true end,
    }
    check("ema_lobby_not_tricked_into_500ms",
        lobby_room.host_start_match(host_lobby, false) == true
        and cfgs[1] and cfgs[1].turn_ticks == 3 and cfgs[1].weak_net == 0
        and cfgs[1].floor_delay_turns == 2,
        cfgs[1] and string.format("tt=%d delay=%d floor=%s", cfgs[1].turn_ticks, cfgs[1].input_delay_turns, tostring(cfgs[1].floor_delay_turns)) or "nil")

    -- 2b. Proactive EMA upshift (srtt + 3*rttvar >= 85% of current buffer for 6s)
    local mock_tr2 = { is_online = function() return false end, is_connected = function() return true end, send = function() return true end }
    local toasts2 = {}
    lockstep:init({ log = function() end }, mock_tr2, nil, { show_toast = function(_, m) toasts2[#toasts2 + 1] = m end })
    lockstep:begin_loading(1, { match_id = "m-pace", seed = 5, level_idx = 101, turn_ticks = 3, input_delay_turns = 2, floor_delay_turns = 2 })
    lockstep.phase = "RUNNING"
    lockstep._allow_auto_bump_in_test = true
    lockstep.local_cmd_buf = {}

    -- At 100ms tier (delay=2): 85% threshold is 85ms. Feed steady 95ms samples from t=10..16.5s
    check("pace_up_s1", lockstep:feed_rtt_sample(95, 10.0) == false)
    check("pace_up_s2", lockstep:feed_rtt_sample(95, 11.0) == false)
    check("pace_up_s3_starts_timer", lockstep:feed_rtt_sample(95, 12.0) == false)
    check("pace_up_before_6s_blocked", lockstep:feed_rtt_sample(95, 17.5) == false)
    check("pace_up_at_6s_triggers", lockstep:feed_rtt_sample(95, 18.2) == true)
    check("pace_up_cmd_is_2_to_3",
        #lockstep.local_cmd_buf == 1 and lockstep.local_cmd_buf[1].op == "SYNC_DELAY"
        and lockstep.local_cmd_buf[1].delay == 3 and lockstep.local_cmd_buf[1].auto == true)
    lockstep:on_sync_delay_exec(3, 1, true)
    lockstep.local_cmd_buf = {}

    -- Bump artificially to 300ms (delay=6, floor still 2) to test deadband & 30s gentle downshift
    lockstep.input_delay_turns = 6
    lockstep._last_auto_bump_ts = 20.0
    lockstep._last_auto_drop_ts = 20.0
    lockstep._last_stall_ts = -999
    lockstep._pacing_samples = 10
    lockstep._pacing_srtt = 150.0 -- Next lower tier is 200ms (delay=4); 65% = 130ms; 85% = 170ms -> 150ms sits in deadband!
    lockstep._pacing_rttvar = 0.0
    lockstep._pacing_stable_since = nil
    check("pace_deadband_no_downshift_t60", ls_reconnect.evaluate_pacing(lockstep, 60.0) == false)
    check("pace_deadband_no_downshift_t100", ls_reconnect.evaluate_pacing(lockstep, 100.0) == false)

    -- Now network truly recovers: srtt=40ms, rttvar=5ms (eff=55ms <= 130ms, srtt+4*var=60 <= 140ms)
    lockstep._pacing_srtt = 40.0
    lockstep._pacing_rttvar = 5.0
    check("pace_down_starts_30s_window", ls_reconnect.evaluate_pacing(lockstep, 110.0) == false)
    check("pace_down_blocked_at_29s", ls_reconnect.evaluate_pacing(lockstep, 139.0) == false)
    check("pace_down_triggers_at_30s", ls_reconnect.evaluate_pacing(lockstep, 140.5) == true)
    check("pace_down_cmd_6_to_4",
        #lockstep.local_cmd_buf == 1 and lockstep.local_cmd_buf[1].delay == 4 and lockstep.local_cmd_buf[1].auto == true)
    toasts2 = {}
    lockstep:on_sync_delay_exec(4, 1, true)
    check("pace_down_toast_friendly", toasts2[1] and toasts2[1]:find("降档", 1, true) ~= nil, tostring(toasts2[1]))
    lockstep.local_cmd_buf = {}

    -- Rate cap: CANNOT drop again (4 -> 3) until another full 30s passes!
    check("pace_down_rate_capped_10s_later", ls_reconnect.evaluate_pacing(lockstep, 150.5) == false)
    check("pace_down_rate_capped_29s_later", ls_reconnect.evaluate_pacing(lockstep, 169.5) == false)

    -- Recent notable stall (>=180ms) resets the 30s stability window!
    ls_reconnect.on_net_stall_ended(lockstep, 170.0, 220)
    check("pace_stall_resets_downshift_window", ls_reconnect.evaluate_pacing(lockstep, 175.0) == false)
    check("pace_down_allowed_30s_after_stall_start", ls_reconnect.evaluate_pacing(lockstep, 200.5) == false) -- starts stable_since at 200.5
    check("pace_down_4_to_3_after_full_clean_30s", ls_reconnect.evaluate_pacing(lockstep, 231.0) == true)
    check("pace_down_cmd_4_to_3", lockstep.local_cmd_buf[1] and lockstep.local_cmd_buf[1].delay == 3)
    lockstep:on_sync_delay_exec(3, 1, true)
    lockstep.local_cmd_buf = {}

    -- Manual selection raises floor to 3 -> auto-downshift MUST NEVER drop below manual floor 3!
    lockstep:on_sync_delay_exec(3, 1, false)
    check("pace_manual_sets_floor", lockstep._min_auto_delay_turns == 3)
    check("pace_never_drops_below_manual_floor_1", ls_reconnect.evaluate_pacing(lockstep, 300.0) == false)
    check("pace_never_drops_below_manual_floor_2", ls_reconnect.evaluate_pacing(lockstep, 360.0) == false)
end

-- ============================================================================
-- 3. 12ms Time-Budgeted Headless Catch-Up (PC fast / Mobile safe / Audio mute / Zero hash leak)
-- ============================================================================
do
    -- 3a. Fast PC (0.05ms per tick) -> hits 120 steps/frame (4x faster than legacy hardcoded 30)
    local step_cost = 0.00005 -- 0.05ms
    local sim_ticks = 0
    local fake_hooks = {
        lockstep = {
            is_catching_up = function() return true end,
            blackbox_replay = false,
            can_step_tick = function() return true end,
        },
    }
    local fake_sim = {
        do_tick = function(self)
            sim_ticks = sim_ticks + 1
            self.store.tick = sim_ticks
            fake_now = fake_now + step_cost
        end,
        store = { tick = 0, paused = false, dt = 0, to = 0 },
    }
    hooks_sim._step_mp_update(fake_hooks, fake_sim, fake_sim.store, 1 / 60)
    check("catchup_fast_pc_reaches_120_steps", sim_ticks == 120, "stepped=" .. tostring(sim_ticks))

    -- 3b. Slow mobile (5ms per tick) -> runs min 4 steps (or stops right after 12ms budget, never freezes 150ms!)
    step_cost = 0.005 -- 5ms per tick -> 4 steps = 20ms, hits min_step=4 and breaks immediately!
    sim_ticks = 0
    fake_sim.store.tick = 0
    hooks_sim._step_mp_update(fake_hooks, fake_sim, fake_sim.store, 1 / 60)
    check("catchup_slow_mobile_stops_at_min_4", sim_ticks == 4, "stepped=" .. tostring(sim_ticks))

    -- Mid-range device (2.1ms per tick) -> 6 steps = 12.6ms >= 12ms budget -> stops right at 6!
    step_cost = 0.0021
    sim_ticks = 0
    fake_sim.store.tick = 0
    hooks_sim._step_mp_update(fake_hooks, fake_sim, fake_sim.store, 1 / 60)
    check("catchup_mid_device_stops_at_12ms_6_steps", sim_ticks == 6, "stepped=" .. tostring(sim_ticks))

    -- 3c. Headless catch-up audio suppression (blocks SFX bursts, preserves Music*, restores after catch-up)
    local played = {}
    local mock_sdb = {
        queue = function(_, id) played[#played + 1] = id end,
    }
    local catching = true
    hooks.lockstep = { is_catching_up = function() return catching end, blackbox_replay = false }
    hooks_sim.install_catchup_audio_guard(hooks, mock_sdb)
    mock_sdb:queue("ArrowRelease")
    mock_sdb:queue("DeathGoblin")
    mock_sdb:queue("MusicBattle_01")
    check("catchup_mutes_sfx_keeps_bgm", #played == 1 and played[1] == "MusicBattle_01", "played=" .. tostring(#played))
    catching = false
    mock_sdb:queue("ArrowRelease")
    check("catchup_restores_sfx_on_finish", #played == 2 and played[2] == "ArrowRelease", "played=" .. tostring(#played))

    -- 3d. lockstep:on_tick_end skips mid-catchup 30-tick local_hashes (zero leak), computes final hash once at target_tick
    local tr_c = { is_online = function() return true end, is_connected = function() return true end, send = function() return true end }
    lockstep:init({ log = function() end }, tr_c, nil, { show_toast = function() end })
    lockstep:begin_reconnect(2, { match_id = "m-cu", seed = 9, level_idx = 101, turn_ticks = 3, input_delay_turns = 2 }, {
        target_turn = 19, -- target_tick = 60
        my_next_send_turn = 20,
        turns = {},
        extra_turns = {},
    })
    lockstep.phase = "CATCHING_UP"
    local dummy_store = { tick = 30, entities = {}, player_gold = 100, lives = 20, wave_group_number = 1 }
    lockstep:on_tick_end(dummy_store)
    check("catchup_skips_mid_tick30_hash", lockstep.local_hashes[30] == nil and lockstep.last_hash_hex == "--------")
    dummy_store.tick = 60
    lockstep:on_tick_end(dummy_store)
    check("catchup_computes_final_tick60_hash",
        lockstep.phase == "WAIT_RECONNECT" and lockstep.last_hash_hex ~= "--------" and lockstep.local_hashes[60] ~= nil)

    -- Blackbox replay STILL computes every 30-tick hash!
    lockstep:begin_reconnect(1, { match_id = "m-bb", seed = 9, level_idx = 101, turn_ticks = 3, input_delay_turns = 2 }, {
        blackbox = true,
        target_turn = 19,
        stop_tick = 60,
        expected_hashes = {},
    })
    lockstep.phase = "CATCHING_UP"
    dummy_store.tick = 30
    lockstep:on_tick_end(dummy_store)
    check("blackbox_preserves_every_30_tick_hash", lockstep.local_hashes[30] ~= nil and lockstep.last_hash_hex ~= "--------")

    -- Explicit hash_log_file capture (e.g., M2 regression) ALSO preserves every 30-tick checkpoint without duplicating target_tick
    local written_lines = {}
    lockstep:begin_reconnect(2, { match_id = "m-hl", seed = 9, level_idx = 101, turn_ticks = 3, input_delay_turns = 2 }, {
        target_turn = 19, -- target_tick = 60
        my_next_send_turn = 20,
        turns = {},
        extra_turns = {},
    })
    lockstep.explicit_hash_log = true
    lockstep.hash_log_file = {
        write = function(_, s) written_lines[#written_lines + 1] = s end,
        flush = function() end,
        close = function() end,
    }
    lockstep.phase = "CATCHING_UP"
    dummy_store.tick = 30
    lockstep:on_tick_end(dummy_store)
    dummy_store.tick = 60
    lockstep:on_tick_end(dummy_store)
    lockstep.hash_log_file = nil
    lockstep.explicit_hash_log = false
    check("hash_log_file_preserves_catchup_checkpoints_no_dup",
        #written_lines == 2 and lockstep.local_hashes[30] ~= nil and lockstep.local_hashes[60] ~= nil,
        "lines=" .. tostring(#written_lines))
end

-- ============================================================================
-- 4. Zero-Closure 60Hz Hot-Path & Constitution Line-Limit / Glyph Guard
-- ============================================================================
do
    local lan = net_lan.new({ log = function() end })
    local onl = net_online.new({ log = function() end })
    check("net_lan_reusable_callbacks",
        type(lan._on_send_err) == "function" and type(lan._get_peer_sock) == "function" and type(lan._pump_opts) == "table")
    check("net_online_reusable_callbacks",
        type(onl._on_send_err) == "function" and type(onl._get_sock) == "function" and type(onl._pump_opts) == "table")
    local lan_opts_ref = lan._pump_opts
    local onl_opts_ref = onl._pump_opts
    lan:poll()
    onl:poll()
    check("hot_path_zero_reallocation", lan._pump_opts == lan_opts_ref and onl._pump_opts == onl_opts_ref)

    -- Check all P1-2 modified client Lua files are <= 1,000 lines and contain zero U+2713 checkmarks
    local p12_files = {
        "client/kr_mp/lockstep.lua",
        "client/kr_mp/lockstep_reconnect.lua",
        "client/kr_mp/tcp_stream.lua",
        "client/kr_mp/net_lan.lua",
        "client/kr_mp/net_online.lua",
        "client/kr_mp/hooks_sim.lua",
        "client/kr_mp/lobby_net.lua",
        "client/kr_mp/lobby_room.lua",
    }
    for _, rel in ipairs(p12_files) do
        local f = assert(io.open(_KR_REPO .. "/" .. rel, "rb"))
        local content = f:read("*a")
        f:close()
        local nlines = 0
        for _ in content:gmatch("\n") do nlines = nlines + 1 end
        if #content > 0 and content:sub(-1) ~= "\n" then nlines = nlines + 1 end
        check("line_limit_" .. rel, nlines <= 1000, string.format("%s has %d lines", rel, nlines))
        check("no_u2713_" .. rel, content:find("\226\156\147", 1, true) == nil, rel)
    end
end

print(string.format("VERIFY_P1_HOT_RESUME_AND_PACING: PASS=%d FAIL=%d", PASS, FAIL))
assert(FAIL == 0, "verify_p1_hot_resume_and_pacing failed: " .. tostring(FAIL))
