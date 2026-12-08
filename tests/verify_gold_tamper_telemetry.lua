local _KR_REPO = (os.getenv("KR_MP_REPO_ROOT") or "."):gsub("\\", "/")
package.path = _KR_REPO .. "/client/?.lua;" .. _KR_REPO .. "/client/?/init.lua;" .. package.path

local bit = require("bit")
local proto = require("kr_mp.proto")
local state_hash = require("kr_mp.state_hash")
local telemetry = require("kr_mp.diagnostics_telemetry")

local pass, fail = 0, 0
local function check(cond, name)
    if cond then
        pass = pass + 1
    else
        fail = fail + 1
        io.stderr:write("FAIL: " .. tostring(name) .. "\n")
    end
end

local function to_tag_set(tags)
    local out = {}
    for _, t in ipairs(tags or {}) do out[t] = true end
    return out
end

local function make_desync_report(over)
    local r = {
        format = "kr-mp-report-v1",
        reason = "desync",
        env = { mod_version = "2.6.5", os = "Windows", is_android = false },
        integrity = { status = "clean", ok_count = 45, modified = {}, missing = {} },
        network = {
            mode = "online",
            peer_mod_ver = "2.6.5",
            peer_os = "Windows",
            rtt_stats = { samples = 20, avg = 45, p50 = 42, p95 = 65, min = 30, max = 90, jitter_ms = 8 },
            stalls = {
                net = { count = 0, total_ms = 0, max_ms = 0, over_500ms = 0, over_2000ms = 0 },
                loc = { count = 0, total_ms = 0, max_ms = 0, over_250ms = 0 },
            },
        },
        runtime_snapshot = { delay_ms = 100, delay_turns = 2, turn_ticks = 3 },
        match = { level_idx = 66, level_name = "L66", last_tick = 9900 },
    }
    for k, v in pairs(over or {}) do r[k] = v end
    return r
end

local L66_LOCAL_SNAP = "tick=9900 hash=9FBADC97 gold=415 lives=20 wave=0 ents=24 tracked=20 E=0 S=2 T=18 B=0 H=2 hp=59800 rng=245 rng_s=7AA10DD7"
local L66_REMOTE_GOLD_SNAP = "tick=9900 hash=1234ABCD gold=1189 lives=20 wave=0 ents=24 tracked=20 E=0 S=2 T=18 B=0 H=2 hp=59800 rng=245 rng_s=7AA10DD7"

