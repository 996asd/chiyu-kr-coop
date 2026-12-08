-- Unit tests for:
--   1. Android single-player adaptive_fps clock split fix in hooks_sim.lua:
--      60 -> 30 -> 60 FPS transitions preserve monotonic d.tick_ts (+= tl),
--      pass actual tick_length (tl) to all systems, and never divide by 2 or jump backward.
--   2. Single-player sim:do_tick(nil) fallback chain: tick_length -> d.tick_length -> TICK_LENGTH.
--   3. Co-op & M0 Replay (sync_on = true) strict 60Hz determinism:
--      even when caller passes tick_length = 1/30 and d.tick_length = 1/30,
--      tl is locked to TICK_LENGTH (1/60) and d.tick_ts == d.tick * TICK_LENGTH bit-for-bit.
--   4. hooks_fl_env.lua hardening:
--      - compute_aspect_sol_target_id skips pending_removal = true enemies;
--      - single-player adaptive_fps:set_scene restores stale scene.limit_fps on game:restart().
local _KR_REPO = (os.getenv("KR_MP_REPO_ROOT") or "."):gsub("\\", "/")
package.path = _KR_REPO .. "/client/?.lua;" .. _KR_REPO .. "/client/?/init.lua;" .. package.path

local bit = require("bit")
local bor = bit.bor

local passed, failed = 0, 0
local function check(name, cond, detail)
    if cond then
        passed = passed + 1
    else
        failed = failed + 1
        io.stderr:write("FAIL [" .. tostring(name) .. "]: " .. tostring(detail or "") .. "\n")
    end
end

local function approx(a, b, eps)
    return type(a) == "number" and type(b) == "number" and math.abs(a - b) <= (eps or 1e-12)
end

-- Minimal engine stubs required by KR-MP modules
package.preload["socket"] = package.preload["socket"] or function()
    return {
        tcp = function() return nil end,
        udp = function() return nil end,
        gettime = function() return 100 end,
    }
end
package.preload["hump.signal"] = package.preload["hump.signal"] or function()
    return { register = function() end, emit = function() end }
end
package.preload["entity_db"] = package.preload["entity_db"] or function()
    return { entities = {}, get_template = function() return nil end, load = function() end }
end
package.preload["klua.macros"] = package.preload["klua.macros"] or function()
    return {
        round = function(x) return math.floor(x + 0.5) end,
        clamp = function(lo, hi, v)
            if v < lo then return lo end
            if v > hi then return hi end
            return v
        end,
    }
end
package.preload["grid_db"] = package.preload["grid_db"] or function()
    return { waypoints_cache = {} }
end
package.preload["sound_db"] = package.preload["sound_db"] or function()
    return { queue = function() end }
end

local mock_sim = {
    init = function() end,
    queue_insert_entity = function() end,
    insert_entity = function() end,
    remove_entity = function() end,
    update = function(self, dt)
        local d = self.store
        if d.paused and not d.step then return end
        d.dt = dt
        d.ts = d.ts + dt
        d.to = d.to + dt
        if d.realtime_accumulator then
            local tick_length = d.tick_length or TICK_LENGTH
            while d.to >= tick_length do
                d.to = d.to - tick_length
                self:do_tick(tick_length)
                d.step = false
            end
        elseif d.to > TICK_LENGTH then
            d.to = math.max(0, math.min(TICK_LENGTH, d.to - TICK_LENGTH))
            self:do_tick(TICK_LENGTH)
            d.step = false
        end
    end,
    do_tick = function() end,
}
package.loaded["simulation"] = mock_sim

_G.TICK_LENGTH = 1 / 60
_G.DRAW_FPS = 60
_G.main = _G.main or { params = { fps = 60 } }
_G.love = _G.love or {
    timer = { getTime = function() return 100.0 end },
    system = { getOS = function() return "Android" end },
}

local prng = require("kr_mp.prng")
local hooks = require("kr_mp.hooks")
local hooks_sim = require("kr_mp.hooks_sim")
local fl_env = require("kr_mp.hooks_fl_env")

prng:install()
prng:seed_sim(20260401)
hooks.boot = { log = function() end }

