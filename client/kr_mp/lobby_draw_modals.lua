-- KR-MP Lobby Sub-Modal Renderers (Guide / Stages / Heroes / Towers / Voice Mixer)
local proto = require("kr_mp.proto")
local catalog = require("kr_mp.catalog")
local loadout = require("kr_mp.coop_loadout")
local ui = require("kr_mp.ui_assets")

local M = {}

local function draw_guide_tab1(ctx, y)
    local T, cx, cw, fm = ctx.T, ctx.cx, ctx.cw, ctx.font_map
    local cards = {
        {
            badge = "1. 樱花联机 · 异地首选",
            badge_bg = { 36, 98, 158, 245 },
            badge_rim = { 22, 64, 108, 255 },
            border = { 46, 106, 162, 235 },
            title = "仅房主需要，队友免装樱花 · 4步向导 / 三线测速 / 180s 热续传",
            lines = {
                "第1步：房主点「樱花助手」看 4 步向导，可一键装官方樱花或直启独立版 frpc（本地 17777），建房自动抓地址。",
                "第2步：队友不用装任何软件，在「樱花联机」页点「粘贴」自动提取地址，点「三线测速」挑最快线（支持 P2P 优先）。",
                "贴士：主播开「防窥」隐藏地址（复制完整）；直播间/大群公开招人务必开「公开直播合规(仅多线)」防封号！",
            },
        },
        {
            badge = "2. 局域网 · 同宿舍 / Wi-Fi",
            badge_bg = { 38, 128, 62, 245 },
            badge_rim = { 26, 86, 40, 255 },
            border = { 54, 132, 68, 235 },
            title = "什么都不用填，10 秒同网直接开玩！（支持本机双开 / 虚拟局域网）",
            lines = {
                "第1步：切到顶部「局域网」页，房主点左边「创建局域网房间并备战」（首次弹出 Windows 防火墙务必点「允许访问」）。",
                "第2步：同 Wi-Fi 队友等 2 秒，在下方酒馆布告栏点「揭榜加入」就行；跨网段或 ZeroTier 可在右上手动输 IP 直连。",
                "小提示：局域网和樱花共用底层引擎，房主在一边建房，同网室友与异地好友都可直连，且同样享有 180 秒闪断热续传！",
            },
        },
        {
            badge = "3. 公网服务器 · 多房大厅",
            badge_bg = { 116, 42, 138, 245 },
            badge_rim = { 76, 24, 92, 255 },
            border = { 126, 56, 146, 235 },
            title = "游戏内一键自建中继服 · 4 位房间码大厅 + 5 分钟超长追帧重连",
            lines = {
                "第1步：切到「公网服务器」页连已有群服；或点右上绿色「一键自建公网服」，游戏内自动校验无黑框开服（端口 17780）。",
                "第2步：开服助手内点樱花 17780 一键联动（独立 frpc / 官方樱花双方案）即可把公网地址发群里，水友免装樱花进大厅。",
                "第3步：开「退游戏保活」房主闪退也不掉服，5 分钟内重开一键追帧回场；进阶也支持 1 行命令部署 7×24h Linux 云服！",
            },
        },
    }
    local ch, cgap = 104, 8
    for i, c in ipairs(cards) do
        local cy = y + (i - 1) * (ch + cgap)
        ui.draw_parchment_card(cx, cy, cw, ch, { border = c.border, border_w = 1.8, radius = 8 })
        ui.draw_pill(cx + 12, cy + 8, 174, 20, c.badge, c.badge_bg, c.badge_rim, { 255, 252, 238, 255 }, fm.tiny_bold)
        ui.text(c.title, cx + 196, cy + 9, T.ink_text, fm.small_bold)
        for j, line in ipairs(c.lines) do
            ui.text(line, cx + 14, cy + 33 + (j - 1) * 21, (j == 3) and T.ink_muted or T.ink_sub, fm.tiny, cw - 28, "left")
        end
    end
end

local function draw_guide_tab2(ctx, y)
    local T, cx, cw, fm = ctx.T, ctx.cx, ctx.cw, ctx.font_map
    local half_w = math.floor((cw - 12) / 2)
    local top_h = 144

    ui.draw_parchment_card(cx, y, half_w, top_h, {
        top = { 234, 242, 250, 252 }, bot = { 222, 224, 206, 250 },
        border = T.p1_border, border_w = 2.0, thumbtack = true, radius = 8,
    })
    ui.draw_pill(cx + 12, y + 11, 134, 20, "1P 蓝方主将（房主）", T.p1_top, T.p1_border, { 244, 250, 255, 255 }, fm.tiny_bold)
    ui.text("· 操控【1 号英雄】和左侧专属英雄大招。", cx + 12, y + 38, T.ink_text, fm.small)
    ui.text("· 拥有【独立冷却援军】，与 2P 互不抢冷却！", cx + 12, y + 60, T.ink_text, fm.small)
    ui.text("· 负责挑选地图（全 6 代 201 关）、战役难度", cx + 12, y + 83, T.ink_sub, fm.tiny)
    ui.text("  （含第 4 档「不可能」）以及 59 选 12 防御塔卡组。", cx + 12, y + 100, T.ink_sub, fm.tiny)
    ui.text("· 等 2P 进房、蜡封变绿「就绪」后点「出征守关！」", cx + 12, y + 120, T.p1_border, fm.tiny_bold)

    local rx = cx + half_w + 12
    ui.draw_parchment_card(rx, y, half_w, top_h, {
        top = { 252, 238, 234, 252 }, bot = { 236, 218, 190, 250 },
        border = T.p2_border, border_w = 2.0, thumbtack = true, radius = 8,
    })
    ui.draw_pill(rx + 12, y + 11, 134, 20, "2P 红方协防（队友）", T.p2_top, T.p2_border, { 255, 244, 244, 255 }, fm.tiny_bold)
    ui.text("· 操控【2 号英雄】和 3 号槽己方专属大招。", rx + 12, y + 38, T.ink_text, fm.small)
    ui.text("· 拥有【独立冷却 2P 援军】，9 档自由选择不冲突！", rx + 12, y + 60, T.ink_text, fm.small)
    ui.text("· 进房后可点「切换地图」选关，点「更换 2P 英雄」", rx + 12, y + 83, T.ink_sub, fm.tiny)
    ui.text("  在 105 位全系列英雄中任选搭档（含 6 代英雄）。", rx + 12, y + 100, T.ink_sub, fm.tiny)
    ui.text("· 选好关卡/英雄/援军确认就绪，等房主一键发车！", rx + 12, y + 120, T.p2_border, fm.tiny_bold)

    local ry2, rh2 = y + top_h + 10, 176
    local rw3 = math.floor((cw - 20) / 3)
    local rules = {
        {
            title = "军费账本（钱怎么算？）",
            tag = "推荐：独立 50/50",
            col = { 164, 102, 22, 255 },
            body = "【独立50/50】：杀怪与过波金币一人一半，各花各的。钱不够时喊队友点局内顶部「转50」立刻打钱救场！\n\n【共享金库】：两人共用同一个钱包，一起花钱建塔。",
        },
        {
            title = "防御塔权（谁能动塔？）",
            tag = "推荐：红蓝保护",
            col = { 42, 118, 56, 255 },
            body = "【红蓝保护】：自己建的塔底座带蓝/红光弧，队友不能误卖或乱升级，保护各自分工！觉得花哨可点「塔底徽记:关」隐藏。\n\n【自由共享】：双方都能升级/出售任意塔。",
        },
        {
            title = "全 6 代自由混搭卡组",
            tag = "59 座塔随心选 12",
            col = { 126, 24, 148, 255 },
            body = "房主点击军械盘右上「配置59选12」，可以把6代创世、5代联盟、4代复仇的防御塔自由混搭进同一局！\n\n难度支持休闲/普通/老兵/不可能（4档），双端自动锁定一致。",
        },
    }
    for i, r in ipairs(rules) do
        local rx3 = cx + (i - 1) * (rw3 + 10)
        ui.draw_parchment_card(rx3, ry2, rw3, rh2, { radius = 8 })
        ui.text(r.title, rx3 + 12, ry2 + 9, T.ink_text, fm.small_bold)
        ui.draw_pill(rx3 + 12, ry2 + 30, rw3 - 24, 19, r.tag,
            { r.col[1], r.col[2], r.col[3], 230 }, T.ink_dark, { 255, 250, 236, 255 }, fm.tiny_bold)
        ui.text(r.body, rx3 + 12, ry2 + 56, T.ink_sub, fm.tiny, rw3 - 24, "left")
    end
