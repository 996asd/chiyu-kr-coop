-- Unit tests for Batch 1: Hero skill cancellation & free skill allocation (KR1 / KR2..5 / KR6)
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

-- Minimal FL 8.2.0 stubs for headless verification
local zh_strings = {
    HERO_VESPER_ARROW_TO_THE_KNEE_TITLE = "膝盖中箭",
    HERO_VESPER_ARROW_TO_THE_KNEE_DESCRIPTION_1 = "Lv1",
    HERO_VESPER_ARROW_TO_THE_KNEE_DESCRIPTION_2 = "Lv2",
    HERO_VESPER_ARROW_TO_THE_KNEE_DESCRIPTION_3 = "Lv3",
    HERO_VESPER_RICOCHET_TITLE = "弹射箭",
    HERO_VESPER_RICOCHET_DESCRIPTION_1 = "弹射",
    HERO_VESPER_MARTIAL_FLOURISH_TITLE = "旋风斩",
    HERO_VESPER_MARTIAL_FLOURISH_DESCRIPTION_1 = "旋风",
    HERO_VESPER_DISENGAGE_TITLE = "后跳射击",
    HERO_VESPER_DISENGAGE_DESCRIPTION_1 = "后跳",
    HERO_VESPER_ULTIMATE_TITLE = "箭雨风暴",
    HERO_VESPER_ULTIMATE_DESCRIPTION_1 = "箭雨1",
    HERO_VESPER_ULTIMATE_DESCRIPTION_3 = "箭雨3",
    KR6_SA1 = "圣光斩", KR6_SA2 = "圣光斩II", KR6_SA3 = "圣光斩III",
    KR6_SB1 = "护盾",   KR6_SB2 = "护盾II",   KR6_SB3 = "护盾III",
    KR6_SC1 = "战吼",   KR6_SC2 = "战吼II",   KR6_SC3 = "战吼III",
    KR6_ULT = "圣骑士降临", KR6_T1 = "反伤天赋", KR6_T2 = "治疗天赋",
    KR6_UA = "经验加成", KR6_UB = "护甲强化", KR6_UC = "生命强化", KR6_UD = "攻速强化", KR6_UE = "暴击强化",
}
function _G._(k) return zh_strings[k] or k end

local mock_entities = {
    hero_vesper = {
        template_name = "hero_vesper",
        info = { i18n_key = "HERO_VESPER" },
        hero = {
            skills = {
                arrow_to_the_knee = { hr_order = 1, hr_cost = { 1, 2, 3 }, key = "ARROW_TO_THE_KNEE", level = 0 },
                ricochet          = { hr_order = 2, hr_cost = { 1, 2, 3 }, key = "RICOCHET", level = 0 },
                martial_flourish  = { hr_order = 3, hr_cost = { 2, 2, 2 }, key = "MARTIAL_FLOURISH", level = 0 },
                disengage         = { hr_order = 4, hr_cost = { 1, 2, 3 }, key = "DISENGAGE", level = 0 },
                ultimate          = { hr_order = 5, hr_cost = { 2, 2, 2 }, key = "ULTIMATE", level = 0, controller_name = "hero_vesper_ult_ctrl" },
            },
        },
    },
    hero_dragon_sun = {
        template_name = "hero_dragon_sun",
        info = { i18n_key = "HERO_DRAGON_SUN" },
        hero = {
            skills = {
                worthy_foe      = { hr_order = 1, hr_cost = { 3, 3, 3 }, key = "WORTHY_FOE", level = 0 },
                solar_cleansing = { hr_order = 2, hr_cost = { 2, 2, 2 }, key = "SOLAR_CLEANSING", level = 0 },
                overcharge      = { hr_order = 3, hr_cost = { 2, 2, 2 }, key = "OVERCHARGE", level = 0 },
                solar_stones    = { hr_order = 4, hr_cost = { 1, 1, 1 }, key = "SOLAR_STONES", level = 0 },
                ultimate        = { hr_order = 5, hr_cost = { 3, 4, 5 }, key = "ULTIMATE", level = 0, controller_name = "hero_dragon_sun_ultimate" },
            },
        },
    },
    hero_gerald = {
        template_name = "hero_gerald",
        info = { i18n_key = "HERO_GERALD" },
        hero = {
            skills = {
                block_counter = { xp_level_steps = { [2] = 1, [5] = 2, [8] = 3 }, level = 0 },
                courage       = { xp_level_steps = { [4] = 1, [7] = 2, [10] = 3 }, level = 0 },
            },
        },
    },
}

