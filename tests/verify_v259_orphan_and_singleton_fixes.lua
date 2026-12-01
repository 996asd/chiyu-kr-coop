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
DRAW_FPS = 60
TICK_LENGTH = 1 / 60
REF_W = 1024
REF_H = 768
IS_ANDROID = false
KR_FL_VERSION = "8.2.0"
main = { params = { fps = 60 } }
love = {
    timer = { getTime = function() return os.clock() end },
    filesystem = { getSourceBaseDirectory = function() return _KR_REPO end },
    graphics = { getWidth = function() return 1280 end, getHeight = function() return 720 end },
    system = { getOS = function() return "Windows" end },
    getVersion = function() return 11, 4, 0 end,
}

package.loaded["klua.log"] = {
    new = function() return { error = function() end, info = function() end, debug = function() end } end,
}
package.loaded["klua.macros"] = {
    clamp = function(lo, hi, v) if v < lo then return lo elseif v > hi then return hi else return v end end,
}
package.loaded["klua.table"] = {}
package.loaded["klua.vector"] = {
    v = function(x, y) return { x = x, y = y } end,
    vclone = function(p) return { x = p.x, y = p.y } end,
    dist2 = function(x1, y1, x2, y2) local dx, dy = x1 - x2, y1 - y2; return dx * dx + dy * dy end,
}
package.loaded["hump.signal"] = { emit = function() end, register = function() end, remove = function() end }
package.loaded["grid_db"] = { find_waypoints = function() return {} end, waypoints_cache = {} }
package.loaded["sound_db"] = { queue = function() end, stop_all = function() end, resume = function() end }
package.loaded["storage"] = { active_slot_idx = 1, load_slot = function() return {} end, save_slot = function() return true end }
package.loaded["socket"] = { tcp = function() return nil end, udp = function() return nil end, gettime = function() return os.clock() end }
package.loaded["simulation"] = { queue_remove_entity = function() end }
package.loaded["entity_db"] = { get_template = function() return nil end, entities = {} }

local path_db_stub = {
    average_node_dist = 6,
    nodes_to_goal = function(_, pi, spi, ni) return 100 - (ni or 0) end,
    path = function() return {} end,
    predict_enemy_node_advance = function() return 0 end,
    nearest_nodes = function() return {} end,
}
package.loaded["path_db"] = path_db_stub

local hooks = require("kr_mp.hooks")
hooks.boot = { log = function() end }
local sync_active = false
hooks.is_sync_active = function() return sync_active end
hooks.is_mp_active = function() return sync_active end

local compat = require("kr_mp.hooks_sim_compat")
local cross_arch = require("kr_mp.hooks_cross_arch")
local perf = require("kr_mp.hooks_perf")

