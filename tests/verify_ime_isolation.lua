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

-- === Faithful SDL 2.28.5 Windows IME + LÖVE 0.10.2 Mock ===
-- Models the exact two SDL 2.28.5 bugs behind #R-QEKW:
--   1. WIN_StopTextInput skips IME_Init / IME_Disable when SDL_GetKeyboardFocus() == NULL.
--   2. IME_Init locks ime_hwnd_main & ime_hwnd_current to HWND #1 forever; after setMode()
--      destroys HWND #1 and creates HWND #2, SDL's IME_Disable / IME_Enable only touch dead HWND #1.
--   3. If IME_Init runs while ImmGetContext(hwnd) == NULL, SDL sets ime_available = false permanently!

local fake_now = 100.0
local mock_os = "Windows"
local sdl_text_input = true -- SDL desktop default before boot:init()
local sdl_has_focus = false
local sdl_ime_inited = false
local sdl_ime_available = false
local sdl_ime_hwnd_main = nil
local sdl_ime_himc = nil
local last_set_ti_args = nil
local set_ti_calls = 0
local key_repeat_state = false

local cur_hwnd = "HWND_1"
local default_himcs = { HWND_1 = "HIMC_1", HWND_2 = "HIMC_2", HWND_3 = "HIMC_3" }
local active_himcs = { HWND_1 = "HIMC_1", HWND_2 = "HIMC_2", HWND_3 = "HIMC_3" }
local cancel_comp_calls = 0

local function sdl_win_ime_init(hwnd)
    if sdl_ime_inited then return end
    sdl_ime_hwnd_main = hwnd
    sdl_ime_inited = true
    sdl_ime_himc = active_himcs[hwnd]
    if not sdl_ime_himc then
        sdl_ime_available = false
        return
    end
    sdl_ime_available = true
    active_himcs[hwnd] = nil
end

local function sdl_win_ime_disable()
    if not sdl_ime_inited or not sdl_ime_hwnd_main then return end
    -- SDL 2.28.5 bug: always operates on ime_hwnd_main (dead HWND_1 after setMode!)
    active_himcs[sdl_ime_hwnd_main] = nil
end

local function sdl_win_ime_enable()
    if not sdl_ime_inited or not sdl_ime_hwnd_main or not sdl_ime_available then return end
    active_himcs[sdl_ime_hwnd_main] = sdl_ime_himc
end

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
        getOS = function() return mock_os end,
        getClipboardText = function() return "" end,
    },
    keyboard = {
        isDown = function() return false end,
        hasKeyRepeat = function() return key_repeat_state end,
        setKeyRepeat = function(v) key_repeat_state = (v == true) end,
        hasTextInput = function() return sdl_text_input end,
        setTextInput = function(...)
            local n = select("#", ...)
            local v, x, y, w, h = ...
            set_ti_calls = set_ti_calls + 1
            last_set_ti_args = { n = n, v = v, x = x, y = y, w = w, h = h }
            if v then
                sdl_text_input = true
                if mock_os == "Windows" and sdl_has_focus and cur_hwnd then
                    sdl_win_ime_init(cur_hwnd)
                    sdl_win_ime_enable()
                end
            else
                if mock_os == "Windows" and sdl_has_focus and cur_hwnd then
                    sdl_win_ime_init(cur_hwnd)
                    sdl_win_ime_disable()
                end
                sdl_text_input = false
            end
        end,
    },
    mouse = { getPosition = function() return 0, 0 end, isDown = function() return false end },
    graphics = {
        getWidth = function() return 1920 end,
        getHeight = function() return 1080 end,
        getFont = function() return fake_font end,
        getColor = function() return 255, 255, 255, 255 end,
        getBlendMode = function() return "alpha" end,
        setFont = function() end, setColor = function() end, setBlendMode = function() end,
        setLineWidth = function() end, setScissor = function() end, setShader = function() end,
        push = function() end, pop = function() end, origin = function() end,
        translate = function() end, scale = function() end,
        rectangle = function() end, circle = function() end, arc = function() end,
        ellipse = function() end, line = function() end, polygon = function() end,
        print = function() end, printf = function() end, draw = function() end,
        newMesh = function() return nil end, newImage = function() return nil end,
    },
    filesystem = {
        getSaveDirectory = function() return _KR_REPO .. "/tests/.tmp_run" end,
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
    udp = function() return nil, "mock" end,
    select = function() return {}, {} end,
    dns = { toip = function() return "127.0.0.1" end },
}

local ime_win = require("kr_mp.ime_win")
local boot = require("kr_mp.boot")
local chat = require("kr_mp.chat")
local lobby = require("kr_mp.lobby_ui")
local lobby_input = require("kr_mp.lobby_input")
local lobby_room = require("kr_mp.lobby_room")
local lobby_net = require("kr_mp.lobby_net")

