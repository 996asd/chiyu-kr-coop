-- KR-MP Shared Voice DSP, Adaptive Jitter Buffer, PLC, VAD, Echo Suppression & FIR Resampler
-- Pure Lua / LuaJIT zero-dependency audio DSP engine shared by Windows WinMM thread and Android LÖVE Audio.
-- Completely isolated from 60Hz deterministic game simulation and PRNG (pure wall-clock / PCM math only).
local M = {
    SAMPLE_RATE = 16000,
    FRAME_SAMPLES = 640,      -- 40ms @ 16kHz
    FRAME_DURATION = 0.040,   -- 40ms
    CROSSFADE_SAMPLES = 64,   -- 4ms @ 16kHz
    HPF_ALPHA = 0.962213,     -- 1st-order RC high-pass @ fc = 100 Hz, fs = 16 kHz
    LPF_6K_B = 0.70710678,    -- 1st-order bilinear Butterworth LPF @ fc = 6 kHz, fs = 16 kHz
    LPF_6K_A = 0.41421356,
    LIMIT_KNEE = 0.75,        -- C1-smooth rational soft limiter knee
    LIMIT_CEIL = 0.98,
    LIMIT_HEADROOM = 0.23,
    JB_MIN_TARGET = 2,
    JB_MAX_TARGET = 8,
    PLC_MAX_FRAMES = 3,
}

local floor, abs, max, min, sqrt, ceil = math.floor, math.abs, math.max, math.min, math.sqrt, math.ceil
local LIMIT_KNEE, LIMIT_HEADROOM = M.LIMIT_KNEE, M.LIMIT_HEADROOM
local FRAME_SAMPLES, FRAME_DURATION, XFADE_N = M.FRAME_SAMPLES, M.FRAME_DURATION, M.CROSSFADE_SAMPLES

-- 7-tap linear-phase anti-aliasing FIR kernel (sum = 1.00, 25..36 dB stopband rejection on 10..24 kHz aliases)
local FIR7_0, FIR7_1, FIR7_2, FIR7_3, FIR7_4, FIR7_5, FIR7_6 = 0.04, 0.12, 0.22, 0.24, 0.22, 0.12, 0.04

-- === 1. Smooth 0.75-Knee Soft Limiter (tanh-style C1 rational curve) ===

function M.soft_limit(x)
    if x > LIMIT_KNEE then
        local d = x - LIMIT_KNEE
        return LIMIT_KNEE + (LIMIT_HEADROOM * d) / (LIMIT_HEADROOM + d)
    elseif x < -LIMIT_KNEE then
        local d = -x - LIMIT_KNEE
        return -(LIMIT_KNEE + (LIMIT_HEADROOM * d) / (LIMIT_HEADROOM + d))
    end
    return x
end

function M.clamp_s16(v)
    if v > 32767 then return 32767 end
    if v < -32768 then return -32768 end
    return v
end

-- === 2. VAD-Gated Lightweight AGC (freezes during silence -> zero noise pumping) ===

function M.new_agc(opts)
    opts = opts or {}
    return {
        gain = tonumber(opts.init_gain) or 1.0,
        target_rms = tonumber(opts.target_rms) or 0.14,
        min_gain = tonumber(opts.min_gain) or 0.6,
        max_gain = tonumber(opts.max_gain) or 2.2,
        attack = tonumber(opts.attack) or 0.25,
        release = tonumber(opts.release) or 0.08,
    }
end

function M.agc_reset(agc)
    if agc then agc.gain = 1.0 end
end

function M.agc_update(agc, pre_rms, is_voice)
    if not agc then return 1.0 end
    if not is_voice or not pre_rms or pre_rms <= 0.003 then
        return agc.gain
    end
    local desired = max(agc.min_gain, min(agc.max_gain, agc.target_rms / max(pre_rms, 0.005)))
    local alpha = (desired < agc.gain) and agc.attack or agc.release
    agc.gain = agc.gain + alpha * (desired - agc.gain)
    return agc.gain
end

-- === 3. Pre-Gain Adaptive Noise-Floor VAD + 1-Frame Pre-Roll + Far-End Echo Suppressor ===

local TX_GATE_MT = {}
TX_GATE_MT.__index = TX_GATE_MT

