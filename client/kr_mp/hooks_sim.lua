-- KR-MP Simulation & Game Lifecycle Hooks
-- Manages 60Hz lockstep stepping, deterministic main_script isolation/sorting, and game lifecycle.
local prng = require("kr_mp.prng")
local commands = require("kr_mp.commands")
local compat = require("kr_mp.hooks_sim_compat")
local perf = require("kr_mp.hooks_perf")
local det_math = require("kr_mp.det_math")
local cross_arch = require("kr_mp.hooks_cross_arch")
local state_hash = require("kr_mp.state_hash")
local win_util = require("kr_mp.win_util")

local M = {}

local GC_COMBAT_STEPMUL = 280
local gc_prev_stepmul = nil

local function enter_combat_gc()
    local prev = collectgarbage("setstepmul", GC_COMBAT_STEPMUL)
    if gc_prev_stepmul == nil then
        gc_prev_stepmul = (type(prev) == "number" and prev > 0) and prev or 100
    end
end

local function restore_combat_gc()
    if gc_prev_stepmul ~= nil then
        local prev = gc_prev_stepmul
        gc_prev_stepmul = nil
        collectgarbage("setstepmul", prev)
    end
end

local function parse_bisect_window(raw)
    if type(raw) ~= "string" or #raw == 0 then return 0, 0 end
    local s, e = raw:match("^%s*(%d+)%s*:%s*(%d+)%s*$")
    s, e = tonumber(s), tonumber(e)
    return (s and e and s > 0 and e >= s) and s or 0, (s and e and s > 0 and e >= s) and e or 0
end
local bisect_from, bisect_to = parse_bisect_window(os.getenv("KR_MP_BISECT_WINDOW"))

local function set_bisect_window(spec)
    bisect_from, bisect_to = parse_bisect_window(spec)
    return bisect_from, bisect_to
end

local function reload_bisect_window()
    return set_bisect_window(os.getenv("KR_MP_BISECT_WINDOW"))
end

local function log_bisect_step(hooks, d, mp_on, step_idx, sys_name)
    if not (hooks and hooks.boot and hooks.boot.log) then return end
    local snap = state_hash.compute(d, prng, mp_on and hooks.coop or nil)
    hooks.boot:log("[BISECT] tick=%d step=%d sys=%s hash=%s %s rng=%d rng_s=%s ents=%d gold=%d hp=%d",
        d.tick or 0, step_idx, tostring(sys_name or "?"), snap.hash,
        state_hash.format_sub(snap.sub), snap.rng, snap.rng_s, snap.ents, snap.gold, snap.hp_sum)
end

local function cmp_ent_id(a, b)
    return (a and a.id or 0) < (b and b.id or 0)
end

local function bump_sso_gen_for_entity(hooks, e)
    local lg = hooks.sso_list_gen
    if not lg or not e then return end
    if e.modifier then lg.modifiers = lg.modifiers + 1 end
    if e.graveyard then lg.graveyards = lg.graveyards + 1 end
    if e.tower then lg.towers = lg.towers + 1 end
    if e.main_script then lg.alive_enemies = lg.alive_enemies + 1 end
end

local function wrap_sim_skip_local_systems(hooks, S_sys)
    local sim_skip_sys = { "sso_post", "events", "count_groups", "game_upgrades", "game_upgrades_6", "health" }
    local cb_names = { "on_insert", "on_remove", "on_insert_unconditional", "on_remove_unconditional", "on_queue", "on_dequeue" }
    for _, sname in ipairs(sim_skip_sys) do
        local sys = S_sys[sname]
        if sys then
            for _, fn_name in ipairs(cb_names) do
                local is_bool_gate = (fn_name == "on_insert" or fn_name == "on_remove")
                hooks.wrap_once(sys, fn_name, "skip_local", function(orig_fn)
                    return function(self_s, entity, store, a4)
                        if entity and entity._kr_mp_local then
                            return is_bool_gate and true or nil
                        end
                        return orig_fn(self_s, entity, store, a4)
                    end
                end)
            end
        end
    end
end

local function ensure_local_ms_lists(st)
    if not st._kr_mp_local_ms_list then
        st._kr_mp_local_ms_list = {}
        st._kr_mp_local_ms_index = {}
        st._kr_mp_local_ms_count = 0
        st._kr_mp_local_ms_list1 = {}
        st._kr_mp_local_ms_index1 = {}
        st._kr_mp_local_ms_count1 = 0
    end
end

local function local_ms_register(st, entity)
    local s = entity and entity.main_script
    if not s or not s.update then return end
    ensure_local_ms_lists(st)
    if s.type == 1 then
        if st._kr_mp_local_ms_index1[entity.id] then return end
        local c = st._kr_mp_local_ms_count1 + 1
        st._kr_mp_local_ms_count1 = c
        st._kr_mp_local_ms_list1[c] = entity
        st._kr_mp_local_ms_index1[entity.id] = c
    else
        if st._kr_mp_local_ms_index[entity.id] then return end
        local c = st._kr_mp_local_ms_count + 1
        st._kr_mp_local_ms_count = c
        st._kr_mp_local_ms_list[c] = entity
        st._kr_mp_local_ms_index[entity.id] = c
    end
