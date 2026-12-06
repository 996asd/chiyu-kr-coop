-- Unit tests for:
--   1. [P0] lobby_net.is_room_link_alive & lobby_draw disconnect labels (LAN/Sakura host listening vs closed, client, online)
--   2. [Android Safe Area] ui_sprites.get_safe_insets (PC zero, Android 20:9 punch-hole + rounded corner floor, tablet, bad getSafeArea)
--   3. [KR-MP UI Safe Area] overlay (idle, battle, mini badge), lobby_draw (+ close hit parity), chat, coop_hud
local _KR_REPO = (os.getenv("KR_MP_REPO_ROOT") or "."):gsub("\\", "/")
package.path = _KR_REPO .. "/client/?.lua;" .. _KR_REPO .. "/client/?/init.lua;" .. package.path

local pass_cnt, fail_cnt = 0, 0
local function check(name, cond, detail)
    if cond then
        pass_cnt = pass_cnt + 1
    else
        fail_cnt = fail_cnt + 1
        io.stderr:write(string.format("[FAIL] %s: %s\n", tostring(name), tostring(detail or "")))
    end
end

-- === Controllable headless LÖVE2D + socket mocks ===
local fake_now = 500.0
local fake_os = "Windows"
local win_w, win_h = 1280, 720
local safe_area_fn = nil
local drawn_rects = {}