-- ============================================================================
-- Test Case 1: L66 T9900 gold-only divergence with remote_sub = nil (old relay)
-- Even when network jitter is also present, player_hint MUST prioritize gold tamper!
-- ============================================================================
do
    local rep = make_desync_report({
        network = {
            mode = "online",
            peer_mod_ver = "2.6.5",
            peer_os = "Windows",
            rtt_stats = { samples = 30, avg = 180, p50 = 175, p95 = 240, min = 90, max = 420, jitter_ms = 35 },
            stalls = {
                net = { count = 3, total_ms = 2200, max_ms = 900, over_500ms = 3, over_2000ms = 0 },
                loc = { count = 0, total_ms = 0, max_ms = 0, over_250ms = 0 },
            },
        },
        match = {
            level_idx = 66,
            level_name = "L66",
            last_tick = 9900,
            desync = {
                tick = 9900,
                local_hash = "9FBADC97",
                remote_hash = "1234ABCD",
                local_snap = L66_LOCAL_SNAP,
                remote_snap = L66_REMOTE_GOLD_SNAP,
                local_sub = { econ = "AAAAAAAA", hero = "11111111", tower = "22222222", ally = "33333333", enemy = "44444444", proj = "55555555" },
                remote_sub = nil,
            },
        },
    })
    local sum = telemetry.build_summary(rep)
    local tags = to_tag_set(sum.tags)

    check(sum.desync_first_sub == "econ", "TC1: remote_sub=nil fallback infers desync_first_sub == econ (got " .. tostring(sum.desync_first_sub) .. ")")
    check(sum.fingerprint == "DESYNC:L66:econ", "TC1: fingerprint is DESYNC:L66:econ, not unknown (got " .. tostring(sum.fingerprint) .. ")")
    check(sum.fingerprint:find("unknown", 1, true) == nil, "TC1: fingerprint does not contain unknown")
    check(tags.DESYNC_DETECTED == true and tags.DESYNC_SUB_ECON == true, "TC1: tags include DESYNC_DETECTED & DESYNC_SUB_ECON")
    check(tags.DESYNC_GOLD_ONLY_SUSPECT_MEM_EDIT == true, "TC1: tags include DESYNC_GOLD_ONLY_SUSPECT_MEM_EDIT")
    check(tags.NET_JITTER_EXCEEDS_BUFFER == true, "TC1: network jitter tag still recorded alongside desync")
    check(type(sum.player_hint) == "string"
        and sum.player_hint:find("金币", 1, true) ~= nil
        and sum.player_hint:find("修改器", 1, true) ~= nil,
        "TC1: player_hint mentions 金币 and 修改器 (" .. tostring(sum.player_hint) .. ")")
    check(sum.player_hint:find("网络延迟", 1, true) == nil
        and sum.player_hint:find("缓冲", 1, true) == nil,
        "TC1: player_hint prioritizes gold tamper over network jitter (" .. tostring(sum.player_hint) .. ")")

    -- Empty table remote_sub = {} (decoded from JSON {}) behaves identically
    rep.match.desync.remote_sub = {}
    local sum_empty = telemetry.build_summary(rep)
    local tags_empty = to_tag_set(sum_empty.tags)
    check(sum_empty.desync_first_sub == "econ" and sum_empty.fingerprint == "DESYNC:L66:econ"
        and tags_empty.DESYNC_GOLD_ONLY_SUSPECT_MEM_EDIT == true,
        "TC1b: empty remote_sub={} triggers same fallback & gold-only tamper detection")
end

