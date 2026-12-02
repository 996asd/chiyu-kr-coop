-- KR-MP Shared Voice Codec (RFC 4648 Base64 + Bit-Identical 16kHz IMA-ADPCM + VoIP DSP Chain)
-- Single source of truth shared by Windows WinMM worker thread and Android LÖVE Audio backend.
-- Wire format is 100% bit-compatible with v2.5.13 (324-byte 40ms 16kHz IMA-ADPCM + RFC 4648 Base64).
local ok_bit_mod, bit_mod = pcall(require, "bit")
local dsp = require("kr_mp.voice_dsp")

local M = {
    SAMPLE_RATE = dsp.SAMPLE_RATE,
    FRAME_SAMPLES = dsp.FRAME_SAMPLES, -- 40ms @ 16kHz
}

local STEP_TABLE = {
    7, 8, 9, 10, 11, 12, 13, 14, 16, 17,
    19, 21, 23, 25, 28, 31, 34, 37, 41, 45,
    50, 55, 60, 66, 73, 80, 88, 97, 107, 118,
    130, 143, 157, 173, 190, 209, 230, 253, 279, 307,
    337, 371, 408, 449, 494, 544, 598, 658, 724, 796,
    876, 963, 1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066,
    2272, 2499, 2749, 3024, 3327, 3660, 4026, 4428, 4871, 5358,
    5894, 6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899,
    15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767
}
local INDEX_TABLE = { -1, -1, -1, -1, 2, 4, 6, 8, -1, -1, -1, -1, 2, 4, 6, 8 }

M.STEP_TABLE = STEP_TABLE
M.INDEX_TABLE = INDEX_TABLE

local floor = math.floor
local sqrt = math.sqrt
local min = math.min
local max = math.max
local HPF_ALPHA = dsp.HPF_ALPHA
local LPF_B = dsp.LPF_6K_B
local LPF_A = dsp.LPF_6K_A
local soft_limit = dsp.soft_limit
local clamp_s16 = dsp.clamp_s16

-- Pre-allocated byte -> 1-char lookup table & reusable scratch buffers (zero per-frame GC)
local BYTE_CHARS = {}
for b = 0, 255 do
    BYTE_CHARS[b] = string.char(b)
end

local _scratch_hpf = {}
local _scratch_out = {}
local _scratch_dec = {}
for i = 1, M.FRAME_SAMPLES do
    _scratch_hpf[i] = 0.0
    _scratch_dec[i] = 0.0
end

-- === Pure-Lua Fast Base64 (RFC 4648) ===

local B64_CHARS = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local B64_ENC = {}
local B64_DEC = {}
for i = 1, 64 do
    local c = B64_CHARS:sub(i, i)
    B64_ENC[i - 1] = c
    B64_DEC[string.byte(c)] = i - 1
end

function M.b64_encode(data)
    if not data or #data == 0 then return "" end
    local out = {}
    local n, k, i = #data, 0, 1
    while i <= n do
        local a = string.byte(data, i) or 0
        local b = string.byte(data, i + 1)
        local c = string.byte(data, i + 2)
        local v = a * 65536 + (b or 0) * 256 + (c or 0)
        k = k + 1; out[k] = B64_ENC[floor(v / 262144) % 64]
        k = k + 1; out[k] = B64_ENC[floor(v / 4096) % 64]
        k = k + 1; out[k] = b and B64_ENC[floor(v / 64) % 64] or "="
        k = k + 1; out[k] = c and B64_ENC[v % 64] or "="
        i = i + 3
    end
    return table.concat(out)
end

function M.b64_decode(str)
    if type(str) ~= "string" or #str == 0 then return nil end
    local out = {}
    local k, n, i = 0, #str, 1
    while i <= n do
        local c1 = B64_DEC[string.byte(str, i) or 0]
        local c2 = B64_DEC[string.byte(str, i + 1) or 0]
        if not c1 or not c2 then break end
        local b3 = string.byte(str, i + 2) or 61
        local b4 = string.byte(str, i + 3) or 61
        local c3 = B64_DEC[b3]
        local c4 = B64_DEC[b4]
        local v = c1 * 262144 + c2 * 4096 + (c3 or 0) * 64 + (c4 or 0)
        k = k + 1; out[k] = BYTE_CHARS[floor(v / 65536) % 256]
        if b3 ~= 61 and c3 then
            k = k + 1; out[k] = BYTE_CHARS[floor(v / 256) % 256]
        end
        if b4 ~= 61 and c4 then
            k = k + 1; out[k] = BYTE_CHARS[v % 256]
        end
        i = i + 4
    end
    return table.concat(out)
end

-- === Shared IMA-ADPCM Helpers ===

local rshift = ok_bit_mod and bit_mod.rshift or function(v, n) return floor(v / (2 ^ n)) end

