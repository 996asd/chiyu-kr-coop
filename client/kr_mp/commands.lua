-- Canonical Lockstep Command Queue & Table-Driven Executor
-- Shared across M0 (record/replay) and M1/M2 (LAN & Online Co-op).
local signal = require("hump.signal")
local GR = require("grid_db")
local E = require("entity_db")
local prng = require("kr_mp.prng")

local commands = {
    pending_by_tick = {}, -- [tick] = { cmd1, cmd2, ... }
    seq = 0,
    executing = false,
    orig_power_fire = {}, -- [1|2|3] = orig function
    orig_hero_ult_fire = nil, -- HeroUltimateButton.fire (FL 8.2.0 "a"/"s" slots)
    orig_c_swap_tower = nil,
    on_tower_power_upgraded = nil, -- Optional pure-UI hook notified after TW_POWER applies
    on_reset = nil,                -- Optional pure-UI hook notified when command queue resets
    coop = nil,
    lockstep = nil,
}

function commands:set_mp(coop, lockstep)
    self.coop = coop
    self.lockstep = lockstep
end

local _coop_draw = nil
local function get_coop_draw()
    if not _coop_draw then
        local ok, cd = pcall(require, "kr_mp.coop_draw")
        if ok then _coop_draw = cd end
    end
    return _coop_draw
end

local function emit_peer_intent(ctx, kind, wx, wy, label, from_wx, from_wy)
    if not (ctx and ctx.mp_on and ctx.coop and ctx.pid ~= ctx.coop.local_pid) then return end
    if ctx.cmds and ctx.cmds.lockstep and ctx.cmds.lockstep:is_catching_up() then return end
    if type(wx) ~= "number" or type(wy) ~= "number" then return end
    local cd = get_coop_draw()
    if cd and cd.push_peer_intent then
        cd.push_peer_intent(ctx.pid, kind, wx, wy, label, from_wx, from_wy)
    end
end

-- Single source of truth for elastic gold-transfer resolution:
-- supports positive integer amount, "half" (half of available purse, min 1), or "gap" (active teammate gold-gap request).
function commands.resolve_send_gold_amount(arg, avail_gold, gap_info)
    local avail = math.max(0, math.floor((tonumber(avail_gold) or 0) + 0.5))
    if avail < 1 then
        return 0, "insufficient"
    end
    if arg == "half" then
        return math.max(1, math.min(avail, math.floor(avail / 2))), "half"
    elseif arg == "gap" then
        local gap = gap_info
        if gap == nil then
            local cd = get_coop_draw()
            gap = (cd and cd.get_active_gold_gap) and cd.get_active_gold_gap() or nil
        end
        local need = gap and math.floor((tonumber(gap.needed) or 0) + 0.5) or 0
        if need < 1 then
            return 0, "no_gap"
        end
        return math.max(1, math.min(avail, need)), "gap"
    end
    local raw = (arg == nil) and 50 or tonumber(arg)
    if not raw or raw ~= raw or raw < 1 then
        return 0, "invalid"
    end
    return math.max(1, math.min(avail, math.floor(raw + 0.5))), "amount"
end

-- 2A<->2B Contract: Elastic gold transfer enqueue helper (supports both dot and colon invocation).
function commands.send_gold(arg1, arg2)
    local arg = (arg1 == commands) and arg2 or arg1
    local ls, cp = commands.lockstep, commands.coop
    if not (ls and ls:is_active() and cp and cp:is_active()) then
        return false, 0, "inactive"
    end
    local ov = cp.overlay or ls.overlay
    if cp.econ_mode ~= "independent" then
        if ov and ov.show_toast then ov:show_toast("共享金库模式下无需转账！", 2.0) end
        return false, 0, "shared_econ"
    end
    local avail = cp:get_player_gold(cp.local_pid)
    local amt, reason = commands.resolve_send_gold_amount(arg, avail)
    if amt < 1 then
        if ov and ov.show_toast then
            if reason == "no_gap" then
                ov:show_toast("当前没有待凑齐的队友缺口求援！", 2.0)
            elseif reason == "insufficient" then
                ov:show_toast("金币不足，无法向队友转账！", 2.0)
            end
        end
        return false, 0, reason
    end
    local ok = ls:queue_local_command({ op = "SEND_GOLD", amount = amt }) == true
    return ok, ok and amt or 0, reason
end

commands.enqueue_send_gold = commands.send_gold

-- Single source of truth for one-way tower ownership cede (Red/Blue exclusive mode only; zero gold/refund touch).
function commands.can_cede_tower(coop, store, pid, e)
    if not (coop and coop:is_active()) then return false, "inactive" end
    if coop.tower_mode ~= "owned" then return false, "not_owned_mode" end
    if pid ~= 1 and pid ~= 2 then return false, "invalid_actor" end
    if not (e and e.tower and not e._kr_mp_local and not e.pending_removal) then return false, "invalid_entity" end
    if store and store.entities and store.entities[e.id] ~= e then return false, "not_in_store" end
    if e.tower.type == "build_animation" then return false, "building" end
    if e.tower.sell or e.tower.destroy or e.tower.upgrade_to or e.tower.slot_detached then
        return false, "busy_or_detached"
    end
    if commands.is_tower_action_blocked(e, store) then return false, "blocked" end
    if e._mp_owner ~= pid then return false, "not_owner" end
    return true
