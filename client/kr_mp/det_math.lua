-- KR-MP Cross-Architecture Deterministic Math & Pure-Lua Stable Sort
-- Provides:
--   1. Pure IEEE-754 (+ - * / floor) Cody-Waite + FDLIBM minimax sin/cos/atan/atan2
--      (< 1e-15 accuracy across +/-1e6, all quadrants, +/-0, Inf/NaN, 100% LuaJIT-inlined).
--   2. Pure Lua stable sort (<=16 in-place insertion sort, >16 pooled bottom-up merge sort)
--      preserving ascending e.id tie-break order across 250+ FL scripts with zero C-sort NYI.
local math_floor = math.floor
local math_huge = math.huge
local orig_next = next

local orig_sin = math.sin
local orig_cos = math.cos
local orig_atan = math.atan
local orig_atan2 = math.atan2
local orig_table_sort = table.sort

local M = {
    orig_sin = orig_sin,
    orig_cos = orig_cos,
    orig_atan = orig_atan,
    orig_atan2 = orig_atan2,
    orig_table_sort = orig_table_sort,
}

local PI = 3.14159265358979323846
local HALF_PI = 1.57079632679489661923
local QUARTER_PI = 0.78539816339744830962
local THREE_QUARTER_PI = 2.35619449019234492885
local TWO_PI = 6.28318530717958647692
local INV_PIO2 = 0.63661977236758134308
local INV_TWO_PI = 0.15915494309189533577

-- 4-part exact 23-bit binary split of pi/2 (k * PIO2_1..3 exact for |k| < 2^30, i.e., |x| < 1.6e9).
local PIO2_1 = 1.570796251296997
local PIO2_2 = 7.549789415861596e-08
local PIO2_3 = 5.390304224023659e-15
local PIO2_4 = -1.3658655402212505e-21

-- FDLIBM k_sin.c / k_cos.c minimax polynomials on [-pi/4, pi/4] (< 1 ULP).
local S1 = -1.66666666666666324348e-01
local S2 =  8.33333333332248946124e-03
local S3 = -1.98412698298579493134e-04
local S4 =  2.75573137070700676789e-06
local S5 = -2.50507602534068634195e-08
local S6 =  1.58969099521155010221e-10

local C1 =  4.16666666666666019037e-02
local C2 = -1.38888888888741095749e-03
local C3 =  2.48015872894767294178e-05
local C4 = -2.75573143513906633035e-07
local C5 =  2.08757232129817482790e-09
local C6 = -1.13596475577881948265e-11

-- FDLIBM s_atan.c exact binary breakpoints & minimax polynomial (< 1 ULP).
local AT_HI_0 = 4.63647609000806093515e-01 -- atan(0.5)
local AT_LO_0 = 2.26987774529616870924e-17
local AT_HI_1 = 7.85398163397448278999e-01 -- atan(1.0)
local AT_LO_1 = 3.06161699786838301793e-17
local AT_HI_2 = 9.82793723247329054082e-01 -- atan(1.5)
local AT_LO_2 = 1.39033110312309984516e-17
local AT_HI_3 = 1.57079632679489655800e+00 -- pi/2
local AT_LO_3 = 6.12323399573676603587e-17

local AT0  =  3.33333333333329318027e-01
local AT1  = -1.99999999998764832476e-01
local AT2  =  1.42857142725034663711e-01
local AT3  = -1.11111104054623557880e-01
local AT4  =  9.09088713343650656196e-02
local AT5  = -7.69187620504482999495e-02
local AT6  =  6.66107313738753120669e-02
local AT7  = -5.83357013379057348645e-02
local AT8  =  4.97687799461593236017e-02
local AT9  = -3.65315727442169155270e-02
local AT10 =  1.62858201153657823623e-02

M.PI = PI
M.HALF_PI = HALF_PI
M.TWO_PI = TWO_PI

local function sin_poly(r)
    local z = r * r
    return r + r * z * (S1 + z * (S2 + z * (S3 + z * (S4 + z * (S5 + z * S6)))))
end

local function cos_poly(r)
    local z = r * r
    return 1.0 - 0.5 * z + z * z * (C1 + z * (C2 + z * (C3 + z * (C4 + z * (C5 + z * C6)))))
end

local function reduce_pio2(x)
    local ax = (x < 0) and -x or x
    if ax > 5.0e8 then
        x = x - math_floor(x * INV_TWO_PI + 0.5) * TWO_PI
    end
    local k = math_floor(x * INV_PIO2 + 0.5)
    local r = (((x - k * PIO2_1) - k * PIO2_2) - k * PIO2_3) - k * PIO2_4
    local q = k - math_floor(k * 0.25) * 4
    return r, q
