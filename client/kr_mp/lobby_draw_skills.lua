-- KR-MP Hero Skill Customization & Cancellation Modal (War Table Sub-Modal)
-- Renders per-hero skill level controls (auto / off / 1 / 2 / 3) for all 105 heroes
-- (KR1, KR2..5, and KR6 upgrade trees) with live Chinese hover descriptions.
local proto = require("kr_mp.proto")
local catalog = require("kr_mp.catalog")
local loadout = require("kr_mp.coop_loadout")
local hero_skills = require("kr_mp.hero_skills")
local ui = require("kr_mp.ui_assets")

local M = {}

local function can_edit_seat(lobby, pid)
    if lobby.role == "host" then return true end
    if lobby.role == "client" then return tonumber(pid) == 2 end
    return false
end

local function sync_skill_change(lobby, pid, toast_msg)
    hero_skills.normalize_room_hero_skills(lobby.room)
    if lobby.role == "host" then
        lobby:save_prefs()
        lobby:broadcast_room_state()
        if toast_msg and lobby.overlay then lobby.overlay:show_toast(toast_msg, 2.0) end
        return true
    elseif lobby.role == "client" and tonumber(pid) == 2 then
        if lobby.is_room_link_alive and not lobby:is_room_link_alive() then
            if lobby.overlay then
                lobby.overlay:show_toast("与房间连接已断开，技能改动未能同步！", 3.2)
            end
            return false
        end
        local p2_cfg = lobby.room.hero_skills and lobby.room.hero_skills.p2 or { mode = "auto" }
        local sent = false
        if lobby.transport and lobby.transport:is_online() and lobby.server_guest_patch_ok ~= true then
            -- Legacy online server (v2.3.0~v2.5.5) fallback via reliable VOICE l=-1 relay
            if lobby.server_voice_ok == true then
                sent = lobby.transport:send({
                    t = "VOICE",
                    d = "!PATCH:" .. proto.encode({ hero_skills_p2 = p2_cfg }),
                    l = -1,
                })
            end
        else
            sent = lobby.transport:send({
                t = "SET_GUEST",
                hero_idx = lobby.room.heroes and lobby.room.heroes[2] or (catalog.DEFAULT_HERO_2 or 54),
                reinf = lobby.room.reinforcements and lobby.room.reinforcements[2] or loadout.DEFAULT_REINF,
                ready = lobby.local_ready,
                hero_skills_p2 = p2_cfg,
                room_patch = { hero_skills_p2 = p2_cfg },
            })
        end
        if sent then
            if toast_msg and lobby.overlay then lobby.overlay:show_toast(toast_msg, 2.0) end
        elseif lobby.overlay then
            lobby.overlay:show_toast("同步英雄技能失败：网络连接已中断或服务端版本过旧！", 3.2)
        end
        return sent == true
    end
    return false
end

-- === Co-located Button Handlers (registered in lobby_input.lua) ===

local BTN = {}

function BTN.open_skills1(lobby)
    if lobby.role ~= "host" and lobby.role ~= "client" then return end
    if lobby.overlay then lobby.overlay:clear_toast() end
    lobby.ensure_room_defaults(lobby.room)
    lobby._skill_hover = nil
    lobby.sub_modal = "skills1"
end

function BTN.open_skills2(lobby)
    if lobby.role ~= "host" and lobby.role ~= "client" then return end
    if lobby.overlay then lobby.overlay:clear_toast() end
    lobby.ensure_room_defaults(lobby.room)
    lobby._skill_hover = nil
    lobby.sub_modal = "skills2"
end

function BTN.skill_set_level(lobby, btn)
    local pid = (tonumber(btn.pid) == 2) and 2 or 1
    if not can_edit_seat(lobby, pid) or not btn.sk_key then return end
    lobby.ensure_room_defaults(lobby.room)
    local sk_key = hero_skills.seat_key(pid)
    local hidx = lobby.room.heroes[pid]
    local lv = btn.lv -- nil means auto, 0..3 means pinned/off
    lobby.room.hero_skills[sk_key] = hero_skills.set_skill_level(lobby.room.hero_skills[sk_key], hidx, btn.sk_key, lv)
    local desc = (lv == nil) and "恢复自动成长" or ((lv == 0) and "已取消该技能" or string.format("设为 %d 级", lv))
    sync_skill_change(lobby, pid, string.format("%s：%s", tostring(btn.sk_title or btn.sk_key), desc))