function M.new_tx_gate(opts)
    opts = opts or {}
    local is_android = (opts.is_android == true)
    return setmetatable({
        base_threshold = tonumber(opts.vad_threshold) or 0.018,
        noise_floor = tonumber(opts.init_noise_floor) or 0.008,
        noise_mult = tonumber(opts.noise_mult) or 2.6,
        noise_margin = tonumber(opts.noise_margin) or 0.004,
        noise_min = 0.002,
        noise_max = 0.055,
        win_min = 1.0, win_max = 0.0, win_frames = 0, win_len = 25,
        vad_hangover_frames = tonumber(opts.vad_hangover_frames) or 8, -- 320ms
        ptt_hangover_frames = tonumber(opts.ptt_hangover_frames) or 4, -- 160ms
        vad_hang = 0, ptt_hang = 0,
        prev_adpcm = nil, prev_rms = 0.0, was_sending = false,
        echo_suppress = (opts.echo_suppress ~= false),
        echo_scale = tonumber(opts.echo_scale) or (is_android and 0.50 or 0.35),
        echo_cap = tonumber(opts.echo_cap) or (is_android and 0.11 or 0.085),
        echo_doubletalk_ratio = tonumber(opts.echo_doubletalk_ratio) or 0.72,
        echo_duck_gain = tonumber(opts.echo_duck_gain) or 0.28,
        far_env = 0.0, far_decay = 0.78, -- ~180ms room reverb tail
        agc = M.new_agc(opts.agc),
        last_eff_thresh = tonumber(opts.vad_threshold) or 0.018,
        last_is_voice = false, last_echo_ducked = false,
    }, TX_GATE_MT)
end

function TX_GATE_MT:reset()
    self.vad_hang, self.ptt_hang = 0, 0
    self.prev_adpcm, self.prev_rms, self.was_sending = nil, 0.0, false
    self.far_env, self.win_min, self.win_max, self.win_frames = 0.0, 1.0, 0.0, 0
    self.last_echo_ducked = false
    M.agc_reset(self.agc)
end

function TX_GATE_MT:set_config(cfg)
    if not cfg then return end
    if tonumber(cfg.vad_threshold) then self.base_threshold = tonumber(cfg.vad_threshold) end
    if cfg.echo_suppress ~= nil then self.echo_suppress = (cfg.echo_suppress == true) end
    if tonumber(cfg.echo_scale) then self.echo_scale = tonumber(cfg.echo_scale) end
end

function TX_GATE_MT:notify_far_end(play_rms)
    local r = tonumber(play_rms) or 0.0
    self.far_env = (r > self.far_env) and r or (self.far_env * 0.7 + r * 0.3)
end

function TX_GATE_MT:decay_far_end()
    self.far_env = self.far_env * self.far_decay
    if self.far_env < 0.001 then self.far_env = 0.0 end
end

-- Evaluate pre-gain frame statistics BEFORE mic_gain & ADPCM encoding.
-- Returns: is_voice, should_send, duck_gain, agc_gain, eff_thresh
function TX_GATE_MT:evaluate(pre_rms, zcr, mode, ptt_held, self_test)
    local r = tonumber(pre_rms) or 0.0
    local z = tonumber(zcr) or 0.1
    local base_t = self.base_threshold or 0.018
    local nf_thresh = self.noise_floor * self.noise_mult + self.noise_margin
    local eff_thresh = max(base_t, nf_thresh)

    local far = self.far_env or 0.0
    local echo_active = self.echo_suppress and (not self_test) and (far > 0.015)
    local double_talk, echo_ducked, duck_gain = false, false, 1.0

    if echo_active then
        local echo_boost = min(self.echo_cap, far * self.echo_scale)
        local boosted = max(eff_thresh, nf_thresh + echo_boost, base_t + echo_boost * 0.85)
        double_talk = (r >= far * self.echo_doubletalk_ratio) and (r >= boosted)
        eff_thresh = boosted
        if (not double_talk) and (r < far * 0.58) then
            duck_gain, echo_ducked = self.echo_duck_gain, true
        end
    end

    local vad_thresh = (z > 0.65) and (eff_thresh * 1.20) or eff_thresh
    local is_voice = (r >= vad_thresh) and ((not echo_active) or double_talk)
    local should_send = false

    if mode == "vad" then
        if is_voice then self.vad_hang = self.vad_hangover_frames end
        if self.vad_hang > 0 then
            should_send = true
            self.vad_hang = self.vad_hang - 1
            if echo_active and (not double_talk) and (not is_voice) and (r < far * 0.55) then
                duck_gain, echo_ducked = self.echo_duck_gain, true
            end
        end
    elseif mode == "ptt" then
        if ptt_held or self_test then self.ptt_hang = self.ptt_hangover_frames end
        if self.ptt_hang > 0 then
            should_send = true
            self.ptt_hang = self.ptt_hang - 1
        end
    else
        self.vad_hang, self.ptt_hang = 0, 0
    end

    -- Adaptive noise floor (fast down, slow up + 1s stationary minimum-statistics window)
    if not echo_active then
        if r < self.noise_floor then
            self.noise_floor = self.noise_floor * 0.82 + r * 0.18
        elseif not is_voice then
            self.noise_floor = self.noise_floor * 0.94 + r * 0.06
        end
        if r < self.win_min then self.win_min = r end
        if r > self.win_max then self.win_max = r end
        self.win_frames = self.win_frames + 1
        if self.win_frames >= self.win_len then
            local stationary = (self.win_min <= self.noise_max)
                and (self.win_max <= max(self.win_min, 0.001) * 1.65)
            if stationary and self.win_min > self.noise_floor then
                self.noise_floor = self.noise_floor * 0.55 + min(self.win_min, self.noise_max) * 0.45
            end
            self.win_min, self.win_max, self.win_frames = 1.0, 0.0, 0
        end
        self.noise_floor = max(self.noise_min, min(self.noise_max, self.noise_floor))
    end

    local agc_gain = M.agc_update(self.agc, r, is_voice and (not echo_ducked))
    self:decay_far_end()
    self.last_eff_thresh, self.last_is_voice, self.last_echo_ducked = eff_thresh, is_voice, echo_ducked
    return is_voice, should_send, duck_gain, agc_gain, eff_thresh
