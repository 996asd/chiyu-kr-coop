-- KR-MP Bootstrap Module (M0 Determinism + M1 LAN + M2 Online Relay & Fast-Forward Reconnect)
local overlay = require("kr_mp.overlay")
local proto = require("kr_mp.proto")
local fonts = require("kr_mp.fonts")
local diagnostics = require("kr_mp.diagnostics")
local win_util = require("kr_mp.win_util")
local ime_win = require("kr_mp.ime_win")

local boot = {
    initialized = false,
    boot_healthy = false,
    core_errors = {},
    _ota_confirm_frames = 0,
    _ota_confirmed = false,
    source = nil,
    socket_ok = false,
    socket_info = "",
    script_hash = "00000000",
    log_file = nil,
    smoke_frames = 0,
    smoke_mode = false,
    overlay = overlay,
    diagnostics = diagnostics,
    transport = nil,
    coop = nil,
    lockstep = nil,
    lobby = nil,
    replay = nil,
    hooks = nil,
}

local function get_base_dir()
    return proto.get_writable_dir()
end

function boot:log(fmt, ...)
    local msg = string.format(fmt, ...)
    local ts = os.date("%H:%M:%S")
    local line = string.format("[%s][KR-MP] %s", ts, msg)
    print(line)
    if self.diagnostics then
        self.diagnostics:record_log(line)
    end
    if self.log_file then
        self.log_file:write(line .. "\n")
        self.log_file:flush()
    end
end

function boot:check_luasocket()
    local ok, socket = pcall(require, "socket")
    if not ok or not socket then
        self.socket_ok = false
        self.socket_info = "require('socket') failed: " .. tostring(socket)
        self:log("LuaSocket CHECK FAILED: %s", self.socket_info)
        return false
    end

    local tcp_ok, tcp_err = pcall(function()
        local s = assert(socket.tcp())
        assert(s:bind("127.0.0.1", 0))
        local ip, port = s:getsockname()
        s:close()
        return ip .. ":" .. tostring(port)
    end)

    local udp_ok, udp_err = pcall(function()
        local u = assert(socket.udp())
        assert(u:setsockname("127.0.0.1", 0))
        local ip, port = u:getsockname()
        u:close()
        return ip .. ":" .. tostring(port)
    end)

    self.socket_ok = tcp_ok and udp_ok
    self.socket_info = string.format("ver=%s tcp=%s(%s) udp=%s(%s)",
        tostring(socket._VERSION), tostring(tcp_ok), tostring(tcp_err), tostring(udp_ok), tostring(udp_err))
    self:log("LuaSocket CHECK: ok=%s | %s", tostring(self.socket_ok), self.socket_info)
    return self.socket_ok
end

local function wrap_render_update_callbacks(self)
    local orig_draw = love.draw
    love.draw = function(...)
        if orig_draw then orig_draw(...) end
        if self.coop and self.coop:is_active() then
            self.coop:draw_world_overlays()
        end
        if self.ping_wheel then
            self.ping_wheel:draw()
        end
        overlay:draw()
        if self.stage_flow then
            self.stage_flow:draw()
        end
        if self.lobby then
            self.lobby:draw()
        end
        if self.chat then
            self.chat:draw(self.lobby, self.coop)
        end
        overlay:draw_toast(self.lobby)
    end

    local orig_update = love.update
    love.update = function(dt, ...)
        if self.lobby then
            self.lobby:update(dt)
        end
        if self.stage_flow then
            self.stage_flow:update(dt)
        end
        if self.sakura then
            self.sakura:update(dt, self.lobby)
        end
        if self.server_host then
            self.server_host:update(dt, self.lobby)
        end
        if self.voice then
            self.voice:update(dt, self.lobby, self.coop)
        end
        if self.chat and self.chat.update then
            self.chat:update(dt)
        end
        if self.diagnostics and self.diagnostics.update then
            self.diagnostics:update(dt)
        end
        if orig_update then orig_update(dt, ...) end
        self:on_update(dt)
    end
end

local function wrap_keyboard_callbacks(self)
    local orig_keypressed = love.keypressed
    love.keypressed = function(key, scancode, isrepeat, ...)
        if self:on_keypressed(key, isrepeat) then
            return
        end
        if orig_keypressed then
            return orig_keypressed(key, scancode, isrepeat, ...)
        end
    end

    local orig_keyreleased = love.keyreleased
    love.keyreleased = function(key, scancode, ...)
        if self.chat and self.chat:keyreleased(key) then
            return
        end
        if self.ping_wheel and self.ping_wheel:keyreleased(key) then
            return
        end
        if orig_keyreleased then
            return orig_keyreleased(key, scancode, ...)
        end
    end

    local orig_textinput = love.textinput
    love.textinput = function(t, ...)
        if self.chat and self.chat:textinput(t) then
            return
        end
        if self.lobby and self.lobby:textinput(t) then
            return
        end
        if orig_textinput then
            return orig_textinput(t, ...)
        end
    end

    local orig_textedited = love.textedited
    love.textedited = function(text, start, length, ...)
        if self.chat and self.chat:textedited(text, start, length) then
            return
        end
        if self.lobby and self.lobby.textedited and self.lobby:textedited(text, start, length) then
            return
        end
        if (not self:wants_text_input()) and type(text) == "string" and #text > 0 then
            ime_win.enforce_state(false, true)
            return
        end
        if orig_textedited then
            return orig_textedited(text, start, length, ...)
        end
    end
end

local function lazy_mod(self, field, mod_name)
    if self[field] == nil then
        local ok, m = pcall(require, mod_name)
        self[field] = (ok and m) or false
    end
    return self[field] or nil
