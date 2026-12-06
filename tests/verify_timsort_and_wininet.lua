-- Unit test: render_timsort.dll 3-layer fix (4-arg/3-arg ffi_sort compat shim,
-- Win32 SetErrorMode suppression, PE64/SAC DLL probe, hooks_sim/boot wiring)
-- and WinINet proxy error (401/403/407/502/503/504) -> DIRECT automatic fallback.
local _KR_REPO = (os.getenv("KR_MP_REPO_ROOT") or "."):gsub("\\", "/")
package.path = _KR_REPO .. "/client/?.lua;" .. _KR_REPO .. "/client/?/init.lua;" .. package.path

-- Minimal stubs for FL 8.2.0 engine dependencies when running standalone under LuaJIT
package.loaded["hump.signal"] = { register = function() end, remove = function() end, emit = function() end }
package.loaded["grid_db"] = { find_waypoints = function() return {} end, waypoints_cache = {} }
package.loaded["entity_db"] = { entities = {}, get_template = function() return nil end, load = function() end }
package.loaded["storage"] = { load_slot = function() return {} end, save_slot = function() end }
package.loaded["klua.vector"] = { v = function(x, y) return { x = x, y = y } end }
package.loaded["klua.macros"] = {
    clamp = function(lo, hi, v) if v < lo then return lo elseif v > hi then return hi else return v end end,
}
package.loaded["klua.log"] = {
    new = function() return { error = function() end, info = function() end, debug = function() end } end,
}
package.loaded["sound_db"] = { queue = function() end, stop_all = function() end, resume = function() end }

local ffi = require("ffi")
local bit = require("bit")
local win_util = require("kr_mp.win_util")
local hooks = require("kr_mp.hooks")
local compat = require("kr_mp.hooks_sim_compat")
local hooks_sim = require("kr_mp.hooks_sim")
local boot = require("kr_mp.boot")

local pass_cnt, fail_cnt = 0, 0
local function check(name, cond, detail)
    if cond then
        pass_cnt = pass_cnt + 1
    else
        fail_cnt = fail_cnt + 1
        io.stderr:write(string.format("[FAIL] %s: %s\n", tostring(name), tostring(detail or "false")))
    end
end