end

-- 1-frame pre-roll commit: emits (prev, prev_rms, cur, cur_rms) on VAD rising edge so 1st syllable is never clipped.
function TX_GATE_MT:commit_frame(adpcm_bin, pre_rms, mode, should_send)
    if should_send then
        local rising_edge = not self.was_sending
        self.was_sending = true
        if rising_edge and mode == "vad" and self.prev_adpcm ~= nil then
            local p_bin, p_rms = self.prev_adpcm, self.prev_rms or pre_rms
            self.prev_adpcm, self.prev_rms = nil, 0.0
            return p_bin, p_rms, adpcm_bin, pre_rms
        end
        self.prev_adpcm, self.prev_rms = nil, 0.0
        return adpcm_bin, pre_rms, nil, nil
    end
    self.was_sending = false
    if mode == "vad" and adpcm_bin ~= nil then
        self.prev_adpcm, self.prev_rms = adpcm_bin, pre_rms or 0.0
    else
        self.prev_adpcm, self.prev_rms = nil, 0.0
    end
    return nil, 0.0, nil, nil
end

-- === 4. Adaptive Jitter Buffer (RFC 3550) + Lightweight PLC + 4ms Crossfade ===

local function adpcm_energy_hint(bin)
    if type(bin) ~= "string" or #bin < 4 then return 0 end
    local b0, b1, b2 = string.byte(bin, 1, 3)
    local vp_u = b0 + b1 * 256
    local vp = vp_u >= 32768 and (vp_u - 65536) or vp_u
    return (b2 or 0) * 256 + abs(vp)
end

local function find_plc_period(last_pcm)
    local best_p, best_err = 128, 1e30
    local base = FRAME_SAMPLES - 32
    for p = 64, 160, 2 do
        local err, ref = 0.0, base - p
        for i = 1, 32, 2 do
            err = err + abs((last_pcm[base + i] or 0.0) - (last_pcm[ref + i] or 0.0))
        end
        if err < best_err then best_err, best_p = err, p end
    end
    return best_p
end

local PLC_GAIN_START = { 0.96, 0.55, 0.22 }
local PLC_GAIN_END   = { 0.55, 0.22, 0.00 }

local JB_MT = {}
JB_MT.__index = JB_MT

function M.new_jitter_buffer(opts)
    opts = opts or {}
    local min_t = max(2, tonumber(opts.min_target) or M.JB_MIN_TARGET)
    local max_t = min(8, tonumber(opts.max_target) or M.JB_MAX_TARGET)
    local init_t = tonumber(opts.init_target) or min_t
    local last_pcm, plc_buf, xfade_tail = {}, {}, {}
    for i = 1, FRAME_SAMPLES do last_pcm[i], plc_buf[i] = 0.0, 0.0 end
    for i = 1, XFADE_N do xfade_tail[i] = 0.0 end
    return setmetatable({
        queue = {}, q_head = 1, q_tail = 0,
        min_target = min_t, max_target = max_t,
        target_f = init_t, target_frames = floor(init_t + 0.5),
        jitter = 0.0, last_pkt_ts = nil, last_burst_frames = 1, cadence_frames = 1.0,
        state = "idle", first_enqueued_ts = 0.0,
        plc_streak = 0, plc_period = 128, plc_phase = 0,
        has_last_pcm = false, need_crossfade = false, need_fade_in = false,
        last_pcm = last_pcm, plc_buf = plc_buf, xfade_tail = xfade_tail,
        pushed_frames = 0, dropped_frames = 0, plc_frames = 0,
    }, JB_MT)
