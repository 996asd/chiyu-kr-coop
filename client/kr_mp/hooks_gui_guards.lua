-- KR-MP GUI Simulation-Leak & Safety Guards
-- Prevents FL 8.2.0 UI popups, selection/hover helpers, PauseView, and DragEntityView
-- from mutating simulation state, consuming battle PRNG, or leaving stuck visual artifacts.
local signal = require("hump.signal")
local commands = require("kr_mp.commands")
local prng = require("kr_mp.prng")
local proto = require("kr_mp.proto")
local stage_flow = require("kr_mp.stage_flow")

local M = {}

local ignored_td_eid = setmetatable({}, { __mode = "k" })
local hud_safe_state = setmetatable({}, { __mode = "k" })

local function is_android_ui()
    if IS_ANDROID ~= nil then
        return IS_ANDROID == true
    end
    return proto.is_android()
end

local function install_notification_guards(hooks, game_gui)
    if NotificationView then
        hooks.wrap_once(NotificationView, "show", "gui_guard", function(orig_noti_show)
            return function(self_nv, id, no_transition, force_show)
                if hooks:is_mp_active() or (hooks.replay and (hooks.replay:is_replaying() or hooks.replay.auto_verify)) then
                    return
                end
                return orig_noti_show(self_nv, id, no_transition, force_show)
            end
        end)
    end

    -- Suppress top-left "新敌人!" / notification badge queue during Co-op / Replay so it never
    -- clutters the battlefield or steals clicks (NotificationView popups are already disabled in Co-op).
    hooks.wrap_once(game_gui, "queue_notification_icon", "gui_guard", function(orig_qni)
        return function(self_gui, id, force)
            if hooks:is_sync_active() then
                return
            end
            return orig_qni(self_gui, id, force)
        end
    end)

    if NotificationQueue then
        hooks.wrap_once(NotificationQueue, "add", "gui_guard", function(orig_nq_add)
            return function(self_nq, id, force)
                if hooks:is_sync_active() then
                    return
                end
                return orig_nq_add(self_nq, id, force)
            end
        end)
    end

    if hooks:is_sync_active() and game_gui.hud_noti_queue and game_gui.hud_noti_queue.remove_children then
        pcall(game_gui.hud_noti_queue.remove_children, game_gui.hud_noti_queue)
    end
end

local function install_selection_guards(hooks, game_gui)
    -- Preserve e.trigger_deselect across select_entity / PickView:update (prevents ray-tower lock DESYNC)
    hooks.wrap_once(game_gui, "select_entity", "td_sel", function(orig_sel_ent)
        return function(self_gui, e, ...)
            if not hooks:is_sync_active() then
                return orig_sel_ent(self_gui, e, ...)
            end
            local saved_td = e and e.trigger_deselect
            if e and e ~= self_gui.selected_entity then
                ignored_td_eid[self_gui] = saved_td and e.id or nil
            end
            local ok_s, r1, r2 = pcall(orig_sel_ent, self_gui, e, ...)
            if e then e.trigger_deselect = saved_td end
            if not ok_s then error(r1) end
            return r1, r2
        end
    end)

    hooks.wrap_once(PickView, "update", "td_upd", function(orig_pv_upd)
        return function(self_pv, dt)
            if not hooks:is_sync_active() then
                return orig_pv_upd(self_pv, dt)
            end
            local e = game_gui.selected_entity
            local st = game_gui.game and game_gui.game.store
            -- Auto-close stale TowerMenu/selection immediately when a tower/holder is upgraded, unblocked, sold, removed, or swap-locked
            if e and type(e.id) == "number" and e.id < hooks.LOCAL_ID_BASE then
                local gone = st and st.entities and st.entities[e.id] ~= e
                local locked = e.tower and commands.is_tower_action_blocked(e, st)
                if gone or locked then
                    game_gui:deselect_all()
                    e = game_gui.selected_entity
                end
            end
            -- Auto-exit swap-target mode if the source tower was upgraded, sold, swapped, or removed by teammate
            if game_gui.mode == GUI_MODE_SWAP_TOWER then
                local se = game_gui.swap_entity
                if not se or (st and not commands.can_swap_tower_entity(st, se)) then
                    game_gui.swap_entity = nil
                    if game_gui.hide_ghost_hover then game_gui:hide_ghost_hover() end
                    game_gui:set_mode(GUI_MODE_IDLE)
                end
            end
            local saved_td = e and e.trigger_deselect
            if e and not saved_td and ignored_td_eid[game_gui] == e.id then
                ignored_td_eid[game_gui] = nil
            end
            if e ~= nil and saved_td == true and ignored_td_eid[game_gui] == e.id then
                e.trigger_deselect = nil
            end
            local ok_u, err_u = pcall(orig_pv_upd, self_pv, dt)
            if e then e.trigger_deselect = saved_td end
            if not ok_u then error(err_u) end
        end
    end)
