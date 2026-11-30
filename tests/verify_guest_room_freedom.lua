-- Unit tests for Batch 2: 2P Guest full room customization freedom (everything except Host Cataclysm)
package.path = "client/?.lua;client/?/init.lua;" .. package.path

local pass_count, fail_count = 0, 0
local function check(cond, msg)
    if cond then
        pass_count = pass_count + 1
    else
        fail_count = fail_count + 1
        print("FAIL: " .. tostring(msg))
    end
end

package.loaded["entity_db"] = { loaded = true, entities = {}, ensure_loaded = function() end, get_template = function() return nil end }
package.loaded["data.map_data"] = { hero_data = {} }
package.loaded["hump.signal"] = { register = function() end, emit = function() end }
package.loaded["klua.macros"] = { clamp = function(a, b, x) return math.max(a, math.min(b, x)) end, round = function(x) return math.floor(x + 0.5) end }
package.loaded["kr_mp.fonts"] = { get = function() return {} end }
package.loaded["kr_mp.ui_assets"] = { play_sfx = function() end }
package.loaded["kr_mp.lobby_draw_sakura"] = { BTN_HANDLERS = {} }
package.loaded["kr_mp.lobby_draw_server"] = { BTN_HANDLERS = {} }
package.loaded["kr_mp.lobby_draw_report"] = { BTN_HANDLERS = {} }
package.loaded["kr_mp.updater"] = {}
package.loaded["kr_mp.lobby_prefs"] = { FIELD_SPECS = {} }

local catalog = require("kr_mp.catalog")
local loadout = require("kr_mp.coop_loadout")
local lobby_input = require("kr_mp.lobby_input")

local function copy_array(t)
    local out = {}
    for i = 1, #(t or {}) do out[i] = t[i] end
    return out
end

local function normalize_delay_turns(v)
    local n = tonumber(v) or 2
    if n >= 6 then return 6 elseif n >= 4 then return 4 elseif n >= 3 then return 3 else return 2 end
end

local function make_room()
    return {
        level_idx = 101,
        level_difficulty = 2,
        econ_mode = "independent",
        tower_mode = "owned",
        auto_next_stage = true,
        max_tech = true,
        tower_era = "all",
        input_delay_turns = 2,
        cataclysm = "fireball_g6",
        heroes = { 53, 54 },
        towers = { 1, 2, 3, 4, 5, 6 },
        reinforcements = { "default_reinforcement", "default_reinforcement" },
        hero_skills = { p1 = { mode = "auto" }, p2 = { mode = "auto" } },
    }
end