end

function JB_MT:reset()
    self.queue, self.q_head, self.q_tail = {}, 1, 0
    self.state, self.first_enqueued_ts = "idle", 0.0
    self.plc_streak, self.plc_phase = 0, 0
    self.has_last_pcm, self.need_crossfade, self.need_fade_in = false, false, false
    self.last_pkt_ts = nil
    for i = 1, FRAME_SAMPLES do self.last_pcm[i] = 0.0 end
    for i = 1, XFADE_N do self.xfade_tail[i] = 0.0 end
end

function JB_MT:queued_count() return self.q_tail - self.q_head + 1 end
function JB_MT:is_playing() return self.state == "playing" end

function JB_MT:_compact_if_needed()
    if self.q_head > self.q_tail then
        self.q_head, self.q_tail = 1, 0
    elseif self.q_head > 32 then
        local dst = 0
        for i = self.q_head, self.q_tail do dst = dst + 1; self.queue[dst] = self.queue[i] end
        for i = dst + 1, self.q_tail do self.queue[i] = nil end
        self.q_head, self.q_tail = 1, dst
    end
end

function JB_MT:_drop_quietest_old_frame()
    local cnt = self:queued_count()
    if cnt <= 0 then return end
    local scan_end = self.q_head + max(0, floor(cnt / 2) - 1)
    local best_i, best_score = self.q_head, adpcm_energy_hint(self.queue[self.q_head])
    for i = self.q_head + 1, scan_end do
        local sc = adpcm_energy_hint(self.queue[i])
        if sc < best_score then best_score, best_i = sc, i end
    end
    for i = best_i, self.q_head + 1, -1 do self.queue[i] = self.queue[i - 1] end
    self.queue[self.q_head] = nil
    self.q_head = self.q_head + 1
    self.dropped_frames = self.dropped_frames + 1
    self:_compact_if_needed()
end

-- RFC 3550 Section A.8 jitter estimator & dynamic 2..8 frame target convergence.
function JB_MT:observe_packet_arrival(now, burst_frames)
    local bf = max(1, min(4, tonumber(burst_frames) or 1))
    if self.last_pkt_ts ~= nil then
        local dt = now - self.last_pkt_ts
        if dt > 0.0 and dt < 0.60 then
            local d = abs(dt - (self.last_burst_frames or 1) * FRAME_DURATION)
            self.jitter = self.jitter + (d - self.jitter) / 16.0
        elseif dt >= 0.60 then
            self.jitter = self.jitter * 0.75
        end
    end
    self.last_pkt_ts, self.last_burst_frames = now, bf
    self.cadence_frames = (bf > self.cadence_frames)
        and (self.cadence_frames * 0.5 + bf * 0.5)
        or (self.cadence_frames * 0.90 + bf * 0.10)

    local cadence_floor = max(self.min_target, ceil(self.cadence_frames - 0.05))
    local eff_jitter = max(0.0, self.jitter - 0.004)
    local jitter_margin = (eff_jitter > 0.0) and ceil((eff_jitter * 2.5) / FRAME_DURATION) or 0
    local desired = max(self.min_target, min(self.max_target, cadence_floor + jitter_margin))
    local alpha = (desired > self.target_f) and 0.35 or 0.08
    self.target_f = self.target_f + alpha * (desired - self.target_f)
    self.target_frames = max(self.min_target, min(self.max_target, floor(self.target_f + 0.5)))
end

function JB_MT:push_frame(adpcm_bin, now, is_pkt_start, burst_frames)
    if type(adpcm_bin) ~= "string" or #adpcm_bin < 6 then return false end
    if is_pkt_start ~= false then self:observe_packet_arrival(now, burst_frames or 1) end
    local max_q = min(12, max(self.target_frames + 4, 10))
    while self:queued_count() >= max_q do self:_drop_quietest_old_frame() end
    if self:queued_count() == 0 then self.first_enqueued_ts = now end
    self.q_tail = self.q_tail + 1
    self.queue[self.q_tail] = adpcm_bin
    self.pushed_frames = self.pushed_frames + 1
    if self.state == "idle" then
        self.state, self.need_fade_in = "buffering", true
    end
    return true
