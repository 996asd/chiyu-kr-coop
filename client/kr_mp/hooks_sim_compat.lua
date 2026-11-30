-- KR-MP Simulation Compatibility Shims (FL 8.2.0 Templates, Visual Systems & Draggable Reinforcements)
-- Extracted from hooks_sim.lua to separate FL-specific compatibility patches from 60Hz lockstep core.
local prng = require("kr_mp.prng")

local M = {}

local function canonicalize_visible_coords(store)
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

local clean_tpl_backups = nil

local MAGE_BRILLIANCE_BULLETS = { "bolt_1", "bolt_2", "bolt_3", "bolt_archmage", "bolt_necromancer" }

local function snapshot_clean_templates(hooks, E)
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
end

-- Restore pristine shared template fields before sim:init so cross-match in-place mutations
-- (mage_brilliance, hero_ashbite talents, get_info bullets) never leak across matches/restarts,
-- while never overwriting upgrades or pre-built mage towers applied during orig_init.
local function reset_dirty_templates(hooks, E)
    if not E or type(E.entities) ~= "table" or type(E.get_template) ~= "function" then return end
    if not clean_tpl_backups or clean_tpl_backups._entities_ref ~= E.entities then
        snapshot_clean_templates(hooks, E)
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

-- Dedicated deterministic wrapper for sys.render:
-- 1) on_insert uses sim PRNG for non-local entities (so s.random_ts stays 100% synced), visual PRNG for local ones.
-- 2) prepare_frame runs at render FPS and must NEVER mutate simulation-read sprite fields (runs/frame_idx/sync_flag/hidden).
local function wrap_render_system(hooks, S_sys, E)
    local rsys = S_sys and S_sys.render
    if not rsys then return end
    hooks.wrap_once(rsys, "on_insert", "det_render", function(orig_ins)
        return function(self_r, entity, store)
            local is_loc = not entity or entity._kr_mp_local or hooks.is_isolated_main_script_entity(entity)
            if is_loc then
                hooks.local_entity_depth = hooks.local_entity_depth + 1
                prng:enter_visual()
                local ok_r, res_r = pcall(orig_ins, self_r, entity, store)
                prng:exit_visual()
                hooks.local_entity_depth = hooks.local_entity_depth - 1
                if not ok_r then error(res_r) end
                return res_r
            end
            return orig_ins(self_r, entity, store)
        end
    end)

    -- Reusable Structure-of-Arrays buffers for prepare_frame sprite-state guard (zero per-frame table GC)
    local sav_s, sav_runs, sav_fi, sav_sf = {}, {}, {}, {}
    local sav_hid, sav_am, sav_ts, sav_fn = {}, {}, {}, {}

    hooks.wrap_once(rsys, "prepare_frame", "det_render", function(orig_pf)
        return function(self_r, dt, ts, store)
            if not (hooks:is_sync_active() and store and store.entities) then
                return orig_pf(self_r, dt, ts, store)
            end
            local sn = 0
            local entities = store.entities
            local local_base = hooks.LOCAL_ID_BASE
            local perf = package.loaded["kr_mp.hooks_perf"]
            local render_bucket = (store == hooks.active_store and perf and perf.get_comp_bucket)
                and perf.get_comp_bucket(store, "render", hooks.entity_ids) or nil
            local ids = (not render_bucket and store == hooks.active_store) and hooks.entity_ids or nil
            if render_bucket then
                local n = #render_bucket
                for k = 1, n do
                    local e = render_bucket[k]
                    local id = e and e.id
                    if id then
                        if id >= local_base then break end
                        local r = (entities[id] == e and not e._kr_mp_local) and e.render or nil
                        local sprites = r and r.sprites
                        if sprites then
                            for i = 1, #sprites do
                                local s = sprites[i]
                                if s and s._render_frame_name == nil then
                                    sn = sn + 1
                                    sav_s[sn] = s
                                    sav_runs[sn] = s.runs
                                    sav_fi[sn] = s.frame_idx
                                    sav_sf[sn] = s.sync_flag
                                    sav_hid[sn] = s.hidden
                                    sav_am[sn] = s._animation_missing
                                    sav_ts[sn] = s._render_state_ts
                                    sav_fn[sn] = s.frame_name
                                end
                            end
                        end
                    end
                end
            elseif ids then
                local n = #ids
                for k = 1, n do
                    local id = ids[k]
                    if id >= local_base then break end
                    local e = entities[id]
                    local r = e and not e._kr_mp_local and e.render
                    local sprites = r and r.sprites
                    if sprites then
                        for i = 1, #sprites do
                            local s = sprites[i]
                            if s and s._render_frame_name == nil then
                                sn = sn + 1
                                sav_s[sn] = s
                                sav_runs[sn] = s.runs
                                sav_fi[sn] = s.frame_idx
                                sav_sf[sn] = s.sync_flag
                                sav_hid[sn] = s.hidden
                                sav_am[sn] = s._animation_missing
                                sav_ts[sn] = s._render_state_ts
                                sav_fn[sn] = s.frame_name
                            end
                        end
                    end
                end
            else
                for id, e in hooks.orig_pairs(entities) do
                    if type(id) == "number" and id < local_base and e and not e._kr_mp_local and e.render and e.render.sprites then
                        local sprites = e.render.sprites
                        for i = 1, #sprites do
                            local s = sprites[i]
                            if s and s._render_frame_name == nil then
                                sn = sn + 1
                                sav_s[sn] = s
                                sav_runs[sn] = s.runs
                                sav_fi[sn] = s.frame_idx
                                sav_sf[sn] = s.sync_flag
                                sav_hid[sn] = s.hidden
                                sav_am[sn] = s._animation_missing
                                sav_ts[sn] = s._render_state_ts
                                sav_fn[sn] = s.frame_name
                            end
                        end
                    end
                end
            end
            local ok_p, err_p = pcall(orig_pf, self_r, dt, ts, store)
            for i = 1, sn do
                local s = sav_s[i]
                s.runs = sav_runs[i]
                s.frame_idx = sav_fi[i]
                s.sync_flag = sav_sf[i]
                s.hidden = sav_hid[i]
                s._animation_missing = sav_am[i]
                s._render_state_ts = sav_ts[i]
                s._render_frame_name = nil
                s.frame_name = sav_fn[i]
                sav_s[i] = nil
            end
            if not ok_p then error(err_p) end
        end
    end)