package.loaded["entity_db"] = {
    loaded = true,
    entities = mock_entities,
    ensure_loaded = function(self) self.loaded = true end,
    get_template = function(self, name) return self.entities[name] end,
}

package.loaded["data.map_data"] = {
    hero_data = {
        [33] = { name = "hero_gerald", generation = 1 },
        [53] = { name = "hero_vesper", generation = 5 },
        [54] = { name = "hero_vesper", generation = 5 },
        [72] = { name = "hero_dragon_sun", generation = 5 },
        [84] = { name = "hero_vesper", generation = 4 },
        [91] = { name = "hero_gerald_g6", generation = 6 },
    },
}

package.loaded["hero_upgrades_6"] = {
    hero_names = { "hero_gerald_g6" },
    node_order = {
        "skill_a", "upg_sa1", "upg_sa2",
        "skill_b", "upg_sb1", "upg_sb2",
        "skill_c", "upg_sc1", "upg_sc2",
        "talent_1", "talent_2", "ulti",
        "upg_a", "upg_b", "upg_c", "upg_d", "upg_e",
    },
    is_hero = function(n) return n == "hero_gerald_g6" end,
    normalize = function(s) s.hero_upgrades_6 = s.hero_upgrades_6 or {} end,
    data = {
        hero_gerald_g6 = {
            nodes = {
                skill_a = { title_key = "KR6_SA1", description_key = "KR6_SA1" },
                upg_sa1 = { title_key = "KR6_SA2", description_key = "KR6_SA2" },
                upg_sa2 = { title_key = "KR6_SA3", description_key = "KR6_SA3" },
                skill_b = { title_key = "KR6_SB1", description_key = "KR6_SB1" },
                upg_sb1 = { title_key = "KR6_SB2", description_key = "KR6_SB2" },
                upg_sb2 = { title_key = "KR6_SB3", description_key = "KR6_SB3" },
                skill_c = { title_key = "KR6_SC1", description_key = "KR6_SC1" },
                upg_sc1 = { title_key = "KR6_SC2", description_key = "KR6_SC2" },
                upg_sc2 = { title_key = "KR6_SC3", description_key = "KR6_SC3" },
                ulti     = { title_key = "KR6_ULT", description_key = "KR6_ULT" },
                talent_1 = { title_key = "KR6_T1", description_key = "KR6_T1" },
                talent_2 = { title_key = "KR6_T2", description_key = "KR6_T2" },
                upg_a = { title_key = "KR6_UA", description_key = "KR6_UA" },
                upg_b = { title_key = "KR6_UB", description_key = "KR6_UB" },
                upg_c = { title_key = "KR6_UC", description_key = "KR6_UC" },
                upg_d = { title_key = "KR6_UD", description_key = "KR6_UD" },
                upg_e = { title_key = "KR6_UE", description_key = "KR6_UE" },
            },
        },
    },
}

package.loaded["hump.signal"] = { register = function() end, emit = function() end }
package.loaded["klua.macros"] = { clamp = function(a, b, x) return math.max(a, math.min(b, x)) end, round = function(x) return math.floor(x + 0.5) end }
package.loaded["kr_mp.fonts"] = { get = function() return {} end }
package.loaded["kr_mp.ui_assets"] = { play_sfx = function() end }
package.loaded["kr_mp.lobby_draw_sakura"] = { BTN_HANDLERS = {} }
package.loaded["kr_mp.lobby_draw_server"] = { BTN_HANDLERS = {} }
package.loaded["kr_mp.lobby_draw_report"] = { BTN_HANDLERS = {} }
package.loaded["kr_mp.updater"] = {}
package.loaded["kr_mp.lobby_prefs"] = { FIELD_SPECS = {} }

