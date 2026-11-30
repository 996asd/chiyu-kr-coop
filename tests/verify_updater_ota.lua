-- Verify OTA updater hardening, Gitee API v5 Base64 decoding, Windows Chinese-path I/O,
-- catalog.lua WAF-safe UTF-8 parity, and update button / server-version state transitions.
package.path = "client/?.lua;client/?/init.lua;" .. package.path

local catalog = require("kr_mp.catalog")
local proto = require("kr_mp.proto")
local win_util = require("kr_mp.win_util")
local updater = require("kr_mp.updater")

local pass, fail = 0, 0
local function check(name, cond, detail)
    if cond then
        pass = pass + 1
    else
        fail = fail + 1
        print("FAIL [" .. name .. "]: " .. tostring(detail or ""))
    end
end

-- 1. catalog.lua WAF-safe Base64 decoding parity
check("catalog_counts",
    catalog.TOTAL_STAGES == 201 and catalog.TOTAL_HEROES == 105 and catalog.TOTAL_TOWERS == 59,
    string.format("%d/%d/%d", catalog.TOTAL_STAGES, catalog.TOTAL_HEROES, catalog.TOTAL_TOWERS))
check("catalog_stage_24", catalog.get_stage_info(24).name == "沙漠之鹰", catalog.get_stage_info(24).name)
check("catalog_stage_251", catalog.get_stage_info(251).name == "利尼维亚城堡", catalog.get_stage_info(251).name)
check("catalog_stage_101", catalog.get_stage_label(101) == "5代·第101关 树之海洋", catalog.get_stage_label(101))
check("catalog_hero_53", catalog.get_hero_label(53) == "维斯珀", catalog.get_hero_label(53))
check("catalog_hero_54", catalog.get_hero_label(54) == "蕾琳", catalog.get_hero_label(54))
check("catalog_hero_105", catalog.get_hero_label(105) == "静默猎手", catalog.get_hero_label(105))
check("catalog_tower_1", catalog.get_tower_name(1) == "圣骑士殿堂", catalog.get_tower_name(1))
check("catalog_tower_59", catalog.get_tower_name(59) == "猫头鹰骑兵", catalog.get_tower_name(59))
check("catalog_summary", catalog.format_tower_summary({ 1, 2, 3, 4, 5 }) == "圣骑士殿堂、皇家弓箭手、奥术法师、三管加农炮 等5座",
    catalog.format_tower_summary({ 1, 2, 3, 4, 5 }))

-- Verify every single entry decoded to a non-empty valid UTF-8 string
local bad_names = 0
for _, p in ipairs(catalog.STAGE_PACKS) do
    if type(p.name) ~= "string" or #p.name == 0 then bad_names = bad_names + 1 end
    for _, s in ipairs(p.stages) do
        if type(s.name) ~= "string" or #s.name == 0 then bad_names = bad_names + 1 end
    end
end
for _, p in ipairs(catalog.HERO_PACKS) do
    if type(p.name) ~= "string" or #p.name == 0 then bad_names = bad_names + 1 end
    for _, h in ipairs(p.heroes) do
        if type(h.name) ~= "string" or #h.name == 0 then bad_names = bad_names + 1 end
    end
end
for _, p in ipairs(catalog.TOWER_PACKS) do
    if type(p.name) ~= "string" or #p.name == 0 then bad_names = bad_names + 1 end
    for _, t in ipairs(p.towers) do
        if type(t.name) ~= "string" or #t.name == 0 then bad_names = bad_names + 1 end
    end
end
check("catalog_all_nonempty", bad_names == 0, "bad_names=" .. tostring(bad_names))

-- 2. Embeddable WinINet thread snippet compiles cleanly
local fn_wi, wi_err = loadstring(win_util.WININET_THREAD_GET_SRC .. "\nreturn kr_wininet_get, kr_wininet_close")
check("wininet_src_compiles", type(fn_wi) == "function", wi_err)

-- 3. SHA-256 test vectors
check("sha256_empty",
    updater.sha256_hex("") == "E3B0C44298FC1C149AFBF4C8996FB92427AE41E4649B934CA495991B7852B855",
    updater.sha256_hex(""))
check("sha256_abc",
    updater.sha256_hex("abc") == "BA7816BF8F01CFEA414140DE5DAE2223B00361A396177A9CB410FF61F20015AD",
    updater.sha256_hex("abc"))

-- 4. Gitee API v5 Base64 JSON decoder (handles \n, \\n, escaped \/, padding, and binary bytes)
local voice_codec = require("kr_mp.voice_codec")
local sample_lua = "-- 中文测试 沙漠之鹰\nreturn { a = 1 / 2, b = '??' }\n"
local b64_raw = voice_codec.b64_encode(sample_lua)
-- Inject JSON-escaped slashes & newlines like Gitee API v5 responses
local b64_mangled = b64_raw:gsub("/", "\\/"):sub(1, 12) .. "\\n" .. b64_raw:gsub("/", "\\/"):sub(13)
local gitee_json = '{"type":"file","encoding":"base64","size":48,"name":"test.lua","content":"' .. b64_mangled .. '"}'
local dec_body, dec_err = updater._decode_gitee_api_json(gitee_json)
check("gitee_api_decode_lua", dec_body == sample_lua and dec_err == nil, tostring(dec_err))

local bin_str = string.char(0, 1, 2, 127, 128, 254, 255, 63, 62, 61)
local bin_b64 = voice_codec.b64_encode(bin_str):gsub("/", "\\/")
local dec_bin, bin_err = updater._decode_gitee_api_json('{"encoding":"base64","content":"' .. bin_b64 .. '"}')
check("gitee_api_decode_binary", dec_bin == bin_str and bin_err == nil, tostring(bin_err))

