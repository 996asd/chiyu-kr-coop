-- KR-MP Isolated Windows WinMM Audio Worker Thread & Self-Healing Driver
-- Runs completely outside the 60Hz deterministic game loop, delegating DSP & ADPCM to kr_mp.voice_dsp / voice_codec.
-- Features:
--   - Full MMRESULT error checking across all waveIn*/waveOut* APIs (zero slot leak on device disconnect)
--   - 1.5s capture & playback silence watchdog with clean close + backoff hot-plug reopen of default device
--   - Strict monotonic FIFO capture cursor (next_cap_idx) eliminating out-of-order audio frames
--   - Unified RFC 3550 adaptive jitter buffer + lightweight PLC + 4ms crossfade + pre-gain adaptive VAD + echo suppression
local M = {
    MMSYSERR_NOERROR = 0,
    MMSYSERR_INVALHANDLE = 5,
    MMSYSERR_NODRIVER = 6,
    WAVERR_UNPREPARED = 34,
    WAVE_MAPPER = 0xFFFFFFFF,
    WHDR_DONE = 1,
    NUM_IN = 4,
    NUM_OUT = 8,
    MAX_HW_OUT_SLOTS = 2,
    WATCHDOG_SEC = 1.5,
    RETRY_BACKOFF = { 0.8, 1.5, 3.0, 6.0, 15.0 },
}

local CDEF_APPLIED = false

local function ensure_cdef(ffi)
    if CDEF_APPLIED then return true end
    local ok = pcall(ffi.cdef, [[
        typedef unsigned int UINT;
        typedef unsigned long DWORD;
        typedef unsigned short WORD;
        typedef uintptr_t DWORD_PTR;
        typedef void* HWAVEIN;
        typedef void* HWAVEOUT;
        typedef UINT MMRESULT;

        #pragma pack(push, 1)
        typedef struct {
            WORD  wFormatTag;
            WORD  nChannels;
            DWORD nSamplesPerSec;
            DWORD nAvgBytesPerSec;
            WORD  nBlockAlign;
            WORD  wBitsPerSample;
            WORD  cbSize;
        } KR_WAVEFORMATEX;
        #pragma pack(pop)

        typedef struct kr_wavehdr_tag {
            char* lpData;
            DWORD dwBufferLength;
            DWORD dwBytesRecorded;
            DWORD_PTR dwUser;
            DWORD dwFlags;
            DWORD dwLoops;
            struct kr_wavehdr_tag* lpNext;
            DWORD_PTR reserved;
        } KR_WAVEHDR;

        UINT waveInGetNumDevs(void);
        UINT waveOutGetNumDevs(void);
        MMRESULT waveInOpen(HWAVEIN* phwi, UINT uDeviceID, const KR_WAVEFORMATEX* pwfx, DWORD_PTR dwCallback, DWORD_PTR dwInstance, DWORD fdwOpen);
        MMRESULT waveInPrepareHeader(HWAVEIN hwi, KR_WAVEHDR* pwh, UINT cbwh);
        MMRESULT waveInUnprepareHeader(HWAVEIN hwi, KR_WAVEHDR* pwh, UINT cbwh);
        MMRESULT waveInAddBuffer(HWAVEIN hwi, KR_WAVEHDR* pwh, UINT cbwh);
        MMRESULT waveInStart(HWAVEIN hwi);
        MMRESULT waveInStop(HWAVEIN hwi);
        MMRESULT waveInReset(HWAVEIN hwi);
        MMRESULT waveInClose(HWAVEIN hwi);

        MMRESULT waveOutOpen(HWAVEOUT* phwo, UINT uDeviceID, const KR_WAVEFORMATEX* pwfx, DWORD_PTR dwCallback, DWORD_PTR dwInstance, DWORD fdwOpen);
        MMRESULT waveOutPrepareHeader(HWAVEOUT hwo, KR_WAVEHDR* pwh, UINT cbwh);
        MMRESULT waveOutUnprepareHeader(HWAVEOUT hwo, KR_WAVEHDR* pwh, UINT cbwh);
        MMRESULT waveOutWrite(HWAVEOUT hwo, KR_WAVEHDR* pwh, UINT cbwh);
        MMRESULT waveOutReset(HWAVEOUT hwo);
        MMRESULT waveOutClose(HWAVEOUT hwo);
    ]])
    CDEF_APPLIED = true
    return ok
