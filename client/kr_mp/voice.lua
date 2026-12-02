-- KR-MP Built-in Real-Time Voice Chat Engine (Zero-Dependency LuaJIT FFI WinMM + Android LÖVE Audio)
-- Features:
--   - 16kHz Mono 16-bit PCM outside 60Hz deterministic game loop (0ms sim / PRNG impact)
--   - Self-contained 40ms IMA-ADPCM frames (324 bytes binary, 432 chars Base64; 100% v2.5.13 compatible)
--   - 100Hz HPF + VAD-gated AGC + 0.75-knee soft limiter + 6kHz decode LPF (kr_mp.voice_codec / voice_dsp)
--   - RFC 3550 adaptive jitter buffer (2..8 frames) + lightweight PLC + 4ms crossfade + Android 8-slot SoundData pool
--   - Pre-gain adaptive noise-floor VAD + 1-frame pre-roll + far-end echo suppression + 7-tap FIR resampler
local proto = require("kr_mp.proto")
local dsp = require("kr_mp.voice_dsp")
local codec = require("kr_mp.voice_codec")
local winmm_worker = require("kr_mp.voice_winmm")

local LA_FRAME_SAMPLES = codec.FRAME_SAMPLES
local LA_SD_POOL_SIZE = 8
local LA_MIC_WATCHDOG_SEC = 2.0
local LA_SPK_WATCHDOG_SEC = 1.5

local voice = {
    boot = nil, transport = nil,
    supported = false, backend = nil, disabled_for_test = false,
    thread = nil, ch_cmd = nil, ch_out = nil,

    -- Android / LÖVE 11+ native audio state (main-thread non-blocking, zero per-frame allocations)
    _rec_dev = nil, _qsrc = nil, _rec_rate = 16000, _rec_ch = 1,
    _rec_retry_at = 0, _rec_last_data_ts = 0, _rec_perm_warned = false,
    _la_ring = nil, _la_frame = nil, _la_resamp = nil,
    _la_enc_state = nil, _la_dec_state = nil, _la_tx_gate = nil, _la_jb = nil,
    _sd_pool = nil, _sd_pool_idx = 0, _la_spk_full_since = 0,

    -- User settings (persisted in kr_mp_prefs.json)
    mode = "ptt",          -- "ptt" (按V说话 / 安卓按住讲) | "vad" (自由麦) | "mute" (闭麦)
    mic_gain = 1.0,        -- 0.4 .. 2.0
    peer_muted = false,
    peer_volume = 1.0,     -- 0.0 .. 1.8
    indicator_style = "compact", -- "compact" (极简微标) | "off" (关闭) | "card" (醒目大卡)
    vad_threshold = 0.018, -- pre-gain normalized RMS base threshold for free-mic VAD
    eff_vad_threshold = 0.018, -- live effective VAD threshold (with adaptive noise floor)
    echo_suppress = true,  -- far-end playback energy-aware half-duplex echo suppression
    self_test = false,
    voice_in_dev = "",     -- persisted input device name ("" = system default / WAVE_MAPPER)
    voice_out_dev = "",    -- persisted output device name ("" = system default / WAVE_MAPPER)

    -- Live runtime status
    _tx_pack_frames = {}, _tx_pack_lvl = 0, _tx_pack_ts = 0,
    active_room = false, peer_connected = false, online_server_ok = true,
    ptt_held = false, touch_ptt_held = false,
    in_devs = 0, out_devs = 0, mic_open = false, spk_open = false, last_err = nil,
    in_dev_list = {}, out_dev_list = {},
    active_in_dev = "", active_out_dev = "",
    in_dev_fallback = false, out_dev_fallback = false,
    _prefs_synced = false, _saving_prefs = false,

    -- Live visual telemetry for Lobby & Livestream Battle Overlay (never touches sim!)
    local_level = 0, local_talking = false, local_talk_until = 0,
    peer_level = 0, peer_talking = false, peer_talk_until = 0,
    tx_count = 0, rx_count = 0, _last_cfg_sig = nil,
}

local b64_encode, b64_decode = codec.b64_encode, codec.b64_decode
voice._b64_encode, voice._b64_decode = b64_encode, b64_decode

local function get_now()
    return (love and love.timer and love.timer.getTime) and love.timer.getTime() or os.clock()
end

local function ensure_la_dsp(self)
    if not self._la_ring then self._la_ring = dsp.new_pcm_ring(LA_FRAME_SAMPLES * 6) end
    if not self._la_frame then
        local f = {}
        for i = 1, LA_FRAME_SAMPLES do f[i] = 0 end
        self._la_frame = f
    end
    if not self._la_resamp then self._la_resamp = dsp.new_resampler(self._rec_rate or 16000) end
    if not self._la_enc_state then self._la_enc_state = { hp_x = 0.0, hp_y = 0.0, step_idx = 0 } end
    if not self._la_dec_state then self._la_dec_state = codec.new_dec_state() end
    if not self._la_tx_gate then
        self._la_tx_gate = dsp.new_tx_gate({
            is_android = proto.is_android(),
            vad_threshold = self.vad_threshold,
            echo_suppress = self.echo_suppress,
        })
    end
    if not self._la_jb then self._la_jb = dsp.new_jitter_buffer() end
end

