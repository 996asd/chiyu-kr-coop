-- Unit tests for KR-MP v2.5.2 O(1) deterministic simulation indexes (hooks_perf.lua),
-- zero-tombstone stateless entity iteration (hooks.lua), and incremental sorting.
-- Must use assert(), NEVER os.exit().
package.path = "client/?.lua;client/?/init.lua;" .. package.path

local pass = 0
local function check(cond, msg)
    assert(cond, "FAIL: " .. tostring(msg))
    pass = pass + 1
end

-- Minimal stubs for FL modules
package.loaded["hump.signal"] = { emit = function() end }
package.loaded["klua.vector"] = { v = function(x, y) return { x = x, y = y } end }
package.loaded["grid_db"] = {}
package.loaded["entity_db"] = {}
local removed_queue = {}
local hidden_calls = {}
local shown_calls = {}

package.loaded["simulation"] = {
    queue_remove_entity = function(_, e)
        removed_queue[#removed_queue + 1] = e
    end,
}

package.loaded["klua.table"] = true
function table.filter(t, fn)
    local out = {}
    for k, v in pairs(t) do
        if fn(k, v) then out[#out + 1] = v end
    end
    return out
end
function table.contains(t, v)
    for i = 1, #t do if t[i] == v then return true end end
    return false
end

local orig_u_has_called = 0
local mock_utils = {
    has_modifiers = function() orig_u_has_called = orig_u_has_called + 1; return false, {} end,
    get_modifiers = function() orig_u_has_called = orig_u_has_called + 1; return {} end,
    has_modifier_in_list = function() orig_u_has_called = orig_u_has_called + 1; return false end,
    has_modifier_types = function() orig_u_has_called = orig_u_has_called + 1; return false, {} end,
    sprites_hide = function(e, _, _, keep) hidden_calls[#hidden_calls + 1] = { e = e, keep = keep } end,
    sprites_show = function(e, _, _, restore) shown_calls[#shown_calls + 1] = { e = e, restore = restore } end,
    find_enemies_in_range = function(entities)
        local out = {}
        for _, v in pairs(entities) do
            if v.enemy then out[#out + 1] = v.id end
        end
        return out
    end,
}
package.loaded["utils"] = mock_utils

local orig_su_called = 0
local mock_su = {
    remove_modifiers = function() orig_su_called = orig_su_called + 1 end,
    remove_modifiers_by_type = function() orig_su_called = orig_su_called + 1 end,
    hide_modifiers = function() orig_su_called = orig_su_called + 1 end,
    show_modifiers = function() orig_su_called = orig_su_called + 1 end,
}
package.loaded["script_utils"] = mock_su

local orig_lu_called = 0
local mock_lu = {
    has_alive_enemies = function(store)
        orig_lu_called = orig_lu_called + 1
        return false, 0, 0
    end,
}
package.loaded["level_utils"] = mock_lu

local orig_ml_called = 0
local mock_sys = {
    mod_lifecycle = {
        on_insert = function()
            orig_ml_called = orig_ml_called + 1
            return true
        end,
    },
}

local hooks = require("kr_mp.hooks")
local perf = require("kr_mp.hooks_perf")

-- 1. Test hooks:iter_entities stateless iterator + nested loops + mid-iteration binary fallback + in-place compact
do
    local ents = {}
    hooks:reset_entity_ids()
    for _, id in ipairs({ 50, 10, 30, 20, 40, 20 }) do
        ents[id] = { id = id }
        hooks:add_entity_id(id)
    end
    check(#hooks.entity_ids == 5, "dedup & sorted add_entity_id count=5")
    local seq = {}
    for id, e in hooks:iter_entities(ents) do
        seq[#seq + 1] = id
        check(e.id == id, "iter_entities returns matching entity")
    end
    check(table.concat(seq, ",") == "10,20,30,40,50", "iter_entities strictly ascending")

    -- Nested loops must not interfere with each other
    local pairs_cnt = 0
    for id1 in hooks:iter_entities(ents) do
        for id2 in hooks:iter_entities(ents) do
            pairs_cnt = pairs_cnt + 1
        end
    end
    check(pairs_cnt == 25, "nested iter_entities produces 5x5=25 pairs")

    -- Mid-iteration deletion & out-of-order insertion fallback
    ents[20] = nil
    ents[40] = nil
    local seen = {}
    for id in hooks:iter_entities(ents) do
        seen[#seen + 1] = id
        if id == 10 then
            ents[25] = { id = 25 }
            hooks:add_entity_id(25)
        end
    end
    check(table.concat(seen, ",") == "10,25,30,50", "mid-iter deletion & insert handled safely")

    -- In-place compaction clears tombstones and keeps same table ref
    local ref = hooks.entity_ids
    hooks:compact_entity_ids(ents)
    check(hooks.entity_ids == ref, "compact_entity_ids reuses array in-place")
    check(#hooks.entity_ids == 4, "compact removes tombstones: 4 live ids")
    check(hooks.entity_pos[25] == 2 and hooks.entity_pos[50] == 4, "entity_pos synced after compact")
end

-- 2. Install hooks_perf core & sim accelerators
perf.install_core(hooks)
perf.install_sim(hooks, mock_sys)

local st = {
    tick_ts = 12.5,
    entities = {},
    pending_inserts = {},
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

-- Seed enemies, hero, non-enemy props, and modifiers
local e1 = { id = 10, enemy = {}, health = { dead = false }, main_script = { co = true }, template_name = "enemy_a", unit = { modifier_bans = { banned_mod = true } } }
local e2 = { id = 20, enemy = {}, health = { dead = false }, main_script = { runs = 1 }, template_name = "enemy_b" }
local prop = { id = 15, template_name = "decal_rock" }
add_ent(e1)
add_ent(prop)
add_ent(e2)

-- 3. Test table.filter(store.entities, fn) fast-path preserves ascending order
do
    local res = table.filter(st.entities, function(k, v) return v.enemy ~= nil end)
    check(#res == 2 and res[1].id == 10 and res[2].id == 20, "table.filter fast-path ascending order")
end

-- 4. Test U.find_enemies_in_range uses compact live_enemies array (skips prop)
do
    local ids = mock_utils.find_enemies_in_range(st.entities)
    check(#ids == 2 and ids[1] == 10 and ids[2] == 20, "find_enemies_in_range sees exact live enemies in id order")
    rem_ent(e1)
    local ids2 = mock_utils.find_enemies_in_range(st.entities)
    check(#ids2 == 1 and ids2[1] == 20, "live_enemies compacts cleanly after enemy removal")
    add_ent(e1)
    local ids3 = mock_utils.find_enemies_in_range(st.entities)
    check(#ids3 == 2 and ids3[1] == 10 and ids3[2] == 20, "live_enemies keeps ascending order on re-insert")
end

-- 5. Test O(1) mods_by_target + U.has_modifiers / get_modifiers / has_modifier_in_list / has_modifier_types
do
    local m1 = { id = 101, template_name = "mod_eiskalt_chill_lvl2", modifier = { target_id = 10, level = 1, type = "slow", mod_type = 3, resets_same = true, ts = 1.0 } }
    local m2 = { id = 102, template_name = "mod_eiskalt_freeze", modifier = { target_id = 10, level = 1, type = "freeze", mod_type = 4, bans = { "mod_blocked_by_freeze" } } }
    local m3 = { id = 103, template_name = "mod_burn", modifier = { target_id = 20, level = 1, type = "burn", mod_type = 5 } }
    add_ent(m2) -- out-of-order add to verify ascending sort
    add_ent(m1)
    add_ent(m3)

    local has_c, list_c = mock_utils.has_modifiers(st, e1, "mod_eiskalt_chill_lvl2")
    check(has_c and #list_c == 1 and list_c[1].id == 101, "U.has_modifiers O(1) exact match")
    local has_all, list_all = mock_utils.has_modifiers(st, e1)
    check(has_all and #list_all == 2 and list_all[1].id == 101 and list_all[2].id == 102, "U.has_modifiers ascending order")
    check(mock_utils.has_modifier_in_list(st, e1, { "foo", "mod_eiskalt_freeze" }) == true, "U.has_modifier_in_list true")
    check(mock_utils.has_modifier_in_list(st, e1, { "mod_burn" }) == false, "U.has_modifier_in_list isolated by target_id")
    local has_t, list_t = mock_utils.has_modifier_types(st, e1, "freeze", "poison")
    check(has_t and #list_t == 1 and list_t[1].id == 102, "U.has_modifier_types exact match")
    local gm = mock_utils.get_modifiers(st, e1, { "mod_eiskalt_chill_lvl2" })
    check(#gm == 1 and gm[1].id == 101, "U.get_modifiers exact match")
    check(orig_u_has_called == 0, "all U.* modifier queries hit O(1) fast-path without fallback")

    -- Test sys.mod_lifecycle:on_insert fast-path semantics
    local banned_by_unit = { id = 104, template_name = "banned_mod", modifier = { target_id = 10, level = 1 } }
    check(mock_sys.mod_lifecycle:on_insert(banned_by_unit, st) == false, "unit.modifier_bans blocks insert")

    local banned_by_existing = { id = 105, template_name = "mod_blocked_by_freeze", modifier = { target_id = 10, level = 1 } }
    check(mock_sys.mod_lifecycle:on_insert(banned_by_existing, st) == false, "existing modifier.bans blocks insert")

    local dup_chill = { id = 106, template_name = "mod_eiskalt_chill_lvl2", modifier = { target_id = 10, level = 1, resets_same = true } }
    check(mock_sys.mod_lifecycle:on_insert(dup_chill, st) == false, "resets_same refreshes ts and rejects duplicate")
    check(m1.modifier.ts == 12.5, "resets_same updated existing modifier.ts to store.tick_ts")

    removed_queue = {}
    local higher_chill = { id = 107, template_name = "mod_eiskalt_chill_lvl2", modifier = { target_id = 10, level = 2, replaces_lower = true } }
    check(mock_sys.mod_lifecycle:on_insert(higher_chill, st) == true, "replaces_lower accepts higher level")
    check(#removed_queue == 1 and removed_queue[1] == m1, "replaces_lower queued removal of lower level mod")
    check(orig_ml_called == 0, "mod_lifecycle:on_insert ran O(1) fast-path")

    -- Test SU.remove_modifiers_by_type / hide_modifiers / show_modifiers
    removed_queue = {}
    mock_su.remove_modifiers_by_type(st, e1, 3)
    check(#removed_queue == 1 and removed_queue[1].id == 101, "SU.remove_modifiers_by_type removes matching mod_type")
    hidden_calls, shown_calls = {}, {}
    mock_su.hide_modifiers(st, e1, true, m2)
    check(#hidden_calls == 1 and hidden_calls[1].e == m1 and hidden_calls[1].keep == true, "SU.hide_modifiers excludes mod")
    mock_su.show_modifiers(st, e1, true, m1)
    check(#shown_calls == 1 and shown_calls[1].e == m2 and shown_calls[1].restore == true, "SU.show_modifiers excludes mod")
    check(orig_su_called == 0, "all SU.* modifier helpers ran O(1) fast-path")

    -- Test removal cleanup & target_id mutation self-healing
    rem_ent(m1)
    m2.modifier.target_id = 999 -- simulate unexpected target mutation
    local after_list = perf.get_target_modifiers(st, 10)
    check(after_list == nil, "mods_by_target self-heals on removal and target_id mutation")
end

-- 6. Test LU.has_alive_enemies zero-alloc fast-path & graveyard fallback
do
    st._graveyards_check_ts = 99.0
    local has, sc, pc = mock_lu.has_alive_enemies(st)
    check(has == true and sc == 2 and pc == 0, "LU.has_alive_enemies returns exact (true, 2, 0)")
    check(st._graveyards_check_ts == nil, "LU.has_alive_enemies clears _graveyards_check_ts when alive")
    check(orig_lu_called == 0, "LU.has_alive_enemies fast-path avoids fallback when alive")

    local has_ex, sc_ex, pc_ex = mock_lu.has_alive_enemies(st, { "enemy_a" })
    check(has_ex == true and sc_ex == 1 and pc_ex == 0, "LU.has_alive_enemies respects excluded_templates")

    e1.health.dead = true
    e2.health.dead = true
    local has0, sc0, pc0 = mock_lu.has_alive_enemies(st)
    check(has0 == false and sc0 == 0 and pc0 == 0 and orig_lu_called == 1, "LU.has_alive_enemies delegates to original when 0 alive")
end

print(string.format("verify_perf_indexes: %d passed, 0 failed", pass))
