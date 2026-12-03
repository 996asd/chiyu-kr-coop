-- KR-MP Shared Non-Blocking TCP Line-JSON Stream Engine
-- Shared by net_lan.lua (LAN / SakuraFrp direct) and net_online.lua (Go relay server)
-- Covers: async DNS via love.thread, non-blocking TCP handshake, anti-HoL QoS voice queue,
--         O(N) newline-delimited JSON framing, RTT PING/PONG, and 12s dead-link watchdog.
local socket = require("socket")
local proto = require("kr_mp.proto")

local M = {}

M._env_watchdog_sec = tonumber(os.getenv("KR_MP_WATCHDOG_SEC"))
M.WATCHDOG_SEC = M._env_watchdog_sec or 12.0
M.WATCHDOG_WEAK_SEC = tonumber(os.getenv("KR_MP_WATCHDOG_WEAK_SEC")) or 22.0
M.WATCHDOG_RECONNECT_SEC = tonumber(os.getenv("KR_MP_WATCHDOG_RECONNECT_SEC")) or 45.0
M.STALL_FAST_WD_SEC = 8.0
M.STALL_FAST_WD_WEAK_SEC = 14.0
M.STALL_PROBE_SILENCE_SEC = 2.5
M.STALL_PROBE_INTERVAL_SEC = 1.0
M.MAX_COALESCE_BYTES = 16 * 1024 -- 16 KB application-level TCP write coalescing cap
M.MAX_RECV_BUF = 4 * 1024 * 1024 -- 4 MB safety cap against non-newline binary probes

local EMPTY_OPTS = {}

-- O(1) ring-cursor queue helpers compatible with external/test direct table assignment (`conn.send_queue = { ... }`)
local function sync_queue_bounds(conn, q_key, h_key, t_key)
    local q = conn[q_key]
    if not q then return nil, 1, 0 end
    local h = conn[h_key] or 1
    local t = conn[t_key] or 0
    if (t < h or q[h] == nil) and #q > 0 then
        h = 1
        t = #q
        conn[h_key] = 1
        conn[t_key] = t
    elseif t >= h and q[h] == nil then
        h = 1
        t = 0
        conn[h_key] = 1
        conn[t_key] = 0
    end
    return q, h, t
end

local function queue_len(conn, q_key, h_key, t_key)
    local _, h, t = sync_queue_bounds(conn, q_key, h_key, t_key)
    if t < h then return 0 end
    return t - h + 1
end

local function queue_push(conn, q_key, h_key, t_key, val)
    local q = conn[q_key]
    if not q then
        q = {}
        conn[q_key] = q
        conn[h_key] = 1
        conn[t_key] = 0
    end
    local _, h, t = sync_queue_bounds(conn, q_key, h_key, t_key)
    t = t + 1
    q[t] = val
    conn[t_key] = t
    return t - h + 1
end

local function queue_pop(conn, q_key, h_key, t_key)
    local q, h, t = sync_queue_bounds(conn, q_key, h_key, t_key)
    if not q or t < h then return nil end
    local v = q[h]
    q[h] = nil
    h = h + 1
    if h > t then
        conn[h_key] = 1
        conn[t_key] = 0
    else
        conn[h_key] = h
    end
    return v
end

local function queue_peek(conn, q_key, h_key, t_key)
    local q, h, t = sync_queue_bounds(conn, q_key, h_key, t_key)
    if not q or t < h then return nil end
    return q[h]
end

local function queue_clear(conn, q_key, h_key, t_key)
    conn[q_key] = {}
    conn[h_key] = 1
    conn[t_key] = 0
end