end

local function install_tower_menu_field_guards(hooks, game_gui)
    -- Preserve entity.ui.hover_active & entity.ui.args across TowerMenuButton:on_enter/on_exit
    -- Prevents local mouse hover on Arcane Wizard (empowerment), Crossbow Fort (eagle), and KR6 aura towers
    -- from spawning simulation preview decals inside sim:do_tick on only one peer (causes immediate DESYNC!).
    if TowerMenuButton then
        for _, mname in ipairs({ "on_enter", "on_exit" }) do
            hooks.wrap_once(TowerMenuButton, mname, "hover_iso", function(orig_fn)
                return function(self_btn, ...)
                    if not hooks:is_sync_active() then
                        return orig_fn(self_btn, ...)
                    end
                    local ent = self_btn and self_btn.entity
                    local ui = ent and ent.ui
                    local saved_ha = ui and ui.hover_active
                    local saved_args = ui and ui.args
                    local ok_h, r1, r2 = pcall(orig_fn, self_btn, ...)
                    if ui then
                        ui.hover_active = saved_ha
                        ui.args = saved_args
                    end
                    if not ok_h then error(r1) end
                    return r1, r2
                end
            end)
        end
    end

    -- Preserve entity.user_selection.menu_shown across TowerMenu:show / hide
    if TowerMenu then
        hooks.wrap_once(TowerMenu, "show", "menu_shown", function(orig_tm_show)
            return function(self_tm, ...)
                if not hooks:is_sync_active() then
                    return orig_tm_show(self_tm, ...)
                end
                local e = game_gui.selected_entity
                local saved_ms = e and e.user_selection and e.user_selection.menu_shown
                local ok_m, r1 = pcall(orig_tm_show, self_tm, ...)
                if e and e.user_selection then
                    e.user_selection.menu_shown = saved_ms
                end
                if not ok_m then error(r1) end
                return r1
            end
        end)

        hooks.wrap_once(TowerMenu, "hide", "menu_shown", function(orig_tm_hide)
            return function(self_tm, ...)
                if not hooks:is_sync_active() then
                    return orig_tm_hide(self_tm, ...)
                end
                local e = self_tm.entity or game_gui.selected_entity
                local saved_ms = e and e.user_selection and e.user_selection.menu_shown
                local ok_m, r1 = pcall(orig_tm_hide, self_tm, ...)
                if e and e.user_selection then
                    e.user_selection.menu_shown = saved_ms
                end
                if e and e.ui then
                    e.ui.hover_active = nil
                    e.ui.args = nil
                end
                if not ok_m then error(r1) end
                return r1
            end
        end)
    end

    -- Route user_selection cancellation in deselect_all through TW_USER_SEL(phase="cancel")
    hooks.wrap_once(game_gui, "deselect_all", "desel_cancel", function(orig_desel_all)
        return function(self_gui, ...)
            if not hooks:is_sync_active() or commands.executing then
                return orig_desel_all(self_gui, ...)
            end
            local e = self_gui.selected_entity
            local st = self_gui.game and self_gui.game.store
            local still_live = e and type(e.id) == "number" and st and st.entities and st.entities[e.id] == e
            local need_cancel = (still_live and e.user_selection ~= nil and e.user_selection.in_progress == true)
            local saved_inp = need_cancel and e.user_selection.in_progress or nil
            local saved_pos = need_cancel and e.user_selection.new_pos or nil
            local ok_d, r1 = pcall(orig_desel_all, self_gui, ...)
            if need_cancel and e and e.user_selection then
                e.user_selection.in_progress = saved_inp
                e.user_selection.new_pos = saved_pos
                hooks:submit_command({ op = "TW_USER_SEL", id = e.id, phase = "cancel" })
            end
            if not ok_d then error(r1) end
            return r1
        end
    end)
