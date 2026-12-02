-- KR-MP SakuraFrp 3-Hop Host Self-Test & 4-Line Application-Layer Carrier Probe
-- Extracted from sakura.lua to keep client modules flat and <= 1,000 lines (zero simulation impact).
-- Strictly read-only / non-privileged network probing (NO UAC firewall modification).
local proto = require("kr_mp.proto")
local lobby_prefs = require("kr_mp.lobby_prefs")
local workers = require("kr_mp.sakura_workers")

local M = {}

M.CARRIER_ORDER = { "default", "dx", "yd", "lt" }
M.CARRIER_SHORT = { default = "默认", dx = "电信", yd = "移动", lt = "联通" }
M.CARRIER_NAMES = {
    default = "默认线",
    dx = "电信专线 (dx.)",
    yd = "移动专线 (yd.)",
    lt = "联通专线 (lt.)",
}

-- Classify application-layer response to {"t":"PROBE"}\n
-- Returns (host_ready_or_nil, app_status, host_ver_or_nil)
function M.classify_probe_response(raw_line, rerr)
    local raw = tostring(raw_line or "")
    local b1 = (#raw > 0) and raw:byte(1) or nil
    if raw:find('"PROBE_OK"', 1, true) then
        local ready = (raw:find('"ready":false', 1, true) == nil)
        local ver = raw:match('"ver":"([^"]+)"')
        return ready, ready and "ready" or "busy", ver
    elseif b1 == 0x15 or b1 == 0x16 or raw:sub(1, 5) == "HTTP/" or raw:find("<html", 1, true) then
        return false, "tls_or_http", nil
    elseif rerr == "closed" then
        return false, "host_not_ready", nil
    end
    return nil, "legacy_or_busy", nil
end

-- Extract the SakuraFrp relay endpoint (skip P2P primary when dual "p2p|relay" is present)
function M.extract_relay_endpoint(raw_addr)
    local primary, fallback = proto.split_fallback_addr(raw_addr or "")
    local target = (fallback and #fallback > 0) and fallback or primary
    if type(target) ~= "string" or #target == 0 then return nil, nil end
    local host, port_s = target:match("^([^:]+):(%d+)$")
    local port = tonumber(port_s)
    if not host or not port or port <= 0 or port > 65535 then return nil, nil end
    return host, math.floor(port)
end

-- Hop 2 static & log health inspector (pure & testable without real frpc process)
function M.evaluate_hop2_config(sakura, host_port, is_port_drifted, req_port)
    local want_port = tonumber(host_port) or proto.DEFAULT_TCP_PORT
    if is_port_drifted then
        local rp = tonumber(req_port) or proto.DEFAULT_TCP_PORT
        return {
            ok = false, hop = 2, code = "port_drifted",
            summary = string.format("端口漂移：%d 被占 -> 当前 %d", rp, want_port),
            detail = string.format(
                "本机端口 %d 被占用，房间已改用 %d！请关闭占用 %d 的程序或把樱花隧道本地端口改为 %d。",
                rp, want_port, rp, want_port),
        }
    end
    if not sakura then return nil end

    -- Check managed frpc local_port mismatch (e.g. opened 17780 tunnel while hosting 17777 room)
    local mp = sakura.managed_proc
    if mp and tonumber(mp.local_port) and tonumber(mp.local_port) ~= want_port then
        return {
            ok = false, hop = 2, code = "port_mismatch",
            summary = string.format("端口错配：隧道指向 %d (应为 %d)", tonumber(mp.local_port), want_port),
            detail = string.format(
                "当前启动的樱花隧道本地端口是 %d，但房间监听的是 %d！请在「樱花助手」改启或新建 %d 隧道。",
                tonumber(mp.local_port), want_port, want_port),
        }
    end

    -- Check OpenAPI online tunnels for wrong local_ip or wrong local_port
    local has_matching_online = false
    local bad_ip_tunnel = nil
    local wrong_port_tunnel = nil
    for _, t in ipairs(sakura.tunnels or {}) do
        if t.online and (t.type == "tcp" or t.type == "etcp") then
            local tp = tonumber(t.local_port) or 0
            local lip = tostring(t.local_ip or "127.0.0.1"):lower()
            if tp == want_port then
                has_matching_online = true
                if lip ~= "127.0.0.1" and lip ~= "localhost" and lip ~= "" then
                    bad_ip_tunnel = t
                end
            elseif not wrong_port_tunnel and tp > 0 then
                wrong_port_tunnel = t
            end
        end
    end
    if bad_ip_tunnel then
        return {
            ok = false, hop = 2, code = "local_ip_bad",
            summary = "隧道本地 IP 错误：" .. tostring(bad_ip_tunnel.local_ip),
            detail = string.format(
                "樱花隧道「%s」的本地 IP 填成了 %s（应为 127.0.0.1），外网流量无法送达本机游戏！请在樱花面板改为 127.0.0.1。",
                tostring(bad_ip_tunnel.name), tostring(bad_ip_tunnel.local_ip)),
        }
    end
    if (not has_matching_online) and (not mp) and wrong_port_tunnel then
        local wp = tonumber(wrong_port_tunnel.local_port) or 0
        return {
            ok = false, hop = 2, code = "port_mismatch",
            summary = string.format("端口错配：仅 %d 隧道在线", wp),
            detail = string.format(
                "检测到在线隧道「%s」指向本地 %d 端口，而不是房间端口 %d（%s）！请开启或新建本地端口 %d 的 TCP 隧道。",
                tostring(wrong_port_tunnel.name), wp, want_port,
                wp == 17780 and "17780 是公网中继服端口，直连房须填 17777" or "端口不匹配",
                want_port),
        }
    end

    -- Check parsed log local_port / local_ip / TLS warnings
    if sakura.log_detected_is_http == true then
        return {
            ok = false, hop = 2, code = "tls_enabled",
            summary = "隧道误开 HTTPS/TLS",
            detail = "樱花日志显示隧道开启了「自动 HTTPS / 强制 TLS」，会破坏 TCP 帧同步！请在樱花面板关闭自动 HTTPS 与强制 TLS 后重启隧道。",
        }
    end
    if tonumber(sakura.log_detected_local_port) and tonumber(sakura.log_detected_local_port) ~= want_port then
        local lp = tonumber(sakura.log_detected_local_port)
        return {
            ok = false, hop = 2, code = "port_mismatch",
            summary = string.format("日志端口错配：%d != %d", lp, want_port),
            detail = string.format(
                "樱花日志显示当前活跃隧道映射到本地 %d 端口，与房间端口 %d 不一致！请改用 %d 隧道。",
                lp, want_port, want_port),
        }
    end
    local log_lip = tostring(sakura.log_detected_local_ip or ""):lower()
    if #log_lip > 0 and log_lip ~= "127.0.0.1" and log_lip ~= "localhost" then
        return {
            ok = false, hop = 2, code = "local_ip_bad",
            summary = "日志本地 IP 非 127.0.0.1",
            detail = string.format("樱花日志显示隧道指向 %s，请改为 127.0.0.1 后重启隧道。", log_lip),
        }
    end
    if type(sakura.managed_last_error) == "string" and #sakura.managed_last_error > 0
        and (not mp) and (not has_matching_online) and (not sakura.official_frpc_running) then
        return {
            ok = false, hop = 2, code = "frpc_error",
            summary = "独立 frpc 异常退出",
            detail = "樱花独立版 frpc 报错：" .. sakura.managed_last_error,
        }
    end
    if sakura.log_warning_kind == "vip_denied" and type(sakura.log_warning) == "string" and #sakura.log_warning > 0 then
        return {
            ok = false, hop = 2, code = "frpc_error",
            summary = "樱花节点无权使用",
            detail = sakura.log_warning,
        }
    end
    if (not mp) and (not sakura.frpc_running) and (not has_matching_online) then
        return {
            ok = false, hop = 2, code = "frpc_not_running",
            summary = "未启动樱花隧道 (frpc)",
            detail = string.format("未检测到运行中的樱花隧道，请点「樱花助手」启动本地端口 %d 的 TCP 隧道。", want_port),
        }
    end
    return nil
end

-- Background love.thread worker: Hop 1 (127.0.0.1:local_port PROBE) + Hop 3 (ext_host:ext_port PROBE)
M.HOST_SELFTEST_WORKER_CODE = [===[
local ch_name, seq, local_port, ext_host, ext_port = ...
local ch = love.thread.getChannel(ch_name)
local ok_s, socket = pcall(require, "socket")
if not ok_s or not socket then
    ch:push({ seq = seq, ok = false, hop = 1, code = "no_socket", err = "no_socket" })
    return
end

local function probe_tcp_app(host, port, conn_to, read_to)
    local ip = host:match("^%d+%.%d+%.%d+%.%d+$") and host or socket.dns.toip(host)
    if not ip then return false, "dns_fail", 0, "" end
    local s = socket.tcp()
    if not s then return false, "sock_fail", 0, "" end
    s:settimeout(conn_to)
    local t0 = socket.gettime()
    local ok, cerr = s:connect(ip, port)
    local ms = math.max(1, math.floor((socket.gettime() - t0) * 1000 + 0.5))
    if ok ~= 1 then
        pcall(s.close, s)
        return false, (cerr == "timeout") and "timeout" or "refused", ms, ""
    end
    pcall(s.setoption, s, "tcp-nodelay", true)
    s:settimeout(read_to)
    local sent_ok = s:send('{"t":"PROBE"}\n')
    if not sent_ok then
        pcall(s.close, s)
        return false, "send_fail", ms, ""
    end
    local line, rerr, partial = s:receive("*l")
    local rtt = math.max(1, math.floor((socket.gettime() - t0) * 1000 + 0.5))
    pcall(s.close, s)
    local raw = line or partial or ""
    local b1 = (#raw > 0) and raw:byte(1) or nil
    if raw:find('"PROBE_OK"', 1, true) then
        return true, "ok", rtt, raw
    elseif b1 == 0x15 or b1 == 0x16 or raw:sub(1, 5) == "HTTP/" or raw:find("<html", 1, true) then
        return false, "tls_enabled", rtt, raw
    elseif rerr == "closed" then
        return false, "port_or_fw_refused", rtt, raw
    else
        return false, "probe_timeout", rtt, raw
    end
end

-- Hop 1: Verify local host TCP listener is alive and responding PROBE_OK
local ok1, code1, ms1 = probe_tcp_app("127.0.0.1", tonumber(local_port) or 17777, 1.0, 2.0)
if not ok1 then
    ch:push({ seq = seq, ok = false, hop = 1, code = "local_not_listening", sub_err = code1, ms = ms1, local_ms = ms1 })
    return
end

-- Hop 3: Loopback through SakuraFrp external relay address (immune to NAT Hairpinning!)
local ok3, code3, ms3, raw3 = probe_tcp_app(tostring(ext_host or ""), tonumber(ext_port) or 0, 2.5, 1.8)
if ok3 then
    ch:push({ seq = seq, ok = true, hop = 3, code = "ok", ms = ms3, local_ms = ms1, raw = raw3 })
else
    ch:push({ seq = seq, ok = false, hop = 3, code = code3, ms = ms3, local_ms = ms1 })
end
]===]

function M.format_selftest_result(raw_res, host_port, ext_addr)
    local p = tonumber(host_port) or proto.DEFAULT_TCP_PORT
    if not raw_res then return nil end
    if raw_res.ok then
        local ms = tonumber(raw_res.ms) or 1
        return {
            ok = true, hop = 3, code = "ok", ms = ms, addr = ext_addr, port = p,
            summary = string.format("外网链路实测畅通 √ (%dms)", ms),
            detail = string.format("三跳自检全部通过：本机 %d 监听正常 -> 樱花隧道在线 -> 外网回连实测 %dms √", p, ms),
        }
    end
    local code = tostring(raw_res.code or "unknown")
    local map = {
        local_not_listening = {
            summary = string.format("本机 %d 未监听", p),
            detail = string.format("第 1 跳失败：本机 127.0.0.1:%d 未响应探针（请确认房间未关闭且安全软件未拦截本地回环）。", p),
        },
        tls_enabled = {
            summary = "误开 HTTPS/TLS 封装",
            detail = "第 3 跳失败：外网回连收到 HTTPS/TLS 握手字节！请在樱花面板关闭该隧道的「强制 TLS」与「自动 HTTPS」后重启隧道。",
        },
        port_or_fw_refused = {
            summary = "节点通但转发本机失败",
            detail = string.format(
                "第 3 跳失败：已连到樱花节点，但转发本机游戏被拒！请排查：①隧道本地端口须为 %d（勿填成 17780）②本地 IP 须为 127.0.0.1 ③Windows 防火墙/杀软是否拦截本游戏。",
                p),
        },
        dns_fail = {
            summary = "樱花域名解析失败",
            detail = "第 3 跳失败：无法解析樱花节点域名，请检查本机 DNS 或关闭异常系统代理后重试。",
        },
        timeout = {
            summary = "外网回连樱花节点超时",
            detail = "第 3 跳失败：连接樱花外网地址超时，请确认隧道已启动、节点未拥堵，或更换更低负载节点。",
        },
        refused = {
            summary = "樱花外网端口被拒",
            detail = "第 3 跳失败：樱花外网节点拒绝连接，请确认樱花隧道已开启且未在官网被停用。",
        },
        probe_timeout = {
            summary = "外网回连无应用层响应",
            detail = string.format(
                "第 3 跳失败：连上外网端口但未收到游戏回包，请确认隧道本地端口为 %d 且未被其他程序占用。", p),
        },
    }
    local info = map[code] or {
        summary = "外网链路自检未通过",
        detail = string.format("樱花链路自检异常（%s），请点「樱花助手」核对本地端口 %d 与隧道状态。", code, p),
    }
    return {
        ok = false, hop = tonumber(raw_res.hop) or 3, code = code,
        sub_err = raw_res.sub_err,
        ms = tonumber(raw_res.ms) or tonumber(raw_res.local_ms) or 0, addr = ext_addr, port = p,
        summary = info.summary, detail = info.detail,
    }
end

function M.clear_host_selftest(sakura)
    if not sakura then return end
    sakura.selftest_seq = (sakura.selftest_seq or 0) + 1
    sakura.selftest_running = false
    sakura.selftest_result = nil
    sakura._selftest_target_key = nil
end

function M.start_host_selftest(sakura, lobby, host_port, raw_ext_addr, opts)
    if not sakura then return false end
    if os.getenv("KR_MP_AUTO_COOP") or os.getenv("KR_MP_AUTO_M2") or os.getenv("KR_MP_AUTO_SAKURA") then
        return false
    end
    local port = tonumber(host_port) or proto.DEFAULT_TCP_PORT
    local silent = (type(opts) == "table" and opts.silent == true)
    if lobby and lobby.peer_connected == true then
        sakura.selftest_seq = (sakura.selftest_seq or 0) + 1
        sakura.selftest_running = false
        local ok_res = {
            ok = true, hop = 3, code = "peer_connected", ms = 0, port = port,
            summary = "2P 队友已在线连通 √（无需再测）",
            detail = "2P 队友已在线连通 √（无需再测）",
        }
        sakura.selftest_result = ok_res
        sakura._selftest_target_key = nil
        if lobby.clear_banner then
            lobby:clear_banner("selftest_fail")
            lobby:clear_banner("selftest_ok")
        end
        if (not silent) and sakura.overlay and sakura.overlay.show_toast then
            sakura.overlay:show_toast(ok_res.summary, 3.0)
        end
        return true, ok_res
    end
    local is_drifted = (lobby and lobby.transport and lobby.transport.is_port_drifted and lobby.transport:is_port_drifted()) == true
    local req_port = (lobby and lobby.transport and lobby.transport.get_requested_port and lobby.transport:get_requested_port()) or proto.DEFAULT_TCP_PORT

    -- Hop 2 synchronous configuration & log health check
    local hop2_err = M.evaluate_hop2_config(sakura, port, is_drifted, req_port)
    if hop2_err then
        sakura.selftest_running = false
        sakura.selftest_result = hop2_err
        sakura._selftest_target_key = "err:" .. tostring(port) .. ":" .. tostring(hop2_err.code)
        if lobby and lobby.set_banner and lobby.view == "room" and lobby.role == "host" then
            lobby:set_banner("selftest_fail", hop2_err.detail, {
                { label = "打开樱花助手", act = "open_sakura", style = "azure" },
                { label = "重新自检", act = "host_selftest", style = "parchment" },
            }, "error")
        end
        if not silent and sakura.overlay then
            sakura.overlay:show_toast(hop2_err.detail, 5.5)
        end
        return false, hop2_err
    end

    local ext_addr = raw_ext_addr
    if not ext_addr or #tostring(ext_addr) == 0 then
        local disp, copy = sakura:get_host_share_addr(port)
        ext_addr = copy or disp
    end
    local ext_host, ext_port = M.extract_relay_endpoint(ext_addr)
    if not ext_host or not ext_port then
        return false, "no_ext_addr"
    end
    if not (love and love.thread and love.thread.newThread and love.thread.getChannel) then
        return false, "no_thread"
    end

    sakura._selftest_channel = sakura._selftest_channel or love.thread.getChannel("kr_mp_sakura_selftest")
    sakura.selftest_seq = (sakura.selftest_seq or 0) + 1
    sakura.selftest_running = true
    sakura._selftest_port = port
    sakura._selftest_ext_addr = ext_host .. ":" .. tostring(ext_port)
    sakura._selftest_target_key = tostring(port) .. "|" .. sakura._selftest_ext_addr
    sakura._selftest_silent = silent

    local ok, th = pcall(love.thread.newThread, M.HOST_SELFTEST_WORKER_CODE)
    if not ok or not th then
        sakura.selftest_running = false
        return false, "thread_fail"
    end
    th:start("kr_mp_sakura_selftest", sakura.selftest_seq, port, ext_host, ext_port)
    if not silent and sakura.overlay then
        sakura.overlay:show_toast("正在执行樱花三跳自检（本机监听 -> frpc -> 外网回连）...", 2.4)
    end
    return true
end

function M.start_carrier_probe(sakura, raw_addr)
    if not sakura then return false end
    local primary = proto.split_fallback_addr(raw_addr or "")
    local base, port, _, supports_carrier = lobby_prefs.parse_sakura_parts(primary or raw_addr)
    if not base or not port or not supports_carrier then
        if sakura.overlay then
            sakura.overlay:show_toast("当前地址不支持 默认/电信/移动/联通 四线测速（需 frp-*.com:端口 格式）。", 2.8)
        end
        return false
    end
    if not (love and love.thread and love.thread.newThread and love.thread.getChannel) then
        return false
    end
    sakura._probe_channel = sakura._probe_channel or love.thread.getChannel("kr_mp_sakura_probe")
    sakura.probe_seq = (sakura.probe_seq or 0) + 1
    sakura.probe_running = true
    local ok, th = pcall(love.thread.newThread, workers.PROBE_WORKER_CODE)
    if not ok or not th then
        sakura.probe_running = false
        return false
    end
    th:start("kr_mp_sakura_probe", sakura.probe_seq, base, tonumber(port))
    if sakura.overlay then
        sakura.overlay:show_toast("正在并发四线应用层测速：默认 / 电信(dx) / 移动(yd) / 联通(lt)...", 2.4)
    end
    return true
end

function M.get_probe_label(sakura, addr, carrier_id, fallback_lbl)
    local pr = sakura and sakura.probe_result
    if not pr or not pr.results then return fallback_lbl end
    local primary = proto.split_fallback_addr(addr or "")
    local base, port = lobby_prefs.parse_sakura_parts(primary or addr)
    if not base or base ~= pr.base or tonumber(port) ~= tonumber(pr.port) then
        return fallback_lbl
    end
    local r = pr.results[carrier_id]
    local short = M.CARRIER_SHORT[carrier_id] or "默认"
    if not r then return fallback_lbl end
    if r.ok then
        if r.app_status == "tls_or_http" then return short .. "TLS!" end
        local mark = (pr.best == carrier_id) and "★" or ((r.host_ready == true) and "√" or "")
        return string.format("%s%d%s", short, tonumber(r.ms) or 0, mark)
    end
    return short .. (r.err == "dns" and "无" or "×")
end

function M.format_carrier_probe_summary(res)
    local r = (res and res.results) or {}
    local parts = {}
    for _, id in ipairs(M.CARRIER_ORDER) do
        local name = M.CARRIER_SHORT[id]
        local x = r[id]
        if x and x.ok then
            local tag = (x.host_ready == true) and "√"
                or ((x.app_status == "host_not_ready") and "(未建房)"
                    or ((x.app_status == "tls_or_http") and "(TLS错)" or ""))
            parts[#parts + 1] = string.format("%s %dms%s", name, tonumber(x.ms) or 0, tag)
        else
            parts[#parts + 1] = name .. " 不通"
        end
    end
    local head
    if res and res.any_ready then
        head = "四线测速完成（房主已就绪 √）："
    elseif res and res.any_tls then
        head = "四线测速异常（检测到 HTTPS/TLS）："
    elseif res and res.any_not_ready then
        head = "节点可达但房主未就绪："
    else
        head = "四线测速完成："
    end
    local line = head .. table.concat(parts, " | ")
    if res and res.best_addr and res.any_ready then
        line = line .. " -> 已自动选最快线！"
    elseif res and res.best_addr and (not res.any_not_ready) and (not res.any_tls) then
        line = line .. " -> 已选最快线！"
    end
    return line
end

function M.drain(sakura, lobby)
    if not sakura then return end
    -- 1. Drain 2P 4-line carrier probe
    if sakura._probe_channel then
        while true do
            local res = sakura._probe_channel:pop()
            if not res then break end
            if res.seq == sakura.probe_seq then
                sakura.probe_running = false
                if res.ok then
                    sakura.probe_result = res
                    if res.best_addr and lobby then
                        lobby.sakura_ip_input, lobby.ip_input = res.best_addr, res.best_addr
                        lobby_prefs.record_recent_addr(lobby, res.best_addr)
                        lobby:save_prefs()
                    end
                    local summary = M.format_carrier_probe_summary(res)
                    if lobby and lobby.set_banner then
                        if res.any_ready then
                            lobby:clear_banner("host_not_ready")
                            lobby:clear_banner("sakura_tls")
                            lobby:clear_banner("connect_failed")
                        elseif res.any_tls then
                            lobby:set_banner("sakura_tls",
                                "检测到房主樱花隧道误开了「自动 HTTPS / 强制 TLS」：请房主关闭后重启隧道！", {
                                    { label = "重测四线", act = "sakura_probe", style = "azure" },
                                }, "error")
                        elseif res.any_not_ready then
                            lobby:set_banner("host_not_ready",
                                "樱花节点畅通，但房主游戏未就绪！请房主确认：①已点「创建房间」②隧道本地端口为 17777。", {
                                    { label = "重试直连", act = "retry_sakura", style = "battle" },
                                    { label = "重测四线", act = "sakura_probe", style = "azure" },
                                }, "warn")
                        elseif not res.best_addr then
                            lobby:set_banner("connect_failed",
                                "默认/电信/移动/联通四条线路均不可达：请确认房主隧道已启动且地址复制完整。", {
                                    { label = "重测四线", act = "sakura_probe", style = "azure" },
                                }, "error")
                        end
                    end
                    if sakura.overlay then sakura.overlay:show_toast(summary, 5.0) end
                elseif sakura.overlay then
                    sakura.overlay:show_toast("四线测速失败：" .. tostring(res.err), 3.0)
                end
            end
        end
    end

    -- 2. Drain 1P 3-hop host self-test
    local peer_online = (lobby ~= nil and lobby.peer_connected == true)
    if peer_online and lobby.clear_banner then
        lobby:clear_banner("selftest_fail")
        lobby:clear_banner("selftest_ok")
    end
    if sakura._selftest_channel then
        while true do
            local raw = sakura._selftest_channel:pop()
            if not raw then break end
            if raw.seq == sakura.selftest_seq then
                sakura.selftest_running = false
                if peer_online then
                    if sakura.boot and sakura.boot.log then
                        sakura.boot:log("[SAKURA] Ignoring late 3-hop host selftest result (2P peer already connected)")
                    end
                else
                    local formatted = M.format_selftest_result(raw, sakura._selftest_port, sakura._selftest_ext_addr)
                    sakura.selftest_result = formatted
                    if formatted then
                        if sakura.boot and sakura.boot.log then
                            sakura.boot:log("[SAKURA] 3-hop host selftest: ok=%s hop=%d code=%s sub=%s ms=%d",
                                tostring(formatted.ok), formatted.hop, tostring(formatted.code),
                                tostring(formatted.sub_err or "-"), formatted.ms or 0)
                        end
                        local host_waiting = (lobby ~= nil and lobby.view == "room" and lobby.role == "host" and not lobby.peer_connected)
                        if formatted.ok then
                            if lobby and lobby.clear_banner then lobby:clear_banner("selftest_fail") end
                            if host_waiting and lobby.set_banner then
                                lobby:set_banner("selftest_ok", formatted.summary .. " · 点右侧一键复制地址发给 2P 队友！", {
                                    { label = "复制樱花地址", act = "copy_net_info", style = "battle" },
                                }, "ok")
                            end
                            if (not sakura._selftest_silent) and sakura.overlay then
                                sakura.overlay:show_toast(formatted.summary, 3.6)
                            end
                        else
                            if host_waiting and lobby.set_banner then
                                lobby:set_banner("selftest_fail", formatted.detail, {
                                    { label = "打开樱花助手", act = "open_sakura", style = "azure" },
                                    { label = "重新自检", act = "host_selftest", style = "parchment" },
                                }, "error")
                            end
                            if (lobby == nil or host_waiting) and sakura.overlay then
                                sakura.overlay:show_toast(formatted.detail, 6.0)
                            end
                        end
                    end
                end
            end
        end
    end

    -- 3. Auto-trigger 3-hop self-test once when Host enters War Table with an active Sakura tunnel
    if lobby and lobby.open and lobby.view == "room" and lobby.role == "host"
        and lobby.transport and (not lobby.transport:is_online()) and (not lobby.peer_connected)
        and (not sakura.selftest_running) then
        -- Wait briefly for freshly spawned standalone frpc to finish remote registration before auto-probing Hop 3
        local mp = sakura.managed_proc
        if mp and mp.confirmed ~= true and (tonumber(mp.started_at) or 0) > 0 then
            local now_t = (love and love.timer and love.timer.getTime and love.timer.getTime()) or os.clock()
            if (now_t - mp.started_at) < 4.0 then
                return
            end
        end
        local port = (lobby.transport.get_port and lobby.transport:get_port()) or proto.DEFAULT_TCP_PORT
        local disp, copy = sakura:get_host_share_addr(port)
        local key = nil
        if disp then
            local eh, ep = M.extract_relay_endpoint(copy or disp)
            if eh and ep then key = tostring(port) .. "|" .. eh .. ":" .. tostring(ep) end
        elseif lobby.net_tab == "sakura" then
            local hop2 = M.evaluate_hop2_config(sakura, port,
                lobby.transport.is_port_drifted and lobby.transport:is_port_drifted(),
                lobby.transport.get_requested_port and lobby.transport:get_requested_port())
            if hop2 then key = "err:" .. tostring(port) .. ":" .. tostring(hop2.code) end
        end
        if key and key ~= sakura._selftest_target_key then
            M.start_host_selftest(sakura, lobby, port, copy or disp, { silent = true })
        end
    end
end

return M