end

local function wrap_visual_systems(hooks, S_sys)
    local cb_names = {
        "on_insert", "on_remove", "on_insert_unconditional", "on_remove_unconditional",
        "on_queue", "on_dequeue", "on_render_update", "prepare_frame",
    }
    for sname, _ in hooks.orig_pairs(hooks.VISUAL_SYSTEMS) do
        local sys = S_sys[sname]
        if sys then
            for _, fn_name in ipairs(cb_names) do
                hooks.wrap_once(sys, fn_name, "vis_sys", function(orig_fn)
                    return function(...)
                        hooks.local_entity_depth = hooks.local_entity_depth + 1
                        prng:enter_visual()
                        local ok_v, a, b = pcall(orig_fn, ...)
                        prng:exit_visual()
                        hooks.local_entity_depth = hooks.local_entity_depth - 1
                        if not ok_v then error(a) end
                        return a, b
                    end
                end)
            end
        end
    end
end

local function wrap_medical_kit(hooks, E)
    local med_tpl = E and E.entities and E.entities["controller_item_medical_kit"]
    if not med_tpl or not med_tpl.main_script then return end
    hooks.wrap_once(med_tpl.main_script, "insert", "med_kit", function(orig_med_ins)
        return function(this_m, st_m)
            if hooks:is_sync_active() and st_m then
                local hcnt = tonumber(this_m.hearts) or 3
                st_m.lives = (st_m.lives or 0) + hcnt
                local saved_hearts = this_m.hearts
                this_m.hearts = 0
                local ok_m, res_m = pcall(orig_med_ins, this_m, st_m)
                this_m.hearts = saved_hearts
                if not ok_m then error(res_m) end
                return res_m
            end
            return orig_med_ins(this_m, st_m)
        end
    end)