end

-- Enqueue lightweight deterministic one-way tower ownership transfer (op="TW_CEDE", eid=<id>).
function commands.cede_tower(arg1, arg2)
    local target = (arg1 == commands) and arg2 or arg1
    local ls, cp = commands.lockstep, commands.coop
    if not (ls and ls:is_active() and cp and cp:is_active()) then return false, "inactive" end
    local st = game and game.store
    local e = nil
    if type(target) == "table" then
        e = target
    elseif tonumber(target) and st and st.entities then
        e = st.entities[tonumber(target)]
    elseif target == nil and game and game.game_gui then
        e = game.game_gui.selected_entity
    end
    local ok_can, reason = commands.can_cede_tower(cp, st, cp.local_pid, e)
    if not ok_can then return false, reason end
    local queued = ls:queue_local_command({ op = "TW_CEDE", eid = e.id }) == true
    if queued and not (ls.is_catching_up and ls:is_catching_up()) and e.pos then
        local cd = get_coop_draw()
        if cd and cd.push_local_feedback then
            cd.push_local_feedback("build", e.pos.x, e.pos.y, "移交塔权")
        end
    end
    return queued, queued and e.id or "queue_failed"
end

commands.enqueue_cede_tower = commands.cede_tower

local function q2(v)
    if not v then return 0 end
    return math.floor(v * 100 + 0.5) / 100
end

function commands.quantize(v)
    return q2(v)
end

-- Single source of truth for tower power upgrade cost (shared by hooks_gui_actions and TW_POWER).
function commands.get_tower_power_cost(entity, power, next_lvl)
    local ttype = entity and entity.tower and entity.tower.type
    if (ttype == "barracks_stage_19" or ttype == "update_1_hunter_outpost") and type(power.price) == "table" then
        return power.price[math.min(next_lvl, power.max_level)] or 0
    end
    return (next_lvl == 1) and power.price_base or power.price_inc
end

local TOWER_SWAP_CONTROLLERS = {
    controller_tower_swap = true,
    controller_tower_swap_overseer = true,
    royal_archers_tower_combination_controller = true,
}

function commands.is_tower_swap_controller(e)
    return e ~= nil and type(e.template_name) == "string" and TOWER_SWAP_CONTROLLERS[e.template_name] == true
end

-- Unique physical pad key: FL 8.2.0 has maps (e.g. Level 90) where distinct pads share a holder_id,
-- whereas pos (x, y) is always cloned verbatim by tower_upgrade / controller_tower_swap.
function commands.get_tower_pad_key(e)
    if not e then return nil end
    local p = e.pos
    if p and p.x and p.y then
        return string.format("p:%d:%d", math.floor(p.x + 0.5), math.floor(p.y + 0.5))
    end
    local hid = e.tower and e.tower.holder_id
    if hid ~= nil then
        return "h:" .. tostring(hid)
    end
    return nil
end

function commands.is_holder_swap_locked(store, e)
    local pkey = commands.get_tower_pad_key(e)
    return pkey ~= nil and store ~= nil and store._kr_mp_locked_holders ~= nil
        and store._kr_mp_locked_holders[pkey] ~= nil
end

-- Single source of truth for whether a tower/holder must reject player actions
-- (e.g. locked by an active multi-tick swap/combination controller or disabled by boss swap).
function commands.is_tower_action_blocked(e, store)
    if not e or e.pending_removal or e._kr_mp_swap_locked ~= nil then
        return true
    end
    if e.ui and e.ui.can_click == false then
        return true
    end
    if store and commands.is_holder_swap_locked(store, e) then
        return true
    end
    return false
end

function commands.can_swap_tower_entity(store, e)
    if not (e and e.tower and e.id ~= nil and store and store.entities and store.entities[e.id] == e) then
        return false
    end
    if e._kr_mp_local or e.pending_removal or e._kr_mp_swap_locked ~= nil then
        return false
    end
    if e.tower.type == "build_animation" then
        return false
    end
    if e.tower.upgrade_to or e.tower.sell or e.tower.destroy then
        return false
    end
    if e.tower.blocked or (e.tower_holder and e.tower_holder.blocked) then
        return false
    end
    if e.cannot_be_swapped or e.tower.can_be_sold == false or e.tower.slot_detached then
        return false
    end
    if not e.ui or e.ui.can_click == false then
        return false
    end
    if commands.is_holder_swap_locked(store, e) then
        return false
    end
    return true
end

function commands.can_swap_towers(store, e1, e2)
    if not (e1 and e2 and e1 ~= e2) then
        return false
    end
    if not (commands.can_swap_tower_entity(store, e1) and commands.can_swap_tower_entity(store, e2)) then
        return false
    end
    local p1, p2 = commands.get_tower_pad_key(e1), commands.get_tower_pad_key(e2)
    if p1 ~= nil and p1 == p2 then
        return false
    end
    return true
end