ime_win._mock_provider = function() return nil end
ime_win._mock_win_ime = {
    get_hwnd = function() return cur_hwnd end,
    has_sdl_focus = function() return sdl_has_focus end,
    get_himc = function(hwnd) return active_himcs[hwnd] end,
    associate = function(hwnd, himc)
        local prev = active_himcs[hwnd]
        active_himcs[hwnd] = himc
        return prev
    end,
    associate_default = function(hwnd)
        active_himcs[hwnd] = default_himcs[hwnd]
        return true
    end,
    cancel_comp = function() cancel_comp_calls = cancel_comp_calls + 1 end,
}

-- 1. Startup default state BEFORE SDL keyboard focus (exact boot:init condition!)
ime_win.set_text_input(false)
check(sdl_text_input == false, "1a: boot:init disables SDL textinput")
check(active_himcs.HWND_1 == nil, "1b: boot:init detaches HWND_1 HIMC even when SDL_GetKeyboardFocus()==NULL")
check(sdl_ime_inited == false and ime_win._sdl_ime_primed == false,
    "1c: SDL IME_Init has not run yet before focus, so _sdl_ime_primed stays false")

-- 2. Window gains initial focus -> primes SDL IME_Init WITH valid HIMC (never poisons ime_available!)
sdl_has_focus = true
ime_win.enforce_state(false, false)
check(sdl_ime_inited == true and sdl_ime_available == true,
    "2a: First focused enforce_state(false) restores HIMC before SDL_StopTextInput so IME_Init sets ime_available=true")
check(sdl_text_input == false and active_himcs.HWND_1 == nil,
    "2b: After priming, SDL textinput is OFF and HWND_1 HIMC is detached")
check(ime_win._sdl_ime_primed == true, "2c: _sdl_ime_primed latched true after focused sync")

-- 3. FL 8.2.0 Two-Window Recreation (screen_settings HWND_1 -> load_director HWND_2!)
-- SDL's ime_hwnd_main stays permanently stuck on dead HWND_1 while HWND_2 gets Windows' fresh HIMC_2!
cur_hwnd = "HWND_2"
check(active_himcs.HWND_2 == "HIMC_2", "3a: Recreated HWND_2 starts with Windows default HIMC_2 attached")
ime_win.enforce_state(false, false)
check(active_himcs.HWND_2 == nil and sdl_text_input == false,
    "3b: enforce_state(false) detaches HWND_2 HIMC_2 even though SDL IME_Disable only touches dead HWND_1")

-- Opening text input on HWND_2 restores HIMC_2 cleanly (despite SDL IME_Enable only touching dead HWND_1!)
ime_win.set_text_input(true, 100, 200, 300, 28)
check(sdl_text_input == true and active_himcs.HWND_2 == "HIMC_2",
    "3c: set_text_input(true, rect) restores HIMC_2 on HWND_2 and enables SDL textinput")
check(last_set_ti_args and last_set_ti_args.n == 5 and last_set_ti_args.x == 100 and last_set_ti_args.h == 28,
    "3d: set_text_input passes exact 5 rect args to love.keyboard.setTextInput")

-- Closing text input on HWND_2 cancels composition AND detaches HIMC_2 again!
local c_before = cancel_comp_calls
ime_win.set_text_input(false)
check(cancel_comp_calls > c_before and sdl_text_input == false and active_himcs.HWND_2 == nil,
    "3e: set_text_input(false) cancels composition and detaches HIMC_2 on HWND_2")