end

local function wrap_g5_reinforcements(hooks, E)
    local g5_tpl = E and E.entities and E.entities["power_reinforcements_control_g5"]
    if not g5_tpl or not g5_tpl.main_script then return end
    hooks.wrap_once(g5_tpl.main_script, "insert", "g5_reinf_br", function(orig_g5_ins)
        return function(this_g5, st_g5, script_g5)
            local br = hooks:is_mp_active() and hooks.coop.max_tech
                and (this_g5._mp_g5_branch or hooks.coop:get_active_g5_branch()) or nil
            if br == "dark" or br == "royal" then
                local saved_re1 = E.entities["re_current_1"]
                local saved_re2 = E.entities["re_current_2"]
                local ok_g, res_g = hooks.coop:with_g5_branch(br, function()
                    if br == "dark" then
                        local t_sa = E:get_template("soldier_reinforcement_shadow_archer_01")
                        if t_sa then E:set_template("re_current_1", t_sa) end
                    else
                        local t_rm1 = E:get_template("soldier_reinforcement_rebel_militia_01")
                        local t_rm2 = E:get_template("soldier_reinforcement_rebel_militia_02")
                        if t_rm1 then E:set_template("re_current_1", t_rm1) end
                        if t_rm2 then E:set_template("re_current_2", t_rm2) end
                    end
                    return orig_g5_ins(this_g5, st_g5, script_g5)
                end)
                if saved_re1 then E.entities["re_current_1"] = saved_re1 end
                if saved_re2 then E.entities["re_current_2"] = saved_re2 end
                if not ok_g then error(res_g) end
                return res_g
            end
            return orig_g5_ins(this_g5, st_g5, script_g5)
        end
    end)
end

-- Universal G1-G4 draggable reinforcements: FL 8.2.0 only gives G5/G6 reinforcements `nav_grid`,
-- `squad_id`, and `nav_rally.new` rally handling. Granting canonical `nav_grid` + deterministic
-- `squad_id` on insert and handling `nav_rally.new` via SU makes ALL G1..G6 squads draggable.
local function pad_key_for_swap(e)
    local p = e and e.pos
    if p and p.x and p.y then
        return string.format("p:%d:%d", math.floor(p.x + 0.5), math.floor(p.y + 0.5))
    end
    local hid = e and e.tower and e.tower.holder_id
    if hid ~= nil then
        return "h:" .. tostring(hid)
    end
    return nil
end

local function preserve_tower_swap_owner(st, e)
    if not (st and e and e.tower and not e._kr_mp_local and not e._mp_owner) then return end
    local dom = st._dominant_entity
    if not dom or type(dom.template_name) ~= "string" then return end
    local dname = dom.template_name
    if dname == "controller_tower_swap" or dname == "controller_tower_swap_overseer" then
        local t1, t2 = dom.tower_1, dom.tower_2
        local ep = pad_key_for_swap(e)
        if t1 and t2 and t1.tower and t2.tower and ep ~= nil and e.tower.type ~= "holder" then
            if ep == pad_key_for_swap(t2) and t1._mp_owner then
                e._mp_owner = t1._mp_owner
            elseif ep == pad_key_for_swap(t1) and t2._mp_owner then
                e._mp_owner = t2._mp_owner
            end
        end
    elseif dname == "royal_archers_tower_combination_controller" then
        local t1 = dom.tower_1
        if t1 and t1._mp_owner and e.tower.type ~= "holder" then
            e._mp_owner = t1._mp_owner
        end
    end
end

