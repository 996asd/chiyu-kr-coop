-- KR-MP FL 8.2.0 Deterministic Environment & Entity-DB Lifecycle Guards
-- Owns canonical 60Hz/viewport setup, pristine template & module-singleton snapshots
-- (scripts_123.dove43_config, balance/balance.towers), hero_enhance_mod isolation,
-- and dual-layer E:load() guards that prevent orphaned utils_5/script_utils_5 splits.
local cross_arch = require("kr_mp.hooks_cross_arch")

local M = {}

local ANIM_DB_MODULES = { "animation_db", "animation_db_5", "klove.animation_db" }
local MAGE_BRILLIANCE_BULLETS = { "bolt_1", "bolt_2", "bolt_3", "bolt_archmage", "bolt_necromancer" }
local PRESERVED_UTIL_NAMES = { "utils_5", "script_utils_5", "script_utils" }

local clean_tpl_backups = nil
local clean_module_singletons = {
    dove43 = nil,
    balance_towers = nil,
}
local preserved_clean_utils = {}
local fma_disabled = false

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

local function restore_table_in_place(dst, src, hooks)
    if type(dst) ~= "table" or type(src) ~= "table" then return end
    local orig_pairs = (hooks and hooks.orig_pairs) or pairs
    local clone_fn = (hooks and hooks.deep_clone_raw) or function(v) return v end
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
end

function M.snapshot_clean_templates(hooks, E)
    if not E or type(E.entities) ~= "table" or type(E.get_template) ~= "function" then return end
    local bk = {
        _entities_ref = E.entities,
        mage_bullets = {},
        ashbite = {},
        cfg_bullets = {},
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
    for name, t in hooks.orig_pairs(E.entities) do
        if type(t) == "table" and type(t.bullet) == "table"
            and (t.bullet.damage_min_config ~= nil or t.bullet.damage_max_config ~= nil) then
            bk.cfg_bullets[name] = {
                min = t.bullet.damage_min,
                max = t.bullet.damage_max,
            }
        end
    end
    clean_tpl_backups = bk
    M.snapshot_clean_singletons(hooks)
end

function M.reset_dirty_templates(hooks, E)
    M.restore_clean_singletons(hooks)
    if not E or type(E.entities) ~= "table" or type(E.get_template) ~= "function" then return end
    if not clean_tpl_backups or clean_tpl_backups._entities_ref ~= E.entities then
        M.snapshot_clean_templates(hooks, E)
    end
    if not clean_tpl_backups then return end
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
    for name, bk in hooks.orig_pairs(clean_tpl_backups.cfg_bullets) do
        local t = E:get_template(name)
        if t and t.bullet then
            t.bullet.damage_min = bk.min
            t.bullet.damage_max = bk.max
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
