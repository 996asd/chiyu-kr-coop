-- Batch 2 Unit Tests:
-- 1) Stage companion hero ownership (Captain hero_steam_frigate, Blackburn, Dwarf, scripted allies)
-- 2) hooks.entity_ids O(1) deduplication & compaction invariance (Level 39 Tick 54870 DESYNC fix)
package.path = "client/?.lua;client/?/init.lua;" .. package.path

-- Minimal stubs required by coop.lua / commands.lua / hooks_determinism.lua
package.loaded["hump.signal"] = {
    emit = function() end,
    register = function() end,
}
package.loaded["klua.macros"] = {
    clamp = function(lo, hi, v) return math.max(lo, math.min(hi, v)) end,
}
package.loaded["grid_db"] = {
    find_waypoints = function(_, p1, p2, dest) return { dest } end,
}
package.loaded["entity_db"] = {
    last_id = 1,
    entities = {},
    get_template = function() return nil end,
    create_entity = function() return nil end,
    clone_entity = function(_, e) return e end,
    filter = function(_, ents)
        local out = {}
        for _, e in pairs(ents) do out[#out + 1] = e end
        return out
    end,
    filter_iter = function(_, ents)
        return pairs(ents)
    end,
}
package.loaded["sound_db"] = { queue = function() end }
package.loaded["path_db"] = {}
package.loaded["storage"] = { load_slot = function() return {} end }
package.loaded["data.map_data"] = { hero_data = {} }
package.loaded["power_selection"] = {}
package.loaded["kr_mp.fonts"] = { get = function() return nil end }

local bit = require("bit")
local coop = require("kr_mp.coop")
local commands = require("kr_mp.commands")
local state_hash = require("kr_mp.state_hash")
local hooks = require("kr_mp.hooks")

local pass, fail = 0, 0
local function check(cond, msg)
    if cond then
        pass = pass + 1
    else
        fail = fail + 1
        print("FAIL: " .. tostring(msg))
    end
end

-- =========================================================================
-- PART 1: Stage Companion Hero Ownership (Captain / Blackburn / 3rd Ally)
-- =========================================================================

local function setup_coop_match()
    coop.active = true
    coop.local_pid = 1
    coop.cfg = { seed = 42, econ_mode = "independent", tower_mode = "owned" }
    coop.econ_mode = "independent"
    coop.tower_mode = "owned"
    coop.hero_ids = { [1] = nil, [2] = nil }
    coop.gold = { [1] = 0, [2] = 0 }
    coop.shared_gold = 0
    coop.boot = { log = function() end }
end

-- 1A. Level 39: P1 Ashbite (#78), P2 Illiana (#79), Captain hero_steam_frigate (#80, stage_hero=true)
do
    setup_coop_match()
    local h1 = {
        id = 78, template_name = "hero_ashbite",
        hero = { level = 10, xp = 0 },
        pos = { x = 100, y = 100 },
        nav_rally = { pos = { x = 100, y = 100 }, center = { x = 100, y = 100 }, new = false },
        nav_grid = { ignore_waypoints = false, valid_terrains = 1 },
    }
    local h2 = {
        id = 79, template_name = "hero_illiana",
        hero = { level = 10, xp = 0 },
        pos = { x = 120, y = 100 },
        nav_rally = { pos = { x = 120, y = 100 }, center = { x = 120, y = 100 }, new = false },
        nav_grid = { ignore_waypoints = false, valid_terrains = 1 },
    }
    local captain = {
        id = 80, template_name = "hero_steam_frigate",
        hero = { level = 10, xp = 0, stage_hero = true },
        pos = { x = 646, y = 421 },
        nav_rally = { pos = { x = 646, y = 421 }, center = { x = 646, y = 421 }, new = false },
        nav_grid = { ignore_waypoints = false, valid_terrains = 2 },
    }
    local store = {
        player_gold = 910,
        main1_hero = h1,
        main_hero = h2,
        entities = { [78] = h1, [79] = h2, [80] = captain },
        pending_inserts = {},
    }
    _G.game = { store = store }
    coop:on_after_sim_init(store)

    check(coop.hero_ids[1] == 78 and h1._mp_owner == 1, "L39: P1 owns Ashbite (#78)")
    check(coop.hero_ids[2] == 79 and h2._mp_owner == 2, "L39: P2 owns Illiana (#79)")
    check(captain._mp_owner == nil, "L39: Captain has no exclusive _mp_owner")
    check(coop:can_control_hero(1, h1) == true, "L39: P1 controls P1 hero")
    check(coop:can_control_hero(2, h1) == false, "L39: P2 cannot control P1 hero")
    check(coop:can_control_hero(1, h2) == false, "L39: P1 cannot control P2 hero")
    check(coop:can_control_hero(2, h2) == true, "L39: P2 controls P2 hero")
    check(coop:can_control_hero(1, captain) == true, "L39: P1 can control Captain")
    check(coop:can_control_hero(2, captain) == true, "L39: P2 can control Captain")

    -- End-to-end HERO_RALLY command test via commands.lua
    commands:set_mp(coop, nil)
    commands:execute({ op = "HERO_RALLY", player = 1, id = 80, wx = 500, wy = 400 }, _G.game)
    check(captain.nav_rally.new == true and captain.nav_rally.pos.x == 500 and captain.nav_rally.pos.y == 400,
        "L39: P1 HERO_RALLY moves Captain")
    captain.nav_rally.new = false
    commands:execute({ op = "HERO_RALLY", player = 2, id = 80, wx = 700, wy = 350 }, _G.game)
    check(captain.nav_rally.new == true and captain.nav_rally.pos.x == 700 and captain.nav_rally.pos.y == 350,
        "L39: P2 HERO_RALLY moves Captain")
    commands:execute({ op = "HERO_RALLY", player = 1, id = 79, wx = 300, wy = 300 }, _G.game)
    check(h2.nav_rally.new == false and h2.nav_rally.pos.x == 120,
        "L39: P1 HERO_RALLY still blocked on P2 hero")
end

-- 1B. Level 265: Blackburn (stage_hero=true, id=#50) spawned BEFORE player heroes (#78, #79)!
do
    setup_coop_match()
    local bb = { id = 50, template_name = "hero_stage_15_lord_blackburn", hero = { stage_hero = true } }
    local p1h = { id = 78, template_name = "hero_gerald", hero = {} }
    local p2h = { id = 79, template_name = "hero_alleria", hero = {} }
    local store = {
        player_gold = 600,
        entities = { [50] = bb },
        pending_inserts = { p1h, p2h },
    }
    _G.game = { store = store }
    coop:on_after_sim_init(store)

    check(coop.hero_ids[1] == 78 and p1h._mp_owner == 1, "L265 init: Blackburn does not steal P1 seat")
    check(coop.hero_ids[2] == 79 and p2h._mp_owner == 2, "L265 init: P2 gets second seat")
    check(bb._mp_owner == nil, "L265 init: Blackburn stays unowned")
    check(coop:can_control_hero(1, bb) == true and coop:can_control_hero(2, bb) == true,
        "L265 init: Both P1 and P2 can control Blackburn")

    -- Also verify runtime insertion order: Blackburn inserted first, then P1, then P2
    setup_coop_match()
    local bb2 = { id = 50, template_name = "hero_stage_15_lord_blackburn", hero = { stage_hero = true } }
    local r1 = { id = 78, template_name = "hero_gerald", hero = {} }
    local r2 = { id = 79, template_name = "hero_alleria", hero = {} }
    store = { entities = { [50] = bb2, [78] = r1, [79] = r2 } }
    _G.game = { store = store }
    coop:on_entity_inserted(bb2)
    coop:on_entity_inserted(r1)
    coop:on_entity_inserted(r2)
    -- Duplicate on_entity_inserted call on already-registered P1 hero must be a no-op
    coop:on_entity_inserted(r1)

    check(coop.hero_ids[1] == 78 and r1._mp_owner == 1, "L265 runtime: P1 registered cleanly")
    check(coop.hero_ids[2] == 79 and r2._mp_owner == 2, "L265 runtime: P2 registered cleanly")
    check(bb2._mp_owner == nil, "L265 runtime: Blackburn stays shared")
    check(coop:can_control_hero(1, bb2) and coop:can_control_hero(2, bb2), "L265 runtime: Both control Blackburn")
end

-- 1C. Non-stage_hero 3rd scripted ally (e.g. Vesper) + Durax clone exclusivity
do
    setup_coop_match()
    local p1h = { id = 78, template_name = "hero_ashbite", hero = {} }
    local p2h = { id = 79, template_name = "hero_durax", hero = {} }
    local ally3 = { id = 85, template_name = "hero_vesper", hero = {} }
    local dclone = { id = 86, template_name = "hero_durax_clone", hero = {}, clone = true }
    local dclone_raw = { id = 87, template_name = "hero_durax_clone", hero = {}, clone = true }
    local store = { entities = { [78] = p1h, [79] = p2h, [85] = ally3, [86] = dclone, [87] = dclone_raw } }
    _G.game = { store = store }
    coop:on_entity_inserted(p1h)
    coop:on_entity_inserted(p2h)
    coop:on_entity_inserted(ally3)
    coop:on_entity_inserted(dclone)
    -- dclone_raw intentionally skips on_entity_inserted to verify fallback owner resolution

    check(coop.hero_ids[1] == 78 and coop.hero_ids[2] == 79, "3rd ally does not overwrite P1/P2 seats")
    check(ally3._mp_owner == nil, "3rd scripted ally has no exclusive owner")
    check(coop:can_control_hero(1, ally3) and coop:can_control_hero(2, ally3),
        "Both P1 and P2 can control 3rd scripted ally")
    check(dclone._mp_owner == 2, "Durax clone inherits P2 owner on insert")
    check(coop:can_control_hero(1, dclone) == false and coop:can_control_hero(2, dclone) == true,
        "Durax clone locked to P2")
    check(coop:can_control_hero(1, dclone_raw) == false and coop:can_control_hero(2, dclone_raw) == true,
        "Unregistered Durax clone fallback still locked to P2")
end

-- =========================================================================
-- PART 2: hooks.entity_ids O(1) Deduplication & Compaction Invariance
-- =========================================================================

local function make_peer_sim_env()
    local ids_holder = {
        orig_pairs = pairs,
        entity_ids = {},
        entity_id_set = {},
        reset_entity_ids = hooks.reset_entity_ids,
        add_entity_id = hooks.add_entity_id,
        compact_entity_ids = hooks.compact_entity_ids,
    }
    return ids_holder
end

local function sorted_iter(h, entities)
    local ids = h.entity_ids
    local idx = 0
    local n = #ids
    return function()
        while idx < n do
            idx = idx + 1
            local id = ids[idx]
            local e = entities[id]
            if e ~= nil then
                return id, e
            end
        end
        return nil
    end
end

-- 2A. Exact L39 Tick 54870 bug: re-inserting #22229 while alive + asymmetric compaction
do
    local peer1 = make_peer_sim_env()
    local peer2 = make_peer_sim_env()
    local e1 = { id = 100, template_name = "enemy_fish", enemy = {}, pos = { x = 10, y = 20 }, health = { hp = 100, dead = false } }
    local fx = { id = 22229, template_name = "fx_tower_stargazers_teleport_middle", timed = { duration = 1.07 } }
    local e2 = { id = 22275, template_name = "bullet_arrow", bullet = {}, pos = { x = 50, y = 60 } }

    local ents1 = { [100] = e1, [22229] = fx, [22275] = e2 }
    local ents2 = { [100] = e1, [22229] = fx, [22275] = e2 }

    peer1:reset_entity_ids()
    peer2:reset_entity_ids()

    -- Peer 1 has local hover entities added/removed earlier -> later triggers compaction
    for lid = 100000001, 100000020 do
        peer1:add_entity_id(lid)
    end

    -- Both peers insert simulation entities, then Stargazers re-inserts #22229 TWICE!
    for _, peer in ipairs({ peer1, peer2 }) do
        peer:add_entity_id(100)
        peer:add_entity_id(22229)
        peer:add_entity_id(22229) -- duplicate while alive (tower_elven_stargazers Event Horizon)
        peer:add_entity_id(22275)
        peer:add_entity_id(22229) -- third time for good measure
    end

    -- Only Peer 1 compacts (simulating 1P crossing #entity_ids threshold due to local UI hover churn)
    peer1:compact_entity_ids(ents1)

    local list1, list2 = {}, {}
    for id in sorted_iter(peer1, ents1) do list1[#list1 + 1] = id end
    for id in sorted_iter(peer2, ents2) do list2[#list2 + 1] = id end

    check(#list1 == 3 and list1[1] == 100 and list1[2] == 22229 and list1[3] == 22275,
        "Peer 1 yields exact 3 unique sorted IDs")
    check(#list2 == 3 and list2[1] == 100 and list2[2] == 22229 and list2[3] == 22275,
        "Peer 2 (uncompacted) yields exact same 3 unique sorted IDs (no duplicate #22229!)")

    -- Verify strict sorting even with local UI IDs present in Peer 2
    peer2:add_entity_id(100000005)
    peer2:add_entity_id(22250)
    peer2:add_entity_id(50)
    local prev = -1
    local strictly_asc = true
    for i = 1, #peer2.entity_ids do
        if peer2.entity_ids[i] <= prev then
            strictly_asc = false
            break
        end
        prev = peer2.entity_ids[i]
    end
    check(strictly_asc, "Out-of-order sim IDs after local UI IDs stay strictly ascending with no duplicates")
end

-- 2B. Remove -> Re-insert SAME ID before compaction AND after compaction
do
    local p = make_peer_sim_env()
    local e500 = { id = 500, template_name = "fx_reused" }
    local ents = { [500] = e500 }
    p:reset_entity_ids()
    p:add_entity_id(100)
    p:add_entity_id(500)
    p:add_entity_id(900)

    -- Remove 500 without compacting, then re-insert 500
    ents[500] = nil
    ents[500] = e500
    p:add_entity_id(500)
    local count_500 = 0
    for i = 1, #p.entity_ids do
        if p.entity_ids[i] == 500 then count_500 = count_500 + 1 end
    end
    check(count_500 == 1, "Remove + re-insert before compaction keeps 500 exactly once")

    -- Remove 500, compact (drops 500 from both entity_ids and entity_id_set), then re-insert 500
    ents[500] = nil
    p:compact_entity_ids(ents)
    check(p.entity_id_set[500] == nil and #p.entity_ids == 0, "Compaction drops removed 500 from both array and set")
    ents[500] = e500
    p:add_entity_id(500)
    check(#p.entity_ids == 1 and p.entity_ids[1] == 500 and p.entity_id_set[500] == true,
        "Re-inserting 500 after compaction restores it cleanly")

    -- Guard NaN and non-numbers
    p:add_entity_id(0 / 0)
    p:add_entity_id("not_a_number")
    p:add_entity_id(nil)
    check(#p.entity_ids == 1, "NaN and non-numeric IDs safely ignored")
end

-- 2C. Full state_hash.compute invariance across hooks_determinism pairs() hook
do
    local fake_prng = {
        get_sim_calls = function() return 29837 end,
        get_sim_state_u32 = function() return 0xD43D64AF end,
    }
    local store = {
        tick = 54870,
        player_gold = 1934,
        lives = 20,
        wave_group_number = 14,
        entities = {},
    }
    local fx = { id = 22229, template_name = "fx_tower_stargazers_teleport_middle" }
    local en = { id = 22200, template_name = "enemy_pirate", enemy = {}, pos = { x = 400, y = 300 }, health = { hp = 500, dead = false } }
    store.entities[22200] = en
    store.entities[22229] = fx

    hooks.active_store = store
    hooks:reset_entity_ids(store.entities)
    hooks:install_global_determinism()

    -- Trigger duplicate insert (tower_elven_stargazers) + local UI hover churn
    hooks:add_entity_id(100000001)
    hooks:add_entity_id(100000002)
    hooks:add_entity_id(22229)
    hooks:add_entity_id(22229)

    local snap_before_compact = state_hash.compute(store, fake_prng, nil)
    hooks:compact_entity_ids(store.entities)
    local snap_after_compact = state_hash.compute(store, fake_prng, nil)

    check(snap_before_compact.ents == 2 and snap_after_compact.ents == 2,
        "state_hash sim_ent_count == 2 both before and after compaction (was 3 vs 2!)")
    check(snap_before_compact.hash == snap_after_compact.hash,
        "state_hash 32-bit FNV-1a matches identically before and after compaction")

    -- Verify E:filter and E:filter_iter also yield #22229 only once before compaction
    hooks:add_entity_id(22229)
    local E = require("entity_db")
    local filtered = E:filter(store.entities)
    check(#filtered == 2, "E:filter yields 2 entities without duplicating #22229")
    local iter_cnt = 0
    for _ in E:filter_iter(store.entities) do iter_cnt = iter_cnt + 1 end
    check(iter_cnt == 2, "E:filter_iter yields 2 entities without duplicating #22229")
end

print(string.format("verify_batch2_stage_hero_and_dedup: %d passed, %d failed", pass, fail))
assert(fail == 0, string.format("verify_batch2_stage_hero_and_dedup failed (%d)", fail))
