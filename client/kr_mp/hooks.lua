-- KR-MP Runtime Hook Coordinator for Kingdom Rush FL 8.2.0
-- Zero modification to original exe; attaches cleanly at runtime via UH.lua.
-- Submodules:
--   hooks_determinism.lua : PRNG/pairs/SSO/entity_db/storage/comic determinism
--   hooks_sim.lua         : simulation & game lifecycle, 60Hz lockstep, main_script isolation
--   hooks_gui_actions.lua : combat/tower/hero/reinf/power/wave/hotkey interception
--   hooks_gui_guards.lua  : UI-to-sim leak guards, PauseView/DragEntityView safety
local prng = require("kr_mp.prng")
local commands = require("kr_mp.commands")
local cross_arch = require("kr_mp.hooks_cross_arch")

local LOCAL_ID_BASE = 100000000
local LOCAL_UI_TEMPLATES = {
    clickable_hover_circle_controller = true,
    clickable_hover_circle = true,
    tower_ghost_hover_controller = true,
    tower_ghost_hover = true,
    entity_marker_controller = true,
    controller_path_direction = true,
    decal_path_hero_movement = true,
    path_marching_ants_controller = true,
    decal_path_marching_ant = true,
    royal_archers_decal_preview_controller = true,
    decal_tower_arcane_wizard_empowerment_preview = true,
    decal_crossbow_eagle_preview = true,
    decal_tower_wizard_empowerment_preview = true,
    decal_archers_skill_b_preview = true,
    decal_balloon_eagle_preview = true,
}

local VISUAL_SYSTEMS = {
    particle_system = true,
    sound_events = true,
    texts = true,
    seen_tracker = true,
    performance_monitor = true,
}

local orig_pairs = pairs
local orig_next = next
local orig_coroutine_create = coroutine.create
local wrapped_registry = setmetatable({}, { __mode = "k" })
local wrapped_fn_tags = setmetatable({}, { __mode = "k" })

local hooks = {
    LOCAL_ID_BASE = LOCAL_ID_BASE,
    VISUAL_SYSTEMS = VISUAL_SYSTEMS,
    FL_UTILS_MODULES = cross_arch.FL_UTILS_MODULES,
    is_possession_context = cross_arch.is_possession_context,
    orig_pairs = orig_pairs,
    orig_next = orig_next,
    orig_coroutine_create = orig_coroutine_create,

    boot = nil,
    replay = nil,
    overlay = nil,
    coop = nil,
    lockstep = nil,
    installed_core = false,
    installed_game = false,
    installed_gui = false,
    _hooked_game = nil,
    _hooked_gui = nil,
    active_store = nil,
    sso_ref = nil,
    sso_mutation_gen = 0,
    sso_list_gen = {
        alive_enemies = 0,
        graveyards = 0,
        modifiers = 0,
        towers = 0,
    },
    entity_ids = {},
    entity_id_set = {},
    entity_pos = {},
    entity_tombstones = 0,
    co_seq = setmetatable({}, { __mode = "k" }),
    co_counter = 0,
    sim_exec_depth = 0,
    local_entity_depth = 0,
    local_entity_id = LOCAL_ID_BASE,
    in_ui_info_query = 0,
    _ui_info_restores = nil,
    _in_det_pairs = false,
    perf_ref = nil,
    _runtime_refreshers = {},
    _runtime_refresher_map = {},
}

function hooks.deep_clone_raw(v)
    if type(v) ~= "table" then return v end
    local out = {}
    for k, val in orig_pairs(v) do
        out[k] = hooks.deep_clone_raw(val)
    end
    return out
end

function hooks:register_runtime_refresher(name, fn)
    if type(name) ~= "string" or type(fn) ~= "function" then return end
    if not self._runtime_refresher_map[name] then
        self._runtime_refreshers[#self._runtime_refreshers + 1] = name
    end
    self._runtime_refresher_map[name] = fn
end

function hooks:refresh_runtime_hooks()
    local list = self._runtime_refreshers
    local map = self._runtime_refresher_map
    for i = 1, #list do
        local fn = map[list[i]]
        if fn then fn(self) end
    end
end

function hooks.is_local_template(t)
    local name = (type(t) == "string") and t or (type(t) == "table" and t.template_name) or ""
    if LOCAL_UI_TEMPLATES[name] then return true end
    if name:sub(1, 20) == "decal_entity_marker_" then return true end
    if name:sub(1, 6) == "decal_" and name:find("_preview", 1, true) then return true end
    if name:find("decal_preview_controller", 1, true) then return true end
    if name:find("path_direction", 1, true) then return true end
    if name:find("clickable_hover", 1, true) then return true end
    if name:find("tower_ghost_hover", 1, true) then return true end
    return false
end

-- Combat / simulation-bearing particle_system emitters (e.g. ps_nine_tailed_fox_underground_trail,
-- ps_missile_tank, ps_murglun_ultimate) must stay in simulation PRNG & state_hash, never visual isolation.
function hooks.is_combat_particle_entity(e)
    if not e then return false end
    return (e.enemy or e.soldier or e.hero or e.tower
        or e.bullet or e.modifier or e.health or e.aura
        or e.motion or e.nav_path or e.spawner
        or e.dps or e.hps or e.attacks or e.ranged or e.melee
        or e.timed_attacks or e.powers
        or e.damage_min ~= nil or e.damage_max ~= nil
        or e.damage_type ~= nil or e.damage_radius ~= nil) and true or false
end

-- Entities whose main_script must NEVER enter FL 8.2.0's swap-remove simulation main_script array:
-- 1) pure local UI controllers/markers (_kr_mp_local / LOCAL_ID_BASE), and
-- 2) pure visual particle_system emitters (with zero combat/gameplay components) that expire at render FPS.
function hooks.is_isolated_main_script_entity(e)
    if not e then return false end
    if e._kr_mp_local then return true end
    if type(e.id) == "number" and e.id >= LOCAL_ID_BASE then return true end
    if hooks.is_local_template(e) then return true end
    if e.particle_system and not hooks.is_combat_particle_entity(e) then
        return true
    end
    return false