local function clamp_idx(idx)
    if idx < 0 then return 0 end
    if idx > 88 then return 88 end
    return idx
end

local function adpcm_encode_sample(sample, valpred, index, step)
    local diff = sample - valpred
    local sign = 0
    if diff < 0 then
        sign = 8
        diff = -diff
    end
    local delta = 0
    local vpdiff = rshift(step, 3)
    if diff >= step then
        delta = 4
        diff = diff - step
        vpdiff = vpdiff + step
    end
    local half = rshift(step, 1)
    if diff >= half then
        delta = delta + 2
        diff = diff - half
        vpdiff = vpdiff + half
    end
    local quarter = rshift(step, 2)
    if diff >= quarter then
        delta = delta + 1
        vpdiff = vpdiff + quarter
    end
    valpred = clamp_s16(sign ~= 0 and (valpred - vpdiff) or (valpred + vpdiff))
    local code = delta + sign
    index = clamp_idx(index + INDEX_TABLE[code + 1])
    return code, valpred, index, STEP_TABLE[index + 1]
end

local function adpcm_decode_nibble(code, valpred, index, step)
    local sign = (code >= 8) and 8 or 0
    local delta = code % 8
    local vpdiff = rshift(step, 3)
    if delta >= 4 then vpdiff = vpdiff + step; delta = delta - 4 end
    if delta >= 2 then vpdiff = vpdiff + rshift(step, 1); delta = delta - 2 end
    if delta >= 1 then vpdiff = vpdiff + rshift(step, 2) end
    valpred = clamp_s16(sign ~= 0 and (valpred - vpdiff) or (valpred + vpdiff))
    index = clamp_idx(index + INDEX_TABLE[code + 1])
    return valpred, index, STEP_TABLE[index + 1]
end

function M.new_dec_state()
    return { lpf_x = 0.0, lpf_y = 0.0 }
end

function M.reset_dec_state(st)
    if not st then return end
    st.lpf_x = 0.0
    st.lpf_y = 0.0
end

-- === Pure-Lua Table / SoundData Backend (Android & LÖVE 11/12) ===

-- Stage 1: 100Hz 1st-order HPF + pre-gain RMS & ZCR (strictly BEFORE mic_gain / AGC!).
function M.preprocess_pcm_array(state, pcm_arr, hpf_out)
    local n_samples = M.FRAME_SAMPLES
    local dst = hpf_out or _scratch_hpf
    local prev_x, prev_y = state.hp_x or 0.0, state.hp_y or 0.0
    local sum_sq = 0.0
    local crossings = 0
    local last_sign = 0
    for i = 1, n_samples do
        local x = (pcm_arr[i] or 0) / 32768.0
        local y = HPF_ALPHA * (prev_y + x - prev_x)
        prev_x, prev_y = x, y
        dst[i] = y
        sum_sq = sum_sq + y * y
        local sgn = (y >= 0.0) and 1 or -1
        if last_sign ~= 0 and sgn ~= last_sign then
            crossings = crossings + 1
        end
        last_sign = sgn
    end
    state.hp_x, state.hp_y = prev_x, prev_y
    local pre_rms = sqrt(sum_sq / n_samples)
    local zcr = crossings / (n_samples - 1)
    return pre_rms, zcr, dst
end

-- Stage 2: Apply total_gain + 0.75-knee soft limiter + canonical 324-byte IMA-ADPCM encode.
function M.encode_preprocessed_array(state, hpf_arr, total_gain)
    local n_samples = M.FRAME_SAMPLES
    local g = total_gain or 1.0
    local out = _scratch_out
    local first_lim = soft_limit((hpf_arr[1] or 0.0) * g)
    local valpred = clamp_s16(floor(first_lim * 32767.0 + 0.5))
    local index = clamp_idx(state.step_idx or 0)
    local vp_u = valpred < 0 and (valpred + 65536) or valpred
    out[1] = BYTE_CHARS[vp_u % 256]
    out[2] = BYTE_CHARS[floor(vp_u / 256) % 256]
    out[3] = BYTE_CHARS[index]
    out[4] = BYTE_CHARS[0]

    local k, step, low_nib = 4, STEP_TABLE[index + 1], 0
    local sum_sq = 0.0
    for i = 0, n_samples - 1 do
        local lim = soft_limit((hpf_arr[i + 1] or 0.0) * g)
        sum_sq = sum_sq + lim * lim
        local yi = clamp_s16(floor(lim * 32767.0 + 0.5))
        local code
        code, valpred, index, step = adpcm_encode_sample(yi, valpred, index, step)
        if (i % 2) == 0 then
            low_nib = code
        else
            k = k + 1
            out[k] = BYTE_CHARS[low_nib + code * 16]
        end
    end
    state.step_idx = index
    return table.concat(out, "", 1, k), sqrt(sum_sq / n_samples)