-- =========================================================================
-- 1. E:load() x2 + hero_enhance_mod:init() orphan utils_5 / script_utils_5 guard
-- =========================================================================
local function make_fresh_u5()
    return {
        find_foremost_enemy = function(entities, origin)
            -- Deliberately return tied enemies in reverse id order to test det_xarch_ffe tie-breaker
            local out = {}
            for _, e in pairs(entities) do
                if e and e.enemy then out[#out + 1] = e end
            end
            table.sort(out, function(a, b) return a.id > b.id end)
            return out[1], out, out[1] and out[1].pos or nil
        end,
        find_enemies_in_range = function(entities)
            local out = {}
            for _, e in pairs(entities) do
                if e and e.enemy then out[#out + 1] = e end
            end
            return out
        end,
        find_soldiers_in_range = function(entities)
            local out = {}
            for _, e in pairs(entities) do
                if e and e.soldier then out[#out + 1] = e end
            end
            return out
        end,
        find_enemies_in_paths = function(entities)
            local out = {}
            for _, e in pairs(entities) do
                if e then out[#out + 1] = e end
            end
            return out
        end,
    }
end

local function make_fresh_su5()
    return {
        y_hero_new_rally = function() return false end,
        y_soldier_melee_block_and_attacks = function() return false end,
        y_soldier_ranged_attacks = function() return false end,
        soldier_go_back_step = function() return false end,
        remove_modifiers = function() end,
    }
end

-- Mock FL 8.2.0 singleton modules loaded on first E:load()
local s123_stub = {
    dove43_config = {
        plague_hospital = { mike_hp = { 300, 400 }, zombie_hp = { 90, 90, 115 } },
        sniper_tower = { attack_damage_min = 42, attack_damage_max = 78 },
    },
}
local bal_stub = {
    towers = {
        arcane_wizard = { damage_min = { 10, 20, 30, 40 }, damage_max = { 16, 32, 48, 64 } },
    },
}

local E_stub = {
    entities = {},
    get_template = function(self_e, name) return self_e.entities[name] end,
}
local u5_load_count = 0
local function orig_e_load(self_e)
    self_e.entities = {
        tower_plague_hospital = { cfg = s123_stub.dove43_config.plague_hospital },
    }
    package.loaded["scripts_123"] = s123_stub
    package.loaded["balance/balance"] = bal_stub
    if package.loaded["utils_5"] == nil then
        u5_load_count = u5_load_count + 1
        package.loaded["utils_5"] = make_fresh_u5()
    end
    if package.loaded["script_utils_5"] == nil then
        package.loaded["script_utils_5"] = make_fresh_su5()
    end
end
E_stub.load = orig_e_load
package.loaded["entity_db"] = E_stub

-- Mock hero_enhance_mod (installed AFTER KR-MP's early E.load inner guard, exactly like FL 8.2.0 game.lua:2133)
local hem_enabled = false
local hem_stub = {
    is_enabled = function() return hem_enabled end,
    load_UH = function()
        package.loaded["scripts_UH"] = { loaded = true }
    end,
    restore_runtime_originals = function() end,
}
package.loaded["hero_enhance_mod"] = hem_stub

-- Boot order: KR-MP installs inner E:load guard BEFORE hero_enhance_mod:init()
compat.reset_clean_singleton_cache()
compat.clear_preserved_clean_utils()
compat.guard_hero_enhance_mod(hooks)
compat.install_entity_db_load_guard(hooks, E_stub)

-- Now simulate hero_enhance_mod:init() wrapping OUTSIDE our inner E:load hook
local prev_eload = E_stub.load
E_stub.load = function(self_e)
    local en = hem_stub:is_enabled()
    if not en then hem_stub:restore_runtime_originals() end
    -- hero_enhance_mod:clear_hero_script_packages()
    package.loaded["utils_5"] = nil
    package.loaded["script_utils_5"] = nil
    package.loaded["scripts_UH"] = nil
    prev_eload(self_e)
    if en then hem_stub:load_UH() else hem_stub:restore_runtime_originals() end
end

-- Simulate single-player rand_creep > 0 triggering E:load() TWICE before Co-op sim:init!
sync_active = false
E_stub:load()
local u5_first = package.loaded["utils_5"]
local su5_first = package.loaded["script_utils_5"]
-- Capture upvalue as game_scripts-45h.lua does
local captured_45h_u5 = u5_first

E_stub:load()
local u5_second = package.loaded["utils_5"]
local su5_second = package.loaded["script_utils_5"]
check(u5_first == u5_second and u5_load_count == 1,
    "Clean non-UH double E:load preserves single utils_5 singleton (zero orphan split)")
check(su5_first == su5_second,
    "Clean non-UH double E:load preserves single script_utils_5 singleton")

-- Now enter Co-op sim:init (installs outer E:load guard too) and verify captured_45h_u5 has det_xarch_ffe!
sync_active = true
compat.install_entity_db_load_guard(hooks, E_stub)
local tied_ents = {
    [20] = { id = 20, enemy = {}, nav_path = { pi = 1, spi = 1, ni = 50 }, pos = { x = 100, y = 100 } },
    [10] = { id = 10, enemy = {}, nav_path = { pi = 1, spi = 1, ni = 50 }, pos = { x = 100, y = 100 } },
}
local picked = captured_45h_u5.find_foremost_enemy(tied_ents, { x = 0, y = 0 })
check(picked and picked.id == 10,
    "Captured game_scripts-45h utils_5 uses deterministic ascending e.id tie-breaker (got " .. tostring(picked and picked.id) .. ")")

-- Scenario 1B: Player previously ran single-player with UH enabled -> then switches to Co-op!
-- Even if clear_hero_script_packages spawns a brand new utils_5 (U_1), weak registry STILL keeps U_0 guarded!
sync_active = false
hem_enabled = true
E_stub:load() -- triggers load_UH -> marks _hem_ever_loaded_uh = true & clears preserved_clean_utils
check(hooks._hem_ever_loaded_uh == true, "load_UH marks _hem_ever_loaded_uh dirty")
local old_u5_before_coop = package.loaded["utils_5"]

sync_active = true -- Co-op forces hem:is_enabled() == false
E_stub:load() -- must NOT reuse UH-dirty U_0; must load fresh clean U_1
local new_u5_in_coop = package.loaded["utils_5"]
check(new_u5_in_coop ~= old_u5_before_coop, "Co-op reloads fresh clean utils_5 after single-player UH session")
local picked_old = old_u5_before_coop.find_foremost_enemy(tied_ents, { x = 0, y = 0 })
local picked_new = new_u5_in_coop.find_foremost_enemy(tied_ents, { x = 0, y = 0 })
check(picked_old and picked_old.id == 10 and picked_new and picked_new.id == 10,
    "Weak registry keeps BOTH historical orphan U_0 and fresh U_1 guarded with det_xarch_ffe")

-- =========================================================================
-- 2. Cross-match singleton compounding guard (scripts_123.dove43_config + balance/balance.towers)
-- =========================================================================
local mike_hp_ref = s123_stub.dove43_config.plague_hospital.mike_hp
local arcane_dmg_ref = bal_stub.towers.arcane_wizard.damage_min

-- Simulate Match #1 single-player mutation (e.g. upgrades:apply_g4_tower_upgrades x1.3 + shady_company x1.15)
sync_active = false
mike_hp_ref[1] = math.floor(mike_hp_ref[1] * 1.3 + 0.5) -- 390
mike_hp_ref[2] = math.floor(mike_hp_ref[2] * 1.3 + 0.5) -- 520
arcane_dmg_ref[1] = math.ceil(arcane_dmg_ref[1] * 1.15) -- 12

-- Simulate 5 consecutive Co-op matches (E:load + reset_dirty_templates + upgrades mutation each match)
sync_active = true
for m = 1, 5 do
    compat.reset_dirty_templates(hooks, E_stub)
    E_stub:load()
    check(s123_stub.dove43_config.plague_hospital.mike_hp == mike_hp_ref,
        "Match " .. m .. " restores dove43_config subtable IN-PLACE (preserves table identity)")
    check(bal_stub.towers.arcane_wizard.damage_min == arcane_dmg_ref,
        "Match " .. m .. " restores balance.towers subtable IN-PLACE (preserves table identity)")
    check(mike_hp_ref[1] == 300 and mike_hp_ref[2] == 400,
        "Match " .. m .. " starts from pristine mike_hp={300,400} (got " .. tostring(mike_hp_ref[1]) .. ")")
    check(arcane_dmg_ref[1] == 10,
        "Match " .. m .. " starts from pristine balance arcane damage_min=10 (got " .. tostring(arcane_dmg_ref[1]) .. ")")
    -- Apply match upgrades
    mike_hp_ref[1] = math.floor(mike_hp_ref[1] * 1.3 + 0.5)
    mike_hp_ref[2] = math.floor(mike_hp_ref[2] * 1.3 + 0.5)
    arcane_dmg_ref[1] = math.ceil(arcane_dmg_ref[1] * 1.15)
    check(mike_hp_ref[1] == 390 and mike_hp_ref[2] == 520,
        "Match " .. m .. " post-upgrade mike_hp stays exact {390,520} without compounding")
    check(arcane_dmg_ref[1] == 12,
        "Match " .. m .. " post-upgrade arcane damage_min stays exact 12 without compounding")
end

-- =========================================================================
-- 3. utils_lh canonical tie-breakers (strongest / backmost)
-- =========================================================================
local ulh_stub = {
    sort_by_strongest_enemy = function(arr) return arr end,
    sort_by_backmost_enemy = function(arr) return arr end,
}
package.loaded["utils_lh"] = ulh_stub
cross_arch.install(hooks)

local eq_enemies = {
    { id = 50, health = { hp = 200 }, pos = { x = 10, y = 0 }, nav_path = { pi = 1, spi = 1, ni = 40 } },
    { id = 12, health = { hp = 200 }, pos = { x = 10, y = 0 }, nav_path = { pi = 1, spi = 1, ni = 40 } },
    { id = 30, health = { hp = 200 }, pos = { x = 10, y = 0 }, nav_path = { pi = 1, spi = 1, ni = 40 } },
}
local s_strong = ulh_stub.sort_by_strongest_enemy(eq_enemies, { x = 0, y = 0 })
check(s_strong[1].id == 12 and s_strong[2].id == 30 and s_strong[3].id == 50,
    "utils_lh.sort_by_strongest_enemy breaks equal hp+dist ties by ascending e.id")
local s_back = ulh_stub.sort_by_backmost_enemy(eq_enemies, { x = 0, y = 0 })
check(s_back[1].id == 12 and s_back[2].id == 30 and s_back[3].id == 50,
    "utils_lh.sort_by_backmost_enemy breaks equal nodes_to_goal ties by ascending e.id")

-- =========================================================================
-- 4. possession_skill x hooks_perf bucket sync + context safety + det_xarch_ffe
-- =========================================================================
local poss_ctx_active = false
local poss_stub = {
    convert_enemy = function(e)
        e._possession_skill_active = true
        e._saved_enemy = e.enemy
        e.soldier = {}
        e.enemy = nil
        return true
    end,
    restore_enemy = function(e)
        e.enemy = e._saved_enemy
        e.soldier = nil
        e._possession_skill_active = nil
    end,
    install = function()
        local U = package.loaded["utils"]
        local raw_fe = U.find_enemies_in_range
        local raw_fs = U.find_soldiers_in_range
        U.find_enemies_in_range = function(entities, ...)
            if poss_ctx_active then return raw_fs(entities, ...) end
            return raw_fe(entities, ...)
        end
        local raw_ffe = U.find_foremost_enemy
        U.find_foremost_enemy = function(entities, origin, ...)
            if poss_ctx_active then
                local targets = raw_fs(entities, origin, ...)
                -- Deliberately unsorted / reverse tie order to test det_xarch_ffe possession branch
                table.sort(targets, function(a, b) return a.id > b.id end)
                return targets[1], targets, targets[1] and targets[1].pos or nil
            end
            return raw_ffe(entities, origin, ...)
        end
    end,
}
package.loaded["possession_skill"] = poss_stub
package.loaded["utils"] = make_fresh_u5()
perf.install_util_hooks(hooks)
cross_arch.install(hooks)

local st = { entities = {}, tick = 10 }
hooks.active_store = st
perf.reset(st, hooks.orig_pairs)

local e_enemy = { id = 5, enemy = {}, health = { hp = 100 }, main_script = {}, pos = { x = 50, y = 50 }, nav_path = { pi = 1, spi = 1, ni = 10 } }
local e_s1 = { id = 8, soldier = {}, health = { hp = 100 }, pos = { x = 60, y = 50 } }
local e_s2 = { id = 3, soldier = {}, health = { hp = 100 }, pos = { x = 60, y = 50 } }
st.entities[5] = e_enemy
st.entities[8] = e_s1
st.entities[3] = e_s2
perf.on_insert(st, e_enemy)
perf.on_insert(st, e_s1)
perf.on_insert(st, e_s2)

check(#perf.get_live_enemies(st) == 1 and perf.get_live_enemies(st)[1] == e_enemy,
    "hooks_perf indexes hostile enemy in live_enemies before possession")
poss_stub.convert_enemy(e_enemy)
check(#perf.get_live_enemies(st) == 0,
    "possession_skill.convert_enemy immediately removes converted unit from hooks_perf live_enemies")
check(#perf.get_live_units(st) == 3,
    "hooks_perf keeps converted unit in live_units")

-- Install possession_skill utility patches (which triggers our PS.install hook -> re-applies cross_arch + perf!)
poss_stub.install()
poss_ctx_active = true
st._dominant_entity = e_enemy

-- Under possession context, utils.find_enemies_in_range must see soldiers (NOT swapped to empty live_enemies!)
local found_allies = package.loaded["utils"].find_enemies_in_range(st.entities, { x = 50, y = 50 }, 0, 200)
check(#found_allies == 3,
    "perf_u_enemy does not swap to live_enemies during possession context (found " .. tostring(#found_allies) .. " allies)")

-- Under possession context, det_xarch_ffe sorts by dist2 asc + e.id tie-breaker (e_enemy dist=0, e_s2 dist=100 id=3, e_s1 dist=100 id=8)
local p_first, p_list = package.loaded["utils"].find_foremost_enemy(st.entities, { x = 50, y = 50 }, 0, 200)
check(p_first == e_enemy and p_list[2] == e_s2 and p_list[3] == e_s1,
    "det_xarch_ffe uses dist2 + ascending e.id tie-breaker inside possession context")

poss_ctx_active = false
st._dominant_entity = nil
poss_stub.restore_enemy(e_enemy, st)
check(#perf.get_live_enemies(st) == 1 and perf.get_live_enemies(st)[1] == e_enemy,
    "possession_skill.restore_enemy immediately restores unit into hooks_perf live_enemies")

-- =========================================================================
-- 5. Lobby handshake peer_mod_ver / peer_os telemetry + mismatch toast + diagnostics
-- =========================================================================
local proto = require("kr_mp.proto")
local diag = require("kr_mp.diagnostics")
local lobby = require("kr_mp.lobby_ui")

local sent_pkts = {}
local toasts = {}
local logs = {}
lobby.boot = {
    log = function(_, fmt, ...) logs[#logs + 1] = string.format(fmt, ...) end,
    lobby = lobby,
}
lobby.overlay = {
    show_toast = function(_, msg) toasts[#toasts + 1] = msg end,
}
lobby.transport = {
    is_online = function() return false end,
    send = function(_, pkt) sent_pkts[#sent_pkts + 1] = pkt; return true end,
    update_advert = function() end,
    drop_peer_socket = function() end,
}
lobby.coop = { is_active = function() return false end }
lobby.role = "host"
lobby.view = "room"

lobby:on_message({
    t = "HELLO",
    proto = proto.PROTOCOL_VER,
    mod_ver = "2.5.7",
    os = "Android",
    fl_ver = "8.2.0",
    script_hash = proto.compute_script_hash(),
    tick_len = 1 / 60,
    name = "AndroidP2",
})

check(lobby.peer_mod_ver == "2.5.7" and lobby.peer_os == "Android",
    "Host records peer_mod_ver and peer_os from direct HELLO")
local welcome_pkt = nil
for i = 1, #sent_pkts do
    if sent_pkts[i].t == "WELCOME" then welcome_pkt = sent_pkts[i] end
end
check(welcome_pkt ~= nil and welcome_pkt.mod_ver == proto.MOD_VERSION and welcome_pkt.os == "Windows",
    "Host WELCOME includes local mod_ver and os telemetry")
local found_mismatch_toast = false
for i = 1, #toasts do
    if toasts[i]:find("2.5.7", 1, true) and toasts[i]:find("版本不同", 1, true) then
        found_mismatch_toast = true
    end
end
check(found_mismatch_toast, "Host displays non-blocking version mismatch warning toast")

diag:init(lobby.boot, lobby.overlay)
local rep = diag:build_report("manual")
check(rep.network and rep.network.peer_mod_ver == "2.5.7" and rep.network.peer_os == "Android",
    "Diagnostics report includes peer_mod_ver and peer_os in network metadata")
local summary = diag:build_clipboard_summary(rep)
check(summary:find("v2.5.7 (Android)", 1, true) ~= nil,
    "Clipboard diagnostics summary includes peer version and OS")

-- Same-version WELCOME on client records telemetry without mismatch warning
toasts = {}
lobby.role = "client"
lobby.peer_mod_ver = nil
lobby.peer_os = nil
lobby:on_message({
    t = "WELCOME",
    pid = 2,
    room = lobby.room,
    mod_ver = proto.MOD_VERSION,
    os = "Windows",
})
check(lobby.peer_mod_ver == proto.MOD_VERSION and lobby.peer_os == "Windows",
    "Client records host mod_ver and os from WELCOME")
local false_warn = false
for i = 1, #toasts do
    if toasts[i]:find("版本不同", 1, true) then false_warn = true end
end
check(not false_warn, "Matching versions do not trigger false mismatch warning toast")

io.write(string.format("verify_v259_orphan_and_singleton_fixes: %d passed, %d failed\n", pass_cnt, fail_cnt))
if fail_cnt > 0 then os.exit(1) end
