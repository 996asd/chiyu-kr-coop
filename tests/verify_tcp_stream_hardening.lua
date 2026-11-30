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

print(string.format("VERIFY_TCP_STREAM_HARDENING: PASS=%d FAIL=%d", PASS, FAIL))
assert(FAIL == 0, "tcp_stream hardening tests failed: " .. tostring(FAIL))
