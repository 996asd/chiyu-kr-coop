-- Unit tests for Batch 2: Weak-Network / Campus Wi-Fi 500ms & 600ms Profile (Plan A)
package.path = "client/?.lua;client/?/init.lua;" .. package.path

local pass_count, fail_count = 0, 0
local function check(cond, msg)
    if cond then
        pass_count = pass_count + 1
    else
        fail_count = fail_count + 1
        print("FAIL: " .. tostring(msg))
    end
end

-- Stub minimal FL / LÖVE globals before requiring client modules
local fake_clock = 100.0
_G.TICK_LENGTH = 1 / 60
_G.KR_FL_VERSION = "8.2.0"
_G.love = {
    timer = { getTime = function() return fake_clock end },
    system = { getOS = function() return "Windows" end },
    filesystem = { getSaveDirectory = function() return "." end },
}

package.loaded["socket"] = {
    gettime = function() return fake_clock end,
    tcp = function() return nil, "stub" end,
    select = function() return {}, {} end,
}
package.loaded["entity_db"] = { loaded = true, entities = {}, ensure_loaded = function() end, get_template = function() return nil end }
package.loaded["grid_db"] = {}
package.loaded["data.map_data"] = { hero_data = {} }
package.loaded["hump.signal"] = { register = function() end, emit = function() end }
package.loaded["klua.macros"] = { clamp = function(a, b, x) return math.max(a, math.min(b, x)) end, round = function(x) return math.floor(x + 0.5) end }
package.loaded["kr_mp.fonts"] = { get = function() return {} end }
package.loaded["kr_mp.ui_assets"] = { play_sfx = function() end }
package.loaded["kr_mp.lobby_draw_sakura"] = { BTN_HANDLERS = {} }
package.loaded["kr_mp.lobby_draw_server"] = { BTN_HANDLERS = {} }
package.loaded["kr_mp.lobby_draw_report"] = { BTN_HANDLERS = {} }
package.loaded["kr_mp.lobby_draw_skills"] = { BTN_HANDLERS = {} }
package.loaded["kr_mp.updater"] = {}
package.loaded["kr_mp.lobby_prefs"] = { FIELD_SPECS = {} }
package.loaded["kr_mp.autotest"] = { is_active = function() return false end }
package.loaded["kr_mp.stage_flow"] = { reset = function() end }

local lobby_room = require("kr_mp.lobby_room")
local lobby_input = require("kr_mp.lobby_input")
local lockstep = require("kr_mp.lockstep")
local ls_reconnect = require("kr_mp.lockstep_reconnect")
local tcp_stream = require("kr_mp.tcp_stream")
local voice = require("kr_mp.voice")
local codec = require("kr_mp.voice_codec")
local proto = require("kr_mp.proto")