end

local function local_ms_unregister(st, entity)
    if not entity or not entity.id or not st._kr_mp_local_ms_list then return false end
    local idx1 = st._kr_mp_local_ms_index1[entity.id]
    if idx1 then
        local c = st._kr_mp_local_ms_count1
        local last_e = st._kr_mp_local_ms_list1[c]
        st._kr_mp_local_ms_list1[idx1] = last_e
        if last_e then st._kr_mp_local_ms_index1[last_e.id] = idx1 end
        st._kr_mp_local_ms_list1[c] = nil
        st._kr_mp_local_ms_index1[entity.id] = nil
        st._kr_mp_local_ms_count1 = c - 1
        return true
    end
    local idx = st._kr_mp_local_ms_index[entity.id]
    if idx then
        local c = st._kr_mp_local_ms_count
        local last_e = st._kr_mp_local_ms_list[c]
        st._kr_mp_local_ms_list[idx] = last_e
        if last_e then st._kr_mp_local_ms_index[last_e.id] = idx end
        st._kr_mp_local_ms_list[c] = nil
        st._kr_mp_local_ms_index[entity.id] = nil
        st._kr_mp_local_ms_count = c - 1
        return true
    end
    return false
end

local function sort_ms_array_by_id(orig_pairs, arr, idx_map, cnt)
    if not arr or not cnt or cnt <= 1 then return end
    arr[cnt + 1] = nil
    -- Count out-of-order steps: typical swap-remove leaves array nearly sorted (insertion sort is O(N) & JIT-compiled!)
    local inversions = 0
    for i = 2, cnt do
        local a, b = arr[i - 1], arr[i]
        if (a and a.id or 0) > (b and b.id or 0) then
            inversions = inversions + 1
            if inversions > 8 then break end
        end
    end
    if inversions == 0 then
        return
    elseif inversions <= 8 then
        for i = 2, cnt do
            local v = arr[i]
            local vid = v and v.id or 0
            local j = i - 1
            if j >= 1 and ((arr[j] and arr[j].id or 0) > vid) then
                while j >= 1 and ((arr[j] and arr[j].id or 0) > vid) do
                    local moved = arr[j]
                    arr[j + 1] = moved
                    if idx_map and moved and moved.id then idx_map[moved.id] = j + 1 end
                    j = j - 1
                end
                arr[j + 1] = v
                if idx_map and v and v.id then idx_map[v.id] = j + 1 end
            end
        end
        return
    end
    det_math.stable_sort(arr, cmp_ent_id)
    if idx_map then
        for i = 1, cnt do
            local e = arr[i]
            if e and e.id then idx_map[e.id] = i end
        end
    end
end

local function step_ms_coro_entity(hooks, log_ms, st, mp_on, e, force_local)
    local s = e and e.main_script
    if not s or not s.update then return end
    local is_loc = force_local or e._kr_mp_local or hooks.is_isolated_main_script_entity(e)
    if is_loc then
        hooks.local_entity_depth = hooks.local_entity_depth + 1
        prng:enter_visual()
    end
    if not s.co and s.runs ~= 0 then
        s.runs = s.runs - 1
        s.co = coroutine.create(s.update)
    end
    if s.co then
        local prev_dom = st._dominant_entity
        st._dominant_entity = e
        local co = s.co
        local gold_before = (mp_on and not is_loc) and (st.player_gold or 0) or 0
        local success, err = coroutine.resume(co, e, st, s)
        if mp_on and not is_loc then
            local gdelta = (st.player_gold or 0) - gold_before
            if gdelta ~= 0 then
                hooks.coop:on_system_gold_delta(st, gdelta, e._mp_actor or e._mp_owner or 1)
            end
        end
        if (not success and s.co == co) or coroutine.status(co) == "dead" then
            if s.co == co then s.co = nil end
        end
        if not success and err ~= nil and err ~= "cannot resume dead coroutine" then
            log_ms.error("Error running coro: %s", debug.traceback(co, tostring(err)))
            if s.on_error then
                st._dominant_entity = e
                local cleaned, cleanup_err = pcall(s.on_error, e, st, s)
                if not cleaned then
                    log_ms.error("Error cleaning up %s: %s", tostring(e.template_name), tostring(cleanup_err))
                end
            end
        end
        st._dominant_entity = prev_dom
    end
    if is_loc then
        prng:exit_visual()
        hooks.local_entity_depth = hooks.local_entity_depth - 1
    end
end

