-- Unit tests for:
--   1. P0 DESYNC click-leak guard: PickView:on_down whitelist passthrough & stuck drag reset
--   2. DragEntityView:on_exit + DragEntityView:update universal PC/Android drag self-heal
--   3. Android MousePointer blue-reticle suppression (preserving invalid-point red cross)
--   4. Android rounded-corner / cutout safe-area repositioning for FL 8.2.0 4-corner HUDs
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

local function approx(a, b, eps)
    return math.abs((a or 0) - (b or 0)) <= (eps or 1e-4)
end

-- Stub engine dependencies required by commands / hooks_gui_actions / hooks_gui_guards
package.loaded["hump.signal"] = { emit = function() end, register = function() end }
package.loaded["hump.vector-light"] = { dist = function() return 0 end }
package.loaded["sound_db"] = { queue = function() end }
package.loaded["utils"] = {}
package.loaded["path_db"] = {}
package.loaded["grid_db"] = {}
package.loaded["entity_db"] = { get_template = function() return nil end }
package.loaded["kr_mp.stage_flow"] = { is_victory_auto_ready = function() return false end }

local mock_os = "Windows"
local mock_safe_area = nil
local mock_mouse_x, mock_mouse_y = 999, 888
local mock_mouse_down_1 = false

love = {
    timer = { getTime = function() return 100.0 end },
    system = { getOS = function() return mock_os end },
    mouse = {
        getPosition = function() return mock_mouse_x, mock_mouse_y end,
        isDown = function(b) return b == 1 and mock_mouse_down_1 end,
        setVisible = function() end,
    },
    graphics = {
        getDimensions = function() return 2400, 1080 end,
    },
    window = {
        getSafeArea = function()
            if mock_safe_area then
                return mock_safe_area[1], mock_safe_area[2], mock_safe_area[3], mock_safe_area[4]
            end
            return nil
        end,
    },
}

-- FL 8.2.0 GUI mode constants (matching all/constants.lua)
IS_ANDROID = false
GUI_MODE_IDLE = "IDLE"
GUI_MODE_RALLY_TOWER = "RALLY_TOWER"
GUI_MODE_RALLY_HERO = "RALLY_HERO"
GUI_MODE_POWER_1 = "POWER_1"
GUI_MODE_POWER_2 = "POWER_2"
GUI_MODE_POWER_3 = "POWER_3"
GUI_MODE_POWER_A = "POWER_A"
GUI_MODE_POWER_S = "POWER_S"
GUI_MODE_TOWER_MENU = "TOWER_MENU"
GUI_MODE_SELECT_POINT = "SELECT_POINT"
GUI_MODE_CINEMATIC_LOCK = "CINEMATIC_LOCK"
GUI_MODE_DRAG_ENTITY = "DRAG_ENTITY"
GUI_MODE_DRAG_RALLY_TOWER = "DRAG_RALLY_TOWER"
GUI_MODE_SWAP_TOWER = "SWAP_TOWER"
KEYPRESS_RETURN = "return"
KEYPRESS_HERO_MAIN = "space"