local mp_flag = false
local replay_mode = "IDLE"
hooks.coop = {
    is_active = function() return mp_flag end,
    on_tick_begin = function() end,
    on_tick_end = function() end,
    before_tower_upgrade = function() end,
    after_tower_upgrade = function() end,
    on_system_gold_delta = function() end,
}
hooks.lockstep = {
    is_catching_up = function() return false end,
    is_running = function() return mp_flag end,
    on_tick_end = function() end,
}
hooks.replay = {
    is_active = function() return replay_mode == "RECORDING" or replay_mode == "REPLAYING" end,
    is_recording = function() return replay_mode == "RECORDING" end,
    is_replaying = function() return replay_mode == "REPLAYING" end,
    on_tick_end = function() end,
}

hooks_sim.install_simulation(hooks)

local function make_store(initial_tl)
    return {
        tick = 0,
        tick_ts = 0,
        ts = 0,
        to = 0,
        dt = 0,
        tick_length = initial_tl,
        realtime_accumulator = true,
        paused = false,
        step = false,
        player_gold = 300,
        lives = 20,
        wave_group_number = 1,
        entities = {},
        pending_inserts = {},
        pending_removals = {},
    }
end

local function attach_recording_systems(sim, store)
    local log = { main = {}, visual = {}, tower = {} }
    sim.store = store
    sim.systems_on_update = {
        {
            name = "tower_upgrade",
            on_update = function(self_s, dt, ts, st)
                log.tower[#log.tower + 1] = { dt = dt, ts = ts, tick = st.tick }
            end,
        },
        {
            name = "main_script",
            on_update = function(self_s, dt, ts, st)
                log.main[#log.main + 1] = { dt = dt, ts = ts, tick = st.tick }
            end,
        },
        {
            name = "particle_system",
            on_update = function(self_s, dt, ts, st)
                log.visual[#log.visual + 1] = { dt = dt, ts = ts, tick = st.tick }
            end,
        },
    }
    sim.systems_on_update_count = #sim.systems_on_update
    hooks.active_store = store
    hooks:reset_entity_ids(store.entities)
    return log
end

--------------------------------------------------------------------------------
-- Test Case 1: Android single-player adaptive_fps drop 60 -> 30 -> 60 FPS
--------------------------------------------------------------------------------
do
    mp_flag = false
    replay_mode = "IDLE"
    _G.TICK_LENGTH = 1 / 60

    local d = make_store(1 / 60)
    local log = attach_recording_systems(mock_sim, d)

    local prev_ts = d.tick_ts
    local monotonic_ok = true
    local phase1_dt_ok = true
    for _ = 1, 10 do
        mock_sim:do_tick(1 / 60)
        if not (d.tick_ts > prev_ts) then monotonic_ok = false end
        prev_ts = d.tick_ts
        local m = log.main[#log.main]
        local v = log.visual[#log.visual]
        local t = log.tower[#log.tower]
        if not (approx(m.dt, 1 / 60) and approx(v.dt, 1 / 60) and approx(t.dt, 1 / 60)) then
            phase1_dt_ok = false
        end
    end
    check("tc1_phase1_60fps_dt", phase1_dt_ok, "all systems received dt == 1/60 during 60fps phase")
    check("tc1_phase1_tick_ts", d.tick == 10 and approx(d.tick_ts, 10 / 60) and d.ts == d.tick_ts,
        string.format("tick=%d tick_ts=%.12f", d.tick, d.tick_ts))

    -- Adaptive FPS drops to 30 FPS while global TICK_LENGTH stays 1/60
    d.tick_length = 1 / 30
    local phase2_dt_ok = true
    local phase2_step_ok = true
    for _ = 1, 30 do
        local before_ts = d.tick_ts
        mock_sim:do_tick(1 / 30)
        if not (d.tick_ts > prev_ts) then monotonic_ok = false end
        if not approx(d.tick_ts - before_ts, 1 / 30) then phase2_step_ok = false end
        prev_ts = d.tick_ts
        local m = log.main[#log.main]
        local v = log.visual[#log.visual]
        local t = log.tower[#log.tower]
        if not (approx(m.dt, 1 / 30) and approx(v.dt, 1 / 30) and approx(t.dt, 1 / 30)) then
            phase2_dt_ok = false
        end
    end
    local expected_after_30 = 10 / 60 + 30 / 30
    check("tc1_phase2_30fps_dt", phase2_dt_ok, "all systems (normal+visual+tower) received dt == 1/30")
    check("tc1_phase2_step_delta", phase2_step_ok, "each 30fps tick advanced tick_ts by +1/30")
    check("tc1_phase2_total_ts",
        d.tick == 40 and approx(d.tick_ts, expected_after_30) and not approx(d.tick_ts, 40 / 60, 1e-3),
        string.format("tick_ts=%.12f expected=%.12f wrong_40_60=%.12f", d.tick_ts, expected_after_30, 40 / 60))
    check("tc1_phase2_ts_synced", d.ts == d.tick_ts, "d.ts matches d.tick_ts")

    -- Adaptive FPS recovers back to 60 FPS: must advance strictly monotonically with zero backward jump!
    d.tick_length = 1 / 60
    local ts_before_recovery = d.tick_ts
    local phase3_dt_ok = true
    local no_backward_jump = true
    for _ = 1, 10 do
        local before_ts = d.tick_ts
        mock_sim:do_tick(1 / 60)
        if d.tick_ts <= before_ts or d.tick_ts < ts_before_recovery then
            no_backward_jump = false
            monotonic_ok = false
        end
        prev_ts = d.tick_ts
        local m = log.main[#log.main]
        local v = log.visual[#log.visual]
        if not (approx(m.dt, 1 / 60) and approx(v.dt, 1 / 60)) then
            phase3_dt_ok = false
        end
    end
    local expected_final = 10 / 60 + 30 / 30 + 10 / 60
    check("tc1_phase3_60fps_dt", phase3_dt_ok, "systems receive dt == 1/60 after recovery")
    check("tc1_phase3_no_backward_jump", no_backward_jump and monotonic_ok,
        string.format("monotonic=%s final_ts=%.12f", tostring(monotonic_ok), d.tick_ts))
    check("tc1_phase3_final_ts",
        d.tick == 50 and approx(d.tick_ts, expected_final) and d.ts == d.tick_ts,
        string.format("tick=%d tick_ts=%.12f expected=%.12f", d.tick, d.tick_ts, expected_final))

    -- Also verify full simulation:update(dt) -> do_tick(tick_length) path at 30fps realtime_accumulator
    local d_upd = make_store(1 / 30)
    local log_upd = attach_recording_systems(mock_sim, d_upd)
    mock_sim:update(1 / 30)
    check("tc1_sim_update_forwards_30fps_tl",
        d_upd.tick == 1 and approx(d_upd.tick_ts, 1 / 30)
        and #log_upd.main == 1 and approx(log_upd.main[1].dt, 1 / 30),
        string.format("tick=%d ts=%.12f dt=%s", d_upd.tick, d_upd.tick_ts,
            tostring(log_upd.main[1] and log_upd.main[1].dt)))
end

--------------------------------------------------------------------------------
-- Test Case 2: Single-player do_tick(nil) fallback to d.tick_length then TICK_LENGTH
--------------------------------------------------------------------------------
do
    mp_flag = false
    replay_mode = "IDLE"
    _G.TICK_LENGTH = 1 / 60

    local d = make_store(1 / 30)
    d.tick_ts = nil -- verify defensive (d.tick_ts or 0) + tl
    local log = attach_recording_systems(mock_sim, d)

    mock_sim:do_tick(nil)
    check("tc2_nil_uses_store_tick_length",
        d.tick == 1 and approx(d.tick_ts, 1 / 30) and d.ts == d.tick_ts
        and approx(log.main[1].dt, 1 / 30) and approx(log.visual[1].dt, 1 / 30),
        string.format("tick_ts=%s dt=%s", tostring(d.tick_ts), tostring(log.main[1].dt)))

    d.tick_length = nil
    mock_sim:do_tick(nil)
    check("tc2_nil_falls_back_to_TICK_LENGTH",
        d.tick == 2 and approx(d.tick_ts, 1 / 30 + 1 / 60) and d.ts == d.tick_ts
        and approx(log.main[2].dt, 1 / 60) and approx(log.visual[2].dt, 1 / 60),
        string.format("tick_ts=%s dt=%s", tostring(d.tick_ts), tostring(log.main[2].dt)))
end

--------------------------------------------------------------------------------
-- Test Case 3: Co-op & M0 Replay (sync_on = true) strict bit-exact 60Hz lock
--------------------------------------------------------------------------------
do
    local function verify_sync_mode(tag, is_mp, rep_mode)
        mp_flag = is_mp
        replay_mode = rep_mode
        _G.TICK_LENGTH = 1 / 60

        check(tag .. "_is_sync_active", hooks:is_sync_active() == true)

        local d = make_store(1 / 30)
        d.tick_ts = 0.12345 -- perturbed starting tick_ts must be overridden by d.tick * TICK_LENGTH
        local log = attach_recording_systems(mock_sim, d)

        local all_bit_exact = true
        local all_dt_exact = true
        for k = 1, 15 do
            mock_sim:do_tick(1 / 30)
            local expected_ts = k * _G.TICK_LENGTH
            if d.tick_ts ~= expected_ts or d.ts ~= expected_ts then
                all_bit_exact = false
            end
            local m = log.main[#log.main]
            local v = log.visual[#log.visual]
            local t = log.tower[#log.tower]
            if m.dt ~= _G.TICK_LENGTH or v.dt ~= _G.TICK_LENGTH or t.dt ~= _G.TICK_LENGTH then
                all_dt_exact = false
            end
            if m.ts ~= expected_ts or v.ts ~= expected_ts or t.ts ~= expected_ts then
                all_bit_exact = false
            end
        end
        check(tag .. "_forces_tick_length_1_60", all_dt_exact,
            "all systems must receive exact TICK_LENGTH (1/60) even when tick_length=1/30 passed")
        check(tag .. "_tick_ts_bit_exact", all_bit_exact,
            string.format("tick_ts=%.17g expected=%.17g", d.tick_ts, d.tick * _G.TICK_LENGTH))
    end

    verify_sync_mode("tc3a_coop", true, "IDLE")
    verify_sync_mode("tc3b_m0_record", false, "RECORDING")
    verify_sync_mode("tc3c_m0_replay", false, "REPLAYING")

    mp_flag = false
    replay_mode = "IDLE"
end

--------------------------------------------------------------------------------
-- Test Case 4: hooks_fl_env.lua hardening
--   4a. compute_aspect_sol_target_id skips pending_removal = true enemies
--   4b. single-player adaptive_fps:set_scene restores stale scene.limit_fps
--------------------------------------------------------------------------------
do
    local sync_on = true
    local mock_hooks = {
        orig_pairs = pairs,
        deep_clone_raw = hooks.deep_clone_raw,
        wrap_once = hooks.wrap_once,
        is_sync_active = function() return sync_on end,
        register_runtime_refresher = function() end,
        refresh_runtime_hooks = function() end,
    }

    -- 4a: power_aspect_of_sol_control skips pending_removal = true enemies
    local F_BLOCK = 1
    local F_FLYING = 2
    local captured_id = "UNSET"
    local sol_tpl = {
        template_name = "power_aspect_of_sol_control",
        summon_target_radius = 120,
        vis_bans = bor(F_BLOCK, F_FLYING),
        id_enemy = nil,
        user_selection = {
            can_select_point_fn = function() return true end,
        },
        main_script = {
            insert = function(this)
                captured_id = this.id_enemy
                return true
            end,
        },
    }
    local mock_E = {
        entities = { power_aspect_of_sol_control = sol_tpl },
        get_template = function(self, name) return self.entities[name] end,
    }
    fl_env.patch_power_selection_side_effects(mock_hooks, mock_E)

    local function make_enemy(id, hp, x, y, extra)
        local e = {
            id = id,
            enemy = {},
            nav_path = { pi = 1, spi = 1, ni = 10 },
            health = { hp = hp, dead = false },
            vis = { flags = 0 },
            pos = { x = x, y = y },
        }
        if extra then
            for k, v in pairs(extra) do e[k] = v end
        end
        return e
    end

    local sol_inst = {
        pos = { x = 500, y = 400 },
        summon_target_radius = 120,
        vis_bans = bor(F_BLOCK, F_FLYING),
        id_enemy = 999,
        main_script = sol_tpl.main_script,
    }
    local store_a = {
        entities = {
            [10] = make_enemy(10, 500, 505, 402, { pending_removal = true }),
            [20] = make_enemy(20, 120, 510, 405),
        },
    }
    sol_inst.main_script.insert(sol_inst, store_a, sol_inst.main_script)
    check("tc4a_aspect_sol_skips_pending_removal",
        sol_inst.id_enemy == 20 and captured_id == 20,
        "got id_enemy=" .. tostring(sol_inst.id_enemy))

    -- When only pending_removal enemy exists in range, clears stale id_enemy to nil
    sol_inst.id_enemy = 777
    captured_id = "UNSET"
    local store_b = {
        entities = {
            [10] = make_enemy(10, 500, 505, 402, { pending_removal = true }),
        },
    }
    sol_inst.main_script.insert(sol_inst, store_b, sol_inst.main_script)
    check("tc4a_aspect_sol_clears_stale_when_only_pending_removal",
        sol_inst.id_enemy == nil and captured_id == nil,
        "got id_enemy=" .. tostring(sol_inst.id_enemy))

    -- 4b: single-player adaptive_fps:set_scene restores stale scene.limit_fps on restart
    local fake_afps = {
        max_fps = 60,
        min_fps = 30,
        fps = 60,
        tick_length = 1 / 60,
        scene = nil,
        set_scene = function(self, scene)
            -- Mirrors vanilla FL 8.2.0 dove_modules/perf/adaptive_fps.lua:set_scene
            -- which resets self.fps & store.tick_length but forgets to reset scene.limit_fps!
            self.scene = scene
            self.max_fps = 60
            self.fps = self.max_fps
            self.tick_length = 1 / self.fps
            if scene and scene.store then
                scene.store.tick_length = self.tick_length
            end
        end,
        set_fps = function(self, fps)
            self.fps = math.max(self.min_fps, math.min(self.max_fps, fps))
            self.tick_length = 1 / self.fps
            if self.scene then
                if self.scene.store then
                    self.scene.store.tick_length = self.tick_length
                end
                self.scene.limit_fps = self.fps
            end
        end,
        update = function(self, dt) return dt end,
    }
    package.loaded["dove_modules.perf.adaptive_fps"] = fake_afps

    local scene = {
        store = { tick_length = 1 / 60 },
        limit_fps = nil,
    }
    -- Install det_60hz wrappers (as happens during a prior Co-op session)
    sync_on = true
    fl_env.enforce_canonical_60hz(mock_hooks, scene.store)
    fake_afps:set_scene(scene)
    fake_afps:set_fps(30)
    check("tc4b_sync_still_clamps_fps_to_60", fake_afps.fps == 60 and scene.limit_fps == 60,
        string.format("fps=%s limit_fps=%s", tostring(fake_afps.fps), tostring(scene.limit_fps)))

    -- Switch to single-player, drop to 30 FPS, then simulate game:restart() calling set_scene(scene)
    sync_on = false
    fake_afps:set_fps(30)
    check("tc4b_sp_drop_sets_limit_fps_30",
        fake_afps.fps == 30 and scene.limit_fps == 30 and approx(scene.store.tick_length, 1 / 30),
        string.format("fps=%s limit_fps=%s tl=%s", tostring(fake_afps.fps), tostring(scene.limit_fps),
            tostring(scene.store.tick_length)))

    fake_afps:set_scene(scene)
    check("tc4b_sp_set_scene_restores_limit_fps_60",
        fake_afps.fps == 60 and scene.limit_fps == 60 and approx(scene.store.tick_length, 1 / 60),
        string.format("fps=%s limit_fps=%s tl=%s", tostring(fake_afps.fps), tostring(scene.limit_fps),
            tostring(scene.store.tick_length)))

    -- Clean up mock module
    package.loaded["dove_modules.perf.adaptive_fps"] = nil
end

print(string.format("verify_adaptive_fps_singleplayer: PASS=%d FAIL=%d", passed, failed))
if failed > 0 then
    error("verify_adaptive_fps_singleplayer failed with " .. failed .. " failures")
end