local function make_pair(online_mode, server_guest_patch_ok)
    local sent_pkts = {}
    local host_broadcasts = 0
    local host_toasts, guest_toasts = {}, {}
    local host = {
        role = "host", view = "room",
        room = make_room(),
        DELAY_LABELS = { [2] = "100ms", [3] = "150ms", [4] = "200ms", [6] = "300ms" },
        normalize_delay_turns = normalize_delay_turns,
        copy_array = copy_array,
        ensure_room_defaults = function(r) loadout.normalize_room_loadout(r) end,
        set_focus = function() end,
        save_prefs = function() end,
        broadcast_room_state = function() host_broadcasts = host_broadcasts + 1 end,
        overlay = { show_toast = function(_, m) host_toasts[#host_toasts + 1] = m end, clear_toast = function() end },
    }
    local guest = {
        role = "client", view = "room",
        local_ready = true,
        server_voice_ok = true,
        server_guest_patch_ok = server_guest_patch_ok,
        room = make_room(),
        DELAY_LABELS = host.DELAY_LABELS,
        normalize_delay_turns = normalize_delay_turns,
        copy_array = copy_array,
        ensure_room_defaults = function(r) loadout.normalize_room_loadout(r) end,
        set_focus = function() end,
        is_room_link_alive = function() return true end,
        transport = {
            is_online = function() return online_mode end,
            send = function(_, pkt) sent_pkts[#sent_pkts + 1] = pkt; return true end,
        },
        overlay = { show_toast = function(_, m) guest_toasts[#guest_toasts + 1] = m end, clear_toast = function() end },
    }
    return host, guest, sent_pkts, function() return host_broadcasts end, host_toasts, guest_toasts
end

-- === Suite A: LAN / New Server (SET_GUEST with room_patch) ===
local host, guest, pkts, get_bc, _, g_toasts = make_pair(false, false)

-- 1. Cataclysm MUST remain Host-only!
lobby_input.handle_button(guest, { id = "pick_cataclysm", cat_id = "thunder_g3" })
check(guest.room.cataclysm == "fireball_g6" and #pkts == 0, "Guest blocked from changing Cataclysm")
check(#g_toasts >= 1 and g_toasts[1]:find("房主", 1, true) ~= nil, "Guest gets clear Host-only toast on Cataclysm")

-- 2. Guest CAN open 59-choose-12 towers modal and toggle a tower + tower_era
lobby_input.handle_button(guest, { id = "open_towers" })
check(guest.sub_modal == "towers", "Guest can open 59-choose-12 towers modal")

lobby_input.handle_button(guest, { id = "pick_tower", tower_idx = 25 })
check(#pkts == 1 and pkts[1].t == "SET_GUEST" and type(pkts[1].room_patch) == "table", "Guest sends SET_GUEST room_patch on pick_tower")
check(lobby_input.apply_guest_patch(host, pkts[1].room_patch) == true, "Host applies guest tower deck patch")
local found25 = false
for _, tid in ipairs(host.room.towers) do if tid == 25 then found25 = true end end
check(found25, "Host room towers updated with tower #25 from 2P")

lobby_input.handle_button(guest, { id = "toggle_tower_era" })
check(pkts[#pkts].room_patch.tower_era == "modern", "Guest toggles tower_era -> modern")
lobby_input.apply_guest_patch(host, pkts[#pkts].room_patch)
check(host.room.tower_era == "modern", "Host room tower_era synced to modern")

lobby_input.handle_button(guest, { id = "set_tower_era", era_id = "classic" })
lobby_input.apply_guest_patch(host, pkts[#pkts].room_patch)
check(host.room.tower_era == "classic", "Host room tower_era synced to classic")

-- 3. Guest CAN toggle difficulty, econ_mode, tower_mode, auto_next_stage, max_tech, delay_cycle
lobby_input.handle_button(guest, { id = "diff_cycle" })
lobby_input.apply_guest_patch(host, pkts[#pkts].room_patch)
check(host.room.level_difficulty == 3, "Guest cycles difficulty 2 -> 3")

lobby_input.handle_button(guest, { id = "econ_toggle" })
lobby_input.apply_guest_patch(host, pkts[#pkts].room_patch)
check(host.room.econ_mode == "shared", "Guest toggles econ_mode -> shared")

lobby_input.handle_button(guest, { id = "tower_toggle" })
lobby_input.apply_guest_patch(host, pkts[#pkts].room_patch)
check(host.room.tower_mode == "open", "Guest toggles tower_mode -> open")

lobby_input.handle_button(guest, { id = "toggle_auto_next" })
lobby_input.apply_guest_patch(host, pkts[#pkts].room_patch)
check(host.room.auto_next_stage == false, "Guest toggles auto_next_stage -> false")

lobby_input.handle_button(guest, { id = "set_max_tech", val = false })
lobby_input.apply_guest_patch(host, pkts[#pkts].room_patch)
check(host.room.max_tech == false, "Guest toggles max_tech -> false")

lobby_input.handle_button(guest, { id = "delay_cycle" })
lobby_input.apply_guest_patch(host, pkts[#pkts].room_patch)
check(host.room.input_delay_turns == 3, "Guest cycles input_delay_turns 2 -> 3")

-- 4. Host Cataclysm cannot be bypassed even by crafted room_patch
lobby_input.apply_guest_patch(host, { cataclysm = "thunder_g3", heroes = { 1, 2 } })
check(host.room.cataclysm == "fireball_g6", "Crafted guest room_patch cannot mutate cataclysm")
check(host.room.heroes[1] == 53, "Crafted guest room_patch cannot mutate P1 hero")

-- === Suite B: Legacy v2.3.0 Online Server (!PATCH: VOICE relay fallback) ===
local host2, guest2, pkts2, get_bc2 = make_pair(true, false)
lobby_input.handle_button(guest2, { id = "diff_cycle" })
check(#pkts2 == 1 and pkts2[1].t == "VOICE" and pkts2[1].l == -1 and pkts2[1].d:sub(1, 7) == "!PATCH:",
    "Legacy online server relays guest diff_cycle via VOICE !PATCH:")
check(lobby_input.try_handle_voice_relay(host2, pkts2[1]) == true, "Host parses & applies !PATCH: relay")
check(host2.room.level_difficulty == 3 and get_bc2() == 1, "Host updates difficulty & broadcasts room state on legacy server")

lobby_input.handle_button(guest2, { id = "towers_default" })
check(lobby_input.try_handle_voice_relay(host2, pkts2[#pkts2]) == true, "Host applies !PATCH: towers_default")
check(#host2.room.towers == #catalog.DEFAULT_TOWERS, "Host resets tower deck to 12 default towers via legacy relay")

-- === Suite C: New v2.5.6 Online Server (server_guest_patch_ok = true -> direct SET_GUEST) ===
local _, guest3, pkts3 = make_pair(true, true)
lobby_input.handle_button(guest3, { id = "econ_toggle" })
check(#pkts3 == 1 and pkts3[1].t == "SET_GUEST" and pkts3[1].room_patch.econ_mode == "shared",
    "New online server uses native SET_GUEST room_patch directly")

print(string.format("VERIFY_GUEST_ROOM_FREEDOM: PASS=%d FAIL=%d", pass_count, fail_count))
assert(fail_count == 0, "verify_guest_room_freedom had " .. tostring(fail_count) .. " failures")