end

-- Convenience wrapper (backward-compatible signature): returns adpcm_bin, pre_rms, post_rms, zcr.
function M.encode_pcm_array(state, pcm_arr, gain, opts)
    local pre_rms, zcr, hpf = M.preprocess_pcm_array(state, pcm_arr)
    local g = gain or 1.0
    if opts and opts.agc then
        local ag = dsp.agc_update(opts.agc, pre_rms, opts.is_voice == true)
        g = g * ag
    end
    if opts and opts.duck_gain then
        g = g * opts.duck_gain
    end
    local bin, post_rms = M.encode_preprocessed_array(state, hpf, g)
    return bin, pre_rms, post_rms, zcr
end

-- Shared decode core: IMA-ADPCM -> 6kHz bilinear LPF -> peer_volume -> 0.75 soft limiter -> norm[-1,1].
function M.decode_to_norm_array(bin, gain, dec_state, out_norm)
    local len = #bin
    if len < 6 then return 0, 0.0 end
    local dst = out_norm or _scratch_dec
    local b0, b1, b2 = string.byte(bin, 1, 3)
    local vp_u = b0 + b1 * 256
    local valpred = vp_u >= 32768 and (vp_u - 65536) or vp_u
    local index = clamp_idx(b2)
    local step = STEP_TABLE[index + 1]
    local n_samples = min(M.FRAME_SAMPLES, (len - 4) * 2)
    local g = gain or 1.0
    local lpf_x = dec_state and (dec_state.lpf_x or 0.0) or 0.0
    local lpf_y = dec_state and (dec_state.lpf_y or 0.0) or 0.0
    local sum_sq = 0.0

    for i = 0, n_samples - 1 do
        local byte_val = string.byte(bin, 5 + floor(i / 2)) or 0
        local code = ((i % 2) == 0) and (byte_val % 16) or floor(byte_val / 16)
        valpred, index, step = adpcm_decode_nibble(code, valpred, index, step)
        local x = valpred / 32768.0
        local y = LPF_B * (x + lpf_x) - LPF_A * lpf_y
        lpf_x, lpf_y = x, y
        local s = soft_limit(y * g)
        dst[i + 1] = s
        sum_sq = sum_sq + s * s
    end
    for i = n_samples + 1, M.FRAME_SAMPLES do
        dst[i] = 0.0
    end
    if dec_state then
        dec_state.lpf_x = lpf_x
        dec_state.lpf_y = lpf_y
    end
    return n_samples, sqrt(sum_sq / max(1, n_samples))
end

function M.write_norm_to_sounddata(norm_arr, sd, n_samples)
    local n = n_samples or M.FRAME_SAMPLES
    for i = 0, n - 1 do
        local s = norm_arr[i + 1] or 0.0
        if s > 1.0 then s = 1.0 elseif s < -1.0 then s = -1.0 end
        sd:setSample(i, s)
    end
    for i = n, M.FRAME_SAMPLES - 1 do
        sd:setSample(i, 0.0)
    end
    return n
end

function M.decode_to_sounddata(bin, gain, sd, dec_state, jb, fade_in, crossfade)
    local n_samples, rms = M.decode_to_norm_array(bin, gain, dec_state, _scratch_dec)
    if n_samples <= 0 then return 0, 0.0 end
    if jb then
        jb:smooth_decoded_pcm(_scratch_dec, fade_in, crossfade)
    end
    M.write_norm_to_sounddata(_scratch_dec, sd, n_samples)
    return n_samples, rms
end

-- === Zero-Allocation LuaJIT FFI Pointer Backend (Windows WinMM Worker Thread) ===

function M.preprocess_pcm_ptr(state, pcm_ptr, n_samples, hpf_out)
    local n = n_samples or M.FRAME_SAMPLES
    local dst = hpf_out or _scratch_hpf
    local prev_x, prev_y = state.hp_x or 0.0, state.hp_y or 0.0
    local sum_sq = 0.0
    local crossings = 0
    local last_sign = 0
    for i = 0, n - 1 do
        local x = tonumber(pcm_ptr[i]) / 32768.0
        local y = HPF_ALPHA * (prev_y + x - prev_x)
        prev_x, prev_y = x, y
        dst[i + 1] = y
        sum_sq = sum_sq + y * y
        local sgn = (y >= 0.0) and 1 or -1
        if last_sign ~= 0 and sgn ~= last_sign then
            crossings = crossings + 1
        end
        last_sign = sgn
    end
    state.hp_x, state.hp_y = prev_x, prev_y
    local pre_rms = sqrt(sum_sq / max(1, n))
    local zcr = crossings / max(1, n - 1)
    return pre_rms, zcr, dst
end

