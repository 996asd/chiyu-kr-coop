local _KR_REPO = (os.getenv("KR_MP_REPO_ROOT") or "."):gsub("\\", "/")
local _KR_TMP = (os.getenv("KR_MP_TEST_TMP") or (_KR_REPO .. "/tests/.tmp_run")):gsub("\\", "/")
-- Unit tests for Worker 5 fixes:
--   1. Legacy official UH.lua SHA-256 whitelist + non-UH MODIFIED_CLIENT_FILES guard
--   2. coop:leave_match() ordering preserves frozen runtime_snapshot.heroes (+ capture double guard)
--   3. Frozen peer env, ENDED snapshot phase + outcome, prev_issue_fname retention + note merge, render_timsort_status
--   4. diagnostics_cloud single-build Gzip upload + non-JSON HTTP error diagnostic logging
--   5. sakura_workers empty-host filtering & WinINet 407/502/503/504/non-JSON-401 DIRECT retry
package.path = _KR_REPO .. "/client/?.lua;" .. _KR_REPO .. "/client/?/init.lua;" .. package.path

local pass_cnt, fail_cnt = 0, 0
local function check(cond, name)
    if cond then
        pass_cnt = pass_cnt + 1
    else
        fail_cnt = fail_cnt + 1
        io.stderr:write("FAIL: " .. tostring(name) .. "\n")
    end
end

local function has_tag(tags, want)
    if type(tags) ~= "table" then return false end
    for i = 1, #tags do
        if tags[i] == want then return true end
    end
    return false
end

local tmp_root = _KR_TMP .. "/diag_sakura_w5_tmp"
local sim_now = 200.0
local vfs = {}
local mem_files = {}
local last_clip = nil
local created_threads = {}
local channels = {}

