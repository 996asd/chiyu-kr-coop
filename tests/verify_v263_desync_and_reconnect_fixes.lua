-- Unit test suite for v2.6.3 determinism, E:load() script-table cleanup,
-- Direct Cold-Reconnect watchdog/hash verification, catch-up GUI isolation,
-- and cross-arch targeting tie-breakers (Tasks 1A, 1B, 2a-2d, 3).
package.path = "client/?.lua;client/?/init.lua;" .. package.path

local passed, failed = 0, 0
local function check(name, cond, detail)
    if cond then
        passed = passed + 1
    else
        failed = failed + 1
        print("FAIL [" .. name .. "]: " .. tostring(detail or ""))
    end
end

-- Minimal stubs required by KR-MP modules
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
    return { entities = {}, get_template = function() return nil end }
end
package.preload["klua.macros"] = package.preload["klua.macros"] or function()
    return { round = function(x) return math.floor(x + 0.5) end }
end
package.preload["grid_db"] = package.preload["grid_db"] or function()
    return { waypoints_cache = {} }
end

local now_time = 100.0
_G.love = {
    timer = { getTime = function() return now_time end },
}
_G.TICK_LENGTH = 1 / 60

--------------------------------------------------------------------------------
-- 1. Task 1A: Combat particle_system classification & state_hash inclusion
--------------------------------------------------------------------------------
local hooks = require("kr_mp.hooks")
local state_hash = require("kr_mp.state_hash")
local prng = require("kr_mp.prng")
prng:install()
prng:seed_sim(424242)

do
    local fox_trail = {
        id = 146553,
        template_name = "ps_nine_tailed_fox_underground_trail",
        pos = { x = 412.5, y = 298.25 },
        particle_system = { name = "ninetailedfox_teleport_smoke_particle_run", loop = false },
        motion = { max_speed = 120, dest = { x = 500, y = 300 } },
        nav_path = { pi = 1, spi = 2, ni = 45 },
        main_script = { update = function() end },
        damage_min = 4,
        damage_max = 6,
        damage_type = 1,
        damage_radius = 45,
    }
    local pure_visual_ps = {
        id = 146554,
        template_name = "ps_hero_mecha_smoke_1",
        pos = { x = 100, y = 200 },
        particle_system = { name = "smoke", emit_duration = 0.5 },
        main_script = { update = function() end },
    }
    local dps_ps = {
        id = 146555,
        template_name = "ps_custom_poison",
        pos = { x = 200, y = 200 },
        particle_system = { name = "poison" },
        dps = { damage_min = 5 },
    }
    local local_ps = {
        id = hooks.LOCAL_ID_BASE + 7,
        _kr_mp_local = true,
        template_name = "ps_nine_tailed_fox_underground_trail",
        particle_system = { name = "preview" },
        damage_min = 4,
    }

    check("t1a_fox_is_combat_ps", hooks.is_combat_particle_entity(fox_trail) == true)
    check("t1a_fox_not_isolated", hooks.is_isolated_main_script_entity(fox_trail) == false)
    check("t1a_dps_ps_not_isolated", hooks.is_isolated_main_script_entity(dps_ps) == false)
    check("t1a_visual_ps_not_combat", hooks.is_combat_particle_entity(pure_visual_ps) == false)
    check("t1a_visual_ps_still_isolated", hooks.is_isolated_main_script_entity(pure_visual_ps) == true)
    check("t1a_local_ui_still_isolated", hooks.is_isolated_main_script_entity(local_ps) == true)

    -- state_hash counts & hashes combat particle_system (into proj), while ignoring pure visual emitters
    local soldier = {
        id = 115070,
        template_name = "soldier_re_5_1",
        soldier = {},
        pos = { x = 415, y = 300 },
        health = { hp = 146, dead = false },
    }
    local st_base = { tick = 48270, player_gold = 500, lives = 20, wave_group_number = 12, entities = { [115070] = soldier } }
    local st_vis = { tick = 48270, player_gold = 500, lives = 20, wave_group_number = 12, entities = { [115070] = soldier, [146554] = pure_visual_ps } }
    local st_fox = { tick = 48270, player_gold = 500, lives = 20, wave_group_number = 12, entities = { [115070] = soldier, [146553] = fox_trail } }
    local fox_moved = {
        id = 146553,
        template_name = "ps_nine_tailed_fox_underground_trail",
        pos = { x = 420.5, y = 298.25 },
        particle_system = fox_trail.particle_system,
        motion = fox_trail.motion,
        nav_path = fox_trail.nav_path,
        damage_min = 4,
    }
    local st_fox2 = { tick = 48270, player_gold = 500, lives = 20, wave_group_number = 12, entities = { [115070] = soldier, [146553] = fox_moved } }

    local h_base = state_hash.compute(st_base, prng, nil)
    local h_vis = state_hash.compute(st_vis, prng, nil)
    local h_fox = state_hash.compute(st_fox, prng, nil)
    local h_fox2 = state_hash.compute(st_fox2, prng, nil)

    check("t1a_hash_ignores_pure_visual_ps", h_base.hash == h_vis.hash and h_base.ents == h_vis.ents)
    check("t1a_hash_counts_combat_ps", h_fox.ents == h_base.ents + 1)
    check("t1a_hash_tracks_combat_ps_proj", h_fox.hash ~= h_base.hash and h_fox.sub.proj ~= h_base.sub.proj)
    check("t1a_hash_detects_combat_ps_move", h_fox.hash ~= h_fox2.hash and h_fox.sub.proj ~= h_fox2.sub.proj)
    check("t1a_hash_ally_unchanged_by_ps", h_fox.sub.ally == h_base.sub.ally)
