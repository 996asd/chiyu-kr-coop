-- KR-MP 2P Co-op Teammate Status HUD & Gray-Button Gold-Gap Signaling (Pure Visual / UI — Zero Sim Mutation)
-- Strictly wall-clock driven; never creates store.entities and never consumes simulation PRNG.
local catalog = require("kr_mp.catalog")
local fonts = require("kr_mp.fonts")
local hero_skills = require("kr_mp.hero_skills")
local proto = require("kr_mp.proto")
local transport = require("kr_mp.transport")
local prng = require("kr_mp.prng")

local _commands_mod = nil
local function get_commands()
    if not _commands_mod then
        local ok, m = pcall(require, "kr_mp.commands")
        if ok then _commands_mod = m end
    end
    return _commands_mod
end

local _ui_sprites_mod = nil
local function get_safe_insets(sw, sh)
    if _ui_sprites_mod == nil then
        local ok, m = pcall(require, "kr_mp.ui_sprites")
        _ui_sprites_mod = (ok and type(m) == "table") and m or false
    end
    if _ui_sprites_mod and type(_ui_sprites_mod.get_safe_insets) == "function" then
        return _ui_sprites_mod.get_safe_insets(sw, sh)
    end
    sw, sh = tonumber(sw) or 960, tonumber(sh) or 540
    return { l = 0, r = 0, t = 0, b = 0, safe_x = 0, safe_y = 0, safe_w = sw, safe_h = sh }
end

local M = {}

local GOLD_REQ_COOLDOWN_SEC = 1.5
local CEDE_COOLDOWN_SEC = 0.35
local _death_ts_cache = {}
local _last_gold_req_ts = -999
local _last_cede_ts = -999
local _tower_name_by_tpl = nil
M._cede_btn_rect = nil
M._cede_consumed_down = false

local function now_sec()
    if love and love.timer and love.timer.getTime then
        return love.timer.getTime()
    end
    return 0
end

function M.reset()
    _death_ts_cache = {}
    _last_gold_req_ts = -999
    _last_cede_ts = -999
    M._cede_btn_rect = nil
    M._cede_consumed_down = false
end

local function sanitize_short_label(raw, fallback)
    if type(raw) ~= "string" then return fallback end
    local s = raw:gsub("[%z\1-\31]", " "):gsub("%s+", " "):match("^%s*(.-)%s*$")
    if not s or #s == 0 then return fallback end
    if #s > 36 then
        -- Trim on UTF-8 leading byte boundary so HarmonyOS/Love2D never sees truncated multi-byte glyphs
        local cut = 36
        while cut > 1 do
            local b = s:byte(cut)
            if b < 128 or b >= 192 then break end
            cut = cut - 1
        end
        s = s:sub(1, math.max(1, cut - 1))
    end
    return s
end

local function resolve_tower_name_from_tpl(tpl_name)
    if type(tpl_name) ~= "string" or #tpl_name == 0 then return nil end
    if not _tower_name_by_tpl then
        _tower_name_by_tpl = {}
        for _, pack in ipairs(catalog.TOWER_PACKS or {}) do
            for _, t in ipairs(pack.towers or {}) do
                if type(t.tpl) == "string" and #t.tpl > 0 then
                    _tower_name_by_tpl[t.tpl] = t.name
                end
            end
        end
    end
    if _tower_name_by_tpl[tpl_name] then
        return _tower_name_by_tpl[tpl_name]
    end
    local stripped = tpl_name:gsub("^tower_", ""):gsub("_lvl%d+$", ""):gsub("_build_", "")
    if _tower_name_by_tpl[stripped] then
        return _tower_name_by_tpl[stripped]
    end
    for k, name in pairs(_tower_name_by_tpl) do
        if #k >= 4 and tpl_name:find(k, 1, true) then
            return name
        end
    end
    return nil
end

local function localize_key(key)
    if type(key) ~= "string" or #key == 0 then return nil end
    if type(_) == "function" then
        local ok, tr = pcall(_, key)
        if ok and type(tr) == "string" and #tr > 0 and tr ~= key then
            return tr
        end
    end
    return nil