end

function BTN.skill_preset(lobby, btn)
    local pid = (tonumber(btn.pid) == 2) and 2 or 1
    if not can_edit_seat(lobby, pid) or not btn.preset then return end
    lobby.ensure_room_defaults(lobby.room)
    local sk_key = hero_skills.seat_key(pid)
    local hidx = lobby.room.heroes[pid]
    lobby.room.hero_skills[sk_key] = hero_skills.build_preset(hidx, btn.preset)
    local labels = {
        auto = "已恢复默认自动成长！",
        max = "已将全部技能设为满级！",
        none = "已取消该英雄的全部技能！",
        no_ult = "已取消该英雄的大招技能！",
        no_skills = "已关闭主动技能，仅保留基础属性强化！",
    }
    sync_skill_change(lobby, pid, labels[btn.preset] or "已更新英雄技能方案！")
end

function BTN.skill_kr6_chain(lobby, btn)
    local pid = (tonumber(btn.pid) == 2) and 2 or 1
    if not can_edit_seat(lobby, pid) or not btn.chain_idx then return end
    lobby.ensure_room_defaults(lobby.room)
    local sk_key = hero_skills.seat_key(pid)
    local hidx = lobby.room.heroes[pid]
    local spec = hero_skills.inspect_hero(hidx)
    if spec.kind ~= "kr6" then return end
    lobby.room.hero_skills[sk_key] = hero_skills.set_kr6_chain_level(
        lobby.room.hero_skills[sk_key], hidx, spec.name, btn.chain_idx, btn.lv or 0)
    local lv = tonumber(btn.lv) or 0
    sync_skill_change(lobby, pid, string.format("%s：%s", tostring(btn.sk_title or "技能"),
        (lv == 0) and "已取消" or string.format("设为 %d 级", lv)))
end

function BTN.skill_kr6_talent(lobby, btn)
    local pid = (tonumber(btn.pid) == 2) and 2 or 1
    if not can_edit_seat(lobby, pid) then return end
    lobby.ensure_room_defaults(lobby.room)
    local sk_key = hero_skills.seat_key(pid)
    local hidx = lobby.room.heroes[pid]
    local spec = hero_skills.inspect_hero(hidx)
    if spec.kind ~= "kr6" then return end
    lobby.room.hero_skills[sk_key] = hero_skills.set_kr6_talent(
        lobby.room.hero_skills[sk_key], hidx, spec.name, btn.choice)
    sync_skill_change(lobby, pid, btn.choice and ("已选天赋：" .. tostring(btn.sk_title or btn.choice)) or "已关闭该英雄天赋！")
end

function BTN.skill_kr6_node(lobby, btn)
    local pid = (tonumber(btn.pid) == 2) and 2 or 1
    if not can_edit_seat(lobby, pid) or not btn.node_id then return end
    lobby.ensure_room_defaults(lobby.room)
    local sk_key = hero_skills.seat_key(pid)
    local hidx = lobby.room.heroes[pid]
    local spec = hero_skills.inspect_hero(hidx)
    if spec.kind ~= "kr6" then return end
    local cur_nodes = hero_skills.get_kr6_nodes(lobby.room.hero_skills[sk_key], spec.name)
    local cur_on = (cur_nodes[btn.node_id] == true)
    if btn.val ~= nil and cur_on == (btn.val == true) then return end
    lobby.room.hero_skills[sk_key] = hero_skills.toggle_kr6_node(
        lobby.room.hero_skills[sk_key], hidx, spec.name, btn.node_id)
    local nodes = hero_skills.get_kr6_nodes(lobby.room.hero_skills[sk_key], spec.name)
    local on = nodes[btn.node_id] == true
    sync_skill_change(lobby, pid, string.format("%s：%s", tostring(btn.sk_title or btn.node_id), on and "已开启 √" or "已取消"))
end

M.BTN_HANDLERS = BTN

-- === Sub-Modal Rendering ===