end

local function touch_to_px(x, y)
    if x >= 0 and x <= 1 and y >= 0 and y <= 1 and love and love.graphics then
        return x * (love.graphics.getWidth() or 1), y * (love.graphics.getHeight() or 1)
    end
    return x, y
end

local function wrap_pointer_callbacks(self)
    local orig_mousepressed = love.mousepressed
    love.mousepressed = function(x, y, button, istouch, ...)
        if self.chat and self.chat:mousepressed(x, y, button) then return end
        if self.lobby and self.lobby:mousepressed(x, y, button, istouch) then return end
        if overlay:mousepressed(x, y, button, istouch) then return end
        if self.stage_flow and self.stage_flow:mousepressed(x, y, button) then return end
        local ch = (self.coop and self.coop:is_active()) and lazy_mod(self, "_coop_hud", "kr_mp.coop_hud") or nil
        if ch and ch.mousepressed and ch.mousepressed(self.coop, x, y, button, istouch) then return end
        if self.ping_wheel and self.ping_wheel:mousepressed(x, y, button, istouch) then return end
        if orig_mousepressed then return orig_mousepressed(x, y, button, istouch, ...) end
    end

    local orig_mousemoved = love.mousemoved
    love.mousemoved = function(x, y, dx, dy, istouch, ...)
        local li = (self.lobby and self.lobby.open) and lazy_mod(self, "_lobby_input", "kr_mp.lobby_input") or nil
        if li and li.mousemoved and li.mousemoved(self.lobby, x, y, dx, dy) then return end
        if self.ping_wheel and self.ping_wheel:mousemoved(x, y) then return end
        if not (self.lobby and self.lobby.open) and overlay:mousemoved(x, y, dx, dy) then return end
        if orig_mousemoved then return orig_mousemoved(x, y, dx, dy, istouch, ...) end
    end

    local orig_mousereleased = love.mousereleased
    love.mousereleased = function(x, y, button, istouch, ...)
        if self.chat and self.chat:mousereleased(x, y, button) then return end
        if self.lobby and self.lobby:mousereleased(x, y, button) then return end
        if overlay:mousereleased(x, y, button) then return end
        if self.stage_flow and self.stage_flow:mousereleased(x, y, button) then return end
        local ch = (self.coop and self.coop:is_active()) and lazy_mod(self, "_coop_hud", "kr_mp.coop_hud") or nil
        if ch and ch.mousereleased and ch.mousereleased(x, y, button) then return end
        if self.ping_wheel and self.ping_wheel:mousereleased(x, y, button, istouch) then return end
        if orig_mousereleased then return orig_mousereleased(x, y, button, istouch, ...) end
    end

    local orig_wheelmoved = love.wheelmoved
    love.wheelmoved = function(dx, dy, ...)
        if self.chat and self.chat.wheelmoved and self.chat:wheelmoved(dx, dy) then return end
        if self.lobby and self.lobby.open then
            if self.lobby.wheelmoved then self.lobby:wheelmoved(dx, dy)
            else
                local li = lazy_mod(self, "_lobby_input", "kr_mp.lobby_input")
                if li and li.wheelmoved then li.wheelmoved(self.lobby, dx, dy) end
            end
            return
        end
        if orig_wheelmoved then return orig_wheelmoved(dx, dy, ...) end
    end

    -- Android touchscreen safety + Ping Wheel / Slider / Cede touch routing
    local orig_touchpressed = love.touchpressed
    love.touchpressed = function(id, x, y, dx, dy, pressure, ...)
        if (self.chat and self.chat:is_typing()) or (self.lobby and self.lobby.open) then return end
        if overlay:is_point_over_hud(x, y) or (self.stage_flow and self.stage_flow:is_point_over(x, y)) then return end
        local ch = (self.coop and self.coop:is_active()) and lazy_mod(self, "_coop_hud", "kr_mp.coop_hud") or nil
        if ch and ch.is_point_over and ch.is_point_over(x, y) then return end
        if self.ping_wheel and self.ping_wheel.touchpressed and self.ping_wheel:touchpressed(id, x, y) then return end
        if orig_touchpressed then return orig_touchpressed(id, x, y, dx, dy, pressure, ...) end
    end

    local orig_touchmoved = love.touchmoved
    love.touchmoved = function(id, x, y, dx, dy, pressure, ...)
        if self.lobby and self.lobby.open then
            if self.lobby._active_slider then
                local li, px, py = lazy_mod(self, "_lobby_input", "kr_mp.lobby_input"), touch_to_px(x, y)
                if li and li.mousemoved then li.mousemoved(self.lobby, px, py, dx or 0, dy or 0) end
            end
            return
        end
        if self.chat and (self.chat:is_typing() or self.chat._consumed_down) then return end
        if self.ping_wheel and self.ping_wheel.touchmoved and self.ping_wheel:touchmoved(id, x, y) then return end
        if overlay._mini_drag then
            local px, py = touch_to_px(x, y)
            overlay:mousemoved(px, py, dx or 0, dy or 0)
            return
        end
        if overlay._consumed_down or (self.stage_flow and self.stage_flow._consumed_down) then return end
        if orig_touchmoved then return orig_touchmoved(id, x, y, dx, dy, pressure, ...) end
    end

    local orig_touchreleased = love.touchreleased
    love.touchreleased = function(id, x, y, dx, dy, pressure, ...)
        if self.lobby and self.lobby.open then
            if self.lobby._active_slider then
                local px, py = touch_to_px(x, y)
                self.lobby:mousereleased(px, py, 1)
            end
            return
        end
        if self.chat and (self.chat:is_typing() or self.chat._consumed_down) then return end
        if self.ping_wheel and self.ping_wheel.touchreleased and self.ping_wheel:touchreleased(id, x, y) then return end
        if overlay._consumed_down or (self.stage_flow and self.stage_flow._consumed_down) then return end
        if orig_touchreleased then return orig_touchreleased(id, x, y, dx, dy, pressure, ...) end
    end