-- === 1. sys.render:init compat_ffi_sort (4-arg stable merge sort + 3-arg passthrough) ===
do
    pcall(ffi.cdef, [[
        typedef struct {
            double sort_y;
            double pos_x;
            int    z;
            int    draw_order;
            int    lua_index;
        } RenderFrameFFI;
    ]])

    -- Exact FL 8.2.0 all/systems.lua:4055-4066 comparator semantics (boolean strict weak order)
    local function ffi_cmp(a, b)
        if a.z ~= b.z then return a.z < b.z end
        if a.sort_y ~= b.sort_y then return a.sort_y > b.sort_y end
        if a.draw_order ~= b.draw_order then return a.draw_order < b.draw_order end
        return a.pos_x < b.pos_x
    end

    local three_arg_calls = 0
    local function mock_ulh_timsort(arr, n, cmp)
        -- Mirrors FL 8.2.0 all/utils_lh.lua:219 crashing when passed cdata tmp as 2nd arg!
        if n <= 1 then return end
        three_arg_calls = three_arg_calls + 1
        for i = 1, n - 1 do
            local j = i
            while j > 0 and cmp(arr[j], arr[j - 1]) do
                local t_sy, t_px, t_z, t_do, t_li = arr[j].sort_y, arr[j].pos_x, arr[j].z, arr[j].draw_order, arr[j].lua_index
                arr[j].sort_y, arr[j].pos_x, arr[j].z, arr[j].draw_order, arr[j].lua_index =
                    arr[j - 1].sort_y, arr[j - 1].pos_x, arr[j - 1].z, arr[j - 1].draw_order, arr[j - 1].lua_index
                arr[j - 1].sort_y, arr[j - 1].pos_x, arr[j - 1].z, arr[j - 1].draw_order, arr[j - 1].lua_index =
                    t_sy, t_px, t_z, t_do, t_li
                j = j - 1
            end
        end
    end

    local S_sys = {
        render = {
            init = function(self, store)
                self.ffi_cmp = ffi_cmp
                self.ffi_sort = mock_ulh_timsort
                return "init_ok"
            end,
            on_insert = function() end,
            prepare_frame = function() end,
        },
    }

    compat.wrap_render_system(hooks, S_sys, nil)
    local rsys = S_sys.render
    local init_ret = rsys:init({})
    check("render_init_returns_orig", init_ret == "init_ok", tostring(init_ret))

    -- Helper: verify ordering, multiset preservation, and stability for equal keys
    local function verify_4arg_sort(label, n, filler)
        local cap = math.max(n, 1)
        local arr = ffi.new("RenderFrameFFI[?]", cap)
        local tmp = ffi.new("RenderFrameFFI[?]", cap)
        local seen_before = {}
        for i = 0, n - 1 do
            filler(arr[i], i)
            arr[i].lua_index = i + 1
            seen_before[i + 1] = true
        end
        local ok_s, err_s = pcall(rsys.ffi_sort, arr, tmp, 0, n)
        check(label .. "_no_crash", ok_s, tostring(err_s))
        if not ok_s then return end

        local ordered_ok = true
        local stable_ok = true
        local seen_after = {}
        for i = 0, n - 1 do
            seen_after[arr[i].lua_index] = (seen_after[arr[i].lua_index] or 0) + 1
            if i > 0 then
                if ffi_cmp(arr[i], arr[i - 1]) then
                    ordered_ok = false
                elseif not ffi_cmp(arr[i - 1], arr[i]) then
                    -- Equal sort keys: stability requires original lua_index order preserved!
                    if arr[i - 1].lua_index > arr[i].lua_index then
                        stable_ok = false
                    end
                end
            end
        end
        local multiset_ok = true
        for k = 1, n do
            if seen_after[k] ~= 1 or not seen_before[k] then multiset_ok = false end
        end
        check(label .. "_ordered", ordered_ok)
        check(label .. "_stable", stable_ok)
        check(label .. "_multiset", multiset_ok)
    end

    -- Edge sizes: n = 0, 1, 2, 17, 100
    verify_4arg_sort("sort4_n0", 0, function() end)
    verify_4arg_sort("sort4_n1", 1, function(f) f.z, f.sort_y, f.draw_order, f.pos_x = 3, 100, 1, 50 end)
    verify_4arg_sort("sort4_n2_rev", 2, function(f, i)
        f.z = (i == 0) and 5 or 2
        f.sort_y, f.draw_order, f.pos_x = 10, 1, 0
    end)
    verify_4arg_sort("sort4_n17_ties", 17, function(f, i)
        -- Intentional heavy ties across all 4 fields to stress stability
        f.z = (i * 7) % 3
        f.sort_y = ((i * 5) % 4) * 10.5
        f.draw_order = (i * 3) % 2
        f.pos_x = (i % 2) * 12.25
    end)
    verify_4arg_sort("sort4_n100_mixed", 100, function(f, i)
        local h = (i * 2654435761) % 997
        f.z = h % 5
        f.sort_y = ((h * 13) % 29) * 3.5
        f.draw_order = (h % 7) * 10
        f.pos_x = ((h * 3) % 11) * 1.25
    end)
    verify_4arg_sort("sort4_n100_already_sorted", 100, function(f, i)
        f.z = math.floor(i / 25)
        f.sort_y = 500 - i
        f.draw_order = i
        f.pos_x = i * 0.5
    end)
    verify_4arg_sort("sort4_n100_all_equal_stable", 100, function(f)
        f.z, f.sort_y, f.draw_order, f.pos_x = 2, 128.0, 10, 42.0
    end)

    -- Arbitrary sub-slice [5, 25) leaves elements outside untouched
    do
        local arr = ffi.new("RenderFrameFFI[?]", 30)
        local tmp = ffi.new("RenderFrameFFI[?]", 30)
        for i = 0, 29 do
            arr[i].z = 100 - i
            arr[i].sort_y = i
            arr[i].draw_order = i
            arr[i].pos_x = i
            arr[i].lua_index = 1000 + i
        end
        rsys.ffi_sort(arr, tmp, 5, 25)
        local outer_ok = true
        for i = 0, 4 do if arr[i].lua_index ~= 1000 + i then outer_ok = false end end
        for i = 25, 29 do if arr[i].lua_index ~= 1000 + i then outer_ok = false end end
        local inner_ok = true
        for i = 6, 24 do
            if ffi_cmp(arr[i], arr[i - 1]) then inner_ok = false end
        end
        check("sort4_subslice_outer_untouched", outer_ok)
        check("sort4_subslice_inner_ordered", inner_ok)
    end

    -- 3-arg passthrough (arr, n, cmp) invokes original ULH.ffi_timsort
    do
        local arr = ffi.new("RenderFrameFFI[?]", 6)
        for i = 0, 5 do
            arr[i].z = 6 - i
            arr[i].sort_y, arr[i].draw_order, arr[i].pos_x, arr[i].lua_index = 0, 0, 0, i + 1
        end
        three_arg_calls = 0
        rsys.ffi_sort(arr, 6, ffi_cmp)
        check("sort3_forwards_to_orig", three_arg_calls == 1 and arr[0].z == 1 and arr[5].z == 6)
    end

    -- Re-init (level reload) still re-wraps overwritten self.ffi_sort cleanly
    do
        rsys:init({})
        local arr = ffi.new("RenderFrameFFI[?]", 4)
        local tmp = ffi.new("RenderFrameFFI[?]", 4)
        for i = 0, 3 do
            arr[i].z = 10 - i
            arr[i].sort_y, arr[i].draw_order, arr[i].pos_x, arr[i].lua_index = 0, 0, 0, i + 1
        end
        local ok_r, err_r = pcall(rsys.ffi_sort, arr, tmp, 0, 4)
        check("sort4_survives_reinit", ok_r and arr[0].z == 7 and arr[3].z == 10, tostring(err_r))
    end