end

function M.det_sin(x)
    if x ~= x or x == math_huge or x == -math_huge then
        return 0 / 0
    end
    if x == 0 then
        return x -- preserves +0.0 and -0.0
    end
    local r, q = reduce_pio2(x)
    if q == 0 then
        return sin_poly(r)
    elseif q == 1 then
        return cos_poly(r)
    elseif q == 2 then
        return -sin_poly(r)
    else
        return -cos_poly(r)
    end
end

function M.det_cos(x)
    if x ~= x or x == math_huge or x == -math_huge then
        return 0 / 0
    end
    if x == 0 then
        return 1.0
    end
    local r, q = reduce_pio2(x)
    if q == 0 then
        return cos_poly(r)
    elseif q == 1 then
        return -sin_poly(r)
    elseif q == 2 then
        return -cos_poly(r)
    else
        return sin_poly(r)
    end
end

local function atan_pos(t)
    local u, hi, lo
    if t < 0.4375 then
        u, hi, lo = t, 0.0, 0.0
    elseif t < 0.6875 then
        u, hi, lo = (2.0 * t - 1.0) / (2.0 + t), AT_HI_0, AT_LO_0
    elseif t < 1.1875 then
        u, hi, lo = (t - 1.0) / (t + 1.0), AT_HI_1, AT_LO_1
    elseif t < 2.4375 then
        u, hi, lo = (t - 1.5) / (1.0 + 1.5 * t), AT_HI_2, AT_LO_2
    else
        u, hi, lo = -1.0 / t, AT_HI_3, AT_LO_3
    end
    local z = u * u
    local w = z * z
    local s1 = z * (AT0 + w * (AT2 + w * (AT4 + w * (AT6 + w * (AT8 + w * AT10)))))
    local s2 = w * (AT1 + w * (AT3 + w * (AT5 + w * (AT7 + w * AT9))))
    return hi - ((u * (s1 + s2) - lo) - u)
end

function M.det_atan(x)
    if x ~= x then return 0 / 0 end
    if x == 0 then return x end
    if x == math_huge then return HALF_PI end
    if x == -math_huge then return -HALF_PI end
    if x < 0 then
        return -atan_pos(-x)
    end
    return atan_pos(x)
end

function M.det_atan2(y, x)
    if y ~= y or x ~= x then
        return 0 / 0
    end
    if x == 0 then
        if y > 0 then return HALF_PI end
        if y < 0 then return -HALF_PI end
        local xneg = (1.0 / x) < 0
        if xneg then
            return ((1.0 / y) < 0) and -PI or PI
        end
        return y
    end
    if y == 0 then
        if x > 0 then return y end
        return ((1.0 / y) < 0) and -PI or PI
    end
    local ax = (x < 0) and -x or x
    local ay = (y < 0) and -y or y
    if ax == math_huge or ay == math_huge then
        if ax == math_huge and ay == math_huge then
            local base = (x > 0) and QUARTER_PI or THREE_QUARTER_PI
            return (y < 0) and -base or base
        elseif ay == math_huge then
            return (y > 0) and HALF_PI or -HALF_PI
        else
            if x > 0 then
                return (y < 0) and -0.0 or 0.0
            end
            return (y < 0) and -PI or PI
        end
    end
    if ay <= ax then
        local a = atan_pos(ay / ax)
        if x > 0 then
            return (y < 0) and -a or a
        else
            return (y < 0) and (a - PI) or (PI - a)
        end
    else
        local a = atan_pos(ax / ay)
        if x > 0 then
            local r = HALF_PI - a
            return (y < 0) and -r or r
        else
            local r = HALF_PI + a
            return (y < 0) and -r or r
        end
    end
end

M.sin = M.det_sin
M.cos = M.det_cos
M.atan = M.det_atan
M.atan2 = M.det_atan2

-- =========================================================================
-- Pure Lua Stable Sort (<=16 in-place insertion sort, >16 pooled merge sort)
-- =========================================================================
local INSERTION_RUN = 16
local scratch_pool = { {}, {}, {}, {} }
local scratch_depth = 0

local function insertion_sort_default(arr, lo, hi)
    for i = lo + 1, hi do
        local v = arr[i]
        local j = i - 1
        while j >= lo and v < arr[j] do
            arr[j + 1] = arr[j]
            j = j - 1
        end
        arr[j + 1] = v
    end