-- Deep safety net on queue_insert_entity for swap/combination controllers:
-- 1) Preserves _mp_owner while st._dominant_entity is still the controller (before next-tick flush).
-- 2) Releases the pad's lock as soon as the controller finishes queueing its replacement.
-- 3) Prevents overlapping towers on the same physical pad even if a stage/boss script altered it mid-swap.
local function guard_tower_controller_queue_insert(hooks, self_sim, st, e, commands)
    if not (st and e and e.tower and not e._kr_mp_local) then return true end
    local dom = st._dominant_entity
    if not (dom and commands.is_tower_swap_controller(dom)) then return true end
    -- Skip temporary visual holders (create_temp_holder leaves holder_id == nil)
    if e.tower.holder_id == nil then return true end
    local pkey = commands.get_tower_pad_key(e)
    if pkey == nil then return true end

    if hooks:is_mp_active() then
        preserve_tower_swap_owner(st, e)
    end

    local conflict = nil
    for _, other in pairs(st.entities or {}) do
        if other and other ~= e and not other._kr_mp_local and not other.pending_removal
            and other.tower and other.tower.holder_id ~= nil
            and commands.get_tower_pad_key(other) == pkey then
            conflict = other
            break
        end
    end
    if not conflict then
        for _, other in ipairs(st.pending_inserts or {}) do
            if other and other ~= e and not other._kr_mp_local and not other.pending_removal
                and other.tower and other.tower.holder_id ~= nil
                and commands.get_tower_pad_key(other) == pkey then
                conflict = other
                break
            end
        end
    end

    commands.release_tower_controller_lock(st, dom, pkey)

    if conflict then
        if conflict.tower.type == "holder" and e.tower.type ~= "holder" then
            if self_sim and self_sim.queue_remove_entity then
                self_sim:queue_remove_entity(conflict)
            else
                conflict.pending_removal = true
            end
        else
            if hooks.boot and hooks.boot.log then
                hooks.boot:log("[COOP] Prevented overlapping swap tower insert tpl=%s pad=%s (occupied by id=%s tpl=%s)",
                    tostring(e.template_name), tostring(pkey), tostring(conflict.id), tostring(conflict.template_name))
            end
            return false
        end
    end
    return true
end

local function ensure_draggable_reinforcement(store, e, E)
    if not (e and not e._kr_mp_local and e.reinforcement and e.soldier and e.nav_rally) then
        return
    end
    if not e.nav_grid then
        local ng = E and E.clone_c and E:clone_c("nav_grid") or nil
        if ng then
            e.nav_grid = ng
        else
            local ok_b, bit_mod = pcall(require, "bit")
            local tmask = (ok_b and bit_mod and bit_mod.bor)
                and bit_mod.bor(TERRAIN_LAND or 1, TERRAIN_ICE or 4)
                or ((TERRAIN_LAND or 1) + (TERRAIN_ICE or 4))
            e.nav_grid = {
                valid_terrains = tmask,
                valid_terrains_dest = tmask,
                waypoints = {},
                ignore_waypoints = nil,
            }
        end
        e._kr_mp_reinf_drag = true
        if e.sound_events and not e.sound_events.change_rally_point and e.sound_events.insert then
            e.sound_events.change_rally_point = e.sound_events.insert
        end
    end
    if not e.reinforcement.squad_id and store then
        if store._kr_mp_active_reinf_squad_id then
            e.reinforcement.squad_id = store._kr_mp_active_reinf_squad_id
        else
            local c = e.nav_rally.center or e.pos
            local key = string.format("%d:%d:%d",
                store.tick or 0,
                math.floor(((c and c.x) or 0) * 100 + 0.5),
                math.floor(((c and c.y) or 0) * 100 + 0.5))
            if store._kr_mp_reinf_squad_key ~= key then
                store._kr_mp_reinf_squad_seq = (store._kr_mp_reinf_squad_seq or 0) + 1
                store._kr_mp_reinf_squad_key = key
                store._kr_mp_reinf_squad_cur = 90000000 + store._kr_mp_reinf_squad_seq
            end
            e.reinforcement.squad_id = store._kr_mp_reinf_squad_cur
        end
    end
