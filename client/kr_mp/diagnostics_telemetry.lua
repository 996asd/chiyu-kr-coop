-- KR-MP Diagnostics 2.0 Telemetry, Structured Breadcrumbs, Runtime Snapshot & Auto-Triage
-- Flat client module (zero hot-path allocations, zero sim/PRNG mutation, 100% kr-mp-report-v1 compatible).
local bit = require("bit")
local proto = require("kr_mp.proto")

local M = {}

-- 7-bucket logarithmic RTT histogram bounds (ms): <30, 30-60, 60-100, 100-180, 180-300, 300-600, >600
local RTT_BOUNDS = { 30, 60, 100, 180, 300, 600 }
M.RTT_LABELS = { "<30", "30-60", "60-100", "100-180", "180-300", "300-600", ">600" }
local MAX_BREADCRUMBS = 100
local MAX_DISCONNECTS = 10
local MAX_SUB_HISTORY = 5
local MAX_CRUMB_BYTES = 160
local LOCAL_STALL_THRESHOLD_SEC = 0.08 -- 80ms (> 4.8 frames @ 60Hz)

-- === Small O(1) Ring Helpers ===

local function ring_new(cap)
    return { items = {}, head = 0, count = 0, cap = cap }
end

local function ring_push(r, val)
    r.head = (r.head % r.cap) + 1
    r.items[r.head] = val
    if r.count < r.cap then r.count = r.count + 1 end
end