local function make_channel(name)
    local q = {}
    local ch = {
        clear = function() q = {} end,
        push = function(_, v) q[#q + 1] = v end,
        pop = function()
            if #q == 0 then return nil end
            return table.remove(q, 1)
        end,
    }
    channels[name] = ch
    return ch
end

_G.KR_FL_VERSION = "8.2.0"
_G.TICK_LENGTH = 1 / 60
_G.love = {
    getVersion = function() return 11, 5, 0 end,
    timer = { getTime = function() return sim_now end },
    system = {
        getOS = function() return "Windows" end,
        setClipboardText = function(s) last_clip = s; return true end,
    },
    graphics = { getWidth = function() return 1280 end, getHeight = function() return 720 end },
    filesystem = {
        getSourceBaseDirectory = function() return tmp_root end,
        getSaveDirectory = function() return tmp_root end,
        read = function(rel) return vfs[rel] end,
    },
    thread = {
        getChannel = function(name) return channels[name] or make_channel(name) end,
        newThread = function(src)
            local fn, err = loadstring(src)
            assert(fn, "thread syntax error: " .. tostring(err))
            local th = {
                start = function(self, ...) self.started_args = { ... } end,
                getError = function() return nil end,
            }
            created_threads[#created_threads + 1] = th
            return th
        end,
    },
}

local proto = require("kr_mp.proto")
local win_util = require("kr_mp.win_util")
local updater = require("kr_mp.updater")
local telemetry = require("kr_mp.diagnostics_telemetry")
local diagnostics = require("kr_mp.diagnostics")
local cloud = require("kr_mp.diagnostics_cloud")
local sakura_workers = require("kr_mp.sakura_workers")

-- Stub Win32 file/desktop helpers to pure in-memory store (zero disk/Explorer side effects, cross-platform CI safe)
local orig_read = win_util.read_file_utf8
local orig_write = win_util.write_file_utf8
local orig_del = win_util.delete_file_utf8
local orig_ensure = win_util.ensure_dir
local orig_desktop = win_util.get_desktop_dir
local orig_reveal = win_util.reveal_in_explorer

local function norm_path(p) return tostring(p or ""):gsub("\\", "/") end
win_util.ensure_dir = function() return true end
win_util.read_file_utf8 = function(p) return mem_files[norm_path(p)] end
win_util.write_file_utf8 = function(p, data) mem_files[norm_path(p)] = tostring(data or ""); return true, nil end
win_util.delete_file_utf8 = function(p) mem_files[norm_path(p)] = nil; return true end
win_util.get_desktop_dir = function() return tmp_root .. "\\Desktop" end
win_util.reveal_in_explorer = function() end
proto.get_writable_dir = function() return tmp_root end

-- ============================================================================
-- 1. Legacy Official UH.lua SHA-256 Whitelist & Non-UH MODIFIED_CLIENT_FILES
-- ============================================================================
do
    local coop_bytes = "-- fake coop module\nreturn {}\n"
    local coop_sha = updater.sha256_hex(coop_bytes)
    local cur_uh_sha = "ACDF15C561E994B2918B4A3FFAB4A0A660743DBC0ECA839730EC462B01E72701"
    local legacy_lf_sha = "A82B223417543319A341FBA23E26FE39C474C058131DB90CC812C128A0D3D4E5"
    local legacy_crlf_sha = "B2A8898BAB56D8137C40B87BA9167F36F839D57976889AF3A87955C5084426CD"
    local tampered_uh_sha = "DEADBEEF00112233445566778899AABBCCDDEEFF00112233445566778899AABB"

    local orig_sha256 = updater.sha256_hex
    local mock_sha_map = {}
    updater.sha256_hex = function(data)
        if mock_sha_map[data] then return mock_sha_map[data] end
        return orig_sha256(data)
    end

    local mf_json = proto.encode({
        version = "2.6.3",
        files = {
            ["UH.lua"] = cur_uh_sha,
            ["kr_mp/coop.lua"] = coop_sha,
        },
    })

    local mock_boot = {
        script_hash = "12345678",
        lobby = { net_tab = "sakura", peer_mod_ver = proto.MOD_VERSION, peer_os = "Windows" },
        lockstep = { input_delay_turns = 2, turn_ticks = 3 },
        log = function() end,
    }
    diagnostics:init(mock_boot, nil)
    -- Seed real network jitter so we can verify UH.lua never swallows real network hints
    for _ = 1, 8 do diagnostics:record_rtt(260) end

    -- 1A. Official legacy UH.lua (36d742b LF: A82B223417...) -> clean + legacy_uh recorded + no MODIFIED_CLIENT_FILES
    vfs = {
        ["kr_mp/manifest.json"] = mf_json,
        ["UH.lua"] = "OFFICIAL_LEGACY_UH_LF",
        ["kr_mp/coop.lua"] = coop_bytes,
    }
    mock_sha_map["OFFICIAL_LEGACY_UH_LF"] = legacy_lf_sha
    local mf_legacy = diagnostics:check_manifest(true)
    check(mf_legacy.status == "clean", "1A: legacy official UH.lua (LF) keeps manifest status=clean")
    check(mf_legacy.ok_count == 2 and #mf_legacy.modified == 0 and #mf_legacy.missing == 0,
        "1A: legacy official UH.lua counted in ok_count and omitted from modified")
    check(mf_legacy.legacy_uh == "A82B223417", "1A: records legacy_uh short prefix A82B223417")

    local rep_legacy = diagnostics:build_report("manual")
    check(not has_tag(rep_legacy._summary.tags, "MODIFIED_CLIENT_FILES"),
        "1A: legacy official UH.lua never adds MODIFIED_CLIENT_FILES")
    check(rep_legacy._summary.env_noise == false, "1A: legacy official UH.lua env_noise=false")
    check(type(rep_legacy._summary.player_hint) == "string" and rep_legacy._summary.player_hint:find("网络延迟", 1, true) ~= nil,
        "1A: legacy official UH.lua preserves real network hint")

    local prev_legacy = cloud.get_preview_summary(diagnostics)
    check(prev_legacy.detail:find("文件校验:正常", 1, true) ~= nil and prev_legacy.detail:find("旧引导器", 1, true) ~= nil,
        "1A: preview summary displays 正常(旧引导器) for legacy official UH.lua")

    -- 1B. Official legacy UH.lua (CRLF variant) -> also clean
    vfs["UH.lua"] = "OFFICIAL_LEGACY_UH_CRLF"
    mock_sha_map["OFFICIAL_LEGACY_UH_CRLF"] = legacy_crlf_sha
    local mf_crlf = diagnostics:check_manifest(true)
    check(mf_crlf.status == "clean" and mf_crlf.legacy_uh == "B2A8898BAB",
        "1B: legacy official UH.lua (CRLF) keeps manifest status=clean")

    -- 1C. Unknown tampered UH.lua -> check_manifest detects modified, while telemetry guards non-UH MODIFIED_CLIENT_FILES
    vfs["UH.lua"] = "TAMPERED_UNKNOWN_UH"
    mock_sha_map["TAMPERED_UNKNOWN_UH"] = tampered_uh_sha
    local mf_bad_uh = diagnostics:check_manifest(true)
    check(mf_bad_uh.status == "modified" and #mf_bad_uh.modified == 1 and mf_bad_uh.modified[1] == "UH.lua(DEADBEEF00)",
        "1C: unknown tampered UH.lua is still flagged modified in check_manifest")
    check(telemetry.has_non_uh_modification(mf_bad_uh) == false,
        "1C: has_non_uh_modification returns false for UH.lua-only delta")

    local sum_uh_only = telemetry.build_summary({
        reason = "manual",
        env = { mod_version = proto.MOD_VERSION, os = "Windows" },
        integrity = mf_bad_uh,
        network = { mode = "sakura", peer_mod_ver = proto.MOD_VERSION, peer_os = "Windows" },
    })
    check(not has_tag(sum_uh_only.tags, "MODIFIED_CLIENT_FILES"),
        "1C: build_summary does not tag MODIFIED_CLIENT_FILES for UH.lua-only delta")
    check(sum_uh_only.severity == "info", "1C: UH.lua-only delta does not elevate severity to warn")
    local live_uh = diagnostics:get_live_player_hint()
    check(type(live_uh) == "string" and live_uh:find("网络延迟", 1, true) ~= nil,
        "1C: get_live_player_hint does not swallow network hint on UH.lua-only delta")

    -- 1D. Real kr_mp/coop.lua modification -> modified + MODIFIED_CLIENT_FILES + ENV_NOISE + warn
    vfs["UH.lua"] = "OFFICIAL_CUR_UH"
    mock_sha_map["OFFICIAL_CUR_UH"] = cur_uh_sha
    vfs["kr_mp/coop.lua"] = "-- tampered coop code"
    local mf_bad_coop = diagnostics:check_manifest(true)
    check(mf_bad_coop.status == "modified" and telemetry.has_non_uh_modification(mf_bad_coop) == true,
        "1D: modified kr_mp/coop.lua detected as non-UH modification")
    local rep_bad_coop = diagnostics:build_report("manual")
    check(has_tag(rep_bad_coop._summary.tags, "MODIFIED_CLIENT_FILES"),
        "1D: modified kr_mp/coop.lua tags MODIFIED_CLIENT_FILES")
    check(rep_bad_coop._summary.env_noise == true and rep_bad_coop._summary.severity == "warn",
        "1D: modified kr_mp/coop.lua sets env_noise=true and severity=warn")
    local live_bad_coop = diagnostics:get_live_player_hint()
    check(type(live_bad_coop) == "string" and live_bad_coop:find("补丁文件有改动", 1, true) ~= nil,
        "1D: get_live_player_hint warns on modified kr_mp file")
    local prev_bad_coop = cloud.get_preview_summary(diagnostics)
    check(prev_bad_coop.detail:find("文件校验:modified(改1/缺0)", 1, true) ~= nil,
        "1D: preview summary displays modified(改1/缺0) for real kr_mp modification")

    updater.sha256_hex = orig_sha256
    vfs = {}
end

-- ============================================================================
-- 2. coop:leave_match() Ordering + Frozen Heroes + Double Guard
-- ============================================================================
do
    -- Stub FL engine dependencies required by kr_mp.coop
    package.loaded["hump.signal"] = { register = function() end }
    package.loaded["entity_db"] = {}
    package.loaded["klua.macros"] = {}
    package.loaded["game_settings"] = {}
    package.loaded["storage"] = { load_slot = function() return {} end }

    local coop = require("kr_mp.coop")
    local reset_saw_active = false
    local reset_saw_cfg = false
    local mock_boot = {
        script_hash = "CAFEBABE",
        coop = coop,
        lobby = { net_tab = "online", peer_mod_ver = "2.6.3", peer_os = "Android" },
        hooks = { render_timsort_status = "sac_blocked_4551", render_timsort_err = 4551 },
        transport = { is_online = function() return true end, get_rtt_ms = function() return 45 end },
        log = function() end,
    }
    diagnostics:init(mock_boot, nil)
    mock_boot.diagnostics = diagnostics

    local mock_ls = {
        active = true,
        phase = "RUNNING",
        turn_ticks = 3,
        input_delay_turns = 2,
        sync_ok_count = 30,
        hot_resume_count = 0,
        cold_reconnect_count = 0,
        highest_complete_turn = 100,
        history_nonempty = {},
        reset = function(self)
            reset_saw_active = (coop:is_active() == true)
            reset_saw_cfg = (coop.cfg ~= nil)
            diagnostics:on_match_end(self.phase, self)
            self.active = false
            self.phase = "IDLE"
        end,
    }
    mock_boot.lockstep = mock_ls

    coop.boot = mock_boot
    coop.lockstep = mock_ls
    coop.active = true
    coop.cfg = { level_idx = 101, seed = 555666, heroes = { 53, 54 } }
    coop.hero_ids = { [1] = 101, [2] = 202 }
    _G.game = {
        store = {
            tick = 1800,
            paused = true,
            game_outcome = { victory = true, stars = 3 },
            entities = {
                [101] = {
                    id = 101, template_name = "hero_vesper",
                    health = { hp = 420, dead = false },
                    hero = { level = 6, skills = { arrow_to_the_knee = { level = 3 } } },
                    _mp_skills_applied = true,
                },
                [202] = {
                    id = 202, template_name = "hero_raelyn",
                    health = { hp = 680, dead = false },
                    hero = { level = 7, skills = { dark_army = { level = 2 } } },
                    _mp_skills_applied = true,
                },
            },
        },
    }

    diagnostics:on_match_start(1, coop.cfg, false, "online")
    coop:leave_match()

    check(reset_saw_active and reset_saw_cfg,
        "2A: coop:leave_match calls lockstep:reset() BEFORE clearing coop.active & coop.cfg")
    check(coop.active == false and coop.cfg == nil,
        "2A: coop:leave_match still clears active & cfg after reset")
    check(diagnostics.last_match ~= nil and diagnostics.last_match.runtime_snapshot ~= nil,
        "2A: on_match_end froze runtime_snapshot inside last_match")
    local frozen_heroes = diagnostics.last_match.runtime_snapshot.heroes
    check(type(frozen_heroes) == "table" and #frozen_heroes == 2
        and frozen_heroes[1].tpl == "hero_vesper" and frozen_heroes[2].tpl == "hero_raelyn",
        "2A: frozen runtime_snapshot.heroes retains both P1 & P2 heroes after leave_match()")

    -- 2B. Double-guard in capture_runtime_snapshot even when coop.active=false while hero_ids still populated
    local snap_inactive = telemetry.capture_runtime_snapshot(mock_boot)
    check(snap_inactive and type(snap_inactive.heroes) == "table" and #snap_inactive.heroes == 2,
        "2B: capture_runtime_snapshot double guard captures heroes via non-empty coop.hero_ids")

    -- ========================================================================
    -- 3. Frozen Peer Env, ENDED Phase, Outcome, render_timsort_status, prev_issue_fname
    -- ========================================================================
    -- Simulate peer leaving lobby & game unloaded 18 minutes after match ended
    mock_boot.lobby.peer_mod_ver = nil
    mock_boot.lobby.peer_os = nil
    _G.game = nil

    local post_rep = diagnostics:build_report("manual")
    check(post_rep.network.peer_mod_ver == "2.6.3" and post_rep.network.peer_os == "Android",
        "3A: post-match report preserves frozen peer_mod_ver & peer_os after peer disconnects")
    check(post_rep.runtime_snapshot.phase == "ENDED" and post_rep.runtime_snapshot.end_phase == "RUNNING",
        "3B: frozen runtime_snapshot sets phase=ENDED and preserves end_phase=RUNNING")
    check(post_rep.match and post_rep.match.outcome == "victory",
        "3B: post-match report records match.outcome=victory from store.game_outcome")
    check(post_rep.env.render_timsort_status == "sac_blocked_4551" and post_rep.env.render_timsort_err == 4551,
        "3C: build_report records env.render_timsort_status & render_timsort_err")

    -- Verify defeat outcome recording too
    _G.game = { store = { tick = 600, game_outcome = { victory = false }, entities = {} } }
    diagnostics:on_match_start(1, { level_idx = 102, seed = 777 }, false, "lan")
    diagnostics:on_match_end("RUNNING", mock_ls)
    local defeat_rep = diagnostics:build_report("manual")
    check(defeat_rep.match and defeat_rep.match.outcome == "defeat",
        "3B: post-match report records match.outcome=defeat when victory=false")
    _G.game = nil

    -- 3D. prev_issue_fname survives local export, merges user note, then clears on cloud ok or next match start
    mem_files = {}
    diagnostics:init(mock_boot, nil)
    diagnostics:on_crash("kr_mp/hooks_sim.lua:123: boom\nstack traceback:\n\tkr_mp/hooks_sim.lua:123: in function 'do_tick'")
    -- Simulate restart
    diagnostics:init(mock_boot, nil)
    local saved_prev = diagnostics.prev_issue_fname
    check(type(saved_prev) == "string" and saved_prev:match("^crash_") ~= nil,
        "3D: restart detects saved crash report in prev_issue_fname")

    diagnostics.upload.note = "重启后先点本地导出，再点云上传 114.22.33.44"
    local ok_exp, exp_path = diagnostics:export_user_report("manual")
    check(ok_exp == true and type(exp_path) == "string", "3D: export_user_report succeeds for prev_issue_fname")
    check(diagnostics.prev_issue_fname == saved_prev,
        "3D: local export does NOT clear prev_issue_fname (so cloud upload still finds it)")
    local exp_doc = proto.decode(mem_files[norm_path(exp_path)] or "")
    check(type(exp_doc) == "table" and type(exp_doc.note) == "string"
        and exp_doc.note:find("重启后先点本地导出", 1, true) ~= nil
        and exp_doc.note:find("114.22.33.44", 1, true) == nil,
        "3D: reused prev_issue_fname export merges sanitized user note")

    -- Cloud upload resolves the exact same prev_issue_fname, and cloud.on_ok clears it
    local _, reused_flag = diagnostics:_resolve_or_build_report("cloud_upload", false)
    check(reused_flag == true, "3D: cloud upload after local export still reuses prev_issue_fname")
    diagnostics.upload._reused_prev = true
    diagnostics:on_cloud_upload_ok({ code = "R-W5OK", bytes = 999 })
    check(diagnostics.prev_issue_fname == nil, "3D: cloud upload success clears prev_issue_fname")

    -- New match start also clears prev_issue_fname
    diagnostics.prev_issue_fname = saved_prev
    diagnostics:on_match_start(1, { level_idx = 101, seed = 1 }, false, "lan")
    check(diagnostics.prev_issue_fname == nil, "3D: on_match_start clears prev_issue_fname")
end

-- ============================================================================
-- 4. diagnostics_cloud: Single-Build Gzip Upload & Non-JSON HTTP Error Logging
-- ============================================================================
do
    local resolve_calls = 0
    local captured_logs = {}
    local function make_cloud_diag(big_payload)
        resolve_calls = 0
        captured_logs = {}
        local logs_arr = { "[BOOT] ok" }
        if big_payload then
            for i = 1, 200 do
                logs_arr[i] = string.format("[LOG %03d] %s", i, string.rep("Z", 3000))
            end
        end
        local d = {
            upload = cloud.new_state(),
            has_unread_issue = true,
            prev_issue_fname = nil,
            boot = {
                log = function(_, fmt, ...) captured_logs[#captured_logs + 1] = string.format(fmt, ...) end,
                overlay = { show_toast = function() end },
            },
            _collect_secrets = function() return { "secret_tok_987654" } end,
            sanitize_text = diagnostics.sanitize_text,
            _resolve_or_build_report = function(_, _reason, archive_if_new)
                resolve_calls = resolve_calls + 1
                check(archive_if_new == true, "4A: archive_if_new=true passed once")
                return {
                    format = "kr-mp-report-v1",
                    reason = "manual",
                    env = { mod_version = proto.MOD_VERSION, os = "Windows" },
                    match = { level_idx = 101, level_name = "L101", last_tick = 600 },
                    logs = logs_arr,
                }, false
            end,
        }
        return d
    end

    -- 4A. Normal Gzip upload: _resolve_or_build_report called strictly ONCE (no double build / double archive!)
    _G.love.data = {
        compress = function(_, _, data)
            return "\x1f\x8bSMALL_GZIP_PAYLOAD"
        end,
    }
    created_threads = {}
    local d1 = make_cloud_diag(false)
    local ok1, st1 = cloud.start(d1, nil, nil, "gzip单次构包测试", "lobby_modal")
    check(ok1 == true and st1 == "sending" and resolve_calls == 1,
        "4A: Gzip HTTPS upload builds & archives report strictly ONCE (calls=" .. tostring(resolve_calls) .. ")")
    check(#created_threads == 1 and created_threads[1].started_args[5] == true,
        "4A: Gzip upload dispatches compressed thread payload")

    -- 4B. Even when compressed payload exceeds 480KB and falls back to 480KB trim, still only 1 _resolve_or_build_report!
    local comp_calls = 0
    _G.love.data = {
        compress = function(_, _, data)
            comp_calls = comp_calls + 1
            if comp_calls == 1 then
                -- Force wire_body > 480KB on first attempt to trigger in-memory re-trim
                return string.rep("A", 490 * 1024)
            end
            return "\x1f\x8bTRIMMED_OK"
        end,
    }
    created_threads = {}
    local d2 = make_cloud_diag(true)
    local ok2 = cloud.start(d2, nil, nil, "超大压缩回退测试", "lobby_modal")
    check(ok2 == true and resolve_calls == 1 and comp_calls == 2,
        "4B: oversized gzip fallback trims in-memory without calling _resolve_or_build_report a second time")

    _G.love.data = nil

    -- 4C. Non-JSON HTTP error (e.g. 502 HTML from proxy) logs status, tag & sanitized truncated <=100B body
    local d3 = make_cloud_diag(false)
    d3.upload.state = "sending"
    d3.upload.via = "https"
    local html_502 = "<html><body>502 Bad Gateway from proxy 114.22.33.44 token=secret_tok_987654 "
        .. string.rep("X", 200) .. "</body></html>"
    cloud.handle_http_result(d3, { status = 502, tag = "wininet_proxy", body = html_502 })
    local found_nonjson_log = false
    for _, line in ipairs(captured_logs) do
        if line:find("Non-JSON HTTP error", 1, true) then
            found_nonjson_log = true
            check(line:find("status=502", 1, true) ~= nil and line:find("tag=wininet_proxy", 1, true) ~= nil,
                "4C: non-JSON HTTP error log includes status & tag")
            check(line:find("114.22.33.44", 1, true) == nil and line:find("secret_tok_987654", 1, true) == nil,
                "4C: non-JSON HTTP error log sanitizes IP & secrets")
            local body_part = line:match("body=(.*)$") or ""
            check(#body_part > 0 and #body_part <= 100,
                "4C: non-JSON HTTP error log truncates body snippet to <=100 bytes (got " .. tostring(#body_part) .. ")")
        end
    end
    check(found_nonjson_log, "4C: handle_http_result logs diagnostic line on non-JSON HTTP 502")
end

-- ============================================================================
-- 5. sakura_workers: Empty-Host Filtering & WinINet Proxy DIRECT Retry
-- ============================================================================
do
    -- 5A. parse_api_refresh excludes host="" / whitespace / nil from nodes_by_id & rec, never produces ":29556"
    local _, rec, tlist = sakura_workers.parse_api_refresh({
        user = { id = 1, name = "Tester", group = { name = "免费", level = 1 }, traffic = { 0, 10737418240 } },
        nodes = {
            ["10"] = { id = 10, name = "下线空主机节点", host = "", vip = 0, flag = 4 + 8 },
            ["11"] = { id = 11, name = "空格主机节点", host = "   ", vip = 0, flag = 4 + 8 },
            ["12"] = { id = 12, name = "正常多线节点", host = "frp-ok.natfrp.cloud", vip = 0, flag = 4 + 8 + 2048 },
        },
        stats = { nodes = { { id = 10, online = 1, load = 5 }, { id = 11, online = 1, load = 5 }, { id = 12, online = 1, load = 12 } } },
        tunnels = {
            { id = 1001, name = "bad_empty", type = "tcp", node = 10, local_port = 17777, remote = 29556, online = true },
            { id = 1002, name = "bad_space", type = "tcp", node = 11, local_port = 17777, remote = 29557, online = true },
            { id = 1003, name = "good_node", type = "tcp", node = 12, local_port = 17777, remote = 29558, online = true },
        },
    }, 17777)

    check(#rec == 1 and rec[1].id == 12 and rec[1].host == "frp-ok.natfrp.cloud",
        "5A: parse_api_refresh excludes empty/whitespace host nodes from recommended nodes")
    local by_id = {}
    for _, t in ipairs(tlist) do by_id[t.id] = t end
    check(by_id[1001] ~= nil and by_id[1001].addr == nil,
        "5A: tunnel on host='' node does NOT produce ':29556' (addr=nil)")
    check(by_id[1002] ~= nil and by_id[1002].addr == nil,
        "5A: tunnel on whitespace host node does NOT produce invalid addr (addr=nil)")
    check(by_id[1003] ~= nil and by_id[1003].addr == "frp-ok.natfrp.cloud:29558",
        "5A: tunnel on valid host produces exact host:port")

    -- 5B. Verify API_WORKER_CODE compiles & wininet_request retries DIRECT on 407/502/503/504 & non-JSON 401,
    --     while NOT retrying on Sakura API JSON 401 (bad token).
    local src = sakura_workers.API_WORKER_CODE
    local fn_full, ferr = loadstring(src, "API_WORKER_CODE")
    check(fn_full ~= nil, "5B: API_WORKER_CODE compiles cleanly: " .. tostring(ferr))

    local p_start = src:find("local function is_proxy_http_err", 1, true)
    local p_end = src:find("local function api_call", 1, true)
    check(p_start ~= nil and p_end ~= nil and p_end > p_start, "5B: located is_proxy_http_err + wininet_request block")
    if p_start and p_end then
        local harness_src = [[
            local proto = require("kr_mp.proto")
            local _prefer_direct = false
            local _calls = {}
            local _queue = {}
            local function wininet_request_once(_ffi, _bit, _wi, access_type)
                _calls[#_calls + 1] = access_type
                local nxt = table.remove(_queue, 1)
                return nxt[1], nxt[2], nxt[3]
            end
            local orig_req = require
            local function require(name)
                if name == "ffi" then
                    return { os = "Windows", cdef = function() end, load = function() return {} end }
                end
                return orig_req(name)
            end
        ]] .. "\n" .. src:sub(p_start, p_end - 1) .. [[
            return {
                run = function(queue)
                    _prefer_direct = false
                    _calls = {}
                    _queue = queue
                    local b, c, e = wininet_request("api.natfrp.com", "GET", "/v4/user/info", "tok", nil)
                    return b, c, e, _calls, _prefer_direct
                end,
            }
        ]]
        local loader, lerr = loadstring(harness_src, "wininet_retry_harness")
        check(loader ~= nil, "5B: wininet retry harness compiles: " .. tostring(lerr))
        if loader then
            local h = loader()
            -- Proxy 407 -> retries DIRECT (1) and succeeds
            local b1, c1, e1, calls1, pref1 = h.run({
                { "Proxy Auth Required", 407, nil },
                { '{"id":1}', 200, nil },
            })
            check(c1 == 200 and not e1 and #calls1 == 2 and calls1[1] == 0 and calls1[2] == 1 and pref1 == true,
                "5B: HTTP 407 triggers DIRECT (1) retry and enables _prefer_direct")

            -- Proxy 502 -> retries DIRECT (1)
            local _, c2, _, calls2, pref2 = h.run({
                { "<html>502 Bad Gateway</html>", 502, nil },
                { '{"id":1}', 200, nil },
            })
            check(c2 == 200 and #calls2 == 2 and calls2[2] == 1 and pref2 == true,
                "5B: HTTP 502 triggers DIRECT (1) retry")

            -- Non-JSON 401 (captive portal/proxy HTML) -> retries DIRECT (1)
            local _, c3, _, calls3, pref3 = h.run({
                { "<html>Unauthorized Proxy</html>", 401, nil },
                { '{"id":1}', 200, nil },
            })
            check(c3 == 200 and #calls3 == 2 and calls3[2] == 1 and pref3 == true,
                "5B: Non-JSON 401 triggers DIRECT (1) retry")

            -- Sakura API JSON 401 (bad user token) -> must NOT retry DIRECT!
            local _, c4, _, calls4, pref4 = h.run({
                { '{"error":"invalid token"}', 401, nil },
                { '{"id":1}', 200, nil },
            })
            check(c4 == 401 and #calls4 == 1 and calls4[1] == 0 and pref4 == false,
                "5B: Sakura API JSON 401 does NOT falsely retry DIRECT")
        end
    end
end

-- Restore win_util stubs
win_util.read_file_utf8 = orig_read
win_util.write_file_utf8 = orig_write
win_util.delete_file_utf8 = orig_del
win_util.ensure_dir = orig_ensure
win_util.get_desktop_dir = orig_desktop
win_util.reveal_in_explorer = orig_reveal

print(string.format("VERIFY_DIAG_AND_SAKURA_FIXES: PASS=%d FAIL=%d", pass_cnt, fail_cnt))
if fail_cnt > 0 then
    error("verify_diag_and_sakura_fixes failed with " .. tostring(fail_cnt) .. " failures")
end
