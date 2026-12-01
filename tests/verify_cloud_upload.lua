-- Unit test: KR-MP Layer 3 Zero-Config EdgeOne HTTPS Cloud Uploader
-- Covers: URL normalization, WinINet POST snippet compilation & URL parser,
--         Path A (active relay) / Path B (default EdgeOne HTTPS) / Path C (custom relay),
--         non-blocking love.thread channel polling, stale-seq filtering, and error mapping.

package.path = "client/?.lua;client/?/init.lua;" .. package.path

local pass_cnt, fail_cnt = 0, 0
local function check(cond, msg)
    if cond then
        pass_cnt = pass_cnt + 1
    else
        fail_cnt = fail_cnt + 1
        io.stderr:write("FAIL: " .. tostring(msg) .. "\n")
    end
end

-- Stub minimal love runtime (timer, thread, system)
local fake_now = 100.0
local created_threads = {}
local channels = {}
local last_clip = nil

local function make_channel(name)
    local q = {}
    local ch = {
        name = name,
        clear = function() q = {} end,
        push = function(_, v) q[#q + 1] = v end,
        pop = function()
            if #q == 0 then return nil end
            return table.remove(q, 1)
        end,
    }
    channels[name] = ch
    return ch
end

_G.love = {
    timer = { getTime = function() return fake_now end },
    system = {
        getOS = function() return "Windows" end,
        setClipboardText = function(t) last_clip = t; return true end,
    },
    thread = {
        getChannel = function(name)
            return channels[name] or make_channel(name)
        end,
        newThread = function(src)
            local fn, err = loadstring(src)
            assert(fn, "thread Lua syntax error: " .. tostring(err))
            local th = {
                src = src,
                started_args = nil,
                start = function(self, ...)
                    self.started_args = { ... }
                end,
                getError = function() return nil end,
            }
            created_threads[#created_threads + 1] = th
            return th
        end,
    },
}

local proto = require("kr_mp.proto")
local win_util = require("kr_mp.win_util")
local cloud = require("kr_mp.diagnostics_cloud")

-- 1. Verify WININET_THREAD_POST_SRC compiles cleanly and kr_parse_http_url works
local parse_fn, perr = loadstring(win_util.WININET_THREAD_POST_SRC .. "\nreturn kr_parse_http_url")
check(parse_fn ~= nil, "WININET_THREAD_POST_SRC should compile: " .. tostring(perr))
local kr_parse_http_url = parse_fn()
do
    local s, h, p, pa = kr_parse_http_url("https://kr-mp-report-eixhrorj.edgeone.dev/report")
    check(s == "https" and h == "kr-mp-report-eixhrorj.edgeone.dev" and p == 443 and pa == "/report",
        "parse default EdgeOne HTTPS URL")
    local s2, h2, p2, pa2 = kr_parse_http_url("http://127.0.0.1:8787/api/r")
    check(s2 == "http" and h2 == "127.0.0.1" and p2 == 8787 and pa2 == "/api/r",
        "parse explicit HTTP port URL")
    local s3, h3, p3, pa3 = kr_parse_http_url("https://example.com")
    check(s3 == "https" and h3 == "example.com" and p3 == 443 and pa3 == "/",
        "parse bare HTTPS origin")
    local s4 = kr_parse_http_url("127.0.0.1:17780")
    check(s4 == nil, "reject non-HTTP host:port")
end

-- 2. Verify URL normalization helper
check(cloud.normalize_http_url("https://kr-mp-report-eixhrorj.edgeone.dev") == "https://kr-mp-report-eixhrorj.edgeone.dev/report",
    "bare origin gets /report appended")
check(cloud.normalize_http_url("https://kr-mp-report-eixhrorj.edgeone.dev/") == "https://kr-mp-report-eixhrorj.edgeone.dev/report",
    "trailing-slash origin gets /report appended")
check(cloud.normalize_http_url("https://kr-mp-report-eixhrorj.edgeone.dev/report") == "https://kr-mp-report-eixhrorj.edgeone.dev/report",
    "existing /report path preserved")
check(cloud.normalize_http_url("http://127.0.0.1:17781/custom") == "http://127.0.0.1:17781/custom",
    "custom HTTP path preserved")
check(cloud.normalize_http_url("frp-ski.com:54321") == nil, "non-HTTP returns nil")

-- Helper to create a minimal mock diagnostics object
local function make_diag()
    local toasts = {}
    local d = {
        upload = cloud.new_state(),
        has_unread_issue = true,
        prev_issue_fname = nil,
        boot = {
            log = function() end,
            overlay = {
                show_toast = function(_, msg) toasts[#toasts + 1] = msg end,
            },
        },
        _toasts = toasts,
        _collect_secrets = function() return {} end,
        _resolve_or_build_report = function()
            return {
                format = "kr-mp-report-v1",
                reason = "manual",
                env = { mod_version = proto.MOD_VERSION, os = "Windows" },
                match = { level_idx = 101, level_name = "1代 第1关", last_tick = 360 },
                logs = { "[BOOT] ok" },
            }, false
        end,
    }
    d.sanitize_text = function(s) return tostring(s or "") end
    return d
end

-- 3. sync_modal_defaults: Sakura/LAN keeps server_addr empty (uses built-in EdgeOne cloud!)
do
    local d = make_diag()
    d.upload.server_addr = "127.0.0.1:17780"
    local sakura_lobby = {
        server_input = "127.0.0.1:17780",
        server_connected = false,
        transport = { is_online = function() return false end, is_connected = function() return false end },
    }
    cloud.sync_modal_defaults(d, sakura_lobby)
    check(d.upload.server_addr == "", "Sakura/LAN clears stale 127.0.0.1:17780 when not custom_target")

    -- Connected to report_ok Online relay fills cur_addr
    local online_lobby = {
        server_connected = true,
        server_report_ok = true,
        transport = {
            is_online = function() return true end,
            is_connected = function() return true end,
            get_server_addr = function() return "relay.example.com:17780" end,
        },
    }
    cloud.sync_modal_defaults(d, online_lobby)
    check(d.upload.server_addr == "relay.example.com:17780", "Active report_ok online relay populates server_addr")
end

-- 4. Path B (default): SakuraFrp player clicks upload -> non-blocking HTTPS POST to EdgeOne URL!
do
    created_threads = {}
    channels = {}
    last_clip = nil
    local d = make_diag()
    local sakura_lobby = {
        server_input = "127.0.0.1:17780",
        server_connected = false,
        transport = { is_online = function() return false end, is_connected = function() return false end },
    }
    local ok, st = cloud.start(d, sakura_lobby, nil, "樱花卡顿测试", "lobby_modal")
    check(ok == true and st == "sending", "Sakura default cloud upload starts immediately")
    check(d.upload.via == "https", "Sakura upload routes to via='https'")
    check(#created_threads == 1, "Spawned 1 background love.thread for HTTPS POST")
    local args = created_threads[1].started_args
    check(args[3] == cloud.DEFAULT_CLOUD_URL, "Target URL defaults to built-in EdgeOne /report")
    local decoded_body = proto.decode(args[4])
    check(type(decoded_body) == "table" and decoded_body.note == "樱花卡顿测试"
        and decoded_body.report and decoded_body.report.format == "kr-mp-report-v1",
        "Request JSON envelope contains sanitized note + kr-mp-report-v1 report")

    -- Stale seq message must be ignored
    local ch = channels[args[1]]
    ch:push({ seq = 9999, status = 200, body = '{"ok":true,"code":"R-XXXX"}' })
    cloud.update(d)
    check(d.upload.state == "sending", "Mismatched seq response is ignored")

    -- Real matching response completes upload and copies ticket to clipboard
    ch:push({ seq = args[2], status = 200, body = '{"ok":true,"code":"R-8M4K","bytes":1420}' })
    cloud.update(d)
    check(d.upload.state == "done", "Valid 200 JSON transitions state to 'done'")
    check(d.upload.code == "R-8M4K" and d.upload.bytes == 1420, "Ticket code and bytes stored")
    check(d.has_unread_issue == false, "Unread issue badge cleared on upload success")
    check(type(last_clip) == "string" and last_clip:find("#R%-8M4K") ~= nil, "Ticket copied to clipboard")
end

-- 5. Connected to OLD Online relay (server_report_ok = false) gracefully falls back to built-in HTTPS!
do
    created_threads = {}
    local d = make_diag()
    local old_relay_lobby = {
        server_connected = true,
        server_report_ok = false,
        transport = {
            is_online = function() return true end,
            is_connected = function() return true end,
            get_server_addr = function() return "old-relay.example.com:17780" end,
        },
    }
    local ok = cloud.start(d, old_relay_lobby, nil, "", "lobby_modal")
    check(ok == true and d.upload.via == "https", "Old Online relay falls back to built-in HTTPS instead of failing")
end

-- 6. Path A: Active report_ok Online relay reuses existing TCP socket
do
    local sent_packets = {}
    local d = make_diag()
    local ok_relay_lobby = {
        server_connected = true,
        server_report_ok = true,
        transport = {
            is_online = function() return true end,
            is_connected = function() return true end,
            get_server_addr = function() return "relay.example.com:17780" end,
            send = function(_, pkt) sent_packets[#sent_packets + 1] = pkt; return true end,
        },
    }
    local ok, st = cloud.start(d, ok_relay_lobby, nil, "公网服测试", "lobby_modal")
    check(ok == true and st == "sending" and d.upload.via == "active", "Active report_ok relay uses Path A TCP")
    check(#sent_packets == 1 and sent_packets[1].t == "BUG_REPORT", "Sent BUG_REPORT over active socket")
end

-- 7. Error handling (429, 503 server message, network failure, timeout)
do
    local d = make_diag()
    d.upload.state = "sending"
    d.upload.via = "https"
    cloud.handle_http_result(d, { status = 503, body = '{"ok":false,"error":"服务端未绑定 KV 存储 (KR_REPORTS_KV)"}' })
    check(d.upload.state == "error" and d.upload.err:find("KV") ~= nil, "Server JSON error surfaced clearly")

    d.upload.state = "sending"
    cloud.handle_http_result(d, { status = 429, body = "" })
    check(d.upload.state == "error" and d.upload.err:find("频繁") ~= nil, "429 maps to friendly rate-limit message")

    d.upload.state = "sending"
    cloud.handle_http_result(d, { status = 0, tag = "wininet_connect_fail", body = nil })
    check(d.upload.state == "error" and d.upload.err:find("wininet_connect_fail") ~= nil, "Network error maps cleanly")
end

-- 8. Custom HTTPS URL override normalizes bare origin
do
    created_threads = {}
    local d = make_diag()
    d.upload.custom_target = true
    d.upload.server_addr = "https://custom.example.com"
    local ok = cloud.start(d, nil, d.upload.server_addr, "", "lobby_modal")
    check(ok == true and d.upload.via == "https", "Custom HTTPS URL uses Path B")
    check(created_threads[1].started_args[3] == "https://custom.example.com/report", "Custom HTTPS origin normalized to /report")
end

if fail_cnt > 0 then
    io.stderr:write(string.format("FAILED: %d passed, %d failed\n", pass_cnt, fail_cnt))
    os.exit(1)
end
print(string.format("ALL %d/%d CLOUD UPLOAD TESTS PASSED!", pass_cnt, pass_cnt))
