local _KR_REPO = (os.getenv("KR_MP_REPO_ROOT") or "."):gsub("\\", "/")
local _KR_TMP = (os.getenv("KR_MP_TEST_TMP") or (_KR_REPO .. "/tests/.tmp_run")):gsub("\\", "/")
-- Unit test suite for KR-MP Diagnostics 2.0 (Telemetry, _summary byte-0 ordering, 6-subsystem state_hash, auto-triage)
package.path = _KR_REPO .. "/client/?.lua;" .. _KR_REPO .. "/client/?/init.lua;" .. package.path

local pass, fail = 0, 0
local function check(cond, name)
    if cond then
        pass = pass + 1
    else
        fail = fail + 1
        print("FAIL: " .. tostring(name))
    end
end

local tmp_root = _KR_TMP .. "/diag_v2_tmp"
local sim_now = 100.0
_G.KR_FL_VERSION = "8.2.0"
_G.TICK_LENGTH = 1 / 60
_G.love = {
    getVersion = function() return 11, 5, 0 end,
    system = { getOS = function() return "Windows" end, setClipboardText = function() end },
    graphics = { getWidth = function() return 1280 end, getHeight = function() return 720 end },
    filesystem = {
        getSourceBaseDirectory = function() return tmp_root end,
        getSaveDirectory = function() return tmp_root end,
        read = function() return nil end,
    },
    timer = { getTime = function() return sim_now end },
}

local proto = require("kr_mp.proto")
local state_hash = require("kr_mp.state_hash")
local telemetry = require("kr_mp.diagnostics_telemetry")
local diagnostics = require("kr_mp.diagnostics")
local win_util = require("kr_mp.win_util")

win_util.ensure_dir(tmp_root)

-- 1. 6-Subsystem state_hash isolation test
local function make_store()
    return {
        tick = 1200,
        player_gold = 500,
        lives = 20,
        wave_group_number = 4,
        entities = {
            [1] = { id = 1, template_name = "hero_dragon_sun", pos = { x = 100, y = 200 }, health = { hp = 600, dead = false }, hero = { xp = 500, level = 5 } },
            [2] = { id = 2, template_name = "tower_arcane", pos = { x = 300, y = 250 }, tower = { spent = 450, holder_id = "h1" }, _mp_owner = 1 },
            [3] = { id = 3, template_name = "soldier_militia", pos = { x = 320, y = 260 }, health = { hp = 80, dead = false }, soldier = {} },
            [4] = { id = 4, template_name = "enemy_orc", pos = { x = 500, y = 260 }, health = { hp = 120, dead = false }, enemy = {}, nav_path = { pi = 1, spi = 2, ni = 15 } },
            [5] = { id = 5, template_name = "bolt_arcane", pos = { x = 400, y = 255 }, bullet = { target_id = 4 } },
        },
    }
end
local mock_prng = {
    get_sim_calls = function() return 42 end,
    get_sim_state_u32 = function() return 0x12345678 end,
}

