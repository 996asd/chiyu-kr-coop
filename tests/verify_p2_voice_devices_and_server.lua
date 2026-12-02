-- Comprehensive Unit Tests for P2-1 (Local Server Early-Exit Diagnostics & Linux Deploy Hardening)
-- and P2-2 (WinMM Multi-Device Enumeration/Hot-Switch, Voice Status Diagnostics, VAD Tick Line & Mixer UI).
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

local fake_clock = 50.0
local mock_os = "Windows"
local drawn_lines = {}
local drawn_texts = {}

local mock_font = {
    getWidth = function(_, s) return #tostring(s or "") * 6 end,
    getHeight = function() return 12 end,
    getWrap = function(_, s) return #tostring(s or "") * 6, { tostring(s or "") } end,
}

_G.love = {
    timer = { getTime = function() return fake_clock end },
    system = { getOS = function() return mock_os end },
    filesystem = {
        getSaveDirectory = function() return "." end,
        getSourceBaseDirectory = function() return "." end,
    },
    graphics = {
        getWidth = function() return 1280 end,
        getHeight = function() return 720 end,
        getFont = function() return mock_font end,
        setFont = function() end,
        getColor = function() return 255, 255, 255, 255 end,
        setColor = function() end,
        getBlendMode = function() return "alpha" end,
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
        line = function(x1, y1, x2, y2)
            drawn_lines[#drawn_lines + 1] = { x1 = x1, y1 = y1, x2 = x2, y2 = y2 }
        end,
        print = function(txt, x, y)
            drawn_texts[#drawn_texts + 1] = tostring(txt or "")
        end,
        printf = function(txt, x, y)
            drawn_texts[#drawn_texts + 1] = tostring(txt or "")
        end,
        newFont = function() return mock_font end,
        newMesh = function() return nil end,
        draw = function() end,
    },
}

local ok_ffi, ffi = pcall(require, "ffi")
local ok_bit, bit = pcall(require, "bit")

local winmm_mod = require("kr_mp.voice_winmm")
local voice = require("kr_mp.voice")
local lobby_prefs = require("kr_mp.lobby_prefs")
local overlay_widgets = require("kr_mp.overlay_widgets")
local lobby_modals = require("kr_mp.lobby_draw_modals")
local lobby_server = require("kr_mp.lobby_draw_server")
local server_host = require("kr_mp.server_host")
local ui = require("kr_mp.ui_assets")

-- Helper: encode UTF-8 Lua string into uint16_t array (UTF-16LE BMP + surrogates) for mock WinMM caps
local function write_utf16_str(dst, str, max_len)
    local out_i, i, n = 0, 1, #str
    while i <= n and out_i < (max_len - 1) do
        local b1 = str:byte(i)
        local cp
        if b1 < 0x80 then
            cp, i = b1, i + 1
        elseif b1 < 0xE0 then
            local b2 = str:byte(i + 1) or 0x80
            cp, i = (b1 - 0xC0) * 64 + (b2 - 0x80), i + 2
        elseif b1 < 0xF0 then
            local b2, b3 = str:byte(i + 1) or 0x80, str:byte(i + 2) or 0x80
            cp, i = (b1 - 0xE0) * 4096 + (b2 - 0x80) * 64 + (b3 - 0x80), i + 3
        else
            local b2, b3, b4 = str:byte(i + 1) or 0x80, str:byte(i + 2) or 0x80, str:byte(i + 3) or 0x80
            cp, i = (b1 - 0xF0) * 262144 + (b2 - 0x80) * 4096 + (b3 - 0x80) * 64 + (b4 - 0x80), i + 4
        end
        if cp >= 0x10000 and out_i + 1 < (max_len - 1) then
            local u = cp - 0x10000
            dst[out_i] = 0xD800 + math.floor(u / 1024)
            dst[out_i + 1] = 0xDC00 + (u % 1024)
            out_i = out_i + 2
        else
            dst[out_i] = cp
            out_i = out_i + 1
        end
    end
    dst[out_i] = 0
end

-- ============================================================================
-- 1. WinMM Struct Sizes, UTF-16 Chinese Decode, Multi-Device Enum & Hot-Switch
-- ============================================================================
if ok_ffi and ok_bit then
    winmm_mod.ensure_cdef(ffi)
    check(ffi.sizeof("KR_WAVEINCAPSW") == 80, "KR_WAVEINCAPSW exact Win32 size == 80 bytes (got " .. tostring(ffi.sizeof("KR_WAVEINCAPSW")) .. ")")
    check(ffi.sizeof("KR_WAVEOUTCAPSW") == 84, "KR_WAVEOUTCAPSW exact Win32 size == 84 bytes (got " .. tostring(ffi.sizeof("KR_WAVEOUTCAPSW")) .. ")")

    local wtmp = ffi.new("uint16_t[32]")
    write_utf16_str(wtmp, "麦克风 (USB Audio 蓝牙)", 32)
    check(winmm_mod.utf16_to_utf8(wtmp, 32) == "麦克风 (USB Audio 蓝牙)",
        "utf16_to_utf8 accurately decodes Chinese WinMM device name")

    local in_names = { "麦克风 (Realtek High Def)", "耳机麦 (USB 蓝牙耳机)", "OBS 虚拟麦克风" }
    local out_names = { "扬声器 (Realtek Audio)", "耳机 (蓝牙立体声)" }
    local opened_in_ids, opened_out_ids = {}, {}
    local close_in_n, close_out_n = 0, 0
    local hseq = 10
    local fail_in_id = nil

    local mock_mm = {
        waveInGetNumDevs = function() return #in_names end,
        waveOutGetNumDevs = function() return #out_names end,
        waveInGetDevCapsW = function(id, cap)
            local nm = in_names[tonumber(id) + 1]
            if not nm then return 2 end
            write_utf16_str(cap.szPname, nm, 32)
            return 0
        end,
        waveOutGetDevCapsW = function(id, cap)
            local nm = out_names[tonumber(id) + 1]
            if not nm then return 2 end
            write_utf16_str(cap.szPname, nm, 32)
            return 0
        end,
        waveInOpen = function(phwi, dev_id)
            local uid = tonumber(dev_id)
            if fail_in_id ~= nil and uid == fail_in_id then return winmm_mod.MMSYSERR_BADDEVICEID end
            opened_in_ids[#opened_in_ids + 1] = uid
            hseq = hseq + 1
            phwi[0] = ffi.cast("void*", hseq)
            return 0
        end,
        waveInPrepareHeader = function() return 0 end,
        waveInUnprepareHeader = function() return 0 end,
        waveInAddBuffer = function() return 0 end,
        waveInStart = function() return 0 end,
        waveInStop = function() return 0 end,
        waveInReset = function() return 0 end,
        waveInClose = function() close_in_n = close_in_n + 1; return 0 end,
        waveOutOpen = function(phwo, dev_id)
            opened_out_ids[#opened_out_ids + 1] = tonumber(dev_id)
            hseq = hseq + 1
            phwo[0] = ffi.cast("void*", hseq)
            return 0
        end,
        waveOutPrepareHeader = function() return 0 end,
        waveOutUnprepareHeader = function() return 0 end,
        waveOutWrite = function() return 0 end,
        waveOutReset = function() return 0 end,
        waveOutClose = function() close_out_n = close_out_n + 1; return 0 end,
    }

    local in_l, out_l = winmm_mod.enumerate_devices(mock_mm, ffi)
    check(#in_l == 3 and in_l[2].name == "耳机麦 (USB 蓝牙耳机)" and in_l[2].id == 1,
        "enumerate_devices reads all 3 Chinese input devices with exact WinMM IDs")
    check(#out_l == 2 and out_l[2].name == "耳机 (蓝牙立体声)" and out_l[2].id == 1,
        "enumerate_devices reads all 2 Chinese output devices with exact WinMM IDs")

    -- Resolution & WAVE_MAPPER graceful fallback
    local id_def, _, fb_def = winmm_mod.resolve_device_id(in_l, "")
    check(id_def == winmm_mod.WAVE_MAPPER and not fb_def, "empty device name resolves to WAVE_MAPPER without fallback flag")
    local id_usb, nm_usb, fb_usb = winmm_mod.resolve_device_id(in_l, "耳机麦 (USB 蓝牙耳机)")
    check(id_usb == 1 and nm_usb == "耳机麦 (USB 蓝牙耳机)" and not fb_usb, "exact device name resolves to uDeviceID=1")
    local id_miss, _, fb_miss = winmm_mod.resolve_device_id(in_l, "已拔掉的麦克风")
    check(id_miss == winmm_mod.WAVE_MAPPER and fb_miss == true, "missing saved device gracefully falls back to WAVE_MAPPER")

    -- Driver hot-switch test (mic & speaker) + redetect command
    local events = {}
    local t_now = 100.0
    local drv = winmm_mod.new_driver({
        winmm = mock_mm, ffi = ffi, bit = bit,
        now_fn = function() return t_now end,
        emit_fn = function(ev) events[#events + 1] = ev end,
    })

    drv:handle_cmd({ kind = "cfg", want_mic = true, want_spk = true, in_dev_name = "耳机麦 (USB 蓝牙耳机)", out_dev_name = "耳机 (蓝牙立体声)" }, t_now)
    drv:handle_cmd({ kind = "rx", data = string.rep("\0", 324), idx = 1, burst = 1 }, t_now)
    drv:step(t_now)
    check(opened_in_ids[1] == 1 and drv.active_in_dev == "耳机麦 (USB 蓝牙耳机)" and not drv.in_fallback,
        "WinMM driver opens selected Chinese mic (uDeviceID=1)")
    check(opened_out_ids[1] == 1 and drv.active_out_dev == "耳机 (蓝牙立体声)" and not drv.out_fallback,
        "WinMM driver opens selected Chinese speaker (uDeviceID=1)")

    -- Hot-switch mic to OBS virtual mic (id=2) -> must close old handle and immediately reopen id=2!
    local prev_close_in = close_in_n
    drv:handle_cmd({ kind = "cfg", want_mic = true, want_spk = true, in_dev_name = "OBS 虚拟麦克风", out_dev_name = "耳机 (蓝牙立体声)" }, t_now + 0.1)
    drv:step(t_now + 0.1)
    check(close_in_n == prev_close_in + 1 and opened_in_ids[#opened_in_ids] == 2,
        "Changing in_dev_name hot-closes old mic and reopens new device uDeviceID=2")

    -- Missing saved device on open -> graceful fallback to WAVE_MAPPER!
    drv:handle_cmd({ kind = "cfg", want_mic = true, want_spk = true, in_dev_name = "不存在的耳机麦", out_dev_name = "不存在的音箱" }, t_now + 0.2)
    drv:handle_cmd({ kind = "rx", data = string.rep("\0", 324), idx = 1, burst = 1 }, t_now + 0.2)
    drv:step(t_now + 0.2)
    check(opened_in_ids[#opened_in_ids] == winmm_mod.WAVE_MAPPER and drv.in_fallback == true,
        "Unplugged saved mic gracefully falls back to WAVE_MAPPER")
    check(opened_out_ids[#opened_out_ids] == winmm_mod.WAVE_MAPPER and drv.out_fallback == true,
        "Unplugged saved speaker gracefully falls back to WAVE_MAPPER")

    -- redetect command refreshes live device list and emits "devices" event
    in_names[#in_names + 1] = "新插入的 USB 电容麦"
    events = {}
    drv:handle_cmd({ kind = "redetect" }, t_now + 0.3)
    local saw_devs_ev = false
    for _, ev in ipairs(events) do
        if ev.kind == "devices" and ev.in_devs == 4 and ev.inputs and #ev.inputs == 4 then
            saw_devs_ev = true
        end
    end
    check(saw_devs_ev, "redetect command re-enumerates newly plugged device and emits devices event")
    drv:shutdown()
end

-- ============================================================================
-- 2. voice.lua Public Device API, lobby_prefs Persistence & Status Diagnostics
-- ============================================================================
do
    local pushed_cmds = {}
    local save_calls = 0
    lobby_prefs.data = { voice_in_dev = "", voice_out_dev = "" }
    lobby_prefs.save = function() save_calls = save_calls + 1 end

    voice.supported = true
    voice.backend = "winmm"
    voice.mode = "vad"
    voice.in_devs = 2
    voice.out_devs = 2
    voice.mic_open = true
    voice.spk_open = true
    voice.last_err = nil
    voice.in_dev_list = { { id = 0, name = "板载麦" }, { id = 1, name = "USB 耳麦" } }
    voice.out_dev_list = { { id = 0, name = "板载音箱" }, { id = 1, name = "蓝牙耳机" } }
    voice.voice_in_dev = ""
    voice.voice_out_dev = ""
    voice.in_dev_fallback = false
    voice.out_dev_fallback = false
    voice.ch_cmd = { push = function(_, cmd) pushed_cmds[#pushed_cmds + 1] = cmd end }
    voice.ch_out = { pop = function() return nil end }

    local devs = voice:get_devices()
    check(#devs.inputs == 3 and devs.inputs[1].label == "系统默认" and devs.inputs[3].name == "USB 耳麦",
        "voice:get_devices() includes 系统默认 + enumerated microphones")
    check(#devs.outputs == 3 and devs.outputs[1].label == "系统默认" and devs.outputs[3].name == "蓝牙耳机",
        "voice:get_devices() includes 系统默认 + enumerated speakers")

    -- Persistence via lobby_prefs.data + lobby_prefs.save() (never touching lobby_prefs.lua!)
    voice:set_input_device("USB 耳麦")
    voice:set_output_device("蓝牙耳机")
    check(lobby_prefs.data.voice_in_dev == "USB 耳麦" and lobby_prefs.data.voice_out_dev == "蓝牙耳机",
        "set_input_device / set_output_device persist chosen names into lobby_prefs.data")
    check(save_calls == 2, "set_input_device / set_output_device invoke lobby_prefs.save() (" .. tostring(save_calls) .. ")")

    -- Cycle device wraps cleanly
    local n1, l1 = voice:cycle_input_device()
    check(n1 == "" and l1 == "系统默认", "cycle_input_device wraps from last device back to 系统默认")
    local n2, l2 = voice:cycle_input_device()
    check(n2 == "板载麦" and l2 == "板载麦", "cycle_input_device advances to first hardware mic")

    -- Redetect pushes redetect cmd to WinMM worker thread
    pushed_cmds = {}
    voice:redetect_devices()
    check(#pushed_cmds == 1 and pushed_cmds[1].kind == "redetect",
        "voice:redetect_devices() pushes redetect command to WinMM thread")

    -- Status diagnostics cover all required states
    voice.last_err, voice.in_devs, voice.mic_open, voice.mode, voice.backend = nil, 2, true, "vad", "winmm"
    check(voice:get_status_detail().code == "ok" and voice:get_status_detail().label == "正常",
        "get_status_detail reports 正常 when healthy")

    voice.in_devs, voice.last_err = 0, "no_mic"
    check(voice:get_status_detail().code == "no_mic" and voice:get_status_detail().label == "未检测到麦克风",
        "get_status_detail reports 未检测到麦克风 when no mic")

    voice.in_devs, voice.last_err = 1, "mic_start_failed_or_permission_denied"
    check(voice:get_status_detail().code == "permission_denied" and voice:get_status_detail().label == "权限被拒",
        "get_status_detail reports 权限被拒 on permission failure")

    voice.in_devs, voice.last_err = 1, "waveInOpen_4"
    check(voice:get_status_detail().code == "device_busy" and voice:get_status_detail().label == "设备被占用",
        "get_status_detail reports 设备被占用 on MMSYSERR_ALLOCATED(4)")

    voice.last_err, voice.backend = nil, "love_audio"
    check(voice:get_status_detail().code == "android_default" and voice:get_status_detail().label == "安卓系统默认",
        "get_status_detail reports 安卓系统默认 on Android backend")

    voice.backend = "winmm"
    voice:set_vad_threshold(0.05)
    local bp, ep = voice:get_vad_meter_pos()
    check(math.abs(bp - 0.25) < 1e-6 and ep >= bp,
        "set_vad_threshold(0.05) maps accurately to 0.25 on local_level meter (got " .. tostring(bp) .. ")")

    lobby_prefs.save = nil
end

-- ============================================================================
-- 3. Battle Popover & Lobby Voice Modal: VAD Tick Line, Device Switch & Diag UI
-- ============================================================================
do
    local font_map = { title = mock_font, hero = mock_font, small_bold = mock_font, small = mock_font, tiny_bold = mock_font, tiny = mock_font }
    voice.supported, voice.backend, voice.mode = true, "winmm", "vad"
    voice.in_devs, voice.out_devs, voice.last_err = 2, 2, nil
    voice.in_dev_list = { { id = 0, name = "麦A" }, { id = 1, name = "麦B" } }
    voice.out_dev_list = { { id = 0, name = "音箱A" }, { id = 1, name = "耳机B" } }
    voice.voice_in_dev, voice.voice_out_dev = "", ""
    voice:set_vad_threshold(0.04) -- meter pos = 0.20

    -- 3a. Battle popover rendering & action hook
    drawn_lines, drawn_texts = {}, {}
    local pop_btns = {}
    local last_toast = nil
    local orig_calls = 0
    local mock_ov = {
        on_action = function() orig_calls = orig_calls + 1 end,
        show_toast = function(_, msg) last_toast = msg end,
    }
    overlay_widgets.draw_voice_popover(mock_ov, love.graphics, ui.THEME, font_map, {
        mp_voice_mode = "vad", mp_voice_local_lvl = 0.35, mp_voice_mic_gain = 1.0, mp_voice_peer_vol = 1.0,
    }, 960, 200, 7, 640, 42, 520, 0, false, function(id, label, bx, by, bw, bh, style, extra)
        pop_btns[id] = { id = id, label = label, x = bx, y = by, w = bw, h = bh, extra = extra }
    end)

    check(pop_btns.mp_voice_in_dev ~= nil and pop_btns.mp_voice_out_dev ~= nil and pop_btns.mp_voice_redetect ~= nil,
        "overlay_widgets battle popover renders 切麦/切扬声器/重检 buttons")
    check(pop_btns.mp_voice_vad_set ~= nil, "overlay_widgets battle popover exposes click-to-tune VAD hitbox in VAD mode")
    local saw_vad_vert_line = false
    for _, ln in ipairs(drawn_lines) do
        if ln.x1 == ln.x2 and math.abs(ln.y2 - ln.y1) >= 10 then saw_vad_vert_line = true end
    end
    check(saw_vad_vert_line, "overlay_widgets draws vertical VAD threshold tick line on volume meter")

    -- Test wrapped on_action hook dispatches device switches & delegates unrelated actions
    mock_ov.on_action("mp_voice_in_dev")
    check(voice.voice_in_dev == "麦A" and last_toast and last_toast:find("麦A", 1, true) ~= nil,
        "battle popover mp_voice_in_dev switches mic and shows Chinese toast")
    mock_ov.on_action("mp_voice_out_dev")
    check(voice.voice_out_dev == "音箱A" and last_toast and last_toast:find("音箱A", 1, true) ~= nil,
        "battle popover mp_voice_out_dev switches speaker and shows Chinese toast")
    mock_ov.on_action("mp_pause")
    check(orig_calls == 1, "battle popover action hook transparently forwards unrelated HUD actions")

    -- 3b. Lobby voice modal rendering + BTN_HANDLERS auto-registration via lobby_draw_server
    drawn_lines, drawn_texts = {}, {}
    local mod_btns = {}
    voice.last_err = "waveInOpen_4" -- simulate device busy so error text renders clearly
    local mock_lobby = { voice = voice, overlay = mock_ov, save_prefs = function() end }
    lobby_modals.draw_voice({
        lobby = mock_lobby, G = love.graphics, T = ui.THEME,
        cx = 20, cw = 740, py = 14, ph = 458, font_map = font_map,
        add_btn = function(id, label, bx, by, bw, bh, style, extra)
            mod_btns[id] = { id = id, label = label, extra = extra }
        end,
    })
    check(mod_btns.voice_cycle_in_dev ~= nil and mod_btns.voice_cycle_out_dev ~= nil and mod_btns.voice_redetect_devs ~= nil,
        "lobby voice modal renders 切换麦/切扬声器/重检设备 buttons")
    check(mod_btns.voice_vad_set ~= nil and mod_btns.voice_toggle_echo ~= nil,
        "lobby voice modal renders VAD click-tune hitbox and 防回声 toggle")
    local saw_busy_text = false
    for _, t in ipairs(drawn_texts) do
        if t:find("设备被占用", 1, true) then saw_busy_text = true end
    end
    check(saw_busy_text, "lobby voice modal displays clear Chinese diagnostic reason (设备被占用)")
    local saw_modal_vad_line = false
    for _, ln in ipairs(drawn_lines) do
        if ln.x1 == ln.x2 and math.abs(ln.y2 - ln.y1) >= 14 then saw_modal_vad_line = true end
    end
    check(saw_modal_vad_line, "lobby voice modal draws vertical VAD threshold tick line on volume meter")
    check(type(lobby_server.BTN_HANDLERS.voice_cycle_in_dev) == "function"
        and type(lobby_server.BTN_HANDLERS.voice_cycle_out_dev) == "function"
        and type(lobby_server.BTN_HANDLERS.voice_redetect_devs) == "function",
        "lobby_draw_server.BTN_HANDLERS merges voice modal handlers for lobby_input auto-dispatch")
end

-- ============================================================================
-- 4. Local Server Early-Exit Diagnostics (server_host.lua + lobby_draw_server.lua)
-- ============================================================================
do
    local d_port = server_host.diagnose_exit_log(
        "2026/12/02 [KR-MP SERVER] Failed to listen on :17780: listen tcp :17780: bind: Only one usage of each socket address (WSAEADDRINUSE)", 1, 17780)
    check(d_port.kind == "port_in_use" and d_port.title:find("17780", 1, true) ~= nil,
        "diagnose_exit_log classifies WSAEADDRINUSE as port_in_use")

    local d_perm = server_host.diagnose_exit_log(
        "Failed to listen on :17780: bind: permission denied", 1, 17780)
    check(d_perm.kind == "permission_denied", "diagnose_exit_log classifies permission denied")

    local d_av = server_host.diagnose_exit_log("", 0xC0000022, 17780)
    check(d_av.kind == "av_blocked", "diagnose_exit_log classifies empty-log 0xC0000022 as av_blocked")

    local d_corrupt = server_host.diagnose_exit_log("binary_corrupt", 193, 17780)
    check(d_corrupt.kind == "binary_corrupt", "diagnose_exit_log classifies bad image / corrupt binary")

    -- Simulate <3s early exit captured in poll_managed_proc() from redirected log file
    local tmp_log = "kr_mp_test_srv_diag.log"
    local wf = assert(io.open(tmp_log, "wb"))
    wf:write("2026/12/02 [KR-MP SERVER] Failed to listen on :17780: bind: address already in use\n")
    wf:close()

    local orig_k32, orig_ffi = server_host._k32, server_host._ffi
    local srv_toast = nil
    server_host.overlay = { show_toast = function(_, m) srv_toast = m end }
    server_host._ffi = ffi or { new = function() return { [0] = 1 } end }
    server_host._k32 = {
        GetExitCodeProcess = function(_, out_code) out_code[0] = 1; return 1 end,
        CloseHandle = function() return 1 end,
    }
    fake_clock = 500.0
    server_host.managed_proc = { hProcess = {}, pid = 1234, port = 17780, started_at = 499.6, log_path = tmp_log }
    server_host.auto_connect_at = 500.1
    server_host.running = true
    server_host:clear_start_diag()

    local alive = server_host:poll_managed_proc()
    os.remove(tmp_log)
    server_host._k32, server_host._ffi = orig_k32, orig_ffi

    check(alive == false and server_host.running == false and server_host.auto_connect_at == nil,
        "poll_managed_proc cancels auto-connect on <3s early exit")
    check(server_host.last_start_diag ~= nil and server_host.last_start_diag.kind == "port_in_use",
        "poll_managed_proc reads redirected log tail and sets port_in_use diagnosis")
    check(type(srv_toast) == "string" and srv_toast:find("端口 17780", 1, true) ~= nil,
        "poll_managed_proc displays clear Chinese early-exit toast")

    -- Verify lobby_draw_server displays early-exit diagnosis & recovery buttons
    drawn_texts = {}
    local srv_btns = {}
    local font_map = { title = mock_font, hero = mock_font, small_bold = mock_font, small = mock_font, tiny_bold = mock_font, tiny = mock_font }
    lobby_server.draw({
        lobby = { server_host = server_host, sakura = nil, privacy_mask = false },
        G = love.graphics, T = ui.THEME, cx = 20, cw = 740, py = 14, ph = 458, font_map = font_map,
        add_btn = function(id, label) srv_btns[id] = label end,
    })
    local saw_diag_ui = false
    for _, t in ipairs(drawn_texts) do
        if t:find("启动秒退诊断", 1, true) and t:find("17780", 1, true) then saw_diag_ui = true end
    end
    check(saw_diag_ui and srv_btns.srv_restart_clean ~= nil,
        "lobby_draw_server displays prominent Chinese diagnosis and srv_restart_clean recovery button")
    server_host:clear_start_diag()
end

-- ============================================================================
-- 5. Linux Deploy Script Hardening & Static Hygiene Gate (<= 950 lines, no U+2713)
-- ============================================================================
do
    local sh_raw = assert(io.open("tools/deploy_server.sh", "rb")):read("*a")
    check(sh_raw:sub(1, 3) ~= "\239\187\191", "tools/deploy_server.sh has no UTF-8 BOM")
    check(sh_raw:find("\r\n", 1, true) == nil, "tools/deploy_server.sh uses clean Unix LF line endings")
    check(sh_raw:find("\226\156\147", 1, true) == nil, "tools/deploy_server.sh contains zero U+2713 checkmarks")
    check(sh_raw:find("NoNewPrivileges=true", 1, true) ~= nil
        and sh_raw:find("ProtectSystem=strict", 1, true) ~= nil
        and sh_raw:find("User=${SERVICE_USER}", 1, true) ~= nil
        and sh_raw:find("ReadWritePaths=${STATE_DIR}", 1, true) ~= nil,
        "tools/deploy_server.sh configures non-root user and strict systemd sandbox directives")
    check(sh_raw:find("aarch64|arm64", 1, true) ~= nil and sh_raw:find("go build", 1, true) ~= nil,
        "tools/deploy_server.sh detects ARM64 and prints clear source-build instructions")
    check(sh_raw:find("fail-closed", 1, true) ~= nil, "tools/deploy_server.sh enforces fail-closed SHA-256 verification")

    local touched_lua = {
        "client/kr_mp/server_host.lua",
        "client/kr_mp/lobby_draw_server.lua",
        "client/kr_mp/voice.lua",
        "client/kr_mp/voice_winmm.lua",
        "client/kr_mp/overlay_widgets.lua",
        "client/kr_mp/lobby_draw_modals.lua",
    }
    for _, path in ipairs(touched_lua) do
        local raw = assert(io.open(path, "rb")):read("*a")
        check(raw:sub(1, 3) ~= "\239\187\191", path .. " has no UTF-8 BOM")
        check(raw:find("\226\156\147", 1, true) == nil, path .. " contains zero U+2713 checkmarks")
        local lines = 0
        for _ in raw:gmatch("\n") do lines = lines + 1 end
        check(lines <= 950, path .. " <= 950 lines (got " .. tostring(lines) .. ")")
    end
end

print(string.format("VERIFY_P2_VOICE_DEVICES_AND_SERVER: PASS=%d FAIL=%d", pass_count, fail_count))
assert(fail_count == 0, "verify_p2_voice_devices_and_server had " .. tostring(fail_count) .. " failures")