end

local function install_sim_field_guards(hooks, game_gui)
    install_notification_guards(hooks, game_gui)
    install_selection_guards(hooks, game_gui)
    install_tower_menu_field_guards(hooks, game_gui)
end

local function wrap_ui_info_query(hooks, tbl, method_name)
    if type(tbl) ~= "table" then return end
    hooks.wrap_once(tbl, method_name, "info_tpl_guard", function(orig_fn)
        return function(...)
            local top_level = (hooks.in_ui_info_query == 0)
            local prev_restores = hooks._ui_info_restores
            if top_level then
                hooks._ui_info_restores = {}
            end
            hooks.in_ui_info_query = hooks.in_ui_info_query + 1
            local ok_q, r1, r2, r3 = pcall(orig_fn, ...)
            hooks.in_ui_info_query = hooks.in_ui_info_query - 1
            if top_level then
                local restores = hooks._ui_info_restores
                hooks._ui_info_restores = prev_restores
                if restores then
                    for tbl_ref, saved in hooks.orig_pairs(restores) do
                        if saved.kind == "bullet" then
                            tbl_ref.damage_min = saved.min
                            tbl_ref.damage_max = saved.max
                            tbl_ref.damage_factor = saved.df
                        elseif saved.kind == "unit" then
                            tbl_ref.damage_factor = saved.df
                        end
                    end
                end
            end
            if not ok_q then error(r1) end
            return r1, r2, r3
        end
    end)
end

local function install_local_ui_isolation(hooks, game_gui)
    -- Prevent local UI hover/select .get_info() (e.g., tower_stargazers, tower_arcane_wizard5, tower_ray,
    -- tower_blazing_watcher, tower_ignis_altar, tower_sandworm) from mutating shared E:get_template(...).bullet.damage_min/max
    local ok_e, E = pcall(require, "entity_db")
    if ok_e and type(E) == "table" then
        hooks.wrap_once(E, "get_template", "info_tpl_guard", function(orig_gt)
            return function(self_e, name)
                local tpl = orig_gt(self_e, name)
                if hooks.in_ui_info_query > 0 and tpl then
                    local restores = hooks._ui_info_restores
                    if restores then
                        if type(tpl.bullet) == "table" and restores[tpl.bullet] == nil then
                            restores[tpl.bullet] = {
                                kind = "bullet",
                                min = tpl.bullet.damage_min,
                                max = tpl.bullet.damage_max,
                                df = tpl.bullet.damage_factor,
                            }
                        end
                        if type(tpl.unit) == "table" and restores[tpl.unit] == nil then
                            restores[tpl.unit] = {
                                kind = "unit",
                                df = tpl.unit.damage_factor,
                            }
                        end
                    end
                end
                return tpl
            end
        end)
    end
    wrap_ui_info_query(hooks, InfoBar, "show")
    wrap_ui_info_query(hooks, InfoBar, "update_stats")
    wrap_ui_info_query(hooks, TowerTooltip, "show")
    wrap_ui_info_query(hooks, TowerMenuTooltip, "show")

    hooks.wrap_local_ui(game_gui, "show_clickable_hover")
    hooks.wrap_local_ui(game_gui, "show_ghost_hover")
    hooks.wrap_local_ui(game_gui, "select_entity")
    hooks.wrap_local_ui(game_gui, "deselect_entity")
    hooks.wrap_local_ui(game_gui, "block_random_power")
    hooks.wrap_local_ui(WaveFlag, "on_enter")
    hooks.wrap_local_ui(TowerMenuButton, "on_enter")
    hooks.wrap_local_ui(TowerMenuButton, "on_exit")
    hooks.wrap_local_ui(InfoBar, "show")
    hooks.wrap_local_ui(InfoBar, "update_stats")
    hooks.wrap_local_ui(TowerTooltip, "show")
    hooks.wrap_local_ui(TowerMenuTooltip, "show")
    hooks.wrap_local_ui(TowerMenu, "show")

    -- Isolate game_gui:update & pointer events during active sync / catch-up so hover/drag/power-check helpers
    -- (e.g. selected_power_can_fire creating temp entities or UI math.random) never pollute E.last_id or sim PRNG,
    -- and ignore stray battlefield clicks/drags while P2 is fast-forwarding in CATCHING_UP.
    for _, mname in ipairs({ "update", "mousemoved", "mousepressed", "mousereleased" }) do
        if type(game_gui[mname]) == "function" then
            local block_during_catchup = (mname == "mousepressed" or mname == "mousereleased")
            hooks.wrap_once(game_gui, mname, "sync_gui_iso", function(orig_fn)
                return function(self_gui, ...)
                    if not hooks:is_sync_active() then
                        return orig_fn(self_gui, ...)
                    end
                    if block_during_catchup and hooks.lockstep and hooks.lockstep:is_catching_up() then
                        return
                    end
                    hooks.local_entity_depth = hooks.local_entity_depth + 1
                    prng:enter_visual()
                    local ok_u, r1, r2, r3 = pcall(orig_fn, self_gui, ...)
                    prng:exit_visual()
                    hooks.local_entity_depth = hooks.local_entity_depth - 1
                    if not ok_u then error(r1) end
                    return r1, r2, r3
                end
            end)
        end
    end