local proto = require("kr_mp.proto")
local hero_skills = require("kr_mp.hero_skills")
local loadout = require("kr_mp.coop_loadout")
local skills_modal = require("kr_mp.lobby_draw_skills")
local lobby_input = require("kr_mp.lobby_input")

-- 1. Inspect KR2..5 hero (#53 Vesper)
local spec5 = hero_skills.inspect_hero(53)
check(spec5.kind == "kr25", "Vesper detected as kr25")
check(#spec5.skills == 5, "Vesper has 5 skills")
check(spec5.skills[1].key == "arrow_to_the_knee" and spec5.skills[1].title == "膝盖中箭", "KR2..5 skill #1 localized title")
check(spec5.skills[5].is_ult == true and spec5.skills[5].title == "箭雨风暴", "KR2..5 ultimate ordered last")

-- 2. Partial skill cancellation + auto-growth respects overrides
local p1_cfg = hero_skills.set_skill_level({ mode = "auto" }, 53, "disengage", 0)
p1_cfg = hero_skills.set_skill_level(p1_cfg, 53, "ricochet", 3)
check(p1_cfg.mode == "custom" and p1_cfg.levels.disengage == 0 and p1_cfg.levels.ricochet == 3, "partial override stored")
check(hero_skills.get_summary_badge({ p1 = p1_cfg }, 1, 53) == "关1技/自选", "badge reflects 1 canceled skill")

-- Simulate hero entity for P1 vs P2 BOTH picking hero_vesper (#53) with DIFFERENT builds
local function make_vesper_entity()
    return {
        template_name = "hero_vesper",
        hero = {
            level = 1,
            skills = {
                arrow_to_the_knee = { hr_cost = { 1, 2, 3 }, level = 1 },
                ricochet          = { hr_cost = { 1, 2, 3 }, level = 1 },
                martial_flourish  = { hr_cost = { 2, 2, 2 }, level = 1 },
                disengage         = { hr_cost = { 1, 2, 3 }, level = 1 },
                ultimate          = { hr_cost = { 2, 2, 2 }, level = 3, controller_name = "hero_vesper_ult_ctrl" },
            },
            fn_level_up = function() end,
        },
    }
end
local p2_cfg = hero_skills.build_preset(53, "none") -- all skills canceled including ultimate!
local hs_tbl = { p1 = p1_cfg, p2 = p2_cfg }
local e1 = make_vesper_entity()
local e2 = make_vesper_entity()

hero_skills.apply_to_hero_entity(e1, 1, hs_tbl, 53)
hero_skills.apply_to_hero_entity(e2, 2, hs_tbl, 53)
check(e1.hero.skills.disengage.level == 0 and e1.hero.skills.ricochet.level == 3 and e1.hero.skills.arrow_to_the_knee.level == 1,
    "P1 entity receives P1 custom overrides while keeping non-overridden skills at Lv.1")
check(e2.hero.skills.disengage.level == 0 and e2.hero.skills.ultimate.level == 0 and e2.hero.skills.ricochet.level == 0,
    "P2 entity independently receives all-off even with identical hero template")

-- Hero levels up to Lv.7: Scheme B upgrades non-overridden skills only!
e1.hero.level = 7
loadout.upgrade_hero_skills_for_level(e1, {})
check(e1.hero.skills.arrow_to_the_knee.level == 3, "non-overridden skill auto-upgrades to Lv.3 at Hero Lv.7")
check(e1.hero.skills.disengage.level == 0, "canceled skill stays Lv.0 at Hero Lv.7")
check(e1.hero.skills.ricochet.level == 3, "pinned skill stays Lv.3")

e2.hero.level = 7
loadout.upgrade_hero_skills_for_level(e2, {})
check(e2.hero.skills.arrow_to_the_knee.level == 0 and e2.hero.skills.ultimate.level == 0, "all-off P2 hero never auto-upgrades")

-- 3. Ultimate cancellation hides Slot 3 power button and blocks can_use_power
local mock_coop = {
    active = true,
    is_active = function(self) return self.active end,
    local_pid = 2,
    cfg = { heroes = { [1] = 53, [2] = 53 }, hero_skills = hs_tbl },
    hero_ids = { [1] = 10, [2] = 11 },
    get_power_slot_info = function(_, idx)
        if idx == 3 then return { kind = "hero_ult", owner = 1 } end
        if idx == "a" then return { kind = "hero_ult", owner = 2 } end
        return { kind = "empty" }
    end,
}
check(hero_skills.is_hero_ultimate_enabled(mock_coop, 1) == true, "P1 ultimate still enabled")
check(hero_skills.is_hero_ultimate_enabled(mock_coop, 2) == false, "P2 canceled ultimate disabled")

local nbr3 = { image_name = "power_nbrs_0003", hidden = false }
local container = { children = { nbr3 } }
local gui = {
    power_1 = { alpha = 1 },
    power_3 = { pos = { x = 100, y = 200 }, hidden = false, parent = container },
    power_a = { pos = { x = 300, y = 200 }, hidden = false, parent = container },
    power_s = { hidden = false },
}
loadout.configure_local_power_bar(mock_coop, gui)
check(gui.power_a.hidden == true and gui.power_3.hidden == true and nbr3.hidden == true,
    "P2 with canceled ultimate hides Slot 3 and key badge cleanly")
check(mock_coop.local_ult_slot == nil, "local_ult_slot is nil when ultimate disabled")

-- 4. KR1 hero (#33 Gerald) xp_level_steps cancellation & pinning
local spec1 = hero_skills.inspect_hero(33)
check(spec1.kind == "kr1" and #spec1.skills == 2, "KR1 hero detected with 2 skills")
local kr1_cfg = hero_skills.set_skill_level({ mode = "auto" }, 33, "block_counter", 0)
kr1_cfg = hero_skills.set_skill_level(kr1_cfg, 33, "courage", 2)
local e_g1 = {
    template_name = "hero_gerald",
    hero = {
        level = 1,
        skills = {
            block_counter = { xp_level_steps = { [2] = 1, [5] = 2, [8] = 3 }, level = 0 },
            courage       = { xp_level_steps = { [4] = 1, [7] = 2, [10] = 3 }, level = 0 },
        },
    },
}
hero_skills.apply_to_hero_entity(e_g1, 1, { p1 = kr1_cfg }, 33)
check(next(e_g1.hero.skills.block_counter.xp_level_steps) == nil and e_g1.hero.skills.block_counter.level == 0,
    "KR1 canceled skill wipes xp_level_steps so fn_level_up never unlocks it")
check(e_g1.hero.skills.courage.xp_level_steps[1] == 2 and e_g1.hero.skills.courage.xp_level_steps[10] == 2 and e_g1.hero.skills.courage.level == 2,
    "KR1 pinned skill locks xp_level_steps to Lv.2 across all hero levels")

-- 5. KR6 hero (#91 hero_gerald_g6) skill tree chain/talent/ulti/snapshot
local spec6 = hero_skills.inspect_hero(91)
check(spec6.kind == "kr6" and #spec6.chains == 3 and #spec6.passives == 5, "KR6 hero tree parsed cleanly")
local cfg6 = hero_skills.set_kr6_chain_level({ mode = "auto" }, 91, "hero_gerald_g6", 1, 0) -- disable skill_a chain
cfg6 = hero_skills.set_kr6_chain_level(cfg6, 91, "hero_gerald_g6", 2, 2) -- skill_b = Lv.2
cfg6 = hero_skills.set_kr6_talent(cfg6, 91, "hero_gerald_g6", "talent_2")
cfg6 = hero_skills.toggle_kr6_node(cfg6, 91, "hero_gerald_g6", "ulti") -- disable ulti
check(hero_skills.get_kr6_chain_level(cfg6, "hero_gerald_g6", 1) == 0, "KR6 chain A disabled")
check(hero_skills.get_kr6_chain_level(cfg6, "hero_gerald_g6", 2) == 2, "KR6 chain B set to Lv.2")
check(cfg6.nodes.talent_1 == false and cfg6.nodes.talent_2 == true, "KR6 exclusive talent_2 selected")
check(cfg6.nodes.ulti == false, "KR6 ulti disabled")

local snap6 = { heroes = { status = {} }, hero_upgrades_6 = {} }
hero_skills.apply_to_snapshot(snap6, { 91, 53 }, { p1 = cfg6, p2 = { mode = "auto" } })
local b6 = snap6.hero_upgrades_6.hero_gerald_g6
check(b6.skill_a == nil and b6.upg_sa1 == nil and b6.upg_sa2 == nil, "KR6 snapshot omits disabled skill_a chain")
check(b6.skill_b == true and b6.upg_sb1 == true and b6.upg_sb2 == nil, "KR6 snapshot keeps exact Lv.2 chain B")
check(b6.talent_2 == true and b6.talent_1 == nil and b6.ulti == nil, "KR6 snapshot writes talent_2 and omits ulti")

-- 6. Normalization resets stale custom config when hero changes
local stale = hero_skills.normalize_seat_config(p1_cfg, 91)
check(stale.mode == "auto", "changing hero auto-resets stale hero_skills config")

-- 7. End-to-end 2P guest skill sync over legacy online server (!PATCH: relay) -> Host room update
local sent_pkts = {}
local host_broadcasts = 0
local host_toasts = {}
local host_lobby = {
    role = "host",
    view = "room",
    room = { heroes = { 53, 53 }, reinforcements = { "default_reinforcement", "default_reinforcement" }, hero_skills = { p1 = { mode = "auto" }, p2 = { mode = "auto" } } },
    ensure_room_defaults = function(r) loadout.normalize_room_loadout(r) end,
    save_prefs = function() end,
    broadcast_room_state = function() host_broadcasts = host_broadcasts + 1 end,
    overlay = { show_toast = function(_, m) host_toasts[#host_toasts + 1] = m end, clear_toast = function() end },
}
local guest_lobby = {
    role = "client",
    view = "room",
    local_ready = true,
    server_voice_ok = true,
    server_guest_patch_ok = false, -- legacy v2.3.0 server!
    transport = {
        is_online = function() return true end,
        send = function(_, pkt) sent_pkts[#sent_pkts + 1] = pkt; return true end,
    },
    is_room_link_alive = function() return true end,
    room = { heroes = { 53, 53 }, reinforcements = { "default_reinforcement", "default_reinforcement" }, hero_skills = { p1 = { mode = "auto" }, p2 = { mode = "auto" } } },
    ensure_room_defaults = function(r) loadout.normalize_room_loadout(r) end,
    overlay = { show_toast = function() end, clear_toast = function() end },
}

-- 2P clicks "一键全关" on P2 hero skills
skills_modal.BTN_HANDLERS.skill_preset(guest_lobby, { pid = 2, preset = "none" })
check(#sent_pkts == 1 and sent_pkts[1].t == "VOICE" and sent_pkts[1].l == -1 and sent_pkts[1].d:sub(1, 7) == "!PATCH:",
    "2P on legacy online server relays hero_skills_p2 via !PATCH:")

-- Host receives the VOICE packet via try_handle_voice_relay
local handled = lobby_input.try_handle_voice_relay(host_lobby, sent_pkts[1])
check(handled == true and host_broadcasts == 1, "Host handles !PATCH: relay and broadcasts room state")
check(host_lobby.room.hero_skills.p2.mode == "custom" and host_lobby.room.hero_skills.p2.levels.ultimate == 0,
    "Host applies 2P canceled skills cleanly without touching P1")
check(host_lobby.room.hero_skills.p1.mode == "auto", "P1 skills remain untouched")

-- 2P cannot edit P1 skills
skills_modal.BTN_HANDLERS.skill_preset(guest_lobby, { pid = 1, preset = "none" })
check(#sent_pkts == 1, "2P blocked from modifying 1P hero skills")

-- 8. Regression: Tick-1 delayed hero spawn (e.g. Level 59 hero_dragon_sun with solar_stones=0)
--    Heroes spawn via LU.insert_double_hero on Tick 1 AFTER on_after_sim_init saw 0 heroes.
--    Cancelled solar_stones must stay disabled at spawn AND after Hero Lv.4 / Lv.7 Scheme-B upgrades!
local coop = require("kr_mp.coop")
local function make_dragon_sun(id, init_skills)
    local h = {
        id = id,
        template_name = "hero_dragon_sun",
        timed_attacks = {
            sid_worthy_foe = 1, sid_healing_aura = 2, sid_overcharge = 3, sid_solar_stones = 4,
            list = {
                [1] = { disabled = true },
                [2] = { disabled = true },
                [3] = { disabled = true },
                [4] = { disabled = true },
            },
        },
        hero = {
            level = 1,
            skills = {
                worthy_foe      = { hr_cost = { 3, 3, 3 }, level = init_skills.worthy_foe or 1 },
                solar_cleansing = { hr_cost = { 2, 2, 2 }, level = init_skills.solar_cleansing or 1 },
                overcharge      = { hr_cost = { 2, 2, 2 }, level = init_skills.overcharge or 1 },
                solar_stones    = { hr_cost = { 1, 1, 1 }, level = init_skills.solar_stones ~= nil and init_skills.solar_stones or 1 },
                ultimate        = { hr_cost = { 3, 4, 5 }, level = init_skills.ultimate ~= nil and init_skills.ultimate or 3 },
            },
        },
    }
    h.hero.fn_level_up = function(this, _store, initial)
        if initial then
            if this.hero.skills.worthy_foe.level > 0 then this.timed_attacks.list[1].disabled = nil end
            if this.hero.skills.solar_cleansing.level > 0 then this.timed_attacks.list[2].disabled = nil end
            if this.hero.skills.overcharge.level > 0 then this.timed_attacks.list[3].disabled = nil end
            if this.hero.skills.solar_stones.level > 0 then this.timed_attacks.list[4].disabled = nil end
        end
    end
    return h
end

local st59 = { entities = {}, pending_inserts = {}, player_gold = 800 }
coop.active = true
coop.local_pid = 1
coop.hero_ids = { [1] = nil, [2] = nil }
coop.cfg = {
    heroes = { [1] = 84, [2] = 72 },
    hero_skills = {
        p1 = { mode = "auto" },
        p2 = { mode = "custom", hero = 72, levels = { solar_stones = 0 } },
    },
}
-- Step A: on_after_sim_init runs when 0 heroes exist yet (Level 59 behavior)
coop:on_after_sim_init(st59)
check(coop.hero_ids[1] == nil and coop.hero_ids[2] == nil, "Level 59 sim:init sees 0 heroes before Tick 1")

-- Step B: Tick 1 LU.insert_double_hero spawns P1 (id=35) and P2 (id=36, hero_dragon_sun)
local h_p1 = make_vesper_entity(); h_p1.id = 35
local h_p2 = make_dragon_sun(36, { worthy_foe = 1, solar_cleansing = 1, overcharge = 1, solar_stones = 0, ultimate = 3 })
st59.main1_hero = h_p1
st59.main_hero = h_p2

-- Simulate hooks_sim.lua insert_entity lifecycle: on_before_entity_inserted -> orig_insert(fn_level_up) -> on_entity_inserted
coop:on_before_entity_inserted(h_p1, st59)
h_p1.hero.fn_level_up(h_p1, st59, true)
st59.entities[h_p1.id] = h_p1
coop:on_entity_inserted(h_p1, st59)

coop:on_before_entity_inserted(h_p2, st59)
h_p2.hero.fn_level_up(h_p2, st59, true)
st59.entities[h_p2.id] = h_p2
coop:on_entity_inserted(h_p2, st59)

check(coop.hero_ids[1] == 35 and coop.hero_ids[2] == 36, "Tick-1 heroes registered to P1 and P2")
check(h_p2._mp_skill_overrides and h_p2._mp_skill_overrides.solar_stones == 0,
    "Tick-1 hero_dragon_sun receives _mp_skill_overrides before orig_insert")
check(h_p2.timed_attacks.list[4].disabled == true, "solar_stones stays disabled at Lv.1 spawn")

-- Step C: P2 hero_dragon_sun levels up to Lv.4 and Lv.7 in battle
h_p2.hero.level = 4
loadout.upgrade_hero_skills_for_level(h_p2, st59, coop)
check(h_p2.hero.skills.solar_stones.level == 0 and h_p2.timed_attacks.list[4].disabled == true,
    "cancelled solar_stones stays Lv.0 and disabled at Hero Lv.4 (bug fix)")
check(h_p2.hero.skills.worthy_foe.level == 2 and h_p2.hero.skills.overcharge.level == 2 and h_p2.timed_attacks.list[1].disabled == nil,
    "other non-cancelled skills still auto-upgrade to Lv.2 at Hero Lv.4")

h_p2.hero.level = 7
loadout.upgrade_hero_skills_for_level(h_p2, st59, coop)
check(h_p2.hero.skills.solar_stones.level == 0 and h_p2.timed_attacks.list[4].disabled == true,
    "cancelled solar_stones stays Lv.0 and disabled at Hero Lv.7")
check(h_p2.hero.skills.solar_cleansing.level == 3, "other skills auto-upgrade to Lv.3 at Hero Lv.7")

-- Step D: Defense-in-depth — even if _mp_skill_overrides were stripped, coop_ref fallback still protects cancelled skill
local h_fallback = make_dragon_sun(36, { worthy_foe = 1, solar_cleansing = 1, overcharge = 1, solar_stones = 0, ultimate = 3 })
h_fallback._mp_owner = 2
h_fallback.hero.level = 4
loadout.upgrade_hero_skills_for_level(h_fallback, st59, coop)
check(h_fallback.hero.skills.solar_stones.level == 0 and h_fallback.timed_attacks.list[4].disabled == true,
    "upgrade_hero_skills_for_level fallback protects cancelled skill even without _mp_skill_overrides")

-- 9. Regression: Tick-1 KR1 hero (starting at Lv.5 in LU.insert_double_hero) must have xp_level_steps cleared BEFORE orig_insert!
local st_kr1 = { entities = {}, pending_inserts = {}, player_gold = 600 }
coop.hero_ids = { [1] = nil, [2] = nil }
coop.cfg = {
    heroes = { [1] = 33, [2] = 72 },
    hero_skills = {
        p1 = { mode = "custom", hero = 33, levels = { block_counter = 0, courage = 2 } },
        p2 = { mode = "auto" },
    },
}
local h_kr1 = {
    id = 41,
    template_name = "hero_gerald",
    dodge = { chance = 0 },
    timed_attacks = { list = { [1] = { disabled = true } } },
    hero = {
        level = 5,
        skills = {
            block_counter = { xp_level_steps = { [2] = 1, [5] = 2, [8] = 3 }, level = 0 },
            courage       = { xp_level_steps = { [4] = 1, [7] = 2, [10] = 3 }, level = 0 },
        },
        fn_level_up = function(this)
            local hl = this.hero.level
            local sl1 = this.hero.skills.block_counter.xp_level_steps[hl]
            if sl1 then this.hero.skills.block_counter.level = sl1; this.dodge.chance = 0.5 end
            local sl2 = this.hero.skills.courage.xp_level_steps[hl]
            if sl2 then this.hero.skills.courage.level = sl2; this.timed_attacks.list[1].disabled = nil end
        end,
    },
}
st_kr1.main1_hero = h_kr1
coop:on_before_entity_inserted(h_kr1, st_kr1)
h_kr1.hero.fn_level_up(h_kr1, st_kr1, true) -- runs inside orig_insert at Lv.5!
st_kr1.entities[h_kr1.id] = h_kr1
coop:on_entity_inserted(h_kr1, st_kr1)
check(h_kr1.hero.skills.block_counter.level == 0 and h_kr1.dodge.chance == 0,
    "Tick-1 KR1 cancelled skill never activates even when spawning at Lv.5")
check(h_kr1.hero.skills.courage.level == 2 and h_kr1.timed_attacks.list[1].disabled == nil,
    "Tick-1 KR1 pinned skill activates at exact pinned Lv.2")

-- 10. Regression: Same-hero 2P divergent builds (both pick hero_dragon_sun; P1=auto, P2=solar_stones:0)
local snap_same = {
    heroes = {
        status = {
            hero_dragon_sun = {
                xp = 0,
                skills = { worthy_foe = 1, solar_cleansing = 1, overcharge = 1, solar_stones = 1, ultimate = 3 },
            },
        },
    },
}
local same_hs = {
    p1 = { mode = "auto" },
    p2 = { mode = "custom", hero = 72, levels = { solar_stones = 0 } },
}
hero_skills.apply_to_snapshot(snap_same, { 72, 72 }, same_hs)
check(snap_same.heroes.status.hero_dragon_sun.skills.solar_stones == 1,
    "same-hero apply_to_snapshot keeps clean Scheme-B baseline so P1 is not clobbered by P2")

local st_same = { entities = {}, pending_inserts = {}, player_gold = 800 }
coop.hero_ids = { [1] = nil, [2] = nil }
coop.cfg = { heroes = { [1] = 72, [2] = 72 }, hero_skills = same_hs }
-- In LU.insert_double_hero when name1 == name2, store.main1_hero is nil and store.main_hero = hero2!
local d1 = make_dragon_sun(51, snap_same.heroes.status.hero_dragon_sun.skills)
local d2 = make_dragon_sun(52, snap_same.heroes.status.hero_dragon_sun.skills)
st_same.main_hero = d2

coop:on_before_entity_inserted(d1, st_same)
d1.hero.fn_level_up(d1, st_same, true)
st_same.entities[d1.id] = d1
coop:on_entity_inserted(d1, st_same)

coop:on_before_entity_inserted(d2, st_same)
d2.hero.fn_level_up(d2, st_same, true)
st_same.entities[d2.id] = d2
coop:on_entity_inserted(d2, st_same)

check(d1.hero.skills.solar_stones.level == 1 and d1.timed_attacks.list[4].disabled == nil,
    "same-hero P1(auto) keeps solar_stones enabled")
check(d2.hero.skills.solar_stones.level == 0 and d2.timed_attacks.list[4].disabled == true,
    "same-hero P2(custom) disables solar_stones independently")

d1.hero.level = 7; loadout.upgrade_hero_skills_for_level(d1, st_same, coop)
d2.hero.level = 7; loadout.upgrade_hero_skills_for_level(d2, st_same, coop)
check(d1.hero.skills.solar_stones.level == 3, "same-hero P1(auto) upgrades solar_stones to Lv.3 at Lv.7")
check(d2.hero.skills.solar_stones.level == 0 and d2.timed_attacks.list[4].disabled == true,
    "same-hero P2(custom) keeps solar_stones disabled at Lv.7")

-- 11. Regression: KR6 post-insert re-enforces ulti=false after sys.game_upgrades_6:on_insert
local st_kr6 = { entities = {}, pending_inserts = {}, player_gold = 800 }
coop.hero_ids = { [1] = nil, [2] = nil }
coop.cfg = {
    heroes = { [1] = 91, [2] = 91 },
    hero_skills = {
        p1 = { mode = "auto" },
        p2 = { mode = "custom", hero = 91, nodes = { skill_a = true, ulti = false } },
    },
}
local g6_1 = { id = 61, template_name = "hero_gerald_g6", hero = { level = 1, skills = { ultimate = { active = true, level = 1 } } } }
local g6_2 = { id = 62, template_name = "hero_gerald_g6", hero = { level = 1, skills = { ultimate = { active = true, level = 1 } } } }
coop:on_before_entity_inserted(g6_1, st_kr6); st_kr6.entities[61] = g6_1; coop:on_entity_inserted(g6_1, st_kr6)
coop:on_before_entity_inserted(g6_2, st_kr6)
-- Simulate sys.game_upgrades_6:on_insert overwriting active=true during orig_insert
g6_2.hero.skills.ultimate.active = true
st_kr6.entities[62] = g6_2
coop:on_entity_inserted(g6_2, st_kr6)
check(g6_1.hero.skills.ultimate.active == true and g6_2.hero.skills.ultimate.active == false,
    "same-hero KR6 P2 ulti stays disabled even after sys.game_upgrades_6:on_insert")

coop.active = false

print(string.format("VERIFY_HERO_SKILLS: PASS=%d FAIL=%d", pass_count, fail_count))
assert(fail_count == 0, "verify_hero_skills had " .. tostring(fail_count) .. " failures")