end

--------------------------------------------------------------------------------
-- 2. Task 1B & 2c: E:load() shared script-package cleanup + template/balance restore
--------------------------------------------------------------------------------
local fl_env = require("kr_mp.hooks_fl_env")

do
    local function deep_clone(t)
        if type(t) ~= "table" then return t end
        local o = {}
        for k, v in pairs(t) do o[k] = deep_clone(v) end
        return o
    end

    local sync_on = true
    local mock_hooks = {
        orig_pairs = pairs,
        deep_clone_raw = deep_clone,
        wrap_once = hooks.wrap_once,
        is_sync_active = function() return sync_on end,
        register_runtime_refresher = function() end,
        refresh_runtime_hooks = function() end,
    }

    -- Simulate FL 8.2.0 shared scripts_5 collision between game_scripts-45 (script_utils_5)
    -- and game_scripts-45e (script_utils_pld overwriting scripts_5.kr4_soldier_barrack.update)
    local load_seq = 0
    local function make_v45_fn(n) return function() return "v45_no_heal_" .. n end end
    local function make_v45e_fn(n) return function() return "v45e_pld_heal_" .. n end end

    package.preload["scripts_5"] = function() return {} end
    package.preload["game_scripts-45"] = function()
        local s5 = require("scripts_5")
        s5.kr4_soldier_barrack = { update = make_v45_fn(load_seq) }
        return s5
    end
    package.preload["game_scripts-45e"] = function()
        local s5 = require("scripts_5")
        s5.kr4_soldier_barrack = { update = make_v45e_fn(load_seq) }
        return s5
    end
    package.preload["upgrades_FL"] = function() return { ver = load_seq } end
    package.preload["upgrade_scripts3"] = function() return { ver = load_seq } end

    local utils_5_orig = { tag = "canonical_utils_5" }
    package.loaded["utils_5"] = utils_5_orig
    package.loaded["script_utils_5"] = { tag = "canonical_su5" }
    package.loaded["balance/balance"] = {
        towers = { archer = { damage = 10 } },
        enemies = { fox = { hp = 200 } },
    }
    package.loaded["data/balance/balance_6"] = {
        towers = { arcane = { damage = 50 } },
    }

    local mock_E = {
        entities = {},
        get_template = function(self, name) return self.entities[name] end,
        load = function(self)
            load_seq = load_seq + 1
            self.entities = {
                decal_light_priestess_skill_a = { aura = { duration = 5, radius = 80 } },
                b_volt = { bullet = { damage_min = 12, damage_max = 20 } },
                dracolich_spine = { bullet = { mod = nil } },
                fireball_dracolich = { bullet = { mod = nil } },
                mod_shotgun_bullets = { modifier = { duration = 2 }, bullet = { damage_min = 8 } },
                bolt_kr6 = { bullet = { damage_min = 30, damage_max = 40 } },
            }
            -- Emulate FL 8.2.0 game_templates-45 then game_templates-45e
            local s45 = require("game_scripts-45")
            local bound_fn = s45.kr4_soldier_barrack.update
            self.entities.elves_soldier_harasser_lvl2 = { main_script = { update = bound_fn } }
            require("game_scripts-45e")
            require("upgrades_FL")
            require("upgrade_scripts3")
        end,
    }

    fl_env.reset_clean_singleton_cache()
    fl_env.install_entity_db_load_guard(mock_hooks, mock_E)

    -- 1st E:load() (fresh process)
    mock_E:load()
    local res1 = mock_E.entities.elves_soldier_harasser_lvl2.main_script.update()
    check("t1b_first_eload_binds_v45", res1:sub(1, 12) == "v45_no_heal_", res1)

    -- 2nd E:load() (Match 2 or post-lobby hero_skills E:ensure_loaded)
    mock_E:load()
    local res2 = mock_E.entities.elves_soldier_harasser_lvl2.main_script.update()
    check("t1b_second_eload_still_binds_v45", res2:sub(1, 12) == "v45_no_heal_", res2)
    check("t1b_upgrades_fl_reloaded", package.loaded["upgrades_FL"].ver == 2)
    check("t1b_upgrade_scripts3_reloaded", package.loaded["upgrade_scripts3"].ver == 2)
    check("t1b_preserved_utils5_intact", package.loaded["utils_5"] == utils_5_orig)

    -- Simulate lobby non-sync load polluting scripts_5, followed by Co-op sync load
    sync_on = false
    mock_E:load()
    local res_sp = mock_E.entities.elves_soldier_harasser_lvl2.main_script.update()
    check("t1b_unsynced_eload_demonstrates_fl_bug", res_sp:sub(1, 14) == "v45e_pld_heal_", res_sp)
    sync_on = true
    mock_E:load()
    local res_coop = mock_E.entities.elves_soldier_harasser_lvl2.main_script.update()
    check("t1b_coop_eload_clears_lobby_pollution", res_coop:sub(1, 12) == "v45_no_heal_", res_coop)

    -- Task 2c: Runtime template & balance singleton mutation restore
    mock_E:get_template("decal_light_priestess_skill_a").aura.duration = 999
    mock_E:get_template("b_volt").bullet.damage_min = 777
    mock_E:get_template("dracolich_spine").bullet.mod = "mod_dracolich_disease"
    mock_E:get_template("fireball_dracolich").bullet.mod = "mod_dracolich_disease"
    mock_E:get_template("mod_shotgun_bullets").modifier.duration = 42
    mock_E:get_template("bolt_kr6").bullet._mages_l4b_damage_min = 30
    mock_E:get_template("bolt_kr6").bullet._mages_l4b_damage_max = 40
    mock_E:get_template("bolt_kr6").bullet.damage_min = 90
    mock_E:get_template("bolt_kr6").bullet.damage_max = 120
    package.loaded["balance/balance"].enemies.fox.hp = 1
    package.loaded["data/balance/balance_6"].towers.arcane.damage = 999

    fl_env.reset_dirty_templates(mock_hooks, mock_E)
    check("t2c_restore_priestess_aura", mock_E:get_template("decal_light_priestess_skill_a").aura.duration == 5)
    check("t2c_restore_b_volt", mock_E:get_template("b_volt").bullet.damage_min == 12)
    check("t2c_restore_dracolich_spine", mock_E:get_template("dracolich_spine").bullet.mod == nil)
    check("t2c_restore_fireball_dracolich", mock_E:get_template("fireball_dracolich").bullet.mod == nil)
    check("t2c_restore_shotgun_mod", mock_E:get_template("mod_shotgun_bullets").modifier.duration == 2)
    check("t2c_restore_mages_l4b", mock_E:get_template("bolt_kr6").bullet.damage_min == 30
        and mock_E:get_template("bolt_kr6").bullet.damage_max == 40
        and mock_E:get_template("bolt_kr6").bullet._mages_l4b_damage_min == nil)
    check("t2c_restore_balance_enemies", package.loaded["balance/balance"].enemies.fox.hp == 200)
    check("t2c_restore_balance_6", package.loaded["data/balance/balance_6"].towers.arcane.damage == 50)

    -- Cleanup preload/loaded mocks
    for _, k in ipairs({ "scripts_5", "game_scripts-45", "game_scripts-45e", "upgrades_FL", "upgrade_scripts3",
        "utils_5", "script_utils_5", "balance/balance", "data/balance/balance_6" }) do
        package.preload[k] = nil
        package.loaded[k] = nil
    end