-- ============================================================================
-- Test Case 2: rng differs AND gold differs -> classifies as "rng", NO gold-only tag
-- Plus ents/lives/wave/truncated-snap negative cases
-- ============================================================================
do
    local remote_rng_gold = "tick=9900 hash=DEADBEEF gold=1189 lives=20 wave=0 ents=24 tracked=20 E=0 S=2 T=18 B=0 H=2 hp=59800 rng=246 rng_s=8BB21EE8"
    local sum_rng = telemetry.build_summary(make_desync_report({
        match = {
            level_idx = 66,
            level_name = "L66",
            desync = {
                tick = 9900,
                local_snap = L66_LOCAL_SNAP,
                remote_snap = remote_rng_gold,
                remote_sub = nil,
            },
        },
    }))
    local tags_rng = to_tag_set(sum_rng.tags)
    check(sum_rng.desync_first_sub == "rng", "TC2: rng+gold diff infers desync_first_sub == rng (got " .. tostring(sum_rng.desync_first_sub) .. ")")
    check(sum_rng.fingerprint == "DESYNC:L66:rng", "TC2: rng+gold diff fingerprint is DESYNC:L66:rng (got " .. tostring(sum_rng.fingerprint) .. ")")
    check(tags_rng.DESYNC_SUB_RNG == true, "TC2: rng+gold diff tags DESYNC_SUB_RNG")
    check(tags_rng.DESYNC_GOLD_ONLY_SUSPECT_MEM_EDIT ~= true, "TC2: rng+gold diff does NOT fire gold-only tamper tag")

    -- rng_s-only + gold diff (same rng call count, different PRNG state)
    local remote_rngs_gold = "tick=9900 hash=DEADBEEF gold=1189 lives=20 wave=0 ents=24 tracked=20 E=0 S=2 T=18 B=0 H=2 hp=59800 rng=245 rng_s=7AA10DD8"
    local sum_rngs = telemetry.build_summary(make_desync_report({
        match = { level_idx = 66, level_name = "L66", desync = { tick = 9900, local_snap = L66_LOCAL_SNAP, remote_snap = remote_rngs_gold } },
    }))
    check(sum_rngs.desync_first_sub == "rng" and to_tag_set(sum_rngs.tags).DESYNC_GOLD_ONLY_SUSPECT_MEM_EDIT ~= true,
        "TC2b: rng_s+gold diff classifies as rng and does NOT fire gold-only tag")

    -- ents/hp diff + gold diff -> "ents", no gold-only tag
    local remote_ents_gold = "tick=9900 hash=DEADBEEF gold=1189 lives=20 wave=0 ents=25 tracked=21 E=1 S=2 T=18 B=0 H=2 hp=60100 rng=245 rng_s=7AA10DD7"
    local sum_ents = telemetry.build_summary(make_desync_report({
        match = { level_idx = 66, level_name = "L66", desync = { tick = 9900, local_snap = L66_LOCAL_SNAP, remote_snap = remote_ents_gold } },
    }))
    check(sum_ents.desync_first_sub == "ents" and sum_ents.fingerprint == "DESYNC:L66:ents"
        and to_tag_set(sum_ents.tags).DESYNC_GOLD_ONLY_SUSPECT_MEM_EDIT ~= true,
        "TC2c: ents+gold diff classifies as ents and does NOT fire gold-only tag")

    -- gold + lives diff -> "econ", no gold-only tag
    local remote_lives_gold = "tick=9900 hash=DEADBEEF gold=1189 lives=19 wave=0 ents=24 tracked=20 E=0 S=2 T=18 B=0 H=2 hp=59800 rng=245 rng_s=7AA10DD7"
    local sum_lives = telemetry.build_summary(make_desync_report({
        match = { level_idx = 66, level_name = "L66", desync = { tick = 9900, local_snap = L66_LOCAL_SNAP, remote_snap = remote_lives_gold } },
    }))
    check(sum_lives.desync_first_sub == "econ" and to_tag_set(sum_lives.tags).DESYNC_GOLD_ONLY_SUSPECT_MEM_EDIT ~= true,
        "TC2d: lives+gold diff classifies as econ and does NOT fire gold-only tag")

    -- Truncated snap missing required fields -> no false gold-only tamper tag
    local sum_trunc = telemetry.build_summary(make_desync_report({
        match = { level_idx = 66, level_name = "L66", desync = { tick = 9900, local_snap = "tick=9900 gold=415", remote_snap = "tick=9900 gold=1189" } },
    }))
    check(sum_trunc.desync_first_sub == "econ" and to_tag_set(sum_trunc.tags).DESYNC_GOLD_ONLY_SUSPECT_MEM_EDIT ~= true,
        "TC2e: truncated snaps without full entity/rng fields do NOT falsely fire gold-only tag")
end

