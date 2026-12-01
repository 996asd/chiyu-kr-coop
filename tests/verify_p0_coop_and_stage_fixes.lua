local _KR_REPO = (os.getenv("KR_MP_REPO_ROOT") or "."):gsub("\\", "/")
local _KR_TMP = (os.getenv("KR_MP_TEST_TMP") or (_KR_REPO .. "/tests/.tmp_run")):gsub("\\", "/")
-- Comprehensive unit tests for P0-4:
--   1. Unowned gold loss 50/50 split (including shortfall spillover & hooks_sim dominant entity override)
--   2. CLICK_ENTITY actor context, affordability guard & ephemeral cleanup
--   3. TW_USER_SEL(point_confirm) affordability re-check
--   4. FL 8.2.0 slot_detached tower sell/swap guards
--   5. Dual Durax clone owner inheritance (queue_insert + dominant entity + distance fallback)
--   6. FL 8.2.0 wave_editor_store isolation in sync/MP mode
--   7. stage_flow stats_open / stats_close sync, race-condition guard & legacy cancel_auto fallback
package.path = _KR_REPO .. "/client/?.lua;" .. _KR_REPO .. "/client/?/init.lua;" .. package.path

local pass_cnt, fail_cnt = 0, 0
local function check(cond, msg)
    if cond then
        pass_cnt = pass_cnt + 1
    else
        fail_cnt = fail_cnt + 1
        print("FAIL: " .. tostring(msg))
    end
end

-- Minimal stubs
local sim_clock = 50.0
love = {
    timer = { getTime = function() return sim_clock end },
    filesystem = {
        getSourceBaseDirectory = function() return _KR_TMP end,
        getSaveDirectory = function() return _KR_TMP end,
    },
    graphics = { getWidth = function() return 1280 end, getHeight = function() return 720 end },
    mouse = { getPosition = function() return 0, 0 end },
    system = { getOS = function() return "Windows" end },
    keyboard = { isDown = function() return false end },
}
KR_FL_VERSION = "8.2.0"
TICK_LENGTH = 1 / 60
IS_ANDROID = false

local sig_map = {}
package.loaded["hump.signal"] = {
    register = function(name, fn)
        sig_map[name] = sig_map[name] or {}
        table.insert(sig_map[name], fn)
    end,
    emit = function(name, ...)
        for _, fn in ipairs(sig_map[name] or {}) do fn(...) end
    end,
}
package.loaded["klua.macros"] = {
    round = function(x) return math.floor(x + 0.5) end,
    clamp = function(a, b, v) return math.max(a, math.min(b, v)) end,
}
package.loaded["grid_db"] = {
    find_waypoints = function() return {} end,
    cell_is = function() return true end,
    cell_is_only = function() return true end,
}
package.loaded["sound_db"] = { queue = function() end, stop_all = function() end, resume = function() end }
package.loaded["storage"] = {
    load_slot = function() return { heroes = { selected = "hero_vesper", status = {} }, upgrades = {}, bag = {}, seen = {} } end,
    create_slot = function() return true end,
    set_active_slot = function() return true end,
}
package.loaded["kr_mp.fonts"] = { get = function() return nil end }
package.loaded["kr_mp.ui_assets"] = {
    THEME = { gold_bright = { 255, 224, 128, 255 }, ok_bright = { 108, 244, 146, 255 } },
    play_sfx = function() end,
    compute_hud_scale = function() return 1 end,
    make_font_map = function() return {} end,
}

