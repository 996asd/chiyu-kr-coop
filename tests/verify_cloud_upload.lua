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
    check(created_threads[1].started_args[5] == false, "Plain JSON upload sets is_gzip=false when no compress API available")
end

-- 9. Dual-tier native Gzip compression (Tier 1: love.data.compress, Tier 2: love.math.compress -> :getString())
do
    local sample_json = string.rep('{"op":"move","wx":123,"wy":456},', 20)

    -- Tier 1: LÖVE 11+ / Android love.data.compress("string", "gzip", payload)
    _G.love.data = {
        compress = function(out_fmt, alg, data)
            check(out_fmt == "string" and alg == "gzip", "love.data.compress called with ('string', 'gzip', payload)")
            return "\x1f\x8bGZIP_DATA_TINY"
        end,
    }
    _G.love.math = nil
    local out1, gz1, be1 = cloud.try_gzip_compress(sample_json)
    check(gz1 == true and be1 == "love.data" and out1 == "\x1f\x8bGZIP_DATA_TINY",
        "Tier 1 love.data.compress enables gzip when compressed output is smaller")

    -- Verify cloud.start passes compressed bytes + is_gzip=true to background thread
    created_threads = {}
    local d = make_diag()
    local ok = cloud.start(d, nil, nil, "gzip测试", "lobby_modal")
    check(ok == true and #created_threads == 1, "HTTPS upload starts with gzip enabled")
    check(created_threads[1].started_args[4] == "\x1f\x8bGZIP_DATA_TINY", "Thread receives gzipped payload")
    check(created_threads[1].started_args[5] == true, "Thread receives is_gzip=true flag")

    -- Tier 2: PC LÖVE 0.10.2 love.math.compress(payload, "gzip") returning CompressedData with :getString()
    _G.love.data = nil
    _G.love.math = {
        compress = function(data, alg)
            check(alg == "gzip", "love.math.compress called with (payload, 'gzip')")
            return { getString = function() return "\x1f\x8bGZIP_MATH_TINY" end }
        end,
    }
    local out2, gz2, be2 = cloud.try_gzip_compress(sample_json)
    check(gz2 == true and be2 == "love.math" and out2 == "\x1f\x8bGZIP_MATH_TINY",
        "Tier 2 love.math.compress(:getString()) enables gzip on PC LÖVE 0.10.2")

    -- Non-shrinking output MUST fall back to plain JSON
    _G.love.math = {
        compress = function(data, alg)
            return data .. "BIGGER_THAN_INPUT"
        end,
    }
    local out3, gz3 = cloud.try_gzip_compress(sample_json)
    check(gz3 == false and out3 == sample_json, "Non-shrinking gzip falls back to plain JSON")

    _G.love.data = nil
    _G.love.math = nil
end

-- 10. Verify CLOUD_POST_THREAD_SRC strictly obeys Agent A <-> Agent C contract kr_wininet_post(url, body, timeout_ms, extra_headers)
do
    -- Extract thread tail after WININET_THREAD_POST_SRC and run against mock kr_wininet_post
    local tail_start = cloud._CLOUD_POST_THREAD_SRC:find("local chan_name, seq, url", 1, true)
    check(tail_start ~= nil, "CLOUD_POST_THREAD_SRC contains thread entrypoint")
    local thread_tail = cloud._CLOUD_POST_THREAD_SRC:sub(tail_start)
    local captured = {}
    local harness = [[
        local function kr_wininet_post(url, body, timeout_ms, extra_headers)
            _G.__CAPTURED_POST = { url = url, body = body, timeout_ms = timeout_ms, extra_headers = extra_headers }
            return '{"ok":true,"code":"R-GZP1"}', "wininet", 200
        end
    ]] .. "\n" .. thread_tail
    local fn, err = loadstring(harness)
    check(fn ~= nil, "Thread harness compiles cleanly: " .. tostring(err))
    channels["ch_gz_test"] = nil
    fn("ch_gz_test", 7, "https://example.com/report", "\x1f\x8bBIN", true)
    local c = _G.__CAPTURED_POST
    check(c and c.url == "https://example.com/report" and c.body == "\x1f\x8bBIN"
        and c.timeout_ms == 13000 and c.extra_headers == "Content-Encoding: gzip\r\n",
        "kr_wininet_post called with exact A<->C 4-arg contract including Content-Encoding: gzip")

    _G.__CAPTURED_POST = nil
    channels["ch_plain_test"] = nil
    fn("ch_plain_test", 8, "https://example.com/report", '{"a":1}', false)
    local c2 = _G.__CAPTURED_POST
    check(c2 and c2.timeout_ms == 13000 and c2.extra_headers == nil,
        "Plain upload passes extra_headers=nil to kr_wininet_post")
    _G.__CAPTURED_POST = nil
end

-- 11. Prefix-safe blackbox trimming: NEVER chop opening turns!
do
    -- Case A: Massive logs + 300 turns -> trims logs first and keeps ALL 300 turns intact!
    local turns300 = {}
    for i = 0, 299 do
        turns300[#turns300 + 1] = { t = i, p1 = { { op = "build", id = i } } }
    end
    local huge_logs = {}
    for i = 1, 500 do
        huge_logs[i] = string.format("[LOG %03d] %s", i, string.rep("X", 1200))
    end
    local d1 = make_diag()
    d1._resolve_or_build_report = function()
        return {
            format = "kr-mp-report-v1",
            reason = "desync",
            env = { mod_version = proto.MOD_VERSION, os = "Windows" },
            match = { level_idx = 101, level_name = "L1", last_tick = 900, desync = { tick = 900 } },
            breadcrumbs = { { t = 1, cat = "net", msg = "ok" } },
            logs = huge_logs,
            blackbox = { version = 1, cfg = { level_idx = 101, seed = 1 }, target_turn = 299, turn_count = 300, turns = turns300 },
        }, false
    end
    local rep1 = cloud.prepare_upload_report(d1, "desync", "")
    check(#proto.encode(rep1) <= 480 * 1024, "Huge-logs report trimmed under 480 KB")
    check(#rep1.blackbox.turns == 300 and rep1.blackbox.turns[1].t == 0 and rep1.blackbox.turns[300].t == 299,
        "All 300 blackbox turns preserved when trimming logs suffices")
    check(rep1.blackbox.truncated_tail == nil, "truncated_tail not set when turns untouched")

    -- Case B: Extreme 600 KB blackbox.turns alone -> keeps prefix from Turn 0, trims ONLY tail!
    local huge_turns = {}
    for i = 0, 599 do
        huge_turns[#huge_turns + 1] = { t = i, p1 = { { op = "pad", arg = string.rep("M", 1000) } } }
    end
    local d2 = make_diag()
    d2._resolve_or_build_report = function()
        return {
            format = "kr-mp-report-v1",
            reason = "desync",
            env = { mod_version = proto.MOD_VERSION, os = "Windows" },
            match = { level_idx = 101, level_name = "L1", last_tick = 1800, desync = { tick = 1800 } },
            logs = { "[BOOT]" },
            blackbox = { version = 1, cfg = { level_idx = 101, seed = 2 }, target_turn = 599, turn_count = 600, turns = huge_turns },
        }, false
    end
    local rep2 = cloud.prepare_upload_report(d2, "desync", "")
    check(#proto.encode(rep2) <= 480 * 1024, "Extreme huge-turns report fits under 480 KB")
    check(rep2.blackbox.truncated_tail == true, "Extreme huge-turns marks truncated_tail=true")
    check(rep2.blackbox.original_turn_count == 600, "Records original_turn_count=600")
    check(#rep2.blackbox.turns > 100 and #rep2.blackbox.turns < 600, "Keeps substantial prefix of turns")
    check(rep2.blackbox.turns[1].t == 0 and rep2.blackbox.turns[2].t == 1,
        "Opening Turn 0 & Turn 1 are NEVER chopped!")
    check(rep2.blackbox.turns[#rep2.blackbox.turns].t == (#rep2.blackbox.turns - 1),
        "Retained turns form a contiguous prefix starting at Turn 0")
end

-- 12. P0-5 server_host independent server_version check (no false outdated warning on client-only updates)
do
    local server_host = require("kr_mp.server_host")
    local updater = require("kr_mp.updater")
    check(server_host.resolve_remote_server_version({ version = "2.5.15", server_version = "2.5.12" }) == "2.5.12",
        "resolve_remote_server_version prefers server_version over client version")
    check(server_host.resolve_remote_server_version({ version = "2.5.12" }) == "2.5.12",
        "resolve_remote_server_version falls back to version when server_version absent")

    -- Simulate client bump to 2.5.14 with unchanged server binary SHA -> MUST NOT flag local 2.5.13 server outdated
    local old_sha, old_sz, old_rv, old_sv = updater.server_win_sha256, updater.server_win_size, updater.server_remote_ver, updater.server_version
    local base_sv = server_host.BUILTIN_SERVER_VERSION
    updater.server_win_sha256 = server_host.BUILTIN_WIN_SHA256
    updater.server_win_size = server_host.BUILTIN_WIN_SIZE
    updater.server_remote_ver = "2.5.14"
    updater.server_version = base_sv
    server_host.running = true
    server_host.binary_path = nil
    local outdated = server_host:is_binary_outdated({
        server_connected = true,
        server_ver = base_sv,
        server_input = "127.0.0.1:17780",
    })
    check(outdated == false, "Local current server is NOT falsely flagged outdated when client bumps to 2.5.14")

    -- Even if legacy updater didn't populate updater.server_version (only server_remote_ver="2.5.14") with same SHA
    updater.server_version = nil
    local outdated2 = server_host:is_binary_outdated({
        server_connected = true,
        server_ver = base_sv,
        server_input = "127.0.0.1:17780",
    })
    check(outdated2 == false, "Unchanged server SHA does not falsely trigger outdated warning")

    -- Genuine old server v2.5.7 IS flagged outdated
    local outdated3 = server_host:is_binary_outdated({
        server_connected = true,
        server_ver = "2.5.7",
        server_input = "127.0.0.1:17780",
    })
    check(outdated3 == true, "Old v2.5.7 server IS flagged outdated against current server")

    -- Verify updater:update() populates updater.server_version from version.json
    local mock_body = proto.encode({
        version = "2.5.15",
        server_version = "2.5.13",
        protocol = proto.PROTOCOL_VER,
        server_win_sha256 = string.rep("A", 64),
        server_win_size = 7100000,
    })
    local popped = false
    updater.checking = true
    updater._channel = {
        pop = function()
            if popped then return nil end
            popped = true
            return { ok = true, body = mock_body, url = "mock://version.json" }
        end,
    }
    updater:update()
    check(updater.server_version == "2.5.13" and updater.server_remote_ver == "2.5.15",
        "updater:update() parses version.json.server_version into updater.server_version")

    updater.server_win_sha256, updater.server_win_size, updater.server_remote_ver, updater.server_version = old_sha, old_sz, old_rv, old_sv
    updater.checking = false
    updater._channel = nil
    server_host.running = false
end

if fail_cnt > 0 then
    io.stderr:write(string.format("FAILED: %d passed, %d failed\n", pass_cnt, fail_cnt))
    os.exit(1)
end
print(string.format("ALL %d/%d CLOUD UPLOAD TESTS PASSED!", pass_cnt, pass_cnt))