end

local function install_coop_menu_guards(hooks, game_gui)
    if PauseView then
        hooks.wrap_once(PauseView, "show", "coop_pause", function(orig_pv_show)
            return function(self_pv, ...)
                local st = game_gui.game and game_gui.game.store
                local mp_on = hooks:is_mp_active()
                local saved_paused = st and st.paused
                local ok_p, r1 = pcall(orig_pv_show, self_pv, ...)
                if mp_on and st then st.paused = saved_paused end
                if not ok_p then error(r1) end
                return r1
            end
        end)

        hooks.wrap_once(PauseView, "hide", "coop_pause", function(orig_pv_hide)
            return function(self_pv, ...)
                local st = game_gui.game and game_gui.game.store
                local mp_on = hooks:is_mp_active()
                local ok_p, r1 = pcall(orig_pv_hide, self_pv, ...)
                if mp_on and st and hooks.lockstep and hooks.lockstep:is_active() then
                    st.paused = not (hooks.lockstep:is_running() or hooks.lockstep:is_catching_up())
                end
                if not ok_p then error(r1) end
                return r1
            end
        end)
    end

    -- Suppress single-player post-boss ending screens (kr1_end/kr2_end/kr3_end/kr5_end/boss_fight_*_end/level_*_end)
    -- during Co-op / Replay so both peers always see VictoryView + stage_flow instead of jumping into
    -- single-player comics/credits (whose premature unload crashes screen_credits:destroy() with nil window) or map!
    hooks.wrap_once(game_gui, "victory", "coop_victory_outcome", function(orig_victory)
        return function(self_gui, ...)
            if hooks:is_sync_active() then
                local st = self_gui and self_gui.game and self_gui.game.store
                if st and st.custom_game_outcome ~= nil then
                    local next_nm = type(st.custom_game_outcome) == "table" and st.custom_game_outcome.next_item_name or "?"
                    if hooks.boot and hooks.boot.log then
                        hooks.boot:log("[COOP] Suppressed post-victory custom_game_outcome (%s) on level=%s -> showing VictoryView",
                            tostring(next_nm), tostring(st.level_idx))
                    end
                    st.custom_game_outcome = nil
                    -- Ensure boss-outro letterbox curtains (e.g. level111/level130) are dismissed before VictoryView
                    pcall(signal.emit, "hide-curtains")
                end
            end
            return orig_victory(self_gui, ...)
        end
    end)

    if VictoryView then
        hooks.wrap_once(VictoryView, "show", "coop_victory", function(orig_vv_show)
            return function(self_vv, ...)
                prng:enter_visual()
                local ok_v, r1 = pcall(orig_vv_show, self_vv, ...)
                prng:exit_visual()
                if hooks:is_mp_active() then
                    stage_flow:on_victory_view_shown()
                end
                if not ok_v then error(r1) end
                return r1
            end
        end)
    end

    if DefeatView then
        hooks.wrap_once(DefeatView, "show", "coop_defeat", function(orig_dv_show)
            return function(self_dv, ...)
                prng:enter_visual()
                local ok_d, r1 = pcall(orig_dv_show, self_dv, ...)
                prng:exit_visual()
                if hooks:is_mp_active() then
                    stage_flow:on_defeat_view_shown()
                end
                if not ok_d then error(r1) end
                return r1
            end
        end)
    end

    hooks.wrap_once(game_gui, "restart_game", "coop_menu", function(orig_restart)
        return function(self_gui, ...)
            if hooks:is_mp_active() then
                local st = self_gui and self_gui.game and self_gui.game.store
                if st and st.game_outcome ~= nil then
                    stage_flow:request_restart()
                    return
                end
                if hooks.overlay then
                    hooks.overlay:show_toast("对局中无法单人重开，请点顶部「战桌」不断线返回备战换关或重开！", 3.5)
                end
                return
            end
            return orig_restart(self_gui, ...)
        end
    end)

    hooks.wrap_once(game_gui, "go_to_map", "coop_menu", function(orig_go_map)
        return function(self_gui, ...)
            if hooks:is_mp_active() and hooks.boot and hooks.boot.on_hud_action then
                local connected = hooks.boot.transport and hooks.boot.transport:is_connected()
                local pause_open = self_gui and self_gui.pauseview and (self_gui.pauseview.hidden == false)
                if connected and not pause_open and stage_flow:is_victory_auto_ready() then
                    if stage_flow:request_next() then
                        return
                    end
                end
                if self_gui and self_gui.pauseview then
                    self_gui.pauseview.hidden = true
                end
                pcall(hooks.boot.on_hud_action, hooks.boot, connected and "mp_return_lobby" or "mp_leave")
                return
            end
            return orig_go_map(self_gui, ...)
        end
    end)