end

local function wrap_lifecycle_callbacks(self)
    local orig_focus = love.focus
    love.focus = function(focused, ...)
        if focused == true then
            local want_ti = self:wants_text_input()
            ime_win.enforce_state(want_ti, not want_ti)
            if self.lobby and self.lobby.open and self.lobby.view == "home"
                and self.lobby.check_clipboard_invite then
                pcall(self.lobby.check_clipboard_invite, self.lobby)
            end
        end
        if orig_focus then return orig_focus(focused, ...) end
    end

    local orig_quit = love.quit
    love.quit = function(...)
        self:log("Shutting down KR-MP...")
        if self.sakura then self.sakura:shutdown() end
        if self.server_host then self.server_host:shutdown() end
        if self.voice then self.voice:shutdown() end
        if self.chat and self.chat.shutdown then self.chat:shutdown() end
        ime_win.shutdown()
        if self.diagnostics and self.diagnostics.shutdown then self.diagnostics:shutdown() end
        -- Do NOT send LEAVE_ROOM on window close so Online matches retain their 300s reconnect window!
        if self.transport then self.transport:close() end
        if self.lockstep then self.lockstep:close_hash_log() end
        if self.log_file then
            self.log_file:flush()
            self.log_file:close()
            self.log_file = nil
        end
        if orig_quit then return orig_quit(...) end
    end

    local orig_errhand = love.errhand
    love.errhand = function(msg)
        local tb = debug.traceback(tostring(msg), 2)
        self:log("!!! LUA CRASH !!!\n%s", tb)
        local crash_banner = ""
        if self.diagnostics then
            local ok_c, cpath, banner = pcall(self.diagnostics.on_crash, self.diagnostics, tb)
            if ok_c and type(banner) == "string" then
                crash_banner = banner
            end
            if ok_c and cpath then
                self:log("[DIAG] Auto-saved crash black-box report: %s", tostring(cpath))
            end
        end
        if self.log_file then
            self.log_file:flush()
            self.log_file:close()
            self.log_file = nil
        end
        if self.smoke_mode or (os.getenv("KR_MP_AUTO_VERIFY") == "1")
            or (os.getenv("KR_MP_AUTO_COOP") ~= nil)
            or (os.getenv("KR_MP_AUTO_M2") ~= nil)
            or (os.getenv("KR_MP_AUTO_SAKURA") ~= nil)
            or (os.getenv("KR_MP_BLACKBOX_AUTO_EXIT") == "1") then
            os.exit(1)
        end
        if orig_errhand then return orig_errhand(crash_banner .. tostring(msg)) end
    end
end

function boot:wrap_love_callbacks()
    if self._love_wrapped then return end
    self._love_wrapped = true
    wrap_render_update_callbacks(self)
    wrap_keyboard_callbacks(self)
    wrap_pointer_callbacks(self)
    wrap_lifecycle_callbacks(self)
end

function boot:is_healthy()
    return self.boot_healthy == true, self.core_errors
end

function boot:wants_text_input()
    if self.chat and self.chat:is_typing() then
        return not (self.chat._defer_textinput == true)
    end
    return (self.lobby ~= nil and self.lobby.open == true and self.lobby.focused_field ~= nil)
end

