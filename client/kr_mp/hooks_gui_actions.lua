-- KR-MP GUI Action Interception Hooks
-- Converts local combat inputs (powers, rally points, reinforcement drag, tower actions,
-- map pings, clickable props, wave calls, hotkeys) into deterministic lockstep commands.
local commands = require("kr_mp.commands")
local prng = require("kr_mp.prng")
local coop_hud = require("kr_mp.coop_hud")

local M = {}

-- Purely local UI optimistic queue for continuous tower skill upgrades in lockstep.
-- Never mutates simulation entity/power/store state; reconciled automatically when TW_POWER executes.
local pending_power_ops = {}

local function now_sec()
    return (love and love.timer and love.timer.getTime and love.timer.getTime()) or os.clock()
end

local function prune_pending_powers(now)
    now = now or now_sec()
    local w = 0
    for i = 1, #pending_power_ops do
        local op = pending_power_ops[i]
        if op and now <= op.expire_ts then w = w + 1; pending_power_ops[w] = op end
    end
    for i = w + 1, #pending_power_ops do pending_power_ops[i] = nil end
end

local function get_pending_power_delta(entity_id, arg)
    local cnt = 0
    for i = 1, #pending_power_ops do
        local op = pending_power_ops[i]
        if op and op.entity_id == entity_id and op.arg == arg then cnt = cnt + 1 end
    end
    return cnt
end

local function get_pending_power_gold()
    local sum = 0
    for i = 1, #pending_power_ops do
        local op = pending_power_ops[i]
        if op then sum = sum + (op.cost or 0) end
    end
    return sum
end

local function consume_pending_power(entity_id, arg)
    for i = 1, #pending_power_ops do
        local op = pending_power_ops[i]
        if op and op.entity_id == entity_id and op.arg == arg then
            table.remove(pending_power_ops, i)
            return true
        end
    end
    return false
end

local function clear_pending_powers()
    for i = #pending_power_ops, 1, -1 do pending_power_ops[i] = nil end
end

local function sync_power_button_visuals(self_btn, entity, item, power, eff_level, eff_gold, play_fx)
    if not (self_btn and entity and item and power) then return end
    local max_lvl = power.max_level or 0
    local clamped = math.max(0, math.min(max_lvl, eff_level or 0))
    local is_max = clamped >= max_lvl

    if not item.no_upgrade_lights and type(self_btn.power_buttons) == "table" then
        if self_btn._kr_mp_shown_lvl ~= clamped then
            for i, pv in ipairs(self_btn.power_buttons) do
                if pv and pv.set_image then
                    pv:set_image(i <= clamped and "power_rank_0001" or "power_rank_0002")
                end
            end
            self_btn._kr_mp_shown_lvl = clamped
        end
        if play_fx and self_btn.ufx then
            self_btn.ufx.hidden = false
            self_btn.ufx.ts = 0
        end
    end

    local next_price = commands.get_tower_power_cost(entity, power, clamped + 1)
    if is_max then
        if self_btn.enable then self_btn:enable() end
        self_btn.click_disabled = true
        if self_btn.halo then
            if self_btn.remove_child then
                pcall(self_btn.remove_child, self_btn, self_btn.halo)
            else
                self_btn.halo.hidden = true
            end
            self_btn.halo = nil
        end
    elseif next_price > (eff_gold or 0) then
        if self_btn.disable then self_btn:disable() end
    else
        if self_btn.enable then self_btn:enable() end
        self_btn.click_disabled = false
    end

    local pt = self_btn.get_child_by_id and self_btn:get_child_by_id("price_tag") or self_btn.price_tag
    if pt then
        pt.text = tostring(next_price)
        pt.hidden = is_max
    end
end

M._clear_pending_powers = clear_pending_powers
M._get_pending_power_delta = get_pending_power_delta
M._get_pending_power_gold = get_pending_power_gold

local function power_deny_toast(hooks, idx, owner, reason)
    if not hooks.overlay then return end
    if reason == "host_cataclysm" then
        hooks.overlay:show_toast("天灾法术仅由 1P 房主操控！", 2.2)
    elseif reason == "hero_ult" then
        hooks.overlay:show_toast(string.format("那是 %dP 队友的英雄大招！", owner or 0), 2.2)
    elseif reason == "ult_disabled" then
        hooks.overlay:show_toast("你已取消该英雄的大招技能！", 2.2)
    elseif reason == "cooldown" then
        local info = hooks.coop and hooks.coop:get_power_slot_info(idx)
        local msg = (info and info.kind == "reinforcement") and "你的援军正在冷却中！" or "该法术正在冷却中！"
        hooks.overlay:show_toast(msg, 2.0)
    end
end

local function clamp_line_search(cx, cy, wx, wy, steps, check_fn)
    if check_fn(wx, wy) then
        return wx, wy
    end
    for it = 1, steps - 1 do
        local lx = commands.quantize((cx * it + wx * (steps - it)) / steps)
        local ly = commands.quantize((cy * it + wy * (steps - it)) / steps)
        if check_fn(lx, ly) then
            return lx, ly
        end
    end
    return nil, nil
end

