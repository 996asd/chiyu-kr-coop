-- KR-MP FL 8.2.0 Deterministic Environment & Entity-DB Lifecycle Guards
-- Owns canonical 60Hz/viewport setup, pristine template & module-singleton snapshots
-- (scripts_123.dove43_config, balance/balance.towers), hero_enhance_mod isolation,
-- and dual-layer E:load() guards that prevent orphaned utils_5/script_utils_5 splits.
local cross_arch = require("kr_mp.hooks_cross_arch")
local ok_bit, bit_mod = pcall(require, "bit")
local band = (ok_bit and type(bit_mod) == "table" and type(bit_mod.band) == "function") and bit_mod.band or nil

local M = {}

local ANIM_DB_MODULES = { "animation_db", "animation_db_5", "klove.animation_db" }
local MAGE_BRILLIANCE_BULLETS = { "bolt_1", "bolt_2", "bolt_3", "bolt_archmage", "bolt_necromancer" }
local PRESERVED_UTIL_NAMES = { "utils_5", "script_utils_5", "script_utils" }
-- All FL 8.2.0 script modules that share/overwrite mutable `scripts*` tables across E:load().
-- hero_enhance_mod:clear_hero_script_packages() misses game_scripts-45 / 45e / 45h / 55 / 56 / 57 / 6 / upgrades_FL etc.,
-- causing 2nd+ E:load() (e.g. after lobby hero-skills or Match 1) to bind elves_soldier_harasser to game_scripts-45e's
-- overwritten scripts_5.kr4_soldier_barrack (script_utils_pld barrack_courage heal) while 1st E:load() binds game_scripts-45!
local FL_SHARED_SCRIPT_PACKAGES = {
    "scripts", "scripts_123", "scripts_4", "scripts_5",
    "scripts_55", "scripts_56", "scripts_57", "scripts_6", "scripts_pld", "scripts_v",
    "game_scripts", "game_scripts-1", "game_scripts-1-rebbborn", "game_scripts-2",
    "game_scripts-4", "game_scripts-5", "game_scripts-40", "game_scripts-43",
    "game_scripts-45", "game_scripts-45e", "game_scripts-45h",
    "game_scripts-55", "game_scripts-56", "game_scripts-57", "game_scripts-5_pld",
    "game_scripts-6", "game_scripts-v", "game_scripts_2", "game_scripts_3",
    "game_scripts_4", "game_scripts_conquest", "game_scripts_v1",
    "custom_scripts_0", "custom_scripts_1", "custom_scripts_2",
    "upgrade_scripts3", "upgrades_FL", "upgrades_lockson",
}
local NIL_SENTINEL = {}
local VOLTAIRE_TEMPLATES = { "hero_voltaire", "hero_voltaire_2" }
local RUNTIME_MUTATED_TEMPLATES = {
    { name = "decal_light_priestess_skill_a", comps = { "aura" } },
    { name = "b_volt", comps = { "bullet" } },
    { name = "mini_tesla", fields = { "attack_count" } },
    { name = "mod_stun_volt", comps = { "modifier" } },
    { name = "fx_b_volt_hit", comps = { "render" } },
    { name = "dracolich_spine", comps = { "bullet" } },
    { name = "fireball_dracolich", comps = { "bullet" } },
    { name = "mod_shotgun_bullets", comps = { "modifier", "bullet" } },
    { name = "hero_baby_malik", comps = { "hero" } },
    { name = "power_aspect_of_sol_control", fields = { "id_enemy" } },
}
local BALANCE_SINGLETON_MODS = {
    "balance/balance",
    "data/balance/balance_6",
    "data.balance.balance_6",
}

local clean_tpl_backups = nil
local clean_module_singletons = {
    dove43 = nil,
    balance_towers = nil,
    balances = {},
}
local preserved_clean_utils = {}
local fma_disabled = false

function M.clear_shared_script_packages()
    for i = 1, #FL_SHARED_SCRIPT_PACKAGES do
        package.loaded[FL_SHARED_SCRIPT_PACKAGES[i]] = nil
    end
end