local function step_ms_direct_entity(hooks, st, mp_on, e, force_local)
    local s = e and e.main_script
    if not s or not s.update then return end
    local is_loc = force_local or e._kr_mp_local or hooks.is_isolated_main_script_entity(e)
    if is_loc then
        hooks.local_entity_depth = hooks.local_entity_depth + 1
        prng:enter_visual()
    end
    local prev_dom = st._dominant_entity
    st._dominant_entity = e
    local gold_before = (mp_on and not is_loc) and (st.player_gold or 0) or 0
    s.update(e, st, s)
    if mp_on and not is_loc then
        local gdelta = (st.player_gold or 0) - gold_before
        if gdelta ~= 0 then
            hooks.coop:on_system_gold_delta(st, gdelta, e._mp_actor or e._mp_owner or 1)
        end
    end
    st._dominant_entity = prev_dom
    if is_loc then
        prng:exit_visual()
        hooks.local_entity_depth = hooks.local_entity_depth - 1
    end
end

-- Wrap sys.main_script so local UI/particle emitters never enter swap-remove sim arrays,
-- and pure simulation main_script entities always execute in canonical ascending e.id order.
local function wrap_main_script_system(hooks, S_sys, E)
    local ms = S_sys.main_script
    if not ms then return end

    local log_ms = require("klua.log"):new("systems")
    local orig_pairs = hooks.orig_pairs

    hooks.wrap_once(ms, "init", "ms_iso", function(orig_ms_init)
        return function(self_ms, st)
            local res = orig_ms_init(self_ms, st)
            st._kr_mp_local_ms_list = {}
            st._kr_mp_local_ms_index = {}
            st._kr_mp_local_ms_count = 0
            st._kr_mp_local_ms_list1 = {}
            st._kr_mp_local_ms_index1 = {}
            st._kr_mp_local_ms_count1 = 0
            st._kr_mp_ms_dirty = false
            st._kr_mp_ms1_dirty = false
            return res
        end
    end)

    hooks.wrap_once(ms, "on_insert_unconditional", "ms_iso", function(orig_ms_ins_u)
        return function(self_ms, entity, st)
            if hooks.is_isolated_main_script_entity(entity) then
                local_ms_register(st, entity)
                return
            end
            orig_ms_ins_u(self_ms, entity, st)
            local s = entity and entity.main_script
            if s and s.update then
                if s.type == 1 then
                    local c = st.entities_with_main_script_on_update_count1 or 0
                    local arr = st.entities_with_main_script_on_update1
                    if c > 1 and arr and arr[c - 1] and arr[c] and (arr[c - 1].id or 0) > (arr[c].id or 0) then
                        st._kr_mp_ms1_dirty = true
                    end
                else
                    local c = st.entities_with_main_script_on_update_count or 0
                    local arr = st.entities_with_main_script_on_update
                    if c > 1 and arr and arr[c - 1] and arr[c] and (arr[c - 1].id or 0) > (arr[c].id or 0) then
                        st._kr_mp_ms_dirty = true
                    end
                end
            end
        end
    end)

    hooks.wrap_once(ms, "on_remove_unconditional", "ms_iso", function(orig_ms_rem_u)
        return function(self_ms, entity, st)
            if local_ms_unregister(st, entity) then
                return
            end
            local s = entity and entity.main_script
            if s and s.update and entity and entity.id then
                if s.type == 1 then
                    local idx = st.entities_with_main_script_on_update_index1 and st.entities_with_main_script_on_update_index1[entity.id]
                    local c = st.entities_with_main_script_on_update_count1 or 0
                    if idx and idx < c then
                        st._kr_mp_ms1_dirty = true
                    end
                else
                    local idx = st.entities_with_main_script_on_update_index and st.entities_with_main_script_on_update_index[entity.id]
                    local c = st.entities_with_main_script_on_update_count or 0
                    if idx and idx < c then
                        st._kr_mp_ms_dirty = true
                    end
                end
            end
            return orig_ms_rem_u(self_ms, entity, st)
        end
    end)

    hooks.wrap_once(ms, "on_update", "ms_iso", function()
        return function(self_ms, dt, ts, st)
            local mp_on = hooks:is_mp_active()
            local sync_on = hooks:is_sync_active()
            if st.entities_with_main_script_on_update then
                local cnt = st.entities_with_main_script_on_update_count or #st.entities_with_main_script_on_update
                if sync_on and st._kr_mp_ms_dirty then
                    sort_ms_array_by_id(orig_pairs, st.entities_with_main_script_on_update, st.entities_with_main_script_on_update_index, cnt)
                    st._kr_mp_ms_dirty = false
                end
                for i = 1, cnt do
                    local e = st.entities_with_main_script_on_update[i]
                    if e then step_ms_coro_entity(hooks, log_ms, st, mp_on, e, false) end
                end
                local list1 = st.entities_with_main_script_on_update1
                if list1 then
                    local cnt1 = st.entities_with_main_script_on_update_count1 or #list1
                    if sync_on and st._kr_mp_ms1_dirty then
                        sort_ms_array_by_id(orig_pairs, list1, st.entities_with_main_script_on_update_index1, cnt1)
                        st._kr_mp_ms1_dirty = false
                    end
                    for i = 1, cnt1 do
                        local e = list1[i]
                        if e then step_ms_direct_entity(hooks, st, mp_on, e, false) end
                    end
                end
                -- Run isolated local UI controllers & visual-particle scripts AFTER all sim scripts
                local loc_list = st._kr_mp_local_ms_list
                if loc_list then
                    for i = 1, (st._kr_mp_local_ms_count or 0) do
                        local e = loc_list[i]
                        if e then step_ms_coro_entity(hooks, log_ms, st, mp_on, e, true) end
                    end
                end
                local loc_list1 = st._kr_mp_local_ms_list1
                if loc_list1 then
                    for i = 1, (st._kr_mp_local_ms_count1 or 0) do
                        local e = loc_list1[i]
                        if e then step_ms_direct_entity(hooks, st, mp_on, e, true) end
                    end
                end
            else
                for _, e in E:filter_iter(st.entities, "main_script") do
                    step_ms_coro_entity(hooks, log_ms, st, mp_on, e, false)
                end
            end
        end
    end)