end

function JB_MT:can_play(now)
    if self.state == "playing" then return true end
    local cnt = self:queued_count()
    if cnt <= 0 then self.state = "idle"; return false end
    local max_wait = max(0.055, self.target_frames * 0.035)
    if cnt >= self.target_frames or ((now - (self.first_enqueued_ts or now)) >= max_wait) then
        self.state, self.need_fade_in, self.plc_streak = "playing", true, 0
        return true
    end
    return false
end

function JB_MT:pop_frame(now, allow_plc)
    if not self:can_play(now) then return "idle" end
    if self:queued_count() > 0 then
        local bin = self.queue[self.q_head]
        self.queue[self.q_head] = nil
        self.q_head = self.q_head + 1
        self:_compact_if_needed()
        local fi, xf = self.need_fade_in, self.need_crossfade
        self.need_fade_in, self.need_crossfade, self.plc_streak = false, false, 0
        return "frame", bin, fi, xf
    end
    if allow_plc and self.has_last_pcm and self.plc_streak < M.PLC_MAX_FRAMES then
        self.plc_streak = self.plc_streak + 1
        local plc_rms = self:_synthesize_plc(self.plc_streak)
        self.plc_frames = self.plc_frames + 1
        self.need_crossfade = true
        if self.plc_streak >= M.PLC_MAX_FRAMES then
            self.state, self.has_last_pcm, self.need_crossfade = "idle", false, false
        end
        return "plc", self.plc_buf, plc_rms
    end
    if allow_plc then
        self.state, self.plc_streak, self.need_crossfade = "idle", 0, false
    end
    return "idle"
end

function JB_MT:record_played_pcm(pcm_norm)
    local dst = self.last_pcm
    for i = 1, FRAME_SAMPLES do dst[i] = pcm_norm[i] or 0.0 end
    self.plc_phase, self.has_last_pcm = 0, true
end

function JB_MT:_synthesize_plc(streak)
    local last, out, tail = self.last_pcm, self.plc_buf, self.xfade_tail
    if streak == 1 then
        self.plc_period = find_plc_period(last)
        self.plc_phase = 0
    end
    local p, phase = self.plc_period or 128, self.plc_phase or 0
    local start_i = FRAME_SAMPLES - p
    local g0, g1 = PLC_GAIN_START[streak] or 0.22, PLC_GAIN_END[streak] or 0.0
    local dg, sum_sq = (g1 - g0) / FRAME_SAMPLES, 0.0

    for i = 1, FRAME_SAMPLES do
        local src_idx = start_i + ((phase + i - 1) % p) + 1
        local s = (last[src_idx] or 0.0) * (g0 + dg * (i - 1))
        if streak == 1 and i <= XFADE_N then
            local w = (i - 1) / XFADE_N
            s = s * (0.25 + 0.75 * w) + (last[FRAME_SAMPLES] or 0.0) * (1.0 - w) * 0.25
        end
        out[i] = s
        sum_sq = sum_sq + s * s
    end

    phase = (phase + FRAME_SAMPLES) % p
    self.plc_phase = phase
    for i = 1, XFADE_N do
        tail[i] = (last[start_i + ((phase + i - 1) % p) + 1] or 0.0) * g1
    end
    return sqrt(sum_sq / FRAME_SAMPLES)
end

function JB_MT:smooth_decoded_pcm(pcm_norm, fade_in, crossfade)
    if crossfade then
        local tail = self.xfade_tail
        for i = 1, XFADE_N do
            local w = i / XFADE_N
            pcm_norm[i] = (tail[i] or 0.0) * (1.0 - w) + (pcm_norm[i] or 0.0) * w
        end
    elseif fade_in then
        for i = 1, XFADE_N do
            pcm_norm[i] = (pcm_norm[i] or 0.0) * (i / XFADE_N)
        end
    end
    self:record_played_pcm(pcm_norm)
end

-- === 5. Android Anti-Aliasing 7-Tap FIR Decimator + Continuous Fractional Phase Accumulator ===

local RESAMP_MT = {}
RESAMP_MT.__index = RESAMP_MT

