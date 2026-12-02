local _KR_REPO = (os.getenv("KR_MP_REPO_ROOT") or "."):gsub("\\", "/")
local _KR_TMP = (os.getenv("KR_MP_TEST_TMP") or (_KR_REPO .. "/tests/.tmp_run")):gsub("\\", "/")
-- Comprehensive unit verifier for KR-MP v2.7.0 Wave 2B:
--   1. 2A<->2B lobby_prefs persistence contract (voice_in_dev, voice_out_dev, font_theme, seal_style, save/load/get_pref/set_pref)
--   2. P2-3 Progressive disclosure Prefs popover (4 font themes + 4 wax seals + low-freq/streamer toggles, zero-overlap geometry)
--   3. P2-3 Mouse-wheel modal paging (201 stages / Sakura nodes / 40-msg chat history) & smooth slider dragging
--   4. P2-4 Batching optimization WITHOUT Canvas (zero redundant setScissor, single-draw grain quad, font_map cache, 256-cap LRU wrap cache)
--   5. P2-5 Red/Blue exclusive one-way tower ownership cede (TW_CEDE: deterministic owner flip, zero gold touch, pure-visual pulse, HUD button)
package.path = _KR_REPO .. "/client/?.lua;" .. _KR_REPO .. "/client/?/init.lua;" .. package.path

local pass_cnt, fail_cnt = 0, 0
local function check(cond, msg)
    if cond then
        pass_cnt = pass_cnt + 1
    else
        fail_cnt = fail_cnt + 1
        print("FAIL: " .. tostring(msg))
    end
end

local function rects_overlap(a, b)
    return a.x < (b.x + b.w) and (a.x + a.w) > b.x and a.y < (b.y + b.h) and (a.y + a.h) > b.y
end

local function assert_clean_buttons(tag, btns, bounds)
    local ov, oob = nil, nil
    for i = 1, #btns do
        local bi = btns[i]
        if bounds and bi.id ~= "close" then
            if bi.x < bounds.x or bi.y < bounds.y or (bi.x + bi.w) > (bounds.x + bounds.w) or (bi.y + bi.h) > (bounds.y + bounds.h) then
                oob = string.format("%s(%.0f,%.0f,%.0fx%.0f)", tostring(bi.id), bi.x, bi.y, bi.w, bi.h)
            end
        end
        for j = i + 1, #btns do
            if rects_overlap(bi, btns[j]) then
                ov = tostring(bi.id) .. " vs " .. tostring(btns[j].id)
            end
        end
    end
    check(ov == nil, tag .. " zero button overlap: " .. tostring(ov))
    check(oob == nil, tag .. " all buttons inside bounds: " .. tostring(oob))
end

-- Headless LÖVE2D mock with scissor/draw/wrap telemetry
local fake_now = 300.0
local fake_os = "Windows"
local win_w, win_h = 1280, 720
local scissor_calls = 0
local draw_calls = 0
local cur_scissor = nil
local wrap_calls = 0
local new_font_calls = 0