end

-- Self-healing idempotent hook registration backed by weak-keyed tables (zero `_kr_mp_*_wrapped` pollution).
-- Tracks active wrapper chains on function identities so if external FL 8.2.0 code (e.g. hero_enhance_mod:restore_runtime_originals)
-- overwrites tbl[key] back to an unwrapped function, subsequent wrap_once calls automatically detect the clobber and re-wrap cleanly.
function hooks.wrap_once(tbl, key, tag, builder)
    if type(tbl) ~= "table" then return false end
    local orig = tbl[key]
    if type(orig) ~= "function" then return false end
    local reg_key = tostring(tag or "default") .. ":" .. tostring(key)
    local orig_tags = wrapped_fn_tags[orig]
    if orig_tags and orig_tags[reg_key] then
        return false
    end
    local rec = wrapped_registry[tbl]
    if not rec then
        rec = {}
        wrapped_registry[tbl] = rec
    end
    if rec[reg_key] == orig then
        return false
    end
    local wrapped = builder(orig)
    if type(wrapped) == "function" then
        local new_tags = { [reg_key] = true }
        if orig_tags then
            for k in orig_pairs(orig_tags) do
                new_tags[k] = true
            end
        end
        wrapped_fn_tags[wrapped] = new_tags
        rec[reg_key] = wrapped
        tbl[key] = wrapped
    else
        rec[reg_key] = orig
    end
    return true
end

-- Wrap a pure-UI method so any temporary entities or random calls stay in local ID + visual PRNG isolation.
function hooks.wrap_local_ui(tbl, method_name)
    return hooks.wrap_once(tbl, method_name, "local_ui", function(orig_fn)
        return function(...)
            hooks.local_entity_depth = hooks.local_entity_depth + 1
            prng:enter_visual()
            local ok_u, r1, r2, r3 = pcall(orig_fn, ...)
            prng:exit_visual()
            hooks.local_entity_depth = hooks.local_entity_depth - 1
            if not ok_u then error(r1) end
            return r1, r2, r3
        end
    end)
end

function hooks:reset_entity_ids(entities)
    local out = {}
    local set = {}
    local pos = {}
    if type(entities) == "table" then
        local n = 0
        for id in self.orig_pairs(entities) do
            if type(id) == "number" and id == id and not set[id] then
                set[id] = true
                n = n + 1
                out[n] = id
            end
        end
        if n > 1 then
            table.sort(out)
        end
        for i = 1, n do
            pos[out[i]] = i
        end
    end
    self.entity_ids = out
    self.entity_id_set = set
    self.entity_pos = pos
    self.entity_tombstones = 0
end

function hooks:add_entity_id(id)
    if type(id) ~= "number" or id ~= id then return end
    local set = self.entity_id_set
    if not set then
        set = {}
        self.entity_id_set = set
    end
    if set[id] then return end
    set[id] = true
    local ids = self.entity_ids
    local pos = self.entity_pos
    if not pos then
        pos = {}
        self.entity_pos = pos
    end
    local n = #ids
    if n == 0 or ids[n] < id then
        local idx = n + 1
        ids[idx] = id
        pos[id] = idx
        return
    end
    local i = n
    while i > 0 and ids[i] > id do
        local moved = ids[i]
        ids[i + 1] = moved
        pos[moved] = i + 1
        i = i - 1
    end
    ids[i + 1] = id
    pos[id] = i + 1
end