local function ring_to_list(r, max_tail)
    if not r or r.count == 0 then return {} end
    local n = r.count
    local want = (max_tail and max_tail < n) and max_tail or n
    local out = {}
    local start_idx = ((r.head - want) % r.cap) + 1
    for i = 0, want - 1 do
        local pos = ((start_idx - 1 + i) % r.cap) + 1
        out[#out + 1] = r.items[pos]
    end
    return out
end

local function utf8_trunc(str, max_bytes)
    if type(str) ~= "string" then return "" end
    local s = str:gsub("[\r\n\t]+", " ")
    if #s <= max_bytes then return s end
    local cut = max_bytes
    while cut > 0 do
        local b = s:byte(cut)
        if b < 0x80 or b >= 0xC0 then break end
        cut = cut - 1
    end
    if cut > 0 then
        local b = s:byte(cut)
        local need = (b < 0x80 and 1) or (b < 0xE0 and 2) or (b < 0xF0 and 3) or 4
        if (cut + need - 1) > max_bytes then
            cut = cut - 1
        else
            cut = cut + need - 1
        end
    end
    return s:sub(1, math.max(0, cut))
end

local function fnv1a_hex(str)
    local h = bit.tobit(0x811c9dc5)
    local bxor, lshift, tobit = bit.bxor, bit.lshift, bit.tobit
    for i = 1, #str do
        local x = bxor(h, str:byte(i))
        h = tobit(lshift(x, 24) + lshift(x, 8) + x * 147)
    end
    if h < 0 then h = h + 4294967296 end
    return string.format("%08X", h)
end

-- === Telemetry State Lifecycle ===

local function new_rtt_state()
    return {
        buckets = { 0, 0, 0, 0, 0, 0, 0 },
        samples = 0,
        sum = 0,
        min = nil,
        max = 0,
        last = nil,
        jitter_ema = 0,
    }
end

local function new_net_stalls()
    return {
        count = 0,
        total_ms = 0,
        max_ms = 0,
        over_500ms = 0,
        over_2000ms = 0,
        last_tick = 0,
        _active = false,
        _start_ts = 0,
        _start_tick = 0,
    }
end

local function new_local_stalls()
    return {
        count = 0,
        total_ms = 0,
        max_ms = 0,
        over_250ms = 0,
        last_tick = 0,
    }
end

function M.new_state()
    return {
        rtt = new_rtt_state(),
        net_stalls = new_net_stalls(),
        local_stalls = new_local_stalls(),
        disconnects = ring_new(MAX_DISCONNECTS),
        breadcrumbs = ring_new(MAX_BREADCRUMBS),
        sub_history = ring_new(MAX_SUB_HISTORY),
    }
end

function M.reset_match_metrics(st)
    if not st then return end
    st.rtt = new_rtt_state()
    st.net_stalls = new_net_stalls()
    st.local_stalls = new_local_stalls()
    st.sub_history = ring_new(MAX_SUB_HISTORY)
    -- Keep breadcrumbs & disconnects rolling across lobby -> match so pre-match/reconnect context survives
end

-- === Zero-Allocation Metric Recorders ===

function M.record_rtt(st, rtt_ms)
    if not st or type(rtt_ms) ~= "number" or rtt_ms ~= rtt_ms then return end
    local v = math.floor(rtt_ms + 0.5)
    if v < 0 then v = 0 end
    if v > 60000 then v = 60000 end
    local r = st.rtt
    r.samples = r.samples + 1
    r.sum = r.sum + v
    if r.min == nil or v < r.min then r.min = v end
    if v > r.max then r.max = v end
    if r.last ~= nil then
        local diff = math.abs(v - r.last)
        r.jitter_ema = r.jitter_ema + (diff - r.jitter_ema) * 0.0625
    end
    r.last = v
    local bidx = 7
    for i = 1, 6 do
        if v < RTT_BOUNDS[i] then bidx = i; break end
    end
    r.buckets[bidx] = r.buckets[bidx] + 1
end

local function estimate_percentile(r, frac)
    if not r or r.samples == 0 then return 0 end
    local target = r.samples * frac
    local acc = 0
    for i = 1, 7 do
        local cnt = r.buckets[i] or 0
        if cnt > 0 and (acc + cnt) >= target then
            local lo = (i == 1) and (r.min or 0) or RTT_BOUNDS[i - 1]
            local hi = (i <= 6) and math.min(RTT_BOUNDS[i], r.max) or r.max
            if hi < lo then hi = lo end
            local ratio = (target - acc) / cnt
            return math.floor(lo + (hi - lo) * ratio + 0.5)
        end
        acc = acc + cnt
    end
    return r.max or 0
end

function M.export_rtt_stats(st)
    if not st or not st.rtt then return nil end
    local r = st.rtt
    if r.samples == 0 then
        return { samples = 0, avg = 0, p50 = 0, p95 = 0, min = 0, max = 0, jitter_ms = 0, buckets = { 0, 0, 0, 0, 0, 0, 0 } }
    end
    return {
        samples = r.samples,
        avg = math.floor((r.sum / r.samples) + 0.5),
        p50 = estimate_percentile(r, 0.50),
        p95 = estimate_percentile(r, 0.95),
        min = r.min or 0,
        max = r.max or 0,
        jitter_ms = math.floor(r.jitter_ema + 0.5),
        buckets = { r.buckets[1], r.buckets[2], r.buckets[3], r.buckets[4], r.buckets[5], r.buckets[6], r.buckets[7] },
    }
end

function M.begin_net_stall(st, now_ts, tick)
    if not st or not st.net_stalls then return end
    local ns = st.net_stalls
    if ns._active then return end
    ns._active = true
    ns._start_ts = tonumber(now_ts) or 0
    ns._start_tick = tonumber(tick) or 0
end

function M.end_net_stall(st, now_ts, tick)
    if not st or not st.net_stalls then return 0 end
    local ns = st.net_stalls
    if not ns._active then return 0 end
    ns._active = false
    local dur_sec = math.max(0, (tonumber(now_ts) or 0) - (ns._start_ts or 0))
    local dur_ms = math.floor(math.min(dur_sec, 60.0) * 1000 + 0.5)
    if dur_ms < 25 then return 0 end -- ignore sub-25ms single-frame jitter
    ns.count = ns.count + 1
    ns.total_ms = ns.total_ms + dur_ms
    if dur_ms > ns.max_ms then ns.max_ms = dur_ms end
    if dur_ms >= 500 then ns.over_500ms = ns.over_500ms + 1 end
    if dur_ms >= 2000 then ns.over_2000ms = ns.over_2000ms + 1 end
    ns.last_tick = tonumber(tick) or ns._start_tick or ns.last_tick
    return dur_ms
end

function M.record_local_stall(st, dt_sec, tick)
    if not st or not st.local_stalls or type(dt_sec) ~= "number" then return end
    if dt_sec <= LOCAL_STALL_THRESHOLD_SEC then return end
    local dur_ms = math.floor(math.min(dt_sec, 10.0) * 1000 + 0.5)
    local ls = st.local_stalls
    ls.count = ls.count + 1
    ls.total_ms = ls.total_ms + dur_ms
    if dur_ms > ls.max_ms then ls.max_ms = dur_ms end
    if dur_ms >= 250 then ls.over_250ms = ls.over_250ms + 1 end
    ls.last_tick = tonumber(tick) or ls.last_tick
end

function M.export_stalls(st, now_ts)
    local ns = (st and st.net_stalls) or new_net_stalls()
    local ls = (st and st.local_stalls) or new_local_stalls()
    local inflight_ms = 0
    if ns._active and now_ts and now_ts > (ns._start_ts or 0) then
        inflight_ms = math.floor(math.min(now_ts - ns._start_ts, 60.0) * 1000 + 0.5)
    end
    return {
        net = {
            count = ns.count + (inflight_ms >= 25 and 1 or 0),
            total_ms = ns.total_ms + inflight_ms,
            max_ms = math.max(ns.max_ms, inflight_ms),
            over_500ms = ns.over_500ms + (inflight_ms >= 500 and 1 or 0),
            over_2000ms = ns.over_2000ms + (inflight_ms >= 2000 and 1 or 0),
            last_tick = ns.last_tick,
        },
        loc = {
            count = ls.count,
            total_ms = ls.total_ms,
            max_ms = ls.max_ms,
            over_250ms = ls.over_250ms,
            last_tick = ls.last_tick,
        },
    }
end

-- === Disconnect Taxonomy & Structured Breadcrumbs ===

function M.classify_disconnect_code(raw_reason)
    local s = tostring(raw_reason or ""):lower()
    if s == "" then return "DISC_UNKNOWN" end
    if s:find("watchdog", 1, true) then return "DISC_WATCHDOG_TIMEOUT" end
    if s:find("early_eof", 1, true) then return "DISC_EARLY_EOF_HOST_NOT_READY" end
    if s:find("peer_dropped", 1, true) then return "DISC_PEER_DROPPED" end
    if s:find("probe", 1, true) or s:find("recv_buf_overflow", 1, true) then return "DISC_PROTOCOL_PROBE" end
    if s:find("refused", 1, true) then return "DISC_CONN_REFUSED" end
    if s:find("dns", 1, true) or s:find("timeout", 1, true) then return "DISC_CONNECT_TIMEOUT" end
    if s:find("reset", 1, true) or s:find("broken", 1, true) or s:find("abort", 1, true) then return "DISC_SOCKET_RESET" end
    if s:find("server", 1, true) or s:find("公网", 1, true) then return "DISC_SERVER_LINK_LOST" end
    if s:find("closed", 1, true) or s:find("eof", 1, true) then return "DISC_TCP_EOF" end
    if s:find("leave", 1, true) or s:find("exit", 1, true) then return "DISC_USER_EXIT" end
    return "DISC_OTHER"
end

function M.record_disconnect(st, raw_reason, opts)
    if not st or not st.disconnects then return nil end
    opts = opts or {}
    local code = opts.code or M.classify_disconnect_code(raw_reason)
    local rec = {
        t = tonumber(opts.tick) or 0,
        ts = os.date("%H:%M:%S"),
        code = code,
        raw = utf8_trunc(tostring(raw_reason or ""), 80),
        mode = tostring(opts.mode or "unknown"),
        phase = tostring(opts.phase or "IDLE"),
    }
    ring_push(st.disconnects, rec)
    M.add_breadcrumb(st, "net", string.format("disconnect %s (%s) mode=%s phase=%s",
        code, rec.raw, rec.mode, rec.phase), rec.t)
    return rec
end

function M.add_breadcrumb(st, cat, msg, tick)
    if not st or not st.breadcrumbs then return end
    ring_push(st.breadcrumbs, {
        t = tonumber(tick) or 0,
        ts = os.date("%H:%M:%S"),
        cat = tostring(cat or "flow"),
        msg = utf8_trunc(tostring(msg or ""), MAX_CRUMB_BYTES),
    })
end

function M.record_sub_hash(st, tick, hash_hex, sub)
    if not st or not st.sub_history or type(sub) ~= "table" then return end
    ring_push(st.sub_history, {
        t = tonumber(tick) or 0,
        h = tostring(hash_hex or ""),
        sub = proto.deep_copy(sub),
    })
end

function M.export_disconnects(st, sanitize_fn, secrets)
    local list = ring_to_list(st and st.disconnects, MAX_DISCONNECTS)
    if sanitize_fn then
        for i = 1, #list do
            list[i] = {
                t = list[i].t,
                ts = list[i].ts,
                code = list[i].code,
                raw = sanitize_fn(list[i].raw or "", secrets),
                mode = list[i].mode,
                phase = list[i].phase,
            }
        end
    end
    return list
end

function M.export_breadcrumbs(st, sanitize_fn, secrets)
    local list = ring_to_list(st and st.breadcrumbs, MAX_BREADCRUMBS)
    if sanitize_fn then
        for i = 1, #list do
            list[i] = {
                t = list[i].t,
                ts = list[i].ts,
                cat = list[i].cat,
                msg = sanitize_fn(list[i].msg or "", secrets),
            }
        end
    end
    return list
end

function M.export_sub_history(st)
    return ring_to_list(st and st.sub_history, MAX_SUB_HISTORY)
end

-- === Postmortem Runtime State Snapshot (Strictly Read-Only!) ===

local function snapshot_hero_entity(he, pid)
    if type(he) ~= "table" or type(he.hero) ~= "table" then return nil end
    local skills_out = {}
    if type(he.hero.skills) == "table" then
        for sk, s in pairs(he.hero.skills) do
            if type(sk) == "string" and type(s) == "table" then
                local item = { lv = tonumber(s.level) or 0 }
                if s.disabled then item.dis = true end
                skills_out[sk] = item
            end
        end
    end
    local ov_out = nil
    if type(he._mp_skill_overrides) == "table" then
        ov_out = {}
        for k, v in pairs(he._mp_skill_overrides) do
            if type(k) == "string" and (type(v) == "number" or type(v) == "boolean") then
                ov_out[k] = v
            end
        end
    end
    local rec = {
        pid = pid,
        id = tonumber(he.id) or 0,
        tpl = tostring(he.template_name or "?"),
        level = tonumber(he.hero.level) or 0,
        hp = he.health and math.floor((tonumber(he.health.hp) or 0) + 0.5) or nil,
        dead = (he.health and he.health.dead == true) or false,
        skills_applied = (he._mp_skills_applied == true),
        skills = skills_out,
    }
    if ov_out and next(ov_out) ~= nil then rec.overrides = ov_out end
    return rec
end

function M.capture_runtime_snapshot(boot)
    local ok, snap = pcall(function()
        local ls = boot and boot.lockstep
        local coop = boot and boot.coop
        local tr = boot and boot.transport
        local st = _G.game and _G.game.store
        local turn_ticks = (ls and tonumber(ls.turn_ticks)) or proto.TURN_TICKS
        local delay_turns = (ls and tonumber(ls.input_delay_turns)) or proto.INPUT_DELAY_TURNS
        local voice_dropped = 0
        if tr then
            if tr.online_backend and tonumber(tr.online_backend.voice_dropped) then
                voice_dropped = voice_dropped + tr.online_backend.voice_dropped
            end
            if tr.lan_backend and tonumber(tr.lan_backend.voice_dropped) then
                voice_dropped = voice_dropped + tr.lan_backend.voice_dropped
            end
        end
        local out = {
            lua_mem_mb = math.floor((collectgarbage("count") / 1024) * 10 + 0.5) / 10,
            phase = (ls and ls.phase) or "IDLE",
            tick = (st and tonumber(st.tick)) or 0,
            turn_ticks = turn_ticks,
            delay_turns = delay_turns,
            delay_ms = math.floor(delay_turns * turn_ticks * (1000 / 60) + 0.5),
            weak_net = (ls and ls.is_weak_net and ls:is_weak_net()) or false,
            game_speed = (ls and tonumber(ls.game_speed)) or 1,
            waiting_for_peer = (ls and ls.waiting_for_peer == true) or false,
            voice_mode = (boot and boot.voice and boot.voice.mode) or "off",
            voice_dropped = voice_dropped,
            chat_enabled = (not (boot and boot.chat) or boot.chat:is_enabled()) and true or false,
        }
        local has_coop_heroes = coop and (coop:is_active()
            or (type(coop.hero_ids) == "table" and next(coop.hero_ids) ~= nil))
        if has_coop_heroes and st and type(st.entities) == "table" then
            local heroes = {}
            for pid = 1, 2 do
                local hid = coop.hero_ids and coop.hero_ids[pid]
                local he = hid and st.entities[hid]
                local hsnap = snapshot_hero_entity(he, pid)
                if hsnap then heroes[#heroes + 1] = hsnap end
            end
            if #heroes > 0 then out.heroes = heroes end
        end
        return out
    end)
    return ok and snap or nil
end

-- === Auto-Triage, Fingerprinting & Executive _summary Builder ===

local WRAPPER_LUA_FILES = {
    ["boot.lua"] = true,
    ["hooks.lua"] = true,
}

local WRAPPER_FUNC_NAMES = {
    xpcall = true,
    pcall = true,
    error = true,
    assert = true,
}

local function normalize_arch(raw)
    if type(raw) ~= "string" then return nil end
    local low = raw:lower():gsub("^%s+", ""):gsub("%s+$", "")
    if low == "" or low == "unknown" or low == "?" then return nil end
    if low == "x86_64" or low == "x64" or low == "amd64" or low == "win64" then return "x86_64" end
    if low == "arm64" or low == "aarch64" or low == "arm64-v8a" then return "arm64" end
    if low == "x86" or low == "i386" or low == "i686" or low == "win32" then return "x86" end
    if low == "arm" or low == "armeabi-v7a" or low == "armv7" then return "arm" end
    return low
end

local function infer_arch(explicit_arch, os_name, is_android)
    local norm = normalize_arch(explicit_arch)
    if norm then return norm end
    if is_android == true then return "arm64" end
    if type(os_name) == "string" then
        local low = os_name:lower():gsub("^%s+", ""):gsub("%s+$", "")
        if low == "android" or low == "ios" then return "arm64" end
        if low == "windows" then return "x86_64" end
    end
    return nil
end

local function has_non_uh_modification(integ)
    if type(integ) ~= "table" or integ.status ~= "modified" then return false end
    local mods = (type(integ.modified) == "table") and integ.modified or {}
    local miss = (type(integ.missing) == "table") and integ.missing or {}
    if #miss > 0 then return true end
    if #mods == 0 then return true end
    for i = 1, #mods do
        local rel = tostring(mods[i] or ""):gsub("%b()$", ""):gsub("\\", "/"):gsub("^%s+", ""):gsub("%s+$", ""):lower()
        if rel ~= "" and rel ~= "uh.lua" and not rel:match("/uh%.lua$") then
            return true
        end
    end
    return false
end
M.has_non_uh_modification = has_non_uh_modification

local function detect_hero_skill_mismatch(report)
    local cfg = report.blackbox and report.blackbox.cfg
    local rs = report.runtime_snapshot
    if type(cfg) ~= "table" or type(cfg.hero_skills) ~= "table" or type(rs) ~= "table" or type(rs.heroes) ~= "table" then
        return nil, nil
    end
    for i = 1, #rs.heroes do
        local hs = rs.heroes[i]
        local skey = (hs.pid == 2) and "p2" or "p1"
        local sc = cfg.hero_skills[skey]
        if type(sc) == "table" and sc.mode == "custom" and type(sc.levels) == "table" and type(hs.skills) == "table" then
            for sk, want_lv in pairs(sc.levels) do
                local live = hs.skills[sk]
                if type(live) == "table" and tonumber(want_lv) then
                    local live_lv = tonumber(live.lv) or 0
                    local tpl = tostring(hs.tpl or "unknown")
                    local norm_fp = tpl:gsub("%s+", "_") .. "." .. tostring(sk):gsub("%b()", ""):gsub("%s+", "_")
                    if want_lv == 0 and live_lv > 0 then
                        return string.format("P%d:%s.%s(want=0,live=%d)", hs.pid, tpl, sk, live_lv), norm_fp
                    elseif want_lv > 0 and live_lv ~= want_lv then
                        return string.format("P%d:%s.%s(want=%d,live=%d)", hs.pid, tpl, sk, want_lv, live_lv), norm_fp
                    end
                end
            end
        end
    end
    return nil, nil
end

local function normalize_err_kind(first_line)
    if type(first_line) ~= "string" then return nil end
    local msg = first_line:gsub("^%s*[Ee]rror:%s*", "")
    msg = msg:gsub("^%[string \"[^\"]*\"%]:%d+:%s*", "")
    msg = msg:gsub("^.-%.lua:%d+:%s*", "")
    msg = msg:gsub("^%s+", ""):gsub("%s+$", "")
    if #msg == 0 then return nil end

    local idx_name = msg:match("attempt to index %w+ '([%w_]+)' %(a nil value%)")
    if idx_name then return "nil_index:" .. idx_name end
    if msg:find("attempt to index", 1, true) and msg:find("nil", 1, true) then
        return "nil_index"
    end
    local call_name = msg:match("attempt to call %w+ '([%w_]+)' %(a nil value%)")
    if call_name then return "nil_call:" .. call_name end
    if msg:find("attempt to call", 1, true) and msg:find("nil", 1, true) then
        return "nil_call"
    end
    if msg:find("attempt to perform arithmetic", 1, true) then return "arith_err" end
    if msg:find("attempt to compare", 1, true) then return "compare_err" end
    if msg:find("attempt to concatenate", 1, true) then return "concat_err" end
    local bad_fn = msg:match("bad argument #%d+ to '([%w_%.]+)'")
    if bad_fn then return "bad_arg:" .. bad_fn end
    if msg:find("stack overflow", 1, true) then return "stack_overflow" end

    local norm = msg:lower()
    norm = norm:gsub("0x%x+", "0x")
    norm = norm:gsub("#%d+", "#n")
    norm = norm:gsub(":%d+", "")
    norm = norm:gsub("%d+", "n")
    norm = norm:gsub("[^%w_]+", "_"):gsub("^_+", ""):gsub("_+$", "")
    if #norm > 28 then norm = norm:sub(1, 28):gsub("_+$", "") end
    return (#norm > 0) and norm or nil
end

local function extract_crash_info(tb)
    if type(tb) ~= "string" or #tb == 0 then return "unknown", nil end
    local first_line = tb:match("^([^\r\n]+)") or tb
    local err_kind = normalize_err_kind(first_line)
    local head_file, head_line = first_line:match("([%w_%-%.]+%.lua):(%d+)")

    local first_app = nil
    local first_any = nil
    local head_match = nil
    local line_no = 0
    for ln in tb:gmatch("[^\r\n]+") do
        line_no = line_no + 1
        if line_no > 1 then
            local is_c = ln:match("^%s*%[C%]:") ~= nil
            local raw_fn = ln:match("in function '([%w_%.:%-]+)'")
            local is_wrap_fn = raw_fn ~= nil and WRAPPER_FUNC_NAMES[raw_fn:lower()] == true
            if not is_c and not is_wrap_fn then
                local f, l = ln:match("([%w_%-%.]+%.lua):(%d+)")
                if f and l then
                    local fn = (raw_fn and not WRAPPER_FUNC_NAMES[raw_fn:lower()]) and raw_fn or nil
                    local frame = { file = f, line = l, fn = fn, is_wrap = (WRAPPER_LUA_FILES[f:lower()] == true) }
                    if not first_any then first_any = frame end
                    if not frame.is_wrap then
                        if not first_app then first_app = frame end
                        if head_file and head_line and f == head_file and l == head_line and not head_match then
                            head_match = frame
                        end
                    end
                end
            end
        end
    end

    local chosen = nil
    if head_file and head_line and not WRAPPER_LUA_FILES[head_file:lower()] then
        chosen = head_match or { file = head_file, line = head_line, fn = nil }
    elseif first_app then
        chosen = first_app
    elseif first_any then
        chosen = first_any
    elseif head_file and head_line then
        chosen = { file = head_file, line = head_line, fn = nil }
    end

    local crash_loc = chosen and (chosen.file .. ":" .. chosen.line) or nil
    local parts = {}
    if chosen then
        parts[#parts + 1] = chosen.file
        if chosen.fn then parts[#parts + 1] = chosen.fn end
    else
        parts[#parts + 1] = "lua_error"
    end
    if err_kind then
        parts[#parts + 1] = err_kind
    end
    return table.concat(parts, ":"), crash_loc
end

local function find_first_desync_sub(d)
    if type(d) ~= "table" or type(d.local_sub) ~= "table" or type(d.remote_sub) ~= "table" then
        return nil, {}
    end
    local order = { "econ", "hero", "tower", "ally", "enemy", "proj" }
    local diffs = {}
    for i = 1, #order do
        local k = order[i]
        local lv, rv = d.local_sub[k], d.remote_sub[k]
        if lv and rv and lv ~= rv then
            diffs[#diffs + 1] = k
        end
    end
    return diffs[1], diffs
end

local SNAP_GOLD_ONLY_EQ = { "lives", "wave", "ents", "tracked", "E", "T", "H", "hp", "rng" }
local SNAP_ENTS_FIELDS = { "ents", "tracked", "E", "S", "T", "B", "H", "hp" }
local SNAP_ECON_FIELDS = { "gold", "g1", "g2", "lives", "wave" }
local GOLD_ONLY_TAMPER_HINT = "检测到仅金币数值不同步（其余实体/血量/随机数完全一致），通常由某一方使用了外部内存修改器或修改了本地金币导致；请双方关闭修改器后重新开局。"

local function parse_snap_kv(line)
    if type(line) ~= "string" or #line == 0 then return nil end
    local out = {}
    for k, v in line:gmatch("([%w_]+)=([^%s]+)") do out[k] = v end
    return next(out) and out or nil
end

local function snap_field_cmp(ls, rs, k, is_hex)
    local lv, rv = ls[k], rs[k]
    if lv == nil or rv == nil then return nil end
    if is_hex then return lv:upper() == rv:upper() end
    local ln, rn = tonumber(lv), tonumber(rv)
    if ln and rn then return ln == rn end
    return lv == rv
end

local function any_snap_diff(ls, rs, keys)
    for i = 1, #keys do
        if snap_field_cmp(ls, rs, keys[i]) == false then return true end
    end
    return false
end

local function analyze_desync_snaps(d)
    if type(d) ~= "table" then return nil, {}, false end
    local ls, rs = parse_snap_kv(d.local_snap), parse_snap_kv(d.remote_snap)
    if not ls or not rs then return nil, {}, false end
    local rng_diff = (snap_field_cmp(ls, rs, "rng") == false) or (snap_field_cmp(ls, rs, "rng_s", true) == false)
    local ents_diff = any_snap_diff(ls, rs, SNAP_ENTS_FIELDS)
    local econ_diff = any_snap_diff(ls, rs, SNAP_ECON_FIELDS)
    local inferred = {}
    if rng_diff then inferred[#inferred + 1] = "rng" end
    if ents_diff then inferred[#inferred + 1] = "ents" end
    if econ_diff then inferred[#inferred + 1] = "econ" end

    local gold_diff = (snap_field_cmp(ls, rs, "gold") == false)
        or (snap_field_cmp(ls, rs, "g1") == false)
        or (snap_field_cmp(ls, rs, "g2") == false)
    local gold_only = false
    if gold_diff and not rng_diff and not ents_diff
        and snap_field_cmp(ls, rs, "tick") ~= false
        and snap_field_cmp(ls, rs, "rng_s", true) == true then
        gold_only = true
        for i = 1, #SNAP_GOLD_ONLY_EQ do
            if snap_field_cmp(ls, rs, SNAP_GOLD_ONLY_EQ[i]) ~= true then gold_only = false; break end
        end
    end
    return inferred[1], inferred, gold_only
end

local function has_non_econ_diff(diffs)
    for i = 1, #(diffs or {}) do if diffs[i] ~= "econ" then return true end end
    return false
end

local MAX_BUFFER_MS = 600

local function diagnose_net_jitter(rtt, nst, delay_ms)
    rtt = rtt or {}
    nst = nst or {}
    local samples = tonumber(rtt.samples) or 0
    local p95 = tonumber(rtt.p95) or 0
    local max_rtt = tonumber(rtt.max) or 0
    local over_500ms = tonumber(nst.over_500ms) or 0
    local stall_max_ms = tonumber(nst.max_ms) or 0
    local buf_ms = math.floor((tonumber(delay_ms) or 100) + 0.5)
    local is_max_buf = (buf_ms >= MAX_BUFFER_MS)

    local p95_exceeds = (samples >= 5 and p95 > delay_ms * 1.1)
    local max_spike = (samples >= 5 and max_rtt > delay_ms * 1.8)
    local heavy_stall = (over_500ms >= 2)
    if not p95_exceeds and not max_spike and not heavy_stall then
        return nil, nil
    end

    if p95_exceeds then
        if is_max_buf then
            return "NET_JITTER_EXCEEDS_BUFFER", string.format(
                "网络延迟持续超过当前缓冲（P95 延迟 %dms / 当前缓冲 %dms），当前已处极限 %dms 缓冲档，建议切换更稳定节点、改用有线/手机热点或排查网关/代理拥堵！",
                p95, buf_ms, buf_ms)
        end
        return "NET_JITTER_EXCEEDS_BUFFER", string.format(
            "网络延迟持续超过当前缓冲（P95 延迟 %dms / 当前缓冲 %dms），建议调高输入缓冲档位！",
            p95, buf_ms)
    end

    local detail
    if max_spike and heavy_stall then
        local stall_part = (stall_max_ms > 0)
            and string.format("长等待卡顿 %d 次（最长 %dms）", over_500ms, stall_max_ms)
            or string.format("长等待卡顿 %d 次", over_500ms)
        detail = string.format("峰值延迟 %dms、%s；常规 P95 仅 %dms / 当前缓冲 %dms",
            max_rtt, stall_part, p95, buf_ms)
    elseif max_spike then
        detail = string.format("峰值延迟飙升至 %dms；常规 P95 仅 %dms / 当前缓冲 %dms",
            max_rtt, p95, buf_ms)
    else
        local p95_part = (samples > 0)
            and string.format("；常规 P95 仅 %dms / 当前缓冲 %dms", p95, buf_ms)
            or string.format("；当前缓冲 %dms", buf_ms)
        if stall_max_ms > 0 then
            detail = string.format("%d 次 >=500ms 卡顿（最长 %dms）%s", over_500ms, stall_max_ms, p95_part)
        else
            detail = string.format("%d 次 >=500ms 卡顿%s", over_500ms, p95_part)
        end
    end

    local prefix = (max_spike and heavy_stall) and "检测到偶发延迟尖峰与网络等待卡顿"
        or (max_spike and "检测到偶发网络延迟尖峰" or "检测到多次长时间网络等待卡顿")
    local advice = is_max_buf
        and string.format("，当前已处极限 %dms 缓冲档，建议切换更稳定节点、改用有线/手机热点或排查网关/代理断流！", buf_ms)
        or "，建议切换更稳定节点或适当调高输入缓冲档位。"
    return "NET_SPIKE_OR_STALL", string.format("%s（%s）%s", prefix, detail, advice)
end

function M.build_summary(report)
    local env = report.env or {}
    local integ = report.integrity or {}
    local net = report.network or {}
    local m = report.match
    local rs = report.runtime_snapshot or {}
    local tags = {}
    local hints = {}
    local noise_reasons = {}
    local severity = "info"

    local function add_tag(t)
        for i = 1, #tags do if tags[i] == t then return end end
        tags[#tags + 1] = t
    end

    local my_arch = infer_arch(env.arch, env.os, env.is_android)
    local peer_arch = infer_arch(net.peer_arch, net.peer_os, false)
    local is_cross_arch = (my_arch ~= nil and peer_arch ~= nil and my_arch ~= peer_arch)

    local has_ver_mismatch = (
        type(net.peer_mod_ver) == "string" and #net.peer_mod_ver > 0
        and type(env.mod_version) == "string" and #env.mod_version > 0
        and net.peer_mod_ver ~= env.mod_version
    )
    if has_ver_mismatch then
        add_tag("PEER_VERSION_MISMATCH")
        noise_reasons[#noise_reasons + 1] = "peer_version_mismatch"
        severity = "warn"
        hints[#hints + 1] = string.format("双方补丁版本不一致（本机 v%s vs 队友 v%s），请统一更新到最新版！",
            tostring(env.mod_version), tostring(net.peer_mod_ver))
    end
    if has_non_uh_modification(integ) then
        add_tag("MODIFIED_CLIENT_FILES")
        noise_reasons[#noise_reasons + 1] = "modified_client_files"
        severity = "warn"
        hints[#hints + 1] = "检测到本地补丁文件被改动或缺失，建议重新覆盖安装官方补丁。"
    end
    if is_cross_arch then
        add_tag("CROSS_ARCH")
    end

    local has_crash = (report.crash and type(report.crash.traceback) == "string" and #report.crash.traceback > 0)
    local crash_fp, crash_loc = nil, nil
    if has_crash then
        add_tag("LUA_CRASH")
        severity = "critical"
        crash_fp, crash_loc = extract_crash_info(report.crash.traceback)
    end

    local desync_first_sub, desync_diffs = nil, {}
    if m and m.desync then
        add_tag("DESYNC_DETECTED")
        severity = "critical"
        desync_first_sub, desync_diffs = find_first_desync_sub(m.desync)
        local snap_first, snap_diffs, gold_only = analyze_desync_snaps(m.desync)
        if not desync_first_sub and snap_first then
            desync_first_sub, desync_diffs = snap_first, snap_diffs
        end
        if desync_first_sub then
            add_tag("DESYNC_SUB_" .. desync_first_sub:upper())
        end
        if gold_only and not has_non_econ_diff(desync_diffs) then
            add_tag("DESYNC_GOLD_ONLY_SUSPECT_MEM_EDIT")
            hints[#hints + 1] = GOLD_ONLY_TAMPER_HINT
        end
    end

    local skill_mm, skill_fp = detect_hero_skill_mismatch(report)
    if skill_mm then
        add_tag("HERO_SKILL_MISMATCH")
        if severity == "info" then severity = "warn" end
    end

    local rtt = net.rtt_stats or {}
    local stalls = net.stalls or {}
    local nst = stalls.net or {}
    local lst = stalls.loc or {}
    local delay_ms = tonumber(rs.delay_ms) or ((tonumber(net.delay_turns) or 2) * (tonumber(rs.turn_ticks) or proto.TURN_TICKS) * (1000 / 60))
    if delay_ms <= 0 then delay_ms = 100 end
    local buf_ms = math.floor(delay_ms + 0.5)
    local is_max_buf = (buf_ms >= MAX_BUFFER_MS)
    local net_tag, net_hint = diagnose_net_jitter(rtt, nst, delay_ms)
    if net_tag then
        add_tag(net_tag)
        if severity == "info" then severity = "warn" end
        if net_hint then hints[#hints + 1] = net_hint end
    end

    local discs = net.disconnects or {}
    local drop_cnt, last_disc_code = 0, nil
    for i = 1, #discs do
        local c = discs[i].code
        if c and c ~= "DISC_USER_EXIT" and c ~= "DISC_PROTOCOL_PROBE" then
            drop_cnt = drop_cnt + 1
            last_disc_code = c
        end
    end
    if drop_cnt >= 2 then
        add_tag("NET_GATEWAY_RESET_LOOP")
        if severity == "info" then severity = "warn" end
        if is_max_buf then
            hints[#hints + 1] = string.format(
                "检测到多次网络断线/超时（常见于校园网晚高峰或节点波动），当前已处极限 %dms 缓冲档，建议切换更稳定节点、改用有线/手机热点或排查网关/代理断流。",
                buf_ms)
        else
            hints[#hints + 1] = "检测到多次网络断线/超时（常见于校园网晚高峰或节点波动），建议调高缓冲或更换节点/热点。"
        end
    elseif drop_cnt == 1 and last_disc_code == "DISC_WATCHDOG_TIMEOUT" then
        add_tag("NET_WATCHDOG_TIMEOUT")
        if severity == "info" then severity = "warn" end
    end

    if (tonumber(lst.count) or 0) >= 3 or (tonumber(lst.max_ms) or 0) >= 350 then
        add_tag("LOCAL_FRAME_STALL")
        if severity == "info" then severity = "warn" end
        hints[#hints + 1] = string.format("检测到本机画面主线程多次卡顿（最长 %dms），请关闭高占用后台程序。", tonumber(lst.max_ms) or 0)
    end

    -- Build deterministic Sentry-style grouping fingerprint (stable across comment/line edits)
    local lvl_tag = (m and tonumber(m.level_idx) and m.level_idx > 0) and ("L" .. tostring(m.level_idx)) or "Lobby"
    local fp_core
    if has_crash then
        fp_core = "CRASH:" .. (crash_fp or "lua_error")
    elseif m and m.desync then
        local desync_prefix = is_cross_arch and "DESYNC_XARCH:" or "DESYNC:"
        fp_core = desync_prefix .. lvl_tag .. ":" .. (desync_first_sub or "unknown")
    elseif skill_mm then
        fp_core = "SKILL:" .. (skill_fp or "unknown")
    elseif last_disc_code then
        fp_core = "NET:" .. last_disc_code
    elseif #tags > 0 then
        fp_core = "DIAG:" .. tags[1] .. ":" .. lvl_tag
    else
        fp_core = tostring(report.reason or "manual"):upper() .. ":" .. lvl_tag
    end

    local env_noise = (#noise_reasons > 0)
    if env_noise then
        add_tag("ENV_NOISE")
    end
    local fp_raw = env_noise and ("ENV_NOISE:" .. fp_core) or fp_core

    local net_brief = string.format("mode=%s buf=%dms rtt=%d/%d/%dms(jit=%d,n=%d) nstall=%d(%dms) lstall=%d(%dms) disc=%d",
        tostring(net.mode or "?"), math.floor(delay_ms + 0.5),
        tonumber(rtt.avg) or 0, tonumber(rtt.p95) or 0, tonumber(rtt.max) or 0,
        tonumber(rtt.jitter_ms) or 0, tonumber(rtt.samples) or 0,
        tonumber(nst.count) or 0, tonumber(nst.total_ms) or 0,
        tonumber(lst.count) or 0, tonumber(lst.total_ms) or 0,
        drop_cnt)

    return {
        ver = env.mod_version,
        peer_ver = net.peer_mod_ver,
        os = env.os,
        peer_os = net.peer_os,
        arch = my_arch,
        peer_arch = peer_arch,
        reason = report.reason,
        level = (m and m.level_name) or "大厅",
        level_idx = (m and m.level_idx) or 0,
        tick = (m and m.desync and m.desync.tick) or (m and m.last_tick) or 0,
        severity = severity,
        fingerprint = fp_raw,
        fp_hash = fnv1a_hex(fp_raw),
        crash_loc = crash_loc,
        env_noise = env_noise,
        env_noise_reason = env_noise and table.concat(noise_reasons, "+") or nil,
        tags = tags,
        player_hint = (#hints > 0) and hints[1] or nil,
        desync_first_sub = desync_first_sub,
        desync_diff_subs = (#desync_diffs > 0) and desync_diffs or nil,
        skill_mismatch = skill_mm,
        net_brief = net_brief,
    }
end

-- Fast live self-diagnosis hint for the Report Modal UI (no full report build required)
function M.get_live_player_hint(st, boot, integ)
    local lb = boot and boot.lobby
    if lb and lb.peer_mod_ver and lb.peer_mod_ver ~= proto.MOD_VERSION then
        return string.format("自检提示：双方版本不同（本机 v%s vs 队友 v%s），建议先统一更新！",
            tostring(proto.MOD_VERSION), tostring(lb.peer_mod_ver))
    end
    if has_non_uh_modification(integ) then
        return "自检提示：检测到本地补丁文件有改动/缺失，建议重新覆盖官方补丁包。"
    end
    local diag = boot and boot.diagnostics
    local dm = diag and (diag.active_match or diag.last_match)
    if dm and dm.desync then
        local _, sub_diffs = find_first_desync_sub(dm.desync)
        local _, _, gold_only = analyze_desync_snaps(dm.desync)
        if gold_only and not has_non_econ_diff(sub_diffs) then
            return "自检提示：" .. GOLD_ONLY_TAMPER_HINT
        end
    end
    if not st then return nil end
    local r = M.export_rtt_stats(st)
    local ls = boot and boot.lockstep
    local delay_ms = (ls and (ls.input_delay_turns or 2) * (ls.turn_ticks or proto.TURN_TICKS) * (1000 / 60)) or 100
    if delay_ms <= 0 then delay_ms = 100 end
    local buf_ms = math.floor(delay_ms + 0.5)
    local _, net_hint = diagnose_net_jitter(r, st.net_stalls, delay_ms)
    if net_hint then
        return "自检提示：" .. net_hint
    end
    if st.local_stalls and (st.local_stalls.count >= 3 or st.local_stalls.max_ms >= 350) then
        return string.format("自检提示：本机画面曾多次卡顿（最长 %dms），可先关闭后台高占用软件。", st.local_stalls.max_ms)
    end
    local discs = st.disconnects and st.disconnects.count or 0
    if discs >= 2 then
        if buf_ms >= MAX_BUFFER_MS then
            return string.format(
                "自检提示：近期断线较频繁（常见于校园网晚高峰），当前已处极限 %dms 缓冲档，建议切换更稳定节点、改用有线/手机热点或排查网关/代理断流。",
                buf_ms)
        end
        return "自检提示：近期断线较频繁（常见于校园网晚高峰），可尝试提高缓冲或切换手机热点。"
    end
    return nil
end

return M