function boot:on_update(dt)
    if not self:wants_text_input() then
        self._ime_guard_accum = (self._ime_guard_accum or 0) + (tonumber(dt) or 0)
        if (not ime_win._sdl_ime_primed) or self._ime_guard_accum >= 0.25 then
            self._ime_guard_accum = 0
            ime_win.enforce_state(false, false)
        end
    else
        self._ime_guard_accum = 0
    end
    if self.boot_healthy and not self._ota_confirmed then
        self._ota_confirm_frames = (self._ota_confirm_frames or 0) + 1
        if self._ota_confirm_frames >= 30 then
            self._ota_confirmed = true
            local ok_ota, ota = pcall(require, "kr_mp.updater_ota")
            if ok_ota and ota and ota.confirm_boot_success then
                pcall(ota.confirm_boot_success, self)
            end
        end
    end
    if self.diagnostics and dt and dt > 0.08
        and self.lockstep and self.lockstep:is_running()
        and not (game and game.store and game.store.paused) then
        self.diagnostics:record_local_stall(dt, (game and game.store and game.store.tick) or 0)
    end
    if self.hooks and self.hooks.on_update then
        self.hooks:on_update(dt)
    end

    local mp_active = self.coop and self.coop:is_active() or false
    local local_pid = (self.coop and self.coop:is_active() and self.coop.local_pid)
        or (self.lobby and self.lobby.local_pid) or 1
    local v1_talk, v1_lvl = false, 0
    local v2_talk, v2_lvl = false, 0
    if self.voice then
        v1_talk, v1_lvl = self.voice:get_seat_state(1, local_pid)
        v2_talk, v2_lvl = self.voice:get_seat_state(2, local_pid)
    end
    local h1_idx = (self.coop and self.coop.cfg and self.coop.cfg.heroes and self.coop.cfg.heroes[1])
        or (self.lobby and self.lobby.room and self.lobby.room.heroes and self.lobby.room.heroes[1]) or 53
    local h2_idx = (self.coop and self.coop.cfg and self.coop.cfg.heroes and self.coop.cfg.heroes[2])
        or (self.lobby and self.lobby.room and self.lobby.room.heroes and self.lobby.room.heroes[2]) or 54

    local ls_waiting = (self.lockstep and self.lockstep.waiting_for_peer) == true
    local ls_wait_secs = 0
    if ls_waiting and self.lockstep and (self.lockstep.wait_start_ts or 0) > 0 then
        local now_t = love and love.timer and love.timer.getTime and love.timer.getTime() or 0
        ls_wait_secs = math.max(0, now_t - self.lockstep.wait_start_ts)
    end

    local gold_gap = nil
    if mp_active and self.coop and self.coop.econ_mode == "independent" then
        local ok_cd, coop_draw = pcall(require, "kr_mp.coop_draw")
        if ok_cd and type(coop_draw) == "table" and type(coop_draw.get_active_gold_gap) == "function" then
            local ok_g, g = pcall(coop_draw.get_active_gold_gap)
            if ok_g and type(g) == "table" and tonumber(g.needed) and tonumber(g.needed) > 0 then
                gold_gap = g
            end
        end
    end
    if overlay.update_holds then overlay:update_holds() end

    local st = {
        mp_active = mp_active,
        mp_online = self.transport and self.transport:is_online() or false,
        mp_report_ok = (self.transport and self.transport:is_online()
            and self.lobby and self.lobby.server_connected and self.lobby.server_report_ok == true) or false,
        mp_room_code = self.lobby and self.lobby.online_room_code or nil,
        mp_pid = self.coop and self.coop.local_pid or 1,
        mp_econ = self.coop and self.coop.econ_mode or "independent",
        mp_tower_mode = self.coop and self.coop.tower_mode or "owned",
        mp_tower_marks = (self.coop == nil) or (self.coop.show_tower_marks ~= false),
        mp_g1 = self.coop and self.coop:get_player_gold(1) or 0,
        mp_g2 = self.coop and self.coop:get_player_gold(2) or 0,
        mp_gold_gap = gold_gap,
        mp_ping_armed = (self.ping_wheel and self.ping_wheel.touch_armed == true) or false,
        mp_rtt = self.transport and self.transport:get_rtt_ms() or 0,
        mp_delay_ms = self.lockstep and math.floor((self.lockstep.input_delay_turns or 2) * (self.lockstep.turn_ticks or 3) * (1000 / 60) + 0.5) or 100,
        mp_weak_net = (self.lockstep and self.lockstep.is_weak_net and self.lockstep:is_weak_net()) or false,
        mp_watchdog_sec = (self.lockstep and self.lockstep.is_weak_net and self.lockstep:is_weak_net()) and 22 or 12,
        mp_phase = self.lockstep and self.lockstep.phase or "IDLE",
        mp_reconnect_remain = self.lockstep and self.lockstep.get_reconnect_remaining and self.lockstep:get_reconnect_remaining() or 0,
        mp_direct_reconnect = self.lockstep and self.lockstep.direct_reconnect == true or false,
        mp_speed = self.lockstep and self.lockstep.game_speed or 1,
        mp_sync_ok = self.lockstep and self.lockstep.sync_ok_count or 0,
        mp_waiting = ls_waiting,
        mp_wait_secs = ls_wait_secs,
        mp_catchup_target = self.lockstep and self.lockstep.catchup_target_tick or 0,
        mp_voice_ok = self.voice and self.voice.supported or false,
        mp_voice_mode = self.voice and self.voice.mode or "mute",
        mp_voice_label = self.voice and self.voice:get_mode_short() or "麦:无",
        mp_voice_ptt = self.voice and self.voice.ptt_held or false,
        mp_voice_mic_gain = self.voice and self.voice.mic_gain or 1.0,
        mp_voice_peer_vol = self.voice and (self.voice.peer_muted and 0 or (self.voice.peer_volume or 1.0)) or 1.0,
        mp_voice_peer_muted = self.voice and self.voice.peer_muted or false,
        mp_voice_style = self.voice and self.voice.indicator_style or "compact",
        mp_voice_style_label = self.voice and self.voice:get_indicator_style_label() or "极简",
        mp_voice_local_lvl = self.voice and self.voice.local_level or 0,
        mp_voice_p1_talk = v1_talk,
        mp_voice_p1_lvl = v1_lvl,
        mp_voice_p2_talk = v2_talk,
        mp_voice_p2_lvl = v2_lvl,
        mp_hero1 = h1_idx,
        mp_hero2 = h2_idx,
        mp_chat_enabled = (self.chat == nil) or self.chat:is_enabled(),
        mp_chat_open = self.chat and self.chat:is_typing() or false,
        mp_chat_unread = self.chat and self.chat:get_unread_count() or 0,

        mode = self.replay and self.replay:get_mode() or "IDLE",
        tick = (game and game.store and game.store.tick) or 0,
        max_tick = self.replay and self.replay:get_max_tick() or 0,
        replay_speed = self.replay and self.replay:get_replay_speed() or 1,
        has_replay = self.replay and self.replay:has_saved_replay() or false,
        last_hash = mp_active
            and (self.lockstep and self.lockstep.last_hash_hex or "--------")
            or (self.replay and self.replay:get_last_hash_hex() or "--------"),
        socket_ok = self.socket_ok,
        cmd_count = self.replay and self.replay:get_cmd_count() or 0,
        seed = mp_active
            and (self.coop and self.coop.cfg and self.coop.cfg.seed or 0)
            or (self.replay and self.replay:get_seed() or 0),
        extra = self.replay and self.replay:get_hud_extra() or "",
    }
    overlay:set_status(st)

    if self.smoke_mode then
        self.smoke_frames = self.smoke_frames + 1
        if self.smoke_frames >= 5 then
            self:log("SMOKE_TEST_PASSED frames=%d fl_version=%s", self.smoke_frames, tostring(KR_FL_VERSION))
            love.event.quit()
        end
    end