end

local function resolve_action_label(entity, item)
    if item and type(item.action_arg) == "string" then
        local from_arg = resolve_tower_name_from_tpl(item.action_arg)
        if from_arg then return from_arg end
    end
    if item and type(item.title) == "string" then
        local loc = localize_key(item.title) or item.title
        if not loc:match("^[A-Z0-9_]+$") then
            return sanitize_short_label(loc, "防御塔")
        end
    end
    local ok_e, E = pcall(require, "entity_db")
    if ok_e and E and E.get_template and item and type(item.action_arg) == "string" then
        local nt = E:get_template(item.action_arg)
        if nt and nt.build_name then
            nt = E:get_template(nt.build_name) or nt
        end
        if nt and nt.info and type(nt.info.i18n_key) == "string" then
            local loc = localize_key(nt.info.i18n_key .. "_NAME")
            if loc then return sanitize_short_label(loc, "防御塔") end
        end
    end
    if entity and type(entity.template_name) == "string" then
        local from_ent = resolve_tower_name_from_tpl(entity.template_name)
        if from_ent then
            if item and item.action == "upgrade_power" then
                return from_ent .. "技能"
            end
            return from_ent
        end
    end
    local act = item and item.action
    if act == "upgrade_power" then return "塔技能" end
    if act == "tw_unblock" then return "解锁塔位" end
    if act == "tw_buy_soldier" then return "招募援兵" end
    if act == "tw_buy_attack" then return "特殊技能" end
    if act == "tw_repair" then return "修复建筑" end
    return "防御塔升级"
end

-- Single-point read-only price lookup for disabled/unaffordable TowerMenuButton clicks.
-- Returns (cost, label) where cost == 0 means the button is disabled for a non-gold reason (maxed/locked/capped).
function M.compute_tower_button_cost(coop, entity, item)
    if not (coop and entity and item and item.action) then return 0, nil end
    local act = item.action
    local cost = 0
    if act == "tw_upgrade" then
        cost = coop:get_upgrade_price(entity, item.action_arg)
    elseif act == "tw_unblock" then
        cost = (entity.tower_holder and tonumber(entity.tower_holder.unblock_price)) or 0
    elseif act == "upgrade_power" then
        local power = entity.powers and entity.powers[item.action_arg]
        if not power or (power.level or 0) >= (power.max_level or 0) then
            return 0, nil
        end
        local cmds = get_commands()
        cost = (cmds and cmds.get_tower_power_cost) and cmds.get_tower_power_cost(entity, power, (power.level or 0) + 1) or 0
    elseif act == "tw_buy_soldier" then
        if entity.barrack then
            if entity.template_name == "tower_stage_18_elven_barrack" and entity.barrack.current_soldiers == 3 then
                return 0, nil
            elseif entity.barrack.soldiers and entity.barrack.max_soldiers
                and #entity.barrack.soldiers >= entity.barrack.max_soldiers then
                return 0, nil
            end
        end
        local ok_e, E = pcall(require, "entity_db")
        local nt = (ok_e and E and E.get_template and item.action_arg) and E:get_template(item.action_arg) or nil
        cost = (nt and nt.unit and tonumber(nt.unit.price)) or 0
    elseif act == "tw_buy_attack" then
        local atk = entity.attacks and entity.attacks.list and item.action_arg and entity.attacks.list[item.action_arg]
        cost = (atk and tonumber(atk.price)) or 0
    elseif act == "tw_repair" then
        if entity.repair and not entity.repair.active then
            cost = tonumber(entity.repair.cost) or 0
        end
    elseif act == "tw_custom_no_close" or act == "tw_custom_close" then
        if entity.tower_action and not entity.tower_action.active then
            cost = tonumber(entity.tower_action.cost) or 0
        end
    end
    cost = math.floor((tonumber(cost) or 0) + 0.5)
    if cost <= 0 then return 0, nil end
    return cost, resolve_action_label(entity, item)
end