-- ============================================================================
-- Test Case 3: remote_sub present with { econ = ... } where ONLY gold differs
-- Plus g1/g2-only divergence, non-econ sub guard, and live player hint
-- ============================================================================
do
    local sum_with_sub = telemetry.build_summary(make_desync_report({
        match = {
            level_idx = 66,
            level_name = "L66",
            desync = {
                tick = 9900,
                local_hash = "9FBADC97",
                remote_hash = "1234ABCD",
                local_snap = L66_LOCAL_SNAP .. " g1=200 g2=215",
                remote_snap = L66_REMOTE_GOLD_SNAP .. " g1=974 g2=215",
                local_sub = { econ = "11111111", hero = "22222222", tower = "33333333", ally = "44444444", enemy = "55555555", proj = "66666666" },
                remote_sub = { econ = "99999999", hero = "22222222", tower = "33333333", ally = "44444444", enemy = "55555555", proj = "66666666" },
            },
        },
    }))
    local tags_sub = to_tag_set(sum_with_sub.tags)
    check(sum_with_sub.desync_first_sub == "econ" and sum_with_sub.fingerprint == "DESYNC:L66:econ",
        "TC3: remote_sub with econ diff classifies as DESYNC:L66:econ")
    check(tags_sub.DESYNC_GOLD_ONLY_SUSPECT_MEM_EDIT == true,
        "TC3: gold-only tamper tag fires when remote_sub={econ=...} is present")
    check(type(sum_with_sub.player_hint) == "string" and sum_with_sub.player_hint:find("修改器", 1, true) ~= nil,
        "TC3: player_hint mentions 修改器 when remote_sub is present")

    -- Partial remote_sub = { econ = ... }
    local sum_partial = telemetry.build_summary(make_desync_report({
        match = {
            level_idx = 66,
            level_name = "L66",
            desync = {
                tick = 9900,
                local_snap = L66_LOCAL_SNAP,
                remote_snap = L66_REMOTE_GOLD_SNAP,
                local_sub = { econ = "11111111" },
                remote_sub = { econ = "99999999" },
            },
        },
    }))
    check(to_tag_set(sum_partial.tags).DESYNC_GOLD_ONLY_SUSPECT_MEM_EDIT == true,
        "TC3b: partial remote_sub={econ=...} fires gold-only tamper tag")

    -- g1/g2 differ even when total gold happens to match
    local sum_g1g2 = telemetry.build_summary(make_desync_report({
        match = {
            level_idx = 66,
            level_name = "L66",
            desync = {
                tick = 9900,
                local_snap = L66_LOCAL_SNAP .. " g1=200 g2=215",
                remote_snap = "tick=9900 hash=ABCD1234 gold=415 lives=20 wave=0 ents=24 tracked=20 E=0 S=2 T=18 B=0 H=2 hp=59800 rng=245 rng_s=7AA10DD7 g1=300 g2=115",
                remote_sub = nil,
            },
        },
    }))
    check(sum_g1g2.desync_first_sub == "econ" and to_tag_set(sum_g1g2.tags).DESYNC_GOLD_ONLY_SUSPECT_MEM_EDIT == true,
        "TC3c: g1/g2-only divergence with same total gold fires DESYNC_GOLD_ONLY_SUSPECT_MEM_EDIT")

    -- Non-econ subsystem (e.g. enemy) also diverged -> MUST NOT fire gold-only tag
    local sum_enemy = telemetry.build_summary(make_desync_report({
        match = {
            level_idx = 66,
            level_name = "L66",
            desync = {
                tick = 9900,
                local_snap = L66_LOCAL_SNAP,
                remote_snap = L66_REMOTE_GOLD_SNAP,
                local_sub = { econ = "11111111", enemy = "55555555" },
                remote_sub = { econ = "99999999", enemy = "EEEEEEEE" },
            },
        },
    }))
    check(to_tag_set(sum_enemy.tags).DESYNC_GOLD_ONLY_SUSPECT_MEM_EDIT ~= true,
        "TC3d: non-econ sub diff (enemy) suppresses gold-only tamper false positive")

    -- get_live_player_hint surfaces gold-only tamper hint in Report Modal
    local live_st = telemetry.new_state()
    for _ = 1, 10 do telemetry.record_rtt(live_st, 260) end
    local live_hint = telemetry.get_live_player_hint(live_st, {
        lobby = { peer_mod_ver = proto.MOD_VERSION },
        lockstep = { input_delay_turns = 2, turn_ticks = 3 },
        diagnostics = {
            active_match = {
                desync = {
                    tick = 9900,
                    local_snap = L66_LOCAL_SNAP,
                    remote_snap = L66_REMOTE_GOLD_SNAP,
                },
            },
        },
    }, { status = "clean" })
    check(type(live_hint) == "string" and live_hint:find("修改器", 1, true) ~= nil and live_hint:find("金币", 1, true) ~= nil,
        "TC3e: get_live_player_hint surfaces gold-only tamper hint above jitter (" .. tostring(live_hint) .. ")")
end