end

local function is_gui_dragging(game_gui)
    if not game_gui then return false end
    if game_gui.is_dragging and game_gui:is_dragging() then return true end
    local m = game_gui.mode
    return m ~= nil and (m == GUI_MODE_DRAG_ENTITY or m == GUI_MODE_DRAG_RALLY_TOWER)
end

local function clear_drag_state(self_dv, game_gui)
    self_dv.is_pressing = false
    self_dv.selected_entity = nil
    self_dv.pressed_entity = nil
    if self_dv.disable_drag_line then
        self_dv:disable_drag_line()
    end
    if is_gui_dragging(game_gui) then
        if game_gui.mode == GUI_MODE_DRAG_RALLY_TOWER and game_gui.hide_rally_range then
            game_gui:hide_rally_range()
        end
        if game_gui.set_mode then
            game_gui:set_mode(GUI_MODE_IDLE)
        else
            game_gui.mode = GUI_MODE_IDLE
        end
    end
end

local function install_drag_guards(hooks, game_gui)
    if DragEntityView then
        hooks.wrap_once(DragEntityView, "on_down", "drag_guard", function(orig_dv_down)
            return function(self_dv, button, x, y)
                orig_dv_down(self_dv, button, x, y)
                if hooks:is_mp_active() and self_dv.is_pressing and self_dv.pressed_entity then
                    local pe = self_dv.pressed_entity
                    local deny = false
                    if pe.hero and not hooks.coop:can_control_hero(hooks.coop.local_pid, pe) then
                        deny = true
                    elseif pe.soldier and pe.soldier.tower_id and game_gui.game and game_gui.game.store then
                        local tw = game_gui.game.store.entities[pe.soldier.tower_id]
                        if tw and not hooks.coop:can_control_tower(hooks.coop.local_pid, tw, "rally") then
                            deny = true
                        end
                    end
                    if deny then
                        clear_drag_state(self_dv, game_gui)
                    end
                end
            end
        end)

        hooks.wrap_once(DragEntityView, "on_up", "drag_guard", function(orig_dv_up)
            return function(self_dv, button, x, y)
                orig_dv_up(self_dv, button, x, y)
                if button == 1 then
                    clear_drag_state(self_dv, game_gui)
                end
            end
        end)

        hooks.wrap_once(DragEntityView, "on_exit", "drag_guard_exit", function(orig_dv_exit)
            return function(self_dv, ...)
                local r = orig_dv_exit(self_dv, ...)
                clear_drag_state(self_dv, game_gui)
                return r
            end
        end)

        hooks.wrap_once(DragEntityView, "update", "drag_guard", function(orig_dv_upd)
            return function(self_dv, dt)
                -- Universal (PC + Android) self-heal: never allow drag mode to linger once not pressing
                if not self_dv.is_pressing and is_gui_dragging(game_gui) then
                    clear_drag_state(self_dv, game_gui)
                    return
                end
                -- Cancel drag cleanly if pressed entity died/vanished mid-drag (prevents controller_path_direction 0/0 NaN)
                if self_dv.is_pressing and self_dv.pressed_entity then
                    local pe = self_dv.pressed_entity
                    local st = game_gui.game and game_gui.game.store
                    local gone = (not st or not st.entities or not pe.id or st.entities[pe.id] ~= pe)
                        or (pe.health and pe.health.dead)
                    if gone then
                        clear_drag_state(self_dv, game_gui)
                        return
                    end
                end
                -- Auto-clean orphaned cyan drag line if mouse button 1 is no longer held (desktop)
                if not is_android_ui() and love and love.mouse and love.mouse.isDown and not love.mouse.isDown(1) then
                    local stuck_line = self_dv.path_direction and self_dv.path_direction.selected_entity ~= nil
                    if self_dv.is_pressing or stuck_line then
                        clear_drag_state(self_dv, game_gui)
                        return
                    end
                end
                return orig_dv_upd(self_dv, dt)
            end
        end)
    end

    hooks.wrap_once(game_gui, "deselect_entity", "drag_cleanup", function(orig_desel)
        return function(self_gui, ...)
            local r = orig_desel(self_gui, ...)
            if self_gui.drag_view and self_gui.drag_view.disable_drag_line
                and not is_gui_dragging(self_gui) then
                self_gui.drag_view:disable_drag_line()
            end
            return r
        end
    end)
