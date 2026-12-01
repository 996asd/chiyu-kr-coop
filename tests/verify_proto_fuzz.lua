local _KR_REPO = (os.getenv("KR_MP_REPO_ROOT") or "."):gsub("\\", "/")
-- Protocol JSON depth-limit & deterministic fuzz verifier for client/kr_mp/proto.lua
package.path = _KR_REPO .. "/client/?.lua;" .. _KR_REPO .. "/client/?/init.lua;" .. package.path

local proto = require("kr_mp.proto")

local pass_cnt, fail_cnt = 0, 0
local function check(cond, msg)
    if cond then
        pass_cnt = pass_cnt + 1
    else
        fail_cnt = fail_cnt + 1
        print("FAIL: " .. tostring(msg))
    end
end

local function deep_eq(a, b)
    if type(a) ~= type(b) then return false end
    if type(a) == "number" then
        if a ~= a and b ~= b then return true end
        return math.abs(a - b) <= 1e-9 * math.max(1, math.abs(a), math.abs(b))
    end
    if type(a) ~= "table" then return a == b end
    for k, v in pairs(a) do
        if not deep_eq(v, b[k]) then return false end
    end
    for k in pairs(b) do
        if a[k] == nil then return false end
    end
    return true
end

-- Fixed deterministic LCG for repeatable fuzzing
local rng_state = 2463534242
local function next_u32()
    rng_state = (rng_state * 1664525 + 1013904223) % 4294967296
    return rng_state
end
local function next_int(lo, hi)
    return lo + (next_u32() % (hi - lo + 1))
end

-- 1. Verify contract constants untouched & MAX_DECODE_DEPTH == 64
check(proto.PROTOCOL_VER == 3, "PROTOCOL_VER stays 3")
check(proto.MAX_DECODE_DEPTH == 64, "MAX_DECODE_DEPTH == 64")

-- 2. Recursion depth boundary tests (arrays, objects, mixed, siblings, huge nesting)
local function build_nested_array(depth)
    return string.rep("[", depth) .. "1" .. string.rep("]", depth)
end
local function build_nested_object(depth)
    return string.rep('{"a":', depth) .. "1" .. string.rep("}", depth)
end
local function build_nested_mixed(depth)
    local open_p, close_p = {}, {}
    for i = 1, depth do
        if i % 2 == 1 then
            open_p[i] = '{"k":'
            close_p[depth - i + 1] = '}'
        else
            open_p[i] = '['
            close_p[depth - i + 1] = ']'
        end
    end
    return table.concat(open_p) .. "42" .. table.concat(close_p)
end

for _, d in ipairs({ 1, 8, 32, 63, 64 }) do
    local v1, e1 = proto.decode(build_nested_array(d))
    check(v1 ~= nil and e1 == nil, "nested array depth=" .. d .. " succeeds")
    local v2, e2 = proto.decode(build_nested_object(d))
    check(v2 ~= nil and e2 == nil, "nested object depth=" .. d .. " succeeds")
    local v3, e3 = proto.decode(build_nested_mixed(d))
    check(v3 ~= nil and e3 == nil, "nested mixed depth=" .. d .. " succeeds")
end

-- Sibling containers must NOT accumulate depth: root array (depth 1) + 50 siblings of depth 63 = max depth 64
do
    local child = build_nested_array(63)
    local sibs = {}
    for i = 1, 50 do sibs[i] = child end
    local payload = "[" .. table.concat(sibs, ",") .. "]"
    local val, err = proto.decode(payload)
    check(type(val) == "table" and #val == 50 and err == nil,
        "50 sibling containers at max depth 64 decode cleanly without accumulating depth")
end