local function make_font_stub(label, sz)
    return {
        _label = label,
        _sz = sz or 12,
        setFilter = function() end,
        getWidth = function(_, s) return math.floor(#tostring(s or "") * 5.5) end,
        getHeight = function() return math.max(10, math.floor((sz or 12) * 1.15)) end,
        getWrap = function(_, s, w)
            wrap_calls = wrap_calls + 1
            local txt = tostring(s or "")
            if #txt == 0 then return 0, { "" } end
            local max_chars = math.max(4, math.floor((w or 120) / 6))
            local lines = {}
            local pos = 1
            while pos <= #txt do
                lines[#lines + 1] = txt:sub(pos, pos + max_chars - 1)
                pos = pos + max_chars
            end
            return math.min(w or 120, #txt * 6), lines
        end,
    }
end

local default_font = make_font_stub("default", 13)
local last_drawn_texts = {}

love = {
    timer = { getTime = function() return fake_now end },
    system = { getOS = function() return fake_os end },
    keyboard = {
        isDown = function() return false end,
        hasKeyRepeat = function() return false end,
        setKeyRepeat = function() end,
        setTextInput = function() end,
    },
    mouse = { getPosition = function() return 0, 0 end, isDown = function() return false end },
    filesystem = {
        getSourceBaseDirectory = function() return _KR_TMP end,
        getSaveDirectory = function() return _KR_TMP end,
        isFile = function() return false end,
        getInfo = function() return nil end,
    },
    graphics = setmetatable({
        getWidth = function() return win_w end,
        getHeight = function() return win_h end,
        getFont = function() return default_font end,
        getColor = function() return 255, 255, 255, 255 end,
        getBlendMode = function() return "alpha" end,
        newFont = function(a, b)
            new_font_calls = new_font_calls + 1
            local sz = tonumber(b) or tonumber(a) or 12
            return make_font_stub(tostring(a), sz)
        end,
        newQuad = function(x, y, w, h, sw, sh)
            return { x = x, y = y, w = w, h = h, sw = sw, sh = sh }
        end,
        getScissor = function()
            if cur_scissor then return cur_scissor[1], cur_scissor[2], cur_scissor[3], cur_scissor[4] end
            return nil
        end,
        setScissor = function(x, y, w, h)
            scissor_calls = scissor_calls + 1
            if x then cur_scissor = { x, y, w, h } else cur_scissor = nil end
        end,
        draw = function()
            draw_calls = draw_calls + 1
        end,
        print = function(t)
            last_drawn_texts[#last_drawn_texts + 1] = tostring(t)
        end,
        printf = function(t)
            last_drawn_texts[#last_drawn_texts + 1] = tostring(t)
        end,
        newCanvas = function()
            error("FORBIDDEN: love.graphics.newCanvas must NEVER be called!")
        end,
    }, {
        __index = function() return function() end end,
    }),
}

KR_FL_VERSION = "8.2.0"
TICK_LENGTH = 1 / 60
IS_ANDROID = false
REF_H = 768

local sig_map = {}
package.loaded["hump.signal"] = {
    register = function(name, fn) sig_map[name] = sig_map[name] or {}; sig_map[name][#sig_map[name] + 1] = fn end,
    emit = function(name, ...) for _, fn in ipairs(sig_map[name] or {}) do fn(...) end end,
}
package.loaded["klua.macros"] = {
    round = function(x) return math.floor(x + 0.5) end,
    clamp = function(a, b, v) return math.max(a, math.min(b, v)) end,
}
package.loaded["grid_db"] = { find_waypoints = function() return {} end, cell_is = function() return true end, cell_is_only = function() return true end }
package.loaded["path_db"] = { valid_node_nearby = function() return true end }
package.loaded["utils"] = { is_inside_ellipse = function() return true end }
package.loaded["hump.vector-light"] = { dist = function(x1, y1, x2, y2) return math.sqrt((x2 - x1)^2 + (y2 - y1)^2) end }
local sfx_played = {}
package.loaded["sound_db"] = { queue = function(_, id) sfx_played[#sfx_played + 1] = id end, stop_all = function() end, resume = function() end }
package.loaded["storage"] = {
    load_slot = function() return { heroes = { selected = "hero_vesper", status = {} }, upgrades = {}, bag = {}, seen = {} } end,
    create_slot = function() return true end,
    set_active_slot = function() end,
}
package.loaded["entity_db"] = {
    last_id = 100,
    entities = {},
    get_template = function(self, name) return self.entities[name] end,
    create_entity = function(self, name) self.last_id = self.last_id + 1; return { id = self.last_id, template_name = name } end,
    filter_iter = function(self, entities, comp)
        local keys = {}
        for k, v in pairs(entities) do
            if type(k) == "number" and v and (not comp or v[comp]) then keys[#keys + 1] = k end
        end
        table.sort(keys)
        local i = 0
        return function() i = i + 1; local k = keys[i]; if k then return k, entities[k] end end
    end,
}
package.loaded["socket"] = { gettime = function() return fake_now end, tcp = function() return nil, "mock" end, select = function() return {}, {} end, dns = { toip = function() return "127.0.0.1" end } }

local proto = require("kr_mp.proto")
local fonts = require("kr_mp.fonts")
local ui = require("kr_mp.ui_assets")
local lobby_prefs = require("kr_mp.lobby_prefs")
local prefs_ui = require("kr_mp.lobby_prefs_ui")
local lobby_draw = require("kr_mp.lobby_draw")
local lobby_input = require("kr_mp.lobby_input")
local chat = require("kr_mp.chat")
local ime_win = require("kr_mp.ime_win")
local boot = require("kr_mp.boot")
local prng = require("kr_mp.prng")
local coop = require("kr_mp.coop")
local coop_draw = require("kr_mp.coop_draw")
local coop_hud = require("kr_mp.coop_hud")
local commands = require("kr_mp.commands")
local lockstep = require("kr_mp.lockstep")

ime_win._mock_provider = function() return nil end

-- ============================================================================
-- GROUP 1: 2A<->2B lobby_prefs Persistence Contract + Font/Seal Persistence
-- ============================================================================
do
    local tmp_dir = _KR_TMP .. "/p2_prefs_test"
    os.execute('mkdir "' .. tmp_dir:gsub("/", "\\") .. '" >nul 2>nul')
    local orig_wdir = proto.get_writable_dir
    proto.get_writable_dir = function() return tmp_dir end
    os.remove(tmp_dir .. "/kr_mp_prefs.json")

    -- 1a. Defaults & get_pref/set_pref contract
    check(lobby_prefs.get_pref("voice_in_dev") == "" and lobby_prefs.get_pref("voice_out_dev") == "",
        "1a: voice_in_dev / voice_out_dev default to empty string (system default)")
    lobby_prefs.set_pref("voice_in_dev", "HyperX\0\nQuadCast")
    check(lobby_prefs.data.voice_in_dev == "HyperXQuadCast",
        "1b: set_pref sanitizes control chars in voice_in_dev")

    -- 1c. Standalone 2A write pattern (mutate lobby_prefs.data + call lobby_prefs.save() with no lobby!)
    lobby_prefs._last_lobby = nil
    lobby_prefs.data.voice_in_dev = "USB Mic Pro"
    lobby_prefs.data.voice_out_dev = "Sony WH-1000XM5"
    fonts.set_theme("xinwei")
    ui.set_seal_style("medal")
    lobby_prefs.save()

    -- Reset in-memory state, reload via lobby_prefs.load_prefs(lobby_obj)
    lobby_prefs.data.voice_in_dev = ""
    lobby_prefs.data.voice_out_dev = ""
    fonts.set_theme("official")
    ui.set_seal_style("callig")

    local dev_calls = {}
    local mock_lb = {
        room = { level_idx = 101, level_difficulty = 2, econ_mode = "independent", tower_mode = "owned", input_delay_turns = 2, heroes = { 53, 54 }, towers = { 1 } },
        ensure_room_defaults = function() end,
        normalize_delay_turns = function(v) return tonumber(v) or 2 end,
        voice = {
            mode = "ptt", mic_gain = 1.0, peer_volume = 1.0, peer_muted = false, indicator_style = "compact",
            set_mode = function(self, m) self.mode = m end,
            set_mic_gain = function(self, g) self.mic_gain = g end,
            set_peer_volume = function(self, v) self.peer_volume = v end,
            set_indicator_style = function(self, s) self.indicator_style = s end,
            set_in_dev = function(self, d) dev_calls.in_dev = d end,
            set_out_dev = function(self, d) dev_calls.out_dev = d end,
        },
    }
    lobby_prefs.load_prefs(mock_lb)
    check(lobby_prefs.data.voice_in_dev == "USB Mic Pro" and lobby_prefs.data.voice_out_dev == "Sony WH-1000XM5",
        "1c: standalone lobby_prefs.save() persists voice_in_dev & voice_out_dev across reload")
    check(dev_calls.in_dev == "USB Mic Pro" and dev_calls.out_dev == "Sony WH-1000XM5",
        "1d: load_prefs forwards restored voice devices to lobby.voice")
    check(fonts.theme == "xinwei" and ui.seal_style == "medal",
        "1e: load_prefs restores font_theme='xinwei' and seal_style='medal'")

    -- 1f. Lobby-attached 2A write pattern (mutate lobby_prefs.data -> lobby_prefs.save() preserves full lobby prefs!)
    mock_lb.sakura_ip_input = "frp-foo.com:12345"
    lobby_prefs.save_prefs(mock_lb)
    lobby_prefs.data.voice_in_dev = "Rode NT-USB"
    lobby_prefs.save()
    local mock_lb2 = {
        room = { level_idx = 101, level_difficulty = 2, econ_mode = "independent", tower_mode = "owned", input_delay_turns = 2, heroes = { 53, 54 }, towers = { 1 } },
        ensure_room_defaults = function() end,
        normalize_delay_turns = function(v) return tonumber(v) or 2 end,
    }
    lobby_prefs.load_prefs(mock_lb2)
    check(mock_lb2.sakura_ip_input == "frp-foo.com:12345" and lobby_prefs.data.voice_in_dev == "Rode NT-USB",
        "1f: lobby_prefs.save() preserves full lobby prefs while persisting updated 2A voice_in_dev")

    -- Cleanup & restore defaults
    os.remove(tmp_dir .. "/kr_mp_prefs.json")
    os.execute('rmdir "' .. tmp_dir:gsub("/", "\\") .. '" >nul 2>nul')
    proto.get_writable_dir = orig_wdir
    fonts.set_theme("official")
    ui.set_seal_style("callig")
end

-- ============================================================================
-- GROUP 2: P2-3 Progressive Disclosure (Prefs Popover + 4 Fonts & 4 Seals)
-- ============================================================================
do
    local save_cnt = 0
    local toasts = {}
    local bounds = { x = 0, y = 0, w = 780, h = 486 }
    local lb = {
        open = true,
        view = "home",
        net_tab = "sakura",
        sub_modal = nil,
        prefs_panel_open = false,
        role = "host",
        peer_connected = true,
        local_ready = true,
        privacy_mask = false,
        chat_enabled = true,
        seen_guide = true,
        sakura_ip_input = "",
        lan_ip_input = "127.0.0.1",
        server_input = "127.0.0.1:17780",
        pw_input = "",
        code_input = "",
        room_public = true,
        online_rooms = {},
        recent_addrs = {},
        room = {
            level_idx = 101, level_mode = 1, level_difficulty = 2,
            econ_mode = "independent", tower_mode = "owned", input_delay_turns = 2,
            heroes = { 53, 54 }, towers = { 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 },
        },
        coop = { show_tower_marks = true },
        voice = {
            supported = true, mode = "ptt", local_talking = false, peer_muted = false, self_test = false,
            mic_gain = 1.0, peer_volume = 1.0,
            get_mode_lobby_label = function() return "按V说话" end,
            get_seat_state = function() return false, 0 end,
            set_mic_gain = function(self, v) self.mic_gain = math.max(0.4, math.min(2.0, v)) end,
            set_peer_volume = function(self, v) self.peer_volume = math.max(0.0, math.min(1.8, v)) end,
        },
        transport = {
            is_online = function() return false end,
            is_connecting = function() return false end,
            get_rtt_ms = function() return 18 end,
            get_port = function() return 17777 end,
            is_port_drifted = function() return false end,
            get_lan_rooms = function() return {} end,
        },
        overlay = { show_toast = function(_, m) toasts[#toasts + 1] = m end, clear_toast = function() end },
        ensure_room_defaults = function() end,
        normalize_delay_turns = function(v) return tonumber(v) or 2 end,
        DELAY_LABELS = { [2] = "缓冲:局域网100ms" },
        set_focus = function(self, f) self.focused_field = f end,
        save_prefs = function() save_cnt = save_cnt + 1 end,
        handle_button = function(self, btn) return lobby_input.handle_button(self, btn) end,
        buttons = {},
    }

    -- 2a. Home top bar decluttered (chat_enabled=true -> NO toggle_chat_enabled, HAS toggle_prefs_panel)
    lobby_draw.draw(lb)
    local has_prefs, has_chat_sw, has_priv = false, false, false
    for _, b in ipairs(lb.buttons) do
        if b.id == "toggle_prefs_panel" then has_prefs = true end
        if b.id == "toggle_chat_enabled" then has_chat_sw = true end
        if b.id == "toggle_privacy" then has_priv = true end
    end
    check(has_prefs and not has_chat_sw and not has_priv,
        "2a: Home top bar decluttered (偏好 present; 队聊:开 & 防窥 moved into Prefs popover)")
    assert_clean_buttons("2a_HomeSakura", lb.buttons, bounds)

    -- 2b. War Table Room decluttered (NO toggle_tower_marks, NO toggle_privacy, NO footer 队聊:开, HAS 偏好)
    lb.view = "room"
    lobby_draw.draw(lb)
    local r_prefs, r_marks, r_priv, r_chat_sw = false, false, false, false
    for _, b in ipairs(lb.buttons) do
        if b.id == "toggle_prefs_panel" then r_prefs = true end
        if b.id == "toggle_tower_marks" then r_marks = true end
        if b.id == "toggle_privacy" then r_priv = true end
        if b.id == "toggle_chat_enabled" then r_chat_sw = true end
    end
    check(r_prefs and not r_marks and not r_priv and not r_chat_sw,
        "2b: War Table Room decluttered (塔底徽记 / 显隐 / 队聊:开 moved into Prefs popover)")
    assert_clean_buttons("2b_WarTableRoom", lb.buttons, bounds)

    -- 2c. Open Prefs popover -> renders 4 font themes + 4 wax seals + 3 switches with zero overlap
    lobby_input.handle_button(lb, { id = "toggle_prefs_panel" })
    check(lb.prefs_panel_open == true, "2c: toggle_prefs_panel opens secondary Prefs popover")
    lobby_draw.draw(lb)
    assert_clean_buttons("2c_PrefsPopover", lb.buttons, bounds)
    local font_btns, seal_btns, sw_map = 0, 0, {}
    for _, b in ipairs(lb.buttons) do
        if b.id == "set_font_theme" then font_btns = font_btns + 1 end
        if b.id == "set_seal_style" then seal_btns = seal_btns + 1 end
        sw_map[b.id] = true
    end
    check(font_btns == 4 and seal_btns == 4, "2d: Prefs popover exposes all 4 font themes and all 4 wax seal styles")
    check(sw_map.toggle_privacy and sw_map.toggle_chat_enabled and sw_map.toggle_tower_marks and sw_map.close_prefs_panel,
        "2e: Prefs popover hosts privacy, chat, tower_marks switches & close button")

    -- 2f. Clicking every font theme & every wax seal style updates live state & saves prefs
    save_cnt = 0
    for _, tid in ipairs({ "rounded", "xinwei", "harmony", "official" }) do
        lobby_input.handle_button(lb, { id = "set_font_theme", theme_id = tid })
        check(fonts.theme == tid, "2f: set_font_theme switches live to " .. tid)
    end
    for _, sid in ipairs({ "ribbon", "stack", "medal", "callig" }) do
        lobby_input.handle_button(lb, { id = "set_seal_style", style_id = sid })
        check(ui.seal_style == sid, "2g: set_seal_style switches live to " .. sid)
    end
    check(save_cnt == 8, "2h: all 8 theme/seal clicks persisted prefs")

    -- 2i. Clicking outside popover closes it without closing lobby; ESC also closes popover first!
    lb.prefs_panel_open = true
    lobby_draw.draw(lb)
    lobby_input.mousepressed(lb, lb._ui_ox + 20 * lb._ui_scale, lb._ui_oy + 200 * lb._ui_scale, 1)
    check(lb.prefs_panel_open == false and lb.open == true, "2i: clicking outside Prefs popover closes it cleanly")
    lb.prefs_panel_open = true
    lobby_input.keypressed(lb, "escape")
    check(lb.prefs_panel_open == false and lb.open == true, "2j: ESC closes Prefs popover before closing lobby")
end

-- ============================================================================
-- GROUP 3: P2-3 Mouse-Wheel Paging (Stages / Sakura / 40-msg Chat) & Slider Drag
-- ============================================================================
do
    local orig_wheel_hits = 0
    love.wheelmoved = function() orig_wheel_hits = orig_wheel_hits + 1 end
    boot._love_wrapped = false
    boot.chat = chat
    local mock_lb = {
        open = false,
        sub_modal = nil,
        stage_pack_idx = 1, -- KR5/Gen packs with >30 stages or check pack sizes
        stage_page = 1,
        sakura_show_wizard = false,
        sakura_wizard_dismissed = true,
        sakura = { user_info = { name = "demo" }, node_page = 1, recommended_nodes = {} },
        buttons = {},
        _ui_scale = 1, _ui_ox = 0, _ui_oy = 0,
        voice = {
            mic_gain = 1.0, peer_volume = 1.0,
            set_mic_gain = function(self, v) self.mic_gain = math.max(0.4, math.min(2.0, v)) end,
            set_peer_volume = function(self, v) self.peer_volume = math.max(0.0, math.min(1.8, v)) end,
        },
        save_prefs_cnt = 0,
        save_prefs = function(self) self.save_prefs_cnt = self.save_prefs_cnt + 1 end,
        set_focus = function() end,
        handle_button = function(self, btn) return lobby_input.handle_button(self, btn) end,
        mousepressed = function(self, x, y, b, t) return lobby_input.mousepressed(self, x, y, b, t) end,
        mousereleased = function(self, x, y, b) return lobby_input.mousereleased(self, x, y, b) end,
    }
    -- Pick a stage pack that has > 30 stages (2+ pages!)
    local catalog = require("kr_mp.catalog")
    for idx, pk in ipairs(catalog.STAGE_PACKS) do
        if #pk.stages > 30 then mock_lb.stage_pack_idx = idx; break end
    end
    for i = 1, 14 do mock_lb.sakura.recommended_nodes[i] = { id = i, name = "Node" .. i, load = 20, vip = 0 } end
    boot.lobby = mock_lb
    boot:wrap_love_callbacks()

    -- 3a. When lobby & chat are both closed -> wheel passes through to FL battle map zoom!
    chat:init(boot, nil, mock_lb, { is_active = function() return true end, local_pid = 1 }, { show_toast = function() end })
    love.wheelmoved(0, -1)
    check(orig_wheel_hits == 1, "3a: wheel passes through to native game zoom when lobby & chat are closed")

    -- 3b. Stages modal wheel down -> page 2; wheel up -> page 1 (never leaks to orig_wheelmoved!)
    mock_lb.open = true
    mock_lb.sub_modal = "stages"
    mock_lb.stage_page = 1
    love.wheelmoved(0, -1)
    check(mock_lb.stage_page == 2 and orig_wheel_hits == 1, "3b: wheel down flips 201-stage modal from page 1 -> 2")
    love.wheelmoved(0, 1)
    check(mock_lb.stage_page == 1 and orig_wheel_hits == 1, "3c: wheel up flips 201-stage modal back to page 1")

    -- 3d. Sakura node list modal wheel down -> page 2 -> page 3 -> clamp at 3
    mock_lb.sub_modal = "sakura"
    mock_lb.sakura.node_page = 1
    love.wheelmoved(0, -1)
    love.wheelmoved(0, -1)
    love.wheelmoved(0, -1)
    check(mock_lb.sakura.node_page == 3 and orig_wheel_hits == 1, "3d: wheel down paginates Sakura node list up to page 3")
    love.wheelmoved(0, 1)
    check(mock_lb.sakura.node_page == 2, "3e: wheel up paginates Sakura node list back to page 2")

    -- 3f. Battle chat 40-message history wheel scrollback!
    mock_lb.open = false
    chat:reset()
    for i = 1, 40 do
        chat:push_message((i % 2) + 1, "历史消息编号_" .. tostring(i), false)
    end
    chat:open_input("battle")
    last_drawn_texts = {}
    chat:draw(mock_lb, { is_active = function() return true end, local_pid = 1 })
    local saw_newest, saw_oldest_at_bottom = false, false
    for _, t in ipairs(last_drawn_texts) do
        if t:find("历史消息编号_40", 1, true) then saw_newest = true end
        if t:find("历史消息编号_1", 1, true) and not t:find("历史消息编号_1%d") then saw_oldest_at_bottom = true end
    end
    check(saw_newest and not saw_oldest_at_bottom and (chat._max_scroll or 0) > 20,
        "3f: chat drawer shows newest msg #40 at scroll_offset=0 with max_scroll > 20")

    -- Wheel up repeatedly to scroll all the way back to message #1!
    for _ = 1, 25 do love.wheelmoved(0, 1) end
    check(chat.scroll_offset == chat._max_scroll and chat.scroll_offset > 0,
        "3g: wheel up scrolls chat history up to oldest row cleanly")
    last_drawn_texts = {}
    chat:draw(mock_lb, { is_active = function() return true end, local_pid = 1 })
    local saw_msg1, saw_hist_tag = false, false
    for _, t in ipairs(last_drawn_texts) do
        if t == "历史消息编号_1" then saw_msg1 = true end
        if t == "↑历史" then saw_hist_tag = true end
    end
    check(saw_msg1 and saw_hist_tag, "3h: scrolled chat drawer displays oldest msg #1 and ↑历史 indicator")

    -- New incoming message resets scroll_offset to 0; closing drawer also resets scroll_offset to 0
    chat:push_message(2, "新消息来了", false)
    check(chat.scroll_offset == 0, "3i: new message resets chat scroll_offset to 0")
    love.wheelmoved(0, 1)
    check(chat.scroll_offset > 0, "3j: wheel up again advances scroll_offset")
    chat:close_input(true)
    check(chat.scroll_offset == 0, "3k: closing chat drawer resets scroll_offset to 0")

    -- 3l. Smooth slider drag (mousepressed -> mousemoved x3 -> mousereleased saves ONCE!)
    mock_lb.open = true
    mock_lb.sub_modal = "voice"
    mock_lb.save_prefs_cnt = 0
    local mic_slider = { id = "voice_mic_set", x = 100, y = 100, w = 200, h = 26, slider_min = 0.4, slider_max = 2.0, no_draw = true }
    mock_lb.buttons = { mic_slider }
    love.mousepressed(150, 112, 1) -- frac=0.25 -> 0.4 + 0.4 = 0.8
    check(math.abs(mock_lb.voice.mic_gain - 0.8) < 0.01 and mock_lb.save_prefs_cnt == 0,
        "3l: mousepressed on slider updates mic_gain=0.8 live without prematurely hammering disk")
    love.mousemoved(200, 112, 50, 0) -- frac=0.50 -> 1.2
    check(math.abs(mock_lb.voice.mic_gain - 1.2) < 0.01 and mock_lb.save_prefs_cnt == 0,
        "3m: mousemoved drags slider smoothly to mic_gain=1.2 with zero disk writes")
    love.mousemoved(350, 112, 150, 0) -- clamped to right edge -> 2.0
    check(math.abs(mock_lb.voice.mic_gain - 2.0) < 0.01 and mock_lb.save_prefs_cnt == 0,
        "3n: dragging past right edge clamps cleanly to slider_max=2.0")
    love.mousereleased(350, 112, 1)
    check(mock_lb.save_prefs_cnt == 1 and mock_lb._active_slider == nil,
        "3o: mousereleased finishes slider drag and saves prefs ONCE")
end

-- ============================================================================
-- GROUP 4: P2-4 Render Batching Speedup (ZERO Canvas, No Redundant Scissor, Caches)
-- ============================================================================
do
    -- 4a. Static constitution guard: ZERO love.graphics.newCanvas in UI rendering modules!
    for _, rel in ipairs({
        "client/kr_mp/ui_assets.lua",
        "client/kr_mp/ui_sprites.lua",
        "client/kr_mp/lobby_draw.lua",
        "client/kr_mp/lobby_draw_home.lua",
        "client/kr_mp/lobby_prefs_ui.lua",
    }) do
        local f = assert(io.open(_KR_REPO .. "/" .. rel, "rb"))
        local src = f:read("*a")
        f:close()
        check(src:find("newCanvas", 1, true) == nil, "4a: ZERO love.graphics.newCanvas in " .. rel)
    end

    -- 4b. ui.draw_sprite_box skips setScissor for fit-inside icons (105 heroes / 59 towers!)
    local fake_sp = { img = { getWidth = function() return 128 end, getHeight = function() return 128 end }, quad = {}, qw = 64, qh = 64 }
    scissor_calls = 0
    for i = 1, 22 do
        ui.draw_sprite_box(fake_sp, i * 10, 20, 48, 48, { pad = 2 })
    end
    check(scissor_calls == 0, "4b: 22 non-cover fit-inside icons trigger ZERO setScissor calls (auto-batching intact!)")

    -- 4c. opts.cover=true DOES clip via setScissor and restores previous scissor!
    cur_scissor = { 5, 5, 500, 500 }
    scissor_calls = 0
    ui.draw_sprite_box(fake_sp, 10, 10, 120, 60, { cover = true, pad = 2 })
    check(scissor_calls == 2 and cur_scissor and cur_scissor[1] == 5 and cur_scissor[3] == 500,
        "4c: opts.cover=true applies scissor clip and restores previous scissor cleanly")
    cur_scissor = nil

    -- 4d. War table parchment_grain.png uses single-draw repeating Quad (0 scissor flushes!)
    local orig_get_ext = ui.get_ext_image
    ui.get_ext_image = function(fname)
        if fname == "parchment_grain.png" then
            return { getWidth = function() return 128 end, getHeight = function() return 128 end }
        end
        return nil
    end
    scissor_calls, draw_calls = 0, 0
    ui.draw_ironhide_war_table(0, 0, 780, 486, "测试战桌", default_font)
    check(scissor_calls == 0 and draw_calls <= 4,
        string.format("4d: draw_ironhide_war_table draws grain in single Quad call with ZERO scissors (sc=%d dr=%d)", scissor_calls, draw_calls))
    ui.get_ext_image = orig_get_ext

    -- 4e. make_font_map caching across frames & automatic theme invalidation
    ui.clear_render_caches()
    fonts.set_theme("official")
    local fm1 = ui.make_font_map(1.0)
    local fm2 = ui.make_font_map(1.0)
    check(fm1 == fm2, "4e: make_font_map returns identical cached table on repeat calls")
    fonts.set_theme("harmony")
    local fm3 = ui.make_font_map(1.0)
    check(fm3 ~= fm1, "4f: switching font theme yields fresh cached font_map")
    fonts.set_theme("official")

    -- 4g. Bounded LRU wrap_lines_cached (cap=256, hits/misses, eviction, UTF-8 sanitize)
    ui.clear_wrap_cache()
    wrap_calls = 0
    local l1 = ui.wrap_lines_cached(default_font, "短消息测试缓存命中", 120, 1.0)
    local l2 = ui.wrap_lines_cached(default_font, "短消息测试缓存命中", 120, 1.0)
    local st1 = ui.get_wrap_cache_stats()
    check(l1 == l2 and wrap_calls == 1 and st1.hits == 1 and st1.misses == 1,
        "4g: wrap_lines_cached hits LRU cache on repeat call (font:getWrap called once)")

    -- Invalid UTF-8 bytes sanitized before getWrap
    local l_bad = ui.wrap_lines_cached(default_font, "合法\255\128文字", 120, 1.0)
    check(l_bad[1] == "合法文字", "4h: wrap_lines_cached sanitizes invalid UTF-8 bytes safely")

    -- Push 300 distinct entries -> strictly bounded at cap=256, keeping hot entry alive!
    ui.clear_wrap_cache()
    ui.wrap_lines_cached(default_font, "HOT_ENTRY", 120, 1.0)
    for i = 1, 200 do
        ui.wrap_lines_cached(default_font, "COLD_" .. tostring(i), 120, 1.0)
    end
    -- Touch HOT_ENTRY to promote it to MRU head, then push 100 more entries
    ui.wrap_lines_cached(default_font, "HOT_ENTRY", 120, 1.0)
    for i = 201, 300 do
        ui.wrap_lines_cached(default_font, "COLD_" .. tostring(i), 120, 1.0)
    end
    local st_lru = ui.get_wrap_cache_stats()
    check(st_lru.size == 256 and st_lru.cap == 256, "4i: wrap LRU strictly capped at 256 entries")
    local hits_before = st_lru.hits
    ui.wrap_lines_cached(default_font, "HOT_ENTRY", 120, 1.0)
    check(ui.get_wrap_cache_stats().hits == hits_before + 1, "4j: LRU preserved MRU hot entry across 300 insertions")
    local misses_before = ui.get_wrap_cache_stats().misses
    ui.wrap_lines_cached(default_font, "COLD_1", 120, 1.0)
    check(ui.get_wrap_cache_stats().misses == misses_before + 1, "4k: LRU evicted oldest cold entry COLD_1")

    -- 4l. Chat drawer reuses wrap_lines_cached -> 0 font:getWrap allocations on frame 2!
    ui.clear_wrap_cache()
    chat:reset()
    chat:push_message(1, "防空补一下奥术塔", true)
    chat:push_message(2, "收到马上补", false)
    chat:open_input("battle")
    wrap_calls = 0
    chat:draw({ open = false }, { is_active = function() return true end, local_pid = 1 })
    local f1_wraps = wrap_calls
    chat:draw({ open = false }, { is_active = function() return true end, local_pid = 1 })
    check(f1_wraps > 0 and wrap_calls == f1_wraps, "4l: chat drawer frame 2 executes ZERO redundant font:getWrap calls")
    chat:close_input(true)
end

-- ============================================================================
-- GROUP 5: P2-5 Red/Blue Exclusive One-Way Tower Ownership Cede (TW_CEDE)
-- ============================================================================
do
    local toasts = {}
    local fake_ov = { show_toast = function(_, m) toasts[#toasts + 1] = m end }
    local fake_tr = { is_online = function() return false end, is_connected = function() return true end, send = function() return true end }
    local fake_boot = { log = function() end, transport = fake_tr, overlay = fake_ov }
    coop:init(fake_boot, lockstep, fake_ov)
    lockstep:init(fake_boot, fake_tr, coop, fake_ov)
    commands:set_mp(coop, lockstep)

    local t1 = {
        id = 501,
        pos = { x = 420, y = 310 },
        tower = { type = "archer", spent = 340, refund_factor = 0.6, _mp_actor = 1 },
        ui = { can_click = true },
        _mp_owner = 1,
    }
    local holder = { id = 502, pos = { x = 500, y = 310 }, tower = { type = "holder" }, ui = { can_click = true } }
    local building = { id = 503, pos = { x = 560, y = 310 }, tower = { type = "build_animation" }, ui = { can_click = true }, _mp_owner = 1 }
    local detached = { id = 504, pos = { x = 620, y = 310 }, tower = { type = "mage", slot_detached = true }, ui = { can_click = true }, _mp_owner = 1 }
    local st = { tick = 300, player_gold = 500, entities = { [501] = t1, [502] = holder, [503] = building, [504] = detached } }
    local deselected = 0
    local desel_mode_seen = nil
    local mock_gui = {
        selected_entity = t1,
        deselect_entity = function(self)
            desel_mode_seen = prng.current_mode
            math.random() -- must consume visual PRNG, NEVER sim PRNG!
            self.selected_entity = nil
            deselected = deselected + 1
        end,
        heroes = {},
        window = { origin = { x = 0, y = 0 } },
    }
    game = { item_name = "game", store = st, game_gui = mock_gui, game_scale = 1.0, game_ref_origin = { x = 0, y = 0 }, ref_h = 768 }
    main = { handler = { active_item = game } }

    coop.active = true
    coop.local_pid = 1
    coop.econ_mode = "independent"
    coop.tower_mode = "owned"
    coop.gold = { [1] = 280, [2] = 220 }
    lockstep.active = true
    lockstep.phase = "RUNNING"
    lockstep.local_cmd_buf = {}
    coop_draw.reset_visuals()
    prng:seed_sim(999999)
    local rng_before = prng.sim_calls

    -- 5a. Validation edge cases
    check(commands.can_cede_tower(coop, st, 1, t1) == true, "5a: 1P can cede own live tower in owned mode")
    check(commands.can_cede_tower(coop, st, 2, t1) == false, "5b: 2P cannot steal 1P's tower")
    check(commands.can_cede_tower(coop, st, 1, holder) == false, "5c: unowned holder cannot be ceded")
    check(commands.can_cede_tower(coop, st, 1, building) == false, "5d: build_animation cannot be ceded")
    check(commands.can_cede_tower(coop, st, 1, detached) == false, "5e: slot_detached tower cannot be ceded")
    coop.tower_mode = "open"
    check(commands.can_cede_tower(coop, st, 1, t1) == false, "5f: TW_CEDE disabled in open tower mode")
    coop.tower_mode = "owned"

    -- 5g. Non-owner executing TW_CEDE is deterministically ignored
    commands:execute({ op = "TW_CEDE", eid = 501, player = 2 }, game, fake_boot)
    check(t1._mp_owner == 1, "5g: unauthorized TW_CEDE by player 2 leaves owner unchanged at 1")

    -- 5h. Authorized 1P TW_CEDE -> deterministic flip 1 -> 2, ZERO gold/spent/PRNG mutation, pure-visual pulse!
    toasts = {}
    coop_draw.reset_visuals()
    desel_mode_seen = nil
    prng:enter_sim()
    commands:execute({ op = "TW_CEDE", eid = 501, player = 1 }, game, fake_boot)
    prng:exit_sim()
    check(t1._mp_owner == 2 and t1.tower._mp_actor == 2, "5h: TW_CEDE deterministically transfers ownership 1 -> 2")
    check(coop.gold[1] == 280 and coop.gold[2] == 220 and st.player_gold == 500 and t1.tower.spent == 340,
        "5i: TW_CEDE strictly never touches gold ledgers or tower.spent")
    check(prng.sim_calls == rng_before and desel_mode_seen == "vis",
        "5j: TW_CEDE isolates deselect_entity in visual PRNG mode and consumes ZERO sim PRNG calls")
    check(coop:can_control_tower(1, t1, "sell") == false and coop:can_control_tower(2, t1, "upgrade") == true,
        "5k: permissions immediately switch (1P locked out, 2P gains full control)")
    local pulses = coop_draw.get_active_pulses(fake_now)
    check(#pulses == 1 and pulses[1].kind == "tower_cede" and pulses[1].pid == 2,
        "5l: TW_CEDE emits pure-visual coop_draw pulse tagged for new owner (2P)")
    check(#toasts == 1 and toasts[1]:find("2P", 1, true) ~= nil and deselected == 1,
        "5m: TW_CEDE shows clear toast and deselects former owner's tower menu")

    -- 5n. Duplicate TW_CEDE from 1P in same/next turn is naturally idempotent no-op!
    toasts = {}
    commands:execute({ op = "TW_CEDE", eid = 501, player = 1 }, game, fake_boot)
    check(t1._mp_owner == 2 and #toasts == 0, "5n: duplicate TW_CEDE from former owner is safe idempotent no-op")

    -- 5o. Catching up suppresses pure-visual pulse & toast while still applying deterministic owner flip (2 -> 1)!
    lockstep.phase = "CATCHING_UP"
    coop_draw.reset_visuals()
    toasts = {}
    commands:execute({ op = "TW_CEDE", eid = 501, player = 2 }, game, fake_boot)
    check(t1._mp_owner == 1 and coop_draw.get_pulse_count(fake_now) == 0 and #toasts == 0,
        "5o: TW_CEDE during CATCHING_UP applies owner flip deterministically with zero visual/toast spam")
    lockstep.phase = "RUNNING"

    -- 5p. PROTOCOL_VER remains 3 & unknown op safely ignored (backward compat)
    check(proto.PROTOCOL_VER == 3, "5p: PROTOCOL_VER stays 3 for full backward compatibility")
    commands:execute({ op = "FUTURE_UNKNOWN_OP", eid = 501, player = 1 }, game, fake_boot)
    check(t1._mp_owner == 1, "5q: unknown command op ignored safely without error")

    -- 5r. coop_hud renders contextual Cede button only for own tower in owned mode & enqueues TW_CEDE on click!
    mock_gui.selected_entity = t1
    coop.local_pid = 1
    coop.tower_mode = "owned"
    coop_hud.draw_teammate_hud(coop, love.graphics, 1280, 720, 1.0, default_font)
    check(coop_hud._cede_btn_rect ~= nil and coop_hud._cede_btn_rect.eid == 501,
        "5r: coop_hud exposes contextual 移交此塔→2P button when own tower is selected")
    lockstep.local_cmd_buf = {}
    sfx_played = {}
    local r = coop_hud._cede_btn_rect
    local hit_ok = coop_hud.mousepressed(coop, r.x + r.w * 0.5, r.y + r.h * 0.5, 1, false)
    check(hit_ok == true and #lockstep.local_cmd_buf == 1 and lockstep.local_cmd_buf[1].op == "TW_CEDE"
        and lockstep.local_cmd_buf[1].eid == 501,
        "5s: clicking coop_hud cede button enqueues { op='TW_CEDE', eid=501 }")
    check(#prng.mode_stack == 0 and coop_hud.mousereleased(0, 0, 1) == true,
        "5t: cede click keeps PRNG stack balanced and consumes matching mousereleased")

    -- Button hidden in open tower mode
    mock_gui.selected_entity = t1
    coop.tower_mode = "open"
    coop_hud.draw_teammate_hud(coop, love.graphics, 1280, 720, 1.0, default_font)
    check(coop_hud._cede_btn_rect == nil, "5u: coop_hud hides cede button in open tower mode")
end

print(string.format("P2_UI_BATCH_AND_CEDE_VERIFIER: %d PASS, %d FAIL", pass_cnt, fail_cnt))
if fail_cnt > 0 then error("suite failed: " .. tostring(fail_cnt) .. " failures") end
