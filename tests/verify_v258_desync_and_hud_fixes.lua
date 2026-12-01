local _KR_REPO = (os.getenv("KR_MP_REPO_ROOT") or "."):gsub("\\", "/")
package.path = _KR_REPO .. "/client/?.lua;" .. package.path

local pass_cnt, fail_cnt = 0, 0
local function check(cond, msg)
    if cond then
        pass_cnt = pass_cnt + 1
    else
        fail_cnt = fail_cnt + 1
        io.write("FAIL: " .. tostring(msg) .. "\n")
    end
end

-- Minimal stubs before loading KR-MP modules
DRAW_FPS = 30
TICK_LENGTH = 1 / 30
REF_W = 1024
REF_H = 768
IS_ANDROID = false
KR_FL_VERSION = "8.2.0"
main = { params = { fps = 30 } }
love = {
    timer = { getTime = function() return os.clock() end },
    filesystem = { getSourceBaseDirectory = function() return _KR_REPO end },
    graphics = {},
    system = { getOS = function() return "Windows" end },
    getVersion = function() return 0, 10, 2 end,
}

package.loaded["klua.log"] = {
    new = function() return { error = function() end, info = function() end, debug = function() end } end,
}
package.loaded["klua.macros"] = {
    clamp = function(lo, hi, v) if v < lo then return lo elseif v > hi then return hi else return v end end,
}
package.loaded["hump.signal"] = {
    emit = function() end,
    register = function() end,
    remove = function() end,
}
package.loaded["grid_db"] = { find_waypoints = function() return {} end, waypoints_cache = {} }
package.loaded["sound_db"] = { queue = function() end, stop_all = function() end, resume = function() end }
package.loaded["storage"] = { active_slot_idx = 1, load_slot = function() return {} end, save_slot = function() return true end }
package.loaded["socket"] = { tcp = function() return nil end, udp = function() return nil end, gettime = function() return os.clock() end }
package.loaded["entity_db"] = { get_template = function() return nil end, entities = {} }

-- =========================================================================
-- 1. Self-healing hooks.wrap_once against external in-place overwrites
-- =========================================================================
local hooks = require("kr_mp.hooks")
hooks.boot = { log = function() end }
local sync_active = true
hooks.is_sync_active = function() return sync_active end
hooks.is_mp_active = function() return sync_active end