-- Acquire deterministic exclusive locks on both towers & their pads for a swap/combination controller.
-- Allows boss-initiated swaps (where tower.blocked / ui.can_click=false were already set by the boss)
-- while rejecting any stale, upgrading, selling, building, or already-locked targets.
function commands.acquire_tower_controller_lock(store, ctrl)
    if not (store and ctrl) then return false end
    if ctrl._kr_mp_lock_acquired then return true end
    local t1, t2 = ctrl.tower_1, ctrl.tower_2
    local ents = store.entities
    local valid = t1 ~= nil and t2 ~= nil and t1 ~= t2
        and t1.tower ~= nil and t2.tower ~= nil
        and ents ~= nil and ents[t1.id] == t1 and ents[t2.id] == t2
        and not t1.pending_removal and not t2.pending_removal
        and t1._kr_mp_swap_locked == nil and t2._kr_mp_swap_locked == nil
        and t1.tower.type ~= "build_animation" and t2.tower.type ~= "build_animation"
        and not (t1.tower.upgrade_to or t1.tower.sell or t1.tower.destroy or t1.tower.slot_detached)
        and not (t2.tower.upgrade_to or t2.tower.sell or t2.tower.destroy or t2.tower.slot_detached)
    local p1 = valid and commands.get_tower_pad_key(t1) or nil
    local p2 = valid and commands.get_tower_pad_key(t2) or nil
    local locked_h = store._kr_mp_locked_holders
    if valid and ((p1 ~= nil and p1 == p2)
        or (locked_h and ((p1 ~= nil and locked_h[p1] ~= nil) or (p2 ~= nil and locked_h[p2] ~= nil)))) then
        valid = false
    end
    if not valid then
        ctrl.tower_1 = nil
        ctrl.tower_2 = nil
        return false
    end
    local tok = ctrl.id or ctrl
    t1._kr_mp_swap_locked = tok
    t2._kr_mp_swap_locked = tok
    if t1.ui then t1.ui.can_click = false end
    if t2.ui then t2.ui.can_click = false end
    if not locked_h then
        locked_h = {}
        store._kr_mp_locked_holders = locked_h
    end
    if p1 ~= nil then locked_h[p1] = tok end
    if p2 ~= nil then locked_h[p2] = tok end
    ctrl._kr_mp_locked_t1 = t1
    ctrl._kr_mp_locked_t2 = t2
    ctrl._kr_mp_locked_h1 = p1
    ctrl._kr_mp_locked_h2 = p2
    ctrl._kr_mp_lock_token = tok
    ctrl._kr_mp_lock_acquired = true
    return true
end

function commands.release_tower_controller_lock(store, ctrl, only_holder_id)
    if not ctrl or not ctrl._kr_mp_lock_acquired then return end
    local tok = ctrl._kr_mp_lock_token
    local locked_h = store and store._kr_mp_locked_holders
    if only_holder_id ~= nil then
        if locked_h and locked_h[only_holder_id] == tok then
            locked_h[only_holder_id] = nil
        end
        return
    end
    local t1, t2 = ctrl._kr_mp_locked_t1, ctrl._kr_mp_locked_t2
    if t1 and t1._kr_mp_swap_locked == tok then t1._kr_mp_swap_locked = nil end
    if t2 and t2._kr_mp_swap_locked == tok then t2._kr_mp_swap_locked = nil end
    if locked_h then
        if ctrl._kr_mp_locked_h1 ~= nil and locked_h[ctrl._kr_mp_locked_h1] == tok then
            locked_h[ctrl._kr_mp_locked_h1] = nil
        end
        if ctrl._kr_mp_locked_h2 ~= nil and locked_h[ctrl._kr_mp_locked_h2] == tok then
            locked_h[ctrl._kr_mp_locked_h2] = nil
        end
    end
    ctrl._kr_mp_lock_acquired = nil
end

-- Single source of truth for free tower-holder placement validation (shared by PickView and TW_FREE_HOLDER).
function commands.can_place_free_holder(store, wx, wy)
    if not store or not E or not wx or not wy then return false end
    local tpl = E:get_template("tower_holder")
    local rect = tpl and tpl.ui and tpl.ui.click_rect
    if not rect then return true end
    local ok_p, P = pcall(require, "path_db")
    local ok_b, bit_mod = pcall(require, "bit")
    local rx, ry, rw, rh = rect.pos.x, rect.pos.y, rect.size.x, rect.size.y
    local asp = ASPECT or 0.7
    local tmask = (ok_b and bit_mod and bit_mod.bor)
        and bit_mod.bor(TERRAIN_LAND or 1, TERRAIN_ICE or 4)
        or ((TERRAIN_LAND or 1) + (TERRAIN_ICE or 4))
    if GR and GR.cell_is and GR.cell_is_only and ok_p and P and P.valid_node_nearby then
        local pts = {
            { wx + rx + rw * 0.5, wy + ry + rh * 0.5 },
            { wx + rx + rw * 0.5, wy + ry + 0.5 * (1 - asp) * rh },
            { wx + rx + rw * 0.5, wy + ry + 0.5 * (1 + asp) * rh },
            { wx + rx,            wy + ry + rh * 0.5 },
            { wx + rx + rw,       wy + ry + rh * 0.5 },
        }
        for i = 1, #pts do
            local px, py = pts[i][1], pts[i][2]
            if not (GR:cell_is(px, py, tmask) and GR:cell_is_only(px, py, tmask) and not P:valid_node_nearby(px, py, nil, NF_RALLY)) then
                return false
            end
        end
    end
    local cx, cy = wx + rx, wy + ry
    local function overlaps(ent)
        if not ent or ent._kr_mp_local or ent.pending_removal or ent.enemy or ent.soldier
            or not ent.pos or not ent.ui or not ent.ui.click_rect then
            return false
        end
        local o = ent.ui.click_rect
        local ox, oy, ow, oh = ent.pos.x + o.pos.x, ent.pos.y + o.pos.y, o.size.x, o.size.y
        return cx < ox + ow and cx + rw > ox and cy < oy + oh and cy + rh > oy
    end
    for _, ent in pairs(store.entities or {}) do
        if overlaps(ent) then return false end
    end
    for _, ent in ipairs(store.pending_inserts or {}) do
        if overlaps(ent) then return false end
    end
    return true