-- ============================================================================
-- Test Case 4: state_hash.compute() wire compatibility + g1/g2 format_line
-- ============================================================================
do
    -- Independent reference v2.6.5 FNV-1a calculation for empty-entities store + active coop
    local bxor, band, lshift, rshift, tobit = bit.bxor, bit.band, bit.lshift, bit.rshift, bit.tobit
    local function ref_fnv_int(h, n)
        local v = tobit(math.floor((n or 0) + 0.5))
        for shift = 0, 24, 8 do
            local x = bxor(h, band(rshift(v, shift), 0xff))
            h = tobit(lshift(x, 24) + lshift(x, 8) + x * 147)
        end
        return h
    end
    local function ref_hex32(h)
        local u = tobit(h)
        if u < 0 then u = u + 4294967296 end
        return string.format("%08X", u)
    end

    local store = {
        tick = 9900,
        player_gold = 200,
        lives = 20,
        wave_group_number = 0,
        entities = {},
    }
    local mock_prng = {
        get_sim_calls = function() return 245 end,
        get_sim_state_u32 = function() return 0x7AA10DD7 end,
    }
    local mock_coop = {
        active = true,
        econ_mode = "independent",
        gold = { [1] = 200, [2] = 215 },
        is_active = function(self) return self.active end,
        get_player_gold = function(self, pid) return self.gold[pid] or 0 end,
        get_canonical_gold = function(self) return (self.gold[1] or 0) + (self.gold[2] or 0) end,
    }

    local snap_coop = state_hash.compute(store, mock_prng, mock_coop)
    -- Expected v2.6.5 wire hash: tick, canonical_gold, g1, g2, lives, wave, sim_ent_count(0), rng_calls, rng_state
    local exp_h = tobit(0x811c9dc5)
    for _, v in ipairs({ 9900, 415, 200, 215, 20, 0, 0, 245, 0x7AA10DD7 }) do
        exp_h = ref_fnv_int(exp_h, v)
    end
    local exp_hex = ref_hex32(exp_h)

    check(snap_coop.hash == exp_hex, "TC4: coop snap.hash is 100% bit-exact with v2.6.5 wire hash (" .. tostring(snap_coop.hash) .. " vs " .. exp_hex .. ")")
    check(snap_coop.sub.econ == exp_hex, "TC4: coop snap.sub.econ is 100% bit-exact with v2.6.5 wire hash")
    check(snap_coop.gold == 415 and snap_coop.g1 == 200 and snap_coop.g2 == 215,
        "TC4: snap records canonical gold=415 and per-player g1=200, g2=215")

    local line_with_g = state_hash.format_line(snap_coop)
    check(line_with_g:find("gold=415 ", 1, true) ~= nil
        and line_with_g:find(" g1=200 g2=215$", 1, false) ~= nil,
        "TC4: format_line appends g1=200 g2=215 cleanly when coop.gold is present (" .. line_with_g .. ")")

    -- Stripping g1/g2 on a shallow copy leaves prefix & hash 100% identical
    local snap_no_g = {}
    for k, v in pairs(snap_coop) do snap_no_g[k] = v end
    snap_no_g.g1, snap_no_g.g2 = nil, nil
    local line_without_g = state_hash.format_line(snap_no_g)
    check(line_with_g == (line_without_g .. " g1=200 g2=215"),
        "TC4: format_line prefix is byte-for-byte identical with/without g1/g2")
    check(snap_coop.hash == snap_no_g.hash, "TC4: snap.hash is unaffected by g1/g2 visibility")

    -- Non-coop compute omits g1/g2 cleanly and preserves v2.6.5 wire hash
    local snap_sp = state_hash.compute(store, mock_prng, nil)
    local exp_sp_h = tobit(0x811c9dc5)
    for _, v in ipairs({ 9900, 200, 20, 0, 0, 245, 0x7AA10DD7 }) do
        exp_sp_h = ref_fnv_int(exp_sp_h, v)
    end
    check(snap_sp.hash == ref_hex32(exp_sp_h), "TC4b: non-coop snap.hash matches v2.6.5 wire hash")
    check(snap_sp.g1 == nil and snap_sp.g2 == nil, "TC4b: non-coop snap leaves g1/g2 nil")
    local line_sp = state_hash.format_line(snap_sp)
    check(line_sp:find("g1=", 1, true) == nil and line_sp:find("g2=", 1, true) == nil,
        "TC4b: non-coop format_line omits g1/g2 (" .. line_sp .. ")")
end

print(string.format("VERIFY_GOLD_TAMPER_TELEMETRY: PASS=%d FAIL=%d", pass, fail))
if fail > 0 then error("suite failed: " .. tostring(fail) .. " failures") end