local function install_power_and_hero_hooks(hooks, game_gui)
    local power_classes = { Power1Button, Power2Button, Power3Button }
    for idx = 1, 3 do
        local cls = power_classes[idx]
        if cls then
            hooks.wrap_once(cls, "fire", "gui_act", function(orig_fire)
                commands.orig_power_fire[idx] = orig_fire
                return function(self_btn, wx, wy)
                    if commands.executing or not hooks:is_sync_active() then
                        return orig_fire(self_btn, wx, wy)
                    end
                    if hooks.replay and hooks.replay:is_replaying() then return end
                    if hooks:is_mp_active() then
                        local ok_p, owner, reason = hooks.coop:can_use_power(hooks.coop.local_pid, idx)
                        if not ok_p then
                            game_gui:set_mode()
                            power_deny_toast(hooks, idx, owner, reason)
                            return
                        end
                    end
                    game_gui:set_mode()
                    if hooks:submit_command({ op = "POWER_FIRE", idx = idx, wx = wx, wy = wy }) then
                        coop_hud.notify_local_action(hooks, "cast", wx, wy)
                    end
                end
            end)

            hooks.wrap_once(cls, "on_click", "gui_act", function(orig_pclick)
                return function(self_btn, button, x, y)
                    if hooks:is_mp_active() then
                        local ok_p, owner, reason = hooks.coop:can_use_power(hooks.coop.local_pid, idx)
                        if not ok_p then
                            power_deny_toast(hooks, idx, owner, reason)
                            return
                        end
                    end
                    return orig_pclick(self_btn, button, x, y)
                end
            end)
        end
    end

    if HeroUltimateButton then
        hooks.wrap_once(HeroUltimateButton, "fire", "gui_act", function(orig_hu_fire)
            commands.orig_hero_ult_fire = orig_hu_fire
            return function(self_btn, wx, wy)
                if commands.executing or not hooks:is_sync_active() then
                    return orig_hu_fire(self_btn, wx, wy)
                end
                if hooks.replay and hooks.replay:is_replaying() then return end
                local slot = self_btn.hero_slot or "a"
                if hooks:is_mp_active() then
                    local ok_p, owner, reason = hooks.coop:can_use_power(hooks.coop.local_pid, slot)
                    if not ok_p then
                        game_gui:set_mode()
                        power_deny_toast(hooks, slot, owner, reason)
                        return
                    end
                end
                game_gui:set_mode()
                if hooks:submit_command({ op = "POWER_FIRE", idx = slot, wx = wx, wy = wy }) then
                    coop_hud.notify_local_action(hooks, "cast", wx, wy)
                end
            end
        end)

        hooks.wrap_once(HeroUltimateButton, "on_click", "gui_act", function(orig_hu_click)
            return function(self_btn, button, x, y)
                local slot = self_btn.hero_slot or "a"
                if hooks:is_mp_active() then
                    local ok_p, owner, reason = hooks.coop:can_use_power(hooks.coop.local_pid, slot)
                    if not ok_p then
                        power_deny_toast(hooks, slot, owner, reason)
                        return
                    end
                end
                return orig_hu_click(self_btn, button, x, y)
            end
        end)
    end

    if HeroPortrait then
        local loadout = require("kr_mp.coop_loadout")
        hooks.wrap_once(HeroPortrait, "initialize", "gui_act", function(orig_hp_init)
            return function(self_hp, hero_entity, ...)
                local r = orig_hp_init(self_hp, hero_entity, ...)
                loadout.fit_hero_portrait_view(self_hp)
                return r
            end
        end)
        hooks.wrap_once(HeroPortrait, "on_click", "gui_act", function(orig_hp_click)
            return function(self_hp, button, x, y)
                if hooks:is_mp_active() then
                    local e = game_gui:entity_by_id(self_hp.hero_id)
                    if e and not hooks.coop:can_control_hero(hooks.coop.local_pid, e) then
                        if hooks.overlay then
                            local other = (hooks.coop.local_pid == 1) and 2 or 1
                            hooks.overlay:show_toast(string.format("那是 %dP 队友的英雄！", other), 2.0)
                        end
                        return
                    end
                end
                return orig_hp_click(self_hp, button, x, y)
            end
        end)
    end
end

