-- Comprehensive Unit Tests for P1-3: Voice DSP, Soft Limiter, Adaptive Jitter Buffer, PLC,
-- Pre-Gain Adaptive VAD + Pre-Roll, Far-End Echo Suppression, 7-Tap FIR Resampler,
-- Android 8-Slot SoundData Pool, and WinMM Self-Healing / 1.5s Watchdog / Strict FIFO Cursor.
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

local fake_clock = 100.0
local mock_os = "Windows"
_G.love = {
    timer = { getTime = function() return fake_clock end },
    system = { getOS = function() return mock_os end },
    filesystem = { getSaveDirectory = function() return "." end },
}

local dsp = require("kr_mp.voice_dsp")
local codec = require("kr_mp.voice_codec")
local winmm_mod = require("kr_mp.voice_winmm")
local voice = require("kr_mp.voice")

local ok_ffi, ffi = pcall(require, "ffi")
local ok_bit, bit = pcall(require, "bit")

local function make_sine_pcm(freq_hz, amp, n, rate, phase0)
    n = n or codec.FRAME_SAMPLES
    rate = rate or codec.SAMPLE_RATE
    phase0 = phase0 or 0.0
    local arr = {}
    for i = 1, n do
        local s = amp * math.sin(2.0 * math.pi * freq_hz * (i - 1) / rate + phase0)
        arr[i] = dsp.clamp_s16(math.floor(s * 32767.0 + 0.5))
    end
    return arr
end

local function make_sine_float(freq_hz, amp, n, rate, phase0)
    n = n or codec.FRAME_SAMPLES
    rate = rate or codec.SAMPLE_RATE
    phase0 = phase0 or 0.0
    local arr = {}
    for i = 1, n do
        arr[i] = amp * math.sin(2.0 * math.pi * freq_hz * (i - 1) / rate + phase0)
    end
    return arr
end

