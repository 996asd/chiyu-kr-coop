-- KR-MP Deterministic Simulation Performance Indexes & Hot-Path Accelerators
-- Eliminates FL 8.2.0's O(N^2) full-entity-table scans across modifiers, auras, enemies,
-- soldiers/units, towers, and E:filter_iter component systems while preserving exact ascending e.id determinism.
local bit = require("bit")
local band = bit.band
local bor = bit.bor
local perf_sys = require("kr_mp.hooks_perf_sys")

local M = {}

local BIT_ENEMY = 1
local BIT_UNIT = 2
local BIT_TOWER = 4
local BIT_ALIVE = 8
local BIT_C_HEALTH = 16
local BIT_C_RENDER = 32
local BIT_C_TWEEN = 64

-- Compact component buckets directly consumed by hot systems (sys.sso, sys.render, sys.tween, prepare_frame guard)
local COMP_NAMES = { "health", "render", "tween" }

local function arr_contains(t, val)
    if type(t) ~= "table" then return false end
    local n = #t
    for i = 1, n do
        if t[i] == val then return true end
    end
    return false
end

local function is_alive_candidate(e)
    if not e or e._kr_mp_local or not e.main_script then
        return false
    end
    return (e.enemy ~= nil)
        or (e.spawner ~= nil)
        or (e.picked_enemies ~= nil)
        or (e.tunnel ~= nil)
        or (e.template_name == "nav_faerie")
end

local function insert_sorted_unique(arr, e)
    local eid = e.id
    if type(eid) ~= "number" then return false end
    local n = #arr
    if n == 0 or arr[n].id < eid then
        arr[n + 1] = e
        return true
    end
    if arr[n].id == eid then
        arr[n] = e
        return false
    end
    -- Rare out-of-order insertion: shift tail to keep strict ascending id order
    local i = n
    while i > 0 and arr[i].id > eid do
        i = i - 1
    end
    if i > 0 and arr[i].id == eid then
        arr[i] = e
        return false
    end
    for j = n, i + 1, -1 do
        arr[j + 1] = arr[j]
    end
    arr[i + 1] = e
    return true
end

local function remove_entity_from_list(list, e)
    if not list then return 0 end
    local n = #list
    local w = 0
    for i = 1, n do
        local m = list[i]
        if m ~= e and m.id ~= e.id then
            w = w + 1
            if w ~= i then list[w] = m end
        end
    end
    for i = w + 1, n do
        list[i] = nil
    end
    return w
end

local function remove_from_bucket(by_key, key, e)
    local list = by_key and by_key[key]
    if not list then return end
    if remove_entity_from_list(list, e) == 0 then
        by_key[key] = nil
    end
end

local function compact_entity_array(arr, entities)
    local n = #arr
    local w = 0
    for i = 1, n do
        local e = arr[i]
        if e and e.id and entities[e.id] == e then
            w = w + 1
            if w ~= i then arr[w] = e end
        end
    end
    for i = w + 1, n do
        arr[i] = nil
    end
    return w
end

function M.reset(store, orig_pairs)
    if type(store) ~= "table" then return end
    local enemies = {}
    local units = {}
    local towers = {}
    local alive_cands = {}
    local comp = {}
    local comp_dirty = {}
    local ordered = {
        [enemies] = true,
        [units] = true,
        [towers] = true,
        [alive_cands] = true,
    }
    local aabb_pool = { {}, {}, {}, {} }
    local aabb_empty = {}
    ordered[aabb_empty] = true
    for i = 1, #aabb_pool do
        ordered[aabb_pool[i]] = true
    end
    for i = 1, #COMP_NAMES do
        local cn = COMP_NAMES[i]
        local b = {}
        comp[cn] = b
        comp_dirty[cn] = false
        ordered[b] = true
    end

    store._kr_mp_aabb_pool = aabb_pool
    store._kr_mp_aabb_empty = aabb_empty
    store._kr_mp_aabb_depth = 0

    store._kr_mp_mods_by_target = {}
    store._kr_mp_auras_by_source = {}
    store._kr_mp_masks = {}
    store._kr_mp_mod_tid = {}
    store._kr_mp_aura_sid = {}
    store._kr_mp_enemies = enemies
    store._kr_mp_enemies_dirty = false
    store._kr_mp_units = units
    store._kr_mp_units_dirty = false
    store._kr_mp_towers = towers
    store._kr_mp_towers_dirty = false
    store._kr_mp_alive_cands = alive_cands
    store._kr_mp_alive_dirty = false
    store._kr_mp_comp = comp
    store._kr_mp_comp_dirty = comp_dirty
    store._kr_mp_tween_scan_needed = false
    store._kr_mp_ordered_set = ordered
    store._kr_mp_orig_pairs = orig_pairs
    store._kr_mp_perf_ready = true

    if type(store.entities) == "table" and type(orig_pairs) == "function" then
        local init_list = {}
        local n = 0
        for id, e in orig_pairs(store.entities) do
            if type(id) == "number" and e and e.id == id then
                n = n + 1
                init_list[n] = e
            end
        end
        if n > 1 then
            table.sort(init_list, function(a, b) return a.id < b.id end)
        end
        for i = 1, n do
            M.on_insert(store, init_list[i])
        end
    end
