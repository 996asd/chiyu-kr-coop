-- KR-MP Lobby Persistence, Clipboard & SakuraFrp Address Utilities
-- Extracted from lobby_ui.lua to keep modules cohesive and <= 1,000 lines.
local proto = require("kr_mp.proto")
local catalog = require("kr_mp.catalog")
local loadout = require("kr_mp.coop_loadout")
local autotest = require("kr_mp.autotest")
local fonts = require("kr_mp.fonts")
local ui = require("kr_mp.ui_sprites")
local win_util = require("kr_mp.win_util")

local M = {
    data = {
        voice_in_dev = "",
        voice_out_dev = "",
        font_theme = "official",
        seal_style = "callig",
    },
    _last_lobby = nil,
    _synced_voice_in_dev = "",
    _synced_voice_out_dev = "",
}

local function sanitize_dev_name(v)
    if type(v) ~= "string" then return "" end
    return (v:gsub("[%z\1-\31]", ""):gsub("^%s+", ""):gsub("%s+$", "")):sub(1, 160)
end

local function apply_voice_device(voice, is_input, dev_name)
    if type(voice) ~= "table" then return end
    if is_input then
        if type(voice.set_in_dev) == "function" then
            pcall(voice.set_in_dev, voice, dev_name)
        elseif type(voice.set_input_device) == "function" then
            pcall(voice.set_input_device, voice, dev_name)
        end
        voice.voice_in_dev = dev_name
    else
        if type(voice.set_out_dev) == "function" then
            pcall(voice.set_out_dev, voice, dev_name)
        elseif type(voice.set_output_device) == "function" then
            pcall(voice.set_output_device, voice, dev_name)
        end
        voice.voice_out_dev = dev_name
    end
end

local function read_voice_device_from_obj(voice, is_input)
    if type(voice) ~= "table" then return nil end
    local raw = is_input
        and (voice.voice_in_dev or voice.in_dev_name or voice.input_device)
        or (voice.voice_out_dev or voice.out_dev_name or voice.output_device)
    if type(raw) == "string" then
        return sanitize_dev_name(raw)
    end
    return nil
end

function M.get_pref(key, default_val)
    if type(key) ~= "string" then return default_val end
    local v = M.data and M.data[key]
    if v ~= nil then return v end
    if key == "voice_in_dev" or key == "voice_out_dev" then
        return default_val ~= nil and default_val or ""
    elseif key == "font_theme" then
        return (type(fonts.theme) == "string" and fonts.theme) or default_val or "official"
    elseif key == "seal_style" then
        return (type(ui.seal_style) == "string" and ui.seal_style) or default_val or "callig"
    end
    return default_val
end

function M.set_pref(key, val, auto_save)
    if type(key) ~= "string" then return nil end
    if key == "voice_in_dev" or key == "voice_out_dev" then
        val = sanitize_dev_name(val)
    elseif key == "font_theme" then
        if type(val) == "string" and type(fonts.set_theme) == "function" then
            local ok, info = pcall(fonts.set_theme, val)
            if ok and type(info) == "table" and info.id then val = info.id end
        end
    elseif key == "seal_style" then
        if type(val) == "string" and type(ui.set_seal_style) == "function" then
            local ok, info = pcall(ui.set_seal_style, val)
            if ok and type(info) == "table" and info.id then val = info.id end
        end
    end
    M.data[key] = val
    local lb = M._last_lobby
    if lb and lb.voice then
        if key == "voice_in_dev" then
            apply_voice_device(lb.voice, true, val)
        elseif key == "voice_out_dev" then
            apply_voice_device(lb.voice, false, val)
        end
    end
    if auto_save == true then
        M.save()
    end
    return val
end

local function get_prefs_path()
    return proto.path_join(proto.get_writable_dir(), "kr_mp_prefs.json")
end

local function get_session_path()
    local env_p = os.getenv("KR_MP_SESSION_FILE")
    if env_p and env_p ~= "" then return env_p end
    local log_file = os.getenv("KR_MP_LOG_FILE")
    if log_file then
        local log_dir = log_file:match("^(.*)[/\\][^/\\]+$")
        if log_dir then return proto.path_join(log_dir, "last_session.json") end
    end
    return proto.path_join(proto.get_writable_dir(), "kr_mp_last_session.json")
end