end

local CATCHUP_BUDGET_SEC = 0.012 -- 12ms wall-clock budget per render frame for headless catch-up
local CATCHUP_MIN_STEPS = 4
local CATCHUP_MAX_STEPS = 120

local function step_mp_update(hooks, self_sim, d, dt)
    if hooks.lockstep:is_catching_up() then
        if main and main.handler and main.handler.active_item ~= game then
            return
        end
        local min_step = CATCHUP_MIN_STEPS
        local max_step = CATCHUP_MAX_STEPS
        if hooks.lockstep.blackbox_replay then
            local env_sp = tonumber(os.getenv("KR_MP_BLACKBOX_SPEED"))
            if env_sp and env_sp >= 1 then
                max_step = math.min(CATCHUP_MAX_STEPS, math.floor(env_sp))
                min_step = math.min(min_step, max_step)
            end
        end
        local get_time = love and love.timer and love.timer.getTime -- lint:allow (frame budget pacing, never affects sim state)
        local t_start = get_time and get_time() or 0
        local stepped = 0
        while stepped < max_step do
            if d.paused or not hooks.lockstep:is_catching_up() then break end
            if not hooks.lockstep:can_step_tick((d.tick or 0) + 1) then break end
            d.dt = TICK_LENGTH
            d.to = 0
            self_sim:do_tick()
            stepped = stepped + 1
            if stepped % 5 == 0 then
                collectgarbage("step", 24)
            end
            if stepped >= min_step and get_time and (get_time() - t_start) >= CATCHUP_BUDGET_SEC then
                break
            end
        end
        d.step = false
        return
    end
    if not hooks.lockstep:is_running() then
        return
    end
    if os.getenv("KR_MP_AUTO_COOP_FAST") == "1" then
        -- Cap to 8 ticks/frame (<=160 turns/s @ 60fps) so fast CPUs stay safely below Go server's 200 msg/s rate limit
        for _ = 1, 8 do
            if d.paused or not hooks.lockstep:is_running() then break end
            if not hooks.lockstep:can_step_tick((d.tick or 0) + 1) then break end
            d.dt = TICK_LENGTH
            d.to = 0
            self_sim:do_tick()
        end
        d.step = false
        return
    end
    local spd = hooks.lockstep.game_speed or 1
    local max_steps = math.min(spd + 1, 3)
    d.dt = TICK_LENGTH
    d.to = d.to + dt * spd
    -- Weak-net gentle jitter-buffer refill: when >=3 complete turns queued ahead after a stall at 1x,
    -- smoothly add 1 extra tick every 5 render frames (~1.2x visual catch-up, zero determinism impact).
    local ls = hooks.lockstep
    if spd == 1 and ls.is_weak_net and ls:is_weak_net()
        and ((ls.highest_complete_turn or -1) - (ls.current_turn or 0)) >= 3 then
        hooks._weak_refill_fc = (hooks._weak_refill_fc or 0) + 1
        if hooks._weak_refill_fc >= 5 then
            hooks._weak_refill_fc = 0
            d.to = d.to + TICK_LENGTH
        end
    else
        hooks._weak_refill_fc = 0
    end
    local stepped = 0
    while d.to >= TICK_LENGTH and stepped < max_steps do
        if d.paused or not hooks.lockstep:is_running() then break end
        if hooks.lockstep:can_step_tick((d.tick or 0) + 1) then
            d.to = d.to - TICK_LENGTH
            self_sim:do_tick()
            d.step = false
            stepped = stepped + 1
        else
            -- Waiting for remote peer's turn packet; clamp accumulator to prevent burst-spikes
            d.to = TICK_LENGTH
            break
        end
    end
    local max_acc = TICK_LENGTH * max_steps
    if d.to > max_acc then
        d.to = max_acc
    end
end