end

local function draw_guide_tab3(ctx, y)
    local T, cx, cw, fm = ctx.T, ctx.cx, ctx.cw, ctx.font_map
    local rw3 = math.floor((cw - 20) / 3)
    local top_h = 148
    local modes = {
        {
            badge = "默认 · 按V说话",
            bg = { 156, 102, 26, 245 },
            sub = "最防回声 · 零杂音",
            body = "进房默认就是这个模式。\n\n按住键盘【V键】就能讲话，松开立刻静音。就算没戴耳机用电脑外放，也不容易出现回声啸叫！",
        },
        {
            badge = "直播首选 · 自由麦",
            bg = { 42, 138, 62, 245 },
            sub = "开口即说 · 解放双手",
            body = "戴上耳机开黑或直播强烈推荐！\n\n点房间顶部或战局顶栏切到「自由麦」，说话自动收音、闭嘴自动静音，双手专心微操英雄和防御塔！",
        },
        {
            badge = "快捷键 M · 闭麦",
            bg = { 158, 38, 38, 245 },
            sub = "随时秒闭 · 仍能听队友",
            body = "临时咳嗽、接电话或有人敲门？\n\n随时按一下键盘【M键】立刻闭麦（不会传出你的声音，但仍能听见队友），再按一次M键马上恢复开麦！",
        },
    }
    for i, m in ipairs(modes) do
        local rx3 = cx + (i - 1) * (rw3 + 10)
        ui.draw_parchment_card(rx3, y, rw3, top_h, { radius = 8, thumbtack = true })
        ui.draw_pill(rx3 + 12, y + 13, rw3 - 24, 22, m.badge, m.bg, T.ink_dark, { 255, 252, 238, 255 }, fm.tiny_bold)
        ui.text(m.sub, rx3 + 12, y + 39, T.ink_text, fm.small_bold, rw3 - 24, "center")
        ui.text(m.body, rx3 + 12, y + 61, T.ink_sub, fm.tiny, rw3 - 24, "left")
    end

    local by, bh = y + top_h + 10, 172
    ui.draw_armory_tray(cx, by, cw, bh, 9)
    ui.print_shadow("直播效果 & 开播前试麦小贴士（无需任何第三方语音软件！）", cx + 16, by + 11, T.gold_bright, nil, nil, nil, fm.small_bold)
    local tips = {
        "1. 开播前先点【试麦】：队友还没进房时，点房间顶部「试麦」按钮并戴上耳机讲两句——能听到自己清晰回放、且 1P 英雄头像右下声波条跳动，就说明麦克风完全正常！",
        "2. 直播声波特效自动触发：在战桌说话时对应英雄卡亮起翡翠呼吸光圈；进战局后谁开口，顶部 HUD 下方自动弹出【英雄头像 + 1P/2P + 5段动态声波气泡】，观众一眼分清谁在喊话！",
        "3. 队友太吵或自己没插麦？：队友进房后顶部可一键点「听筒:关」静音对方；没插麦克风的电脑也完全不报错，可以直接清楚收听队友指挥。",
        "4. 零卡帧零掉线：语音跑在独立后台线程且仅占 ~10KB/s，网络抖动时自动让路给游戏操作帧，绝不影响 60Hz 同步！",
    }
    for i, line in ipairs(tips) do
        ui.text(line, cx + 16, by + 37 + (i - 1) * 32, { 244, 226, 188, 240 }, fm.tiny, cw - 32, "left")
    end
end

