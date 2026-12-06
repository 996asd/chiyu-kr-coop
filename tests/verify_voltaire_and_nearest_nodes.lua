-- Unit tests for:
--   1. [P0 DESYNC] hero_voltaire / hero_voltaire_2 undeclared `_G.sl` fix,
--      hero_skills override compatibility, and Voltaire template restoration
--      (mini_tesla.attack_count, mod_stun_volt.modifier.duration, fx_b_volt_hit.render).
--   2. [Hardening #8] path_db / path_db_123 nearest_nodes deterministic sorting,
--      1-ULP cross-arch tie-breaking by (pi, spi, ni), and full 8-arg forwarding.
local _KR_REPO = (os.getenv("KR_MP_REPO_ROOT") or "."):gsub("\\", "/")
package.path = _KR_REPO .. "/client/?.lua;" .. _KR_REPO .. "/client/?/init.lua;" .. package.path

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

_G.TICK_LENGTH = 1 / 60
_G.love = _G.love or {
    timer = { getTime = function() return 100.0 end },
    system = { getOS = function() return "Windows" end },
}

local hooks = require("kr_mp.hooks")
local fl_env = require("kr_mp.hooks_fl_env")
local cross_arch = require("kr_mp.hooks_cross_arch")
local hero_skills = require("kr_mp.hero_skills")

local function deep_clone(v)
    if type(v) ~= "table" then return v end
    local out = {}
    for k, val in pairs(v) do
        out[k] = deep_clone(val)
    end
    return out
end

--------------------------------------------------------------------------------
-- Helpers mirroring exact FL 8.2.0 hero_voltaire / mini_tesla / volt templates
--------------------------------------------------------------------------------
local function make_fl_voltaire_env(initial_mini_tesla_attack_count)
    local orig_lu_calls = 0
    local mock_E
    local function fl_voltaire_level_up(this, store, initial)
        orig_lu_calls = orig_lu_calls + 1
        local hl = this.hero.level
        local ls = this.hero.level_stats
        this.health.hp_max = ls.hp_max[hl]
        this.regen.health = ls.regen_health[hl]
        this.melee.attacks[1].damage_min = ls.melee_damage_min[hl]
        this.melee.attacks[1].damage_max = ls.melee_damage_max[hl]

        local s, l, a, y
        s = this.hero.skills.toss
        l = s.xp_level_steps[hl]
        a = this.ranged.attacks[1]
        y = mock_E:get_template("b_volt")
        if l then
            s.level = l
            a.disabled = nil
            a.cooldown = s.cooldown[l]
            y.bullet.damage_max = s.damage_max[l]
            y.bullet.damage_min = s.damage_min[l]
            y.bullet.xp_gain_factor = s.xp_gain[l]
            y.bullet.damage_radius = s.radius[l]
            mock_E:get_template(y.bullet.mod).modifier.duration = s.stun_duration[l]
            local r = y.bullet.damage_radius / 40
            mock_E:get_template(y.bullet.hit_fx).render.sprites[1].scale = { x = r, y = r }
        end

        s = this.hero.skills.tesla
        l = s.xp_level_steps[hl]
        a = this.timed_attacks.list[1]
        y = mock_E:get_template("mini_tesla")
        if l then
            -- Exact FL 8.2.0 bug (game_scripts-1-rebbborn.lua:4588 & scripts_UH.lua:1601):
            -- reads undeclared global `_G.sl` instead of local `l`!
            s.level = _G.sl
            a.disabled = nil
            y.attack_count = s.attack_count[l]
        end

        this.health.hp = this.health.hp_max
    end

    local function build_voltaire_tpl(tesla_steps, toss_steps)
        return {
            template_name = "hero_voltaire",
            health = { hp = 275, hp_max = 275 },
            regen = { health = 69 },
            melee = { attacks = { { damage_min = 12, damage_max = 18 } } },
            ranged = { attacks = { { disabled = true, cooldown = 12, bullet = "b_volt" } } },
            timed_attacks = { list = { { disabled = true, cooldown = 12, bullet = "b_coil" } } },
            hero = {
                level = 1,
                fn_level_up = fl_voltaire_level_up,
                level_stats = {
                    hp_max = { 275, 300, 325, 350, 375, 400, 425, 450, 475, 500 },
                    regen_health = { 69, 75, 82, 88, 94, 100, 107, 113, 119, 125 },
                    melee_damage_min = { 12, 14, 17, 20, 22, 24, 27, 30, 32, 35 },
                    melee_damage_max = { 18, 21, 25, 30, 33, 36, 40, 45, 48, 53 },
                },
                skills = {
                    toss = {
                        level = 0,
                        xp_level_steps = toss_steps or { [2] = 1, [3] = 1, [4] = 1, [5] = 2, [6] = 2, [7] = 2, [8] = 3, [9] = 3, [10] = 3 },
                        damage_min = { 20, 40, 60 },
                        damage_max = { 20, 40, 60 },
                        xp_gain = { 50, 100, 150 },
                        radius = { 80, 100, 120 },
                        stun_duration = { 3, 4, 5 },
                        cooldown = { 12, 12, 12 },
                    },
                    tesla = {
                        level = 0,
                        xp_level_steps = tesla_steps or { [4] = 1, [5] = 1, [6] = 1, [7] = 2, [8] = 2, [9] = 2, [10] = 3 },
                        attack_count = { 4, 7, 10 },
                        xp_gain = { 150, 300, 450 },
                    },
                },
            },
        }
    end

    local function build_entities()
        local v1 = build_voltaire_tpl()
        local v2 = build_voltaire_tpl({ [8] = 1, [9] = 2, [10] = 3 }, { [8] = 1, [9] = 2, [10] = 3 })
        v2.template_name = "hero_voltaire_2"
        v2.hero.level = 10
        return {
            hero_voltaire = v1,
            hero_voltaire_2 = v2,
            b_volt = {
                bullet = {
                    damage_min = 0,
                    damage_max = 0,
                    xp_gain_factor = 0,
                    damage_radius = 0,
                    mod = "mod_stun_volt",
                    hit_fx = "fx_b_volt_hit",
                },
            },
            mini_tesla = {
                damage = 120,
                duration = 30,
                attack_count = initial_mini_tesla_attack_count,
            },
            mod_stun_volt = {
                modifier = {
                    duration = 1,
                    vis_flags = 3,
                },
            },
            fx_b_volt_hit = {
                render = {
                    sprites = {
                        { name = "voltaire_toss_decal", offset = { x = 0, y = 7 } },
                    },
                },
            },
        }
    end

    mock_E = {
        entities = build_entities(),
        get_template = function(self, name) return self.entities[name] end,
        load = function(self)
            self.entities = build_entities()
        end,
    }

    local function spawn_entity(tpl_name, level)
        local tpl = mock_E:get_template(tpl_name)
        local e = deep_clone(tpl)
        e.hero.level = level or e.hero.level
        return e
    end

    return mock_E, spawn_entity, function() return orig_lu_calls end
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

--------------------------------------------------------------------------------
-- PART 1: Peer A (_G.sl = 3) vs Peer B (_G.sl = nil) Voltaire DESYNC fix
--------------------------------------------------------------------------------
do
    local mock_hooks_a = make_mock_hooks()
    local mock_hooks_b = make_mock_hooks()
    local E_a, spawn_a, calls_a = make_fl_voltaire_env(nil)
    local E_b, spawn_b, calls_b = make_fl_voltaire_env(nil)

    -- Peer A has leaked `_G.sl = 3` from earlier hero_denas match; Peer B starts fresh (`nil`)
    _G.sl = 3
    fl_env.reset_dirty_templates(mock_hooks_a, E_a)
    check("p1_peerA_clears_global_sl", _G.sl == nil, "got _G.sl=" .. tostring(_G.sl))
    local hero_a = spawn_a("hero_voltaire", 4)
    E_a:get_template("hero_voltaire").hero.fn_level_up(hero_a, {}, true)

    _G.sl = nil
    fl_env.reset_dirty_templates(mock_hooks_b, E_b)
    check("p1_peerB_global_sl_nil", _G.sl == nil)
    local hero_b = spawn_b("hero_voltaire", 4)
    E_b:get_template("hero_voltaire").hero.fn_level_up(hero_b, {}, true)

    check("p1_lv4_tesla_level_matches_and_equals_1",
        hero_a.hero.skills.tesla.level == 1 and hero_b.hero.skills.tesla.level == 1,
        string.format("A=%s B=%s", tostring(hero_a.hero.skills.tesla.level), tostring(hero_b.hero.skills.tesla.level)))
    check("p1_lv4_tesla_enabled_and_attack_count",
        hero_a.timed_attacks.list[1].disabled == nil
        and E_a:get_template("mini_tesla").attack_count == 4
        and E_b:get_template("mini_tesla").attack_count == 4)

    -- Mid-match `_G.sl` pollution (e.g. P2 hero_denas levels up to 3 before Voltaire hits Lv.7)
    _G.sl = 3
    hero_a.hero.level = 7
    hero_a.hero.fn_level_up(hero_a, {}, false)
    _G.sl = nil
    hero_b.hero.level = 7
    hero_b.hero.fn_level_up(hero_b, {}, false)
    check("p1_midmatch_sl_leak_overridden_at_lv7",
        hero_a.hero.skills.tesla.level == 2 and hero_b.hero.skills.tesla.level == 2,
        string.format("A=%s B=%s", tostring(hero_a.hero.skills.tesla.level), tostring(hero_b.hero.skills.tesla.level)))

    -- Lv.1 (before tesla unlocks at Lv.4) must keep tesla.level = 0 and disabled = true
    local hero_lv1 = spawn_a("hero_voltaire", 1)
    _G.sl = 3
    hero_lv1.hero.fn_level_up(hero_lv1, {}, true)
    _G.sl = nil
    check("p1_lv1_tesla_stays_locked",
        hero_lv1.hero.skills.tesla.level == 0 and hero_lv1.timed_attacks.list[1].disabled == true,
        tostring(hero_lv1.hero.skills.tesla.level))

    -- Idempotency: repeated reset_dirty_templates must NOT double-wrap fn_level_up
    local before_calls = calls_a()
    fl_env.reset_dirty_templates(mock_hooks_a, E_a)
    fl_env.reset_dirty_templates(mock_hooks_a, E_a)
    local hero_idemp = spawn_a("hero_voltaire", 10)
    hero_idemp.hero.fn_level_up(hero_idemp, {}, true)
    check("p1_wrap_once_idempotent", calls_a() - before_calls == 1 and hero_idemp.hero.skills.tesla.level == 3,
        "delta=" .. tostring(calls_a() - before_calls))
end

--------------------------------------------------------------------------------
-- PART 1B: E:load() guard + hero_voltaire_2 + hero_skills.lua compatibility
--------------------------------------------------------------------------------
do
    local mock_hooks = make_mock_hooks()
    local E, spawn_e = make_fl_voltaire_env(nil)
    fl_env.install_entity_db_load_guard(mock_hooks, E)
    E:load()

    -- hero_voltaire_2 at Lv.8 -> tesla.level == 1 despite leaked _G.sl = 3
    _G.sl = 3
    local v2 = spawn_e("hero_voltaire_2", 8)
    v2.hero.fn_level_up(v2, {}, true)
    _G.sl = nil
    check("p1b_voltaire_2_wrapped_after_eload", v2.hero.skills.tesla.level == 1,
        "got=" .. tostring(v2.hero.skills.tesla.level))

    -- hero_skills: player cancels tesla (level = 0) -> must stay 0 even at Lv.10 with _G.sl = 3
    local v_off = spawn_e("hero_voltaire", 10)
    local hs_off = { p1 = { mode = "custom", hero = 15, levels = { tesla = 0 } } }
    local applied_off = hero_skills.apply_to_hero_entity(v_off, 1, hs_off, 15)
    check("p1b_hero_skills_cancel_applied", applied_off == true and v_off._mp_skill_overrides.tesla == 0)
    _G.sl = 3
    v_off.hero.fn_level_up(v_off, {}, true)
    _G.sl = nil
    check("p1b_hero_skills_cancel_preserved",
        v_off.hero.skills.tesla.level == 0 and v_off.timed_attacks.list[1].disabled == true,
        "level=" .. tostring(v_off.hero.skills.tesla.level))

    -- hero_skills: player pins tesla = 2 at Hero Lv.1 -> must stay 2 even when _G.sl = nil!
    local v_pin = spawn_e("hero_voltaire", 1)
    local hs_pin = { p1 = { mode = "custom", hero = 15, levels = { tesla = 2 } } }
    local applied_pin = hero_skills.apply_to_hero_entity(v_pin, 1, hs_pin, 15)
    check("p1b_hero_skills_pin_applied", applied_pin == true and v_pin._mp_skill_overrides.tesla == 2)
    _G.sl = nil
    v_pin.hero.fn_level_up(v_pin, {}, true)
    check("p1b_hero_skills_pin_preserved",
        v_pin.hero.skills.tesla.level == 2
        and v_pin.timed_attacks.list[1].disabled == nil
        and E:get_template("mini_tesla").attack_count == 7,
        "level=" .. tostring(v_pin.hero.skills.tesla.level))
end

--------------------------------------------------------------------------------
-- PART 2: Cross-match template restoration (mini_tesla / mod_stun_volt / fx_b_volt_hit / b_volt)
--------------------------------------------------------------------------------
do
    local mock_hooks = make_mock_hooks()
    local E, spawn_e = make_fl_voltaire_env(nil)

    -- Capture pristine snapshot (mini_tesla.attack_count is nil, fx scale is nil, stun duration is 1)
    fl_env.snapshot_clean_templates(mock_hooks, E)
    fl_env.patch_voltaire_level_up(mock_hooks, E)

    local mod_tbl_ref = E:get_template("mod_stun_volt").modifier
    local render_tbl_ref = E:get_template("fx_b_volt_hit").render

    -- Match 1: hero_voltaire reaches Lv.10 and mutates all 4 shared templates in-place
    local h10 = spawn_e("hero_voltaire", 10)
    h10.hero.fn_level_up(h10, {}, false)
    check("p2_mutated_before_reset",
        E:get_template("b_volt").bullet.damage_max == 60
        and E:get_template("mini_tesla").attack_count == 10
        and E:get_template("mod_stun_volt").modifier.duration == 5
        and E:get_template("fx_b_volt_hit").render.sprites[1].scale ~= nil
        and E:get_template("fx_b_volt_hit").render.sprites[1].scale.x == 3)

    -- Match 2 pre-sim reset_dirty_templates must restore ALL 4 templates cleanly
    fl_env.reset_dirty_templates(mock_hooks, E)
    check("p2_restore_b_volt",
        E:get_template("b_volt").bullet.damage_max == 0
        and E:get_template("b_volt").bullet.damage_radius == 0)
    check("p2_restore_mini_tesla_attack_count_to_nil",
        E:get_template("mini_tesla").attack_count == nil,
        "got=" .. tostring(E:get_template("mini_tesla").attack_count))
    check("p2_restore_mod_stun_volt_in_place",
        E:get_template("mod_stun_volt").modifier == mod_tbl_ref
        and E:get_template("mod_stun_volt").modifier.duration == 1,
        "got=" .. tostring(E:get_template("mod_stun_volt").modifier.duration))
    check("p2_restore_fx_b_volt_hit_scale_removed",
        E:get_template("fx_b_volt_hit").render == render_tbl_ref
        and E:get_template("fx_b_volt_hit").render.sprites[1].scale == nil
        and E:get_template("fx_b_volt_hit").render.sprites[1].name == "voltaire_toss_decal"
        and E:get_template("fx_b_volt_hit").render.sprites[1].offset.y == 7)

    -- Also verify non-nil baseline scalar field on mini_tesla restores to baseline value
    local E2 = make_fl_voltaire_env(4)
    fl_env.snapshot_clean_templates(mock_hooks, E2)
    E2:get_template("mini_tesla").attack_count = 10
    fl_env.reset_dirty_templates(mock_hooks, E2)
    check("p2_restore_mini_tesla_non_nil_baseline",
        E2:get_template("mini_tesla").attack_count == 4,
        "got=" .. tostring(E2:get_template("mini_tesla").attack_count))
end

--------------------------------------------------------------------------------
-- PART 3: path_db & path_db_123 nearest_nodes deterministic sort + 1-ULP + 8-arg
--------------------------------------------------------------------------------
do
    local sync_active = true
    local mock_hooks = make_mock_hooks(function() return sync_active end)

    local next_return = nil
    local captured_args = nil
    local mock_P = {
        nearest_nodes = function(self_p, x, y, pis, spis, valid_only, flags, filter_func, node_inc)
            captured_args = { x, y, pis, spis, valid_only, flags, filter_func, node_inc }
            local out = {}
            for i = 1, #next_return do
                local n = next_return[i]
                out[i] = { n[1], n[2], n[3], n[4] }
            end
            return out
        end,
    }
    package.loaded["path_db"] = mock_P

    -- Also test lazy path_db_123 loading from package.preload
    local mock_P123_return = nil
    package.loaded["path_db_123"] = nil
    package.preload["path_db_123"] = function()
        return {
            nearest_nodes = function()
                local out = {}
                for i = 1, #mock_P123_return do
                    local n = mock_P123_return[i]
                    out[i] = { n[1], n[2], n[3], n[4] }
                end
                return out
            end,
        }
    end

    cross_arch.install(mock_hooks)

    local function serialize_nodes(list)
        local parts = {}
        for i = 1, #list do
            local n = list[i]
            parts[i] = string.format("%d:%d:%d", n[1], n[2], n[3])
        end
        return table.concat(parts, ",")
    end

    -- 3.1 Equal-distance nodes under 4 different input permutations -> strictly identical output
    local expected_eq = "1:1:8,1:1:12,1:2:10,2:1:1,3:1:5"
    local perms = {
        { { 3, 1, 5, 25.0 }, { 1, 2, 10, 25.0 }, { 1, 1, 12, 25.0 }, { 1, 1, 8, 25.0 }, { 2, 1, 1, 25.0 } },
        { { 2, 1, 1, 25.0 }, { 1, 1, 8, 25.0 }, { 1, 1, 12, 25.0 }, { 1, 2, 10, 25.0 }, { 3, 1, 5, 25.0 } },
        { { 1, 1, 12, 25.0 }, { 3, 1, 5, 25.0 }, { 2, 1, 1, 25.0 }, { 1, 2, 10, 25.0 }, { 1, 1, 8, 25.0 } },
        { { 1, 2, 10, 25.0 }, { 2, 1, 1, 25.0 }, { 3, 1, 5, 25.0 }, { 1, 1, 8, 25.0 }, { 1, 1, 12, 25.0 } },
    }
    for i = 1, #perms do
        next_return = perms[i]
        local res = mock_P:nearest_nodes(100, 200)
        local got = serialize_nodes(res)
        check("p3_equal_dist_perm_" .. i, got == expected_eq, "got=" .. got)
    end

    -- 3.2 Cross-arch 1-ULP difference (~1.42e-14 at dist=50.0) in opposite directions & orders
    local ulp50 = 1.4210854715202004e-14
    local win_nodes = {
        { 2, 1, 20, 50.0 },
        { 1, 1, 15, 50.0 + ulp50 },
        { 1, 2, 15, 50.0 - ulp50 },
        { 3, 1, 5, 12.5 },
    }
    local arm_nodes = {
        { 1, 2, 15, 50.0 + ulp50 },
        { 3, 1, 5, 12.5 + 1e-13 },
        { 1, 1, 15, 50.0 - ulp50 },
        { 2, 1, 20, 50.0 + 2 * ulp50 },
    }
    next_return = win_nodes
    local res_win = serialize_nodes(mock_P:nearest_nodes(50, 50))
    next_return = arm_nodes
    local res_arm = serialize_nodes(mock_P:nearest_nodes(50, 50))
    check("p3_1ulp_cross_arch_identical",
        res_win == "3:1:5,1:1:15,1:2:15,2:1:20" and res_win == res_arm,
        string.format("win=%s arm=%s", res_win, res_arm))

    -- 3.3 Genuine distance separation (>1e-6) still prioritizes genuinely closer node
    next_return = {
        { 1, 1, 10, 50.001 },
        { 2, 1, 20, 50.000 },
    }
    local res_real = serialize_nodes(mock_P:nearest_nodes(0, 0))
    check("p3_real_distance_beats_lower_pi", res_real == "2:1:20,1:1:10", "got=" .. res_real)

    -- 3.4 All 8 arguments forwarded intact (including 7th `filter_func` and 8th `node_inc`)
    local dummy_filter = function() return true end
    local pis_arg = { 1, 2 }
    local spis_arg = { 1, 2, 3 }
    next_return = { { 2, 1, 4, 10.0 }, { 1, 1, 4, 10.0 } }
    local res_8 = mock_P:nearest_nodes(111, 222, pis_arg, spis_arg, true, 64, dummy_filter, 20)
    check("p3_forwards_all_8_args",
        captured_args[1] == 111 and captured_args[2] == 222
        and captured_args[3] == pis_arg and captured_args[4] == spis_arg
        and captured_args[5] == true and captured_args[6] == 64
        and captured_args[7] == dummy_filter and captured_args[8] == 20
        and serialize_nodes(res_8) == "1:1:4,2:1:4")

    -- 3.5 NaN / Inf / nil distance entries never violate strict weak ordering
    next_return = {
        { 2, 1, 1, 0 / 0 },
        { 1, 1, 1, math.huge },
        { 3, 1, 1, 5.0 },
        { 1, 1, 2, nil },
    }
    local ok_nan, res_nan = pcall(mock_P.nearest_nodes, mock_P, 0, 0)
    check("p3_nan_inf_nil_safe",
        ok_nan and type(res_nan) == "table" and serialize_nodes(res_nan) == "3:1:1,1:1:1,1:1:2,2:1:1",
        ok_nan and serialize_nodes(res_nan) or tostring(res_nan))

    -- 3.6 Lazy path_db_123 loaded & deterministically wrapped
    local P123 = package.loaded["path_db_123"]
    check("p3_path_db_123_lazy_loaded", type(P123) == "table")
    mock_P123_return = { { 2, 1, 10, 30.0 }, { 1, 1, 10, 30.0 + 1e-13 } }
    local res_123 = serialize_nodes(P123:nearest_nodes(0, 0))
    check("p3_path_db_123_wrapped_deterministic", res_123 == "1:1:10,2:1:10", "got=" .. res_123)

    -- 3.7 Single-player (sync inactive) leaves original order untouched
    sync_active = false
    next_return = { { 2, 1, 4, 10.0 }, { 1, 1, 4, 10.0 } }
    local res_sp = serialize_nodes(mock_P:nearest_nodes(0, 0))
    check("p3_singleplayer_passthrough", res_sp == "2:1:4,1:1:4", "got=" .. res_sp)

    -- Clean up mocks
    package.loaded["path_db"] = nil
    package.loaded["path_db_123"] = nil
    package.preload["path_db_123"] = nil
    _G.sl = nil
end

print(string.format("test_voltaire_and_nearest_nodes: PASS=%d FAIL=%d", passed, failed))
if failed > 0 then
    error("test_voltaire_and_nearest_nodes failed with " .. failed .. " failures")
end