end

-- Check if a bare key is explicitly bound in FL 8.2.0's active battle shortcut_settings so KR-MP yields to user keybinds
function boot.is_game_shortcut_conflict(key)
    if type(key) ~= "string" then return false end
    local gui = game and game.game_gui
    local ks = gui and gui.key_shortcuts
    if type(ks) ~= "table" then return false end
    local lk = key:lower()
    for _, list in pairs(ks) do
        if type(list) == "table" then
            for i = 1, #list do
                if type(list[i]) == "string" and list[i]:lower() == lk then
                    return true
                end
            end
        elseif type(list) == "string" and list:lower() == lk then
            return true
        end
    end
    return false
end

function boot:on_keypressed(key, isrepeat)
    if self.chat and self.chat:keypressed(key, isrepeat) then
        return true
    end
    if isrepeat then
        if key == "backspace" and self.lobby and self.lobby.open and self.lobby.focused_field then
            return self.lobby:keypressed(key)
        end
        return false
    end
    -- Global quick voice mute hotkey (M / Alt+M) when in room or battle & not typing into an input field
    local typing = (self.lobby ~= nil and self.lobby.open == true and self.lobby.focused_field ~= nil)
        or (self.chat ~= nil and self.chat:is_typing())
    local in_battle_coop = (self.coop and self.coop:is_active()) and not (self.lobby and self.lobby.open)
    local in_voice_ctx = (self.coop and self.coop:is_active()) or (self.lobby and self.lobby.view == "room")
    if not typing and in_voice_ctx and self.voice and self.voice.supported then
        local is_down = love and love.keyboard and love.keyboard.isDown
        local ctrl = is_down and (is_down("lctrl") or is_down("rctrl")) or false
        local alt = is_down and (is_down("lalt") or is_down("ralt")) or false
        local shift = is_down and (is_down("lshift") or is_down("rshift")) or false
        if key == "m" and not ctrl and not shift then
            local conflict_m = in_battle_coop and (not alt) and boot.is_game_shortcut_conflict("m")
            if not conflict_m then
                self.voice:toggle_mute()
                if self.lobby and self.lobby.save_prefs then self.lobby:save_prefs() end
                overlay:show_toast(self.voice:get_mode_toast(), 2.0)
                return true
            end
        elseif key == "v" and not ctrl and not alt and not shift and self.voice.mode == "ptt" and in_battle_coop then
            if not boot.is_game_shortcut_conflict("v") then
                return true
            end
        end
    end
    if self.lobby and self.lobby:keypressed(key) then
        return true
    end
    if self.ping_wheel and self.ping_wheel:keypressed(key, isrepeat) then
        return true
    end
    if key == "f9" then
        overlay.visible = not overlay.visible
        if not overlay.visible and overlay.close_all_popovers then overlay:close_all_popovers() end
        return true
    end
    if not (self.coop and self.coop:is_active()) then
        if self.replay and self.replay.on_keypressed then
            if self.replay:on_keypressed(key) then
                return true
            end
        end
    end
    if not self:wants_text_input() and not (self.chat and self.chat:is_typing()) then
        ime_win.enforce_state(false, false)
    end
    return false
end

local function save_lobby_prefs(self)
    if self.lobby and self.lobby.save_prefs then
        self.lobby:save_prefs()
    end
end

local function resolve_send_gold_amount(self, arg)
    local my_pid = (self.coop and self.coop.local_pid) or 1
    local has_gold_fn = (self.coop ~= nil and type(self.coop.get_player_gold) == "function")
    local my_gold = has_gold_fn and math.floor(tonumber(self.coop:get_player_gold(my_pid)) or 0) or nil
    if arg == "half" then
        if not my_gold or my_gold <= 0 then
            overlay:show_toast("当前金币不足，无法转出一半！", 2.0)
            return nil
        end
        return math.max(1, math.floor(my_gold * 0.5))
    elseif arg == "gap" then
        local ok_cd, coop_draw = pcall(require, "kr_mp.coop_draw")
        local gap = nil
        if ok_cd and type(coop_draw) == "table" and type(coop_draw.get_active_gold_gap) == "function" then
            local ok_g, res_g = pcall(coop_draw.get_active_gold_gap)
            if ok_g and type(res_g) == "table" then gap = res_g end
        end
        local need = gap and math.floor(tonumber(gap.needed) or 0) or 0
        if need <= 0 then
            overlay:show_toast("当前没有待凑齐的队友金币求援。", 2.0)
            return nil
        end
        if my_gold and my_gold > 0 then
            return math.max(1, math.min(my_gold, need))
        elseif my_gold == 0 then
            overlay:show_toast("当前金币不足，无法援助队友！", 2.0)
            return nil
        end
        return need
    end
    local n = tonumber(arg)
    local amt = (n and n >= 1) and math.floor(n) or 50
    if my_gold and my_gold > 0 then
        amt = math.max(1, math.min(my_gold, amt))
    end
    return amt
end