local function step_replay_update(hooks, self_sim, d, dt, km)
    if hooks.replay:is_replaying() then
        local speed = hooks.replay:get_replay_speed()
        if speed > 1 then
            for _ = 1, speed do
                if d.paused or not hooks.replay:is_replaying() then break end
                d.dt = TICK_LENGTH
                d.to = 0
                self_sim:do_tick()
            end
            d.step = false
            return true
        end
        d.dt = TICK_LENGTH
        d.to = d.to + dt
        if d.to > TICK_LENGTH then
            d.to = km.clamp(0, TICK_LENGTH, d.to - TICK_LENGTH)
            self_sim:do_tick()
            d.step = false
        end
        return true
    end
    if hooks.replay:is_recording() then
        if hooks.replay.auto_verify then
            for _ = 1, 25 do
                if d.paused or not hooks.replay:is_recording() then break end
                d.dt = TICK_LENGTH
                d.to = 0
                self_sim:do_tick()
            end
            d.step = false
            return true
        end
        d.dt = TICK_LENGTH
        d.to = d.to + dt
        if d.to > TICK_LENGTH then
            d.to = km.clamp(0, TICK_LENGTH, d.to - TICK_LENGTH)
            self_sim:do_tick()
            d.step = false
        end
        return true
    end
    return false
end

local function attach_runtime_compat_hooks(hooks, E, S_sys)
    compat.wrap_medical_kit(hooks, E)
    compat.wrap_g5_reinforcements(hooks, E)
    compat.wrap_reinf_drag_script_utils(hooks)
    compat.install_cross_arch_determinism_guards(hooks)
    perf.install_sim(hooks, S_sys)
end

local function install_sim_init_hook(hooks, sim, E)
    return hooks.wrap_once(sim, "init", "sim_core", function(orig_init)
        return function(self_sim, store, system_names)
            hooks:ensure_game_and_gui_hooks()
            hooks.boot:log("sim:init called (level=%s, mode=%s, diff=%s)",
                tostring(store and store.level_idx), tostring(store and store.level_mode), tostring(store and store.level_difficulty))
            hooks.active_store = store
            if hooks.reset_entity_ids then hooks:reset_entity_ids() else hooks.entity_ids, hooks.entity_id_set = {}, {} end
            hooks.co_counter = 0
            hooks.local_entity_depth = 0
            hooks.local_entity_id = hooks.LOCAL_ID_BASE
            det_math.reset_scratch_depth()
            if E then E.last_id = 1 end

            local GR_init = require("grid_db")
            if GR_init and GR_init.waypoints_cache then GR_init.waypoints_cache = {} end

            if hooks:is_mp_active() then
                commands:reset()
                hooks.coop:on_before_sim_init(store)
            elseif hooks.replay then
                hooks.replay:on_before_sim_init(store)
            end

            compat.install_entity_db_load_guard(hooks, E)

            if hooks:is_sync_active() then
                enter_combat_gc()
                compat.enforce_canonical_60hz(hooks, store)
                compat.guard_hero_enhance_mod(hooks)
                compat.canonicalize_visible_coords(store)
                compat.reset_dirty_templates(hooks, E)
                cross_arch.sync_det_trig(hooks)
            else
                cross_arch.set_det_trig_active(false)
                restore_combat_gc()
            end

            local S_sys = require("systems")
            compat.wrap_visual_systems(hooks, S_sys)
            compat.wrap_render_system(hooks, S_sys, E)
            hooks.wrap_local_ui(self_sim, "prepare_render")
            wrap_sim_skip_local_systems(hooks, S_sys)
            wrap_main_script_system(hooks, S_sys, E)
            if store then store._kr_mp_perf_ready = false end
            attach_runtime_compat_hooks(hooks, E, S_sys)

            hooks.sim_exec_depth = hooks.sim_exec_depth + 1
            prng:enter_sim()
            local ok, err = pcall(orig_init, self_sim, store, system_names)
            prng:exit_sim()
            hooks.sim_exec_depth = hooks.sim_exec_depth - 1
            if not ok then
                det_math.reset_scratch_depth()
                error(err)
            end

            -- Re-attach template & script_utils hooks AFTER orig_init (E:load() creates/reloads E.entities & script_utils)
            if hooks:is_sync_active() then
                compat.enforce_canonical_60hz(hooks, store)
                compat.guard_hero_enhance_mod(hooks)
                cross_arch.sync_det_trig(hooks)
            end
            attach_runtime_compat_hooks(hooks, E, S_sys)

            -- Rebuild initial sorted entity_ids from any entities inserted directly during init
            if hooks.reset_entity_ids then
                hooks:reset_entity_ids(store.entities)
            else
                hooks.entity_ids, hooks.entity_id_set = {}, {}
            end
            perf.reset(store, hooks.orig_pairs)

            if hooks:is_mp_active() then
                hooks.coop:on_after_sim_init(store)
            elseif hooks.replay then
                hooks.replay:on_after_sim_init(store)
            end
        end
    end)
end

local function run_guarded_entity_op(hooks, st, is_local, is_poss, saved_cnt, saved_max, orig_fn, self_sim, e)
    if is_poss and st then st._kr_mp_poss_depth = (st._kr_mp_poss_depth or 0) + 1 end
    local ok, err = pcall(orig_fn, self_sim, e)
    if is_poss and st then st._kr_mp_poss_depth = math.max(0, (st._kr_mp_poss_depth or 1) - 1) end
    if is_local then
        if st and saved_cnt ~= nil then
            st.entity_count = saved_cnt
            st.entity_max = saved_max
        end
        prng:exit_visual()
        hooks.local_entity_depth = hooks.local_entity_depth - 1
    end
    if not ok then error(err) end