local bad_dec, bad_err = updater._decode_gitee_api_json('{"message":"404 File Not Found"}')
check("gitee_api_reject_non_b64", bad_dec == nil and bad_err == "gitee_api_no_b64", tostring(bad_err))

-- 5. Mirror priority order: Gitee Raw -> Gitee API v5 -> GitHub Raw
local ver_urls = updater:get_candidate_urls()
check("mirror_ver_order",
    #ver_urls >= 3
    and ver_urls[#ver_urls - 2]:find("gitee.com/", 1, true) ~= nil
    and ver_urls[#ver_urls - 1]:sub(1, 12) == "gitee_api://"
    and ver_urls[#ver_urls]:find("githubusercontent.com/", 1, true) ~= nil,
    table.concat(ver_urls, " | "))

local base_urls = updater:get_client_base_urls()
check("mirror_base_order",
    #base_urls >= 3
    and base_urls[#base_urls - 2]:find("gitee.com/", 1, true) ~= nil
    and base_urls[#base_urls - 1]:sub(1, 12) == "gitee_api://"
    and base_urls[#base_urls]:find("githubusercontent.com/", 1, true) ~= nil,
    table.concat(base_urls, " | "))

-- 6. Windows Chinese-path write + read + nested directory creation via updater helpers
if win_util.is_windows() then
    local tmp_root = (win_util.get_env_utf8("TEMP") or "C:\\Windows\\Temp") .. "\\KRMP_中文更新测试_" .. tostring(os.time())
    local saved_love = _G.love
    _G.love = {
        filesystem = {
            getSourceBaseDirectory = function() return tmp_root end,
        },
    }
    local payload = "-- 中文路径热更新成功\nreturn 820\n"
    local ok_w, werr = updater._write_local_client_file("kr_mp/assets/subdir_test.lua", payload, false)
    check("win_chinese_path_write", ok_w == true, tostring(werr))
    local read_back = updater._read_local_client_file("kr_mp/assets/subdir_test.lua")
    check("win_chinese_path_read", read_back == payload, tostring(read_back))
    -- Clean up temp Chinese test directory
    win_util.delete_file_utf8(tmp_root .. "\\kr_mp\\assets\\subdir_test.lua")
    local ok_w32, _, k32 = win_util.init_win32()
    if ok_w32 and k32 then
        local ffi = require("ffi")
        pcall(ffi.cdef, "int32_t RemoveDirectoryW(const uint16_t* lpPathName);")
        for _, sub in ipairs({ "\\kr_mp\\assets", "\\kr_mp", "" }) do
            local wp = win_util.utf8_to_wide(tmp_root .. sub)
            if wp then pcall(k32.RemoveDirectoryW, wp) end
        end
    end
    _G.love = saved_love
end

-- 7. note_server_version triggers background check & request_update_action retries OTA before opening browser
do
    local start_calls = 0
    local dl_calls = 0
    local ota_calls = 0
    local toasts = {}
    local orig_start_check = updater.start_check
    local orig_open_dl = updater.open_download_page
    local orig_start_ota = updater.start_ota_apply

    updater.overlay = { show_toast = function(_, msg) toasts[#toasts + 1] = msg end }
    updater.checking = false
    updater.ota_ready = false
    updater.ota_updating = false
    updater.ota_applied = false
    updater.has_update = false
    updater.ota_manifest_tried_manual = false
    updater.auto_apply_on_ready = false
    updater.start_check = function(self, manual)
        start_calls = start_calls + 1
        return true
    end
    updater.open_download_page = function(self)
        dl_calls = dl_calls + 1
        return true
    end
    updater.start_ota_apply = function(self)
        ota_calls = ota_calls + 1
        return true
    end

    updater:note_server_version("9.9.9")
    check("server_ver_sets_update", updater.has_update == true and updater.latest_version == "9.9.9")
    check("server_ver_auto_checks_manifest", start_calls == 1, "start_calls=" .. tostring(start_calls))

    -- First click while has_update & not ota_ready retries manifest check with auto_apply_on_ready
    updater:request_update_action()
    check("first_click_retries_ota_check", start_calls == 2 and dl_calls == 0 and updater.auto_apply_on_ready == true,
        string.format("start=%d dl=%d auto=%s", start_calls, dl_calls, tostring(updater.auto_apply_on_ready)))

    -- Second click if manifest still unavailable opens download page
    updater:request_update_action()
    check("second_click_opens_download", dl_calls == 1, "dl_calls=" .. tostring(dl_calls))

    -- Once ota_ready becomes true, click starts OTA apply
    updater.ota_ready = true
    updater:request_update_action()
    check("ready_click_starts_ota", ota_calls == 1, "ota_calls=" .. tostring(ota_calls))

    -- Simulate OTA worker error: preserves ota_ready for 1-click retry & surfaces concise file/error toast
    local q = { { kind = "error", file = "kr_mp/catalog.lua", err = "wininet_http_451" } }
    updater.ota_updating = true
    updater._ota_channel = { pop = function() return table.remove(q, 1) end }
    updater:_poll_ota()
    check("ota_error_preserves_ready_and_detail",
        updater.ota_updating == false and updater.ota_ready == true
        and updater.last_ota_err == "kr_mp/catalog.lua: wininet_http_451"
        and toasts[#toasts]:find("catalog.lua", 1, true) ~= nil,
        tostring(updater.last_ota_err) .. " | " .. tostring(toasts[#toasts]))

    updater.start_check = orig_start_check
    updater.open_download_page = orig_open_dl
    updater.start_ota_apply = orig_start_ota
end

print(string.format("verify_updater_ota: PASS=%d FAIL=%d", pass, fail))
assert(fail == 0, "verify_updater_ota failed!")
