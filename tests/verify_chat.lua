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
        line = function() end,
        polygon = function() end,
        print = function() end,
        printf = function() end,
        newMesh = function() return nil end,
        newImage = function() return nil end,
        draw = function() end,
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
local tcp_stream = require("kr_mp.tcp_stream")
local overlay = require("kr_mp.overlay")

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
check(chat:keypressed("return", false) == false and chat:is_typing() == false,
    "Bare Enter in battle does NOT steal FL 8.2.0 next-wave shortcut")
check(chat:keypressed("t", false) == true and chat:is_typing() == true and chat.input_context == "battle",
    "T key opens battle chat cleanly")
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
                    mp_chat_open = false,
                    mp_chat_unread = 2,
                })
                overlay:draw()
                local found_chat = false
                local overlap_pair = nil
                for i = 1, #overlay.buttons do
                    local bi = overlay.buttons[i]
                    if bi.id == "mp_chat" then found_chat = true end
                    for j = i + 1, #overlay.buttons do
                        local bj = overlay.buttons[j]
                        if rects_overlap(bi, bj) then
                            overlap_pair = bi.id .. " vs " .. bj.id
                        end
                    end
                end
                local tag = string.format("%dx%d/%s/%s/voice=%s", res[1], res[2], econ, tmode, tostring(vok))
                check(found_chat, "Battle HUD has mp_chat button (" .. tag .. ")")
                check(overlap_pair == nil, "Battle HUD zero button overlap (" .. tag .. "): " .. tostring(overlap_pair))
            end
        end
    end
end

-- 5. History cap <= 40
chat:reset()
for i = 1, 55 do
    chat:push_message((i % 2) + 1, "msg-" .. tostring(i), false)
end
check(#chat.messages == 40 and chat.messages[1].text == "msg-16" and chat.messages[40].text == "msg-55",
    "Chat history ring buffer strictly bounded to 40 messages")

print(string.format("VERIFY_CHAT: PASS=%d FAIL=%d", pass_cnt, fail_cnt))
assert(fail_cnt == 0, "verify_chat failed with " .. tostring(fail_cnt) .. " failures")