-- Called from hooks_gui_actions.lua when clicking a disabled/unaffordable TowerMenuButton.
-- Sends a lightweight GOLD_REQ signal over VOICE l=-1 compat relay (works on all Go servers v2.3.0+ & LAN/Sakura).
function M.try_request_gold_gap(hooks, self_btn, entity, item, explicit_cost)
    if not (hooks and hooks.is_mp_active and hooks:is_mp_active() and hooks.coop) then
        return false, "inactive"
    end
    local coop = hooks.coop
    if coop.econ_mode ~= "independent" then
        return false, "shared_econ"
    end
    if not (entity and item) then return false, "no_item" end
    if entity.tower and not coop:can_control_tower(coop.local_pid, entity, item.action) then
        return false, "not_owner"
    end

    local cost, tower_name = M.compute_tower_button_cost(coop, entity, item)
    if explicit_cost and tonumber(explicit_cost) and tonumber(explicit_cost) > cost then
        cost = math.floor(tonumber(explicit_cost) + 0.5)
        tower_name = tower_name or resolve_action_label(entity, item)
    end
    if cost <= 0 then return false, "not_gold_blocked" end

    local my_gold = math.floor((coop:get_local_display_gold() or 0) + 0.5)
    local needed = math.ceil(cost - my_gold)
    if needed < 1 then return false, "affordable" end

    local now = now_sec()
    if (now - _last_gold_req_ts) < GOLD_REQ_COOLDOWN_SEC then
        return false, "cooldown"
    end
    _last_gold_req_ts = now

    local my_pid = coop.local_pid or 1
    local cmds = get_commands()
    local qfn = (cmds and cmds.quantize) or function(v) return math.floor((v or 0) * 100 + 0.5) / 100 end
    local wx = qfn((entity.pos and entity.pos.x) or 0)
    local wy = qfn((entity.pos and entity.pos.y) or 0)
    local clean_name = sanitize_short_label(tower_name, "防御塔")

    local boot = hooks.boot or coop.boot
    local tr = boot and boot.transport
    local lb = boot and boot.lobby
    local sent = false
    if tr and tr.is_connected and tr:is_connected() then
        local can_voice = (not tr.is_online or not tr:is_online()) or (not lb or lb.server_voice_ok ~= false)
        if can_voice then
            sent = transport.send_compat(tr, "patch", {
                gold_req = {
                    pid = my_pid,
                    needed = needed,
                    wx = wx,
                    wy = wy,
                    tower_name = clean_name,
                },
            }) == true
        end
    end

    local ok_cd, coop_draw = pcall(require, "kr_mp.coop_draw")
    if ok_cd and coop_draw and coop_draw.push_gold_req_pulse then
        coop_draw.push_gold_req_pulse(my_pid, wx, wy, needed, clean_name, false)
    end
    local ok_s, S = pcall(require, "sound_db")
    if ok_s and S and S.queue then
        prng:enter_visual()
        pcall(S.queue, S, "GUIButtonCommon")
        prng:exit_visual()
    end
    local ov = hooks.overlay or coop.overlay
    if ov and ov.show_toast then
        ov:show_toast(string.format("已向队友求援：差 %d 金（%s）！", needed, clean_name), 2.8)
    end
    return true, sent and "sent" or "local_only", needed
end

-- Pure-visual immediate confirmation pulse (latency-hiding feedback on click before lockstep turn executes).
function M.notify_local_action(hooks, kind, wx, wy, label)
    if not (hooks and hooks.is_sync_active and hooks:is_sync_active()) then return end
    if hooks.replay and hooks.replay:is_replaying() then return end
    if type(wx) ~= "number" or type(wy) ~= "number" then return end
    local ok_cd, coop_draw = pcall(require, "kr_mp.coop_draw")
    if ok_cd and coop_draw and coop_draw.push_local_feedback then
        coop_draw.push_local_feedback(kind, wx, wy, label)
    end
end

-- === Teammate Cooldown & Hero Respawn Status Reader (100% Read-Only) ===

local function find_hero_portrait(game_gui, hero_id)
    if not (game_gui and type(game_gui.heroes) == "table" and hero_id) then return nil end
    for i = 1, #game_gui.heroes do
        local hp = game_gui.heroes[i]
        if hp and hp.hero_id == hero_id then
            return hp
        end
    end
    return nil
