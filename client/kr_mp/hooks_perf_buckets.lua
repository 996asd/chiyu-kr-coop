-- KR-MP Deterministic O(1) Entity Indexes & 60Hz Compact Component Buckets
-- Split from hooks_perf.lua to keep all client/kr_mp/*.lua modules well under 1,000 lines.
-- Maintains canonical ascending e.id order across:
--   * 7 compact component buckets: health, render, tween, timed, nav_path, particle_system, tower
--   * Sim-only combat indexes: modifiers_by_target, auras_by_source, enemies, units, towers, alive_cands
--   * Zero-closure stateless single-component iterators for 60Hz E:filter_iter systems
local bit = require("bit")
local band = bit.band
local bor = bit.bor
local bnot = bit.bnot
local math_floor = math.floor
local det_math = require("kr_mp.det_math")
local stable_sort = det_math.stable_sort

local M = {}

local BIT_ENEMY = 1
local BIT_UNIT = 2
local BIT_TOWER = 4
local BIT_ALIVE = 8
local BIT_C_HEALTH = 16
local BIT_C_RENDER = 32
local BIT_C_TWEEN = 64
local BIT_C_TIMED = 128
local BIT_C_NAV_PATH = 256
local BIT_C_PARTICLE = 512
local BIT_C_TOWER = 1024

-- All 60Hz E:filter_iter & direct hot-system component buckets (ascending e.id, sim + local entities)
local COMP_NAMES = {
    "health", "render", "tween", "timed", "nav_path", "particle_system", "tower",
}
local COMP_BITS = {
    health = BIT_C_HEALTH,
    render = BIT_C_RENDER,
    tween = BIT_C_TWEEN,
    timed = BIT_C_TIMED,
    nav_path = BIT_C_NAV_PATH,
    particle_system = BIT_C_PARTICLE,
    tower = BIT_C_TOWER,
}

M.COMP_NAMES = COMP_NAMES
M.COMP_BITS = COMP_BITS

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

local function cmp_ent_id(a, b)
    return a.id < b.id
end

-- Pre-built zero-closure stateless iterators for single-component 60Hz bucket scans.
-- Uses per-bucket cursor hint in store._kr_mp_comp_hint (keeps bucket array 100% pure numeric!)
-- with O(log N) binary-search fallback so nested loops and mid-loop mutations stay 100% exact.
local function make_comp_bucket_iter(comp_name)
    return function(st, prev_id)
        local bucket = st._kr_mp_comp[comp_name]
        local n = #bucket
        if n == 0 then return nil end
        local entities = st.entities
        local hints = st._kr_mp_comp_hint
        local idx
        if prev_id == nil then
            idx = 1
        else
            local h = hints[comp_name]
            if h and h <= n then
                local he = bucket[h]
                if he and he.id == prev_id then
                    idx = h + 1
                end
            end
            if not idx then
                local lo, hi = 1, n + 1
                while lo < hi do
                    local mid = math_floor((lo + hi) * 0.5)
                    local me = bucket[mid]
                    if (me and me.id or 0) <= prev_id then
                        lo = mid + 1
                    else
                        hi = mid
                    end
                end
                idx = lo
            end
        end
        while idx <= n do
            local e = bucket[idx]
            if e then
                local id = e.id
                if id ~= nil and entities[id] == e and e[comp_name] then
                    hints[comp_name] = idx
                    return id, e
                end
            end
            idx = idx + 1
        end
        return nil
    end
end

local COMP_BUCKET_ITERS = {}
for i = 1, #COMP_NAMES do
    local cn = COMP_NAMES[i]
    COMP_BUCKET_ITERS[cn] = make_comp_bucket_iter(cn)
end
M.COMP_BUCKET_ITERS = COMP_BUCKET_ITERS

function M.reset(store, orig_pairs)
    if type(store) ~= "table" then return end
    local enemies = {}
    local units = {}
    local towers = {}
    local alive_cands = {}
    local comp = {}
    local comp_dirty = {}
    local comp_resync = {}
    local comp_hint = {}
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
        comp_resync[cn] = false
        comp_hint[cn] = 0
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
    store._kr_mp_comp_resync = comp_resync
    store._kr_mp_comp_hint = comp_hint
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
            stable_sort(init_list, cmp_ent_id)
        end
        for i = 1, n do
            M.on_insert(store, init_list[i])
        end
    end
end

function M.mark_comp_scan_needed(store, comp_name)
    if not store or not store._kr_mp_perf_ready or not comp_name then return end
    if COMP_BITS[comp_name] then
        local resync = store._kr_mp_comp_resync
        if resync then resync[comp_name] = true end
        if comp_name == "tween" then
            store._kr_mp_tween_scan_needed = true
        end
    end
end

function M.mark_tween_scan_needed(store)
    M.mark_comp_scan_needed(store, "tween")
end

function M.on_add_comp(store, entity, comp_name)
    if not store or not store._kr_mp_perf_ready or not comp_name then return end
    local cbit = COMP_BITS[comp_name]
    if not cbit then return end
    local eid = entity and entity.id
    if eid ~= nil and store.entities and store.entities[eid] == entity then
        local masks = store._kr_mp_masks
        local m = (masks and masks[eid]) or 0
        if band(m, cbit) == 0 then
            insert_sorted_unique(store._kr_mp_comp[comp_name], entity)
            if masks then masks[eid] = bor(m, cbit) end
        end
        return
    end
    M.mark_comp_scan_needed(store, comp_name)
end

function M.on_insert(store, e)
    if not store or not store._kr_mp_perf_ready or not e then return end
    local mask = 0
    local comp = store._kr_mp_comp

    -- Component buckets include BOTH simulation and local UI/visual entities (ascending e.id order)
    if e.render then insert_sorted_unique(comp.render, e); mask = bor(mask, BIT_C_RENDER) end
    if e.health then insert_sorted_unique(comp.health, e); mask = bor(mask, BIT_C_HEALTH) end
    if e.tween then insert_sorted_unique(comp.tween, e); mask = bor(mask, BIT_C_TWEEN) end
    if e.timed then insert_sorted_unique(comp.timed, e); mask = bor(mask, BIT_C_TIMED) end
    if e.nav_path then insert_sorted_unique(comp.nav_path, e); mask = bor(mask, BIT_C_NAV_PATH) end
    if e.particle_system then insert_sorted_unique(comp.particle_system, e); mask = bor(mask, BIT_C_PARTICLE) end
    if e.tower then insert_sorted_unique(comp.tower, e); mask = bor(mask, BIT_C_TOWER) end

    -- Simulation-only combat indexes skip local UI preview entities (zero foreign keys on e)
    local eid = e.id
    if not e._kr_mp_local then
        if e.modifier then
            local tid = e.modifier.target_id
            if tid ~= nil then
                local by_t = store._kr_mp_mods_by_target
                local list = by_t[tid]
                if not list then by_t[tid] = { e } else insert_sorted_unique(list, e) end
                store._kr_mp_mod_tid[eid] = tid
            end
        end
        if type(e.aura) == "table" and e.aura.track_source and e.aura.source_id ~= nil then
            local sid = e.aura.source_id
            local by_s = store._kr_mp_auras_by_source
            local list = by_s[sid]
            if not list then by_s[sid] = { e } else insert_sorted_unique(list, e) end
            store._kr_mp_aura_sid[eid] = sid
        end
        if e.enemy then insert_sorted_unique(store._kr_mp_enemies, e); mask = bor(mask, BIT_ENEMY) end
        if e.enemy or e.soldier then insert_sorted_unique(store._kr_mp_units, e); mask = bor(mask, BIT_UNIT) end
        if e.tower then insert_sorted_unique(store._kr_mp_towers, e); mask = bor(mask, BIT_TOWER) end
        if is_alive_candidate(e) then insert_sorted_unique(store._kr_mp_alive_cands, e); mask = bor(mask, BIT_ALIVE) end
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
    if band(mask, BIT_C_TIMED) ~= 0 then dirty.timed = true end
    if band(mask, BIT_C_NAV_PATH) ~= 0 then dirty.nav_path = true end
    if band(mask, BIT_C_PARTICLE) ~= 0 then dirty.particle_system = true end
    if band(mask, BIT_C_TOWER) ~= 0 then dirty.tower = true end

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
        mask = band(mask, bnot(BIT_ENEMY))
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
    if not store or not store._kr_mp_perf_ready or target_id == nil then return nil end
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
        for i = w + 1, n do list[i] = nil end
        if w == 0 then
            store._kr_mp_mods_by_target[target_id] = nil
            return nil
        end
    end
    return list
end

function M.get_source_auras(store, source_id)
    if not store or not store._kr_mp_perf_ready or source_id == nil then return nil end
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
        for i = w + 1, n do list[i] = nil end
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

local function resync_comp_bucket(store, comp_name, entity_ids)
    local cbit = COMP_BITS[comp_name]
    if not cbit then return end
    local arr = store._kr_mp_comp[comp_name]
    local entities = store.entities
    local masks = store._kr_mp_masks
    if entity_ids then
        for i = 1, #entity_ids do
            local id = entity_ids[i]
            local e = entities[id]
            if e and e[comp_name] then
                local m = masks[id] or 0
                if band(m, cbit) == 0 then
                    insert_sorted_unique(arr, e)
                    masks[id] = bor(m, cbit)
                end
            end
        end
    elseif store._kr_mp_orig_pairs then
        for id, e in store._kr_mp_orig_pairs(entities) do
            if e and e[comp_name] then
                local m = masks[id] or 0
                if band(m, cbit) == 0 then
                    insert_sorted_unique(arr, e)
                    masks[id] = bor(m, cbit)
                end
            end
        end
    end
    local resync = store._kr_mp_comp_resync
    if resync then resync[comp_name] = false end
    if comp_name == "tween" then
        store._kr_mp_tween_scan_needed = false
    end
end

function M.get_comp_bucket(store, comp_name, entity_ids)
    if not store or not store._kr_mp_perf_ready or not comp_name then return nil end
    local comp = store._kr_mp_comp
    local arr = comp and comp[comp_name]
    if not arr then return nil end
    local resync = store._kr_mp_comp_resync
    if (resync and resync[comp_name]) or (comp_name == "tween" and store._kr_mp_tween_scan_needed) then
        resync_comp_bucket(store, comp_name, entity_ids)
    end
    if store._kr_mp_comp_dirty[comp_name] then
        compact_entity_array(arr, store.entities)
        store._kr_mp_comp_dirty[comp_name] = false
    end
    return arr
end

function M.pick_smallest_bucket(store, c1, c2, c3, entity_ids)
    if not store or not store._kr_mp_perf_ready then return nil end
    local best, best_n = nil, nil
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

function M.get_single_bucket_iter(store, comp_name, entity_ids)
    local iter_fn = COMP_BUCKET_ITERS[comp_name]
    if not iter_fn then return nil end
    local bucket = M.get_comp_bucket(store, comp_name, entity_ids)
    if not bucket then return nil end
    return iter_fn, store, nil
end

return M