end

M.ensure_cdef = ensure_cdef

local function is_device_gone(rc)
    return rc == M.MMSYSERR_NODRIVER or rc == M.MMSYSERR_INVALHANDLE
end

local DRIVER_MT = {}
DRIVER_MT.__index = DRIVER_MT

-- Construct a WinMM driver state machine (used by real worker thread AND directly testable with mock winmm).
function M.new_driver(deps)
    local ffi = deps.ffi
    local bit = deps.bit
    local codec = deps.codec or require("kr_mp.voice_codec")
    local dsp = deps.dsp or require("kr_mp.voice_dsp")
    ensure_cdef(ffi)

    local frame_samples = codec.FRAME_SAMPLES
    local hdr_size = ffi.sizeof("KR_WAVEHDR")

    local in_hdrs = ffi.new("KR_WAVEHDR[?]", M.NUM_IN)
    local in_bufs = {}
    for i = 0, M.NUM_IN - 1 do
        in_bufs[i] = ffi.new("int16_t[?]", frame_samples)
    end

    local out_hdrs = ffi.new("KR_WAVEHDR[?]", M.NUM_OUT)
    local out_bufs = {}
    local out_in_use = {}
    for i = 0, M.NUM_OUT - 1 do
        out_bufs[i] = ffi.new("int16_t[?]", frame_samples)
        out_in_use[i] = false
    end

    local d = setmetatable({
        winmm = deps.winmm,
        ffi = ffi,
        bit = bit,
        codec = codec,
        dsp = dsp,
        now_fn = deps.now_fn or os.clock,
        emit = deps.emit_fn or function() end,
        hdr_size = hdr_size,
        frame_samples = frame_samples,
        frame_bytes = frame_samples * 2,

        -- Device handles & ring buffers
        in_devs = tonumber(deps.winmm.waveInGetNumDevs()) or 0,
        out_devs = tonumber(deps.winmm.waveOutGetNumDevs()) or 0,
        hwi = nil,
        in_hdrs = in_hdrs,
        in_bufs = in_bufs,
        next_cap_idx = 0,
        hwo = nil,
        out_hdrs = out_hdrs,
        out_bufs = out_bufs,
        out_in_use = out_in_use,

        -- Watchdogs & hot-plug backoff state
        mic_retry_at = 0,
        mic_fail_count = 0,
        last_mic_err = nil,
        mic_last_done_ts = 0,
        mic_recovering = false,
        spk_retry_at = 0,
        spk_fail_count = 0,
        last_spk_err = nil,
        spk_last_done_ts = 0,
        spk_has_active = false,
        spk_recovering = false,

        -- Codec / DSP / Jitter Buffer state
        enc_out = ffi.new("uint8_t[?]", 4 + frame_samples / 2),
        enc_state = { hp_x = 0.0, hp_y = 0.0, step_idx = 0 },
        dec_state = codec.new_dec_state(),
        tx_gate = dsp.new_tx_gate({ is_android = false }),
        jb = dsp.new_jitter_buffer(),

        -- Runtime config
        want_mic = false,
        want_spk = false,
        mode = "ptt",
        ptt_held = false,
        mic_gain = 1.0,
        peer_muted = false,
        peer_volume = 1.0,
        vad_threshold = 0.018,
        echo_suppress = true,
        self_test = false,
        running = true,
    }, DRIVER_MT)
    return d
end

function DRIVER_MT:_make_wfx()
    local wfx = self.ffi.new("KR_WAVEFORMATEX")
    wfx.wFormatTag = 1
    wfx.nChannels = 1
    wfx.nSamplesPerSec = self.codec.SAMPLE_RATE
    wfx.wBitsPerSample = 16
    wfx.nBlockAlign = 2
    wfx.nAvgBytesPerSec = self.codec.SAMPLE_RATE * 2
    wfx.cbSize = 0
    return wfx