function M.disable_jit_fma(hooks)
    if fma_disabled then return true end
    local ok = pcall(function()
        if jit and jit.opt and type(jit.opt.start) == "function" then
            jit.opt.start("-fma")
        end
    end)
    if ok then
        fma_disabled = true
        if hooks and hooks.boot and hooks.boot.log then
            hooks.boot:log("[DET] Disabled LuaJIT FMA fusion (-fma) for cross-architecture determinism.")
        end
    end
    return ok
end

local function get_clone_fn(hooks)
    if hooks and type(hooks.deep_clone_raw) == "function" then
        return hooks.deep_clone_raw
    end
    local orig_pairs = (hooks and hooks.orig_pairs) or pairs
    local function clone(v)
        if type(v) ~= "table" then return v end
        local out = {}
        for k, val in orig_pairs(v) do
            out[k] = clone(val)
        end
        return out
    end
    return clone
end

local function restore_table_in_place(dst, src, hooks)
    if type(dst) ~= "table" or type(src) ~= "table" then return end
    local orig_pairs = (hooks and hooks.orig_pairs) or pairs
    local clone_fn = get_clone_fn(hooks)
    for k, sv in orig_pairs(src) do
        local dv = dst[k]
        if type(sv) == "table" and type(dv) == "table" then
            restore_table_in_place(dv, sv, hooks)
        elseif type(sv) == "table" then
            dst[k] = clone_fn(sv)
        else
            dst[k] = sv
        end
    end
    local extra = nil
    for k in orig_pairs(dst) do
        if src[k] == nil then
            if not extra then extra = {} end
            extra[#extra + 1] = k
        end
    end
    if extra then
        for i = 1, #extra do dst[extra[i]] = nil end
    end
end

function M.canonicalize_visible_coords(store)
    if not store then return end
    local ref_w = REF_W or 1024
    local ref_h = REF_H or 768
    local canon_w = ref_h * 16 / 9
    local panext = store.level and store.level.pan_extension
    store.visible_coords = {
        top = (panext and panext.top or 0) + ref_h,
        bottom = (panext and panext.bottom or 0),
        left = (ref_w - canon_w) / 2,
        right = ref_w + (canon_w - ref_w) / 2,
    }
end

-- Enforce canonical 60Hz (TICK_LENGTH = 1/60) across globals, store, animation DBs, and FL 8.2.0 adaptive_fps.
function M.enforce_canonical_60hz(hooks, store)
    M.disable_jit_fma(hooks)
    local canon_tl = 1 / 60
    DRAW_FPS = 60
    TICK_LENGTH = canon_tl
    if main and main.params then
        main.params.fps = 60
    end
    if type(store) == "table" then
        store.tick_length = canon_tl
    end
    for i = 1, #ANIM_DB_MODULES do
        local adb = package.loaded[ANIM_DB_MODULES[i]]
        if type(adb) == "table" then
            adb.tick_length = canon_tl
        end
    end
    local afps = package.loaded["dove_modules.perf.adaptive_fps"]
    if type(afps) == "table" and hooks and hooks.wrap_once then
        if type(afps.set_fps) == "function" then
            hooks.wrap_once(afps, "set_fps", "det_60hz", function(orig_set)
                return function(self_a, fps, ...)
                    if hooks:is_sync_active() then fps = 60 end
                    return orig_set(self_a, fps, ...)
                end
            end)
        end
        if type(afps.set_scene) == "function" then
            hooks.wrap_once(afps, "set_scene", "det_60hz", function(orig_sc)
                return function(self_a, scene, ...)
                    local res = orig_sc(self_a, scene, ...)
                    if hooks:is_sync_active() then
                        DRAW_FPS = 60
                        TICK_LENGTH = canon_tl
                        if type(scene) == "table" and type(scene.store) == "table" then
                            scene.store.tick_length = canon_tl
                        end
                    elseif type(scene) == "table" and type(self_a) == "table"
                        and self_a.fps and scene.limit_fps ~= self_a.fps then
                        scene.limit_fps = self_a.fps
                    end
                    return res
                end
            end)
        end
        if type(afps.update) == "function" then
            hooks.wrap_once(afps, "update", "det_60hz", function(orig_upd)
                return function(self_a, dt, ...)
                    if hooks:is_sync_active() then return dt end
                    return orig_upd(self_a, dt, ...)
                end
            end)
        end
    end
end

-- Capture pristine once-per-process snapshots of FL 8.2.0 module singletons mutated in-place across matches.
function M.snapshot_clean_singletons(hooks)
    local clone_fn = hooks and hooks.deep_clone_raw
    if not clone_fn then return end
    if clean_module_singletons.dove43 == nil then
        local s123 = package.loaded["scripts_123"]
        if type(s123) == "table" and type(s123.dove43_config) == "table" then
            clean_module_singletons.dove43 = clone_fn(s123.dove43_config)
        end
    end
    for i = 1, #BALANCE_SINGLETON_MODS do
        local bmod = BALANCE_SINGLETON_MODS[i]
        if clean_module_singletons.balances[bmod] == nil then
            local bal = package.loaded[bmod]
            if type(bal) == "table" then
                clean_module_singletons.balances[bmod] = clone_fn(bal)
            end
        end
    end
    if clean_module_singletons.balance_towers == nil then
        local bal = package.loaded["balance/balance"]
        if type(bal) == "table" and type(bal.towers) == "table" then
            clean_module_singletons.balance_towers = clone_fn(bal.towers)
        end
    end
end

function M.restore_clean_singletons(hooks)
    if clean_module_singletons.dove43 ~= nil then
        local s123 = package.loaded["scripts_123"]
        if type(s123) == "table" and type(s123.dove43_config) == "table" then
            restore_table_in_place(s123.dove43_config, clean_module_singletons.dove43, hooks)
        end
    end
    for i = 1, #BALANCE_SINGLETON_MODS do
        local bmod = BALANCE_SINGLETON_MODS[i]
        local snap = clean_module_singletons.balances[bmod]
        if snap ~= nil then
            local bal = package.loaded[bmod]
            if type(bal) == "table" then
                restore_table_in_place(bal, snap, hooks)
            end
        end
    end
    if clean_module_singletons.balance_towers ~= nil then
        local bal = package.loaded["balance/balance"]
        if type(bal) == "table" and type(bal.towers) == "table" then
            restore_table_in_place(bal.towers, clean_module_singletons.balance_towers, hooks)
        end
    end
end

function M.reset_clean_singleton_cache()
    clean_module_singletons.dove43 = nil
    clean_module_singletons.balance_towers = nil
    clean_module_singletons.balances = {}
end

function M.snapshot_clean_templates(hooks, E)
    if not E or type(E.entities) ~= "table" or type(E.get_template) ~= "function" then return end
    local orig_pairs = (hooks and hooks.orig_pairs) or pairs
    local clone_fn = get_clone_fn(hooks)
    local bk = {
        _entities_ref = E.entities,
        mage_bullets = {},
        ashbite = {},
        cfg_bullets = {},
        extra_tpls = {},
        mages_l4b = {},
    }
    for _, bn in ipairs(MAGE_BRILLIANCE_BULLETS) do
        local t = E:get_template(bn)
        if t and t.bullet then
            bk.mage_bullets[bn] = {
                min = t.bullet._orig_damage_min or t.bullet.damage_min,
                max = t.bullet._orig_damage_max or t.bullet.damage_max,
            }
        end
    end
    local ba = E:get_template("bullet_ashbite")
    if ba and ba.bullet then
        bk.ashbite.bullet_mod = ba.bullet.mod
        bk.ashbite.has_bullet = true
    end
    local aa = E:get_template("aura_ashbite_skill_a")
    if aa and aa.aura then
        bk.ashbite.aura_mod = aa.aura.mod
        bk.ashbite.has_aura = true
    end
    local ma = E:get_template("mod_ashbite_skill_b_burn")
    if ma and ma.dps then
        bk.ashbite.armor_sunder = ma.dps.armor_sunder
        bk.ashbite.has_mod = true
    end
    for i = 1, #RUNTIME_MUTATED_TEMPLATES do
        local spec = RUNTIME_MUTATED_TEMPLATES[i]
        local t = E:get_template(spec.name)
        if type(t) == "table" then
            local saved_comps = nil
            if spec.comps then
                for j = 1, #spec.comps do
                    local ck = spec.comps[j]
                    if type(t[ck]) == "table" then
                        if not saved_comps then saved_comps = {} end
                        saved_comps[ck] = clone_fn(t[ck])
                    end
                end
            end
            local saved_fields = nil
            if spec.fields then
                saved_fields = {}
                for j = 1, #spec.fields do
                    local fk = spec.fields[j]
                    local fv = t[fk]
                    if fv == nil then
                        saved_fields[fk] = NIL_SENTINEL
                    elseif type(fv) == "table" then
                        saved_fields[fk] = clone_fn(fv)
                    else
                        saved_fields[fk] = fv
                    end
                end
            end
            if saved_comps or saved_fields then
                bk.extra_tpls[spec.name] = {
                    comps = saved_comps,
                    fields = saved_fields,
                }
            end
        end
    end
    for name, t in orig_pairs(E.entities) do
        if type(t) == "table" and type(t.bullet) == "table" then
            if t.bullet.damage_min_config ~= nil or t.bullet.damage_max_config ~= nil then
                bk.cfg_bullets[name] = {
                    min = t.bullet.damage_min,
                    max = t.bullet.damage_max,
                }
            end
            if t.bullet._mages_l4b_damage_min ~= nil or t.bullet._mages_l4b_damage_max ~= nil then
                bk.mages_l4b[name] = {
                    min = t.bullet._mages_l4b_damage_min,
                    max = t.bullet._mages_l4b_damage_max,
                }
            end
        end
    end
    clean_tpl_backups = bk
    M.snapshot_clean_singletons(hooks)
end

-- Fix FL 8.2.0 hero_voltaire.level_up reading undeclared global `_G.sl` instead of local `l`
-- (game_scripts-1-rebbborn.lua:4588 & scripts_UH.lua:1601), which causes XP desync when one peer
-- previously ran hero_denas.level_up (leaking `_G.sl = 1..3`) while the other peer has `_G.sl == nil`.
function M.patch_voltaire_level_up(hooks, E)
    if not (hooks and hooks.wrap_once and type(E) == "table" and type(E.get_template) == "function") then
        return
    end
    for i = 1, #VOLTAIRE_TEMPLATES do
        local t = E:get_template(VOLTAIRE_TEMPLATES[i])
        if type(t) == "table" and type(t.hero) == "table" and type(t.hero.fn_level_up) == "function" then
            hooks.wrap_once(t.hero, "fn_level_up", "det_voltaire_level_up", function(orig_lu)
                return function(this, store, initial)
                    local res = orig_lu(this, store, initial)
                    local h = this and this.hero
                    local s = h and h.skills and h.skills.tesla
                    if type(s) == "table" then
                        local ov = this._mp_skill_overrides and this._mp_skill_overrides.tesla
                        if ov == 0 then
                            s.level = 0
                        elseif type(s.xp_level_steps) == "table" and h.level ~= nil then
                            local l = s.xp_level_steps[h.level]
                            if l ~= nil then
                                s.level = l
                            end
                        end
                    end
                    return res
                end
            end)
        end
    end
end

local function is_inside_ellipse_det(p, cx, cy, radius)
    if type(p) ~= "table" or type(p.x) ~= "number" or type(p.y) ~= "number" then
        return false
    end
    if type(radius) ~= "number" or radius <= 0 then
        return false
    end
    local aspect = 0.7
    local dx = p.x - cx
    local dy = p.y - cy
    local aspect2 = aspect * aspect
    local dx2 = dx * dx
    local dy2 = dy * dy
    local r2 = radius * radius
    return aspect2 * dx2 + dy2 <= r2 * aspect2
end

local function compare_entity_ids(a, b)
    if type(a) == type(b) then
        return a < b
    end
    return tostring(a) < tostring(b)
end

local function compute_aspect_sol_target_id(this, store, orig_pairs)
    if type(this) ~= "table" or type(store) ~= "table" or type(store.entities) ~= "table" then
        return nil
    end
    local pos = this.pos
    if type(pos) ~= "table" or type(pos.x) ~= "number" or type(pos.y) ~= "number" then
        return nil
    end
    local cx, cy = pos.x, pos.y
    local radius = this.summon_target_radius
    if type(radius) ~= "number" or radius <= 0 then
        return nil
    end
    local vis_bans = this.vis_bans or 0
    local best_hp = 0
    local best_id = nil
    for k, ent in orig_pairs(store.entities) do
        if type(ent) == "table" and not ent._kr_mp_local
            and not ent.pending_removal
            and ent.enemy and ent.nav_path
            and ent.health and not ent.health.dead
            and ent.vis
            and (vis_bans == 0 or (band and band(ent.vis.flags or 0, vis_bans) == 0))
            and is_inside_ellipse_det(ent.pos, cx, cy, radius) then
            local hp = tonumber(ent.health.hp) or 0
            local eid = ent.id
            if eid == nil then eid = k end
            if hp > 0 and eid ~= nil then
                if hp > best_hp or (hp == best_hp and (best_id == nil or compare_entity_ids(eid, best_id))) then
                    best_hp = hp
                    best_id = eid
                end
            end
        end
    end
    return best_id
end

-- Neutralize FL 8.2.0 UI-targeting side effects that mutate simulation/template state locally:
-- 1) Stage 17 `malik_slave_controller.fn_can_power` sets `this.got_thunder = true` during local UI check.
-- 2) KR6 `power_aspect_of_sol_control.can_select_point` writes `this.id_enemy` onto the shared template
--    using unordered `pairs(enemies)` and never clears stale values when no enemy is in range.
function M.patch_power_selection_side_effects(hooks, E)
    if not (hooks and hooks.wrap_once and type(E) == "table" and type(E.get_template) == "function") then
        return
    end
    local orig_pairs = hooks.orig_pairs or pairs

    local malik_tpl = E:get_template("malik_slave_controller")
    if type(malik_tpl) == "table" and type(malik_tpl.fn_can_power) == "function" then
        hooks.wrap_once(malik_tpl, "fn_can_power", "det_malik_fn_can_power", function(orig_fn)
            return function(this, store, power_id, pos)
                if not (hooks and hooks:is_sync_active()) or (store and store._kr_mp_sync_power_exec) then
                    return orig_fn(this, store, power_id, pos)
                end
                local saved = this and this.got_thunder
                local ok = orig_fn(this, store, power_id, pos)
                if this then
                    this.got_thunder = saved
                end
                return ok
            end
        end)
    end

    local sol_tpl = E:get_template("power_aspect_of_sol_control")
    if type(sol_tpl) == "table" then
        if type(sol_tpl.user_selection) == "table"
            and type(sol_tpl.user_selection.can_select_point_fn) == "function" then
            hooks.wrap_once(sol_tpl.user_selection, "can_select_point_fn", "det_aspect_sol_csp", function(orig_csp)
                return function(this, x, y, store)
                    if not (hooks and hooks:is_sync_active()) then
                        return orig_csp(this, x, y, store)
                    end
                    local saved = this and this.id_enemy
                    local ok = orig_csp(this, x, y, store)
                    if this then
                        this.id_enemy = saved
                    end
                    return ok
                end
            end)
        end
        if type(sol_tpl.main_script) == "table"
            and type(sol_tpl.main_script.insert) == "function" then
            hooks.wrap_once(sol_tpl.main_script, "insert", "det_aspect_sol_insert", function(orig_insert)
                return function(this, store, script)
                    if hooks and hooks:is_sync_active() and type(this) == "table" then
                        this.id_enemy = compute_aspect_sol_target_id(this, store, orig_pairs)
                    end
                    return orig_insert(this, store, script)
                end
            end)
        end
    end