local base_s = make_store()
local base_h = state_hash.compute(base_s, mock_prng, nil)
check(type(base_h.sub) == "table", "state_hash.compute returns sub table")
for _, k in ipairs(state_hash.SUB_ORDER) do
    check(type(base_h.sub[k]) == "string" and #base_h.sub[k] == 8, "sub." .. k .. " is 8-char hex")
end

-- Mutate ONLY enemy HP -> ONLY sub.enemy should change!
local enemy_s = make_store()
enemy_s.entities[4].health.hp = 110
local enemy_h = state_hash.compute(enemy_s, mock_prng, nil)
local enemy_diffs = state_hash.diff_sub(base_h.sub, enemy_h.sub)
check(#enemy_diffs == 1 and enemy_diffs[1] == "enemy", "enemy-only mutation diverges ONLY sub.enemy")
check(base_h.hash ~= enemy_h.hash, "overall hash still changes on enemy mutation")

-- Mutate ONLY hero level -> ONLY sub.hero should change!
local hero_s = make_store()
hero_s.entities[1].hero.level = 6
local hero_h = state_hash.compute(hero_s, mock_prng, nil)
local hero_diffs = state_hash.diff_sub(base_h.sub, hero_h.sub)
check(#hero_diffs == 1 and hero_diffs[1] == "hero", "hero-only mutation diverges ONLY sub.hero")

-- Mutate ONLY gold -> ONLY sub.econ should change!
local econ_s = make_store()
econ_s.player_gold = 550
local econ_h = state_hash.compute(econ_s, mock_prng, nil)
local econ_diffs = state_hash.diff_sub(base_h.sub, econ_h.sub)
check(#econ_diffs == 1 and econ_diffs[1] == "econ", "gold-only mutation diverges ONLY sub.econ")

-- Mutate ONLY bullet target -> ONLY sub.proj should change!
local proj_s = make_store()
proj_s.entities[5].bullet.target_id = 99
local proj_h = state_hash.compute(proj_s, mock_prng, nil)
local proj_diffs = state_hash.diff_sub(base_h.sub, proj_h.sub)
check(#proj_diffs == 1 and proj_diffs[1] == "proj", "bullet target mutation diverges ONLY sub.proj")

-- 2. RTT histogram, jitter EMA, stall taxonomy, disconnect taxonomy & breadcrumbs
local st = telemetry.new_state()
local rtts = { 22, 25, 35, 48, 52, 75, 95, 140, 260, 480 }
for _, v in ipairs(rtts) do telemetry.record_rtt(st, v) end
local rs_rtt = telemetry.export_rtt_stats(st)
check(rs_rtt.samples == 10, "RTT records exact sample count")
check(rs_rtt.min == 22 and rs_rtt.max == 480, "RTT tracks min & max")
check(rs_rtt.avg == 123, "RTT computes accurate avg (" .. tostring(rs_rtt.avg) .. ")")
check(rs_rtt.p50 >= 45 and rs_rtt.p50 <= 90, "RTT p50 in expected band (" .. tostring(rs_rtt.p50) .. ")")
check(rs_rtt.p95 >= 300 and rs_rtt.p95 <= 480, "RTT p95 in expected high band (" .. tostring(rs_rtt.p95) .. ")")
check(rs_rtt.jitter_ms > 0, "RTT computes positive EMA jitter")
check(rs_rtt.buckets[1] == 2 and rs_rtt.buckets[6] == 1, "RTT 7-bucket distribution matches")

-- Net stalls vs local stalls
telemetry.begin_net_stall(st, 10.0, 300)
local d1 = telemetry.end_net_stall(st, 10.65, 300)
check(d1 == 650, "end_net_stall returns 650ms")
telemetry.begin_net_stall(st, 20.0, 600)
local d2 = telemetry.end_net_stall(st, 22.30, 600)
check(d2 == 2300, "end_net_stall returns 2300ms")
telemetry.begin_net_stall(st, 30.0, 900) -- still in-flight!
telemetry.record_local_stall(st, 0.05, 100) -- below 80ms threshold, ignored
telemetry.record_local_stall(st, 0.12, 200)
telemetry.record_local_stall(st, 0.42, 400)
local stalls = telemetry.export_stalls(st, 30.8) -- 800ms in-flight
check(stalls.net.count == 3 and stalls.net.over_500ms == 3 and stalls.net.over_2000ms == 1,
    "net_stalls includes finished + in-flight wait stalls")
check(stalls.loc.count == 2 and stalls.loc.max_ms == 420 and stalls.loc.over_250ms == 1,
    "local_stalls ignores <=80ms and counts >80ms / >=250ms cleanly")

-- Disconnect classification & ring cap 10
check(telemetry.classify_disconnect_code("watchdog_timeout") == "DISC_WATCHDOG_TIMEOUT", "classifies watchdog_timeout")
check(telemetry.classify_disconnect_code("early_eof_refused") == "DISC_EARLY_EOF_HOST_NOT_READY", "classifies early_eof_refused")
check(telemetry.classify_disconnect_code("peer_dropped") == "DISC_PEER_DROPPED", "classifies peer_dropped")
check(telemetry.classify_disconnect_code("closed") == "DISC_TCP_EOF", "classifies closed EOF")
check(telemetry.classify_disconnect_code("invalid_probe") == "DISC_PROTOCOL_PROBE", "classifies invalid_probe")
check(telemetry.classify_disconnect_code("与公网中继服断开连接") == "DISC_SERVER_LINK_LOST", "classifies online server disconnect")
for i = 1, 14 do
    telemetry.record_disconnect(st, "watchdog_timeout_" .. i, { tick = i * 100, mode = "online", phase = "RUNNING" })
end
local dlist = telemetry.export_disconnects(st)
check(#dlist == 10 and dlist[1].t == 500 and dlist[10].t == 1400, "disconnect ring strictly keeps newest 10")

-- Breadcrumbs ring cap 100 + UTF-8 safe truncation
for i = 1, 125 do
    telemetry.add_breadcrumb(st, "hero", "测试中文面包屑_" .. i .. "_" .. string.rep("龙", 80), i * 10)
end
local crumbs = telemetry.export_breadcrumbs(st)
check(#crumbs == 100 and crumbs[1].t == 260 and crumbs[100].t == 1250, "breadcrumbs ring caps strictly at 100")
check(#crumbs[100].msg <= 160, "breadcrumbs msg truncates safely <= 160 bytes")

-- 3. Full Diagnostics 2.0 integration: _summary at byte 0, runtime_snapshot hero skill check, auto-triage!
_G.game = {
    store = {
        tick = 1200,
        entities = {
            [11] = {
                id = 11, template_name = "hero_bolin",
                health = { hp = 300, dead = false },
                hero = { level = 4, skills = { mines = { level = 2 }, tar = { level = 1 } } },
                _mp_skills_applied = true,
            },
            [22] = {
                id = 22, template_name = "hero_dragon_sun",
                health = { hp = 800, dead = false },
                hero = { level = 7, skills = { solar_stones = { level = 2 }, sun_beam = { level = 3 } } }, -- bug simulation: solar_stones=2 despite want=0!
                _mp_skills_applied = false,
            },
        },
    },
}
local mock_coop = {
    active = true,
    is_active = function(self) return self.active end,
    hero_ids = { [1] = 11, [2] = 22 },
}
local mock_ls = {
    active = true,
    phase = "RUNNING",
    turn_ticks = 3,
    input_delay_turns = 2,
    game_speed = 1,
    waiting_for_peer = false,
    sync_ok_count = 40,
    hot_resume_count = 0,
    cold_reconnect_count = 0,
    highest_complete_turn = 400,
    history_nonempty = {},
}
local mock_boot = {
    script_hash = "DEADBEEF",
    transport = {
        is_online = function() return true end,
        get_rtt_ms = function() return 280 end,
        online_backend = { voice_dropped = 7 },
    },
    lobby = { net_tab = "online", peer_mod_ver = "2.5.9", peer_os = "Android" },
    coop = mock_coop,
    lockstep = mock_ls,
    voice = { mode = "vad" },
    chat = { is_enabled = function() return true end },
    log = function() end,
}

diagnostics:init(mock_boot, nil)
local cfg = {
    level_idx = 59,
    level_mode = 1,
    level_difficulty = 2,
    seed = 999111,
    turn_ticks = 3,
    input_delay_turns = 2,
    heroes = { [1] = 4, [2] = 72 },
    hero_skills = {
        p1 = { mode = "auto" },
        p2 = { mode = "custom", hero = 72, levels = { solar_stones = 0, sun_beam = 3 } },
    },
}
diagnostics:on_match_start(2, cfg, false, "online")
for _, v in ipairs({ 140, 160, 210, 280, 350, 410 }) do diagnostics:record_rtt(v) end
diagnostics:begin_net_stall(101.0, 900)
diagnostics:end_net_stall(101.9, 900)
diagnostics:begin_net_stall(105.0, 1050)
diagnostics:end_net_stall(105.8, 1050)
diagnostics:record_local_stall(0.41, 1100)
diagnostics:record_disconnect("watchdog_timeout", { tick = 1120, mode = "online", phase = "RUNNING" })
diagnostics:record_disconnect("watchdog_timeout", { tick = 1160, mode = "online", phase = "RUNNING" })
diagnostics:on_hash_checkpoint(base_h, state_hash.format_line(base_h))
diagnostics:on_desync({
    tick = 1200,
    local_hash = base_h.hash,
    remote_hash = enemy_h.hash,
    local_snap = state_hash.format_line(base_h),
    remote_snap = state_hash.format_line(enemy_h),
    local_sub = base_h.sub,
    remote_sub = enemy_h.sub,
    detected_by = "local",
}, mock_ls)

local rep = diagnostics:build_report("desync")
local encoded = proto.encode(rep)
check(encoded:sub(1, 13) == '{"_summary":{', "proto.encode places _summary at byte 0 (before blackbox!)")
check(rep._summary ~= nil and rep._summary.severity == "critical", "_summary marks DESYNC severity=critical")
check(rep._summary.desync_first_sub == "enemy", "_summary pinpoints enemy as first diverging subsystem")
check(rep._summary.env_noise == true, "_summary marks peer version mismatch as env_noise=true")
check(rep._summary.fingerprint == "ENV_NOISE:DESYNC_XARCH:L59:enemy",
    "fingerprint isolates env_noise + cross-arch DESYNC (" .. tostring(rep._summary.fingerprint) .. ")")
check(rep._summary.skill_mismatch ~= nil and rep._summary.skill_mismatch:find("solar_stones", 1, true) ~= nil,
    "auto-triage catches runtime hero skill mismatch (want=0, live=2)")

local tag_set = {}
for _, t in ipairs(rep._summary.tags or {}) do tag_set[t] = true end
check(tag_set.PEER_VERSION_MISMATCH == true, "auto-triage tags PEER_VERSION_MISMATCH")
check(tag_set.ENV_NOISE == true, "auto-triage tags ENV_NOISE")
check(tag_set.CROSS_ARCH == true, "auto-triage tags CROSS_ARCH for Windows vs Android")
check(tag_set.DESYNC_DETECTED == true and tag_set.DESYNC_SUB_ENEMY == true, "auto-triage tags DESYNC_SUB_ENEMY")
check(tag_set.HERO_SKILL_MISMATCH == true, "auto-triage tags HERO_SKILL_MISMATCH")
check(tag_set.NET_JITTER_EXCEEDS_BUFFER == true, "auto-triage tags NET_JITTER_EXCEEDS_BUFFER")
check(tag_set.NET_GATEWAY_RESET_LOOP == true, "auto-triage tags NET_GATEWAY_RESET_LOOP")
check(tag_set.LOCAL_FRAME_STALL == true, "auto-triage tags LOCAL_FRAME_STALL")
check(type(rep._summary.player_hint) == "string" and #rep._summary.player_hint > 0, "generates non-empty player_hint")
check(rep.runtime_snapshot ~= nil and rep.runtime_snapshot.voice_dropped == 7 and #rep.runtime_snapshot.heroes == 2,
    "runtime_snapshot captures both live heroes & voice_dropped")
check(type(rep.breadcrumbs) == "table" and #rep.breadcrumbs >= 3, "report exports structured breadcrumbs")

-- 4. Frozen telemetry survives on_match_end + clearing game.store!
diagnostics:on_match_end("DESYNC", mock_ls)
_G.game = nil
mock_coop.active = false
local post_rep = diagnostics:build_report("manual")
check(post_rep.network.rtt_stats.samples == 6, "post-match report preserves frozen RTT histogram")
check(post_rep.runtime_snapshot ~= nil and #post_rep.runtime_snapshot.heroes == 2,
    "post-match report preserves frozen runtime_snapshot heroes after returning to lobby")

-- 5. Live self-diagnosis hint for Report Modal
local live_hint = diagnostics:get_live_player_hint()
check(type(live_hint) == "string" and live_hint:find("版本不同", 1, true) ~= nil,
    "get_live_player_hint flags peer version mismatch for Report Modal")

-- Save two peer reports so inspect_report.py can be verified on real Diagnostics 2.0 JSON if needed
local clip = diagnostics:build_clipboard_summary(rep, "test.json")
check(clip:find("自动归因：ENV_NOISE:DESYNC_XARCH:L59:enemy", 1, true) ~= nil and clip:find("首分叉子系统=enemy", 1, true) ~= nil,
    "clipboard summary includes auto-triage fingerprint & first diverging subsystem")

-- 6. Sentry-grade fingerprint stability, line stripping, crash_loc, SKILL:, DESYNC_XARCH: & ENV_NOISE:
local function make_clean_report(over)
    local r = {
        format = "kr-mp-report-v1",
        reason = "manual",
        env = { mod_version = "2.5.13", os = "Windows", is_android = false },
        integrity = { status = "clean", ok_count = 40, modified = {}, missing = {} },
        network = { mode = "sakura", peer_mod_ver = "2.5.13", peer_os = "Windows" },
        match = { level_idx = 59, level_name = "L59", last_tick = 1200 },
    }
    for k, v in pairs(over or {}) do r[k] = v end
    return r
end

-- 6A. Crash fingerprint skips boot.lua / hooks.lua / xpcall, strips line numbers, preserves crash_loc
local tb_v1 = table.concat({
    "kr_mp/hooks_sim.lua:412: attempt to index field 'health' (a nil value)",
    "stack traceback:",
    "\tkr_mp/boot.lua:218: in function <kr_mp/boot.lua:205>",
    "\t[C]: in function 'xpcall'",
    "\tkr_mp/hooks.lua:94: in function 'update'",
    "\tkr_mp/hooks_sim.lua:412: in function 'do_tick'",
    "\tall/simulation.lua:120: in function 'update'",
}, "\n")
local tb_v2_shifted = table.concat({
    "kr_mp/hooks_sim.lua:467: attempt to index field 'health' (a nil value)",
    "stack traceback:",
    "\tkr_mp/boot.lua:240: in function <kr_mp/boot.lua:225>",
    "\t[C]: in function 'xpcall'",
    "\tkr_mp/hooks.lua:110: in function 'update'",
    "\tkr_mp/hooks_sim.lua:467: in function 'do_tick'",
    "\tall/simulation.lua:120: in function 'update'",
}, "\n")
local s_c1 = telemetry.build_summary(make_clean_report({ reason = "crash", crash = { traceback = tb_v1 } }))
local s_c2 = telemetry.build_summary(make_clean_report({ reason = "crash", crash = { traceback = tb_v2_shifted } }))
check(s_c1.fingerprint == s_c2.fingerprint and s_c1.fp_hash == s_c2.fp_hash,
    "crash fingerprint stays identical when line numbers shift (" .. tostring(s_c1.fingerprint) .. " vs " .. tostring(s_c2.fingerprint) .. ")")
check(s_c1.fingerprint:find("412", 1, true) == nil and s_c1.fingerprint:find("boot.lua", 1, true) == nil,
    "crash fingerprint strips line numbers and boot.lua wrapper")
check(s_c1.crash_loc == "hooks_sim.lua:412" and s_c2.crash_loc == "hooks_sim.lua:467",
    "crash_loc preserves exact file:line separately (" .. tostring(s_c1.crash_loc) .. ", " .. tostring(s_c2.crash_loc) .. ")")
check(s_c1.env_noise == false, "clean crash report has env_noise=false")

local tb_wrapped = table.concat({
    '[string "kr_mp/hooks.lua"]:88: bad argument #1 to \'pairs\' (table expected, got nil)',
    "stack traceback:",
    "\t[C]: in function 'pairs'",
    "\tkr_mp/hooks.lua:88: in function 'wrap_fn'",
    "\t[C]: in function 'xpcall'",
    "\tkr_mp/coop.lua:519: in function 'on_tick_begin'",
}, "\n")
local s_cw = telemetry.build_summary(make_clean_report({ reason = "crash", crash = { traceback = tb_wrapped } }))
check(s_cw.crash_loc == "coop.lua:519", "wrapper-originated crash resolves crash_loc to app frame coop.lua:519 (" .. tostring(s_cw.crash_loc) .. ")")
check(s_cw.fingerprint == "CRASH:coop.lua:on_tick_begin:bad_arg:pairs",
    "wrapper-originated crash skips hooks.lua/xpcall (" .. tostring(s_cw.fingerprint) .. ")")

local tb_dyn1 = "kr_mp/commands.lua:310: invalid entity #14285 at 0x02a4f9c0 (gold=1250)\nstack traceback:\n\tkr_mp/commands.lua:310: in function 'exec_turn'"
local tb_dyn2 = "kr_mp/commands.lua:342: invalid entity #99999 at 0xdeadbeef (gold=50)\nstack traceback:\n\tkr_mp/commands.lua:342: in function 'exec_turn'"
local s_d1 = telemetry.build_summary(make_clean_report({ reason = "crash", crash = { traceback = tb_dyn1 } }))
local s_d2 = telemetry.build_summary(make_clean_report({ reason = "crash", crash = { traceback = tb_dyn2 } }))
check(s_d1.fingerprint == s_d2.fingerprint and s_d1.fp_hash == s_d2.fp_hash,
    "crash fingerprint normalizes dynamic hex addresses, entity IDs, and numbers")

local tb_boot_only = "kr_mp/boot.lua:812: attempt to index field 'overlay' (a nil value)\nstack traceback:\n\tkr_mp/boot.lua:812: in function 'draw'"
local s_cb = telemetry.build_summary(make_clean_report({ reason = "crash", crash = { traceback = tb_boot_only } }))
check(s_cb.crash_loc == "boot.lua:812" and s_cb.fingerprint == "CRASH:boot.lua:draw:nil_index:overlay",
    "boot-only crash falls back to boot.lua without line number (" .. tostring(s_cb.fingerprint) .. ")")

-- 6B. SKILL: fingerprint strips dynamic stage number, player id & want/live numbers
local s_sk1 = telemetry.build_summary(make_clean_report({
    match = { level_idx = 59, level_name = "L59", last_tick = 500 },
    blackbox = { cfg = { hero_skills = { p2 = { mode = "custom", levels = { solar_stones = 0 } } } } },
    runtime_snapshot = { heroes = { { pid = 2, tpl = "hero_dragon_sun", skills = { solar_stones = { lv = 2 } } } } },
}))
local s_sk2 = telemetry.build_summary(make_clean_report({
    match = { level_idx = 12, level_name = "L12", last_tick = 900 },
    blackbox = { cfg = { hero_skills = { p1 = { mode = "custom", levels = { solar_stones = 1 } } } } },
    runtime_snapshot = { heroes = { { pid = 1, tpl = "hero_dragon_sun", skills = { solar_stones = { lv = 3 } } } } },
}))
check(s_sk1.fingerprint == "SKILL:hero_dragon_sun.solar_stones" and s_sk1.fingerprint == s_sk2.fingerprint,
    "SKILL: fingerprint strips dynamic stage/player/level numbers (" .. tostring(s_sk1.fingerprint) .. ")")
check(s_sk1.skill_mismatch == "P2:hero_dragon_sun.solar_stones(want=0,live=2)",
    "skill_mismatch retains exact debug details")

-- 6C. DESYNC: (same arch) vs DESYNC_XARCH: (known different arch) vs unknown peer arch
local desync_obj = { tick = 1200, local_sub = base_h.sub, remote_sub = enemy_h.sub }
local s_same_arch = telemetry.build_summary(make_clean_report({
    reason = "desync",
    env = { mod_version = "2.5.13", os = "Windows", is_android = false },
    network = { mode = "sakura", peer_mod_ver = "2.5.13", peer_os = "Windows" },
    match = { level_idx = 59, level_name = "L59", desync = desync_obj },
}))
check(s_same_arch.fingerprint == "DESYNC:L59:enemy" and s_same_arch.env_noise == false,
    "same-arch clean DESYNC uses DESYNC: prefix (" .. tostring(s_same_arch.fingerprint) .. ")")

local s_xarch = telemetry.build_summary(make_clean_report({
    reason = "desync",
    env = { mod_version = "2.5.13", os = "Windows", is_android = false },
    network = { mode = "online", peer_mod_ver = "2.5.13", peer_os = "Android" },
    match = { level_idx = 59, level_name = "L59", desync = desync_obj },
}))
check(s_xarch.fingerprint == "DESYNC_XARCH:L59:enemy" and s_xarch.env_noise == false,
    "cross-arch clean DESYNC uses DESYNC_XARCH: prefix (" .. tostring(s_xarch.fingerprint) .. ")")
check(s_xarch.arch == "x86_64" and s_xarch.peer_arch == "arm64", "summary exposes inferred arch & peer_arch")

local s_unknown_arch = telemetry.build_summary(make_clean_report({
    reason = "desync",
    env = { mod_version = "2.5.13", os = "Windows", is_android = false },
    network = { mode = "online", peer_mod_ver = "2.5.13", peer_os = "Linux" },
    match = { level_idx = 59, level_name = "L59", desync = desync_obj },
}))
check(s_unknown_arch.fingerprint == "DESYNC:L59:enemy",
    "unknown peer arch does NOT falsely mark DESYNC_XARCH: (" .. tostring(s_unknown_arch.fingerprint) .. ")")

-- 6D. ENV_NOISE: isolation (modified core file, missing file, explicit modified, vs UH.lua-only)
local s_mod_core = telemetry.build_summary(make_clean_report({
    reason = "desync",
    integrity = { status = "modified", modified = { "kr_mp/coop.lua(ABCDEF1234)" }, missing = {} },
    match = { level_idx = 59, level_name = "L59", desync = desync_obj },
}))
check(s_mod_core.env_noise == true and s_mod_core.fingerprint == "ENV_NOISE:DESYNC:L59:enemy",
    "modified kr_mp file triggers env_noise=true and ENV_NOISE: prefix")

local s_mod_missing = telemetry.build_summary(make_clean_report({
    reason = "desync",
    integrity = { status = "modified", modified = {}, missing = { "kr_mp/hooks_sim.lua" } },
    match = { level_idx = 59, level_name = "L59", desync = desync_obj },
}))
check(s_mod_missing.env_noise == true and s_mod_missing.fingerprint == "ENV_NOISE:DESYNC:L59:enemy",
    "missing kr_mp file triggers env_noise=true and ENV_NOISE: prefix")

local s_mod_explicit = telemetry.build_summary(make_clean_report({
    reason = "desync",
    integrity = { status = "modified" },
    match = { level_idx = 59, level_name = "L59", desync = desync_obj },
}))
check(s_mod_explicit.env_noise == true and s_mod_explicit.fingerprint == "ENV_NOISE:DESYNC:L59:enemy",
    "explicit status=modified without file list triggers env_noise=true")

local s_mod_uh_only = telemetry.build_summary(make_clean_report({
    reason = "desync",
    integrity = { status = "modified", modified = { "UH.lua(1122334455)" }, missing = {} },
    match = { level_idx = 59, level_name = "L59", desync = desync_obj },
}))
check(s_mod_uh_only.env_noise == false and s_mod_uh_only.fingerprint == "DESYNC:L59:enemy",
    "UH.lua-only loader edit does not hide real DESYNC behind ENV_NOISE:")

-- 7. Network jitter vs spike/stall differentiation & 600ms max-buffer hint accuracy
local function to_tag_set(tags)
    local out = {}
    for _, t in ipairs(tags or {}) do out[t] = true end
    return out
end

-- 7a. Exact group_3_v262_L15.json scenario: p95=178 < buf=600, max=1701, nstall=2(60251ms), disc=10
local s_spike_600 = telemetry.build_summary(make_clean_report({
    reason = "manual",
    runtime_snapshot = { delay_ms = 600, delay_turns = 6, turn_ticks = 6 },
    network = {
        mode = "lan",
        peer_mod_ver = "2.5.13",
        peer_os = "Windows",
        rtt_stats = { samples = 190, avg = 133, p50 = 120, p95 = 178, min = 40, max = 1701, jitter_ms = 26 },
        stalls = {
            net = { count = 2, total_ms = 60251, max_ms = 30125, over_500ms = 2, over_2000ms = 2 },
            loc = { count = 3, total_ms = 269, max_ms = 110, over_250ms = 0 },
        },
        disconnects = {
            { code = "DISC_TCP_EOF", t = 100 },
            { code = "DISC_WATCHDOG_TIMEOUT", t = 200 },
        },
    },
}))
local ts_spike_600 = to_tag_set(s_spike_600.tags)
check(ts_spike_600.NET_SPIKE_OR_STALL == true and ts_spike_600.NET_JITTER_EXCEEDS_BUFFER ~= true,
    "p95(178)<buf(600) with spike+stall tags NET_SPIKE_OR_STALL instead of NET_JITTER_EXCEEDS_BUFFER")
check(ts_spike_600.NET_GATEWAY_RESET_LOOP == true, "still tags NET_GATEWAY_RESET_LOOP on repeated drops")
check(type(s_spike_600.player_hint) == "string"
    and s_spike_600.player_hint:find("超过当前缓冲", 1, true) == nil
    and s_spike_600.player_hint:find("调高输入缓冲", 1, true) == nil
    and s_spike_600.player_hint:find("调高缓冲", 1, true) == nil,
    "600ms spike+stall hint never claims p95 exceeded buffer or advises raising buffer (" .. tostring(s_spike_600.player_hint) .. ")")
check(s_spike_600.player_hint:find("极限 600ms", 1, true) ~= nil
    and s_spike_600.player_hint:find("1701ms", 1, true) ~= nil
    and s_spike_600.player_hint:find("178ms", 1, true) ~= nil,
    "600ms spike+stall hint explains spike/max tier accurately (" .. tostring(s_spike_600.player_hint) .. ")")

-- 7b. Sustained high P95 even at max 600ms buffer: tags NET_JITTER_EXCEEDS_BUFFER, does NOT advise raising buffer
local s_p95_600 = telemetry.build_summary(make_clean_report({
    runtime_snapshot = { delay_ms = 600, delay_turns = 6, turn_ticks = 6 },
    network = {
        mode = "online",
        peer_mod_ver = "2.5.13",
        peer_os = "Windows",
        rtt_stats = { samples = 40, avg = 520, p50 = 490, p95 = 720, min = 300, max = 950, jitter_ms = 80 },
        stalls = { net = { count = 1, total_ms = 400, max_ms = 400, over_500ms = 0 }, loc = { count = 0, max_ms = 0 } },
    },
}))
local ts_p95_600 = to_tag_set(s_p95_600.tags)
check(ts_p95_600.NET_JITTER_EXCEEDS_BUFFER == true, "p95(720)>buf(600)*1.1 still tags NET_JITTER_EXCEEDS_BUFFER")
check(s_p95_600.player_hint:find("调高输入缓冲", 1, true) == nil
    and s_p95_600.player_hint:find("极限 600ms", 1, true) ~= nil,
    "p95>600ms at max buffer does not advise raising buffer (" .. tostring(s_p95_600.player_hint) .. ")")

-- 7c. Sustained high P95 at 100ms buffer: DOES advise raising buffer tier
local s_p95_100 = telemetry.build_summary(make_clean_report({
    runtime_snapshot = { delay_ms = 100, delay_turns = 2, turn_ticks = 3 },
    network = {
        mode = "lan",
        peer_mod_ver = "2.5.13",
        peer_os = "Windows",
        rtt_stats = { samples = 20, avg = 140, p50 = 135, p95 = 180, min = 90, max = 210, jitter_ms = 18 },
        stalls = { net = { count = 0, total_ms = 0, max_ms = 0, over_500ms = 0 }, loc = { count = 0, max_ms = 0 } },
    },
}))
check(to_tag_set(s_p95_100.tags).NET_JITTER_EXCEEDS_BUFFER == true
    and s_p95_100.player_hint:find("建议调高输入缓冲档位", 1, true) ~= nil,
    "p95>100ms at 100ms buffer advises raising input buffer (" .. tostring(s_p95_100.player_hint) .. ")")

-- 7d. Disconnect loop alone at 600ms buffer: never advises raising buffer
local s_disc_600 = telemetry.build_summary(make_clean_report({
    runtime_snapshot = { delay_ms = 600, delay_turns = 6, turn_ticks = 6 },
    network = {
        mode = "lan",
        peer_mod_ver = "2.5.13",
        peer_os = "Windows",
        rtt_stats = { samples = 30, avg = 80, p50 = 75, p95 = 110, min = 40, max = 200, jitter_ms = 12 },
        stalls = { net = { count = 0, total_ms = 0, max_ms = 0, over_500ms = 0 }, loc = { count = 0, max_ms = 0 } },
        disconnects = {
            { code = "DISC_WATCHDOG_TIMEOUT", t = 100 },
            { code = "DISC_TCP_EOF", t = 200 },
        },
    },
}))
check(to_tag_set(s_disc_600.tags).NET_GATEWAY_RESET_LOOP == true
    and s_disc_600.player_hint:find("调高缓冲", 1, true) == nil
    and s_disc_600.player_hint:find("极限 600ms", 1, true) ~= nil,
    "disconnect loop at 600ms buffer does not advise raising buffer (" .. tostring(s_disc_600.player_hint) .. ")")

-- 7e. get_live_player_hint at 600ms with p95<600 + heavy stalls
local st_live = telemetry.new_state()
for _ = 1, 10 do telemetry.record_rtt(st_live, 150) end
telemetry.record_rtt(st_live, 1700)
telemetry.begin_net_stall(st_live, 1.0, 100)
telemetry.end_net_stall(st_live, 2.5, 100)
telemetry.begin_net_stall(st_live, 5.0, 200)
telemetry.end_net_stall(st_live, 7.2, 200)
local live_600 = telemetry.get_live_player_hint(st_live, {
    lobby = { peer_mod_ver = proto.MOD_VERSION },
    lockstep = { input_delay_turns = 6, turn_ticks = 6 },
}, { status = "clean" })
check(type(live_600) == "string"
    and live_600:find("超出当前缓冲", 1, true) == nil
    and live_600:find("调高输入缓冲", 1, true) == nil
    and live_600:find("极限 600ms", 1, true) ~= nil,
    "get_live_player_hint respects p95<buf and 600ms max buffer (" .. tostring(live_600) .. ")")

os.execute('powershell -NoProfile -Command "if (Test-Path \'' .. tmp_root .. '\') { Remove-Item -Recurse -Force \'' .. tmp_root .. '\' }"')
print(string.format("VERIFY_DIAGNOSTICS_V2: PASS=%d FAIL=%d", pass, fail))
if fail > 0 then error("suite failed: " .. tostring(fail) .. " failures") end