end

function commands:reset()
    self.pending_by_tick = {}
    self.seq = 0
    self.executing = false
    if self.on_reset then
        pcall(self.on_reset)
    end
end

function commands:enqueue(target_tick, cmd)
    self.seq = self.seq + 1
    cmd.tick = target_tick
    cmd.seq = self.seq
    if cmd.wx then cmd.wx = q2(cmd.wx) end
    if cmd.wy then cmd.wy = q2(cmd.wy) end

    local bucket = self.pending_by_tick[target_tick]
    if not bucket then
        bucket = {}
        self.pending_by_tick[target_tick] = bucket
    end
    bucket[#bucket + 1] = cmd
    return cmd
end

function commands:load_schedule(cmd_list)
    self:reset()
    for _, c in ipairs(cmd_list or {}) do
        local bucket = self.pending_by_tick[c.tick]
        if not bucket then
            bucket = {}
            self.pending_by_tick[c.tick] = bucket
        end
        bucket[#bucket + 1] = c
    end
end

function commands:flush_tick(tick, game_ref, boot_ref)
    local bucket = self.pending_by_tick[tick]
    if not bucket then
        return 0
    end
    self.pending_by_tick[tick] = nil

    local executed = 0
    self.executing = true
    for i = 1, #bucket do
        local cmd = bucket[i]
        if boot_ref and boot_ref.diagnostics then
            boot_ref.diagnostics:on_command_exec(tick, cmd)
        end
        local ok, err = pcall(self.execute, self, cmd, game_ref, boot_ref)
        if not ok then
            if boot_ref then
                boot_ref:log("CMD EXEC ERROR tick=%d op=%s err=%s", tick, tostring(cmd.op), tostring(err))
            end
        else
            executed = executed + 1
        end
    end
    self.executing = false
    return executed
end

local HANDLERS = {}

function HANDLERS.TW_UPGRADE(ctx, cmd)
    local e = ctx.store.entities[cmd.id]
    if not (e and e.tower) then return end
    if commands.is_tower_action_blocked(e, ctx.store) then return end
    if e.tower.type == "build_animation" then return end
    if e.tower.upgrade_to or e.tower.sell or e.tower.destroy then return end
    if ctx.mp_on then
        if not ctx.coop:can_control_tower(ctx.pid, e, "upgrade") then return end
        local price = ctx.coop:get_upgrade_price(e, cmd.arg)
        if not ctx.coop:reserve_tick_gold(ctx.pid, price) then return end
        e.tower._mp_actor = ctx.pid
    end
    e.tower.upgrade_to = cmd.arg
    signal.emit("tower-built")
    emit_peer_intent(ctx, "peer_build", e.pos and e.pos.x, e.pos and e.pos.y, "建/升塔")
end

function HANDLERS.TW_SELL(ctx, cmd)
    local e = ctx.store.entities[cmd.id]
    if not (e and e.tower) then return end
    if commands.is_tower_action_blocked(e, ctx.store) then return end
    if e.tower.type == "build_animation" or e.tower.can_be_sold == false or e.tower.slot_detached then return end
    if e.tower.sell or e.tower.destroy or e.tower.upgrade_to then return end
    if ctx.mp_on then
        if not ctx.coop:can_control_tower(ctx.pid, e, "sell") then return end
        e.tower._mp_actor = ctx.pid
    end
    e.tower.sell = true
end

function HANDLERS.TW_POWER(ctx, cmd)
    local e = ctx.store.entities[cmd.id]
    local power = e and e.powers and e.powers[cmd.arg]
    if not power then return end
    if commands.is_tower_action_blocked(e, ctx.store) then return end
    if e.tower and (e.tower.sell or e.tower.destroy or e.tower.upgrade_to) then return end
    if ctx.mp_on and not ctx.coop:can_control_tower(ctx.pid, e, "power") then return end
    if power.level >= power.max_level then return end

    local next_lvl = power.level + 1
    local spent = commands.get_tower_power_cost(e, power, next_lvl)
    local ok_gold = ctx.mp_on
        and ctx.coop:can_afford(ctx.pid, spent + ctx.coop:get_tick_reserved_gold(ctx.pid))
        or (ctx.store.player_gold >= spent)
    if not ok_gold then return end

    power.level = next_lvl
    power.changed = true
    if ctx.mp_on then
        ctx.coop:spend_gold(ctx.pid, spent)
        ctx.store.player_gold = ctx.coop:get_canonical_gold()
    else
        ctx.store.player_gold = ctx.store.player_gold - spent
    end
    e.tower.spent = (e.tower.spent or 0) + spent
    if power.show_rally then
        e.tower.show_rally = true
    end
    signal.emit("tower-power-upgraded", e, power)
    if commands.on_tower_power_upgraded then
        pcall(commands.on_tower_power_upgraded, e, cmd.arg, power, ctx.pid)
    end
    emit_peer_intent(ctx, "peer_build", e.pos and e.pos.x, e.pos and e.pos.y, "升塔技")
end

function HANDLERS.TW_RALLY(ctx, cmd)
    local e = ctx.store.entities[cmd.id]
    if not (e and e.barrack) then return end
    if commands.is_tower_action_blocked(e, ctx.store) then return end
    if e.tower and (e.tower.sell or e.tower.destroy or e.tower.upgrade_to) then return end
    if ctx.mp_on and not ctx.coop:can_control_tower(ctx.pid, e, "rally") then return end
    e.barrack.rally_pos = { x = cmd.wx, y = cmd.wy }
    e.barrack.rally_new = true
    emit_peer_intent(ctx, "peer_rally", cmd.wx, cmd.wy, "调整集结", e.pos and e.pos.x, e.pos and e.pos.y)
end

function HANDLERS.TW_BUY_SOLDIER(ctx, cmd)
    local e = ctx.store.entities[cmd.id]
    if not (e and e.barrack) then return end
    if commands.is_tower_action_blocked(e, ctx.store) then return end
    if e.tower and (e.tower.sell or e.tower.destroy or e.tower.upgrade_to) then return end
    if ctx.mp_on then
        if not ctx.coop:can_control_tower(ctx.pid, e, "buy_soldier") then return end
        local nt = cmd.arg and E:get_template(cmd.arg)
        local price = (nt and nt.unit and tonumber(nt.unit.price)) or 0
        if price > 0 and not ctx.coop:reserve_tick_gold(ctx.pid, price) then return end
    end
    e._mp_actor = ctx.pid
    e.barrack.unit_bought = cmd.arg
end

function HANDLERS.TW_CHANGE_MODE(ctx, cmd)
    local e = ctx.store.entities[cmd.id]
    if not (e and e.tower) then return end
    if commands.is_tower_action_blocked(e, ctx.store) then return end
    if e.tower.sell or e.tower.destroy or e.tower.upgrade_to then return end
    if ctx.mp_on and not ctx.coop:can_control_tower(ctx.pid, e, "mode") then return end
    e.change_mode = true
end

function HANDLERS.TW_SWAP(ctx, cmd)
    local e1 = ctx.store.entities[cmd.id1]
    local e2 = ctx.store.entities[cmd.id2]
    if not commands.can_swap_towers(ctx.store, e1, e2) then return end
    if ctx.mp_on and (not ctx.coop:can_control_tower(ctx.pid, e1, "swap")
        or not ctx.coop:can_control_tower(ctx.pid, e2, "swap")) then
        return
    end
    local controller = E:create_entity("controller_tower_swap")
    controller.tower_1 = e1
    controller.tower_2 = e2
    controller._mp_actor = ctx.pid
    if not commands.acquire_tower_controller_lock(ctx.store, controller) then
        return
    end
    ctx.game.simulation:insert_entity(controller)
end

-- P2-5: Red/Blue exclusive mode one-way tower ownership transfer (strictly zero gold/refund ledger mutation!)
function HANDLERS.TW_CEDE(ctx, cmd)
    if not (ctx.mp_on and ctx.coop) then return end
    local eid = cmd.eid or cmd.id
    local e = eid and ctx.store.entities[eid]
    local actor = ctx.pid
    if not commands.can_cede_tower(ctx.coop, ctx.store, actor, e) then return end
    local new_owner = 3 - actor
    e._mp_owner = new_owner
    if e.tower._mp_actor == actor then
        e.tower._mp_actor = new_owner
    end
    if not (ctx.cmds.lockstep and ctx.cmds.lockstep:is_catching_up()) then
        if e.pos then
            local cd = get_coop_draw()
            if cd and cd.push_peer_intent then
                cd.push_peer_intent(new_owner, "tower_cede", e.pos.x, e.pos.y, "已接管塔")
            end
        end
        local ov = ctx.coop.overlay
        if ov and ov.show_toast then
            local msg = (ctx.coop.local_pid == actor)
                and string.format("已将防御塔移交给 %dP 队友托管！", new_owner)
                or string.format("%dP 队友将一座防御塔移交给你托管！", actor)
            ov:show_toast(msg, 2.8)
        end
        if ctx.gui and ctx.gui.selected_entity == e and ctx.coop.local_pid == actor and ctx.gui.deselect_entity then
            local hk = package.loaded["kr_mp.hooks"]
            if hk and hk.local_entity_depth ~= nil then
                hk.local_entity_depth = hk.local_entity_depth + 1
            end
            prng:enter_visual()
            pcall(ctx.gui.deselect_entity, ctx.gui)
            prng:exit_visual()
            if hk and hk.local_entity_depth ~= nil then
                hk.local_entity_depth = math.max(0, hk.local_entity_depth - 1)
            end
        end
    end
end

function HANDLERS.TW_USER_SEL(ctx, cmd)
    local e = ctx.store.entities[cmd.id]
    if not (e and e.user_selection) then return end
    if commands.is_tower_action_blocked(e, ctx.store) then return end
    if e.tower and (e.tower.sell or e.tower.destroy or e.tower.upgrade_to) then return end
    if ctx.mp_on and not ctx.coop:can_control_tower(ctx.pid, e, "user_sel") then return end
    local us = e.user_selection
    local phase = cmd.phase
    if ctx.mp_on then
        local cost = 0
        if phase == "repair" and e.repair and not e.repair.active then
            cost = tonumber(e.repair.cost) or 0
        elseif phase == "custom" and e.tower_action and not e.tower_action.active then
            cost = tonumber(e.tower_action.cost) or 0
        elseif (phase == "buy_attack_instant" or phase == "buy_attack_start")
            and e.attacks and e.attacks.list and cmd.arg and e.attacks.list[cmd.arg] then
            cost = tonumber(e.attacks.list[cmd.arg].price) or 0
        elseif phase == "point_confirm" and e.attacks and e.attacks.list then
            local atk_key = us.arg
            local atk = (atk_key ~= nil and e.attacks.list[atk_key]) or nil
            if not atk and atk_key == nil and #e.attacks.list == 1 and e.attacks.list[1] and e.attacks.list[1].price then
                atk = e.attacks.list[1]
            end
            if atk then
                cost = tonumber(atk.price) or 0
            end
        end
        if cost > 0 and not ctx.coop:reserve_tick_gold(ctx.pid, cost) then
            if phase == "point_confirm" then
                us.in_progress = false
                us.new_pos = nil
                us.arg = nil
            end
            return
        end
    end
    e._mp_actor = ctx.pid
    if phase == "free" then
        us.in_progress = true; us.arg = cmd.arg; us.new_pos = nil
    elseif phase == "repair" then
        us.in_progress = true
    elseif phase == "point_start" then
        us.in_progress = true; us.new_pos = nil
    elseif phase == "buy_attack_instant" then
        us.arg = cmd.arg
    elseif phase == "buy_attack_start" then
        us.in_progress = true; us.arg = cmd.arg; us.new_pos = nil
    elseif phase == "point_confirm" then
        us.in_progress = false; us.new_pos = { x = cmd.wx, y = cmd.wy }
    elseif phase == "cancel" then
        us.in_progress = false; us.new_pos = nil
    elseif phase == "custom" then
        us.in_progress = true; us.arg = cmd.arg
    end
end

function HANDLERS.TW_FREE_HOLDER(ctx, cmd)
    local store = ctx.store
    if not commands.can_place_free_holder(store, cmd.wx, cmd.wy) then return end
    local terrain_style = store.terrain_style or 1
    local max_holder_id = 0
    local function inspect_holder(ent)
        if ent and ent.tower and not ent._kr_mp_local then
            terrain_style = ent.tower.terrain_style or terrain_style
            max_holder_id = math.max(max_holder_id, tonumber(ent.tower.holder_id) or 0)
        end
    end
    for _, ent in pairs(store.entities) do inspect_holder(ent) end
    for _, ent in ipairs(store.pending_inserts or {}) do inspect_holder(ent) end
    local kr6_holder = terrain_style >= 46 and terrain_style <= 64 and terrain_style ~= 50
    local holder = E:create_entity(kr6_holder and "tower_holder_kr6" or "tower_holder")
    if not holder then return end
    holder.pos = { x = cmd.wx, y = cmd.wy }
    holder.tower.holder_id = tostring(max_holder_id + 1)
    holder.tower.terrain_style = terrain_style
    holder.tower.default_rally_pos = { x = cmd.wx, y = cmd.wy + 50 }
    local base_sprite = holder.render and holder.render.sprites and holder.render.sprites[1]
    if base_sprite and type(base_sprite.name) == "string" and string.find(base_sprite.name, "%%") then
        base_sprite.name = string.format(base_sprite.name, terrain_style)
    end
    ctx.game.simulation:insert_entity(holder)
    emit_peer_intent(ctx, "peer_build", cmd.wx, cmd.wy, "新增塔位")
end

function HANDLERS.HERO_RALLY(ctx, cmd)
    local e = ctx.store.entities[cmd.id]
    if not (e and e.nav_rally and e.nav_grid) then return end
    if ctx.mp_on and not ctx.coop:can_control_hero(ctx.pid, e) then return end
    if not e.nav_grid.ignore_waypoints then
        e.nav_grid.waypoints = GR:find_waypoints(
            e.pos, e.nav_rally.pos, { x = cmd.wx, y = cmd.wy }, e.nav_grid.valid_terrains, true
        )
    end
    e.nav_rally.new = true
    e.nav_rally.pos = { x = cmd.wx, y = cmd.wy }
    e.nav_rally.center = { x = cmd.wx, y = cmd.wy }
    emit_peer_intent(ctx, "peer_move", cmd.wx, cmd.wy, "英雄移动", e.pos and e.pos.x, e.pos and e.pos.y)
end

function HANDLERS.REINF_RALLY(ctx, cmd)
    local store = ctx.store
    local targets = {}
    local sid = cmd.sid
    local e0 = cmd.id and store.entities[cmd.id]
    if not sid and e0 and e0.reinforcement and e0.reinforcement.squad_id then
        sid = e0.reinforcement.squad_id
    end
    if sid then
        for _, ee in pairs(store.entities) do
            if ee and not ee._kr_mp_local and ee.reinforcement and ee.reinforcement.squad_id == sid
                and ee.nav_rally and ee.nav_grid and not (ee.health and ee.health.dead) then
                targets[#targets + 1] = ee
            end
        end
        table.sort(targets, function(a, b) return (a.id or 0) < (b.id or 0) end)
    elseif e0 and e0.reinforcement and e0.nav_rally and e0.nav_grid and not (e0.health and e0.health.dead) then
        targets[1] = e0
    end
    for i = 1, #targets do
        local ee = targets[i]
        if not ee.nav_grid.ignore_waypoints then
            local wp = GR:find_waypoints(
                ee.pos, ee.nav_rally.pos, { x = cmd.wx, y = cmd.wy }, ee.nav_grid.valid_terrains, true
            )
            if not wp and ee.nav_rally.center then
                wp = GR:find_waypoints(
                    ee.pos, ee.nav_rally.center, { x = cmd.wx, y = cmd.wy }, ee.nav_grid.valid_terrains, true
                )
            end
            ee.nav_grid.waypoints = wp or {}
        end
        local ox = (ee.nav_rally.pos and ee.nav_rally.center) and (ee.nav_rally.pos.x - ee.nav_rally.center.x) or 0
        local oy = (ee.nav_rally.pos and ee.nav_rally.center) and (ee.nav_rally.pos.y - ee.nav_rally.center.y) or 0
        ee.nav_rally.new = true
        ee.nav_rally.center = { x = cmd.wx, y = cmd.wy }
        ee.nav_rally.pos = { x = cmd.wx + ox, y = cmd.wy + oy }
    end
    if #targets > 0 then
        local src = targets[1]
        emit_peer_intent(ctx, "peer_rally", cmd.wx, cmd.wy, "援军移动", src and src.pos and src.pos.x, src and src.pos and src.pos.y)
    end
end

function HANDLERS.POWER_FIRE(ctx, cmd)
    local gui = ctx.gui
    if not gui then return end
    if ctx.mp_on and not ctx.coop:can_use_power(ctx.pid, cmd.idx) then return end
    local btn = gui["power_" .. tostring(cmd.idx)]
    local orig_fn = (cmd.idx == "a" or cmd.idx == "s")
        and ctx.cmds.orig_hero_ult_fire
        or ctx.cmds.orig_power_fire[cmd.idx]
    if not (btn and orig_fn) then return end

    local slot_info = ctx.mp_on and ctx.coop:get_power_slot_info(cmd.idx) or nil
    local is_indep_reinf = (slot_info and slot_info.kind == "reinforcement") or (not slot_info and cmd.idx == 2)

    -- Deterministic squad_id tagging so G1-G4 reinforcements spawned in one cast move together
    local prev_reinf_sid = ctx.store._kr_mp_active_reinf_squad_id
    local prev_pending_n = type(ctx.store.pending_inserts) == "table" and #ctx.store.pending_inserts or 0
    local reinf_sid = nil
    if is_indep_reinf then
        ctx.store._kr_mp_reinf_squad_seq = (ctx.store._kr_mp_reinf_squad_seq or 0) + 1
        reinf_sid = 90000000 + ctx.store._kr_mp_reinf_squad_seq
        ctx.store._kr_mp_active_reinf_squad_id = reinf_sid
    end

    local fired_cd = nil
    local function invoke_power()
        if ctx.mp_on and ctx.pid ~= ctx.coop.local_pid then
            -- Remote player fired power: never interrupt local targeting or local independent reinforcement cooldown
            local orig_set_mode = gui.set_mode
            local saved_btn_mode = btn.mode
            local saved_cd_time = btn.cooldown_time
            local saved_cd_start = btn.cooldown_view and btn.cooldown_view.start_ts
            local saved_cd_sy = btn.cooldown_view and btn.cooldown_view.scale and btn.cooldown_view.scale.y
            local saved_cd_hidden = btn.cooldown_view and btn.cooldown_view.hidden
            local saved_disabled = btn._disabled
            gui.set_mode = function() end
            local ok_i, err_i = pcall(orig_fn, btn, cmd.wx, cmd.wy)
            gui.set_mode = orig_set_mode
            fired_cd = tonumber(btn.cooldown_time)
            if is_indep_reinf then
                local S_mod = require("sound_db")
                local orig_sq = S_mod and S_mod.queue
                if S_mod and orig_sq then S_mod.queue = function() end end
                if btn.set_mode then pcall(btn.set_mode, btn, saved_btn_mode) end
                if S_mod and orig_sq then S_mod.queue = orig_sq end
                btn.cooldown_time = saved_cd_time
                if btn.cooldown_view then
                    btn.cooldown_view.start_ts = saved_cd_start
                    if saved_cd_hidden ~= nil then btn.cooldown_view.hidden = saved_cd_hidden end
                    if btn.cooldown_view.scale and saved_cd_sy ~= nil then btn.cooldown_view.scale.y = saved_cd_sy end
                end
                if saved_disabled ~= nil then btn._disabled = saved_disabled end
            end
            if not ok_i then error(err_i) end
        else
            orig_fn(btn, cmd.wx, cmd.wy)
            fired_cd = tonumber(btn.cooldown_time)
        end
    end

    local ok_p, err_p
    if ctx.mp_on and is_indep_reinf then
        ok_p, err_p = ctx.coop:with_power_context(ctx.pid, invoke_power)
    else
        ok_p, err_p = pcall(invoke_power)
    end

    if is_indep_reinf then
        ctx.store._kr_mp_active_reinf_squad_id = prev_reinf_sid
        local pend = ctx.store.pending_inserts
        if reinf_sid and type(pend) == "table" then
            for pi = prev_pending_n + 1, #pend do
                local pe = pend[pi]
                if pe and not pe._kr_mp_local and pe.reinforcement and not pe.reinforcement.squad_id then
                    pe.reinforcement.squad_id = reinf_sid
                end
            end
        end
    end
    if not ok_p then error(err_p) end
    local is_spell_power = (slot_info and (slot_info.kind == "shared_spell" or slot_info.kind == "spell"))
        or (not slot_info and cmd.idx == 1)
    if is_spell_power and ctx.store and ctx.store.level
        and type(ctx.store.level.fn_can_power) == "function"
        and type(cmd.wx) == "number" and type(cmd.wy) == "number" then
        local prev_sync_exec = ctx.store._kr_mp_sync_power_exec
        ctx.store._kr_mp_sync_power_exec = true
        pcall(ctx.store.level.fn_can_power, ctx.store.level, ctx.store, GUI_MODE_POWER_1 or "POWER_1", { x = cmd.wx, y = cmd.wy })
        ctx.store._kr_mp_sync_power_exec = prev_sync_exec
    end
    if ctx.mp_on then
        ctx.coop:on_power_fired(ctx.pid, cmd.idx, fired_cd or btn)
        local lbl = is_indep_reinf and "援军" or ((slot_info and slot_info.kind == "hero_ult") and "英雄大招" or "天灾法术")
        emit_peer_intent(ctx, "peer_cast", cmd.wx, cmd.wy, lbl)
    end
end

function HANDLERS.SEND_WAVE(ctx)
    local first_wave = (ctx.store and (tonumber(ctx.store.wave_group_number) or 0) == 0)
    ctx.store.send_next_wave = true
    if ctx.mp_on and not (ctx.cmds.lockstep and ctx.cmds.lockstep:is_catching_up()) then
        local ov = ctx.coop and ctx.coop.overlay
        if ov and ov.show_toast then
            local msg = first_wave
                and string.format("%dP 开启了第 1 波战斗！", ctx.pid)
                or string.format("%dP 提前召唤了下一波！", ctx.pid)
            ov:show_toast(msg, 2.2)
        end
    end
end

function HANDLERS.CLICK_ENTITY(ctx, cmd)
    local e = ctx.store.entities[cmd.id]
    if not (e and e.ui) then return end
    local mp_on = ctx.mp_on
    if mp_on and e.ui.can_click then
        local cost = (e.direct_activate ~= false) and (tonumber(e.cost or e.price) or 0) or 0
        if cost > 0 and not ctx.coop:reserve_tick_gold(ctx.pid, cost) then
            return
        end
    end
    if type(e.ui.click_proxies) == "table" then
        for i = 1, #e.ui.click_proxies do
            local cp = e.ui.click_proxies[i]
            if cp and cp.ui and cp.ui.can_click then
                if mp_on then
                    cp._mp_actor = ctx.pid
                    cp._mp_click_ephemeral = true
                end
                cp.ui.clicked = true
            end
        end
    end
    if e.ui.can_click then
        if mp_on then
            e._mp_actor = ctx.pid
            e._mp_click_ephemeral = true
        end
        e.ui.clicked = true
    elseif e._mp_click_ephemeral then
        e._mp_actor = nil
        e._mp_click_ephemeral = nil
    end
end

function HANDLERS.SEND_GOLD(ctx, cmd)
    if not ctx.mp_on then return end
    local raw = (cmd.amount == nil) and 50 or tonumber(cmd.amount)
    local amt = raw and math.floor(raw + 0.5) or 0
    if amt < 1 then return end
    local actual = ctx.coop:transfer_gold(ctx.pid, amt)
    ctx.store.player_gold = ctx.coop:get_canonical_gold()
    if actual > 0 and ctx.pid == ctx.coop.local_pid
        and not (ctx.cmds.lockstep and ctx.cmds.lockstep:is_catching_up()) then
        local cd = get_coop_draw()
        if cd and cd.on_local_gold_sent then
            cd.on_local_gold_sent(actual)
        end
    end
end

function HANDLERS.MAP_PING(ctx, cmd)
    if ctx.mp_on and cmd.wx and cmd.wy then
        ctx.coop:add_map_ping(ctx.pid, cmd.wx, cmd.wy, cmd.kind)
    end
end

function HANDLERS.SYNC_PAUSE(ctx)
    if ctx.cmds.lockstep and ctx.cmds.lockstep:is_active() then
        ctx.cmds.lockstep:on_sync_pause_exec(ctx.pid)
    end
end

function HANDLERS.SYNC_DELAY(ctx, cmd)
    if ctx.cmds.lockstep and ctx.cmds.lockstep:is_active() then
        ctx.cmds.lockstep:on_sync_delay_exec(cmd.delay, ctx.pid, cmd.auto == true)
    end
end

function commands:execute(cmd, game_ref, boot_ref)
    local store = game_ref and game_ref.store
    if not store then return end
    local handler = HANDLERS[cmd.op]
    if not handler then return end

    local coop = self.coop
    handler({
        cmds = self,
        game = game_ref,
        store = store,
        gui = game_ref.game_gui,
        boot = boot_ref,
        coop = coop,
        mp_on = coop ~= nil and coop:is_active(),
        pid = cmd.player or 1,
    }, cmd)
end

return commands