end

local function compute_respawn_sec(he, store, hp_view, now)
    if not (he and he.health and he.health.dead) then
        if he and he.id then _death_ts_cache[he.id] = nil end
        return 0
    end
    local total = tonumber(he.health.dead_lifetime) or 15
    if hp_view and tonumber(hp_view.death_start_ts) and store and tonumber(store.ts) then
        return math.max(0, total - (store.ts - hp_view.death_start_ts))
    end
    if tonumber(he.health.delete_after) and store and tonumber(store.tick_ts) then
        return math.max(0, he.health.delete_after - store.tick_ts)
    end
    local key = he.id or "peer"
    local started = _death_ts_cache[key]
    if not started then
        started = now
        _death_ts_cache[key] = started
    end
    return math.max(0, total - math.max(0, now - started))
end

local function find_peer_ult_slot(coop, peer_pid)
    if not hero_skills.is_hero_ultimate_enabled(coop, peer_pid) then
        return nil
    end
    for _, slot in ipairs({ 3, "a", "s" }) do
        local info = coop:get_power_slot_info(slot)
        if info and info.kind == "hero_ult" and info.owner == peer_pid then
            return slot
        end
    end
    return nil
end

function M.read_teammate_status(coop, store, game_gui, now)
    now = now or now_sec()
    local local_pid = (coop and coop.local_pid) or 1
    local peer_pid = (local_pid == 1) and 2 or 1
    local cur_tick = (store and tonumber(store.tick)) or 0
    local tick_len = TICK_LENGTH or (1 / 60)

    local hid = coop and coop.hero_ids and coop.hero_ids[peer_pid]
    local he = (hid and store and store.entities and store.entities[hid]) or nil
    local hp_view = find_hero_portrait(game_gui, hid)
    local hero_locked = (store and store.level and store.level.locked_hero == true) or false
    local hero_dead = (he ~= nil and he.health ~= nil and he.health.dead == true)
    local respawn_sec = compute_respawn_sec(he, store, hp_view, now)
    local hp_ratio = 0
    if he and he.health and not hero_dead then
        hp_ratio = math.max(0, math.min(1, (tonumber(he.health.hp) or 0) / math.max(1, tonumber(he.health.hp_max) or 1)))
    end

    local reinf_ready = (coop and coop.reinf_ready_tick and coop.reinf_ready_tick[peer_pid]) or 0
    local reinf_sec = math.max(0, (reinf_ready - cur_tick) * tick_len)

    local ult_slot = (not hero_locked and coop and coop.get_power_slot_info) and find_peer_ult_slot(coop, peer_pid) or nil
    local ult_sec = 0
    if ult_slot then
        local ult_ready = (coop.hero_ult_ready_tick and coop.hero_ult_ready_tick[ult_slot]) or 0
        ult_sec = math.max(0, (ult_ready - cur_tick) * tick_len)
    end

    local h_idx = coop and coop.cfg and coop.cfg.heroes and coop.cfg.heroes[peer_pid]
    return {
        peer_pid = peer_pid,
        hero_name = h_idx and catalog.get_hero_label(h_idx) or (peer_pid .. "P"),
        hero_present = (he ~= nil),
        hero_locked = hero_locked,
        hero_dead = hero_dead,
        respawn_sec = respawn_sec,
        hp_ratio = hp_ratio,
        reinf_ok = (reinf_sec <= 0.05),
        reinf_sec = reinf_sec,
        has_ult = (ult_slot ~= nil),
        ult_ok = (ult_slot ~= nil and ult_sec <= 0.05),
        ult_sec = ult_sec,
    }
end

-- === Bottom-Left Portrait Faction Rims + Compact Teammate Status Micro-Badge ===