local function install_rally_hooks(hooks, game_gui, deps)
    local S, V, U, P, GR = deps.S, deps.V, deps.U, deps.P, deps.GR

    hooks.wrap_once(PickView, "rally_tower", "gui_act", function(orig_rally_tower)
        return function(self_pv, x, y)
            if not hooks:is_sync_active() then
                return orig_rally_tower(self_pv, x, y)
            end
            if hooks.replay and hooks.replay:is_replaying() then return false end

            local wx, wy = game_gui:u2g({ x = x, y = y })
            wx, wy = commands.quantize(wx), commands.quantize(wy)
            local e = game_gui.selected_entity
            if not e or not e.barrack then return false end
            if hooks:is_mp_active() and not hooks.coop:can_control_tower(hooks.coop.local_pid, e, "rally") then
                if hooks.overlay then hooks.overlay:show_toast("Owned by teammate!", 2.0) end
                game_gui:hide_rally_range()
                game_gui:deselect_entity()
                return false
            end

            local b = e.barrack
            local rc = { x = e.pos.x + e.tower.range_offset.x, y = e.pos.y + e.tower.range_offset.y }
            local fx, fy = clamp_line_search(e.pos.x, e.pos.y, wx, wy, 200, function(tx, ty)
                return U.is_inside_ellipse({ x = tx, y = ty }, rc, b.rally_range)
                    and (b.rally_anywhere or (P:valid_node_nearby(tx, ty, nil, NF_RALLY) and GR:cell_is_only(tx, ty, b.rally_terrains)))
            end)

            if fx and fy then
                S:queue("GUIPlaceRallyPoint")
                if hooks:submit_command({ op = "TW_RALLY", id = e.id, wx = fx, wy = fy }) then coop_hud.notify_local_action(hooks, "rally", fx, fy) end
                if game_gui.g2u then
                    local ux, uy = game_gui:g2u({ x = fx, y = fy })
                    game_gui:show_rally_flag(ux, uy)
                else
                    game_gui:show_rally_flag(x, y)
                end
                game_gui:hide_rally_range()
                game_gui:deselect_entity()
                return true
            end
            game_gui:show_invalid_point_cross(x, y)
            return false
        end
    end)

    local function make_nav_rally_check(e)
        return function(tx, ty)
            return (not e.nav_rally.requires_node_nearby or P:valid_node_nearby(tx, ty, nil, NF_RALLY))
                and GR:cell_is_only(tx, ty, e.nav_grid.valid_terrains_dest)
                and ((e.teleport and V.dist(tx, ty, e.pos.x, e.pos.y) > e.teleport.min_distance)
                    or e.nav_grid.ignore_waypoints
                    or GR:find_waypoints(e.pos, e.nav_rally.pos, { x = tx, y = ty }, e.nav_grid.valid_terrains, true))
        end
    end

    hooks.wrap_once(PickView, "rally_hero", "gui_act", function(orig_rally_hero)
        return function(self_pv, x, y)
            if not hooks:is_sync_active() then
                return orig_rally_hero(self_pv, x, y)
            end
            if hooks.replay and hooks.replay:is_replaying() then return false end

            local wx, wy = game_gui:u2g({ x = x, y = y })
            wx, wy = commands.quantize(wx), commands.quantize(wy)
            local e = game_gui.selected_entity
            if not e or not e.nav_rally or not e.nav_grid then return false end
            if hooks:is_mp_active() and not hooks.coop:can_control_hero(hooks.coop.local_pid, e) then
                if hooks.overlay then
                    local other = (hooks.coop.local_pid == 1) and 2 or 1
                    hooks.overlay:show_toast(string.format("那是 %dP 队友的英雄！", other), 2.0)
                end
                game_gui:deselect_entity()
                return false
            end

            local steps = 200
            local lidx = game_gui.game and game_gui.game.store and game_gui.game.store.level_idx
            if lidx == 71 or lidx == 72 or (GS and GS.jnum4 and GS.last_level4 and lidx and lidx > GS.jnum4 and lidx <= GS.last_level4) then
                steps = 10
            end
            local fx, fy = clamp_line_search(e.pos.x, e.pos.y, wx, wy, steps, make_nav_rally_check(e))
            if fx and fy then
                if hooks:submit_command({ op = "HERO_RALLY", id = e.id, wx = fx, wy = fy }) then coop_hud.notify_local_action(hooks, "move", fx, fy) end
                game_gui:show_point_confirm(x, y)
                game_gui:deselect_entity()
                return true
            end
            game_gui:show_invalid_point_cross(x, y)
            return false
        end
    end)

    hooks.wrap_once(PickView, "rally_reinforcement", "gui_act", function(orig_rally_reinf)
        return function(self_pv, x, y)
            if not hooks:is_sync_active() then
                return orig_rally_reinf(self_pv, x, y)
            end
            if hooks.replay and hooks.replay:is_replaying() then return false end

            local wx, wy = game_gui:u2g({ x = x, y = y })
            wx, wy = commands.quantize(wx), commands.quantize(wy)
            local e = game_gui.selected_entity
            if not e or not e.reinforcement or not e.nav_rally or not e.nav_grid or (e.health and e.health.dead) then
                return false
            end

            local fx, fy = clamp_line_search(e.pos.x, e.pos.y, wx, wy, 200, make_nav_rally_check(e))
            if fx and fy then
                if hooks:submit_command({
                    op = "REINF_RALLY",
                    id = e.id,
                    sid = e.reinforcement.squad_id,
                    wx = fx,
                    wy = fy,
                }) then coop_hud.notify_local_action(hooks, "rally", fx, fy) end
                if game_gui.g2u then
                    local ux, uy = game_gui:g2u({ x = fx, y = fy })
                    game_gui:show_point_confirm(ux, uy)
                else
                    game_gui:show_point_confirm(x, y)
                end
                game_gui:deselect_entity()
                return true
            end
            game_gui:show_invalid_point_cross(x, y)
            return false
        end
    end)
end

local function is_pick_passthrough_mode(mode)
    return mode ~= nil and (mode == GUI_MODE_RALLY_TOWER or mode == GUI_MODE_RALLY_HERO
        or mode == GUI_MODE_POWER_1 or mode == GUI_MODE_POWER_2 or mode == GUI_MODE_POWER_3
        or mode == GUI_MODE_POWER_A or mode == GUI_MODE_POWER_S)
end

