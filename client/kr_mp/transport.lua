-- KR-MP Unified Transport Facade (M1: LAN TCP+UDP; M2: Go Online Relay Server)
-- Also owns the single-source-of-truth VOICE (l=-1) compatibility relay envelope for
-- legacy v2.3.0~v2.5.5 online servers (!CHAT:, !PING:, !STAGE:, !PATCH:).
local proto = require("kr_mp.proto")
local voice_codec = require("kr_mp.voice_codec")

local _net_lan, _net_online
local function get_net_lan()
    if not _net_lan then _net_lan = require("kr_mp.net_lan") end
    return _net_lan
end
local function get_net_online()
    if not _net_online then _net_online = require("kr_mp.net_online") end
    return _net_online
end

local transport = {
    mode = "lan", -- "lan" | "online"
    lan_backend = nil,
    online_backend = nil,
    backend = nil,
    boot = nil,
    COMPAT_VOICE_L = -1,
}

function transport:init(boot)
    self.boot = boot
    self.lan_backend = get_net_lan().new(boot)
    self.online_backend = get_net_online().new(boot)
    self.backend = self.lan_backend
    self.mode = "lan"
end

function transport:is_online()
    return self.mode == "online"
end

function transport:get_mode()
    return self.mode
end

function transport:switch_mode(new_mode)
    if self.mode == new_mode then return end
    if self.backend then
        self.backend:close()
    end
    self.mode = new_mode
    if new_mode == "online" then
        self.backend = self.online_backend
    else
        self.backend = self.lan_backend
    end
end

-- === LAN Mode Methods ===

function transport:host_lan(port, advert)
    self:switch_mode("lan")
    return self.lan_backend:start_host(port, advert)
end

function transport:update_advert(advert)
    if self.mode == "lan" and self.lan_backend and self.lan_backend.update_advert then
        self.lan_backend:update_advert(advert)
    end
end

function transport:start_lan_scan()
    if not self.lan_backend then self.lan_backend = get_net_lan().new(self.boot) end
    return self.lan_backend:start_scan()
end

function transport:stop_lan_scan()
    if self.lan_backend and self.lan_backend.stop_scan then
        self.lan_backend:stop_scan()
    end
end

function transport:get_lan_rooms()
    if self.lan_backend and self.lan_backend.get_discovered_rooms then
        return self.lan_backend:get_discovered_rooms()
    end
    return {}
end

function transport:join_lan(ip, port, silent_fail)
    self:switch_mode("lan")
    return self.lan_backend:connect(ip, port, silent_fail)
end

function transport:is_port_drifted()
    return self.mode == "lan" and self.lan_backend ~= nil and self.lan_backend.port_drifted == true
end

function transport:get_requested_port()
    if self.mode == "lan" and self.lan_backend then
        return self.lan_backend.requested_port or 17777
    end
    return self:get_port()
end

function transport:drop_peer_socket(reason, silent_event)
    if self.mode == "lan" and self.lan_backend and self.lan_backend.drop_peer_socket then
        return self.lan_backend:drop_peer_socket(reason, silent_event)
    end
    return false
end

-- === Online Relay Mode Methods (M2) ===

function transport:connect_online(host, port, silent_fail)
    self:switch_mode("online")
    return self.online_backend:connect(host, port, silent_fail)
end

function transport:is_connecting()
    return self.backend ~= nil and self.backend.is_connecting and self.backend:is_connecting() or false
end

function transport:get_server_addr()
    if self.mode == "online" and self.online_backend then
        return self.online_backend:get_server_addr()
    end
    return nil
end

-- === Unified Send / Poll / State ===

function transport:send(msg)
    if self.backend then
        return self.backend:send(msg)
    end
    return false
end

function transport:poll()
    if self.backend then
        return self.backend:poll()
    end
    return {}
end

function transport:close()
    if self.lan_backend then
        self.lan_backend:close()
    end
    if self.online_backend then
        self.online_backend:close()
    end
end

function transport:is_connected()
    return self.backend ~= nil and self.backend.state == "connected"
end

function transport:get_role()
    return self.backend and self.backend.role or "none"
end

function transport:get_state()
    return self.backend and self.backend.state or "idle"
end

function transport:get_rtt_ms()
    return self.backend and self.backend.rtt_ms or 0
end

function transport:get_port()
    return self.backend and self.backend.port or 17777
end

function transport:get_last_error()
    return self.backend and self.backend.last_error or nil
end