local function get_portrait_screen_rect(hp, gui)
    if not (hp and not hp.hidden and type(hp.view_to_screen) == "function") then
        return nil
    end
    local w = (hp.size and hp.size.x) or 102
    local h = (hp.size and hp.size.y) or 101
    local ok1, x1, y1 = pcall(hp.view_to_screen, hp, 0, 0)
    local ok2, x2, y2 = pcall(hp.view_to_screen, hp, w, h)
    if not (ok1 and ok2 and type(x1) == "number" and type(x2) == "number") then
        return nil
    end
    local win = gui and gui.window
    local ox = (win and win.origin and win.origin.x) or 0
    local oy = (win and win.origin and win.origin.y) or 0
    return x1 + ox, y1 + oy, math.max(12, x2 - x1), math.max(12, y2 - y1)
end

local function draw_portrait_rim(G, pid, x, y, w, h, bs, mini_font, mfh, dead_sec)
    local is_p1 = (pid == 1)
    local r, g, b = is_p1 and 76 or 255, is_p1 and 188 or 96, is_p1 and 255 or 92
    local pad = math.floor(4 * bs + 0.5)
    local rx, ry, rw, rh = x + pad, y + pad, math.max(10, w - pad * 2), math.max(10, h - pad * 2)
    G.setLineWidth(2.2 * bs)
    G.setColor(r, g, b, 215)
    G.rectangle("line", rx, ry, rw, rh, 8 * bs, 8 * bs)

    local tw = math.floor(24 * bs + 0.5)
    local th = math.floor(14 * bs + 0.5)
    local tx = math.floor(rx + 2 * bs)
    local ty = math.floor(ry + 2 * bs)
    G.setColor(10, 14, 22, 215)
    G.rectangle("fill", tx, ty, tw, th, 4 * bs, 4 * bs)
    G.setLineWidth(1.2 * bs)
    G.setColor(r, g, b, 240)
    G.rectangle("line", tx, ty, tw, th, 4 * bs, 4 * bs)
    if mini_font then G.setFont(mini_font) end
    G.setColor(is_p1 and 155 or 255, is_p1 and 222 or 165, is_p1 and 255 or 165, 255)
    G.printf(is_p1 and "1P" or "2P", tx, math.floor(ty + (th - mfh) * 0.5 + 0.5), tw, "center")

    if dead_sec and dead_sec > 0.05 then
        local dw = math.min(rw - 4, math.floor(54 * bs + 0.5))
        local dh = math.floor(17 * bs + 0.5)
        local dx = math.floor(rx + (rw - dw) * 0.5)
        local dy = math.floor(ry + (rh - dh) * 0.5)
        G.setColor(18, 8, 8, 226)
        G.rectangle("fill", dx, dy, dw, dh, 4 * bs, 4 * bs)
        G.setLineWidth(1.3 * bs)
        G.setColor(255, 138, 118, 240)
        G.rectangle("line", dx, dy, dw, dh, 4 * bs, 4 * bs)
        G.setColor(255, 222, 180, 255)
        G.printf(string.format("复活%ds", math.max(1, math.ceil(dead_sec))),
            dx, math.floor(dy + (dh - mfh) * 0.5 + 0.5), dw, "center")
    end
end