local demo_tbl = {}
local calls = {}
local function raw_fn(x)
    calls[#calls + 1] = "raw:" .. tostring(x)
    return x
end
demo_tbl.fn = raw_fn

local w1 = hooks.wrap_once(demo_tbl, "fn", "tag_a", function(orig)
    return function(x)
        calls[#calls + 1] = "A"
        return orig(x)
    end
end)
local w2 = hooks.wrap_once(demo_tbl, "fn", "tag_b", function(orig)
    return function(x)
        calls[#calls + 1] = "B"
        return orig(x)
    end
end)
-- Undisturbed re-wraps must be no-ops (idempotent!)
local w1_again = hooks.wrap_once(demo_tbl, "fn", "tag_a", function(orig)
    return function(x) calls[#calls + 1] = "A2"; return orig(x) end
end)
local w2_again = hooks.wrap_once(demo_tbl, "fn", "tag_b", function(orig)
    return function(x) calls[#calls + 1] = "B2"; return orig(x) end
end)
check(w1 == true and w2 == true, "wrap_once installs stacked wrappers A and B")
check(w1_again == false and w2_again == false, "wrap_once stays idempotent on undisturbed chain")
calls = {}
demo_tbl.fn(1)
check(table.concat(calls, ",") == "B,A,raw:1", "stacked call order is B->A->raw")

-- Simulate hero_enhance_mod:restore_runtime_originals() clobbering tbl.fn back to raw_fn!
demo_tbl.fn = raw_fn
local w1_heal = hooks.wrap_once(demo_tbl, "fn", "tag_a", function(orig)
    return function(x) calls[#calls + 1] = "A_healed"; return orig(x) end
end)
local w2_heal = hooks.wrap_once(demo_tbl, "fn", "tag_b", function(orig)
    return function(x) calls[#calls + 1] = "B_healed"; return orig(x) end
end)
local w1_heal_dup = hooks.wrap_once(demo_tbl, "fn", "tag_a", function(orig)
    return function(x) calls[#calls + 1] = "A_dup"; return orig(x) end
end)
check(w1_heal == true and w2_heal == true, "wrap_once detects clobber and self-heals both tags")
check(w1_heal_dup == false, "self-healed wrapper stays idempotent afterwards")
calls = {}
demo_tbl.fn(2)
check(table.concat(calls, ",") == "B_healed,A_healed,raw:2", "healed chain executes B_healed->A_healed->raw")

-- =========================================================================
-- 2. hero_enhance_mod guard + hooks_cross_arch fresh __ffe_ntg & soldier guard
-- =========================================================================
local ntg_map = { [1195] = 147, [1209] = 147, [1217] = 147, [2001] = 10, [2002] = 20 }
local fake_P = {
    nodes_to_goal = function(_, pi, spi, ni)
        return ntg_map[ni] or 100
    end,
}
package.loaded["path_db"] = fake_P

-- Raw utils.find_foremost_enemy returning tied enemies in reverse ID order (1217, 1209, 1195)
local function raw_ffe(ents)
    local out = {}
    for i = 1, #ents do out[i] = ents[i] end
    return out[1], out, out[1] and out[1].__ffe_pos
end
local fake_U = { find_foremost_enemy = raw_ffe }
package.loaded["utils"] = fake_U

local hem_enabled_sp = true
local fake_hem = {
    original_utils = { find_foremost_enemy = raw_ffe },
    is_enabled = function() return hem_enabled_sp end,
    restore_runtime_originals = function(self)
        fake_U.find_foremost_enemy = self.original_utils.find_foremost_enemy
    end,
}
package.loaded["hero_enhance_mod"] = fake_hem

local compat = require("kr_mp.hooks_sim_compat")
compat.install_cross_arch_determinism_guards(hooks)
compat.guard_hero_enhance_mod(hooks)

-- Sync active -> hem:is_enabled() must be forced false
check(fake_hem:is_enabled() == false, "hero_enhance_mod:is_enabled() forced false during sync")
sync_active = false
check(fake_hem:is_enabled() == true, "hero_enhance_mod:is_enabled() preserved in single-player")
sync_active = true

-- Even after hero_enhance_mod:restore_runtime_originals() clobbers utils.find_foremost_enemy,
-- our guard + self-healing wrap_once immediately re-wraps det_xarch_ffe!
fake_hem:restore_runtime_originals()
local e1217 = { id = 1217, enemy = {}, nav_path = { pi = 1, spi = 1, ni = 1217 }, __ffe_pos = { x = 1, y = 1 } }
local e1209 = { id = 1209, enemy = {}, nav_path = { pi = 1, spi = 1, ni = 1209 }, __ffe_pos = { x = 2, y = 2 } }
local e1195 = { id = 1195, enemy = {}, nav_path = { pi = 1, spi = 1, ni = 1195 }, __ffe_pos = { x = 3, y = 3 } }
local first, list, fpos = fake_U.find_foremost_enemy({ e1217, e1209, e1195 })
check(first and first.id == 1195, "post-restore_runtime_originals tie-break picks lowest ID #1195")
check(list[1].id == 1195 and list[2].id == 1209 and list[3].id == 1217, "post-restore_runtime_originals sorts 1195 < 1209 < 1217")
check(fpos == e1195.__ffe_pos, "ppos tracks sorted foremost enemy")

-- Stale __ffe_ntg cached from an earlier tick must be recomputed fresh!
local e_front = { id = 2001, enemy = {}, nav_path = { pi = 1, spi = 1, ni = 2001 }, __ffe_ntg = 999 }
local e_back  = { id = 2002, enemy = {}, nav_path = { pi = 1, spi = 1, ni = 2002 }, __ffe_ntg = 20 }
local f_fresh = fake_U.find_foremost_enemy({ e_back, e_front })
check(f_fresh and f_fresh.id == 2001 and e_front.__ffe_ntg == 10, "stale __ffe_ntg recomputed fresh from path_db")

-- Possession-skill soldier search (no .enemy / .nav_path) must NOT be re-sorted by det_xarch_ffe
local s_near = { id = 500, soldier = {} }
local s_far  = { id = 100, soldier = {} }
local f_sol, sol_list = fake_U.find_foremost_enemy({ s_near, s_far })
check(f_sol and f_sol.id == 500 and sol_list[1].id == 500, "non-enemy soldier list preserves possession_skill order")

-- =========================================================================
-- 3. Universal 60Hz canonical lock + adaptive_fps guard
-- =========================================================================
local fake_adb = { tick_length = 1 / 30 }
local fake_adb5 = { tick_length = 1 / 120 }
local fake_kadb = { tick_length = 1 / 144 }
package.loaded["animation_db"] = fake_adb
package.loaded["animation_db_5"] = fake_adb5
package.loaded["klove.animation_db"] = fake_kadb

local last_afps_set = nil
local fake_afps = {
    set_fps = function(self, fps) last_afps_set = fps end,
    set_scene = function(self, sc) DRAW_FPS = 30; TICK_LENGTH = 1 / 30; sc.store.tick_length = 1 / 30 end,
    update = function(self, dt) return dt * 2 end,
}
package.loaded["dove_modules.perf.adaptive_fps"] = fake_afps

local fake_store = { tick_length = 1 / 30 }
DRAW_FPS = 30
TICK_LENGTH = 1 / 30
main.params.fps = 30
compat.enforce_canonical_60hz(hooks, fake_store)

check(DRAW_FPS == 60, "enforce_canonical_60hz locks DRAW_FPS = 60")
check(math.abs(TICK_LENGTH - 1 / 60) < 1e-12, "enforce_canonical_60hz locks TICK_LENGTH = 1/60")
check(main.params.fps == 60, "enforce_canonical_60hz locks main.params.fps = 60")
check(math.abs(fake_store.tick_length - 1 / 60) < 1e-12, "enforce_canonical_60hz locks store.tick_length = 1/60")
check(math.abs(fake_adb.tick_length - 1 / 60) < 1e-12 and math.abs(fake_adb5.tick_length - 1 / 60) < 1e-12
    and math.abs(fake_kadb.tick_length - 1 / 60) < 1e-12, "all animation_db tick_lengths locked to 1/60")

fake_afps:set_fps(30)
check(last_afps_set == 60, "adaptive_fps:set_fps(30) clamped to 60 during sync")
fake_afps:set_scene({ store = fake_store })
check(DRAW_FPS == 60 and math.abs(fake_store.tick_length - 1 / 60) < 1e-12, "adaptive_fps:set_scene keeps 60Hz during sync")
check(math.abs(fake_afps:update(0.016) - 0.016) < 1e-12, "adaptive_fps:update bypassed during sync")

-- =========================================================================
-- 4. game.debug_keypressed blocked during sync (guards Ctrl+D heal / D kill)
-- =========================================================================
local hooks_sim = require("kr_mp.hooks_sim")
local dbg_called = 0
local fake_game = {
    init = function() end,
    restart = function() end,
    update = function() end,
    destroy = function() end,
    debug_keypressed = function(self, key) dbg_called = dbg_called + 1; return true end,
}
hooks_sim.install_game(hooks, fake_game)
sync_active = true
check(fake_game:debug_keypressed("d", false) == false and dbg_called == 0, "debug_keypressed blocked during sync")
sync_active = false
check(fake_game:debug_keypressed("d", false) == true and dbg_called == 1, "debug_keypressed works outside sync")
sync_active = true

-- =========================================================================
-- 5. info_tpl_guard restores bullet.damage_factor and unit.damage_factor
-- =========================================================================
local fake_tpls = {
    arrow_arcane = { bullet = { damage_min = 10, damage_max = 20, damage_factor = 1.0 } },
    swamp_melee  = { unit = { damage_factor = 1.0 } },
}
local fake_E = {
    get_template = function(self, name) return fake_tpls[name] end,
}
package.loaded["entity_db"] = fake_E
InfoBar = {
    show = function()
        local b = fake_E:get_template("arrow_arcane")
        b.bullet.damage_min = 999
        b.bullet.damage_max = 999
        b.bullet.damage_factor = 2.5
        local u = fake_E:get_template("swamp_melee")
        u.unit.damage_factor = 3.0
    end,
    update_stats = function() end,
}
TowerTooltip = { show = function() end }
TowerMenuTooltip = { show = function() end }
WaveFlag = { on_enter = function() end }
TowerMenuButton = { on_enter = function() end, on_exit = function() end }
TowerMenu = { show = function() end }
HeroPortrait = { update = function(self) self.portrait_image_name = "hero_portraits_0001" end }
PowerButton = { initialize = function() end }
HeroUltimateButton = { initialize = function() end }

local gui_guards = require("kr_mp.hooks_gui_guards")
gui_guards.install(hooks, {
    show_clickable_hover = function() end,
    show_ghost_hover = function() end,
    select_entity = function() end,
    block_random_power = function() end,
    deselect_entity = function() end,
})
InfoBar:show()
check(fake_tpls.arrow_arcane.bullet.damage_min == 10 and fake_tpls.arrow_arcane.bullet.damage_max == 20,
    "info_tpl_guard restores bullet.damage_min/max")
check(fake_tpls.arrow_arcane.bullet.damage_factor == 1.0,
    "info_tpl_guard restores bullet.damage_factor")
check(fake_tpls.swamp_melee.unit.damage_factor == 1.0,
    "info_tpl_guard restores unit.damage_factor")

-- =========================================================================
-- 6. HUD HeroPortrait & PowerButton fitting (Issue #5)
-- =========================================================================
local loadout = require("kr_mp.coop_loadout")

-- 6a. Undersized portrait (kr6_hero_portraits_silent 76x68 vs 144x142 frame)
local hp_small = {
    frame = { size = { x = 144, y = 142 } },
    portrait = { size = { x = 76, y = 68 }, pos = { x = 0, y = 0 }, scale = { x = 1, y = 1 } },
}
check(loadout.fit_hero_portrait_view(hp_small) == true, "undersized portrait fitted")
check(math.abs(hp_small.portrait.pos.x - 24) < 0.01 and math.abs(hp_small.portrait.pos.y - 14) < 0.01,
    "undersized portrait centered in window")
check(math.abs(hp_small.portrait.scale.x * 76 - 96) < 0.01 and math.abs(hp_small.portrait.scale.y * 68 - 91) < 0.01,
    "undersized portrait scaled to 96x91")

-- 6b. Oversized KR5 trimmed portrait (140x130 with trim={45,17,59,23} on 280x260 vs 101.4x100 frame)
local hp_big_trim = {
    frame = { size = { x = 101.4, y = 100.0 } },
    portrait = {
        size = { x = 140, y = 130 },
        pos = { x = 0, y = 0 },
        scale = { x = 1, y = 1 },
        image_ss = { size = { 280, 260 }, trim = { 45, 17, 59, 23 } },
    },
}
check(loadout.fit_hero_portrait_view(hp_big_trim) == true, "oversized trimmed KR5 portrait fitted")
check(hp_big_trim.portrait.pos.x == 0 and hp_big_trim.portrait.pos.y == 0, "trimmed KR5 portrait keeps origin (0,0)")
check(math.abs(hp_big_trim.portrait.scale.x * 140 - 101.4) < 0.01 and math.abs(hp_big_trim.portrait.scale.y * 130 - 100.0) < 0.01,
    "trimmed KR5 portrait scaled cleanly inside frame bounds")

-- 6c. Oversized untrimmed portrait (140x140 trim={0,0,0,0} vs 101.4x100 frame)
local hp_big_raw = {
    frame = { size = { x = 101.4, y = 100.0 } },
    portrait = {
        size = { x = 140, y = 140 },
        pos = { x = 0, y = 0 },
        scale = { x = 1, y = 1 },
        image_ss = { size = { 140, 140 }, trim = { 0, 0, 0, 0 } },
    },
}
check(loadout.fit_hero_portrait_view(hp_big_raw) == true, "oversized untrimmed portrait fitted into inner window")
check(hp_big_raw.portrait.pos.x > 10 and hp_big_raw.portrait.scale.x * 140 < 70,
    "oversized untrimmed portrait stays strictly inside inner window")

-- 6d. Standard portrait resets stale scale
local hp_std = {
    frame = { size = { x = 101.4, y = 100.0 } },
    portrait = { size = { x = 101.4, y = 100.0 }, pos = { x = 18, y = 10 }, scale = { x = 0.7, y = 0.7 } },
}
check(loadout.fit_hero_portrait_view(hp_std) == false, "standard portrait needs no resize")
check(hp_std.portrait.pos.x == 0 and hp_std.portrait.scale.x == 1 and hp_std.portrait.scale.y == 1,
    "standard portrait resets stale pos/scale")

-- 6e. Oversized HeroUltimateButton (160x160 @ ref_scale=0.5 => 80x80 vs 62x62 mask)
local ult_btn = {
    size = { x = 80, y = 80 },
    anchor = { x = 0, y = 80 },
    image_scale = 1,
    image_ss = { size = { 160, 160 }, ref_scale = 0.5 },
    mask = { size = { x = 62, y = 62 } },
    cooldown_view = { size = { x = 62, y = 61 }, pos = { x = 9, y = 71 } },
}
check(loadout.fit_power_button_view(ult_btn) == true, "oversized HeroUltimateButton fitted")
check(ult_btn.size.x == 62 and ult_btn.size.y == 62, "power button size snapped to mask 62x62")
check(ult_btn.anchor.x == 0 and ult_btn.anchor.y == 62, "power button anchor snapped to (0,62) eliminating gate lift")
check(ult_btn.image_scale < 0.75 and ult_btn.image_scale > 0.60, "power button icon scaled cleanly inside gate")
check(ult_btn.image_offset and ult_btn.image_offset.x > 0 and ult_btn.image_offset.y > 0, "power button icon centered")
check(ult_btn.cooldown_view.size.x == 44 and ult_btn.cooldown_view.size.y == 43 and ult_btn.cooldown_view.pos.y == 53,
    "power button cooldown_view realigned to mask")
check(loadout.fit_power_button_view(ult_btn) == false, "fit_power_button_view is idempotent on second call")

-- 6f. Normal 62x62 button untouched
local std_btn = {
    size = { x = 62, y = 62 },
    anchor = { x = 0, y = 62 },
    image_scale = 1,
    image_ss = { size = { 88, 88 }, ref_scale = 62 / 88 },
    mask = { size = { x = 62, y = 62 } },
}
check(loadout.fit_power_button_view(std_btn) == false and std_btn.image_scale == 1, "standard 62x62 power button untouched")

-- =========================================================================
-- 7. Lobby HELLO compat drop_peer_socket + START_MATCH tick_len enforcement
-- =========================================================================
local lobby_ui = require("kr_mp.lobby_ui")
local dropped_reason = nil
local sent_msgs = {}
local toasts = {}
local prepared_cfg = nil
local fake_lobby = {
    role = "host",
    local_pid = 1,
    room = { level_idx = 1 },
    boot = { log = function() end },
    overlay = { show_toast = function(_, m) toasts[#toasts + 1] = m end },
    coop = {
        is_active = function() return false end,
        prepare_match = function(_, pid, cfg) prepared_cfg = cfg end,
    },
    transport = {
        is_online = function() return false end,
        send = function(_, m) sent_msgs[#sent_msgs + 1] = m; return true end,
        drop_peer_socket = function(_, reason) dropped_reason = reason end,
    },
    save_session = function() end,
    save_direct_session = function() end,
}
setmetatable(fake_lobby, { __index = lobby_ui })
fake_lobby:on_message({ t = "HELLO", proto = 999, fl_ver = "0.0.0" })
check(dropped_reason == "hello_compat_mismatch", "HELLO version mismatch drops peer socket cleanly")

fake_lobby.role = "client"
fake_lobby.local_pid = 2
fake_lobby:on_message({ t = "START_MATCH", cfg = { level_idx = 46, seed = 1, tick_len = 1 / 30 } })
check(prepared_cfg and math.abs(prepared_cfg.tick_len - 1 / 60) < 1e-12, "START_MATCH forces non-60Hz tick_len to 1/60")

-- =========================================================================
-- 8. Voice status error deduplication & WinMM worker backoff contract
-- =========================================================================
local voice = require("kr_mp.voice")
local voice_logs = {}
local fake_ev_q = {}
for i = 1, 50 do
    fake_ev_q[#fake_ev_q + 1] = { kind = "status", mic_open = false, err = "waveInOpen_1" }
end
fake_ev_q[#fake_ev_q + 1] = { kind = "status", mic_open = true }
fake_ev_q[#fake_ev_q + 1] = { kind = "status", mic_open = false, err = "waveInOpen_1" }
fake_ev_q[#fake_ev_q + 1] = { kind = "status", mic_open = false, err = "waveInOpen_1" }

voice.supported = true
voice.android_mode = false
voice.worker = { isRunning = function() return true end }
voice.ch_cmd = { push = function() end }
voice.ch_out = { pop = function() return table.remove(fake_ev_q, 1) end }
voice.boot = { log = function(_, fmt, ...) voice_logs[#voice_logs + 1] = string.format(fmt, ...) end }
voice.transport = { is_connected = function() return false end, is_online = function() return false end }
voice.lobby = { peer_connected = false }
voice._logged_dev_err = nil
voice._last_cfg_push = 999999999
voice:update(0.016)
check(#voice_logs == 2, "50 repeated waveInOpen_1 + recovery + 2 repeated => only 2 log lines (got " .. tostring(#voice_logs) .. ")")

-- Verify voice_winmm.lua compiles cleanly and has backoff + error dedup
local winmm_src = assert(io.open(_KR_REPO .. "/client/kr_mp/voice_winmm.lua", "rb")):read("*a")
local chunk, syntax_err = loadstring(winmm_src, "@voice_winmm.lua")
check(chunk ~= nil, "voice_winmm.lua compiles cleanly: " .. tostring(syntax_err))
check(winmm_src:find("RETRY_BACKOFF", 1, true) ~= nil and winmm_src:find("mic_retry_at", 1, true) ~= nil
    and winmm_src:find("last_mic_err", 1, true) ~= nil, "voice_winmm.lua includes retry backoff and error dedup")

io.write(string.format("verify_v258_desync_and_hud_fixes: %d passed, %d failed\n", pass_cnt, fail_cnt))
assert(fail_cnt == 0, "verify_v258_desync_and_hud_fixes had " .. tostring(fail_cnt) .. " failures")