end

-- Pure-visual Android touch pointer guard (singleplayer + co-op, zero simulation effect):
-- Hides persistent desktop hover/target reticles (e.g. blue rally dot stuck on tapped portrait),
-- while keeping the 0.47s invalid-point red cross anchored at the tapped view coordinates.
local function install_android_pointer_guards(hooks, game_gui)
    hooks.wrap_once(game_gui, "show_invalid_point_cross", "android_ptr", function(orig_cross)
        return function(self_gui, x, y)
            local mp = is_android_ui() and self_gui and self_gui.mouse_pointer or nil
            if mp and mp.pos and not mp.ignore_update and x ~= nil and y ~= nil then
                mp.pos.x = x
                mp.pos.y = y
            end
            return orig_cross(self_gui, x, y)
        end
    end)

    if MousePointer then
        hooks.wrap_once(MousePointer, "update_pointer", "android_ptr", function(orig_upd_ptr)
            return function(self_mp, mode)
                if not is_android_ui() then
                    return orig_upd_ptr(self_mp, mode)
                end
                if self_mp.ignore_update then return end
                if self_mp.timer then
                    if type(self_mp.timer) == "table" then
                        self_mp.timer.count = 0
                        self_mp.timer.after = function() end
                    end
                    self_mp.timer = nil
                end
                if self_mp.remove_children then self_mp:remove_children() end
                self_mp.last_cursor = nil
                self_mp.hidden = true
            end
        end)

        hooks.wrap_once(MousePointer, "show_cross", "android_ptr", function(orig_show_cross)
            return function(self_mp, ...)
                if not is_android_ui() then
                    return orig_show_cross(self_mp, ...)
                end
                if self_mp.ignore_update then return end
                if self_mp.remove_children then self_mp:remove_children() end
                self_mp.last_cursor = nil
                local r = orig_show_cross(self_mp, ...)
                self_mp.last_cursor = nil
                local th = self_mp.timer
                if type(th) == "table" and type(th.after) == "function" then
                    local orig_after = th.after
                    th.after = function(...)
                        local ret = orig_after(...)
                        if self_mp.timer == th then self_mp.timer = nil end
                        self_mp.last_cursor = nil
                        self_mp.hidden = true
                        return ret
                    end
                end
                return r
            end
        end)

        hooks.wrap_once(MousePointer, "update", "android_ptr", function(orig_mp_upd)
            return function(self_mp, dt)
                if not is_android_ui() then
                    return orig_mp_upd(self_mp, dt)
                end
                if self_mp.timer ~= nil and not self_mp.hidden then
                    local super = MousePointer.super
                    if super and type(super.update) == "function" then
                        return super.update(self_mp, dt)
                    end
                    return
                end
                self_mp.hidden = true
            end
        end)
    end

    if is_android_ui() and game_gui.mouse_pointer and not game_gui.mouse_pointer.timer then
        if game_gui.mouse_pointer.remove_children then game_gui.mouse_pointer:remove_children() end
        game_gui.mouse_pointer.last_cursor = nil
        game_gui.mouse_pointer.hidden = true
    end