function transport:get_send_queue_len()
    if self.backend then
        local n = (type(self.backend.send_queue) == "table" and #self.backend.send_queue or 0)
            + (type(self.backend.voice_queue) == "table" and #self.backend.voice_queue or 0)
            + (self.backend.active_chunk and 1 or 0)
        return n
    end
    return 0
end

-- === Legacy Relay Compatibility Envelope (VOICE l=-1 tunnel for v2.3.0~v2.5.5 online servers) ===

local COMPAT_PREFIXES = {
    chat  = "!CHAT:",
    ping  = "!PING:",
    stage = "!STAGE:",
    patch = "!PATCH:",
}

function transport.encode_compat(kind, payload, opts)
    if kind == "chat" then
        local text = tostring(payload or "")
        local b64 = voice_codec.b64_encode(text)
        if #b64 + #COMPAT_PREFIXES.chat > 1900 then
            if opts and type(opts.shrink_fn) == "function" then
                text = tostring(opts.shrink_fn(text) or "")
            else
                text = text:sub(1, 120)
            end
            b64 = voice_codec.b64_encode(text)
        end
        return { t = "VOICE", d = COMPAT_PREFIXES.chat .. b64, l = transport.COMPAT_VOICE_L }, text
    elseif kind == "ping" then
        if type(payload) ~= "table" then return nil end
        local k = tostring(payload.kind or "normal")
        local wx = tonumber(payload.wx) or 0
        local wy = tonumber(payload.wy) or 0
        return {
            t = "VOICE",
            d = string.format("%s%s:%.1f:%.1f", COMPAT_PREFIXES.ping, k, wx, wy),
            l = transport.COMPAT_VOICE_L,
        }
    elseif kind == "stage" then
        local lvl = math.floor(tonumber(payload) or 0)
        if lvl < 1 or lvl > 999 then return nil end
        return {
            t = "VOICE",
            d = COMPAT_PREFIXES.stage .. tostring(lvl),
            l = transport.COMPAT_VOICE_L,
        }
    elseif kind == "patch" then
        if type(payload) ~= "table" then return nil end
        return {
            t = "VOICE",
            d = COMPAT_PREFIXES.patch .. proto.encode(payload),
            l = transport.COMPAT_VOICE_L,
        }
    end
    return nil
end

function transport.send_compat(tr, kind, payload, opts)
    if not tr or type(tr.send) ~= "function" then return false, payload end
    local pkt, out_val = transport.encode_compat(kind, payload, opts)
    if not pkt then return false, payload end
    return tr:send(pkt) == true, out_val
end

function transport:send_compat_relay(kind, payload, opts)
    return transport.send_compat(self, kind, payload, opts)
end

-- Decodes any VOICE l=-1 compatibility relay packet.
-- Returns (kind, payload) when recognized (even if payload is malformed/empty so audio decoder skips it),
-- or (nil, nil) for genuine audio VOICE packets.
function transport.decode_compat(msg)
    if type(msg) ~= "table" or msg.l ~= transport.COMPAT_VOICE_L or type(msg.d) ~= "string" then
        return nil, nil
    end
    local d = msg.d
    if d:sub(1, #COMPAT_PREFIXES.chat) == COMPAT_PREFIXES.chat then
        local b64 = d:sub(#COMPAT_PREFIXES.chat + 1)
        local decoded = voice_codec.b64_decode(b64)
        return "chat", (type(decoded) == "string" and #decoded > 0) and decoded or nil
    elseif d:sub(1, #COMPAT_PREFIXES.ping) == COMPAT_PREFIXES.ping then
        local k, wxs, wys = d:match("^!PING:([a-z]+):([%-]?%d+%.?%d*):([%-]?%d+%.?%d*)$")
        if k and wxs and wys then
            return "ping", { pid = msg.pid, kind = k, wx = tonumber(wxs), wy = tonumber(wys) }
        end
        return "ping", nil
    elseif d:sub(1, #COMPAT_PREFIXES.stage) == COMPAT_PREFIXES.stage then
        local lvl_s = d:match("^!STAGE:(%d+)$")
        local lvl = lvl_s and math.floor(tonumber(lvl_s) or 0) or nil
        if lvl and lvl >= 1 and lvl <= 999 then
            return "stage", lvl
        end
        return "stage", nil
    elseif d:sub(1, #COMPAT_PREFIXES.patch) == COMPAT_PREFIXES.patch then
        local patch_s = d:sub(#COMPAT_PREFIXES.patch + 1)
        local tbl = (#patch_s > 0) and proto.decode(patch_s) or nil
        return "patch", (type(tbl) == "table") and tbl or nil
    end
    return nil, nil
end

return transport