end

function M.reset_dirty_templates(hooks, E)
    -- Clear FL 8.2.0 leaked skill-level global (`hero_denas.level_up` omits `local sl`).
    _G.sl = nil
    M.restore_clean_singletons(hooks)
    if not E or type(E.entities) ~= "table" or type(E.get_template) ~= "function" then return end
    local orig_pairs = (hooks and hooks.orig_pairs) or pairs
    if not clean_tpl_backups or clean_tpl_backups._entities_ref ~= E.entities then
        M.snapshot_clean_templates(hooks, E)
    end
    M.patch_voltaire_level_up(hooks, E)
    M.patch_power_selection_side_effects(hooks, E)
    if not clean_tpl_backups then return end
    local clone_fn = get_clone_fn(hooks)
    for _, bn in ipairs(MAGE_BRILLIANCE_BULLETS) do
        local t = E:get_template(bn)
        local bk = clean_tpl_backups.mage_bullets[bn]
        if t and t.bullet and bk then
            t.bullet.damage_min = bk.min
            t.bullet.damage_max = bk.max
            t.bullet._orig_damage_min = bk.min
            t.bullet._orig_damage_max = bk.max
        end
    end
    if clean_tpl_backups.ashbite.has_bullet then
        local ba = E:get_template("bullet_ashbite")
        if ba and ba.bullet then ba.bullet.mod = clean_tpl_backups.ashbite.bullet_mod end
    end
    if clean_tpl_backups.ashbite.has_aura then
        local aa = E:get_template("aura_ashbite_skill_a")
        if aa and aa.aura then aa.aura.mod = clean_tpl_backups.ashbite.aura_mod end
    end
    if clean_tpl_backups.ashbite.has_mod then
        local ma = E:get_template("mod_ashbite_skill_b_burn")
        if ma and ma.dps then ma.dps.armor_sunder = clean_tpl_backups.ashbite.armor_sunder end
    end
    for name, saved in orig_pairs(clean_tpl_backups.extra_tpls or {}) do
        local t = E:get_template(name)
        if type(t) == "table" then
            if saved.comps then
                for ck, sval in orig_pairs(saved.comps) do
                    if type(t[ck]) == "table" then
                        restore_table_in_place(t[ck], sval, hooks)
                    else
                        t[ck] = clone_fn(sval)
                    end
                end
            end
            if saved.fields then
                for fk, fval in orig_pairs(saved.fields) do
                    if fval == NIL_SENTINEL then
                        t[fk] = nil
                    elseif type(fval) == "table" then
                        if type(t[fk]) == "table" then
                            restore_table_in_place(t[fk], fval, hooks)
                        else
                            t[fk] = clone_fn(fval)
                        end
                    else
                        t[fk] = fval
                    end
                end
            end
        end
    end
    for name, bk in orig_pairs(clean_tpl_backups.cfg_bullets) do
        local t = E:get_template(name)
        if t and t.bullet then
            t.bullet.damage_min = bk.min
            t.bullet.damage_max = bk.max
        end
    end
    for name, t in orig_pairs(E.entities) do
        if type(t) == "table" and type(t.bullet) == "table" then
            local mb = clean_tpl_backups.mages_l4b and clean_tpl_backups.mages_l4b[name]
            if mb then
                t.bullet.damage_min = mb.min
                t.bullet.damage_max = mb.max
                t.bullet._mages_l4b_damage_min = mb.min
                t.bullet._mages_l4b_damage_max = mb.max
            elseif t.bullet._mages_l4b_damage_min ~= nil or t.bullet._mages_l4b_damage_max ~= nil then
                if t.bullet._mages_l4b_damage_min ~= nil then t.bullet.damage_min = t.bullet._mages_l4b_damage_min end
                if t.bullet._mages_l4b_damage_max ~= nil then t.bullet.damage_max = t.bullet._mages_l4b_damage_max end
                t.bullet._mages_l4b_damage_min = nil
                t.bullet._mages_l4b_damage_max = nil
            end
        end
    end