local function coalesce_from_queue(conn, q_key, h_key, t_key)
    local first = queue_pop(conn, q_key, h_key, t_key)
    if not first then return nil end
    local total = #first
    if total >= M.MAX_COALESCE_BYTES then
        return first
    end
    local nxt = queue_peek(conn, q_key, h_key, t_key)
    if not nxt or (total + #nxt) > M.MAX_COALESCE_BYTES then
        return first
    end
    local parts = conn._coalesce_parts
    if not parts then
        parts = {}
        conn._coalesce_parts = parts
    end
    local n = 1
    parts[1] = first
    while nxt and (total + #nxt) <= M.MAX_COALESCE_BYTES do
        n = n + 1
        parts[n] = queue_pop(conn, q_key, h_key, t_key)
        total = total + #nxt
        nxt = queue_peek(conn, q_key, h_key, t_key)
    end
    local merged = table.concat(parts, "", 1, n)
    for i = 1, n do parts[i] = nil end
    return merged
end

M.DNS_WORKER_CODE = [[
local channel_name, seq, host = ...
local ch = love.thread.getChannel(channel_name)
local ok, sock = pcall(require, "socket")
if not ok or not sock or not sock.dns then
    ch:push({ seq = seq, host = host, ip = nil, err = "no_socket_dns" })
    return
end
local ip, err = sock.dns.toip(host)
ch:push({ seq = seq, host = host, ip = ip, err = err })
]]

function M.reset_io_buffers(conn)
    conn.recv_buf = ""
    conn.send_queue = {}
    conn.send_head = 1
    conn.send_tail = 0
    conn.voice_queue = {}
    conn.voice_head = 1
    conn.voice_tail = 0
    conn.active_chunk = nil
    conn.send_offset = 1
    conn.malformed_count = 0
    conn.stall_probe_count = 0
    conn.srtt_ms = nil
    conn.rttvar_ms = 0
    conn.jitter_ms = 0
    conn.rtt_samples = 0
end

-- Jacobson/Karels smoothed SRTT & RTTVAR (RFC 6298: alpha=1/8, beta=1/4)
function M.record_rtt_sample(conn, sample_ms)
    local r = tonumber(sample_ms)
    if not r or r ~= r then return end
    if r < 0 then r = 0 end
    conn.rtt_ms = math.floor(r + 0.5)
    local samples = (conn.rtt_samples or 0) + 1
    conn.rtt_samples = samples
    if samples == 1 or conn.srtt_ms == nil then
        conn.srtt_ms = r
        conn.rttvar_ms = 0
    else
        local diff = math.abs(r - conn.srtt_ms)
        conn.rttvar_ms = conn.rttvar_ms * 0.75 + diff * 0.25
        conn.srtt_ms = conn.srtt_ms * 0.875 + r * 0.125
    end
    conn.jitter_ms = conn.rttvar_ms
end

function M.get_rtt_stats(conn)
    if not conn then return 0, 0, 0, 0 end
    local raw = conn.rtt_ms or 0
    local samples = conn.rtt_samples or 0
    if samples > 0 and conn.srtt_ms ~= nil then
        return conn.srtt_ms, conn.rttvar_ms or 0, raw, samples
    end
    return raw, 0, raw, (raw > 0) and 1 or 0
end

function M.get_send_queue_len(conn)
    if not conn then return 0 end
    return queue_len(conn, "send_queue", "send_head", "send_tail")
end

function M.get_voice_queue_len(conn)
    if not conn then return 0 end
    return queue_len(conn, "voice_queue", "voice_head", "voice_tail")
end

function M.configure_socket(sock)
    pcall(sock.setoption, sock, "tcp-nodelay", true)
    pcall(sock.setoption, sock, "keepalive", true)
    sock:settimeout(0)
end

function M.is_lockstep_reconnecting(conn)
    local ls = conn and conn.boot and conn.boot.lockstep
    if not (ls and ls.active ~= false) then return false end
    local ph = ls.phase
    return ph == "WAIT_RECONNECT" or ph == "LOADING" or ph == "CATCHING_UP" or ls.reconnect_mode == true
end

function M.is_lockstep_waiting(conn)
    local ls = conn and conn.boot and conn.boot.lockstep
    if not (ls and ls.active ~= false and ls.waiting_for_peer == true) then return false end
    if M.is_lockstep_reconnecting(conn) then return false end
    return ls.phase == nil or ls.phase == "RUNNING"
end

function M.is_weak_net(conn)
    local ls = conn and conn.boot and conn.boot.lockstep
    if ls and ls.is_weak_net and ls:is_weak_net() then
        return true
    end
    local lb = conn and conn.boot and conn.boot.lobby
    if lb and lb.room and (tonumber(lb.room.input_delay_turns) or 0) >= 9 then
        return true
    end
    return false
end

function M.get_watchdog_sec(conn)
    if M._env_watchdog_sec then
        return M._env_watchdog_sec
    end
    local weak = M.is_weak_net(conn)
    if M.is_lockstep_reconnecting(conn) then
        local base = weak and M.WATCHDOG_WEAK_SEC or M.WATCHDOG_SEC
        return math.max(M.WATCHDOG_RECONNECT_SEC, base)
    end
    if M.is_lockstep_waiting(conn) and (conn.stall_probe_count or 0) >= 2 then
        return weak and M.STALL_FAST_WD_WEAK_SEC or M.STALL_FAST_WD_SEC
    end
    if weak then
        return M.WATCHDOG_WEAK_SEC
    end
    return M.WATCHDOG_SEC
end

-- Protect 12s watchdog against local main-thread stalls (e.g., FL level load/unload texture GC)
function M.protect_watchdog_stall(conn, now)
    if (conn.last_poll_ts or 0) > 0 then
        local gap = now - conn.last_poll_ts
        if gap > 1.5 and (conn.last_recv_ts or 0) > 0 then
            conn.last_recv_ts = conn.last_recv_ts + gap
        end
    end
    conn.last_poll_ts = now
end

function M.start_async_dns(conn, channel_name, target_host, timeout_sec)
    if not (love and love.thread and love.thread.newThread and conn.dns_channel) then
        return false
    end
    conn.connect_seq = (conn.connect_seq or 0) + 1
    local seq = conn.connect_seq
    local ok_th, th = pcall(love.thread.newThread, M.DNS_WORKER_CODE)
    if not ok_th or not th then
        return false
    end
    conn.state = "resolving"
    conn.connect_started_ts = socket.gettime()
    conn.connect_deadline = conn.connect_started_ts + (timeout_sec or 5.0)
    conn.last_error = nil
    th:start(channel_name, seq, target_host)
    return true
end

-- Returns: ("connected", sock) | ("connecting", sock) | ("error", err_str)
function M.begin_nonblocking_connect(conn, connect_ip, target_host, target_port, timeout_sec)
    local c, err = socket.tcp()
    if not c then
        return "error", "TCP 初始化失败: " .. tostring(err)
    end
    c:settimeout(0)
    local ok, cerr = c:connect(connect_ip, target_port)
    if ok == 1 then
        M.configure_socket(c)
        conn.connecting_sock = nil
        M.reset_io_buffers(conn)
        local now = socket.gettime()
        conn.last_ping_ts = now
        conn.last_recv_ts = now
        conn.last_error = nil
        return "connected", c
    end
    if cerr == "timeout" or cerr == "Operation already in progress" or cerr == "already in progress" then
        local now = socket.gettime()
        conn.connecting_sock = c
        conn.connect_target_host = target_host
        conn.connect_target_port = target_port
        conn.connect_target_ip = connect_ip
        conn.connect_started_ts = now
        conn.connect_deadline = now + (timeout_sec or 5.0)
        conn.connect_saw_peer = (c:getpeername() ~= nil)
        conn.state = "connecting"
        conn.last_error = nil
        return "connecting", c
    end
    pcall(c.close, c)
    return "error", cerr
end

-- Returns: ("resolved", ip) | ("failed", err) | ("timeout", "dns_timeout") | ("pending", nil)
function M.poll_dns(conn, now)
    if conn.dns_channel then
        while true do
            local res = conn.dns_channel:pop()
            if not res then break end
            if res.seq == conn.connect_seq then
                if res.ip then
                    return "resolved", res.ip
                end
                return "failed", res.err or "dns_failed"
            end
        end
    end
    if now >= (conn.connect_deadline or 0) then
        return "timeout", "dns_timeout"
    end
    return "pending", nil
end

-- Returns: ("connected", sock) | ("refused", "connection refused") | ("timeout", "timeout") | ("pending", nil)
function M.poll_connect(conn, now)
    local c = conn.connecting_sock
    if not c then return "pending", nil end
    local _, writable = socket.select(nil, { c }, 0)
    local peer = c:getpeername()
    if peer then
        conn.connect_saw_peer = true
    end
    if writable and #writable > 0 then
        if peer then
            M.configure_socket(c)
            conn.connecting_sock = nil
            M.reset_io_buffers(conn)
            conn.last_ping_ts = now
            conn.last_recv_ts = now
            conn.last_error = nil
            return "connected", c
        end
        return "refused", "connection refused"
    end
    -- On Windows Winsock, a failed non-blocking connect clears a previously non-nil getpeername()
    -- without firing writefds. Never apply a millisecond guess on Android/POSIX (EINPROGRESS legally
    -- returns nil getpeername() until SYN-ACK completes, so >80ms RTT would falsely trigger "refused").
    if not peer and (not proto.is_android()) and conn.connect_saw_peer then
        return "refused", "connection refused"
    end
    if now >= (conn.connect_deadline or 0) then
        return "timeout", "timeout"
    end
    return "pending", nil
end

function M.flush_send(conn, sock, on_error)
    if not sock then return end
    while true do
        if not conn.active_chunk then
            local slen = queue_len(conn, "send_queue", "send_head", "send_tail")
            if slen > 0 then
                conn.active_chunk = coalesce_from_queue(conn, "send_queue", "send_head", "send_tail")
                conn.send_offset = 1
            else
                local vlen = queue_len(conn, "voice_queue", "voice_head", "voice_tail")
                if vlen > 0 then
                    local weak = M.is_weak_net(conn)
                    if M.is_lockstep_waiting(conn) or (weak and ((conn.rtt_ms or 0) >= 320)) then
                        conn.voice_dropped = (conn.voice_dropped or 0) + vlen
                        queue_clear(conn, "voice_queue", "voice_head", "voice_tail")
                        break
                    end
                    conn.active_chunk = coalesce_from_queue(conn, "voice_queue", "voice_head", "voice_tail")
                    conn.send_offset = 1
                else
                    break
                end
            end
        end
        local sent, err, partial = sock:send(conn.active_chunk, conn.send_offset)
        if sent then
            conn.active_chunk = nil
            conn.send_offset = 1
        elseif err == "timeout" then
            if partial and partial >= conn.send_offset then
                conn.send_offset = partial + 1
            end
            break
        else
            if on_error then on_error(err) end
            break
        end
    end
end

function M.send(conn, sock, msg, on_error)
    if not sock or conn.state ~= "connected" then
        return false
    end
    if msg and msg.t == "VOICE" and msg.l ~= -1 then
        -- Anti-HoL QoS: always yield live audio to lockstep TURN/control traffic (l==-1 is reliable legacy chat fallback)
        local slen = queue_len(conn, "send_queue", "send_head", "send_tail")
        local vlen = queue_len(conn, "voice_queue", "voice_head", "voice_tail")
        local weak = M.is_weak_net(conn)
        local congested = weak
            and (slen > 0 or vlen >= 1 or (conn.rtt_ms or 0) >= 320)
            or (slen > 2 or vlen >= 2)
        if congested or M.is_lockstep_waiting(conn) then
            conn.voice_dropped = (conn.voice_dropped or 0) + 1
            return false
        end
        queue_push(conn, "voice_queue", "voice_head", "voice_tail", proto.encode(msg))
        M.flush_send(conn, sock, on_error)
        return true
    end
    queue_push(conn, "send_queue", "send_head", "send_tail", proto.encode(msg))
    M.flush_send(conn, sock, on_error)
    return true
end

-- Non-blocking receive + O(N) newline JSON framing + PING/PONG EMA RTT + 12s/22s (stall-fast 8s/14s) watchdog.
-- Returns disconnect reason string if the link closed/timed out, else nil.
function M.pump_connected(conn, get_sock, now, events, opts)
    opts = opts or EMPTY_OPTS
    local chunks = nil
    local closed_reason = nil
    for _ = 1, 64 do
        local sock = get_sock()
        if not sock then break end
        local data, err, partial = sock:receive(16384)
        local chunk = data or partial
        if chunk and #chunk > 0 then
            conn.last_recv_ts = now
            conn.stall_probe_count = 0
            if not chunks then
                chunks = (#conn.recv_buf > 0) and { conn.recv_buf, chunk } or { chunk }
            else
                chunks[#chunks + 1] = chunk
            end
        end
        if err == "closed" then
            closed_reason = opts.classify_eof and opts.classify_eof(now) or "closed"
            if opts.on_closed then opts.on_closed(closed_reason) end
            break
        elseif err == "timeout" or not data then
            break
        end
    end
    if chunks then
        conn.recv_buf = (#chunks == 1) and chunks[1] or table.concat(chunks)
    end

    local max_buf = opts.max_recv_buf or M.MAX_RECV_BUF
    if #conn.recv_buf > max_buf then
        conn.recv_buf = ""
        if opts.on_closed then opts.on_closed("recv_buf_overflow") end
        conn.pending_disconnect_reason = nil
        return "recv_buf_overflow"
    end

    if #conn.recv_buf > 0 then
        local pos = 1
        while true do
            local nl = conn.recv_buf:find("\n", pos, true)
            if not nl then break end
            local line = conn.recv_buf:sub(pos, nl - 1)
            pos = nl + 1
            if #line > 0 and line:byte(#line) == 13 then
                line = line:sub(1, #line - 1)
            end
            if #line > 0 then
                local msg, derr = proto.decode(line)
                if type(msg) == "table" and type(msg.t) == "string" then
                    conn.malformed_count = 0
                    if opts.on_msg_decoded then opts.on_msg_decoded(msg) end
                    if msg.t == "PING" then
                        conn:send({ t = "PONG", ts = msg.ts })
                    elseif msg.t == "PONG" and type(msg.ts) == "number" then
                        local sample = (socket.gettime() - msg.ts) * 1000
                        M.record_rtt_sample(conn, sample)
                        if conn.boot and conn.boot.diagnostics and conn.boot.diagnostics.record_rtt then
                            conn.boot.diagnostics:record_rtt(conn.rtt_ms)
                        end
                    else
                        events[#events + 1] = { type = "msg", msg = msg }
                    end
                else
                    local reason_err = derr or ("invalid_msg_type:" .. type(msg))
                    conn.malformed_count = (conn.malformed_count or 0) + 1
                    if opts.on_malformed and opts.on_malformed(reason_err, conn.malformed_count) == true then
                        conn.recv_buf = ""
                        conn.pending_disconnect_reason = nil
                        return "invalid_probe"
                    end
                end
            end
        end
        if pos > 1 then
            conn.recv_buf = conn.recv_buf:sub(pos)
        end
    end

    if closed_reason then
        conn.pending_disconnect_reason = nil
        return closed_reason
    end

    local sock = get_sock()
    if sock and conn.state == "connected" then
        local silence = ((conn.last_recv_ts or 0) > 0) and (now - conn.last_recv_ts) or 0
        local waiting = M.is_lockstep_waiting(conn)
        if not waiting then
            conn.stall_probe_count = 0
        elseif silence >= M.STALL_PROBE_SILENCE_SEC and (now - (conn.last_ping_ts or 0)) >= M.STALL_PROBE_INTERVAL_SEC then
            conn.last_ping_ts = now
            conn.stall_probe_count = (conn.stall_probe_count or 0) + 1
            conn:send({ t = "PING", ts = now })
        end

        local wd_sec = M.get_watchdog_sec(conn)
        if conn.state == "connected" and (conn.last_recv_ts or 0) > 0 and silence >= wd_sec then
            if opts.on_watchdog then opts.on_watchdog(silence) end
            conn.pending_disconnect_reason = nil
            return "watchdog_timeout"
        end

        if conn.state == "connected" and now - (conn.last_ping_ts or 0) >= 1.5 then
            conn.last_ping_ts = now
            conn:send({ t = "PING", ts = now })
        end
    end
    return nil
end

return M
