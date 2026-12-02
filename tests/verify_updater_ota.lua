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

-- 8. P0-2: Protocol compatibility check & version skew guard
do
    local diff_bad_proto, err_proto = updater:_compute_ota_diff({
        version = "3.0.0",
        protocol = proto.PROTOCOL_VER + 1,
        files = { ["kr_mp/boot.lua"] = string.rep("A", 64) },
    }, "3.0.0")
    check("p02_reject_protocol_mismatch",
        diff_bad_proto == nil and err_proto == "protocol_mismatch",
        tostring(err_proto))

    local diff_skew, err_skew = updater:_compute_ota_diff({
        version = "2.5.12",
        protocol = proto.PROTOCOL_VER,
        files = { ["kr_mp/boot.lua"] = string.rep("A", 64) },
    }, "2.5.13")
    check("p02_reject_manifest_version_skew",
        diff_skew == nil and err_skew == "manifest_version_mismatch",
        tostring(err_skew))

    -- updater:update() with mismatched remote protocol refuses OTA and routes click to download page
    local dl_opened = 0
    local orig_open_dl = updater.open_download_page
    updater.open_download_page = function() dl_opened = dl_opened + 1; return true end
    local res_q = { {
        ok = true,
        url = "mock://version.json",
        backend = "mock",
        body = proto.encode({ version = "3.0.0", protocol = proto.PROTOCOL_VER + 1 }),
        manifest_body = proto.encode({
            version = "3.0.0",
            protocol = proto.PROTOCOL_VER + 1,
            files = { ["kr_mp/boot.lua"] = string.rep("B", 64) },
        }),
        manifest_base = "mock://client/",
    } }
    updater.checking = true
    updater._channel = { pop = function() return table.remove(res_q, 1) end }
    updater:update(0.016)
    check("p02_update_blocks_proto_jump",
        updater.has_update == true and updater.ota_ready == false and updater.ota_blocked_reason == "protocol_mismatch",
        tostring(updater.ota_blocked_reason))
    updater:request_update_action()
    check("p02_proto_jump_click_opens_download", dl_opened == 1, "dl_opened=" .. tostring(dl_opened))
    updater.open_download_page = orig_open_dl
end