local function parse_sakura_parts(addr)
    if type(addr) ~= "string" then return nil end
    local primary = proto.split_fallback_addr(addr)
    local host, port = primary:match("^([^:]+):(%d+)$")
    if not host or not port then return nil end
    local lower = host:lower()
    local prefix, base = lower:match("^(dx%.)(.+)$")
    if not prefix then prefix, base = lower:match("^(yd%.)(.+)$") end
    if not prefix then prefix, base = lower:match("^(lt%.)(.+)$") end
    base = base or lower
    local carrier = (prefix == "dx.") and "dx"
        or ((prefix == "yd.") and "yd"
            or ((prefix == "lt.") and "lt" or "default"))
    if base:match("^frp%-[%w%-]+%.%w+$") then
        return base, port, carrier, true
    elseif base:match("^[%w%-]+%.natfrp%.cloud$") or base:match("^[%w%-]+%.sakurafrp%.com$") then
        return base, port, carrier, true
    elseif base:match("^[%w%.%-]+%.nyat%.app$") then
        return base, port, "default", false
    end
    return nil
end

M.parse_sakura_parts = parse_sakura_parts

function M.is_sakura_addr(addr)
    return parse_sakura_parts(addr) ~= nil
end

function M.supports_sakura_carrier(addr)
    local _, _, _, sup = parse_sakura_parts(addr)
    return sup == true
end

function M.get_sakura_carrier(addr)
    local _, _, carrier = parse_sakura_parts(addr)
    return carrier
end

function M.switch_sakura_carrier(addr, carrier)
    local primary, fallback = proto.split_fallback_addr(addr)
    local base, port, _, sup = parse_sakura_parts(primary)
    if not base or not port or not sup then return nil end
    local next_p
    if carrier == "dx" then
        next_p = "dx." .. base .. ":" .. port
    elseif carrier == "yd" then
        next_p = "yd." .. base .. ":" .. port
    elseif carrier == "lt" then
        next_p = "lt." .. base .. ":" .. port
    else
        next_p = base .. ":" .. port
    end
    return fallback and (next_p .. "|" .. fallback) or next_p
end

function M.normalize_addr_punct(raw)
    if type(raw) ~= "string" then return "" end
    local s = raw:gsub("。", "."):gsub("：", ":"):gsub("｜", "|"):gsub("－", "-")
    return s
end

-- Format self-describing Online Room invite token: "KRMP#<CODE>@<host>:<port>" (falls back to bare CODE)
function M.format_online_invite(code, server_addr)
    local clean_code = tostring(code or ""):upper():gsub("[^%dA-Z]", ""):sub(1, 6)
    if #clean_code < 3 then return "" end
    local clean_srv = proto.sanitize_addr(M.normalize_addr_punct(tostring(server_addr or ""))):sub(1, 80)
    if #clean_srv > 0 then
        return "KRMP#" .. clean_code .. "@" .. clean_srv
    end
    return clean_code
end

-- Parse self-describing Online Room invite token "KRMP#<CODE>@<host>:<port>" from arbitrary chat/clipboard text
function M.parse_online_invite(raw)
    if type(raw) ~= "string" or #raw < 8 or #raw > 512 then return nil, nil end
    local norm = M.normalize_addr_punct(raw):gsub("[\r\n]+", " ")
    local code_raw, srv_raw = norm:match("[kK][rR][mM][pP]#([%dA-Za-z]+)@([^%s|]+)")
    if not code_raw or not srv_raw then return nil, nil end
    local code = code_raw:upper():sub(1, 6)
    if #code < 3 or #code > 6 then return nil, nil end
    -- Strip trailing punctuation from chat messages (e.g., "KRMP#A1B2@1.2.3.4:17780，快来")
    local srv = proto.sanitize_addr(srv_raw):sub(1, 80)
    if #srv < 3 or (not srv:find(":", 1, true) and not srv:find(".", 1, true)) then
        return nil, nil
    end
    return code, srv
end

-- Privacy-safe pure clipboard invite detector (NEVER logs or persists raw clipboard text!)
function M.detect_clipboard_invite(raw, lobby)
    if type(raw) ~= "string" or #raw < 6 or #raw > 512 then return nil end
    local code, srv = M.parse_online_invite(raw)
    if code and srv then
        if lobby and lobby._last_copied_invite and lobby._last_copied_invite == ("KRMP#" .. code .. "@" .. srv) then
            return nil
        end
        return {
            kind = "online_invite",
            code = code,
            server = srv,
            sig = "online:" .. code .. "@" .. srv,
            label = "#" .. code .. " @ " .. srv,
        }
    end
    local clean = proto.sanitize_addr(M.normalize_addr_punct(raw)):sub(1, 96)
    if #clean >= 6 and M.is_sakura_addr(clean) then
        if lobby and lobby._last_copied_invite and lobby._last_copied_invite == clean then
            return nil
        end
        if lobby and lobby.sakura and lobby.sakura.get_host_share_addr then
            local disp, copy = lobby.sakura:get_host_share_addr(proto.DEFAULT_TCP_PORT)
            if clean == disp or clean == copy then
                return nil
            end
        end
        return {
            kind = "sakura_addr",
            addr = clean,
            sig = "sakura:" .. clean,
            label = clean,
        }
    end
    return nil