local function install_pick_view_hooks(hooks, game_gui, deps)
    local S = deps.S
    hooks.wrap_once(PickView, "on_down", "gui_act", function(orig_pv_down)
        return function(self_pv, button, x, y)
            if not hooks:is_sync_active() then
                return orig_pv_down(self_pv, button, x, y)
            end
            if hooks.replay and hooks.replay:is_replaying() then return true end
            if button ~= 1 then return orig_pv_down(self_pv, button, x, y) end

            local mode = game_gui.mode
            if mode == "free_holder" then
                local wx, wy = game_gui:u2g({ x = x, y = y })
                wx, wy = commands.quantize(wx), commands.quantize(wy)
                local st = game_gui.game and game_gui.game.store
                if commands.can_place_free_holder(st, wx, wy) then
                    if hooks:submit_command({ op = "TW_FREE_HOLDER", wx = wx, wy = wy }) then coop_hud.notify_local_action(hooks, "build", wx, wy) end
                    game_gui:show_point_confirm(x, y)
                    game_gui:set_mode()
                    S:queue("GUIPlaceRallyPoint")
                else
                    game_gui:show_invalid_point_cross(x, y)
                end
                return true
            elseif mode == GUI_MODE_SELECT_POINT then
                local wx, wy = game_gui:u2g({ x = x, y = y })
                wx, wy = commands.quantize(wx), commands.quantize(wy)
                local e = game_gui.selected_entity
                if e and e.user_selection then
                    if e.user_selection.can_select_point_fn
                        and not e.user_selection.can_select_point_fn(e, wx, wy, game_gui.game.store) then
                        game_gui:show_invalid_point_cross(x, y)
                        return true
                    end
                    if hooks:submit_command({ op = "TW_USER_SEL", id = e.id, phase = "point_confirm", wx = wx, wy = wy }) then coop_hud.notify_local_action(hooks, "cast", wx, wy) end
                end
                game_gui:deselect_entity()
                return true
            elseif is_pick_passthrough_mode(mode) then
                return orig_pv_down(self_pv, button, x, y)
            end

            -- Whitelist-only passthrough: every other button-1 mode (IDLE, SWAP_TOWER, or stuck
            -- DRAG_ENTITY / DRAG_RALLY_TOWER / CINEMATIC_LOCK) is intercepted here so orig_pv_down
            -- NEVER falls through to e.ui.clicked = true locally and triggers DESYNC.
            if (game_gui.is_dragging and game_gui:is_dragging())
                or (mode ~= nil and (mode == GUI_MODE_DRAG_ENTITY or mode == GUI_MODE_DRAG_RALLY_TOWER)) then
                local dv = game_gui.drag_view
                if dv then
                    dv.is_pressing, dv.pressed_entity, dv.selected_entity = false, nil, nil
                    if dv.disable_drag_line then dv:disable_drag_line() end
                end
                if mode == GUI_MODE_DRAG_RALLY_TOWER and game_gui.hide_rally_range then
                    game_gui:hide_rally_range()
                end
                game_gui:set_mode(GUI_MODE_IDLE)
            end

            local wx, wy = game_gui:u2g({ x = x, y = y })
            local e = game_gui:entity_at_pos(wx, wy)
            if e and e.hero and hooks:is_mp_active() and not hooks.coop:can_control_hero(hooks.coop.local_pid, e) then
                if hooks.overlay then
                    local other = (hooks.coop.local_pid == 1) and 2 or 1
                    hooks.overlay:show_toast(string.format("那是 %dP 队友的英雄！", other), 2.0)
                end
                return true
            end
            if e and e.ui and e.ui.can_click then
                local has_proxies = (type(e.ui.click_proxies) == "table" and #e.ui.click_proxies > 0)
                local needs_click_sync = (not e.tower and not e.hero and not e.soldier and not e.enemy)
                    or (e.clicks_to_destroy ~= nil) or (e.tap_decal ~= nil)
                    or (e.click_play ~= nil) or has_proxies
                if needs_click_sync then
                    hooks:submit_command({ op = "CLICK_ENTITY", id = e.id })
                end
                if e ~= game_gui.selected_entity then
                    game_gui:select_entity(e)
                elseif not e.enemy then
                    game_gui:deselect_entity()
                end
            else
                game_gui:deselect_entity()
            end
            return true
        end
    end)
end

local function install_tower_power_ui_hooks(hooks, game_gui)
    if TowerMenuTooltip then
        hooks.wrap_once(TowerMenuTooltip, "show", "gui_act_tt", function(orig_tt_show)
            return function(self_tt, entity, item, ...)
                if self_tt then
                    self_tt._kr_mp_last_item = item
                end
                return orig_tt_show(self_tt, entity, item, ...)
            end
        end)
    end

    commands.on_reset = clear_pending_powers
    commands.on_tower_power_upgraded = function(e, arg, power, actor_pid)
        if not e then return end
        if not hooks:is_mp_active() or actor_pid == hooks.coop.local_pid then
            consume_pending_power(e.id, arg)
        end
        if not (game_gui and game_gui.towermenu and not game_gui.towermenu.hidden and game_gui.selected_entity == e) then
            return
        end
        hooks.local_entity_depth = hooks.local_entity_depth + 1
        prng:enter_visual()
        pcall(function()
            local store = game_gui.game and game_gui.game.store
            prune_pending_powers()
            local raw_gold = (hooks:is_mp_active() and hooks.coop:get_local_display_gold())
                or (store and store.player_gold) or 0
            local eff_gold = raw_gold - get_pending_power_gold()
            for _, child in ipairs(game_gui.towermenu.children or {}) do
                if child and child.item and child.item.action == "upgrade_power" and child.item.action_arg == arg then
                    local eff_lvl = (power.level or 0) + get_pending_power_delta(e.id, arg)
                    sync_power_button_visuals(child, e, child.item, power, eff_lvl, eff_gold, false)
                    local tt = game_gui.towertooltip
                    if tt and not tt.hidden and tt.entity == e and tt._kr_mp_last_item == child.item then
                        tt:show(e, child.item)
                    end
                    break
                end
            end
        end)
        prng:exit_visual()
        hooks.local_entity_depth = hooks.local_entity_depth - 1
    end

    hooks.wrap_once(TowerMenuButton, "update", "gui_act", function(orig_tmb_upd)
        return function(self_btn, dt)
            orig_tmb_upd(self_btn, dt)
            if not hooks:is_sync_active() then return end
            local item, entity = self_btn.item, self_btn.entity
            if not (entity and item and item.action == "upgrade_power") then return end
            local power = entity.powers and entity.powers[item.action_arg]
            if not power then return end
            local store = game_gui.game and game_gui.game.store
            if not store then return end
            prune_pending_powers()
            local eff_lvl = (power.level or 0) + get_pending_power_delta(entity.id, item.action_arg)
            local raw_gold = hooks:is_mp_active() and hooks.coop:get_local_display_gold() or (store.player_gold or 0)
            sync_power_button_visuals(self_btn, entity, item, power, eff_lvl, raw_gold - get_pending_power_gold(), false)
        end
    end)
end

local TOWER_MENU_HANDLERS = {}

local function handle_tw_upgrade(ctx)
    if ctx.hooks:submit_command({ op = "TW_UPGRADE", id = ctx.entity.id, arg = ctx.item.action_arg }) then
        coop_hud.notify_local_action(ctx.hooks, "build", ctx.entity.pos and ctx.entity.pos.x, ctx.entity.pos and ctx.entity.pos.y)
    end
    ctx.game_gui:deselect_entity()
end
TOWER_MENU_HANDLERS.tw_upgrade = handle_tw_upgrade
TOWER_MENU_HANDLERS.tw_unblock = handle_tw_upgrade

function TOWER_MENU_HANDLERS.tw_sell(ctx)
    ctx.hooks:submit_command({ op = "TW_SELL", id = ctx.entity.id })
    ctx.game_gui:deselect_entity()
end

function TOWER_MENU_HANDLERS.upgrade_power(ctx)
    local entity, item, hooks, game_gui = ctx.entity, ctx.item, ctx.hooks, ctx.game_gui
    local power = entity.powers and entity.powers[item.action_arg]
    local store = game_gui.game.store
    local now = now_sec()
    prune_pending_powers(now)
    local eff_lvl = power and ((power.level or 0) + get_pending_power_delta(entity.id, item.action_arg)) or 0
    if not (power and eff_lvl < (power.max_level or 0)) then
        ctx.inhibit_sounds = true
        return
    end
    local next_lvl = eff_lvl + 1
    local cost = commands.get_tower_power_cost(entity, power, next_lvl)
    local raw_avail = hooks:is_mp_active() and hooks.coop:get_local_display_gold() or (store.player_gold or 0)
    local avail = raw_avail - get_pending_power_gold()
    if avail < cost then
        ctx.inhibit_sounds = true
        coop_hud.try_request_gold_gap(hooks, ctx.btn, entity, item, cost)
        return
    end
    pending_power_ops[#pending_power_ops + 1] = {
        entity_id = entity.id,
        arg = item.action_arg,
        cost = cost,
        expire_ts = now + 2.0,
    }
    hooks:submit_command({ op = "TW_POWER", id = entity.id, arg = item.action_arg })
    -- Keep TowerMenu open for continuous skill upgrades or manual exit
    sync_power_button_visuals(ctx.btn, entity, item, power, next_lvl, avail - cost, true)
    if IS_ANDROID and next_lvl >= (power.max_level or 0) then
        ctx.btn.android_confirm_armed = false
    end
end

function TOWER_MENU_HANDLERS.tw_buy_soldier(ctx)
    ctx.hooks:submit_command({ op = "TW_BUY_SOLDIER", id = ctx.entity.id, arg = ctx.item.action_arg })
    ctx.game_gui:deselect_entity()
end

function TOWER_MENU_HANDLERS.tw_change_mode(ctx)
    local e = ctx.game_gui.selected_entity
    if e and e.tower then
        ctx.hooks:submit_command({ op = "TW_CHANGE_MODE", id = e.id })
        if e.tower_upgrade_persistent_data then
            ctx.new_mode = e.tower_upgrade_persistent_data.current_mode == 0 and 1 or 0
        end
        ctx.game_gui:deselect_entity()
    end
    ctx.btn.parent:hide()
end

function TOWER_MENU_HANDLERS.tw_swap_mode(ctx)
    local e = ctx.game_gui.selected_entity
    local st = ctx.game_gui.game and ctx.game_gui.game.store
    if not (e and commands.can_swap_tower_entity(st, e)) then
        ctx.inhibit_sounds = true
        ctx.game_gui:deselect_entity()
        return
    end
    ctx.hooks:submit_command({ op = "TW_CHANGE_MODE", id = e.id })
    ctx.game_gui:deselect_entity()
    ctx.game_gui.swap_entity = e
    ctx.game_gui:set_mode(GUI_MODE_SWAP_TOWER)
    ctx.game_gui:show_ghost_hover()
    ctx.btn.parent:hide()
end

function TOWER_MENU_HANDLERS.tw_free_action(ctx)
    local e = ctx.game_gui.selected_entity
    if e and e.user_selection then
        ctx.hooks:submit_command({ op = "TW_USER_SEL", id = e.id, phase = "free", arg = ctx.item.action_arg })
    end
    ctx.btn.parent:hide()
end

local function handle_tw_custom(ctx)
    local e = ctx.game_gui.selected_entity
    if e and e.user_selection then
        ctx.hooks:submit_command({
            op = "TW_USER_SEL",
            id = e.id,
            phase = "custom",
            arg = (ctx.item.action_arg ~= "" and ctx.item.action_arg or nil),
        })
    end
    if ctx.item.action == "tw_custom_close" then
        ctx.game_gui:deselect_entity()
    elseif ctx.game_gui.towertooltip and ctx.game_gui.towertooltip.show then
        ctx.game_gui.towertooltip:show(e, ctx.item)
    end
end
TOWER_MENU_HANDLERS.tw_custom_no_close = handle_tw_custom
TOWER_MENU_HANDLERS.tw_custom_close = handle_tw_custom

function TOWER_MENU_HANDLERS.tw_repair(ctx)
    local e = ctx.game_gui.selected_entity
    if e and e.user_selection then
        ctx.hooks:submit_command({ op = "TW_USER_SEL", id = e.id, phase = "repair" })
    end
    ctx.btn.parent:hide()
end

function TOWER_MENU_HANDLERS.tw_point(ctx)
    local e = ctx.game_gui.selected_entity
    if e and e.user_selection then
        ctx.hooks:submit_command({ op = "TW_USER_SEL", id = e.id, phase = "point_start" })
    end
    ctx.game_gui:set_mode(GUI_MODE_SELECT_POINT)
    ctx.btn.parent:hide()
end

function TOWER_MENU_HANDLERS.tw_buy_attack(ctx)
    local e = ctx.game_gui.selected_entity
    if e and e.user_selection then
        if e.user_selection.ignore_point then
            ctx.hooks:submit_command({ op = "TW_USER_SEL", id = e.id, phase = "buy_attack_instant", arg = ctx.item.action_arg })
            ctx.game_gui:deselect_entity()
        else
            ctx.hooks:submit_command({ op = "TW_USER_SEL", id = e.id, phase = "buy_attack_start", arg = ctx.item.action_arg })
            ctx.game_gui:set_mode(GUI_MODE_SELECT_POINT)
            ctx.btn.parent:hide()
        end
    else
        ctx.game_gui:deselect_entity()
    end
end

local function install_tower_menu_hooks(hooks, game_gui, deps)
    local S = deps.S

    hooks.wrap_once(TowerMenuButton, "on_click", "gui_act", function(orig_tmb_click)
        return function(self_btn)
            if not hooks:is_sync_active() then
                return orig_tmb_click(self_btn)
            end
            if hooks.replay and hooks.replay:is_replaying() then return end
            if not self_btn.parent or self_btn.parent.tweening then return end
            if self_btn.click_disabled then
                coop_hud.try_request_gold_gap(hooks, self_btn, self_btn.entity, self_btn.item)
                return
            end

            local item, entity = self_btn.item, self_btn.entity
            if not item or not entity then
                return orig_tmb_click(self_btn)
            end

            local st = game_gui.game and game_gui.game.store
            if entity.tower and commands.is_tower_action_blocked(entity, st) then
                if hooks.overlay and (entity._kr_mp_swap_locked ~= nil or commands.is_holder_swap_locked(st, entity)) then
                    hooks.overlay:show_toast("该塔位正在换位中，请稍候！", 2.0)
                end
                game_gui:deselect_entity()
                return
            end

            if hooks:is_mp_active() and not hooks.coop:can_control_tower(hooks.coop.local_pid, entity, item.action) then
                if hooks.overlay then
                    hooks.overlay:show_toast(string.format("这座塔归 %dP 队友所有（红蓝保护模式）！", entity._mp_owner or 0), 2.5)
                end
                game_gui:deselect_entity()
                return
            end

            if item.action == "tw_rally" or item.action == "tw_page" or item.action == "tw_add_holder" then
                return orig_tmb_click(self_btn)
            end

            -- Preserve Android first-tap preview / second-tap confirm for gold-spending actions;
            -- for upgrade_power, keep button armed after purchase so continuous taps upgrade smoothly.
            local tower_type = entity.tower and entity.tower.type or ""
            local is_hero_purchase = item.action == "tw_buy_attack" and string.match(tower_type, "^hero_buy") ~= nil
            if IS_ANDROID and (item.action == "tw_upgrade" or item.action == "upgrade_power" or is_hero_purchase) then
                if not self_btn.android_confirm_armed then
                    for _, child in ipairs(self_btn.parent.children or {}) do
                        if child ~= self_btn and child.android_confirm_armed then
                            child.android_confirm_armed = false
                            child:on_exit()
                        end
                    end
                    self_btn.android_confirm_armed = true
                    self_btn:on_enter()
                    return false
                end
                if item.action ~= "upgrade_power" then
                    self_btn.android_confirm_armed = false
                end
            end

            local handler = TOWER_MENU_HANDLERS[item.action]
            if not handler then
                return orig_tmb_click(self_btn)
            end
            if item.action ~= "upgrade_power" and item.action ~= "tw_custom_no_close" then
                self_btn:disable()
            end

            local ctx = {
                hooks = hooks,
                game_gui = game_gui,
                btn = self_btn,
                entity = entity,
                item = item,
                inhibit_sounds = false,
                new_mode = nil,
            }
            handler(ctx)

            if item.sounds and not ctx.inhibit_sounds then
                if item.action == "tw_change_mode" and #item.sounds > 1 and ctx.new_mode then
                    S:queue(item.sounds[ctx.new_mode + 1])
                else
                    for _, sid in hooks.orig_pairs(item.sounds) do
                        S:queue(sid)
                    end
                end
            end
        end
    end)

    hooks.wrap_once(game_gui, "c_swap_tower", "gui_act", function(orig_swap)
        commands.orig_c_swap_tower = orig_swap
        local function finish_swap()
            game_gui:deselect_entity()
            game_gui.swap_entity = nil
            game_gui:set_mode(GUI_MODE_IDLE)
            game_gui:hide_ghost_hover()
        end
        return function(self_gui, e)
            if not hooks:is_sync_active() then return orig_swap(self_gui, e) end
            if hooks.replay and hooks.replay:is_replaying() then return end
            if e and game_gui.swap_entity and e ~= game_gui.swap_entity then
                local st = game_gui.game and game_gui.game.store
                if not commands.can_swap_towers(st, game_gui.swap_entity, e) then
                    if hooks.overlay then hooks.overlay:show_toast("该塔位当前无法换位！", 2.0) end
                    return finish_swap()
                end
                if hooks:is_mp_active() and (not hooks.coop:can_control_tower(hooks.coop.local_pid, e, "swap")
                    or not hooks.coop:can_control_tower(hooks.coop.local_pid, game_gui.swap_entity, "swap")) then
                    if hooks.overlay then hooks.overlay:show_toast("不能与队友的防御塔换位（红蓝保护模式）！", 2.5) end
                    return finish_swap()
                end
                hooks:submit_command({ op = "TW_SWAP", id1 = game_gui.swap_entity.id, id2 = e.id })
                finish_swap()
            end
        end
    end)
end

local POW_HOTKEY_CHECKS = {
    { "pow_1", 1, "1" },
    { "pow_2", 2, "2" },
    { "pow_3", 3, "3" },
    { "pow_a", "a", "a" },
    { "pow_s", "s", "s" },
}

local function is_key_assigned_in_shortcuts(ks, key)
    if type(ks) ~= "table" or type(key) ~= "string" then return false end
    local lk = key:lower()
    for _, list in pairs(ks) do
        if type(list) == "table" then
            for i = 1, #list do
                if type(list[i]) == "string" and list[i]:lower() == lk then
                    return true
                end
            end
        elseif type(list) == "string" and list:lower() == lk then
            return true
        end
    end
    return false
end

local function select_local_hero(hooks, self_gui, allow_toggle)
    local my_hid = hooks.coop and hooks.coop.hero_ids and hooks.coop.hero_ids[hooks.coop.local_pid]
    local my_h = my_hid and self_gui.game and self_gui.game.store and self_gui.game.store.entities[my_hid]
    if my_h and not (my_h.health and my_h.health.dead) then
        if allow_toggle and self_gui.selected_entity == my_h then
            self_gui:deselect_entity()
        else
            self_gui:deselect_all()
            self_gui:select_entity(my_h)
        end
        return true
    end
    return false
end

local function trigger_local_hero_ult(hooks, self_gui)
    local ult_slot = hooks.coop and hooks.coop.local_ult_slot
    if not ult_slot then return true end
    local ok_p, owner, reason = hooks.coop:can_use_power(hooks.coop.local_pid, ult_slot)
    if not ok_p then
        power_deny_toast(hooks, ult_slot, owner, reason)
        return true
    end
    local btn = self_gui["power_" .. tostring(ult_slot)]
    if btn and not btn.hidden and not btn:is_disabled() then
        btn:toggle_selection()
    end
    return true
end

local function handle_mp_hotkey(hooks, self_gui, key, ks, ok_ss, ss_mod, match_sc)
    -- Synchronized Co-op Pause moved from Space -> P so Space (hero_cycle) selects your hero natively!
    local mod_down = love and love.keyboard and love.keyboard.isDown
        and (love.keyboard.isDown("lctrl") or love.keyboard.isDown("rctrl")
            or love.keyboard.isDown("lalt") or love.keyboard.isDown("ralt"))
    if key == "p" and not mod_down and not is_key_assigned_in_shortcuts(ks, "p") then
        if hooks.lockstep then hooks.lockstep:request_toggle_pause() end
        return true
    end
    for i = 1, #POW_HOTKEY_CHECKS do
        local sc_name, slot_id, fallback_k = POW_HOTKEY_CHECKS[i][1], POW_HOTKEY_CHECKS[i][2], POW_HOTKEY_CHECKS[i][3]
        if match_sc(sc_name) or ((not ok_ss or not ss_mod or not ss_mod.matches) and key == fallback_k) then
            -- 3 / A / S all cleanly trigger YOUR own hero's ultimate slot without touching teammate's ult
            if slot_id == 3 or slot_id == "a" or slot_id == "s" then
                return trigger_local_hero_ult(hooks, self_gui)
            end
            local ok_p, owner, reason = hooks.coop:can_use_power(hooks.coop.local_pid, slot_id)
            if not ok_p then power_deny_toast(hooks, slot_id, owner, reason); return true end
            break
        end
    end
    local hero_cycle_key = (ok_ss and ss_mod and ss_mod.key and ss_mod.key(ks, "hero_cycle", 1, KEYPRESS_HERO_MAIN or "space"))
        or KEYPRESS_HERO_MAIN or "space"
    if (hero_cycle_key and key == hero_cycle_key) or match_sc("hero_cycle") then
        select_local_hero(hooks, self_gui, true)
        return true
    end
    -- 4 (hero_1) always selects YOUR own hero (even for 2P!); 5 (hero_2) selects 2P's hero or reminds 1P
    if match_sc("hero_1") or ((not ok_ss or not ss_mod or not ss_mod.matches) and key == "4") then
        select_local_hero(hooks, self_gui, true)
        return true
    end
    if match_sc("hero_2") or ((not ok_ss or not ss_mod or not ss_mod.matches) and key == "5") then
        if hooks.coop.local_pid == 2 then
            select_local_hero(hooks, self_gui, true)
        elseif hooks.overlay then
            hooks.overlay:show_toast("2P 英雄归队友操控（按 Space 或 4 选择己方英雄）", 2.0)
        end
        return true
    end
    return false
end

local function cycle_durax_clones(hooks, self_gui, ks)
    local st = self_gui.game and self_gui.game.store
    if not (st and st.entities) then return end
    local list = {}
    for _, ent in pairs(st.entities) do
        if ent and ent.template_name == "hero_durax_clone" and not ent._kr_mp_local
            and ent.ui and ent.ui.can_click and not (ent.health and ent.health.dead)
            and (not hooks:is_mp_active() or hooks.coop:can_control_hero(hooks.coop.local_pid, ent)) then
            list[#list + 1] = ent
        end
    end
    if #list == 0 then return end
    table.sort(list, function(a, b) return (a.id or 0) < (b.id or 0) end)
    local sel_idx = nil
    for i = 1, #list do
        if list[i] == self_gui.selected_entity then sel_idx = i; break end
    end
    self_gui:deselect_entity()
    local next_idx = ((sel_idx or (ks and ks._last_durax_clone_idx) or 0) % #list) + 1
    if ks then ks._last_durax_clone_idx = next_idx end
    self_gui:select_entity(list[next_idx])
end

local function install_wave_and_hotkey_hooks(hooks, game_gui)
    if NextWaveButton then
        hooks.wrap_once(NextWaveButton, "on_click", "gui_act", function(orig_nw)
            return function(self_nw, button, x, y)
                if not hooks:is_sync_active() then return orig_nw(self_nw, button, x, y) end
                if hooks.replay and hooks.replay:is_replaying() then return end
                hooks:submit_command({ op = "SEND_WAVE" })
            end
        end)
    end

    if WaveFlag then
        hooks.wrap_once(WaveFlag, "on_click", "gui_act", function(orig_wf)
            return function(self_wf)
                if not hooks:is_sync_active() then return orig_wf(self_wf) end
                if hooks.replay and hooks.replay:is_replaying() then return end
                hooks:submit_command({ op = "SEND_WAVE" })
            end
        end)
    end

    hooks.wrap_once(game_gui, "keypressed", "gui_act", function(orig_gui_key)
        return function(self_gui, key, isrepeat)
            if not hooks:is_sync_active() then
                return orig_gui_key(self_gui, key, isrepeat)
            end
            if hooks.replay and hooks.replay:is_replaying() then
                if key == "escape" then return orig_gui_key(self_gui, key, isrepeat) end
                return false
            end
            local ks = self_gui.key_shortcuts
            local ok_ss, ss_mod = pcall(require, "shortcut_settings")
            local function match_sc(action_name)
                return ok_ss and ss_mod and ss_mod.matches and ks and ss_mod.matches(ks, action_name, key) == true
            end
            if hooks:is_mp_active() and handle_mp_hotkey(hooks, self_gui, key, ks, ok_ss, ss_mod, match_sc) then
                return true
            end
            if match_sc("durax_clone") then
                cycle_durax_clones(hooks, self_gui, ks)
                return true
            end
            local wave_key = (ok_ss and ss_mod and ss_mod.key and ss_mod.key(ks, "wave", 1, KEYPRESS_NEXTWAVE or "w"))
                or KEYPRESS_NEXTWAVE or "w"
            local is_wave_key = match_sc("wave")
                or ((not ok_ss or not ss_mod or not ss_mod.matches) and (key == KEYPRESS_RETURN or (not DEBUG and key == wave_key)))
            if is_wave_key and self_gui.next_wave_button and not self_gui.next_wave_button:is_disabled() then
                hooks:submit_command({ op = "SEND_WAVE" })
                return true
            end
            return orig_gui_key(self_gui, key, isrepeat)
        end
    end)
end

function M.install(hooks, game_gui)
    local deps = {
        S = require("sound_db"), V = require("hump.vector-light"), U = require("utils"),
        P = require("path_db"), GR = require("grid_db"), E = require("entity_db"), bit = require("bit"),
    }
    install_power_and_hero_hooks(hooks, game_gui)
    install_rally_hooks(hooks, game_gui, deps)
    install_pick_view_hooks(hooks, game_gui, deps)
    install_tower_power_ui_hooks(hooks, game_gui)
    install_tower_menu_hooks(hooks, game_gui, deps)
    install_wave_and_hotkey_hooks(hooks, game_gui)
end

return M