end

-- === 2. win_util.with_suppressed_error_box, probe_dll_load, hooks_sim & boot wiring ===
do
    -- Normal execution & multi-return preservation
    local a, b, c = win_util.with_suppressed_error_box(function()
        return 42, "ok", true
    end)
    check("suppress_box_normal_returns", a == 42 and b == "ok" and c == true)

    -- Exception protection + SetErrorMode restoration verification (using mocked k32 on Windows)
    if win_util.is_windows() then
        win_util.init_win32()
        local saved_k32 = win_util._k32
        local cur_mode = 0x0002 -- simulated existing SEM_NOGPFAULTERRORBOX
        local mode_log = {}
        local fake_last_err = 0
        local fake_load_handle = nil
        local freed_handles = 0

        local mock_k32 = setmetatable({
            SetErrorMode = function(m)
                local prev = cur_mode
                cur_mode = tonumber(m) or 0
                mode_log[#mode_log + 1] = cur_mode
                return prev
            end,
            LoadLibraryExW = function()
                return fake_load_handle
            end,
            FreeLibrary = function()
                freed_handles = freed_handles + 1
                return 1
            end,
            GetLastError = function()
                return fake_last_err
            end,
        }, { __index = saved_k32 })

        win_util._k32 = mock_k32
        local inside_mode = nil
        local v1, v2 = win_util.with_suppressed_error_box(function()
            inside_mode = cur_mode
            return "hello", 99
        end)
        check("suppress_box_sets_flags_and_restores",
            v1 == "hello" and v2 == 99
            and inside_mode == bit.bor(0x0002, 0x0001, 0x8000)
            and cur_mode == 0x0002,
            string.format("inside=0x%X after=0x%X", tonumber(inside_mode) or 0, cur_mode))

        local ok_err, err_msg = pcall(win_util.with_suppressed_error_box, function()
            error("simulated_load_crash")
        end)
        check("suppress_box_restores_on_error",
            (not ok_err) and tostring(err_msg):find("simulated_load_crash", 1, true) ~= nil and cur_mode == 0x0002,
            string.format("ok=%s err=%s mode=0x%X", tostring(ok_err), tostring(err_msg), cur_mode))

        -- PE64 & SAC 4551 probe tests using temp directory
        local tmp_dir = (os.getenv("KR_MP_TEST_TMP") or (win_util.get_env_utf8("TEMP") or "C:\\Windows\\Temp"))
            .. "\\krmp_timsort_probe_" .. tostring(os.time())
        win_util.ensure_dir(tmp_dir)

        local st_miss, err_miss = win_util.probe_dll_load(tmp_dir .. "\\nope.dll")
        check("probe_missing", st_miss == "missing" and err_miss == 0, tostring(st_miss))

        local bad_mz = tmp_dir .. "\\bad_mz.dll"
        win_util.write_file_utf8(bad_mz, "NOT_A_DLL_FILE_AT_ALL" .. string.rep("0", 128))
        local st_bad1 = win_util.probe_dll_load(bad_mz)
        check("probe_bad_mz", st_bad1 == "bad_pe", tostring(st_bad1))

        -- Valid MZ + PE\0\0 but PE32 (0x014C) instead of PE64 (0x8664)
        local pe32_bytes = "MZ" .. string.rep("\0", 58) .. string.char(0x80, 0, 0, 0)
            .. string.rep("\0", 64) .. "PE\0\0" .. string.char(0x4C, 0x01) .. string.rep("\0", 32)
        local pe32_path = tmp_dir .. "\\pe32.dll"
        win_util.write_file_utf8(pe32_path, pe32_bytes)
        local st_pe32 = win_util.probe_dll_load(pe32_path)
        check("probe_rejects_pe32", st_pe32 == "bad_pe", tostring(st_pe32))

        -- Valid MZ + PE\0\0 + AMD64 (0x8664)
        local pe64_bytes = "MZ" .. string.rep("\0", 58) .. string.char(0x80, 0, 0, 0)
            .. string.rep("\0", 64) .. "PE\0\0" .. string.char(0x64, 0x86) .. string.rep("\0", 32)
        local pe64_path = tmp_dir .. "\\render_timsort.dll"
        win_util.write_file_utf8(pe64_path, pe64_bytes)

        -- Mock Win11 Smart App Control block (GetLastError = 4551)
        fake_load_handle = nil
        fake_last_err = 4551
        local st_sac, err_sac = win_util.probe_dll_load(pe64_path)
        check("probe_sac_4551", st_sac == "sac_blocked_4551" and err_sac == 4551 and cur_mode == 0x0002,
            string.format("%s/%s", tostring(st_sac), tostring(err_sac)))

        -- Mock generic LoadLibrary failure (GetLastError = 126)
        fake_load_handle = nil
        fake_last_err = 126
        local st_fail, err_fail = win_util.probe_dll_load(pe64_path)
        check("probe_load_failed_126", st_fail == "load_failed" and err_fail == 126,
            string.format("%s/%s", tostring(st_fail), tostring(err_fail)))

        -- Mock successful LoadLibraryExW + FreeLibrary
        fake_load_handle = ffi.cast("void*", 0x770000)
        freed_handles = 0
        local st_ok, err_ok = win_util.probe_dll_load(pe64_path)
        check("probe_mock_ok_frees_handle", st_ok == "ok" and err_ok == 0 and freed_handles == 1,
            string.format("%s/%s freed=%d", tostring(st_ok), tostring(err_ok), freed_handles))

        -- Verify hooks_sim.install_simulation records render_timsort_status & wraps require("simulation") under suppressed mode
        local saved_love = _G.love
        _G.love = {
            system = { getOS = function() return "Windows" end },
            filesystem = { getSourceBaseDirectory = function() return tmp_dir end },
        }
        fake_load_handle = nil
        fake_last_err = 4551
        local req_sim_mode = nil
        local saved_loaded_sim = package.loaded["simulation"]
        local saved_loaded_km = package.loaded["klua.macros"]
        local saved_loaded_edb = package.loaded["entity_db"]
        local saved_loaded_sys = package.loaded["systems"]
        local saved_preload_sim = package.preload["simulation"]
        package.loaded["simulation"] = nil
        package.preload["simulation"] = function()
            req_sim_mode = cur_mode
            return {
                init = function() end,
                queue_insert_entity = function() end,
                insert_entity = function() end,
                remove_entity = function() end,
                update = function() end,
                do_tick = function() end,
            }
        end
        package.loaded["klua.macros"] = { clamp = function(lo, hi, v) return math.max(lo, math.min(hi, v)) end }
        package.loaded["entity_db"] = { entities = {}, load = function() end }
        package.loaded["systems"] = { render = { init = function() end, on_insert = function() end, prepare_frame = function() end } }

        local fake_hooks = {
            wrap_once = hooks.wrap_once,
            orig_pairs = pairs,
            boot = { log = function() end },
        }
        hooks_sim.install_simulation(fake_hooks)

        package.loaded["simulation"] = saved_loaded_sim
        package.loaded["klua.macros"] = saved_loaded_km
        package.loaded["entity_db"] = saved_loaded_edb
        package.loaded["systems"] = saved_loaded_sys
        package.preload["simulation"] = saved_preload_sim
        _G.love = saved_love
        win_util._k32 = saved_k32

        check("hooks_sim_sets_timsort_status_contract",
            fake_hooks.render_timsort_status == "sac_blocked_4551" and fake_hooks.render_timsort_err == 4551,
            string.format("%s/%s", tostring(fake_hooks.render_timsort_status), tostring(fake_hooks.render_timsort_err)))
        check("hooks_sim_requires_simulation_with_suppressed_box",
            req_sim_mode == bit.bor(0x0002, 0x0001, 0x8000) and cur_mode == 0x0002,
            string.format("req_mode=0x%X after=0x%X", tonumber(req_sim_mode) or 0, cur_mode))

        -- Real FL 8.2.0 DLL smoke probe if present on this Windows machine
        if win_util.file_exists("D:\\FL8.2.0\\render_timsort.dll") then
            local real_st, real_err = win_util.probe_dll_load("D:\\FL8.2.0\\render_timsort.dll")
            check("probe_real_fl820_dll_ok", real_st == "ok" and real_err == 0,
                string.format("%s/%s", tostring(real_st), tostring(real_err)))
        end

        -- Cleanup temp files
        win_util.delete_file_utf8(bad_mz)
        win_util.delete_file_utf8(pe32_path)
        win_util.delete_file_utf8(pe64_path)
        win_util.remove_dir_utf8(tmp_dir)
    end

    -- Verify boot toast mapping for all non-ok statuses
    local toasts = boot._TIMSORT_STATUS_TOASTS
    check("boot_toast_sac", type(toasts.sac_blocked_4551) == "string" and toasts.sac_blocked_4551:find("Win11", 1, true) ~= nil)
    check("boot_toast_bad_pe", type(toasts.bad_pe) == "string" and toasts.bad_pe:find("缺失或损坏", 1, true) ~= nil)
    check("boot_toast_missing", type(toasts.missing) == "string" and toasts.missing:find("缺失或损坏", 1, true) ~= nil)
    check("boot_toast_load_failed", type(toasts.load_failed) == "string" and toasts.load_failed:find("加载失败", 1, true) ~= nil)
end

-- === 3. WinINet POST & GET proxy error (401/403/407/502/503/504) -> DIRECT fallback ===
do
    local post_chunk, perr = loadstring(
        win_util.WININET_THREAD_POST_SRC .. "\nreturn kr_wininet_post, kr_post_needs_direct, kr_post_direct_is_better"
    )
    check("wininet_post_src_compiles", type(post_chunk) == "function", tostring(perr))
    local kr_wininet_post, kr_post_needs_direct, kr_post_direct_is_better = post_chunk()

    local get_chunk, gerr = loadstring(
        win_util.WININET_THREAD_GET_SRC .. "\nreturn kr_wininet_get, kr_wininet_is_proxy_err"
    )
    check("wininet_get_src_compiles", type(get_chunk) == "function", tostring(gerr))
    local kr_wininet_get, kr_wininet_is_proxy_err = get_chunk()

    -- Pure logic helper checks (run on every OS)
    for _, code in ipairs({ 0, 401, 403, 407, 502, 503, 504 }) do
        check("post_needs_direct_" .. code, kr_post_needs_direct("<html>err</html>", "wininet", code) == true)
        check("get_is_proxy_err_" .. code, kr_wininet_is_proxy_err(code) == true)
    end
    check("post_needs_direct_non_json_400", kr_post_needs_direct("<html>Bad Request</html>", "wininet", 400) == true)
    check("post_no_retry_json_429", kr_post_needs_direct('{"ok":false,"error":"rate_limit"}', "wininet", 429) == false)
    check("post_no_retry_200", kr_post_needs_direct('{"ok":true}', "wininet", 200) == false)
    check("post_direct_better_200_over_401", kr_post_direct_is_better("Unauthorized", 401, '{"ok":true}', "wininet", 200) == true)
    check("post_direct_not_better_connfail_over_401", kr_post_direct_is_better("Unauthorized", 401, nil, "wininet_connect_fail", 0) == false)
    check("post_direct_better_json429_over_proxy407", kr_post_direct_is_better("", 407, '{"ok":false,"error":"rate_limit"}', "wininet", 429) == true)

    if win_util.is_windows() then
        local orig_ffi_load = ffi.load

        -- Helper to mock wininet POST with per-access_type responses (mode 0 = PRECONFIG, mode 1 = DIRECT)
        local function run_mock_post(resp_by_mode)
            local modes_called = {}
            local read_done = {}
            local handle_to_mode = {}
            local next_id = 0x100
            ffi.load = function(lib)
                if lib ~= "wininet" then return orig_ffi_load(lib) end
                return {
                    InternetOpenA = function(_, mode)
                        local m = tonumber(mode)
                        modes_called[#modes_called + 1] = m
                        next_id = next_id + 1
                        local h = ffi.cast("void*", next_id)
                        handle_to_mode[tostring(h)] = m
                        return h
                    end,
                    InternetSetOptionA = function() return 1 end,
                    InternetConnectA = function(hNet)
                        local m = handle_to_mode[tostring(hNet)]
                        local r = resp_by_mode[m]
                        if r and r.connect_fail then return nil end
                        next_id = next_id + 1
                        local h = ffi.cast("void*", next_id)
                        handle_to_mode[tostring(h)] = m
                        return h
                    end,
                    HttpOpenRequestA = function(hConn)
                        local m = handle_to_mode[tostring(hConn)]
                        next_id = next_id + 1
                        local h = ffi.cast("void*", next_id)
                        handle_to_mode[tostring(h)] = m
                        return h
                    end,
                    HttpSendRequestA = function(hReq)
                        local m = handle_to_mode[tostring(hReq)]
                        local r = resp_by_mode[m]
                        return (r and r.send_fail) and 0 or 1
                    end,
                    HttpQueryInfoA = function(hReq, _, code_buf)
                        local m = handle_to_mode[tostring(hReq)]
                        local r = resp_by_mode[m]
                        code_buf[0] = (r and r.status) or 0
                        return 1
                    end,
                    InternetReadFile = function(hReq, buf, _, bread)
                        local key = tostring(hReq)
                        if read_done[key] then bread[0] = 0; return 1 end
                        read_done[key] = true
                        local m = handle_to_mode[key]
                        local body = (resp_by_mode[m] and resp_by_mode[m].body) or ""
                        if #body > 0 then ffi.copy(buf, body, #body) end
                        bread[0] = #body
                        return 1
                    end,
                    InternetCloseHandle = function() return 1 end,
                }
            end
            local ok_c, b, t, s = pcall(kr_wininet_post, "https://kr-mp-report-eixhrorj.edgeone.dev/report", '{"test":1}', 13000, nil)
            ffi.load = orig_ffi_load
            assert(ok_c, tostring(b))
            return b, t, s, modes_called
        end

        -- 401 from proxy -> DIRECT returns 200 JSON!
        do
            local b, t, s, modes = run_mock_post({
                [0] = { status = 401, body = "<html>401 Proxy Unauthorized</html>" },
                [1] = { status = 200, body = '{"ok":true,"code":"R-4010"}' },
            })
            check("post_401_falls_back_to_direct_200",
                s == 200 and t == "wininet_direct" and b == '{"ok":true,"code":"R-4010"}'
                and #modes == 2 and modes[1] == 0 and modes[2] == 1,
                string.format("s=%s t=%s modes=%d", tostring(s), tostring(t), #modes))
        end

        -- 407 from proxy -> DIRECT returns 200 JSON!
        do
            local b, t, s, modes = run_mock_post({
                [0] = { status = 407, body = "" },
                [1] = { status = 200, body = '{"ok":true,"code":"R-4070"}' },
            })
            check("post_407_falls_back_to_direct_200",
                s == 200 and t == "wininet_direct" and b == '{"ok":true,"code":"R-4070"}' and #modes == 2)
        end

        -- 502 from proxy -> DIRECT returns 200 JSON!
        do
            local b, t, s, modes = run_mock_post({
                [0] = { status = 502, body = "Bad Gateway" },
                [1] = { status = 200, body = '{"ok":true,"code":"R-5020"}' },
            })
            check("post_502_falls_back_to_direct_200",
                s == 200 and t == "wininet_direct" and b == '{"ok":true,"code":"R-5020"}' and #modes == 2)
        end

        -- Non-JSON 400 HTML from proxy -> DIRECT returns 200 JSON!
        do
            local b, t, s, modes = run_mock_post({
                [0] = { status = 400, body = "<html>Proxy Rejected</html>" },
                [1] = { status = 200, body = '{"ok":true,"code":"R-4000"}' },
            })
            check("post_html400_falls_back_to_direct_200",
                s == 200 and t == "wininet_direct" and b == '{"ok":true,"code":"R-4000"}' and #modes == 2)
        end

        -- Real JSON 429 from API -> does NOT duplicate POST to DIRECT
        do
            local b, t, s, modes = run_mock_post({
                [0] = { status = 429, body = '{"ok":false,"error":"rate_limit"}' },
                [1] = { status = 200, body = '{"ok":true}' },
            })
            check("post_json429_no_redundant_retry",
                s == 429 and t == "wininet" and #modes == 1,
                string.format("s=%s t=%s modes=%d", tostring(s), tostring(t), #modes))
        end

        -- 401 from proxy + DIRECT connect failure -> preserves original 401 instead of wiping it
        do
            local b, t, s, modes = run_mock_post({
                [0] = { status = 401, body = "<html>401</html>" },
                [1] = { connect_fail = true },
            })
            check("post_401_direct_fail_preserves_401",
                s == 401 and t == "wininet" and b == "<html>401</html>" and #modes == 2)
        end

        -- Helper to mock wininet GET with per-access_type responses
        local function run_mock_get(resp_by_mode)
            local modes_called = {}
            local read_done = {}
            local handle_to_mode = {}
            local next_id = 0x500
            ffi.load = function(lib)
                if lib ~= "wininet" then return orig_ffi_load(lib) end
                return {
                    InternetOpenA = function(_, mode)
                        local m = tonumber(mode)
                        modes_called[#modes_called + 1] = m
                        next_id = next_id + 1
                        local h = ffi.cast("void*", next_id)
                        handle_to_mode[tostring(h)] = m
                        return h
                    end,
                    InternetSetOptionA = function() return 1 end,
                    InternetOpenUrlA = function(hNet)
                        local m = handle_to_mode[tostring(hNet)]
                        local r = resp_by_mode[m]
                        if r and r.open_fail then return nil end
                        next_id = next_id + 1
                        local h = ffi.cast("void*", next_id)
                        handle_to_mode[tostring(h)] = m
                        return h
                    end,
                    HttpQueryInfoA = function(hUrl, _, code_buf)
                        local m = handle_to_mode[tostring(hUrl)]
                        local r = resp_by_mode[m]
                        code_buf[0] = (r and r.status) or 0
                        return 1
                    end,
                    InternetReadFile = function(hUrl, buf, _, bread)
                        local key = tostring(hUrl)
                        if read_done[key] then bread[0] = 0; return 1 end
                        read_done[key] = true
                        local m = handle_to_mode[key]
                        local body = (resp_by_mode[m] and resp_by_mode[m].body) or ""
                        if #body > 0 then ffi.copy(buf, body, #body) end
                        bread[0] = #body
                        return 1
                    end,
                    InternetCloseHandle = function() return 1 end,
                }
            end
            local st = {}
            local ok_c, b, t, s = pcall(kr_wininet_get, "https://gitee.com/chiyu-studio/chiyu-kr-coop/raw/main/version.json", 65536, "UA", 8000, st)
            ffi.load = orig_ffi_load
            assert(ok_c, tostring(b))
            return b, t, s, modes_called, st
        end

        -- GET 407 -> DIRECT 200
        do
            local b, t, s, modes, st = run_mock_get({
                [0] = { status = 407, body = "" },
                [1] = { status = 200, body = '{"version":"2.6.6"}' },
            })
            check("get_407_falls_back_to_direct_200",
                s == 200 and t == "wininet_direct" and b == '{"version":"2.6.6"}' and st.direct == true and #modes == 2,
                string.format("s=%s t=%s modes=%d", tostring(s), tostring(t), #modes))
        end

        -- GET 401 -> DIRECT 200
        do
            local b, t, s, modes, st = run_mock_get({
                [0] = { status = 401, body = "" },
                [1] = { status = 200, body = '{"version":"2.6.6"}' },
            })
            check("get_401_falls_back_to_direct_200",
                s == 200 and t == "wininet_direct" and b == '{"version":"2.6.6"}' and st.direct == true and #modes == 2)
        end

        -- GET 404 -> no unnecessary DIRECT retry
        do
            local b, t, s, modes = run_mock_get({
                [0] = { status = 404, body = "" },
                [1] = { status = 200, body = '{"version":"2.6.6"}' },
            })
            check("get_404_no_redundant_retry", b == nil and s == 404 and #modes == 1)
        end
    end
end

print(string.format("test_timsort_and_wininet: %d passed, %d failed", pass_cnt, fail_cnt))
if fail_cnt > 0 then
    error("test_timsort_and_wininet failed (" .. tostring(fail_cnt) .. " failures)")
end