-- Stub FL 8.2.0 GUI classes
local orig_pv_down_calls = {}
PickView = {
    rally_tower = function() return true end,
    rally_hero = function() return true end,
    rally_reinforcement = function() return true end,
    on_down = function(self, button, x, y)
        orig_pv_down_calls[#orig_pv_down_calls + 1] = { button = button, x = x, y = y, mode = _G._active_gui.mode }
        if button == 1 then
            local m = _G._active_gui.mode
            if m == GUI_MODE_RALLY_TOWER or m == GUI_MODE_RALLY_HERO
                or m == GUI_MODE_POWER_1 or m == GUI_MODE_POWER_2 or m == GUI_MODE_POWER_3
                or m == GUI_MODE_POWER_A or m == GUI_MODE_POWER_S then
                return true
            end
            -- Simulate vanilla game_gui.lua:10626-10633 local click-leak fallback!
            local e = _G._active_gui:entity_at_pos(x, y)
            if e and e.ui and e.ui.can_click then
                e.ui.clicked = true
            end
        end
        return true
    end,
    update = function() end,
}

TowerMenuButton = { on_click = function() end, on_enter = function() end, on_exit = function() end, update = function() end }
TowerMenu = { show = function() end, hide = function() end }
TowerMenuTooltip = { show = function() end }
TowerTooltip = { show = function() end }
InfoBar = { show = function() end, update_stats = function() end }
WaveFlag = { on_click = function() end, on_enter = function() end }
NextWaveButton = { on_click = function() end }
NotificationView = { show = function() end }
NotificationQueue = { add = function() end }

local drag_upd_orig_calls = 0
DragEntityView = {
    on_down = function(self) self.is_pressing = true end,
    on_up = function(self) self.is_pressing = false end,
    on_exit = function(self)
        -- Mirrors vanilla FL 8.2.0 game_gui.lua:3904-3907 (intentionally omits set_mode(IDLE))
        self:disable_drag_line()
        self.is_pressing = false
    end,
    update = function(self, dt)
        drag_upd_orig_calls = drag_upd_orig_calls + 1
    end,
}

local mp_super_upd_calls = 0
local mp_mouse_query_calls = 0
local active_timers = {}
local function fake_timer_after(delay, fn)
    local h = { count = 1, time = 0, limit = delay, after = fn }
    active_timers[#active_timers + 1] = h
    return h
end
local function fire_pending_timers(filter_limit)
    local list = active_timers
    active_timers = {}
    for i = 1, #list do
        local h = list[i]
        if filter_limit == nil or math.abs(h.limit - filter_limit) < 0.05 then
            if h.count > 0 then
                h.count = 0
                h.after(h.after)
            end
        else
            active_timers[#active_timers + 1] = h
        end
    end
end

MousePointer = {
    super = {
        update = function(self, dt)
            mp_super_upd_calls = mp_super_upd_calls + 1
            if self.children and self.children[1] then
                self.children[1].ts = (self.children[1].ts or 0) + (dt or 0)
            end
        end,
    },
    update_pointer = function(self, mode)
        if self.ignore_update then return end
        if self.timer then self.timer.count = 0; self.timer = nil end
        local ptr = self.pointers[mode]
        if not ptr then
            self.hidden = true
        else
            self:remove_children()
            self:add_child(ptr)
            self.hidden = false
        end
    end,
    show_cross = function(self)
        if self.ignore_update then return end
        if self.timer then
            self.timer.count = 0
            self.timer = nil
        else
            self.last_cursor = self.children[1]
        end
        self:remove_children()
        self:add_child(self.cross)
        self.cross.ts = 0
        self.hidden = false
        self.timer = fake_timer_after(0.4666666666666667, function()
            self:remove_children()
            if self.last_cursor then
                self:add_child(self.last_cursor)
                self.last_cursor = nil
                self.timer = nil
            else
                self.hidden = true
            end
        end)
        self.ignore_update = true
        fake_timer_after(0.1, function()
            self.ignore_update = false
        end)
    end,
    update = function(self, dt)
        if not self.hidden then
            mp_mouse_query_calls = mp_mouse_query_calls + 1
            local mx, my = self.window:get_mouse_position()
            self.pos.x, self.pos.y = self.window:screen_to_view(mx, my)
        end
        MousePointer.super.update(self, dt)
    end,
}

HudBottomView = {
    add_hero = function(self, hero_entity)
        self.hero_portraits = self.hero_portraits or {}
        self.hero_portraits[#self.hero_portraits + 1] = { hero = hero_entity }
        if #self.hero_portraits > 1 then
            self.powers.pos.x = 175
        else
            self.powers.pos.x = 105
        end
        return self.hero_portraits[#self.hero_portraits]
    end,
}

local actions = require("kr_mp.hooks_gui_actions")
local guards = require("kr_mp.hooks_gui_guards")

local submitted = {}
local sync_active = true
local mp_active = true
local wrapped = {}
local mock_hooks = {
    LOCAL_ID_BASE = 100000000,
    orig_pairs = pairs,
    local_entity_depth = 0,
    in_ui_info_query = 0,
    coop = {
        local_pid = 1,
        is_active = function() return mp_active end,
        can_control_hero = function() return true end,
        can_control_tower = function() return true end,
    },
    is_sync_active = function() return sync_active end,
    is_mp_active = function() return mp_active end,
    submit_command = function(_, cmd)
        submitted[#submitted + 1] = cmd
        return true
    end,
    wrap_once = function(tbl, key, tag, builder)
        if type(tbl) ~= "table" or type(tbl[key]) ~= "function" then return false end
        local k = tostring(tbl) .. ":" .. tostring(tag) .. ":" .. tostring(key)
        if wrapped[k] then return false end
        wrapped[k] = true
        tbl[key] = builder(tbl[key])
        return true
    end,
    wrap_local_ui = function() end,
}

local veznan_mod = {
    id = 8801,
    template_name = "mod_veznan_tower",
    clicks_to_destroy = 3,
    ui = { can_click = true, can_select = false, clicked = nil },
}
local mock_tower = {
    id = 402,
    tower = { type = "tower_archer" },
    ui = { can_click = true, can_select = true, clicked = nil },
}
local mock_entity_under_cursor = veznan_mod
local select_calls = {}
local deselect_calls = 0
local hide_rally_calls = 0
local drag_disable_calls = 0

local mock_gui = {
    mode = GUI_MODE_IDLE,
    selected_entity = nil,
    game = { store = { entities = { [8801] = veznan_mod, [402] = mock_tower } } },
    u2g = function(_, p) return p.x, p.y end,
    entity_at_pos = function() return mock_entity_under_cursor end,
    is_dragging = function(self)
        return self.mode == GUI_MODE_DRAG_ENTITY or self.mode == GUI_MODE_DRAG_RALLY_TOWER
    end,
    set_mode = function(self, m)
        self.mode = m or GUI_MODE_IDLE
        if self.mouse_pointer and self.mouse_pointer.update_pointer then
            self.mouse_pointer:update_pointer(m)
        end
    end,
    select_entity = function(self, e)
        select_calls[#select_calls + 1] = { e = e, mode = self.mode }
        if e and e.ui and not e.ui.can_select then return end
        self.selected_entity = e
    end,
    deselect_entity = function(self)
        deselect_calls = deselect_calls + 1
        self.selected_entity = nil
        self:set_mode()
    end,
    deselect_all = function(self) self:deselect_entity() end,
    hide_rally_range = function() hide_rally_calls = hide_rally_calls + 1 end,
    show_invalid_point_cross = function(self, x, y)
        self.mouse_pointer:show_cross()
    end,
    show_point_confirm = function() end,
    c_swap_tower = function() end,
    keypressed = function() end,
    queue_notification_icon = function() end,
    victory = function() end,
    restart_game = function() end,
    go_to_map = function() end,
    drag_view = {
        is_pressing = false,
        pressed_entity = nil,
        selected_entity = nil,
        disable_drag_line = function(self)
            drag_disable_calls = drag_disable_calls + 1
            if self.path_direction then self.path_direction.selected_entity = nil end
        end,
    },
    init = function(self, w, h, game_ref, opts)
        self.w = w
        self.h = h
        self.game = game_ref or self.game
        local letterbox = opts and opts.letterbox == true
        local sc = h / 768
        local sw, sh, ox, oy
        if letterbox then
            sw = 768 * (16 / 9)
            sh = 768
            ox = (w - sw * sc) / 2
            oy = 0
        else
            sw = w / sc
            sh = h / sc
            ox, oy = 0, 0
        end
        self.sw, self.sh, self.gui_scale = sw, sh, sc
        self.window = {
            origin = { x = ox, y = oy },
            scale = { x = sc, y = sc },
            get_mouse_position = function() return mock_mouse_x, mock_mouse_y end,
            screen_to_view = function(_, sx, sy) return sx, sy end,
        }
        self.hud_pause = { pos = { x = sw, y = -21 }, _original_pos_y = -21 }
        self.hud_counters = { pos = { x = 0, y = -22 }, _original_pos_y = -22 }
        self.hud_bottom = setmetatable({
            herobar = { pos = { x = 0, y = sh } },
            powers = { pos = { x = 105, y = sh } },
            next_wave = { pos = { x = sw + 6, y = sh } },
            hero_portraits = {},
        }, { __index = HudBottomView })
        if IS_ANDROID then
            self.android_r_button = { pos = { x = sw - 58, y = sh - 116 } }
            self.android_criket_z_button = { pos = { x = sw - 58, y = sh - 195 } }
        else
            self.android_r_button = nil
            self.android_criket_z_button = nil
        end
    end,
    resize = function(self, w, h)
        -- Simulates a viewport resize without reconstructing HUD views
        local sc = h / 768
        self.w, self.h = w, h
        self.sw, self.sh, self.gui_scale = w / sc, h / sc, sc
    end,
}
_G._active_gui = mock_gui

actions.install(mock_hooks, mock_gui)
guards.install(mock_hooks, mock_gui)

-- =============================================================================
-- 1. PickView:on_down non-IDLE click-leak guard + whitelist passthrough
-- =============================================================================
local function reset_click_test(mode, ent)
    submitted = {}
    orig_pv_down_calls = {}
    select_calls = {}
    deselect_calls = 0
    hide_rally_calls = 0
    drag_disable_calls = 0
    veznan_mod.ui.clicked = nil
    mock_tower.ui.clicked = nil
    mock_entity_under_cursor = ent or veznan_mod
    mock_gui.mode = mode
    mock_gui.selected_entity = nil
    mock_gui.drag_view.is_pressing = (mode == GUI_MODE_DRAG_ENTITY or mode == GUI_MODE_DRAG_RALLY_TOWER)
end

-- 1a. Stuck GUI_MODE_DRAG_ENTITY clicking mod_veznan_tower
reset_click_test(GUI_MODE_DRAG_ENTITY, veznan_mod)
PickView.on_down(PickView, 1, 200, 300)
check(veznan_mod.ui.clicked == nil, "DRAG_ENTITY: must NEVER mutate e.ui.clicked locally")
check(#orig_pv_down_calls == 0, "DRAG_ENTITY: must NOT fall through to orig PickView:on_down")
check(mock_gui.mode == GUI_MODE_IDLE, "DRAG_ENTITY: must auto-reset mode to GUI_MODE_IDLE")
check(mock_gui.drag_view.is_pressing == false, "DRAG_ENTITY: must clear drag_view.is_pressing")
check(#submitted == 1 and submitted[1].op == "CLICK_ENTITY" and submitted[1].id == 8801,
    "DRAG_ENTITY: must submit CLICK_ENTITY for mod_veznan_tower")

-- 1b. Stuck GUI_MODE_DRAG_RALLY_TOWER clicking mod_veznan_tower
reset_click_test(GUI_MODE_DRAG_RALLY_TOWER, veznan_mod)
PickView.on_down(PickView, 1, 200, 300)
check(veznan_mod.ui.clicked == nil, "DRAG_RALLY_TOWER: must NEVER mutate e.ui.clicked locally")
check(#orig_pv_down_calls == 0, "DRAG_RALLY_TOWER: must NOT fall through to orig PickView:on_down")
check(mock_gui.mode == GUI_MODE_IDLE, "DRAG_RALLY_TOWER: must auto-reset mode to GUI_MODE_IDLE")
check(hide_rally_calls == 1, "DRAG_RALLY_TOWER: must hide rally range circle on reset")
check(#submitted == 1 and submitted[1].op == "CLICK_ENTITY" and submitted[1].id == 8801,
    "DRAG_RALLY_TOWER: must submit CLICK_ENTITY for mod_veznan_tower")

-- 1c. GUI_MODE_CINEMATIC_LOCK clicking mod_veznan_tower
reset_click_test(GUI_MODE_CINEMATIC_LOCK, veznan_mod)
PickView.on_down(PickView, 1, 200, 300)
check(veznan_mod.ui.clicked == nil, "CINEMATIC_LOCK: must NEVER mutate e.ui.clicked locally")
check(#orig_pv_down_calls == 0, "CINEMATIC_LOCK: must NOT fall through to orig PickView:on_down")
check(#submitted == 1 and submitted[1].op == "CLICK_ENTITY" and submitted[1].id == 8801,
    "CINEMATIC_LOCK: must submit CLICK_ENTITY for mod_veznan_tower")

-- 1d. GUI_MODE_TOWER_MENU (also falls through in vanilla!) must NOT leak e.ui.clicked
reset_click_test(GUI_MODE_TOWER_MENU, veznan_mod)
PickView.on_down(PickView, 1, 200, 300)
check(veznan_mod.ui.clicked == nil, "TOWER_MENU: must NEVER mutate e.ui.clicked locally")
check(#orig_pv_down_calls == 0, "TOWER_MENU: must NOT fall through to orig PickView:on_down")
check(#submitted == 1 and submitted[1].op == "CLICK_ENTITY" and submitted[1].id == 8801,
    "TOWER_MENU: must submit CLICK_ENTITY")

-- 1e. GUI_MODE_SWAP_TOWER preserves swap mode into select_entity and never leaks e.ui.clicked
reset_click_test(GUI_MODE_SWAP_TOWER, mock_tower)
PickView.on_down(PickView, 1, 200, 300)
check(mock_tower.ui.clicked == nil, "SWAP_TOWER: must NEVER mutate e.ui.clicked locally")
check(#orig_pv_down_calls == 0, "SWAP_TOWER: must NOT call orig PickView:on_down")
check(#select_calls == 1 and select_calls[1].mode == GUI_MODE_SWAP_TOWER,
    "SWAP_TOWER: select_entity must see GUI_MODE_SWAP_TOWER so c_swap_tower triggers")

-- 1f. GUI_MODE_SELECT_POINT with missing selected_entity never falls through to orig_pv_down
reset_click_test(GUI_MODE_SELECT_POINT, veznan_mod)
PickView.on_down(PickView, 1, 200, 300)
check(#orig_pv_down_calls == 0 and deselect_calls == 1,
    "SELECT_POINT without entity: safely deselects instead of falling through")

-- 1g. Whitelisted modes pass through cleanly to orig PickView:on_down
local whitelist_modes = {
    GUI_MODE_RALLY_TOWER, GUI_MODE_RALLY_HERO,
    GUI_MODE_POWER_1, GUI_MODE_POWER_2, GUI_MODE_POWER_3,
    GUI_MODE_POWER_A, GUI_MODE_POWER_S,
}
for _, wm in ipairs(whitelist_modes) do
    reset_click_test(wm, veznan_mod)
    PickView.on_down(PickView, 1, 150, 250)
    check(#orig_pv_down_calls == 1 and veznan_mod.ui.clicked == nil,
        "Whitelist mode " .. tostring(wm) .. ": passes through cleanly without mutating e.ui.clicked")
end

-- 1h. Right-click passes through
reset_click_test(GUI_MODE_IDLE, veznan_mod)
PickView.on_down(PickView, 2, 150, 250)
check(#orig_pv_down_calls == 1, "Right click (button=2) passes through to orig_pv_down")

-- =============================================================================
-- 2. DragEntityView:on_exit + DragEntityView:update universal self-heal
-- =============================================================================
IS_ANDROID = true
mock_os = "Android"

-- 2a. Android DragEntityView:on_exit resets GUI_MODE_DRAG_ENTITY -> GUI_MODE_IDLE
local dv = setmetatable({
    is_pressing = true,
    pressed_entity = mock_tower,
    selected_entity = mock_tower,
    path_direction = { selected_entity = mock_tower },
    disable_drag_line = function(self)
        drag_disable_calls = drag_disable_calls + 1
        self.path_direction.selected_entity = nil
    end,
}, { __index = DragEntityView })

mock_gui.mode = GUI_MODE_DRAG_ENTITY
drag_disable_calls = 0
dv:on_exit()
check(mock_gui.mode == GUI_MODE_IDLE, "Android DragEntityView:on_exit resets DRAG_ENTITY -> IDLE")
check(dv.is_pressing == false and dv.pressed_entity == nil and dv.selected_entity == nil,
    "Android DragEntityView:on_exit clears drag fields")
check(dv.path_direction.selected_entity == nil and drag_disable_calls >= 1,
    "Android DragEntityView:on_exit disables drag line")

-- 2b. Android DragEntityView:on_exit resets GUI_MODE_DRAG_RALLY_TOWER + hides rally range
mock_gui.mode = GUI_MODE_DRAG_RALLY_TOWER
dv.is_pressing = true
hide_rally_calls = 0
dv:on_exit()
check(mock_gui.mode == GUI_MODE_IDLE and hide_rally_calls == 1,
    "Android DragEntityView:on_exit resets DRAG_RALLY_TOWER -> IDLE & hides rally range")

-- 2c. DragEntityView:on_exit does NOT clobber non-drag modes (e.g. GUI_MODE_RALLY_HERO)
mock_gui.mode = GUI_MODE_RALLY_HERO
dv:on_exit()
check(mock_gui.mode == GUI_MODE_RALLY_HERO, "DragEntityView:on_exit preserves non-drag GUI_MODE_RALLY_HERO")

-- 2d. DragEntityView:update self-heals stuck drag mode when not pressing (Android AND PC!)
for _, is_and in ipairs({ true, false }) do
    IS_ANDROID = is_and
    mock_os = is_and and "Android" or "Windows"
    mock_mouse_down_1 = true -- even if mouse button 1 appears down, not is_pressing + is_dragging must reset
    dv.is_pressing = false
    dv.selected_entity = mock_tower
    mock_gui.mode = GUI_MODE_DRAG_ENTITY
    drag_upd_orig_calls = 0
    dv:update(0.016)
    check(mock_gui.mode == GUI_MODE_IDLE and dv.selected_entity == nil and drag_upd_orig_calls == 0,
        "DragEntityView:update self-heals stuck drag when not pressing (IS_ANDROID=" .. tostring(is_and) .. ")")
end

-- 2e. Active valid drag still executes original DragEntityView:update
IS_ANDROID = true
mock_os = "Android"
dv.is_pressing = true
dv.pressed_entity = mock_tower
dv.selected_entity = mock_tower
mock_gui.mode = GUI_MODE_DRAG_ENTITY
drag_upd_orig_calls = 0
dv:update(0.016)
check(mock_gui.mode == GUI_MODE_DRAG_ENTITY and drag_upd_orig_calls == 1,
    "Active drag (is_pressing=true) continues normally in DragEntityView:update")

-- =============================================================================
-- 3. Android MousePointer blue-reticle suppression + red-cross preservation
-- =============================================================================
local function make_mouse_pointer()
    local cross_view = { name = "cross", ts = 0 }
    local rally_view = { name = "rally_blue_dot" }
    local p1_view = { name = "power_1_reticle" }
    local mp = setmetatable({
        pos = { x = 10, y = 20 },
        hidden = true,
        children = {},
        cross = cross_view,
        pointers = {
            [GUI_MODE_RALLY_HERO] = rally_view,
            [GUI_MODE_RALLY_TOWER] = rally_view,
            [GUI_MODE_POWER_1] = p1_view,
        },
        window = {
            get_mouse_position = function() return mock_mouse_x, mock_mouse_y end,
            screen_to_view = function(_, sx, sy) return sx, sy end,
        },
        remove_children = function(self) self.children = {} end,
        add_child = function(self, c) self.children[#self.children + 1] = c end,
    }, { __index = MousePointer })
    return mp, cross_view, rally_view
end

-- 3a. Android suppresses blue target dot on hero select / skill select (singleplayer AND co-op)
IS_ANDROID = true
mock_os = "Android"
sync_active = false
mp_active = false
local mp, cross_view, rally_view = make_mouse_pointer()
mock_gui.mouse_pointer = mp
active_timers = {}

mp:update_pointer(GUI_MODE_RALLY_HERO)
check(mp.hidden == true and #mp.children == 0 and mp.last_cursor == nil,
    "Android SP: update_pointer(RALLY_HERO) keeps MousePointer hidden with no blue dot")

sync_active = true
mp_active = true
mp:update_pointer(GUI_MODE_POWER_1)
check(mp.hidden == true and #mp.children == 0 and mp.last_cursor == nil,
    "Android MP: update_pointer(POWER_1) keeps MousePointer hidden")

-- 3b. Android invalid-point red cross anchors at tapped (x, y), animates without mouse override, then hides cleanly
mock_mouse_x, mock_mouse_y = 999, 888
mp_super_upd_calls = 0
mp_mouse_query_calls = 0
mock_gui:show_invalid_point_cross(320, 240)
check(mp.hidden == false, "Android: show_invalid_point_cross displays red cross")
check(mp.pos.x == 320 and mp.pos.y == 240, "Android: red cross anchored at tapped (320, 240)")
check(mp.children[1] == cross_view and mp.last_cursor == nil, "Android: cross shown with last_cursor == nil")

-- Deselect during 0.1s ignore_update window must NOT cancel the red cross prematurely
mp:update_pointer(nil)
check(mp.hidden == false and mp.children[1] == cross_view,
    "Android: update_pointer during ignore_update preserves red cross")

-- Update during red cross display advances animation without moving pos to mouse (999, 888)
mp:update(0.05)
check(mp.pos.x == 320 and mp.pos.y == 240, "Android: MousePointer:update does NOT overwrite cross pos from mouse")
check(mp_mouse_query_calls == 0, "Android: MousePointer:update skips get_mouse_position during cross")
check(mp_super_upd_calls == 1 and approx(cross_view.ts, 0.05),
    "Android: MousePointer:update still advances cross animation via super.update")

-- Fire 0.1s ignore_update timer, then 0.467s cross expiry timer
fire_pending_timers(0.1)
check(mp.ignore_update == false, "Android: ignore_update clears after 0.1s")
fire_pending_timers(0.4666666666666667)
check(mp.hidden == true and #mp.children == 0 and mp.last_cursor == nil and mp.timer == nil,
    "Android: after 0.47s red cross cleanly returns to hidden=true without restoring blue dot")

-- Subsequent update keeps hidden=true and never queries mouse
mp:update(0.016)
check(mp.hidden == true and mp_mouse_query_calls == 0, "Android: post-cross update keeps hidden=true")

-- 3c. PC (non-Android) MousePointer behavior remains completely unchanged
IS_ANDROID = false
mock_os = "Windows"
mp_mouse_query_calls = 0
mp:update_pointer(GUI_MODE_RALLY_HERO)
check(mp.hidden == false and mp.children[1] == rally_view,
    "PC: update_pointer(RALLY_HERO) shows rally reticle normally")
mock_mouse_x, mock_mouse_y = 512, 384
mp:update(0.016)
check(mp_mouse_query_calls == 1 and mp.pos.x == 512 and mp.pos.y == 384,
    "PC: MousePointer:update tracks mouse cursor normally")

-- =============================================================================
-- 4. Android rounded-corner / cutout safe-area HUD adjustment
-- =============================================================================
-- 4a. Android 2400x1080 widescreen (rounded corners, no OS cutout reported)
IS_ANDROID = true
mock_os = "Android"
mock_safe_area = nil
mock_gui:init(2400, 1080, mock_gui.game)

local sc_2400 = 1080 / 768
local gsw_2400 = 2400 / sc_2400
local exp_eff_x = 48 / sc_2400 -- ui_sprites.get_safe_insets wide floor: 48px
local exp_eff_y = 18 / sc_2400 -- ui_sprites.get_safe_insets wide floor: 18px

check(mock_gui.window.origin.x == 0 and mock_gui.window.origin.y == 0,
    "Android 2400x1080: window.origin untouched (u2g/g2u safe)")
check(mock_gui.hud_pause.pos.x <= mock_gui.sw - 34,
    "Android 2400x1080: hud_pause.pos.x <= gui.sw - 34 (got " .. tostring(mock_gui.hud_pause.pos.x) .. ")")
check(mock_gui.hud_pause.pos.y >= -9,
    "Android 2400x1080: hud_pause.pos.y >= -9 (got " .. tostring(mock_gui.hud_pause.pos.y) .. ")")
check(mock_gui.hud_pause._original_pos_y == nil,
    "Android 2400x1080: hud_pause._original_pos_y cleared for tween baseline")
check(approx(mock_gui.hud_counters.pos.x, exp_eff_x) and approx(mock_gui.hud_counters.pos.y, -22 + exp_eff_y),
    "Android 2400x1080: hud_counters shifted into top-left safe area")
check(mock_gui.hud_counters._original_pos_y == nil,
    "Android 2400x1080: hud_counters._original_pos_y cleared")
check(approx(mock_gui.hud_bottom.herobar.pos.x, exp_eff_x) and approx(mock_gui.hud_bottom.herobar.pos.y, 768 - exp_eff_y),
    "Android 2400x1080: herobar shifted into bottom-left safe area")
check(approx(mock_gui.hud_bottom.powers.pos.x, 105 + exp_eff_x) and approx(mock_gui.hud_bottom.powers.pos.y, 768 - exp_eff_y),
    "Android 2400x1080: powers shifted with eff_l & eff_b")
check(approx(mock_gui.hud_bottom.next_wave.pos.x, gsw_2400 + 6 - exp_eff_x)
    and approx(mock_gui.hud_bottom.next_wave.pos.y, 768 - exp_eff_y),
    "Android 2400x1080: next_wave shifted into bottom-right safe area")
check(approx(mock_gui.android_r_button.pos.x, gsw_2400 - 58 - exp_eff_x)
    and approx(mock_gui.android_r_button.pos.y, 768 - 116 - exp_eff_y),
    "Android 2400x1080: android_r_button shifted into safe area")
check(approx(mock_gui.android_criket_z_button.pos.x, gsw_2400 - 58 - exp_eff_x)
    and approx(mock_gui.android_criket_z_button.pos.y, 768 - 195 - exp_eff_y),
    "Android 2400x1080: android_criket_z_button shifted into safe area")

-- 4b. HudBottomView:add_hero keeps powers.pos.x offset for 1P & 2P heroes
mock_gui.hud_bottom:add_hero({ id = 101 })
check(approx(mock_gui.hud_bottom.powers.pos.x, 105 + exp_eff_x),
    "Android add_hero (1 hero): powers.pos.x preserves eff_l (105 + eff_l)")
mock_gui.hud_bottom:add_hero({ id = 102 })
check(approx(mock_gui.hud_bottom.powers.pos.x, 175 + exp_eff_x),
    "Android add_hero (2 heroes): powers.pos.x preserves eff_l (175 + eff_l)")

-- 4c. Strict idempotency across repeated apply / resize calls (no offset compounding!)
local px_before, py_before = mock_gui.hud_pause.pos.x, mock_gui.hud_pause.pos.y
local cx_before = mock_gui.hud_counters.pos.x
local hx_before = mock_gui.hud_bottom.herobar.pos.x
local pwx_before = mock_gui.hud_bottom.powers.pos.x
local nwx_before = mock_gui.hud_bottom.next_wave.pos.x
local rx_before = mock_gui.android_r_button.pos.x

guards.apply_android_hud_safe_area(mock_gui)
mock_gui:resize(2400, 1080)
guards.apply_android_hud_safe_area(mock_gui)

check(approx(mock_gui.hud_pause.pos.x, px_before) and approx(mock_gui.hud_pause.pos.y, py_before),
    "Idempotency: hud_pause does not compound across repeated calls/resize")
check(approx(mock_gui.hud_counters.pos.x, cx_before) and approx(mock_gui.hud_bottom.herobar.pos.x, hx_before),
    "Idempotency: hud_counters & herobar do not compound")
check(approx(mock_gui.hud_bottom.powers.pos.x, pwx_before) and approx(mock_gui.hud_bottom.next_wave.pos.x, nwx_before)
    and approx(mock_gui.android_r_button.pos.x, rx_before),
    "Idempotency: powers, next_wave, android_r_button do not compound")

-- 4d. Punch-hole camera cutout via love.window.getSafeArea() (96px left cutout)
mock_safe_area = { 96, 0, 2304, 1080 }
mock_gui:init(2400, 1080, mock_gui.game)
check(approx(mock_gui.hud_counters.pos.x, 96 / sc_2400)
    and approx(mock_gui.hud_bottom.herobar.pos.x, 96 / sc_2400),
    "Android cutout: left HUDs clear 96px punch-hole camera")

-- 4e. Letterboxed Android (widescreen disabled -> 240px black bars each side absorb horizontal insets)
mock_safe_area = nil
mock_gui:init(2400, 1080, mock_gui.game, { letterbox = true })
check(approx(mock_gui.hud_counters.pos.x, 0) and approx(mock_gui.hud_bottom.herobar.pos.x, 0),
    "Android letterboxed: existing black bars absorb horizontal safe inset (eff_l == 0)")
check(approx(mock_gui.hud_bottom.next_wave.pos.x, mock_gui.sw + 6),
    "Android letterboxed: existing right black bar absorbs eff_r (eff_r == 0)")
check(approx(mock_gui.hud_pause.pos.x, mock_gui.sw - 34),
    "Android letterboxed: hud_pause still keeps 34px corner floor")

-- 4f. PC (non-Android) 1920x1080: ZERO change to any HUD control!
IS_ANDROID = false
mock_os = "Windows"
mock_gui:init(1920, 1080, mock_gui.game)
check(approx(mock_gui.hud_pause.pos.x, mock_gui.sw) and approx(mock_gui.hud_pause.pos.y, -21),
    "PC: hud_pause completely unchanged")
check(mock_gui.hud_pause._original_pos_y == -21, "PC: hud_pause._original_pos_y untouched")
check(approx(mock_gui.hud_counters.pos.x, 0) and approx(mock_gui.hud_counters.pos.y, -22),
    "PC: hud_counters completely unchanged")
check(approx(mock_gui.hud_bottom.herobar.pos.x, 0) and approx(mock_gui.hud_bottom.herobar.pos.y, 768),
    "PC: herobar completely unchanged")
check(approx(mock_gui.hud_bottom.powers.pos.x, 105) and approx(mock_gui.hud_bottom.next_wave.pos.x, mock_gui.sw + 6),
    "PC: powers & next_wave completely unchanged")
mock_gui.hud_bottom:add_hero({ id = 201 })
mock_gui.hud_bottom:add_hero({ id = 202 })
check(approx(mock_gui.hud_bottom.powers.pos.x, 175), "PC add_hero: powers.pos.x stays exact 175")

print(string.format("verify_android_ux_and_click_guard: %d passed, %d failed", pass, fail))
if fail > 0 then os.exit(1) end
