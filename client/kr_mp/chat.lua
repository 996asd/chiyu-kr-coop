-- KR-MP 2P Real-Time Text Chat (War Table Room + In-Battle HUD)
-- Out-of-band pure UI/network module: NEVER touches simulation, PRNG, entities, or lockstep turns.
-- Supports Windows Chinese IME (textedited + setTextInput rect), Android soft keyboard,
-- context-aware quick-chat chips, LAN/Sakura direct CHAT, new Go server native CHAT,
-- and transparent fallback on legacy v2.3.0~v2.5.5 online servers via VOICE l=-1 envelope.
local proto = require("kr_mp.proto")
local transport = require("kr_mp.transport")
local ui = require("kr_mp.ui_assets")
local ime_win = require("kr_mp.ime_win")

local MAX_HISTORY = 40
local MAX_DRAFT_BYTES = 180
local PASSIVE_HOLD_SEC = 7.5
local PASSIVE_FADE_SEC = 1.5
local SEND_COOLDOWN_SEC = 0.25

local QUICK_CHIPS_BATTLE = {
    "缺钱!",
    "补防空!",
    "帮救场!",
    "提前出怪",
    "漂亮!",
}

local QUICK_CHIPS_LOBBY = {
    "准备好了!",
    "换个图?",
    "等我一下",
    "开局吧!",
    "打字聊",
}

local chat = {
    boot = nil,
    transport = nil,
    lobby = nil,
    coop = nil,
    overlay = nil,

    messages = {},       -- { { pid=1|2, text="...", ts=now, is_self=bool }, ... }
    unread = 0,
    enabled = true,      -- Local streamer-safe chat switch (persisted in kr_mp_prefs.json)
    input_open = false,
    input_context = nil, -- "battle" | "lobby"
    draft = "",
    ime_text = "",
    ime_start = 0,
    ime_len = 0,
    ime_candidates = nil,
    scroll_offset = 0,
    last_send_ts = 0,

    _prev_key_repeat = nil,
    _ime_rect_key = nil,
    _ime_poll_accum = 0,
    _defer_textinput = false,
    _swallow_open_char = nil,
    _swallow_open_until = 0,
    _panel_rect = nil,   -- screen pixel rect { x, y, w, h }
    _buttons = {},       -- screen pixel buttons { id, x, y, w, h, text }
    _consumed_down = false,
}

local function now_sec()
    if love and love.timer and love.timer.getTime then
        return love.timer.getTime()
    end
    return os.clock()
end

-- Determine valid UTF-8 codepoint byte length starting at byte index i (returns 0 if invalid).
local function utf8_char_len(s, i)
    local b1 = s:byte(i)
    if not b1 then return 0 end
    if b1 < 0x80 then return 1 end
    if b1 >= 0xC2 and b1 <= 0xDF then
        local b2 = s:byte(i + 1)
        if b2 and b2 >= 0x80 and b2 <= 0xBF then return 2 end
        return 0
    end
    if b1 >= 0xE0 and b1 <= 0xEF then
        local b2, b3 = s:byte(i + 1), s:byte(i + 2)
        if b2 and b3 and b2 >= 0x80 and b2 <= 0xBF and b3 >= 0x80 and b3 <= 0xBF then
            if (b1 == 0xE0 and b2 < 0xA0) or (b1 == 0xED and b2 >= 0xA0) then return 0 end
            return 3
        end
        return 0
    end
    if b1 >= 0xF0 and b1 <= 0xF4 then
        local b2, b3, b4 = s:byte(i + 1), s:byte(i + 2), s:byte(i + 3)
        if b2 and b3 and b4
            and b2 >= 0x80 and b2 <= 0xBF
            and b3 >= 0x80 and b3 <= 0xBF
            and b4 >= 0x80 and b4 <= 0xBF then
            if (b1 == 0xF0 and b2 < 0x90) or (b1 == 0xF4 and b2 > 0x8F) then return 0 end
            return 4
        end
        return 0
    end
    return 0
end