local HUD_ACTIONS = {
    hide = function(self)
        overlay.visible = not overlay.visible
        if not overlay.visible then
            if overlay.close_all_popovers then overlay:close_all_popovers() end
            overlay:show_toast("已收起为悬浮小标：点击小标展开，按住小标可自由拖动位置", 2.6)
        end
    end,
    show = function() overlay.visible = true end,
    hud_mini_moved = save_lobby_prefs,
    lobby = function(self)
        if self.lobby then self.lobby:toggle() end
    end,
    mp_send_gold = function(self, arg)
        if self.lockstep and self.lockstep:is_active() then
            local ok_cmd, commands = pcall(require, "kr_mp.commands")
            local fn = ok_cmd and type(commands) == "table" and (commands.enqueue_send_gold or commands.send_gold) or nil
            if type(fn) == "function" then
                local ok_c, _, _, reason = pcall(fn, arg)
                if ok_c and reason ~= "inactive" then return end
            end
            local amt = resolve_send_gold_amount(self, arg)
            if not amt then return end
            self.lockstep:queue_local_command({ op = "SEND_GOLD", amount = amt })
        end
    end,
    mp_ping = function(self)
        if self.ping_wheel and self.ping_wheel.toggle_touch_arm then
            self.ping_wheel:toggle_touch_arm()
        end
    end,
    mp_cycle_delay = function(self)
        if self.lockstep and self.lockstep:is_active() then self.lockstep:request_cycle_delay() end
    end,
    mp_return_lobby = function(self)
        if self.chat then self.chat:close_input(true) end
        if self.ping_wheel then self.ping_wheel:cancel() end
        if self.lobby then
            if overlay.close_all_popovers then overlay:close_all_popovers() end
            self.lobby:return_to_lobby()
        end
    end,
    mp_speed = function(self)
        if self.lockstep and self.lockstep:is_active() then self.lockstep:request_toggle_speed() end
    end,
    mp_pause = function(self)
        if self.lockstep and self.lockstep:is_active() then self.lockstep:request_toggle_pause() end
    end,
    mp_tower_marks = function(self)
        if not self.coop then return end
        self.coop.show_tower_marks = not self.coop.show_tower_marks
        save_lobby_prefs(self)
        overlay:show_toast(self.coop.show_tower_marks and "已开启：防御塔底座红蓝归属标志" or "已关闭：防御塔归属标志（纯净画面，仅对你自己生效）", 2.0)
    end,
    mp_voice_mode = function(self)
        if not self.voice then return end
        if not self.voice.supported then
            overlay:show_toast("当前环境不支持内置语音连麦。", 2.2)
            return
        end
        self.voice:cycle_mode()
        save_lobby_prefs(self)
        overlay:show_toast(self.voice:get_mode_toast(), 2.4)
    end,
    mp_voice_set_mode = function(self, arg)
        if self.voice and self.voice.supported and type(arg) == "string" then
            self.voice:set_mode(arg)
            save_lobby_prefs(self)
        end
    end,
    mp_voice_mic_down = function(self)
        if self.voice then self.voice:step_mic_gain(-0.2); save_lobby_prefs(self) end
    end,
    mp_voice_mic_up = function(self)
        if self.voice then self.voice:step_mic_gain(0.2); save_lobby_prefs(self) end
    end,
    mp_voice_mic_set = function(self, arg)
        if self.voice and tonumber(arg) then self.voice:set_mic_gain(tonumber(arg)); save_lobby_prefs(self) end
    end,
    mp_voice_peer_down = function(self)
        if self.voice then self.voice:step_peer_volume(-0.2); save_lobby_prefs(self) end
    end,
    mp_voice_peer_up = function(self)
        if self.voice then self.voice:step_peer_volume(0.2); save_lobby_prefs(self) end
    end,
    mp_voice_peer_set = function(self, arg)
        if self.voice and tonumber(arg) then self.voice:set_peer_volume(tonumber(arg)); save_lobby_prefs(self) end
    end,
    mp_voice_peer_mute = function(self)
        if self.voice then self.voice:toggle_peer_mute(); save_lobby_prefs(self) end
    end,
    mp_voice_style_set = function(self, arg)
        if self.voice and type(arg) == "string" then self.voice:set_indicator_style(arg); save_lobby_prefs(self) end
    end,
    mp_voice_ptt_down = function(self)
        if self.voice then self.voice:set_touch_ptt(true) end
    end,
    mp_voice_ptt_up = function(self)
        if self.voice then self.voice:set_touch_ptt(false) end
    end,
    mp_chat = function(self)
        if self.chat then self.chat:toggle_input("battle") end
    end,
    mp_chat_toggle = function(self, arg)
        if not self.chat then return end
        local next_on
        if arg ~= nil then
            next_on = (arg == true)
        else
            next_on = not self.chat:is_enabled()
        end
        self.chat:set_enabled(next_on)
        save_lobby_prefs(self)
    end,
    mp_export_report = function(self)
        if self.diagnostics then self.diagnostics:export_user_report("battle_hud") end
    end,
    mp_upload_report = function(self)
        if self.diagnostics then
            self.diagnostics:start_cloud_upload(self.lobby, nil, nil, "battle_desync")
        end
    end,
    mp_leave = function(self)
        if self.lobby then
            if overlay.close_all_popovers then overlay:close_all_popovers() end
            self.lobby:leave_room()
        end
    end,
    record = function(self) if self.replay then self.replay:start_record() end end,
    replay = function(self) if self.replay then self.replay:start_replay() end end,
    stop = function(self) if self.replay then self.replay:stop_current() end end,
    speed = function(self) if self.replay then self.replay:cycle_replay_speed() end end,
}

function boot:on_hud_action(action_id, arg)
    self:log("HUD ACTION: %s", tostring(action_id))
    local fn = HUD_ACTIONS[action_id]
    if fn then fn(self, arg) end
