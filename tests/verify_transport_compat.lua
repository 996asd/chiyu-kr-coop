-- Unit test: Unified transport.lua compatibility relay envelope (P0 refactor verification)
-- Verifies single-source-of-truth encode_compat / send_compat / decode_compat for all 4 tunneled
-- signal types (!CHAT:, !PING:, !STAGE:, !PATCH:), real audio pass-through, malformed safety,
-- and zero socket dependency when requiring kr_mp.transport in pure-Lua tests.
local _KR_REPO = (os.getenv("KR_MP_REPO_ROOT") or "."):gsub("\\", "/")
package.path = _KR_REPO .. "/client/?.lua;" .. _KR_REPO .. "/client/?/init.lua;" .. package.path

local transport = require("kr_mp.transport")

local PASS, FAIL = 0, 0
local function check(name, cond, detail)
    if cond then
        PASS = PASS + 1
    else
        FAIL = FAIL + 1
        io.stderr:write(string.format("[FAIL] %s: %s\n", tostring(name), tostring(detail or "false")))
    end
end

-- 1. Chat compat round-trip (UTF-8 Chinese + shrink_fn overflow guard)
do
    local pkt, out_txt = transport.encode_compat("chat", "你好队友，补防空！")
    check("chat_pkt_wire", pkt and pkt.t == "VOICE" and pkt.l == -1 and pkt.d:sub(1, 6) == "!CHAT:", tostring(pkt and pkt.d))
    check("chat_out_txt", out_txt == "你好队友，补防空！", tostring(out_txt))
    pkt.pid = 2
    local kind, decoded = transport.decode_compat(pkt)
    check("chat_decode_roundtrip", kind == "chat" and decoded == "你好队友，补防空！", tostring(kind) .. "/" .. tostring(decoded))

    -- Oversized text triggers shrink_fn
    local huge = string.rep("A", 1600)
    local shrunk = false
    local pkt2, out2 = transport.encode_compat("chat", huge, {
        shrink_fn = function(s) shrunk = true; return s:sub(1, 60) end,
    })
    check("chat_shrink_triggered", shrunk == true and out2 == string.rep("A", 60) and #pkt2.d < 100, tostring(#pkt2.d))
end

-- 2. Ping compat round-trip (including negative coords & malformed !PING consumption)
do
    local pkt = transport.encode_compat("ping", { kind = "danger", wx = 512.5, wy = -12.0 })
    check("ping_pkt_wire", pkt and pkt.t == "VOICE" and pkt.l == -1 and pkt.d == "!PING:danger:512.5:-12.0", tostring(pkt and pkt.d))
    pkt.pid = 2
    local kind, data = transport.decode_compat(pkt)
    check("ping_decode_roundtrip",
        kind == "ping" and type(data) == "table" and data.pid == 2 and data.kind == "danger" and data.wx == 512.5 and data.wy == -12.0,
        tostring(kind))

    local mk, mdata = transport.decode_compat({ t = "VOICE", l = -1, d = "!PING:corrupt_payload" })
    check("ping_malformed_still_consumed", mk == "ping" and mdata == nil, tostring(mk) .. "/" .. tostring(mdata))
end

-- 3. Stage compat round-trip & bounds check
do
    local pkt = transport.encode_compat("stage", 142.8)
    check("stage_pkt_wire", pkt and pkt.t == "VOICE" and pkt.l == -1 and pkt.d == "!STAGE:142", tostring(pkt and pkt.d))
    local kind, lvl = transport.decode_compat(pkt)
    check("stage_decode_roundtrip", kind == "stage" and lvl == 142, tostring(kind) .. "/" .. tostring(lvl))

    check("stage_invalid_bounds_nil", transport.encode_compat("stage", 0) == nil and transport.encode_compat("stage", 1000) == nil)
    local bk, blvl = transport.decode_compat({ t = "VOICE", l = -1, d = "!STAGE:99999" })
    check("stage_oob_still_consumed", bk == "stage" and blvl == nil, tostring(bk) .. "/" .. tostring(blvl))
end

-- 4. Patch compat round-trip & malformed JSON safety
do
    local patch = { difficulty = 2, tower_era = "modern", hero_skills_p2 = { mode = "custom", levels = { 0, 3, 2, 1, 0 } } }
    local pkt = transport.encode_compat("patch", patch)
    check("patch_pkt_wire", pkt and pkt.t == "VOICE" and pkt.l == -1 and pkt.d:sub(1, 7) == "!PATCH:", tostring(pkt and pkt.d))
    local kind, dec = transport.decode_compat(pkt)
    check("patch_decode_roundtrip",
        kind == "patch" and type(dec) == "table" and dec.difficulty == 2 and dec.tower_era == "modern"
            and type(dec.hero_skills_p2) == "table" and dec.hero_skills_p2.levels[2] == 3,
        tostring(kind))

    local pk_bad, pval_bad = transport.decode_compat({ t = "VOICE", l = -1, d = "!PATCH:123" })
    check("patch_non_table_safe", pk_bad == "patch" and pval_bad == nil, tostring(pk_bad) .. "/" .. tostring(pval_bad))
end

-- 5. send_compat helper works on both mock transports and transport facade method
do
    local captured = {}
    local mock_tr = { send = function(_, p) captured[#captured + 1] = p; return true end }
    local ok = transport.send_compat(mock_tr, "stage", 88)
    check("send_compat_mock", ok == true and #captured == 1 and captured[1].d == "!STAGE:88", tostring(ok))

    local ok_bad = transport.send_compat(nil, "stage", 88)
    check("send_compat_nil_safe", ok_bad == false)
end

-- 6. Real audio VOICE packets & unknown l=-1 payloads are NOT misclassified
do
    local k1, d1 = transport.decode_compat({ t = "VOICE", pid = 2, l = 35, d = "!CHAT:AAAA" })
    check("audio_normal_l_not_intercepted", k1 == nil and d1 == nil, tostring(k1))

    local k2, d2 = transport.decode_compat({ t = "VOICE", pid = 2, l = -1, d = "UNKNOWN:foo" })
    check("unknown_prefix_not_intercepted", k2 == nil and d2 == nil, tostring(k2))

    local k3, d3 = transport.decode_compat(nil)
    check("nil_msg_safe", k3 == nil and d3 == nil)
end

-- 7. Full transport facade lifecycle: init, mode switching, LAN/Online delegation & queue stats
do
    local lan_closed, online_closed = 0, 0
    local lan_sent, online_sent = {}, {}
    local lan_advert = nil
    local lan_dropped = nil

    local mock_lan_inst = {
        state = "idle",
        role = "none",
        port = 17777,
        requested_port = 17777,
        port_drifted = false,
        rtt_ms = 14,
        last_error = nil,
        send_queue = { "a", "b" },
        voice_queue = { "v1" },
        active_chunk = "c1",
        start_host = function(self, port, advert)
            self.state = "connected"; self.role = "host"; self.port = port or 17777
            self.requested_port = port or 17777; self.port_drifted = (port == 17779)
            lan_advert = advert; return true
        end,
        update_advert = function(_, adv) lan_advert = adv end,
        start_scan = function() return true end,
        stop_scan = function() return true end,
        get_discovered_rooms = function() return { { ip = "192.168.1.5", port = 17777 } } end,
        connect = function(self, ip, port)
            self.state = "connected"; self.role = "client"; self.port = port or 17777; return true
        end,
        drop_peer_socket = function(_, reason, silent) lan_dropped = { reason, silent }; return true end,
        send = function(_, msg) lan_sent[#lan_sent + 1] = msg; return true end,
        poll = function() return { { t = "PING" } } end,
        close = function(self) lan_closed = lan_closed + 1; self.state = "idle"; self.role = "none" end,
    }

    local mock_online_inst = {
        state = "idle",
        role = "none",
        port = 17780,
        rtt_ms = 42,
        last_error = "none",
        send_queue = { "x" },
        voice_queue = {},
        active_chunk = nil,
        _addr = nil,
        connect = function(self, host, port)
            self.state = "connecting"; self.role = "client"; self.port = port or 17780
            self._addr = tostring(host) .. ":" .. tostring(self.port); return true
        end,
        is_connecting = function(self) return self.state == "connecting" end,
        get_server_addr = function(self) return self._addr end,
        send = function(_, msg) online_sent[#online_sent + 1] = msg; return true end,
        poll = function() return { { t = "ROOM_LIST" } } end,
        close = function(self) online_closed = online_closed + 1; self.state = "idle"; self.role = "none" end,
    }

    package.loaded["kr_mp.net_lan"] = { new = function() return mock_lan_inst end }
    package.loaded["kr_mp.net_online"] = { new = function() return mock_online_inst end }

    transport:init({ log = function() end })
    check("facade_init_lan", transport:get_mode() == "lan" and not transport:is_online())

    check("facade_host_lan", transport:host_lan(17779, { name = "RoomA" }) == true)
    check("facade_lan_state", transport:is_connected() and transport:get_role() == "host" and transport:is_port_drifted() and transport:get_requested_port() == 17779)
    check("facade_queue_len_lan", transport:get_send_queue_len() == 4, tostring(transport:get_send_queue_len()))
    check("facade_rtt_lan", transport:get_rtt_ms() == 14)

    transport:update_advert({ name = "RoomB" })
    check("facade_update_advert", lan_advert and lan_advert.name == "RoomB")
    check("facade_lan_rooms", #transport:get_lan_rooms() == 1)
    check("facade_drop_peer_lan", transport:drop_peer_socket("probe", true) == true and lan_dropped[1] == "probe")
    check("facade_send_lan", transport:send({ t = "HELLO" }) == true and #lan_sent == 1)
    check("facade_poll_lan", #transport:poll() == 1 and transport:poll()[1].t == "PING")

    -- Switching to Online must close LAN backend first!
    check("facade_connect_online", transport:connect_online("relay.example", 17780) == true)
    check("facade_switch_closed_lan", lan_closed == 1 and transport:is_online() and transport:get_mode() == "online")
    check("facade_online_connecting", transport:is_connecting() == true and transport:get_server_addr() == "relay.example:17780")
    check("facade_online_no_lan_drop", transport:drop_peer_socket("x", false) == false)
    check("facade_send_online", transport:send({ t = "LIST_ROOMS" }) == true and #online_sent == 1)
    check("facade_queue_len_online", transport:get_send_queue_len() == 1)
    check("facade_poll_online", #transport:poll() == 1 and transport:poll()[1].t == "ROOM_LIST")

    -- Unified close() closes BOTH backends
    transport:close()
    check("facade_close_both", lan_closed == 2 and online_closed == 1 and not transport:is_connected())
end

print(string.format("VERIFY_TRANSPORT_COMPAT: PASS=%d FAIL=%d", PASS, FAIL))
assert(FAIL == 0, "transport compat tests failed: " .. tostring(FAIL))