end

local function is_private_lan_addr(addr)
    local clean = proto.split_fallback_addr(addr or "")
    local host = clean:match("^([^:]+)") or clean
    if host == "" or host == "localhost" or host == "127.0.0.1" then return true end
    if host:match("^192%.168%.") or host:match("^10%.") or host:match("^172%.1[6-9]%.")
        or host:match("^172%.2%d%.") or host:match("^172%.3[01]%.") then
        return true
    end
    return false
end

M.is_private_lan_addr = is_private_lan_addr

function M.record_recent_addr(lobby, raw_addr)
    local clean = proto.sanitize_addr(raw_addr or ""):sub(1, 96)
    if clean == "" or is_private_lan_addr(clean) then
        return
    end
    local list = lobby.recent_addrs or {}
    local next_list = { clean }
    for i = 1, #list do
        local item = list[i]
        if type(item) == "string" and item ~= "" and item ~= clean and not is_private_lan_addr(item) and #next_list < 3 then
            next_list[#next_list + 1] = item
        end
    end
    lobby.recent_addrs = next_list
end

function M.load_prefs(lobby)
    if lobby ~= nil then M._last_lobby = lobby end
    if autotest:is_active() or os.getenv("KR_MP_AUTO_COOP") or os.getenv("KR_MP_AUTO_M2") or os.getenv("KR_MP_AUTO_SAKURA") then
        return
    end
    local raw = win_util.read_file_utf8(get_prefs_path())
    if not raw or #raw == 0 then return end
    local obj = proto.decode(raw)
    if type(obj) ~= "table" then return end

    local in_dev = sanitize_dev_name(obj.voice_in_dev)
    local out_dev = sanitize_dev_name(obj.voice_out_dev)
    M.data.voice_in_dev = in_dev
    M.data.voice_out_dev = out_dev
    M._synced_voice_in_dev = in_dev
    M._synced_voice_out_dev = out_dev
    if type(obj.font_theme) == "string" and #obj.font_theme > 0 then
        if type(fonts.set_theme) == "function" then
            local ok_f, fi = pcall(fonts.set_theme, obj.font_theme)
            M.data.font_theme = (ok_f and type(fi) == "table" and fi.id) or obj.font_theme
        else
            M.data.font_theme = obj.font_theme
        end
    end
    if type(obj.seal_style) == "string" and #obj.seal_style > 0 then
        if type(ui.set_seal_style) == "function" then
            local ok_s, si = pcall(ui.set_seal_style, obj.seal_style)
            M.data.seal_style = (ok_s and type(si) == "table" and si.id) or obj.seal_style
        else
            M.data.seal_style = obj.seal_style
        end
    end
    if type(lobby) ~= "table" then return end

    if type(obj.sakura_ip_input) == "string" then
        lobby.sakura_ip_input = obj.sakura_ip_input:sub(1, 96)
    elseif type(obj.ip_input) == "string" and #obj.ip_input > 0 and not is_private_lan_addr(obj.ip_input) then
        -- Seamless migration from pre-split v2.3.0 prefs
        lobby.sakura_ip_input = obj.ip_input:sub(1, 96)
    end
    if type(obj.lan_ip_input) == "string" and #obj.lan_ip_input > 0 then
        lobby.lan_ip_input = obj.lan_ip_input:sub(1, 80)
    elseif type(obj.ip_input) == "string" and #obj.ip_input > 0 and is_private_lan_addr(obj.ip_input) then
        lobby.lan_ip_input = obj.ip_input:sub(1, 80)
    end
    lobby.ip_input = lobby.sakura_ip_input
    if type(obj.server_input) == "string" and #obj.server_input > 0 and not os.getenv("KR_MP_SERVER") then
        lobby.server_input = obj.server_input:sub(1, 80)
    end
    if type(obj.recent_addrs) == "table" then
        local rec = {}
        for i = 1, math.min(#obj.recent_addrs, 3) do
            local item = obj.recent_addrs[i]
            if type(item) == "string" and #item > 0 and not is_private_lan_addr(item) then
                rec[#rec + 1] = item:sub(1, 96)
            end
        end
        lobby.recent_addrs = rec
    end

    -- Restore persisted room configuration
    if lobby.room then
        if obj.input_delay_turns ~= nil and lobby.normalize_delay_turns then
            lobby.room.input_delay_turns = lobby.normalize_delay_turns(obj.input_delay_turns)
        end
        if tonumber(obj.room_level_idx) then
            lobby.room.level_idx = math.floor(tonumber(obj.room_level_idx))
        end
        if tonumber(obj.room_level_difficulty) then
            local d = math.floor(tonumber(obj.room_level_difficulty))
            if d >= 1 and d <= 4 then lobby.room.level_difficulty = d end
        end
        if obj.room_econ_mode == "independent" or obj.room_econ_mode == "shared" then
            lobby.room.econ_mode = obj.room_econ_mode
        end
        if obj.room_tower_mode == "owned" or obj.room_tower_mode == "open" then
            lobby.room.tower_mode = obj.room_tower_mode
        end
        if type(obj.room_heroes) == "table" and tonumber(obj.room_heroes[1]) and tonumber(obj.room_heroes[2]) then
            lobby.room.heroes = {
                catalog.sanitize_hero_idx(obj.room_heroes[1], catalog.DEFAULT_HERO_1 or 53),
                catalog.sanitize_hero_idx(obj.room_heroes[2], catalog.DEFAULT_HERO_2 or 54),
            }
        end
        if type(obj.room_towers) == "table" and #obj.room_towers >= 1 then
            local max_tid = catalog.MAX_TOWER_ID or 59
            local deck, seen = {}, {}
            for i = 1, math.min(#obj.room_towers, 12) do
                local tid = tonumber(obj.room_towers[i])
                if tid and tid >= 1 and tid <= max_tid and not seen[tid] then
                    seen[tid] = true
                    deck[#deck + 1] = math.floor(tid)
                end
            end
            if #deck >= 1 then lobby.room.towers = deck end
        end
        if type(obj.room_cataclysm) == "string" then
            lobby.room.cataclysm = loadout.normalize_cataclysm(obj.room_cataclysm)
        end
        if type(obj.room_reinforcements) == "table" then
            lobby.room.reinforcements = {
                loadout.normalize_reinf(obj.room_reinforcements[1]),
                loadout.normalize_reinf(obj.room_reinforcements[2]),
            }
        end
        if obj.room_max_tech ~= nil then
            lobby.room.max_tech = (obj.room_max_tech == true)
        end
        if obj.room_auto_next_stage ~= nil then
            lobby.room.auto_next_stage = (obj.room_auto_next_stage == true)
        end
        if type(obj.room_tower_era) == "string" then
            lobby.room.tower_era = loadout.normalize_tower_era(obj.room_tower_era)
        end
        if type(obj.room_hero_skills) == "table" then
            lobby.room.hero_skills = obj.room_hero_skills
        end
        if lobby.ensure_room_defaults then lobby.ensure_room_defaults(lobby.room) end
    end

    if obj.show_tower_marks ~= nil and lobby.coop then
        lobby.coop.show_tower_marks = (obj.show_tower_marks ~= false)
    end
    if lobby.voice then
        if type(obj.voice_mode) == "string" and lobby.voice.set_mode then lobby.voice:set_mode(obj.voice_mode) end
        if tonumber(obj.voice_mic_gain) and lobby.voice.set_mic_gain then lobby.voice:set_mic_gain(tonumber(obj.voice_mic_gain)) end
        if tonumber(obj.voice_peer_volume) and lobby.voice.set_peer_volume then lobby.voice:set_peer_volume(tonumber(obj.voice_peer_volume)) end
        if obj.voice_peer_muted ~= nil then lobby.voice.peer_muted = (obj.voice_peer_muted == true) end
        if type(obj.voice_indicator_style) == "string" and lobby.voice.set_indicator_style then lobby.voice:set_indicator_style(obj.voice_indicator_style) end
        apply_voice_device(lobby.voice, true, in_dev)
        apply_voice_device(lobby.voice, false, out_dev)
    end
    if lobby.overlay then
        if tonumber(obj.hud_mini_x) then lobby.overlay.mini_x = math.floor(tonumber(obj.hud_mini_x) + 0.5) end
        if tonumber(obj.hud_mini_y) then lobby.overlay.mini_y = math.floor(tonumber(obj.hud_mini_y) + 0.5) end
    end
    if obj.seen_guide ~= nil then
        lobby.seen_guide = (obj.seen_guide == true)
    end
    if obj.privacy_mask ~= nil then
        lobby.privacy_mask = (obj.privacy_mask == true)
    end
    if obj.chat_enabled ~= nil then
        lobby.chat_enabled = (obj.chat_enabled ~= false)
        if lobby.chat and lobby.chat.set_enabled then
            lobby.chat:set_enabled(lobby.chat_enabled, true)
        end
    end
    if lobby.sakura then
        if type(obj.sakura_token) == "string" and #obj.sakura_token > 0 then
            lobby.sakura:set_token(obj.sakura_token)
        end
        if obj.sakura_public_mode ~= nil then
            lobby.sakura.public_mode = (obj.sakura_public_mode == true)
        end
    end
end

local function resolve_persisted_voice_dev(lobby, is_input)
    local key = is_input and "voice_in_dev" or "voice_out_dev"
    local sync_key = is_input and "_synced_voice_in_dev" or "_synced_voice_out_dev"
    local data_val = sanitize_dev_name(M.data and M.data[key])
    local voice_val = lobby and read_voice_device_from_obj(lobby.voice, is_input) or nil
    local chosen
    if data_val ~= M[sync_key] then
        chosen = data_val
    elseif voice_val ~= nil then
        chosen = voice_val
    else
        chosen = data_val
    end
    M.data[key] = chosen
    M[sync_key] = chosen
    return chosen
end

local function resolve_persisted_style()
    local cur_font = (type(fonts.theme) == "string" and #fonts.theme > 0) and fonts.theme
        or (type(M.data.font_theme) == "string" and #M.data.font_theme > 0 and M.data.font_theme)
        or "official"
    local cur_seal = (type(ui.seal_style) == "string" and #ui.seal_style > 0) and ui.seal_style
        or (type(M.data.seal_style) == "string" and #M.data.seal_style > 0 and M.data.seal_style)
        or "callig"
    M.data.font_theme = cur_font
    M.data.seal_style = cur_seal
    return cur_font, cur_seal
end

function M.save_prefs(lobby)
    if autotest:is_active() or os.getenv("KR_MP_AUTO_COOP") or os.getenv("KR_MP_AUTO_M2") or os.getenv("KR_MP_AUTO_SAKURA") then
        return
    end
    lobby = lobby or M._last_lobby
    if lobby ~= nil then M._last_lobby = lobby end
    local cur_in_dev = resolve_persisted_voice_dev(lobby, true)
    local cur_out_dev = resolve_persisted_voice_dev(lobby, false)
    local cur_font, cur_seal = resolve_persisted_style()

    if type(lobby) ~= "table" then
        -- Standalone save path (e.g. 2A voice device selection before lobby exists): merge into existing prefs file
        local path = get_prefs_path()
        local raw = win_util.read_file_utf8(path)
        local merged = (raw and #raw > 0) and proto.decode(raw) or nil
        if type(merged) ~= "table" then merged = {} end
        merged.voice_in_dev = cur_in_dev
        merged.voice_out_dev = cur_out_dev
        merged.font_theme = cur_font
        merged.seal_style = cur_seal
        win_util.write_file_atomic_utf8(path, proto.encode(merged))
        return
    end

    local r = lobby.room or {}
    local chat_on = (lobby.chat_enabled ~= false)
    if lobby.chat and lobby.chat.is_enabled then
        chat_on = lobby.chat:is_enabled()
    end
    local delay_val = (type(lobby.normalize_delay_turns) == "function")
        and lobby.normalize_delay_turns(r.input_delay_turns)
        or (tonumber(r.input_delay_turns) or 2)
    local prefs = {
        sakura_ip_input = lobby.sakura_ip_input or "",
        lan_ip_input = lobby.lan_ip_input or "127.0.0.1",
        ip_input = lobby.sakura_ip_input or lobby.lan_ip_input or "",
        server_input = lobby.server_input,
        recent_addrs = lobby.recent_addrs or {},
        input_delay_turns = delay_val,
        room_level_idx = r.level_idx or 101,
        room_level_difficulty = r.level_difficulty or 2,
        room_econ_mode = r.econ_mode or "independent",
        room_tower_mode = r.tower_mode or "owned",
        room_heroes = r.heroes or { catalog.DEFAULT_HERO_1 or 53, catalog.DEFAULT_HERO_2 or 54 },
        room_towers = r.towers or catalog.DEFAULT_TOWERS,
        room_cataclysm = loadout.normalize_cataclysm(r.cataclysm),
        room_reinforcements = {
            loadout.normalize_reinf(r.reinforcements and r.reinforcements[1]),
            loadout.normalize_reinf(r.reinforcements and r.reinforcements[2]),
        },
        room_max_tech = (r.max_tech ~= false),
        room_auto_next_stage = (r.auto_next_stage ~= false),
        room_tower_era = loadout.normalize_tower_era(r.tower_era),
        room_hero_skills = r.hero_skills,
        show_tower_marks = (lobby.coop == nil) or (lobby.coop.show_tower_marks ~= false),
        voice_mode = lobby.voice and lobby.voice.mode or "ptt",
        voice_mic_gain = lobby.voice and lobby.voice.mic_gain or 1.0,
        voice_peer_volume = lobby.voice and lobby.voice.peer_volume or 1.0,
        voice_peer_muted = lobby.voice and (lobby.voice.peer_muted == true) or false,
        voice_indicator_style = lobby.voice and lobby.voice.indicator_style or "compact",
        voice_in_dev = cur_in_dev,
        voice_out_dev = cur_out_dev,
        font_theme = cur_font,
        seal_style = cur_seal,
        hud_mini_x = lobby.overlay and tonumber(lobby.overlay.mini_x) or nil,
        hud_mini_y = lobby.overlay and tonumber(lobby.overlay.mini_y) or nil,
        seen_guide = (lobby.seen_guide == true),
        privacy_mask = (lobby.privacy_mask == true),
        chat_enabled = chat_on,
        sakura_token = (lobby.sakura and type(lobby.sakura.token) == "string") and lobby.sakura.token or "",
        sakura_public_mode = (lobby.sakura and lobby.sakura.public_mode == true) or false,
    }
    win_util.write_file_atomic_utf8(get_prefs_path(), proto.encode(prefs))
end

-- 2A<->2B Contract convenience aliases: lobby_prefs.save() / lobby_prefs.load()
function M.save(lobby)
    return M.save_prefs(lobby or M._last_lobby)
end

function M.load(lobby)
    return M.load_prefs(lobby or M._last_lobby)
end

function M.copy_to_clipboard(lobby, text, toast_msg)
    if not love or not love.system or not love.system.setClipboardText then
        lobby.overlay:show_toast("当前环境不支持复制到剪贴板。", 2.2)
        return false
    end
    local ok = pcall(love.system.setClipboardText, tostring(text or ""))
    if ok and toast_msg then
        lobby.overlay:show_toast(toast_msg, 2.8)
    end
    return ok
end

-- === Single Source of Truth for Lobby Text Input Fields (textinput / backspace / paste / enter) ===

local function get_diag_upload(lobby)
    local diag = lobby and lobby.boot and lobby.boot.diagnostics
    return diag and diag.upload or nil
end

local FIELD_SPECS = {
    sakura_ip = {
        max_len = 96,
        char_pat = "^[%d%.:a-zA-Z%-|]$",
        enter_btn = "join_sakura_ip",
        get = function(lobby) return lobby.sakura_ip_input or "" end,
        set = function(lobby, v) lobby.sakura_ip_input = v; lobby.ip_input = v end,
        paste = function(lobby, clip)
            local inv_code, inv_srv = M.parse_online_invite(clip)
            if inv_code and inv_srv then
                lobby.server_input = inv_srv
                lobby.code_input = inv_code
                M.save_prefs(lobby)
                if lobby.switch_tab then lobby:switch_tab("online") end
                lobby.overlay:show_toast("已识别公网邀请口令 #" .. inv_code .. "，已自动切到「公网服务器」页并填好地址！", 3.5)
                return true
            end
            local clean = proto.sanitize_addr(M.normalize_addr_punct(clip)):sub(1, 96)
            if #clean == 0 then return false end
            lobby.sakura_ip_input = clean
            lobby.ip_input = clean
            M.record_recent_addr(lobby, clean)
            M.save_prefs(lobby)
            local shown = (lobby.privacy_mask and lobby.sakura) and lobby.sakura.mask_addr(clean) or clean
            lobby.overlay:show_toast("已粘贴樱花联机地址：" .. shown, 3.0)
            return true
        end,
    },
    lan_ip = {
        max_len = 80,
        char_pat = "^[%d%.:a-zA-Z%-]$",
        enter_btn = "join_lan_ip",
        get = function(lobby) return lobby.lan_ip_input or "" end,
        set = function(lobby, v) lobby.lan_ip_input = v end,
        paste = function(lobby, clip)
            local inv_code, inv_srv = M.parse_online_invite(clip)
            if inv_code and inv_srv then
                lobby.server_input = inv_srv
                lobby.code_input = inv_code
                M.save_prefs(lobby)
                if lobby.switch_tab then lobby:switch_tab("online") end
                lobby.overlay:show_toast("已识别公网邀请口令 #" .. inv_code .. "，已切到「公网服务器」页！", 3.2)
                return true
            end
            local clean = proto.sanitize_addr(M.normalize_addr_punct(clip)):sub(1, 80)
            if #clean == 0 then return false end
            lobby.lan_ip_input = clean
            M.save_prefs(lobby)
            lobby.overlay:show_toast("已粘贴局域网主机 IP：" .. clean, 2.5)
            return true
        end,
    },
    server = {
        max_len = 80,
        char_pat = "^[%d%.:a-zA-Z%-]$",
        enter_btn = "connect_server",
        get = function(lobby) return lobby.server_input or "" end,
        set = function(lobby, v) lobby.server_input = v end,
        paste = function(lobby, clip)
            local inv_code, inv_srv = M.parse_online_invite(clip)
            if inv_code and inv_srv then
                lobby.server_input = inv_srv
                lobby.code_input = inv_code
                M.save_prefs(lobby)
                lobby.overlay:show_toast("已解析邀请口令：自动填入服务器与房间码 #" .. inv_code .. "！", 3.0)
                return true
            end
            local clean = proto.sanitize_addr(M.normalize_addr_punct(clip)):sub(1, 80)
            if #clean == 0 then return false end
            lobby.server_input = clean
            M.save_prefs(lobby)
            if M.is_sakura_addr(clean) and lobby.set_banner then
                lobby:set_banner("wrong_tab",
                    "检测到樱花地址（若这是房主 17777 直连隧道，请勿填在公网服务器页；若是自建 17780 中继服则可继续连接）", {
                        { label = "切回樱花页并直连", act = "switch_sakura_join", arg = clean, style = "battle" },
                    }, "warn")
            end
            lobby.overlay:show_toast("已粘贴服务器/映射地址：" .. clean, 3.0)
            return true
        end,
    },
    code = {
        max_len = 6,
        char_pat = "^[%da-zA-Z]$",
        upper = true,
        enter_btn = "join_code",
        get = function(lobby) return lobby.code_input or "" end,
        set = function(lobby, v) lobby.code_input = v end,
        paste = function(lobby, clip)
            local inv_code, inv_srv = M.parse_online_invite(clip)
            if inv_code and inv_srv then
                lobby.server_input = inv_srv
                lobby.code_input = inv_code
                M.save_prefs(lobby)
                lobby.overlay:show_toast("已识别邀请口令：填入房间码 #" .. inv_code .. " 与服务器地址！", 3.0)
                return true
            end
            local clean = clip:upper():gsub("[^%dA-Z]", ""):sub(1, 6)
            if #clean == 0 then return false end
            lobby.code_input = clean
            return true
        end,
    },
    pw = {
        max_len = 16,
        char_pat = "^[%w%-%_@#]$",
        get = function(lobby) return lobby.pw_input or "" end,
        set = function(lobby, v) lobby.pw_input = v end,
        paste = function(lobby, clip)
            local clean = clip:gsub("[^%w%-%_@#]", ""):sub(1, 16)
            if #clean == 0 then return false end
            lobby.pw_input = clean
            return true
        end,
    },
    sakura_token = {
        max_len = 96,
        char_pat = "^[%w%-%_]$",
        get = function(lobby) return (lobby.sakura and lobby.sakura.token) or "" end,
        set = function(lobby, v) if lobby.sakura then lobby.sakura.token = v end end,
        on_enter = function(lobby)
            if lobby.sakura then
                lobby:save_prefs()
                lobby.sakura:refresh_api()
            end
        end,
        paste = function(lobby, clip)
            if not lobby.sakura then return false, true end
            local clean = lobby.sakura:set_token(clip)
            if #clean >= 8 then
                M.save_prefs(lobby)
                lobby.overlay:show_toast("已粘贴樱花访问密钥（已隐藏显示），正在同步账号与节点...", 2.8)
                lobby.sakura:refresh_api()
                return true
            end
            lobby.overlay:show_toast("剪贴板内容不像有效的樱花访问密钥（长度不足）。", 2.8)
            return false, true
        end,
    },
    report_server = {
        max_len = 160,
        char_pat = "^[%d%.:a-zA-Z%-/_]$",
        get = function(lobby) local u = get_diag_upload(lobby); return (u and u.server_addr) or "" end,
        set = function(lobby, v) local u = get_diag_upload(lobby); if u then u.server_addr = v end end,
        paste = function(lobby, clip)
            local raw = tostring(clip or ""):gsub("[\r\n]+", ""):gsub("^%s+", ""):gsub("%s+$", "")
            local clean
            if raw:match("^https?://") then
                clean = raw:sub(1, 160)
            else
                clean = proto.sanitize_addr(raw):sub(1, 80)
            end
            if #clean == 0 then return false end
            local u = get_diag_upload(lobby)
            if u then
                u.custom_target = true
                u.server_addr = clean
            end
            lobby.overlay:show_toast("已粘贴报错上传目标：" .. clean, 2.5)
            return true
        end,
    },
    report_note = {
        max_len = 150,
        utf8 = true,
        get = function(lobby) local u = get_diag_upload(lobby); return (u and u.note) or "" end,
        set = function(lobby, v) local u = get_diag_upload(lobby); if u then u.note = v end end,
        paste = function(lobby, clip)
            local raw = tostring(clip):gsub("[%z\1-\31]+", " "):gsub("^%s+", ""):gsub("%s+$", "")
            local clean = ui.utf8_trunc_head(raw, 150, "")
            if #clean == 0 then return false end
            local u = get_diag_upload(lobby)
            if u then u.note = clean end
            lobby.overlay:show_toast("已粘贴报错备注。", 2.0)
            return true
        end,
    },
}
FIELD_SPECS.ip = FIELD_SPECS.sakura_ip
M.FIELD_SPECS = FIELD_SPECS

function M.paste_into_field(lobby, field_name)
    if not love or not love.system or not love.system.getClipboardText then
        lobby.overlay:show_toast("当前环境不支持读取剪贴板，请手动输入。", 2.5)
        return false
    end
    local clip = love.system.getClipboardText()
    if type(clip) ~= "string" or #clip == 0 then
        lobby.overlay:show_toast("剪贴板为空！请先复制樱花映射或服务器地址。", 2.5)
        return false
    end
    local spec = FIELD_SPECS[field_name]
    if spec and spec.paste then
        local ok, handled_toast = spec.paste(lobby, clip)
        if ok then return true end
        if handled_toast then return false end
    end
    lobby.overlay:show_toast("剪贴板里未识别到有效地址，请重新复制。", 2.8)
    return false
end

function M.load_saved_session(lobby)
    local raw = win_util.read_file_utf8(get_session_path())
    if not raw or #raw == 0 then
        lobby.saved_session = nil
        return nil
    end
    local obj = proto.decode(raw)
    if type(obj) == "table" then
        if obj.mode == "direct" and obj.host and obj.port and obj.match_id then
            lobby.saved_session = obj
            return obj
        elseif obj.code and obj.token and obj.server and obj.pid then
            obj.mode = obj.mode or "online"
            lobby.saved_session = obj
            return obj
        end
    end
    lobby.saved_session = nil
    return nil
end

function M.save_online_session(lobby, code, pid, token)
    if not code or not token then return end
    local sess = {
        mode = "online",
        server = lobby.transport:get_server_addr() or lobby.server_input,
        code = code,
        pid = pid,
        token = token,
        level_idx = lobby.room and lobby.room.level_idx or 101,
    }
    lobby.saved_session = sess
    win_util.write_file_atomic_utf8(get_session_path(), proto.encode(sess))
end

function M.save_direct_session(lobby, host, port, match_id, level_idx)
    if not host or not match_id then return end
    local sess = {
        mode = "direct",
        host = tostring(host),
        port = tonumber(port) or proto.DEFAULT_TCP_PORT,
        match_id = tostring(match_id),
        pid = 2,
        level_idx = tonumber(level_idx) or (lobby.room and lobby.room.level_idx) or 101,
    }
    lobby.saved_session = sess
    win_util.write_file_atomic_utf8(get_session_path(), proto.encode(sess))
end

function M.clear_saved_session(lobby)
    lobby.saved_session = nil
    win_util.delete_file_utf8(get_session_path())
end

return M