-- 4. Full boot + chat + lobby lifecycle integration
local sent_msgs = {}
local mock_transport = {
    is_online = function() return false end,
    is_connected = function() return true end,
    send = function(_, m) sent_msgs[#sent_msgs + 1] = m; return true end,
    close = function() end,
    start_lan_scan = function() end,
    stop_lan_scan = function() end,
    host_lan = function() return true, 17777 end,
    update_advert = function() end,
    is_port_drifted = function() return false end,
    get_rtt_ms = function() return 20 end,
}
local mock_coop = {
    _active = false,
    local_pid = 1,
    is_active = function(self) return self._active end,
    prepare_match = function(self) self._active = true end,
    leave_match = function(self) self._active = false end,
    build_host_slot_snapshot = function() return {} end,
}
local mock_overlay = {
    show_toast = function() end,
    clear_toast = function() end,
    set_status = function() end,
}
local mock_boot_log = { log = function() end }

lobby.boot = mock_boot_log
lobby.transport = mock_transport
lobby.coop = mock_coop
lobby.overlay = mock_overlay
lobby.chat = chat
lobby.open = true
lobby.view = "home"
lobby.sub_modal = nil
lobby.focused_field = nil
lobby.role = "host"
lobby.local_pid = 1
lobby.peer_connected = true
lobby.save_prefs = function() end
lobby.clear_saved_session = function() end
lobby.save_session = function() end
lobby.save_direct_session = function() end
lobby.clear_banner = function() end
lobby.clear_selftest_ui = function() end
lobby.refresh_online_rooms = function() end
lobby.ensure_room_defaults = lobby_room.ensure_room_defaults
lobby.room = {
    level_idx = 59, level_mode = 1, level_difficulty = 4, econ_mode = "independent",
    tower_mode = "open", input_delay_turns = 2, heroes = { 84, 72 }, towers = { 4, 13 },
}

chat:init(boot, mock_transport, lobby, mock_coop, mock_overlay)
boot.lobby = lobby
boot.chat = chat
boot.coop = mock_coop
boot.transport = mock_transport
boot.overlay = mock_overlay
boot:wrap_love_callbacks()

-- 4a. Pressing keys in battle with chat closed NEVER enables textinput or leaves HIMC attached
lobby.open = false
mock_coop._active = true
active_himcs.HWND_2 = "HIMC_2" -- simulate OS / Alt-Tab / 3rd-party IME re-attaching HIMC!
check(boot:wants_text_input() == false, "4a: Battle idle wants_text_input()==false")
check(boot:on_keypressed("d", false) == false, "4b: Pressing 'd' in battle passes through to game")
check(sdl_text_input == false and active_himcs.HWND_2 == nil,
    "4c: Pressing 'd' in battle with chat closed immediately detaches stray HIMC_2")

-- 4d. Alt-Tab back to game (love.focus(true)) & unexpected love.textedited both self-heal
active_himcs.HWND_2 = "HIMC_2"
love.focus(true)
check(sdl_text_input == false and active_himcs.HWND_2 == nil,
    "4d: love.focus(true) while not typing re-detaches HIMC_2")

active_himcs.HWND_2 = "HIMC_2"
love.textedited("d", 0, 1)
check(sdl_text_input == false and active_himcs.HWND_2 == nil,
    "4e: Stray love.textedited while not typing immediately squashes IME and detaches HIMC_2")

-- 4f. Opening battle chat with 'T' defers IME until keyrelease, then attaches HIMC_2 for Chinese input
check(boot:on_keypressed("t", false) == true and chat:is_typing() == true, "4f: T opens battle chat")
check(boot:wants_text_input() == false and sdl_text_input == false and active_himcs.HWND_2 == nil,
    "4g: Deferred T open keeps IME off until keyrelease so 't' never leaks")
love.keyreleased("t")
check(boot:wants_text_input() == true and sdl_text_input == true and active_himcs.HWND_2 == "HIMC_2",
    "4h: Releasing T attaches HIMC_2 and enables textinput for Chinese chat")
love.textedited("nihao", 0, 5)
check(chat.ime_text == "nihao", "4i: Chinese IME pre-edit works in battle chat")
love.textinput("你好")
check(chat.draft == "你好", "4j: Chinese commit works in battle chat")
fake_now = fake_now + 2.0
check(boot:on_keypressed("return", false) == true and chat:is_typing() == false,
    "4k: Sending battle chat auto-closes chat")
check(sdl_text_input == false and active_himcs.HWND_2 == nil,
    "4l: Closing battle chat immediately disables textinput and detaches HIMC_2")

-- 5. Lobby text boxes (report_note / report_server / sakura_token / sakura_ip / code / pw)
mock_coop._active = false
lobby.open = true
lobby.view = "home"
lobby.sub_modal = "report"
lobby:set_focus("report_note")
check(boot:wants_text_input() == true and sdl_text_input == true and active_himcs.HWND_2 == "HIMC_2",
    "5a: Focusing report_note attaches HIMC_2 and enables Chinese textinput")
love.textedited("baocuo", 0, 6)
check(lobby.ime_text == "baocuo", "5b: Lobby report_note receives Chinese IME textedited")
-- Switching focus to report_server clears composition
local c_switch = cancel_comp_calls
lobby:set_focus("report_server")
check(cancel_comp_calls > c_switch and lobby.ime_text == "" and sdl_text_input == true,
    "5c: Switching lobby focus field clears prior IME composition cleanly")

-- Guest receives START_MATCH while report_server is focused -> MUST clear focus & detach HIMC!
lobby:on_message({
    t = "START_MATCH",
    cfg = { level_idx = 59, level_mode = 1, seed = 123, heroes = { 84, 72 }, towers = { 4 } },
})
check(lobby.open == false and lobby.focused_field == nil and sdl_text_input == false and active_himcs.HWND_2 == nil,
    "5d: START_MATCH while lobby input focused clears focus, disables textinput & detaches HIMC_2")

-- Same check for RECONNECT_STATE while sakura_token focused!
mock_coop._active = false
lobby.open = true
lobby.sub_modal = "sakura"
lobby:set_focus("sakura_token")
check(sdl_text_input == true and active_himcs.HWND_2 == "HIMC_2", "5e: Focusing sakura_token enables IME")
lobby:on_message({
    t = "RECONNECT_STATE",
    pid = 2,
    cfg = { level_idx = 59, level_mode = 1, seed = 123, heroes = { 84, 72 }, towers = { 4 } },
})
check(lobby.open == false and lobby.focused_field == nil and sdl_text_input == false and active_himcs.HWND_2 == nil,
    "5f: RECONNECT_STATE while sakura_token focused clears focus & detaches HIMC_2")

-- Closing lobby via BTN_HANDLERS.close even when lobby chat is open!
mock_coop._active = false
lobby.open = true
lobby.view = "room"
lobby.sub_modal = nil
chat:open_input("lobby")
check(chat:is_typing() == true and sdl_text_input == true and active_himcs.HWND_2 == "HIMC_2",
    "5g: Opening lobby room chat enables IME")
lobby_input.handle_button(lobby, { id = "close" })
check(lobby.open == false and chat:is_typing() == false and lobby.focused_field == nil
    and sdl_text_input == false and active_himcs.HWND_2 == nil,
    "5h: Clicking lobby close button closes chat, clears focus & detaches HIMC_2")

-- Host LAN start_match & view transitions (host_lan_room / on_lan_connected / leave_room) clear stale focus!
lobby.open = true
lobby.view = "home"
lobby:set_focus("sakura_ip")
check(sdl_text_input == true and active_himcs.HWND_2 == "HIMC_2", "5i: Focusing sakura_ip enables IME")
lobby_net.host_lan_room(lobby)
check(lobby.view == "room" and lobby.focused_field == nil and sdl_text_input == false and active_himcs.HWND_2 == nil,
    "5j: host_lan_room transition to War Table clears focus & detaches HIMC_2")

lobby.peer_connected = true
lobby:set_focus("report_note")
check(lobby_room.host_start_match(lobby, false) == true, "5k-pre: host_start_match succeeds when peer connected")
check(lobby.open == false and lobby.focused_field == nil and sdl_text_input == false and active_himcs.HWND_2 == nil,
    "5k: host_start_match clears focus & detaches HIMC_2")

-- Returning to lobby and closing via toggle() or Escape also clears focus & detaches HIMC_2
lobby_room.on_return_lobby(lobby, 1)
lobby:set_focus("sakura_token")
check(sdl_text_input == true and active_himcs.HWND_2 == "HIMC_2", "5l: Focusing sakura_token after return_lobby enables IME")
lobby:toggle()
check(lobby.open == false and lobby.focused_field == nil and sdl_text_input == false and active_himcs.HWND_2 == nil,
    "5m: lobby:toggle() close clears focus & detaches HIMC_2")

lobby:toggle()
lobby:set_focus("report_note")
check(boot:on_keypressed("escape", false) == true and lobby.focused_field == nil
    and sdl_text_input == false and active_himcs.HWND_2 == nil,
    "5n: Pressing Escape on focused lobby field clears focus & detaches HIMC_2")

-- 6. Shutdown restores detached HIMC cleanly
check(active_himcs.HWND_2 == nil, "6a: HIMC_2 detached before shutdown")
ime_win.shutdown()
check(active_himcs.HWND_2 == "HIMC_2", "6b: ime_win.shutdown() restores detached HIMC_2 cleanly")

-- 7. Android compatibility: no Win32 FFI touched, exact 1-arg / 5-arg setTextInput preserved!
ime_win._mock_win_ime = nil
mock_os = "Android"
local calls_before = set_ti_calls
ime_win.set_text_input(true)
check(set_ti_calls == calls_before + 1 and last_set_ti_args.n == 1 and last_set_ti_args.v == true,
    "7a: Android set_text_input(true) passes exact 1-arg true to love.keyboard.setTextInput")
ime_win.set_text_input(true, 10, 20, 240, 32)
check(last_set_ti_args.n == 5 and last_set_ti_args.v == true and last_set_ti_args.w == 240,
    "7b: Android set_text_input(true, rect) passes exact 5 args to love.keyboard.setTextInput")
ime_win.set_text_input(false)
check(last_set_ti_args.n == 1 and last_set_ti_args.v == false and sdl_text_input == false,
    "7c: Android set_text_input(false) passes exact 1-arg false to hide soft keyboard")

print(string.format("VERIFY_IME_ISOLATION: PASS=%d FAIL=%d", pass_cnt, fail_cnt))
assert(fail_cnt == 0, "verify_ime_isolation failed with " .. tostring(fail_cnt) .. " failures")
