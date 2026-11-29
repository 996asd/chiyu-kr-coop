-- Unit tests for KR-MP v2.5.4 system-level perf accelerators:
--   * hooks_perf_sys.lua (fast_deepclone, E:clone_c/add_comps, SSO zero-GC pool, tween cache/update, anim/render cache)
--   * hooks_perf.lua (auras_by_source, units possession safety, towers, component buckets & E:filter/filter_iter)
--   * state_hash.lua (bit-exact FNV-1a prime math, fast entity_ids path, build_diag_summary exact parity)
-- Must use assert(), NEVER os.exit().
package.path = "client/?.lua;client/?/init.lua;" .. package.path

local bit = require("bit")
local bxor, band, rshift, tobit = bit.bxor, bit.band, bit.rshift, bit.tobit

local pass = 0
local function check(cond, msg)
    assert(cond, "FAIL: " .. tostring(msg))
    pass = pass + 1
end

-- Stubs for FL 8.2.0 modules
package.loaded["klua.macros"] = {
    clamp = function(a, b, v)
        if v < a then return a end
        if v > b then return b end
        return v
    end,
}
package.loaded["klua.vector"] = {
    v = function(x, y) return { x = x, y = y } end,
}
package.loaded["klua.table"] = true
function table.filter(t, fn)
    local out = {}
    for k, v in pairs(t) do
        if fn(k, v) then out[#out + 1] = v end
    end
    return out
end
function table.clone(t)
    local out = {}
    for k, v in pairs(t) do out[k] = v end
    return out
end
function table.deepclone(t)
    if type(t) ~= "table" then return t end
    local out = {}
    for k, v in pairs(t) do out[k] = table.deepclone(v) end
    return out
end

local removed_queue = {}
local hidden_calls, shown_calls = {}, {}
package.loaded["simulation"] = {
    queue_remove_entity = function(_, e) removed_queue[#removed_queue + 1] = e end,
}
package.loaded["hump.signal"] = { emit = function() end }
package.loaded["grid_db"] = {}

local mock_E = {
    last_id = 1,
    entities = {
        enemy_orc = { template_name = "enemy_orc", pos = { x = 10, y = 20 }, tags = { "a", "b" } },
    },
    components = {
        tween = { remove = true, disabled = false, props = {} },
        count_group = { name = "g" },
    },
    create_entity = function() error("stale orig create_entity should be bypassed") end,
    clone_entity = function() error("stale orig clone_entity should be bypassed") end,
    clone_c = function() error("stale orig clone_c should be bypassed") end,
    add_comps = function() error("stale orig add_comps should be bypassed") end,
    filter = function() return {} end,
    filter_iter = function() return function() return nil end end,
}
package.loaded["entity_db"] = mock_E

local mock_SSO = {
    bb_mode = true,
    bb_step = 128,
    bb_grids = {},
    persistent_lists = { alive_enemies = {}, graveyards = {}, modifiers = {} },
    reset_p_lists = function(self) self.persistent_lists = { alive_enemies = {}, graveyards = {}, modifiers = {} } end,
    reset = function() error("orig SSO:reset should be replaced") end,
    create = function() error("orig SSO:create should be replaced") end,
    insert = function() error("orig SSO:insert should be replaced") end,
    filter = function() error("orig SSO:filter should be replaced") end,
}
package.loaded["klove.sso"] = mock_SSO

local orig_fni_calls = 0
local mock_A = {
    fps = 30,
    tick_length = 1 / 30,
    db = {
        orc_walk = { prefix = "orc_walk", frames = { 1, 2, 3, 4 } },
        orc_walk_ice = { prefix = "orc_ice", frames = { 10, 11 } },
        orc_idle = { prefix = "orc_idle", from = 1, to = 3 }, -- no .frames yet
    },
    fni = function(self, a, time_offset, loop, fps, tick_length)
        orig_fni_calls = orig_fni_calls + 1
        if not a.frames then
            a.frames = {}
            for i = a.from, a.to do a.frames[#a.frames + 1] = i end
        end
        local len = #a.frames
        local afps = fps or self.fps
        local atl = tick_length or self.tick_length
        local eps = 1e-09
        local elapsed = math.ceil(time_offset * afps + eps)
        local next_e = math.ceil((time_offset + atl) * afps + eps)
        local runs = math.max(0, math.floor((next_e - 1) / len))
        local idx = loop and (math.floor(time_offset * afps + eps) % len + 1) or math.max(1, math.min(len, elapsed))
        return string.format("%s_%04i", a.prefix, a.frames[idx]), runs, idx
    end,
    fn = function(self, name, to, loop, fps)
        local a = self.db[name]
        if not a then return nil end
        return self:fni(a, to, loop, fps)
    end,
}
package.loaded["animation_db"] = mock_A

local mock_U = {
    frandom = function(a, b) return (a + b) * 0.5 end,
    sprites_hide = function(e, _, _, keep) hidden_calls[#hidden_calls + 1] = { e = e, keep = keep } end,
    sprites_show = function(e, _, _, restore) shown_calls[#shown_calls + 1] = { e = e, restore = restore } end,
    find_towers_in_range = function(entities)
        local out = {}
        for _, v in pairs(entities) do
            if v.tower then out[#out + 1] = v.id end
        end
        return out
    end,
    find_soldiers_in_range = function(entities)
        local out = {}
        for _, v in pairs(entities) do
            if v.soldier then out[#out + 1] = v.id end
        end
        return out
    end,
    find_enemies_in_paths = function(entities)
        local out = {}
        for _, v in pairs(entities) do
            if v.enemy then out[#out + 1] = v.id end
        end
        return out
    end,
    find_first_target = function(entities)
        for _, v in pairs(entities) do
            if v.health and v.vis then return v end
        end
        return nil
    end,
}
package.loaded["utils"] = mock_U

local orig_su_aura_calls = 0
local mock_SU = {
    remove_auras = function() orig_su_aura_calls = orig_su_aura_calls + 1 end,
    hide_auras = function() orig_su_aura_calls = orig_su_aura_calls + 1 end,
    show_auras = function() orig_su_aura_calls = orig_su_aura_calls + 1 end,
}
package.loaded["script_utils"] = mock_SU

local orig_sys_calls = 0
local mock_sys = {
    sso = { on_update = function() orig_sys_calls = orig_sys_calls + 1 end },
    tween = {
        on_insert = function() orig_sys_calls = orig_sys_calls + 1; return true end,
        on_update = function() orig_sys_calls = orig_sys_calls + 1 end,
    },
    render = {
        on_update = function() orig_sys_calls = orig_sys_calls + 1 end,
    },
    mod_lifecycle = { on_insert = function() return true end },
}

local hooks = require("kr_mp.hooks")
local perf = require("kr_mp.hooks_perf")
local perf_sys = require("kr_mp.hooks_perf_sys")
local state_hash = require("kr_mp.state_hash")

-- Install perf_sys + perf
perf_sys.install_sso_core(hooks)
perf.install_core(hooks)
perf.install_sim(hooks, mock_sys)

-- 1. Test fast_deepclone independence & E:clone_c / E:add_comps bypass + tween resync trigger
do
    local src = { a = 1, b = "hi", c = { x = 10, nested = { 1, 2, 3 } } }
    local cl = perf.fast_deepclone(src)
    check(cl ~= src and cl.c ~= src.c and cl.c.nested ~= src.c.nested, "fast_deepclone deep copies nested tables")
    cl.c.x = 999
    cl.c.nested[2] = 42
    check(src.c.x == 10 and src.c.nested[2] == 2, "fast_deepclone mutations do not leak to source")

    local st = { tick_ts = 10.0, entities = {}, pending_inserts = {}, visible_coords = { left = 0, bottom = 0, right = 1024, top = 768 } }
    hooks.active_store = st
    hooks:reset_entity_ids()
    perf.reset(st, pairs)

    local tw_c = mock_E:clone_c("tween")
    check(type(tw_c) == "table" and tw_c ~= mock_E.components.tween, "E:clone_c bypasses stale copy and clones fresh table")
    check(st._kr_mp_tween_scan_needed == true, "E:clone_c('tween') marks _kr_mp_tween_scan_needed")
    st._kr_mp_tween_scan_needed = false

    local dummy = {}
    mock_E:add_comps(dummy, "count_group", "tween")
    check(dummy.count_group.name == "g" and dummy.tween.remove == true, "E:add_comps clones all components")
    check(st._kr_mp_tween_scan_needed == true, "E:add_comps('tween') marks _kr_mp_tween_scan_needed")
end

-- 2. Test auras_by_source, possession-safe units, towers, component buckets & dynamic tween resync
do
    local st = {
        tick = 30,
        tick_ts = 2.0,
        entities = {},
        pending_inserts = {},
        visible_coords = { left = 0, bottom = 0, right = 1024, top = 768 },
    }
    hooks.active_store = st
    hooks:reset_entity_ids()
    perf.reset(st, pairs)

    local function add_ent(e)
        st.entities[e.id] = e
        hooks:add_entity_id(e.id)
        perf.on_insert(st, e)
    end
    local function rem_ent(e)
        st.entities[e.id] = nil
        perf.on_remove(st, e)
    end

    local e_enemy = { id = 10, template_name = "enemy_orc", enemy = {}, health = { hp = 100, dead = false }, vis = { flags = 0, bans = 0 }, pos = { x = 200, y = 300 }, render = { sprites = {} } }
    local e_tower = { id = 20, template_name = "tower_archer_1", tower = { spent = 70 }, pos = { x = 100, y = 100 }, render = { sprites = {} } }
    local e_crystal = { id = 25, template_name = "destructible_crystal", health = { hp = 50, dead = false }, vis = { flags = 0, bans = 0 }, pos = { x = 300, y = 300 } }
    local e_aura1 = { id = 30, template_name = "aura_hero", aura = { track_source = true, source_id = 10 } }
    local e_aura_str = { id = 31, template_name = "custom_hero", aura = "string_aura_ref" } -- must NOT crash!
    local e_local = { id = 100000001, _kr_mp_local = true, template_name = "decal_preview", render = { sprites = {} }, timed = {} }

    add_ent(e_tower)
    add_ent(e_enemy)
    add_ent(e_crystal)
    add_ent(e_aura1)
    add_ent(e_aura_str)
    add_ent(e_local)

    -- Towers & enemies in ascending id order
    local tws = mock_U.find_towers_in_range(st.entities)
    check(#tws == 1 and tws[1] == 20, "find_towers_in_range uses compact towers bucket")
    local pe = mock_U.find_enemies_in_paths(st.entities)
    check(#pe == 1 and pe[1] == 10, "find_enemies_in_paths uses compact enemies bucket")

    -- Possession safety: enemy dynamically becomes soldier (target.soldier = {}; target.enemy = nil)
    e_enemy.soldier = {}
    e_enemy.enemy = nil
    local sols = mock_U.find_soldiers_in_range(st.entities)
    check(#sols == 1 and sols[1] == 10, "possessed enemy is found via possession-safe units bucket")
    e_enemy.enemy = {}
    e_enemy.soldier = nil

    -- Destructible target without enemy/soldier found via health bucket
    local ft = mock_U.find_first_target(st.entities)
    check(ft == e_enemy, "find_first_target picks lowest id health entity")
    e_enemy.health.dead = true
    rem_ent(e_enemy)
    local ft2 = mock_U.find_first_target(st.entities)
    check(ft2 == e_crystal, "find_first_target still finds non-unit destructible via comp.health")
    add_ent(e_enemy)
    e_enemy.health.dead = false

    -- O(1) SU.remove_auras / hide_auras / show_auras
    removed_queue, hidden_calls, shown_calls = {}, {}, {}
    mock_SU.remove_auras(st, e_enemy)
    mock_SU.hide_auras(st, e_enemy, true)
    mock_SU.show_auras(st, e_enemy, true)
    check(#removed_queue == 1 and removed_queue[1] == e_aura1, "SU.remove_auras O(1) fast-path")
    check(#hidden_calls == 1 and hidden_calls[1].e == e_aura1, "SU.hide_auras O(1) fast-path")
    check(#shown_calls == 1 and shown_calls[1].e == e_aura1, "SU.show_auras O(1) fast-path")
    check(orig_su_aura_calls == 0, "SU.* aura helpers never fell back to full scan")

    -- Component buckets include local UI preview entities in ascending id order!
    local rend_bucket = perf.get_comp_bucket(st, "render")
    local rend_ids = {}
    for i = 1, #rend_bucket do rend_ids[i] = rend_bucket[i].id end
    check(table.concat(rend_ids, ",") == "10,20,100000001", "comp.render includes sim + local UI entities sorted")

    local f_rend = perf.filter_entities(hooks, st.entities, "render")
    check(#f_rend == 3 and f_rend[3].id == 100000001, "E:filter uses comp.render including local entity")
    local f_timed = perf.filter_entities(hooks, st.entities, "timed")
    check(#f_timed == 1 and f_timed[1].id == 100000001, "E:filter falls back cleanly for non-bucketed component")

    -- Dynamic tween attachment (simulating SU.fade_out_entity) triggers lazy resync on next tick
    e_enemy.tween = mock_E:clone_c("tween")
    e_enemy.tween.ts = 1.0
    e_enemy.render.sprites[1] = { alpha = 255, ts = 1.0 }
    e_enemy.tween.props = {
        { name = "alpha", sprite_id = 1, keys = { { 0, 255 }, { 2, 55 } } },
    }
    mock_sys.tween:on_update(1 / 30, st.tick_ts, st)
    check(math.abs(e_enemy.render.sprites[1].alpha - 155) < 1e-6, "dynamic tween resynced and interpolated alpha=155")
    check(st._kr_mp_tween_scan_needed == false, "tween resync cleared dirty flag after scanning once")

    -- Tween on_insert expression compilation caching
    local e_tw2 = {
        id = 40,
        scale_val = 2.5,
        tween = {
            props = {
                { name = "alpha", sprite_id = { 1 }, keys = { { 0, "this.scale_val * 10" }, { 1, "store.tick_ts + 5" } } },
            },
        },
        render = { sprites = { { alpha = 0, ts = 2.0 } } },
    }
    mock_sys.tween:on_insert(e_tw2, st)
    check(e_tw2.tween.props[1].keys[1][2] == 25 and e_tw2.tween.props[1].keys[2][2] == 7.0,
        "tween:on_insert evaluates string expressions with cached chunk")
    local e_tw3 = {
        id = 41,
        scale_val = 4.0,
        tween = {
            props = {
                { name = "alpha", sprite_id = 1, keys = { { 0, "this.scale_val * 10" }, { 1, "store.tick_ts + 5" } } },
            },
        },
    }
    mock_sys.tween:on_insert(e_tw3, st)
    check(e_tw3.tween.props[1].keys[1][2] == 40, "cached tween chunk isolates `this` per entity cleanly")

    -- Zero-GC SSO grid reuse: same cell table reused across ticks & no stale ghosts
    mock_sys.sso:on_update(1 / 30, st.tick_ts, st)
    local out1 = {}
    mock_SSO:filter(out1, "targets", 200, 300, 200)
    check(#out1 == 2, "SSO:filter finds both health+vis+pos entities (enemy + crystal)")
    local grid_ref = mock_SSO.bb_grids["targets"]
    local ix = math.ceil((200 - 0) / 128)
    local iy = math.ceil((300 - 0) / 128)
    local cell_ref = grid_ref.grid[ix][iy]
    check(type(cell_ref) == "table" and #cell_ref == 1, "SSO cell populated cleanly")

    -- Move enemy far away and run next tick: same grid & cell table reused, old cell cleared!
    e_enemy.pos.x = 900
    mock_sys.sso:on_update(1 / 30, st.tick_ts + 0.033, st)
    check(mock_SSO.bb_grids["targets"] == grid_ref, "SSO reuses exact grid object across ticks")
    check(grid_ref.grid[ix][iy] == cell_ref and #cell_ref == 0, "SSO reuses exact cell table and clears old entries")
    local out2 = {}
    mock_SSO:filter(out2, "targets", 200, 300, 50)
    check(#out2 == 0, "SSO leaves zero stale ghosts in cleared cell")
    local out3 = {}
    mock_SSO:filter(out3, "targets", 900, 300, 50)
    check(#out3 == 1 and out3[1] == e_enemy, "SSO finds moved entity in new cell")

    -- animation_db:fni frame-name caching & invalidation + sys.render:on_update caching
    local fn1, r1, i1 = mock_A:fni(mock_A.db.orc_walk, 0.05, true)
    local fn2, r2, i2 = mock_A:fni(mock_A.db.orc_walk, 0.05, true)
    check(fn1 == "orc_walk_0002" and fn1 == fn2 and r1 == r2 and i1 == i2, "A:fni cached exact frame/runs/idx")
    check(orig_fni_calls == 0, "A:fni hit fast-path for pre-built frames")
    -- Unbuilt .frames delegates once then caches
    local fn_idle = mock_A:fni(mock_A.db.orc_idle, 0.0, false)
    check(fn_idle == "orc_idle_0001" and orig_fni_calls == 1, "A:fni builds frames on first call via orig")
    local fn_idle2 = mock_A:fni(mock_A.db.orc_idle, 0.05, false)
    check(fn_idle2 == "orc_idle_0002" and orig_fni_calls == 1, "A:fni hits fast-path on second call")
    -- Prefix mutation invalidates cache immediately
    mock_A.db.orc_walk.prefix = "orc_walk_v2"
    local fn3 = mock_A:fni(mock_A.db.orc_walk, 0.05, true)
    check(fn3 == "orc_walk_v2_0002", "A:fni invalidates frame cache when a.prefix changes")
    mock_A.db.orc_walk.prefix = "orc_walk"

    -- sys.render:on_update with prefix/name/animation_suffix caching + invalidation
    local sp = { animated = true, prefix = "orc", name = "walk", ts = 0, time_offset = 0, loop = true }
    e_enemy.render.sprites = { sp }
    mock_sys.render:on_update(1 / 30, 0.05, st)
    check(sp.frame_name == "orc_walk_0002" and sp._render_frame_name == "orc_walk_0002", "render:on_update fast-path updates sprite")
    -- Dynamic animation_suffix switch
    e_enemy.animation_suffix = "_ice"
    mock_sys.render:on_update(1 / 30, 0.08, st)
    check(sp.frame_name == "orc_ice_0010" or sp.frame_name == "orc_ice_0011", "render:on_update picks up dynamic animation_suffix")
    -- Dynamic sprite name switch
    e_enemy.animation_suffix = nil
    sp.name = "idle"
    mock_sys.render:on_update(1 / 30, 0.10, st)
    check(sp.frame_name:sub(1, 9) == "orc_idle_", "render:on_update invalidates cache on s.name change")
    check(orig_sys_calls == 0, "sso/tween/render systems all ran optimized fast-paths")
end

-- 3. Test state_hash 50,000-sample bit-exact FNV-1a prime math + fast entity_ids vs fallback parity
do
    local FNV_PRIME = tobit(0x01000193)
    local function ref_imul32(a, b)
        a = tobit(a); b = tobit(b)
        local ah, al = rshift(a, 16), band(a, 0xffff)
        local bh, bl = rshift(b, 16), band(b, 0xffff)
        return tobit(al * bl + band(ah * bl + al * bh, 0xffff) * 65536)
    end
    local function fast_mul_fnv(x)
        x = tobit(x)
        return tobit(bit.lshift(x, 24) + bit.lshift(x, 8) + x * 147)
    end
    local edge_vals = { 0, 1, -1, 0x7fffffff, tobit(0x80000000), tobit(0x811c9dc5), tobit(0xdeadbeef), tobit(0xffffffff), 123456789, -987654321 }
    for i = 1, #edge_vals do
        check(fast_mul_fnv(edge_vals[i]) == ref_imul32(edge_vals[i], FNV_PRIME), "FNV prime edge bit-exact #" .. i)
    end
    local s = tobit(0x12345678)
    for _ = 1, 50000 do
        s = tobit(s * 1664525 + 1013904223)
        assert(fast_mul_fnv(s) == ref_imul32(s, FNV_PRIME), "FNV prime random bit-exact mismatch")
    end
    pass = pass + 1

    -- Compare fast hooks.entity_ids path vs pairs() fallback on rich mixed battlefield
    local st = {
        tick = 120,
        player_gold = 450.4,
        lives = 18,
        wave_group_number = 4,
        entities = {},
        entities_with_main_script_on_update_count = 25,
        entities_with_main_script_on_update_count1 = 3,
    }
    hooks:reset_entity_ids()
    for i = 1, 20 do
        local e = {
            id = i * 3,
            template_name = "enemy_bouncer",
            enemy = {},
            pos = { x = 100.125 + i, y = 200.75 - i },
            health = { hp = 500 - i * 10, dead = (i == 5) },
            nav_path = { pi = 1, spi = 2, ni = 10 + i },
        }
        st.entities[e.id] = e
        hooks:add_entity_id(e.id)
    end
    for i = 1, 10 do
        local nc = { id = 200 + i, template_name = "decal_prop_" .. i }
        st.entities[nc.id] = nc
        hooks:add_entity_id(nc.id)
    end
    local h_ent = { id = 2, template_name = "hero_eiskalt", hero = { xp = 1200, level = 8 }, pos = { x = 500, y = 400 }, health = { hp = 800, dead = false } }
    local t_ent = { id = 5, template_name = "tower_archer_3", tower = { spent = 340, holder_id = "7" }, _mp_owner = 2, pos = { x = 320, y = 260 } }
    local loc_ent = { id = 100000005, _kr_mp_local = true, template_name = "local_marker", enemy = {}, pos = { x = 1, y = 1 } }
    for _, e in ipairs({ h_ent, t_ent, loc_ent }) do
        st.entities[e.id] = e
        hooks:add_entity_id(e.id)
    end

    local fake_prng = {
        get_sim_calls = function() return 777 end,
        get_sim_state_u32 = function() return 0xCAFEBABE end,
    }

    -- Fallback path (active_store ~= st)
    hooks.active_store = nil
    local snap_slow = state_hash.compute(st, fake_prng)
    local diag_slow = state_hash.build_diag_summary(st, 24)

    -- Fast path (active_store == st)
    hooks.active_store = st
    local snap_fast = state_hash.compute(st, fake_prng)
    local diag_fast = state_hash.build_diag_summary(st, 24)

    check(state_hash.format_line(snap_fast) == state_hash.format_line(snap_slow),
        "state_hash.compute fast path 100% bit-exact vs fallback:\n" .. state_hash.format_line(snap_fast) .. "\nvs\n" .. state_hash.format_line(snap_slow))
    check(diag_fast == diag_slow,
        "state_hash.build_diag_summary fast path 100% identical vs fallback:\n" .. diag_fast .. "\nvs\n" .. diag_slow)
end

print(string.format("verify_perf_sys_and_hash: %d passed, 0 failed", pass))
