-- KR-MP Wave 2A Verification Suite: P1-1 (Sakura 3-Hop Self-Test / 4-Line Probe / Inline Banner / KRMP# Invites)
--                                 + P1-7 (Android Touch Ping / Hitbox Expansion / Narrow-Screen RTT / De-PC / IME & Soft-KB)
--                                 + 2A<->2B Cross-Group Contracts (War Table Level Mode + Compact Expandable Gold Transfer)
local _KR_REPO = (os.getenv("KR_MP_REPO_ROOT") or "."):gsub("\\", "/")
package.path = _KR_REPO .. "/client/?.lua;" .. _KR_REPO .. "/client/?/init.lua;" .. package.path

local pass_count, fail_count = 0, 0
local function check(name, cond, detail)
    if cond then
        pass_count = pass_count + 1
    else
        fail_count = fail_count + 1
        io.stderr:write(string.format("[FAIL] %s: %s\n", tostring(name), tostring(detail or "")))
    end
end

-- === Shared Controllable LÖVE2D & Socket Mocks ===
local fake_now = 1000.0
local fake_os = "Windows"
local win_w, win_h = 1280, 720
local clip_text = ""
local key_repeat_state = false
local down_keys = {}
local mock_mouse_x, mock_mouse_y = 0, 0
local pending_accepts = {}

local function make_font(sz)
    local h = math.max(10, math.floor((sz or 12) * 1.25))
    return {
        getHeight = function() return h end,
        getWidth = function(_, s)
            local str = tostring(s or "")
            local n = 0
            local i = 1
            while i <= #str do
                local b = str:byte(i)
                if b >= 224 then n = n + 1.0; i = i + 3
                elseif b >= 192 then n = n + 0.8; i = i + 2
                else n = n + 0.56; i = i + 1 end
            end
            return math.ceil(n * (sz or 12))
        end,
    }
end

local function make_mock_sock(chunks, peer_ip, eof_after)
    local q = {}
    for i = 1, #(chunks or {}) do q[i] = chunks[i] end
    local closed = false
    local sent = {}
    return {
        _sent = sent,
        is_closed = function() return closed end,
        settimeout = function() return 1 end,
        setoption = function() return 1 end,
        getpeername = function() return peer_ip or "127.0.0.1", 50000 end,
        receive = function(_, mode)
            if closed then return nil, "closed", "" end
            if #q > 0 then
                local c = table.remove(q, 1)
                if c == "__EOF__" then
                    closed = true
                    return nil, "closed", ""
                end
                if mode == "*l" then
                    local nl = c:find("\n", 1, true)
                    if nl then
                        local line = c:sub(1, nl - 1):gsub("\r$", "")
                        local rest = c:sub(nl + 1)
                        if #rest > 0 then table.insert(q, 1, rest) end
                        return line, nil
                    end
                    return nil, "timeout", c
                end
                return nil, "timeout", c
            end
            if eof_after then
                closed = true
                return nil, "closed", ""
            end
            return nil, "timeout", ""
        end,
        send = function(_, data, i)
            if closed then return nil, "closed" end
            local sub = data:sub(i or 1)
            sent[#sent + 1] = sub
            return #data
        end,
        close = function() closed = true end,
    }
end

local mock_socket = {
    gettime = function() return fake_now end,
    sleep = function(dt) fake_now = fake_now + (dt or 0) end,
    select = function() return {}, {} end,
    dns = { toip = function(h) return (h == "127.0.0.1" or h == "localhost") and "127.0.0.1" or nil end },
    tcp = function()
        local is_srv, bound_port, closed = false, nil, false
        return {
            setoption = function() return 1 end,
            settimeout = function() return 1 end,
            bind = function(_, _, port) is_srv = true; bound_port = port; return 1 end,
            listen = function() return 1 end,
            getsockname = function() return "0.0.0.0", bound_port or 17777 end,
            accept = function()
                if closed or not is_srv then return nil, "closed" end
                if #pending_accepts > 0 then return table.remove(pending_accepts, 1) end
                return nil, "timeout"
            end,
            close = function() closed = true end,
        }
    end,
    udp = function()
        return {
            setoption = function() return 1 end,
            settimeout = function() return 1 end,
            setsockname = function() return 1 end,
            sendto = function() return 1 end,
            receivefrom = function() return nil, "timeout" end,
            close = function() end,
        }
    end,
}
package.loaded["socket"] = mock_socket
package.loaded["hump.signal"] = { emit = function() end, register = function() end }
package.loaded["sound_db"] = { queue = function() end }
package.loaded["grid_db"] = { waypoints_cache = {}, find_waypoints = function() return {} end }
package.loaded["entity_db"] = { last_id = 1, entities = {}, clone_c = function() return nil end }

local _draw_font = make_font(12)
local _draw_color = { 255, 255, 255, 255 }
local _draw_blend = "alpha"
love = {
    timer = { getTime = function() return fake_now end },
    system = {
        getOS = function() return fake_os end,
        getClipboardText = function() return clip_text end,
        setClipboardText = function(s) clip_text = tostring(s or "") end,
        openURL = function() end,
    },
    keyboard = {
        hasKeyRepeat = function() return key_repeat_state end,
        setKeyRepeat = function(v) key_repeat_state = (v == true) end,
        setTextInput = function() end,
        isDown = function(k) return down_keys[k] == true end,
    },
    mouse = {
        getPosition = function() return mock_mouse_x, mock_mouse_y end,
        isDown = function() return false end,
    },
    filesystem = {
        getSaveDirectory = function() return _KR_REPO .. "/tests/.tmp_run" end,
        getInfo = function() return nil end,
    },
    graphics = {
        getWidth = function() return win_w end,
        getHeight = function() return win_h end,
        getFont = function() return _draw_font end,
        setFont = function(f) _draw_font = f or _draw_font end,
        getColor = function() return _draw_color[1], _draw_color[2], _draw_color[3], _draw_color[4] end,
        setColor = function(r, g, b, a) _draw_color = { r or 255, g or 255, b or 255, a or 255 } end,
        getBlendMode = function() return _draw_blend end,
        setBlendMode = function(m) _draw_blend = m or "alpha" end,
        setLineWidth = function() end,
        push = function() end,
        pop = function() end,
        origin = function() end,
        translate = function() end,
        scale = function() end,
        setScissor = function() end,
        setShader = function() end,
        rectangle = function() end,
        line = function() end,
        circle = function() end,
        arc = function() end,
        polygon = function() end,
        print = function() end,
        printf = function() end,
        draw = function() end,
    },
}

local proto = require("kr_mp.proto")
package.loaded["kr_mp.fonts"] = {
    get_path = function() return "mock" end,
    get = function(sz) return make_font(sz) end,
    get_theme_info = function() return { id = "default", label = "默认", disp_scale = 1.0 } end,
}

local net_lan = require("kr_mp.net_lan")
local sakura_workers = require("kr_mp.sakura_workers")
local sakura_probe = require("kr_mp.sakura_probe")
local sakura = require("kr_mp.sakura")
local lobby_prefs = require("kr_mp.lobby_prefs")
local lobby_net = require("kr_mp.lobby_net")
local lobby_room = require("kr_mp.lobby_room")
local lobby = require("kr_mp.lobby_ui")
local lobby_draw = require("kr_mp.lobby_draw")
local lobby_input = require("kr_mp.lobby_input")
local ui = require("kr_mp.ui_assets")
local ime_win = require("kr_mp.ime_win")
local ping_wheel = require("kr_mp.ping_wheel")
local overlay = require("kr_mp.overlay")
local coop_draw = require("kr_mp.coop_draw")
local commands = require("kr_mp.commands")

-- Geometry helpers for zero-overlap & zero-OOB verification
local function check_no_btn_overlap(tag, btns, bounds)
    for i = 1, #btns do
        local a = btns[i]
        if bounds and a.id ~= "close" then
            local oob = (a.x < bounds.x - 1) or (a.y < bounds.y - 1)
                or (a.x + a.w > bounds.x + bounds.w + 1) or (a.y + a.h > bounds.y + bounds.h + 1)
            check(tag .. "_oob_" .. tostring(a.id), not oob,
                string.format("btn=%s [%.1f,%.1f,%.1f,%.1f] outside [%.1f,%.1f,%.1f,%.1f]",
                    tostring(a.id), a.x, a.y, a.w, a.h, bounds.x, bounds.y, bounds.w, bounds.h))
        end
        for j = i + 1, #btns do
            local b = btns[j]
            local ox = math.min(a.x + a.w, b.x + b.w) - math.max(a.x, b.x)
            local oy = math.min(a.y + a.h, b.y + b.h) - math.max(a.y, b.y)
            if ox > 0.5 and oy > 0.5 then
                check(tag .. "_overlap_" .. tostring(a.id) .. "_" .. tostring(b.id), false,
                    string.format("%s(%.0f,%.0f,%.0fx%.0f) overlaps %s(%.0f,%.0f,%.0fx%.0f) by %.1fx%.1f",
                        tostring(a.id), a.x, a.y, a.w, a.h, tostring(b.id), b.x, b.y, b.w, b.h, ox, oy))
            end
        end
    end
end

-- =============================================================================
-- GROUP 1: P1-1 net_lan Zero-Side-Effect PROBE -> PROBE_OK Responder
-- =============================================================================
do
    local logs = {}
    local mock_boot = { log = function(_, fmt, ...) logs[#logs + 1] = string.format(fmt, ...) end }
    local host = net_lan.new(mock_boot)
    local ok_h, hport = host:start_host(17777, { name = "P1Test" })
    check("g1_host_started", ok_h == true and hport == 17777, tostring(hport))

    -- Single PROBE: replies PROBE_OK, closes cleanly, emits ZERO room events, keeps state listening & peer nil
    local p1 = make_mock_sock({ '{"t":"PROBE"}\n' }, "127.0.0.1", false)
    pending_accepts[#pending_accepts + 1] = p1
    local evs1 = host:poll()
    check("g1_probe_zero_events", #evs1 == 0, "events=" .. tostring(#evs1))
    check("g1_probe_replied_ok", #p1._sent == 1 and p1._sent[1]:find('"PROBE_OK"', 1, true) ~= nil
        and p1._sent[1]:find('"ready":true', 1, true) ~= nil
        and p1._sent[1]:find('"port":17777', 1, true) ~= nil, tostring(p1._sent[1]))
    check("g1_probe_closed_and_unseated", p1.is_closed() and host.state == "listening" and host.peer == nil,
        tostring(host.state))

    -- Burst of 4 concurrent probes (simulating 2P 4-line carrier test) in a single poll
    local burst = {}
    for i = 1, 4 do
        burst[i] = make_mock_sock({ '{"t":"PROBE"}\n' }, "10.0.0." .. tostring(i), false)
        pending_accepts[#pending_accepts + 1] = burst[i]
    end
    local evs_burst = host:poll()
    check("g1_burst_zero_events", #evs_burst == 0, "events=" .. tostring(#evs_burst))
    local all_replied = true
    for i = 1, 4 do
        if not (burst[i].is_closed() and burst[i]._sent[1] and burst[i]._sent[1]:find('"PROBE_OK"', 1, true)) then
            all_replied = false
        end
    end
    check("g1_burst_all_4_replied", all_replied and host.state == "listening" and host.peer == nil, "burst failed")

    -- Subsequent real 2P guest HELLO succeeds seamlessly and emits peer_connected + msg
    local guest = make_mock_sock({ proto.encode({ t = "HELLO", proto = proto.PROTOCOL_VER, name = "Guest2P" }) }, "10.0.0.9", false)
    pending_accepts[#pending_accepts + 1] = guest
    local evs_g = host:poll()
    local saw_conn, saw_hello = false, false
    for _, ev in ipairs(evs_g) do
        if ev.type == "peer_connected" then saw_conn = true end
        if ev.type == "msg" and ev.msg and ev.msg.t == "HELLO" then saw_hello = true end
    end
    check("g1_real_guest_after_probes", saw_conn and saw_hello and host.state == "connected" and host.peer == guest,
        string.format("conn=%s hello=%s state=%s", tostring(saw_conn), tostring(saw_hello), tostring(host.state)))
    host:close()
end

-- =============================================================================
-- GROUP 2: P1-1 3-Hop Host Self-Test & 4-Line Carrier Probe (incl. lt.)
-- =============================================================================
do
    -- 2a. Compile worker chunks
    local fn_st, err_st = loadstring(sakura_probe.HOST_SELFTEST_WORKER_CODE)
    check("g2_selftest_worker_compiles", type(fn_st) == "function", tostring(err_st))
    local fn_pr, err_pr = loadstring(sakura_workers.PROBE_WORKER_CODE)
    check("g2_4line_probe_worker_compiles", type(fn_pr) == "function", tostring(err_pr))

    -- 2b. 4-line carrier probe distinguishes ready / host_not_ready / tls_or_http / legacy_or_busy and selects lt.
    local pushed_pr = nil
    local saved_thread = love.thread
    local saved_sock = package.loaded["socket"]
    love.thread = {
        getChannel = function() return { push = function(_, v) pushed_pr = v end } end,
    }
    package.loaded["socket"] = {
        gettime = function() return fake_now end,
        sleep = function(dt) fake_now = fake_now + (dt or 0) end,
        dns = {
            toip = function(h)
                if h == "frp-demo.com" then return "1.1.1.1" end
                if h == "dx.frp-demo.com" then return "1.1.1.2" end
                if h == "yd.frp-demo.com" then return "1.1.1.3" end
                if h == "lt.frp-demo.com" then return "1.1.1.4" end
                return nil
            end,
        },
        tcp = function()
            local target_ip = nil
            return {
                settimeout = function() return 1 end,
                connect = function(_, ip)
                    target_ip = ip
                    if ip == "1.1.1.1" then fake_now = fake_now + 0.045; return 1 end
                    if ip == "1.1.1.2" then fake_now = fake_now + 0.030; return 1 end
                    if ip == "1.1.1.3" then fake_now = fake_now + 0.025; return 1 end
                    if ip == "1.1.1.4" then fake_now = fake_now + 0.018; return 1 end
                    return nil, "refused"
                end,
                send = function() return 14 end,
                receive = function()
                    if target_ip == "1.1.1.4" then return '{"t":"PROBE_OK","ver":"2.5.13","ready":true}', nil end
                    if target_ip == "1.1.1.2" then return nil, "closed", "" end
                    if target_ip == "1.1.1.3" then return nil, "timeout", "\022\003\001" end
                    return nil, "timeout", ""
                end,
                close = function() end,
            }
        end,
    }
    fn_pr("ch_4line", 7, "frp-demo.com", 54321)
    check("g2_4line_selects_lt_ready",
        pushed_pr and pushed_pr.ok and pushed_pr.best == "lt"
        and pushed_pr.best_addr == "lt.frp-demo.com:54321" and pushed_pr.any_ready == true,
        pushed_pr and tostring(pushed_pr.best) or "nil")
    check("g2_4line_dx_host_not_ready",
        pushed_pr and pushed_pr.results.dx.app_status == "host_not_ready" and pushed_pr.results.dx.host_ready == false,
        pushed_pr and tostring(pushed_pr.results.dx.app_status) or "nil")
    check("g2_4line_yd_tls_detected",
        pushed_pr and pushed_pr.results.yd.app_status == "tls_or_http" and pushed_pr.any_tls == true,
        pushed_pr and tostring(pushed_pr.results.yd.app_status) or "nil")
    check("g2_4line_default_legacy_fallback",
        pushed_pr and pushed_pr.results.default.app_status == "legacy_or_busy",
        pushed_pr and tostring(pushed_pr.results.default.app_status) or "nil")
    local summary_ok = sakura_probe.format_carrier_probe_summary(pushed_pr)
    check("g2_summary_mentions_lt_and_checkmark",
        summary_ok:find("联通", 1, true) ~= nil and summary_ok:find("√", 1, true) ~= nil and summary_ok:find("\226\156\147", 1, true) == nil,
        summary_ok)

    -- 2c. 3-hop host self-test worker cases (OK / Hop1 fail / Hop3 TLS / Hop3 refused / Hop3 timeout)
    local function run_selftest_case(local_ok, ext_mode)
        local pushed = nil
        love.thread = { getChannel = function() return { push = function(_, v) pushed = v end } end }
        package.loaded["socket"] = {
            gettime = function() return fake_now end,
            dns = { toip = function(h) return h == "frp-bad.invalid" and nil or "2.2.2.2" end },
            tcp = function()
                local cur_ip = nil
                return {
                    settimeout = function() return 1 end,
                    connect = function(_, ip)
                        cur_ip = ip
                        if ip == "127.0.0.1" then
                            return local_ok and 1 or nil, local_ok and nil or "connection refused"
                        end
                        fake_now = fake_now + 0.032
                        if ext_mode == "refused" then return nil, "connection refused" end
                        if ext_mode == "timeout" then return nil, "timeout" end
                        return 1
                    end,
                    send = function() return 14 end,
                    receive = function()
                        if cur_ip == "127.0.0.1" then return '{"t":"PROBE_OK","ver":"2.5.13","ready":true}', nil end
                        if ext_mode == "ok" then return '{"t":"PROBE_OK","ver":"2.5.13","ready":true}', nil end
                        if ext_mode == "tls" then return nil, "timeout", "\022\003\003" end
                        if ext_mode == "closed" then return nil, "closed", "" end
                        return nil, "timeout", ""
                    end,
                    close = function() end,
                }
            end,
        }
        fn_st("st_ch", 1, 17777, ext_mode == "dns" and "frp-bad.invalid" or "frp-ok.com", 54321)
        return sakura_probe.format_selftest_result(pushed, 17777, "frp-ok.com:54321")
    end
    local st_ok = run_selftest_case(true, "ok")
    check("g2_st_3hop_ok", st_ok.ok == true and st_ok.hop == 3 and st_ok.summary:find("外网链路实测畅通 √", 1, true) ~= nil,
        st_ok.summary)
    local st_h1 = run_selftest_case(false, "ok")
    check("g2_st_hop1_fail", st_h1.ok == false and st_h1.hop == 1 and st_h1.code == "local_not_listening", st_h1.code)
    local st_tls = run_selftest_case(true, "tls")
    check("g2_st_hop3_tls", st_tls.ok == false and st_tls.hop == 3 and st_tls.code == "tls_enabled", st_tls.code)
    local st_ref = run_selftest_case(true, "refused")
    check("g2_st_hop3_refused", st_ref.ok == false and st_ref.hop == 3 and st_ref.code == "refused", st_ref.code)
    local st_closed = run_selftest_case(true, "closed")
    check("g2_st_hop3_port_or_fw_refused", st_closed.ok == false and st_closed.hop == 3 and st_closed.code == "port_or_fw_refused", st_closed.code)
    local st_to = run_selftest_case(true, "timeout")
    check("g2_st_hop3_timeout", st_to.ok == false and st_to.hop == 3 and st_to.code == "timeout", st_to.code)

    love.thread = saved_thread
    package.loaded["socket"] = saved_sock

    -- 2d. Hop 2 config diagnostics & sakura:get_host_share_addr port guard
    local sk_mock = {
        managed_proc = { local_port = 17780, addr = "frp-x.com:12345" },
        tunnels = {},
        frpc_running = true,
    }
    local h2_drift = sakura_probe.evaluate_hop2_config(sk_mock, 17778, true, 17777)
    check("g2_hop2_port_drifted", h2_drift and h2_drift.code == "port_drifted", h2_drift and h2_drift.code)
    local h2_mm = sakura_probe.evaluate_hop2_config(sk_mock, 17777, false, 17777)
    check("g2_hop2_managed_port_mismatch", h2_mm and h2_mm.code == "port_mismatch", h2_mm and h2_mm.code)

    sk_mock.managed_proc = nil
    sk_mock.tunnels = { { name = "t1", type = "tcp", online = true, local_ip = "192.168.1.9", local_port = 17777 } }
    local h2_ip = sakura_probe.evaluate_hop2_config(sk_mock, 17777, false, 17777)
    check("g2_hop2_bad_local_ip", h2_ip and h2_ip.code == "local_ip_bad", h2_ip and h2_ip.code)

    sk_mock.tunnels = { { name = "srv", type = "tcp", online = true, local_ip = "127.0.0.1", local_port = 17780 } }
    local h2_17780 = sakura_probe.evaluate_hop2_config(sk_mock, 17777, false, 17777)
    check("g2_hop2_api_17780_mismatch", h2_17780 and h2_17780.code == "port_mismatch"
        and h2_17780.detail:find("17780", 1, true) ~= nil, h2_17780 and h2_17780.code)

    sk_mock.tunnels = {}
    sk_mock.frpc_running = false
    local h2_off = sakura_probe.evaluate_hop2_config(sk_mock, 17777, false, 17777)
    check("g2_hop2_frpc_not_running", h2_off and h2_off.code == "frpc_not_running", h2_off and h2_off.code)

    -- Verify real sakura:get_host_share_addr(17777) refuses local_port 17780 and accepts 17777
    sakura.managed_proc = { local_port = 17780, addr = "frp-srv.com:40000" }
    sakura.tunnels = {}
    sakura.log_detected_addr = nil
    local d_bad = sakura:get_host_share_addr(17777)
    check("g2_share_addr_rejects_wrong_port", d_bad == nil, tostring(d_bad))
    sakura.managed_proc = { local_port = 17777, addr = "frp-room.com:40001" }
    local d_ok, c_ok = sakura:get_host_share_addr(17777)
    check("g2_share_addr_accepts_matching_port", d_ok == "frp-room.com:40001" and c_ok == "frp-room.com:40001", tostring(d_ok))
    sakura.managed_proc = nil

    -- 2e. Log parser extracts local_ip, local_port, TLS warning & warning tuple
    local sample_log = table.concat({
        "2026/05/01 12:00:01 [I] frpc[kr_mp|123] 映射本地地址 -> 192.168.0.5:17780",
        "2026/05/01 12:00:02 [I] frpc[kr_mp|123] 使用 >>frp-sea.com:51234<< 连接你的隧道",
        "2026/05/01 12:00:03 [W] frpc[kr_mp|123] 已开启 强制 TLS 自动 HTTPS",
        "2026/05/01 12:00:04 [W] frpc[kr_mp|123] 连接映射目标失败",
    }, "\n")
    local picked_log, lwarn, lwkind = sakura_workers.parse_sakura_log_tail(sample_log)
    check("g2_log_parses_addr_port_ip_tls",
        picked_log and picked_log.addr == "frp-sea.com:51234" and picked_log.local_port == 17780
        and picked_log.local_ip == "192.168.0.5" and picked_log.is_http == true and lwkind == "local_refused" and lwarn ~= nil,
        picked_log and string.format("addr=%s port=%s ip=%s tls=%s wk=%s",
            tostring(picked_log.addr), tostring(picked_log.local_port), tostring(picked_log.local_ip),
            tostring(picked_log.is_http), tostring(lwkind)) or "nil")

    -- 2f. lobby_prefs 4-line carrier switching (default / dx / yd / lt)
    local c_base, c_port, c_id, c_sup = lobby_prefs.parse_sakura_parts("lt.frp-sea.com:51234")
    check("g2_parse_lt_carrier", c_id == "lt" and c_base == "frp-sea.com" and c_port == "51234" and c_sup == true
        and lobby_prefs.get_sakura_carrier("lt.frp-sea.com:51234") == "lt", tostring(c_id))
    local sw_lt = lobby_prefs.switch_sakura_carrier("frp-sea.com:51234", "lt")
    local sw_dx = lobby_prefs.switch_sakura_carrier(sw_lt, "dx")
    local sw_def = lobby_prefs.switch_sakura_carrier(sw_dx, "default")
    check("g2_switch_4_carriers",
        sw_lt == "lt.frp-sea.com:51234" and sw_dx == "dx.frp-sea.com:51234" and sw_def == "frp-sea.com:51234",
        sw_lt .. " / " .. sw_dx .. " / " .. sw_def)
end

-- =============================================================================
-- GROUP 3: P1-1 Actionable last_banner + KRMP# Self-Describing Invites + Privacy
-- =============================================================================
do
    -- 3a. KRMP# invite formatting & parsing
    local tok = lobby_prefs.format_online_invite("ab12", "1.2.3.4:17780")
    check("g3_format_online_invite", tok == "KRMP#AB12@1.2.3.4:17780", tostring(tok))
    local p_code, p_srv = lobby_prefs.parse_online_invite("快来开黑！KRMP#ab12@1.2.3.4:17780 等你")
    check("g3_parse_krmp_in_chat", p_code == "AB12" and p_srv == "1.2.3.4:17780", tostring(p_code) .. "@" .. tostring(p_srv))
    local p_code2, p_srv2 = lobby_prefs.parse_online_invite("KRMP#xy99@10。0。0。8：17780")
    check("g3_parse_krmp_fullwidth", p_code2 == "XY99" and p_srv2 == "10.0.0.8:17780", tostring(p_code2) .. "@" .. tostring(p_srv2))
    local p_plain, p_psrv = lobby_prefs.parse_online_invite("CD34")
    check("g3_parse_ignores_plain_4char", p_plain == nil and p_psrv == nil, tostring(p_plain))
    clip_text = "cd34"
    lobby.code_input = ""
    lobby.overlay = { show_toast = function() end, clear_toast = function() end, dismiss_toast_at = function() return false end }
    lobby.save_prefs = function() end
    lobby_prefs.paste_into_field(lobby, "code")
    check("g3_paste_plain_4char_code_compat", lobby.code_input == "CD34", tostring(lobby.code_input))
    clip_text = "KRMP#ef56@9.8.7.6:17780"
    lobby_prefs.paste_into_field(lobby, "code")
    check("g3_paste_krmp_fills_code_and_server", lobby.code_input == "EF56" and lobby.server_input == "9.8.7.6:17780",
        tostring(lobby.code_input) .. "@" .. tostring(lobby.server_input))

    -- 3b. Privacy-safe clipboard invite detection (NEVER logs clipboard content!)
    local captured_logs = {}
    local mock_boot = { log = function(_, fmt, ...) captured_logs[#captured_logs + 1] = string.format(fmt, ...) end }
    local joined_lan, joined_online = nil, nil
    lobby.boot = mock_boot
    lobby.overlay = {
        show_toast = function() end,
        clear_toast = function() end,
        dismiss_toast_at = function() return false end,
    }
    lobby.transport = {
        is_online = function() return false end,
        is_connected = function() return false end,
        is_connecting = function() return false end,
        get_rtt_ms = function() return 25 end,
        is_port_drifted = function() return false end,
        get_port = function() return 17777 end,
        get_requested_port = function() return 17777 end,
        get_server_addr = function() return "127.0.0.1:17780" end,
        start_lan_scan = function() end,
        stop_lan_scan = function() end,
        switch_mode = function() end,
        connect_online = function() end,
        close = function() end,
        get_lan_rooms = function() return {} end,
    }
    lobby.sakura = sakura
    lobby.open = true
    lobby.view = "home"
    lobby.role = "none"
    lobby.net_tab = "sakura"
    lobby._dismissed_clip_sig = nil
    lobby._last_copied_invite = nil
    lobby.save_prefs = function() end

    local secret_clip = "SUPER_SECRET_TOKEN_999 KRMP#Q7W8@45.67.89.10:17780"
    clip_text = secret_clip
    local inv = lobby:check_clipboard_invite()
    check("g3_clip_detects_krmp", inv and inv.kind == "online_invite" and inv.code == "Q7W8" and inv.server == "45.67.89.10:17780",
        inv and inv.kind or "nil")
    local leaked = false
    for _, line in ipairs(captured_logs) do
        if line:find("SUPER_SECRET_TOKEN_999", 1, true) or line:find("Q7W8", 1, true) then leaked = true end
    end
    check("g3_clip_never_logged", not leaked, "clipboard text leaked to logs!")

    -- Own copied invite is ignored (prevents self-prompting right after clicking copy)
    lobby._last_copied_invite = "KRMP#Q7W8@45.67.89.10:17780"
    local inv_self = lobby:check_clipboard_invite()
    check("g3_clip_ignores_own_copy", inv_self == nil, tostring(inv_self))
    lobby._last_copied_invite = nil

    -- Clicking banner_clip_join switches to Online tab and triggers join_online_room
    local orig_join_online = lobby.join_online_room
    local orig_join_lan = lobby.join_lan_room
    lobby.join_online_room = function(_, code, pw) joined_online = { code = code, pw = pw } end
    lobby.join_lan_room = function(_, host, port) joined_lan = { host = host, port = port } end
    lobby:check_clipboard_invite()
    lobby_input.handle_button(lobby, { id = "banner_clip_join" })
    check("g3_clip_join_switches_and_joins",
        lobby.net_tab == "online" and lobby.server_input == "45.67.89.10:17780"
        and lobby.code_input == "Q7W8" and joined_online and joined_online.code == "Q7W8",
        tostring(lobby.net_tab) .. "/" .. tostring(joined_online and joined_online.code))

    -- 3c. Wrong-tab Sakura address on Online page sets persistent last_banner & 1-click fix switches & joins
    lobby.net_tab = "online"
    lobby.server_input = "frp-fog.com:45678"
    lobby:clear_banner()
    lobby_net.dispatch_transport_events(lobby, { { type = "server_connect_failed", reason = "connection refused", silent = false } }, fake_now)
    check("g3_wrong_tab_sets_banner",
        lobby.last_banner and lobby.last_banner.kind == "wrong_tab"
        and #lobby.last_banner.actions >= 1 and lobby.last_banner.actions[1].act == "switch_sakura_join",
        lobby.last_banner and lobby.last_banner.kind or "nil")
    lobby_input.handle_button(lobby, {
        id = "banner_action",
        act = lobby.last_banner.actions[1].act,
        arg = lobby.last_banner.actions[1].arg,
    })
    check("g3_wrong_tab_1click_fixes",
        lobby.net_tab == "sakura" and lobby.last_banner == nil
        and joined_lan and joined_lan.host == "frp-fog.com:45678",
        tostring(lobby.net_tab) .. "/" .. tostring(joined_lan and joined_lan.host))

    -- Also verify pasting a Sakura address into Online server box surfaces the non-blocking wrong_tab hint
    lobby.net_tab = "online"
    lobby:clear_banner()
    clip_text = "frp-ice.com:54321"
    lobby_prefs.paste_into_field(lobby, "server")
    check("g3_paste_sakura_in_server_sets_banner",
        lobby.last_banner and lobby.last_banner.kind == "wrong_tab",
        lobby.last_banner and lobby.last_banner.kind or "nil")

    -- 3d. Layout zero-overlap & zero-OOB check with inline banner + clipboard banner + direct reconnect
    win_w, win_h = 1280, 720
    local bounds = { x = 0, y = 0, w = 780, h = 486 }
    lobby.view = "home"
    lobby.sub_modal = nil
    lobby.net_tab = "sakura"
    lobby.saved_session = { mode = "direct", host = "frp-fog.com", port = 45678, level_idx = 101, ts = fake_now }
    lobby:set_banner("connect_failed", "连接房主失败：节点可达但房主尚未建房，请确认端口 17777。", {
        { label = "重测四线", act = "sakura_probe", style = "azure" },
        { label = "重试直连", act = "retry_sakura", style = "battle" },
    }, "error")
    lobby_draw.draw(lobby)
    check_no_btn_overlap("g3_home_sakura_banner_and_reconnect", lobby.buttons, bounds)

    lobby:clear_banner()
    lobby.saved_session = nil
    clip_text = "frp-ice.com:54321"
    lobby._dismissed_clip_sig = nil
    lobby:check_clipboard_invite()
    lobby_draw.draw(lobby)
    check_no_btn_overlap("g3_home_sakura_clip_banner", lobby.buttons, bounds)

    lobby.net_tab = "online"
    lobby:set_banner("wrong_tab_sakura", "你填写的是樱花映射地址，请切回樱花页连接！", {
        { label = "切回樱花并直连", act = "switch_sakura_join", arg = "frp-ice.com:54321", style = "battle" },
    }, "warn")
    lobby_draw.draw(lobby)
    check_no_btn_overlap("g3_home_online_banner", lobby.buttons, bounds)

    -- War Table room view with inline banner active
    lobby.view = "room"
    lobby.role = "host"
    lobby.peer_connected = false
    lobby:set_banner("selftest_ok", "外网链路实测畅通 √ (24ms) · 点右侧一键复制地址发给 2P 队友！", {
        { label = "复制樱花地址", act = "copy_net_info", style = "battle" },
    }, "ok")
    lobby_draw.draw(lobby)
    check_no_btn_overlap("g3_room_banner", lobby.buttons, bounds)

    lobby:clear_banner()
    lobby.clipboard_invite = nil
    lobby.join_online_room = orig_join_online
    lobby.join_lan_room = orig_join_lan
end

-- =============================================================================
-- GROUP 4: P1-7 Android Touch Ping, Touch Hit Expansion, Narrow RTT Fix, De-PC
-- =============================================================================
do
    -- 4a. Android touch Ping Wheel arm -> touchpressed/moved/released -> commit + no mouse double-fire
    fake_os = "Android"
    win_w, win_h = 1000, 600
    local sent_pings = {}
    game = {
        store = { tick = 120 },
        game_scale = 1.0,
        game_ref_origin = { x = 0, y = 0 },
        ref_h = 768,
        game_gui = {},
    }
    ping_wheel:init(
        { log = function() end },
        { send = function(_, m) sent_pings[#sent_pings + 1] = m end, is_online = function() return false end, is_connected = function() return true end },
        { open = false },
        { is_active = function() return true end, local_pid = 1, active_pings = {}, add_map_ping = function() end },
        { show_toast = function() end }
    )
    ping_wheel.last_send_ts = 0
    ping_wheel:toggle_touch_arm()
    check("g4_ping_armed", ping_wheel.touch_armed == true, "not armed")
    -- Simulate SDL2 firing mousepressed(istouch=true) BEFORE touchpressed -> must NOT consume arming!
    local mp_ret = ping_wheel:mousepressed(500, 300, 1, true)
    check("g4_ping_mouse_istouch_preserves_arm", mp_ret == true and ping_wheel.touch_armed == true and not ping_wheel.active,
        "armed=" .. tostring(ping_wheel.touch_armed))
    -- Now touchpressed (normalized 0..1 coords) opens wheel
    local tp_ret = ping_wheel:touchpressed(99, 0.5, 0.5)
    check("g4_ping_touchpressed_opens", tp_ret == true and ping_wheel.active == true and ping_wheel.trigger == "touch",
        tostring(ping_wheel.trigger))
    -- Drag upward -> selects "danger" (top sector)
    ping_wheel:touchmoved(99, 0.5, 0.35)
    check("g4_ping_touchmoved_selects_danger", ping_wheel.selected == "danger", tostring(ping_wheel.selected))
    -- Release commits exactly 1 ping
    ping_wheel:touchreleased(99, 0.5, 0.35)
    check("g4_ping_touchreleased_commits_once", #sent_pings == 1 and sent_pings[1].kind == "danger" and not ping_wheel.active,
        "count=" .. tostring(#sent_pings) .. " kind=" .. tostring(sent_pings[1] and sent_pings[1].kind))
    -- Trailing synthesized mousereleased(istouch=true) is cleanly swallowed
    check("g4_ping_trailing_mousereleased_swallowed", ping_wheel:mousereleased(500, 210, 1, true) == true, "not swallowed")
    game = nil

    -- 4b. Touch hit expansion (7px pad + nearest-center tie-breaker) & disabled-button exclusion
    local btns = {
        { id = "left", x = 10, y = 10, w = 40, h = 20 },
        { id = "right", x = 58, y = 10, w = 40, h = 20 },
        { id = "off_btn", x = 120, y = 10, w = 40, h = 20, disabled = true },
    }
    fake_os = "Windows"
    check("g4_hit_desktop_exact_miss", ui.hit_test_buttons(btns, 53, 20, false) == nil, "desktop should miss gap")
    check("g4_hit_disabled_never_exact", ui.hit_test_buttons(btns, 140, 20, false) == nil, "disabled button clicked in exact mode")
    check("g4_hit_disabled_never_touch_exact", ui.hit_test_buttons(btns, 140, 20, true) == nil, "disabled button clicked in touch exact mode")
    check("g4_hit_disabled_never_touch_pad", ui.hit_test_buttons(btns, 116, 20, true) == nil, "disabled button clicked in touch pad mode")
    local h_left = ui.hit_test_buttons(btns, 52, 20, true)
    local h_right = ui.hit_test_buttons(btns, 56, 20, true)
    check("g4_hit_touch_pad_nearest_center",
        h_left and h_left.id == "left" and h_right and h_right.id == "right",
        tostring(h_left and h_left.id) .. "/" .. tostring(h_right and h_right.id))

    -- 4c. Narrow-screen Battle HUD RTT overlap regression (Windows & Android across 560x420 / 600x450 / 640x360)
    overlay:init(function() end)
    overlay.visible = true
    overlay.voice_panel_open = false
    overlay.gold_panel_open = false
    overlay.more_panel_open = false
    overlay:set_status({
        mp_active = true, mp_pid = 1, mp_econ = "independent", mp_tower_mode = "owned",
        mp_voice_ok = true, mp_voice_mode = "open", mp_voice_label = "麦:开",
        mp_g1 = 420, mp_g2 = 180, mp_rtt = 68, mp_delay_ms = 200, mp_speed = 1,
        mp_phase = "RUNNING", mp_sync_ok = 12, mp_chat_enabled = true,
    })
    for _, os_name in ipairs({ "Windows", "Android" }) do
        fake_os = os_name
        for _, dim in ipairs({ { 560, 420 }, { 600, 450 }, { 640, 360 }, { 1280, 720 } }) do
            win_w, win_h = dim[1], dim[2]
            overlay:draw()
            local vsw = win_w / (overlay._ui_scale or 1)
            local tag = string.format("g4_hud_%s_%dx%d", os_name, dim[1], dim[2])
            check_no_btn_overlap(tag, overlay.buttons, { x = 0, y = 0, w = vsw, h = win_h / (overlay._ui_scale or 1) })
            local rtt_btn = nil
            for _, b in ipairs(overlay.buttons) do
                if b.id == "mp_cycle_delay" then rtt_btn = b end
            end
            check(tag .. "_rtt_present", rtt_btn ~= nil, "missing mp_cycle_delay")
        end
    end

    -- 4d. Android mobile Battle HUD has "信号" + "更多" fold-out, hiding destructive "退出" off the main bar
    fake_os = "Android"
    win_w, win_h = 960, 540
    overlay.more_panel_open = false
    overlay:draw()
    local ids_main = {}
    for _, b in ipairs(overlay.buttons) do ids_main[b.id] = true end
    check("g4_android_hud_has_ping_and_more", ids_main["mp_ping"] == true and ids_main["mp_more_panel"] == true, "missing ping/more")
    check("g4_android_hud_folds_leave", ids_main["mp_leave"] == nil and ids_main["mp_return_lobby"] == nil, "leave not folded")
    overlay.more_panel_open = true
    overlay:draw()
    local ids_more = {}
    for _, b in ipairs(overlay.buttons) do ids_more[b.id] = true end
    check("g4_android_more_popover_has_leave", ids_more["mp_leave"] == true and ids_more["mp_return_lobby"] == true and ids_more["hide"] == true,
        "more popover missing folded controls")
    overlay.more_panel_open = false

    -- 4e. Android Home de-PCification: hide Windows .exe / PC-only host buttons
    fake_os = "Android"
    win_w, win_h = 960, 540
    lobby.view = "home"
    lobby.sub_modal = nil
    lobby.net_tab = "sakura"
    lobby_draw.draw(lobby)
    local h_ids = {}
    for _, b in ipairs(lobby.buttons) do h_ids[b.id] = true end
    check("g4_android_home_sakura_depc",
        h_ids["sakura_download_official"] == nil and h_ids["sakura_launch_app"] == nil and h_ids["open_sakura"] == nil,
        "PC Sakura buttons leaked onto Android")
    check_no_btn_overlap("g4_android_home_sakura", lobby.buttons, { x = 0, y = 0, w = 780, h = 486 })

    lobby.net_tab = "online"
    lobby_draw.draw(lobby)
    local o_ids = {}
    for _, b in ipairs(lobby.buttons) do o_ids[b.id] = true end
    check("g4_android_home_online_depc", o_ids["open_server_host"] == nil, "PC server_host leaked onto Android")
    check_no_btn_overlap("g4_android_home_online", lobby.buttons, { x = 0, y = 0, w = 780, h = 486 })

    fake_os = "Windows"
    win_w, win_h = 1280, 720
end

-- =============================================================================
-- GROUP 5: P1-7 Cross-Platform IME & Android Soft-Keyboard Anti-Occlusion
-- =============================================================================
do
    -- 5a. ime_win.draw_candidate_bar right-edge clamp & top-edge auto-flip
    local f_map = ui.make_font_map(1.0)
    local cand_info = {
        candidates = { "王国", "保卫战", "联机", "测试", "候选词" },
        selection = 1,
        page_start = 1,
        page_size = 5,
    }
    win_w, win_h = 780, 486
    ui.begin_transform(1.0, 0, 0)
    local bx, by, bw, bh = ime_win.draw_candidate_bar(love.graphics, ui.THEME, ui, f_map, cand_info, 740, 200, 360, { input_h = 26 })
    check("g5_ime_right_clamp", bx ~= nil and (bx + bw) <= 777, string.format("bx=%s bw=%s", tostring(bx), tostring(bw)))
    local _, by_flip = ime_win.draw_candidate_bar(love.graphics, ui.THEME, ui, f_map, cand_info, 100, 12, 360, { input_h = 26 })
    check("g5_ime_top_flip_below", by_flip ~= nil and by_flip >= 40, "by_flip=" .. tostring(by_flip))
    ui.end_transform()
    win_w, win_h = 1280, 720

    -- 5b. Android soft-keyboard safe-area offset helpers (chat drawer & lobby oy)
    fake_os = "Windows"
    check("g5_win_chat_y_unchanged", ime_win.compute_android_chat_drawer_y("battle", 300, 180, 486) == 300, "win changed")
    check("g5_win_lobby_oy_unchanged", ime_win.compute_android_lobby_oy(120, 1.0, 720, "report_note", 210) == 120, "win changed")

    fake_os = "Android"
    local ay_chat = ime_win.compute_android_chat_drawer_y("battle", 300, 180, 486)
    check("g5_android_chat_y_shifted_up", ay_chat < 100 and ay_chat >= 8, "ay_chat=" .. tostring(ay_chat))
    local ay_oy = ime_win.compute_android_lobby_oy(120, 1.0, 720, "report_note", 240)
    check("g5_android_lobby_oy_shifted_up", ay_oy < 120 and (ay_oy + 240) <= 720 * 0.30, "ay_oy=" .. tostring(ay_oy))
    fake_os = "Windows"

    -- 5c. Lobby IME composition, keyRepeat save/restore, fullwidth punctuation & Ctrl+A
    key_repeat_state = false
    lobby.open = true
    lobby:set_focus("report_note")
    check("g5_focus_enables_key_repeat", key_repeat_state == true, "keyRepeat not enabled")
    local te_ok = lobby:textedited("wangguo", 0, 7)
    check("g5_textedited_updates_ime", te_ok == true and lobby.ime_text == "wangguo", tostring(lobby.ime_text))
    lobby:set_focus(nil)
    check("g5_blur_restores_key_repeat_and_ime", key_repeat_state == false and lobby.ime_text == "",
        tostring(key_repeat_state) .. "/" .. tostring(lobby.ime_text))

    lobby.sakura_ip_input = ""
    lobby:set_focus("sakura_ip")
    lobby:textinput("frp－test。com：12345｜bk。com：23456")
    check("g5_fullwidth_punct_normalized", lobby.sakura_ip_input == "frp-test.com:12345|bk.com:23456",
        tostring(lobby.sakura_ip_input))
    down_keys["lctrl"] = true
    lobby:keypressed("a")
    down_keys["lctrl"] = false
    lobby:textinput("frp-new.com:9999")
    check("g5_ctrl_a_replaces_all", lobby.sakura_ip_input == "frp-new.com:9999", tostring(lobby.sakura_ip_input))
    lobby:set_focus(nil)
end

-- =============================================================================
-- GROUP 6: 2A<->2B Cross-Group Contracts (War Table Mode + Compact Gold Popover)
-- =============================================================================
do
    -- 6a. War Table mode_cycle button (with 2B's lobby_room.get_level_mode_label & cycle_level_mode)
    local catalog = require("kr_mp.catalog")
    local orig_get_info = love.filesystem.getInfo
    love.filesystem.getInfo = function(p)
        local sp = tostring(p or "")
        if sp:find("level101_waves_heroic", 1, true)
            or sp:find("level101_waves_iron", 1, true)
            or sp:find("level251_waves_blitz", 1, true)
            or sp:find("level251_waves_iron", 1, true) then
            return { type = "file" }
        end
        return nil
    end
    if catalog.clear_mode_cache then catalog.clear_mode_cache() end

    lobby.open = true
    lobby.view = "room"
    lobby.role = "host"
    lobby.sub_modal = nil
    lobby.room.level_idx = 101
    lobby.room.level_mode = 1
    lobby.broadcast_room_state = function() end
    lobby_draw.draw(lobby)
    local mode_btn = nil
    for _, b in ipairs(lobby.buttons) do
        if b.id == "mode_cycle" then mode_btn = b end
    end
    check("g6_room_has_mode_cycle_btn", mode_btn ~= nil and mode_btn.label:find("战役", 1, true) ~= nil,
        mode_btn and mode_btn.label or "nil")
    lobby_input.handle_button(lobby, { id = "mode_cycle" })
    check("g6_mode_cycle_advances_to_2", lobby.room.level_mode == 2, tostring(lobby.room.level_mode))
    lobby_input.handle_button(lobby, { id = "mode_cycle" })
    check("g6_mode_cycle_advances_to_3", lobby.room.level_mode == 3, tostring(lobby.room.level_mode))
    -- G6 level (251) mode 2 label is "闪电战"
    lobby.room.level_idx = 251
    lobby.room.level_mode = 2
    lobby_draw.draw(lobby)
    local g6_lbl = nil
    for _, b in ipairs(lobby.buttons) do
        if b.id == "mode_cycle" then g6_lbl = b.label end
    end
    check("g6_mode_label_blitz_on_g6", g6_lbl and g6_lbl:find("闪电战", 1, true) ~= nil, tostring(g6_lbl))

    -- Verify lobby:launch_chain_stage forwards 4th arg target_level_mode & START_MATCH syncs room.level_mode
    local orig_start_match = lobby.host_start_match
    local orig_tr = lobby.transport
    local orig_peer_conn = lobby.peer_connected
    local orig_boot = lobby.boot
    local orig_coop = lobby.coop
    local chain_started = false
    lobby.host_start_match = function() chain_started = true; return true end
    lobby.transport = { is_online = function() return false end, send = function() return true end }
    lobby.peer_connected = true
    lobby.boot = { log = function() end }
    lobby.room.level_idx = 101
    lobby.room.level_mode = 1
    local ok_chain = lobby:launch_chain_stage(101, "next", 1, 3)
    check("g6_launch_chain_stage_forwards_mode", ok_chain == true and chain_started and lobby.room.level_mode == 3,
        "mode=" .. tostring(lobby.room.level_mode))
    local prepared_cfg = nil
    local orig_ls = lobby.lockstep
    lobby.lockstep = nil
    lobby.coop = { prepare_match = function(_, _, cfg) prepared_cfg = cfg end, is_active = function() return false end }
    lobby.local_pid = 2
    lobby:on_message({ t = "START_MATCH", cfg = { level_idx = 251, level_mode = 2, seed = 77, match_id = "m_mode_sync" } })
    check("g6_start_match_syncs_room_level_mode",
        lobby.room.level_idx == 251 and lobby.room.level_mode == 2 and prepared_cfg ~= nil,
        string.format("lv=%s mode=%s", tostring(lobby.room.level_idx), tostring(lobby.room.level_mode)))
    lobby.lockstep = orig_ls
    lobby.host_start_match = orig_start_match
    lobby.transport = orig_tr
    lobby.peer_connected = orig_peer_conn
    lobby.boot = orig_boot
    lobby.coop = orig_coop

    love.filesystem.getInfo = orig_get_info
    if catalog.clear_mode_cache then catalog.clear_mode_cache() end

    -- 6b. Battle HUD single compact "转金" button: short click (50), Shift click (200), long press popover + gap button
    local actions_fired = {}
    overlay:init(function(id, arg) actions_fired[#actions_fired + 1] = { id = id, arg = arg } end)
    overlay.visible = true
    overlay.gold_panel_open = false
    overlay.voice_panel_open = false
    overlay.more_panel_open = false
    fake_os = "Windows"
    win_w, win_h = 1280, 720
    overlay:set_status({
        mp_active = true, mp_pid = 1, mp_econ = "independent", mp_tower_mode = "owned",
        mp_voice_ok = true, mp_voice_mode = "open", mp_voice_label = "麦:开",
        mp_g1 = 300, mp_g2 = 40, mp_rtt = 35, mp_delay_ms = 100, mp_speed = 1,
        mp_phase = "RUNNING", mp_sync_ok = 5, mp_chat_enabled = true,
        mp_gold_gap = { needed = 135, tower_name = "圣殿骑士", from_pid = 2, expires_in = 9.0 },
    })
    overlay:draw()
    local gbtn = nil
    for _, b in ipairs(overlay.buttons) do
        if b.id == "mp_send_gold" then gbtn = b end
    end
    check("g6_hud_has_single_gold_btn_with_gap_hint", gbtn ~= nil and gbtn.label:find("凑金", 1, true) ~= nil,
        gbtn and gbtn.label or "nil")
    local s = overlay._ui_scale or 1
    local gx, gy = (gbtn.x + gbtn.w * 0.5) * s, (gbtn.y + gbtn.h * 0.5) * s

    -- Short click -> sends 50
    overlay:mousepressed(gx, gy, 1, false)
    fake_now = fake_now + 0.08
    overlay:mousereleased(gx, gy, 1)
    check("g6_gold_short_click_sends_50",
        #actions_fired == 1 and actions_fired[1].id == "mp_send_gold" and actions_fired[1].arg == 50,
        tostring(actions_fired[1] and actions_fired[1].arg))

    -- Shift+click -> sends 200
    down_keys["lshift"] = true
    overlay:mousepressed(gx, gy, 1, false)
    fake_now = fake_now + 0.05
    overlay:mousereleased(gx, gy, 1)
    down_keys["lshift"] = false
    check("g6_gold_shift_click_sends_200",
        #actions_fired == 2 and actions_fired[2].id == "mp_send_gold" and actions_fired[2].arg == 200,
        tostring(actions_fired[2] and actions_fired[2].arg))

    -- Long press (>= 0.40s) -> opens gold popover WITHOUT sending 50 on release!
    overlay:mousepressed(gx, gy, 1, false)
    fake_now = fake_now + 0.45
    overlay:update_holds()
    check("g6_gold_long_press_opens_popover", overlay.gold_panel_open == true, tostring(overlay.gold_panel_open))
    overlay:mousereleased(gx, gy, 1)
    check("g6_gold_long_press_no_spurious_send", #actions_fired == 2, "fired=" .. tostring(#actions_fired))

    -- Popover contains 50 / 200 / half / gap buttons and clicking gap triggers mp_send_gold("gap")
    overlay:draw()
    local gap_btn, half_btn = nil, nil
    for _, b in ipairs(overlay.buttons) do
        if b.id == "mp_send_gold_amt" and b.arg == "gap" then gap_btn = b end
        if b.id == "mp_send_gold_amt" and b.arg == "half" then half_btn = b end
    end
    check("g6_gold_popover_has_half_and_gap", half_btn ~= nil and gap_btn ~= nil and gap_btn.label:find("135", 1, true) ~= nil,
        gap_btn and gap_btn.label or "nil")
    overlay:mousepressed((gap_btn.x + gap_btn.w * 0.5) * s, (gap_btn.y + gap_btn.h * 0.5) * s, 1, false)
    overlay:mousereleased((gap_btn.x + gap_btn.w * 0.5) * s, (gap_btn.y + gap_btn.h * 0.5) * s, 1)
    check("g6_gold_popover_gap_action",
        #actions_fired == 3 and actions_fired[3].id == "mp_send_gold" and actions_fired[3].arg == "gap"
        and overlay.gold_panel_open == false,
        tostring(actions_fired[3] and actions_fired[3].arg))

    -- 6c. boot:on_hud_action("mp_send_gold", ...) integrates cleanly with 2B's commands.send_gold & coop_draw.get_active_gold_gap
    local boot = require("kr_mp.boot")
    local queued_cmds = {}
    local fake_ls = {
        is_active = function() return true end,
        is_catching_up = function() return false end,
        queue_local_command = function(_, c) queued_cmds[#queued_cmds + 1] = c; return true end,
    }
    local fake_cp = {
        active = true,
        local_pid = 1,
        econ_mode = "independent",
        is_active = function(self) return self.active end,
        get_player_gold = function() return 240 end,
        overlay = overlay,
    }
    boot.lockstep = fake_ls
    boot.coop = fake_cp
    commands:set_mp(fake_cp, fake_ls)
    coop_draw.reset_visuals()
    coop_draw.push_gold_req_pulse(2, 300, 200, 135, "圣殿骑士", true)

    boot:on_hud_action("mp_send_gold", 50)
    boot:on_hud_action("mp_send_gold", "half")
    boot:on_hud_action("mp_send_gold", "gap")
    check("g6_boot_send_gold_with_2b_commands",
        #queued_cmds == 3 and queued_cmds[1].amount == 50 and queued_cmds[2].amount == 120 and queued_cmds[3].amount == 135,
        string.format("n=%d a1=%s a2=%s a3=%s", #queued_cmds,
            tostring(queued_cmds[1] and queued_cmds[1].amount),
            tostring(queued_cmds[2] and queued_cmds[2].amount),
            tostring(queued_cmds[3] and queued_cmds[3].amount)))

    -- Also verify fallback path when commands:set_mp is nil
    commands:set_mp(nil, nil)
    boot:on_hud_action("mp_send_gold", "gap")
    check("g6_boot_send_gold_fallback_gap", #queued_cmds == 4 and queued_cmds[4].amount == 135,
        tostring(queued_cmds[4] and queued_cmds[4].amount))
    coop_draw.reset_visuals()
end

-- =============================================================================
-- GROUP 7: #R-WWBC Regression (Side-Channel PROBE while 2P Connected, Banner Cleanup, Manual 2/2 Selftest)
-- =============================================================================
do
    -- 7a. net_lan answers PROBE via side-channel even while 2P is seated, calls shutdown("send") before close(),
    --     and preserves real HOT_RESUME_REQ waiters without disturbing self.peer!
    local function make_spy_sock(chunks, peer_ip)
        local base = make_mock_sock(chunks, peer_ip, false)
        local events_order = {}
        local orig_close = base.close
        base._ops = events_order
        base.push_chunk = function(_, c)
            -- Wrap receive via custom queue if needed; helper uses dynamic chunks table below
            events_order[#events_order + 1] = "push:" .. tostring(c)
        end
        base.shutdown = function(_, mode)
            events_order[#events_order + 1] = "shutdown:" .. tostring(mode)
            return 1
        end
        base.close = function(...)
            events_order[#events_order + 1] = "close"
            return orig_close(...)
        end
        return base
    end

    local mock_boot = { log = function() end }
    local host = net_lan.new(mock_boot)
    local ok_h = host:start_host(17777, { name = "RWWBC" })
    check("g7_host_started", ok_h == true, "start_host failed")

    -- Real 2P guest connects and occupies host.peer
    local guest = make_spy_sock({ proto.encode({ t = "HELLO", proto = proto.PROTOCOL_VER, name = "Android2P" }) }, "127.0.0.1")
    pending_accepts[#pending_accepts + 1] = guest
    local evs_g = host:poll()
    check("g7_guest_seated", host.peer == guest and host.ever_received_app_msg == true and #evs_g >= 2,
        "peer=" .. tostring(host.peer == guest))

    -- While 2P is seated, a Hop-1 PROBE hits 127.0.0.1:17777 -> must reply PROBE_OK(ready=false, busy=true)
    -- with shutdown("send") before close(), leaving 2P untouched and emitting ZERO lobby events!
    local probe_busy = make_spy_sock({ '{"t":"PROBE"}\n' }, "127.0.0.1")
    pending_accepts[#pending_accepts + 1] = probe_busy
    local evs_p = host:poll()
    local reply_str = probe_busy._sent[1] or ""
    check("g7_side_probe_while_2p_seated_zero_events",
        #evs_p == 0 and host.peer == guest and host.state == "connected",
        "evs=" .. tostring(#evs_p))
    check("g7_side_probe_replies_probe_ok_busy_newline",
        reply_str:find('"PROBE_OK"', 1, true) ~= nil
        and reply_str:find('"ready":false', 1, true) ~= nil
        and reply_str:find('"busy":true', 1, true) ~= nil
        and reply_str:sub(-1) == "\n",
        tostring(reply_str))
    check("g7_side_probe_shutdown_before_close",
        probe_busy._ops[1] == "shutdown:send" and probe_busy._ops[2] == "close" and probe_busy.is_closed(),
        table.concat(probe_busy._ops, ","))

    -- Delayed 2-frame PROBE while 2P is seated (accepted frame 1 empty, data arrives frame 2)
    local delayed_chunks = {}
    local delayed_probe = make_spy_sock(delayed_chunks, "127.0.0.1")
    local orig_dp_recv = delayed_probe.receive
    delayed_probe.receive = function(self, mode)
        if #delayed_chunks > 0 then
            local c = table.remove(delayed_chunks, 1)
            return nil, "timeout", c
        end
        return orig_dp_recv(self, mode)
    end
    pending_accepts[#pending_accepts + 1] = delayed_probe
    host:poll()
    check("g7_delayed_probe_queued_frame1", not delayed_probe.is_closed() and #(host._side_probes or {}) == 1, "not queued")
    delayed_chunks[1] = '{"t":"PROBE"}\n'
    host:poll()
    check("g7_delayed_probe_answered_frame2",
        delayed_probe.is_closed() and delayed_probe._sent[1] and delayed_probe._sent[1]:find('"PROBE_OK"', 1, true) ~= nil,
        tostring(delayed_probe._sent[1]))

    -- Real HOT_RESUME_REQ arriving while old 2P socket still occupied is kept as waiter & promoted when old 2P drops
    local hot_sock = make_spy_sock({ proto.encode({ t = "HOT_RESUME_REQ", match_id = "m1", pid = 2 }) }, "127.0.0.1")
    pending_accepts[#pending_accepts + 1] = hot_sock
    local evs_hr1 = host:poll()
    check("g7_hot_resume_waiter_held_not_closed",
        #evs_hr1 == 0 and (not hot_sock.is_closed()) and host.peer == guest,
        "closed=" .. tostring(hot_sock.is_closed()))
    host:drop_peer_socket("simulated_drop", true)
    local evs_hr2 = host:poll()
    local saw_hr_conn, saw_hr_msg = false, false
    for _, ev in ipairs(evs_hr2) do
        if ev.type == "peer_connected" then saw_hr_conn = true end
        if ev.type == "msg" and ev.msg and ev.msg.t == "HOT_RESUME_REQ" then saw_hr_msg = true end
    end
    check("g7_hot_resume_waiter_promoted_on_drop",
        saw_hr_conn and saw_hr_msg and host.peer == hot_sock,
        string.format("conn=%s msg=%s", tostring(saw_hr_conn), tostring(saw_hr_msg)))

    -- Side probe while self.peer is an unauthenticated silent scanner -> replies ready=true (not busy)
    host:drop_peer_socket("reset", true)
    local scanner = make_spy_sock({}, "10.9.9.9")
    pending_accepts[#pending_accepts + 1] = scanner
    host:poll()
    local probe_over_scan = make_spy_sock({ '{"t":"PROBE"}\n' }, "127.0.0.1")
    pending_accepts[#pending_accepts + 1] = probe_over_scan
    host:poll()
    local scan_reply = probe_over_scan._sent[1] or ""
    check("g7_side_probe_ready_true_over_silent_scanner",
        scan_reply:find('"PROBE_OK"', 1, true) ~= nil and scan_reply:find('"ready":true', 1, true) ~= nil,
        tostring(scan_reply))
    host:close()

    -- 7b. #R-WWBC Banner & In-Flight Selftest Cleanup when 2P connects / returns to lobby / late result arrives
    local toasts_g7 = {}
    local saved_ov = lobby.overlay
    local saved_sk = lobby.sakura
    local saved_tr = lobby.transport
    local saved_bt = lobby.boot
    local saved_cp = lobby.coop
    local saved_ls = lobby.lockstep
    local saved_sk_ov = sakura.overlay
    local saved_sk_bt = sakura.boot

    local mock_ov = {
        show_toast = function(_, msg) toasts_g7[#toasts_g7 + 1] = tostring(msg) end,
        clear_toast = function() end,
        dismiss_toast_at = function() return false end,
    }
    lobby.overlay = mock_ov
    sakura.overlay = mock_ov
    lobby.boot = { log = function() end }
    sakura.boot = lobby.boot
    lobby.sakura = sakura
    lobby.coop = { is_active = function() return false end, leave_match = function() end }
    lobby.lockstep = nil
    lobby.transport = {
        is_online = function() return false end,
        is_connected = function() return true end,
        is_port_drifted = function() return false end,
        get_port = function() return 17777 end,
        get_requested_port = function() return 17777 end,
        update_advert = function() end,
        send = function() return true end,
    }
    lobby.open = true
    lobby.view = "room"
    lobby.role = "host"
    lobby.peer_connected = false
    lobby:set_banner("selftest_fail", "第 1 跳失败：本机 127.0.0.1:17777 未响应探针", {
        { label = "重新自检", act = "host_selftest", style = "parchment" },
    }, "error")
    sakura.selftest_seq = 50
    sakura.selftest_running = true

    -- 2P connects via TRANSPORT_HANDLERS.peer_connected -> clears selftest_fail & invalidates seq
    lobby_net.dispatch_transport_events(lobby, { { type = "peer_connected", ip = "127.0.0.1" } }, fake_now)
    check("g7_peer_connected_clears_selftest_banner_and_seq",
        lobby.peer_connected == true and lobby.last_banner == nil
        and sakura.selftest_running == false and sakura.selftest_seq > 50,
        string.format("banner=%s run=%s seq=%s", tostring(lobby.last_banner), tostring(sakura.selftest_running), tostring(sakura.selftest_seq)))

    -- Late result pushed with old seq OR matching seq while peer_connected == true must NOT pop banner or Toast
    local fake_ch_items = {
        { seq = 50, ok = false, hop = 1, code = "local_not_listening", sub_err = "probe_timeout", ms = 1002 },
        { seq = sakura.selftest_seq, ok = false, hop = 1, code = "local_not_listening", sub_err = "probe_timeout", ms = 1005 },
    }
    sakura._selftest_channel = { pop = function() return table.remove(fake_ch_items, 1) end }
    toasts_g7 = {}
    sakura_probe.drain(sakura, lobby)
    check("g7_drain_ignores_selftest_fail_when_2p_online",
        lobby.last_banner == nil and #toasts_g7 == 0,
        string.format("banner=%s toasts=%d", tostring(lobby.last_banner and lobby.last_banner.kind), #toasts_g7))
    sakura._selftest_channel = nil

    -- Verify clear_selftest_ui preserves version_mismatch banner
    lobby:set_banner("version_mismatch", "版本不一致提醒", {}, "warn")
    lobby:clear_selftest_ui()
    check("g7_clear_selftest_preserves_version_mismatch",
        lobby.last_banner ~= nil and lobby.last_banner.kind == "version_mismatch",
        tostring(lobby.last_banner and lobby.last_banner.kind))
    lobby:clear_banner()

    -- Verify on_return_lobby with peer=true clears stale selftest_fail banner
    lobby:set_banner("selftest_fail", "旧错误横幅", {}, "error")
    lobby_room.on_return_lobby(lobby, 1, nil, { peer_connected = true, peer_ready = true })
    check("g7_return_lobby_with_peer_clears_selftest_fail",
        lobby.peer_connected == true and lobby.last_banner == nil,
        tostring(lobby.last_banner and lobby.last_banner.kind))

    -- 7c. Manual click on "重新自检" while 2/2 connected -> no worker spawned, friendly Toast, clears stale banner
    toasts_g7 = {}
    lobby.peer_connected = true
    lobby:set_banner("selftest_fail", "残留红条", { { label = "重新自检", act = "host_selftest" } }, "error")
    lobby_input.handle_button(lobby, { id = "banner_action", act = "host_selftest" })
    check("g7_manual_selftest_in_2p_friendly_toast",
        lobby.last_banner == nil
        and sakura.selftest_running == false
        and sakura.selftest_result ~= nil and sakura.selftest_result.ok == true
        and sakura.selftest_result.code == "peer_connected"
        and #toasts_g7 >= 1 and toasts_g7[#toasts_g7]:find("2P 队友已在线连通 √", 1, true) ~= nil,
        tostring(toasts_g7[#toasts_g7]))

    -- 7d. Hop 2 ignores stale managed_last_error when official frpc is running; auto-trigger waits for unconfirmed frpc
    local sk_h2 = {
        managed_proc = nil,
        managed_last_error = "当前节点无权使用或已满载",
        official_frpc_running = true,
        frpc_running = true,
        tunnels = {},
    }
    check("g7_hop2_ignores_stale_managed_err_when_official_running",
        sakura_probe.evaluate_hop2_config(sk_h2, 17777, false, 17777) == nil,
        "should be nil")

    -- Auto-trigger waits for freshly spawned unconfirmed managed_proc (< 4s)
    local saved_th_g7 = love.thread
    local thread_spawned = 0
    love.thread = {
        getChannel = function() return { pop = function() return nil end, push = function() end } end,
        newThread = function()
            thread_spawned = thread_spawned + 1
            return { start = function() end }
        end,
    }
    lobby.peer_connected = false
    sakura:clear_host_selftest()
    sakura.managed_proc = { local_port = 17777, addr = "frp-new.com:31234", confirmed = false, started_at = fake_now - 0.5 }
    sakura.tunnels = {}
    sakura.log_detected_addr = nil
    sakura.managed_last_error = nil
    sakura.frpc_running = true
    sakura_probe.drain(sakura, lobby)
    check("g7_auto_selftest_waits_for_unconfirmed_frpc",
        thread_spawned == 0 and sakura.selftest_running == false,
        "spawned=" .. tostring(thread_spawned))
    sakura.managed_proc.confirmed = true
    sakura_probe.drain(sakura, lobby)
    check("g7_auto_selftest_runs_once_frpc_confirmed",
        thread_spawned == 1 and sakura.selftest_running == true,
        "spawned=" .. tostring(thread_spawned))
    sakura:clear_host_selftest()
    sakura.managed_proc = nil
    love.thread = saved_th_g7

    -- Hop 1 worker failure carries non-zero ms & sub_err
    local fn_st2 = loadstring(sakura_probe.HOST_SELFTEST_WORKER_CODE)
    local h1_raw = nil
    local saved_sock_g7 = package.loaded["socket"]
    love.thread = { getChannel = function() return { push = function(_, v) h1_raw = v end } end }
    package.loaded["socket"] = {
        gettime = function() return fake_now end,
        dns = { toip = function() return "127.0.0.1" end },
        tcp = function()
            return {
                settimeout = function() return 1 end,
                setoption = function() return 1 end,
                connect = function() fake_now = fake_now + 0.005; return nil, "connection refused" end,
                close = function() end,
            }
        end,
    }
    fn_st2("ch_h1", 9, 17777, "frp-ok.com", 54321)
    local h1_fmt = sakura_probe.format_selftest_result(h1_raw, 17777, "frp-ok.com:54321")
    check("g7_hop1_fail_reports_ms_and_sub_err",
        h1_raw ~= nil and h1_raw.ms >= 1 and h1_raw.sub_err == "refused"
        and h1_fmt ~= nil and h1_fmt.ms >= 1 and h1_fmt.sub_err == "refused",
        h1_raw and string.format("ms=%s sub=%s", tostring(h1_raw.ms), tostring(h1_raw.sub_err)) or "nil")

    love.thread = saved_th_g7
    package.loaded["socket"] = saved_sock_g7
    lobby.overlay = saved_ov
    sakura.overlay = saved_sk_ov
    lobby.sakura = saved_sk
    lobby.transport = saved_tr
    lobby.boot = saved_bt
    sakura.boot = saved_sk_bt
    lobby.coop = saved_cp
    lobby.lockstep = saved_ls
end

print(string.format("VERIFY_P1_SAKURA_AND_MOBILE_UX: PASS=%d FAIL=%d", pass_count, fail_count))
if fail_count > 0 then
    os.exit(1)
end