end

local function install_sim_entity_hooks(hooks, sim, E)
    hooks.wrap_once(sim, "queue_insert_entity", "sim_core", function(orig_qins)
        return function(self_sim, e)
            local st = self_sim.store
            if e and not e._kr_mp_local and st
                and not compat.guard_tower_controller_queue_insert(hooks, self_sim, st, e, commands) then
                return
            end
            return orig_qins(self_sim, e)
        end
    end)

    hooks.wrap_once(sim, "insert_entity", "sim_core", function(orig_insert)
        return function(self_sim, e)
            local is_local = e and e._kr_mp_local
            local st = self_sim.store
            local saved_cnt = is_local and st and st.entity_count or nil
            local saved_max = is_local and st and st.entity_max or nil
            if is_local then
                hooks.local_entity_depth = hooks.local_entity_depth + 1
                prng:enter_visual()
            else
                compat.ensure_draggable_reinforcement(st, e, E)
                if commands.is_tower_swap_controller(e) then
                    commands.acquire_tower_controller_lock(st, e)
                end
                if hooks:is_mp_active() then
                    compat.preserve_tower_swap_owner(st, e)
                    if st == hooks.active_store and e and e.hero then
                        hooks.coop:on_before_entity_inserted(e, st)
                    end
                end
            end
            local is_poss = not is_local and e and (e._possession_skill_active or e._possession_skill_effect)
            if is_local or is_poss then
                run_guarded_entity_op(hooks, st, is_local, is_poss, saved_cnt, saved_max, orig_insert, self_sim, e)
            else
                orig_insert(self_sim, e)
            end
            if self_sim.store == hooks.active_store and e and e.id and self_sim.store.entities[e.id] == e then
                hooks:add_entity_id(e.id)
                perf.on_insert(self_sim.store, e)
                if not is_local then bump_sso_gen_for_entity(hooks, e) end
                if hooks:is_mp_active() and e.hero then hooks.coop:on_entity_inserted(e, self_sim.store) end
            end
        end
    end)

    local trace_rem = (os.getenv("KR_MP_TRACE_ENTITIES") == "1")
    local trace_rem_from = tonumber(os.getenv("KR_MP_TRACE_TICK_FROM") or "0") or 0
    local trace_rem_to = tonumber(os.getenv("KR_MP_TRACE_TICK_TO") or "0") or 0

    hooks.wrap_once(sim, "remove_entity", "sim_core", function(orig_remove)
        return function(self_sim, e)
            local is_local = e and e._kr_mp_local
            local st = self_sim.store
            if not is_local and st and commands.is_tower_swap_controller(e) then
                commands.release_tower_controller_lock(st, e)
            end
            if trace_rem and not is_local and st and e and hooks.boot then
                local tk = st.tick or 0
                if tk >= trace_rem_from and tk <= trace_rem_to then
                    hooks.boot:log("TRACE_REM [SIM]   tick=%d tpl=%s id=%s ps=%s timed=%s tween=%s ms=%s",
                        tk, tostring(e.template_name), tostring(e.id),
                        tostring(e.particle_system ~= nil), tostring(e.timed ~= nil),
                        tostring(e.tween ~= nil), tostring(e.main_script ~= nil))
                end
            end
            local saved_cnt = is_local and st and st.entity_count or nil
            local saved_max = is_local and st and st.entity_max or nil
            if is_local then
                hooks.local_entity_depth = hooks.local_entity_depth + 1
                prng:enter_visual()
            end
            local is_poss = not is_local and e and (e._possession_skill_active or e._possession_skill_effect)
            if is_local or is_poss then
                run_guarded_entity_op(hooks, st, is_local, is_poss, saved_cnt, saved_max, orig_remove, self_sim, e)
            else
                orig_remove(self_sim, e)
            end
            if st == hooks.active_store and e and e.id and st.entities[e.id] == nil then
                hooks.entity_tombstones = (hooks.entity_tombstones or 0) + 1
                perf.on_remove(st, e)
                if not is_local then bump_sso_gen_for_entity(hooks, e) end
            end
        end
    end)
end

