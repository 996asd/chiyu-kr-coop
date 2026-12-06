-- Unit tests for:
--   1. [P0 DESYNC] Stage 17 (Blood Quarry) `malik_slave_controller.fn_can_power`
--      local UI side-effect isolation (`got_thunder` stays nil during local targeting)
--      + synchronized execution in `commands.HANDLERS.POWER_FIRE` across P1/P2 & M0.
--   2. Cross-match template restoration for `hero_baby_malik` (Iron mode mutation)
--      and `power_aspect_of_sol_control` (`id_enemy` template pollution).
--   3. [P0 DESYNC] KR6 `power_aspect_of_sol_control`:
--      - `can_select_point_fn` no longer mutates shared template `id_enemy` in sync mode;
--      - `main_script.insert` deterministically recomputes `id_enemy` by (hp desc, id asc)
--        matching FL 8.2.0 ellipse/vis_bans/nav_path/alive filters and clearing stale values.
local _KR_REPO = (os.getenv("KR_MP_REPO_ROOT") or "."):gsub("\\", "/")
package.path = _KR_REPO .. "/client/?.lua;" .. _KR_REPO .. "/client/?/init.lua;" .. package.path

local bit = require("bit")
local band = bit.band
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
package.preload["sound_db"] = package.preload["sound_db"] or function()
    return { queue = function() end }
end

_G.TICK_LENGTH = 1 / 60
_G.GUI_MODE_POWER_1 = "POWER_1"
_G.love = _G.love or {
    timer = { getTime = function() return 100.0 end },
    system = { getOS = function() return "Windows" end },
}

local hooks = require("kr_mp.hooks")
local fl_env = require("kr_mp.hooks_fl_env")
local commands = require("kr_mp.commands")

local function deep_clone(v)
    if type(v) ~= "table" then return v end
    local out = {}
    for k, val in pairs(v) do
        out[k] = deep_clone(val)
    end
    return out
end

local function is_inside_rect(pos, rect)
    return pos.x >= rect.pos.x and pos.x <= rect.pos.x + rect.size.x
        and pos.y >= rect.pos.y and pos.y <= rect.pos.y + rect.size.y
end

local function is_inside_ellipse(p, c, r, aspect)
    aspect = aspect or 0.7
    local dx = p.x - c.x
    local dy = p.y - c.y
    local a2 = aspect * aspect
    return a2 * dx * dx + dy * dy <= r * r * a2
end

local function make_mock_hooks(sync_getter)
    return {
        orig_pairs = pairs,
        deep_clone_raw = deep_clone,
        wrap_once = hooks.wrap_once,
        is_sync_active = sync_getter or function() return true end,
        register_runtime_refresher = function() end,
        refresh_runtime_hooks = function() end,
    }
end

local F_BLOCK = 1
local F_FLYING = 2