-- 9. P0-2: PC Same-Volume Atomic Staging/Commit + UH.lua Auto-Rollback (boot fail & attempts>2) + Bad-Ver Skip + 30-Frame Confirm
if win_util.is_windows() then
    local updater_ota = require("kr_mp.updater_ota")
    local tmp_root = (win_util.get_env_utf8("TEMP") or "C:\\Windows\\Temp") .. "\\KRMP_P02_原子热更_" .. tostring(os.time())
    local saved_love = _G.love
    local saved_boot = package.loaded["kr_mp.boot"]
    local saved_rb_flag = _G.KR_MP_OTA_ROLLED_BACK
    _G.love = {
        system = { getOS = function() return "Windows" end },
        filesystem = {
            getSourceBaseDirectory = function() return tmp_root end,
        },
    }

    local v1_code = "-- stable v1\nreturn 'v1'\n"
    local v2_code = "-- broken v2\nreturn 'v2'\n"
    local added_code = "-- brand new file\nreturn 'new'\n"
    win_util.ensure_dir(tmp_root .. "\\kr_mp")
    win_util.write_file_utf8(tmp_root .. "\\kr_mp\\sample_mod.lua", v1_code)

    -- 9a. Mid-staging SHA mismatch aborts without modifying live file
    local ok_bad, bad_err = updater_ota.commit_files({
        files_map = { ["kr_mp/sample_mod.lua"] = v2_code },
        expected_hashes = { ["kr_mp/sample_mod.lua"] = string.rep("0", 64) },
        target_version = "2.6.99",
        prev_version = proto.MOD_VERSION,
        use_savedir = false,
        sha256_fn = updater.sha256_hex,
    })
    check("p02_stage_sha_mismatch_aborts",
        ok_bad == false and tostring(bad_err):find("stage_verify_failed", 1, true) ~= nil
        and win_util.read_file_utf8(tmp_root .. "\\kr_mp\\sample_mod.lua") == v1_code,
        tostring(bad_err))

    -- 9b. Valid atomic commit updates live file, creates .ota_backup & kr_mp_ota_pending.json, cleans .ota_stage
    local ok_c, cerr, cnt = updater_ota.commit_files({
        files_map = {
            ["kr_mp/sample_mod.lua"] = v2_code,
            ["kr_mp/added_mod.lua"] = added_code,
        },
        expected_hashes = {
            ["kr_mp/sample_mod.lua"] = updater.sha256_hex(v2_code),
            ["kr_mp/added_mod.lua"] = updater.sha256_hex(added_code),
        },
        target_version = "2.6.99",
        prev_version = proto.MOD_VERSION,
        use_savedir = false,
        sha256_fn = updater.sha256_hex,
    })
    check("p02_pc_atomic_commit_ok", ok_c == true and cnt == 2, tostring(cerr))
    check("p02_pc_live_updated", win_util.read_file_utf8(tmp_root .. "\\kr_mp\\sample_mod.lua") == v2_code)
    check("p02_pc_added_written", win_util.read_file_utf8(tmp_root .. "\\kr_mp\\added_mod.lua") == added_code)
    check("p02_pc_backup_has_v1", win_util.read_file_utf8(tmp_root .. "\\kr_mp\\.ota_backup\\sample_mod.lua") == v1_code)
    check("p02_pc_stage_cleaned", not win_util.dir_exists(tmp_root .. "\\kr_mp\\.ota_stage"))
    local pend0, loc0 = updater_ota.read_pending()
    check("p02_pc_pending_written",
        pend0 and loc0 == "pc_gamedir" and pend0.version == "2.6.99" and pend0.attempts == 0,
        pend0 and tostring(pend0.version) or "nil")

    -- 9c. UH.lua immediate rollback when boot:is_healthy() reports core module failure
    local UH = dofile("client/UH.lua")
    local boot_calls = {}
    local orig_preload_boot = package.preload["kr_mp.boot"]
    package.loaded["kr_mp.boot"] = nil
    package.preload["kr_mp.boot"] = function()
        local b = {}
        function b:init(tag)
            boot_calls[#boot_calls + 1] = tag
            self._ok = (tag == "UH_ROLLBACK")
            return self
        end
        function b:is_healthy()
            if self._ok then return true, {} end
            return false, { "kr_mp.hooks: simulated syntax break" }
        end
        return b
    end
    UH:init()
    check("p02_uh_boot_fail_triggers_pc_rollback",
        boot_calls[1] == "UH" and boot_calls[2] == "UH_ROLLBACK"
        and win_util.read_file_utf8(tmp_root .. "\\kr_mp\\sample_mod.lua") == v1_code
        and not win_util.file_exists(tmp_root .. "\\kr_mp\\added_mod.lua")
        and not win_util.file_exists(tmp_root .. "\\kr_mp\\kr_mp_ota_pending.json"),
        table.concat(boot_calls, ","))
    local bad_rec = updater_ota.read_bad_version()
    check("p02_bad_ver_blacklisted", bad_rec and bad_rec.version == "2.6.99", bad_rec and tostring(bad_rec.version) or "nil")
    check("p02_rolled_back_global_notice",
        type(_G.KR_MP_OTA_ROLLED_BACK) == "table" and _G.KR_MP_OTA_ROLLED_BACK.version == "2.6.99")

    -- 9d. updater:update() MUST skip blacklisted bad version v2.6.99 to prevent infinite update-crash loop
    local bad_q = { {
        ok = true,
        url = "mock://version.json",
        backend = "mock",
        body = proto.encode({ version = "2.6.99", protocol = proto.PROTOCOL_VER }),
        manifest_body = proto.encode({
            version = "2.6.99",
            protocol = proto.PROTOCOL_VER,
            files = { ["kr_mp/sample_mod.lua"] = updater.sha256_hex(v2_code) },
        }),
        manifest_base = "mock://client/",
    } }
    updater.checking = true
    updater._channel = { pop = function() return table.remove(bad_q, 1) end }
    updater:update(0.016)
    check("p02_updater_skips_blacklisted_ver",
        updater.ota_ready == false and updater.has_update == false and updater.status_text == "跳过异常版",
        tostring(updater.status_text))

    -- 9e. UH.lua attempts > 2 auto-rollback (simulating two early frame crashes before 30-frame confirm)
    updater_ota.clear_bad_version()
    local ok_c2 = updater_ota.commit_files({
        files_map = { ["kr_mp/sample_mod.lua"] = v2_code },
        target_version = "2.6.98",
        prev_version = proto.MOD_VERSION,
        use_savedir = false,
        sha256_fn = updater.sha256_hex,
    })
    check("p02_recommit_for_attempts_test", ok_c2 == true)
    boot_calls = {}
    package.loaded["kr_mp.boot"] = nil
    package.preload["kr_mp.boot"] = function()
        local b = {}
        function b:init(tag) boot_calls[#boot_calls + 1] = tag; return self end
        function b:is_healthy() return true, {} end
        return b
    end
    -- Boot 1 (attempts -> 1, crashes before 30 frames)
    UH:init()
    local p1 = updater_ota.read_pending()
    -- Boot 2 (attempts -> 2, crashes before 30 frames)
    package.loaded["kr_mp.boot"] = nil
    UH:init()
    local p2 = updater_ota.read_pending()
    -- Boot 3 (attempts -> 3 > 2 -> immediate pre-boot auto-rollback!)
    package.loaded["kr_mp.boot"] = nil
    UH:init()
    local bad2 = updater_ota.read_bad_version()
    check("p02_attempts_exceeded_auto_rollback",
        p1 and p1.attempts == 1 and p2 and p2.attempts == 2
        and boot_calls[3] == "UH_ROLLBACK"
        and win_util.read_file_utf8(tmp_root .. "\\kr_mp\\sample_mod.lua") == v1_code
        and bad2 and bad2.version == "2.6.98",
        table.concat(boot_calls, ","))

    -- 9f. 30-frame survival confirms boot & cleans pending + backup + stale bad_ver
    local ok_c3 = updater_ota.commit_files({
        files_map = { ["kr_mp/sample_mod.lua"] = v2_code },
        target_version = "2.6.96",
        prev_version = proto.MOD_VERSION,
        use_savedir = false,
        sha256_fn = updater.sha256_hex,
    })
    check("p02_commit_for_confirm_test", ok_c3 == true)
    local confirmed = updater_ota.confirm_boot_success(nil)
    check("p02_confirm_clears_pending_backup_and_old_bad",
        confirmed == true
        and not win_util.file_exists(tmp_root .. "\\kr_mp\\kr_mp_ota_pending.json")
        and not win_util.file_exists(tmp_root .. "\\kr_mp\\.ota_backup\\sample_mod.lua")
        and updater_ota.read_bad_version() == nil)

    -- 9g. Android SaveDir atomic commit + rollback to built-in
    local mem_fs = {}
    local saved_android = _G.IS_ANDROID
    _G.IS_ANDROID = true
    _G.love = {
        system = { getOS = function() return "Android" end },
        filesystem = {
            getSaveDirectory = function() return "/data/save" end,
            getRealDirectory = function(p) return mem_fs[p] and "/data/save" or "/apk/game.love" end,
            getInfo = function(p)
                if mem_fs[p] ~= nil then return { type = "file" } end
                local pref = p .. "/"
                for k in pairs(mem_fs) do
                    if k:sub(1, #pref) == pref then return { type = "directory" } end
                end
                return nil
            end,
            getDirectoryItems = function(dir)
                local seen, out = {}, {}
                local pref = (dir == "") and "" or (dir .. "/")
                for k in pairs(mem_fs) do
                    if k:sub(1, #pref) == pref then
                        local seg = k:sub(#pref + 1):match("^([^/]+)")
                        if seg and not seen[seg] then seen[seg] = true; out[#out + 1] = seg end
                    end
                end
                return out
            end,
            createDirectory = function() return true end,
            write = function(p, d) mem_fs[p] = d; return true end,
            read = function(p) return mem_fs[p] end,
            remove = function(p) mem_fs[p] = nil; return true end,
        },
    }
    local ok_sd, sd_err = updater_ota.commit_files({
        files_map = { ["kr_mp/boot.lua"] = v2_code },
        target_version = "2.6.97",
        prev_version = proto.MOD_VERSION,
        use_savedir = true,
        sha256_fn = updater.sha256_hex,
    })
    check("p02_android_savedir_commit_ok",
        ok_sd == true and mem_fs["kr_mp/boot.lua"] == v2_code and mem_fs["kr_mp_ota_pending.json"] ~= nil,
        tostring(sd_err))
    package.loaded["kr_mp.boot"] = nil
    package.preload["kr_mp.boot"] = function()
        local b = {}
        function b:init(tag) self._ok = (tag == "UH_ROLLBACK"); return self end
        function b:is_healthy() return self._ok, self._ok and {} or { "android_crash" } end
        return b
    end
    UH:init()
    check("p02_android_savedir_rollback_clears_overlay",
        mem_fs["kr_mp/boot.lua"] == nil and mem_fs["kr_mp_ota_active.txt"] == nil
        and mem_fs["kr_mp_ota_pending.json"] == nil and mem_fs["kr_mp_ota_bad_ver.json"] ~= nil)

    -- Restore globals & clean temp test dir
    _G.IS_ANDROID = saved_android
    package.preload["kr_mp.boot"] = orig_preload_boot
    package.loaded["kr_mp.boot"] = saved_boot
    _G.KR_MP_OTA_ROLLED_BACK = saved_rb_flag
    for _, rel in ipairs({
        "\\kr_mp\\sample_mod.lua", "\\kr_mp\\added_mod.lua",
        "\\kr_mp\\kr_mp_ota_pending.json", "\\kr_mp\\kr_mp_ota_bad_ver.json",
    }) do win_util.delete_file_utf8(tmp_root .. rel) end
    for _, sub in ipairs({ "\\kr_mp\\.ota_backup", "\\kr_mp\\.ota_stage", "\\kr_mp", "" }) do
        win_util.remove_dir_utf8(tmp_root .. sub)
    end
    _G.love = saved_love
end

print(string.format("verify_updater_ota: PASS=%d FAIL=%d", pass, fail))
assert(fail == 0, "verify_updater_ota failed!")