function M.draw_teammate_hud(coop, G, sw_scr, sh_scr, bs, badge_font)
    local store = game and game.store
    local gui = game and game.game_gui
    if not (coop and store and G) then return end

    local now = now_sec()
    local status = M.read_teammate_status(coop, store, gui, now)
    local mini_font = fonts.get(10.5 * bs, "bold") or badge_font
    local mfh = mini_font and mini_font:getHeight() or math.floor(11 * bs)

    -- 1. Subtle 1P Blue / 2P Red faction rims on native bottom-left HeroPortraits + dead countdown
    local anchor_x, anchor_y = nil, nil
    if gui and type(gui.heroes) == "table" then
        for pid = 1, 2 do
            local hid = coop.hero_ids and coop.hero_ids[pid]
            local hp = find_hero_portrait(gui, hid)
            if hp then
                local rx, ry, rw, rh = get_portrait_screen_rect(hp, gui)
                if rx and ry then
                    local he = hid and store.entities and store.entities[hid]
                    local dead_sec = (he and he.health and he.health.dead)
                        and compute_respawn_sec(he, store, hp, now) or 0
                    draw_portrait_rim(G, pid, rx, ry, rw, rh, bs, mini_font, mfh, dead_sec)
                    if not anchor_x or rx < anchor_x then anchor_x = rx end
                    if not anchor_y or ry < anchor_y then anchor_y = ry end
                end
            end
        end
    end

    -- 2. Compact bottom-left teammate status micro-badge (hero respawn + reinf CD + ult CD)
    local is_peer_p1 = (status.peer_pid == 1)
    local br, bg, bb = is_peer_p1 and 76 or 255, is_peer_p1 and 188 or 96, is_peer_p1 and 255 or 92

    local segs = {}
    segs[1] = {
        txt = is_peer_p1 and "1P队友" or "2P队友",
        col = is_peer_p1 and { 145, 218, 255 } or { 255, 162, 156 },
    }
    if status.hero_dead then
        segs[#segs + 1] = {
            txt = string.format("阵亡%ds", math.max(1, math.ceil(status.respawn_sec))),
            col = { 255, 168, 122 },
        }
    elseif status.hero_locked then
        segs[#segs + 1] = { txt = "无英雄", col = { 176, 184, 196 } }
    elseif status.hero_present then
        local pct = math.floor(status.hp_ratio * 100 + 0.5)
        segs[#segs + 1] = {
            txt = string.format("血%d%%", pct),
            col = (pct <= 30) and { 255, 132, 118 } or { 150, 238, 174 },
        }
    end
    segs[#segs + 1] = {
        txt = status.reinf_ok and "援√" or string.format("援%ds", math.max(1, math.ceil(status.reinf_sec))),
        col = status.reinf_ok and { 112, 242, 152 } or { 176, 184, 196 },
    }
    if status.has_ult then
        segs[#segs + 1] = {
            txt = status.ult_ok and "大√" or string.format("大%ds", math.max(1, math.ceil(status.ult_sec))),
            col = status.ult_ok and { 255, 224, 112 } or { 176, 184, 196 },
        }
    end

    if mini_font then G.setFont(mini_font) end
    local gap = math.floor(7 * bs + 0.5)
    local pad_x = math.floor(8 * bs + 0.5)
    local total_w = pad_x * 2
    local widths = {}
    for i = 1, #segs do
        local w = (mini_font and mini_font.getWidth) and mini_font:getWidth(segs[i].txt) or (#segs[i].txt * 6 * bs)
        widths[i] = math.ceil(w)
        total_w = total_w + widths[i] + ((i > 1) and gap or 0)
    end
    local ins = get_safe_insets(sw_scr, sh_scr)
    local safe_l = math.max(10 * bs, (ins.l or 0) + 6 * bs)
    local safe_r = math.max(10 * bs, (ins.r or 0) + 6 * bs)
    local safe_t = math.max(54 * bs, (ins.t or 0) + 54 * bs)
    local safe_b = math.max(12 * bs, (ins.b or 0) + 8 * bs)
    local bh = math.floor(21 * bs + 0.5)
    local fb_x = math.max(12 * bs, (ins.l or 0) + 8 * bs)
    local fb_y = sh_scr - bh - math.max(112 * bs, (ins.b or 0) + 112 * bs)
    local bx = math.floor(math.max(safe_l, math.min(sw_scr - total_w - safe_r, (anchor_x or fb_x))))
    local by = math.floor(math.max(safe_t, math.min(sh_scr - bh - safe_b,
        anchor_y and (anchor_y - bh - 5 * bs) or fb_y)))

    G.setColor(10, 14, 22, 214)
    G.rectangle("fill", bx, by, total_w, bh, 6 * bs, 6 * bs)
    G.setLineWidth(1.5 * bs)
    G.setColor(br, bg, bb, 225)
    G.rectangle("line", bx, by, total_w, bh, 6 * bs, 6 * bs)

    local cx = bx + pad_x
    local ty = math.floor(by + (bh - mfh) * 0.5 + 0.5)
    for i = 1, #segs do
        if i > 1 then
            G.setColor(255, 255, 255, 65)
            G.line(cx - gap * 0.5, by + 5 * bs, cx - gap * 0.5, by + bh - 5 * bs)
        end
        local c = segs[i].col
        G.setColor(c[1], c[2], c[3], 255)
        G.print(segs[i].txt, cx, ty)
        cx = cx + widths[i] + gap
    end

    -- 3. Contextual one-way Tower Ownership Cede button (Red/Blue exclusive mode when own tower is selected)
    M._cede_btn_rect = nil
    local sel = gui and gui.selected_entity
    local cmds = get_commands()
    if sel and cmds and cmds.can_cede_tower and cmds.can_cede_tower(coop, store, coop.local_pid, sel) then
        local dst_pid = (coop.local_pid == 1) and 2 or 1
        local lbl = string.format("移交此塔→%dP", dst_pid)
        local lw = (mini_font and mini_font.getWidth) and mini_font:getWidth(lbl) or (#lbl * 6 * bs)
        local cw_btn = math.ceil(lw + pad_x * 2 + 4 * bs)
        local cb_x = bx + total_w + math.floor(7 * bs + 0.5)
        local cb_y = by
        if cb_x + cw_btn > sw_scr - safe_r then
            cb_x = bx
            cb_y = math.max(safe_t, by - bh - math.floor(5 * bs + 0.5))
        end
        local cr, cg, cb = (dst_pid == 1) and 76 or 255, (dst_pid == 1) and 188 or 96, (dst_pid == 1) and 255 or 92
        G.setColor(24, 16, 10, 232)
        G.rectangle("fill", cb_x, cb_y, cw_btn, bh, 6 * bs, 6 * bs)
        G.setLineWidth(1.6 * bs)
        G.setColor(cr, cg, cb, 240)
        G.rectangle("line", cb_x, cb_y, cw_btn, bh, 6 * bs, 6 * bs)
        G.setColor(255, 244, 206, 255)
        G.printf(lbl, cb_x, math.floor(cb_y + (bh - mfh) * 0.5 + 0.5), cw_btn, "center")
        M._cede_btn_rect = { x = cb_x, y = cb_y, w = cw_btn, h = bh, eid = sel.id }
    end
    if badge_font then G.setFont(badge_font) end
end

local function norm_screen_xy(x, y)
    if x >= 0 and x <= 1 and y >= 0 and y <= 1 and love and love.graphics then
        return x * (love.graphics.getWidth() or 1), y * (love.graphics.getHeight() or 1)
    end
    return x, y
end

function M.is_point_over(x, y)
    local r = M._cede_btn_rect
    if not r then return false end
    x, y = norm_screen_xy(x, y)
    local pad = proto.is_android() and 8 or 0
    return x >= r.x - pad and x <= r.x + r.w + pad and y >= r.y - pad and y <= r.y + r.h + pad
end

function M.mousepressed(coop, x, y, button, istouch)
    if button ~= 1 then return false end
    local r = M._cede_btn_rect
    if not (r and coop and coop:is_active() and coop.tower_mode == "owned") then return false end
    x, y = norm_screen_xy(x, y)
    local pad = (istouch or proto.is_android()) and 8 or 0
    if x < r.x - pad or x > r.x + r.w + pad or y < r.y - pad or y > r.y + r.h + pad then
        return false
    end
    M._cede_consumed_down = true
    local now = now_sec()
    if (now - _last_cede_ts) < CEDE_COOLDOWN_SEC then return true end
    _last_cede_ts = now
    local cmds = get_commands()
    if cmds and cmds.cede_tower then
        local ok = cmds.cede_tower(r.eid)
        if ok then
            M._cede_btn_rect = nil
            local ok_s, S = pcall(require, "sound_db")
            if ok_s and S and S.queue then
                prng:enter_visual()
                pcall(S.queue, S, "GUIButtonCommon")
                prng:exit_visual()
            end
            if game and game.game_gui and game.game_gui.deselect_entity then
                pcall(game.game_gui.deselect_entity, game.game_gui)
            end
        end
    end
    return true
end

function M.mousereleased(_, _, button)
    if M._cede_consumed_down and button == 1 then
        M._cede_consumed_down = false
        return true
    end
    return false
end

return M