end

function M.mark_tween_scan_needed(store)
    if store and store._kr_mp_perf_ready then
        store._kr_mp_tween_scan_needed = true
    end
end

function M.on_insert(store, e)
    if not store or not store._kr_mp_perf_ready or not e then return end
    local mask = 0
    local comp = store._kr_mp_comp

    -- Component buckets include BOTH simulation and local UI/visual entities (ascending e.id order)
    if e.render then
        insert_sorted_unique(comp.render, e)
        mask = bor(mask, BIT_C_RENDER)
    end
    if e.health then
        insert_sorted_unique(comp.health, e)
        mask = bor(mask, BIT_C_HEALTH)
    end
    if e.tween then
        insert_sorted_unique(comp.tween, e)
        mask = bor(mask, BIT_C_TWEEN)
    end

    -- Simulation-only combat indexes skip local UI preview entities (zero foreign keys on e -> avoids entity rehash!)
    local eid = e.id
    if not e._kr_mp_local then
        if e.modifier then
            local tid = e.modifier.target_id
            if tid ~= nil then
                local by_t = store._kr_mp_mods_by_target
                local list = by_t[tid]
                if not list then
                    by_t[tid] = { e }
                else
                    insert_sorted_unique(list, e)
                end
                store._kr_mp_mod_tid[eid] = tid
            end
        end
        if type(e.aura) == "table" and e.aura.track_source and e.aura.source_id ~= nil then
            local sid = e.aura.source_id
            local by_s = store._kr_mp_auras_by_source
            local list = by_s[sid]
            if not list then
                by_s[sid] = { e }
            else
                insert_sorted_unique(list, e)
            end
            store._kr_mp_aura_sid[eid] = sid
        end
        if e.enemy then
            insert_sorted_unique(store._kr_mp_enemies, e)
            mask = bor(mask, BIT_ENEMY)
        end
        if e.enemy or e.soldier then
            insert_sorted_unique(store._kr_mp_units, e)
            mask = bor(mask, BIT_UNIT)
        end
        if e.tower then
            insert_sorted_unique(store._kr_mp_towers, e)
            mask = bor(mask, BIT_TOWER)
        end
        if is_alive_candidate(e) then
            insert_sorted_unique(store._kr_mp_alive_cands, e)
            mask = bor(mask, BIT_ALIVE)
        end
    end
    if eid ~= nil then
        store._kr_mp_masks[eid] = mask
    end
end

function M.on_remove(store, e)
    if not store or not store._kr_mp_perf_ready or not e then return end
    local eid = e.id
    local masks = store._kr_mp_masks
    local mask = (eid ~= nil and masks and masks[eid]) or 0
    local dirty = store._kr_mp_comp_dirty

    if band(mask, BIT_C_RENDER) ~= 0 then dirty.render = true end
    if band(mask, BIT_C_HEALTH) ~= 0 then dirty.health = true end
    if band(mask, BIT_C_TWEEN) ~= 0 then dirty.tween = true end

    if not e._kr_mp_local then
        local mod_tids = store._kr_mp_mod_tid
        local tid = eid ~= nil and mod_tids and mod_tids[eid] or nil
        if tid == nil and e.modifier then tid = e.modifier.target_id end
        if tid ~= nil then
            remove_from_bucket(store._kr_mp_mods_by_target, tid, e)
            if eid ~= nil and mod_tids then mod_tids[eid] = nil end
        end
        local aura_sids = store._kr_mp_aura_sid
        local sid = eid ~= nil and aura_sids and aura_sids[eid] or nil
        if sid == nil and type(e.aura) == "table" then sid = e.aura.source_id end
        if sid ~= nil then
            remove_from_bucket(store._kr_mp_auras_by_source, sid, e)
            if eid ~= nil and aura_sids then aura_sids[eid] = nil end
        end
        if band(mask, BIT_ENEMY) ~= 0 or e.enemy then store._kr_mp_enemies_dirty = true end
        if band(mask, BIT_UNIT) ~= 0 or e.soldier then store._kr_mp_units_dirty = true end
        if band(mask, BIT_TOWER) ~= 0 or e.tower then store._kr_mp_towers_dirty = true end
        if band(mask, BIT_ALIVE) ~= 0 then store._kr_mp_alive_dirty = true end
    end
    if eid ~= nil and masks then masks[eid] = nil end
