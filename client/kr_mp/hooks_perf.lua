-- KR-MP Deterministic Simulation Performance Indexes & Hot-Path Accelerators
-- Eliminates FL 8.2.0's O(N^2) full-entity-table scans across modifiers, auras, enemies,
-- soldiers/units, towers, and E:filter_iter component systems while preserving exact ascending e.id determinism.
-- Core O(1) indexes and 60Hz compact component buckets live in hooks_perf_buckets.lua.
local perf_buckets = require("kr_mp.hooks_perf_buckets")
local perf_sys = require("kr_mp.hooks_perf_sys")

local M = {}

local EMPTY_MOD_LIST = {}

local function arr_contains(t, val)
    if type(t) ~= "table" then return false end
    local n = #t
    for i = 1, n do
        if t[i] == val then return true end
    end
    return false
end

-- Delegate O(1) index & compact component bucket management to hooks_perf_buckets.lua
M.COMP_NAMES = perf_buckets.COMP_NAMES
M.COMP_BITS = perf_buckets.COMP_BITS
M.reset = perf_buckets.reset
M.mark_comp_scan_needed = perf_buckets.mark_comp_scan_needed
M.mark_tween_scan_needed = perf_buckets.mark_tween_scan_needed
M.on_add_comp = perf_buckets.on_add_comp
M.on_insert = perf_buckets.on_insert
M.on_remove = perf_buckets.on_remove
M.sync_entity_faction = perf_buckets.sync_entity_faction
M.get_target_modifiers = perf_buckets.get_target_modifiers
M.get_source_auras = perf_buckets.get_source_auras
M.get_live_enemies = perf_buckets.get_live_enemies
M.get_live_units = perf_buckets.get_live_units
M.get_live_towers = perf_buckets.get_live_towers
M.get_alive_cands = perf_buckets.get_alive_cands
M.get_comp_bucket = perf_buckets.get_comp_bucket
M.pick_smallest_bucket = perf_buckets.pick_smallest_bucket
M.get_single_bucket_iter = perf_buckets.get_single_bucket_iter

function M.filter_entities(hooks, entities, c1, c2, c3, c4, c5)
    return perf_sys.filter_entities(hooks, M, entities, c1, c2, c3, c4, c5)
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
                return function(entities, a2, a3, a4, a5, a6, a7, a8, a9, a10)
                    local st = hooks.active_store
                    if st and entities == st.entities and st._kr_mp_perf_ready
                        and not (is_enemy_swap and hooks.is_possession_context and hooks.is_possession_context(st)) then
                        local compact = getter(st)
                        if compact then
                            return orig_fn(compact, a2, a3, a4, a5, a6, a7, a8, a9, a10)
                        end
                    end
                    return orig_fn(entities, a2, a3, a4, a5, a6, a7, a8, a9, a10)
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
                if not list then return false, EMPTY_MOD_LIST end
                local out = nil
                local r = 0
                for i = 1, #list do
                    local m = list[i]
                    if not mod_name_arg or mod_name_arg == m.template_name then
                        if not out then out = {} end
                        r = r + 1
                        out[r] = m
                    end
                end
                if r == 0 then return false, EMPTY_MOD_LIST end
                return true, out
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
            return function(store, entity, t1, t2, t3, t4, t5, t6)
                if not store or not store._kr_mp_perf_ready or not entity or entity.id == nil then
                    return orig_fn(store, entity, t1, t2, t3, t4, t5, t6)
                end
                local list = M.get_target_modifiers(store, entity.id)
                if not list then return false, EMPTY_MOD_LIST end
                local out = nil
                local r = 0
                for i = 1, #list do
                    local m = list[i]
                    local mt = m.modifier.type
                    if mt ~= nil and (mt == t1 or mt == t2 or mt == t3 or mt == t4 or mt == t5 or mt == t6) then
                        if not out then out = {} end
                        r = r + 1
                        out[r] = m
                    end
                end
                if r == 0 then return false, EMPTY_MOD_LIST end
                return true, out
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