end

local function handle_augmented_reinf_rally(SU_mod, store, this)
    if not (this and this._kr_mp_reinf_drag and this.nav_rally and this.nav_rally.new and this.nav_grid) then
        return false
    end
    if this.health and this.health.dead then
        this.nav_rally.new = false
        return false
    end
    while this.nav_rally.new do
        if this.health and this.health.dead then
            this.nav_rally.new = false
            return true
        end
        if this.reinforcement and this.reinforcement.duration
            and (store.tick_ts - (this.reinforcement.ts or 0) > this.reinforcement.duration) then
            this.nav_rally.new = false
            return true
        end
        if SU_mod.y_hero_new_rally(store, this) then
            return true
        end
    end
    return true
end

local function wrap_reinf_drag_script_utils(hooks)
    local orig_pairs = hooks.orig_pairs
    for mod_name, SU_mod in orig_pairs(package.loaded) do
        if type(mod_name) == "string" and mod_name:find("^script_utils")
            and type(SU_mod) == "table" and type(SU_mod.y_hero_new_rally) == "function" then
            hooks.wrap_once(SU_mod, "y_soldier_melee_block_and_attacks", "reinf_drag", function(orig_melee)
                return function(store, this, ...)
                    if handle_augmented_reinf_rally(SU_mod, store, this) then
                        return true
                    end
                    return orig_melee(store, this, ...)
                end
            end)
            hooks.wrap_once(SU_mod, "y_soldier_ranged_attacks", "reinf_drag", function(orig_ranged)
                return function(store, this, ...)
                    if handle_augmented_reinf_rally(SU_mod, store, this) then
                        return true
                    end
                    return orig_ranged(store, this, ...)
                end
            end)
            hooks.wrap_once(SU_mod, "soldier_go_back_step", "reinf_drag", function(orig_back)
                return function(store, this, ...)
                    if handle_augmented_reinf_rally(SU_mod, store, this) then
                        return true
                    end
                    return orig_back(store, this, ...)
                end
            end)
        end
    end
end

local function install_director_unload_guards(hooks)
    -- Guard FL 8.2.0's screen_credits:destroy() & screen_comics:destroy() against nil self.window.
    local function guard_screen_destroy(mod_name)
        local scr = package.loaded[mod_name]
        if type(scr) ~= "table" then return end
        hooks.wrap_once(scr, "destroy", "safe_destroy", function(orig_destroy)
            return function(self_s, ...)
                if not self_s or self_s.window == nil then
                    return
                end
                return orig_destroy(self_s, ...)
            end
        end)
    end
    guard_screen_destroy("screen_credits")
    guard_screen_destroy("screen_comics")

    -- Fast batch game unload + safe non-game screen destroy guard + Co-op director escape guard.
    local dir = director or package.loaded["director"]
    if type(dir) ~= "table" then return end

    hooks.wrap_once(dir, "item_done_callback", "coop_done_guard", function(orig_done_cb)
        return function(self_d, item_name, outcome, ...)
            if hooks:is_mp_active() and item_name == "game" and type(outcome) == "table" then
                local nxt = tostring(outcome.next_item_name or "")
                if nxt == "map" or nxt == "kr1_fa" or nxt:sub(-4) == "_end" then
                    if hooks.boot and hooks.boot.log then
                        hooks.boot:log("[COOP] Blocked unexpected game->%s escape in Co-op; keeping match in game screen", nxt)
                    end
                    local st = game and game.store
                    if st and st.game_outcome and st.game_outcome.victory then
                        local ok_sf, sf = pcall(require, "kr_mp.stage_flow")
                        if ok_sf and sf and sf.on_victory_view_shown then
                            pcall(sf.on_victory_view_shown, sf)
                        end
                    end
                    return
                end
            end
            return orig_done_cb(self_d, item_name, outcome, ...)
        end
    end)

    hooks.wrap_once(dir, "unload_item", "fast_unload", function(orig_unload)
        return function(self_d, item, async)
            guard_screen_destroy("screen_credits")
            guard_screen_destroy("screen_comics")
            if not async and type(item) == "table" and item.item_name == "game" then
                local ok_idb, I_db = pcall(require, "klove.image_db")
                local ok_sdb, S_db = pcall(require, "sound_db")
                local orig_ua = ok_idb and type(I_db) == "table" and I_db.unload_atlas or nil
                local orig_ug = ok_sdb and type(S_db) == "table" and S_db.unload_group or nil
                if orig_ua then
                    I_db.unload_atlas = function(self_i, name, ref_scale)
                        return orig_ua(self_i, name, ref_scale, true)
                    end
                end
                if orig_ug then
                    S_db.unload_group = function(self_s, name)
                        return orig_ug(self_s, name, true)
                    end
                end
                local ok_u, res_u = pcall(orig_unload, self_d, item, async)
                if orig_ua then I_db.unload_atlas = orig_ua end
                if orig_ug then S_db.unload_group = orig_ug end
                if ok_idb and type(I_db) == "table" and I_db.purge_atlas then
                    pcall(I_db.purge_atlas, I_db)
                end
                collectgarbage()
                if not ok_u then error(res_u) end
                return res_u
            end
            return orig_unload(self_d, item, async)
        end
    end)