end

function M.sync_entity_faction(store, e)
    if not (store and store._kr_mp_perf_ready and e and not e._kr_mp_local) then return end
    local eid = e.id
    if eid == nil or store.entities[eid] ~= e then return end
    local masks = store._kr_mp_masks
    local mask = (masks and masks[eid]) or 0
    if e.enemy ~= nil then
        if band(mask, BIT_ENEMY) == 0 then
            insert_sorted_unique(store._kr_mp_enemies, e)
            mask = bor(mask, BIT_ENEMY)
        end
    elseif band(mask, BIT_ENEMY) ~= 0 then
        remove_entity_from_list(store._kr_mp_enemies, e)
        mask = band(mask, bit.bnot(BIT_ENEMY))
    end
    if (e.enemy ~= nil or e.soldier ~= nil) and band(mask, BIT_UNIT) == 0 then
        insert_sorted_unique(store._kr_mp_units, e)
        mask = bor(mask, BIT_UNIT)
    end
    if is_alive_candidate(e) and band(mask, BIT_ALIVE) == 0 then
        insert_sorted_unique(store._kr_mp_alive_cands, e)
        mask = bor(mask, BIT_ALIVE)
    end
    if masks then masks[eid] = mask end
end

function M.get_target_modifiers(store, target_id)
    if not store or not store._kr_mp_perf_ready or target_id == nil then
        return nil
    end
    local list = store._kr_mp_mods_by_target[target_id]
    if not list then return nil end
    local entities = store.entities
    local n = #list
    if n == 0 then return nil end
    local dirty = false
    for i = 1, n do
        local m = list[i]
        if not m or entities[m.id] ~= m or not m.modifier or m.modifier.target_id ~= target_id then
            dirty = true
            break
        end
    end
    if dirty then
        local w = 0
        for i = 1, n do
            local m = list[i]
            if m and entities[m.id] == m and m.modifier and m.modifier.target_id == target_id then
                w = w + 1
                if w ~= i then list[w] = m end
            end
        end
        for i = w + 1, n do
            list[i] = nil
        end
        if w == 0 then
            store._kr_mp_mods_by_target[target_id] = nil
            return nil
        end
    end
    return list
end

function M.get_source_auras(store, source_id)
    if not store or not store._kr_mp_perf_ready or source_id == nil then
        return nil
    end
    local list = store._kr_mp_auras_by_source[source_id]
    if not list then return nil end
    local entities = store.entities
    local n = #list
    if n == 0 then return nil end
    local dirty = false
    for i = 1, n do
        local a = list[i]
        if not a or entities[a.id] ~= a or type(a.aura) ~= "table"
            or not a.aura.track_source or a.aura.source_id ~= source_id then
            dirty = true
            break
        end
    end
    if dirty then
        local w = 0
        for i = 1, n do
            local a = list[i]
            if a and entities[a.id] == a and type(a.aura) == "table"
                and a.aura.track_source and a.aura.source_id == source_id then
                w = w + 1
                if w ~= i then list[w] = a end
            end
        end
        for i = w + 1, n do
            list[i] = nil
        end
        if w == 0 then
            store._kr_mp_auras_by_source[source_id] = nil
            return nil
        end
    end
    return list
end

local function get_compacted_array(store, arr_key, dirty_key)
    if not store or not store._kr_mp_perf_ready then return nil end
    local arr = store[arr_key]
    if store[dirty_key] then
        compact_entity_array(arr, store.entities)
        store[dirty_key] = false
    end
    return arr