end

function DRIVER_MT:record_mic_fail(err_code, is_hotplug)
    self.mic_fail_count = self.mic_fail_count + 1
    if is_hotplug then self.mic_recovering = true end
    local backoff = M.RETRY_BACKOFF
    local delay = backoff[math.min(self.mic_fail_count, #backoff)]
    self.mic_retry_at = self.now_fn() + delay
    if err_code ~= self.last_mic_err or is_hotplug then
        self.last_mic_err = err_code
        self.emit({ kind = "status", mic_open = false, err = err_code, in_devs = self.in_devs })
    end
end

function DRIVER_MT:record_spk_fail(err_code, is_hotplug)
    self.spk_fail_count = self.spk_fail_count + 1
    if is_hotplug then self.spk_recovering = true end
    local backoff = M.RETRY_BACKOFF
    local delay = backoff[math.min(self.spk_fail_count, #backoff)]
    self.spk_retry_at = self.now_fn() + delay
    if err_code ~= self.last_spk_err or is_hotplug then
        self.last_spk_err = err_code
        self.emit({ kind = "status", spk_open = false, err = err_code, out_devs = self.out_devs })
    end
end

function DRIVER_MT:close_mic(skip_reset)
    if not self.hwi then return end
    local winmm = self.winmm
    local hwi = self.hwi
    if not skip_reset then
        pcall(winmm.waveInStop, hwi)
        pcall(winmm.waveInReset, hwi)
        for i = 0, M.NUM_IN - 1 do
            pcall(winmm.waveInUnprepareHeader, hwi, self.in_hdrs + i, self.hdr_size)
        end
    end
    pcall(winmm.waveInClose, hwi)
    self.hwi = nil
    self.next_cap_idx = 0
    self.tx_gate:reset()
    self.emit({ kind = "status", mic_open = false })
end

function DRIVER_MT:open_mic()
    if self.hwi then return true end
    local winmm, ffi = self.winmm, self.ffi
    local now = self.now_fn()

    -- Always refresh live device count so USB/Bluetooth plug-in is picked up immediately
    self.in_devs = tonumber(winmm.waveInGetNumDevs()) or 0
    if self.in_devs <= 0 then
        self:record_mic_fail("no_mic", false)
        return false
    end

    local wfx = self:_make_wfx()
    local phwi = ffi.new("HWAVEIN[1]")
    local r = tonumber(winmm.waveInOpen(phwi, M.WAVE_MAPPER, wfx, 0, 0, 0)) or 1
    if r ~= M.MMSYSERR_NOERROR then
        self:record_mic_fail("waveInOpen_" .. tostring(r), is_device_gone(r))
        return false
    end
    self.hwi = phwi[0]
    self.next_cap_idx = 0

    for i = 0, M.NUM_IN - 1 do
        ffi.fill(self.in_hdrs + i, self.hdr_size)
        self.in_hdrs[i].lpData = ffi.cast("char*", self.in_bufs[i])
        self.in_hdrs[i].dwBufferLength = self.frame_bytes
        self.in_hdrs[i].dwFlags = 0
        local rp = tonumber(winmm.waveInPrepareHeader(self.hwi, self.in_hdrs + i, self.hdr_size)) or 1
        if rp ~= M.MMSYSERR_NOERROR then
            self:close_mic(is_device_gone(rp))
            self:record_mic_fail("waveInPrepareHeader_" .. tostring(rp), true)
            return false
        end
        local ra = tonumber(winmm.waveInAddBuffer(self.hwi, self.in_hdrs + i, self.hdr_size)) or 1
        if ra ~= M.MMSYSERR_NOERROR then
            self:close_mic(is_device_gone(ra))
            self:record_mic_fail("waveInAddBuffer_" .. tostring(ra), true)
            return false
        end
    end

    local sr = tonumber(winmm.waveInStart(self.hwi)) or 1
    if sr ~= M.MMSYSERR_NOERROR then
        self:close_mic(is_device_gone(sr))
        self:record_mic_fail("waveInStart_" .. tostring(sr), true)
        return false
    end

    local was_rec = self.mic_recovering
    self.mic_recovering = false
    self.mic_fail_count = 0
    self.mic_retry_at = 0
    self.last_mic_err = nil
    self.mic_last_done_ts = now
    self.enc_state.hp_x, self.enc_state.hp_y, self.enc_state.step_idx = 0.0, 0.0, 0
    self.emit({ kind = "status", mic_open = true, in_devs = self.in_devs, recovered = was_rec })
    if was_rec then
        self.emit({ kind = "log", msg = "麦克风设备热拔插自动恢复成功 √" })
    end
    return true
end

function DRIVER_MT:close_spk(skip_reset)
    if not self.hwo then return end
    local winmm = self.winmm
    local hwo = self.hwo
    if not skip_reset then
        pcall(winmm.waveOutReset, hwo)
        for i = 0, M.NUM_OUT - 1 do
            if self.out_in_use[i] then
                pcall(winmm.waveOutUnprepareHeader, hwo, self.out_hdrs + i, self.hdr_size)
                self.out_in_use[i] = false
            end
        end
    else
        for i = 0, M.NUM_OUT - 1 do
            self.out_in_use[i] = false
        end
    end
    pcall(winmm.waveOutClose, hwo)
    self.hwo = nil
    self.spk_has_active = false
    self.jb:reset()
    self.codec.reset_dec_state(self.dec_state)
    self.emit({ kind = "status", spk_open = false })
end

function DRIVER_MT:open_spk()
    if self.hwo then return true end
    local winmm, ffi = self.winmm, self.ffi
    local now = self.now_fn()

    -- Always refresh live output device count for hot-plug detection
    self.out_devs = tonumber(winmm.waveOutGetNumDevs()) or 0
    if self.out_devs <= 0 then
        self:record_spk_fail("no_spk", false)
        return false
    end

    local wfx = self:_make_wfx()
    local phwo = ffi.new("HWAVEOUT[1]")
    local r = tonumber(winmm.waveOutOpen(phwo, M.WAVE_MAPPER, wfx, 0, 0, 0)) or 1
    if r ~= M.MMSYSERR_NOERROR then
        self:record_spk_fail("waveOutOpen_" .. tostring(r), is_device_gone(r))
        return false
    end
    self.hwo = phwo[0]
    for i = 0, M.NUM_OUT - 1 do self.out_in_use[i] = false end
    local was_rec = self.spk_recovering
    self.spk_recovering = false
    self.spk_fail_count = 0
    self.spk_retry_at = 0
    self.last_spk_err = nil
    self.spk_last_done_ts = now
    self.spk_has_active = false
    self.codec.reset_dec_state(self.dec_state)
    self.emit({ kind = "status", spk_open = true, out_devs = self.out_devs, recovered = was_rec })
    if was_rec then
        self.emit({ kind = "log", msg = "扬声器设备热拔插自动恢复成功 √" })
    end
    return true
end

function DRIVER_MT:handle_cmd(cmd, now)
    if not cmd then return end
    if cmd.kind == "quit" then
        self.running = false
    elseif cmd.kind == "cfg" then
        local prev_mic, prev_spk, prev_mode = self.want_mic, self.want_spk, self.mode
        self.want_mic = (cmd.want_mic == true)
        self.want_spk = (cmd.want_spk == true)
        self.mode = cmd.mode or self.mode
        self.ptt_held = (cmd.ptt_held == true)
        self.mic_gain = tonumber(cmd.mic_gain) or 1.0
        self.peer_muted = (cmd.peer_muted == true)
        self.peer_volume = tonumber(cmd.peer_volume) or 1.0
        self.vad_threshold = tonumber(cmd.vad_threshold) or 0.018
        if cmd.echo_suppress ~= nil then
            self.echo_suppress = (cmd.echo_suppress == true)
        end
        self.self_test = (cmd.self_test == true)
        self.tx_gate:set_config({
            vad_threshold = self.vad_threshold,
            echo_suppress = self.echo_suppress,
        })
        if (self.want_mic and not prev_mic) or (self.want_mic and self.mode ~= prev_mode) or (not self.want_mic) then
            self.mic_fail_count = 0
            self.mic_retry_at = 0
            self.last_mic_err = nil
        end
        if (self.want_spk and not prev_spk) or (not self.want_spk and not self.self_test) then
            self.spk_fail_count = 0
            self.spk_retry_at = 0
            self.last_spk_err = nil
        end
    elseif cmd.kind == "rx" and type(cmd.data) == "string" then
        if not self.peer_muted and (self.want_spk or self.self_test) then
            local is_start = (cmd.idx == nil or cmd.idx == 1)
            local burst = tonumber(cmd.burst) or 1
            self.jb:push_frame(cmd.data, now, is_start, burst)
        end
    end
end

function DRIVER_MT:_emit_tx(adpcm_bin, pre_rms, now)
    self.emit({ kind = "tx", data = adpcm_bin, level = pre_rms })
    if self.self_test then
        self.jb:push_frame(adpcm_bin, now, true, 1)
    end
end

function DRIVER_MT:step_capture(now)
    if not self.hwi then return end
    local winmm, ffi, bit, codec = self.winmm, self.ffi, self.bit, self.codec
    local in_hdrs, in_bufs = self.in_hdrs, self.in_bufs
    local processed = 0

    -- Strict monotonic FIFO cursor: only consume head slot next_cap_idx in exact capture order
    while self.hwi and processed < M.NUM_IN do
        local idx = self.next_cap_idx
        if bit.band(in_hdrs[idx].dwFlags, M.WHDR_DONE) == 0 then
            break
        end
        self.mic_last_done_ts = now
        local bytes = tonumber(in_hdrs[idx].dwBytesRecorded) or 0
        if bytes >= self.frame_bytes then
            local pre_rms, zcr, hpf = codec.preprocess_pcm_ptr(self.enc_state, in_bufs[idx], self.frame_samples)
            local _, should_send, duck_gain, agc_gain = self.tx_gate:evaluate(
                pre_rms, zcr, self.mode, self.ptt_held, self.self_test)
            local adpcm = nil
            if should_send or self.mode == "vad" then
                local total_gain = (self.mic_gain or 1.0) * (agc_gain or 1.0) * (duck_gain or 1.0)
                adpcm = codec.encode_preprocessed_ptr(
                    self.enc_state, ffi, bit, hpf, self.frame_samples, total_gain, self.enc_out)
            end
            local f1, r1, f2, r2 = self.tx_gate:commit_frame(adpcm, pre_rms, self.mode, should_send)
            if f1 then
                self:_emit_tx(f1, r1, now)
                if f2 then
                    self:_emit_tx(f2, r2, now)
                end
            else
                self.emit({ kind = "lvl", level = pre_rms, talking = false })
            end
        end

        in_hdrs[idx].dwFlags = bit.band(in_hdrs[idx].dwFlags, bit.bnot(M.WHDR_DONE))
        in_hdrs[idx].dwBytesRecorded = 0
        local ra = tonumber(winmm.waveInAddBuffer(self.hwi, in_hdrs + idx, self.hdr_size)) or 1
        if ra ~= M.MMSYSERR_NOERROR then
            self:close_mic(is_device_gone(ra))
            self:record_mic_fail("waveInAddBuffer_" .. tostring(ra), true)
            self.emit({ kind = "log", msg = "麦克风入队异常(MMRESULT=" .. tostring(ra) .. ")，正在自动重连默认设备..." })
            break
        end
        self.next_cap_idx = (idx + 1) % M.NUM_IN
        processed = processed + 1
    end

    -- 1.5s capture stall watchdog (USB/Bluetooth unplugged silently without error)
    if self.hwi and processed == 0 and (now - self.mic_last_done_ts) >= M.WATCHDOG_SEC then
        self:close_mic(true)
        self:record_mic_fail("mic_watchdog_timeout", true)
        self.emit({ kind = "log", msg = "麦克风 1.5 秒无回调（疑似耳机热拔插/锁死），正在自动复位重开..." })
    end
end

function DRIVER_MT:step_playback(now)
    if not self.hwo then return end
    local winmm, ffi, bit, codec = self.winmm, self.ffi, self.bit, self.codec
    local out_hdrs, out_bufs, out_in_use = self.out_hdrs, self.out_bufs, self.out_in_use
    local active_slots = 0

    for i = 0, M.NUM_OUT - 1 do
        if out_in_use[i] then
            if bit.band(out_hdrs[i].dwFlags, M.WHDR_DONE) ~= 0 then
                local ru = tonumber(winmm.waveOutUnprepareHeader(self.hwo, out_hdrs + i, self.hdr_size)) or 0
                out_in_use[i] = false
                self.spk_last_done_ts = now
                if ru ~= M.MMSYSERR_NOERROR and ru ~= M.WAVERR_UNPREPARED then
                    self:close_spk(is_device_gone(ru))
                    self:record_spk_fail("waveOutUnprepareHeader_" .. tostring(ru), true)
                    self.emit({ kind = "log", msg = "扬声器释放异常(MMRESULT=" .. tostring(ru) .. ")，正在自动重连默认设备..." })
                    return
                end
            else
                active_slots = active_slots + 1
            end
        end
    end

    -- 1.5s playback watchdog: active slots stuck with no WHDR_DONE completion
    if active_slots > 0 then
        if not self.spk_has_active then
            self.spk_has_active = true
            self.spk_last_done_ts = now
        elseif (now - self.spk_last_done_ts) >= M.WATCHDOG_SEC then
            self:close_spk(true)
            self:record_spk_fail("spk_watchdog_timeout", true)
            self.emit({ kind = "log", msg = "扬声器 1.5 秒无播放回调（疑似耳机热拔插/锁死），正在自动复位重开..." })
            return
        end
    else
        self.spk_has_active = false
    end

    -- Keep up to MAX_HW_OUT_SLOTS (2) in WinMM hardware; trigger PLC only on real underrun (active_slots == 0)
    while self.hwo and active_slots < M.MAX_HW_OUT_SLOTS do
        local allow_plc = (active_slots == 0)
        local act, data, a3, a4 = self.jb:pop_frame(now, allow_plc)
        if act == "idle" then break end

        local free_i = nil
        for i = 0, M.NUM_OUT - 1 do
            if not out_in_use[i] then free_i = i; break end
        end
        if not free_i then break end

        local ns, play_rms = 0, 0.0
        if act == "frame" then
            ns, play_rms = codec.decode_to_pcm_ptr(
                ffi, bit, data, out_bufs[free_i], self.peer_volume, self.dec_state, self.jb, a3, a4)
        elseif act == "plc" then
            ns = codec.write_norm_to_pcm_ptr(data, out_bufs[free_i], self.frame_samples)
            play_rms = a3 or 0.0
        end

        if ns > 0 then
            self.tx_gate:notify_far_end(play_rms)
            ffi.fill(out_hdrs + free_i, self.hdr_size)
            out_hdrs[free_i].lpData = ffi.cast("char*", out_bufs[free_i])
            out_hdrs[free_i].dwBufferLength = ns * 2
            out_hdrs[free_i].dwFlags = 0

            local rp = tonumber(winmm.waveOutPrepareHeader(self.hwo, out_hdrs + free_i, self.hdr_size)) or 1
            if rp ~= M.MMSYSERR_NOERROR then
                self:close_spk(is_device_gone(rp))
                self:record_spk_fail("waveOutPrepareHeader_" .. tostring(rp), true)
                self.emit({ kind = "log", msg = "扬声器准备异常(MMRESULT=" .. tostring(rp) .. ")，正在自动重连默认设备..." })
                break
            end
            local rw = tonumber(winmm.waveOutWrite(self.hwo, out_hdrs + free_i, self.hdr_size)) or 1
            if rw ~= M.MMSYSERR_NOERROR then
                if not is_device_gone(rw) then
                    pcall(winmm.waveOutUnprepareHeader, self.hwo, out_hdrs + free_i, self.hdr_size)
                end
                self:close_spk(is_device_gone(rw))
                self:record_spk_fail("waveOutWrite_" .. tostring(rw), true)
                self.emit({ kind = "log", msg = "扬声器写入异常(MMRESULT=" .. tostring(rw) .. ")，正在自动重连默认设备..." })
                break
            end
            out_in_use[free_i] = true
            if active_slots == 0 then
                self.spk_last_done_ts = now
                self.spk_has_active = true
            end
            active_slots = active_slots + 1
        end
        if act == "plc" then break end
    end
end

function DRIVER_MT:step(now)
    now = now or self.now_fn()
    if self.want_mic then
        if not self.hwi and now >= self.mic_retry_at then self:open_mic() end
    elseif self.hwi then
        self:close_mic(false)
    end

    if (self.want_spk or self.self_test) and (self.jb:queued_count() > 0 or self.jb:is_playing() or self.hwo) then
        if not self.hwo and now >= self.spk_retry_at then self:open_spk() end
    elseif not self.want_spk and not self.self_test and self.hwo then
        self:close_spk(false)
    end

    self:step_capture(now)
    self:step_playback(now)
end

function DRIVER_MT:shutdown()
    self:close_mic(false)
    self:close_spk(false)
end

-- Real love.thread entry point invoked by WORKER_CODE.
function M._run_worker_thread(ch_cmd_name, ch_out_name)
    local ch_cmd = love.thread.getChannel(ch_cmd_name)
    local ch_out = love.thread.getChannel(ch_out_name)

    local ok_timer, ltimer = pcall(require, "love.timer")
    local ok_ffi, ffi = pcall(require, "ffi")
    local ok_bit, bit = pcall(require, "bit")
    local ok_codec, codec = pcall(require, "kr_mp.voice_codec")
    local ok_dsp, dsp = pcall(require, "kr_mp.voice_dsp")
    if not ok_ffi or not ok_bit or not ok_codec or not ok_dsp or ffi.os ~= "Windows" then
        ch_out:push({ kind = "init", ok = false, err = "non_windows_or_no_ffi_or_codec" })
        return
    end

    ensure_cdef(ffi)
    local ok_mm, winmm = pcall(ffi.load, "winmm")
    if not ok_mm then
        ch_out:push({ kind = "init", ok = false, err = "winmm_load_failed" })
        return
    end

    local function now_sec()
        return (ok_timer and ltimer and ltimer.getTime) and ltimer.getTime() or os.clock()
    end

    local drv = M.new_driver({
        winmm = winmm,
        ffi = ffi,
        bit = bit,
        codec = codec,
        dsp = dsp,
        now_fn = now_sec,
        emit_fn = function(ev) ch_out:push(ev) end,
    })
    ch_out:push({ kind = "init", ok = true, in_devs = drv.in_devs, out_devs = drv.out_devs })

    while drv.running do
        local now = now_sec()
        while true do
            local cmd = ch_cmd:pop()
            if not cmd then break end
            drv:handle_cmd(cmd, now)
            if not drv.running then break end
        end
        if not drv.running then break end
        drv:step(now_sec())
        if ok_timer and ltimer and ltimer.sleep then
            ltimer.sleep(0.008)
        end
    end

    drv:shutdown()
end

-- Minimal thread bootstrap: mounts PhysFS + package.path, then delegates to real syntax-checked Lua module.
M.WORKER_CODE = [===[
local ch_cmd_name, ch_out_name, pkg_path = ...
if type(pkg_path) == "string" and #pkg_path > 0 then
    package.path = pkg_path
end
pcall(require, "love.filesystem")
local ch_out = love.thread.getChannel(ch_out_name)
local ok_w, worker = pcall(require, "kr_mp.voice_winmm")
if not ok_w or type(worker) ~= "table" or type(worker._run_worker_thread) ~= "function" then
    ch_out:push({ kind = "init", ok = false, err = "worker_load_failed:" .. tostring(worker) })
    return
end
worker._run_worker_thread(ch_cmd_name, ch_out_name)
]===]

return M