end

-- Guard hump.timer against LuaJIT "invalid key to 'next'" crashes.
-- Original lib/hump/timer.lua iterates `for handle in pairs(self.functions) do` directly
-- over the live hash table while executing callbacks that call timer:cancel(handle) and
-- timer:after()/tween()/script() (e.g. AchievementBanner:hide, VictoryView:show, TutorialBalloon).
-- Once _G.pairs is wrapped for deterministic simulation, LuaJIT leaves its ITERN fast-path and
-- uses standard next(), so deleting the current key + inserting/rehashing throws "invalid key to 'next'".
local function install_hump_timer_guards(hooks)
    local ok_tm, timer_mod = pcall(require, "hump.timer")
    if not ok_tm or type(timer_mod) ~= "table" or type(timer_mod.new) ~= "function" then
        return
    end
    local ok_new, sample = pcall(timer_mod.new)
    if not ok_new or type(sample) ~= "table" then return end
    local Timer = getmetatable(sample)
    if type(Timer) ~= "table" or type(Timer.update) ~= "function" then return end

    local orig_pairs = hooks.orig_pairs or pairs
    local orig_next = hooks.orig_next or next

    hooks.wrap_once(Timer, "update", "safe_timer", function()
        return function(self_t, dt)
            local funcs = self_t and self_t.functions
            if type(funcs) ~= "table" or orig_next(funcs) == nil then
                return
            end
            local snap = {}
            local sn = 0
            for handle in orig_pairs(funcs) do
                sn = sn + 1
                snap[sn] = handle
            end
            for i = 1, sn do
                if self_t.functions ~= funcs then break end
                local handle = snap[i]
                if funcs[handle] ~= nil then
                    handle.time = handle.time + dt
                    handle.during(dt, math.max(handle.limit - handle.time, 0))
                    while self_t.functions == funcs and funcs[handle] ~= nil
                        and handle.time >= handle.limit and handle.count > 0 do
                        if handle.after(handle.after) == false then
                            handle.count = 0
                            break
                        end
                        handle.time = handle.time - handle.limit
                        handle.count = handle.count - 1
                    end
                    if handle.count == 0 and self_t.functions == funcs then
                        funcs[handle] = nil
                    end
                end
            end
        end
    end)

    if type(Timer.cancel) == "function" then
        hooks.wrap_once(Timer, "cancel", "safe_timer", function(orig_cancel)
            return function(self_t, handle)
                if handle == nil then return end
                return orig_cancel(self_t, handle)
            end
        end)
    end
end