function hooks:compact_entity_ids(entities)
    local ids = self.entity_ids
    local set = self.entity_id_set
    local pos = self.entity_pos
    if not set then set = {}; self.entity_id_set = set end
    if not pos then pos = {}; self.entity_pos = pos end
    local n = #ids
    local j = 0
    local prev = nil
    for i = 1, n do
        local id = ids[i]
        if id ~= prev and entities[id] ~= nil then
            j = j + 1
            if j ~= i then
                ids[j] = id
            end
            set[id] = true
            pos[id] = j
            prev = id
        elseif id ~= prev then
            set[id] = nil
            pos[id] = nil
        end
    end
    for i = j + 1, n do
        ids[i] = nil
    end
    self.entity_tombstones = 0
end

-- Zero-allocation stateless iterator for pairs(store.entities) in canonical ascending e.id order.
local function next_entity_sorted(entities, prev_id)
    local ids = hooks.entity_ids
    local n = #ids
    local idx
    if prev_id == nil then
        idx = 1
    else
        local pos = hooks.entity_pos
        local p = pos and pos[prev_id]
        if p and ids[p] == prev_id then
            idx = p + 1
        else
            -- Fallback binary search for first id > prev_id (guards against mid-iteration compact/reorder)
            local lo, hi = 1, n + 1
            while lo < hi do
                local mid = math.floor((lo + hi) * 0.5)
                if ids[mid] <= prev_id then
                    lo = mid + 1
                else
                    hi = mid
                end
            end
            idx = lo
        end
    end
    while idx <= n do
        local id = ids[idx]
        local e = entities[id]
        if e ~= nil then
            return id, e
        end
        idx = idx + 1
    end
    return nil
end

function hooks:iter_entities(entities)
    return next_entity_sorted, entities, nil
end

function hooks:is_mp_active()
    return self.coop ~= nil and self.coop:is_active()
end

function hooks:is_sync_active()
    return self:is_mp_active() or (self.replay ~= nil and self.replay:is_active())
end

function hooks:submit_command(cmd)
    if self:is_mp_active() and self.lockstep then
        return self.lockstep:queue_local_command(cmd)
    elseif self.replay then
        return self.replay:record_command(cmd)
    end
    return false
end

local hooks_determinism = require("kr_mp.hooks_determinism")
local hooks_sim = require("kr_mp.hooks_sim")
local hooks_gui_actions = require("kr_mp.hooks_gui_actions")
local hooks_gui_guards = require("kr_mp.hooks_gui_guards")

function hooks:install_global_determinism()
    hooks_determinism.install(self)
end

function hooks:install_simulation_hooks()
    hooks_sim.install_simulation(self)
end

function hooks:install_game_hooks(g)
    if not g or self._hooked_game == g then return end
    hooks_sim.install_game(self, g)
    self._hooked_game = g
end

function hooks:install_gui_hooks(gui)
    gui = gui or (game and game.game_gui) or package.loaded["game_gui"]
    if not gui or not PickView or not TowerMenuButton then return end
    if self._hooked_gui == gui then return end
    self._hooked_gui = gui
    self.installed_gui = true

    hooks_gui_actions.install(self, gui)
    hooks_gui_guards.install(self, gui)
    self.boot:log("GUI command hooks installed successfully.")
end

function hooks:ensure_game_and_gui_hooks()
    if game and self._hooked_game ~= game then
        self:install_game_hooks(game)
    end
    local gui = (game and game.game_gui) or package.loaded["game_gui"]
    if gui and self._hooked_gui ~= gui then
        self:install_gui_hooks(gui)
    end
end

function hooks:on_update(dt)
    if main and main.handler then
        local ai = main.handler.active_item and main.handler.active_item.item_name or "nil"
        local qi = main.handler.queued_item and main.handler.queued_item.item_name or "nil"
        local key = ai .. "->" .. qi
        if key ~= self._last_screen_key then
            self._last_screen_key = key
            self.boot:log("DIRECTOR state: active=%s queued=%s", ai, qi)
        end
    end
    if self.coop and self.coop.try_launch_pending then
        self.coop:try_launch_pending()
    end
    local cur_gui = (game and game.game_gui) or package.loaded["game_gui"]
    if (game and self._hooked_game ~= game) or (cur_gui and self._hooked_gui ~= cur_gui) then
        self:ensure_game_and_gui_hooks()
    end
    if self.replay and self.replay.on_frame_update then
        self.replay:on_frame_update()
    end
    if not self:is_sync_active() then
        if cross_arch.is_det_trig_active() then
            cross_arch.set_det_trig_active(false)
        end
        if hooks_sim.restore_combat_gc then
            hooks_sim.restore_combat_gc()
        end
    end
end

function hooks:init(boot, replay, overlay, coop, lockstep)
    if self.installed_core then return end
    self.installed_core = true
    self.boot = boot
    self.replay = replay
    self.overlay = overlay
    self.coop = coop
    self.lockstep = lockstep
    if coop then
        coop._raw_pairs = self.orig_pairs
    end
    commands:set_mp(coop, lockstep)

    prng:install()
    self:install_global_determinism()
    self:install_simulation_hooks()
end

return hooks