end

function M.get_live_enemies(store) return get_compacted_array(store, "_kr_mp_enemies", "_kr_mp_enemies_dirty") end
function M.get_live_units(store) return get_compacted_array(store, "_kr_mp_units", "_kr_mp_units_dirty") end
function M.get_live_towers(store) return get_compacted_array(store, "_kr_mp_towers", "_kr_mp_towers_dirty") end
function M.get_alive_cands(store) return get_compacted_array(store, "_kr_mp_alive_cands", "_kr_mp_alive_dirty") end

local function resync_tween_bucket(store, entity_ids)
    local arr = store._kr_mp_comp.tween
    local entities = store.entities
    local masks = store._kr_mp_masks
    if entity_ids then
        for i = 1, #entity_ids do
            local id = entity_ids[i]
            local e = entities[id]
            if e and e.tween then
                local m = masks[id] or 0
                if band(m, BIT_C_TWEEN) == 0 then
                    insert_sorted_unique(arr, e)
                    masks[id] = bor(m, BIT_C_TWEEN)
                end
            end
        end
    elseif store._kr_mp_orig_pairs then
        for id, e in store._kr_mp_orig_pairs(entities) do
            if e and e.tween then
                local m = masks[id] or 0
                if band(m, BIT_C_TWEEN) == 0 then
                    insert_sorted_unique(arr, e)
                    masks[id] = bor(m, BIT_C_TWEEN)
                end
            end
        end
    end
    store._kr_mp_tween_scan_needed = false
end

function M.get_comp_bucket(store, comp_name, entity_ids)
    if not store or not store._kr_mp_perf_ready or not comp_name then return nil end
    local comp = store._kr_mp_comp
    local arr = comp and comp[comp_name]
    if not arr then return nil end
    if comp_name == "tween" and store._kr_mp_tween_scan_needed then
        resync_tween_bucket(store, entity_ids)
    end
    if store._kr_mp_comp_dirty[comp_name] then
        compact_entity_array(arr, store.entities)
        store._kr_mp_comp_dirty[comp_name] = false
    end
    return arr
end

