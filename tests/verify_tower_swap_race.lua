local _KR_REPO = (os.getenv("KR_MP_REPO_ROOT") or "."):gsub("\\", "/")
package.path = _KR_REPO .. "/client/?.lua;" .. _KR_REPO .. "/client/?/init.lua;" .. package.path

local pass, fail = 0, 0
local function check(cond, msg)
    if cond then
        pass = pass + 1
    else
        fail = fail + 1
        print("FAIL: " .. tostring(msg))
    end
end

-- Stubs for FL 8.2.0 modules
package.loaded["hump.signal"] = {
    register = function() end,
    emit = function() end,
}
package.loaded["klua.macros"] = {
    round = function(x) return math.floor(x + 0.5) end,
    clamp = function(a, b, v) return math.max(a, math.min(b, v)) end,
}
package.loaded["kr_mp.fonts"] = { get = function() return nil end }
package.loaded["kr_mp.ui_assets"] = {
    THEME = {},
    play_sfx = function() end,
    compute_hud_scale = function() return 1 end,
    make_font_map = function() return {} end,
}
package.loaded["grid_db"] = {
    find_waypoints = function() return {} end,
    cell_is_only = function() return true end,
    cell_is = function() return true end,
}
package.loaded["path_db"] = { valid_node_nearby = function() return false end }
package.loaded["sound_db"] = { queue = function() end, stop_all = function() end, resume = function() end }
package.loaded["hump.vector-light"] = { dist = function() return 10 end }
package.loaded["utils"] = { is_inside_ellipse = function() return true end }
package.loaded["storage"] = {
    load_slot = function() return {} end,
    save_slot = function() return true end,
    create_slot = function() return {} end,
    set_active_slot = function() end,
}
package.loaded["systems"] = {
    main_script = { init = function() end, on_insert_unconditional = function() end, on_remove_unconditional = function() end, on_update = function() end },
}

local fake_templates = {
    tower_build_tricannon = { tower = { type = "build_animation", price = 0 }, build_name = "tower_tricannon_lvl1" },
    tower_tricannon_lvl1 = { tower = { type = "tricannon", price = 140 } },
    tower_tricannon_lvl2 = { tower = { type = "tricannon", price = 200 } },
    tower_ghost_lvl1 = { tower = { type = "ghost", price = 100 } },
    tower_holder = {
        tower = { type = "holder", price = 0 },
        ui = { can_click = true, click_rect = { pos = { x = -40, y = -12 }, size = { x = 80, y = 50 } } },
        render = { sprites = { { name = "terrains_holders_%04i" } } },
    },
    controller_tower_swap = { template_name = "controller_tower_swap" },
    controller_tower_swap_overseer = { template_name = "controller_tower_swap_overseer" },
    royal_archers_tower_combination_controller = { template_name = "royal_archers_tower_combination_controller" },
    soldier_merc = { unit = { price = 120 } },
}

local fake_E = {
    last_id = 100,
    entities = fake_templates,
    get_template = function(self, name) return fake_templates[name] end,
    create_entity = function(self, name)
        self.last_id = self.last_id + 1
        local tpl = fake_templates[name] or {}
        return {
            id = self.last_id,
            template_name = name,
            tower = tpl.tower and { type = tpl.tower.type, price = tpl.tower.price } or nil,
            ui = tpl.ui and {
                can_click = tpl.ui.can_click,
                click_rect = tpl.ui.click_rect and {
                    pos = { x = tpl.ui.click_rect.pos.x, y = tpl.ui.click_rect.pos.y },
                    size = { x = tpl.ui.click_rect.size.x, y = tpl.ui.click_rect.size.y },
                } or nil,
            } or nil,
            render = tpl.render and { sprites = { { name = tpl.render.sprites[1].name } } } or nil,
        }
    end,
}
package.loaded["entity_db"] = fake_E