local function run_do_tick_body(hooks, self_sim, d, tick_length)
    local mp_on = hooks:is_mp_active()
    local sync_on = hooks:is_sync_active()
    local tl = sync_on and TICK_LENGTH or (tick_length or d.tick_length or TICK_LENGTH)
    d.tick = d.tick + 1
    if sync_on then
        d.tick_ts = d.tick * tl
    else
        d.tick_ts = (d.tick_ts or 0) + tl
    end
    d.ts = d.tick_ts

    if mp_on then
        hooks.coop:on_tick_begin(d)
    end

    -- 1. Flush tick-synchronized player commands BEFORE pending_inserts/systems
    commands:flush_tick(d.tick, game, hooks.boot)

    -- 2. Standard entity insert/remove flush
    if self_sim.flush_pending_entities then
        self_sim:flush_pending_entities()
    else
        while #d.pending_inserts > 0 do
            self_sim:insert_entity(table.remove(d.pending_inserts, 1))
        end
        while #d.pending_removals > 0 do
            self_sim:remove_entity(table.remove(d.pending_removals, 1))
        end
    end

    -- Compact entity_ids right after batch removals so every system & filter scans zero tombstones
    if (hooks.entity_tombstones or 0) >= 16 and hooks.compact_entity_ids then
        hooks:compact_entity_ids(d.entities)
    end

    -- 3. Run all simulation systems in exact order; isolate visual systems & account Co-op gold deltas
    local headless_catchup = mp_on and hooks.lockstep ~= nil
        and hooks.lockstep:is_catching_up() and not hooks.lockstep.blackbox_replay
    local do_bisect = (bisect_from > 0 and d.tick >= bisect_from and d.tick <= bisect_to)
    if do_bisect then
        log_bisect_step(hooks, d, mp_on, 0, "flush")
    end
    local sys_cnt = self_sim.systems_on_update_count or #self_sim.systems_on_update
    for i = 1, sys_cnt do
        local sys = self_sim.systems_on_update[i]
        if hooks.VISUAL_SYSTEMS[sys.name] then
            if not (headless_catchup and (sys.name == "sound_events" or sys.name == "texts")) then
                hooks.local_entity_depth = hooks.local_entity_depth + 1
                prng:enter_visual()
                sys:on_update(tl, d.tick_ts, d)
                prng:exit_visual()
                hooks.local_entity_depth = hooks.local_entity_depth - 1
            end
        elseif mp_on and sys.name == "tower_upgrade" then
            hooks.coop:before_tower_upgrade(d)
            sys:on_update(tl, d.tick_ts, d)
            hooks.coop:after_tower_upgrade(d)
        elseif mp_on and sys.name ~= "main_script" then
            local gold_before = d.player_gold or 0
            sys:on_update(tl, d.tick_ts, d)
            local gdelta = (d.player_gold or 0) - gold_before
            if gdelta ~= 0 then
                hooks.coop:on_system_gold_delta(d, gdelta, nil)
            end
        else
            sys:on_update(tl, d.tick_ts, d)
        end
        if do_bisect then
            log_bisect_step(hooks, d, mp_on, i, sys.name)
        end
    end
    if do_bisect and hooks.boot and hooks.boot.log then
        hooks.boot:log("[BISECT_ENTS] tick=%d %s", d.tick or 0, state_hash.build_diag_summary(d, 24))
    end

    -- 4. Keep entity_ids compact if any direct removals happened during systems
    if ((hooks.entity_tombstones or 0) >= 32 or #hooks.entity_ids > (d.entity_count or 0) + 64)
        and hooks.compact_entity_ids then
        hooks:compact_entity_ids(d.entities)
    end

    -- 5. Record / Verify checksum every 30 ticks (while store.player_gold is still canonical!)
    if mp_on and hooks.lockstep then
        hooks.lockstep:on_tick_end(d)
        hooks.coop:on_tick_end(d)
    elseif hooks.replay then
        hooks.replay:on_tick_end(d)
    end
end

local function install_sim_tick_hooks(hooks, sim, km)
    hooks.wrap_once(sim, "update", "sim_core", function(orig_update)
        return function(self_sim, dt)
            local d = self_sim.store
            if not d then return end
            if d.paused and not d.step then return end

            if hooks:is_mp_active() and hooks.lockstep then
                step_mp_update(hooks, self_sim, d, dt)
                return
            end
            if hooks.replay and step_replay_update(hooks, self_sim, d, dt, km) then
                return
            end
            return orig_update(self_sim, dt)
        end
    end)

    hooks.wrap_once(sim, "do_tick", "sim_core", function()
        return function(self_sim, tick_length)
            local d = self_sim.store
            local saved_loc_depth = hooks.local_entity_depth
            local saved_prng_depth = #prng.mode_stack
            hooks.sim_exec_depth = hooks.sim_exec_depth + 1
            prng:enter_sim()
            local ok_tick, err_tick = pcall(run_do_tick_body, hooks, self_sim, d, tick_length)
            if ok_tick then
                prng:exit_sim()
            else
                hooks.local_entity_depth = saved_loc_depth
                prng:restore_depth(saved_prng_depth)
                det_math.reset_scratch_depth()
            end
            hooks.sim_exec_depth = hooks.sim_exec_depth - 1
            if not ok_tick then error(err_tick) end
        end
    end)
end

local function install_catchup_audio_guard(hooks, sound_db_ref)
    local S_db = sound_db_ref
    if not S_db then
        local ok_s, loaded = pcall(require, "sound_db")
        if ok_s then S_db = loaded end
    end
    if type(S_db) ~= "table" then return false end
    return hooks.wrap_once(S_db, "queue", "catchup_mute", function(orig_queue)
        return function(self_s, id, options)
            if hooks.lockstep and hooks.lockstep:is_catching_up() and not hooks.lockstep.blackbox_replay then
                -- Keep looping BGM intact; drop transient SFX bursts during fast-forward catch-up
                local keep_bgm = (type(id) == "string" and id:sub(1, 5) == "Music")
                    or (type(options) == "table" and options.loop == true)
                if not keep_bgm then
                    return
                end
            end
            return orig_queue(self_s, id, options)
        end
    end)
end

function M.install_simulation(hooks)
    if win_util.is_windows() then
        local dll_path = win_util.get_base_dir() .. "\\render_timsort.dll"
        local ts_status, ts_err = win_util.probe_dll_load(dll_path)
        hooks.render_timsort_status = ts_status
        hooks.render_timsort_err = ts_err
        if ts_status ~= "ok" and hooks.boot and hooks.boot.log then
            hooks.boot:log("[RENDER] render_timsort.dll probe: status=%s err=%s path=%s",
                tostring(ts_status), tostring(ts_err), dll_path)
        end
    end
    local sim = win_util.with_suppressed_error_box(function()
        return require("simulation")
    end)
    if not sim then return end

    local km = require("klua.macros")
    local E = require("entity_db")
    local S_loaded = package.loaded["systems"]
    if type(S_loaded) == "table" then
        compat.wrap_render_system(hooks, S_loaded, E)
    end

    if not install_sim_init_hook(hooks, sim, E) then return end
    install_catchup_audio_guard(hooks)
    if hooks.register_runtime_refresher then
        hooks:register_runtime_refresher("cross_arch", compat.install_cross_arch_determinism_guards)
        hooks:register_runtime_refresher("reinf_drag", compat.wrap_reinf_drag_script_utils)
        hooks:register_runtime_refresher("perf_utils", perf.install_util_hooks)
    end
    compat.guard_hero_enhance_mod(hooks)
    compat.install_entity_db_load_guard(hooks, E)
    install_sim_entity_hooks(hooks, sim, E)
    install_sim_tick_hooks(hooks, sim, km)
    hooks.boot:log("Simulation hooks installed successfully.")
end

function M.install_game(hooks, g)
    if not g then return end
    local ok = hooks.wrap_once(g, "init", "game_core", function(orig_game_init)
        return function(self_g, ...)
            orig_game_init(self_g, ...)
            local gui = self_g.game_gui or package.loaded["game_gui"]
            hooks:install_gui_hooks(gui)
            if hooks.coop and hooks.coop:is_active() then
                hooks.coop:on_game_gui_ready(gui)
                hooks.coop:on_game_ready()
            end
        end
    end)
    if not ok then return end
    hooks.installed_game = true

    hooks.wrap_once(g, "restart", "game_core", function(orig_game_restart)
        return function(self_g, ...)
            orig_game_restart(self_g, ...)
            local gui = self_g.game_gui or package.loaded["game_gui"]
            hooks:install_gui_hooks(gui)
            if hooks.coop and hooks.coop:is_active() then
                hooks.coop:on_game_gui_ready(gui)
                hooks.coop:on_game_ready()
            end
        end
    end)

    hooks.wrap_once(g, "update", "game_core", function(orig_game_update)
        return function(self_g, dt)
            if hooks:is_sync_active() then
                -- Bypass FL's local q/e/r/x/z keyboard speed hacks during deterministic record/replay or Co-op
                self_g.simulation:update(dt)
                if self_g.simulation.prepare_render then
                    self_g.simulation:prepare_render(dt)
                end
                self_g.game_gui:update(dt)
                return
            end
            return orig_game_update(self_g, dt)
        end
    end)

    if type(g.debug_keypressed) == "function" then
        hooks.wrap_once(g, "debug_keypressed", "game_core", function(orig_dbg_key)
            return function(self_g, key, isrepeat)
                if hooks:is_sync_active() then
                    return false
                end
                return orig_dbg_key(self_g, key, isrepeat)
            end
        end)
    end

    hooks.wrap_once(g, "destroy", "game_core", function(orig_game_destroy)
        return function(self_g, ...)
            restore_combat_gc()
            cross_arch.set_det_trig_active(false)
            if hooks.replay then
                hooks.replay:on_game_destroy()
            end
            return orig_game_destroy(self_g, ...)
        end
    end)

    hooks.boot:log("Game hooks installed successfully (lazy).")
end

M.CATCHUP_BUDGET_SEC = CATCHUP_BUDGET_SEC
M.CATCHUP_MIN_STEPS = CATCHUP_MIN_STEPS
M.CATCHUP_MAX_STEPS = CATCHUP_MAX_STEPS
M.GC_COMBAT_STEPMUL = GC_COMBAT_STEPMUL
M.enter_combat_gc = enter_combat_gc
M.restore_combat_gc = restore_combat_gc
M.set_bisect_window = set_bisect_window
M.reload_bisect_window = reload_bisect_window
M.install_catchup_audio_guard = install_catchup_audio_guard
M._step_mp_update = step_mp_update
M._run_do_tick_body = run_do_tick_body

return M