end

local TIMSORT_STATUS_TOASTS = {
    sac_blocked_4551 = "检测到 render_timsort.dll 被 Win11 智能应用控制拦截，已自动切换内置渲染排序，可正常游玩",
    bad_pe = "检测到游戏目录 render_timsort.dll 缺失或损坏，已自动启用兜底渲染排序（建议重新完整解压原游戏）",
    missing = "检测到游戏目录 render_timsort.dll 缺失或损坏，已自动启用兜底渲染排序（建议重新完整解压原游戏）",
    load_failed = "render_timsort.dll 加载失败，已自动切换内置渲染排序，可正常游玩",
}
boot._TIMSORT_STATUS_TOASTS = TIMSORT_STATUS_TOASTS

local function lock_boot_60hz()
    local prev_draw_fps = DRAW_FPS
    local prev_param_fps = main and main.params and main.params.fps
    DRAW_FPS = 60
    TICK_LENGTH = 1 / 60
    if main and main.params then
        main.params.fps = 60
    end
    for _, adb_name in ipairs({ "animation_db", "animation_db_5", "klove.animation_db" }) do
        local adb = package.loaded[adb_name]
        if type(adb) == "table" then
            adb.tick_length = TICK_LENGTH
        end
    end
    return prev_draw_fps, prev_param_fps
end