end

local function insertion_sort_comp(arr, lo, hi, comp)
    for i = lo + 1, hi do
        local v = arr[i]
        local j = i - 1
        while j >= lo and comp(v, arr[j]) do
            arr[j + 1] = arr[j]
            j = j - 1
        end
        arr[j + 1] = v
    end
end

local function merge_sort_default(list, n)
    local lo = 1
    while lo <= n do
        local hi = lo + INSERTION_RUN - 1
        if hi > n then hi = n end
        if hi > lo then
            insertion_sort_default(list, lo, hi)
        end
        lo = hi + 1
    end

    scratch_depth = scratch_depth + 1
    local tmp = scratch_pool[scratch_depth]
    if not tmp then
        tmp = {}
        scratch_pool[scratch_depth] = tmp
    end

    local src, dst = list, tmp
    local width = INSERTION_RUN
    while width < n do
        local start = 1
        local step = width + width
        while start <= n do
            local mid = start + width - 1
            if mid >= n then
                for k = start, n do dst[k] = src[k] end
                break
            end
            local hi = start + step - 1
            if hi > n then hi = n end
            if not (src[mid + 1] < src[mid]) then
                for k = start, hi do dst[k] = src[k] end
            else
                local i, j, k = start, mid + 1, start
                while i <= mid and j <= hi do
                    local a, b = src[i], src[j]
                    if b < a then
                        dst[k] = b
                        j = j + 1
                    else
                        dst[k] = a
                        i = i + 1
                    end
                    k = k + 1
                end
                while i <= mid do dst[k] = src[i]; i = i + 1; k = k + 1 end
                while j <= hi do dst[k] = src[j]; j = j + 1; k = k + 1 end
            end
            start = start + step
        end
        src, dst = dst, src
        width = step
    end

    if src ~= list then
        for i = 1, n do list[i] = src[i] end
    end
    for i = 1, n do tmp[i] = nil end
    scratch_depth = scratch_depth - 1
end

local function merge_sort_comp(list, n, comp)
    local lo = 1
    while lo <= n do
        local hi = lo + INSERTION_RUN - 1
        if hi > n then hi = n end
        if hi > lo then
            insertion_sort_comp(list, lo, hi, comp)
        end
        lo = hi + 1
    end

    scratch_depth = scratch_depth + 1
    local tmp = scratch_pool[scratch_depth]
    if not tmp then
        tmp = {}
        scratch_pool[scratch_depth] = tmp
    end

    local src, dst = list, tmp
    local width = INSERTION_RUN
    while width < n do
        local start = 1
        local step = width + width
        while start <= n do
            local mid = start + width - 1
            if mid >= n then
                for k = start, n do dst[k] = src[k] end
                break
            end
            local hi = start + step - 1
            if hi > n then hi = n end
            if not comp(src[mid + 1], src[mid]) then
                for k = start, hi do dst[k] = src[k] end
            else
                local i, j, k = start, mid + 1, start
                while i <= mid and j <= hi do
                    local a, b = src[i], src[j]
                    if comp(b, a) then
                        dst[k] = b
                        j = j + 1
                    else
                        dst[k] = a
                        i = i + 1
                    end
                    k = k + 1
                end
                while i <= mid do dst[k] = src[i]; i = i + 1; k = k + 1 end
                while j <= hi do dst[k] = src[j]; j = j + 1; k = k + 1 end
            end
            start = start + step
        end
        src, dst = dst, src
        width = step
    end

    if src ~= list then
        for i = 1, n do list[i] = src[i] end
    end
    for i = 1, n do tmp[i] = nil end
    scratch_depth = scratch_depth - 1
end

function M.stable_sort(list, comp)
    local n = #list
    if n <= 1 then return end
    if comp == nil then
        if n <= INSERTION_RUN then
            insertion_sort_default(list, 1, n)
        else
            merge_sort_default(list, n)
        end
    else
        if n <= INSERTION_RUN then
            insertion_sort_comp(list, 1, n, comp)
        else
            merge_sort_comp(list, n, comp)
        end
    end
end

function M.get_scratch_depth()
    return scratch_depth
end

function M.reset_scratch_depth()
    scratch_depth = 0
    for d = 1, #scratch_pool do
        local tmp = scratch_pool[d]
        if type(tmp) == "table" then
            for k in orig_next, tmp do
                tmp[k] = nil
            end
        end
    end
end

return M