local fake_E = {
    last_id = 100,
    entities = {},
    get_template = function(self, name) return self.entities[name] end,
    create_entity = function(self, name)
        self.last_id = self.last_id + 1
        return { id = self.last_id, template_name = name }
    end,
    filter_iter = function(self, entities, comp)
        local keys = {}
        for k, v in pairs(entities) do
            if type(k) == "number" and v and (not comp or v[comp]) then keys[#keys + 1] = k end
        end
        table.sort(keys)
        local i = 0
        return function()
            i = i + 1
            local k = keys[i]
            if k then return k, entities[k] end
        end
    end,
}
package.loaded["entity_db"] = fake_E

local coop = require("kr_mp.coop")
local commands = require("kr_mp.commands")
local compat = require("kr_mp.hooks_sim_compat")
local stage_flow = require("kr_mp.stage_flow")

local fake_boot = { log = function() end }
local last_toast = nil
local fake_overlay = { show_toast = function(_, m) last_toast = m end }
coop:init(fake_boot, nil, fake_overlay)
commands:set_mp(coop, nil)

-- =========================================================================
-- 1. Unowned system gold deductions: 50/50 deterministic split + spillover
-- =========================================================================
do
    local st = { entities = {}, tick = 10, player_gold = 200 }
    coop.active = true
    coop.local_pid = 1
    coop.econ_mode = "independent"

    -- 1a. Even split with nil owner_hint
    coop.gold = { [1] = 100, [2] = 100 }
    coop:on_system_gold_delta(st, -50, nil)
    check(coop.gold[1] == 75 and coop.gold[2] == 75 and st.player_gold == 150,
        "1a: even unowned loss (-50) splits 25/25")

    -- 1b. Odd split deterministic (floor(51/2)=25 for P1, 26 for P2)
    coop.gold = { [1] = 100, [2] = 100 }
    coop:on_system_gold_delta(st, -51, nil)
    check(coop.gold[1] == 75 and coop.gold[2] == 74 and st.player_gold == 149,
        "1b: odd unowned loss (-51) splits deterministically (25/26)")

    -- 1c. 1P broke (0g), 2P has 200g -> spillover charges 2P full 100g (no free ride!)
    coop.gold = { [1] = 0, [2] = 200 }
    coop:on_system_gold_delta(st, -100, nil)
    check(coop.gold[1] == 0 and coop.gold[2] == 100 and st.player_gold == 100,
        "1c: 1P broke shortfall covered by 2P (0/100)")

    -- 1d. 2P has only 20g, 1P has 200g -> 2P drained to 0, 1P covers remaining 80g
    coop.gold = { [1] = 200, [2] = 20 }
    coop:on_system_gold_delta(st, -100, nil)
    check(coop.gold[1] == 120 and coop.gold[2] == 0 and st.player_gold == 120,
        "1d: 2P shortfall covered by 1P (120/0)")

    -- 1e. Total loss > combined gold clamps cleanly to 0/0
    coop.gold = { [1] = 30, [2] = 10 }
    coop:on_system_gold_delta(st, -100, nil)
    check(coop.gold[1] == 0 and coop.gold[2] == 0 and st.player_gold == 0,
        "1e: oversized unowned loss clamps both purses to 0")

    -- 1f. hooks_sim legacy fallback `owner_hint=1` while _dominant_entity is unowned pirate thief!
    local thief = { id = 500, template_name = "enemy_pirate_thief" }
    st._dominant_entity = thief
    coop.gold = { [1] = 100, [2] = 100 }
    coop:on_system_gold_delta(st, -80, 1)
    st._dominant_entity = nil
    check(coop.gold[1] == 60 and coop.gold[2] == 60 and st.player_gold == 120,
        "1f: unowned dominant enemy overrides legacy owner_hint=1 and splits 40/40")

    -- 1g. Owned dominant entity still charges its explicit owner only
    local p2_tower = { id = 501, template_name = "tower_custom", _mp_owner = 2 }
    st._dominant_entity = p2_tower
    coop.gold = { [1] = 100, [2] = 100 }
    coop:on_system_gold_delta(st, -40, 2)
    st._dominant_entity = nil
    check(coop.gold[1] == 100 and coop.gold[2] == 60 and st.player_gold == 160,
        "1g: owned dominant entity charges owner (2P) only")

    -- 1h. Shared economy mode deducts from shared_gold cleanly
    coop.econ_mode = "shared"
    coop.shared_gold = 150
    coop.gold = { [1] = 150, [2] = 150 }
    coop:on_system_gold_delta(st, -60, nil)
    check(coop.shared_gold == 90 and coop.gold[1] == 90 and coop.gold[2] == 90,
        "1h: shared mode unowned loss deducts shared_gold")
    coop.econ_mode = "independent"
end

-- =========================================================================
-- 2. CLICK_ENTITY actor context, affordability guard & ephemeral cleanup
-- =========================================================================
do
    local st = { entities = {}, tick = 20, player_gold = 700 }
    local g = { store = st }
    coop.active = true
    coop.econ_mode = "independent"
    coop.gold = { [1] = 500, [2] = 200 }
    coop:on_tick_begin(st)

    local sarc = { id = 601, template_name = "sarcophagus", cost = 120, ui = { can_click = true, clicked = nil } }
    st.entities[601] = sarc

    -- 2a. 2P clicks paid contraption -> sets _mp_actor=2 & clicked=true
    commands:execute({ op = "CLICK_ENTITY", id = 601, player = 2 }, g, fake_boot)
    check(sarc.ui.clicked == true and sarc._mp_actor == 2 and sarc._mp_click_ephemeral == true,
        "2a: CLICK_ENTITY tags _mp_actor=2 on paid contraption")

    -- 2b. Contraption deducts 120g inside main_script -> charges 2P only & cleans ephemeral actor
    st._dominant_entity = sarc
    coop:on_system_gold_delta(st, -120, sarc._mp_actor or sarc._mp_owner or 1)
    st._dominant_entity = nil
    check(coop.gold[1] == 500 and coop.gold[2] == 80,
        "2b: 2P click contraption deducts from 2P (80g), NOT 1P (500g)")
    check(sarc._mp_actor == nil and sarc._mp_click_ephemeral == nil,
        "2c: ephemeral click _mp_actor cleaned up after deduction")

    -- 2d. Subsequent unowned deduction on same entity splits 50/50 (no stale actor leak!)
    st._dominant_entity = sarc
    coop:on_system_gold_delta(st, -40, sarc._mp_actor or sarc._mp_owner or 1)
    st._dominant_entity = nil
    check(coop.gold[1] == 480 and coop.gold[2] == 60,
        "2d: after ephemeral cleanup, unowned deduction splits 50/50 (480/60)")

    -- 2e. 2P cannot click 120g contraption with only 60g (even though 1P has 480g -> canonical=540g)
    sarc.ui.clicked = nil
    coop:on_tick_begin(st)
    commands:execute({ op = "CLICK_ENTITY", id = 601, player = 2 }, g, fake_boot)
    check(sarc.ui.clicked == nil and sarc._mp_actor == nil,
        "2e: CLICK_ENTITY blocks paid contraption when 2P cannot afford cost")

    -- 2f. click_proxies also get _mp_actor=2
    local proxy = { id = 602, ui = { can_click = true, clicked = nil } }
    local host_ent = { id = 603, ui = { can_click = false, click_proxies = { proxy } } }
    st.entities[602] = proxy
    st.entities[603] = host_ent
    commands:execute({ op = "CLICK_ENTITY", id = 603, player = 2 }, g, fake_boot)
    check(proxy.ui.clicked == true and proxy._mp_actor == 2,
        "2f: CLICK_ENTITY sets _mp_actor on click_proxies too")

    -- 2g. Entity with BOTH click_proxies AND unaffordable direct cost leaves click_proxies untouched
    local proxy2 = { id = 604, ui = { can_click = true, clicked = nil } }
    local paid_with_proxy = { id = 605, cost = 120, ui = { can_click = true, clicked = nil, click_proxies = { proxy2 } } }
    st.entities[604] = proxy2
    st.entities[605] = paid_with_proxy
    coop:on_tick_begin(st)
    commands:execute({ op = "CLICK_ENTITY", id = 605, player = 2 }, g, fake_boot)
    check(paid_with_proxy.ui.clicked == nil and proxy2.ui.clicked == nil and proxy2._mp_actor == nil,
        "2g: unaffordable CLICK_ENTITY aborts before mutating click_proxies")
end

-- =========================================================================
-- 3. TW_USER_SEL(point_confirm) affordability re-check
-- =========================================================================
do
    local st = { entities = {}, tick = 30, player_gold = 700 }
    local g = { store = st }
    coop.active = true
    coop.econ_mode = "independent"
    coop.tower_mode = "open"
    coop.gold = { [1] = 500, [2] = 200 }
    coop:on_tick_begin(st)

    local pirate_camp = {
        id = 701,
        tower = { type = "pirate_camp" },
        user_selection = { in_progress = false, arg = nil, new_pos = nil },
        attacks = { list = { [1] = { price = 150 }, [2] = { price = 300 } } },
    }
    st.entities[701] = pirate_camp

    -- 3a. 2P starts 150g attack when 2P has 200g -> succeeds
    commands:execute({ op = "TW_USER_SEL", id = 701, phase = "buy_attack_start", arg = 1, player = 2 }, g, fake_boot)
    check(pirate_camp.user_selection.in_progress == true and pirate_camp.user_selection.arg == 1,
        "3a: buy_attack_start succeeds when 2P has 200g >= 150g")

    -- 3b. 2P spends 160g elsewhere -> now only 40g left (while 1P has 500g, canonical=540g)
    coop:spend_gold(2, 160)
    coop:on_tick_begin(st)
    commands:execute({ op = "TW_USER_SEL", id = 701, phase = "point_confirm", wx = 300, wy = 200, player = 2 }, g, fake_boot)
    check(pirate_camp.user_selection.new_pos == nil and pirate_camp.user_selection.in_progress == false and pirate_camp.user_selection.arg == nil,
        "3b: point_confirm rejected & canceled when 2P spent gold before landing (blocks free-riding 1P!)")

    -- 3c. Single-attack catapult (point_start with nil arg, attacks.list[1].price=120)
    local catapult = {
        id = 702,
        tower = { type = "catapult" },
        user_selection = { in_progress = true, arg = nil, new_pos = nil },
        attacks = { list = { [1] = { price = 120 } } },
    }
    st.entities[702] = catapult
    coop:on_tick_begin(st)
    commands:execute({ op = "TW_USER_SEL", id = 702, phase = "point_confirm", wx = 400, wy = 250, player = 2 }, g, fake_boot)
    check(catapult.user_selection.new_pos == nil and catapult.user_selection.in_progress == false,
        "3c: single-attack point_confirm rejects when 2P has 40g < 120g")

    -- Give 2P 200g -> now point_confirm succeeds!
    coop:add_player_gold(2, 160)
    catapult.user_selection.in_progress = true
    coop:on_tick_begin(st)
    commands:execute({ op = "TW_USER_SEL", id = 702, phase = "point_confirm", wx = 400, wy = 250, player = 2 }, g, fake_boot)
    check(catapult.user_selection.new_pos ~= nil and catapult.user_selection.new_pos.x == 400 and catapult._mp_actor == 2,
        "3d: single-attack point_confirm succeeds when 2P has 200g >= 120g")

    -- 3e. Free point_confirm (no price) succeeds even with 0g
    local sunray = {
        id = 703,
        tower = { type = "sunray" },
        user_selection = { in_progress = true, arg = nil, new_pos = nil },
        attacks = { list = { [1] = { cooldown = 10 } } },
    }
    st.entities[703] = sunray
    coop.gold[2] = 0
    coop:on_tick_begin(st)
    commands:execute({ op = "TW_USER_SEL", id = 703, phase = "point_confirm", wx = 220, wy = 180, player = 2 }, g, fake_boot)
    check(sunray.user_selection.new_pos ~= nil and sunray.user_selection.new_pos.x == 220,
        "3e: free point_confirm succeeds with 0g")
end

-- =========================================================================
-- 4. FL 8.2.0 slot_detached tower guards (coop.lua + commands.lua)
-- =========================================================================
do
    local st = { entities = {}, tick = 40, player_gold = 200, wave_group_number = 1 }
    local g = { store = st }
    coop.active = true
    coop.econ_mode = "independent"
    coop.gold = { [1] = 100, [2] = 100 }

    local detached = {
        id = 801,
        pos = { x = 300, y = 200 },
        tower = { type = "wild_magus", spent = 500, refund_factor = 0.6, slot_detached = true, sell = true },
        ui = { can_click = true },
        _mp_owner = 1,
    }
    local normal_t = {
        id = 802,
        pos = { x = 500, y = 200 },
        tower = { type = "archer", spent = 100, refund_factor = 0.6, holder_id = "2", sell = true },
        ui = { can_click = true },
        _mp_owner = 2,
    }
    st.entities[801] = detached
    st.entities[802] = normal_t

    -- 4a. before_tower_upgrade skips refund for slot_detached, keeps refund for normal tower
    coop:before_tower_upgrade(st)
    coop:after_tower_upgrade(st)
    check(coop.gold[1] == 100, "4a: slot_detached tower yields 0 sell refund (matches systems.lua:2148)")
    check(coop.gold[2] == 160, "4b: normal tower still yields 60g sell refund")

    -- 4c. TW_SELL rejects slot_detached tower
    detached.tower.sell = nil
    commands:execute({ op = "TW_SELL", id = 801, player = 1 }, g, fake_boot)
    check(detached.tower.sell == nil, "4c: TW_SELL rejects slot_detached tower")

    -- 4d. can_swap_tower_entity & acquire_tower_controller_lock reject slot_detached tower
    normal_t.tower.sell = nil
    check(commands.can_swap_tower_entity(st, detached) == false, "4d: can_swap_tower_entity rejects slot_detached")
    check(commands.can_swap_tower_entity(st, normal_t) == true, "4e: can_swap_tower_entity accepts normal tower")
    local ctrl = { id = 899, template_name = "controller_tower_swap", tower_1 = detached, tower_2 = normal_t }
    check(commands.acquire_tower_controller_lock(st, ctrl) == false, "4f: acquire_tower_controller_lock rejects slot_detached")
end

-- =========================================================================
-- 5. Dual Durax clone owner inheritance (P1 & P2 both pick hero_durax)
-- =========================================================================
do
    local p1_durax = { id = 10, template_name = "hero_durax", hero = {}, pos = { x = 100, y = 300 }, _mp_owner = 1 }
    local p2_durax = { id = 20, template_name = "hero_durax", hero = {}, pos = { x = 800, y = 300 }, _mp_owner = 2 }
    local st = { entities = { [10] = p1_durax, [20] = p2_durax }, pending_inserts = {}, tick = 50 }
    game = { store = st }
    coop.active = true
    coop.cfg = { heroes = { [1] = 28, [2] = 28 }, hero_skills = nil }
    coop.hero_ids = { [1] = 10, [2] = 20 }

    -- 5a. Real FL 8.2.0 path: queue_insert_entity runs while st._dominant_entity == p2_durax,
    -- then next tick insert_entity runs with st._dominant_entity == nil!
    local clone_p2 = {
        id = 30,
        template_name = "hero_durax_clone",
        hero = { skills = {} },
        clone = { ts = 1.0, duration = 12.0 },
        pos = { x = 810, y = 300 },
    }
    st._dominant_entity = p2_durax
    local ok_q = compat.guard_tower_controller_queue_insert({ is_mp_active = function() return true end }, nil, st, clone_p2, commands)
    st._dominant_entity = nil
    check(ok_q == true and clone_p2._mp_owner == 2,
        "5a: queue_insert_entity captures _dominant_entity._mp_owner=2 for P2 Durax clone")
    coop:on_before_entity_inserted(clone_p2, st)
    st.entities[30] = clone_p2
    coop:on_entity_inserted(clone_p2, st)
    check(clone_p2._mp_owner == 2, "5b: P2 Durax clone retains _mp_owner=2 after insert_entity")
    check(coop:can_control_hero(2, clone_p2) == true and coop:can_control_hero(1, clone_p2) == false,
        "5c: only P2 can control P2's Durax clone")

    -- 5d. Direct insert_entity while st._dominant_entity == p2_durax
    local clone_p2_direct = {
        id = 31,
        template_name = "hero_durax_clone",
        hero = { skills = {} },
        clone = { ts = 2.0, duration = 12.0 },
        pos = { x = 105, y = 300 }, -- even if near P1, _dominant_entity wins!
    }
    st._dominant_entity = p2_durax
    coop:on_before_entity_inserted(clone_p2_direct, st)
    st._dominant_entity = nil
    check(clone_p2_direct._mp_owner == 2,
        "5d: assign_durax_clone_owner prioritizes _dominant_entity._mp_owner over scan order/distance")

    -- 5e. Fallback when _dominant_entity is nil: nearest Durax wins deterministically
    local clone_p2_near = {
        id = 32,
        template_name = "hero_durax_clone",
        hero = { skills = {} },
        clone = true,
        pos = { x = 790, y = 305 },
    }
    coop:on_before_entity_inserted(clone_p2_near, st)
    check(clone_p2_near._mp_owner == 2,
        "5e: fallback assigns clone to nearest Durax (P2) when _dominant_entity is nil")
end

-- =========================================================================
-- 6. FL 8.2.0 wave_editor_store isolation in sync/MP mode
-- =========================================================================
do
    local mock_wes = {
        load_active_tsv = function() return "custom\ttsv", 7 end,
        load_active_lua_wave = function() return { groups = { { custom = true } } }, 8 end,
        load_active_wave = function() return { groups = { { custom = true } } }, 9 end,
        active_atlases = function() return { "atlas_custom" }, { "atlas_scaled" } end,
    }
    package.loaded["wave_editor_store"] = mock_wes
    local sync_flag = false
    local wrapped = {}
    local fake_hooks = {
        is_sync_active = function() return sync_flag end,
        wrap_once = function(tbl, key, tag, builder)
            local rk = tostring(tag) .. ":" .. tostring(key)
            if wrapped[rk] then return false end
            wrapped[rk] = true
            tbl[key] = builder(tbl[key])
            return true
        end,
    }
    compat.install_wave_editor_guard(fake_hooks)

    -- 6a. Single-player (sync_flag=false): untouched!
    local tsv, tid = mock_wes.load_active_tsv("level01", 1)
    local lw, lid = mock_wes.load_active_lua_wave("level01", 1)
    local aw = mock_wes.load_active_wave("level01", 1)
    local an, asc = mock_wes.active_atlases("level01", 1)
    check(tsv == "custom\ttsv" and tid == 7 and lw ~= nil and lid == 8 and aw ~= nil and #an == 1 and #asc == 1,
        "6a: single-player wave_editor_store still returns custom waves & atlases")

    -- 6b. Multiplayer / Replay (sync_flag=true): fully bypassed!
    sync_flag = true
    local tsv2 = mock_wes.load_active_tsv("level01", 1)
    local lw2 = mock_wes.load_active_lua_wave("level01", 1)
    local aw2 = mock_wes.load_active_wave("level01", 1)
    local an2, asc2 = mock_wes.active_atlases("level01", 1)
    check(tsv2 == nil and lw2 == nil and aw2 == nil,
        "6b: sync mode bypasses load_active_tsv, load_active_lua_wave, load_active_wave")
    check(type(an2) == "table" and #an2 == 0 and type(asc2) == "table" and #asc2 == 0,
        "6c: sync mode bypasses active_atlases -> empty tables")
end

-- =========================================================================
-- 7. stage_flow stats_open / stats_close sync & anti-force-pull
-- =========================================================================
do
    local sent_pkts = {}
    local launched_stages = {}
    local fake_tr = {
        _online = false,
        _connected = true,
        is_online = function(self) return self._online end,
        is_connected = function(self) return self._connected end,
        send = function(_, pkt) sent_pkts[#sent_pkts + 1] = pkt; return true end,
    }
    local fake_lobby = {
        role = "host",
        local_pid = 1,
        peer_connected = true,
        peer_mod_ver = "2.5.13",
        server_direct_next_ok = true,
        server_stats_flow_ok = false,
        transport = fake_tr,
        open = false,
        launch_chain_stage = function(_, lvl, reason, by_pid)
            launched_stages[#launched_stages + 1] = { lvl = lvl, reason = reason, by_pid = by_pid }
            return true
        end,
    }
    local fake_ls = {
        phase = "RUNNING",
        is_catching_up = function() return false end,
    }
    game = {
        item_name = "game",
        store = { level_idx = 45, paused = false, game_outcome = { victory = true, stars = 3 }, entities = {} },
        game_gui = { combat_stats_view = { hidden = true } },
    }
    main = { handler = { active_item = game } }
    coop.active = true
    coop.cfg = { level_idx = 45, auto_next_stage = true }

    stage_flow:init(fake_boot, fake_lobby, coop, fake_ls, fake_overlay)
    stage_flow:reset()
    stage_flow:on_outcome("victory", game.store)
    stage_flow:on_victory_view_shown()

    -- 7a. LAN/Direct: 1P opens stats -> sends stats_open & freezes countdown
    sent_pkts = {}
    game.game_gui.combat_stats_view.hidden = false
    stage_flow:update(0.25)
    check(stage_flow.local_stats_open == true and stage_flow.auto_paused_stats == true and stage_flow.countdown == 6.0,
        "7a: opening local stats sets local_stats_open and pauses countdown")
    check(#sent_pkts == 1 and sent_pkts[1].t == "MATCH_FLOW" and sent_pkts[1].action == "stats_open",
        "7b: opening local stats sends MATCH_FLOW(stats_open)")

    -- 7c. Race condition: 2P's auto-next arrives while 1P is still viewing stats -> Host DEFERS & re-syncs!
    sent_pkts = {}
    launched_stages = {}
    stage_flow:on_message({ t = "MATCH_FLOW", pid = 2, action = "next", auto = true, level_idx = 46 })
    check(#launched_stages == 0 and stage_flow.launching == false,
        "7c: Host intercepts 2P auto-next while viewing stats (zero force-pull!)")
    check(#sent_pkts == 1 and sent_pkts[1].action == "stats_open",
        "7d: Host re-syncs stats_open back to 2P after intercepting auto-next")

    -- Even legacy peer sending action="next" (auto=nil) while 1P is viewing stats is intercepted!
    stage_flow:on_message({ t = "MATCH_FLOW", pid = 2, action = "next", level_idx = 46 })
    check(#launched_stages == 0, "7e: Host intercepts legacy auto-next (auto=nil) while viewing stats")

    -- 7f. 1P closes stats -> sends stats_close & countdown resumes
    sent_pkts = {}
    game.game_gui.combat_stats_view.hidden = true
    stage_flow:update(0.25)
    check(stage_flow.local_stats_open == false and stage_flow.auto_paused_stats == false and stage_flow.countdown < 6.0,
        "7f: closing local stats resumes countdown")
    check(#sent_pkts == 1 and sent_pkts[1].action == "stats_close",
        "7g: closing local stats sends MATCH_FLOW(stats_close)")

    -- 7h. Peer viewing stats (2P side receives stats_open from 1P) -> 2P countdown freezes across 10s!
    fake_lobby.role = "client"
    fake_lobby.local_pid = 2
    stage_flow:reset()
    stage_flow:on_outcome("victory", game.store)
    stage_flow:on_victory_view_shown()
    stage_flow:on_message({ t = "MATCH_FLOW", pid = 1, action = "stats_open" })
    check(stage_flow.peer_stats_open == true and stage_flow.auto_paused_stats == true,
        "7h: receiving stats_open sets peer_stats_open & auto_paused_stats")
    sent_pkts = {}
    for _ = 1, 40 do stage_flow:update(0.25) end
    check(stage_flow.countdown == 6.0 and #sent_pkts == 0 and stage_flow.launching == false,
        "7i: peer countdown stays frozen for 10s while 1P views stats")

    -- 7j. Receiving stats_open unlocks client if client had just sent auto_next in-flight
    stage_flow.launching = true
    stage_flow.launching_reason = "auto_next"
    stage_flow._guest_nudge_sent = true
    stage_flow:on_message({ t = "MATCH_FLOW", pid = 1, action = "stats_open" })
    check(stage_flow.launching == false and stage_flow._guest_nudge_sent == false,
        "7j: stats_open unlocks in-flight client auto_next state")

    -- 7k. Receiving stats_close resumes peer countdown cleanly (with minimum 1.5s grace if low)
    stage_flow.countdown = 0.2
    stage_flow:on_message({ t = "MATCH_FLOW", pid = 1, action = "stats_close" })
    check(stage_flow.peer_stats_open == false and stage_flow.auto_paused_stats == false and stage_flow.countdown == 1.5,
        "7k: stats_close resumes countdown with >=1.5s grace")

    -- 7l. Legacy peer (2.5.11) or legacy Online Go server (server_stats_flow_ok=false) degrades to cancel_auto!
    fake_lobby.role = "host"
    fake_lobby.local_pid = 1
    fake_tr._online = true
    fake_lobby.server_direct_next_ok = true
    fake_lobby.server_stats_flow_ok = false
    stage_flow:reset()
    stage_flow:on_outcome("victory", game.store)
    stage_flow:on_victory_view_shown()
    sent_pkts = {}
    game.game_gui.combat_stats_view.hidden = false
    stage_flow:update(0.25)
    check(stage_flow.auto_canceled == true and stage_flow.countdown == 0,
        "7l: online server without stats_flow degrades to local auto_canceled")
    check(#sent_pkts == 1 and sent_pkts[1].action == "cancel_auto",
        "7m: online server without stats_flow sends MATCH_FLOW(cancel_auto)")

    -- 7n. Legacy LAN peer (peer_mod_ver = "2.5.11") also degrades to cancel_auto!
    fake_tr._online = false
    fake_lobby.peer_mod_ver = "2.5.11"
    game.game_gui.combat_stats_view.hidden = true
    stage_flow:reset()
    stage_flow:on_outcome("victory", game.store)
    stage_flow:on_victory_view_shown()
    sent_pkts = {}
    game.game_gui.combat_stats_view.hidden = false
    stage_flow:update(0.25)
    check(stage_flow.auto_canceled == true and #sent_pkts == 1 and sent_pkts[1].action == "cancel_auto",
        "7n: legacy LAN peer (2.5.11) degrades to MATCH_FLOW(cancel_auto)")

    -- 7o. New online server with server_stats_flow_ok=true uses stats_open directly!
    fake_tr._online = true
    fake_lobby.peer_mod_ver = "2.5.13"
    fake_lobby.server_stats_flow_ok = true
    game.game_gui.combat_stats_view.hidden = true
    stage_flow:reset()
    stage_flow:on_outcome("victory", game.store)
    stage_flow:on_victory_view_shown()
    sent_pkts = {}
    game.game_gui.combat_stats_view.hidden = false
    stage_flow:update(0.25)
    check(stage_flow.auto_canceled == false and #sent_pkts == 1 and sent_pkts[1].action == "stats_open",
        "7o: online server with server_stats_flow_ok=true sends stats_open")

    -- 7p. Legacy online server (server_stats_flow_ok=false) strips `auto` from MATCH_FLOW(next):
    --     manual Guest click MUST NOT deadlock Guest UI when Host has stats open!
    fake_tr._online = true
    fake_lobby.role = "host"
    fake_lobby.local_pid = 1
    fake_lobby.server_stats_flow_ok = false
    game.game_gui.combat_stats_view.hidden = false
    stage_flow:reset()
    stage_flow:on_outcome("victory", game.store)
    stage_flow:on_victory_view_shown()
    launched_stages = {}
    stage_flow:on_message({ t = "MATCH_FLOW", pid = 2, action = "next", level_idx = 46 })
    check(#launched_stages == 1 and launched_stages[1].lvl == 46,
        "7p: legacy online server with stripped auto=nil does not block manual Guest next")

    -- 7q. Belt-and-suspenders: on legacy online server, Guest receiving cancel_auto clears launching even for manual next
    fake_lobby.role = "client"
    fake_lobby.local_pid = 2
    stage_flow:reset()
    stage_flow:on_outcome("victory", game.store)
    stage_flow:on_victory_view_shown()
    stage_flow.launching = true
    stage_flow.launching_reason = "next"
    stage_flow:on_message({ t = "MATCH_FLOW", pid = 1, action = "cancel_auto" })
    check(stage_flow.launching == false and stage_flow.launching_reason == nil,
        "7q: legacy online cancel_auto clears Guest launching state")
end

print(string.format("P0_COOP_AND_STAGE_VERIFIER: %d PASS, %d FAIL", pass_cnt, fail_cnt))
if fail_cnt > 0 then error("suite failed: " .. tostring(fail_cnt) .. " failures") end