function boot:init(source)
    if self.initialized then
        return self
    end
    self.initialized = true
    self.boot_healthy = false
    self.core_errors = {}
    self._ota_confirm_frames = 0
    self._ota_confirmed = false
    self.source = source or "unknown"
    self.smoke_mode = (os.getenv("KR_MP_SMOKE_TEST") == "1")
    local prev_draw_fps, prev_param_fps = lock_boot_60hz()

    local base = get_base_dir()
    local env_log = os.getenv("KR_MP_LOG_FILE")
    local log_path = env_log or proto.path_join(base, "kr_mp.log")
    -- Keep previous run's log as kr_mp_prev.log so crash stacks survive a restart before collecting bug report
    if not env_log then
        local prev_data = win_util.read_file_utf8(log_path)
        if type(prev_data) == "string" and #prev_data > 0 then
            win_util.write_file_utf8(proto.path_join(base, "kr_mp_prev.log"), prev_data)
        end
    end
    self.log_file = win_util.open_writer_utf8(log_path, false)
    self.script_hash = proto.compute_script_hash()
    diagnostics:init(self, overlay)

    local os_name = (love and love.system and love.system.getOS and love.system.getOS()) or "unknown"
    local lv_str = "?"
    if love and love.getVersion then
        local maj, min, rev = love.getVersion()
        lv_str = string.format("%s.%s.%s", tostring(maj), tostring(min), tostring(rev))
    end
    self:log("=== KR-MP v%s Booting (entry=%s, os=%s, love=%s, FL=%s, hash=%s, font=%s) ===",
        proto.MOD_VERSION, self.source, os_name, lv_str, tostring(KR_FL_VERSION), self.script_hash, fonts.get_path())
    local p_draw = tonumber(prev_draw_fps)
    local p_param = tonumber(prev_param_fps)
    if (p_draw and p_draw ~= 60) or (p_param and p_param ~= 60) then
        self:log("Normalized non-60Hz FPS to canonical 60Hz (prev DRAW_FPS=%s, params.fps=%s)",
            tostring(prev_draw_fps), tostring(prev_param_fps))
    end
    self:log("Base dir: %s | Save dir: %s", base,
        (love.filesystem and love.filesystem.getSaveDirectory and love.filesystem.getSaveDirectory()) or "?")

    overlay:init(function(action_id, arg)
        self:on_hud_action(action_id, arg)
    end)
    self:check_luasocket()
    -- Disable SDL2's default desktop text-input + Win32 IMM32 context until an input box focuses.
    ime_win.set_text_input(false)

    local function record_core_error(tag, err)
        local entry = string.format("%s: %s", tostring(tag), tostring(err))
        self.core_errors[#self.core_errors + 1] = entry
        self:log("FATAL CORE MODULE ERROR [%s]", entry)
    end

    -- Load M0 Replay + M1/M2 Co-op Networking & Lockstep modules
    local ok_r, replay_mod = pcall(require, "kr_mp.replay")
    if ok_r and replay_mod then
        self.replay = replay_mod
        pcall(replay_mod.init, replay_mod, self, overlay)
    else
        self:log("ERROR loading kr_mp.replay: %s", tostring(replay_mod))
    end

    local ok_t, transport_mod = pcall(require, "kr_mp.transport")
    local ok_c, coop_mod = pcall(require, "kr_mp.coop")
    local ok_l, lockstep_mod = pcall(require, "kr_mp.lockstep")
    local ok_lb, lobby_mod = pcall(require, "kr_mp.lobby_ui")
    local ok_v, voice_mod = pcall(require, "kr_mp.voice")
    local ok_sk, sakura_mod = pcall(require, "kr_mp.sakura")
    local ok_sh, server_host_mod = pcall(require, "kr_mp.server_host")

    if not ok_t or not transport_mod then record_core_error("kr_mp.transport", transport_mod) end
    if not ok_c or not coop_mod then record_core_error("kr_mp.coop", coop_mod) end
    if not ok_l or not lockstep_mod then record_core_error("kr_mp.lockstep", lockstep_mod) end
    if not ok_lb or not lobby_mod then record_core_error("kr_mp.lobby_ui", lobby_mod) end

    if ok_t and ok_c and ok_l and ok_lb then
        self.transport = transport_mod
        self.coop = coop_mod
        self.lockstep = lockstep_mod
        self.lobby = lobby_mod
        local ok_ti, ti_err = pcall(self.transport.init, self.transport, self)
        if not ok_ti then record_core_error("transport:init", ti_err) end
        if ok_v and voice_mod then
            self.voice = voice_mod
            pcall(voice_mod.init, voice_mod, self, self.transport)
            self.lobby.voice = self.voice
        else
            self:log("ERROR loading kr_mp.voice: %s", tostring(voice_mod))
        end
        if ok_sk and sakura_mod then
            self.sakura = sakura_mod
            pcall(sakura_mod.init, sakura_mod, self, overlay)
            self.lobby.sakura = self.sakura
        else
            self:log("ERROR loading kr_mp.sakura: %s", tostring(sakura_mod))
        end
        if ok_sh and server_host_mod then
            self.server_host = server_host_mod
            pcall(server_host_mod.init, server_host_mod, self, overlay)
            self.lobby.server_host = self.server_host
        else
            self:log("ERROR loading kr_mp.server_host: %s", tostring(server_host_mod))
        end
        local ok_ci, ci_err = pcall(self.coop.init, self.coop, self, self.lockstep, overlay)
        if not ok_ci then record_core_error("coop:init", ci_err) end
        local ok_li, li_err = pcall(self.lockstep.init, self.lockstep, self, self.transport, self.coop, overlay)
        if not ok_li then record_core_error("lockstep:init", li_err) end
        local ok_lbi, lbi_err = pcall(self.lobby.init, self.lobby, self, self.transport, self.lockstep, self.coop, overlay)
        if not ok_lbi then record_core_error("lobby:init", lbi_err) end
        local ok_ch, chat_mod = pcall(require, "kr_mp.chat")
        if ok_ch and chat_mod then
            self.chat = chat_mod
            pcall(chat_mod.init, chat_mod, self, self.transport, self.lobby, self.coop, overlay)
            self.lobby.chat = self.chat
        else
            self:log("ERROR loading kr_mp.chat: %s", tostring(chat_mod))
        end
        local ok_pw, pw_mod = pcall(require, "kr_mp.ping_wheel")
        if ok_pw and pw_mod then
            self.ping_wheel = pw_mod
            pcall(pw_mod.init, pw_mod, self, self.transport, self.lobby, self.coop, overlay)
        else
            self:log("ERROR loading kr_mp.ping_wheel: %s", tostring(pw_mod))
        end
        local ok_sf, sf_mod = pcall(require, "kr_mp.stage_flow")
        if ok_sf and sf_mod then
            self.stage_flow = sf_mod
            pcall(sf_mod.init, sf_mod, self, self.lobby, self.coop, self.lockstep, overlay)
        else
            self:log("ERROR loading kr_mp.stage_flow: %s", tostring(sf_mod))
        end
        self:log("M2 Co-op modules loaded (LAN+Online Transport + SakuraFrp + Lockstep Reconnect + Co-op + Lobby + Voice).")
    end

    local ok_h, hooks_mod = pcall(require, "kr_mp.hooks")
    if ok_h and hooks_mod then
        self.hooks = hooks_mod
        local ok_hi, hi_err = pcall(hooks_mod.init, hooks_mod, self, self.replay, overlay, self.coop, self.lockstep)
        if not ok_hi then record_core_error("hooks:init", hi_err) end
    else
        record_core_error("kr_mp.hooks", hooks_mod)
    end

    self.boot_healthy = (#self.core_errors == 0)
    if not self.boot_healthy then
        self:log("KR-MP v%s boot UNHEALTHY (%d fatal core errors); signaling UH.lua rollback.",
            proto.MOD_VERSION, #self.core_errors)
        if self.log_file then
            self.log_file:flush()
            self.log_file:close()
            self.log_file = nil
        end
        return self
    end

    -- Wrap LÖVE callbacks only after all fatal core modules loaded cleanly (prevents dangling wrappers on rollback)
    self:wrap_love_callbacks()

    local ts_status = self.hooks and self.hooks.render_timsort_status
    local ts_toast = (ts_status and ts_status ~= "ok") and (TIMSORT_STATUS_TOASTS[ts_status] or TIMSORT_STATUS_TOASTS.load_failed) or nil
    if ts_toast then
        self:log("[RENDER] %s (status=%s, err=%s)", ts_toast, tostring(ts_status), tostring(self.hooks.render_timsort_err))
    end

    local rb = _G.KR_MP_OTA_ROLLED_BACK
    if type(rb) == "table" then
        _G.KR_MP_OTA_ROLLED_BACK = nil
        self:log("[OTA] Recovered via automatic rollback from v%s -> v%s (reason=%s)",
            tostring(rb.version), proto.MOD_VERSION, tostring(rb.reason))
        overlay:show_toast(string.format("检测到热更版本 v%s 启动异常，已自动回滚至稳定版 v%s！",
            tostring(rb.version), proto.MOD_VERSION), 7.0)
    elseif ts_toast then
        overlay:show_toast(ts_toast, 7.5)
    elseif proto.is_android() then
        overlay:show_toast("王国保卫战 FL 联机补丁已就绪！点左上角「联机大厅」即可双人开黑！", 4.5)
    else
        overlay:show_toast("王国保卫战 FL 联机补丁已就绪！点击「联机大厅 (F10)」即可双人联机！", 5)
    end
    self:log("KR-MP v%s initialization complete.", proto.MOD_VERSION)
    return self
end

custom_script = custom_script or {}
function custom_script:init()
    boot:init("custom_script")
end

return boot