end

--------------------------------------------------------------------------------
-- 3. Task 2a & 2d: Watchdog during reconnect/catch-up + RECONNECT_DONE hash check
--------------------------------------------------------------------------------
local tcp_stream = require("kr_mp.tcp_stream")
local lr = require("kr_mp.lockstep_reconnect")

do
    local saved_env_wd = tcp_stream._env_watchdog_sec
    tcp_stream._env_watchdog_sec = nil

    for _, ph in ipairs({ "WAIT_RECONNECT", "LOADING", "CATCHING_UP" }) do
        local conn = {
            stall_probe_count = 5,
            boot = {
                lockstep = {
                    active = true,
                    phase = ph,
                    waiting_for_peer = true,
                    is_weak_net = function() return true end,
                },
            },
        }
        check("t2a_wd_reconnecting_" .. ph, tcp_stream.is_lockstep_reconnecting(conn) == true)
        check("t2a_not_waiting_" .. ph, tcp_stream.is_lockstep_waiting(conn) == false)
        check("t2a_wd_ge_45s_" .. ph, tcp_stream.get_watchdog_sec(conn) >= 45.0,
            "got=" .. tostring(tcp_stream.get_watchdog_sec(conn)))
    end

    -- Normal RUNNING + waiting_for_peer still uses fast stall watchdog (8s normal / 14s weak)
    local conn_run = {
        stall_probe_count = 2,
        boot = {
            lockstep = {
                active = true,
                phase = "RUNNING",
                waiting_for_peer = true,
                is_weak_net = function() return false end,
            },
        },
    }
    check("t2a_running_fast_wd_8s", tcp_stream.get_watchdog_sec(conn_run) == 8.0)
    conn_run.boot.lockstep.is_weak_net = function() return true end
    check("t2a_running_weak_fast_wd_14s", tcp_stream.get_watchdog_sec(conn_run) == 14.0)

    tcp_stream._env_watchdog_sec = saved_env_wd

    -- Direct RECONNECT_DONE hash verification + waiting_for_peer clear + 180s deadline
    local function make_host_ls()
        local sent = {}
        local remote_hash_calls = {}
        return {
            active = true,
            local_pid = 1,
            remote_pid = 2,
            phase = "RUNNING",
            pre_disconnect_phase = "RUNNING",
            waiting_for_peer = true,
            match_id = "m_263",
            match_cfg = { level_idx = 15, turn_ticks = 6 },
            input_delay_turns = 6,
            highest_complete_turn = 3734,
            peer_max_sent_turn = 3734,
            game_speed = 1,
            cold_reconnect_count = 0,
            history_nonempty = {},
            turns_received = {},
            local_hashes = {},
            sent = sent,
            remote_hash_calls = remote_hash_calls,
            transport = {
                is_online = function() return false end,
                send = function(_, m) sent[#sent + 1] = m end,
            },
            log = function() end,
            close_hash_log = function() end,
            on_remote_hash = function(self, tick, hex)
                remote_hash_calls[#remote_hash_calls + 1] = { tick = tick, hash = hex }
                self.phase = "DESYNC"
            end,
        }
    end

    -- on_peer_disconnected clears stale waiting_for_peer
    local h1 = make_host_ls()
    lr.on_peer_disconnected(h1, "watchdog_timeout", true, 180, true, false)
    check("t2a_drop_clears_waiting", h1.waiting_for_peer == false and h1.phase == "WAIT_RECONNECT")

    -- handle_cold_reconnect_req clears waiting_for_peer and grants 180s deadline
    local h2 = make_host_ls()
    now_time = 500.0
    check("t2a_cold_req_ok", lr.handle_cold_reconnect_req(h2, { match_id = "m_263" }) == true)
    check("t2a_cold_req_clears_waiting", h2.waiting_for_peer == false)
    check("t2a_cold_req_180s_deadline", h2.reconnect_deadline == 680.0, tostring(h2.reconnect_deadline))

    -- handle_direct_reconnect_done: MISMATCH refuses silent resume & triggers DESYNC
    h2.local_hashes[22410] = { hash = "84AB34EA", tick = 22410 }
    h2.sent = {}
    _G.game = { store = { paused = true, tick = 22410 } }
    check("t2d_mismatch_handled", lr.handle_direct_reconnect_done(h2, { tick = 22410, hash = "4A2A50A5" }) == true)
    check("t2d_mismatch_refuses_resume", h2.phase == "DESYNC" and #h2.sent == 0 and h2.cold_reconnect_count == 0)
    check("t2d_mismatch_triggers_on_remote_hash",
        #h2.remote_hash_calls == 1 and h2.remote_hash_calls[1].tick == 22410 and h2.remote_hash_calls[1].hash == "4A2A50A5")
    check("t2d_mismatch_keeps_paused", _G.game.store.paused == true)

    -- handle_direct_reconnect_done: MATCH resumes RUNNING & sends PEER_RECONNECTED
    local h3 = make_host_ls()
    h3.phase = "WAIT_RECONNECT"
    h3.local_hashes[22410] = { hash = "84AB34EA", tick = 22410 }
    _G.game = { store = { paused = true, tick = 22410 } }
    check("t2d_match_handled", lr.handle_direct_reconnect_done(h3, { tick = 22410, hash = "84AB34EA" }) == true)
    check("t2d_match_resumes_running", h3.phase == "RUNNING" and _G.game.store.paused == false and h3.cold_reconnect_count == 1)
    check("t2d_match_sends_peer_reconnected", #h3.sent == 1 and h3.sent[1].t == "PEER_RECONNECTED")

    -- handle_direct_reconnect_done: live compute fallback when tick matches game.store.tick (not cached)
    local h4 = make_host_ls()
    h4.phase = "WAIT_RECONNECT"
    _G.game = { store = { paused = true, tick = 22410, player_gold = 200, lives = 20, wave_group_number = 7, entities = {} } }
    check("t2d_live_fallback_mismatch", lr.handle_direct_reconnect_done(h4, { tick = 22410, hash = "00000000" }) == true)
    check("t2d_live_fallback_enters_desync", h4.phase == "DESYNC" and #h4.sent == 0 and h4.local_hashes[22410] ~= nil)
    _G.game = nil
end

--------------------------------------------------------------------------------
-- 4. Task 2b: hooks_gui_guards game_gui:update & catch-up pointer isolation
--------------------------------------------------------------------------------
do
    local gui_guards = require("kr_mp.hooks_gui_guards")
    local sync_flag = true
    local catching_flag = false
    local mock_hooks = {
        LOCAL_ID_BASE = 100000000,
        local_entity_depth = 0,
        in_ui_info_query = 0,
        wrap_once = hooks.wrap_once,
        wrap_local_ui = hooks.wrap_local_ui,
        is_sync_active = function() return sync_flag end,
        is_mp_active = function() return sync_flag end,
        lockstep = {
            is_active = function() return sync_flag end,
            is_catching_up = function() return catching_flag end,
            is_running = function() return not catching_flag end,
        },
    }
    -- Stub globals touched by hooks_gui_guards
    _G.PickView = { update = function() end }
    local observed_depth_in_update = nil
    local observed_sim_calls_delta = nil
    local click_count = 0
    local mock_gui = {
        select_entity = function() end,
        deselect_entity = function() end,
        queue_notification_icon = function() end,
        show_clickable_hover = function() end,
        show_ghost_hover = function() end,
        block_random_power = function() end,
        update = function()
            observed_depth_in_update = mock_hooks.local_entity_depth
            local before = prng:get_sim_calls()
            math.random()
            observed_sim_calls_delta = prng:get_sim_calls() - before
        end,
        mousemoved = function() end,
        mousepressed = function() click_count = click_count + 1 end,
        mousereleased = function() click_count = click_count + 1 end,
    }
    gui_guards.install(mock_hooks, mock_gui)

    prng:enter_sim()
    mock_gui:update(1 / 60)
    prng:exit_sim()
    check("t2b_gui_update_isolated_depth", observed_depth_in_update == 1, tostring(observed_depth_in_update))
    check("t2b_gui_update_uses_visual_prng", observed_sim_calls_delta == 0, tostring(observed_sim_calls_delta))
    check("t2b_gui_depth_restored", mock_hooks.local_entity_depth == 0)

    catching_flag = true
    mock_gui:mousepressed(100, 100, 1)
    mock_gui:mousereleased(100, 100, 1)
    check("t2b_catchup_blocks_clicks", click_count == 0, tostring(click_count))

    catching_flag = false
    mock_gui:mousepressed(100, 100, 1)
    check("t2b_running_allows_clicks", click_count == 1, tostring(click_count))

    sync_flag = false
    mock_gui:update(1 / 60)
    check("t2b_singleplayer_unmodified_depth", observed_depth_in_update == 0, tostring(observed_depth_in_update))
    _G.PickView = nil
end

--------------------------------------------------------------------------------
-- 5. Task 3: Lazy utils_lh loading + deterministic e.id tie-breakers on all 4 utils helpers
--------------------------------------------------------------------------------
local cross_arch = require("kr_mp.hooks_cross_arch")

do
    local mock_hooks = {
        orig_pairs = pairs,
        wrap_once = hooks.wrap_once,
        is_sync_active = function() return true end,
        register_runtime_refresher = function() end,
    }
    local mock_P = {
        nodes_to_goal = function(_, pi, spi, ni)
            return 100 - ni
        end,
    }
    package.loaded["path_db"] = mock_P

    -- Lazy utils_lh: nil in package.loaded, only in package.preload
    package.loaded["utils_lh"] = nil
    package.preload["utils_lh"] = function()
        return {
            sort_by_backmost_enemy = function(list)
                -- Deliberately unstable / reverse tie order to verify wrapper overrides it
                local out = {}
                for i = #list, 1, -1 do out[#out + 1] = list[i] end
                return out
            end,
            sort_by_strongest_enemy = function(list)
                local out = {}
                for i = #list, 1, -1 do out[#out + 1] = list[i] end
                return out
            end,
        }
    end

    local mock_U = {
        find_enemies_in_range = function(entities)
            local out = {}
            for i = 1, #entities do out[i] = entities[i] end
            return out
        end,
        find_soldiers_in_range = function(entities)
            local out = {}
            for i = 1, #entities do out[i] = entities[i] end
            return out
        end,
        find_nearest_enemy = function(entities, origin)
            -- Intentionally return reversed order for ties to prove wrapper enforces ascending e.id
            local out = {}
            for i = #entities, 1, -1 do out[#out + 1] = entities[i] end
            return out[1], out
        end,
        find_nearest_soldier = function(entities, origin)
            return entities[#entities]
        end,
        find_enemies_in_paths = function(entities)
            local out = {}
            for i = #entities, 1, -1 do
                out[#out + 1] = { enemy = entities[i], origin = { 1, 1, 10 } }
            end
            return out
        end,
        find_entity_most_surrounded = function(entities)
            local out = {}
            for i = #entities, 1, -1 do out[#out + 1] = entities[i] end
            return out[1], out
        end,
    }
    package.loaded["utils_5"] = mock_U

    cross_arch.set_det_trig_active(false)
    cross_arch.install(mock_hooks)

    -- Verify utils_lh was lazily loaded AND wrapped
    local ulh = package.loaded["utils_lh"]
    check("t3_ulh_lazy_loaded", type(ulh) == "table")
    local e70121 = { id = 70121, pos = { x = 100, y = 100 }, nav_path = { pi = 1, spi = 1, ni = 20 }, health = { hp = 500, dead = false } }
    local e70123 = { id = 70123, pos = { x = 100, y = 100 }, nav_path = { pi = 1, spi = 1, ni = 20 }, health = { hp = 500, dead = false } }
    local fwd = { e70121, e70123 }
    local rev = { e70123, e70121 }

    local bm_fwd = ulh.sort_by_backmost_enemy(fwd, { x = 0, y = 0 })
    local bm_rev = ulh.sort_by_backmost_enemy(rev, { x = 0, y = 0 })
    check("t3_ulh_backmost_tie_id", bm_fwd[1].id == 70121 and bm_rev[1].id == 70121)

    local st_fwd = ulh.sort_by_strongest_enemy(fwd, { x = 0, y = 0 })
    local st_rev = ulh.sort_by_strongest_enemy(rev, { x = 0, y = 0 })
    check("t3_ulh_strongest_tie_id", st_fwd[1].id == 70121 and st_rev[1].id == 70121)

    -- Verify all 4 utils targeting helpers break ties strictly by ascending e.id (with det_trig = false!)
    local origin = { x = 0, y = 0 }
    local fne1, fne_list1 = mock_U.find_nearest_enemy(fwd, origin)
    local fne2, fne_list2 = mock_U.find_nearest_enemy(rev, origin)
    check("t3_fne_tie_id", fne1.id == 70121 and fne2.id == 70121 and fne_list1[2].id == 70123 and fne_list2[2].id == 70123)

    local fns1 = mock_U.find_nearest_soldier(fwd, origin)
    local fns2 = mock_U.find_nearest_soldier(rev, origin)
    check("t3_fns_tie_id", fns1.id == 70121 and fns2.id == 70121)

    local feip1 = mock_U.find_enemies_in_paths(fwd, origin)
    local feip2 = mock_U.find_enemies_in_paths(rev, origin)
    check("t3_feip_tie_id", feip1[1].enemy.id == 70121 and feip2[1].enemy.id == 70121)

    local fems1, fems_l1 = mock_U.find_entity_most_surrounded(fwd)
    local fems2, fems_l2 = mock_U.find_entity_most_surrounded(rev)
    check("t3_fems_tie_id", fems1.id == 70121 and fems2.id == 70121 and fems_l1[2].id == 70123 and fems_l2[2].id == 70123)

    package.preload["utils_lh"] = nil
    package.loaded["utils_lh"] = nil
    package.loaded["utils_5"] = nil
    package.loaded["path_db"] = nil
end

print(string.format("verify_v263_desync_and_reconnect_fixes: PASS=%d FAIL=%d", passed, failed))
if failed > 0 then
    error("verify_v263_desync_and_reconnect_fixes failed with " .. failed .. " failures")
end