end

local function compute_android_hud_insets(gui)
    local sw_scr, sh_scr = tonumber(gui.w), tonumber(gui.h)
    if not (sw_scr and sh_scr) and love and love.graphics then
        if love.graphics.getDimensions then
            sw_scr, sh_scr = love.graphics.getDimensions()
        elseif love.graphics.getWidth and love.graphics.getHeight then
            sw_scr, sh_scr = love.graphics.getWidth(), love.graphics.getHeight()
        end
    end
    local sc = tonumber(gui.gui_scale)
        or (gui.window and gui.window.scale and tonumber(gui.window.scale.x)) or 1
    if not sc or sc <= 0 then sc = 1 end
    local gsw = tonumber(gui.sw) or ((sw_scr or 1024) / sc)
    local gsh = tonumber(gui.sh) or ((sh_scr or 768) / sc)
    sw_scr = sw_scr or (gsw * sc)
    sh_scr = sh_scr or (gsh * sc)

    local ins = { l = 0, r = 0, t = 0, b = 0 }
    local ok_u, ui_sprites = pcall(require, "kr_mp.ui_sprites")
    if ok_u and type(ui_sprites) == "table" and type(ui_sprites.get_safe_insets) == "function" then
        ins = ui_sprites.get_safe_insets(sw_scr, sh_scr, { is_android = true }) or ins
    end
    local win_ox = (gui.window and gui.window.origin and tonumber(gui.window.origin.x)) or 0
    local win_oy = (gui.window and gui.window.origin and tonumber(gui.window.origin.y)) or 0
    local right_lb = math.max(0, sw_scr - (win_ox + gsw * sc))
    local bot_lb = math.max(0, sh_scr - (win_oy + gsh * sc))
    local eff_l = math.max(0, (ins.l or 0) - win_ox) / sc
    local eff_r = math.max(0, (ins.r or 0) - right_lb) / sc
    local eff_t = math.max(0, (ins.t or 0) - win_oy) / sc
    local eff_b = math.max(0, (ins.b or 0) - bot_lb) / sc
    return eff_l, eff_r, eff_t, eff_b, gsw, gsh
end