function M.encode_preprocessed_ptr(state, ffi, bit, hpf_arr, n_samples, total_gain, out_buf)
    local n = n_samples or M.FRAME_SAMPLES
    local g = total_gain or 1.0
    local first_lim = soft_limit((hpf_arr[1] or 0.0) * g)
    local valpred = clamp_s16(floor(first_lim * 32767.0 + 0.5))
    local index = clamp_idx(state.step_idx or 0)
    local vp_u = valpred < 0 and (valpred + 65536) or valpred
    out_buf[0] = bit.band(vp_u, 0xFF)
    out_buf[1] = bit.band(bit.rshift(vp_u, 8), 0xFF)
    out_buf[2] = index
    out_buf[3] = 0

    local step, out_pos, low_nib = STEP_TABLE[index + 1], 4, 0
    local sum_sq = 0.0
    for i = 0, n - 1 do
        local lim = soft_limit((hpf_arr[i + 1] or 0.0) * g)
        sum_sq = sum_sq + lim * lim
        local yi = clamp_s16(floor(lim * 32767.0 + 0.5))
        local code
        code, valpred, index, step = adpcm_encode_sample(yi, valpred, index, step)
        if bit.band(i, 1) == 0 then
            low_nib = code
        else
            out_buf[out_pos] = bit.bor(low_nib, bit.lshift(code, 4))
            out_pos = out_pos + 1
        end
    end
    state.step_idx = index
    return ffi.string(out_buf, out_pos), sqrt(sum_sq / max(1, n))
end

-- Backward-compatible FFI encode wrapper: returns adpcm_bin, pre_rms, post_rms, zcr.
function M.encode_pcm_ptr(state, ffi, bit, pcm_ptr, n_samples, gain, out_buf, _filt_buf, opts)
    local pre_rms, zcr, hpf = M.preprocess_pcm_ptr(state, pcm_ptr, n_samples)
    local g = gain or 1.0
    if opts and opts.agc then
        local ag = dsp.agc_update(opts.agc, pre_rms, opts.is_voice == true)
        g = g * ag
    end
    if opts and opts.duck_gain then
        g = g * opts.duck_gain
    end
    local bin, post_rms = M.encode_preprocessed_ptr(state, ffi, bit, hpf, n_samples, g, out_buf)
    return bin, pre_rms, post_rms, zcr
end

function M.write_norm_to_pcm_ptr(norm_arr, out_pcm_ptr, n_samples)
    local n = n_samples or M.FRAME_SAMPLES
    for i = 0, n - 1 do
        local s = norm_arr[i + 1] or 0.0
        out_pcm_ptr[i] = clamp_s16(floor(s * 32767.0 + 0.5))
    end
    for i = n, M.FRAME_SAMPLES - 1 do
        out_pcm_ptr[i] = 0
    end
    return n
end

function M.decode_to_pcm_ptr(ffi, bit, adpcm_str, out_pcm_ptr, gain, dec_state, jb, fade_in, crossfade)
    local len = #adpcm_str
    if len < 6 then return 0, 0.0 end
    local raw = ffi.cast("const uint8_t*", adpcm_str)
    local vp_u = raw[0] + raw[1] * 256
    local valpred = vp_u >= 32768 and (vp_u - 65536) or vp_u
    local index = clamp_idx(raw[2])
    local step = STEP_TABLE[index + 1]
    local n_samples = min(M.FRAME_SAMPLES, (len - 4) * 2)
    local g = gain or 1.0
    local lpf_x = dec_state and (dec_state.lpf_x or 0.0) or 0.0
    local lpf_y = dec_state and (dec_state.lpf_y or 0.0) or 0.0
    local sum_sq = 0.0

    for i = 0, n_samples - 1 do
        local byte_val = raw[4 + bit.rshift(i, 1)]
        local code = (bit.band(i, 1) == 0) and bit.band(byte_val, 0x0F) or bit.rshift(byte_val, 4)
        valpred, index, step = adpcm_decode_nibble(code, valpred, index, step)
        local x = valpred / 32768.0
        local y = LPF_B * (x + lpf_x) - LPF_A * lpf_y
        lpf_x, lpf_y = x, y
        local s = soft_limit(y * g)
        _scratch_dec[i + 1] = s
        sum_sq = sum_sq + s * s
    end
    for i = n_samples + 1, M.FRAME_SAMPLES do
        _scratch_dec[i] = 0.0
    end
    if dec_state then
        dec_state.lpf_x = lpf_x
        dec_state.lpf_y = lpf_y
    end
    if jb then
        jb:smooth_decoded_pcm(_scratch_dec, fade_in, crossfade)
    end
    M.write_norm_to_pcm_ptr(_scratch_dec, out_pcm_ptr, n_samples)
    return n_samples, sqrt(sum_sq / max(1, n_samples))
end

return M