end

function M.clear_preserved_clean_utils()
    for i = 1, #PRESERVED_UTIL_NAMES do
        preserved_clean_utils[PRESERVED_UTIL_NAMES[i]] = nil
    end
end

local function refresh_after_entity_db_load(hooks, self_e)
    M.snapshot_clean_templates(hooks, self_e)
    M.patch_voltaire_level_up(hooks, self_e)
    M.patch_power_selection_side_effects(hooks, self_e)
    cross_arch.install(hooks)
    if hooks and hooks.refresh_runtime_hooks then
        hooks:refresh_runtime_hooks()
    end
end

-- Guard FL 8.2.0's hero_enhance_mod so Co-op never loads UH overrides AND its restore_runtime_originals()
-- never leaves utils / script_utils stripped of KR-MP wrappers.
function M.guard_hero_enhance_mod(hooks)
    if not (hooks and hooks.wrap_once) then return end
    local hem = package.loaded["hero_enhance_mod"]
    if type(hem) ~= "table" then
        local ok_h, loaded = pcall(require, "hero_enhance_mod")
        if ok_h and type(loaded) == "table" then hem = loaded end
    end
    if type(hem) ~= "table" then return end

    if type(hem.is_enabled) == "function" then
        hooks.wrap_once(hem, "is_enabled", "det_hem_guard", function(orig_en)
            return function(self_h, ...)
                if hooks:is_sync_active() then return false end
                return orig_en(self_h, ...)
            end
        end)
    end

    if type(hem.load_UH) == "function" then
        hooks.wrap_once(hem, "load_UH", "det_hem_guard", function(orig_load_uh)
            return function(self_h, ...)
                hooks._hem_ever_loaded_uh = true
                M.clear_preserved_clean_utils()
                return orig_load_uh(self_h, ...)
            end
        end)
    end

    if type(hem.restore_runtime_originals) == "function" then
        hooks.wrap_once(hem, "restore_runtime_originals", "det_hem_guard", function(orig_restore)
            return function(self_h, ...)
                local res = orig_restore(self_h, ...)
                if hooks:is_sync_active() or hooks.installed_core then
                    cross_arch.install(hooks)
                    if hooks.refresh_runtime_hooks then hooks:refresh_runtime_hooks() end
                end
                return res
            end
        end)
    end