-- ============================================================================
-- 1. Lobby 6 Delay Tiers & Pre-Match 10Hz Macro-Turn Mapping
-- ============================================================================
check(#lobby_room.DELAY_TIERS == 6, "6 selectable lobby delay tiers")
check(lobby_room.DELAY_LABELS[9] == "缓冲:校园网500ms", "9-tier label is 缓冲:校园网500ms")
check(lobby_room.DELAY_LABELS[12] == "缓冲:极限600ms", "12-tier label is 缓冲:极限600ms")

check(lobby_room.normalize_delay_turns(1) == 2, "normalize(1) -> 2")
check(lobby_room.normalize_delay_turns(5) == 4, "normalize(5) -> 4")
check(lobby_room.normalize_delay_turns(8) == 6, "normalize(8) -> 6")
check(lobby_room.normalize_delay_turns(9) == 9, "normalize(9) -> 9")
check(lobby_room.normalize_delay_turns(11) == 9, "normalize(11) -> 9")
check(lobby_room.normalize_delay_turns(12) == 12, "normalize(12) -> 12")
check(lobby_room.normalize_delay_turns(99) == 12, "normalize(99) -> 12")

-- Full 6-tier cycle: 2 -> 3 -> 4 -> 6 -> 9 -> 12 -> 2
local seq = { 2 }
for _ = 1, 6 do seq[#seq + 1] = lobby_room.next_delay_tier(seq[#seq]) end
check(table.concat(seq, ",") == "2,3,4,6,9,12,2", "lobby next_delay_tier full cycle 2->3->4->6->9->12->2")

-- Pre-match timing resolution: standard 2/3/4/6 untouched @ 20Hz; 9 & 12 mapped to 10Hz macro-turns
local tt2, dt2, w2 = lobby_room.resolve_match_timing(2)
check(tt2 == 3 and dt2 == 2 and w2 == 0, "tier 2 -> turn_ticks=3, delay=2, weak=0 (20Hz untouched)")
local tt6, dt6, w6 = lobby_room.resolve_match_timing(6)
check(tt6 == 3 and dt6 == 6 and w6 == 0, "tier 6 -> turn_ticks=3, delay=6, weak=0 (20Hz untouched)")
local tt9, dt9, w9 = lobby_room.resolve_match_timing(9)
check(tt9 == 6 and dt9 == 5 and w9 == 1, "tier 9 -> turn_ticks=6, delay=5, weak=1 (500ms @ 10Hz)")
local tt12, dt12, w12 = lobby_room.resolve_match_timing(12)
check(tt12 == 6 and dt12 == 6 and w12 == 2, "tier 12 -> turn_ticks=6, delay=6, weak=2 (600ms @ 10Hz)")

-- host_start_match RTT auto-upgrade (>= 220ms -> 500ms 10Hz macro-turn) & low RTT unchanged
local launched_cfgs = {}
local host_toasts = {}
local fake_host = {
    role = "host", view = "room", peer_connected = true,
    room = { input_delay_turns = 2, towers = { 1, 2 }, heroes = { 53, 54 } },
    transport = {
        is_online = function() return false end,
        get_rtt_ms = function() return 250 end,
        send = function(_, pkt)
            if pkt.t == "START_MATCH" then launched_cfgs[#launched_cfgs + 1] = pkt.cfg end
            return true
        end,
    },
    coop = {
        build_host_slot_snapshot = function() return {} end,
        prepare_match = function() end,
    },
    boot = { log = function() end },
    overlay = { show_toast = function(_, m) host_toasts[#host_toasts + 1] = m end, clear_toast = function() end },
    save_prefs = function() end,
    broadcast_room_state = function() end,
    set_focus = function() end,
    is_room_link_alive = function() return true end,
}
check(lobby_room.host_start_match(fake_host, false) == true, "host_start_match succeeds under 250ms RTT")
check(launched_cfgs[1] and launched_cfgs[1].turn_ticks == 6 and launched_cfgs[1].input_delay_turns == 5 and launched_cfgs[1].weak_net == 1,
    "250ms RTT auto-upgrades match to 500ms 10Hz macro-turn (turn_ticks=6, delay=5, weak_net=1)")
check(fake_host.room.input_delay_turns == 9, "room input_delay_turns updated to 9 after 250ms auto-upgrade")

-- Guest patch accepts weak-net tier 12
check(lobby_room.apply_guest_patch(fake_host, { input_delay_turns = 12 }) == true, "apply_guest_patch accepts tier 12")
check(fake_host.room.input_delay_turns == 12, "Host room updated to tier 12 from guest patch")

-- Lobby delay_cycle button walks through weak-net tiers & emits weak-net toast
fake_host.room.input_delay_turns = 6
host_toasts = {}
lobby_input.handle_button(fake_host, { id = "delay_cycle" })
check(fake_host.room.input_delay_turns == 9, "delay_cycle steps 6 -> 9")
check(host_toasts[#host_toasts] and host_toasts[#host_toasts]:find("校园网", 1, true) ~= nil, "tier 9 toast mentions 校园网")
lobby_input.handle_button(fake_host, { id = "delay_cycle" })
check(fake_host.room.input_delay_turns == 12, "delay_cycle steps 9 -> 12")
lobby_input.handle_button(fake_host, { id = "delay_cycle" })
check(fake_host.room.input_delay_turns == 2, "delay_cycle wraps 12 -> 2")

-- ============================================================================
-- 2. Lockstep Weak-Net Detection, Dual-Cadence Cycle, Compact TURN & 96-Window
-- ============================================================================
local ls_sent = {}
local ls_toasts = {}
local mock_tr = {
    is_online = function() return false end,
    is_connected = function() return true end,
    send = function(_, pkt) ls_sent[#ls_sent + 1] = pkt; return true end,
}
local mock_ov = { show_toast = function(_, m) ls_toasts[#ls_toasts + 1] = m end }
local mock_boot = { log = function() end }

lockstep:init(mock_boot, mock_tr, nil, mock_ov)

-- 2a. Standard 20Hz mode (turn_ticks=3, delay=2) -> NOT weak-net; full TURN fields emitted
lockstep:begin_loading(1, { match_id = "m-std", seed = 1, level_idx = 101, turn_ticks = 3, input_delay_turns = 2 })
lockstep.phase = "RUNNING"
check(lockstep:is_weak_net() == false, "20Hz 100ms is NOT weak-net")
check(lockstep:get_delay_ms() == 100, "get_delay_ms() == 100 for 2x3")

lockstep.pending_hash_tick = 30
lockstep.pending_hash_hex = "ABCD1234"
lockstep.pending_hash_snap = "T=30 H=ABCD1234 G=100"
ls_sent = {}
lockstep:send_next_turn()
check(#ls_sent == 1 and type(ls_sent[1].cmds) == "table" and ls_sent[1].hs == "T=30 H=ABCD1234 G=100",
    "Standard mode preserves cmds={} and verbose hs field verbatim")

-- 20Hz live delay cycling covers all 6 tiers: 2 -> 3 -> 4 -> 6 -> 9 -> 12 -> 2
local c3 = { 2 }
for _ = 1, 6 do c3[#c3 + 1] = ls_reconnect.next_delay_turns(c3[#c3], 3, false) end
check(table.concat(c3, ",") == "2,3,4,6,9,12,2", "20Hz live delay cycle 2->3->4->6->9->12->2")

-- Hot-switching to 9 (450ms) in a 20Hz match activates is_weak_net()
lockstep:on_sync_delay_exec(9, 1, false)
check(lockstep.input_delay_turns == 9 and lockstep:get_delay_ms() == 450 and lockstep:is_weak_net() == true,
    "Live hot-switch to 9 turns (450ms) @ 20Hz activates weak-net mode")

-- 2b. 10Hz Macro-Turn Weak-Net Match (turn_ticks=6, delay=5 -> 500ms)
lockstep:begin_loading(1, { match_id = "m-weak", seed = 2, level_idx = 101, turn_ticks = 6, input_delay_turns = 5, weak_net = 1 })
lockstep.phase = "RUNNING"
check(lockstep:is_weak_net() == true, "10Hz 500ms IS weak-net")
check(lockstep:get_delay_ms() == 500, "get_delay_ms() == 500 for 5x6")

-- 10Hz live delay cycling: 5 -> 6 -> 2 -> 3 -> 5
local c6 = { 5 }
for _ = 1, 4 do c6[#c6 + 1] = ls_reconnect.next_delay_turns(c6[#c6], 6, false) end
check(table.concat(c6, ",") == "5,6,2,3,5", "10Hz live delay cycle 5->6->2->3->5")

-- Compact TURN packet when empty in weak-net mode: omits cmds & hs, keeps ht + hh
lockstep.pending_hash_tick = 30
lockstep.pending_hash_hex = "DEADBEEF"
lockstep.pending_hash_snap = "T=30 H=DEADBEEF VERBOSE_PAYLOAD"
ls_sent = {}
lockstep:send_next_turn()
check(#ls_sent == 1 and ls_sent[1].t == "TURN", "Weak-net emits TURN packet")
check(ls_sent[1].cmds == nil, "Weak-net compact TURN omits empty cmds")
check(ls_sent[1].ht == 30 and ls_sent[1].hh == "DEADBEEF" and ls_sent[1].hs == nil,
    "Weak-net compact TURN keeps ht+hh and omits verbose hs")

-- Non-empty turn in weak-net mode DOES include cmds
lockstep:queue_local_command({ op = "SEND_WAVE" })
ls_sent = {}
lockstep:send_next_turn()
check(#ls_sent == 1 and type(ls_sent[1].cmds) == "table" and #ls_sent[1].cmds == 1,
    "Weak-net non-empty TURN preserves cmds array")

-- Receiver cleanly decodes compact TURN packet (cmds == nil)
local compact_rx = { t = "TURN", turn = 10, pid = 2, ht = 60, hh = "11223344" }
check(lockstep:on_message(compact_rx) == true, "Receiver handles compact TURN without cmds/hs")
check(type(lockstep.turns_received[10]) == "table" and type(lockstep.turns_received[10][2]) == "table"
    and #lockstep.turns_received[10][2] == 0, "Compact TURN decoded into empty command list")
check(lockstep.remote_hashes[60] == "11223344", "Compact TURN remote hash recorded")

-- 96-turn sliding window in weak-net vs 32-turn window in standard mode
for t = 0, 105 do
    lockstep.turns_received[t] = { [1] = {}, [2] = {} }
end
lockstep:merge_turn_into_commands(100)
check(lockstep.turns_received[40] ~= nil, "Weak-net keeps turn t-60 inside 96-turn window")
check(lockstep.turns_received[4] == nil, "Weak-net evicts turn t-96")

-- 2x speed warning toast in weak-net mode (still switches deterministically)
ls_toasts = {}
lockstep:on_sync_speed(2, 1)
check(lockstep.game_speed == 2, "2x speed still allowed deterministically in weak-net")
check(ls_toasts[#ls_toasts] and ls_toasts[#ls_toasts]:find("弱网", 1, true) ~= nil,
    "2x speed shows gentle weak-net warning toast")

-- ============================================================================
-- 3. Host Auto-Bump Anti-Stall Protection & Cooldown
-- ============================================================================
lockstep:begin_loading(1, { match_id = "m-auto", seed = 3, level_idx = 101, turn_ticks = 3, input_delay_turns = 4 })
lockstep.phase = "RUNNING"
lockstep._allow_auto_bump_in_test = true
lockstep.local_cmd_buf = {}

check(ls_reconnect.on_net_stall_ended(lockstep, 10.0, 350) == false, "Stall <400ms ignored")
check(ls_reconnect.on_net_stall_ended(lockstep, 11.0, 450) == false, "1st stall >=400ms does not bump yet")
check(ls_reconnect.on_net_stall_ended(lockstep, 18.0, 520) == false, "2nd stall >=400ms does not bump yet")
check(ls_reconnect.on_net_stall_ended(lockstep, 25.0, 610) == true, "3rd stall >=400ms within 30s triggers auto-bump!")
check(#lockstep.local_cmd_buf == 1 and lockstep.local_cmd_buf[1].op == "SYNC_DELAY"
    and lockstep.local_cmd_buf[1].delay == 6 and lockstep.local_cmd_buf[1].auto == true,
    "Auto-bump queues deterministic SYNC_DELAY 4 -> 6 with auto=true")

-- Simulate execution of auto-bump & verify 45s cooldown blocks immediate re-bump
lockstep:on_sync_delay_exec(6, 1, true)
lockstep.local_cmd_buf = {}
check(ls_reconnect.on_net_stall_ended(lockstep, 35.0, 500) == false, "Cooldown stall #1 blocked")
check(ls_reconnect.on_net_stall_ended(lockstep, 40.0, 500) == false, "Cooldown stall #2 blocked")
check(ls_reconnect.on_net_stall_ended(lockstep, 50.0, 500) == false, "3rd stall within 45s cooldown blocked")

-- After 45s cooldown (25 + 45 = 70s), next 3 stalls bump 6 -> 9
lockstep._stall_ring = {}
ls_reconnect.on_net_stall_ended(lockstep, 75.0, 500)
ls_reconnect.on_net_stall_ended(lockstep, 80.0, 500)
check(ls_reconnect.on_net_stall_ended(lockstep, 85.0, 500) == true, "After 45s cooldown, 3 stalls bump 6 -> 9")
check(lockstep.local_cmd_buf[1] and lockstep.local_cmd_buf[1].delay == 9, "Auto-bump advances 6 -> 9")

-- Never wraps back to 2 at max tier (12)
lockstep.input_delay_turns = 12
lockstep._last_auto_bump_ts = -999
lockstep._stall_ring = {}
lockstep.local_cmd_buf = {}
ls_reconnect.on_net_stall_ended(lockstep, 200.0, 500)
ls_reconnect.on_net_stall_ended(lockstep, 205.0, 500)
check(ls_reconnect.on_net_stall_ended(lockstep, 210.0, 500) == false and #lockstep.local_cmd_buf == 0,
    "Auto-bump never wraps down from max tier 12")

-- Guest (P2) never triggers auto-bump
lockstep.local_pid = 2
lockstep.input_delay_turns = 2
lockstep._last_auto_bump_ts = -999
lockstep._stall_ring = {}
ls_reconnect.on_net_stall_ended(lockstep, 300.0, 500)
ls_reconnect.on_net_stall_ended(lockstep, 305.0, 500)
check(ls_reconnect.on_net_stall_ended(lockstep, 310.0, 500) == false, "P2 guest never initiates auto-bump")

-- ============================================================================
-- 4. Dynamic 22s Watchdog & Weak-Net Voice QoS (tcp_stream.lua)
-- ============================================================================
local fake_sock = {
    receive = function() return nil, "timeout" end,
    send = function(_, chunk) return #chunk end,
}

-- 4a. Normal mode -> 12s watchdog
lockstep:begin_loading(1, { match_id = "m-wd1", seed = 1, level_idx = 101, turn_ticks = 3, input_delay_turns = 2 })
lockstep.phase = "RUNNING"
local conn_std = {
    boot = { lockstep = lockstep, lobby = { room = { input_delay_turns = 2 } } },
    state = "connected",
    last_recv_ts = 100.0,
    last_ping_ts = 100.0,
    rtt_ms = 350,
    voice_dropped = 0,
    send = function() return true end,
}
tcp_stream.reset_io_buffers(conn_std)
check(tcp_stream.get_watchdog_sec(conn_std) == 12.0, "Standard mode watchdog is 12.0s")
check(tcp_stream.pump_connected(conn_std, function() return fake_sock end, 111.5, {}) == nil,
    "Standard mode alive at 11.5s")
check(tcp_stream.pump_connected(conn_std, function() return fake_sock end, 112.2, {}) == "watchdog_timeout",
    "Standard mode times out at 12.2s")

-- Normal mode allows voice even when rtt=350 and send_queue has 1 item (unchanged behavior)
conn_std.send_queue = { '{"t":"PING"}\n' }
conn_std.voice_queue = {}
check(tcp_stream.send(conn_std, fake_sock, { t = "VOICE", d = "AAAA", l = 50 }) == true,
    "Standard mode does not over-drop voice at send_queue=1")

-- 4b. Weak-net match -> 22s watchdog & strict voice QoS
lockstep:begin_loading(1, { match_id = "m-wd2", seed = 1, level_idx = 101, turn_ticks = 6, input_delay_turns = 5, weak_net = 1 })
lockstep.phase = "RUNNING"
local conn_wk = {
    boot = { lockstep = lockstep, lobby = { room = { input_delay_turns = 9 } } },
    state = "connected",
    last_recv_ts = 100.0,
    last_ping_ts = 100.0,
    rtt_ms = 120,
    voice_dropped = 0,
    send = function() return true end,
}
tcp_stream.reset_io_buffers(conn_wk)
check(tcp_stream.get_watchdog_sec(conn_wk) == 22.0, "Weak-net mode watchdog is 22.0s")
check(tcp_stream.pump_connected(conn_wk, function() return fake_sock end, 118.0, {}) == nil,
    "Weak-net stays alive at 18.0s silence (survives campus Wi-Fi spike!)")
check(tcp_stream.pump_connected(conn_wk, function() return fake_sock end, 122.2, {}) == "watchdog_timeout",
    "Weak-net times out cleanly at 22.2s silence")

-- Lobby weak-net room (before match starts) ALSO gets 22s watchdog
lockstep:reset()
local conn_lb_wk = { boot = { lockstep = lockstep, lobby = { room = { input_delay_turns = 9 } } } }
check(tcp_stream.get_watchdog_sec(conn_lb_wk) == 22.0, "Lobby room at 500ms tier gets 22.0s watchdog")

-- Weak-net voice QoS drops live audio when RTT >= 320ms or send_queue > 0, NEVER drops l == -1 compat tunnel
lockstep:begin_loading(1, { match_id = "m-wd3", seed = 1, level_idx = 101, turn_ticks = 6, input_delay_turns = 5, weak_net = 1 })
conn_wk.rtt_ms = 340
conn_wk.voice_dropped = 0
check(tcp_stream.send(conn_wk, fake_sock, { t = "VOICE", d = "AAAA", l = 50 }) == false and conn_wk.voice_dropped == 1,
    "Weak-net drops live audio when RTT >= 320ms to protect lockstep")
check(tcp_stream.send(conn_wk, fake_sock, { t = "VOICE", d = "!CHAT:aGk=", l = -1 }) == true,
    "Weak-net NEVER drops reliable VOICE(l=-1) compat tunnel")

-- ============================================================================
-- 5. Weak-Net 120ms (3x40ms) Voice Packing & Online Pipe Roundtrip
-- ============================================================================
local sample_adpcm = string.rep("\x12\x34\x56\x78", 81) -- 324 bytes = exact 40ms IMA-ADPCM frame
local v_sent = {}
local v_rx_bins = {}
local mock_v_online = true
local mock_v_rtt = 80
local mock_v_tr = {
    is_connected = function() return true end,
    is_online = function() return mock_v_online end,
    get_rtt_ms = function() return mock_v_rtt end,
    get_send_queue_len = function() return 0 end,
    send = function(_, pkt) v_sent[#v_sent + 1] = pkt; return true end,
}

voice.boot = { lockstep = lockstep, lobby = { room = { input_delay_turns = 9 } } }
voice.transport = mock_v_tr
voice.supported = true
voice.backend = "winmm"
voice.peer_muted = false
voice.ch_cmd = { push = function(_, ev) if ev.kind == "rx" then v_rx_bins[#v_rx_bins + 1] = ev.data end end }
voice:reset_tx_pack()

check(voice:get_tx_pack_target() == 3, "Weak-net voice packs 3x40ms (120ms) per packet")

-- Online mode: 3 frames -> 1 pipe-delimited packet (<= 2048 bytes, passes through ALL Go servers!)
v_sent = {}
voice:send_adpcm_frame(sample_adpcm, 0.5, 1.00)
voice:send_adpcm_frame(sample_adpcm, 0.6, 1.04)
check(#v_sent == 0, "After 2 frames in weak-net, packet buffered waiting for 3rd")
voice:send_adpcm_frame(sample_adpcm, 0.8, 1.08)
check(#v_sent == 1, "3rd frame emits single 120ms VOICE packet")
check(v_sent[1].d and v_sent[1].d:find("|", 1, true) ~= nil and #v_sent[1].d <= 2048,
    "Online 120ms VOICE uses pipe-delimited d <= 2048 bytes (got " .. tostring(#(v_sent[1].d or "")) .. ")")
check(v_sent[1].l == 80, "120ms VOICE uses peak level across 3 frames")

-- Receiver decodes pipe-delimited 3-frame packet back into 3 exact 324-byte ADPCM frames
v_rx_bins = {}
voice:on_voice_message(v_sent[1])
check(#v_rx_bins == 3 and #v_rx_bins[1] == 324 and #v_rx_bins[2] == 324 and #v_rx_bins[3] == 324,
    "Receiver decodes pipe-delimited 120ms VOICE into 3 exact 324-byte ADPCM frames")
check(v_rx_bins[1] == sample_adpcm and v_rx_bins[3] == sample_adpcm, "Decoded ADPCM frames match bit-for-bit")

-- LAN/Sakura direct mode: 3 frames -> d + d2 + d3 packet (100% v2.5.10 backward compatible for d/d2!)
mock_v_online = false
v_sent = {}
voice:reset_tx_pack()
voice:send_adpcm_frame(sample_adpcm, 0.4, 2.00)
voice:send_adpcm_frame(sample_adpcm, 0.5, 2.04)
voice:send_adpcm_frame(sample_adpcm, 0.7, 2.08)
check(#v_sent == 1 and v_sent[1].d and v_sent[1].d2 and v_sent[1].d3,
    "Direct LAN/Sakura 120ms VOICE emits d + d2 + d3 fields")
v_rx_bins = {}
voice:on_voice_message(v_sent[1])
check(#v_rx_bins == 3 and v_rx_bins[2] == sample_adpcm, "Receiver decodes d/d2/d3 into 3 exact frames")

-- Partial buffer flushes cleanly after 115ms timeout
v_sent = {}
voice:reset_tx_pack()
voice:send_adpcm_frame(sample_adpcm, 0.5, 3.00)
voice:flush_tx_pack(3.08, false)
check(#v_sent == 0, "Partial 120ms pack does not prematurely flush at 80ms")
voice:flush_tx_pack(3.13, false)
check(#v_sent == 1, "Partial 120ms pack flushes after 115ms timeout")

-- High RTT spike in weak-net drops voice frame cleanly & resets buffer
mock_v_rtt = 350
v_sent = {}
check(voice:send_adpcm_frame(sample_adpcm, 0.5, 4.00) == false and #v_sent == 0,
    "Weak-net drops voice frame when RTT >= 320ms")

-- ============================================================================
-- 6. Verify hooks_sim.lua Gentle Jitter-Buffer Refill Gate
-- ============================================================================
local sim_src = assert(io.open("client/kr_mp/hooks_sim.lua", "rb")):read("*a")
check(sim_src:find("_weak_refill_fc", 1, true) ~= nil and sim_src:find("is_weak_net", 1, true) ~= nil,
    "hooks_sim.lua includes weak-net-only gentle jitter-buffer refill")

-- Verify UTF-8 / no unsupported checkmark U+2713 across all modified Batch 2 files
local b2_files = {
    "client/kr_mp/lobby_room.lua",
    "client/kr_mp/lobby_input.lua",
    "client/kr_mp/lobby_draw.lua",
    "client/kr_mp/lockstep.lua",
    "client/kr_mp/lockstep_reconnect.lua",
    "client/kr_mp/commands.lua",
    "client/kr_mp/tcp_stream.lua",
    "client/kr_mp/hooks_sim.lua",
    "client/kr_mp/boot.lua",
    "client/kr_mp/overlay.lua",
    "client/kr_mp/voice.lua",
}
local bad_sym = false
local over_1000 = nil
for _, path in ipairs(b2_files) do
    local s = assert(io.open(path, "rb")):read("*a")
    if s:find("\226\156\147", 1, true) then bad_sym = true end
    local lines = 0
    for _ in s:gmatch("\n") do lines = lines + 1 end
    if lines > 1000 then over_1000 = path .. ":" .. tostring(lines) end
end
check(not bad_sym, "Zero unsupported U+2713 checkmarks in Batch 2 files")
check(over_1000 == nil, "All Batch 2 files <= 1,000 lines (violation=" .. tostring(over_1000) .. ")")

print(string.format("VERIFY_WEAK_NETWORK: PASS=%d FAIL=%d", pass_count, fail_count))
assert(fail_count == 0, "verify_weak_network had " .. tostring(fail_count) .. " failures")