function M.pick_smallest_bucket(store, c1, c2, c3, entity_ids)
    if not store or not store._kr_mp_perf_ready then return nil end
    local best = nil
    local best_n = nil
    if c1 then
        local b = M.get_comp_bucket(store, c1, entity_ids)
        if b then best, best_n = b, #b end
    end
    if c2 then
        local b = M.get_comp_bucket(store, c2, entity_ids)
        if b and (not best_n or #b < best_n) then best, best_n = b, #b end
    end
    if c3 then
        local b = M.get_comp_bucket(store, c3, entity_ids)
        if b and (not best_n or #b < best_n) then best, best_n = b, #b end
    end
    return best
end

function M.filter_entities(hooks, entities, ...)
    return perf_sys.filter_entities(hooks, M, entities, ...)
end

function M.filter_entities_iter(hooks, entities, c1, c2, c3)
    return perf_sys.filter_entities_iter(hooks, M, entities, c1, c2, c3)
end

-- 2. O(1) per-target sys.mod_lifecycle:on_insert (eliminates #1 spike during mass slow/freeze bursts)
local function install_mod_lifecycle_fastpath(hooks, S_sys)
    local ml = S_sys and S_sys.mod_lifecycle
    if not ml or type(ml.on_insert) ~= "function" then return end
    local sim = require("simulation")
    hooks.wrap_once(ml, "on_insert", "perf_mod_lc", function(orig_on_insert)
        return function(self_ml, entity, store)
            if not entity or not entity.modifier then
                return true
            end
            if not store or not store._kr_mp_perf_ready then
                return orig_on_insert(self_ml, entity, store)
            end
            local this = entity
            local mod = this.modifier
            local target_id = mod.target_id
            local target = store.entities[target_id]
            local unit_bans = target and target.unit and target.unit.modifier_bans
            if unit_bans and (unit_bans[mod.type] or unit_bans[this.template_name]) then
                return false
            end

            local modifiers = M.get_target_modifiers(store, target_id)
            local mcnt = modifiers and #modifiers or 0
            if mcnt > 0 then
                local tname = this.template_name
                for i = 1, mcnt do
                    local m = modifiers[i]
                    local mb = m.modifier and m.modifier.bans
                    if mb and arr_contains(mb, tname) then
                        return false
                    end
                end
                if mod.remove_banned then
                    local tbans = mod.bans
                    local tbantypes = mod.ban_types
                    for i = 1, mcnt do
                        local m = modifiers[i]
                        if tbans and arr_contains(tbans, m.template_name) then
                            m.modifier.removed_by_ban = true
                            sim:queue_remove_entity(m)
                        end
                        if tbantypes and arr_contains(tbantypes, m.modifier.type) then
                            m.modifier.removed_by_ban = true
                            sim:queue_remove_entity(m)
                        end
                    end
                end
            end

            mod.ts = store.tick_ts
            if this.render and this.render.sprites then
                local sp = this.render.sprites
                for i = 1, #sp do
                    sp[i].ts = store.tick_ts
                end
            end

            if mcnt > 0 then
                local tname = this.template_name
                for i = 1, mcnt do
                    local m = modifiers[i]
                    if m.template_name == tname then
                        local mm = m.modifier
                        if mod.level == mm.level and mod.allows_duplicates then
                            return true
                        elseif mod.level > mm.level and mod.replaces_lower then
                            sim:queue_remove_entity(m)
                            if m.render and m.render.sprites and this.render and this.render.sprites then
                                local dst = this.render.sprites
                                local src = m.render.sprites
                                for j = 1, #dst do
                                    if src[j] then dst[j].ts = src[j].ts end
                                end
                            end
                        elseif mod.level == mm.level and mod.resets_same then
                            mm.ts = store.tick_ts
                            if mod.resets_same_tween and m.tween then
                                m.tween.ts = store.tick_ts - (mod.resets_same_tween_offset or 0)
                            end
                            return false
                        else
                            return false
                        end
                    end
                end
            end

            return true
        end
    end)
end

-- 3. O(1) modifier queries + compact enemy/unit/tower/health search fast-paths across all FL 8.2.0 utils* modules
local NON_SSO_UTILS_SET = {
    utils = true,
    utils_123 = true,
    utils_4 = true,
    utils_v = true,
}

local function wrap_entities_swap(hooks, tbl, fn_names, tag, getter)
    local is_enemy_swap = (tag == "perf_u_enemy")
    for i = 1, #fn_names do
        local fn_name = fn_names[i]
        if type(tbl[fn_name]) == "function" then
            hooks.wrap_once(tbl, fn_name, tag, function(orig_fn)
                return function(entities, ...)
                    local st = hooks.active_store
                    if st and entities == st.entities and st._kr_mp_perf_ready
                        and not (is_enemy_swap and hooks.is_possession_context and hooks.is_possession_context(st)) then
                        local compact = getter(st)
                        if compact then
                            return orig_fn(compact, ...)
                        end
                    end
                    return orig_fn(entities, ...)
                end
            end)
        end
    end
end

local function wrap_utils_module(hooks, mod_name, U)
    if type(U) ~= "table" then return end

    if type(U.has_modifiers) == "function" then
        hooks.wrap_once(U, "has_modifiers", "perf_u_mod", function(orig_fn)
            return function(store, entity, mod_name_arg)
                if not store or not store._kr_mp_perf_ready or not entity or entity.id == nil then
                    return orig_fn(store, entity, mod_name_arg)
                end
                local list = M.get_target_modifiers(store, entity.id)
                local out = {}
                if list then
                    local r = 0
                    for i = 1, #list do
                        local m = list[i]
                        if not mod_name_arg or mod_name_arg == m.template_name then
                            r = r + 1
                            out[r] = m
                        end
                    end
                end
                return #out > 0, out
            end
        end)
    end

    if type(U.get_modifiers) == "function" then
        hooks.wrap_once(U, "get_modifiers", "perf_u_mod", function(orig_fn)
            return function(store, entity, name_list)
                if not store or not store._kr_mp_perf_ready or not entity or entity.id == nil then
                    return orig_fn(store, entity, name_list)
                end
                local list = M.get_target_modifiers(store, entity.id)
                local out = {}
                if list then
                    local r = 0
                    for i = 1, #list do
                        local m = list[i]
                        if not name_list or arr_contains(name_list, m.template_name) then
                            r = r + 1
                            out[r] = m
                        end
                    end
                end
                return out
            end
        end)
    end

    if type(U.has_modifier_in_list) == "function" then
        hooks.wrap_once(U, "has_modifier_in_list", "perf_u_mod", function(orig_fn)
            return function(store, entity, name_list)
                if not store or not store._kr_mp_perf_ready or not entity or entity.id == nil then
                    return orig_fn(store, entity, name_list)
                end
                local list = M.get_target_modifiers(store, entity.id)
                if not list then return false end
                for i = 1, #list do
                    if arr_contains(name_list, list[i].template_name) then
                        return true
                    end
                end
                return false
            end
        end)
    end

    if type(U.has_modifier_types) == "function" then
        hooks.wrap_once(U, "has_modifier_types", "perf_u_mod", function(orig_fn)
            return function(store, entity, ...)
                if not store or not store._kr_mp_perf_ready or not entity or entity.id == nil then
                    return orig_fn(store, entity, ...)
                end
                local list = M.get_target_modifiers(store, entity.id)
                local out = {}
                if list then
                    local types = { ... }
                    local r = 0
                    for i = 1, #list do
                        local m = list[i]
                        if arr_contains(types, m.modifier.type) then
                            r = r + 1
                            out[r] = m
                        end
                    end
                end
                return #out > 0, out
            end
        end)
    end

    -- ALL utils* (including KR5/57/6/PLD): path-enemy & tower scans never use SSO in FL 8.2.0
    wrap_entities_swap(hooks, U, { "find_enemies_in_paths", "find_paths_with_enemies" }, "perf_u_enemy", M.get_live_enemies)
    wrap_entities_swap(hooks, U, { "find_towers_in_range", "find_towers" }, "perf_u_tower", M.get_live_towers)

    -- utils_pld extra non-SSO enemy scans
    if mod_name == "utils_pld" then
        wrap_entities_swap(hooks, U, { "find_custom_enemy", "find_rearmost_enemy" }, "perf_u_enemy", M.get_live_enemies)
    end

    -- Non-SSO utils* (KR1/2/3/4/V): exact same-tick AABB pre-filter + compact enemies/units/health
    if NON_SSO_UTILS_SET[mod_name] then
        perf_sys.wrap_entities_aabb_swap(hooks, U,
            { "find_enemies_in_range", "find_random_enemy", "find_nearest_enemy", "find_enemy_group" },
            "perf_u_enemy", M.get_live_enemies, false)
        perf_sys.wrap_entities_aabb_swap(hooks, U,
            { "find_foremost_enemy" },
            "perf_u_enemy", M.get_live_enemies, true)
        perf_sys.wrap_entities_aabb_swap(hooks, U,
            { "find_soldiers_in_range", "find_nearest_soldier", "find_targets_in_range" },
            "perf_u_unit", M.get_live_units, false)
        perf_sys.wrap_entities_aabb_swap(hooks, U,
            { "find_first_target", "find_random_target" },
            "perf_u_health", function(st) return M.get_comp_bucket(st, "health") end, false)
    end
end

-- 4. O(1) script_utils* modifier & aura removal/visibility helpers
local function wrap_script_utils_module(hooks, SU)
    if type(SU) ~= "table" then return end
    local sim = require("simulation")
    local ok_u, U_base = pcall(require, "utils")

    if type(SU.remove_modifiers) == "function" then
        hooks.wrap_once(SU, "remove_modifiers", "perf_su_mod", function(orig_fn)
            return function(store, entity, mod_name, exclude_name)
                if not store or not store._kr_mp_perf_ready or not entity or entity.id == nil then
                    return orig_fn(store, entity, mod_name, exclude_name)
                end
                local list = M.get_target_modifiers(store, entity.id)
                if not list then return end
                for i = 1, #list do
                    local m = list[i]
                    if (not mod_name or mod_name == m.template_name)
                        and (not exclude_name or exclude_name ~= m.template_name) then
                        sim:queue_remove_entity(m)
                    end
                end
            end
        end)
    end

    if type(SU.remove_modifiers_by_type) == "function" then
        hooks.wrap_once(SU, "remove_modifiers_by_type", "perf_su_mod", function(orig_fn)
            return function(store, entity, mod_type, exclude_name)
                if not store or not store._kr_mp_perf_ready or not entity or entity.id == nil then
                    return orig_fn(store, entity, mod_type, exclude_name)
                end
                local list = M.get_target_modifiers(store, entity.id)
                if not list then return end
                for i = 1, #list do
                    local m = list[i]
                    if m.modifier.mod_type == mod_type
                        and (not exclude_name or exclude_name ~= m.template_name) then
                        sim:queue_remove_entity(m)
                    end
                end
            end
        end)
    end

    if type(SU.remove_auras) == "function" then
        hooks.wrap_once(SU, "remove_auras", "perf_su_aura", function(orig_fn)
            return function(store, entity)
                if not store or not store._kr_mp_perf_ready or not entity or entity.id == nil then
                    return orig_fn(store, entity)
                end
                local list = M.get_source_auras(store, entity.id)
                if not list then return end
                for i = 1, #list do
                    sim:queue_remove_entity(list[i])
                end
            end
        end)
    end

    if ok_u and U_base and type(U_base.sprites_hide) == "function" then
        if type(SU.hide_modifiers) == "function" then
            hooks.wrap_once(SU, "hide_modifiers", "perf_su_mod", function(orig_fn)
                return function(store, entity, keep, exclude_mod)
                    if not store or not store._kr_mp_perf_ready or not entity or entity.id == nil then
                        return orig_fn(store, entity, keep, exclude_mod)
                    end
                    local list = M.get_target_modifiers(store, entity.id)
                    if not list then return end
                    for i = 1, #list do
                        local m = list[i]
                        if m ~= exclude_mod then
                            U_base.sprites_hide(m, nil, nil, keep)
                        end
                    end
                end
            end)
        end
        if type(SU.hide_auras) == "function" then
            hooks.wrap_once(SU, "hide_auras", "perf_su_aura", function(orig_fn)
                return function(store, entity, keep)
                    if not store or not store._kr_mp_perf_ready or not entity or entity.id == nil then
                        return orig_fn(store, entity, keep)
                    end
                    local list = M.get_source_auras(store, entity.id)
                    if not list then return end
                    for i = 1, #list do
                        U_base.sprites_hide(list[i], nil, nil, keep)
                    end
                end
            end)
        end
    end

    if ok_u and U_base and type(U_base.sprites_show) == "function" then
        if type(SU.show_modifiers) == "function" then
            hooks.wrap_once(SU, "show_modifiers", "perf_su_mod", function(orig_fn)
                return function(store, entity, restore, exclude_mod)
                    if not store or not store._kr_mp_perf_ready or not entity or entity.id == nil then
                        return orig_fn(store, entity, restore, exclude_mod)
                    end
                    local list = M.get_target_modifiers(store, entity.id)
                    if not list then return end
                    for i = 1, #list do
                        local m = list[i]
                        if m ~= exclude_mod then
                            U_base.sprites_show(m, nil, nil, restore)
                        end
                    end
                end
            end)
        end
        if type(SU.show_auras) == "function" then
            hooks.wrap_once(SU, "show_auras", "perf_su_aura", function(orig_fn)
                return function(store, entity, restore)
                    if not store or not store._kr_mp_perf_ready or not entity or entity.id == nil then
                        return orig_fn(store, entity, restore)
                    end
                    local list = M.get_source_auras(store, entity.id)
                    if not list then return end
                    for i = 1, #list do
                        U_base.sprites_show(list[i], nil, nil, restore)
                    end
                end
            end)
        end
    end
end

-- 5. Zero-allocation LU.has_alive_enemies fast-path for level_utils / level_utils_5 / 57 / 6
local function wrap_level_utils_module(hooks, LU, mode)
    if type(LU) ~= "table" or type(LU.has_alive_enemies) ~= "function" then return end
    local is_kr1234 = (mode == "kr1234")
    local check_kr3_faerie = (mode == "kr57_6")
    hooks.wrap_once(LU, "has_alive_enemies", "perf_lu_alive", function(orig_fn)
        return function(store, excluded_templates)
            if not store or not store._kr_mp_perf_ready then
                return orig_fn(store, excluded_templates)
            end
            local cands = M.get_alive_cands(store)
            local scnt = 0
            local allow_faerie = (not check_kr3_faerie) or (not not IS_KR3)
            if cands then
                for i = 1, #cands do
                    local e = cands[i]
                    if not (e._possession_skill_active or e._possession_skill_effect) then
                        local ms = e.main_script
                        if ms and (ms.co or (ms.runs and ms.runs > 0)) then
                            local alive_kind = (e.enemy and e.health and not e.health.dead)
                                or (e.enemy and e.death_spawns)
                                or (e.spawner and not e.spawner.eternal)
                                or (e.picked_enemies and #e.picked_enemies > 0)
                                or (e.tunnel and #e.tunnel.picked_enemies > 0)
                                or (allow_faerie and e.template_name == "nav_faerie")
                            if alive_kind then
                                local ok = true
                                if is_kr1234 then
                                    if (e.enemy and e.enemy.ignore_victory) or e.template_name == "bullywag_spawner" then
                                        ok = false
                                    end
                                end
                                if ok and excluded_templates and arr_contains(excluded_templates, e.template_name) then
                                    ok = false
                                end
                                if ok then
                                    scnt = scnt + 1
                                end
                            end
                        end
                    end
                end
            end

            local pcnt = 0
            local pending = store.pending_inserts
            if pending then
                for i = 1, #pending do
                    local e = pending[i]
                    if e and not (e._possession_skill_active or e._possession_skill_effect) then
                        if is_kr1234 then
                            if (e.enemy and not e.enemy.ignore_victory) or e.template_name == "nav_faerie" then
                                pcnt = pcnt + 1
                            end
                        else
                            if e.enemy or (allow_faerie and e.template_name == "nav_faerie") then
                                pcnt = pcnt + 1
                            end
                        end
                    end
                end
            end

            if scnt > 0 or pcnt > 0 then
                if store._graveyards_check_ts then
                    store._graveyards_check_ts = nil
                end
                return true, scnt, pcnt
            end
            return orig_fn(store, excluded_templates)
        end
    end)
end

function M.install_core(hooks)
    hooks.perf_ref = M
    if hooks.register_runtime_refresher then
        hooks:register_runtime_refresher("perf_utils", M.install_util_hooks)
    end
    perf_sys.install_table_filter_fastpath(hooks)
    local fast_dc = perf_sys.make_fast_deepclone(hooks.orig_pairs)
    M.fast_deepclone = fast_dc
    perf_sys.install_entity_db_clone_accel(hooks, M, fast_dc)
end

local seen_utils = setmetatable({}, { __mode = "k" })
local seen_script_utils = setmetatable({}, { __mode = "k" })
local seen_utils_lh = setmetatable({}, { __mode = "k" })
local seen_level_utils = setmetatable({}, { __mode = "k" })
local LEVEL_UTILS_MODES = {
    level_utils = "kr1234",
    level_utils_5 = "kr5",
    level_utils_57 = "kr57_6",
    level_utils_6 = "kr57_6",
}

function M.install_util_hooks(hooks)
    hooks.perf_ref = M
    if hooks.register_runtime_refresher then
        hooks:register_runtime_refresher("perf_utils", M.install_util_hooks)
    end
    local orig_pairs = hooks.orig_pairs
    local util_names = hooks.FL_UTILS_MODULES or {}
    for i = 1, #util_names do
        local uname = util_names[i]
        local U = package.loaded[uname]
        if type(U) == "table" then seen_utils[U] = uname end
    end
    for U, uname in orig_pairs(seen_utils) do wrap_utils_module(hooks, uname, U) end

    local ULH = package.loaded["utils_lh"]
    if type(ULH) == "table" then seen_utils_lh[ULH] = true end
    for ulh_tbl in orig_pairs(seen_utils_lh) do
        wrap_entities_swap(hooks, ulh_tbl, { "find_first_enemy" }, "perf_u_enemy", M.get_live_enemies)
    end

    for mod_name, mod_tbl in orig_pairs(package.loaded) do
        if type(mod_name) == "string" and type(mod_tbl) == "table" and mod_name:find("^script_utils") then
            seen_script_utils[mod_tbl] = true
        end
    end
    for su_tbl in orig_pairs(seen_script_utils) do wrap_script_utils_module(hooks, su_tbl) end

    for lu_name, mode in orig_pairs(LEVEL_UTILS_MODES) do
        local LU = package.loaded[lu_name]
        if type(LU) == "table" then seen_level_utils[LU] = mode end
    end
    for lu_tbl, mode in orig_pairs(seen_level_utils) do wrap_level_utils_module(hooks, lu_tbl, mode) end

    perf_sys.install_possession_hooks(hooks, M)
end

function M.install_sim(hooks, S_sys)
    install_mod_lifecycle_fastpath(hooks, S_sys)
    perf_sys.install_sim_systems(hooks, S_sys, M)
    M.install_util_hooks(hooks)
end

return M