end

-- Dual-layer E.load guard (inner before hero_enhance_mod:init, outer after hero_enhance_mod:init).
function M.install_entity_db_load_guard(hooks, E)
    if not (hooks and hooks.wrap_once and type(E) == "table" and type(E.load) == "function") then
        return
    end
    local inner_installed = hooks._eload_inner_fn
    if not inner_installed then
        local wrapped_ok = hooks.wrap_once(E, "load", "eload_inner", function(orig_eload)
            return function(self_e, ...)
                local hem = package.loaded["hero_enhance_mod"]
                local hem_on = (not hooks:is_sync_active())
                    and type(hem) == "table" and type(hem.is_enabled) == "function" and hem:is_enabled() == true
                local uh_dirty = (hooks._hem_ever_loaded_uh == true)
                    or package.loaded["scripts_UH"] ~= nil
                    or package.loaded["utils_UH"] ~= nil
                    or package.loaded["template_UH"] ~= nil
                if not hem_on and not uh_dirty then
                    for i = 1, #PRESERVED_UTIL_NAMES do
                        local uname = PRESERVED_UTIL_NAMES[i]
                        if package.loaded[uname] == nil and preserved_clean_utils[uname] ~= nil then
                            package.loaded[uname] = preserved_clean_utils[uname]
                        end
                    end
                end
                if hooks:is_sync_active() then
                    M.clear_shared_script_packages()
                    M.restore_clean_singletons(hooks)
                end
                local res = orig_eload(self_e, ...)
                refresh_after_entity_db_load(hooks, self_e)
                if not hem_on then
                    hooks._hem_ever_loaded_uh = false
                    for i = 1, #PRESERVED_UTIL_NAMES do
                        local uname = PRESERVED_UTIL_NAMES[i]
                        if type(package.loaded[uname]) == "table" then
                            preserved_clean_utils[uname] = package.loaded[uname]
                        end
                    end
                end
                return res
            end
        end)
        if wrapped_ok then
            hooks._eload_inner_fn = E.load
        end
        return
    end

    if E.load ~= inner_installed then
        hooks.wrap_once(E, "load", "eload_outer", function(orig_outer)
            return function(self_e, ...)
                if hooks:is_sync_active() then
                    M.guard_hero_enhance_mod(hooks)
                    M.clear_shared_script_packages()
                    M.restore_clean_singletons(hooks)
                end
                local res = orig_outer(self_e, ...)
                refresh_after_entity_db_load(hooks, self_e)
                return res
            end
        end)
    end
end

return M