-- Depth > 64 MUST safely return nil, "json_depth_exceeded" without Lua stack overflow
for _, d in ipairs({ 65, 66, 128, 200, 500, 1000, 5000 }) do
    local ok1, v1, e1 = pcall(proto.decode, build_nested_array(d))
    check(ok1 and v1 == nil and e1 == "json_depth_exceeded",
        "array depth=" .. d .. " rejected safely: " .. tostring(e1))
    local ok2, v2, e2 = pcall(proto.decode, build_nested_object(d))
    check(ok2 and v2 == nil and e2 == "json_depth_exceeded",
        "object depth=" .. d .. " rejected safely: " .. tostring(e2))
    local ok3, v3, e3 = pcall(proto.decode, build_nested_mixed(d))
    check(ok3 and v3 == nil and e3 == "json_depth_exceeded",
        "mixed depth=" .. d .. " rejected safely: " .. tostring(e3))
end

-- Unclosed deep brackets (e.g. 5000 '[' with no closing ']') must also return json_depth_exceeded
do
    local ok, v, e = pcall(proto.decode, string.rep("[", 5000))
    check(ok and v == nil and e == "json_depth_exceeded", "5000 unclosed '[' returns json_depth_exceeded")
    local ok2, v2, e2 = pcall(proto.decode, string.rep('{"x":', 5000))
    check(ok2 and v2 == nil and e2 == "json_depth_exceeded", "5000 unclosed '{' returns json_depth_exceeded")
end

-- 3. Malformed, truncated, illegal escapes, bad numbers, control chars, long strings
local bad_inputs = {
    "",
    "   \t\r\n  ",
    "{",
    "}",
    "[",
    "]",
    '{"a":1',
    '{"a":1,}',
    '[1,2,]',
    '{1:2}',
    '{"a" 1}',
    '{"a":1} trailing',
    '123 456',
    '[1],',
    '"unterminated',
    '"ends_with_backslash\\',
    '"ends_with_escaped_quote\\"',
    '"\\x41"',
    '"\\a"',
    '"\\1"',
    '"\\q"',
    '"\\u"',
    '"\\u12"',
    '"\\uZZZZ"',
    '"\\u-001"',
    '"\\u 123"',
    '"\\u0x10"',
    '"\\u+001"',
    -- Illegal UTF-16 surrogate pairs (lone high, lone low, reversed, truncated pair, high+BMP)
    '"\\uD800"',
    '"\\uDBFF"',
    '"\\uDC00"',
    '"\\uDFFF"',
    '"\\uD800abc"',
    '"\\uD800\\u0041"',
    '"\\uD800\\uD800"',
    '"\\uD800\\uDC"',
    '"\\uD800\\uDCZZ"',
    '"\\uDE00\\uD83D"',
    "-",
    "--1",
    "1.2.3",
    "1e",
    "1e+",
    "+5",
    ".5",
    "tru",
    "fals",
    "nul",
    "undefined",
    "NaN",
    "Infinity",
    "\0",
    "\1",
    "\7",
    "\31",
    '{"a":"\0\1\2\31"}', -- raw control bytes inside string (must not crash!)
}

for i = 1, #bad_inputs do
    local s = bad_inputs[i]
    local ok, val, err = pcall(proto.decode, s)
    check(ok == true, "decode never throws Lua error on case #" .. i)
    if s ~= '{"a":"\0\1\2\31"}' then
        check(val == nil and err ~= nil, "malformed case #" .. i .. " returns nil, err (got val=" .. tostring(val) .. ")")
    end
end

-- Non-string inputs never crash
for _, bad_t in ipairs({ nil, 123, true, false, {} }) do
    local ok, val, err = pcall(proto.decode, bad_t)
    check(ok and val == nil and err ~= nil, "non-string input type=" .. type(bad_t) .. " safely rejected")
end