local function make_font(sz)
    local h = math.max(10, math.floor((sz or 12) * 1.2))
    return {
        getHeight = function() return h end,
        getWidth = function(_, s) return math.ceil(#tostring(s or "") * (sz or 12) * 0.55) end,
        getWrap = function(_, s, w)
            local txt = tostring(s or "")
            if #txt == 0 then return 0, { "" } end
            return math.min(w or 200, #txt * 7), { txt }
        end,
    }
end

local cur_font = make_font(12)
local cur_col = { 255, 255, 255, 255 }
local cur_blend = "alpha"

love = {
    timer = { getTime = function() return fake_now end },
    system = {
        getOS = function() return fake_os end,
        getClipboardText = function() return "" end,
        setClipboardText = function() end,
    },
    window = {
        getSafeArea = function()
            if safe_area_fn then return safe_area_fn() end
            return 0, 0, win_w, win_h
        end,
    },
    keyboard = {
        isDown = function() return false end,
        hasKeyRepeat = function() return false end,
        setKeyRepeat = function() end,
        setTextInput = function() end,
    },
    mouse = { getPosition = function() return 0, 0 end, isDown = function() return false end },
    filesystem = {
        getSaveDirectory = function() return _KR_REPO .. "/tests/.tmp_run" end,
        getSourceBaseDirectory = function() return _KR_REPO end,
        getInfo = function() return nil end,
        isFile = function() return false end,
    },
    graphics = setmetatable({
        getDimensions = function() return win_w, win_h end,
        getWidth = function() return win_w end,
        getHeight = function() return win_h end,
        getFont = function() return cur_font end,
        setFont = function(f) cur_font = f or cur_font end,
        getColor = function() return cur_col[1], cur_col[2], cur_col[3], cur_col[4] end,
        setColor = function(r, g, b, a) cur_col = { r or 255, g or 255, b or 255, a or 255 } end,
        getBlendMode = function() return cur_blend end,
        setBlendMode = function(m) cur_blend = m or "alpha" end,
        rectangle = function(mode, x, y, w, h)
            drawn_rects[#drawn_rects + 1] = { mode = mode, x = x, y = y, w = w, h = h }
        end,
    }, {
        __index = function() return function() end end,
    }),
}

package.loaded["socket"] = {
    gettime = function() return fake_now end,
    select = function() return {}, {} end,
    dns = { toip = function() return "127.0.0.1" end },
    tcp = function()
        local bound_p = 17777
        return {
            setoption = function() return 1 end,
            settimeout = function() return 1 end,
            bind = function(_, _, p) bound_p = p; return 1 end,
            listen = function() return 1 end,
            getsockname = function() return "0.0.0.0", bound_p end,
            accept = function() return nil, "timeout" end,
            close = function() end,
        }
    end,
    udp = function()
        return {
            setoption = function() return 1 end,
            settimeout = function() return 1 end,
            setsockname = function() return 1 end,
            sendto = function() return 1 end,
            receivefrom = function() return nil, "timeout" end,
            close = function() end,
        }
    end,
}
package.loaded["hump.signal"] = { emit = function() end, register = function() end }
package.loaded["sound_db"] = { queue = function() end }
package.loaded["kr_mp.fonts"] = {
    get_path = function() return "mock" end,
    get = function(sz) return make_font(sz) end,
    get_theme_info = function() return { id = "official", label = "官方", disp_scale = 1.0 } end,
}

local ui_sprites = require("kr_mp.ui_sprites")
local ui = require("kr_mp.ui_assets")
local transport = require("kr_mp.transport")
local lobby_net = require("kr_mp.lobby_net")
local lobby_draw = require("kr_mp.lobby_draw")
local lobby_input = require("kr_mp.lobby_input")
local overlay = require("kr_mp.overlay")
local chat = require("kr_mp.chat")
local coop_hud = require("kr_mp.coop_hud")
local ime_win = require("kr_mp.ime_win")
ime_win._mock_provider = function() return nil end

-- =============================================================================
-- 1. P0 Fix: lobby_net.is_room_link_alive & lobby_draw room footer labels
-- =============================================================================
do
    local function make_tr(opts)
        return {
            is_online = function() return opts.online == true end,
            is_connected = function() return opts.state == "connected" end,
            get_role = function() return opts.tr_role or "none" end,
            get_state = function() return opts.state or "idle" end,
            get_rtt_ms = function() return 24 end,
            get_port = function() return 17777 end,
            is_port_drifted = function() return false end,
        }
    end

    -- 1a. LAN/Sakura host listening (just created room or after 2P left) -> ALIVE!
    local host_listen = {
        role = "host",
        transport = make_tr({ online = false, tr_role = "host", state = "listening" }),
    }
    check("link_host_listening_true", lobby_net.is_room_link_alive(host_listen) == true, "host listening must be alive")

    -- 1b. LAN/Sakura host connected (2P joined) -> ALIVE!
    local host_conn = {
        role = "host",
        transport = make_tr({ online = false, tr_role = "host", state = "connected" }),
    }
    check("link_host_connected_true", lobby_net.is_room_link_alive(host_conn) == true, "host connected must be alive")

    -- 1c. LAN/Sakura host idle / closed / wrong transport role -> DEAD!
    local host_idle = {
        role = "host",
        transport = make_tr({ online = false, tr_role = "host", state = "idle" }),
    }
    check("link_host_idle_false", lobby_net.is_room_link_alive(host_idle) == false, "host idle must be dead")

    local host_closed = {
        role = "host",
        transport = make_tr({ online = false, tr_role = "none", state = "idle" }),
    }
    check("link_host_none_role_false", lobby_net.is_room_link_alive(host_closed) == false, "closed transport role=none must be dead")

    -- 1d. LAN/Sakura client connected vs closed
    local cli_conn = {
        role = "client",
        transport = make_tr({ online = false, tr_role = "client", state = "connected" }),
    }
    local cli_closed = {
        role = "client",
        transport = make_tr({ online = false, tr_role = "client", state = "closed" }),
    }
    check("link_client_connected_true", lobby_net.is_room_link_alive(cli_conn) == true, "client connected must be alive")
    check("link_client_closed_false", lobby_net.is_room_link_alive(cli_closed) == false, "client closed must be dead")

    -- 1e. Online mode semantics unchanged
    local on_ok = {
        role = "host",
        server_connected = true,
        online_reconnecting_room = false,
        transport = make_tr({ online = true, tr_role = "client", state = "connected" }),
    }
    local on_reconn = {
        role = "host",
        server_connected = true,
        online_reconnecting_room = true,
        transport = make_tr({ online = true, tr_role = "client", state = "connected" }),
    }
    local on_down = {
        role = "host",
        server_connected = false,
        online_reconnecting_room = false,
        transport = make_tr({ online = true, tr_role = "client", state = "closed" }),
    }
    check("link_online_ok_true", lobby_net.is_room_link_alive(on_ok) == true, "online ok")
    check("link_online_reconn_false", lobby_net.is_room_link_alive(on_reconn) == false, "online reconnecting")
    check("link_online_down_false", lobby_net.is_room_link_alive(on_down) == false, "online disconnected")

    -- 1f. Real transport + net_lan: host_lan -> listening -> alive; close -> idle -> dead
    transport:init({ log = function() end })
    local ok_h = transport:host_lan(17777, { name = "TestRoom", level_idx = 101, players = 1 })
    check("real_transport_host_lan_alive",
        ok_h == true and transport:get_role() == "host" and transport:get_state() == "listening"
        and lobby_net.is_room_link_alive({ role = "host", transport = transport }) == true,
        string.format("ok=%s role=%s state=%s", tostring(ok_h), tostring(transport:get_role()), tostring(transport:get_state())))
    transport:close()
    check("real_transport_after_close_dead",
        lobby_net.is_room_link_alive({ role = "host", transport = transport }) == false,
        "after close should be false")

    -- 1g. lobby_draw renders waiting CTA (NOT disabled disconnect!) for listening host, and accurate labels on dead links
    local function make_room_lobby(role, tr_opts, extra)
        local lb = {
            open = true,
            view = "room",
            net_tab = (extra and extra.net_tab) or "sakura",
            role = role,
            peer_connected = (extra and extra.peer_connected) == true,
            peer_ready = false,
            local_ready = true,
            server_connected = (extra and extra.server_connected) == true,
            online_reconnecting_room = (extra and extra.online_reconnecting_room) == true,
            online_room_code = "ABCD",
            chat_enabled = true,
            room = {
                level_idx = 101, level_mode = 1, level_difficulty = 2,
                econ_mode = "independent", tower_mode = "owned", input_delay_turns = 2,
                heroes = { 53, 54 }, towers = { 1, 2, 3, 4, 5, 6 },
            },
            transport = make_tr(tr_opts),
            sakura = extra and extra.sakura or nil,
            ensure_room_defaults = function() end,
            normalize_delay_turns = function(v) return tonumber(v) or 2 end,
            DELAY_LABELS = { [2] = "缓冲:局域网100ms" },
            is_room_link_alive = function(self) return lobby_net.is_room_link_alive(self) end,
            buttons = {},
        }
        return lb
    end
    local function find_btn(btns, id)
        for _, b in ipairs(btns or {}) do
            if b.id == id then return b end
        end
        return nil
    end

    fake_os = "Windows"
    win_w, win_h = 1280, 720

    -- Listening Sakura host with active tunnel -> clickable "host_wait_cta" ("等待 2P · 点此复制樱花地址")
    local lb_sk = make_room_lobby("host", { online = false, tr_role = "host", state = "listening" }, {
        net_tab = "sakura",
        sakura = { get_host_share_addr = function() return "frp-demo.com:54321" end },
    })
    lobby_draw.draw(lb_sk)
    local b_wait = find_btn(lb_sk.buttons, "host_wait_cta")
    local b_start_sk = find_btn(lb_sk.buttons, "start_match")
    check("draw_host_listening_shows_wait_cta",
        b_wait ~= nil and (not b_wait.disabled) and b_wait.label:find("等待 2P", 1, true) ~= nil and b_start_sk == nil,
        tostring(b_wait and b_wait.label) .. " / start=" .. tostring(b_start_sk and b_start_sk.label))

    -- Non-online host with dead listening socket -> disabled "房间监听已关闭" (NOT "已与房主断开连接"!)
    local lb_dead_host = make_room_lobby("host", { online = false, tr_role = "none", state = "idle" }, { net_tab = "lan" })
    lobby_draw.draw(lb_dead_host)
    local b_dead_h = find_btn(lb_dead_host.buttons, "start_match")
    check("draw_dead_host_label_room_closed",
        b_dead_h ~= nil and b_dead_h.disabled == true and b_dead_h.label == "房间监听已关闭",
        tostring(b_dead_h and b_dead_h.label))

    -- Non-online client disconnected from host -> disabled "已与房主断开连接"
    local lb_dead_cli = make_room_lobby("client", { online = false, tr_role = "client", state = "closed" }, { net_tab = "lan" })
    lobby_draw.draw(lb_dead_cli)
    local b_dead_c = find_btn(lb_dead_cli.buttons, "toggle_ready")
    check("draw_dead_client_label_host_disc",
        b_dead_c ~= nil and b_dead_c.disabled == true and b_dead_c.label == "已与房主断开连接",
        tostring(b_dead_c and b_dead_c.label))

    -- Online host disconnected (not reconnecting) -> disabled "已与服务器断开连接"
    local lb_dead_on = make_room_lobby("host", { online = true, tr_role = "client", state = "closed" }, {
        server_connected = false, online_reconnecting_room = false,
    })
    lobby_draw.draw(lb_dead_on)
    local b_dead_o = find_btn(lb_dead_on.buttons, "start_match")
    check("draw_dead_online_label_server_disc",
        b_dead_o ~= nil and b_dead_o.disabled == true and b_dead_o.label == "已与服务器断开连接",
        tostring(b_dead_o and b_dead_o.label))
end

-- =============================================================================
-- 2. Android Safe Area Infrastructure: ui_sprites.get_safe_insets & Scales
-- =============================================================================
do
    -- Cross-module export contract (ui_assets re-exports ui_sprites.get_safe_insets)
    check("ui_assets_exports_get_safe_insets",
        type(ui_sprites.get_safe_insets) == "function" and ui.get_safe_insets == ui_sprites.get_safe_insets,
        tostring(ui.get_safe_insets))

    -- 2a. PC / Windows returns all zeros
    fake_os = "Windows"
    win_w, win_h = 1920, 1080
    safe_area_fn = function() return 88, 20, 1800, 1040 end
    local pc_ins = ui_sprites.get_safe_insets(1920, 1080)
    check("pc_insets_all_zero",
        pc_ins.l == 0 and pc_ins.r == 0 and pc_ins.t == 0 and pc_ins.b == 0
        and pc_ins.safe_x == 0 and pc_ins.safe_y == 0 and pc_ins.safe_w == 1920 and pc_ins.safe_h == 1080,
        string.format("l=%d r=%d t=%d b=%d sw=%d sh=%d", pc_ins.l, pc_ins.r, pc_ins.t, pc_ins.b, pc_ins.safe_w, pc_ins.safe_h))

    -- Omitted (sw, sh) auto-reads love.graphics.getDimensions()
    local pc_auto = ui_sprites.get_safe_insets()
    check("pc_insets_auto_dims", pc_auto.safe_w == 1920 and pc_auto.safe_h == 1080,
        string.format("%dx%d", pc_auto.safe_w, pc_auto.safe_h))

    -- 2b. Android 2400x1080 (20:9 rounded phone) with left punch-hole (sx=88, sy=0, rw=2312, rh=1080)
    fake_os = "Android"
    win_w, win_h = 2400, 1080
    safe_area_fn = function() return 88, 0, 2312, 1080 end
    local ph_ins = ui_sprites.get_safe_insets(2400, 1080)
    check("android_phone_left_cutout_priority", ph_ins.l == 88, "l=" .. tostring(ph_ins.l))
    check("android_phone_right_rounded_floor", ph_ins.r >= 24 and ph_ins.r == 48, "r=" .. tostring(ph_ins.r))
    check("android_phone_top_bottom_rounded_floor", ph_ins.t >= 8 and ph_ins.t == 18 and ph_ins.b == 18,
        string.format("t=%d b=%d", ph_ins.t, ph_ins.b))
    check("android_phone_safe_rect_consistent",
        ph_ins.safe_x == ph_ins.l and ph_ins.safe_y == ph_ins.t
        and ph_ins.safe_w == (2400 - ph_ins.l - ph_ins.r) and ph_ins.safe_h == (1080 - ph_ins.t - ph_ins.b),
        string.format("sx=%d sy=%d sw=%d sh=%d", ph_ins.safe_x, ph_ins.safe_y, ph_ins.safe_w, ph_ins.safe_h))

    -- 2c. Android 1920x1200 tablet (16:10, ratio 1.60 < 1.85) -> compact floor margins
    win_w, win_h = 1920, 1200
    safe_area_fn = function() return 0, 0, 1920, 1200 end
    local tab_ins = ui_sprites.get_safe_insets(1920, 1200)
    check("android_tablet_compact_insets",
        tab_ins.l == 16 and tab_ins.r == 16 and tab_ins.t == 10 and tab_ins.b == 10
        and tab_ins.safe_w == 1888 and tab_ins.safe_h == 1180,
        string.format("l=%d r=%d t=%d b=%d", tab_ins.l, tab_ins.r, tab_ins.t, tab_ins.b))

    -- 2d. Abnormal getSafeArea returns: never crash, always preserve >= 65% safe area
    win_w, win_h = 2400, 1080
    local bad_cases = {
        { name = "throws_error", fn = function() error("broken ROM getSafeArea") end },
        { name = "returns_nil", fn = function() return nil end },
        { name = "zero_rect", fn = function() return 0, 0, 0, 0 end },
        { name = "negative_dims", fn = function() return -10, -10, -500, -200 end },
        { name = "oversized_dims", fn = function() return 0, 0, 5000, 3000 end },
        { name = "nan_vals", fn = function() return 0/0, 0, 2400, 1080 end },
        { name = "extreme_cutout_clamp", fn = function() return 2000, 500, 200, 200 end },
    }
    for _, bc in ipairs(bad_cases) do
        safe_area_fn = bc.fn
        local ok_call, res = pcall(ui_sprites.get_safe_insets, 2400, 1080)
        check("android_bad_safearea_" .. bc.name,
            ok_call and type(res) == "table"
            and res.safe_w >= 2400 * 0.65 - 1e-6 and res.safe_h >= 1080 * 0.65 - 1e-6
            and res.l >= 0 and res.r >= 0 and res.t >= 0 and res.b >= 0
            and (res.l + res.r + res.safe_w) == 2400 and (res.t + res.b + res.safe_h) == 1080,
            ok_call and string.format("l=%d r=%d t=%d b=%d sw=%d sh=%d", res.l, res.r, res.t, res.b, res.safe_w, res.safe_h) or tostring(res))
    end

    -- 2e. opts override works cleanly in both directions (even overriding current OS)
    fake_os = "Windows"
    local opt_and = ui_sprites.get_safe_insets(2400, 1080, { is_android = true, safe_area = { 92, 0, 2308, 1080 } })
    check("opts_force_android", opt_and.l == 92 and opt_and.r == 48 and opt_and.t == 18,
        string.format("l=%d r=%d t=%d", opt_and.l, opt_and.r, opt_and.t))
    fake_os = "Android"
    local opt_pc = ui_sprites.get_safe_insets(2400, 1080, { is_android = false })
    check("opts_force_desktop", opt_pc.l == 0 and opt_pc.r == 0 and opt_pc.safe_w == 2400,
        string.format("l=%d r=%d sw=%d", opt_pc.l, opt_pc.r, opt_pc.safe_w))

    -- 2f. compute_lobby_scale & compute_hud_scale respect safe_w/safe_h on Android
    fake_os = "Android"
    win_w, win_h = 2400, 1080
    safe_area_fn = function() return 0, 0, 2400, 1080 end
    local sc_normal = ui_sprites.compute_lobby_scale(2400, 1080)
    safe_area_fn = function() return 0, 160, 2400, 760 end -- large top+bottom cutout shrinks safe_h to 760
    local sc_tight = ui_sprites.compute_lobby_scale(2400, 1080)
    check("lobby_scale_shrinks_for_safe_area", sc_tight < sc_normal,
        string.format("tight=%.2f normal=%.2f", sc_tight, sc_normal))
end

-- =============================================================================
-- 3. Full KR-MP UI Safe-Area Integration & Hitbox Parity
-- =============================================================================
do
    fake_os = "Android"
    win_w, win_h = 2400, 1080
    safe_area_fn = function() return 88, 0, 2312, 1080 end
    local ins = ui_sprites.get_safe_insets(2400, 1080) -- l=88, r=48, t=18, b=18

    -- 3a. Idle/Title top-left toolbar (overlay_widgets) + click hitbox parity
    local hud_actions = {}
    overlay:init(function(id, arg) hud_actions[#hud_actions + 1] = { id = id, arg = arg } end)
    overlay.visible = true
    overlay:set_status({ mp_active = false, mode = "IDLE", socket_ok = true, has_replay = true, mp_chat_enabled = true })
    overlay:draw()
    local idle_bar = overlay._last_bar
    local idle_s = overlay._ui_scale
    check("idle_hud_clears_left_top_safe_area",
        idle_bar ~= nil and (idle_bar.x * idle_s) >= ins.l and (idle_bar.y * idle_s) >= ins.t,
        string.format("sx=%.1f sy=%.1f (ins l=%d t=%d)", idle_bar and idle_bar.x * idle_s or -1, idle_bar and idle_bar.y * idle_s or -1, ins.l, ins.t))
    local lobby_btn = nil
    for _, b in ipairs(overlay.buttons) do if b.id == "lobby" then lobby_btn = b end end
    check("idle_hud_lobby_btn_hit_parity",
        lobby_btn ~= nil and overlay:mousepressed((lobby_btn.x + lobby_btn.w * 0.5) * idle_s, (lobby_btn.y + lobby_btn.h * 0.5) * idle_s, 1, true) == true
        and #hud_actions == 1 and hud_actions[1].id == "lobby",
        tostring(hud_actions[1] and hud_actions[1].id))
    overlay:mousereleased(0, 0, 1)

    -- 3b. Battle top bar HUD centered in [ins.l, sw - ins.r] and below ins.t
    overlay:set_status({
        mp_active = true, mp_pid = 1, mp_econ = "independent", mp_tower_mode = "owned",
        mp_voice_ok = true, mp_voice_mode = "vad", mp_voice_label = "自由麦",
        mp_g1 = 300, mp_g2 = 250, mp_rtt = 32, mp_delay_ms = 100, mp_speed = 1,
        mp_phase = "RUNNING", mp_sync_ok = 5, mp_chat_enabled = true,
    })
    overlay:draw()
    local bbar = overlay._last_bar
    local bs_hud = overlay._ui_scale
    local bar_sx1, bar_sx2 = bbar.x * bs_hud, (bbar.x + bbar.w) * bs_hud
    local bar_sy = bbar.y * bs_hud
    check("battle_hud_inside_safe_area",
        bar_sx1 >= ins.l and bar_sx2 <= (win_w - ins.r) and bar_sy >= ins.t,
        string.format("x=[%.1f..%.1f] y=%.1f safe=[%d..%d] top=%d", bar_sx1, bar_sx2, bar_sy, ins.l, win_w - ins.r, ins.t))

    -- 3c. Collapsed mini badge clamped strictly inside 4-side safe area on Android drag
    overlay.visible = false
    overlay.mini_x, overlay.mini_y = -500, -500
    overlay:draw()
    local mr_tl = overlay._mini_rect
    check("mini_badge_clamped_top_left_safe",
        mr_tl ~= nil and (mr_tl.x * bs_hud) >= ins.l + 6 and (mr_tl.y * bs_hud) >= ins.t + 6,
        string.format("sx=%.1f sy=%.1f ins=(%d,%d)", mr_tl.x * bs_hud, mr_tl.y * bs_hud, ins.l, ins.t))
    overlay.mini_x, overlay.mini_y = 99999, 99999
    overlay:draw()
    local mr_br = overlay._mini_rect
    check("mini_badge_clamped_bottom_right_safe",
        mr_br ~= nil and ((mr_br.x + mr_br.w) * bs_hud) <= (win_w - ins.r - 6)
        and ((mr_br.y + mr_br.h) * bs_hud) <= (win_h - ins.b - 6),
        string.format("ex=%.1f ey=%.1f lim=(%d,%d)", (mr_br.x + mr_br.w) * bs_hud, (mr_br.y + mr_br.h) * bs_hud, win_w - ins.r - 6, win_h - ins.b - 6))
    overlay.visible = true

    -- 3d. Lobby war-table centered in safe area + close '×' inside safe area & clickable
    local lb = {
        open = true,
        view = "home",
        net_tab = "sakura",
        role = "none",
        sakura_ip_input = "",
        lan_ip_input = "127.0.0.1",
        server_input = "127.0.0.1:17780",
        pw_input = "",
        code_input = "",
        room_public = true,
        online_rooms = {},
        recent_addrs = {},
        chat_enabled = true,
        seen_guide = true,
        room = { level_idx = 101, level_difficulty = 2, econ_mode = "independent", tower_mode = "owned", heroes = { 53, 54 }, towers = { 1, 2, 3 } },
        transport = {
            is_online = function() return false end,
            is_connecting = function() return false end,
            get_rtt_ms = function() return 0 end,
            get_port = function() return 17777 end,
            is_port_drifted = function() return false end,
            get_lan_rooms = function() return {} end,
        },
        overlay = { show_toast = function() end, clear_toast = function() end, dismiss_toast_at = function() return false end },
        ensure_room_defaults = function() end,
        normalize_delay_turns = function(v) return tonumber(v) or 2 end,
        DELAY_LABELS = { [2] = "缓冲:局域网100ms" },
        set_focus = function(self, f) self.focused_field = f end,
        buttons = {},
    }
    lobby_draw.draw(lb)
    local close_btn = nil
    for _, b in ipairs(lb.buttons) do if b.id == "close" then close_btn = b end end
    local lsc, lox, loy = lb._ui_scale, lb._ui_ox, lb._ui_oy
    local panel_cx = lox + 780 * lsc * 0.5
    local safe_cx = ins.safe_x + ins.safe_w * 0.5
    check("lobby_centered_in_safe_area", math.abs(panel_cx - safe_cx) <= 2,
        string.format("panel_cx=%.1f safe_cx=%.1f", panel_cx, safe_cx))
    local c_x1 = lox + close_btn.x * lsc
    local c_y1 = loy + close_btn.y * lsc
    local c_x2 = lox + (close_btn.x + close_btn.w) * lsc
    local c_y2 = loy + (close_btn.y + close_btn.h) * lsc
    check("lobby_close_btn_inside_safe_area",
        c_x1 >= ins.safe_x and c_x2 <= (ins.safe_x + ins.safe_w)
        and c_y1 >= ins.safe_y and c_y2 <= (ins.safe_y + ins.safe_h),
        string.format("close=[%.1f,%.1f..%.1f,%.1f] safe=[%d,%d..%d,%d]",
            c_x1, c_y1, c_x2, c_y2, ins.safe_x, ins.safe_y, ins.safe_x + ins.safe_w, ins.safe_y + ins.safe_h))
    -- Click close '×' at its rendered screen center -> closes lobby cleanly (zero click/draw drift!)
    lobby_input.mousepressed(lb, (c_x1 + c_x2) * 0.5, (c_y1 + c_y2) * 0.5, 1, true)
    check("lobby_close_btn_click_parity", lb.open == false, "clicking rendered close btn must close lobby")

    -- 3e. Battle chat drawer respects safe left/top/bottom insets
    chat:init({}, { is_online = function() return false end, is_connected = function() return true end, send = function() return true end },
        { open = false, local_pid = 1, peer_connected = true, chat_enabled = true },
        { is_active = function() return true end, local_pid = 1 },
        { show_toast = function() end })
    chat:open_input("battle")
    chat:draw({ open = false }, { is_active = function() return true end, local_pid = 1 })
    local pr = chat._panel_rect
    check("battle_chat_drawer_inside_safe_area",
        pr ~= nil and pr.x >= ins.l and pr.y >= ins.t and (pr.x + pr.w) <= (win_w - ins.r),
        pr and string.format("x=%.1f y=%.1f w=%.1f (ins l=%d t=%d r=%d)", pr.x, pr.y, pr.w, ins.l, ins.t, ins.r) or "nil")
    chat:close_input(true)

    -- 3f. coop_hud fallback micro-badge clears left/bottom safe area on Android
    drawn_rects = {}
    game = {
        store = { tick = 60, entities = {} },
        game_gui = { heroes = {}, selected_entity = nil },
    }
    local fake_coop = {
        local_pid = 1,
        hero_ids = {},
        reinf_ready_tick = { [1] = 0, [2] = 0 },
        hero_ult_ready_tick = {},
        cfg = { heroes = { 53, 54 } },
        get_power_slot_info = function() return nil end,
    }
    coop_hud.draw_teammate_hud(fake_coop, love.graphics, 2400, 1080, 1.5, make_font(14))
    local badge_r = drawn_rects[1]
    check("coop_hud_fallback_inside_safe_area",
        badge_r ~= nil and badge_r.x >= ins.l and (badge_r.y + badge_r.h) <= (1080 - ins.b),
        badge_r and string.format("x=%.1f y=%.1f h=%.1f (ins l=%d b=%d)", badge_r.x, badge_r.y, badge_r.h, ins.l, ins.b) or "nil")
    game = nil

    -- 3g. Verify PC visual zero-change invariants (idle x=10 y=10, battle y=7, mini clamp=6)
    fake_os = "Windows"
    win_w, win_h = 1280, 720
    safe_area_fn = function() return 100, 50, 1000, 600 end -- ignored on PC!
    overlay.visible = true
    overlay:set_status({ mp_active = false, mode = "IDLE", socket_ok = true })
    overlay:draw()
    check("pc_idle_hud_unchanged", overlay._last_bar.x == 10 and overlay._last_bar.y == 10,
        string.format("x=%s y=%s", tostring(overlay._last_bar.x), tostring(overlay._last_bar.y)))
    overlay:set_status({ mp_active = true, mp_pid = 1, mp_phase = "RUNNING", mp_econ = "shared", mp_tower_mode = "open" })
    overlay:draw()
    check("pc_battle_hud_unchanged", overlay._last_bar.y == 7, "y=" .. tostring(overlay._last_bar.y))
    overlay.visible = false
    overlay.mini_x, overlay.mini_y = -100, -100
    overlay:draw()
    check("pc_mini_badge_unchanged", overlay._mini_rect.x == 6 and overlay._mini_rect.y == 6,
        string.format("x=%s y=%s", tostring(overlay._mini_rect.x), tostring(overlay._mini_rect.y)))
end

print(string.format("TEST_LOBBY_LINK_AND_SAFE_AREA: PASS=%d FAIL=%d", pass_cnt, fail_cnt))
if fail_cnt > 0 then
    os.exit(1)
end