local function la_acquire_sd(self)
    local pool = self._sd_pool
    if not pool or #pool == 0 then return nil end
    self._sd_pool_idx = (self._sd_pool_idx % #pool) + 1
    return pool[self._sd_pool_idx]
end

local function la_close_mic(self)
    if self._rec_dev then
        pcall(self._rec_dev.stop, self._rec_dev)
        self._rec_dev = nil
    end
    if self._la_ring then self._la_ring:clear() end
    if self._la_tx_gate then self._la_tx_gate:reset() end
    self.mic_open = false
end

local function la_close_spk(self)
    if self._qsrc then
        pcall(self._qsrc.stop, self._qsrc)
        if self._qsrc.release then pcall(self._qsrc.release, self._qsrc) end
        self._qsrc = nil
    end
    if self._sd_pool then
        for i = 1, #self._sd_pool do
            local sd = self._sd_pool[i]
            if sd and sd.release then pcall(sd.release, sd) end
        end
        self._sd_pool, self._sd_pool_idx = nil, 0
    end
    if self._la_jb then self._la_jb:reset() end
    if self._la_dec_state then codec.reset_dec_state(self._la_dec_state) end
    self._la_spk_full_since, self.spk_open = 0, false
end

local function la_open_spk(self)
    ensure_la_dsp(self)
    if self._qsrc and self._sd_pool then return true end
    if not love or not love.audio or not love.audio.newQueueableSource
        or not love.sound or not love.sound.newSoundData then
        return false
    end
    if not self._qsrc then
        local ok, qs = pcall(love.audio.newQueueableSource, codec.SAMPLE_RATE, 16, 1, LA_SD_POOL_SIZE)
        if not ok or not qs then
            self.last_err = "qsrc_failed:" .. tostring(qs)
            return false
        end
        self._qsrc = qs
    end
    if not self._sd_pool then
        local pool = {}
        for i = 1, LA_SD_POOL_SIZE do
            local ok_sd, sd = pcall(love.sound.newSoundData, LA_FRAME_SAMPLES, codec.SAMPLE_RATE, 16, 1)
            if ok_sd and sd then pool[#pool + 1] = sd end
        end
        if #pool == 0 then
            la_close_spk(self)
            self.last_err = "sd_pool_alloc_failed"
            return false
        end
        self._sd_pool, self._sd_pool_idx = pool, 0
    end
    self.spk_open, self.out_devs, self._la_spk_full_since = true, 1, 0
    return true
end

local function sanitize_dev_name(v)
    if type(v) ~= "string" then return "" end
    return (v:gsub("[%z\1-\31]", ""):gsub("^%s+", ""):gsub("%s+$", "")):sub(1, 160)
end

local function get_lobby_prefs()
    local ok, lp = pcall(require, "kr_mp.lobby_prefs")
    return (ok and type(lp) == "table") and lp or nil
end

local function read_persisted_devices(self)
    local lp = get_lobby_prefs()
    if not lp then return end
    local d = type(lp.data) == "table" and lp.data or nil
    local in_v = (type(lp.get_pref) == "function") and lp.get_pref("voice_in_dev", "") or (d and d.voice_in_dev or "")
    local out_v = (type(lp.get_pref) == "function") and lp.get_pref("voice_out_dev", "") or (d and d.voice_out_dev or "")
    local ci, co = sanitize_dev_name(in_v), sanitize_dev_name(out_v)
    if ci ~= self.voice_in_dev or co ~= self.voice_out_dev then
        self.voice_in_dev, self.voice_out_dev = ci, co
        self._last_cfg_sig = nil
    end
end

local function persist_devices(self)
    if self._saving_prefs then return end
    local lp = get_lobby_prefs()
    if not lp then return end
    self._saving_prefs = true
    if type(lp.data) ~= "table" then lp.data = {} end
    lp.data.voice_in_dev = self.voice_in_dev or ""
    lp.data.voice_out_dev = self.voice_out_dev or ""
    if type(lp.save) == "function" then
        pcall(lp.save)
    elseif self.boot and self.boot.lobby and type(self.boot.lobby.save_prefs) == "function" then
        pcall(self.boot.lobby.save_prefs, self.boot.lobby)
    elseif lp._last_lobby and type(lp.save_prefs) == "function" then
        pcall(lp.save_prefs, lp._last_lobby)
    end
    self._saving_prefs = false
end

local function scan_love_recording_devices(self)
    if not love or not love.audio or not love.audio.getRecordingDevices then
        self.in_devs, self.in_dev_list = 0, {}
        return {}
    end
    local ok_d, devs = pcall(love.audio.getRecordingDevices)
    if not ok_d or type(devs) ~= "table" then
        self.in_devs, self.in_dev_list = 0, {}
        return {}
    end
    local list = {}
    for i = 1, #devs do
        local dv = devs[i]
        local ok_n, nm = dv and dv.getName and pcall(dv.getName, dv) or false, nil
        local clean = sanitize_dev_name((ok_n and type(nm) == "string") and nm or "")
        if #clean == 0 then clean = "系统麦克风 #" .. tostring(i) end
        list[#list + 1] = { id = i - 1, name = clean }
    end
    self.in_devs, self.in_dev_list = #devs, list
    return devs
end

local function la_open_mic(self, now)
    ensure_la_dsp(self)
    if self._rec_dev then
        local ok_r, rec = pcall(self._rec_dev.isRecording, self._rec_dev)
        if ok_r and rec then return true end
        la_close_mic(self)
    end
    if now < (self._rec_retry_at or 0) then return false end
    self._rec_retry_at = now + 2.5
    local devs = scan_love_recording_devices(self)
    if #devs == 0 then
        self.last_err, self.active_in_dev, self.in_dev_fallback = "no_recording_devices", "", false
        return false
    end
    local want = sanitize_dev_name(self.voice_in_dev)
    local dev, active_name, fell_back = devs[1], "", false
    if #want > 0 then
        local found = nil
        for i = 1, #self.in_dev_list do
            if self.in_dev_list[i].name == want then found = i; break end
        end
        if found and devs[found] then
            dev, active_name, fell_back = devs[found], want, false
        else
            dev, active_name, fell_back = devs[1], "", true
        end
    end
    local started = false
    for _, cfg in ipairs({ { 3200, 16000 }, { 8192, 48000 }, { 8192, 44100 } }) do
        local ok_s, res = pcall(dev.start, dev, cfg[1], cfg[2], 16, 1)
        if ok_s and res then started = true; break end
    end
    if not started then
        self.last_err = "mic_start_failed_or_permission_denied"
        if not self._rec_perm_warned then
            self._rec_perm_warned = true
            self:log("Android RecordingDevice:start failed (check Android Microphone permission)")
        end
        return false
    end
    self._rec_dev = dev
    self._rec_rate = (dev.getSampleRate and dev:getSampleRate()) or 16000
    self._rec_ch = (dev.getChannelCount and dev:getChannelCount()) or 1
    self._la_ring:clear()
    self._la_resamp:reset(self._rec_rate)
    self._la_enc_state.hp_x, self._la_enc_state.hp_y, self._la_enc_state.step_idx = 0.0, 0.0, 0
    self._la_tx_gate:reset()
    self._rec_last_data_ts, self.mic_open, self.last_err = now, true, nil
    self.active_in_dev, self.in_dev_fallback = active_name, fell_back
    self:log("LÖVE Audio mic opened: rate=%d ch=%d devs=%d", self._rec_rate, self._rec_ch, self.in_devs)
    return true
end

local function la_step_playback(self, now)
    if not self._qsrc or not self._sd_pool or not self._la_jb then return end
    local ok_free, free_n = pcall(self._qsrc.getFreeBufferCount, self._qsrc)
    if not ok_free or type(free_n) ~= "number" then return end

    local active_hw = math.max(0, LA_SD_POOL_SIZE - free_n)
    if free_n <= 0 then
        if self._la_spk_full_since <= 0 then
            self._la_spk_full_since = now
        elseif (now - self._la_spk_full_since) >= LA_SPK_WATCHDOG_SEC then
            self:log("LÖVE Audio 扬声器 1.5 秒无缓冲释放（疑似耳机切换），正在自动重建播放设备...")
            la_close_spk(self)
            la_open_spk(self)
        end
        return
    end
    self._la_spk_full_since = 0

    local jb = self._la_jb
    while active_hw < 2 and free_n > 0 do
        local act, data, a3, a4 = jb:pop_frame(now, active_hw == 0)
        if act == "idle" then break end
        local sd = la_acquire_sd(self)
        if not sd then break end

        local ns, play_rms = 0, 0.0
        if act == "frame" then
            ns, play_rms = codec.decode_to_sounddata(data, self.peer_volume or 1.0, sd, self._la_dec_state, jb, a3, a4)
        elseif act == "plc" then
            ns, play_rms = codec.write_norm_to_sounddata(data, sd, LA_FRAME_SAMPLES), (a3 or 0.0)
        end
        if ns > 0 then
            if self._la_tx_gate then self._la_tx_gate:notify_far_end(play_rms) end
            pcall(self._qsrc.queue, self._qsrc, sd)
            if self._qsrc.isPlaying and not self._qsrc:isPlaying() then
                pcall(self._qsrc.play, self._qsrc)
            end
            free_n, active_hw = free_n - 1, active_hw + 1
        end
        if act == "plc" then break end
    end
end

function voice:log(fmt, ...)
    if self.boot and self.boot.log then self.boot:log("[VOICE] " .. fmt, ...) end
end

function voice:set_touch_ptt(down) self.touch_ptt_held = (down == true) end

function voice:set_echo_suppress(enabled)
    self.echo_suppress = (enabled == true)
    if self._la_tx_gate then self._la_tx_gate:set_config({ echo_suppress = self.echo_suppress }) end
    self._last_cfg_sig = nil
    return self.echo_suppress
end

function voice:toggle_echo_suppress() return self:set_echo_suppress(not self.echo_suppress) end

function voice:set_vad_threshold(val)
    local v = math.max(0.006, math.min(0.16, tonumber(val) or 0.018))
    self.vad_threshold = math.floor(v * 1000 + 0.5) / 1000
    if (self.eff_vad_threshold or 0) < self.vad_threshold then self.eff_vad_threshold = self.vad_threshold end
    if self._la_tx_gate then self._la_tx_gate:set_config({ vad_threshold = self.vad_threshold }) end
    self._last_cfg_sig = nil
    return self.vad_threshold
end

function voice:get_vad_meter_pos()
    local base_p = math.max(0.02, math.min(0.98, (tonumber(self.vad_threshold) or 0.018) * 5.0))
    local eff_t = tonumber(self.eff_vad_threshold) or tonumber(self.vad_threshold) or 0.018
    local eff_p = math.max(base_p, math.min(0.98, eff_t * 5.0))
    return base_p, eff_p
end

local function build_dev_entries(raw_list)
    local out = { { id = -1, name = "", label = "系统默认" } }
    for _, d in ipairs(raw_list or {}) do out[#out + 1] = { id = d.id, name = d.name, label = d.name } end
    return out
end

function voice:get_devices()
    if self.backend == "love_audio" and #(self.in_dev_list or {}) == 0 then scan_love_recording_devices(self) end
    local inputs, outputs = build_dev_entries(self.in_dev_list), build_dev_entries(self.out_dev_list)
    return {
        inputs = inputs, outputs = outputs,
        selected_in = self.voice_in_dev or "", selected_out = self.voice_out_dev or "",
        active_in = self.active_in_dev or "", active_out = self.active_out_dev or "",
        in_fallback = (self.in_dev_fallback == true), out_fallback = (self.out_dev_fallback == true),
        in_count = self.in_devs or (#inputs - 1), out_count = self.out_devs or (#outputs - 1),
        backend = self.backend,
    }
end

function voice:set_input_device(name, opts)
    local clean = sanitize_dev_name(name)
    local changed = (clean ~= (self.voice_in_dev or ""))
    self.voice_in_dev, self.in_dev_fallback, self._prefs_synced, self._last_cfg_sig = clean, false, true, nil
    if changed and self.backend == "love_audio" then la_close_mic(self); self._rec_retry_at = 0 end
    if not (opts and opts.no_save) then persist_devices(self) end
    return clean
end

function voice:set_output_device(name, opts)
    local clean = sanitize_dev_name(name)
    self.voice_out_dev, self.out_dev_fallback, self._prefs_synced, self._last_cfg_sig = clean, false, true, nil
    if not (opts and opts.no_save) then persist_devices(self) end
    return clean
end

function voice:set_in_dev(name) return self:set_input_device(name, { no_save = true }) end
function voice:set_out_dev(name) return self:set_output_device(name, { no_save = true }) end

local function pick_next_dev(list, cur)
    local idx = 1
    for i = 1, #list do if list[i].name == cur then idx = i; break end end
    return list[(idx % #list) + 1] or list[1]
end

function voice:cycle_input_device()
    local nxt = pick_next_dev(self:get_devices().inputs, self.voice_in_dev or "")
    self:set_input_device(nxt.name)
    return nxt.name, nxt.label
end

function voice:cycle_output_device()
    local nxt = pick_next_dev(self:get_devices().outputs, self.voice_out_dev or "")
    self:set_output_device(nxt.name)
    return nxt.name, nxt.label
end

function voice:redetect_devices()
    self.last_err, self._logged_dev_err, self._last_cfg_sig = nil, nil, nil
    if self.backend == "winmm" and self.ch_cmd then
        self.ch_cmd:push({ kind = "redetect" })
    elseif self.backend == "love_audio" then
        la_close_mic(self)
        self._rec_retry_at, self._rec_perm_warned = 0, false
        scan_love_recording_devices(self)
    end
    return self:get_devices()
end

function voice:get_status_detail()
    if not self.supported then
        return { code = "unsupported", label = "不可用", hint = "当前环境未检测到可用语音接口", severity = "error" }
    end
    if self.mode == "mute" then
        return { code = "muted", label = "已闭麦", hint = "当前已闭麦（仍可收听队友声音）", severity = "info" }
    end
    local err = tostring(self.last_err or "")
    local low = err:lower()
    if low:find("permission", 1, true) or low:find("denied", 1, true)
        or (err == "waveInOpen_1" and (self.in_devs or 0) > 0) then
        local h = proto.is_android()
            and "麦克风权限被拒，请在系统应用权限中开启后点「重检」"
            or "疑似被 Windows 麦克风隐私权限拦截，请开启权限或切换麦后点「重检」"
        return { code = "permission_denied", label = "权限被拒", hint = h, severity = "error" }
    end
    if low:find("allocated", 1, true) or low:find("busy", 1, true)
        or err == "waveInOpen_4" or err == "waveOutOpen_4" then
        return { code = "device_busy", label = "设备被占用", hint = "音频设备正被其他程序独占，请切换设备或关闭独占模式后点「重检」", severity = "error" }
    end
    if (self.in_devs or 0) <= 0 or err == "no_mic" or err == "no_recording_devices" then
        return { code = "no_mic", label = "未检测到麦克风", hint = "未发现可用麦克风（可继续听队友），插好耳麦后点「重检」", severity = "warn" }
    end
    if err == "no_spk" or err:find("waveOut", 1, true) or err == "spk_watchdog_timeout" then
        return { code = "no_spk", label = "扬声器异常", hint = "输出设备未就绪或已断开，请检查耳机并点「重检」", severity = "warn" }
    end
    if #err > 0 then
        return { code = "device_error", label = "设备重连中", hint = "音频设备波动(" .. err .. ")，正在自动恢复或点「重检」", severity = "warn" }
    end
    if self.in_dev_fallback or self.out_dev_fallback then
        return { code = "fallback_default", label = "已回退默认设备", hint = "上次保存的设备未找到，已自动回退系统默认设备", severity = "info" }
    end
    if self.backend == "love_audio" then
        return { code = "android_default", label = "安卓系统默认", hint = self.mic_open and "安卓系统默认麦收音正常 √" or "安卓系统默认设备就绪 √", severity = "ok" }
    end
    return { code = "ok", label = "正常", hint = self.mic_open and "麦克风与扬声器工作正常 √" or "音频设备已就绪 √", severity = "ok" }
end

function voice:init(boot, transport)
    self.boot, self.transport = boot, transport
    if proto.is_android() then self.mode = "vad" end
    read_persisted_devices(self)

    if os.getenv("KR_MP_AUTO_COOP") or os.getenv("KR_MP_AUTO_M2") or os.getenv("KR_MP_AUTO_SAKURA") or os.getenv("KR_MP_SMOKE_TEST") == "1" then
        self.disabled_for_test, self.supported = true, false
        return
    end

    -- Backend 1: Windows WinMM isolated thread (zero-latency PC desktop)
    local ok_ffi, ffi = pcall(require, "ffi")
    if ok_ffi and ffi and ffi.os == "Windows"
        and love and love.thread and love.thread.newThread and love.thread.getChannel then
        self.ch_cmd = love.thread.getChannel("kr_mp_voice_cmd")
        self.ch_out = love.thread.getChannel("kr_mp_voice_out")
        self.ch_cmd:clear()
        self.ch_out:clear()

        local ok_th, th = pcall(love.thread.newThread, winmm_worker.WORKER_CODE)
        if ok_th and th then
            self.thread, self.backend, self.supported = th, "winmm", true
            th:start("kr_mp_voice_cmd", "kr_mp_voice_out", package.path)
            self:log("Voice chat worker thread started (WinMM 16kHz IMA-ADPCM + VoIP DSP, mode=%s)", tostring(self.mode))
            return
        end
        self:log("Failed to spawn WinMM audio thread: %s", tostring(th))
    end

    -- Backend 2: Cross-platform LÖVE 11/12 native audio (Android Oboe/OpenAL)
    if love and love.audio and love.audio.newQueueableSource and love.sound and love.sound.newSoundData then
        self.backend, self.supported = "love_audio", true
        ensure_la_dsp(self)
        local ok_d = scan_love_recording_devices(self)
        self.out_devs = 1
        self:log("Voice chat initialized (LÖVE Audio 16kHz IMA-ADPCM + VoIP DSP, mic_devs=%d, mode=%s)",
            #ok_d, tostring(self.mode))
        return
    end

    self.supported = false
end

function voice:shutdown()
    if self.backend == "love_audio" then
        la_close_mic(self)
        la_close_spk(self)
        return
    end
    if self.ch_cmd then self.ch_cmd:push({ kind = "quit" }) end
    if self.thread and self.thread.wait then pcall(self.thread.wait, self.thread) end
    self.thread, self.mic_open, self.spk_open = nil, false, false
end

function voice:set_mode(new_mode)
    if new_mode ~= "ptt" and new_mode ~= "vad" and new_mode ~= "mute" then new_mode = "ptt" end
    self.mode = new_mode
    if new_mode == "mute" then self.local_talking, self.local_level, self.self_test = false, 0, false end
    self._last_cfg_sig = nil
    return self.mode
end

function voice:cycle_mode()
    return self:set_mode((self.mode == "ptt") and "vad" or ((self.mode == "vad") and "mute" or "ptt"))
end

function voice:toggle_mute()
    if self.mode == "mute" then return self:set_mode(self._prev_unmuted_mode or "ptt") end
    self._prev_unmuted_mode = self.mode
    return self:set_mode("mute")
end

function voice:toggle_peer_mute()
    self.peer_muted = not self.peer_muted
    if self.peer_muted then self.peer_talking, self.peer_level = false, 0
    elseif (self.peer_volume or 0) <= 0.01 then self.peer_volume = 1.0 end
    self._last_cfg_sig = nil
    return self.peer_muted
end

function voice:set_mic_gain(val)
    local v = math.max(0.4, math.min(2.0, tonumber(val) or 1.0))
    self.mic_gain, self._last_cfg_sig = math.floor(v * 20 + 0.5) / 20, nil
    return self.mic_gain
end

function voice:step_mic_gain(delta) return self:set_mic_gain((self.mic_gain or 1.0) + (tonumber(delta) or 0)) end

function voice:set_peer_volume(val)
    local v = math.max(0.0, math.min(1.8, tonumber(val) or 1.0))
    self.peer_volume, self._last_cfg_sig = math.floor(v * 20 + 0.5) / 20, nil
    if self.peer_volume <= 0.01 then self.peer_volume, self.peer_muted, self.peer_talking, self.peer_level = 0.0, true, false, 0
    else self.peer_muted = false end
    return self.peer_volume
end

function voice:step_peer_volume(delta)
    return self:set_peer_volume((self.peer_muted and 0.0 or (self.peer_volume or 1.0)) + (tonumber(delta) or 0))
end

function voice:set_indicator_style(style)
    self.indicator_style = (style == "compact" or style == "off" or style == "card") and style or "compact"
    return self.indicator_style
end

function voice:cycle_indicator_style()
    return self:set_indicator_style((self.indicator_style == "compact") and "off" or ((self.indicator_style == "off") and "card" or "compact"))
end

function voice:get_indicator_style_label()
    return (self.indicator_style == "off") and "关闭" or ((self.indicator_style == "card") and "醒目" or "极简")
end

function voice:toggle_self_test()
    if self.mode == "mute" then self:set_mode("vad") end
    self.self_test, self._last_cfg_sig = not self.self_test, nil
    return self.self_test
end

function voice:get_mode_short()
    if not self.supported then return "麦:无" end
    if self.mode == "vad" then return "自由麦" end
    if self.mode == "ptt" then return proto.is_android() and "按住讲" or "按V麦" end
    return "已闭麦"
end

function voice:get_mode_lobby_label()
    if not self.supported then return "连麦:不可用" end
    if self.mode == "vad" then return "连麦:自由麦" end
    if self.mode == "ptt" then return proto.is_android() and "连麦:按住讲" or "连麦:按V说话" end
    return "连麦:已闭麦"
end

function voice:get_mode_toast()
    local mob = proto.is_android()
    if self.mode == "vad" then
        return mob
            and "连麦已切至【自由麦】：说话自动收音（已内置防回声与自适应降噪，点按钮可切模式或闭麦）"
            or "连麦已切至【自由麦】：说话自动收音（已内置自适应底噪过滤与防回声，按 M 一键闭麦）"
    elseif self.mode == "ptt" then
        return mob
            and "连麦已切至【按住说话】：对局中按住顶部下方的「按住说话」绿色按钮讲话！"
            or "连麦已切至【按键说话】：按住键盘 V 键讲话（松开即静，零环境底噪）"
    end
    return mob
        and "连麦已【闭麦】：你暂时不会发声，但仍可听见队友声音"
        or "连麦已【闭麦】：你暂时不会发声，但仍可听见队友声音（按 M 恢复开麦）"
end

local function enqueue_rx_b64_frame(self, b64, now, idx, burst)
    if type(b64) ~= "string" or #b64 < 8 then return end
    local bin = b64_decode(b64)
    if bin and #bin >= 6 then
        if self.backend == "love_audio" then
            if la_open_spk(self) and self._la_jb then
                self._la_jb:push_frame(bin, now, idx == 1, burst)
            end
        elseif self.ch_cmd then
            self.ch_cmd:push({ kind = "rx", data = bin, idx = idx, burst = burst })
        end
    end
end

function voice:on_voice_message(msg)
    if not self.supported or not msg or type(msg.d) ~= "string" then return end
    local now = get_now()
    local lvl = math.max(0, math.min(1, (tonumber(msg.l) or 25) / 100.0))
    self.peer_level = math.max(self.peer_level * 0.65, math.min(1.0, lvl * 2.4))
    self.peer_talking = true
    self.peer_talk_until = now + 0.45
    self.rx_count = self.rx_count + 1
    if self.peer_muted then return end

    local frames = {}
    if msg.d:find("|", 1, true) then
        for seg in msg.d:gmatch("[^|]+") do frames[#frames + 1] = seg end
    else
        frames[1] = msg.d
    end
    if type(msg.d2) == "string" then frames[#frames + 1] = msg.d2 end
    if type(msg.d3) == "string" then frames[#frames + 1] = msg.d3 end

    local burst = #frames
    for i = 1, burst do
        enqueue_rx_b64_frame(self, frames[i], now, i, burst)
    end
end

function voice:is_weak_net()
    local ls = self.boot and self.boot.lockstep
    if ls and ls.is_weak_net and ls:is_weak_net() then return true end
    local lb = self.boot and self.boot.lobby
    return lb ~= nil and lb.room ~= nil and (tonumber(lb.room.input_delay_turns) or 0) >= 9
end

function voice:should_use_low_pps()
    if not self.transport then return false end
    if self.transport.is_online and self.transport:is_online() then return true end
    if (self.transport.get_rtt_ms and self.transport:get_rtt_ms() or 0) >= 18 then return true end
    local lan = self.transport.lan_backend
    if not lan then return false end
    local ip = tostring(lan.peer_ip or "")
    return ip ~= "" and ip ~= "127.0.0.1" and not ip:match("^192%.168%.") and not ip:match("^10%.")
end

function voice:get_tx_pack_target()
    if self:is_weak_net() then return 3 end
    if self:should_use_low_pps() then return 2 end
    return 1
end

function voice:reset_tx_pack()
    self._tx_pack_frames, self._tx_pack_lvl, self._tx_pack_ts = {}, 0, 0
end

function voice:_emit_packed_frames(frames, lvl_int)
    local n = type(frames) == "table" and #frames or 0
    if n == 0 or not self.transport or not self.transport:is_connected() then return false end
    local weak = self:is_weak_net()
    local qlen = self.transport.get_send_queue_len and self.transport:get_send_queue_len() or 0
    local rtt = self.transport.get_rtt_ms and self.transport:get_rtt_ms() or 0
    local ls_wait = self.boot and self.boot.lockstep and self.boot.lockstep.waiting_for_peer == true
    if weak and (qlen >= 2 or rtt >= 320 or ls_wait) then return false end
    if qlen >= 8 then return false end

    local pkt
    if n == 1 then
        pkt = { t = "VOICE", d = frames[1], l = lvl_int }
    elseif self.transport.is_online and self.transport:is_online() then
        pkt = { t = "VOICE", d = table.concat(frames, "|"), l = lvl_int }
    else
        pkt = { t = "VOICE", d = frames[1], d2 = frames[2], d3 = frames[3], l = lvl_int }
    end
    if self.transport:send(pkt) ~= false then
        self.tx_count = self.tx_count + 1
        return true
    end
    return false
end

function voice:flush_tx_pack(now, force)
    local buf = self._tx_pack_frames
    if not buf or #buf == 0 then return end
    local max_wait = (self:get_tx_pack_target() >= 3) and 0.115 or 0.075
    if not force and (now - (self._tx_pack_ts or 0)) < max_wait then return end
    local frames, lvl = buf, self._tx_pack_lvl or 25
    self:reset_tx_pack()
    self:_emit_packed_frames(frames, lvl)
end

function voice:send_adpcm_frame(adpcm_bin, norm, now)
    if not self.transport or not self.transport:is_connected() then return false end
    local weak = self:is_weak_net()
    local qlen = self.transport.get_send_queue_len and self.transport:get_send_queue_len() or 0
    local rtt = self.transport.get_rtt_ms and self.transport:get_rtt_ms() or 0
    if weak and (qlen >= 2 or rtt >= 320) then self:reset_tx_pack(); return false end
    if qlen >= 8 then return false end

    local lvl_int = math.min(100, math.max(1, math.floor(norm * 100 + 0.5)))
    local b64 = b64_encode(adpcm_bin)
    local target = self:get_tx_pack_target()
    if target > 1 then
        if type(self._tx_pack_frames) ~= "table" then self._tx_pack_frames = {} end
        local buf = self._tx_pack_frames
        if #buf == 0 then self._tx_pack_ts = now end
        buf[#buf + 1] = b64
        self._tx_pack_lvl = math.max(self._tx_pack_lvl or 1, lvl_int)
        if #buf >= target then
            local frames, l_max = buf, self._tx_pack_lvl
            self:reset_tx_pack()
            return self:_emit_packed_frames(frames, l_max)
        end
        return true
    end
    return self:_emit_packed_frames({ b64 }, lvl_int)
end

local function la_emit_frame(self, adpcm, rms, now, peer_ok, srv_ok)
    local norm = math.min(1.0, (rms or 0) * 5.0)
    self.local_level = math.max(self.local_level * 0.5, norm)
    self.local_talking, self.local_talk_until = true, now + 0.35
    if self.self_test and not self.peer_muted and la_open_spk(self) and self._la_jb then
        self._la_jb:push_frame(adpcm, now, true, 1)
    end
    if peer_ok and srv_ok and self.transport and self.transport:is_connected() then
        self:send_adpcm_frame(adpcm, norm, now)
    end
end

function voice:_update_love_audio(now, peer_ok, srv_ok, want_mic, want_spk)
    ensure_la_dsp(self)
    if want_spk then la_open_spk(self) else la_close_spk(self) end
    if want_mic then la_open_mic(self, now) else la_close_mic(self) end

    if self._qsrc then la_step_playback(self, now) end

    if self._rec_dev then
        local ok_cnt, avail = pcall(self._rec_dev.getSampleCount, self._rec_dev)
        if ok_cnt and avail and avail > 0 then
            local ok_sd, sd = pcall(self._rec_dev.getData, self._rec_dev)
            if ok_sd and sd then
                if sd:getSampleCount() > 0 then
                    self._rec_last_data_ts = now
                    local sr = (sd.getSampleRate and sd:getSampleRate()) or self._rec_rate or 16000
                    local ch = (sd.getChannelCount and sd:getChannelCount()) or self._rec_ch or 1
                    if sr ~= self._la_resamp.in_rate then self._la_resamp:reset(sr) end
                    self._la_resamp:process_sounddata(sd, ch, self._la_ring)
                    self._la_ring:trim_to(LA_FRAME_SAMPLES * 4)
                end
                if sd.release then pcall(sd.release, sd) end
            end
        elseif (now - (self._rec_last_data_ts or now)) >= LA_MIC_WATCHDOG_SEC then
            self:log("LÖVE Audio 麦克风 2.0 秒无采样（疑似蓝牙/耳机切换），正在自动重连...")
            la_close_mic(self)
            self._rec_retry_at = now + 0.8
        end

        local tx_gate = self._la_tx_gate
        tx_gate:set_config({ vad_threshold = self.vad_threshold, echo_suppress = self.echo_suppress })

        local frames_done = 0
        while frames_done < 4 and self._la_ring:pop_frame(self._la_frame, LA_FRAME_SAMPLES) do
            frames_done = frames_done + 1
            local pre_rms, zcr, hpf = codec.preprocess_pcm_array(self._la_enc_state, self._la_frame)
            local _, should_send, duck_gain, agc_gain, eff_th = tx_gate:evaluate(
                pre_rms, zcr, self.mode, self.ptt_held, self.self_test)
            if tonumber(eff_th) then self.eff_vad_threshold = tonumber(eff_th) end

            local adpcm = nil
            if should_send or self.mode == "vad" then
                local g = (self.mic_gain or 1.0) * (agc_gain or 1.0) * (duck_gain or 1.0)
                adpcm = codec.encode_preprocessed_array(self._la_enc_state, hpf, g)
            end
            local f1, r1, f2, r2 = tx_gate:commit_frame(adpcm, pre_rms, self.mode, should_send)
            if f1 then
                la_emit_frame(self, f1, r1, now, peer_ok, srv_ok)
                if f2 then la_emit_frame(self, f2, r2, now, peer_ok, srv_ok) end
            else
                self.local_level = self.local_level * 0.55 + math.min(1.0, (pre_rms or 0) * 5.0) * 0.45
            end
        end
        if self.self_test and self._qsrc then la_step_playback(self, now) end
    end

    if peer_ok and srv_ok then self:flush_tx_pack(now, false) else self:reset_tx_pack() end
end

function voice:update(dt, lobby, coop)
    local now = get_now()
    if now > self.local_talk_until then
        self.local_talking = false
        self.local_level = math.max(0, self.local_level - (dt or 0.016) * 2.8)
    end
    if now > self.peer_talk_until then
        self.peer_talking = false
        self.peer_level = math.max(0, self.peer_level - (dt or 0.016) * 2.8)
    end
    if not self.supported then return end

    local in_room = (lobby ~= nil and (lobby.view == "room" or (coop ~= nil and coop:is_active())))
    local peer_ok = (lobby ~= nil and lobby.peer_connected == true) or (coop ~= nil and coop:is_active())
    local is_online = self.transport and self.transport:is_online()
    local srv_ok = (not is_online) or (lobby == nil) or (lobby.server_voice_ok ~= false)
    self.active_room, self.peer_connected, self.online_server_ok = in_room, peer_ok, srv_ok

    local typing = (lobby ~= nil and lobby.open == true and lobby.focused_field ~= nil)
        or (self.boot ~= nil and self.boot.chat ~= nil and self.boot.chat:is_typing())
    local is_down = love and love.keyboard and love.keyboard.isDown
    local mod_held = is_down and (is_down("lctrl") or is_down("rctrl") or is_down("lalt") or is_down("ralt")) or false
    local v_conflict = (coop ~= nil and coop:is_active()) and not (lobby ~= nil and lobby.open == true)
        and (self.boot ~= nil and self.boot.is_game_shortcut_conflict and self.boot.is_game_shortcut_conflict("v") or false)
    local v_down = (not typing) and (not mod_held) and (not v_conflict) and is_down and is_down("v") or false
    self.ptt_held = v_down or (self.touch_ptt_held == true)

    local want_mic = (in_room or self.self_test) and (self.mode ~= "mute")
    local want_spk = (in_room or self.self_test) and (not self.peer_muted)
    if not in_room and self.self_test then self.self_test = false end

    if not self._prefs_synced then
        self._prefs_synced = true
        read_persisted_devices(self)
    end

    if self.backend == "love_audio" then
        self:_update_love_audio(now, peer_ok, srv_ok, want_mic, want_spk)
        return
    end
    if not self.ch_cmd or not self.ch_out then return end
    local sig = string.format("%s|%s|%s|%s|%.2f|%s|%.2f|%.3f|%s|%s|%s|%s",
        tostring(want_mic), tostring(want_spk), tostring(self.mode), tostring(self.ptt_held),
        self.mic_gain or 1.0, tostring(self.peer_muted), self.peer_volume or 1.0,
        self.vad_threshold or 0.018, tostring(self.echo_suppress), tostring(self.self_test),
        tostring(self.voice_in_dev or ""), tostring(self.voice_out_dev or ""))
    if sig ~= self._last_cfg_sig then
        self._last_cfg_sig = sig
        self.ch_cmd:push({
            kind = "cfg", want_mic = want_mic, want_spk = want_spk, mode = self.mode,
            ptt_held = self.ptt_held, mic_gain = self.mic_gain or 1.0,
            peer_muted = self.peer_muted, peer_volume = self.peer_volume or 1.0,
            vad_threshold = self.vad_threshold, echo_suppress = self.echo_suppress,
            in_dev_name = self.voice_in_dev or "", out_dev_name = self.voice_out_dev or "",
            self_test = self.self_test,
        })
    end

    local function apply_dev_meta(ev)
        if ev.in_devs ~= nil then self.in_devs = tonumber(ev.in_devs) or self.in_devs end
        if ev.out_devs ~= nil then self.out_devs = tonumber(ev.out_devs) or self.out_devs end
        if type(ev.inputs) == "table" then self.in_dev_list = ev.inputs end
        if type(ev.outputs) == "table" then self.out_dev_list = ev.outputs end
        if ev.active_in ~= nil then self.active_in_dev = tostring(ev.active_in) end
        if ev.active_out ~= nil then self.active_out_dev = tostring(ev.active_out) end
        if ev.in_fallback ~= nil then self.in_dev_fallback = (ev.in_fallback == true) end
        if ev.out_fallback ~= nil then self.out_dev_fallback = (ev.out_fallback == true) end
    end

    local sent_this_tick = 0
    while true do
        local ev = self.ch_out:pop()
        if not ev then break end
        if ev.kind == "init" then
            if not ev.ok then
                self.supported, self.last_err = false, ev.err
                self:log("Audio worker unavailable: %s", tostring(ev.err))
            else
                apply_dev_meta(ev)
                self:log("WinMM ready: mic_devs=%d spk_devs=%d", self.in_devs, self.out_devs)
            end
        elseif ev.kind == "devices" then
            apply_dev_meta(ev)
        elseif ev.kind == "log" and type(ev.msg) == "string" then
            self:log("%s", ev.msg)
        elseif ev.kind == "status" then
            apply_dev_meta(ev)
            if ev.mic_open ~= nil then
                self.mic_open = ev.mic_open
                if ev.mic_open then self._logged_dev_err, self.last_err = nil, nil end
            end
            if ev.spk_open ~= nil then
                self.spk_open = ev.spk_open
                if ev.spk_open then self._logged_dev_err = nil end
            end
            if ev.err then
                self.last_err = ev.err
                if ev.err ~= self._logged_dev_err then
                    self._logged_dev_err = ev.err
                    self:log("Audio device status err=%s", tostring(ev.err))
                end
            end
        elseif ev.kind == "lvl" then
            if tonumber(ev.eff_thresh) then self.eff_vad_threshold = tonumber(ev.eff_thresh) end
            self.local_level = self.local_level * 0.55 + math.min(1.0, (tonumber(ev.level) or 0) * 5.0) * 0.45
        elseif ev.kind == "tx" and type(ev.data) == "string" then
            if tonumber(ev.eff_thresh) then self.eff_vad_threshold = tonumber(ev.eff_thresh) end
            local norm = math.min(1.0, (tonumber(ev.level) or 0) * 5.0)
            self.local_level, self.local_talking, self.local_talk_until = math.max(self.local_level * 0.5, norm), true, now + 0.35
            if peer_ok and srv_ok and self.transport and self.transport:is_connected() and sent_this_tick < 4 then
                if self:send_adpcm_frame(ev.data, norm, now) then sent_this_tick = sent_this_tick + 1 end
            end
        end
    end
    if peer_ok and srv_ok then self:flush_tx_pack(now, false) else self:reset_tx_pack() end
end

function voice:send_external_adpcm(b64_data, lvl_int)
    if type(b64_data) ~= "string" or #b64_data < 8 then return false end
    local now = get_now()
    local lvl_n = math.min(100, math.max(1, math.floor((tonumber(lvl_int) or 35) + 0.5)))
    self.local_level = math.max(self.local_level * 0.5, math.min(1.0, lvl_n / 100.0))
    self.local_talking, self.local_talk_until = true, now + 0.35
    if not self.peer_connected or not self.online_server_ok then return false end
    if not self.transport or not self.transport:is_connected() then return false end
    if (self.transport.get_send_queue_len and self.transport:get_send_queue_len() or 0) >= 10 then return false end
    self.transport:send({ t = "VOICE", d = b64_data, l = lvl_n })
    self.tx_count = self.tx_count + 1
    return true
end

function voice:get_seat_state(pid, local_pid)
    if pid == local_pid then return self.local_talking, self.local_level end
    return self.peer_talking, self.peer_level
end

return voice