-- Valid unicode escapes, valid surrogate pairs & huge numbers
do
    local u1, ue1 = proto.decode('"\\u0041\\u4e2d\\u6587"')
    check(u1 == "A中文" and ue1 == nil, "valid \\uXXXX escapes decode to UTF-8")
    local u2, ue2 = proto.decode('"\\uD83D\\uDE00"')
    check(u2 == "\240\159\152\128" and ue2 == nil, "valid UTF-16 surrogate pair decodes to 4-byte UTF-8")
    local bad_surr, surr_err = proto.decode('"\\uD83D"')
    check(bad_surr == nil and surr_err == "invalid surrogate pair", "lone high surrogate returns invalid surrogate pair")
    local bad_lo, lo_err = proto.decode('"\\uDE00"')
    check(bad_lo == nil and lo_err == "invalid surrogate pair", "lone low surrogate returns invalid surrogate pair")

    local n1, ne1 = proto.decode("1e308")
    check(type(n1) == "number" and ne1 == nil, "1e308 parses as number")
    local n1n, ne1n = proto.decode("-1e308")
    check(type(n1n) == "number" and ne1n == nil, "-1e308 parses as number")
    local ok_huge, n2 = pcall(proto.decode, "1e9999")
    check(ok_huge and (n2 == math.huge or n2 == nil), "1e9999 never crashes")
    local ok_nhuge, n2n = pcall(proto.decode, "-1e9999")
    check(ok_nhuge and (n2n == -math.huge or n2n == nil), "-1e9999 never crashes")
    local ok_tiny, n2t = pcall(proto.decode, "1e-9999")
    check(ok_tiny and n2t == 0, "1e-9999 underflows safely to 0")
    local ok_big, n3 = pcall(proto.decode, string.rep("9", 100))
    check(ok_big and type(n3) == "number", "100-digit integer never crashes")
end

-- Canonical KR-MP wire messages roundtrip
do
    local canonical = {
        { t = "HELLO", proto = 3, mod_ver = "2.5.12", fl_ver = "8.2.0", name = "玩家1P", script_hash = "CAFEBABE" },
        { t = "TURN", turn = 42, cmds = { { op = "HERO_RALLY", id = 1, wx = 320.5, wy = 240.25 }, { op = "BUILD", slot = 7, kind = "tower_archer" } } },
        { t = "CHAT", pid = 2, text = '你好 "KR-MP" \\ √ \t 换行\n结束' },
        { t = "VOICE", d = "QUJDREVGRw==", l = 12 },
    }
    for i = 1, #canonical do
        local enc = proto.encode(canonical[i])
        local dec, err = proto.decode(enc)
        check(err == nil and deep_eq(canonical[i], dec), "canonical packet #" .. i .. " (" .. canonical[i].t .. ") round-trips cleanly")
    end
end

-- Long string round-trip (64 KB) + truncated 64 KB string
do
    local long_s = string.rep("KRMP_中文_0123456789\\\"\n\t", 2500)
    local enc = proto.encode({ t = "LONG", body = long_s })
    local dec, err = proto.decode(enc)
    check(dec ~= nil and err == nil and dec.body == long_s, "64KB string round-trips cleanly")
    local ok_t, dv, de = pcall(proto.decode, '"' .. long_s)
    check(ok_t and dv == nil and de == "unterminated string", "unterminated 64KB string safely rejected")
end