function M.new_resampler(in_rate)
    local sr = tonumber(in_rate)
    if not sr or sr <= 0 then sr = M.SAMPLE_RATE end
    return setmetatable({
        in_rate = sr, ratio = sr / M.SAMPLE_RATE,
        d1 = 0.0, d2 = 0.0, d3 = 0.0, d4 = 0.0, d5 = 0.0, d6 = 0.0,
        prev_y = 0.0, phase = 1.0,
    }, RESAMP_MT)
end

function RESAMP_MT:reset(in_rate)
    if in_rate ~= nil then
        local sr = tonumber(in_rate)
        if not sr or sr <= 0 then sr = M.SAMPLE_RATE end
        self.in_rate = sr
        self.ratio = sr / M.SAMPLE_RATE
    end
    self.d1, self.d2, self.d3, self.d4, self.d5, self.d6 = 0.0, 0.0, 0.0, 0.0, 0.0, 0.0
    self.prev_y, self.phase = 0.0, 1.0
end

local function resamp_run(self, is_sd, src, n, multi, out_ring)
    if n <= 0 then return 0 end
    local written = 0
    if self.in_rate == M.SAMPLE_RATE then
        for i = 0, n - 1 do
            local s = is_sd and (multi and src:getSample(i, 1) or src:getSample(i)) or (src[i + 1] or 0.0)
            out_ring:push(M.clamp_s16(floor(s * 32767.0 + 0.5)))
            written = written + 1
        end
        return written
    end

    local ratio = self.ratio
    local use_fir = (self.in_rate > M.SAMPLE_RATE)
    local d1, d2, d3, d4, d5, d6 = self.d1, self.d2, self.d3, self.d4, self.d5, self.d6
    local prev_y, phase = self.prev_y, self.phase

    for i = 0, n - 1 do
        local x = is_sd and (multi and src:getSample(i, 1) or src:getSample(i)) or (src[i + 1] or 0.0)
        local fy = x
        if use_fir then
            fy = FIR7_0 * d6 + FIR7_1 * d5 + FIR7_2 * d4 + FIR7_3 * d3 + FIR7_4 * d2 + FIR7_5 * d1 + FIR7_6 * x
            d6, d5, d4, d3, d2, d1 = d5, d4, d3, d2, d1, x
        end
        phase = phase - 1.0
        while phase <= 0.0 do
            local out_s = prev_y + (fy - prev_y) * (1.0 + phase)
            out_ring:push(M.clamp_s16(floor(out_s * 32767.0 + 0.5)))
            written = written + 1
            phase = phase + ratio
        end
        prev_y = fy
    end

    self.d1, self.d2, self.d3, self.d4, self.d5, self.d6 = d1, d2, d3, d4, d5, d6
    self.prev_y, self.phase = prev_y, phase
    return written
end

function RESAMP_MT:process_array(samples, n_samples, out_ring)
    return resamp_run(self, false, samples, n_samples or #samples, false, out_ring)
end

function RESAMP_MT:process_sounddata(sd, ch, out_ring)
    return resamp_run(self, true, sd, sd:getSampleCount(), ch and ch > 1, out_ring)
end

-- === 6. Zero-GC Fixed-Capacity PCM Ring Buffer (Android Main Thread) ===

local RING_MT = {}
RING_MT.__index = RING_MT

function M.new_pcm_ring(capacity)
    local cap = max(FRAME_SAMPLES * 2, tonumber(capacity) or (FRAME_SAMPLES * 6))
    local data = {}
    for i = 1, cap do data[i] = 0 end
    return setmetatable({ data = data, cap = cap, head = 1, tail = 1, count = 0 }, RING_MT)
end

function RING_MT:clear() self.head, self.tail, self.count = 1, 1, 0 end

function RING_MT:push(sample)
    if self.count >= self.cap then
        self.head = (self.head % self.cap) + 1
        self.count = self.count - 1
    end
    self.data[self.tail] = sample
    self.tail = (self.tail % self.cap) + 1
    self.count = self.count + 1
end

function RING_MT:pop_frame(dst_arr, n)
    n = n or FRAME_SAMPLES
    if self.count < n then return false end
    local data, cap, h = self.data, self.cap, self.head
    for i = 1, n do
        dst_arr[i] = data[h]
        h = (h == cap) and 1 or (h + 1)
    end
    self.head, self.count = h, self.count - n
    return true
end

function RING_MT:trim_to(max_samples)
    if self.count <= max_samples then return end
    local drop = self.count - max_samples
    self.head = ((self.head - 1 + drop) % self.cap) + 1
    self.count = max_samples
end

return M