local function draw_left_hero_preview(ctx, x, y, w, h, pid, spec, cfg, editable, hover_info)
    local G, T, fm = ctx.G, ctx.T, ctx.font_map
    local is_p1 = (pid == 1)
    ui.draw_vgrad_rect(x, y, w, h, is_p1 and T.p1_top or T.p2_top, { 24, 14, 9, 255 }, 10)
    local bcol = is_p1 and T.p1_border or T.p2_border
    G.setColor(bcol[1], bcol[2], bcol[3], 255)
    G.setLineWidth(2.0)
    G.rectangle("line", x, y, w, h, 10, 10)

    ui.draw_hero_big_portrait(spec.idx, x + 10, y + 10, w - 20, 152, {
        radius = 8, pad = 2, border = T.gold_mid, border_w = 1.8,
    })
    local kind_tag = (spec.kind == "kr6") and "6代科技树英雄" or ((spec.kind == "kr1") and "1代经典英雄" or "2~5代技能英雄")
    ui.print_shadow(spec.label, x + 8, y + 168, T.gold_bright, w - 16, "center", nil, fm.hero)
    ui.text(string.format("#%d · %s", spec.idx, kind_tag), x + 8, y + 190,
        is_p1 and T.p1_light or T.p2_light, fm.tiny, w - 16, "center")

    -- Hover skill description box
    local dx, dy, dw, dh = x + 10, y + 212, w - 20, h - 222
    ui.draw_parchment_card(dx, dy, dw, dh, { radius = 7, border = T.gold_mid, border_w = 1.3 })
    if hover_info and hover_info.title then
        ui.text(hover_info.title, dx + 8, dy + 7, T.ink_dark, fm.small_bold, dw - 16, "left")
        local dtxt = (type(hover_info.desc) == "string" and #hover_info.desc > 0)
            and hover_info.desc or "该技能已就绪，点击右侧按钮可自由开关或设定等级。"
        ui.text(dtxt, dx + 8, dy + 28, T.ink_sub, fm.tiny, dw - 16, "left")
    else
        ui.text(editable and "自由加点说明" or "只读预览 (1P 技能)", dx + 8, dy + 8, T.ink_dark, fm.small_bold, dw - 16, "left")
        local help = (spec.kind == "kr6")
            and "• 技能 A/B/C 可自由选「关」或 1~3 级。\n• 大招、二选一天赋、5 项属性强化均可自由开关。\n• 鼠标悬停右侧行可查看具体效果。"
            or "• 点「关」即可彻底取消对应技能（大招取消后会隐藏 3 号槽）。\n• 点「1/2/3级」可自由锁定该技能等级。\n• 点「自动」恢复随英雄等级自动成长。"
        ui.text(help, dx + 8, dy + 30, T.ink_sub, fm.tiny, dw - 16, "left")
    end
end

local function draw_kr1_kr25_skills(ctx, rx, y, rw, pid, spec, cfg, editable)
    local T, mx, my, fm, add_btn = ctx.T, ctx.mx, ctx.my, ctx.font_map, ctx.add_btn
    local skills = spec.skills or {}
    local row_h = (#skills >= 5) and 68 or 78
    local gap = 7
    local hover_info = nil

    for i, sk in ipairs(skills) do
        local ry = y + (i - 1) * (row_h + gap)
        local ov = hero_skills.get_skill_override(cfg, sk.key)
        local is_off = (ov == 0)
        local is_auto = (ov == nil)
        local brd = is_off and { 184, 58, 52, 240 } or (sk.is_ult and { 196, 136, 36, 245 } or { 136, 96, 46, 225 })

        ui.draw_parchment_card(rx, ry, rw, row_h, { radius = 8, border = brd, border_w = 1.6 })
        if mx >= rx and mx <= rx + rw and my >= ry and my <= ry + row_h then
            local show_lv = (ov and ov > 0) and ov or (sk.is_ult and 3 or 1)
            hover_info = {
                title = sk.title .. (sk.is_ult and "（大招）" or ""),
                desc = (sk.descs and (sk.descs[show_lv] or sk.descs[1])) or "",
            }
        end

        local tag_txt = sk.is_ult and "终极大招" or string.format("技能 %d", i)
        local tag_bg = is_off and { 142, 42, 38, 235 } or (sk.is_ult and { 182, 108, 22, 240 } or T.wood_mid)
        ui.draw_pill(rx + 10, ry + 10, 66, 20, tag_txt, tag_bg, T.ink_dark, { 255, 248, 228, 255 }, fm.tiny_bold)
        ui.text(sk.title, rx + 84, ry + 10, is_off and { 156, 46, 42, 255 } or T.ink_dark, fm.body_bold, 250, "left")

        local status_txt
        if is_off then
            status_txt = sk.is_ult and "已取消 · 局内隐藏 3 号槽大招" or "已取消 · 局内始终为 0 级（不触发）"
        elseif is_auto then
            if sk.is_ult then
                status_txt = "默认满级 · 开局直接 3 级大招"
            elseif spec.kind == "kr1" then
                status_txt = "默认成长 · 随英雄等级自动解锁"
            else
                status_txt = "默认成长 · 1级起步，4/7级自动升满"
            end
        else
            status_txt = string.format("自选锁定 · 局内固定为 %d 级", ov)
        end
        ui.text(status_txt, rx + 12, ry + 38, is_off and { 162, 52, 46, 245 } or T.ink_sub, fm.tiny, 340, "left")

        -- Right 5 buttons: [自动] [关] [1级] [2级] [3级]
        local max_lv = math.max(1, math.min(3, sk.max_level or 3))
        local bw, bgap = 52, 5
        local total_bw = (2 + max_lv) * bw + (1 + max_lv) * bgap
        local bx0 = rx + rw - total_bw - 12
        local by0 = ry + math.floor((row_h - 32) / 2)

        local choices = {
            { lbl = "自动", lv = nil, act = is_auto, st = "wood" },
            { lbl = "关",   lv = 0,   act = is_off,  st = "crimson" },
        }
        for lv = 1, max_lv do
            choices[#choices + 1] = {
                lbl = tostring(lv) .. "级",
                lv = lv,
                act = (ov == lv),
                st = (lv == max_lv) and "battle" or "azure",
            }
        end
        for ci, ch in ipairs(choices) do
            local bx = bx0 + (ci - 1) * (bw + bgap)
            add_btn("skill_set_level", ch.act and (ch.lbl .. "√") or ch.lbl, bx, by0, bw, 32,
                ch.act and ch.st or "parchment", {
                    tiny = true, pid = pid, sk_key = sk.key, sk_title = sk.title,
                    lv = ch.lv, disabled = (not editable) and (not ch.act),
                })
        end
    end

    return hover_info
end

local function draw_kr6_skills(ctx, rx, y, rw, pid, spec, cfg, editable)
    local T, mx, my, fm, add_btn = ctx.T, ctx.mx, ctx.my, ctx.font_map, ctx.add_btn
    local nodes = hero_skills.get_kr6_nodes(cfg, spec.name)
    local hover_info = nil
    local cy = y

    -- 1. Skill Chains A / B / C (0..3)
    for ci, ch in ipairs(spec.chains or {}) do
        local rh = 54
        local cur_lv = hero_skills.get_kr6_chain_level(cfg, spec.name, ci)
        local is_off = (cur_lv == 0)
        ui.draw_parchment_card(rx, cy, rw, rh, {
            radius = 8, border = is_off and { 184, 58, 52, 240 } or { 136, 96, 46, 225 }, border_w = 1.5,
        })
        if mx >= rx and mx <= rx + rw and my >= cy and my <= cy + rh then
            local show_lv = (cur_lv > 0) and cur_lv or 1
            hover_info = { title = ch.titles[show_lv] or ch.title, desc = ch.descs[show_lv] or "" }
        end
        ui.draw_pill(rx + 10, cy + 8, 58, 19, string.format("技能 %s", string.char(64 + ci)),
            is_off and { 142, 42, 38, 235 } or T.wood_mid, T.ink_dark, { 255, 248, 228, 255 }, fm.tiny_bold)
        ui.text(ch.title, rx + 76, cy + 8, is_off and { 156, 46, 42, 255 } or T.ink_dark, fm.small_bold, 290, "left")
        ui.text(is_off and "已取消该技能" or string.format("当前：%d 级（已含前置强化）", cur_lv),
            rx + 12, cy + 31, is_off and { 162, 52, 46, 245 } or T.ink_sub, fm.tiny, 350, "left")

        local bw, bgap = 56, 6
        local bx0 = rx + rw - (4 * bw + 3 * bgap) - 12
        for lv = 0, 3 do
            local act = (cur_lv == lv)
            local lbl = (lv == 0) and "关" or (tostring(lv) .. "级")
            local st = (lv == 0) and "crimson" or ((lv == 3) and "battle" or "azure")
            add_btn("skill_kr6_chain", act and (lbl .. "√") or lbl, bx0 + lv * (bw + bgap), cy + 12, bw, 30,
                act and st or "parchment", {
                    tiny = true, pid = pid, chain_idx = ci, lv = lv, sk_title = ch.title,
                    disabled = (not editable) and (not act),
                })
        end
        cy = cy + rh + 6
    end

    -- 2. Ultimate toggle
    local ult_on = (nodes.ulti == true)
    ui.draw_parchment_card(rx, cy, rw, 48, {
        radius = 8, border = ult_on and { 196, 136, 36, 245 } or { 184, 58, 52, 240 }, border_w = 1.5,
    })
    if mx >= rx and mx <= rx + rw and my >= cy and my <= cy + 48 then
        hover_info = { title = spec.ulti.title .. "（大招）", desc = spec.ulti.desc }
    end
    ui.draw_pill(rx + 10, cy + 14, 66, 20, "终极大招",
        ult_on and { 182, 108, 22, 240 } or { 142, 42, 38, 235 }, T.ink_dark, { 255, 248, 228, 255 }, fm.tiny_bold)
    ui.text(spec.ulti.title, rx + 84, cy + 14, ult_on and T.ink_dark or { 156, 46, 42, 255 }, fm.small_bold, 320, "left")
    add_btn("skill_kr6_node", ult_on and "已开启 √" or "开启大招", rx + rw - 178, cy + 9, 82, 30,
        ult_on and "battle" or "parchment", {
            tiny = true, pid = pid, node_id = "ulti", val = true, sk_title = spec.ulti.title,
            disabled = (not editable) and (not ult_on),
        })
    add_btn("skill_kr6_node", (not ult_on) and "已取消 √" or "取消大招", rx + rw - 90, cy + 9, 78, 30,
        (not ult_on) and "crimson" or "parchment", {
            tiny = true, pid = pid, node_id = "ulti", val = false, sk_title = spec.ulti.title,
            disabled = (not editable) and ult_on,
        })
    cy = cy + 54

    -- 3. Exclusive Talents (Off / Talent 1 / Talent 2)
    local t1, t2 = spec.talents[1], spec.talents[2]
    local cur_t = nodes.talent_1 and "talent_1" or (nodes.talent_2 and "talent_2" or nil)
    ui.draw_parchment_card(rx, cy, rw, 52, { radius = 8, border = { 136, 96, 46, 225 }, border_w = 1.5 })
    ui.draw_pill(rx + 10, cy + 16, 74, 20, "天赋二选一", T.wood_mid, T.ink_dark, T.gold_bright, fm.tiny_bold)
    local tw = math.floor((rw - 102 - 12) / 3)
    local t_opts = {
        { choice = nil,        lbl = "关闭天赋", title = "关闭天赋", desc = "不启用任何二选一天赋。" },
        { choice = "talent_1", lbl = t1.title,  title = t1.title,  desc = t1.desc },
        { choice = "talent_2", lbl = t2.title,  title = t2.title,  desc = t2.desc },
    }
    for ti, to in ipairs(t_opts) do
        local bx = rx + 92 + (ti - 1) * (tw + 6)
        local act = (cur_t == to.choice)
        if mx >= bx and mx <= bx + tw and my >= cy + 10 and my <= cy + 42 then
            hover_info = { title = to.title, desc = to.desc }
        end
        local st = act and ((to.choice == nil) and "crimson" or "azure") or "parchment"
        add_btn("skill_kr6_talent", act and (to.lbl .. " √") or to.lbl, bx, cy + 10, tw, 32, st, {
            tiny = true, pid = pid, choice = to.choice, sk_title = to.title,
            disabled = (not editable) and (not act),
        })
    end
    cy = cy + 58

    -- 4. 5 Passive Stat Upgrades (upg_a..upg_e)
    local ph = 84
    ui.draw_parchment_card(rx, cy, rw, ph, { radius = 8, border = { 136, 96, 46, 225 }, border_w = 1.4 })
    ui.draw_pill(rx + 10, cy + 8, 92, 19, "属性被动强化", T.wood_mid, T.ink_dark, T.gold_bright, fm.tiny_bold)
    ui.text("点击即可单独开关各项被动属性节点", rx + 110, cy + 10, T.ink_muted, fm.tiny, rw - 122, "left")
    local p_list = spec.passives or {}
    local pw = math.floor((rw - 20 - 12) / 3)
    for pi, pv in ipairs(p_list) do
        local col = (pi - 1) % 3
        local row = math.floor((pi - 1) / 3)
        local bx = rx + 10 + col * (pw + 6)
        local by = cy + 32 + row * 25
        local on = (nodes[pv.id] == true)
        if mx >= bx and mx <= bx + pw and my >= by and my <= by + 22 then
            hover_info = { title = pv.title, desc = pv.desc }
        end
        add_btn("skill_kr6_node", (on and "√ " or "关 ") .. pv.title, bx, by, pw, 22,
            on and "battle" or "parchment", {
                tiny = true, pid = pid, node_id = pv.id, sk_title = pv.title,
                disabled = (not editable) and (not on),
            })
    end

    return hover_info
end

function M.draw(ctx)
    local lobby, T, cx, cw, py, fm, add_btn = ctx.lobby, ctx.T, ctx.cx, ctx.cw, ctx.py, ctx.font_map, ctx.add_btn
    lobby.ensure_room_defaults(lobby.room)
    local pid = (lobby.sub_modal == "skills2") and 2 or 1
    local editable = can_edit_seat(lobby, pid)
    local hidx = lobby.room.heroes[pid]
    local spec = hero_skills.inspect_hero(hidx)
    local cfg = hero_skills.get_seat_config(lobby.room.hero_skills, pid, hidx)
    local y = py + 42

    -- Top control bar
    local seat_lbl = (pid == 1) and "1P 蓝方英雄技能" or "2P 红方英雄技能"
    ui.draw_pill(cx, y + 2, 126, 24, seat_lbl,
        (pid == 1) and T.p1_top or T.p2_top, (pid == 1) and T.p1_border or T.p2_border,
        { 255, 250, 236, 255 }, fm.tiny_bold)

    local badge = hero_skills.get_summary_badge(lobby.room.hero_skills, pid, hidx)
    ui.draw_pill(cx + 132, y + 2, 108, 24, badge or "默认自动成长",
        badge and { 172, 104, 24, 245 } or { 42, 118, 56, 240 },
        T.ink_dark, { 255, 252, 238, 255 }, fm.tiny_bold)

    if editable then
        local bx = cx + cw - 84
        add_btn("modal_back", "完成返回", bx, y, 84, 28, "battle", { tiny = true })
        bx = bx - 84
        add_btn("skill_preset", "一键全关", bx, y, 78, 28, "crimson", { tiny = true, pid = pid, preset = "none" })
        if spec.has_ultimate then
            bx = bx - 78
            add_btn("skill_preset", "仅关大招", bx, y, 72, 28, "parchment", { tiny = true, pid = pid, preset = "no_ult" })
        end
        bx = bx - 80
        add_btn("skill_preset", "全部满级", bx, y, 74, 28, "azure", { tiny = true, pid = pid, preset = "max" })
        bx = bx - 84
        add_btn("skill_preset", "默认成长", bx, y, 78, 28, "wood", { tiny = true, pid = pid, preset = "auto" })
    else
        ui.text("正在预览 1P 房主的英雄技能加点（仅 1P 可改 1P，2P 可改自己的 2P 技能）",
            cx + 248, y + 7, T.ink_muted, fm.tiny, cw - 344, "left")
        add_btn("modal_back", "返回战桌", cx + cw - 88, y, 88, 28, "wood", { tiny = true })
    end

    y = y + 36
    local left_w, panel_h = 224, 378
    local rx = cx + left_w + 12
    local rw = cw - left_w - 12

    local hover_info = nil
    if spec.kind == "kr6" then
        hover_info = draw_kr6_skills(ctx, rx, y, rw, pid, spec, cfg, editable)
    elseif spec.kind == "kr25" or spec.kind == "kr1" then
        hover_info = draw_kr1_kr25_skills(ctx, rx, y, rw, pid, spec, cfg, editable)
    else
        ui.draw_parchment_card(rx, y, rw, 120, { radius = 9 })
        ui.text("未检测到该英雄的可调技能列表，将按默认配置出战。",
            rx + 18, y + 48, T.ink_sub, fm.body, rw - 36, "center")
    end

    draw_left_hero_preview(ctx, cx, y, left_w, panel_h, pid, spec, cfg, editable, hover_info)
end

return M
