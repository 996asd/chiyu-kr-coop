-- Unit test: TCP stream protocol hardening & SakuraFrp/LAN scanner crash prevention
-- Covers:
--   1) proto.decode rejects trailing non-whitespace garbage while keeping standard JSON parsing
--   2) tcp_stream.pump_connected NEVER crashes on JSON primitives (number/string/bool/null), arrays,
--      or tables without string `t` (reproduces KR-MP报错_PrevCrash_Crash_20261130_234157.json)
--   3) tcp_stream.pump_connected enforces recv_buf cap against non-newline binary flood
--   4) net_lan host drops HTTP/numeric probes, silent probes (6s timeout), and instant-EOF probes,
--      returns to listening, accepts a real 2P guest right after, and lobby_net suppresses noisy
--      "队友已断开连接" toast on unauthenticated probe drops (including during WAIT_RECONNECT).
local _KR_REPO = (os.getenv("KR_MP_REPO_ROOT") or "."):gsub("\\", "/")
package.path = _KR_REPO .. "/client/?.lua;" .. _KR_REPO .. "/client/?/init.lua;" .. package.path

-- Deterministic in-memory LuaSocket mock (standalone LuaJIT does not bundle LÖVE2D's socket.dll)
local fake_now = 1000.0
local pending_accepts = {}

local function make_mock_client_sock(chunks, peer_ip, eof_after_chunks)
    local idx = 1
    local closed = false
    local sent_buf = {}
    return {
        _sent = sent_buf,
        is_closed = function() return closed end,
        setoption = function() return 1 end,
        settimeout = function() return 1 end,
        getpeername = function() return peer_ip or "127.0.0.1", 54321 end,
        close = function() closed = true end,
        send = function(_, data, offset)
            if closed then return nil, "closed" end
            sent_buf[#sent_buf + 1] = data:sub(offset or 1)
            return #data
        end,
        receive = function()
            if closed then return nil, "closed", "" end
            if idx <= #chunks then
                local c = chunks[idx]
                idx = idx + 1
                if c == "__EOF__" then
                    closed = true
                    return nil, "closed", ""
                end
                return c, nil, nil
            end
            if eof_after_chunks then
                closed = true
                return nil, "closed", ""
            end
            return nil, "timeout", ""
        end,
    }
end

local function make_mock_server_sock()
    return {
        setoption = function() return 1 end,
        settimeout = function() return 1 end,
        bind = function() return 1 end,
        listen = function() return 1 end,
        close = function() end,
        accept = function()
            if #pending_accepts > 0 then
                return table.remove(pending_accepts, 1)
            end
            return nil, "timeout"
        end,
    }
end

package.loaded["socket"] = {
    gettime = function() return fake_now end,
    tcp = function() return make_mock_server_sock() end,
    udp = function() return nil end,
    select = function() return {}, {} end,
    dns = { toip = function(h) return h end },
}

local proto = require("kr_mp.proto")
local tcp_stream = require("kr_mp.tcp_stream")
local net_lan = require("kr_mp.net_lan")
local lobby_net = require("kr_mp.lobby_net")

local PASS, FAIL = 0, 0
local function check(name, cond, detail)
    if cond then
        PASS = PASS + 1
    else
        FAIL = FAIL + 1
        io.stderr:write(string.format("[FAIL] %s: %s\n", tostring(name), tostring(detail or "false")))
    end
end

-- === 1. proto.decode trailing garbage & primitive handling ===
do
    local v1, e1 = proto.decode('{"t":"PING","ts":123}\r\n')
    check("proto_valid_obj", type(v1) == "table" and v1.t == "PING" and e1 == nil, tostring(e1))

    local v2, e2 = proto.decode("123 abc")
    check("proto_trailing_num", v2 == nil and type(e2) == "string" and e2:find("trailing", 1, true) ~= nil, tostring(e2))

    local v3, e3 = proto.decode('{"t":"PING"} junk')
    check("proto_trailing_obj", v3 == nil and type(e3) == "string" and e3:find("trailing", 1, true) ~= nil, tostring(e3))

    local v4, e4 = proto.decode("0\r\n")
    check("proto_pure_num_ok", v4 == 0 and e4 == nil, tostring(v4) .. "/" .. tostring(e4))
end

-- === 2. tcp_stream.pump_connected rejects non-object & non-string-t JSON without crashing ===
do
    local payload = table.concat({
        "0\r\n",
        "123\n",
        "-42.5\n",
        '"just a string"\n',
        "true\n",
        "false\n",
        "null\n",
        "[1,2,3]\n",
        "{}\n",
        '{"t":999}\n',
        "\r\n",
        '{"t":"HELLO","name":"P2"}\n',
    })
    local fake_sock = make_mock_client_sock({ payload }, "127.0.0.1", false)
    local conn = { state = "connected", last_recv_ts = fake_now, last_ping_ts = fake_now }
    tcp_stream.reset_io_buffers(conn)
    function conn:send() return true end

    local events = {}
    local decoded_n = 0
    local malformed_errs = {}
    local disc = tcp_stream.pump_connected(conn, function() return fake_sock end, fake_now + 0.1, events, {
        on_msg_decoded = function() decoded_n = decoded_n + 1 end,
        on_malformed = function(err) malformed_errs[#malformed_errs + 1] = err end,
    })

    check("pump_no_crash_and_stays_up", disc == nil, tostring(disc))
    check("pump_all_10_bad_lines_rejected", #malformed_errs == 10, "got=" .. tostring(#malformed_errs))
    check("pump_first_err_mentions_number", malformed_errs[1] == "invalid_msg_type:number", tostring(malformed_errs[1]))
    check("pump_valid_hello_still_parsed", decoded_n == 1 and #events == 1 and events[1].msg.t == "HELLO",
        string.format("decoded=%d events=%d", decoded_n, #events))
    check("pump_malformed_count_reset_after_valid", conn.malformed_count == 0, tostring(conn.malformed_count))
end

-- === 3. tcp_stream.pump_connected enforces recv_buf cap against binary flood ===
do
    local big = string.rep("A", 2048)
    local fake_sock = make_mock_client_sock({ big, big, big }, "127.0.0.1", false)
    local conn = { state = "connected", last_recv_ts = fake_now, last_ping_ts = fake_now }
    tcp_stream.reset_io_buffers(conn)
    function conn:send() return true end

    local closed_reason = nil
    local events = {}
    local disc = tcp_stream.pump_connected(conn, function() return fake_sock end, fake_now + 0.1, events, {
        max_recv_buf = 4096,
        on_closed = function(r) closed_reason = r end,
    })
    check("pump_overflow_detected", disc == "recv_buf_overflow" and closed_reason == "recv_buf_overflow",
        tostring(disc) .. "/" .. tostring(closed_reason))
    check("pump_overflow_clears_buf", conn.recv_buf == "", "len=" .. tostring(#conn.recv_buf))
end

-- === 4. net_lan host drops probes cleanly & lobby_net suppresses noisy toasts ===
do
    local logs = {}
    local boot = { log = function(_, fmt, ...) logs[#logs + 1] = string.format(fmt, ...) end }
    local host = net_lan.new(boot)
    local ok_h, port = host:start_host(17777, { name = "TestHost" })
    check("lan_host_started", ok_h == true and port == 17777, tostring(port))

    local toasts = {}
    local fake_lobby = {
        role = "host",
        view = "room",
        peer_connected = false,
        peer_ready = false,
        peer_name = "等待 2P 加入...",
        overlay = { show_toast = function(_, msg) toasts[#toasts + 1] = msg end },
        on_message = function(self, msg) self._last_msg = msg end,
    }

    -- 4a. HTTP + numeric trailer "0\r\n" probe (exact reproduction of crash report!)
    local probe1 = make_mock_client_sock({ "GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n0\r\n" }, "127.0.0.1", false)
    pending_accepts[#pending_accepts + 1] = probe1
    local evs1 = host:poll()
    lobby_net.dispatch_transport_events(fake_lobby, evs1, fake_now)
    check("host_dropped_http_num_probe", host.state == "listening" and host.peer == nil and probe1.is_closed(),
        tostring(host.state))
    check("lobby_http_probe_no_toast", #toasts == 0 and fake_lobby.peer_name == "等待 2P 加入...",
        "toasts=" .. tostring(#toasts) .. " name=" .. tostring(fake_lobby.peer_name))

    -- 4b. Instant-EOF port scanner (connects and immediately closes without sending HELLO)
    local probe2 = make_mock_client_sock({ "__EOF__" }, "127.0.0.1", true)
    pending_accepts[#pending_accepts + 1] = probe2
    local evs2 = host:poll()
    local saw_probe_closed = false
    for _, ev in ipairs(evs2) do
        if ev.type == "peer_disconnected" and ev.reason == "probe_closed" then saw_probe_closed = true end
    end
    lobby_net.dispatch_transport_events(fake_lobby, evs2, fake_now)
    check("host_instant_eof_is_probe_closed", saw_probe_closed and host.state == "listening", tostring(saw_probe_closed))
    check("lobby_probe_closed_no_toast", #toasts == 0 and fake_lobby.peer_name == "等待 2P 加入...", tostring(#toasts))

    -- 4c. Silent probe that never sends KR-MP handshake times out at 6s
    local probe3 = make_mock_client_sock({}, "127.0.0.1", false)
    pending_accepts[#pending_accepts + 1] = probe3
    host:poll()
    check("silent_probe_accepted", host.peer == probe3 and host.ever_received_app_msg == false, "not accepted")
    fake_now = fake_now + 6.5
    local evs3 = host:poll()
    local saw_timeout_probe = false
    for _, ev in ipairs(evs3) do
        if ev.type == "peer_disconnected" and ev.reason == "invalid_probe" then saw_timeout_probe = true end
    end
    lobby_net.dispatch_transport_events(fake_lobby, evs3, fake_now)
    check("silent_probe_timed_out", saw_timeout_probe and host.state == "listening" and probe3.is_closed(),
        tostring(saw_timeout_probe))
    check("silent_probe_no_toast", #toasts == 0, "toasts=" .. tostring(#toasts))

    -- 4d. Probe during WAIT_RECONNECT does NOT re-trigger lockstep:on_peer_disconnected
    local rc_calls = 0
    fake_lobby.lockstep = {
        phase = "WAIT_RECONNECT",
        is_active = function() return true end,
        on_peer_disconnected = function() rc_calls = rc_calls + 1 end,
    }
    lobby_net.dispatch_transport_events(fake_lobby, { { type = "peer_disconnected", reason = "invalid_probe" } }, fake_now)
    check("probe_during_wait_reconnect_ignored", rc_calls == 0, "rc_calls=" .. tostring(rc_calls))
    fake_lobby.lockstep = nil

    -- 4e. Real 2P guest connects right after probes, completes HELLO + PING/PONG, then disconnects normally
    local guest = make_mock_client_sock({
        proto.encode({ t = "HELLO", proto = proto.PROTOCOL_VER, name = "RealP2" })
            .. proto.encode({ t = "PING", ts = fake_now }),
    }, "127.0.0.1", false)
    pending_accepts[#pending_accepts + 1] = guest
    local evs4 = host:poll()
    lobby_net.dispatch_transport_events(fake_lobby, evs4, fake_now)
    check("real_guest_hello_received",
        host.ever_received_app_msg == true and fake_lobby._last_msg and fake_lobby._last_msg.t == "HELLO",
        tostring(host.ever_received_app_msg))
    check("real_guest_pong_replied", #guest._sent >= 1 and guest._sent[1]:find('"PONG"', 1, true) ~= nil,
        tostring(guest._sent[1]))

    -- Real guest disconnects -> reason MUST be "closed" and MUST show toast
    guest:close()
    local evs5 = host:poll()
    local saw_normal_closed = false
    for _, ev in ipairs(evs5) do
        if ev.type == "peer_disconnected" and ev.reason == "closed" then saw_normal_closed = true end
    end
    lobby_net.dispatch_transport_events(fake_lobby, evs5, fake_now)
    check("real_guest_disconnect_normal", saw_normal_closed and #toasts == 1,
        tostring(saw_normal_closed) .. " toasts=" .. tostring(#toasts))

    host:close()
end

-- === 5. P0-1: Non-blocking TCP handshake must NOT false-refuse >80ms RTT on Android/POSIX or Windows ===
do
    local mock_writable = {}
    local orig_select = package.loaded["socket"].select
    package.loaded["socket"].select = function(_, wlist)
        return {}, mock_writable
    end

    local saved_android = _G.IS_ANDROID
    local saved_love = _G.love

    -- 5a. Android/POSIX: 150ms RTT handshake with nil getpeername() while EINPROGRESS MUST stay pending, then connect
    _G.IS_ANDROID = true
    _G.love = { system = { getOS = function() return "Android" end } }
    local peer_ready = false
    local a_sock = {
        setoption = function() return 1 end,
        settimeout = function() return 1 end,
        getpeername = function()
            if peer_ready then return "1.2.3.4", 17777 end
            return nil, "not connected"
        end,
        close = function() end,
    }
    local a_conn = {
        connecting_sock = a_sock,
        connect_started_ts = fake_now,
        connect_deadline = fake_now + 5.0,
        connect_saw_peer = false,
        state = "connecting",
    }
    mock_writable = {}
    local st1, err1 = tcp_stream.poll_connect(a_conn, fake_now + 0.15)
    check("p01_android_150ms_not_refused", st1 == "pending" and err1 == nil,
        tostring(st1) .. "/" .. tostring(err1))

    -- Even if connect_saw_peer were somehow set on Android, wait for select writable
    a_conn.connect_saw_peer = true
    local st1b = tcp_stream.poll_connect(a_conn, fake_now + 0.30)
    check("p01_android_ignores_winsock_heuristic", st1b == "pending", tostring(st1b))

    -- When SYN-ACK completes on POSIX: writable + peer non-nil -> connected
    peer_ready = true
    mock_writable = { a_sock }
    local st2, sock2 = tcp_stream.poll_connect(a_conn, fake_now + 0.16)
    check("p01_android_connects_when_writable", st2 == "connected" and sock2 == a_sock,
        tostring(st2))

    -- Android real refused: writable + peer nil -> refused
    peer_ready = false
    local a_conn2 = {
        connecting_sock = a_sock,
        connect_started_ts = fake_now,
        connect_deadline = fake_now + 5.0,
        connect_saw_peer = false,
        state = "connecting",
    }
    mock_writable = { a_sock }
    local st3 = tcp_stream.poll_connect(a_conn2, fake_now + 0.04)
    check("p01_android_writable_nil_peer_refused", st3 == "refused", tostring(st3))

    -- 5b. Windows: slow 150ms handshake where peer was never seen MUST NOT false-refuse at 80ms
    _G.IS_ANDROID = false
    _G.love = { system = { getOS = function() return "Windows" end } }
    local w_peer = nil
    local w_sock = {
        setoption = function() return 1 end,
        settimeout = function() return 1 end,
        getpeername = function() return w_peer end,
        close = function() end,
    }
    local w_conn = {
        connecting_sock = w_sock,
        connect_started_ts = fake_now,
        connect_deadline = fake_now + 5.0,
        connect_saw_peer = false,
        state = "connecting",
    }
    mock_writable = {}
    local wst1 = tcp_stream.poll_connect(w_conn, fake_now + 0.15)
    check("p01_win_150ms_no_saw_peer_stays_pending", wst1 == "pending", tostring(wst1))

    -- Windows true Winsock refused: peer was initially non-nil (connect_saw_peer=true), then drops to nil
    w_peer = "127.0.0.1"
    local wst2 = tcp_stream.poll_connect(w_conn, fake_now + 0.16)
    check("p01_win_records_saw_peer", wst2 == "pending" and w_conn.connect_saw_peer == true, tostring(wst2))
    w_peer = nil
    local wst3 = tcp_stream.poll_connect(w_conn, fake_now + 0.18)
    check("p01_win_saw_peer_cleared_fast_refused", wst3 == "refused", tostring(wst3))

    package.loaded["socket"].select = orig_select
    _G.IS_ANDROID = saved_android
    _G.love = saved_love
end

-- === 6. P0-1: sakura_workers PROBE_WORKER_CODE & API_WORKER_CODE compile and handle 150ms latency ===
do
    local sakura_workers = require("kr_mp.sakura_workers")
    local fn_probe, perr = loadstring(sakura_workers.PROBE_WORKER_CODE)
    check("p01_probe_worker_compiles", type(fn_probe) == "function", tostring(perr))
    local fn_api, aerr = loadstring(sakura_workers.API_WORKER_CODE)
    check("p01_api_worker_compiles", type(fn_api) == "function", tostring(aerr))

    -- Execute PROBE_WORKER_CODE in sequential blocking fallback mode (no love.thread.newThread)
    local pushed = nil
    local saved_love = _G.love
    local saved_sock = package.loaded["socket"]
    local sim_t = 2000.0
    _G.love = {
        thread = {
            getChannel = function()
                return { push = function(_, v) pushed = v end }
            end,
        },
    }
    package.loaded["socket"] = {
        gettime = function() return sim_t end,
        sleep = function(dt) sim_t = sim_t + (dt or 0) end,
        dns = {
            toip = function(h)
                if h == "frp-test.com" then return "10.0.0.1" end
                if h == "dx.frp-test.com" then return "10.0.0.2" end
                if h == "yd.frp-test.com" then return "10.0.0.3" end
                return nil
            end,
        },
        tcp = function()
            local to_val = 0
            return {
                settimeout = function(_, t) to_val = t end,
                connect = function(_, ip)
                    check("p01_probe_uses_blocking_timeout", to_val and to_val >= 2.0, tostring(to_val))
                    if ip == "10.0.0.1" then
                        sim_t = sim_t + 0.18 -- 180ms high-latency valid node (previously killed at 120ms!)
                        return 1
                    elseif ip == "10.0.0.2" then
                        sim_t = sim_t + 0.02
                        return nil, "connection refused"
                    else
                        sim_t = sim_t + 2.2
                        return nil, "timeout"
                    end
                end,
                close = function() end,
            }
        end,
    }
    fn_probe("test_probe_ch", 42, "frp-test.com", 54321)
    _G.love = saved_love
    package.loaded["socket"] = saved_sock

    check("p01_probe_180ms_node_ok",
        pushed and pushed.ok and pushed.results.default.ok and pushed.results.default.ms >= 175
        and pushed.best == "default" and pushed.best_addr == "frp-test.com:54321",
        pushed and tostring(pushed.results.default.err or pushed.results.default.ms) or "nil")
    check("p01_probe_refused_fast_detected",
        pushed and pushed.results.dx.ok == false and pushed.results.dx.err == "refused",
        pushed and tostring(pushed.results.dx.err) or "nil")
    check("p01_probe_timeout_detected",
        pushed and pushed.results.yd.ok == false and pushed.results.yd.err == "timeout",
        pushed and tostring(pushed.results.yd.err) or "nil")
end

-- === 7. P1-2: 16KB Write Coalescing, EMA SRTT/RTTVAR & Stall Fast-Probe Watchdog ===
do
    -- 7a. O(1) ring queue coalesces multiple queued frames into 1 <=16KB sock:send() and splits cleanly above 16KB
    local sends = {}
    local coal_sock = {
        send = function(_, data, offset)
            sends[#sends + 1] = data:sub(offset or 1)
            return #data
        end,
    }
    local c = { state = "connected", rtt_ms = 20 }
    tcp_stream.reset_io_buffers(c)
    local line_a = '{"t":"TURN","turn":1}\n'
    local line_b = '{"t":"TURN","turn":2}\n'
    local line_c = '{"t":"PING","ts":1}\n'
    c.send_queue = { line_a, line_b, line_c }
    tcp_stream.flush_send(c, coal_sock)
    check("p12_coalesce_3_short_into_1_write", #sends == 1 and sends[1] == (line_a .. line_b .. line_c),
        "sends=" .. tostring(#sends))
    check("p12_queue_drained_and_cursors_reset",
        tcp_stream.get_send_queue_len(c) == 0 and c.send_head == 1 and c.send_tail == 0)

    -- Coalescing strictly respects 16KB cap (2 x 10KB lines must split into 2 writes, zero lost bytes)
    sends = {}
    local big1 = '{"t":"A","d":"' .. string.rep("X", 10 * 1024) .. '"}\n'
    local big2 = '{"t":"B","d":"' .. string.rep("Y", 10 * 1024) .. '"}\n'
    c.send_queue = { big1, big2 }
    tcp_stream.flush_send(c, coal_sock)
    check("p12_coalesce_splits_over_16kb",
        #sends == 2 and sends[1] == big1 and sends[2] == big2,
        "sends=" .. tostring(#sends))

    -- 7b. Jacobson/Karels EMA SRTT & RTTVAR absorbs a single transient spike
    local ec = {}
    tcp_stream.reset_io_buffers(ec)
    for _ = 1, 8 do tcp_stream.record_rtt_sample(ec, 20) end
    local srtt0, var0 = tcp_stream.get_rtt_stats(ec)
    check("p12_ema_steady_20ms", math.abs(srtt0 - 20) < 0.01 and var0 < 0.01, tostring(srtt0) .. "/" .. tostring(var0))
    tcp_stream.record_rtt_sample(ec, 260)
    local srtt1, var1, raw1 = tcp_stream.get_rtt_stats(ec)
    check("p12_ema_absorbs_single_spike", raw1 == 260 and srtt1 < 60 and var1 > 40,
        string.format("srtt=%.1f var=%.1f raw=%d", srtt1, var1, raw1))

    -- 7c. Stall-period fast probe PING (>2.5s silence) and faster 8s half-open watchdog
    local probe_pings = 0
    local idle_sock = {
        receive = function() return nil, "timeout" end,
        send = function(_, data) return #data end,
    }
    local fake_ls = { waiting_for_peer = true, wait_start_ts = 100.0, is_weak_net = function() return false end }
    local sc = {
        boot = { lockstep = fake_ls },
        state = "connected",
        last_recv_ts = 100.0,
        last_ping_ts = 100.0,
        send = function(_, msg)
            if msg and msg.t == "PING" then probe_pings = probe_pings + 1 end
            return true
        end,
    }
    tcp_stream.reset_io_buffers(sc)
    check("p12_stall_probe_fires_after_2_5s",
        tcp_stream.pump_connected(sc, function() return idle_sock end, 102.6, {}) == nil
        and probe_pings == 1 and sc.stall_probe_count == 1,
        "probes=" .. tostring(probe_pings))
    check("p12_stall_probe_2nd_arms_fast_wd",
        tcp_stream.pump_connected(sc, function() return idle_sock end, 103.7, {}) == nil
        and sc.stall_probe_count == 2 and tcp_stream.get_watchdog_sec(sc) == 8.0,
        "wd=" .. tostring(tcp_stream.get_watchdog_sec(sc)))
    check("p12_stall_fast_wd_trips_at_8s",
        tcp_stream.pump_connected(sc, function() return idle_sock end, 108.1, {}) == "watchdog_timeout",
        "expected watchdog_timeout at 8.1s")
end

-- === 8. Regression: Host disconnect (closed / watchdog_timeout / msg+EOF) MUST NEVER log "Guest connected from ?" ===
do
    local logs = {}
    local boot = { log = function(_, fmt, ...) logs[#logs + 1] = string.format(fmt, ...) end }
    local host = net_lan.new(boot)
    local ok_h = host:start_host(17777, { name = "DisconnectNoGhostConnect" })
    check("d8_host_started", ok_h == true, "start_host failed")

    local function count_logs(substr)
        local n = 0
        for i = 1, #logs do
            if logs[i]:find(substr, 1, true) then n = n + 1 end
        end
        return n
    end

    local function count_ev(evs, ev_type)
        local n = 0
        for i = 1, #evs do
            if evs[i].type == ev_type then n = n + 1 end
        end
        return n
    end

    -- 8a. Connected guest -> clean EOF ("closed"): zero bogus peer_connected or "Guest connected from ?"
    local g1 = make_mock_client_sock({
        proto.encode({ t = "HELLO", proto = proto.PROTOCOL_VER, name = "P2_EOF" }),
    }, "192.168.1.22", false)
    pending_accepts[#pending_accepts + 1] = g1
    local evs_c1 = host:poll()
    check("d8a_guest1_connected_once",
        count_ev(evs_c1, "peer_connected") == 1 and evs_c1[1].ip == "192.168.1.22"
        and count_logs("Guest connected from 192.168.1.22") == 1,
        "conn_ev=" .. tostring(count_ev(evs_c1, "peer_connected")))

    g1:close()
    local evs_d1 = host:poll()
    check("d8a_eof_no_ghost_peer_connected_event",
        count_ev(evs_d1, "peer_connected") == 0 and count_ev(evs_d1, "peer_disconnected") == 1
        and evs_d1[1].reason == "closed",
        string.format("conn=%d disc=%d", count_ev(evs_d1, "peer_connected"), count_ev(evs_d1, "peer_disconnected")))
    check("d8a_eof_no_ghost_log_and_flags_reset",
        count_logs("Guest connected from ?") == 0
        and host.ever_received_app_msg == false and host._peer_connected_emitted == false,
        "ghost_logs=" .. tostring(count_logs("Guest connected from ?"))
        .. " ever=" .. tostring(host.ever_received_app_msg))

    -- 8b. Connected guest -> dead-link watchdog timeout: zero bogus peer_connected or "Guest connected from ?"
    local g2 = make_mock_client_sock({
        proto.encode({ t = "HELLO", proto = proto.PROTOCOL_VER, name = "P2_WD" }),
    }, "192.168.1.33", false)
    pending_accepts[#pending_accepts + 1] = g2
    local evs_c2 = host:poll()
    check("d8b_guest2_connected_once",
        count_ev(evs_c2, "peer_connected") == 1 and count_logs("Guest connected from 192.168.1.33") == 1,
        "conn_ev=" .. tostring(count_ev(evs_c2, "peer_connected")))

    -- Advance clock cleanly in small steps (<1.5s) so stall guard does not stretch watchdog
    for _ = 1, 13 do
        fake_now = fake_now + 1.0
        local evs_step = host:poll()
        if count_ev(evs_step, "peer_disconnected") > 0 then
            check("d8b_watchdog_no_ghost_peer_connected",
                count_ev(evs_step, "peer_connected") == 0 and evs_step[1].reason == "watchdog_timeout",
                string.format("conn=%d reason=%s", count_ev(evs_step, "peer_connected"), tostring(evs_step[1].reason)))
            break
        end
    end
    check("d8b_watchdog_no_ghost_log_and_flags_reset",
        host.peer == nil and count_logs("Guest connected from ?") == 0
        and host.ever_received_app_msg == false and host._peer_connected_emitted == false,
        "peer=" .. tostring(host.peer) .. " ghost_logs=" .. tostring(count_logs("Guest connected from ?")))

    -- 8c. Connected guest sends final TURN + closes in the SAME poll(): delivers msg + peer_disconnected, NO ghost connect
    local g3_chunks = { proto.encode({ t = "HELLO", proto = proto.PROTOCOL_VER, name = "P2_FIN" }) }
    local g3 = make_mock_client_sock(g3_chunks, "192.168.1.44", false)
    pending_accepts[#pending_accepts + 1] = g3
    local evs_c3 = host:poll()
    check("d8c_guest3_connected_once", count_ev(evs_c3, "peer_connected") == 1, "conn")

    g3_chunks[#g3_chunks + 1] = proto.encode({ t = "TURN", turn = 77 })
    g3_chunks[#g3_chunks + 1] = "__EOF__"
    local evs_d3 = host:poll()
    check("d8c_msg_and_eof_same_poll_no_ghost_connect",
        count_ev(evs_d3, "peer_connected") == 0
        and count_ev(evs_d3, "msg") == 1
        and count_ev(evs_d3, "peer_disconnected") == 1
        and count_logs("Guest connected from ?") == 0
        and host.ever_received_app_msg == false
        and host._peer_connected_emitted == false,
        string.format("conn=%d msg=%d disc=%d ghost=%d ever=%s",
            count_ev(evs_d3, "peer_connected"), count_ev(evs_d3, "msg"),
            count_ev(evs_d3, "peer_disconnected"), count_logs("Guest connected from ?"),
            tostring(host.ever_received_app_msg)))

    host:close()
end

print(string.format("VERIFY_TCP_STREAM_HARDENING: PASS=%d FAIL=%d", PASS, FAIL))
assert(FAIL == 0, "tcp_stream hardening tests failed: " .. tostring(FAIL))