local function draw_guide_tab4(ctx, y)
    local T, cx, cw, fm = ctx.T, ctx.cx, ctx.cw, ctx.font_map
    local lw = 304
    local rw = cw - lw - 12
    local card_h = 330

    ui.draw_parchment_card(cx, y, lw, card_h, { border = { 138, 94, 40, 245 }, border_w = 1.8, radius = 8 })
    ui.draw_pill(cx + 12, y + 10, lw - 24, 22, "常用快捷键 & 顶栏按钮速查", T.wood_mid, T.ink_dark, T.gold_bright, fm.tiny_bold)
    local keys = {
        { k = "F10 / F9",   d = "F10 开/关战桌大厅 · F9 隐/显顶栏" },
        { k = "Alt / G",    d = "按住 Alt+左键拖动 或 按住 G 滑出 LOL 信号轮盘" },
        { k = "T 键",       d = "局内队聊 (Shift+回车也可 · 回车留给提前出怪)" },
        { k = "P 键",       d = "双端同步暂停 / 继续（Space 归还选己方英雄！）" },
        { k = "Space / 4",  d = "选中己方英雄 · 3 / A 键释放己方英雄大招" },
        { k = "按住 V / M", d = "V 键按住说话 · M 键秒闭麦（自动避让自定义键）" },
        { k = "顶栏 转50",  d = "独立经济左键转 50 金，右键/Shift+左键转 200 金" },
        { k = "顶栏 战桌",  d = "不断线返回战桌换关；点右侧延迟数字热切缓冲" },
        { k = "单机 F5~F8", d = "大地图原生功能完全保留，进战局后再控制录屏" },
    }
    for i, item in ipairs(keys) do
        local ky = y + 39 + (i - 1) * 31
        ui.draw_pill(cx + 12, ky, 82, 22, item.k, { 236, 214, 168, 245 }, { 148, 108, 52, 210 }, T.ink_text, fm.tiny_bold)
        ui.text(item.d, cx + 102, ky + 4, T.ink_text, fm.tiny, lw - 114, "left")
    end

    local rx = cx + lw + 12
    ui.draw_parchment_card(rx, y, rw, card_h, { border = T.p2_border, border_w = 1.8, radius = 8 })
    ui.draw_pill(rx + 12, y + 10, rw - 24, 22, "小白最常遇到的 4 个问题急救箱", T.p2_top, T.p2_border, { 255, 246, 238, 255 }, fm.tiny_bold)
    local faqs = {
        {
            q = "Q1：连不上房主，或填樱花地址提示未检测到公网中继服？",
            a = "别填串页！樱花 17777 直连用「樱花联机」页；「公网服务器」页只连 17780 中继服。首次建房弹防火墙请点「允许访问」。",
        },
        {
            q = "Q2：提示「版本不匹配」或「核心脚本哈希不一致」？",
            a = "双方需用同一份 FL 8.2.0 游戏包；大厅右上点「检查更新」即可游戏内一键热更新（OTA），校验完重启立即同步新版！",
        },
        {
            q = "Q3：玩起来觉得点一下要等半拍，或者樱花节点抖动卡顿？",
            a = "先点「三线测速」挑最低延迟线，并确认樱花未勾「强制TLS」；局内房主可直接点顶栏右侧延迟数字热切【樱花200ms】或【抗抖300ms】！",
        },
        {
            q = "Q4：某关意外闪退，或顶部提示红字「同步异常」？",
            a = "别慌！打开解压好的补丁文件夹，双击「一键收集报错包.bat」，10 秒自动打包日志与 AI 提问词，发给作者或直接喂给 AI 即可秒修！",
        },
    }
    for i, fq in ipairs(faqs) do
        local fy = y + 40 + (i - 1) * 71
        ui.text(fq.q, rx + 14, fy, T.p2_border, fm.small_bold, rw - 28, "left")
        ui.text(fq.a, rx + 14, fy + 19, T.ink_sub, fm.tiny, rw - 28, "left")
    end
end

