-- KR-MP Deterministic Simulation Performance Indexes & Hot-Path Accelerators
-- Eliminates FL 8.2.0's O(N^2) full-entity-table scans during crowd/control-skill bursts
-- (e.g. hero_eiskalt coldfury/frosty/ultimate) while preserving exact ascending e.id determinism.
local M = {}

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
    store._kr_mp_mods_by_target = {}
    store._kr_mp_enemies = {}
    store._kr_mp_enemies_dirty = false
    store._kr_mp_alive_cands = {}
    store._kr_mp_alive_dirty = false
    store._kr_mp_perf_ready = true

    if type(store.entities) == "table" and type(orig_pairs) == "function" then
        local init_list = {}
        local n = 0
        for id, e in orig_pairs(store.entities) do
            if type(id) == "number" and e and e.id == id and not e._kr_mp_local then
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

function M.on_insert(store, e)
    if not store or not store._kr_mp_perf_ready or not e or e._kr_mp_local then return end
    if e.modifier then
        local tid = e.modifier.target_id
        if tid ~= nil then
            local by_t = store._kr_mp_mods_by_target
            local list = by_t[tid]
            if not list then
                list = { e }
                by_t[tid] = list
            else
                insert_sorted_unique(list, e)
            end
            e._kr_mp_mod_tid = tid
        end
    end
    if e.enemy then
        insert_sorted_unique(store._kr_mp_enemies, e)
    end
    if is_alive_candidate(e) then
        insert_sorted_unique(store._kr_mp_alive_cands, e)
        e._kr_mp_in_alive_cands = true
    end
end

function M.on_remove(store, e)
    if not store or not store._kr_mp_perf_ready or not e or e._kr_mp_local then return end
    if e.modifier then
        local tid = e._kr_mp_mod_tid
        if tid == nil then tid = e.modifier.target_id end
        if tid ~= nil then
            local by_t = store._kr_mp_mods_by_target
            local list = by_t and by_t[tid]
            if list then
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
                if w == 0 then
                    by_t[tid] = nil
                end
            end
        end
        e._kr_mp_mod_tid = nil
    end
    if e.enemy then
        store._kr_mp_enemies_dirty = true
    end
    if e._kr_mp_in_alive_cands then
        store._kr_mp_alive_dirty = true
        e._kr_mp_in_alive_cands = nil
    end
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
    -- Validate live membership & unchanged target_id (self-healing if any script mutated target_id)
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

function M.get_live_enemies(store)
    if not store or not store._kr_mp_perf_ready then return nil end
    local arr = store._kr_mp_enemies
    if store._kr_mp_enemies_dirty then
        compact_entity_array(arr, store.entities)
        store._kr_mp_enemies_dirty = false
    end
    return arr
end

function M.get_alive_cands(store)
    if not store or not store._kr_mp_perf_ready then return nil end
    local arr = store._kr_mp_alive_cands
    if store._kr_mp_alive_dirty then
        compact_entity_array(arr, store.entities)
        store._kr_mp_alive_dirty = false
    end
    return arr
end

-- 1. Direct array fast-path for table.filter(store.entities, fn) — zero iterator closure & JIT-friendly
local function install_table_filter_fastpath(hooks)
    pcall(require, "klua.table")
    if type(table.filter) ~= "function" then return end
    hooks.wrap_once(table, "filter", "perf_tfilter", function(orig_filter)
        return function(t, filter)
            local st = hooks.active_store
            if st and t == st.entities then
                local ids = hooks.entity_ids
                local out = {}
                local r = 0
                local n = #ids
                for i = 1, n do
                    local id = ids[i]
                    local v = t[id]
                    if v ~= nil and filter(id, v) then
                        r = r + 1
                        out[r] = v
                    end
                end
                return out
            end
            return orig_filter(t, filter)
        end
    end)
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

-- 3. O(1) modifier queries + live-enemy search fast-paths across all FL 8.2.0 utils* modules
local ALL_UTILS_MODS = {
    "utils", "utils_123", "utils_4", "utils_5", "utils_57", "utils_6", "utils_pld", "utils_v",
}
local NON_SSO_UTILS_SET = {
    utils = true,
    utils_123 = true,
    utils_4 = true,
    utils_v = true,
}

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

    -- For KR1/2/3/4/V utils (which do NOT use SSO:filter), swap entities -> compact live_enemies array
    if NON_SSO_UTILS_SET[mod_name] then
        for _, fn_name in ipairs({ "find_enemies_in_range", "find_random_enemy", "find_enemies_in_paths", "find_foremost_enemy" }) do
            if type(U[fn_name]) == "function" then
                hooks.wrap_once(U, fn_name, "perf_u_enemy", function(orig_fn)
                    return function(entities, ...)
                        local st = hooks.active_store
                        if st and entities == st.entities and st._kr_mp_perf_ready then
                            local enemies = M.get_live_enemies(st)
                            if enemies then
                                return orig_fn(enemies, ...)
                            end
                        end
                        return orig_fn(entities, ...)
                    end
                end)
            end
        end
    end
end

-- 4. O(1) script_utils* modifier removal/visibility helpers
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

    if ok_u and U_base and type(U_base.sprites_hide) == "function" and type(SU.hide_modifiers) == "function" then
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

    if ok_u and U_base and type(U_base.sprites_show) == "function" and type(SU.show_modifiers) == "function" then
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
end

-- 5. Zero-allocation LU.has_alive_enemies fast-path for level_utils & level_utils_5
local function wrap_level_utils_module(hooks, LU, is_kr1234)
    if type(LU) ~= "table" or type(LU.has_alive_enemies) ~= "function" then return end
    hooks.wrap_once(LU, "has_alive_enemies", "perf_lu_alive", function(orig_fn)
        return function(store, excluded_templates)
            if not store or not store._kr_mp_perf_ready then
                return orig_fn(store, excluded_templates)
            end
            local cands = M.get_alive_cands(store)
            local scnt = 0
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
                                or (e.template_name == "nav_faerie")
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
                            if e.enemy or e.template_name == "nav_faerie" then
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
            -- Zero alive/pending enemies: delegate to original for exact graveyard timeout semantics
            return orig_fn(store, excluded_templates)
        end
    end)
end

function M.install_core(hooks)
    install_table_filter_fastpath(hooks)
end

function M.install_sim(hooks, S_sys)
    install_mod_lifecycle_fastpath(hooks, S_sys)
    for _, uname in ipairs(ALL_UTILS_MODS) do
        local U = package.loaded[uname]
        if type(U) == "table" then
            wrap_utils_module(hooks, uname, U)
        end
    end
    for mod_name, mod_tbl in hooks.orig_pairs(package.loaded) do
        if type(mod_name) == "string" and type(mod_tbl) == "table" then
            if mod_name:find("^script_utils") then
                wrap_script_utils_module(hooks, mod_tbl)
            end
        end
    end
    if type(package.loaded["level_utils"]) == "table" then
        wrap_level_utils_module(hooks, package.loaded["level_utils"], true)
    end
    if type(package.loaded["level_utils_5"]) == "table" then
        wrap_level_utils_module(hooks, package.loaded["level_utils_5"], false)
    end
end

return M