GUI_MODE_IDLE = "IDLE"
GUI_MODE_SWAP_TOWER = "SWAP_TOWER"
GUI_MODE_SELECT_POINT = "SELECT_POINT"
TERRAIN_LAND = 1
TERRAIN_ICE = 4
NF_RALLY = 1
ASPECT = 0.7
IS_ANDROID = false
TICK_LENGTH = 1 / 60

local commands = require("kr_mp.commands")
local coop = require("kr_mp.coop")
local hooks = require("kr_mp.hooks")
local hooks_sim = require("kr_mp.hooks_sim")
local hooks_gui_actions = require("kr_mp.hooks_gui_actions")
local hooks_gui_guards = require("kr_mp.hooks_gui_guards")

local store = {
    tick = 10,
    tick_ts = 10 / 60,
    entities = {},
    pending_inserts = {},
    pending_removals = {},
    entity_count = 0,
    entity_max = 0,
    player_gold = 1000,
    terrain_style = 1,
}

local fake_sim = {
    store = store,
    systems_on_update = {},
    systems_on_update_count = 0,
    init = function() end,
    update = function() end,
    do_tick = function() end,
    queue_insert_entity = function(self, e)
        e.pending_removal = nil
        store.pending_inserts[#store.pending_inserts + 1] = e
    end,
    queue_remove_entity = function(self, e)
        e.pending_removal = true
        store.pending_removals[#store.pending_removals + 1] = e
    end,
    insert_entity = function(self, e)
        e.pending_removal = nil
        store.entities[e.id] = e
        store.entity_count = store.entity_count + 1
    end,
    remove_entity = function(self, e)
        store.entities[e.id] = nil
        store.entity_count = math.max(0, store.entity_count - 1)
    end,
    flush_pending_entities = function(self)
        local ins = store.pending_inserts
        store.pending_inserts = {}
        for i = 1, #ins do self:insert_entity(ins[i]) end
        local rem = store.pending_removals
        store.pending_removals = {}
        for i = 1, #rem do self:remove_entity(rem[i]) end
    end,
}
package.loaded["simulation"] = fake_sim

local submitted_cmds = {}
local toasts = {}
local fake_boot = { log = function() end }
hooks.boot = fake_boot
hooks.coop = coop
hooks.active_store = store
hooks.overlay = { show_toast = function(_, msg) toasts[#toasts + 1] = msg end }
hooks.is_sync_active = function() return true end
hooks.is_mp_active = function() return true end
hooks.submit_command = function(_, cmd) submitted_cmds[#submitted_cmds + 1] = cmd end
hooks.reset_entity_ids = function() end
hooks.add_entity_id = function() end
hooks.compact_entity_ids = function() end

coop.active = true
coop.local_pid = 1
coop.econ_mode = "shared"
coop.tower_mode = "open"
coop.shared_gold = 1000
coop.gold = { [1] = 1000, [2] = 1000 }
coop._tick_reserved_gold = { [1] = 0, [2] = 0 }
commands:set_mp(coop, nil)

hooks_sim.install_simulation(hooks)

local deselect_all_calls = 0
local hide_ghost_calls = 0
local fake_gui = {
    game = { store = store, simulation = fake_sim },
    mode = GUI_MODE_IDLE,
    selected_entity = nil,
    swap_entity = nil,
    u2g = function(_, p) return p.x, p.y end,
    set_mode = function(self, m) self.mode = m or GUI_MODE_IDLE end,
    deselect_entity = function(self) self.selected_entity = nil end,
    deselect_all = function(self)
        deselect_all_calls = deselect_all_calls + 1
        self.selected_entity = nil
    end,
    show_ghost_hover = function() end,
    hide_ghost_hover = function() hide_ghost_calls = hide_ghost_calls + 1 end,
    show_point_confirm = function() end,
    show_invalid_point_cross = function() end,
    entity_at_pos = function() return nil end,
    c_swap_tower = function() end,
    keypressed = function() end,
    queue_notification_icon = function() end,
    select_entity = function(self, e) self.selected_entity = e end,
    victory = function() end,
    restart_game = function() end,
    go_to_map = function() end,
}

PickView = { on_down = function() end, update = function() end, rally_tower = function() end, rally_hero = function() end, rally_reinforcement = function() end }
TowerMenuButton = { on_click = function() end, update = function() end, on_enter = function() end, on_exit = function() end }
TowerMenu = { show = function() end, hide = function() end }
Power1Button, Power2Button, Power3Button = nil, nil, nil
HeroUltimateButton, HeroPortrait, NextWaveButton, WaveFlag = nil, nil, nil, nil
NotificationView, NotificationQueue, InfoBar, TowerTooltip, TowerMenuTooltip, PauseView, VictoryView, DefeatView, DragEntityView = nil, nil, nil, nil, nil, nil, nil, nil, nil

hooks_gui_actions.install(hooks, fake_gui)
hooks_gui_guards.install(hooks, fake_gui)

game = { store = store, simulation = fake_sim, game_gui = fake_gui }

local function reset_store()
    store.entities = {}
    store.pending_inserts = {}
    store.pending_removals = {}
    store.entity_count = 0
    store._dominant_entity = nil
    store._kr_mp_locked_holders = nil
    coop.shared_gold = 1000
    coop.gold = { [1] = 1000, [2] = 1000 }
    coop._tick_reserved_gold = { [1] = 0, [2] = 0 }
    submitted_cmds = {}
    toasts = {}
    deselect_all_calls = 0
    hide_ghost_calls = 0
    fake_gui.mode = GUI_MODE_IDLE
    fake_gui.selected_entity = nil
    fake_gui.swap_entity = nil
end

local function make_tower(id, tpl, ttype, hid, x, y, owner)
    local e = {
        id = id,
        template_name = tpl,
        pos = { x = x or 100, y = y or 100 },
        tower = { type = ttype, holder_id = hid, spent = 100, can_be_sold = true },
        ui = { can_click = true, click_rect = { pos = { x = -40, y = -12 }, size = { x = 80, y = 50 } } },
        _mp_owner = owner,
    }
    store.entities[id] = e
    return e
end

local function count_swap_controllers()
    local n = 0
    for _, e in pairs(store.entities) do
        if commands.is_tower_swap_controller(e) then n = n + 1 end
    end
    return n
end

-- === TEST 1: Same-tick race Order A (TW_UPGRADE then TW_SWAP) ===
reset_store()
local g1 = make_tower(1, "tower_ghost_lvl1", "ghost", "1", 100, 100, 2)
local h2 = make_tower(2, "tower_holder", "holder", "2", 300, 100, nil)
commands:enqueue(11, { op = "TW_UPGRADE", id = 2, arg = "tower_build_tricannon", player = 1 })
commands:enqueue(11, { op = "TW_SWAP", id1 = 1, id2 = 2, player = 2 })
commands:flush_tick(11, game, fake_boot)
check(h2.tower.upgrade_to == "tower_build_tricannon", "Order A: TW_UPGRADE succeeds on holder")
check(count_swap_controllers() == 0, "Order A: same-tick TW_SWAP onto upgrading holder is rejected")
check(g1._kr_mp_swap_locked == nil and h2._kr_mp_swap_locked == nil, "Order A: no stray swap lock left")

-- === TEST 2: Same-tick race Order B (TW_SWAP then TW_UPGRADE/TW_SELL/TW_POWER/TW_SWAP) ===
reset_store()
local g2 = make_tower(10, "tower_ghost_lvl1", "ghost", "1", 100, 100, 2)
local t2 = make_tower(11, "tower_tricannon_lvl1", "tricannon", "2", 300, 100, 1)
t2.powers = { bombardment = { level = 0, max_level = 3, price_base = 180, price_inc = 120 } }
t2.barrack = { rally_pos = { x = 300, y = 150 } }
t2.user_selection = { in_progress = false }
commands:enqueue(12, { op = "TW_SWAP", id1 = 10, id2 = 11, player = 2 })
commands:enqueue(12, { op = "TW_UPGRADE", id = 11, arg = "tower_tricannon_lvl2", player = 1 })
commands:enqueue(12, { op = "TW_SELL", id = 11, player = 1 })
commands:enqueue(12, { op = "TW_POWER", id = 11, arg = "bombardment", player = 1 })
commands:enqueue(12, { op = "TW_RALLY", id = 11, wx = 320, wy = 160, player = 1 })
commands:enqueue(12, { op = "TW_BUY_SOLDIER", id = 11, arg = "soldier_merc", player = 1 })
commands:enqueue(12, { op = "TW_CHANGE_MODE", id = 11, player = 1 })
commands:enqueue(12, { op = "TW_USER_SEL", id = 11, phase = "free", arg = "x", player = 1 })
commands:enqueue(12, { op = "TW_SWAP", id1 = 10, id2 = 11, player = 1 })
commands:flush_tick(12, game, fake_boot)
check(count_swap_controllers() == 1, "Order B: exactly 1 swap controller inserted")
check(g2._kr_mp_swap_locked ~= nil and t2._kr_mp_swap_locked ~= nil, "Order B: both towers locked immediately")
check(g2.ui.can_click == false and t2.ui.can_click == false, "Order B: both towers marked can_click=false immediately")
check(t2.tower.upgrade_to == nil and t2.tower.sell == nil, "Order B: same-tick TW_UPGRADE & TW_SELL rejected")
check(t2.powers.bombardment.level == 0 and coop.shared_gold == 1000, "Order B: TW_POWER rejected with zero gold lost")
check(coop:get_tick_reserved_gold(1) == 0, "Order B: zero tick gold reserved for rejected upgrade/buy")
check(t2.barrack.rally_new == nil and t2.barrack.unit_bought == nil, "Order B: TW_RALLY & TW_BUY_SOLDIER rejected")
check(t2.change_mode == nil and t2.user_selection.in_progress == false, "Order B: TW_CHANGE_MODE & TW_USER_SEL rejected")

-- === TEST 3: Mid-flight UI guards close open TowerMenu & stale swap mode ===
fake_gui.selected_entity = t2
PickView:update(0.016)
check(deselect_all_calls == 1 and fake_gui.selected_entity == nil, "PickView:update immediately closes open TowerMenu on swap-locked tower")

fake_gui.mode = GUI_MODE_SWAP_TOWER
fake_gui.swap_entity = g2
PickView:update(0.016)
check(fake_gui.mode == GUI_MODE_IDLE and fake_gui.swap_entity == nil and hide_ghost_calls == 1,
    "PickView:update exits GUI_MODE_SWAP_TOWER when swap_entity becomes locked")

-- TowerMenuButton:on_click refuses clicks on swap-locked tower
local btn_mock = { parent = {}, item = { action = "tw_upgrade", action_arg = "tower_tricannon_lvl2" }, entity = t2, disable = function() end }
submitted_cmds = {}
toasts = {}
TowerMenuButton.on_click(btn_mock)
check(#submitted_cmds == 0 and #toasts == 1, "TowerMenuButton:on_click blocks click on swap-locked tower with toast")

-- === TEST 4: Branch A early pad unlock & queue_insert_entity owner preservation ===
local ctrl = nil
for _, e in pairs(store.entities) do
    if commands.is_tower_swap_controller(e) then ctrl = e; break end
end
check(ctrl ~= nil, "Found active swap controller")

-- Simulate Branch A tick T+8: queue_remove(g2), queue_insert(nt2 at h1) while _dominant_entity == ctrl
store._dominant_entity = ctrl
fake_sim:queue_remove_entity(g2)
local nt2_at_h1 = { id = 200, template_name = "tower_tricannon_lvl1", pos = { x = 100, y = 100 }, tower = { type = "tricannon", holder_id = "1" }, ui = { can_click = true } }
fake_sim:queue_insert_entity(nt2_at_h1)
store._dominant_entity = nil
fake_sim:flush_pending_entities()
check(store.entities[200] == nt2_at_h1, "nt2 at h1 inserted cleanly after flush")
check(nt2_at_h1._mp_owner == 1, "queue_insert_entity preserves tower_2 _mp_owner across async flush when _dominant_entity is nil")
check(not commands.is_holder_swap_locked(store, nt2_at_h1), "h1 pad unlocked immediately once nt2 queued")
check(commands.is_holder_swap_locked(store, t2), "h2 pad remains locked while t2 is still mid-swap")

-- === TEST 5: Deep safety net blocks overlapping insert on h2 if third-party script replaced t2 ===
local rogue_tower = make_tower(201, "tower_tricannon_lvl2", "tricannon", "2", 300, 100, 1)
store.entities[11] = nil -- simulate t2 already removed by rogue script
store._dominant_entity = ctrl
local nt1_at_h2 = { id = 202, template_name = "tower_ghost_lvl1", pos = { x = 300, y = 100 }, tower = { type = "ghost", holder_id = "2" }, ui = { can_click = true } }
fake_sim:queue_insert_entity(nt1_at_h2)
store._dominant_entity = nil
fake_sim:flush_pending_entities()
check(store.entities[202] == nil and store.entities[201] == rogue_tower,
    "Deep safety net blocks overlapping ghost insert when pad (300,100) is already occupied by a real tower")

-- And if pad (300,100) only has a bare empty holder left by a boss destroy, real incoming tower replaces it without overlap
store.entities[201] = nil
local stray_holder = make_tower(203, "tower_holder", "holder", "2", 300, 100, nil)
store._dominant_entity = ctrl
local nt1_at_h2_b = { id = 204, template_name = "tower_ghost_lvl1", pos = { x = 300, y = 100 }, tower = { type = "ghost", holder_id = "2" }, ui = { can_click = true } }
fake_sim:queue_insert_entity(nt1_at_h2_b)
store._dominant_entity = nil
fake_sim:flush_pending_entities()
check(store.entities[204] == nt1_at_h2_b and store.entities[203] == nil,
    "Deep safety net removes bare empty holder and places incoming tower cleanly without overlap")
check(nt1_at_h2_b._mp_owner == 2, "queue_insert_entity preserves tower_1 _mp_owner=2")

-- Controller removal cleans all remaining locks
fake_sim:remove_entity(ctrl)
check(g2._kr_mp_swap_locked == nil and t2._kr_mp_swap_locked == nil, "Controller removal releases all tower locks")
check(store._kr_mp_locked_holders["p:100:100"] == nil and store._kr_mp_locked_holders["p:300:100"] == nil, "Controller removal releases all pad locks")

-- === TEST 5B: Distinct pads sharing duplicate holder_id (like FL 8.2.0 Level 90!) CAN still swap cleanly ===
reset_store()
local dup_a = make_tower(25, "tower_ghost_lvl1", "ghost", "41", 120, 220, 2)
local dup_b = make_tower(26, "tower_holder", "holder", "41", 480, 340, nil)
check(commands.can_swap_towers(store, dup_a, dup_b), "Distinct physical pads sharing duplicate holder_id='41' CAN swap")
commands:enqueue(15, { op = "TW_SWAP", id1 = 25, id2 = 26, player = 2 })
commands:flush_tick(15, game, fake_boot)
check(count_swap_controllers() == 1, "TW_SWAP succeeds for distinct pads with duplicate holder_id")

-- === TEST 6: Boss Overseer pre-blocked swap succeeds while blocking player upgrades ===
reset_store()
local ot1 = make_tower(30, "tower_tricannon_lvl1", "tricannon", "5", 100, 100, 1)
local ot2 = make_tower(31, "tower_holder", "holder", "6", 200, 100, nil)
-- Boss Overseer marks towers blocked + unclickable 1s before spawning controller_tower_swap_overseer
ot1.tower.blocked = true; ot1.ui.can_click = false
ot2.tower.blocked = true; ot2.ui.can_click = false
commands:enqueue(20, { op = "TW_UPGRADE", id = 31, arg = "tower_build_tricannon", player = 1 })
commands:flush_tick(20, game, fake_boot)
check(ot2.tower.upgrade_to == nil, "Boss Overseer pre-cast ui.can_click=false blocks player TW_UPGRADE")

local ov_ctrl = fake_E:create_entity("controller_tower_swap_overseer")
ov_ctrl.tower_1 = ot1
ov_ctrl.tower_2 = ot2
fake_sim:insert_entity(ov_ctrl)
check(ov_ctrl.tower_1 == ot1 and ov_ctrl.tower_2 == ot2 and ot1._kr_mp_swap_locked == ov_ctrl.id,
    "Boss Overseer controller acquires lock cleanly despite pre-set blocked/can_click=false")

-- Duplicate/stale Boss Overseer targeting already-locked tower is cleanly aborted
local ov_ctrl2 = fake_E:create_entity("controller_tower_swap_overseer")
ov_ctrl2.tower_1 = ot1
ov_ctrl2.tower_2 = ot2
fake_sim:insert_entity(ov_ctrl2)
check(ov_ctrl2.tower_1 == nil and ov_ctrl2.tower_2 == nil,
    "Conflicting second swap controller aborts cleanly by clearing tower_1/tower_2")
fake_sim:remove_entity(ov_ctrl)
check(ot1._kr_mp_swap_locked == nil and ot2._kr_mp_swap_locked == nil, "Overseer removal unlocks targets")

-- === TEST 7: Invalid swap targets rejected in BOTH c_swap_tower (UI) and TW_SWAP (sim) ===
reset_store()
local src_g = make_tower(40, "tower_ghost_lvl1", "ghost", "10", 100, 100, 1)
local bad_cases = {
    { name = "build_animation", e = { id = 41, tower = { type = "build_animation", holder_id = "11", can_be_sold = true }, ui = { can_click = true } } },
    { name = "cannot_be_swapped", e = { id = 42, cannot_be_swapped = true, tower = { type = "archer", holder_id = "12", can_be_sold = true }, ui = { can_click = true } } },
    { name = "can_be_sold=false", e = { id = 43, tower = { type = "special", holder_id = "13", can_be_sold = false }, ui = { can_click = true } } },
    { name = "tower.blocked", e = { id = 44, tower = { type = "archer", holder_id = "14", blocked = true, can_be_sold = true }, ui = { can_click = true } } },
    { name = "tower_holder.blocked", e = { id = 45, tower = { type = "holder", holder_id = "15", can_be_sold = true }, tower_holder = { blocked = true }, ui = { can_click = true } } },
    { name = "same pad pos", e = { id = 46, pos = { x = 100, y = 100 }, tower = { type = "archer", holder_id = "99", can_be_sold = true }, ui = { can_click = true } } },
    { name = "pending_removal", e = { id = 47, pending_removal = true, tower = { type = "archer", holder_id = "17", can_be_sold = true }, ui = { can_click = true } } },
}
for _, bc in ipairs(bad_cases) do
    store.entities[bc.e.id] = bc.e
    check(not commands.can_swap_towers(store, src_g, bc.e), "can_swap_towers rejects " .. bc.name)
    submitted_cmds = {}
    fake_gui.mode = GUI_MODE_SWAP_TOWER
    fake_gui.swap_entity = src_g
    fake_gui:c_swap_tower(bc.e)
    check(#submitted_cmds == 0 and fake_gui.mode == GUI_MODE_IDLE, "c_swap_tower rejects " .. bc.name .. " cleanly")
    commands:enqueue(30, { op = "TW_SWAP", id1 = src_g.id, id2 = bc.e.id, player = 1 })
    commands:flush_tick(30, game, fake_boot)
    check(count_swap_controllers() == 0, "HANDLERS.TW_SWAP rejects " .. bc.name)
end

-- === TEST 8: Two simultaneous TW_FREE_HOLDER at the exact same spot never overlap ===
reset_store()
commands:enqueue(40, { op = "TW_FREE_HOLDER", wx = 500, wy = 300, player = 1 })
commands:enqueue(40, { op = "TW_FREE_HOLDER", wx = 500, wy = 300, player = 2 })
commands:flush_tick(40, game, fake_boot)
local holder_cnt = 0
for _, e in pairs(store.entities) do
    if e.tower and e.tower.type == "holder" then holder_cnt = holder_cnt + 1 end
end
check(holder_cnt == 1, "Simultaneous TW_FREE_HOLDER at identical coords spawns only 1 holder (got " .. holder_cnt .. ")")

-- === TEST 9: Hero 105 (hero_silent) zero-patch runtime unlock, sanitization & portrait fit ===
local catalog = require("kr_mp.catalog")
local loadout = require("kr_mp.coop_loadout")
check(catalog.TOTAL_HEROES == 105, "Catalog has all 105 FL 8.2.0 heroes (got " .. tostring(catalog.TOTAL_HEROES) .. ")")
local h105 = catalog.get_hero_info(105)
check(h105 and h105.tpl == "hero_silent" and h105.name == "静默猎手", "Hero 105 (hero_silent) restored in catalog")

-- Mock FL 8.2.0 map_data.hero_data (entries 1..104 populated, 105 commented out upstream)
local mock_hero_data = {}
for i = 1, 104 do
    local hi = catalog.get_hero_info(i)
    mock_hero_data[i] = { name = hi and hi.tpl or ("hero_" .. i) }
end
local md_live = { hero_data = mock_hero_data }
package.loaded["data.map_data"] = md_live
package.loaded["game_gui"] = fake_gui

check(catalog.is_valid_hero_idx(104) and catalog.is_valid_hero_idx(48) and catalog.is_valid_hero_idx(52),
    "Active KR6 & Reborn original heroes (48, 52, 104) remain valid")
check(not catalog.is_valid_hero_idx(106) and catalog.sanitize_hero_idx(106, 54) == 54,
    "Out-of-range hero 106 is rejected and sanitized to fallback 54")

-- Without hero_silent template/data (e.g. stripped build), hero 105 falls back cleanly
fake_E.entities.hero_silent = nil
check(not catalog.is_valid_hero_idx(105), "is_valid_hero_idx(105) returns false when hero_silent data is absent")
check(catalog.sanitize_hero_idx(105, 54) == 54, "sanitize_hero_idx(105, 54) falls back to 54 without hero_silent")

-- Before E:load() (at lobby/slots screen where E.entities is empty), map_data.hero_game_ver("hero_silent")==6 suffices!
md_live.hero_game_ver = function(n) return n == "hero_silent" and 6 or 5 end
check(catalog.is_valid_hero_idx(105), "is_valid_hero_idx(105) returns true at lobby BEFORE E:load() via hero_game_ver")
check(catalog.sanitize_hero_idx(105, 54) == 105, "sanitize_hero_idx(105, 54) preserves hero_silent before E:load()")

-- With FL 8.2.0's intact hero_silent template present, hero 105 unlocks cleanly at Co-op runtime
fake_E.entities.hero_silent = { template_name = "hero_silent", hero = { skills = {} } }
check(catalog.is_valid_hero_idx(105), "is_valid_hero_idx(105) returns true when FL 8.2.0 hero_silent template exists")
check(catalog.sanitize_hero_idx(105, 54) == 105, "sanitize_hero_idx(105, 54) preserves hero_silent when supported")
check(catalog.sanitize_hero_idx(98, 53) == 98, "sanitize_hero_idx(98, 53) preserves valid hero 98")

-- Mock hero_upgrades_6 to verify Scheme B defaults hero_silent to talent_2 (Serpent Form: 4 clones + full HP)
local bought_silent = nil
package.loaded["hero_upgrades_6"] = {
    is_hero = function(n) return n == "hero_silent" end,
    node_order = { "skill_a", "talent_1", "talent_2", "ulti" },
    normalize = function(s) s.hero_upgrades_6 = s.hero_upgrades_6 or {}; s.hero_upgrades_6.hero_silent = s.hero_upgrades_6.hero_silent or {} end,
    reset = function(s, n) s.hero_upgrades_6[n] = {} end,
    buy = function(s, n, nid) s.hero_upgrades_6[n][nid] = true; bought_silent = s.hero_upgrades_6[n] end,
}

local snap_test = coop:build_host_slot_snapshot({ 98, 105 }, { 1, 2, 3 }, { max_tech = false })
check(snap_test.liuhui_hero.herolist[1] == 98 and snap_test.liuhui_hero.herolist[2] == 105,
    "build_host_slot_snapshot preserves hero_silent (105) when supported")
check(bought_silent and bought_silent.talent_2 == true and bought_silent.talent_1 == nil and bought_silent.ulti == true,
    "Scheme B defaults hero_silent to talent_2 (Serpent Form) + full skills + ulti")

fake_gui.required_textures = { "kr6_hero_portraits" }
check(md_live.hero_data[105] == nil, "map_data.hero_data[105] untouched before Co-op runtime unlock")
check(loadout.ensure_hero_silent_runtime(true, { 98, 105 }) == true, "ensure_hero_silent_runtime(true) succeeds")
check(md_live.hero_data[105] and md_live.hero_data[105].name == "hero_silent" and md_live.hero_data[105]._kr_mp_injected,
    "map_data.hero_data[105] injected cleanly for director.lua & game_gui.lua")
loadout.ensure_hero_silent_runtime(true, { 98, 105 }) -- idempotent check
check(#fake_gui.required_textures == 3
    and fake_gui.required_textures[2] == "kr6_hero_silent_portraits"
    and fake_gui.required_textures[3] == "kr6_hero_silent_icons",
    "game_gui.required_textures appends hero_silent portraits & icons once without duplicates")
loadout.ensure_hero_silent_runtime(false)
check(md_live.hero_data[105] == nil, "ensure_hero_silent_runtime(false) cleans injected hero_data[105] for single-player")

-- Undersized 76x68 hero_silent portrait auto-fits golden 144x142 HeroPortrait window; standard portrait unchanged
local p_silent = {
    frame = { size = { x = 144, y = 142 } },
    portrait = { size = { x = 76, y = 68 }, pos = { x = 0, y = 0 }, scale = { x = 1, y = 1 } },
}
local p_std = {
    frame = { size = { x = 144, y = 142 } },
    portrait = { size = { x = 144, y = 142 }, pos = { x = 0, y = 0 }, scale = { x = 1, y = 1 } },
}
check(loadout.fit_hero_portrait_view(p_silent) == true, "fit_hero_portrait_view returns true for undersized portrait")
check(loadout.fit_hero_portrait_view(p_std) == false, "fit_hero_portrait_view returns false for standard portrait")
check(math.abs(p_silent.portrait.pos.x - 24) < 0.01 and math.abs(p_silent.portrait.pos.y - 14) < 0.01
    and math.abs(p_silent.portrait.scale.x - (96 / 76)) < 0.01 and math.abs(p_silent.portrait.scale.y - (91 / 68)) < 0.01,
    "Undersized 76x68 hero_silent HUD portrait auto-aligned & scaled into golden frame window")
check(p_std.portrait.pos.x == 0 and p_std.portrait.pos.y == 0 and p_std.portrait.scale.x == 1,
    "Standard 144x142 HUD portrait remains untouched")

print(string.format("VERIFY_TOWER_SWAP_RACE: PASS=%d FAIL=%d", pass, fail))
assert(fail == 0, "Some tower swap race checks failed!")