local function rms_arr(arr, scale)
    scale = scale or 1.0
    local s = 0.0
    for i = 1, #arr do
        local v = (arr[i] or 0) * scale
        s = s + v * v
    end
    return math.sqrt(s / math.max(1, #arr))
end

-- Unmodified v2.5.13 reference IMA-ADPCM encode/decode for wire-compatibility verification
local function legacy_v2513_encode(pcm_arr)
    local n = codec.FRAME_SAMPLES
    local valpred = pcm_arr[1] or 0
    local index = 0
    local vp_u = valpred < 0 and (valpred + 65536) or valpred
    local out = { string.char(vp_u % 256), string.char(math.floor(vp_u / 256) % 256), string.char(index), "\0" }
    local step, low_nib = codec.STEP_TABLE[1], 0
    for i = 0, n - 1 do
        local diff = (pcm_arr[i + 1] or 0) - valpred
        local sign = 0
        if diff < 0 then sign = 8; diff = -diff end
        local delta, vpdiff = 0, math.floor(step / 8)
        if diff >= step then delta = 4; diff = diff - step; vpdiff = vpdiff + step end
        if diff >= math.floor(step / 2) then delta = delta + 2; diff = diff - math.floor(step / 2); vpdiff = vpdiff + math.floor(step / 2) end
        if diff >= math.floor(step / 4) then delta = delta + 1; vpdiff = vpdiff + math.floor(step / 4) end
        valpred = dsp.clamp_s16(sign ~= 0 and (valpred - vpdiff) or (valpred + vpdiff))
        local code = delta + sign
        index = math.max(0, math.min(88, index + codec.INDEX_TABLE[code + 1]))
        step = codec.STEP_TABLE[index + 1]
        if (i % 2) == 0 then low_nib = code else out[#out + 1] = string.char(low_nib + code * 16) end
    end
    return table.concat(out)
end

local function legacy_v2513_decode(bin)
    local b0, b1, b2 = string.byte(bin, 1, 3)
    local vp_u = b0 + b1 * 256
    local valpred = vp_u >= 32768 and (vp_u - 65536) or vp_u
    local index = math.max(0, math.min(88, b2))
    local step = codec.STEP_TABLE[index + 1]
    local out = {}
    for i = 0, codec.FRAME_SAMPLES - 1 do
        local bv = string.byte(bin, 5 + math.floor(i / 2)) or 0
        local code = ((i % 2) == 0) and (bv % 16) or math.floor(bv / 16)
        local sign = (code >= 8) and 8 or 0
        local delta = code % 8
        local vpdiff = math.floor(step / 8)
        if delta >= 4 then vpdiff = vpdiff + step; delta = delta - 4 end
        if delta >= 2 then vpdiff = vpdiff + math.floor(step / 2); delta = delta - 2 end
        if delta >= 1 then vpdiff = vpdiff + math.floor(step / 4) end
        valpred = dsp.clamp_s16(sign ~= 0 and (valpred - vpdiff) or (valpred + vpdiff))
        index = math.max(0, math.min(88, index + codec.INDEX_TABLE[code + 1]))
        step = codec.STEP_TABLE[index + 1]
        out[i + 1] = valpred / 32768.0
    end
    return out
end

-- ============================================================================
-- 1. 100Hz HPF, 0.75-Knee Soft Limiter, 6kHz Decode LPF, VAD-Gated AGC
-- ============================================================================
do
-- 1a. Soft limiter transparency, C1 continuity, symmetry, strict < 0.98 bound
check(dsp.soft_limit(0.0) == 0.0, "soft_limit(0) == 0")
check(dsp.soft_limit(0.5) == 0.5 and dsp.soft_limit(-0.75) == -0.75, "soft_limit transparent inside [-0.75, 0.75]")
local eps = 1e-6
local slope_right = (dsp.soft_limit(0.75 + eps) - 0.75) / eps
check(math.abs(slope_right - 1.0) < 1e-4, "soft_limit C1 continuous slope=1.0 at knee 0.75 (got " .. tostring(slope_right) .. ")")
check(math.abs(dsp.soft_limit(2.0) + dsp.soft_limit(-2.0)) < 1e-12, "soft_limit is odd-symmetric")
check(dsp.soft_limit(1.0) > 0.75 and dsp.soft_limit(1.0) < 0.90, "soft_limit(1.0) gently compressed")
check(dsp.soft_limit(2.0) > dsp.soft_limit(1.0) and dsp.soft_limit(10.0) > dsp.soft_limit(2.0), "soft_limit strictly monotonic")
check(dsp.soft_limit(10.0) < 0.98 and dsp.soft_limit(-10.0) > -0.98, "soft_limit strictly bounded inside (-0.98, 0.98)")

-- 1b. 100Hz HPF rejects DC & 50Hz mains hum while preserving 1kHz speech
local st_dc = { hp_x = 0, hp_y = 0, step_idx = 0 }
local dc_pcm = {}
for i = 1, 640 do dc_pcm[i] = 16000 end
codec.preprocess_pcm_array(st_dc, dc_pcm)
local rms_dc = codec.preprocess_pcm_array(st_dc, dc_pcm)
check(rms_dc < 0.01, "100Hz HPF kills steady DC offset (rms=" .. tostring(rms_dc) .. ")")

local st_50 = { hp_x = 0, hp_y = 0, step_idx = 0 }
local hum_50 = make_sine_pcm(50, 0.5, 640, 16000)
local rms_in_50 = rms_arr(hum_50, 1 / 32768.0)
codec.preprocess_pcm_array(st_50, hum_50) -- settle transient
local rms_out_50 = codec.preprocess_pcm_array(st_50, hum_50)
check(rms_out_50 / rms_in_50 < 0.52, "100Hz HPF attenuates 50Hz hum by >5.5dB (ratio=" .. string.format("%.3f", rms_out_50 / rms_in_50) .. ")")

local st_1k = { hp_x = 0, hp_y = 0, step_idx = 0 }
local tone_1k = make_sine_pcm(1000, 0.5, 640, 16000)
local rms_in_1k = rms_arr(tone_1k, 1 / 32768.0)
codec.preprocess_pcm_array(st_1k, tone_1k)
local rms_out_1k = codec.preprocess_pcm_array(st_1k, tone_1k)
check(rms_out_1k / rms_in_1k > 0.94, "100Hz HPF passes 1kHz speech cleanly (ratio=" .. string.format("%.3f", rms_out_1k / rms_in_1k) .. ")")

-- 1c. 6kHz decode LPF preserves 1kHz speech while suppressing 7.5kHz HF hiss
local bin_1k = legacy_v2513_encode(make_sine_pcm(1000, 0.4, 640, 16000))
local bin_75k = legacy_v2513_encode(make_sine_pcm(7500, 0.4, 640, 16000))
local raw_1k = legacy_v2513_decode(bin_1k)
local raw_75k = legacy_v2513_decode(bin_75k)
local dec_st1, dec_st2 = codec.new_dec_state(), codec.new_dec_state()
local out_1k, out_75k = {}, {}
codec.decode_to_norm_array(bin_1k, 1.0, dec_st1, out_1k)
codec.decode_to_norm_array(bin_75k, 1.0, dec_st2, out_75k)
local ratio_1k = rms_arr(out_1k) / rms_arr(raw_1k)
local ratio_75k = rms_arr(out_75k) / rms_arr(raw_75k)
check(ratio_1k > 0.92, "6kHz decode LPF passes 1kHz speech (ratio=" .. string.format("%.3f", ratio_1k) .. ")")
check(ratio_75k < 0.35, "6kHz decode LPF softens 7.5kHz ADPCM hiss (ratio=" .. string.format("%.3f", ratio_75k) .. ")")

-- 1d. VAD-gated AGC freezes during silence, lifts quiet mics, pulls down loud shouts
local agc = dsp.new_agc()
for _ = 1, 20 do dsp.agc_update(agc, 0.015, false) end
check(agc.gain == 1.0, "VAD-gated AGC strictly freezes gain during silence (zero noise pumping)")
for _ = 1, 30 do dsp.agc_update(agc, 0.04, true) end
check(agc.gain > 1.7 and agc.gain <= 2.2, "VAD-gated AGC boosts quiet speech smoothly (gain=" .. string.format("%.2f", agc.gain) .. ")")
for _ = 1, 15 do dsp.agc_update(agc, 0.45, true) end
check(agc.gain < 0.72 and agc.gain >= 0.6, "VAD-gated AGC pulls down loud shout quickly (gain=" .. string.format("%.2f", agc.gain) .. ")")
end

-- ============================================================================
-- 2. Bit-Identical Wire Interop: PC FFI <-> Android Lua <-> Legacy v2.5.13
-- ============================================================================
local speech_pcm = make_sine_pcm(440, 0.35, 640, 16000)
local st_lua = { hp_x = 0, hp_y = 0, step_idx = 0 }
local bin_lua, pre_lua = codec.encode_pcm_array(st_lua, speech_pcm, 1.0)
local b64_lua = codec.b64_encode(bin_lua)
do
check(#bin_lua == 324 and #b64_lua == 432, "Encoded frame is exact 324B binary / 432-char Base64")
check(codec.b64_decode(b64_lua) == bin_lua, "RFC 4648 Base64 roundtrip is bit-exact")

-- Cross-verify legacy v2.5.13 decoder reads v2.6.0 frame cleanly
local leg_dec = legacy_v2513_decode(bin_lua)
local leg_rms = rms_arr(leg_dec)
check(leg_rms > 0.18 and leg_rms < 0.32, "Unmodified v2.5.13 decoder cleanly decodes v2.6.0 frame (rms=" .. string.format("%.3f", leg_rms) .. ")")

-- Overdriven 200% mic gain + loud shout never hard-clips to +/-32767
local shout_pcm = make_sine_pcm(500, 0.95, 640, 16000)
local st_shout = { hp_x = 0, hp_y = 0, step_idx = 0 }
local bin_shout = codec.encode_pcm_array(st_shout, shout_pcm, 2.0)
local dec_shout = {}
codec.decode_to_norm_array(bin_shout, 1.8, codec.new_dec_state(), dec_shout)
local max_peak = 0.0
for i = 1, #dec_shout do
    local a = math.abs(dec_shout[i])
    if a > max_peak then max_peak = a end
end
check(max_peak < 0.985, "200% mic + 180% peer shout soft-limited smoothly without hard clip (peak=" .. string.format("%.4f", max_peak) .. ")")

if ok_ffi and ok_bit then
    local pcm_c = ffi.new("int16_t[?]", 640)
    for i = 0, 639 do pcm_c[i] = speech_pcm[i + 1] end
    local enc_out = ffi.new("uint8_t[?]", 324)
    local st_ffi = { hp_x = 0, hp_y = 0, step_idx = 0 }
    local bin_ffi, pre_ffi = codec.encode_pcm_ptr(st_ffi, ffi, bit, pcm_c, 640, 1.0, enc_out)
    check(bin_ffi == bin_lua, "PC FFI encode_pcm_ptr & Android Lua encode_pcm_array are bit-for-bit IDENTICAL")
    check(math.abs(pre_ffi - pre_lua) < 1e-9, "PC FFI & Android Lua pre-gain RMS match identically")

    local out_c = ffi.new("int16_t[?]", 640)
    local dec_lua_out = {}
    codec.decode_to_norm_array(bin_ffi, 1.2, codec.new_dec_state(), dec_lua_out)
    local ns_c = codec.decode_to_pcm_ptr(ffi, bit, bin_ffi, out_c, 1.2, codec.new_dec_state())
    check(ns_c == 640, "decode_to_pcm_ptr decodes full 640 samples")
    local max_diff = 0
    for i = 0, 639 do
        local expect = dsp.clamp_s16(math.floor(dec_lua_out[i + 1] * 32767.0 + 0.5))
        local d = math.abs(tonumber(out_c[i]) - expect)
        if d > max_diff then max_diff = d end
    end
    check(max_diff == 0, "PC FFI decode_to_pcm_ptr & Android Lua decode_to_norm_array match bit-for-bit")
end
end

-- ============================================================================
-- 3. Adaptive Jitter Buffer (RFC 3550) + Lightweight PLC + 4ms Crossfade
-- ============================================================================
do
local jb = dsp.new_jitter_buffer()
local t = 10.0

-- 3a. Clean 40ms LAN arrival stays compact at target = 2
for _ = 1, 20 do
    jb:push_frame(bin_lua, t, true, 1)
    t = t + 0.040
end
check(jb.target_frames == 2, "Steady 40ms LAN keeps target_frames == 2 (got " .. tostring(jb.target_frames) .. ")")

-- 3b. Heavy jitter + 120ms weak-net 3-frame bursts dynamically expand target_frames into [3..8]
jb:reset()
local jitter_deltas = { 0.05, 0.21, 0.04, 0.24, 0.06, 0.22, 0.05, 0.25, 0.07, 0.23, 0.05, 0.22 }
for _, d in ipairs(jitter_deltas) do
    t = t + d
    jb:push_frame(bin_lua, t, true, 3)
    jb:push_frame(bin_lua, t, false, 3)
    jb:push_frame(bin_lua, t, false, 3)
end
local expanded_target = jb.target_frames
check(expanded_target >= 4 and expanded_target <= 8,
    "Jittery 120ms bursts expand target_frames smoothly into 4..8 (got " .. tostring(expanded_target) .. ")")

-- 3c. Returning to clean 40ms smoothly contracts target_frames back down
for _ = 1, 80 do
    t = t + 0.040
    jb:push_frame(bin_lua, t, true, 1)
    jb:pop_frame(t, false)
end
check(jb.target_frames < expanded_target and jb.target_frames >= 2,
    "Stable LAN recovery contracts target_frames smoothly (" .. tostring(expanded_target) .. " -> " .. tostring(jb.target_frames) .. ")")

-- 3d. Smart backlog overflow prefers dropping quiet frames over loud voiced frames
local jb_drop = dsp.new_jitter_buffer({ init_target = 2 })
local quiet_bin = legacy_v2513_encode(make_sine_pcm(400, 0.002, 640, 16000))
local loud_bin  = legacy_v2513_encode(make_sine_pcm(400, 0.60, 640, 16000))
local td = 50.0
jb_drop:push_frame(loud_bin, td, true, 1)
jb_drop:push_frame(quiet_bin, td + 0.04, true, 1) -- quiet frame sitting in oldest half
for k = 2, 12 do
    jb_drop:push_frame(loud_bin, td + k * 0.04, true, 1)
end
local popped_quiet = 0
while jb_drop:queued_count() > 0 do
    local act, d = jb_drop:pop_frame(td + 1.0, false)
    if act == "frame" and d == quiet_bin then popped_quiet = popped_quiet + 1 end
end
check(popped_quiet == 0 and jb_drop.dropped_frames > 0,
    "Jitter buffer overflow prefers dropping quiet frame while preserving voiced syllables")

-- 3e. Lightweight PLC: max 3 frames, smooth monotonic decay to 0, 4ms fade-in & recovery crossfade
local jb_plc = dsp.new_jitter_buffer({ init_target = 2 })
local voice_200 = make_sine_float(200, 0.5, 640, 16000)
local bin_200 = legacy_v2513_encode(make_sine_pcm(200, 0.5, 640, 16000))
jb_plc:push_frame(bin_200, 1.00, true, 1)
jb_plc:push_frame(bin_200, 1.04, true, 1)
local act1, f1, fi1, xf1 = jb_plc:pop_frame(1.04, true)
check(act1 == "frame" and fi1 == true and xf1 == false, "Talkspurt start requests 4ms fade-in")
local dec_f1 = {}
codec.decode_to_norm_array(f1, 1.0, codec.new_dec_state(), dec_f1)
jb_plc:smooth_decoded_pcm(dec_f1, fi1, xf1)
check(math.abs(dec_f1[1]) < 0.05, "4ms fade-in smoothly ramps talkspurt start from near-zero")

-- Drain 2nd real frame, record crisp known waveform into last_pcm, then trigger underrun
jb_plc:pop_frame(1.08, true)
jb_plc:record_played_pcm(voice_200)

local p1_act, p1_buf, p1_rms = jb_plc:pop_frame(1.12, true)
local p1_copy = {}
for i = 1, 640 do p1_copy[i] = p1_buf[i] end
local p2_act, p2_buf, p2_rms = jb_plc:pop_frame(1.16, true)
local p3_act, p3_buf, p3_rms = jb_plc:pop_frame(1.20, true)
local p3_end = math.abs(p3_buf[640])
local p4_act = jb_plc:pop_frame(1.24, true)

check(p1_act == "plc" and p2_act == "plc" and p3_act == "plc" and p4_act == "idle",
    "PLC synthesizes at most 3 consecutive frames then cleanly returns to idle")
check(p1_rms > p2_rms and p2_rms > p3_rms and p3_rms > 0.01,
    string.format("PLC RMS decays smoothly across 3 frames (%.3f > %.3f > %.3f)", p1_rms, p2_rms, p3_rms))
check(p3_end < 0.01, "PLC frame 3 fades completely to 0.0 at final sample (end=" .. string.format("%.5f", p3_end) .. ")")
check(math.abs(p1_copy[1] - voice_200[640]) < 0.15, "PLC frame 1 starts smoothly without click jump from last_pcm[640]")

-- Recovery crossfade after 1 PLC frame
local jb_xf = dsp.new_jitter_buffer({ init_target = 2 })
jb_xf:push_frame(bin_200, 2.00, true, 1)
jb_xf:push_frame(bin_200, 2.04, true, 1)
jb_xf:pop_frame(2.04, true); jb_xf:pop_frame(2.08, true)
jb_xf:record_played_pcm(make_sine_float(200, 0.5, 640, 16000))
local x_act = jb_xf:pop_frame(2.12, true)
check(x_act == "plc", "Triggered 1 PLC frame before recovery")
jb_xf:push_frame(bin_200, 2.15, true, 1)
local r_act, _, r_fi, r_xf = jb_xf:pop_frame(2.16, true)
check(r_act == "frame" and r_xf == true and r_fi == false, "First real frame after PLC requests 4ms crossfade")
local raw_rec = {}
for i = 1, 640 do raw_rec[i] = -0.6 end -- intentionally opposite step to test crossfade smoothing
local tail_s1 = jb_xf.xfade_tail[1]
jb_xf:smooth_decoded_pcm(raw_rec, false, true)
check(math.abs(raw_rec[1] - tail_s1) < 0.03 and math.abs(raw_rec[64] - (-0.6)) < 1e-6,
    "4ms recovery crossfade smoothly blends PLC tail into incoming real frame")
end

-- ============================================================================
-- 4. Pre-Gain Adaptive Noise-Floor VAD + 1-Frame Pre-Roll + Far-End Echo Suppression
-- ============================================================================
do
-- 4a. Pre-gain RMS is 100% invariant to mic_gain (0.4x vs 1.0x vs 2.0x)
local fan_pcm = make_sine_pcm(320, 0.025, 640, 16000)
local _, pre_g04 = codec.encode_pcm_array({ hp_x = 0, hp_y = 0, step_idx = 0 }, fan_pcm, 0.4)
local _, pre_g10 = codec.encode_pcm_array({ hp_x = 0, hp_y = 0, step_idx = 0 }, fan_pcm, 1.0)
local _, pre_g20 = codec.encode_pcm_array({ hp_x = 0, hp_y = 0, step_idx = 0 }, fan_pcm, 2.0)
check(math.abs(pre_g04 - pre_g10) < 1e-9 and math.abs(pre_g10 - pre_g20) < 1e-9,
    "Pre-gain VAD RMS is completely independent of mic_gain slider (0.4x / 1.0x / 2.0x)")

-- 4b. Adaptive noise floor learns constant loud fan (0.032 > base 0.018) and gates it out!
local gate = dsp.new_tx_gate({ vad_threshold = 0.018, echo_suppress = true })
local fan_open_late = false
for k = 1, 45 do
    local _, send_f = gate:evaluate(0.032, 0.12, "vad", false, false)
    if k >= 38 and send_f then fan_open_late = true end
end
check(not fan_open_late and gate.noise_floor > 0.018,
    "Adaptive noise-floor VAD learns steady 0.032 fan noise and closes mic (nf=" .. string.format("%.4f", gate.noise_floor) .. ")")
local is_v_sp, send_sp = gate:evaluate(0.14, 0.12, "vad", false, false)
check(is_v_sp and send_sp, "Human speech (0.14) cleanly triggers VAD over adapted fan noise floor")

-- 4c. Modulated continuous speech does NOT pollute noise_floor
local gate_mod = dsp.new_tx_gate({ vad_threshold = 0.018 })
for k = 1, 60 do
    local r = ((k % 3) == 0) and 0.04 or 0.16
    gate_mod:evaluate(r, 0.12, "vad", false, false)
end
check(gate_mod.noise_floor < 0.015, "Modulated speech does not drag noise_floor up (nf=" .. string.format("%.4f", gate_mod.noise_floor) .. ")")

-- 4d. 1-Frame Pre-Roll prevents clipping first syllable on VAD rising edge
local gate_pr = dsp.new_tx_gate({ vad_threshold = 0.018 })
local _, s0 = gate_pr:evaluate(0.008, 0.1, "vad", false, false)
local c0 = gate_pr:commit_frame("FRAME_PRE_ROLL", 0.008, "vad", s0)
check(c0 == nil, "Silent frame before speech is buffered in pre-roll and not emitted")
local _, s1 = gate_pr:evaluate(0.14, 0.1, "vad", false, false)
local em1, _, em2 = gate_pr:commit_frame("FRAME_TRIGGER", 0.14, "vad", s1)
check(em1 == "FRAME_PRE_ROLL" and em2 == "FRAME_TRIGGER",
    "VAD rising edge emits BOTH pre-roll frame and trigger frame in chronological order")
local _, s2 = gate_pr:evaluate(0.14, 0.1, "vad", false, false)
local em3, _, em4 = gate_pr:commit_frame("FRAME_NEXT", 0.14, "vad", s2)
check(em3 == "FRAME_NEXT" and em4 == nil, "Subsequent speech frames emit single frame without duplicating pre-roll")

-- 4e. Far-end playback energy-aware echo suppression (blocks echo leak, preserves double-talk, bypasses self_test)
local gate_ec = dsp.new_tx_gate({ vad_threshold = 0.018, is_android = true, echo_suppress = true })
gate_ec:notify_far_end(0.24)
local ec_v, ec_send, ec_duck = gate_ec:evaluate(0.065, 0.12, "vad", false, false)
check((not ec_v) and (not ec_send) and ec_duck < 0.5,
    "Far-end playback suppresses speakerphone echo leak (0.065 vs far 0.24)")
gate_ec:notify_far_end(0.24)
local dt_v, dt_send, dt_duck = gate_ec:evaluate(0.20, 0.12, "vad", false, false)
check(dt_v and dt_send and dt_duck == 1.0,
    "Loud near-end double-talk (0.20 vs far 0.24) passes cleanly without attenuation")
gate_ec:notify_far_end(0.24)
local st_v, st_send = gate_ec:evaluate(0.065, 0.12, "vad", false, true)
check(st_v and st_send, "Echo suppression bypassed cleanly during self_test loopback")

-- 4f. Unified 4-frame (160ms) PTT hangover
local gate_ptt = dsp.new_tx_gate()
local _, p_on = gate_ptt:evaluate(0.01, 0.1, "ptt", true, false)
check(p_on == true, "PTT active while held")
local hang_sent = 0
for _ = 1, 5 do
    local _, ps = gate_ptt:evaluate(0.01, 0.1, "ptt", false, false)
    if ps then hang_sent = hang_sent + 1 end
end
check(hang_sent == 3, "PTT sustains 4 total frames (held + 3 release hangover = 160ms) then cuts cleanly")
end

-- ============================================================================
-- 5. Android 7-Tap Anti-Aliasing FIR Resampler, Continuous Phase & 8-Slot Pool
-- ============================================================================
do
-- 5a. Anti-aliasing rejection on 48kHz -> 16kHz (12kHz & 16kHz alias tones vs 1kHz speech)
local rs_1k = dsp.new_resampler(48000)
local ring_1k = dsp.new_pcm_ring(4096)
rs_1k:process_array(make_sine_float(1000, 0.5, 4800, 48000), 4800, ring_1k)
local f_1k = {}
ring_1k:pop_frame(f_1k, 640); ring_1k:pop_frame(f_1k, 640) -- steady-state 2nd frame
local r_pass = rms_arr(f_1k, 1 / 32768.0)

local rs_12k = dsp.new_resampler(48000)
local ring_12k = dsp.new_pcm_ring(4096)
rs_12k:process_array(make_sine_float(12000, 0.5, 4800, 48000), 4800, ring_12k)
local f_12k = {}
ring_12k:pop_frame(f_12k, 640); ring_12k:pop_frame(f_12k, 640)
local r_alias12 = rms_arr(f_12k, 1 / 32768.0)

local rs_16k = dsp.new_resampler(48000)
local ring_16k = dsp.new_pcm_ring(4096)
rs_16k:process_array(make_sine_float(16000, 0.5, 4800, 48000), 4800, ring_16k)
local f_16k = {}
ring_16k:pop_frame(f_16k, 640); ring_16k:pop_frame(f_16k, 640)
local r_alias16 = rms_arr(f_16k, 1 / 32768.0)

check(r_pass > 0.30, "48kHz->16kHz FIR passes 1kHz speech cleanly (rms=" .. string.format("%.3f", r_pass) .. ")")
check(r_alias12 / r_pass < 0.05, "48kHz->16kHz FIR crushes 12kHz alias >26dB (ratio=" .. string.format("%.4f", r_alias12 / r_pass) .. ")")
check(r_alias16 / r_pass < 0.08, "48kHz->16kHz FIR crushes 16kHz alias >22dB (ratio=" .. string.format("%.4f", r_alias16 / r_pass) .. ")")

-- 5b. Continuous fractional phase accumulator @ 44.1kHz -> 16kHz: uneven chunks == single block bit-for-bit!
local sig44 = make_sine_float(750, 0.45, 4410, 44100)
local rs_one = dsp.new_resampler(44100)
local ring_one = dsp.new_pcm_ring(4096)
local n_one = rs_one:process_array(sig44, 4410, ring_one)

local rs_chunk = dsp.new_resampler(44100)
local ring_chunk = dsp.new_pcm_ring(4096)
local chunk_sizes = { 137, 251, 311, 89, 503, 199, 421, 73, 619, 283, 409, 177, 347, 591 }
local pos, n_chunk = 1, 0
for _, sz in ipairs(chunk_sizes) do
    local sub = {}
    local take = math.min(sz, 4410 - pos + 1)
    for i = 1, take do sub[i] = sig44[pos + i - 1] end
    n_chunk = n_chunk + rs_chunk:process_array(sub, take, ring_chunk)
    pos = pos + take
end
if pos <= 4410 then
    local sub = {}
    for i = pos, 4410 do sub[#sub + 1] = sig44[i] end
    n_chunk = n_chunk + rs_chunk:process_array(sub, #sub, ring_chunk)
end
check(n_one == n_chunk and n_one == 1600,
    "44.1kHz->16kHz fractional accumulator preserves exact sample count (one=" .. tostring(n_one) .. ", chunked=" .. tostring(n_chunk) .. ")")
local phase_mismatch = 0
local b_one, b_chk = {}, {}
while ring_one:pop_frame(b_one, 160) and ring_chunk:pop_frame(b_chk, 160) do
    for i = 1, 160 do
        if b_one[i] ~= b_chk[i] then phase_mismatch = phase_mismatch + 1 end
    end
end
check(phase_mismatch == 0, "44.1kHz->16kHz chunked vs contiguous output is bit-for-bit identical (zero boundary clicks)")

-- 5b-guard. Defensive non-positive sample rate clamp prevents infinite loop in resamp_run
local rs_zero = dsp.new_resampler(0)
local rs_neg = dsp.new_resampler(-48000)
check(rs_zero.in_rate == dsp.SAMPLE_RATE and rs_zero.ratio == 1.0,
    "new_resampler(0) falls back to 16kHz (ratio=1.0)")
check(rs_neg.in_rate == dsp.SAMPLE_RATE and rs_neg.ratio == 1.0,
    "new_resampler(-48000) falls back to 16kHz (ratio=1.0)")
rs_zero:reset(0)
rs_neg:reset(-1)
local ring_guard = dsp.new_pcm_ring(512)
local n_guard = rs_zero:process_array({ 0.1, 0.2, 0.3, 0.4 }, 4, ring_guard)
check(rs_zero.ratio == 1.0 and rs_neg.ratio == 1.0 and n_guard == 4,
    "resampler:reset(0/-1) clamps safely and processes samples without hanging")

-- 5c. Android LÖVE Audio 8-slot SoundData pool + Jitter Buffer + PLC + 2s mic stall watchdog
mock_os = "Android"
local sd_alloc_count = 0
local sd_released_count = 0
local qsrc_queued = {}
local qsrc_free = 8
local rec_stopped = false
local rec_chunks = {}

local function make_mock_sd(n_samples, sr)
    local buf = {}
    for i = 0, n_samples - 1 do buf[i] = 0.0 end
    return {
        _buf = buf, _n = n_samples, _sr = sr or 16000,
        getSampleCount = function(self) return self._n end,
        getSampleRate = function(self) return self._sr end,
        getChannelCount = function() return 1 end,
        getSample = function(self, idx) return self._buf[idx] or 0.0 end,
        setSample = function(self, idx, v) self._buf[idx] = v end,
        release = function() sd_released_count = sd_released_count + 1 end,
    }
end

local mock_rec_dev = {
    isRecording = function() return not rec_stopped end,
    start = function() rec_stopped = false; return true end,
    stop = function() rec_stopped = true end,
    getSampleRate = function() return 48000 end,
    getChannelCount = function() return 1 end,
    getSampleCount = function() return (#rec_chunks > 0) and rec_chunks[1]._n or 0 end,
    getData = function() return table.remove(rec_chunks, 1) end,
}

_G.love.sound = {
    newSoundData = function(n, sr)
        sd_alloc_count = sd_alloc_count + 1
        return make_mock_sd(n, sr)
    end,
}
_G.love.audio = {
    getRecordingDevices = function() return { mock_rec_dev } end,
    newQueueableSource = function()
        return {
            getFreeBufferCount = function() return qsrc_free end,
            queue = function(_, sd)
                qsrc_queued[#qsrc_queued + 1] = sd
                qsrc_free = math.max(0, qsrc_free - 1)
                return true
            end,
            isPlaying = function() return #qsrc_queued > 0 end,
            play = function() end,
            stop = function() end,
            release = function() end,
        }
    end,
}

local la_logs = {}
local la_sent = {}
voice.boot = { log = function(_, fmt, ...) la_logs[#la_logs + 1] = string.format(fmt, ...) end }
voice.transport = {
    is_connected = function() return true end,
    is_online = function() return false end,
    get_rtt_ms = function() return 10 end,
    get_send_queue_len = function() return 0 end,
    send = function(_, pkt) la_sent[#la_sent + 1] = pkt; return true end,
}
voice.backend = "love_audio"
voice.supported = true
voice.mode = "vad"
voice.peer_muted = false
voice._rec_dev, voice._qsrc, voice._sd_pool = nil, nil, nil
voice._la_jb, voice._la_tx_gate, voice._la_ring, voice._la_resamp = nil, nil, nil, nil
voice._rec_retry_at = 0

-- Feed 20 voice packets (40 frames) -> SoundData must be allocated ONLY 8 times (8-slot pool)!
fake_clock = 200.0
for k = 1, 20 do
    fake_clock = 200.0 + k * 0.080
    voice:on_voice_message({ t = "VOICE", d = b64_lua .. "|" .. b64_lua, l = 60 })
    qsrc_free = 8 -- simulate audio hardware draining
    voice:_update_love_audio(fake_clock, true, true, false, true)
end
check(sd_alloc_count == 8, "Android 8-slot SoundData pool allocates exactly 8 SoundData objects for 40 frames (got " .. tostring(sd_alloc_count) .. ")")
check(#qsrc_queued >= 30, "Android jitter buffer smoothly queued frames into QueueableSource (queued=" .. tostring(#qsrc_queued) .. ")")

-- Trigger Android underrun -> PLC frame synthesized into QueueableSource
local before_plc_q = #qsrc_queued
while voice._la_jb:queued_count() > 0 do
    qsrc_free = 8
    fake_clock = fake_clock + 0.04
    voice:_update_love_audio(fake_clock, true, true, false, true)
end
local plc_before = voice._la_jb.plc_frames
qsrc_free = 8
fake_clock = fake_clock + 0.04
voice:_update_love_audio(fake_clock, true, true, false, true)
check(voice._la_jb.plc_frames == plc_before + 1 and #qsrc_queued > before_plc_q,
    "Android playback synthesizes PLC frame on underrun using pooled SoundData")
check(sd_alloc_count == 8, "Android PLC reuses SoundData pool with zero extra allocations")

-- Android 48kHz recording end-to-end: 7-tap FIR -> zero-GC ring -> pre-gain VAD + 1-frame pre-roll -> 324B ADPCM TX
fake_clock = 260.0
la_sent = {}
voice:reset_tx_pack()
voice.mode = "vad"
voice.mic_gain = 1.0
voice:_update_love_audio(fake_clock, true, true, true, false)
check(voice.mic_open == true, "Android 48kHz mic opened cleanly for recording")
local sd_quiet48 = make_mock_sd(1920, 48000)
local sd_loud48 = make_mock_sd(1920, 48000)
local q48 = make_sine_float(440, 0.005, 1920, 48000)
local l48 = make_sine_float(440, 0.35, 1920, 48000)
for i = 0, 1919 do sd_quiet48:setSample(i, q48[i + 1]); sd_loud48:setSample(i, l48[i + 1]) end
rec_chunks = { sd_quiet48 }
fake_clock = 260.04
voice:_update_love_audio(fake_clock, true, true, true, false)
check(#la_sent == 0, "Android 48kHz quiet frame buffered in pre-roll (not prematurely sent)")
rec_chunks = { sd_loud48 }
fake_clock = 260.08
voice:_update_love_audio(fake_clock, true, true, true, false)
check(#la_sent == 2, "Android 48kHz VAD rising edge emits pre-roll + speech frames (" .. tostring(#la_sent) .. ")")
check(la_sent[1] and #codec.b64_decode(la_sent[1].d) == 324, "Android 48kHz TX frame decodes to exact 324B ADPCM")

-- Android 2.0s mic stall watchdog closes & schedules auto-reopen
fake_clock = 300.0
voice._rec_last_data_ts = 300.0
voice:_update_love_audio(fake_clock, true, true, true, false)
check(voice.mic_open == true, "Android mic active before stall")
fake_clock = 302.1
voice:_update_love_audio(fake_clock, true, true, true, false)
check(voice.mic_open == false and rec_stopped == true,
    "Android 2.0s mic stall watchdog cleanly closes stuck RecordingDevice")

voice:shutdown()
check(sd_released_count >= 8, "Android shutdown cleanly releases pooled SoundData objects")
mock_os = "Windows"

-- Verify WinMM WORKER_CODE bootstrap compiles with zero syntax errors
local wc_fn, wc_err = loadstring(winmm_mod.WORKER_CODE)
check(wc_fn ~= nil, "voice_winmm.WORKER_CODE compiles cleanly (" .. tostring(wc_err) .. ")")
end

-- ============================================================================
-- 6. WinMM Driver: Full MMRESULT Closure, 1.5s Watchdogs, & Strict FIFO Cursor
-- ============================================================================
if ok_ffi and ok_bit then
    winmm_mod.ensure_cdef(ffi)

    local sim_now = 10.0
    local events = {}
    local mock_in_devs, mock_out_devs = 1, 1
    local fail_in_add, fail_out_prep, fail_out_write = 0, 0, 0
    local reset_in_calls, reset_out_calls, close_in_calls, close_out_calls = 0, 0, 0, 0
    local open_in_calls, open_out_calls = 0, 0
    local handle_seq = 1

    local mock_winmm = {
        waveInGetNumDevs = function() return mock_in_devs end,
        waveOutGetNumDevs = function() return mock_out_devs end,
        waveInOpen = function(phwi)
            open_in_calls = open_in_calls + 1
            handle_seq = handle_seq + 1
            phwi[0] = ffi.cast("void*", handle_seq)
            return 0
        end,
        waveInPrepareHeader = function() return 0 end,
        waveInUnprepareHeader = function() return 0 end,
        waveInAddBuffer = function() return fail_in_add end,
        waveInStart = function() return 0 end,
        waveInStop = function() return 0 end,
        waveInReset = function() reset_in_calls = reset_in_calls + 1; return 0 end,
        waveInClose = function() close_in_calls = close_in_calls + 1; return 0 end,
        waveOutOpen = function(phwo)
            open_out_calls = open_out_calls + 1
            handle_seq = handle_seq + 1
            phwo[0] = ffi.cast("void*", handle_seq)
            return 0
        end,
        waveOutPrepareHeader = function() return fail_out_prep end,
        waveOutUnprepareHeader = function() return 0 end,
        waveOutWrite = function() return fail_out_write end,
        waveOutReset = function() reset_out_calls = reset_out_calls + 1; return 0 end,
        waveOutClose = function() close_out_calls = close_out_calls + 1; return 0 end,
    }

    local drv = winmm_mod.new_driver({
        winmm = mock_winmm,
        ffi = ffi,
        bit = bit,
        codec = codec,
        dsp = dsp,
        now_fn = function() return sim_now end,
        emit_fn = function(ev) events[#events + 1] = ev end,
    })

    -- 6a. Strict Monotonic FIFO Capture Cursor (next_cap_idx)
    drv:handle_cmd({ kind = "cfg", want_mic = true, want_spk = true, mode = "ptt", ptt_held = true, mic_gain = 1.0 }, sim_now)
    drv:step(sim_now)
    check(drv.hwi ~= nil and drv.next_cap_idx == 0, "WinMM opens mic with next_cap_idx == 0")

    -- Fill slots 0..3 with distinct frequencies/amplitudes so we can verify exact FIFO emission order
    local amps = { 0.15, 0.30, 0.50, 0.70 }
    for slot = 0, 3 do
        local s = make_sine_pcm(440, amps[slot + 1], 640, 16000)
        for j = 0, 639 do drv.in_bufs[slot][j] = s[j + 1] end
    end

    -- Mark slot 3 WHDR_DONE BEFORE slot 0 -> MUST NOT emit out-of-order!
    drv.in_hdrs[3].dwFlags = winmm_mod.WHDR_DONE
    drv.in_hdrs[3].dwBytesRecorded = 1280
    events = {}
    sim_now = 10.04
    drv:step(sim_now)
    local tx_oob = 0
    for _, e in ipairs(events) do if e.kind == "tx" then tx_oob = tx_oob + 1 end end
    check(tx_oob == 0 and drv.next_cap_idx == 0, "Strict FIFO cursor refuses to emit slot 3 before slot 0 completes")

    -- Now mark slots 0, 1, 2 complete as well -> must emit strictly 0 -> 1 -> 2 -> 3 in ascending amplitude order!
    for slot = 0, 2 do
        drv.in_hdrs[slot].dwFlags = winmm_mod.WHDR_DONE
        drv.in_hdrs[slot].dwBytesRecorded = 1280
    end
    events = {}
    sim_now = 10.08
    drv:step(sim_now)
    local tx_lvls = {}
    for _, e in ipairs(events) do if e.kind == "tx" then tx_lvls[#tx_lvls + 1] = e.level end end
    check(#tx_lvls == 4 and tx_lvls[1] < tx_lvls[2] and tx_lvls[2] < tx_lvls[3] and tx_lvls[3] < tx_lvls[4],
        "Monotonic FIFO cursor emits all 4 frames in exact chronological order 0->1->2->3")
    check(drv.next_cap_idx == 0, "FIFO cursor wraps cleanly back to 0 after 4 slots")

    -- 6b. 1.5-Second Capture Silence Watchdog + Automatic Hot-Plug Reopen
    local resets_before = reset_in_calls
    local opens_before = open_in_calls
    sim_now = 11.45 -- 1.37s after last done (10.08) -> still alive
    drv:step(sim_now)
    check(drv.hwi ~= nil, "Capture watchdog does not false-trigger at 1.37s")
    events = {}
    sim_now = 11.62 -- 1.54s >= 1.5s -> triggers hot-plug recovery!
    drv:step(sim_now)
    check(drv.hwi == nil, "Capture 1.5s watchdog cleanly closes stalled mic handle")
    check(reset_in_calls == resets_before, "Capture watchdog skips blocking waveInReset on suspected unplug")
    local saw_wd_log = false
    for _, e in ipairs(events) do if e.kind == "log" and e.msg:find("1.5", 1, true) then saw_wd_log = true end end
    check(saw_wd_log, "Capture watchdog emits friendly recovery log")
    -- After 0.8s hot-plug backoff, default device reopens automatically!
    sim_now = 12.45
    drv:step(sim_now)
    check(drv.hwi ~= nil and open_in_calls == opens_before + 1, "Capture mic auto-reopens default device after 0.8s backoff")

    -- 6c. MMRESULT Error Closure on waveOutWrite (MMSYSERR_NODRIVER = 6): ZERO slot leak + auto-recovery!
    fail_out_write = winmm_mod.MMSYSERR_NODRIVER
    drv:handle_cmd({ kind = "rx", data = bin_lua, idx = 1, burst = 1 }, sim_now)
    drv:handle_cmd({ kind = "rx", data = bin_lua, idx = 1, burst = 1 }, sim_now + 0.04)
    local out_resets_before = reset_out_calls
    sim_now = sim_now + 0.04
    drv:step(sim_now)
    local leaked_slots = 0
    for i = 0, winmm_mod.NUM_OUT - 1 do if drv.out_in_use[i] then leaked_slots = leaked_slots + 1 end end
    check(leaked_slots == 0 and drv.hwo == nil,
        "waveOutWrite MMSYSERR_NODRIVER(6) leaks ZERO out_in_use slots and closes hwo cleanly")
    check(reset_out_calls == out_resets_before, "MMSYSERR_NODRIVER skips blocking waveOutReset")

    -- Re-plug headset -> clears error, reopens speaker after 0.8s backoff and plays!
    fail_out_write = 0
    sim_now = sim_now + 0.85
    drv:handle_cmd({ kind = "rx", data = bin_lua, idx = 1, burst = 1 }, sim_now)
    drv:handle_cmd({ kind = "rx", data = bin_lua, idx = 1, burst = 1 }, sim_now + 0.04)
    sim_now = sim_now + 0.04
    drv:step(sim_now)
    local active_after_rec = 0
    for i = 0, winmm_mod.NUM_OUT - 1 do if drv.out_in_use[i] then active_after_rec = active_after_rec + 1 end end
    check(drv.hwo ~= nil and active_after_rec == 2,
        "Speaker auto-recovers after hot-plug backoff and resumes 2-slot playback")

    -- 6d. 1.5-Second Playback Watchdog (slots stuck without WHDR_DONE)
    local out_opens_before = open_out_calls
    sim_now = sim_now + 1.40 -- 1.40s < 1.5s -> alive
    drv:step(sim_now)
    check(drv.hwo ~= nil, "Playback watchdog does not false-trigger at 1.40s")
    events = {}
    sim_now = sim_now + 0.15 -- 1.55s >= 1.5s -> fires!
    drv:step(sim_now)
    local stuck_slots = 0
    for i = 0, winmm_mod.NUM_OUT - 1 do if drv.out_in_use[i] then stuck_slots = stuck_slots + 1 end end
    check(drv.hwo == nil and stuck_slots == 0, "Playback 1.5s watchdog closes stuck hwo and clears all slots")
    sim_now = sim_now + 0.85
    drv:handle_cmd({ kind = "rx", data = bin_lua, idx = 1, burst = 1 }, sim_now)
    drv:step(sim_now)
    check(drv.hwo ~= nil and open_out_calls == out_opens_before + 1, "Playback auto-reopens after watchdog backoff")

    -- 6e. waveInAddBuffer & waveOutPrepareHeader MMRESULT errors cleanly recover with zero slot leaks
    fail_out_prep = winmm_mod.WAVERR_UNPREPARED
    sim_now = sim_now + 0.04
    drv:handle_cmd({ kind = "rx", data = bin_lua, idx = 1, burst = 1 }, sim_now)
    drv:handle_cmd({ kind = "rx", data = bin_lua, idx = 1, burst = 1 }, sim_now + 0.04)
    sim_now = sim_now + 0.04
    drv:step(sim_now)
    local prep_leaks = 0
    for i = 0, winmm_mod.NUM_OUT - 1 do if drv.out_in_use[i] then prep_leaks = prep_leaks + 1 end end
    check(drv.hwo == nil and prep_leaks == 0, "waveOutPrepareHeader WAVERR_UNPREPARED(34) closes hwo cleanly with zero slot leak")
    fail_out_prep = 0

    fail_in_add = winmm_mod.MMSYSERR_NODRIVER
    drv.in_hdrs[0].dwFlags = winmm_mod.WHDR_DONE
    drv.in_hdrs[0].dwBytesRecorded = 1280
    sim_now = sim_now + 0.04
    drv:step(sim_now)
    check(drv.hwi == nil, "waveInAddBuffer MMSYSERR_NODRIVER cleanly closes mic for hot-plug recovery")
    fail_in_add = 0
    sim_now = sim_now + 0.85
    drv:step(sim_now)
    check(drv.hwi ~= nil, "Mic recovers automatically after waveInAddBuffer error")

    drv:shutdown()
end

-- ============================================================================
-- 7. Static Hygiene Check on All Voice Modules (<= 950 lines, UTF-8, no U+2713)
-- ============================================================================
local voice_files = {
    "client/kr_mp/voice.lua",
    "client/kr_mp/voice_codec.lua",
    "client/kr_mp/voice_dsp.lua",
    "client/kr_mp/voice_winmm.lua",
}
for _, path in ipairs(voice_files) do
    local raw = assert(io.open(path, "rb")):read("*a")
    check(raw:sub(1, 3) ~= "\239\187\191", path .. " has no UTF-8 BOM")
    check(raw:find("\226\156\147", 1, true) == nil, path .. " contains zero U+2713 checkmarks")
    local lines = 0
    for _ in raw:gmatch("\n") do lines = lines + 1 end
    check(lines <= 950, path .. " <= 950 lines (got " .. tostring(lines) .. ")")
end

print(string.format("VERIFY_VOICE_DSP_AND_JITTER: PASS=%d FAIL=%d", pass_count, fail_count))
assert(fail_count == 0, "verify_voice_dsp_and_jitter had " .. tostring(fail_count) .. " failures")