function M.draw_guide(ctx)
    local lobby, T, cx, cw, py, ph, fm, add_btn = ctx.lobby, ctx.T, ctx.cx, ctx.cw, ctx.py, ctx.ph, ctx.font_map, ctx.add_btn
    local y = py + 42
    local tabs = {
        { idx = 1, label = "1. 怎么联机" },
        { idx = 2, label = "2. 双人玩法" },
        { idx = 3, label = "3. 连麦直播" },
        { idx = 4, label = "4. 按键与排错" },
    }
    local cur_tab = math.max(1, math.min(4, tonumber(lobby.guide_tab) or 1))
    lobby.guide_tab = cur_tab
    local back_w, t_gap = 92, 6
    local tab_w = math.floor((cw - back_w - 10 - (#tabs - 1) * t_gap) / #tabs)
    for i, tb in ipairs(tabs) do
        local act = (cur_tab == tb.idx)
        add_btn("guide_tab", tb.label, cx + (i - 1) * (tab_w + t_gap), y, tab_w, 28,
            act and "wood" or "parchment", { tab = tb.idx, small = true, active = act })
    end
    add_btn("modal_back", lobby.view == "room" and "返回战桌" or "返回大厅", cx + cw - back_w, y, back_w, 28, "crimson", { small = true })
    y = y + 36

    if cur_tab == 1 then draw_guide_tab1(ctx, y)
    elseif cur_tab == 2 then draw_guide_tab2(ctx, y)
    elseif cur_tab == 3 then draw_guide_tab3(ctx, y)
    else draw_guide_tab4(ctx, y) end

    local pby = py + ph - 62
    ui.draw_pill(cx + math.floor(cw / 2) - 64, pby + 3, 128, 22,
        string.format("第 %d / 4 页 · 按 ESC 返回", cur_tab),
        { 246, 232, 198, 240 }, T.parchment_edge, T.ink_sub, fm.tiny_bold)
    if cur_tab > 1 then
        add_btn("guide_prev", "上一页", cx, pby, 92, 28, "wood", { small = true })
    end
    if cur_tab < 4 then
        add_btn("guide_next", "下一页", cx + cw - 92, pby, 92, 28, "battle", { small = true })
    else
        add_btn("modal_back", "看懂了，去开黑！", cx + cw - 134, pby, 134, 28, "battle", { small = true })
    end
end

function M.draw_stages(ctx)
    local lobby, T, cx, cw, py, ph, fm, add_btn = ctx.lobby, ctx.T, ctx.cx, ctx.cw, ctx.py, ctx.ph, ctx.font_map, ctx.add_btn
    local y = py + 42
    local packs = catalog.STAGE_PACKS
    local back_w, tab_gap = 84, 5
    local tab_w = math.floor((cw - back_w - 10 - (#packs - 1) * tab_gap) / #packs)
    for i, pk in ipairs(packs) do
        local act = (i == lobby.stage_pack_idx)
        local lbl = string.format("%s(%d)", pk.tag or pk.id, #pk.stages)
        add_btn("stage_pack", lbl, cx + (i - 1) * (tab_w + tab_gap), y, tab_w, 28,
            act and "wood" or "parchment", { pack_idx = i, tiny = true, active = act })
    end
    add_btn("modal_back", "返回战桌", cx + cw - back_w, y, back_w, 28, "crimson", { tiny = true })
    y = y + 36

    local pack = packs[lobby.stage_pack_idx] or packs[1]
    local per_page = 30
    local total_pages = math.max(1, math.ceil(#pack.stages / per_page))
    local cur_page = math.max(1, math.min(total_pages, lobby.stage_page or 1))
    lobby.stage_page = cur_page
    local start_i = (cur_page - 1) * per_page + 1
    local end_i = math.min(#pack.stages, start_i + per_page - 1)

    local cols, gap = 5, 6
    local tile_w = math.floor((cw - (cols - 1) * gap) / cols)
    local tile_h = (total_pages > 1) and 50 or 56
    for idx_in_pack = start_i, end_i do
        local st = pack.stages[idx_in_pack]
        local slot = idx_in_pack - start_i
        local col = slot % cols
        local row = math.floor(slot / cols)
        local sel = (lobby.room.level_idx == st.idx)
        add_btn("pick_stage", string.format("第 %d 关\n%s", st.idx, st.name),
            cx + col * (tile_w + gap), y + row * (tile_h + gap), tile_w, tile_h,
            sel and "battle" or "parchment", { level_idx = st.idx, selected = sel, tiny = true })
    end

    if total_pages > 1 then
        local pby = py + ph - 60
        ui.draw_pill(cx + math.floor(cw / 2) - 56, pby + 2, 112, 24,
            string.format("第 %d / %d 页", cur_page, total_pages),
            { 246, 232, 198, 240 }, T.parchment_edge, T.ink_text, fm.small_bold)
        if cur_page > 1 then
            add_btn("stage_page_prev", "上一页", cx + math.floor(cw / 2) - 146, pby, 82, 28, "wood", { small = true })
        end
        if cur_page < total_pages then
            add_btn("stage_page_next", "下一页", cx + math.floor(cw / 2) + 64, pby, 82, 28, "wood", { small = true })
        end
    end
end

function M.draw_heroes(ctx)
    local lobby, G, T, cx, cw, py, mx, my, fm, add_btn = ctx.lobby, ctx.G, ctx.T, ctx.cx, ctx.cw, ctx.py, ctx.mx, ctx.my, ctx.font_map, ctx.add_btn
    local is_h1 = (lobby.sub_modal == "hero1")
    local cur_hero = is_h1 and lobby.room.heroes[1] or lobby.room.heroes[2]
    local y = py + 42
    local packs = catalog.HERO_PACKS
    local back_w, tab_gap = 80, 4
    local tab_w = math.floor((cw - back_w - 8 - (#packs - 1) * tab_gap) / #packs)
    for i, pk in ipairs(packs) do
        local act = (i == lobby.hero_pack_idx)
        local short_lbl = pk.name:gsub("·[^%(]+", "")
        add_btn("hero_pack", short_lbl, cx + (i - 1) * (tab_w + tab_gap), y, tab_w, 28,
            act and (is_h1 and "azure" or "crimson") or "parchment", { pack_idx = i, tiny = true, active = act })
    end
    add_btn("modal_back", "返回战桌", cx + cw - back_w, y, back_w, 28, "wood", { tiny = true })
    y = y + 38

    local pack = packs[lobby.hero_pack_idx] or packs[1]
    local preview_w, preview_h = 186, 372
    local grid_x = cx + preview_w + 12
    local grid_w = cw - preview_w - 12
    local cols, gap = 4, 6
    local tile_w = math.floor((grid_w - (cols - 1) * gap) / cols)
    local tile_h = 68
    local preview_hero = cur_hero

    for i, h in ipairs(pack.heroes) do
        local col = (i - 1) % cols
        local row = math.floor((i - 1) / cols)
        local bx = grid_x + col * (tile_w + gap)
        local by = y + row * (tile_h + gap)
        if mx >= bx and mx <= bx + tile_w and my >= by and my <= by + tile_h then
            preview_hero = h.idx
        end
        local sel = (cur_hero == h.idx)
        add_btn("pick_hero", h.name, bx, by, tile_w, tile_h, "hero_tile", {
            hero_idx = h.idx,
            sub_label = string.format("#%d%s", h.idx, sel and " · 已选" or ""),
            selected = sel,
            is_p1 = is_h1,
            icon_size = 52,
        })
    end

    ui.draw_vgrad_rect(cx, y, preview_w, preview_h, is_h1 and T.p1_top or T.p2_top, { 26, 16, 10, 255 }, 10)
    local bcol = is_h1 and T.p1_border or T.p2_border
    G.setColor(bcol[1], bcol[2], bcol[3], 255)
    G.setLineWidth(2.2)
    G.rectangle("line", cx, y, preview_w, preview_h, 10, 10)

    ui.draw_pill(cx + 12, y + 10, preview_w - 24, 20,
        is_h1 and "1P 蓝方主将预览" or "2P 红方队友预览",
        { 18, 12, 8, 185 }, T.gold_mid, T.gold_bright, fm.tiny_bold)
    ui.draw_hero_big_portrait(preview_hero, cx + 12, y + 36, preview_w - 24, 242, {
        radius = 8, pad = 2, border = T.gold_mid, border_w = 2,
    })
    ui.print_shadow(catalog.get_hero_label(preview_hero), cx + 8, y + 288, T.gold_bright, preview_w - 16, "center", nil, fm.title)
    ui.print_shadow(string.format("英雄编号 #%d", preview_hero), cx + 8, y + 314,
        is_h1 and T.p1_light or T.p2_light, preview_w - 16, "center", nil, fm.small_bold)
    ui.text("点击右侧头像立即委任出战", cx + 10, y + 344, { 232, 212, 174, 215 }, fm.tiny, preview_w - 20, "center")
end

function M.draw_towers(ctx)
    local lobby, T, cx, cw, py, fm, add_btn = ctx.lobby, ctx.T, ctx.cx, ctx.cw, ctx.py, ctx.font_map, ctx.add_btn
    lobby.ensure_room_defaults(lobby.room)
    local selected = {}
    for _, tid in ipairs(lobby.room.towers) do selected[tid] = true end

    local y = py + 42
    local full = (#lobby.room.towers >= 12)
    ui.draw_pill(cx, y + 2, 102, 24, string.format("已装备 %d/12", #lobby.room.towers),
        full and { 42, 122, 54, 245 } or { 172, 108, 28, 245 },
        T.ink_dark, { 255, 250, 232, 255 }, fm.tiny_bold)

    local packs = catalog.TOWER_PACKS
    local avail_tabs_w = cw - 110 - 180 - 8
    local t_gap = 6
    local t_tab_w = math.floor((avail_tabs_w - (#packs - 1) * t_gap) / #packs)
    for i, pk in ipairs(packs) do
        local act = (i == lobby.tower_pack_idx)
        add_btn("tower_pack", pk.name, cx + 108 + (i - 1) * (t_tab_w + t_gap), y, t_tab_w, 28,
            act and "wood" or "parchment", { pack_idx = i, tiny = true, active = act })
    end
    add_btn("towers_default", "默认12塔", cx + cw - 178, y, 84, 28, "parchment", { tiny = true })
    add_btn("modal_back", "完成返回", cx + cw - 88, y, 88, 28, "battle", { tiny = true })
    y = y + 34

    -- Classic Gen 1-3 tower page toggle bar (synced to both peers via slot_snapshot.liuhui.use3tower_count)
    local cur_era = loadout.normalize_tower_era(lobby.room.tower_era)
    ui.draw_pill(cx, y + 2, 106, 22, "局内建塔菜单", T.wood_mid, T.ink_dark, T.gold_bright, fm.tiny_bold)
    local era_opts = loadout.TOWER_ERA_OPTIONS
    local e_gap = 6
    local e_w = math.floor((cw - 114 - (#era_opts - 1) * e_gap) / #era_opts)
    for idx_e, eo in ipairs(era_opts) do
        local act = (cur_era == eo.id)
        local est = act and ((eo.id == "modern") and "battle" or ((eo.id == "classic") and "azure" or "wood")) or "parchment"
        add_btn("set_tower_era", act and (eo.name .. " √") or eo.name,
            cx + 114 + (idx_e - 1) * (e_w + e_gap), y, e_w, 26, est, { tiny = true, era_id = eo.id })
    end
    y = y + 32

    local pack = packs[lobby.tower_pack_idx] or packs[1]
    local cols, gap = 4, 6
    local tile_w = math.floor((cw - (cols - 1) * gap) / cols)
    local tile_h = 52
    for i, tw in ipairs(pack.towers) do
        local col = (i - 1) % cols
        local row = math.floor((i - 1) / cols)
        local is_sel = selected[tw.idx] == true
        add_btn("pick_tower", tw.name, cx + col * (tile_w + gap), y + row * (tile_h + gap), tile_w, tile_h, "tower_tile", {
            tower_idx = tw.idx,
            sub_label = is_sel and "已带入军械盘" or "点击加入卡组",
            selected = is_sel,
            icon_size = 40,
        })
    end
end

local function voice_status_palette(sev)
    if sev == "error" then return { 176, 40, 34, 245 }, { 112, 22, 18, 255 }, { 168, 36, 30, 255 } end
    if sev == "warn" then return { 184, 114, 22, 245 }, { 118, 68, 12, 255 }, { 164, 88, 16, 255 } end
    if sev == "ok" then return { 38, 128, 62, 240 }, { 24, 84, 40, 255 }, { 32, 108, 48, 255 } end
    return { 46, 98, 152, 240 }, { 26, 58, 98, 255 }, { 42, 86, 134, 255 }
end

local function trunc_dev(name, max_b)
    local s = tostring(name or "")
    if #s == 0 then return "系统默认" end
    if ui and type(ui.utf8_trunc_head) == "function" then
        return ui.utf8_trunc_head(s, max_b or 24, "..")
    end
    return (#s > (max_b or 24)) and (s:sub(1, (max_b or 24) - 2) .. "..") or s
end

function M.draw_voice(ctx)
    local lobby, G, T, cx, cw, py, fm, add_btn = ctx.lobby, ctx.G, ctx.T, ctx.cx, ctx.cw, ctx.py, ctx.font_map, ctx.add_btn
    local y = py + 40
    ui.text("可自由切换麦克风/扬声器、调节增益与队友音量，并对照黄线刻度校准自由麦门限（局内顶部「调音」同步生效）。",
        cx, y + 5, T.ink_sub, fm.tiny, cw - 98, "left")
    add_btn("modal_back", "返回战桌", cx + cw - 88, y, 88, 26, "battle", { small = true })
    y = y + 32

    local v = lobby.voice
    local is_mob = proto.is_android()
    local st_d = (v and v.get_status_detail) and v:get_status_detail()
        or { code = "ok", label = "正常", hint = "音频设备就绪 √", severity = "ok" }
    local st_bg, st_bd, st_txt = voice_status_palette(st_d.severity)
    local vad_base_pos, vad_eff_pos = 0.09, 0.09
    if v and v.get_vad_meter_pos then vad_base_pos, vad_eff_pos = v:get_vad_meter_pos() end

    -- Card 1: Local Mic Gain + Live Input Meter (with VAD threshold vertical tick) + Diagnostics + Self Test
    ui.draw_parchment_card(cx, y, cw, 134, {
        border = (st_d.severity == "error") and { 190, 48, 38, 245 } or T.p1_border, border_w = 1.8, radius = 9,
    })
    ui.draw_pill(cx + 12, y + 10, 108, 21, "我的麦克风收音", T.p1_top, T.p1_border, { 242, 250, 255, 255 }, fm.tiny_bold)
    local loc_lvl = math.max(0, math.min(1, tonumber(v.local_level) or 0))
    ui.text("实时音量：", cx + 128, y + 14, T.ink_sub, fm.tiny)
    local mtr_x, mtr_y, mtr_w, mtr_h = cx + 188, y + 14, 392, 12
    G.setColor(26, 15, 7, 225)
    G.rectangle("fill", mtr_x, mtr_y, mtr_w, mtr_h, 5, 5)
    if loc_lvl > 0.015 then
        local over_vad = (v.mode ~= "vad") or (loc_lvl >= vad_base_pos)
        local ft = over_vad and T.emerald_top or { 64, 156, 114, 235 }
        local fb = over_vad and T.emerald_bot or { 40, 108, 78, 235 }
        ui.draw_vgrad_rect(mtr_x + 1, mtr_y + 1, math.max(3, math.floor((mtr_w - 2) * loc_lvl)), mtr_h - 2, ft, fb, 4)
    end
    G.setColor(148, 108, 52, 210)
    G.setLineWidth(1.1)
    G.rectangle("line", mtr_x, mtr_y, mtr_w, mtr_h, 5, 5)
    -- Free-mic VAD threshold vertical tick line (click meter in VAD mode to tune directly)
    local vad_x = mtr_x + 1 + math.floor((mtr_w - 2) * vad_base_pos)
    if v.mode == "vad" then
        G.setColor(255, 214, 66, 255)
        G.setLineWidth(2.2)
        G.line(vad_x, mtr_y - 3, vad_x, mtr_y + mtr_h + 3)
        if (vad_eff_pos - vad_base_pos) >= 0.02 then
            local ex = mtr_x + 1 + math.floor((mtr_w - 2) * vad_eff_pos)
            G.setColor(255, 146, 56, 215)
            G.setLineWidth(1.4)
            G.line(ex, mtr_y - 2, ex, mtr_y + mtr_h + 2)
        end
        add_btn("voice_vad_set", "", mtr_x, mtr_y - 4, mtr_w, mtr_h + 8, "slider_hit", {
            slider_min = 0.0, slider_max = 0.20, no_draw = true,
        })
    else
        G.setColor(220, 178, 86, 145)
        G.setLineWidth(1.3)
        G.line(vad_x, mtr_y, vad_x, mtr_y + mtr_h)
    end
    add_btn("voice_self_test", v.self_test and "关闭试麦监听" or "开启本机试麦", cx + cw - 122, y + 8, 110, 24,
        v.self_test and "battle" or "wood", { tiny = true })

    -- Status Diagnostics + Echo Suppression + Redetect Strip
    ui.draw_pill(cx + 12, y + 37, 94, 20, tostring(st_d.label or "正常"), st_bg, st_bd, { 255, 252, 244, 255 }, fm.tiny_bold)
    local diag_msg = (v.mode == "vad" and st_d.severity == "ok")
        and (tostring(st_d.hint) .. " · 绿条越过黄竖线即触发自由麦（点绿条可调门限）")
        or tostring(st_d.hint or "")
    ui.text(diag_msg, cx + 112, y + 40, st_txt, fm.tiny, cw - 322, "left")
    local echo_on = (v.echo_suppress ~= false)
    add_btn("voice_toggle_echo", echo_on and "防回声:开" or "防回声:关", cx + cw - 204, y + 36, 94, 22,
        echo_on and "azure" or "parchment", { tiny = true })
    add_btn("voice_redetect_devs", "重检设备", cx + cw - 104, y + 36, 92, 22,
        (st_d.severity == "error" or st_d.severity == "warn") and "battle" or "wood", { tiny = true })

    local mic_g = tonumber(v.mic_gain) or 1.0
    ui.text("麦克风增益：", cx + 12, y + 68, T.ink_text, fm.small_bold)
    add_btn("voice_mic_step", "-20%", cx + 96, y + 64, 48, 25, "wood", { tiny = true, delta = -0.2 })
    local bar1_x, bar1_y, bar1_w, bar1_h = cx + 150, y + 66, 428, 21
    local f1 = math.max(0, math.min(1, (mic_g - 0.4) / 1.6))
    G.setColor(26, 15, 7, 232)
    G.rectangle("fill", bar1_x, bar1_y, bar1_w, bar1_h, 6, 6)
    if f1 > 0.01 then
        ui.draw_vgrad_rect(bar1_x + 1, bar1_y + 1, math.max(3, math.floor((bar1_w - 2) * f1)), bar1_h - 2,
            T.emerald_top, T.emerald_bot, 5)
    end
    G.setColor(156, 114, 52, 220)
    G.setLineWidth(1.2)
    G.rectangle("line", bar1_x, bar1_y, bar1_w, bar1_h, 6, 6)
    ui.print_shadow(string.format("%d%%（点击进度条可直调）", math.floor(mic_g * 100 + 0.5)),
        bar1_x, bar1_y + (bar1_h - ui.font_h(fm.tiny_bold)) * 0.5, { 255, 250, 234, 255 }, bar1_w, "center", nil, fm.tiny_bold)
    add_btn("voice_mic_set", "", bar1_x, y + 64, bar1_w, 25, "slider_hit", { slider_min = 0.4, slider_max = 2.0, no_draw = true })
    add_btn("voice_mic_step", "+20%", bar1_x + bar1_w + 6, y + 64, 48, 25, "wood", { tiny = true, delta = 0.2 })
    add_btn("voice_mic_set", "默认100%", bar1_x + bar1_w + 60, y + 64, 78, 25, "parchment", { tiny = true, val = 1.0 })

    ui.text("收音模式：", cx + 12, y + 101, T.ink_text, fm.small_bold)
    local modes = {
        { id = "ptt",  lbl = is_mob and "按住说话 (防杂音)" or "按键说话 (按住 V 键)" },
        { id = "vad",  lbl = "自由麦 (说话自动收音)" },
        { id = "mute", lbl = "闭麦 (不发声 · 可听队友)" },
    }
    for idx_m, mm in ipairs(modes) do
        local act = (v.mode == mm.id)
        local st_m = act and (mm.id == "mute" and "crimson" or "battle") or "parchment"
        add_btn("voice_set_mode", mm.lbl, cx + 96 + (idx_m - 1) * (201 + 8), y + 97, 201, 26, st_m, { tiny = true, mode = mm.id })
    end
    y = y + 141

    -- Card 2: Multi-Device Audio Switching (Mic & Speaker)
    local devs = (v and v.get_devices) and v:get_devices() or nil
    local in_cur = (devs and devs.selected_in ~= "" and devs.selected_in) or "系统默认"
    local out_cur = (devs and devs.selected_out ~= "" and devs.selected_out) or "系统默认"
    local in_n = (devs and tonumber(devs.in_count)) or (v and v.in_devs) or 0
    local out_n = (devs and tonumber(devs.out_count)) or (v and v.out_devs) or 0
    ui.draw_parchment_card(cx, y, cw, 64, { border = { 138, 94, 40, 235 }, border_w = 1.6, radius = 9 })
    local half_w = math.floor((cw - 32) / 2)
    ui.draw_pill(cx + 12, y + 10, 62, 20, "麦克风", T.p1_top, T.p1_border, { 242, 250, 255, 255 }, fm.tiny_bold)
    local in_disp = trunc_dev(in_cur, 22) .. ((devs and devs.in_fallback) and "(已回退)" or "")
    ui.text(in_disp, cx + 80, y + 13, T.ink_text, fm.tiny_bold, half_w - 156, "left")
    add_btn("voice_cycle_in_dev", string.format("切换麦(%d)", in_n), cx + 12 + half_w - 76, y + 8, 76, 24, "wood", { tiny = true })

    local rx2 = cx + 20 + half_w
    ui.draw_pill(rx2, y + 10, 62, 20, "扬声器", T.p2_top, T.p2_border, { 255, 244, 244, 255 }, fm.tiny_bold)
    local out_disp = is_mob and "安卓系统默认" or (trunc_dev(out_cur, 20) .. ((devs and devs.out_fallback) and "(已回退)" or ""))
    ui.text(out_disp, rx2 + 68, y + 13, T.ink_text, fm.tiny_bold, half_w - 160, "left")
    if not is_mob then
        add_btn("voice_cycle_out_dev", string.format("切扬声器(%d)", out_n), rx2 + half_w - 86, y + 8, 86, 24, "wood", { tiny = true })
    else
        ui.draw_pill(rx2 + half_w - 80, y + 10, 80, 20, "系统路由", T.wood_mid, T.ink_dark, T.gold_bright, fm.tiny_bold)
    end
    ui.text("切换后自动记忆并即时热重启收放音；拔插耳机或找不到上次保存设备时，将自动回退系统默认设备（零哑火）。",
        cx + 12, y + 39, T.ink_muted, fm.tiny, cw - 24, "left")
    y = y + 71

    -- Card 3: Peer Playback Volume + Mute
    ui.draw_parchment_card(cx, y, cw, 74, { border = T.p2_border, border_w = 1.8, radius = 9 })
    ui.draw_pill(cx + 12, y + 10, 112, 20, "队友语音音量", T.p2_top, T.p2_border, { 255, 244, 244, 255 }, fm.tiny_bold)
    ui.text("觉得队友声音太小或太响，可直接点击下方音量条调节（最高可放大至 180%，已内置软限幅防破音）。", cx + 132, y + 13, T.ink_sub, fm.tiny)

    local peer_v = v.peer_muted and 0 or (tonumber(v.peer_volume) or 1.0)
    ui.text("队友音量：", cx + 12, y + 43, T.ink_text, fm.small_bold)
    add_btn("voice_peer_step", "-20%", cx + 96, y + 38, 48, 25, "wood", { tiny = true, delta = -0.2 })
    local bar2_x, bar2_y, bar2_w, bar2_h = cx + 150, y + 40, 428, 21
    local f2 = math.max(0, math.min(1, peer_v / 1.8))
    G.setColor(26, 15, 7, 232)
    G.rectangle("fill", bar2_x, bar2_y, bar2_w, bar2_h, 6, 6)
    if f2 > 0.01 then
        ui.draw_vgrad_rect(bar2_x + 1, bar2_y + 1, math.max(3, math.floor((bar2_w - 2) * f2)), bar2_h - 2,
            { 84, 186, 255, 255 }, { 34, 112, 188, 255 }, 5)
    end
    G.setColor(156, 114, 52, 220)
    G.setLineWidth(1.2)
    G.rectangle("line", bar2_x, bar2_y, bar2_w, bar2_h, 6, 6)
    ui.print_shadow(v.peer_muted and "已静音（点击恢复）" or string.format("%d%%", math.floor(peer_v * 100 + 0.5)),
        bar2_x, bar2_y + (bar2_h - ui.font_h(fm.tiny_bold)) * 0.5, { 255, 250, 234, 255 }, bar2_w, "center", nil, fm.tiny_bold)
    add_btn("voice_peer_set", "", bar2_x, y + 38, bar2_w, 25, "slider_hit", { slider_min = 0.0, slider_max = 1.8, no_draw = true })
    add_btn("voice_peer_step", "+20%", bar2_x + bar2_w + 6, y + 38, 48, 25, "wood", { tiny = true, delta = 0.2 })
    add_btn("voice_peer_mute", v.peer_muted and "取消静音" or "静音队友", bar2_x + bar2_w + 60, y + 38, 78, 25,
        v.peer_muted and "crimson" or "parchment", { tiny = true })
    y = y + 81

    -- Card 4: In-Battle Speaking Indicator Style
    ui.draw_parchment_card(cx, y, cw, 74, { border = { 138, 94, 40, 245 }, border_w = 1.8, radius = 9 })
    ui.draw_pill(cx + 12, y + 10, 146, 20, "战斗中说话图标显示", T.wood_mid, T.ink_dark, T.gold_bright, fm.tiny_bold)
    ui.text("默认「极简微标」，仅在顶栏下方显示半透明音浪小标，绝不遮挡战场！", cx + 166, y + 13, T.ink_sub, fm.tiny)

    local styles = {
        { id = "compact", lbl = "极简微标 (默认 · 轻巧不遮屏)" },
        { id = "off",     lbl = "完全关闭 (最纯净 · 仅听声音)" },
        { id = "card",    lbl = "醒目大卡 (带头像 · 适合直播)" },
    }
    local sw_s = math.floor((cw - 24 - 16) / 3)
    for idx_s, st_it in ipairs(styles) do
        local act = ((v.indicator_style or "compact") == st_it.id)
        add_btn("voice_style_set", st_it.lbl, cx + 12 + (idx_s - 1) * (sw_s + 8), y + 38, sw_s, 28,
            act and "azure" or "parchment", { tiny = true, style_id = st_it.id })
    end
end

function M.draw_powers(ctx)
    local lobby, T, cx, cw, py, fm, add_btn = ctx.lobby, ctx.T, ctx.cx, ctx.cw, ctx.py, ctx.font_map, ctx.add_btn
    lobby.ensure_room_defaults(lobby.room)
    local is_host = (lobby.role == "host")
    local cat_id = loadout.normalize_cataclysm(lobby.room.cataclysm)
    local r1_info = loadout.get_player_reinf_spec(lobby.room.reinforcements, 1)
    local r2_info = loadout.get_player_reinf_spec(lobby.room.reinforcements, 2)
    local max_tech = (lobby.room.max_tech ~= false)
    local target_pid = is_host and ((lobby.reinf_edit_pid == 2) and 2 or 1) or 2
    local cur_target_reinf = loadout.normalize_reinf(lobby.room.reinforcements and lobby.room.reinforcements[target_pid])

    local y = py + 42
    ui.text("1号槽天灾由 1P 房主专控；2号槽援军、科技与英雄技能双方均可自由配置！",
        cx, y + 5, T.ink_sub, fm.tiny, cw - 186, "left")
    add_btn("powers_default", is_host and "恢复默认" or "重置2P/科技", cx + cw - 178, y, 84, 26, "parchment", { tiny = true })
    add_btn("modal_back", "完成返回", cx + cw - 88, y, 88, 26, "battle", { tiny = true })
    y = y + 32

    -- Card 1: Slot 1 Cataclysm (Host Only)
    ui.draw_parchment_card(cx, y, cw, 84, { border = T.p1_border, border_w = 1.8, radius = 9 })
    ui.draw_pill(cx + 12, y + 8, 178, 20, "1号槽 · 天灾法术 (仅房主控制)", T.p1_top, T.p1_border, { 242, 250, 255, 255 }, fm.tiny_bold)
    ui.text(is_host and "房主选择本局天灾，进入战斗后仅 1P 房主可释放（2P 可见冷却）。"
        or "当前由 1P 房主配置天灾，进入战斗后仅 1P 房主可释放（只读预览）。",
        cx + 198, y + 11, T.ink_muted, fm.tiny, cw - 210, "left")
    local cat_opts = loadout.CATACLYSM_OPTIONS
    local c_gap = 6
    local c_w = math.floor((cw - 24 - (#cat_opts - 1) * c_gap) / #cat_opts)
    for i, it in ipairs(cat_opts) do
        local act = (cat_id == it.id)
        local bx = cx + 12 + (i - 1) * (c_w + c_gap)
        local style = act and "azure" or "parchment"
        add_btn("pick_cataclysm", it.name .. "\n" .. it.desc, bx, y + 34, c_w, 40, style, {
            tiny = true, cat_id = it.id, disabled = (not is_host) and (not act),
        })
    end
    y = y + 92

    -- Card 2: Slot 2 Per-Player Independent Reinforcements (9 options, 3x3 grid)
    local is_p1_edit = (target_pid == 1)
    ui.draw_parchment_card(cx, y, cw, 156, {
        border = is_p1_edit and T.p1_border or T.p2_border, border_w = 1.8, radius = 9,
    })
    ui.draw_pill(cx + 12, y + 8, 168, 20, "2号槽 · 独立援军 (双人独立CD)",
        { 38, 118, 56, 240 }, { 26, 82, 38, 255 }, { 246, 255, 242, 255 }, fm.tiny_bold)
    if is_host then
        add_btn("powers_reinf_target", "1P 援军: " .. r1_info.short, cx + 190, y + 6, 174, 24,
            is_p1_edit and "azure" or "parchment", { tiny = true, pid = 1 })
        add_btn("powers_reinf_target", "2P 援军: " .. r2_info.short, cx + 372, y + 6, 174, 24,
            (not is_p1_edit) and "crimson" or "parchment", { tiny = true, pid = 2 })
        ui.text("可点左侧切换", cx + 556, y + 11, T.ink_muted, fm.tiny, cw - 568, "right")
    else
        ui.draw_pill(cx + 190, y + 8, 164, 20, "1P 援军: " .. r1_info.short,
            T.p1_top, T.p1_border, { 242, 250, 255, 255 }, fm.tiny_bold)
        ui.draw_pill(cx + 362, y + 8, 208, 20, "你正在选 2P 援军: " .. r2_info.short,
            T.p2_top, T.p2_border, { 255, 244, 244, 255 }, fm.tiny_bold)
    end

    local r_opts = loadout.REINF_OPTIONS
    local r_cols, r_gx, r_gy = 3, 8, 6
    local r_w = math.floor((cw - 24 - (r_cols - 1) * r_gx) / r_cols)
    local r_h = 33
    for i, it in ipairs(r_opts) do
        local col = (i - 1) % r_cols
        local row = math.floor((i - 1) / r_cols)
        local act = (cur_target_reinf == it.id)
        local st_r = act and (is_p1_edit and "azure" or "crimson") or "parchment"
        add_btn("pick_reinf", it.name .. " · " .. it.desc,
            cx + 12 + col * (r_w + r_gx), y + 36 + row * (r_h + r_gy), r_w, r_h, st_r, {
                tiny = true, reinf_id = it.id, pid = target_pid,
            })
    end
    y = y + 164

    -- Card 3: Slot 3 Hero Ult + Scheme B Progression & 1..6 Gen Max Tech
    ui.draw_parchment_card(cx, y, cw, 110, { border = { 138, 94, 40, 245 }, border_w = 1.8, radius = 9 })
    ui.draw_pill(cx + 12, y + 9, 212, 20, "3号槽 · 英雄配套大招 & 快速成长",
        T.wood_mid, T.ink_dark, T.gold_bright, fm.tiny_bold)
    ui.text("• 双方按「3」直接施放各自英雄的满级大招，界面仅保留干净的 1/2/3 三槽。",
        cx + 14, y + 36, T.ink_text, fm.tiny, 376, "left")
    ui.text("• 英雄默认 1 级起步、2× 升级；点战桌「技能加点」可自由调级或取消任意技能！",
        cx + 14, y + 66, T.ink_sub, fm.tiny, 376, "left")

    local tx = cx + 402
    local tw = cw - 414
    ui.draw_pill(tx, y + 9, 198, 20, "1~6 代全科技加点 (双方可调)",
        max_tech and { 38, 128, 62, 245 } or T.wood_mid, T.ink_dark, { 255, 252, 238, 255 }, fm.tiny_bold)
    local tb_w = math.floor((tw - 8) / 2)
    add_btn("set_max_tech", max_tech and "全满级科技 √" or "全满级科技", tx, y + 36, tb_w, 34,
        max_tech and "battle" or "parchment", { small = true, val = true })
    add_btn("set_max_tech", (not max_tech) and "跟随房主存档 √" or "跟随房主存档", tx + tb_w + 8, y + 36, tb_w, 34,
        (not max_tech) and "wood" or "parchment", { small = true, val = false })
    ui.text("满级科技与成长仅在本局内存生效，绝不修改玩家本地单机存档。",
        tx, y + 77, T.ink_muted, fm.tiny, tw, "left")
end

-- Co-located Voice Device & Mixer Button Handlers (auto-registered via lobby_draw_server -> lobby_input)
local VH = {}

function VH.voice_cycle_in_dev(lobby)
    if not lobby or not lobby.voice or not lobby.voice.cycle_input_device then return end
    local _, lbl = lobby.voice:cycle_input_device()
    if lobby.overlay then lobby.overlay:show_toast("麦克风已切换至：" .. tostring(lbl or "系统默认"), 2.4) end
end

function VH.voice_cycle_out_dev(lobby)
    if not lobby or not lobby.voice or not lobby.voice.cycle_output_device then return end
    local _, lbl = lobby.voice:cycle_output_device()
    if lobby.overlay then lobby.overlay:show_toast("扬声器已切换至：" .. tostring(lbl or "系统默认"), 2.4) end
end

function VH.voice_redetect_devs(lobby)
    if not lobby or not lobby.voice or not lobby.voice.redetect_devices then return end
    local devs = lobby.voice:redetect_devices()
    if lobby.overlay then
        lobby.overlay:show_toast(string.format("已重新检测音频设备（麦克风:%d / 扬声器:%d）",
            tonumber(devs and devs.in_count) or 0, tonumber(devs and devs.out_count) or 0), 2.6)
    end
end

function VH.voice_toggle_echo(lobby)
    if not lobby or not lobby.voice or not lobby.voice.toggle_echo_suppress then return end
    local on = lobby.voice:toggle_echo_suppress()
    if lobby.save_prefs then lobby:save_prefs() end
    if lobby.overlay then
        lobby.overlay:show_toast(on and "已开启【外放防回声】：外放语音时自动压制回音环路。"
            or "已关闭【外放防回声】：戴耳机开黑时可更顺畅自由插话。", 2.6)
    end
end

function VH.voice_vad_set(lobby, btn)
    if not lobby or not lobby.voice or not lobby.voice.set_vad_threshold then return end
    local val = btn and tonumber(btn.val)
    if not val then return end
    local th = lobby.voice:set_vad_threshold(val)
    if lobby.overlay and not (btn and btn._dragging) then
        lobby.overlay:show_toast(string.format("自由麦触发门限已调至 %.0f%%（绿条越过黄线即收音）", th * 500), 2.2)
    end
end

M.BTN_HANDLERS = VH

return M
