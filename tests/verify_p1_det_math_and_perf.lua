-- Unit tests for KR-MP v2.7.0 P1-4, P1-5 & P2-5:
--   1. det_math.lua: Pure IEEE-754 Cody-Waite + FDLIBM sin/cos/atan/atan2 (<1e-13 across +/-1e6, +/-0, Inf/NaN)
--      & pure Lua stable sort (<=16 insertion sort, >16 re-entrant pooled merge sort, tie preservation)
--   2. hooks_cross_arch.lua + hooks_fl_env.lua + lobby_room.lua:
--      det_trig=1 handshake (LAN & Online compat), backward compat with v2.5.13, hump.vector-light rebind, -fma
--   3. hooks_perf_buckets.lua + hooks_perf.lua + hooks_perf_sys.lua + hooks.lua + prng.lua + hooks_sim.lua:
--      5+ 60Hz compact component buckets, zero-closure stateless filter_entities_iter, in-place compact_entity_ids,
--      prng active_stream fast-path, GC stepmul=280 tuning & restoration
--   4. state_hash.lua + hooks_sim.lua:
--      100% immutable main snap.hash, expanded diagnostic sub (armor/magic_armor/motion.dest/aura/spawner/damage_queue),
--      KR_MP_BISECT_WINDOW single-tick x per-system logging & error-unwind safety
-- Must use assert(), NEVER os.exit().
package.path = "client/?.lua;client/?/init.lua;" .. package.path

local bit = require("bit")
local bxor, band, lshift, rshift, tobit = bit.bxor, bit.band, bit.lshift, bit.rshift, bit.tobit

local pass = 0
local function check(cond, msg)
    assert(cond, "FAIL: " .. tostring(msg))
    pass = pass + 1
end

-- =========================================================================
-- PART 1: det_math.lua — Pure IEEE-754 Trig & Pure-Lua Stable Sort
-- =========================================================================
local det_math = require("kr_mp.det_math")

