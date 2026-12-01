local _KR_REPO = (os.getenv("KR_MP_REPO_ROOT") or "."):gsub("\\", "/")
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

-- Minimal LÖVE2D mock for headless chat + HUD + lobby geometry verification
local fake_now = 100.0
local fake_sw, fake_sh = 1280, 720
local text_input_state = false
local text_input_rect = nil
local key_repeat_state = false
local clipboard_text = "剪贴板测试123"
local fake_font = {
    getWidth = function(_, s) return math.floor(#tostring(s or "") * 5.2) end,
    getHeight = function() return 14 end,
    getWrap = function(_, s, w)
        local txt = tostring(s or "")
        if #txt == 0 then return 0, { "" } end
        return math.min(w, #txt * 6), { txt }
    end,
}

love = {
    timer = { getTime = function() return fake_now end },
    system = {
        getOS = function() return "Windows" end,
        getClipboardText = function() return clipboard_text end,
    },
    keyboard = {
        isDown = function() return false end,
        hasKeyRepeat = function() return key_repeat_state end,
        setKeyRepeat = function(v) key_repeat_state = (v == true) end,
        setTextInput = function(v, x, y, w, h)
            text_input_state = (v == true)
            if v and x then text_input_rect = { x = x, y = y, w = w, h = h } end
        end,
    },
    mouse = { getPosition = function() return 0, 0 end, isDown = function() return false end },
    graphics = {
        getWidth = function() return fake_sw end,
        getHeight = function() return fake_sh end,
        getFont = function() return fake_font end,
        getColor = function() return 255, 255, 255, 255 end,
        getBlendMode = function() return "alpha" end,
        setFont = function() end,
        setColor = function() end,
        setBlendMode = function() end,
        setLineWidth = function() end,
        setScissor = function() end,
        setShader = function() end,
        push = function() end,
        pop = function() end,
        origin = function() end,
        translate = function() end,
        scale = function() end,
        rectangle = function() end,
        circle = function() end,
        arc = function() end,
        ellipse = function() end,
        line = function() end,
        polygon = function() end,
        print = function() end,
        printf = function() end,
        newMesh = function() return nil end,
        newImage = function() return nil end,
        draw = function() end,
    },
    filesystem = {
        getInfo = function() return nil end,
        exists = function() return false end,
        isFile = function() return false end,
        read = function() return nil end,
    },
}

package.loaded["kr_mp.fonts"] = {
    get_path = function() return "mock" end,
    get = function() return fake_font end,
    get_theme_info = function() return { disp_scale = 1.0 } end,
}
package.loaded["sound_db"] = { queue = function() end }
package.loaded["socket"] = {
    gettime = function() return fake_now end,
    tcp = function() return nil, "mock" end,
    select = function() return {}, {} end,
    dns = { toip = function() return "127.0.0.1" end },
}

local chat = require("kr_mp.chat")
local ime_win = require("kr_mp.ime_win")
local tcp_stream = require("kr_mp.tcp_stream")
local overlay = require("kr_mp.overlay")

-- Prevent real Win32 COM/IMM calls during headless unit tests unless explicitly mocked
ime_win._mock_provider = function() return nil end

-- 1. UTF-8 sanitization & backspace pop
check(chat.sanitize_text("你好\r\n世界\0\7!", 180) == "你好 世界!", "sanitize strips control chars and normalizes CRLF")
check(chat.utf8_pop_char("你好A") == "你好", "utf8_pop_char pops ASCII")
check(chat.utf8_pop_char("你好") == "你", "utf8_pop_char pops 3-byte Chinese char cleanly")
check(chat.utf8_pop_char("你") == "", "utf8_pop_char pops last Chinese char cleanly")
local long_zh = string.rep("塔", 100) -- 300 bytes
local trunc_zh = chat.sanitize_text(long_zh, 180)
check(#trunc_zh == 180 and (#trunc_zh % 3) == 0, "UTF-8 truncation never splits 3-byte Chinese rune")
local trunc_odd = chat.sanitize_text(long_zh, 10)
check(#trunc_odd == 9 and trunc_odd == "塔塔塔", "UTF-8 truncation stops on boundary for non-multiple byte cap")
-- Invalid byte sequence dropped cleanly
check(chat.sanitize_text("OK\255\128好", 180) == "OK好", "sanitize drops invalid UTF-8 bytes")

-- 2. Transport send modes: LAN native CHAT, Online native CHAT, Online legacy VOICE l=-1 fallback
local sent = {}
local mock_transport = {
    _online = false,
    _connected = true,
    is_online = function(self) return self._online end,
    is_connected = function(self) return self._connected end,
    send = function(_, m) sent[#sent + 1] = m; return true end,
}
local mock_lobby = {
    open = true,
    view = "room",
    sub_modal = nil,
    focused_field = nil,
    local_pid = 1,
    peer_connected = true,
    server_chat_ok = true,
    server_voice_ok = true,
    set_focus = function(self, f) self.focused_field = f end,
}
local mock_coop = {
    _active = false,
    local_pid = 1,
    is_active = function(self) return self._active end,
}
local toasts = {}
local mock_overlay = {
    show_toast = function(_, msg) toasts[#toasts + 1] = msg end,
}

chat:init({}, mock_transport, mock_lobby, mock_coop, mock_overlay)

-- 2a. LAN direct CHAT
local ok1 = chat:send_text("  一起打第五代!  ")
check(ok1 == true and #sent == 1 and sent[1].t == "CHAT" and sent[1].pid == 1 and sent[1].text == "一起打第五代!",
    "LAN sends native CHAT packet")
check(#chat.messages == 1 and chat.messages[1].is_self == true and chat.unread == 0,
    "Self message added to history without incrementing unread")

-- 2b. Cooldown rate limit blocks immediate double-send
local ok_spam, spam_err = chat:send_text("刷屏")
check(ok_spam == false and spam_err == "rate_limit", "Client send cooldown blocks instant spam")

-- 2c. Online new server (server_chat_ok = true)
fake_now = fake_now + 1.0
mock_transport._online = true
mock_lobby.server_chat_ok = true
local ok2 = chat:send_text("公网新版测试")
check(ok2 == true and sent[2].t == "CHAT" and sent[2].text == "公网新版测试",
    "Online new server sends native CHAT")

-- 2d. Online legacy server (v2.3.0: server_chat_ok=false, server_voice_ok=true) -> VOICE l=-1 fallback!
fake_now = fake_now + 1.0
mock_lobby.server_chat_ok = false
mock_lobby.server_voice_ok = true
local ok3 = chat:send_text("兼容旧服中文聊!")
check(ok3 == true and sent[3].t == "VOICE" and sent[3].l == -1 and sent[3].d:sub(1, 6) == "!CHAT:",
    "Legacy online server encodes chat inside VOICE l=-1 envelope")

-- 2e. Receiver intercepts legacy VOICE l=-1 envelope cleanly (and ignores real audio VOICE l=35)
local handled_real_voice = chat:try_handle_legacy_voice_chat({ t = "VOICE", pid = 2, d = "AAAA", l = 35 })
check(handled_real_voice == false, "Real VOICE packet is NOT swallowed by chat")
local handled_legacy = chat:try_handle_legacy_voice_chat({ t = "VOICE", pid = 2, d = sent[3].d, l = sent[3].l })
check(handled_legacy == true, "Legacy VOICE l=-1 chat envelope is intercepted")
check(#chat.messages == 4 and chat.messages[4].pid == 2 and chat.messages[4].text == "兼容旧服中文聊!" and chat.unread == 1,
    "Decoded legacy chat arrives intact with unread=1")

-- 2f. tcp_stream NEVER drops VOICE l=-1 legacy chat even while lockstep is waiting!
local flushed = {}
local fake_sock = {
    send = function(_, chunk, off) flushed[#flushed + 1] = chunk:sub(off); return #chunk end,
}
local conn = { state = "connected", boot = { lockstep = { waiting_for_peer = true } }, voice_dropped = 0 }
tcp_stream.reset_io_buffers(conn)
check(tcp_stream.send(conn, fake_sock, { t = "VOICE", d = "audio", l = 40 }) == false,
    "tcp_stream still drops live audio VOICE when lockstep waiting")
check(tcp_stream.send(conn, fake_sock, sent[3]) == true and #flushed == 1,
    "tcp_stream delivers legacy VOICE l=-1 chat reliably even when lockstep waiting")

-- 3. Keyboard, IME composition & focus safety
check(chat:is_typing() == false, "Chat starts closed")
-- Enter opens chat in lobby room
check(chat:keypressed("return", false) == true and chat:is_typing() == true, "Enter opens chat in lobby room")
check(chat.unread == 0, "Opening chat clears unread counter")
check(text_input_state == true and key_repeat_state == true, "Opening chat enables textinput & keyRepeat")

-- Chinese IME composition protects draft against Backspace/Enter/Esc while composing
chat:textinput("你好")
check(chat.draft == "你好", "textinput appends Chinese text")
chat:textedited("shijie", 0, 6)
check(chat.ime_text == "shijie", "textedited stores IME pre-edit string")
check(chat:keypressed("backspace", false) == true and chat.draft == "你好",
    "Backspace while IME composing does not eat committed draft")
check(chat:keypressed("return", false) == true and chat.draft == "你好" and chat:is_typing() == true,
    "Enter while IME composing does not send prematurely")
check(chat:keypressed("escape", false) == true and chat.ime_text == "" and chat:is_typing() == true,
    "Esc while IME composing clears pre-edit without closing chat")
-- Now committed textinput + backspace repeat + Ctrl+V paste
chat:textinput("世界")
check(chat.draft == "你好世界", "textinput appends committed IME text")
check(chat:keypressed("backspace", true) == true and chat.draft == "你好世", "Key-repeat Backspace deletes UTF-8 char")
-- All gameplay hotkeys swallowed while typing
check(chat:keypressed("1", false) == true and chat:keypressed("space", false) == true and chat:keypressed("m", false) == true,
    "Gameplay and voice hotkeys swallowed while typing")
check(chat:keyreleased("space") == true, "keyreleased swallowed while typing")

-- Submit in lobby room keeps chat drawer open for back-and-forth chatting
fake_now = fake_now + 1.0
check(chat:keypressed("return", false) == true and chat.draft == "" and chat:is_typing() == true,
    "Enter submits draft and keeps lobby chat drawer open")
check(chat.messages[#chat.messages].text == "你好世", "Submitted Chinese draft recorded")
-- Empty Enter closes lobby chat
check(chat:keypressed("return", false) == true and chat:is_typing() == false, "Empty Enter closes chat")
check(text_input_state == false and key_repeat_state == false, "Closing chat restores textinput & keyRepeat")

-- Battle context: bare Enter is returned to FL 8.2.0's wave hotkey; T or Shift+Enter opens battle chat!
mock_lobby.open = false
mock_coop._active = true
text_input_state = false
check(chat:keypressed("return", false) == false and chat:is_typing() == false,
    "Bare Enter in battle does NOT steal FL 8.2.0 next-wave shortcut")
check(chat:keypressed("t", false) == true and chat:is_typing() == true and chat.input_context == "battle",
    "T key opens battle chat cleanly")
check(text_input_state == false,
    "Opening battle chat via T defers setTextInput(true) until keyrelease/update so WM_CHAR('t') cannot leak")
-- Trailing WM_CHAR('t') / IME pre-edit('t') from the opening T press MUST be swallowed
check(chat:textinput("t") == true and chat.draft == "",
    "Trailing textinput('t') right after T-open is swallowed without polluting draft")
chat:close_input(true)

-- Also verify trailing IME textedited('t') right after T-open is swallowed cleanly
text_input_state = false
check(chat:keypressed("t", false) == true and chat:is_typing() == true, "T re-opens battle chat")
check(chat:textedited("t", 0, 1) == true and chat.ime_text == "",
    "Trailing textedited('t') right after T-open is swallowed without starting IME composition")
-- Releasing T or ticking update activates setTextInput(true)
chat:keyreleased("t")
check(text_input_state == true, "Releasing T activates deferred setTextInput(true)")
-- User intentionally typing 't' next (keypressed + textinput) MUST NOT be swallowed!
check(chat:keypressed("t", false) == true, "Subsequent intentional T keydown clears open-key guard")
check(chat:textinput("t") == true and chat.draft == "t", "Intentional 't' after open is preserved")
chat.draft = ""

-- Mock Windows TSF/IMM32 IME candidate list polling, key guards, and rendering
ime_win._mock_provider = function()
    return {
        candidates = { "他说", "特色", "探索", "踏实", "抬手" },
        selection = 2,
        page = 1,
        page_count = 3,
        native_shown = false,
        source = "tsf",
    }
end
chat:textedited("ts", 0, 2)
chat:update(0.05)
check(chat.ime_candidates ~= nil and #chat.ime_candidates.candidates == 5 and chat.ime_candidates.selection == 2,
    "IME candidate bridge populates candidate list while typing")
check(chat:keypressed("return", false) == true and chat:is_typing() == true,
    "Active IME candidates prevent premature Enter submission")
chat:draw(mock_lobby, mock_coop)
-- Reading-only IME (ime_text empty but reading string active) still keeps candidate bar visible
ime_win._mock_provider = function()
    return { candidates = { "他", "她" }, selection = 1, page = 1, page_count = 1, reading = "ta", native_shown = false, source = "tsf" }
end
chat.ime_text = ""
chat:update(0.05)
check(chat.ime_candidates ~= nil and chat.ime_candidates.reading == "ta",
    "Reading-only IME keeps candidate bar visible")
-- After commit (no ime_text and no reading), stale TSF element cannot leave a ghost bar
ime_win._mock_provider = function()
    return { candidates = { "残留" }, selection = 1, page = 1, page_count = 1, native_shown = false, source = "tsf" }
end
chat:update(0.05)
check(chat.ime_candidates == nil, "No ghost candidate bar after composition ends")
-- When native OS IME popup is already shown, custom bar suppresses itself to avoid duplicates
ime_win._mock_provider = function()
    return { candidates = { "原生" }, selection = 1, page = 1, page_count = 1, native_shown = true, source = "tsf" }
end
chat:textedited("ys", 0, 2)
chat:update(0.05)
check(chat.ime_candidates == nil, "Custom candidate bar hides itself if native OS IME UI is already shown")
chat.ime_text = ""
ime_win._mock_provider = function() return nil end
chat:update(0.05)

chat:textinput("补防空")
fake_now = fake_now + 1.0
check(chat:keypressed("return", false) == true and chat:is_typing() == false,
    "Battle chat auto-closes right after sending message")
check(chat.messages[#chat.messages].text == "补防空", "Battle chat message sent cleanly")
-- Shift+Enter also opens battle chat as fallback
love.keyboard.isDown = function(k) return k == "lshift" end
check(chat:keypressed("return", false) == true and chat:is_typing() == true and chat.input_context == "battle",
    "Shift+Enter opens battle chat as fallback")
love.keyboard.isDown = function() return false end
chat:close_input(true)

-- Draw both battle and lobby chat (active & passive) without error
chat:open_input("battle")
chat:draw(mock_lobby, mock_coop)
check(chat._panel_rect ~= nil and #chat._buttons >= 7, "Battle chat drawer renders panel + quick chips + send + close")
check(text_input_rect ~= nil and text_input_rect.w > 50, "IME screen rect updated from drawn input box")
chat:close_input(true)
chat:draw(mock_lobby, mock_coop) -- passive feed

mock_lobby.open = true
mock_coop._active = false
chat:open_input("lobby")
chat:draw(mock_lobby, mock_coop)
check(chat._panel_rect ~= nil and #chat._buttons >= 7, "Lobby chat drawer renders panel + quick chips + send + close")
chat:close_input(true)

-- 4. Battle HUD geometry zero-overlap verification across all modes & resolutions!
local function rects_overlap(a, b)
    return a.x < (b.x + b.w) and (a.x + a.w) > b.x and a.y < (b.y + b.h) and (a.y + a.h) > b.y
end

for _, res in ipairs({ { 960, 540 }, { 1280, 720 }, { 1920, 1080 } }) do
    fake_sw, fake_sh = res[1], res[2]
    for _, econ in ipairs({ "independent", "shared" }) do
        for _, tmode in ipairs({ "owned", "shared" }) do
            for _, vok in ipairs({ true, false }) do
                for _, chat_en in ipairs({ true, false }) do
                    overlay.visible = true
                    overlay.voice_panel_open = false
                    overlay:set_status({
                        mp_active = true,
                        mp_online = true,
                        mp_room_code = "ABCD",
                        mp_pid = 1,
                        mp_econ = econ,
                        mp_tower_mode = tmode,
                        mp_tower_marks = true,
                        mp_g1 = 350,
                        mp_g2 = 350,
                        mp_rtt = 22,
                        mp_delay_ms = 100,
                        mp_phase = "RUNNING",
                        mp_speed = 1,
                        mp_sync_ok = 10,
                        mp_voice_ok = vok,
                        mp_voice_mode = "ptt",
                        mp_voice_label = "按V麦",
                        mp_chat_enabled = chat_en,
                        mp_chat_open = false,
                        mp_chat_unread = 2,
                    })
                    overlay:draw()
                    local found_chat = nil
                    local overlap_pair = nil
                    for i = 1, #overlay.buttons do
                        local bi = overlay.buttons[i]
                        if bi.id == "mp_chat" then found_chat = bi end
                        for j = i + 1, #overlay.buttons do
                            local bj = overlay.buttons[j]
                            if rects_overlap(bi, bj) then
                                overlap_pair = bi.id .. " vs " .. bj.id
                            end
                        end
                    end
                    local tag = string.format("%dx%d/%s/%s/voice=%s/chat=%s", res[1], res[2], econ, tmode, tostring(vok), tostring(chat_en))
                    check(found_chat ~= nil, "Battle HUD has mp_chat button (" .. tag .. ")")
                    if found_chat then
                        check(chat_en and (found_chat.label == "聊2") or (found_chat.label == "禁聊"),
                            "Battle HUD mp_chat label matches enabled state (" .. tag .. ")")
                    end
                    check(overlap_pair == nil, "Battle HUD zero button overlap (" .. tag .. "): " .. tostring(overlap_pair))
                end
            end
        end
    end
end

-- 4b. Battle HUD emergency right-click disable & 2-click anti-misclick re-enable + Idle HUD toggle
local hud_actions = {}
overlay:init(function(aid, arg) hud_actions[#hud_actions + 1] = { id = aid, arg = arg } end)
fake_sw, fake_sh = 1280, 720
overlay.visible = true
overlay._chat_enable_confirm_until = 0
overlay:set_status({
    mp_active = true, mp_online = false, mp_pid = 1, mp_econ = "independent", mp_tower_mode = "owned",
    mp_phase = "RUNNING", mp_voice_ok = true, mp_chat_enabled = true, mp_chat_open = false, mp_chat_unread = 0,
})
overlay:draw()
local mp_chat_btn = nil
for _, b in ipairs(overlay.buttons) do if b.id == "mp_chat" then mp_chat_btn = b; break end end
check(mp_chat_btn ~= nil, "Found mp_chat button for click test")
local s_hud = overlay._ui_scale or 1
local click_x = (mp_chat_btn.x + mp_chat_btn.w * 0.5) * s_hud
local click_y = (mp_chat_btn.y + mp_chat_btn.h * 0.5) * s_hud
check(overlay:mousepressed(click_x, click_y, 2) == true and #hud_actions == 1
    and hud_actions[1].id == "mp_chat_toggle" and hud_actions[1].arg == false,
    "Right-clicking Battle HUD mp_chat triggers immediate mp_chat_toggle(false)")
-- When disabled, 1st left-click only arms 3s confirmation; 2nd left-click re-enables
overlay.state.mp_chat_enabled = false
hud_actions = {}
check(overlay:mousepressed(click_x, click_y, 1) == true and #hud_actions == 0,
    "First left-click on disabled Battle HUD 禁聊 arms confirmation without immediately enabling")
overlay:draw()
local arm_btn = nil
for _, b in ipairs(overlay.buttons) do if b.id == "mp_chat" then arm_btn = b; break end end
check(arm_btn ~= nil and arm_btn.label == "恢复?", "Armed disabled chat button changes label to 恢复?")
check(overlay:mousepressed(click_x, click_y, 1) == true and #hud_actions == 1
    and hud_actions[1].id == "mp_chat_toggle" and hud_actions[1].arg == true,
    "Second left-click within 3s confirms re-enabling Battle HUD chat")

-- Idle HUD ("进入游戏的时候") exposes mp_chat_toggle with zero button overlap
overlay:set_status({ mp_active = false, mode = "IDLE", socket_ok = true, has_replay = true, mp_chat_enabled = false })
overlay:draw()
local idle_toggle, idle_overlap = nil, nil
for i = 1, #overlay.buttons do
    local bi = overlay.buttons[i]
    if bi.id == "mp_chat_toggle" then idle_toggle = bi end
    for j = i + 1, #overlay.buttons do
        if rects_overlap(bi, overlay.buttons[j]) then
            idle_overlap = bi.id .. " vs " .. overlay.buttons[j].id
        end
    end
end
check(idle_toggle ~= nil and idle_toggle.label == "队聊:关", "Idle HUD displays streamer chat toggle button")
check(idle_overlap == nil, "Idle HUD zero button overlap: " .. tostring(idle_overlap))

-- 5. Streamer-safe chat disable switch: instant wipe, silent packet drop, hotkey block, drawer 屏蔽 button
local prefs_saved_cnt = 0
mock_lobby.save_prefs = function() prefs_saved_cnt = prefs_saved_cnt + 1 end
mock_lobby.open = true
mock_coop._active = false
chat:set_enabled(true, true)
chat:reset()
chat:push_message(2, "正常消息", false)
chat:open_input("lobby")
chat.draft = "还没发"
chat.ime_text = "abc"
chat:draw(mock_lobby, mock_coop)
-- Click drawer header [屏蔽] button
local disable_btn = nil
for _, b in ipairs(chat._buttons) do if b.id == "chat_disable" then disable_btn = b; break end end
check(disable_btn ~= nil, "Chat drawer header renders 屏蔽 button")
if disable_btn then
    check(chat:mousepressed(disable_btn.x + disable_btn.w * 0.5, disable_btn.y + disable_btn.h * 0.5, 1) == true,
        "Clicking drawer 屏蔽 button consumes click")
end
check(chat:is_enabled() == false and chat:is_typing() == false and #chat.messages == 0 and chat.unread == 0
    and chat.draft == "" and chat.ime_text == "" and prefs_saved_cnt == 1,
    "Disabling chat wipes history/unread/draft, closes drawer, and saves prefs")

-- Incoming CHAT & legacy VOICE l=-1 chat are silently dropped (while legacy packet is still consumed before voice.lua)
check(chat:on_remote_message(2, "脏话测试") == false and #chat.messages == 0 and chat.unread == 0,
    "Disabled chat silently drops remote CHAT messages")
local legacy_profane = { t = "VOICE", pid = 2, d = sent[3].d, l = -1 }
check(chat:try_handle_legacy_voice_chat(legacy_profane) == true and #chat.messages == 0 and chat.unread == 0,
    "Disabled chat consumes legacy VOICE l=-1 chat without displaying or bumping unread")
check(chat:try_handle_legacy_voice_chat({ t = "VOICE", pid = 2, d = "AAAA", l = 35 }) == false,
    "Disabled chat never interferes with real voice audio packets")
local sent_before_dis = #sent
local ok_dis, err_dis = chat:send_text("发不出去")
check(ok_dis == false and err_dis == "disabled" and #sent == sent_before_dis,
    "send_text blocked when chat is disabled")
check(chat:open_input("lobby") == false and chat:is_typing() == false,
    "open_input blocked when chat is disabled")
check(chat:keypressed("return", false) == false and chat:is_typing() == false,
    "Lobby Enter does not open chat when disabled")
mock_lobby.open = false
mock_coop._active = true
check(chat:keypressed("t", false) == false and chat:is_typing() == false,
    "Battle T does not open chat when disabled")
chat:draw(mock_lobby, mock_coop)
check(chat._panel_rect == nil and #chat._buttons == 0, "Disabled chat draws nothing")

-- 6. Lobby Home & War Table Room chat toggle button zero-overlap + prefs persistence boot order
local lobby_draw = require("kr_mp.lobby_draw")
local lobby_input = require("kr_mp.lobby_input")
local lobby_prefs = require("kr_mp.lobby_prefs")
local proto = require("kr_mp.proto")
local fake_lobby_for_draw = {
    open = true,
    view = "home",
    net_tab = "sakura",
    role = "host",
    peer_connected = true,
    local_ready = false,
    chat_enabled = false,
    chat = chat,
    privacy_mask = false,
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
        level_idx = 101, level_difficulty = 2, econ_mode = "independent", tower_mode = "owned",
        input_delay_turns = 2, heroes = { 53, 54 }, towers = { 1, 2, 3, 4, 5, 6 },
    },
    ensure_room_defaults = function() end,
    normalize_delay_turns = function(v) return tonumber(v) or 2 end,
    DELAY_LABELS = { [2] = "缓冲:局域网100ms" },
    transport = {
        is_online = function() return false end,
        is_connecting = function() return false end,
        get_rtt_ms = function() return 10 end,
        get_port = function() return 17777 end,
        is_port_drifted = function() return false end,
        get_lan_rooms = function() return {} end,
    },
    overlay = mock_overlay,
    buttons = {},
    save_prefs = function() end,
}
for _, tab in ipairs({ "sakura", "lan", "online" }) do
    fake_lobby_for_draw.view = "home"
    fake_lobby_for_draw.net_tab = tab
    lobby_draw.draw(fake_lobby_for_draw)
    local found_sw, ov = nil, nil
    for i = 1, #fake_lobby_for_draw.buttons do
        local bi = fake_lobby_for_draw.buttons[i]
        if bi.id == "toggle_chat_enabled" then found_sw = bi end
        for j = i + 1, #fake_lobby_for_draw.buttons do
            if rects_overlap(bi, fake_lobby_for_draw.buttons[j]) then
                ov = bi.id .. " vs " .. fake_lobby_for_draw.buttons[j].id
            end
        end
    end
    check(found_sw ~= nil and found_sw.label == "队聊:关", "Lobby home (" .. tab .. ") renders 队聊:关 switch")
    check(ov == nil, "Lobby home (" .. tab .. ") zero button overlap: " .. tostring(ov))
end
fake_lobby_for_draw.view = "room"
lobby_draw.draw(fake_lobby_for_draw)
local room_sw, room_ch, room_ov = nil, nil, nil
for i = 1, #fake_lobby_for_draw.buttons do
    local bi = fake_lobby_for_draw.buttons[i]
    if bi.id == "toggle_chat_enabled" then room_sw = bi end
    if bi.id == "toggle_room_chat" then room_ch = bi end
    for j = i + 1, #fake_lobby_for_draw.buttons do
        if rects_overlap(bi, fake_lobby_for_draw.buttons[j]) then
            room_ov = bi.id .. " vs " .. fake_lobby_for_draw.buttons[j].id
        end
    end
end
check(room_sw ~= nil and room_sw.label == "队聊:关", "War Table room renders 队聊:关 switch beside start CTA")
check(room_ch ~= nil and room_ch.label == "已禁聊" and room_ch.disabled == true,
    "War Table room chat button reflects disabled state cleanly")
check(room_ov == nil, "War Table room zero button overlap: " .. tostring(room_ov))

-- Prefs persistence across boot order (lobby_prefs.load_prefs BEFORE chat:init!)
local orig_writable = proto.get_writable_dir
local tmp_dir = _KR_REPO .. "/logs/_test_chat_prefs"
os.execute('mkdir "' .. tmp_dir:gsub("/", "\\") .. '" >nul 2>nul')
proto.get_writable_dir = function() return tmp_dir end
lobby_prefs.save_prefs(fake_lobby_for_draw)
local fresh_lobby = {
    chat_enabled = true,
    room = { level_idx = 101, level_difficulty = 2, econ_mode = "independent", tower_mode = "owned", input_delay_turns = 2, heroes = { 53, 54 }, towers = { 1 } },
    ensure_room_defaults = function() end,
    normalize_delay_turns = function(v) return tonumber(v) or 2 end,
}
lobby_prefs.load_prefs(fresh_lobby)
check(fresh_lobby.chat_enabled == false, "lobby_prefs.load_prefs restores chat_enabled=false before chat:init")
chat:init({}, mock_transport, fresh_lobby, mock_coop, mock_overlay)
check(chat:is_enabled() == false, "chat:init inherits restored chat_enabled=false from lobby")
-- Toggle back ON via lobby_input BTN_HANDLERS
fresh_lobby.chat = chat
fresh_lobby.overlay = mock_overlay
fresh_lobby.save_prefs = function() lobby_prefs.save_prefs(fresh_lobby) end
fresh_lobby.set_focus = function() end
lobby_input.handle_button(fresh_lobby, { id = "toggle_chat_enabled" })
check(chat:is_enabled() == true and fresh_lobby.chat_enabled == true,
    "Lobby toggle_chat_enabled flips chat back ON and syncs state")
os.remove(tmp_dir .. "/kr_mp_prefs.json")
os.execute('rmdir "' .. tmp_dir:gsub("/", "\\") .. '" >nul 2>nul')
proto.get_writable_dir = orig_writable

-- 7. History cap <= 40
chat:set_enabled(true, true)
chat:reset()
for i = 1, 55 do
    chat:push_message((i % 2) + 1, "msg-" .. tostring(i), false)
end
check(#chat.messages == 40 and chat.messages[1].text == "msg-16" and chat.messages[40].text == "msg-55",
    "Chat history ring buffer strictly bounded to 40 messages")

print(string.format("VERIFY_CHAT: PASS=%d FAIL=%d", pass_cnt, fail_cnt))
assert(fail_cnt == 0, "verify_chat failed with " .. tostring(fail_cnt) .. " failures")