--------------------------------------------------------------------------------
-- Environment factory mirroring FL 8.2.0 level17 + malik + baby_malik + sol
--------------------------------------------------------------------------------
local function make_fl_power_env()
    local counters = {
        malik_fn_calls = 0,
        sol_csp_calls = 0,
        sol_insert_calls = 0,
    }
    local spawned_soldiers = {}

    local function fl_malik_fn_can_power(this, store, power_id, pos)
        counters.malik_fn_calls = counters.malik_fn_calls + 1
        if this.ready_to_free and power_id == _G.GUI_MODE_POWER_1 and is_inside_rect(pos, this.thunder_rect) then
            this.got_thunder = true
            return true
        else
            return false
        end
    end

    local function fl_sol_can_select_point(this, x, y, store)
        counters.sol_csp_calls = counters.sol_csp_calls + 1
        local best_hp = 0
        local id_enemy = nil
        for _, enemy in pairs(store.entities or {}) do
            if enemy.enemy and enemy.nav_path and not enemy.health.dead
                and band(enemy.vis.flags, this.vis_bans) == 0
                and is_inside_ellipse(enemy.pos, { x = x, y = y }, this.summon_target_radius) then
                if best_hp < enemy.health.hp then
                    best_hp = enemy.health.hp
                    id_enemy = enemy.id
                end
            end
        end
        if id_enemy ~= nil then
            -- Exact FL 8.2.0 bug: writes id_enemy directly onto template `this`
            this.id_enemy = id_enemy
        end
        return true
    end

    local function fl_sol_insert(this, store, script)
        counters.sol_insert_calls = counters.sol_insert_calls + 1
        local e = {
            template_name = "soldier_aspect_of_sol",
            pos = { x = this.pos.x, y = this.pos.y },
            id_enemy = this.id_enemy,
        }
        spawned_soldiers[#spawned_soldiers + 1] = e
        if store and store.pending_inserts then
            store.pending_inserts[#store.pending_inserts + 1] = e
        end
        return true
    end

    local function build_entities()
        return {
            malik_slave_controller = {
                template_name = "malik_slave_controller",
                fn_can_power = fl_malik_fn_can_power,
                thunder_rect = { pos = { x = 655, y = 595 }, size = { x = 164, y = 56 } },
                ready_to_free = nil,
                got_thunder = nil,
            },
            hero_baby_malik = {
                template_name = "hero_baby_malik",
                hero = {
                    level = 1,
                    skills = {
                        smash = { level = 1 },
                        fissure = { level = 1 },
                    },
                },
            },
            power_aspect_of_sol_control = {
                template_name = "power_aspect_of_sol_control",
                summon_target_radius = 120,
                vis_bans = bor(F_BLOCK, F_FLYING),
                id_enemy = nil,
                user_selection = {
                    can_select_point_fn = fl_sol_can_select_point,
                },
                main_script = {
                    insert = fl_sol_insert,
                },
            },
        }
    end

    local mock_E = {
        entities = build_entities(),
        get_template = function(self, name) return self.entities[name] end,
        load = function(self)
            self.entities = build_entities()
        end,
    }

    local function spawn_entity(name)
        return deep_clone(mock_E:get_template(name))
    end

    local function make_level17()
        local level = {}
        function level:fn_can_power(store, power_id, pos)
            local ctrl = nil
            for _, e in pairs(store.entities or {}) do
                if e.template_name == "malik_slave_controller" then
                    ctrl = e
                    break
                end
            end
            return ctrl and ctrl.fn_can_power(ctrl, store, power_id, pos) or false
        end
        return level
    end

    return mock_E, spawn_entity, make_level17, counters, spawned_soldiers
end

--------------------------------------------------------------------------------
-- PART 1: Stage 17 malik_slave_controller local UI isolation & E:load re-hook
--------------------------------------------------------------------------------
do
    local sync_on = true
    local mock_hooks = make_mock_hooks(function() return sync_on end)
    local E, spawn_e, make_level17, counters = make_fl_power_env()

    fl_env.install_entity_db_load_guard(mock_hooks, E)
    fl_env.reset_dirty_templates(mock_hooks, E)

    local ctrl = spawn_e("malik_slave_controller")
    ctrl.id = 101
    ctrl.ready_to_free = true
    local store = { entities = { [101] = ctrl }, level = make_level17() }

    -- 1.1 Local UI targeting check inside thunder_rect returns true AND keeps got_thunder == nil
    local ok_in = store.level:fn_can_power(store, GUI_MODE_POWER_1, { x = 730, y = 620 })
    check("p1_malik_local_ui_inside_returns_true", ok_in == true)
    check("p1_malik_local_ui_keeps_got_thunder_nil", ctrl.got_thunder == nil,
        "got_thunder=" .. tostring(ctrl.got_thunder))

    -- 1.2 Outside thunder_rect returns false and keeps got_thunder == nil
    local ok_out = store.level:fn_can_power(store, GUI_MODE_POWER_1, { x = 300, y = 300 })
    check("p1_malik_local_ui_outside_returns_false", ok_out == false and ctrl.got_thunder == nil)

    -- 1.3 If got_thunder was already true, local UI check preserves true (never clears it)
    ctrl.got_thunder = true
    local ok_again = store.level:fn_can_power(store, GUI_MODE_POWER_1, { x = 730, y = 620 })
    check("p1_malik_local_ui_preserves_existing_true", ok_again == true and ctrl.got_thunder == true)

    -- 1.4 Idempotency across repeated reset_dirty_templates calls (no double wrap)
    local before = counters.malik_fn_calls
    fl_env.reset_dirty_templates(mock_hooks, E)
    fl_env.reset_dirty_templates(mock_hooks, E)
    local ctrl2 = spawn_e("malik_slave_controller")
    ctrl2.ready_to_free = true
    ctrl2.fn_can_power(ctrl2, { entities = { ctrl2 } }, GUI_MODE_POWER_1, { x = 730, y = 620 })
    check("p1_malik_wrap_once_idempotent",
        counters.malik_fn_calls - before == 1 and ctrl2.got_thunder == nil,
        "delta=" .. tostring(counters.malik_fn_calls - before))

    -- 1.5 E:load() rebuilds E.entities -> automatically re-wraps malik_slave_controller
    E:load()
    local ctrl3 = spawn_e("malik_slave_controller")
    ctrl3.ready_to_free = true
    local ok_reload = ctrl3.fn_can_power(ctrl3, { entities = { ctrl3 } }, GUI_MODE_POWER_1, { x = 700, y = 610 })
    check("p1_malik_rewrapped_after_eload", ok_reload == true and ctrl3.got_thunder == nil)

    -- 1.6 Single-player mode (sync inactive) preserves original immediate mutation behavior
    sync_on = false
    local ctrl_sp = spawn_e("malik_slave_controller")
    ctrl_sp.ready_to_free = true
    local ok_sp = ctrl_sp.fn_can_power(ctrl_sp, { entities = { ctrl_sp } }, GUI_MODE_POWER_1, { x = 700, y = 610 })
    check("p1_malik_singleplayer_passthrough", ok_sp == true and ctrl_sp.got_thunder == true,
        "got_thunder=" .. tostring(ctrl_sp.got_thunder))
end

--------------------------------------------------------------------------------
-- PART 2: Dual-peer P1/P2 & M0 synchronized POWER_FIRE in commands.lua
--------------------------------------------------------------------------------
do
    local function make_peer_sim(local_pid, mp_active, slot_kind_override)
        local mock_hooks = make_mock_hooks(function() return true end)
        local E, spawn_e, make_level17 = make_fl_power_env()
        fl_env.reset_dirty_templates(mock_hooks, E)

        local ctrl = spawn_e("malik_slave_controller")
        ctrl.id = 201
        ctrl.ready_to_free = true

        local store = {
            entities = { [201] = ctrl },
            pending_inserts = {},
            level = make_level17(),
            tick = 120,
        }

        local fire_log = {}
        local function make_btn(tag)
            return {
                mode = "ready",
                cooldown_time = 20,
                set_mode = function(self, m) self.mode = m end,
                _tag = tag,
            }
        end

        local gui = {
            power_1 = make_btn("p1"),
            power_2 = make_btn("p2"),
            power_3 = make_btn("p3"),
            power_a = make_btn("pa"),
            set_mode = function() end,
        }

        local orig_fire = function(btn, wx, wy)
            fire_log[#fire_log + 1] = { tag = btn._tag, wx = wx, wy = wy }
        end

        local coop_mock = nil
        if mp_active then
            coop_mock = {
                local_pid = local_pid,
                is_active = function() return true end,
                can_use_power = function() return true end,
                get_power_slot_info = function(self, idx)
                    if idx == 1 then
                        return { kind = slot_kind_override or "shared_spell" }
                    elseif idx == 2 then
                        return { kind = "reinforcement" }
                    elseif idx == "a" or idx == 3 then
                        return { kind = "hero_ult", owner = 1 }
                    end
                    return { kind = "empty" }
                end,
                with_power_context = function(self, pid, fn) return pcall(fn) end,
                on_power_fired = function() end,
            }
        end

        return {
            E = E,
            ctrl = ctrl,
            store = store,
            gui = gui,
            game = { store = store, game_gui = gui },
            coop = coop_mock,
            orig_fire = orig_fire,
            fire_log = fire_log,
        }
    end

    local function run_power_fire(peer, cmd)
        commands:reset()
        commands.orig_power_fire = {
            [1] = peer.orig_fire,
            [2] = peer.orig_fire,
            [3] = peer.orig_fire,
        }
        commands.orig_hero_ult_fire = peer.orig_fire
        commands:set_mp(peer.coop, nil)
        commands:execute(cmd, peer.game, nil)
    end

    -- 2.1 Dual-peer P1 (caster doing local UI check first) + P2 (remote receiver, no local UI check)
    local p1 = make_peer_sim(1, true, "shared_spell")
    local p2 = make_peer_sim(2, true, "shared_spell")

    -- P1 runs local UI check while aiming thunder at Malik; P2 does NOT
    local p1_can = p1.store.level:fn_can_power(p1.store, GUI_MODE_POWER_1, { x = 720, y = 620 })
    check("p2_dual_pre_fire_both_nil",
        p1_can == true and p1.ctrl.got_thunder == nil and p2.ctrl.got_thunder == nil)

    -- Both peers execute synchronized POWER_FIRE (idx=1) on the same tick
    local cmd_hit = { op = "POWER_FIRE", player = 1, idx = 1, wx = 720, wy = 620 }
    run_power_fire(p1, cmd_hit)
    run_power_fire(p2, cmd_hit)

    check("p2_dual_sync_hit_both_true",
        p1.ctrl.got_thunder == true and p2.ctrl.got_thunder == true,
        string.format("p1=%s p2=%s", tostring(p1.ctrl.got_thunder), tostring(p2.ctrl.got_thunder)))
    check("p2_dual_sync_flag_restored",
        p1.store._kr_mp_sync_power_exec == nil and p2.store._kr_mp_sync_power_exec == nil)
    check("p2_dual_orig_fire_ran_both", #p1.fire_log == 1 and #p2.fire_log == 1)

    -- Also verify slot_info.kind == "spell" compatibility
    local p_spell = make_peer_sim(1, true, "spell")
    run_power_fire(p_spell, cmd_hit)
    check("p2_slot_kind_spell_supported", p_spell.ctrl.got_thunder == true)

    -- 2.2 Thunder fired outside thunder_rect -> both peers stay nil
    local p1_out = make_peer_sim(1, true, "shared_spell")
    local p2_out = make_peer_sim(2, true, "shared_spell")
    local cmd_miss = { op = "POWER_FIRE", player = 1, idx = 1, wx = 200, wy = 200 }
    run_power_fire(p1_out, cmd_miss)
    run_power_fire(p2_out, cmd_miss)
    check("p2_dual_outside_rect_stays_nil",
        p1_out.ctrl.got_thunder == nil and p2_out.ctrl.got_thunder == nil)

    -- 2.3 ready_to_free == false inside thunder_rect -> both peers stay nil
    local p1_nr = make_peer_sim(1, true, "shared_spell")
    local p2_nr = make_peer_sim(2, true, "shared_spell")
    p1_nr.ctrl.ready_to_free = false
    p2_nr.ctrl.ready_to_free = false
    run_power_fire(p1_nr, cmd_hit)
    run_power_fire(p2_nr, cmd_hit)
    check("p2_dual_not_ready_stays_nil",
        p1_nr.ctrl.got_thunder == nil and p2_nr.ctrl.got_thunder == nil)

    -- 2.4 Reinforcements (idx=2) & Hero Ultimate (idx="a" / idx=3) NEVER trigger fn_can_power
    local p1_other = make_peer_sim(1, true, "shared_spell")
    local p2_other = make_peer_sim(2, true, "shared_spell")
    run_power_fire(p1_other, { op = "POWER_FIRE", player = 1, idx = 2, wx = 720, wy = 620 })
    run_power_fire(p2_other, { op = "POWER_FIRE", player = 1, idx = 2, wx = 720, wy = 620 })
    run_power_fire(p1_other, { op = "POWER_FIRE", player = 1, idx = "a", wx = 720, wy = 620 })
    run_power_fire(p2_other, { op = "POWER_FIRE", player = 1, idx = "a", wx = 720, wy = 620 })
    run_power_fire(p1_other, { op = "POWER_FIRE", player = 1, idx = 3, wx = 720, wy = 620 })
    run_power_fire(p2_other, { op = "POWER_FIRE", player = 1, idx = 3, wx = 720, wy = 620 })
    check("p2_reinf_and_hero_ult_do_not_trigger_malik",
        p1_other.ctrl.got_thunder == nil and p2_other.ctrl.got_thunder == nil)

    -- 2.5 M0 single-player replay mode (mp_on == false): idx=1 triggers, idx=2 & "a" do not
    local m0_reinf = make_peer_sim(1, false)
    run_power_fire(m0_reinf, { op = "POWER_FIRE", player = 1, idx = 2, wx = 720, wy = 620 })
    run_power_fire(m0_reinf, { op = "POWER_FIRE", player = 1, idx = "a", wx = 720, wy = 620 })
    check("p2_m0_non_spell_no_trigger", m0_reinf.ctrl.got_thunder == nil)
    run_power_fire(m0_reinf, { op = "POWER_FIRE", player = 1, idx = 1, wx = 720, wy = 620 })
    check("p2_m0_spell_idx1_triggers",
        m0_reinf.ctrl.got_thunder == true and m0_reinf.store._kr_mp_sync_power_exec == nil)

    -- 2.6 Exception inside level.fn_can_power is safely swallowed and restores _kr_mp_sync_power_exec
    local p_err = make_peer_sim(1, true, "shared_spell")
    p_err.store.level.fn_can_power = function() error("simulated level bug") end
    local ok_exec = pcall(run_power_fire, p_err, cmd_hit)
    check("p2_level_fn_error_safe_and_restores_flag",
        ok_exec == true and p_err.store._kr_mp_sync_power_exec == nil)

    commands:set_mp(nil, nil)
    commands:reset()
end

--------------------------------------------------------------------------------
-- PART 3: hero_baby_malik Iron-mode cross-match template restoration
--------------------------------------------------------------------------------
do
    local mock_hooks = make_mock_hooks()
    local E = make_fl_power_env()

    fl_env.snapshot_clean_templates(mock_hooks, E)
    local malik_tpl = E:get_template("hero_baby_malik")
    local hero_comp_ref = malik_tpl.hero

    -- Simulate level17.lua Iron mode in-place mutation (lines 34-38)
    malik_tpl.hero.level = 10
    malik_tpl.hero.skills.smash.level = 3
    malik_tpl.hero.skills.fissure.level = 3

    check("p3_baby_malik_dirty_before_reset",
        malik_tpl.hero.level == 10
        and malik_tpl.hero.skills.smash.level == 3
        and malik_tpl.hero.skills.fissure.level == 3)

    -- Next match calls reset_dirty_templates -> must restore pristine stats in place
    fl_env.reset_dirty_templates(mock_hooks, E)
    check("p3_baby_malik_restored_in_place",
        malik_tpl.hero == hero_comp_ref
        and malik_tpl.hero.level == 1
        and malik_tpl.hero.skills.smash.level == 1
        and malik_tpl.hero.skills.fissure.level == 1,
        string.format("lvl=%s smash=%s fissure=%s",
            tostring(malik_tpl.hero.level),
            tostring(malik_tpl.hero.skills.smash.level),
            tostring(malik_tpl.hero.skills.fissure.level)))
end

--------------------------------------------------------------------------------
-- PART 4: KR6 power_aspect_of_sol_control targeting isolation & deterministic insert
--------------------------------------------------------------------------------
do
    local sync_on = true
    local mock_hooks = make_mock_hooks(function() return sync_on end)
    local E, spawn_e, _, counters, spawned_soldiers = make_fl_power_env()

    fl_env.install_entity_db_load_guard(mock_hooks, E)
    fl_env.reset_dirty_templates(mock_hooks, E)

    local function make_enemy(id, hp, x, y, opts)
        opts = opts or {}
        return {
            id = id,
            enemy = opts.enemy == nil and true or opts.enemy,
            nav_path = opts.nav_path == nil and { pi = 1, spi = 1, ni = 5 } or opts.nav_path,
            health = { hp = hp, dead = opts.dead == true },
            vis = { flags = opts.vis_flags or 0 },
            pos = { x = x, y = y },
            _kr_mp_local = opts.is_local or nil,
        }
    end

    local sol_tpl = E:get_template("power_aspect_of_sol_control")

    -- 4.1 Local UI can_select_point_fn returns true without polluting template id_enemy
    local ui_store = {
        entities = {
            [50] = make_enemy(50, 800, 500, 400),
            [51] = make_enemy(51, 300, 510, 400),
        },
    }
    local ok_sel = sol_tpl.user_selection.can_select_point_fn(sol_tpl, 500, 400, ui_store)
    check("p4_sol_local_ui_no_template_pollution",
        ok_sel == true and sol_tpl.id_enemy == nil,
        "tpl.id_enemy=" .. tostring(sol_tpl.id_enemy))

    -- 4.2 Equal-HP deterministic tie-break (hp desc, id asc) + strict filtering
    -- Build two stores with different insertion orders to exercise hash-table order independence
    local function make_tie_store(order)
        local ents = {}
        local pool = {
            [30] = make_enemy(30, 500, 520, 400),                                -- valid, tied max hp=500
            [12] = make_enemy(12, 500, 480, 410),                                -- valid, tied max hp=500 -> smallest id MUST win
            [25] = make_enemy(25, 500, 500, 440),                                -- valid, tied max hp=500
            [5]  = make_enemy(5,  999, 500, 400, { dead = true }),               -- dead -> excluded
            [6]  = make_enemy(6,  999, 500, 400, { vis_flags = F_FLYING }),      -- flying (vis_bans) -> excluded
            [7]  = make_enemy(7,  999, 500, 400, { vis_flags = F_BLOCK }),       -- F_BLOCK (vis_bans) -> excluded
            [8]  = make_enemy(8,  999, 500, 400, { nav_path = false }),          -- no nav_path -> excluded
            [9]  = make_enemy(9,  999, 500, 400, { is_local = true }),           -- _kr_mp_local -> excluded
            [10] = make_enemy(10, 999, 500, 490),                                -- dy=90 > 120*0.7=84 (outside ellipse!) -> excluded
            [11] = make_enemy(11, 499, 500, 483),                                -- dy=83 <= 84 (inside ellipse), lower hp
        }
        for i = 1, #order do
            local k = order[i]
            ents[k] = pool[k]
        end
        return { entities = ents, pending_inserts = {} }
    end

    local store_a = make_tie_store({ 30, 25, 12, 5, 6, 7, 8, 9, 10, 11 })
    local store_b = make_tie_store({ 11, 10, 9, 8, 7, 6, 5, 12, 25, 30 })

    local inst_a = spawn_e("power_aspect_of_sol_control")
    inst_a.pos = { x = 500, y = 400 }
    inst_a.id_enemy = 777 -- stale value must be overwritten
    inst_a.main_script.insert(inst_a, store_a, nil)

    local inst_b = spawn_e("power_aspect_of_sol_control")
    inst_b.pos = { x = 500, y = 400 }
    inst_b.id_enemy = nil
    inst_b.main_script.insert(inst_b, store_b, nil)

    local s_a = store_a.pending_inserts[1]
    local s_b = store_b.pending_inserts[1]
    check("p4_sol_equal_hp_tiebreak_id_asc",
        s_a and s_b and s_a.id_enemy == 12 and s_b.id_enemy == 12,
        string.format("A=%s B=%s", tostring(s_a and s_a.id_enemy), tostring(s_b and s_b.id_enemy)))

    -- 4.3 Higher HP beats lower ID (and horizontal ellipse boundary dx=119, dy=0 is inside)
    local store_hp = {
        entities = {
            [3]  = make_enemy(3,  400, 500, 400),
            [99] = make_enemy(99, 650, 619, 400), -- dx=119 <= 120, inside ellipse
        },
        pending_inserts = {},
    }
    local inst_hp = spawn_e("power_aspect_of_sol_control")
    inst_hp.pos = { x = 500, y = 400 }
    inst_hp.main_script.insert(inst_hp, store_hp, nil)
    check("p4_sol_higher_hp_wins_inside_ellipse",
        store_hp.pending_inserts[1] and store_hp.pending_inserts[1].id_enemy == 99,
        "got=" .. tostring(store_hp.pending_inserts[1] and store_hp.pending_inserts[1].id_enemy))

    -- 4.4 No valid enemy in range -> resets stale id_enemy to nil
    local store_empty = {
        entities = {
            [40] = make_enemy(40, 800, 500, 490), -- outside ellipse (dy=90 > 84)
        },
        pending_inserts = {},
    }
    local inst_empty = spawn_e("power_aspect_of_sol_control")
    inst_empty.pos = { x = 500, y = 400 }
    inst_empty.id_enemy = 888 -- stale template value
    inst_empty.main_script.insert(inst_empty, store_empty, nil)
    check("p4_sol_no_enemy_clears_stale_id",
        inst_empty.id_enemy == nil
        and store_empty.pending_inserts[1]
        and store_empty.pending_inserts[1].id_enemy == nil,
        "got=" .. tostring(inst_empty.id_enemy))

    -- 4.5 Single-player mode passthrough & cross-match template id_enemy restoration
    sync_on = false
    sol_tpl.user_selection.can_select_point_fn(sol_tpl, 500, 400, ui_store)
    check("p4_sol_singleplayer_sets_tpl_id_enemy", sol_tpl.id_enemy == 50,
        "got=" .. tostring(sol_tpl.id_enemy))

    sync_on = true
    fl_env.reset_dirty_templates(mock_hooks, E)
    check("p4_sol_template_id_enemy_restored_cross_match", sol_tpl.id_enemy == nil,
        "got=" .. tostring(sol_tpl.id_enemy))

    -- 4.6 E:load() re-hooks both can_select_point_fn and main_script.insert + wrap_once idempotency
    E:load()
    local before_csp = counters.sol_csp_calls
    local before_ins = counters.sol_insert_calls
    fl_env.reset_dirty_templates(mock_hooks, E)
    fl_env.reset_dirty_templates(mock_hooks, E)
    local reloaded_tpl = E:get_template("power_aspect_of_sol_control")
    reloaded_tpl.user_selection.can_select_point_fn(reloaded_tpl, 500, 400, ui_store)
    local reloaded_inst = spawn_e("power_aspect_of_sol_control")
    reloaded_inst.pos = { x = 500, y = 400 }
    local store_re = { entities = { [20] = make_enemy(20, 300, 500, 400) }, pending_inserts = {} }
    reloaded_inst.main_script.insert(reloaded_inst, store_re, nil)
    check("p4_sol_eload_rewrapped_and_idempotent",
        reloaded_tpl.id_enemy == nil
        and counters.sol_csp_calls - before_csp == 1
        and counters.sol_insert_calls - before_ins == 1
        and store_re.pending_inserts[1] and store_re.pending_inserts[1].id_enemy == 20,
        string.format("csp=%d ins=%d id=%s",
            counters.sol_csp_calls - before_csp,
            counters.sol_insert_calls - before_ins,
            tostring(store_re.pending_inserts[1] and store_re.pending_inserts[1].id_enemy)))
end

print(string.format("verify_stage17_malik_and_power_sync: PASS=%d FAIL=%d", passed, failed))
if failed > 0 then
    error("verify_stage17_malik_and_power_sync failed with " .. failed .. " failures")
end