-- Cross-architecture (Windows x86_64 <-> Android ARM64) floating-point & unstable-sort determinism guards:
-- 1. path_db / path_db_123 predict_enemy_node_advance: guard math.ceil(flight_time * speed / avg) with -1e-9
--    so exact-integer ratios (e.g. enemy_fremen 54/6 = 9.0) never jump from 9 to 10 due to +1 ULP (9.0000000000000018).
-- 2. U.walk across all 8 utils* modules: compute movement unit vector in pure IEEE-754 (vx/v_len, vy/v_len) instead of
--    V.normalize(V.rotate(V.angleTo(vx, vy), 1, 0)) so Windows UCRT vs Android Bionic atan2/cos/sin never drift unit positions.
-- 3. Canonical tie-breakers on path_db:nearest_nodes and U.find_foremost_enemy so different LuaJIT versions never swap ties.
local ALL_XARCH_UTILS = {
    "utils", "utils_123", "utils_4", "utils_5", "utils_57", "utils_6", "utils_pld", "utils_v",
}

local function install_path_db_xarch_guards(hooks, P)
    if type(P) ~= "table" then return end
    local math_sqrt, math_ceil, math_floor = math.sqrt, math.ceil, math.floor

    if type(P.predict_enemy_node_advance) == "function" then
        hooks.wrap_once(P, "predict_enemy_node_advance", "det_xarch_pna", function(orig_pna)
            return function(self_p, e, flight_time)
                if not hooks:is_sync_active() then
                    return orig_pna(self_p, e, flight_time)
                end
                if not flight_time then
                    return 0
                elseif flight_time == true then
                    flight_time = 1
                end
                local sp = e and e.motion and e.motion.speed
                local vx, vy = (sp and sp.x) or 0, (sp and sp.y) or 0
                local speed = math_sqrt(vx * vx + vy * vy)
                local avg = self_p.average_node_dist or 6
                local raw = flight_time * speed / avg
                local node_offset = (raw > 1e-9) and math_ceil(raw - 1e-9) or 0
                local path = self_p:path(e.nav_path.pi)
                local max_off = path and (#path - e.nav_path.ni) or 0
                if node_offset < 0 then node_offset = 0 end
                if node_offset > max_off then node_offset = max_off end
                return node_offset
            end
        end)
    end

    if type(P.nearest_nodes) == "function" then
        hooks.wrap_once(P, "nearest_nodes", "det_xarch_nn", function(orig_nn)
            return function(self_p, ...)
                local nodes = orig_nn(self_p, ...)
                if hooks:is_sync_active() and type(nodes) == "table" and #nodes > 1 then
                    table.sort(nodes, function(a, b)
                        local da = math_floor((a[4] or 0) * 1e6 + 0.5)
                        local db = math_floor((b[4] or 0) * 1e6 + 0.5)
                        if da ~= db then return da < db end
                        if (a[1] or 0) ~= (b[1] or 0) then return (a[1] or 0) < (b[1] or 0) end
                        if (a[2] or 0) ~= (b[2] or 0) then return (a[2] or 0) < (b[2] or 0) end
                        return (a[3] or 0) < (b[3] or 0)
                    end)
                end
                return nodes
            end
        end)
    end
end

local function install_utils_xarch_guards(hooks, U, P_fallback)
    if type(U) ~= "table" then return end
    local math_sqrt, math_atan2 = math.sqrt, math.atan2

    if type(U.walk) == "function" then
        hooks.wrap_once(U, "walk", "det_xarch_walk", function(orig_walk)
            return function(e, dt, accel, unsnapped)
                if not hooks:is_sync_active() then
                    return orig_walk(e, dt, accel, unsnapped)
                end
                local m = e.motion
                if m.arrived then return true end
                local pos = e.pos
                local vx = m.dest.x - pos.x
                local vy = m.dest.y - pos.y
                local v_len = math_sqrt(vx * vx + vy * vy)
                if accel then
                    m.max_speed = m.max_speed + accel * dt
                end
                if m.accel and m.speed_limit and m.max_speed < m.speed_limit then
                    local ns = m.max_speed + m.accel * dt
                    if ns < 0 then ns = 0 elseif ns > m.speed_limit then ns = m.speed_limit end
                    m.max_speed = ns
                end
                local step = m.max_speed * dt
                local nx, ny = 1, 0
                if v_len > 0 then
                    nx, ny = vx / v_len, vy / v_len
                end
                if v_len <= step then
                    if unsnapped then
                        pos.x = pos.x + step * nx
                        pos.y = pos.y + step * ny
                    else
                        pos.x, pos.y = m.dest.x, m.dest.y
                    end
                    m.speed.x, m.speed.y = 0, 0
                    m.arrived = true
                    return true
                end
                if e.heading then
                    e.heading.angle = math_atan2(vy, vx)
                end
                local move = (step < v_len) and step or v_len
                local sx, sy = move * nx, move * ny
                pos.x = pos.x + sx
                pos.y = pos.y + sy
                m.speed.x, m.speed.y = sx / dt, sy / dt
                m.arrived = false
                return false
            end
        end)
    end

    if type(U.find_foremost_enemy) == "function" then
        local function cmp_ffe_det(e1, e2)
            local n1 = e1.__ffe_ntg or 0
            local n2 = e2.__ffe_ntg or 0
            if n1 ~= n2 then return n1 < n2 end
            return (e1.id or 0) < (e2.id or 0)
        end
        hooks.wrap_once(U, "find_foremost_enemy", "det_xarch_ffe", function(orig_ffe)
            return function(...)
                local first, enemies, ppos = orig_ffe(...)
                if hooks:is_sync_active() and type(enemies) == "table" and #enemies > 1 then
                    local P = P_fallback or package.loaded["path_db"]
                    for i = 1, #enemies do
                        local e = enemies[i]
                        if e and e.__ffe_ntg == nil and e.nav_path and P and P.nodes_to_goal then
                            local np = e.nav_path
                            e.__ffe_ntg = P:nodes_to_goal(np.pi, np.spi, np.ni)
                        end
                    end
                    table.sort(enemies, cmp_ffe_det)
                    first = enemies[1]
                    ppos = first and first.__ffe_pos or ppos
                end
                return first, enemies, ppos
            end
        end)
    end
end

local function install_cross_arch_determinism_guards(hooks)
    local P_main = package.loaded["path_db"]
    if not P_main then
        local ok_p, p = pcall(require, "path_db")
        if ok_p then P_main = p end
    end
    install_path_db_xarch_guards(hooks, P_main)
    if type(package.loaded["path_db_123"]) == "table" then
        install_path_db_xarch_guards(hooks, package.loaded["path_db_123"])
    end
    for i = 1, #ALL_XARCH_UTILS do
        local uname = ALL_XARCH_UTILS[i]
        local U = package.loaded[uname]
        if type(U) == "table" then
            install_utils_xarch_guards(hooks, U, P_main)
        end
    end
end

M.canonicalize_visible_coords = canonicalize_visible_coords
M.snapshot_clean_templates = snapshot_clean_templates
M.reset_dirty_templates = reset_dirty_templates
M.wrap_render_system = wrap_render_system
M.wrap_visual_systems = wrap_visual_systems
M.wrap_medical_kit = wrap_medical_kit
M.wrap_g5_reinforcements = wrap_g5_reinforcements
M.preserve_tower_swap_owner = preserve_tower_swap_owner
M.guard_tower_controller_queue_insert = guard_tower_controller_queue_insert
M.ensure_draggable_reinforcement = ensure_draggable_reinforcement
M.wrap_reinf_drag_script_utils = wrap_reinf_drag_script_utils
M.install_director_unload_guards = install_director_unload_guards
M.install_hump_timer_guards = install_hump_timer_guards
M.install_cross_arch_determinism_guards = install_cross_arch_determinism_guards

return M