-- Every truncated prefix of a realistic complex packet must fail cleanly without throwing
do
    local sample = proto.encode({
        t = "START_MATCH",
        cfg = {
            match_id = "m-12345",
            level_idx = 101,
            heroes = { 53, 54 },
            towers = { 1, 2, 3, 4, 5, 6 },
            note = "中文测试\"引号\"\\反斜杠\n换行",
            sparse = { [10] = { stars = 3, ok = true }, [251] = { stars = 2, ok = false } },
        },
    }):gsub("\n$", "")
    local trunc_ok = true
    for cut = 1, #sample - 1 do
        local ok_p, val, err = pcall(proto.decode, sample:sub(1, cut))
        if not ok_p or val ~= nil or err == nil then
            trunc_ok = false
            print("Truncation bug at cut=" .. cut .. " ok=" .. tostring(ok_p) .. " val=" .. tostring(val) .. " err=" .. tostring(err))
            break
        end
    end
    check(trunc_ok, "all " .. (#sample - 1) .. " truncated prefixes of START_MATCH fail safely without crash")
end

-- 4. Deterministic randomized round-trip fuzzing (400 structured messages)
local function gen_rand_val(depth)
    local kind = next_int(1, depth >= 4 and 4 or 6)
    if kind == 1 then
        return next_int(-100000, 100000)
    elseif kind == 2 then
        return next_int(-5000, 5000) / 100
    elseif kind == 3 then
        return (next_u32() % 2) == 0
    elseif kind == 4 then
        local chunks = { "abc", "中文", "123", "\\", '"', "\n", "\t", "√", "KR-MP" }
        local out = {}
        for i = 1, next_int(0, 5) do
            out[i] = chunks[next_int(1, #chunks)]
        end
        return table.concat(out)
    elseif kind == 5 then
        local arr = {}
        for i = 1, next_int(1, 4) do
            arr[i] = gen_rand_val(depth + 1)
        end
        return arr
    else
        local obj = {}
        local keys = { "t", "pid", "turn", "wx", "wy", "arg", "flag", "name", "meta" }
        for _ = 1, next_int(1, 5) do
            obj[keys[next_int(1, #keys)]] = gen_rand_val(depth + 1)
        end
        return obj
    end
end

do
    local rt_ok = true
    for iter = 1, 400 do
        local msg = {
            t = "FUZZ",
            seq = iter,
            payload = gen_rand_val(1),
        }
        local enc = proto.encode(msg)
        local dec, err = proto.decode(enc)
        if err ~= nil or not deep_eq(msg, dec) then
            rt_ok = false
            print("Roundtrip mismatch at iter=" .. iter .. " err=" .. tostring(err))
            break
        end
    end
    check(rt_ok, "400 randomized structured messages round-trip with 100% fidelity")
end

-- 5. Deterministic random byte-mutation fuzzing (600 corrupted inputs, zero crashes)
do
    local seed_corpus = {
        '{"t":"TURN","turn":12,"cmds":[{"op":"HERO_RALLY","id":1,"wx":320.5,"wy":240.25}]}',
        '{"t":"HELLO","proto":3,"mod_ver":"2.5.12","name":"玩家1P"}',
        '[[[1,2,3],{"a":"\\u4e2d\\u6587","b":false,"c":null}]]',
        '{"101":[true,false,null,-0.5,1e5,"x\\ny"]}',
    }
    local mut_ok = true
    for i = 1, 600 do
        local base = seed_corpus[next_int(1, #seed_corpus)]
        local bytes = { base:byte(1, #base) }
        local n_mut = next_int(1, 6)
        for _ = 1, n_mut do
            local act = next_int(1, 4)
            if act == 1 and #bytes > 0 then
                bytes[next_int(1, #bytes)] = next_int(0, 255)
            elseif act == 2 and #bytes > 1 then
                table.remove(bytes, next_int(1, #bytes))
            elseif act == 3 then
                table.insert(bytes, next_int(1, #bytes + 1), next_int(0, 255))
            else
                local tok = ({ 91, 93, 123, 125, 34, 92, 58, 44, 0, 117 })[next_int(1, 10)]
                table.insert(bytes, next_int(1, #bytes + 1), tok)
            end
        end
        local mutated = string.char(unpack(bytes))
        local ok_p = pcall(proto.decode, mutated)
        if not ok_p then
            mut_ok = false
            print("CRASH on mutation #" .. i)
            break
        end
    end
    check(mut_ok, "600 byte-mutated adversarial JSON inputs cause zero Lua errors")
end

print(string.format("PROTO_FUZZ_VERIFIER: %d PASS, %d FAIL", pass_cnt, fail_cnt))
if fail_cnt > 0 then error("suite failed: " .. tostring(fail_cnt) .. " failures") end