-- Sanitize control bytes & truncate cleanly on valid UTF-8 codepoint boundaries (never splits CJK bytes).
function chat.sanitize_text(raw, max_bytes)
    if type(raw) ~= "string" then return "" end
    local limit = tonumber(max_bytes) or MAX_DRAFT_BYTES
    local cleaned = raw:gsub("[\r\n\t]+", " "):gsub("[%z\1-\31\127]", "")
    local out = {}
    local bytes = 0
    local i = 1
    local n = #cleaned
    while i <= n do
        local clen = utf8_char_len(cleaned, i)
        if clen > 0 then
            if bytes + clen > limit then break end
            out[#out + 1] = cleaned:sub(i, i + clen - 1)
            bytes = bytes + clen
            i = i + clen
        else
            i = i + 1
        end
    end
    return table.concat(out)
end

function chat.trim_text(s)
    if type(s) ~= "string" then return "" end
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

function chat.utf8_pop_char(s)
    if type(s) ~= "string" or #s == 0 then return "" end
    local i = #s
    while i > 1 do
        local b = s:byte(i)
        if b < 128 or b >= 192 then break end
        i = i - 1
    end
    return s:sub(1, i - 1)
end

-- Trim leading UTF-8 codepoints until string fits within max_w pixels so tail & IME caret stay visible.
local function fit_tail_text(font, text, max_w)
    if type(text) ~= "string" or #text == 0 then return "" end
    if not font or ui.font_w(font, text) <= max_w then return text end
    local i = 1
    local n = #text
    while i <= n do
        local clen = utf8_char_len(text, i)
        i = i + (clen > 0 and clen or 1)
        local sub = text:sub(i)
        if ui.font_w(font, sub) <= max_w then
            return sub
        end
    end
    return ""
end

function chat:init(boot, transport, lobby, coop, overlay)
    self.boot = boot
    self.transport = transport
    self.lobby = lobby
    self.coop = coop
    self.overlay = overlay
    self.enabled = (lobby == nil) or (lobby.chat_enabled ~= false)
    self:reset()
end

function chat:is_enabled()
    return self.enabled ~= false
end

function chat:set_enabled(flag, silent)
    local next_on = (flag ~= false)
    self.enabled = next_on
    if self.lobby then self.lobby.chat_enabled = next_on end
    if not next_on then
        self:close_input(true)
        self.messages = {}
        self.unread = 0
        self.draft = ""
        self.ime_text = ""
        self.ime_candidates = nil
    end
    if not silent and self.overlay then
        self.overlay:show_toast(
            next_on and "已开启双人队聊：可按 T / Enter 收发文字消息。"
                or "已关闭双人队聊（直播安全模式）：已清屏并彻底屏蔽一切聊天消息！",
            3.0
        )
    end
    return next_on
end

function chat:reset()
    self:close_input()
    self.messages = {}
    self.unread = 0
    self.draft = ""
    self.ime_text = ""
    self.scroll_offset = 0
end

function chat:is_typing()
    return self.input_open == true
end

function chat:get_unread_count()
    return self.unread or 0
end

function chat:get_context(lobby, coop)
    local lb = lobby or self.lobby
    local cp = coop or self.coop
    if lb and lb.open then
        if lb.view == "room" then
            return "lobby"
        end
        return nil
    end
    if cp and cp:is_active() then
        return "battle"
    end
    return nil
end

function chat:can_open_in_current_context()
    if not self:is_enabled() then return false end
    local lb = self.lobby
    if lb and lb.open then
        return lb.view == "room" and lb.sub_modal == nil and lb.focused_field == nil
    end
    return (self.coop and self.coop:is_active()) == true
end

local function activate_deferred_textinput(self)
    if not self._defer_textinput then return end
    self._defer_textinput = false
    if self.input_open then
        ime_win.set_text_input(true)
        self._ime_rect_key = nil
    end
end

local function refresh_ime_candidates(self)
    if not self.input_open then
        self.ime_candidates = nil
        return
    end
    local res = ime_win.poll_candidates()
    if not res or res.native_shown then
        self.ime_candidates = nil
        return
    end
    local has_comp = (type(self.ime_text) == "string" and #self.ime_text > 0)
        or (type(res.reading) == "string" and #res.reading > 0)
    if not has_comp then
        self.ime_candidates = nil
        return
    end
    self.ime_candidates = res
end

function chat:update(dt)
    if not self.input_open then return end
    if self._defer_textinput then
        activate_deferred_textinput(self)
    end
    self._ime_poll_accum = (self._ime_poll_accum or 0) + (tonumber(dt) or 0)
    if self._ime_poll_accum >= 0.03 then
        self._ime_poll_accum = 0
        refresh_ime_candidates(self)
    end
end

function chat:shutdown()
    self:close_input(true)
    ime_win.shutdown()
end

local function update_ime_rect(self, sx, sy, sw, sh)
    if not self.input_open or self._defer_textinput then
        return
    end
    local ix = math.max(0, math.floor(sx + 0.5))
    local iy = math.max(0, math.floor(sy + 0.5))
    local iw = math.max(20, math.floor(sw + 0.5))
    local ih = math.max(18, math.floor(sh + 0.5))
    local key = string.format("%d,%d,%d,%d", ix, iy, iw, ih)
    if self._ime_rect_key ~= key then
        self._ime_rect_key = key
        ime_win.set_text_input(true, ix, iy, iw, ih)
    end
end

function chat:open_input(ctx_override, opts)
    if not self:is_enabled() then
        if self.overlay then
            self.overlay:show_toast("队聊已关闭（直播保护中），如需聊天请先打开「队聊」开关。", 2.6)
        end
        return false
    end
    local ctx = ctx_override or self:get_context()
    if not ctx then return false end
    local defer_key = (type(opts) == "table" and type(opts.defer_key) == "string" and #opts.defer_key > 0)
        and opts.defer_key:lower() or nil
    if self.lobby and self.lobby.open and self.lobby.sub_modal ~= nil then
        self.lobby.sub_modal = nil
    end
    if self.lobby and self.lobby.focused_field ~= nil and self.lobby.set_focus then
        self.lobby:set_focus(nil)
    end
    if self.overlay then
        self.overlay.voice_panel_open = false
    end
    if not self.input_open and love and love.keyboard then
        if love.keyboard.hasKeyRepeat then
            local ok, prev = pcall(love.keyboard.hasKeyRepeat)
            if ok then self._prev_key_repeat = prev end
        end
        if love.keyboard.setKeyRepeat then
            pcall(love.keyboard.setKeyRepeat, true)
        end
        if defer_key then
            -- Defer setTextInput(true) until next update/keyrelease so the opening hotkey's
            -- trailing WM_CHAR / IME composition never leaks into the chat box (e.g. pressing T typing "t").
            self._defer_textinput = true
            self._swallow_open_char = defer_key
            self._swallow_open_until = now_sec() + 0.15
        else
            self._defer_textinput = false
            self._swallow_open_char = nil
            self._swallow_open_until = 0
            ime_win.set_text_input(true)
        end
    end
    self.input_open, self.input_context = true, ctx
    self.unread, self.scroll_offset = 0, 0
    self.ime_text, self.ime_start, self.ime_len, self.ime_candidates = "", 0, 0, nil
    self._ime_poll_accum, self._ime_rect_key = 0, nil
    ui.play_sfx("open")
    return true
end

function chat:close_input(silent)
    local was_open = self.input_open
    self.input_open, self.input_context, self.scroll_offset = false, nil, 0
    self.ime_text, self.ime_start, self.ime_len, self.ime_candidates = "", 0, 0, nil
    self._ime_poll_accum, self._ime_rect_key, self._defer_textinput = 0, nil, false
    self._swallow_open_char, self._swallow_open_until = nil, 0
    self._panel_rect, self._buttons, self._consumed_down = nil, {}, false
    if was_open then
        local keep_text_input = (self.lobby and self.lobby.open and self.lobby.focused_field ~= nil)
        if love and love.keyboard and self._prev_key_repeat ~= nil and love.keyboard.setKeyRepeat then
            pcall(love.keyboard.setKeyRepeat, self._prev_key_repeat)
        end
        self._prev_key_repeat = nil
        if keep_text_input then
            ime_win.clear_composition()
        else
            ime_win.set_text_input(false)
        end
        if not silent then ui.play_sfx("close") end
    end
end

function chat:toggle_input(ctx_override)
    if self.input_open then
        self:close_input()
        return false
    end
    return self:open_input(ctx_override)
end

function chat:push_message(pid, text, is_self)
    local clean = chat.trim_text(chat.sanitize_text(text, MAX_DRAFT_BYTES))
    if #clean == 0 then return nil end
    local entry = {
        pid = (tonumber(pid) == 2) and 2 or 1,
        text = clean,
        ts = now_sec(),
        is_self = (is_self == true),
    }
    self.messages[#self.messages + 1] = entry
    while #self.messages > MAX_HISTORY do
        table.remove(self.messages, 1)
    end
    self.scroll_offset = 0
    if not is_self then
        if not self.input_open then
            self.unread = math.min(99, (self.unread or 0) + 1)
        end
        ui.play_sfx("tab")
    end
    return entry
end

function chat:send_text(raw_text)
    if not self:is_enabled() then return false, "disabled" end
    local clean = chat.trim_text(chat.sanitize_text(raw_text, MAX_DRAFT_BYTES))
    if #clean == 0 then return false, "empty" end
    local now = now_sec()
    if (now - (self.last_send_ts or 0)) < SEND_COOLDOWN_SEC then
        if self.overlay then self.overlay:show_toast("发言太快了，请稍等片刻。", 1.6) end
        return false, "rate_limit"
    end
    local lb = self.lobby
    local tr = self.transport
    if not tr or not tr:is_connected() then
        if self.overlay then self.overlay:show_toast("当前尚未连接房间，无法发送消息。", 2.2) end
        return false, "not_connected"
    end
    if lb and lb.peer_connected ~= true and not (self.coop and self.coop:is_active()) then
        if self.overlay then self.overlay:show_toast("等待 2P 队友加入房间后即可聊天！", 2.2) end
        return false, "no_peer"
    end

    local local_pid = (self.coop and self.coop:is_active() and self.coop.local_pid)
        or (lb and lb.local_pid) or 1

    local pkt
    if tr:is_online() then
        if lb and lb.server_chat_ok == true then
            pkt = { t = "CHAT", text = clean }
        elseif lb and lb.server_voice_ok == true then
            -- Transparent compatibility relay for legacy v2.3.0~v2.5.5 kr-mp-server binaries
            pkt, clean = transport.encode_compat("chat", clean, {
                shrink_fn = function(s) return chat.trim_text(chat.sanitize_text(s, 120)) end,
            })
        else
            if self.overlay then
                self.overlay:show_toast("当前公网中继服版本过旧，不支持队聊转发。", 3.0)
            end
            return false, "server_unsupported"
        end
    else
        pkt = { t = "CHAT", pid = local_pid, text = clean }
    end

    local ok = tr:send(pkt)
    if not ok then
        if self.overlay then self.overlay:show_toast("消息发送失败：网络连接已中断。", 2.4) end
        return false, "send_failed"
    end
    self.last_send_ts = now
    self:push_message(local_pid, clean, true)
    return true
end

-- Returns true if the VOICE message was a legacy chat envelope (and thus consumed before voice.lua).
function chat:try_handle_legacy_voice_chat(msg)
    local kind, decoded = transport.decode_compat(msg)
    if kind ~= "chat" then return false end
    if decoded then self:on_remote_message(msg.pid, decoded) end
    return true
end

function chat:on_remote_message(pid, text)
    if not self:is_enabled() then return false end
    if type(text) ~= "string" then return false end
    local local_pid = (self.coop and self.coop:is_active() and self.coop.local_pid)
        or (self.lobby and self.lobby.local_pid) or 1
    local sender_pid = tonumber(pid) or (3 - local_pid)
    return self:push_message(sender_pid, text, false) ~= nil
end

function chat:textedited(text, start, length)
    if not self.input_open then return false end
    local s = (type(text) == "string") and text or ""
    if self._swallow_open_char and now_sec() <= (self._swallow_open_until or 0) then
        if #s > 0 and #(self.ime_text or "") == 0 and s:lower() == self._swallow_open_char then
            self._swallow_open_char = nil
            self.ime_text = ""
            self.ime_start = 0
            self.ime_len = 0
            self.ime_candidates = nil
            ime_win.clear_composition()
            return true
        end
        if #s > 0 then
            self._swallow_open_char = nil
        end
    end
    self.ime_text = s
    self.ime_start = tonumber(start) or 0
    self.ime_len = tonumber(length) or 0
    refresh_ime_candidates(self)
    return true
end

function chat:textinput(t)
    if not self.input_open or type(t) ~= "string" then return false end
    if self._swallow_open_char and now_sec() <= (self._swallow_open_until or 0) then
        local sw = self._swallow_open_char
        self._swallow_open_char = nil
        if t:lower() == sw then
            return true
        end
    else
        self._swallow_open_char = nil
    end
    self.ime_text = ""
    self.ime_start = 0
    self.ime_len = 0
    local clean = chat.sanitize_text(t, MAX_DRAFT_BYTES)
    if #clean > 0 then
        local merged = chat.sanitize_text((self.draft or "") .. clean, MAX_DRAFT_BYTES)
        self.draft = merged
    end
    refresh_ime_candidates(self)
    return true
end

function chat:paste_clipboard()
    if not love or not love.system or not love.system.getClipboardText then return false end
    local ok, clip = pcall(love.system.getClipboardText)
    if not ok or type(clip) ~= "string" or #clip == 0 then return false end
    local clean = chat.sanitize_text(clip, MAX_DRAFT_BYTES)
    if #clean == 0 then return false end
    self.draft = chat.sanitize_text((self.draft or "") .. clean, MAX_DRAFT_BYTES)
    return true
end

function chat:submit_draft()
    local raw = self.draft or ""
    self.draft = ""
    self.ime_text = ""
    local trimmed = chat.trim_text(raw)
    local is_battle = (self.input_context == "battle") or (self:get_context() == "battle")
    if #trimmed > 0 then
        self:send_text(trimmed)
        if is_battle then
            self:close_input(true)
        end
    else
        self:close_input(true)
    end
end

function chat:keypressed(key, isrepeat)
    if self.input_open then
        if not isrepeat then
            self._swallow_open_char = nil
            if self._defer_textinput then
                activate_deferred_textinput(self)
            end
        elseif self._swallow_open_char and type(key) == "string"
            and key:lower() == self._swallow_open_char and now_sec() <= (self._swallow_open_until or 0) then
            return true
        end
        local has_cands = (self.ime_candidates ~= nil and self.ime_candidates.candidates ~= nil
            and #self.ime_candidates.candidates > 0)
        local has_ime = (type(self.ime_text) == "string" and #self.ime_text > 0) or has_cands
        if key == "escape" or key == "acback" then
            if isrepeat then return true end
            if has_ime then
                self.ime_text = ""
                self.ime_candidates = nil
                ime_win.clear_composition()
            else
                self:close_input()
            end
            return true
        end
        if key == "backspace" then
            if not has_ime then
                self.draft = chat.utf8_pop_char(self.draft or "")
            end
            return true
        end
        local ctrl = love and love.keyboard and love.keyboard.isDown
            and (love.keyboard.isDown("lctrl") or love.keyboard.isDown("rctrl"))
        if ctrl and key == "v" and not isrepeat then
            self:paste_clipboard()
            return true
        end
        if (key == "return" or key == "kpenter") then
            if isrepeat then return true end
            if not has_ime then
                self:submit_draft()
            end
            return true
        end
        -- Swallow all other keys while typing so KR hotkeys/voice/HUD never fire
        return true
    end

    if not isrepeat and self:can_open_in_current_context() then
        local ctx = self:get_context()
        local is_down = love and love.keyboard and love.keyboard.isDown
        local ctrl = is_down and (is_down("lctrl") or is_down("rctrl")) or false
        local alt = is_down and (is_down("lalt") or is_down("ralt")) or false
        local shift = is_down and (is_down("lshift") or is_down("rshift")) or false
        if ctx == "lobby" then
            -- War Table has no wave hotkey, so Enter opens room chat directly
            if (key == "return" or key == "kpenter") and not ctrl and not alt then
                return self:open_input("lobby")
            end
        elseif ctx == "battle" then
            -- In battle, keep bare Enter for FL 8.2.0's native next-wave shortcut; open chat with T or Shift+Enter!
            local conflict_t = self.boot and self.boot.is_game_shortcut_conflict and self.boot.is_game_shortcut_conflict("t")
            if key == "t" and not ctrl and not alt and not shift and not conflict_t then
                return self:open_input("battle", { defer_key = "t" })
            elseif (key == "return" or key == "kpenter") and shift and not ctrl and not alt then
                return self:open_input("battle")
            end
        end
    end
    return false
end

function chat:keyreleased()
    if not self.input_open then return false end
    if self._defer_textinput then
        activate_deferred_textinput(self)
    end
    return true
end

local function normalize_xy(x, y)
    if x >= 0 and x <= 1 and y >= 0 and y <= 1 and love and love.graphics then
        x = x * (love.graphics.getWidth() or 1)
        y = y * (love.graphics.getHeight() or 1)
    end
    return x, y
end

function chat:is_point_over(x, y)
    if not self.input_open or not self._panel_rect then return false end
    x, y = normalize_xy(x, y)
    local r = self._panel_rect
    return x >= r.x and x <= r.x + r.w and y >= r.y and y <= r.y + r.h
end

function chat:mousepressed(x, y, button)
    if not self.input_open then return false end
    if button ~= 1 then return true end
    local r = self._panel_rect
    if r and x >= r.x and x <= r.x + r.w and y >= r.y and y <= r.y + r.h then
        self._consumed_down = true
        for _, b in ipairs(self._buttons) do
            if x >= b.x and x <= b.x + b.w and y >= b.y and y <= b.y + b.h then
                if b.id == "chat_close" then
                    self:close_input()
                elseif b.id == "chat_disable" then
                    self:set_enabled(false)
                    if self.lobby and self.lobby.save_prefs then self.lobby:save_prefs() end
                elseif b.id == "chat_send" then
                    self:submit_draft()
                elseif b.id == "chat_quick" and b.text then
                    local ok = self:send_text(b.text)
                    if ok and ((self.input_context == "battle") or (self:get_context() == "battle")) then
                        self:close_input(true)
                    end
                elseif b.id == "chat_input" then
                    self._ime_rect_key = nil
                    update_ime_rect(self, b.x, b.y, b.w, b.h)
                end
                return true
            end
        end
        return true
    end
    -- Click outside closes the drawer cleanly without leaking a stray click into battle
    self._consumed_down = true
    self:close_input()
    return true
end

function chat:mousereleased(x, y, button)
    if self._consumed_down and button == 1 then
        self._consumed_down = false
        return true
    end
    return false
end

function chat:wheelmoved(_, dy)
    if not self.input_open or not dy or dy == 0 then return false end
    local cap = math.max(0, tonumber(self._max_scroll) or math.max(0, #self.messages * 2))
    self.scroll_offset = math.max(0, math.min(cap, (self.scroll_offset or 0) + ((dy > 0) and 2 or -2)))
    return true
end

-- === Rendering ===

local function wrap_lines(font, text, max_w, scale)
    if ui.wrap_lines_cached then return ui.wrap_lines_cached(font, text, max_w, scale) end
    if not font or not font.getWrap then return { text } end
    local _, lines = font:getWrap(text, math.max(40, math.floor(max_w * (scale or 1))))
    return (type(lines) == "table" and #lines > 0) and lines or { text }
end

local function draw_passive_feed(self, G, T, fm, scale, px, bottom_y, max_w, now)
    local visible = {}
    local ttl = PASSIVE_HOLD_SEC + PASSIVE_FADE_SEC
    for i = #self.messages, 1, -1 do
        local m = self.messages[i]
        local age = now - (m.ts or 0)
        if age >= 0 and age <= ttl then
            visible[#visible + 1] = { m = m, age = age }
            if #visible >= 5 then break end
        end
    end
    if #visible == 0 then return end

    local fh = ui.font_h(fm.tiny_bold)
    local badge_w = 24
    local pad_x, pad_y = 6, 4
    local cur_bottom = bottom_y

    for i = 1, #visible do
        local item = visible[i]
        local m = item.m
        local alpha = 1.0
        if item.age > PASSIVE_HOLD_SEC then
            alpha = math.max(0, 1.0 - (item.age - PASSIVE_HOLD_SEC) / PASSIVE_FADE_SEC)
        end
        local text_max_w = max_w - badge_w - pad_x * 2 - 6
        local lines = wrap_lines(fm.tiny, m.text, text_max_w, scale)
        local nlines = math.min(#lines, 2)
        local text_w = 0
        for li = 1, nlines do
            text_w = math.max(text_w, ui.font_w(fm.tiny, lines[li]))
        end
        local row_w = math.min(max_w, math.max(76, math.ceil(pad_x * 2 + badge_w + 6 + text_w + 4)))
        local row_h = math.ceil(nlines * fh + pad_y * 2)
        local ry = cur_bottom - row_h

        local is_p1 = (m.pid == 1)
        G.setColor(18, 11, 6, math.floor(182 * alpha))
        G.rectangle("fill", px, ry, row_w, row_h, 6, 6)
        local rim = is_p1 and T.p1_light or T.p2_light
        G.setColor(rim[1], rim[2], rim[3], math.floor(155 * alpha))
        G.setLineWidth(1.0)
        G.rectangle("line", px, ry, row_w, row_h, 6, 6)

        local bg_p = is_p1 and T.p1_top or T.p2_top
        G.setColor(bg_p[1], bg_p[2], bg_p[3], math.floor(235 * alpha))
        G.rectangle("fill", px + pad_x, ry + pad_y, badge_w, fh, 4, 4)
        ui.text(is_p1 and "1P" or "2P", px + pad_x, ry + pad_y,
            { 255, 255, 255, math.floor(255 * alpha) }, fm.tiny_bold, badge_w, "center")

        for li = 1, nlines do
            ui.print_shadow(lines[li], px + pad_x + badge_w + 6, ry + pad_y + (li - 1) * fh,
                { 255, 248, 228, math.floor(252 * alpha) }, text_max_w, "left",
                { 12, 6, 2, math.floor(210 * alpha) }, fm.tiny)
        end
        cur_bottom = ry - 4
    end
end

local function draw_chat_history(self, G, T, fm, scale, hist_x, hist_y, hist_w, hist_h)
    G.setColor(18, 10, 5, 224)
    G.rectangle("fill", hist_x, hist_y, hist_w, hist_h, 6, 6)
    G.setColor(142, 102, 48, 175)
    G.setLineWidth(1.1)
    G.rectangle("line", hist_x, hist_y, hist_w, hist_h, 6, 6)

    local fh = ui.font_h(fm.tiny)
    local badge_w = 24
    local text_max_w = hist_w - badge_w - 18
    if #self.messages == 0 then
        local hint = (self.input_context == "battle")
            and "战斗按 T 或 Shift+Enter 开聊，回车发送（不冲突回车出怪）"
            or "按 Enter 打字聊天，或点上方快捷短语（支持中文输入法）"
        ui.text(hint,
            hist_x + 8, hist_y + math.floor((hist_h - fh) * 0.5),
            { 216, 192, 148, 175 }, fm.tiny, hist_w - 16, "center")
        return
    end
    local render_rows = {}
    for i = 1, #self.messages do
        local m = self.messages[i]
        local lines = wrap_lines(fm.tiny, m.text, text_max_w, scale)
        for li = 1, #lines do
            render_rows[#render_rows + 1] = { pid = m.pid, is_first = (li == 1), line = lines[li] }
        end
    end
    local line_step = math.max(14, math.ceil(fh + 2))
    local max_rows = math.max(1, math.floor((hist_h - 8) / line_step))
    local max_scroll = math.max(0, #render_rows - max_rows)
    self._max_scroll = max_scroll
    self.scroll_offset = math.max(0, math.min(max_scroll, math.floor(tonumber(self.scroll_offset) or 0)))
    local last_row = math.max(1, #render_rows - self.scroll_offset)
    local first_row = math.max(1, last_row - max_rows + 1)
    local draw_y = hist_y + 4
    for ri = first_row, last_row do
        local row = render_rows[ri]
        local is_p1 = (row.pid == 1)
        if row.is_first then
            local bg_p = is_p1 and T.p1_top or T.p2_top
            G.setColor(bg_p[1], bg_p[2], bg_p[3], 235)
            G.rectangle("fill", hist_x + 5, draw_y, badge_w, fh, 3, 3)
            ui.text(is_p1 and "1P" or "2P", hist_x + 5, draw_y,
                { 255, 255, 255, 255 }, fm.tiny_bold, badge_w, "center")
        end
        ui.text(row.line, hist_x + 5 + badge_w + 5, draw_y,
            is_p1 and { 220, 240, 255, 250 } or { 255, 232, 224, 250 }, fm.tiny)
        draw_y = draw_y + line_step
    end
    if self.scroll_offset > 0 then
        ui.text("↑历史", hist_x + hist_w - 40, hist_y + 2, T.gold_bright, fm.tiny, 36, "right")
    end
end

local function draw_chat_input_row(self, G, T, fm, in_x, in_y, in_w, input_h, send_w, now, add_btn)
    G.setColor(250, 242, 220, 252)
    G.rectangle("fill", in_x, in_y, in_w, input_h, 5, 5)
    G.setColor(T.gold_bright[1], T.gold_bright[2], T.gold_bright[3], 255)
    G.setLineWidth(1.6)
    G.rectangle("line", in_x, in_y, in_w, input_h, 5, 5)

    local draft = self.draft or ""
    local ime = self.ime_text or ""
    if #ime == 0 and self.ime_candidates and type(self.ime_candidates.reading) == "string" then
        ime = self.ime_candidates.reading
    end
    local show_caret = (math.floor(now * 2) % 2 == 0)
    local pad_in = 6
    local avail_w = in_w - pad_in * 2
    local ty = in_y + math.floor((input_h - ui.font_h(fm.small)) * 0.5)

    if #draft == 0 and #ime == 0 then
        ui.text(show_caret and "| 输入消息..." or "  输入消息...", in_x + pad_in, ty, T.ink_muted, fm.small)
    else
        local shown = fit_tail_text(fm.small, draft .. ime, avail_w - 6)
        local tx = in_x + pad_in
        if #ime > 0 and shown:sub(-#ime) == ime then
            local pre = shown:sub(1, #shown - #ime)
            if #pre > 0 then
                ui.text(pre, tx, ty, T.ink_text, fm.small)
                tx = tx + ui.font_w(fm.small, pre)
            end
            ui.text(ime, tx, ty, { 34, 96, 176, 255 }, fm.small)
            local ime_w = ui.font_w(fm.small, ime)
            G.setColor(34, 96, 176, 220)
            G.setLineWidth(1.2)
            G.line(tx, ty + ui.font_h(fm.small), tx + ime_w, ty + ui.font_h(fm.small))
            tx = tx + ime_w
        else
            ui.text(shown, tx, ty, T.ink_text, fm.small)
            tx = tx + ui.font_w(fm.small, shown)
        end
        if show_caret then
            G.setColor(T.ink_text[1], T.ink_text[2], T.ink_text[3], 240)
            G.setLineWidth(1.4)
            G.line(tx + 1, in_y + 5, tx + 1, in_y + input_h - 5)
        end
    end

    add_btn("chat_input", "", in_x, in_y, in_w, input_h, "wood", { no_draw = true })
    add_btn("chat_send", "发送", in_x + in_w + 6, in_y, send_w, input_h, "battle", { small = true })
end

local function draw_chat_drawer(self, G, T, fm, scale, ox, oy, x, y, w, h, ctx_mode, mx, my, now)
    self._panel_rect = { x = ox + x * scale, y = oy + y * scale, w = w * scale, h = h * scale }
    local screen_btns = {}
    local draw_btns = {}
    local function add_btn(id, label, bx, by, bw, bh, style, extra)
        local b = { id = id, label = label, x = bx, y = by, w = bw, h = bh, style = style or "wood", radius = 5 }
        if extra then for k, v in pairs(extra) do b[k] = v end end
        draw_btns[#draw_btns + 1] = b
        screen_btns[#screen_btns + 1] = {
            id = id, x = ox + bx * scale, y = oy + by * scale, w = bw * scale, h = bh * scale, text = b.text,
        }
    end

    G.setColor(0, 0, 0, 148)
    G.rectangle("fill", x - 2, y + 4, w + 4, h + 3, 10, 10)
    ui.draw_vgrad_rect(x, y, w, h, T.wood_top, T.wood_bot, 9)
    G.setColor(255, 220, 158, 86)
    G.setLineWidth(1.3)
    G.line(x + 10, y + 2, x + w - 10, y + 2)
    G.setColor(T.ink_dark[1], T.ink_dark[2], T.ink_dark[3], 255)
    G.setLineWidth(2.0)
    G.rectangle("line", x, y, w, h, 9, 9)

    local title = (ctx_mode == "lobby") and "战桌队聊 · Enter发送 · Esc关闭" or "双人队聊 · Enter发送 · Esc关闭"
    ui.print_shadow(title, x + 10, y + 6, T.gold_bright, w - 78, "left", nil, fm.tiny_bold)
    add_btn("chat_disable", "屏蔽", x + w - 62, y + 4, 34, 18, "crimson", { tiny = true })
    add_btn("chat_close", "×", x + w - 24, y + 4, 18, 18, "crimson", { tiny = true })

    local chips = (ctx_mode == "lobby") and QUICK_CHIPS_LOBBY or QUICK_CHIPS_BATTLE
    local chip_y, chip_h, chip_gap = y + 26, 20, 4
    local chip_w = math.floor((w - 20 - (#chips - 1) * chip_gap) / #chips)
    for i, phrase in ipairs(chips) do
        add_btn("chat_quick", phrase, x + 10 + (i - 1) * (chip_w + chip_gap), chip_y, chip_w, chip_h,
            "parchment", { tiny = true, text = phrase, radius = 5 })
    end

    local hist_x, hist_y, hist_w, input_h = x + 10, chip_y + chip_h + 6, w - 20, 26
    local hist_h = h - (hist_y - y) - input_h - 14
    draw_chat_history(self, G, T, fm, scale, hist_x, hist_y, hist_w, hist_h)

    local in_y, send_w, in_x = y + h - input_h - 8, 50, x + 10
    local in_w = w - 20 - send_w - 6
    draw_chat_input_row(self, G, T, fm, in_x, in_y, in_w, input_h, send_w, now, add_btn)

    local allow_hover = not proto.is_android()
    for _, b in ipairs(draw_btns) do
        if not b.no_draw then
            local hover = allow_hover and (mx >= b.x and mx <= b.x + b.w and my >= b.y and my <= b.y + b.h)
            ui.draw_button(b, hover, fm)
        end
    end
    local cand_max_w = math.min(440, math.max(w - 20, ((love.graphics.getWidth() - ox) / scale) - in_x - 10))
    ime_win.draw_candidate_bar(G, T, ui, fm, self.ime_candidates, in_x, in_y, cand_max_w, { input_h = input_h })
    self._buttons = screen_btns
    update_ime_rect(self, ox + in_x * scale, oy + in_y * scale, in_w * scale, input_h * scale)
end

function chat:draw(lobby, coop)
    if not love or not love.graphics then return end
    if not self:is_enabled() then
        if self.input_open then self:close_input(true) end
        self._panel_rect = nil
        self._buttons = {}
        return
    end
    local ctx_mode = self:get_context(lobby, coop)
    if not ctx_mode then
        if self.input_open then self:close_input(true) end
        return
    end
    if self.input_open and ctx_mode ~= self.input_context then
        self.input_context = ctx_mode
    end
    -- If lobby opened a sub-modal over room, auto-close chat input so modal stays clean
    if ctx_mode == "lobby" and lobby and lobby.sub_modal ~= nil and self.input_open then
        self:close_input(true)
    end

    local G, T = love.graphics, ui.THEME
    local sw, sh = G.getWidth(), G.getHeight()
    local now = now_sec()
    local raw_mx, raw_my = 0, 0
    if love.mouse and love.mouse.getPosition then raw_mx, raw_my = love.mouse.getPosition() end

    G.push("all")
    G.origin()
    G.setScissor()
    G.setShader()
    G.setBlendMode("alpha")

    if ctx_mode == "lobby" then
        local scale = (lobby and lobby._ui_scale) or ui.compute_lobby_scale(sw, sh)
        local ox = (lobby and lobby._ui_ox) or math.floor((sw - 780 * scale) * 0.5)
        local oy = (lobby and lobby._ui_oy) or math.floor((sh - 486 * scale) * 0.5 + 12 * scale)
        local fm = ui.make_font_map(scale)
        local mx, my = (raw_mx - ox) / scale, (raw_my - oy) / scale
        ui.begin_transform(scale, ox, oy)
        if self.input_open then
            local dw, dh = 418, 212
            local dx, dy = 26, ime_win.compute_android_chat_drawer_y("lobby", 486 - 58 - dh, dh, 486)
            draw_chat_drawer(self, G, T, fm, scale, ox, oy, dx, dy, dw, dh, "lobby", mx, my, now)
        else
            self._panel_rect = nil
            self._buttons = {}
            draw_passive_feed(self, G, T, fm, scale, 26, 486 - 56, 390, now)
        end
        ui.end_transform()
    else
        local scale = ui.compute_hud_scale(sw, sh)
        local ins = (ui and type(ui.get_safe_insets) == "function") and ui.get_safe_insets(sw, sh)
            or { l = 0, r = 0, t = 0, b = 0, safe_x = 0, safe_y = 0, safe_w = sw, safe_h = sh }
        local vsw, vsh = sw / scale, sh / scale
        local fm = ui.make_font_map(scale)
        local mx, my = raw_mx / scale, raw_my / scale
        ui.begin_transform(scale, 0, 0)
        local left_x = math.max(12, math.floor((ins.l or 0) / scale) + 8)
        local right_pad = math.max(12, math.floor((ins.r or 0) / scale) + 8)
        local bot_ins, top_ins = math.floor((ins.b or 0) / scale), math.floor((ins.t or 0) / scale)
        local bottom_y = math.max(245, math.floor(vsh - bot_ins - 126))
        if self.input_open then
            local dw = math.min(324, math.max(240, math.floor(vsw - left_x - right_pad)))
            local dh = math.min(198, math.max(150, bottom_y - top_ins - 62))
            local dy = ime_win.compute_android_chat_drawer_y("battle", bottom_y - dh, dh, vsh)
            if top_ins > 0 then dy = math.max(dy, top_ins + 8) end
            draw_chat_drawer(self, G, T, fm, scale, 0, 0, left_x, dy, dw, dh, "battle", mx, my, now)
        else
            self._panel_rect = nil
            self._buttons = {}
            local feed_w = math.min(316, math.floor(math.min(vsw * 0.42, vsw - left_x - right_pad)))
            draw_passive_feed(self, G, T, fm, scale, left_x, bottom_y, feed_w, now)
        end
        ui.end_transform()
    end

    G.pop()
end

return chat
