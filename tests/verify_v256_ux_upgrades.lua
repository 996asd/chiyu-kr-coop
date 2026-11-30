-- Regression suite for v2.5.6 UX upgrades:
--   1. Legacy server outdated detection, binary preference & 1-click update modal geometry
--   2. Game vs MP hotkey conflict elimination (Space/P/A/S/4/5/T/Enter/F5-F8/M/V)
--   3. LOL-style 4-direction radial battlefield Ping Wheel (Alt+Drag & Hold G, out-of-band sync, anti-spam)
--   4. Disable Gen 1-3 classic towers room option (tower_era -> use3tower_count, War Table & Tower Modal geometry)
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

local fake_now = 200.0
local keys_down = {}
local mouse_x, mouse_y = 640, 360
local fake_font = {
    getWidth = function(_, s) return math.floor(#tostring(s or "") * 5.2) end,
    getHeight = function() return 14 end,
    getWrap = function(_, s, w) return math.min(w, #tostring(s or "") * 6), { tostring(s or "") } end,
}

love = {
    timer = { getTime = function() return fake_now end },
    system = { getOS = function() return "Windows" end },
    keyboard = {
        isDown = function(k) return keys_down[k] == true end,
        hasKeyRepeat = function() return false end,
        setKeyRepeat = function() end,
        setTextInput = function() end,
    },
    mouse = {
        getPosition = function() return mouse_x, mouse_y end,
        isDown = function() return false end,
    },
    filesystem = {
        getSourceBaseDirectory = function() return _KR_REPO end,
        getSaveDirectory = function() return _KR_REPO end,
        exists = function() return false end,
        isFile = function() return false end,
    },
    graphics = setmetatable({
        getWidth = function() return 1280 end,
        getHeight = function() return 720 end,
        getFont = function() return fake_font end,
        getColor = function() return 255, 255, 255, 255 end,
        getBlendMode = function() return "alpha" end,
    }, {
        __index = function() return function() end end,
    }),
}

local sfx_played = {}
package.loaded["kr_mp.fonts"] = {
    get_path = function() return "mock" end,
    get = function() return fake_font end,
    get_theme_info = function() return { disp_scale = 1.0 } end,
}
package.loaded["sound_db"] = {
    queue = function(_, id) sfx_played[#sfx_played + 1] = id end,
}
package.loaded["hump.signal"] = { register = function() end, emit = function() end }
package.loaded["hump.vector-light"] = { dist = function(x1, y1, x2, y2) return math.sqrt((x1 - x2)^2 + (y1 - y2)^2) end }
package.loaded["utils"] = {}
package.loaded["path_db"] = {}
package.loaded["grid_db"] = {}
package.loaded["klua.macros"] = { clamp = function(a, b, c) return math.max(a, math.min(b, c)) end, round = function(v) return math.floor(v + 0.5) end }
package.loaded["entity_db"] = { get_template = function() return nil end, entities = {} }
package.loaded["storage"] = {
    active_slot_idx = 1,
    load_slot = function() return { upgrades = {}, heroes = { status = {} }, liuhui = {} } end,
    set_active_slot = function() end,
}
package.loaded["data.map_data"] = {
    hero_data = {
        [53] = { name = "hero_vesper" },
        [54] = { name = "hero_raelyn" },
    },
}
package.loaded["socket"] = {
    gettime = function() return fake_now end,
    tcp = function() return nil, "mock" end,
    select = function() return {}, {} end,
    dns = { toip = function() return "127.0.0.1" end },
}

local function rects_overlap(a, b)
    return a.x < (b.x + b.w) and (a.x + a.w) > b.x and a.y < (b.y + b.h) and (a.y + a.h) > b.y
end

-- === 1. LOL-Style Battlefield Ping Wheel ===
local ping_wheel = require("kr_mp.ping_wheel")
local tcp_stream = require("kr_mp.tcp_stream")
local prng = require("kr_mp.prng")

check(ping_wheel.resolve_direction(0, 0) == "normal", "Center deadzone resolves to normal")
check(ping_wheel.resolve_direction(10, -10) == "normal", "Inside 24px deadzone resolves to normal")
check(ping_wheel.resolve_direction(0, -40) == "danger", "Up drag resolves to danger")
check(ping_wheel.resolve_direction(0, 40) == "assist", "Down drag resolves to assist (集合协助)")
check(ping_wheel.resolve_direction(-45, 5) == "missing", "Left drag resolves to missing (注意漏怪)")
check(ping_wheel.resolve_direction(45, -8) == "omw", "Right drag resolves to omw (正在路上)")

-- Screen <-> World exact transform roundtrip
game = {
    game_scale = 1.25,
    game_ref_origin = { x = 60, y = 40 },
    ref_h = 768,
    screen_w = 1280,
    screen_h = 720,
    store = { entities = {}, tick = 100 },
    game_gui = {
        key_shortcuts = {
            hero_cycle = { "space" },
            wave = { "w", "return" },
            pow_1 = { "1" },
            pow_2 = { "2" },
            pow_3 = { "3" },
            pow_a = { "a" },
            pow_s = { "s" },
            hero_1 = { "4" },
            hero_2 = { "5" },
        },
    },
}
main = { handler = { active_item = game } }

local wx0, wy0 = ping_wheel.screen_to_world(560, 400)
local sx0, sy0 = ping_wheel.world_to_screen(wx0, wy0)
check(math.abs(sx0 - 560) < 0.01 and math.abs(sy0 - 400) < 0.01, "screen_to_world <-> world_to_screen roundtrip is exact")

local sent_pings = {}
local added_pings = {}
local mock_tr = {
    _online = false,
    is_online = function(self) return self._online end,
    is_connected = function() return true end,
    send = function(_, m) sent_pings[#sent_pings + 1] = m; return true end,
}
local mock_coop = {
    local_pid = 1,
    pings = added_pings,
    is_active = function() return true end,
    add_map_ping = function(self, pid, wx, wy, kind)
        self.pings[#self.pings + 1] = { pid = pid, wx = wx, wy = wy, kind = kind or "normal", start_ts = fake_now, end_ts = fake_now + 4.0 }
    end,
}
local mock_lobby = { open = false, server_voice_ok = true }
local mock_overlay = { show_toast = function() end }
local boot_mod = require("kr_mp.boot")
ping_wheel:init(boot_mod, mock_tr, mock_lobby, mock_coop, mock_overlay)

-- Alt+Left-Click Drag Down -> assist ping over LAN
keys_down.lalt = true
check(ping_wheel:mousepressed(600, 340, 1) == true and ping_wheel:is_open(), "Alt+LeftClick opens Ping Wheel")
check(ping_wheel:mousemoved(600, 410) == true and ping_wheel.selected == "assist", "Drag down selects assist (集合)")
ping_wheel:draw() -- render wheel without error
check(ping_wheel:mousereleased(600, 410, 1) == true and not ping_wheel:is_open(), "Mouse release commits assist ping")
keys_down.lalt = false
check(#sent_pings == 1 and sent_pings[1].t == "MAP_PING" and sent_pings[1].kind == "assist", "LAN sends native MAP_PING with kind=assist")
check(#added_pings == 1 and added_pings[1].kind == "assist", "Local beacon added with kind=assist")
check(#sfx_played == 1 and sfx_played[1] == "GUIPlaceRallyPoint", "Assist ping plays rally SFX")
check(#prng.mode_stack == 0, "Ping SFX keeps prng.mode_stack balanced at 0")

-- Hold G + Drag Left -> missing ping over Online (VOICE l=-1 !PING: envelope)
fake_now = fake_now + 1.0
mock_tr._online = true
mouse_x, mouse_y = 500, 300
check(ping_wheel:keypressed("g", false) == true and ping_wheel:is_open(), "Hold G opens Ping Wheel at cursor")
mouse_x, mouse_y = 420, 305
check(ping_wheel:keyreleased("g") == true and not ping_wheel:is_open(), "Releasing G commits missing ping")
check(#sent_pings == 2 and sent_pings[2].t == "VOICE" and sent_pings[2].l == -1 and sent_pings[2].d:sub(1, 14) == "!PING:missing:",
    "Online sends reliable VOICE l=-1 !PING:missing envelope")

-- Receiver decodes !PING: envelope cleanly
local consumed = ping_wheel:try_handle_voice_ping({ t = "VOICE", pid = 2, l = -1, d = "!PING:danger:512.5:384.0" })
check(consumed == true and #added_pings == 3 and added_pings[3].pid == 2 and added_pings[3].kind == "danger",
    "try_handle_voice_ping decodes remote danger ping cleanly")
check(ping_wheel:try_handle_voice_ping({ t = "VOICE", pid = 2, l = 35, d = "AAAA" }) == false,
    "Real voice audio is not consumed by ping_wheel")

-- Right-click cancels wheel cleanly without sending
fake_now = fake_now + 1.0
keys_down.lalt = true
ping_wheel:mousepressed(600, 340, 1)
check(ping_wheel:mousepressed(600, 340, 2) == true and not ping_wheel:is_open() and #sent_pings == 2,
    "Right-click cancels wheel without emitting a ping")
keys_down.lalt = false

-- World beacon drawing (on-screen & off-screen clamped) runs cleanly
added_pings[#added_pings + 1] = { pid = 1, wx = 9999, wy = -9999, kind = "omw", start_ts = fake_now, end_ts = fake_now + 4.0 }
ping_wheel.draw_world_pings(mock_coop, love.graphics, 60, 40, 1.25, 768, 1280, 720, 1.0, 14)
check(true, "draw_world_pings renders on-screen and off-screen beacons without error")

-- tcp_stream delivers VOICE l=-1 !PING reliably even while lockstep waiting
local flushed = {}
local fake_sock = { send = function(_, chunk, off) flushed[#flushed + 1] = chunk:sub(off); return #chunk end }
local conn = { state = "connected", boot = { lockstep = { waiting_for_peer = true } }, voice_dropped = 0 }
tcp_stream.reset_io_buffers(conn)
check(tcp_stream.send(conn, fake_sock, sent_pings[2]) == true and #flushed == 1,
    "tcp_stream reliably delivers VOICE l=-1 !PING packet while waiting")

-- === 2. Game vs MP Hotkey Conflict Elimination ===
check(boot_mod.is_game_shortcut_conflict("space") == true, "Detects Space as FL game shortcut")
check(boot_mod.is_game_shortcut_conflict("w") == true, "Detects W as FL game shortcut")
check(boot_mod.is_game_shortcut_conflict("p") == false, "P is free in FL game shortcuts")
check(boot_mod.is_game_shortcut_conflict("t") == false, "T is free in FL game shortcuts")
check(boot_mod.is_game_shortcut_conflict("g") == false, "G is free in FL game shortcuts")

-- Test hooks_gui_actions keypressed: Space selects hero (NOT pause!), P pauses, A/3 fires own ult, 4 selects 2P own hero!
local pause_reqs, ult_toggles, wave_cmds = 0, 0, 0
local hero1_ent = { id = 11, hero = {}, health = { dead = false } }
local hero2_ent = { id = 22, hero = {}, health = { dead = false } }
game.store.entities[11] = hero1_ent
game.store.entities[22] = hero2_ent

local mock_gui = {
    game = game,
    key_shortcuts = game.game_gui.key_shortcuts,
    selected_entity = nil,
    deselect_all = function(self) self.selected_entity = nil end,
    deselect_entity = function(self) self.selected_entity = nil end,
    select_entity = function(self, e) self.selected_entity = e end,
    power_a = { hidden = false, is_disabled = function() return false end, toggle_selection = function() ult_toggles = ult_toggles + 1 end },
    power_3 = { hidden = false, is_disabled = function() return false end, toggle_selection = function() ult_toggles = ult_toggles + 1 end },
    next_wave_button = { is_disabled = function() return false end },
    keypressed = function() return false end,
    c_swap_tower = function() end,
}
PickView = { rally_tower = function() end, rally_hero = function() end, rally_reinforcement = function() end, on_down = function() end }
TowerMenuButton = { update = function() end, on_click = function() end }

local act_hooks = require("kr_mp.hooks_gui_actions")
local fake_hooks = {
    wrap_once = function(tbl, key, _, builder) tbl[key] = builder(tbl[key]) end,
    is_sync_active = function() return true end,
    is_mp_active = function() return true end,
    submit_command = function(_, cmd) if cmd.op == "SEND_WAVE" then wave_cmds = wave_cmds + 1 end end,
    lockstep = { request_toggle_pause = function() pause_reqs = pause_reqs + 1 end },
    coop = {
        local_pid = 2,
        hero_ids = { [1] = 11, [2] = 22 },
        local_ult_slot = "a",
        can_use_power = function() return true end,
    },
    overlay = { show_toast = function() end },
}
act_hooks.install(fake_hooks, mock_gui)

-- Space selects 2P's own hero (id=22), NEVER pauses!
mock_gui:keypressed("space", false)
check(mock_gui.selected_entity == hero2_ent and pause_reqs == 0, "Space selects own hero and NEVER pauses match")
-- Second Space toggles deselect
mock_gui:keypressed("space", false)
check(mock_gui.selected_entity == nil and pause_reqs == 0, "Second Space deselects hero cleanly")
-- 4 key as 2P selects 2P's own hero cleanly!
mock_gui:keypressed("4", false)
check(mock_gui.selected_entity == hero2_ent, "4 key selects 2P's own hero cleanly")
-- P key requests synchronized pause!
mock_gui:keypressed("p", false)
check(pause_reqs == 1, "P key requests synchronized Co-op pause")
-- A and 3 both trigger local hero's ultimate slot!
mock_gui:keypressed("a", false)
mock_gui:keypressed("3", false)
check(ult_toggles == 2, "Both A and 3 trigger local hero ultimate cleanly")
-- Bare Enter triggers SEND_WAVE cleanly!
KEYPRESS_RETURN = "return"
mock_gui:keypressed("return", false)
check(wave_cmds == 1, "Bare Enter in battle fires SEND_WAVE cleanly")

-- Replay F5~F8 do NOT hijack Map Screen when idle outside battle!
local replay = require("kr_mp.replay")
replay.boot = { log = function() end }
replay.mode = "IDLE"
main.handler.active_item = { item_name = "map" }
check(replay:on_keypressed("f5") == false and replay:on_keypressed("f6") == false
    and replay:on_keypressed("f7") == false and replay:on_keypressed("f8") == false,
    "Replay F5~F8 yield to FL 8.2.0 Map Screen fixed shortcuts when idle outside battle")

-- === 3. Disable Gen 1-3 Classic Towers (tower_era) ===
local loadout = require("kr_mp.coop_loadout")
local coop = require("kr_mp.coop")
check(loadout.normalize_tower_era(nil) == "all", "Default tower_era is all")
check(loadout.normalize_tower_era("modern") == "modern", "Normalizes modern")
check(loadout.normalize_tower_era("classic") == "classic", "Normalizes classic")
check(loadout.tower_era_to_count("all") == 0, "all -> use3tower_count=0")
check(loadout.tower_era_to_count("modern") == 2, "modern -> use3tower_count=2 (hides Gen 1-3 page!)")
check(loadout.tower_era_to_count("classic") == 1, "classic -> use3tower_count=1")
check(loadout.cycle_tower_era("all") == "modern" and loadout.cycle_tower_era("modern") == "classic" and loadout.cycle_tower_era("classic") == "all",
    "cycle_tower_era cycles all -> modern -> classic -> all")

local snap_mod = coop:build_host_slot_snapshot({ 53, 54 }, { 1, 2, 3, 4 }, { tower_era = "modern", max_tech = false })
check(snap_mod.liuhui.use3tower_count == 2 and snap_mod.liuhui.use3tower == false,
    "build_host_slot_snapshot applies tower_era=modern -> use3tower_count=2, use3tower=false")
local snap_all = coop:build_host_slot_snapshot({ 53, 54 }, { 1, 2, 3, 4 }, { tower_era = "all", max_tech = false })
check(snap_all.liuhui.use3tower_count == 0 and snap_all.liuhui.use3tower == true,
    "build_host_slot_snapshot applies tower_era=all -> use3tower_count=0, use3tower=true")

-- === 4. Legacy Server Outdated Detection + War Table / Tower Modal / Server Modal Zero-Overlap Geometry ===
local server_host = require("kr_mp.server_host")
server_host.binary_path = "D:/FL8.2.0/server/kr-mp-server.exe"
server_host.local_binary_size = 6968832 -- legacy v2.3.0 exe size
server_host.running = true
local out1 = server_host:is_binary_outdated({ server_connected = true, server_ver = "2.3.0", server_input = "127.0.0.1:17780" })
check(out1 == true, "server_host detects running legacy v2.3.0 server as outdated")
local out2 = server_host:is_binary_outdated({ server_connected = false })
check(out2 == true, "server_host detects outdated local binary by file size mismatch")
server_host.local_binary_size = server_host.BUILTIN_WIN_SIZE
local proto = require("kr_mp.proto")
local out3 = server_host:is_binary_outdated({ server_connected = true, server_ver = proto.MOD_VERSION, server_input = "127.0.0.1:17780" })
check(out3 == false, "server_host recognizes up-to-date server binary (" .. tostring(proto.MOD_VERSION) .. ")")

-- Render War Table Room, Towers Modal (all 3 packs including 22-tower 4代 pack!), and Server Host Modal (outdated state)
local lobby = require("kr_mp.lobby_ui")
local lobby_draw = require("kr_mp.lobby_draw")
local lobby_input = require("kr_mp.lobby_input")
lobby.boot = { log = function() end }
lobby.overlay = { show_toast = function() end, clear_toast = function() end }
lobby.transport = {
    is_online = function() return false end,
    is_connected = function() return true end,
    get_rtt_ms = function() return 18 end,
    get_port = function() return 17777 end,
    is_port_drifted = function() return false end,
    send = function() return true end,
}
lobby.coop = coop
lobby.server_host = server_host
lobby.save_prefs = function() end
lobby.broadcast_room_state = function() return true end
lobby.open = true
lobby.view = "room"
lobby.role = "host"
lobby.peer_connected = true
lobby.sub_modal = nil

local function assert_clean_buttons(tag)
    local ov = nil
    local oob = nil
    for i = 1, #lobby.buttons do
        local bi = lobby.buttons[i]
        if bi.id ~= "close" then
            if bi.x < 0 or bi.y < 0 or (bi.x + bi.w) > 780 or (bi.y + bi.h) > 486 then
                oob = string.format("%s(%.0f,%.0f,%.0fx%.0f)", tostring(bi.id), bi.x, bi.y, bi.w, bi.h)
            end
        end
        for j = i + 1, #lobby.buttons do
            local bj = lobby.buttons[j]
            if rects_overlap(bi, bj) then
                ov = tostring(bi.id) .. " vs " .. tostring(bj.id)
            end
        end
    end
    check(ov == nil, tag .. " zero button overlap: " .. tostring(ov))
    check(oob == nil, tag .. " all buttons inside 780x486: " .. tostring(oob))
end

-- War Table Host LAN
lobby_draw.draw(lobby)
assert_clean_buttons("WarTable(host/lan)")
local found_era_btn = false
for _, b in ipairs(lobby.buttons) do if b.id == "toggle_tower_era" then found_era_btn = true end end
check(found_era_btn, "War Table Armory Tray renders toggle_tower_era button for host")
lobby_input.handle_button(lobby, { id = "toggle_tower_era" })
check(lobby.room.tower_era == "modern", "Clicking toggle_tower_era switches room to modern (disables Gen 1-3)")

-- Towers Modal across all 3 packs (6代, 5代, 4代 22 towers!)
lobby.sub_modal = "towers"
for pk = 1, 3 do
    lobby.tower_pack_idx = pk
    lobby_draw.draw(lobby)
    assert_clean_buttons("TowersModal(pack=" .. tostring(pk) .. ")")
end

-- Server Host Modal with outdated running server
server_host.local_binary_size = 6968832
server_host.running = true
lobby.server_connected = true
lobby.server_ver = "2.3.0"
lobby.server_input = "127.0.0.1:17780"
lobby.sub_modal = "server_host"
lobby_draw.draw(lobby)
assert_clean_buttons("ServerHostModal(outdated_running)")
local has_upd_btn = false
for _, b in ipairs(lobby.buttons) do if b.id == "srv_update_local" then has_upd_btn = true end end
check(has_upd_btn, "Server Host Modal shows 1-click srv_update_local button when server is outdated")

print(string.format("VERIFY_V256_UX: PASS=%d FAIL=%d", pass_cnt, fail_cnt))
assert(fail_cnt == 0, "verify_v256_ux_upgrades failed with " .. tostring(fail_cnt) .. " failures")