do
    local orig_sin = det_math.orig_sin
    local orig_cos = det_math.orig_cos
    local orig_atan = det_math.orig_atan
    local orig_atan2 = det_math.orig_atan2

    -- 1a. Dense sweep [-20, 20] + cardinal points + large angles (+/-1e6)
    local max_sin_err, max_cos_err = 0, 0
    for i = -2000, 2000 do
        local x = i * 0.01
        local es = math.abs(det_math.det_sin(x) - orig_sin(x))
        local ec = math.abs(det_math.det_cos(x) - orig_cos(x))
        if es > max_sin_err then max_sin_err = es end
        if ec > max_cos_err then max_cos_err = ec end
    end
    local large_angles = {
        0, -0.0, math.pi / 6, math.pi / 4, math.pi / 3, math.pi / 2, math.pi, 3 * math.pi / 2, 2 * math.pi,
        -math.pi / 2, -math.pi, 1000.12345, -1000.54321, 1e5 + 0.77, -1e5 - 0.33,
        1e6, -1e6, 1e6 + 0.123456, -1e6 - 0.987654, 999999.75, -999999.25,
    }
    for i = 1, #large_angles do
        local x = large_angles[i]
        local s = det_math.det_sin(x)
        local c = det_math.det_cos(x)
        local es = math.abs(s - orig_sin(x))
        local ec = math.abs(c - orig_cos(x))
        if es > max_sin_err then max_sin_err = es end
        if ec > max_cos_err then max_cos_err = ec end
        check(math.abs(s * s + c * c - 1.0) < 1e-13, "sin^2+cos^2 == 1 at x=" .. tostring(x))
    end
    check(max_sin_err < 1e-13, string.format("det_sin max error < 1e-13 (got %.3e)", max_sin_err))
    check(max_cos_err < 1e-13, string.format("det_cos max error < 1e-13 (got %.3e)", max_cos_err))

    -- 1b. +/-0, Inf, NaN edge cases for sin/cos
    check(det_math.det_sin(0.0) == 0.0 and (1.0 / det_math.det_sin(0.0)) > 0, "det_sin(+0.0) preserves +0.0")
    check(det_math.det_sin(-0.0) == 0.0 and (1.0 / det_math.det_sin(-0.0)) < 0, "det_sin(-0.0) preserves -0.0")
    check(det_math.det_cos(0.0) == 1.0 and det_math.det_cos(-0.0) == 1.0, "det_cos(+/-0.0) == 1.0")
    local nan = 0 / 0
    local s_nan = det_math.det_sin(nan)
    local c_nan = det_math.det_cos(nan)
    local s_inf = det_math.det_sin(math.huge)
    local c_ninf = det_math.det_cos(-math.huge)
    check(s_nan ~= s_nan and c_nan ~= c_nan, "det_sin/cos(NaN) returns NaN")
    check(s_inf ~= s_inf and c_ninf ~= c_ninf, "det_sin/cos(+/-Inf) returns NaN")

    -- 1c. det_atan & det_atan2 across all 4 quadrants, extreme magnitudes, +/-0, Inf, NaN
    local max_atan_err, max_atan2_err = 0, 0
    for i = -500, 500 do
        local t = (i / 100.0) * (i / 100.0) * (i < 0 and -1 or 1)
        local ea = math.abs(det_math.det_atan(t) - orig_atan(t))
        if ea > max_atan_err then max_atan_err = ea end
    end
    check(max_atan_err < 1e-13, string.format("det_atan max error < 1e-13 (got %.3e)", max_atan_err))

    local coords = { -1000, -17.3, -2.5, -1, -0.5, -0.001, 0.001, 0.5, 1, 2.5, 17.3, 1000 }
    for iy = 1, #coords do
        for ix = 1, #coords do
            local y, x = coords[iy], coords[ix]
            local ea2 = math.abs(det_math.det_atan2(y, x) - orig_atan2(y, x))
            if ea2 > max_atan2_err then max_atan2_err = ea2 end
        end
    end
    check(max_atan2_err < 1e-13, string.format("det_atan2 4-quadrant max error < 1e-13 (got %.3e)", max_atan2_err))

    check(det_math.det_atan2(0.0, 1.0) == 0.0, "atan2(+0, +1) == +0")
    check(math.abs(det_math.det_atan2(0.0, -1.0) - math.pi) < 1e-14, "atan2(+0, -1) == +pi")
    check(math.abs(det_math.det_atan2(-0.0, -1.0) + math.pi) < 1e-14, "atan2(-0, -1) == -pi")
    check(math.abs(det_math.det_atan2(1.0, 0.0) - math.pi / 2) < 1e-14, "atan2(+1, 0) == +pi/2")
    check(math.abs(det_math.det_atan2(-1.0, 0.0) + math.pi / 2) < 1e-14, "atan2(-1, 0) == -pi/2")
    check(det_math.det_atan2(0.0, 0.0) == 0.0 and (1.0 / det_math.det_atan2(0.0, 0.0)) > 0, "atan2(+0, +0) == +0")
    check(math.abs(det_math.det_atan2(0.0, -0.0) - math.pi) < 1e-14, "atan2(+0, -0) == +pi")
    check(math.abs(det_math.det_atan2(-0.0, -0.0) + math.pi) < 1e-14, "atan2(-0, -0) == -pi")
    check(math.abs(det_math.det_atan2(1e200, 1e200) - math.pi / 4) < 1e-14, "atan2(1e200, 1e200) avoids overflow")
    check(math.abs(det_math.det_atan2(1e-200, 1e-200) - math.pi / 4) < 1e-14, "atan2(1e-200, 1e-200) avoids underflow")
    check(math.abs(det_math.det_atan2(math.huge, math.huge) - math.pi / 4) < 1e-14, "atan2(+inf, +inf) == pi/4")
    check(math.abs(det_math.det_atan2(-math.huge, -math.huge) + 3 * math.pi / 4) < 1e-14, "atan2(-inf, -inf) == -3pi/4")
    local a2_nan = det_math.det_atan2(nan, 1.0)
    check(a2_nan ~= a2_nan, "atan2(NaN, 1) returns NaN")

    -- 1d. Pure Lua stable_sort across <=16 insertion sort & >16 pooled merge sort
    local empty_t, one_t = {}, { 42 }
    det_math.stable_sort(empty_t)
    det_math.stable_sort(one_t)
    check(#empty_t == 0 and one_t[1] == 42, "stable_sort handles n=0 and n=1")

    for _, sz in ipairs({ 2, 5, 16, 17, 32, 33, 120, 257 }) do
        local nums = {}
        for i = 1, sz do nums[i] = ((i * 37 + 13) % sz) end
        det_math.stable_sort(nums)
        for i = 2, sz do
            assert(nums[i - 1] <= nums[i], "default stable_sort failed at sz=" .. sz)
        end

        -- Stability test: elements share keys 0..4, comparator ONLY checks key (no id tie-breaker!)
        local recs = {}
        for i = 1, sz do
            recs[i] = { key = ((sz - i) % 5), id = i }
        end
        det_math.stable_sort(recs, function(a, b) return a.key < b.key end)
        for i = 2, sz do
            assert(recs[i - 1].key <= recs[i].key, "key order failed at sz=" .. sz)
            if recs[i - 1].key == recs[i].key then
                assert(recs[i - 1].id < recs[i].id, "stability violated at sz=" .. sz)
            end
        end
    end
    pass = pass + 1

    -- 1e. Re-entrant stable_sort inside comparator (nested >16 merge sort using scratch_pool!)
    local nested_ok = true
    local outer = {}
    for i = 1, 36 do outer[i] = { k = i % 4, id = i } end
    det_math.stable_sort(outer, function(a, b)
        local inner = {}
        for j = 1, 20 do inner[j] = { k = (20 - j) % 3, id = j } end
        det_math.stable_sort(inner, function(x, y) return x.k < y.k end)
        for j = 2, 20 do
            if inner[j - 1].k > inner[j].k or (inner[j - 1].k == inner[j].k and inner[j - 1].id > inner[j].id) then
                nested_ok = false
            end
        end
        return a.k < b.k
    end)
    for i = 2, 36 do
        if outer[i - 1].k > outer[i].k or (outer[i - 1].k == outer[i].k and outer[i - 1].id > outer[i].id) then
            nested_ok = false
        end
    end
    check(nested_ok, "re-entrant nested stable_sort (>16) preserves stability on both inner and outer arrays")

    -- 1f. Non-strict comparator (returns true on equality) must terminate safely without crashing
    local tricky = {}
    for i = 1, 25 do tricky[i] = 5 end
    local ok_tricky = pcall(det_math.stable_sort, tricky, function(a, b) return a <= b end)
    check(ok_tricky and #tricky == 25, "stable_sort survives non-strict comparator cleanly")
end

-- =========================================================================
-- PART 2: Stubs + hooks_cross_arch (det_trig, vector-light, -fma) + lobby_room handshake
-- =========================================================================
TICK_LENGTH = 1 / 60
REF_W, REF_H = 1024, 768
KR_FL_VERSION = "8.2.0"

package.loaded["klua.table"] = true
function table.filter(t, fn)
    local out = {}
    for k, v in pairs(t) do if fn(k, v) then out[#out + 1] = v end end
    return out
end
function table.clone(t) local o = {}; for k, v in pairs(t) do o[k] = v end; return o end
function table.deepclone(t)
    if type(t) ~= "table" then return t end
    local o = {}; for k, v in pairs(t) do o[k] = table.deepclone(v) end; return o
end

-- Realistic hump.vector-light stub caching native cos/sin/atan2 in local upvalues at load time!
local vec_orig_calls = 0
local vec_cached_cos = det_math.orig_cos
local vec_cached_sin = det_math.orig_sin
local vec_cached_atan2 = det_math.orig_atan2
local vec_cached_sqrt = math.sqrt
local mock_vector_light = {
    v = function(x, y) return { x = x or 0, y = y or 0 } end,
    rotate = function(phi, x, y)
        vec_orig_calls = vec_orig_calls + 1
        local c, s = vec_cached_cos(phi), vec_cached_sin(phi)
        return c * x - s * y, s * x + c * y
    end,
    angleTo = function(x, y, u, v)
        vec_orig_calls = vec_orig_calls + 1
        if u and v then return vec_cached_atan2(y, x) - vec_cached_atan2(v, u) end
        return vec_cached_atan2(y, x)
    end,
    fromPolar = function(a, r)
        vec_orig_calls = vec_orig_calls + 1
        return vec_cached_cos(a) * r, vec_cached_sin(a) * r
    end,
    toPolar = function(x, y)
        vec_orig_calls = vec_orig_calls + 1
        return vec_cached_atan2(y, x), vec_cached_sqrt(x * x + y * y)
    end,
}
package.loaded["hump.vector-light"] = mock_vector_light
package.loaded["klua.vector"] = mock_vector_light
package.loaded["hump.signal"] = { new = function() return setmetatable({}, { __index = { register = function() end, clear = function() end, emit = function() end, emitPattern = function() end } }) end, emit = function() end }
package.loaded["klua.macros"] = { clamp = function(a, b, v) if v < a then return a elseif v > b then return b else return v end end }
package.loaded["klua.log"] = { new = function() return { error = function() end } end }
package.loaded["sound_db"] = { queue = function() end }
package.loaded["grid_db"] = { find_waypoints = function() return {} end, waypoints_cache = {} }
package.loaded["storage"] = { load_slot = function() return {} end, save_slot = function() return true end }

local mock_E = {
    last_id = 1,
    entities = {},
    components = {
        tween = { remove = true, props = {} },
        timed = { duration = 1.0, sprite_id = 1 },
        nav_path = { pi = 1, spi = 1, ni = 1 },
        particle_system = { emit = true },
        tower = { spent = 70 },
    },
    get_template = function(self, name) return self.entities[name] end,
    create_entity = function(self, t) self.last_id = self.last_id + 1; return { id = self.last_id, template_name = tostring(t) } end,
    clone_entity = function(self, e) self.last_id = self.last_id + 1; return { id = self.last_id, template_name = e.template_name } end,
    clone_c = function(self, name) return table.deepclone(self.components[name]) end,
    add_comps = function(self, e, ...) for i = 1, select("#", ...) do local n = select(i, ...); e[n] = table.deepclone(self.components[n]) end end,
    filter = function() return {} end,
    filter_iter = function() return function() return nil end end,
}
package.loaded["entity_db"] = mock_E

local mock_sys = {
    main_script = { name = "main_script", init = function() end, on_insert_unconditional = function() end, on_remove_unconditional = function() end, on_update = function() end },
    render = { name = "render", on_insert = function() return true end, on_update = function() end, prepare_frame = function() end },
    health = { name = "health", on_update = function() end },
    timed = { name = "timed", on_update = function() end },
    goal_line = { name = "goal_line", on_update = function() end },
    tower_upgrade = { name = "tower_upgrade", on_update = function() end },
    particle_system = { name = "particle_system", on_update = function() end },
    mod_lifecycle = { on_insert = function() return true end },
}
package.loaded["systems"] = mock_sys

local mock_sim = {
    init = function(self, store) self.store = store; self.systems_on_update = {} end,
    insert_entity = function(self, e) self.store.entities[e.id] = e end,
    remove_entity = function(self, e) self.store.entities[e.id] = nil end,
    queue_insert_entity = function() end,
    queue_remove_entity = function() end,
    update = function() end,
    do_tick = function() end,
    prepare_render = function() end,
}
package.loaded["simulation"] = mock_sim

local mock_u5 = {
    is_inside_ellipse_old = function() error("should be replaced with pure IEEE-754") end,
    walk = function() end,
    find_foremost_enemy = function() return nil, {} end,
}
package.loaded["utils_5"] = mock_u5

local prng = require("kr_mp.prng")
local hooks = require("kr_mp.hooks")
local hooks_sim = require("kr_mp.hooks_sim")
local cross_arch = require("kr_mp.hooks_cross_arch")
local fl_env = require("kr_mp.hooks_fl_env")
local perf = require("kr_mp.hooks_perf")
local state_hash = require("kr_mp.state_hash")
local lobby_room = require("kr_mp.lobby_room")
local transport = require("kr_mp.transport")

local log_lines = {}
local fake_boot = { log = function(_, fmt, ...) log_lines[#log_lines + 1] = string.format(fmt, ...) end }
local fake_coop = {
    active = false,
    cfg = nil,
    is_active = function(self) return self.active end,
    get_player_gold = function() return 100 end,
    get_canonical_gold = function() return 200 end,
    on_before_sim_init = function() end,
    on_after_sim_init = function() end,
    on_tick_begin = function() end,
    on_tick_end = function() end,
    before_tower_upgrade = function() end,
    after_tower_upgrade = function() end,
    on_system_gold_delta = function() end,
}
local fake_replay = { active = false, det_trig = nil, is_active = function(self) return self.active end, is_replaying = function() return false end, is_recording = function() return false end, on_before_sim_init = function() end, on_after_sim_init = function() end, on_tick_end = function() end }
local fake_overlay = { show_toast = function() end }
local fake_lockstep = { active = false, is_active = function() return false end, is_catching_up = function() return false end, on_tick_end = function() end }

hooks:init(fake_boot, fake_replay, fake_overlay, fake_coop, fake_lockstep)
cross_arch.install(hooks)

-- 2a. ARM64 FMA disable via pcall
check(fl_env.disable_jit_fma(hooks) == true, "fl_env.disable_jit_fma succeeds safely via pcall")

-- 2b. det_trig activation / deactivation & hump.vector-light upvalue bypass
do
    -- Old peer (cfg.det_trig == nil) -> MUST NOT activate det_trig!
    fake_coop.active = true
    fake_coop.cfg = { level_idx = 101 }
    check(cross_arch.sync_det_trig(hooks) == false, "det_trig stays OFF when cfg.det_trig is absent (v2.5.13 compat)")
    check(math.sin == det_math.orig_sin and math.cos == det_math.orig_cos and math.atan2 == det_math.orig_atan2,
        "native math.sin/cos/atan2 kept when det_trig OFF")
    vec_orig_calls = 0
    mock_vector_light.rotate(0.5, 10, 0)
    check(vec_orig_calls == 1, "hump.vector-light uses orig path when det_trig OFF")

    -- Both peers support det_trig=1 -> activates det_math & bypasses hump.vector-light local cache!
    fake_coop.cfg = { level_idx = 101, det_trig = 1 }
    check(cross_arch.sync_det_trig(hooks) == true, "det_trig activates when cfg.det_trig == 1")
    check(math.sin == det_math.det_sin and math.cos == det_math.det_cos and math.atan2 == det_math.det_atan2,
        "math.sin/cos/atan2 rebound to det_math when det_trig ON")

    vec_orig_calls = 0
    local rx, ry = mock_vector_light.rotate(math.pi / 2, 10, 0)
    local ang = mock_vector_light.angleTo(0, 10)
    local fx, fy = mock_vector_light.fromPolar(0, 5)
    local pa, pr = mock_vector_light.toPolar(3, 4)
    check(vec_orig_calls == 0, "hump.vector-light rotate/angleTo/fromPolar/toPolar bypass stale local upvalues")
    check(math.abs(rx) < 1e-13 and math.abs(ry - 10) < 1e-13, "V.rotate(pi/2, 10, 0) == (0, 10)")
    check(math.abs(ang - math.pi / 2) < 1e-13, "V.angleTo(0, 10) == pi/2")
    check(math.abs(fx - 5) < 1e-13 and math.abs(fy) < 1e-13, "V.fromPolar(0, 5) == (5, 0)")
    check(math.abs(pr - 5) < 1e-13 and math.abs(pa - det_math.det_atan2(4, 3)) < 1e-14, "V.toPolar(3, 4) accurate")

    -- U.is_inside_ellipse_old replaced with pure multiplication (zero math.pow)
    check(mock_u5.is_inside_ellipse_old({ x = 10, y = 0 }, { x = 0, y = 0 }, 10, 0.7) == true, "is_inside_ellipse_old boundary true")
    check(mock_u5.is_inside_ellipse_old({ x = 11, y = 0 }, { x = 0, y = 0 }, 10, 0.7) == false, "is_inside_ellipse_old outside false")

    -- Single-player replay explicit enable
    fake_coop.active = false
    fake_coop.cfg = nil
    fake_replay.active = true
    fake_replay.det_trig = nil
    check(cross_arch.sync_det_trig(hooks) == false, "replay without det_trig keeps native libm")
    fake_replay.det_trig = 1
    check(cross_arch.sync_det_trig(hooks) == true, "replay with explicit det_trig=1 activates det_math")

    -- Exiting sync restores native math.sin/cos/atan2 cleanly via hooks:on_update
    fake_replay.active = false
    hooks:on_update(1 / 60)
    check(cross_arch.is_det_trig_active() == false and math.sin == det_math.orig_sin,
        "leaving sync restores native math.sin/cos/atan2 cleanly")
end

-- 2c. Global table.sort takeover gated on det_trig_active (v2.5.13 compat when OFF, stable_sort when ON)
do
    fake_coop.active = true
    hooks.sim_exec_depth = 1

    -- When det_trig is OFF (v2.5.13 compat), global table.sort delegates to orig_table_sort cleanly
    fake_coop.cfg = { level_idx = 101 }
    cross_arch.sync_det_trig(hooks)
    check(cross_arch.is_det_trig_active() == false, "2c: det_trig OFF before global table.sort check")
    local raw_nums = { 5, 1, 4, 2, 3 }
    table.sort(raw_nums)
    check(raw_nums[1] == 1 and raw_nums[5] == 5, "2c: global table.sort sorts cleanly via native path when det_trig OFF")

    -- When det_trig is ON, global table.sort uses pure-Lua stable_sort and preserves ascending e.id ties
    fake_coop.cfg = { level_idx = 101, det_trig = 1 }
    cross_arch.sync_det_trig(hooks)
    check(cross_arch.is_det_trig_active() == true, "2c: det_trig ON enables global stable_sort takeover")
    local arr = {}
    for i = 1, 64 do arr[i] = { hp = i % 4, id = i } end
    table.sort(arr, function(a, b) return a.hp < b.hp end)
    local stable_ok = true
    for i = 2, 64 do
        if arr[i - 1].hp > arr[i].hp or (arr[i - 1].hp == arr[i].hp and arr[i - 1].id > arr[i].id) then
            stable_ok = false
        end
    end
    check(stable_ok, "global table.sort in sim_exec_depth>0 with det_trig=1 uses stable sort and preserves ascending e.id ties")

    cross_arch.set_det_trig_active(false)
    fake_coop.cfg = nil
    hooks.sim_exec_depth = 0
    fake_coop.active = false
end

-- 2d. lobby_room.lua optional det_trig=1 handshake (LAN, Online compat, & old-peer fallback)
do
    -- Scenario A: New Host + Old Guest (never announces det_trig) -> cfg.det_trig MUST be nil!
    local sent_host = {}
    local host_lobby = {
        role = "host",
        view = "room",
        peer_connected = true,
        peer_ready = true,
        room = { level_idx = 101, towers = { 1, 2, 3 }, heroes = { 53, 54 } },
        transport = {
            is_online = function() return false end,
            is_connected = function() return true end,
            send = function(_, pkt) sent_host[#sent_host + 1] = pkt; return true end,
        },
        coop = {
            build_host_slot_snapshot = function() return {} end,
            prepare_match = function() end,
        },
        boot = fake_boot,
        overlay = fake_overlay,
        save_prefs = function() end,
        is_room_link_alive = function() return true end,
    }
    package.loaded["kr_mp.lobby_ui"] = host_lobby
    lobby_room.ensure_room_defaults(host_lobby.room)
    check(host_lobby.room.host_det_trig == 1 and host_lobby.room.det_trig == nil,
        "Host declares host_det_trig=1 but keeps negotiated det_trig=nil before guest confirms")

    lobby_room.host_start_match(host_lobby, false)
    local sm_old = sent_host[#sent_host]
    check(sm_old and sm_old.t == "START_MATCH" and sm_old.cfg.det_trig == nil,
        "Host + Old Guest produces cfg.det_trig == nil (100% backward compatible)")

    -- Scenario B: New Guest joins LAN room -> auto-announces det_trig=1 -> Host activates cfg.det_trig = 1!
    local sent_guest_lan = {}
    local guest_lan = {
        role = "client",
        view = "room",
        local_ready = true,
        last_direct_host = "127.0.0.1",
        room = { level_idx = 101, towers = { 1, 2, 3 }, heroes = { 53, 54 }, host_det_trig = 1 },
        transport = {
            is_online = function() return false end,
            is_connected = function() return true end,
            send = function(_, pkt) sent_guest_lan[#sent_guest_lan + 1] = pkt; return true end,
        },
        overlay = fake_overlay,
        is_room_link_alive = function() return true end,
    }
    package.loaded["kr_mp.lobby_ui"] = guest_lan
    lobby_room.ensure_room_defaults(guest_lan.room)
    check(#sent_guest_lan == 1 and sent_guest_lan[1].t == "SET_GUEST"
        and sent_guest_lan[1].room_patch and sent_guest_lan[1].room_patch.det_trig == 1,
        "New LAN Guest auto-announces room_patch.det_trig=1 when Host declares host_det_trig=1")

    -- Feed Guest's patch to Host
    package.loaded["kr_mp.lobby_ui"] = host_lobby
    local changed = lobby_room.apply_guest_patch(host_lobby, sent_guest_lan[1].room_patch)
    check(changed == true and host_lobby.room.guest_det_trig == 1 and host_lobby.room.det_trig == 1,
        "Host accepts guest det_trig=1 patch and marks room.det_trig=1")
    lobby_room.host_start_match(host_lobby, false)
    local sm_new = sent_host[#sent_host]
    check(sm_new and sm_new.cfg and sm_new.cfg.det_trig == 1,
        "Host + New Guest produces cfg.det_trig == 1")

    -- Scenario C: New Guest joins Online room -> announces via VOICE compat !PATCH: so Go server relays verbatim!
    local sent_guest_online = {}
    local guest_online = {
        role = "client",
        view = "room",
        online_room_code = "AB12",
        server_voice_ok = true,
        server_guest_patch_ok = true,
        room = { level_idx = 101, towers = { 1, 2, 3 }, heroes = { 53, 54 }, host_det_trig = 1 },
        transport = {
            is_online = function() return true end,
            is_connected = function() return true end,
            send = function(_, pkt) sent_guest_online[#sent_guest_online + 1] = pkt; return true end,
        },
        overlay = fake_overlay,
        is_room_link_alive = function() return true end,
    }
    package.loaded["kr_mp.lobby_ui"] = guest_online
    lobby_room.ensure_room_defaults(guest_online.room)
    check(#sent_guest_online == 1 and sent_guest_online[1].t == "VOICE" and sent_guest_online[1].l == -1,
        "New Online Guest sends det_trig=1 via VOICE compat relay")
    local kind, payload = transport.decode_compat(sent_guest_online[1])
    check(kind == "patch" and type(payload) == "table" and payload.det_trig == 1,
        "Online det_trig compat relay decodes to patch { det_trig = 1 }")

    -- Scenario D: Peer disconnects on Host -> guest_det_trig cleared so next peer starts fresh
    package.loaded["kr_mp.lobby_ui"] = host_lobby
    host_lobby.peer_connected = false
    lobby_room.ensure_room_defaults(host_lobby.room)
    check(host_lobby.room.guest_det_trig == nil and host_lobby.room.det_trig == nil,
        "Peer disconnect clears guest_det_trig & det_trig on Host room")

    -- Scenario E: Fresh Online CREATE_ROOM with role='none' & stale guest_det_trig=1 sets host_det_trig=1 & clears guest/det_trig!
    local lobby_net = require("kr_mp.lobby_net")
    local sent_online_create = {}
    local fresh_host = {
        role = "none",
        pw_input = "",
        room_public = true,
        room = { name = "Fresh", level_idx = 101, towers = { 1, 2, 3 }, heroes = { 53, 54 }, guest_det_trig = 1, det_trig = 1 },
        ensure_room_defaults = lobby_room.ensure_room_defaults,
        transport = {
            send = function(_, pkt) sent_online_create[#sent_online_create + 1] = pkt; return true end,
        },
    }
    package.loaded["kr_mp.lobby_ui"] = fresh_host
    lobby_net.send_create_online_room(fresh_host, "", true)
    local cr = sent_online_create[1]
    check(cr and cr.t == "CREATE_ROOM" and cr.room.host_det_trig == 1
        and cr.room.guest_det_trig == nil and cr.room.det_trig == nil,
        "send_create_online_room uploads host_det_trig=1 and strips stale guest_det_trig/det_trig even while role=='none'")

    -- Scenario F: LAN host_lan_room & peer_disconnected & leave_room all clear guest_det_trig / det_trig & _det_trig_announced_key
    local lan_host = {
        role = "none",
        net_tab = "lan",
        view = "home",
        room = { name = "LanFresh", level_idx = 101, towers = { 1, 2, 3 }, heroes = { 53, 54 }, guest_det_trig = 1, det_trig = 1 },
        _det_trig_announced_key = "stale",
        ensure_room_defaults = lobby_room.ensure_room_defaults,
        overlay = fake_overlay,
        clear_saved_session = function() end,
        transport = {
            host_lan = function() return true, 17777 end,
            is_port_drifted = function() return false end,
            is_online = function() return false end,
            is_connected = function() return true end,
            close = function() end,
            start_lan_scan = function() end,
        },
    }
    package.loaded["kr_mp.lobby_ui"] = lan_host
    lobby_net.host_lan_room(lan_host)
    check(lan_host.room.host_det_trig == 1 and lan_host.room.guest_det_trig == nil
        and lan_host.room.det_trig == nil and lan_host._det_trig_announced_key == nil,
        "host_lan_room initializes host_det_trig=1 and clears stale guest_det_trig/det_trig")

    lan_host.peer_connected = true
    lan_host.room.guest_det_trig = 1
    lan_host.room.det_trig = 1
    lobby_net.dispatch_transport_events(lan_host, { { type = "peer_disconnected", reason = "closed" } }, 10.0)
    check(lan_host.room.guest_det_trig == nil and lan_host.room.det_trig == nil,
        "LAN peer_disconnected in lobby clears guest_det_trig & det_trig so next v2.5.13 guest never inherits det_trig=1")

    lan_host.room.guest_det_trig = 1
    lan_host.room.det_trig = 1
    lan_host._det_trig_announced_key = "lan:xyz"
    lobby_net.leave_room(lan_host)
    check(lan_host.room.guest_det_trig == nil and lan_host.room.det_trig == nil and lan_host._det_trig_announced_key == nil,
        "leave_room clears guest_det_trig, det_trig, and _det_trig_announced_key")

    package.loaded["kr_mp.lobby_ui"] = nil
end

-- =========================================================================
-- PART 3: 5+ 60Hz Compact Buckets, Stateless filter_entities_iter, In-Place Compact, PRNG & GC
-- =========================================================================
do
    local st = {
        tick = 1,
        tick_ts = 1 / 60,
        entities = {},
        pending_inserts = {},
        pending_removals = {},
    }
    hooks.active_store = st
    hooks:reset_entity_ids()
    perf.reset(st, hooks.orig_pairs)

    local function add_ent(e)
        st.entities[e.id] = e
        hooks:add_entity_id(e.id)
        perf.on_insert(st, e)
    end
    local function rem_ent(e)
        st.entities[e.id] = nil
        perf.on_remove(st, e)
    end

    -- Populate 300 filler decals + sparse targeted entities for all 5 60Hz systems
    for i = 1, 300 do
        add_ent({ id = 1000 + i, template_name = "decal_bg_" .. i })
    end
    local e_h1 = { id = 10, health = { hp = 100, dead = false }, nav_path = { pi = 1, spi = 1, ni = 5 } }
    local e_h2 = { id = 50, health = { hp = 80, dead = false }, nav_path = { pi = 1, spi = 1, ni = 9 }, timed = { duration = 2 } }
    local e_t1 = { id = 20, timed = { duration = 1 } }
    local e_tw = { id = 30, tower = { spent = 70 } }
    local e_ps = { id = 40, particle_system = { emit = true } }
    local e_loc_ps = { id = 100000001, _kr_mp_local = true, particle_system = { emit = true }, timed = { duration = 0.5 } }

    add_ent(e_h2); add_ent(e_ps); add_ent(e_h1); add_ent(e_tw); add_ent(e_t1); add_ent(e_loc_ps)

    -- 3a. Verify zero-closure stateless iterator identity across repeated calls for ALL 5 60Hz components!
    for _, cname in ipairs({ "health", "timed", "nav_path", "tower", "particle_system" }) do
        local it1 = perf.filter_entities_iter(hooks, st.entities, cname)
        local it2 = perf.filter_entities_iter(hooks, st.entities, cname)
        check(it1 == it2, "filter_entities_iter returns zero-closure cached stateless iterator for " .. cname)
    end

    local function collect_iter(c1, c2, c3)
        local out = {}
        for id, e in perf.filter_entities_iter(hooks, st.entities, c1, c2, c3) do
            assert(e.id == id, "id mismatch in filter_entities_iter")
            out[#out + 1] = id
        end
        return table.concat(out, ",")
    end
    check(collect_iter("health") == "10,50", "health bucket iter ascending")
    check(collect_iter("timed") == "20,50,100000001", "timed bucket iter ascending (incl. local)")
    check(collect_iter("nav_path") == "10,50", "nav_path (goal_line) bucket iter ascending")
    check(collect_iter("tower") == "30", "tower (tower_upgrade) bucket iter ascending")
    check(collect_iter("particle_system") == "40,100000001", "particle_system bucket iter ascending (incl. local)")
    check(collect_iter("health", "timed") == "50", "multi-component filter_entities_iter uses smallest bucket")

    -- 3b. Nested loops over same bucket + mid-loop removal + dynamic component attachment
    local pairs_cnt = 0
    for id1 in perf.filter_entities_iter(hooks, st.entities, "timed") do
        for id2 in perf.filter_entities_iter(hooks, st.entities, "timed") do
            pairs_cnt = pairs_cnt + 1
        end
    end
    check(pairs_cnt == 9, "nested filter_entities_iter over same bucket yields 3x3=9 pairs")

    -- Dynamic E:add_comps on live entity updates bucket immediately
    local live_decal = st.entities[1005]
    mock_E:add_comps(live_decal, "nav_path")
    check(collect_iter("nav_path") == "10,50,1005", "E:add_comps dynamically attaches nav_path into compact bucket")

    -- Dynamic E:clone_c triggers lazy resync for timed bucket
    local live_decal2 = st.entities[1006]
    live_decal2.timed = mock_E:clone_c("timed")
    check(collect_iter("timed") == "20,50,1006,100000001", "E:clone_c('timed') triggers lazy resync on timed bucket")

    rem_ent(e_h1)
    check(collect_iter("health") == "50", "bucket compacts cleanly after removal")

    -- 3c. In-place hooks:compact_entity_ids reuses entity_ids, entity_id_set, AND entity_pos!
    local ref_ids = hooks.entity_ids
    local ref_set = hooks.entity_id_set
    local ref_pos = hooks.entity_pos
    st.entities[1010] = nil
    st.entities[1020] = nil
    hooks:compact_entity_ids(st.entities)
    check(hooks.entity_ids == ref_ids and hooks.entity_id_set == ref_set and hooks.entity_pos == ref_pos,
        "compact_entity_ids reuses ids, id_set, and pos tables IN-PLACE (zero rebuild)")
    check(hooks.entity_id_set[1010] == nil and hooks.entity_pos[1010] == nil,
        "compact_entity_ids clears dead keys from id_set & pos")
    check(hooks.entity_id_set[50] == true and hooks.entity_ids[hooks.entity_pos[50]] == 50,
        "compact_entity_ids keeps live pos map exact")

    -- 3d. PRNG active_stream fast-path & restore_depth
    prng:seed_sim(987654)
    prng:enter_sim()
    local r1 = math.random()
    prng:enter_visual()
    local _rv = math.random()
    prng:exit_visual()
    local r2 = math.random()
    prng:exit_sim()
    -- Replay exact same seed without visual interruption -> MUST match r1, r2 identically!
    prng:seed_sim(987654)
    prng:enter_sim()
    check(math.random() == r1 and math.random() == r2, "prng active_stream isolates sim vs vis bit-for-bit")
    local base_depth = #prng.mode_stack
    prng:enter_visual()
    prng:enter_visual()
    prng:restore_depth(base_depth)
    check(#prng.mode_stack == base_depth and prng.current_mode == "sim", "prng:restore_depth unwinds nested modes cleanly")
    prng:exit_sim()

    -- 3e. GC stepmul=280 combat tuning & clean restoration
    local orig_mul = collectgarbage("setstepmul", 100)
    collectgarbage("setstepmul", 100)
    hooks_sim.enter_combat_gc()
    local cur_mul = collectgarbage("setstepmul", hooks_sim.GC_COMBAT_STEPMUL)
    check(cur_mul == 280, "enter_combat_gc sets GC stepmul to 280 (got " .. tostring(cur_mul) .. ")")
    hooks_sim.restore_combat_gc()
    local restored_mul = collectgarbage("setstepmul", orig_mul)
    check(restored_mul == 100, "restore_combat_gc restores original stepmul=100 (got " .. tostring(restored_mul) .. ")")
end

-- =========================================================================
-- PART 4: state_hash Main Hash Immutability + Sub Expansion + KR_MP_BISECT_WINDOW
-- =========================================================================
do
    -- Exact v2.5.13 reference main-hash algorithm to PROVE zero byte drift!
    local function ref_fnv_u8(h, b)
        local x = bxor(h, band(b, 0xff))
        return tobit(lshift(x, 24) + lshift(x, 8) + x * 147)
    end
    local function ref_fnv_int(h, n)
        local v = tobit(math.floor((n or 0) + 0.5))
        h = ref_fnv_u8(h, band(v, 0xff))
        h = ref_fnv_u8(h, band(rshift(v, 8), 0xff))
        h = ref_fnv_u8(h, band(rshift(v, 16), 0xff))
        return ref_fnv_u8(h, band(rshift(v, 24), 0xff))
    end
    local function ref_fnv_str(h, s)
        if not s then return ref_fnv_u8(h, 0) end
        for i = 1, #s do h = ref_fnv_u8(h, s:byte(i)) end
        return ref_fnv_u8(h, 0xff)
    end
    local function ref_q100(v) return (v and v == v) and math.floor(v * 100 + 0.5) or 0 end
    local function ref_main_hash(st, p)
        local h = tobit(0x811c9dc5)
        local ids = {}
        local sim_cnt = 0
        for id, e in pairs(st.entities) do
            if type(id) == "number" and id < 100000000 and e and not e._kr_mp_local then
                local is_c = e.enemy or e.soldier or e.hero or e.tower or e.bullet or e.modifier or e.health
                if is_c or not e.particle_system then sim_cnt = sim_cnt + 1 end
                if is_c then ids[#ids + 1] = id end
            end
        end
        det_math.orig_table_sort(ids)
        h = ref_fnv_int(h, st.tick)
        h = ref_fnv_int(h, math.floor((st.player_gold or 0) + 0.5))
        h = ref_fnv_int(h, st.lives or 0)
        h = ref_fnv_int(h, st.wave_group_number or 0)
        h = ref_fnv_int(h, sim_cnt)
        h = ref_fnv_int(h, p:get_sim_calls())
        h = ref_fnv_int(h, p:get_sim_state_u32())
        for _, id in ipairs(ids) do
            local e = st.entities[id]
            h = ref_fnv_int(h, id)
            h = ref_fnv_str(h, e.template_name)
            if e.pos then h = ref_fnv_int(ref_fnv_int(h, ref_q100(e.pos.x)), ref_q100(e.pos.y)) end
            if e.health then h = ref_fnv_u8(ref_fnv_int(h, ref_q100(e.health.hp)), e.health.dead and 1 or 0) end
            if e.nav_path then h = ref_fnv_int(ref_fnv_int(ref_fnv_int(h, e.nav_path.pi or 0), e.nav_path.spi or 0), e.nav_path.ni or 0) end
            if e.tower then
                h = ref_fnv_int(h, e.tower.spent or 0)
                if e._mp_owner then h = ref_fnv_u8(h, e._mp_owner) end
                if e.tower.holder_id then h = ref_fnv_str(h, tostring(e.tower.holder_id)) end
            end
            if e.hero then h = ref_fnv_int(ref_fnv_int(h, e.hero.xp or 0), e.hero.level or 0) end
        end
        local u = tobit(h)
        if u < 0 then u = u + 4294967296 end
        return string.format("%08X", u)
    end

    local mock_prng = { get_sim_calls = function() return 123 end, get_sim_state_u32 = function() return 0xDEADBEEF end }
    local function make_rich_store()
        return {
            tick = 60,
            player_gold = 350,
            lives = 20,
            wave_group_number = 2,
            damage_queue = { { target_id = 10, value = 25.5, damage_type = 1 } },
            entities = {
                [1] = { id = 1, template_name = "hero_vesper", hero = { xp = 200, level = 3 }, pos = { x = 100, y = 200 }, health = { hp = 400, dead = false, armor = 0.2, magic_armor = 0.1 }, motion = { dest = { x = 120, y = 200 } } },
                [10] = { id = 10, template_name = "enemy_orc", enemy = {}, pos = { x = 300, y = 250 }, health = { hp = 150, dead = false, armor = 0.3, magic_armor = 0.0 }, nav_path = { pi = 1, spi = 1, ni = 12 }, motion = { dest = { x = 310, y = 250 } } },
                [20] = { id = 20, template_name = "aura_poison_cloud", aura = { source_id = 1 }, pos = { x = 280, y = 240 } },
                [21] = { id = 21, template_name = "spawner_graveyard", spawner = { count = 4 }, pos = { x = 500, y = 300 } },
            },
        }
    end

    local st_base = make_rich_store()
    hooks.active_store = nil -- fallback path
    local snap_slow = state_hash.compute(st_base, mock_prng, nil)
    local ref_hex = ref_main_hash(st_base, mock_prng)
    check(snap_slow.hash == ref_hex, "main snap.hash is 100% BIT-EXACT identical to v2.5.13 reference (" .. snap_slow.hash .. " vs " .. ref_hex .. ")")

    -- Fast path (hooks.entity_ids) vs fallback path parity for BOTH snap.hash AND all 6 sub keys
    hooks:reset_entity_ids(st_base.entities)
    hooks.active_store = st_base
    local snap_fast = state_hash.compute(st_base, mock_prng, nil)
    check(snap_fast.hash == snap_slow.hash, "state_hash fast path matches fallback main hash")
    check(#state_hash.diff_sub(snap_fast.sub, snap_slow.sub) == 0, "state_hash fast path matches fallback on ALL 6 sub keys")

    -- Mutate enemy armor -> main hash UNCHANGED, ONLY sub.enemy changes!
    local st_arm = make_rich_store()
    st_arm.entities[10].health.armor = 0.6
    hooks.active_store = nil
    local snap_arm = state_hash.compute(st_arm, mock_prng, nil)
    check(snap_arm.hash == snap_slow.hash, "armor mutation does NOT alter v2.5.13 main snap.hash")
    local diff_arm = state_hash.diff_sub(snap_slow.sub, snap_arm.sub)
    check(#diff_arm == 1 and diff_arm[1] == "enemy", "armor mutation diverges ONLY sub.enemy")

    -- Mutate enemy motion.dest -> main hash UNCHANGED, ONLY sub.enemy changes!
    local st_dest = make_rich_store()
    st_dest.entities[10].motion.dest.x = 325
    local snap_dest = state_hash.compute(st_dest, mock_prng, nil)
    check(snap_dest.hash == snap_slow.hash, "motion.dest mutation does NOT alter main snap.hash")
    local diff_dest = state_hash.diff_sub(snap_slow.sub, snap_dest.sub)
    check(#diff_dest == 1 and diff_dest[1] == "enemy", "motion.dest mutation diverges ONLY sub.enemy")

    -- Mutate pure aura pos -> main hash UNCHANGED, ONLY sub.proj changes!
    local st_aura = make_rich_store()
    st_aura.entities[20].pos.x = 299
    local snap_aura = state_hash.compute(st_aura, mock_prng, nil)
    check(snap_aura.hash == snap_slow.hash, "pure aura mutation does NOT alter main snap.hash")
    local diff_aura = state_hash.diff_sub(snap_slow.sub, snap_aura.sub)
    check(#diff_aura == 1 and diff_aura[1] == "proj", "pure aura mutation diverges ONLY sub.proj")

    -- Mutate pure spawner count -> main hash UNCHANGED, ONLY sub.proj changes!
    local st_sp = make_rich_store()
    st_sp.entities[21].spawner.count = 5
    local snap_sp = state_hash.compute(st_sp, mock_prng, nil)
    check(snap_sp.hash == snap_slow.hash, "pure spawner mutation does NOT alter main snap.hash")
    local diff_sp = state_hash.diff_sub(snap_slow.sub, snap_sp.sub)
    check(#diff_sp == 1 and diff_sp[1] == "proj", "pure spawner mutation diverges ONLY sub.proj")

    -- Mutate store.damage_queue -> main hash UNCHANGED, ONLY sub.proj changes!
    local st_dq = make_rich_store()
    st_dq.damage_queue[2] = { target_id = 10, value = 12, damage_type = 2 }
    local snap_dq = state_hash.compute(st_dq, mock_prng, nil)
    check(snap_dq.hash == snap_slow.hash, "damage_queue mutation does NOT alter main snap.hash")
    local diff_dq = state_hash.diff_sub(snap_slow.sub, snap_dq.sub)
    check(#diff_dq == 1 and diff_dq[1] == "proj", "damage_queue mutation diverges ONLY sub.proj")

    -- 4b. KR_MP_BISECT_WINDOW single-tick x per-system logging & zero-overhead outside window
    log_lines = {}
    local b_store = {
        tick = 8,
        tick_ts = 8 / 60,
        player_gold = 100,
        lives = 20,
        wave_group_number = 1,
        entities = {
            [1] = { id = 1, template_name = "enemy_orc", enemy = {}, pos = { x = 50, y = 50 }, health = { hp = 100, dead = false } },
        },
        pending_inserts = {},
        pending_removals = {},
    }
    hooks.active_store = b_store
    hooks:reset_entity_ids(b_store.entities)
    local b_sim = {
        store = b_store,
        systems_on_update = {
            { name = "health", on_update = function() b_store.entities[1].health.hp = b_store.entities[1].health.hp - 5 end },
            { name = "particle_system", on_update = function() end },
        },
        systems_on_update_count = 2,
    }
    hooks_sim.set_bisect_window("10:11")

    -- Tick 9 (before window) -> 0 [BISECT] lines
    hooks_sim._run_do_tick_body(hooks, b_sim, b_store)
    check(#log_lines == 0, "KR_MP_BISECT_WINDOW emits ZERO logs before start tick")

    -- Tick 10 & 11 (inside window) -> flush + 2 systems + BISECT_ENTS = 4 lines per tick
    hooks_sim._run_do_tick_body(hooks, b_sim, b_store)
    hooks_sim._run_do_tick_body(hooks, b_sim, b_store)
    check(#log_lines == 8, "KR_MP_BISECT_WINDOW emits 4 lines/tick x 2 ticks = 8 lines (got " .. #log_lines .. ")")
    check(log_lines[1]:find("%[BISECT%] tick=10 step=0 sys=flush") ~= nil, "bisect step=0 flush logged")
    check(log_lines[2]:find("%[BISECT%] tick=10 step=1 sys=health") ~= nil, "bisect step=1 health logged")
    check(log_lines[3]:find("%[BISECT%] tick=10 step=2 sys=particle_system") ~= nil, "bisect step=2 particle_system logged")
    check(log_lines[4]:find("%[BISECT_ENTS%] tick=10") ~= nil, "bisect entity digest logged")

    -- Tick 12 (after window) -> 0 extra lines
    hooks_sim._run_do_tick_body(hooks, b_sim, b_store)
    check(#log_lines == 8, "KR_MP_BISECT_WINDOW emits ZERO logs after end tick")
    hooks_sim.set_bisect_window("")

    -- 4c. Visual system crash & stable_sort comparator crash inside sim:do_tick cleanly unwind stacks & scratch_depth!
    local err_store = {
        tick = 1, tick_ts = 1 / 60, player_gold = 0, lives = 20, entities = {},
        pending_inserts = {}, pending_removals = {},
    }
    mock_sim.store = err_store
    mock_sim.systems_on_update = {
        { name = "particle_system", on_update = function() error("boom_vis") end },
    }
    mock_sim.systems_on_update_count = 1
    hooks.local_entity_depth = 0
    local pre_prng_depth = #prng.mode_stack
    local ok_boom, err_boom = pcall(mock_sim.do_tick, mock_sim)
    check(not ok_boom and tostring(err_boom):find("boom_vis", 1, true) ~= nil, "visual system error propagates cleanly")
    check(hooks.local_entity_depth == 0 and #prng.mode_stack == pre_prng_depth and hooks.sim_exec_depth == 0,
        "do_tick unwinds local_entity_depth, prng stack, and sim_exec_depth cleanly on visual system error")

    -- Comparator crash inside merge_sort (>16 elements) inside sim:do_tick unwinds det_math scratch_depth to 0!
    local boom_arr = {}
    for i = 1, 32 do boom_arr[i] = 33 - i end
    mock_sim.systems_on_update = {
        {
            name = "health",
            on_update = function()
                local calls = 0
                det_math.stable_sort(boom_arr, function(a, b)
                    calls = calls + 1
                    if calls > 25 then error("boom_cmp") end
                    return a < b
                end)
            end,
        },
    }
    local ok_cmp, err_cmp = pcall(mock_sim.do_tick, mock_sim)
    check(not ok_cmp and tostring(err_cmp):find("boom_cmp", 1, true) ~= nil, "stable_sort comparator error propagates")
    check(det_math.get_scratch_depth() == 0, "do_tick error unwind resets det_math.scratch_depth to 0 cleanly")
end

print(string.format("verify_p1_det_math_and_perf: %d passed, 0 failed", pass))
