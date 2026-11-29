-- Unit tests for Batch 1:
-- 1) Continuous tower skill upgrade (upgrade_power stays open, supports rapid clicks + manual exit)
-- 2) Top-left "New Enemy" notification icon queue suppression in Co-op / Replay sync mode
local _KR_REPO = (os.getenv("KR_MP_REPO_ROOT") or "d:/kr-mp-mod"):gsub("\\", "/")
package.path = _KR_REPO .. "/client/?.lua;" .. _KR_REPO .. "/client/?/init.lua;" .. package.path

local pass, fail = 0, 0
local function check(cond, msg)
    if cond then
        pass = pass + 1
    else
        fail = fail + 1
        io.stderr:write("FAIL: " .. tostring(msg) .. "\n")
    end
end

-- Stub engine modules required by commands / hooks_gui_actions / hooks_gui_guards
local emitted_signals = {}
package.loaded["hump.signal"] = {
    emit = function(name, ...) emitted_signals[#emitted_signals + 1] = { name = name, args = { ... } } end,
    register = function() end,
}
package.loaded["hump.vector-light"] = { dist = function() return 0 end }
package.loaded["sound_db"] = { queue = function() end }
package.loaded["utils"] = {}
package.loaded["path_db"] = {}
package.loaded["grid_db"] = {}
package.loaded["entity_db"] = { get_template = function() return nil end }
package.loaded["kr_mp.stage_flow"] = { is_victory_auto_ready = function() return false end }

love = { timer = { getTime = function() return 100.0 end } }
IS_ANDROID = false
GUI_MODE_IDLE = 1
GUI_MODE_SWAP_TOWER = 2
GUI_MODE_SELECT_POINT = 3
KEYPRESS_RETURN = "return"
KEYPRESS_HERO_MAIN = "space"

-- Stub FL 8.2.0 GUI classes
PickView = {
    rally_tower = function() end,
    rally_hero = function() end,
    rally_reinforcement = function() end,
    on_down = function() end,
    update = function() end,
}
TowerMenuButton = {
    on_click = function() end,
    on_enter = function() end,
    on_exit = function() end,
    update = function(self)
        local p = self.entity.powers[self.item.action_arg]
        local next_lvl = p.level + 1
        local price = (next_lvl == 1) and p.price_base or p.price_inc
        local is_max = p.level >= p.max_level
        if not is_max and price > self._store.player_gold then
            self:disable()
        else
            self:enable()
            self.click_disabled = is_max
        end
        if self.price_tag then
            self.price_tag.text = tostring(price)
            self.price_tag.hidden = is_max
        end
    end,
}
TowerMenu = { show = function() end, hide = function() end }
TowerMenuTooltip = {
    show = function(self, entity, item)
        self.hidden = false
        self.entity = entity
        self.show_count = (self.show_count or 0) + 1
    end,
}
TowerTooltip = { show = function() end }
InfoBar = { show = function() end, update_stats = function() end }
WaveFlag = { on_click = function() end, on_enter = function() end }
NextWaveButton = { on_click = function() end }
NotificationView = { show = function() end }

local orig_nq_added = {}
NotificationQueue = {
    add = function(self, id, force)
        orig_nq_added[#orig_nq_added + 1] = id
    end,
}

local commands = require("kr_mp.commands")
local actions = require("kr_mp.hooks_gui_actions")
local guards = require("kr_mp.hooks_gui_guards")

-- Minimal mock hooks & game_gui
local submitted = {}
local deselect_count = 0
local sync_active = true
local mp_active = true
local p1_gold = 650

local mock_coop = {
    local_pid = 1,
    active = true,
    is_active = function(self) return self.active end,
    can_control_tower = function() return true end,
    get_local_display_gold = function() return p1_gold end,
    get_canonical_gold = function() return p1_gold end,
    can_afford = function(_, _, amt) return p1_gold >= amt end,
    get_tick_reserved_gold = function() return 0 end,
    spend_gold = function(_, _, amt) p1_gold = p1_gold - amt end,
}
commands:set_mp(mock_coop, nil)

local wrapped = {}
local mock_hooks = {
    LOCAL_ID_BASE = 100000000,
    orig_pairs = pairs,
    local_entity_depth = 0,
    in_ui_info_query = 0,
    coop = mock_coop,
    is_sync_active = function() return sync_active end,
    is_mp_active = function() return mp_active end,
    submit_command = function(_, cmd)
        submitted[#submitted + 1] = cmd
        return true
    end,
    wrap_once = function(tbl, key, tag, builder)
        local k = tostring(tbl) .. ":" .. tostring(tag) .. ":" .. tostring(key)
        if wrapped[k] then return false end
        wrapped[k] = true
        if type(tbl[key]) == "function" then
            tbl[key] = builder(tbl[key])
        end
        return true
    end,
    wrap_local_ui = function() end,
}

local tower_ent = {
    id = 406,
    tower = { type = "tower_stargazers", spent = 300 },
    powers = {
        stars_death = { level = 0, max_level = 3, price_base = 200, price_inc = 200 },
        teleport = { level = 0, max_level = 2, price_base = 150, price_inc = 150 },
    },
}

local mock_store = {
    player_gold = p1_gold,
    entities = { [406] = tower_ent },
}

local qni_calls = {}
local cleared_noti_children = false
local mock_gui = {
    game = { store = mock_store },
    selected_entity = tower_ent,
    towermenu = { hidden = false, tweening = false, children = {} },
    towertooltip = setmetatable({ hidden = false, entity = tower_ent, show_count = 0 }, { __index = TowerMenuTooltip }),
    hud_noti_queue = setmetatable({
        remove_children = function() cleared_noti_children = true end,
    }, { __index = NotificationQueue }),
    deselect_entity = function(self)
        deselect_count = deselect_count + 1
        self.selected_entity = nil
        self.towermenu.hidden = true
    end,
    deselect_all = function(self) self:deselect_entity() end,
    c_swap_tower = function() end,
    keypressed = function() end,
    select_entity = function() end,
    victory = function() end,
    restart_game = function() end,
    go_to_map = function() end,
    queue_notification_icon = function(self, id, force)
        qni_calls[#qni_calls + 1] = id
        self.hud_noti_queue:add(id, force)
    end,
}

actions.install(mock_hooks, mock_gui)
guards.install(mock_hooks, mock_gui)

-- Helper to construct a mock TowerMenuButton for upgrade_power
local function make_power_btn(arg)
    local p = tower_ent.powers[arg]
    local pips = {}
    for i = 1, p.max_level do
        pips[i] = {
            img = "power_rank_0002",
            set_image = function(self, name) self.img = name end,
        }
    end
    local btn = setmetatable({
        parent = mock_gui.towermenu,
        entity = tower_ent,
        _store = mock_store,
        item = { action = "upgrade_power", action_arg = arg, sounds = { "GUITowerUpgrade" } },
        power_buttons = pips,
        ufx = { hidden = true, ts = 99 },
        halo = { hidden = false },
        price_tag = { text = tostring(p.price_base), hidden = false },
        click_disabled = false,
        disabled = false,
        enable = function(self) self.disabled = false; self.click_disabled = false end,
        disable = function(self) self.disabled = true; self.click_disabled = true end,
        get_child_by_id = function(self, id) return id == "price_tag" and self.price_tag or nil end,
        remove_child = function(self, ch) if self.halo == ch then self.halo = nil end end,
    }, { __index = TowerMenuButton })
    return btn
end

local btn_stars = make_power_btn("stars_death")
local btn_tp = make_power_btn("teleport")
mock_gui.towermenu.children = { btn_stars, btn_tp }
mock_gui.towertooltip:show(tower_ent, btn_stars.item)

-- === TEST 1: Rapid continuous 3x skill upgrade without closing menu ===
btn_stars:on_click()
check(deselect_count == 0, "1st skill upgrade must NOT close TowerMenu / deselect_entity")
check(#submitted == 1 and submitted[1].op == "TW_POWER" and submitted[1].arg == "stars_death", "1st TW_POWER submitted")
check(btn_stars.power_buttons[1].img == "power_rank_0001" and btn_stars.power_buttons[2].img == "power_rank_0002", "1st rank light lit immediately")
check(btn_stars.ufx.hidden == false and btn_stars.ufx.ts == 0, "upgrade sparkle ufx triggered")
check(btn_stars.click_disabled == false and btn_stars.disabled == false, "button stays enabled for 2nd consecutive click")

-- Vanilla TowerMenuButton:update runs before lockstep turn executes -> must NOT revert rank lights or disable prematurely
btn_stars:update(0.016)
check(btn_stars.power_buttons[1].img == "power_rank_0001" and btn_stars.click_disabled == false, "update preserves optimistic Lv.1 while in flight")

-- 2nd rapid click (still before lockstep executes! 650 - 200 = 450 >= 200)
btn_stars:on_click()
check(deselect_count == 0, "2nd consecutive skill upgrade keeps TowerMenu open")
check(#submitted == 2, "2nd TW_POWER submitted while 1st in flight")
check(btn_stars.power_buttons[2].img == "power_rank_0001" and btn_stars.power_buttons[3].img == "power_rank_0002", "2nd rank light lit")

-- 3rd rapid click (450 - 200 = 250 >= 200 -> reaches max level 3!)
btn_stars:on_click()
check(deselect_count == 0, "3rd (max) skill upgrade keeps TowerMenu open for manual exit or other skill")
check(#submitted == 3, "3rd TW_POWER submitted")
check(btn_stars.power_buttons[3].img == "power_rank_0001", "3rd rank light lit")
check(btn_stars.price_tag.hidden == true, "price tag hidden at max level")
check(btn_stars.halo == nil, "halo removed at max level")
check(btn_stars.click_disabled == true and btn_stars.disabled == false, "maxed skill is bright but click_disabled")

-- 4th click must be ignored
btn_stars:on_click()
check(#submitted == 3, "4th click on maxed skill ignored")

-- Other skill on same tower (cost 150) has only 50 optimistic gold left -> disabled cleanly
btn_tp:update(0.016)
check(btn_tp.disabled == true and btn_tp.click_disabled == true, "sibling skill reflects remaining optimistic gold (50 < 150)")
btn_tp:on_click()
check(#submitted == 3, "sibling skill blocked when remaining optimistic gold < cost")

-- === TEST 2: Lockstep executes all 3 TW_POWER commands -> consumes pending ops & refreshes tooltip ===
local tt_before = mock_gui.towertooltip.show_count
for i = 1, 3 do
    submitted[i].player = 1
    commands:enqueue(10 + i, submitted[i])
    commands:flush_tick(10 + i, mock_gui.game, nil)
    mock_store.player_gold = p1_gold
end
check(tower_ent.powers.stars_death.level == 3, "all 3 TW_POWER commands applied to sim power.level == 3")
check(p1_gold == 50, "exact gold deducted (650 - 600 = 50)")
check(actions._get_pending_power_delta(406, "stars_death") == 0, "all pending power ops consumed cleanly")
check(actions._get_pending_power_gold() == 0, "pending gold returned to 0")
check(mock_gui.towertooltip.show_count == tt_before + 3, "tooltip refreshed after each TW_POWER execution")

-- === TEST 3: Non-power actions (tw_sell) still close menu ===
local btn_sell = setmetatable({
    parent = mock_gui.towermenu,
    entity = tower_ent,
    item = { action = "tw_sell" },
    click_disabled = false,
    disable = function(self) self.click_disabled = true end,
}, { __index = TowerMenuButton })
btn_sell:on_click()
check(deselect_count == 1, "tw_sell still closes TowerMenu")

-- === TEST 4: Top-left New Enemy notification queue suppressed in sync/Co-op, intact in solo ===
check(cleared_noti_children == true, "existing hud_noti_queue children cleared when installing in sync mode")
mock_gui:queue_notification_icon("enemy_greenfin", false)
mock_gui.hud_noti_queue:add("enemy_redspine", true)
check(#qni_calls == 0 and #orig_nq_added == 0, "top-left notification icons completely suppressed in Co-op/sync")

sync_active = false
mp_active = false
mock_gui:queue_notification_icon("enemy_greenfin", false)
check(#qni_calls == 1 and #orig_nq_added == 1, "single-player notification queue unaffected when sync is inactive")

print(string.format("verify_batch1_tower_power_and_noti: %d passed, %d failed", pass, fail))
assert(fail == 0, "verify_batch1_tower_power_and_noti had " .. tostring(fail) .. " failures")