-- Idempotent Android rounded-corner / cutout safe-area repositioning for FL 8.2.0 corner HUDs.
-- Never touches window.origin, gui_scale, or u2g/g2u; zero simulation impact; no-op on desktop.
local function apply_android_hud_safe_area(gui)
    if not is_android_ui() or type(gui) ~= "table" then return false end
    local eff_l, eff_r, eff_t, eff_b, gsw, gsh = compute_android_hud_insets(gui)

    if gui.hud_pause and gui.hud_pause.pos then
        gui.hud_pause.pos.x = gsw - math.max(eff_r, 34)
        gui.hud_pause.pos.y = -21 + math.max(eff_t, 12)
        gui.hud_pause._original_pos_y = nil
    end
    if gui.hud_counters and gui.hud_counters.pos then
        gui.hud_counters.pos.x = eff_l
        gui.hud_counters.pos.y = -22 + eff_t
        gui.hud_counters._original_pos_y = nil
    end

    local hb = gui.hud_bottom
    if hb then
        hud_safe_state[hb] = { eff_l = eff_l, eff_r = eff_r, eff_b = eff_b, gui = gui }
        if hb.herobar and hb.herobar.pos then
            hb.herobar.pos.x = eff_l
            hb.herobar.pos.y = gsh - eff_b
        end
        if hb.powers and hb.powers.pos then
            local base_px = (type(hb.hero_portraits) == "table" and #hb.hero_portraits > 1) and 175 or 105
            hb.powers.pos.x = base_px + eff_l
            hb.powers.pos.y = gsh - eff_b
        end
        if hb.next_wave and hb.next_wave.pos then
            hb.next_wave.pos.x = gsw + 6 - eff_r
            hb.next_wave.pos.y = gsh - eff_b
        end
    end

    if gui.android_r_button and gui.android_r_button.pos then
        gui.android_r_button.pos.x = gsw - 58 - eff_r
        gui.android_r_button.pos.y = gsh - 116 - eff_b
    end
    if gui.android_criket_z_button and gui.android_criket_z_button.pos then
        gui.android_criket_z_button.pos.x = gsw - 58 - eff_r
        gui.android_criket_z_button.pos.y = gsh - 195 - eff_b
    end
    return true
end

local function install_android_hud_safe_area_guard(hooks, game_gui)
    hooks.wrap_once(game_gui, "init", "android_safe_hud", function(orig_gui_init)
        return function(self_gui, ...)
            local r = orig_gui_init(self_gui, ...)
            apply_android_hud_safe_area(self_gui)
            return r
        end
    end)

    if type(game_gui.resize) == "function" then
        hooks.wrap_once(game_gui, "resize", "android_safe_hud", function(orig_gui_resize)
            return function(self_gui, ...)
                local r = orig_gui_resize(self_gui, ...)
                apply_android_hud_safe_area(self_gui)
                return r
            end
        end)
    end

    if HudBottomView and type(HudBottomView.add_hero) == "function" then
        hooks.wrap_once(HudBottomView, "add_hero", "android_safe_hud", function(orig_add_hero)
            return function(self_hb, ...)
                local r = orig_add_hero(self_hb, ...)
                if is_android_ui() and self_hb and self_hb.powers and self_hb.powers.pos then
                    local st = hud_safe_state[self_hb]
                    local eff_l = st and st.eff_l or nil
                    if eff_l == nil and game_gui and game_gui.hud_bottom == self_hb then
                        eff_l = compute_android_hud_insets(game_gui)
                    end
                    local base_px = (type(self_hb.hero_portraits) == "table" and #self_hb.hero_portraits > 1) and 175 or 105
                    self_hb.powers.pos.x = base_px + (eff_l or 0)
                end
                return r
            end
        end)
    end

    if is_android_ui() and game_gui.window
        and (game_gui.hud_pause or game_gui.hud_counters or game_gui.hud_bottom) then
        apply_android_hud_safe_area(game_gui)
    end
end

local function install_hud_visual_guards(hooks)
    local loadout = require("kr_mp.coop_loadout")
    if HeroPortrait and type(HeroPortrait.update) == "function" then
        hooks.wrap_once(HeroPortrait, "update", "hud_fit", function(orig_hp_upd)
            return function(self_hp, dt, ...)
                local prev_name = self_hp and self_hp.portrait_image_name
                local r = orig_hp_upd(self_hp, dt, ...)
                if self_hp and self_hp.portrait_image_name ~= prev_name then
                    loadout.fit_hero_portrait_view(self_hp)
                end
                return r
            end
        end)
    end
    if PowerButton and type(PowerButton.initialize) == "function" then
        hooks.wrap_once(PowerButton, "initialize", "hud_fit", function(orig_pb_init)
            return function(self_pb, ...)
                local r = orig_pb_init(self_pb, ...)
                loadout.fit_power_button_view(self_pb)
                return r
            end
        end)
    end
    if HeroUltimateButton and type(HeroUltimateButton.initialize) == "function" then
        hooks.wrap_once(HeroUltimateButton, "initialize", "hud_fit", function(orig_hu_init)
            return function(self_hu, ...)
                local r = orig_hu_init(self_hu, ...)
                loadout.fit_power_button_view(self_hu)
                return r
            end
        end)
    end
end

function M.install(hooks, game_gui)
    install_sim_field_guards(hooks, game_gui)
    install_local_ui_isolation(hooks, game_gui)
    install_coop_menu_guards(hooks, game_gui)
    install_drag_guards(hooks, game_gui)
    install_android_pointer_guards(hooks, game_gui)
    install_android_hud_safe_area_guard(hooks, game_gui)
    install_hud_visual_guards(hooks)
end

M.apply_android_hud_safe_area = apply_android_hud_safe_area

return M
