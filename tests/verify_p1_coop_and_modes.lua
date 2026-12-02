local _KR_REPO = (os.getenv("KR_MP_REPO_ROOT") or "."):gsub("\\", "/")
local _KR_TMP = (os.getenv("KR_MP_TEST_TMP") or (_KR_REPO .. "/tests/.tmp_run")):gsub("\\", "/")
-- Comprehensive unit verifier for P1-6:
--   1. Unified pure-visual transient pulse ring buffer (local feedback, peer intent, gold-gap beacon, MAX_PULSES=24)
--   2. Teammate cooldown & hero respawn HUD reader + pure-visual rendering (zero sim/PRNG mutation)
--   3. Remote command intent pulses + single-click wave toast (no double-click gate)
--   4. Lockstep same-turn safe idempotent deduplication (preserving multi-click skills/gold)
--   5. Elastic gold transfer (arbitrary int / 50 / 200 / "half" / "gap") & gray-button GOLD_REQ tunnel
--   6. Level modes (Campaign / Heroic / Iron / KR6 Blitz) across catalog, lobby_room, stage_flow, coop
package.path = _KR_REPO .. "/client/?.lua;" .. _KR_REPO .. "/client/?/init.lua;" .. package.path

local pass_cnt, fail_cnt = 0, 0
local function check(cond, msg)
    if cond then
        pass_cnt = pass_cnt + 1
    else
        fail_cnt = fail_cnt + 1
        print("FAIL: " .. tostring(msg))
    end
end

local sim_clock = 100.0
local mock_draw_calls = 0
local mock_wave_files = {}

local function make_font_stub(sz)
    return {
        getWidth = function(_, s) return #(tostring(s or "")) * (sz or 12) * 0.55 end,
        getHeight = function() return (sz or 12) * 1.2 end,
    }
end

love = {
    timer = { getTime = function() return sim_clock end },
    filesystem = {
        getSourceBaseDirectory = function() return _KR_TMP end,
        getSaveDirectory = function() return _KR_TMP end,
    },
    graphics = setmetatable({
        getWidth = function() return 1280 end,
        getHeight = function() return 720 end,
        newFont = function(sz) return make_font_stub(sz) end,
    }, {
        __index = function()
            return function()
                mock_draw_calls = mock_draw_calls + 1
            end
        end,
    }),
    mouse = { getPosition = function() return 0, 0 end },
    system = { getOS = function() return "Windows" end },
    keyboard = { isDown = function() return false end },
}
KR_FL_VERSION = "8.2.0"
KR_PATH_GAME = "kr3"
TICK_LENGTH = 1 / 60
IS_ANDROID = false
REF_H = 768

local sig_map = {}
package.loaded["hump.signal"] = {
    register = function(name, fn)
        sig_map[name] = sig_map[name] or {}
        table.insert(sig_map[name], fn)
    end,
    emit = function(name, ...)
        for _, fn in ipairs(sig_map[name] or {}) do fn(...) end
    end,
}
package.loaded["klua.macros"] = {
    round = function(x) return math.floor(x + 0.5) end,
    clamp = function(a, b, v) return math.max(a, math.min(b, v)) end,
}
package.loaded["grid_db"] = {
    find_waypoints = function() return {} end,
    cell_is = function() return true end,
    cell_is_only = function() return true end,
}
package.loaded["path_db"] = { valid_node_nearby = function() return true end }
package.loaded["utils"] = { is_inside_ellipse = function() return true end }
package.loaded["hump.vector-light"] = { dist = function(x1, y1, x2, y2) return math.sqrt((x2 - x1) ^ 2 + (y2 - y1) ^ 2) end }
package.loaded["sound_db"] = { queue = function() end, stop_all = function() end, resume = function() end }
package.loaded["storage"] = {
    load_slot = function() return { heroes = { selected = "hero_vesper", status = {} }, upgrades = {}, bag = {}, seen = {} } end,
    create_slot = function() return true end,
    set_active_slot = function() return true end,
}
package.loaded["kr_mp.fonts"] = { get = function(sz) return make_font_stub(sz) end }

local fake_E = {
    last_id = 100,
    entities = {
        tower_arcane_wizard = { tower = { type = "arcane_wizard", price = 250 } },
        tower_holder = { ui = { click_rect = { pos = { x = -20, y = -20 }, size = { x = 40, y = 40 } } } },
        soldier_merc = { unit = { price = 140 } },
    },
    get_template = function(self, name) return self.entities[name] end,
    create_entity = function(self, name)
        self.last_id = self.last_id + 1
        return { id = self.last_id, template_name = name, tower = {}, render = { sprites = {} } }
    end,
    filter_iter = function(self, entities, comp)
        local keys = {}
        for k, v in pairs(entities) do
            if type(k) == "number" and v and (not comp or v[comp]) then keys[#keys + 1] = k end
        end
        table.sort(keys)
        local i = 0
        return function()
            i = i + 1
            local k = keys[i]
            if k then return k, entities[k] end
        end
    end,
}
package.loaded["entity_db"] = fake_E

local prng = require("kr_mp.prng")
local catalog = require("kr_mp.catalog")
local transport = require("kr_mp.transport")
local coop_draw = require("kr_mp.coop_draw")
local coop_hud = require("kr_mp.coop_hud")
local commands = require("kr_mp.commands")
local coop = require("kr_mp.coop")
local lockstep = require("kr_mp.lockstep")
local lobby_room = require("kr_mp.lobby_room")
local stage_flow = require("kr_mp.stage_flow")
local hooks_gui_actions = require("kr_mp.hooks_gui_actions")

local toasts = {}
local fake_overlay = {
    show_toast = function(_, msg) toasts[#toasts + 1] = msg end,
    clear_toast = function() end,
}
local sent_pkts = {}
local fake_tr = {
    _online = false,
    _connected = true,
    is_online = function(self) return self._online end,
    is_connected = function(self) return self._connected end,
    get_rtt_ms = function() return 25 end,
    send = function(_, pkt) sent_pkts[#sent_pkts + 1] = pkt; return true end,
}
local fake_boot = { log = function() end, transport = fake_tr, overlay = fake_overlay }

coop:init(fake_boot, lockstep, fake_overlay)
lockstep:init(fake_boot, fake_tr, coop, fake_overlay)
commands:set_mp(coop, lockstep)

-- =========================================================================
-- 1. Pure-visual transient pulse ring buffer (MAX_PULSES=24, zero PRNG/sim)
-- =========================================================================
do
    coop_draw.reset_visuals()
    prng:seed_sim(777777)
    local rng_before = prng.sim_calls

    coop_draw.push_local_feedback("move", 200, 300, "移动")
    coop_draw.push_local_feedback("cast", 250, 350)
    coop_draw.push_local_feedback("build", 300, 400)
    coop_draw.push_local_feedback("rally", 350, 450)
    check(coop_draw.get_pulse_count(sim_clock) == 4, "1a: 4 local feedback pulses active")

    -- Ring buffer hard cap = 24 (zero unbounded memory growth)
    for i = 1, 50 do
        coop_draw.push_local_feedback("move", i * 10, 200)
    end
    check(coop_draw.get_pulse_count(sim_clock) == coop_draw.MAX_PULSES,
        "1b: ring buffer caps active pulses strictly at MAX_PULSES=24")

    -- Local feedback pulses expire cleanly via wall clock
    sim_clock = sim_clock + 1.0
    check(coop_draw.get_pulse_count(sim_clock) == 0, "1c: local feedback pulses expire after 0.65s")

    -- Peer intent pulse lasts 2.0s and carries origin coords
    local pp = coop_draw.push_peer_intent(2, "peer_move", 600, 420, "英雄移动", 300, 220)
    check(pp ~= nil and pp.pid == 2 and pp.from_wx == 300 and pp.label == "2P 英雄移动",
        "1d: peer intent pulse records pid, origin, and 2P label")
    sim_clock = sim_clock + 1.5
    check(coop_draw.get_pulse_count(sim_clock) == 1, "1e: peer intent still active at 1.5s")
    sim_clock = sim_clock + 0.6
    check(coop_draw.get_pulse_count(sim_clock) == 0, "1f: peer intent expires after 2.0s")
    check(prng.sim_calls == rng_before, "1g: pulse buffer consumes ZERO sim PRNG calls")
end

-- =========================================================================
-- 2. Teammate status HUD reader & full draw_world_overlays purity
-- =========================================================================
do
    coop_draw.reset_visuals()
    prng:seed_sim(888888)
    local rng_before = prng.sim_calls

    local h1 = { id = 11, template_name = "hero_vesper", hero = {}, pos = { x = 220, y = 300 }, health = { hp = 240, hp_max = 300, dead = false, dead_lifetime = 15 } }
    local h2 = { id = 12, template_name = "hero_raelyn", hero = {}, pos = { x = 620, y = 320 }, health = { hp = 0, hp_max = 400, dead = true, dead_lifetime = 15 } }
    local st = {
        tick = 600,
        ts = 10.0,
        tick_ts = 10.0,
        level = { locked_hero = false },
        entities = { [11] = h1, [12] = h2 },
    }
    local hp1 = { hero_id = 11, hidden = false, size = { x = 102, y = 101 }, view_to_screen = function(_, x, y) return 10 + x, 600 + y end }
    local hp2 = { hero_id = 12, hidden = false, death_start_ts = 6.0, size = { x = 102, y = 101 }, view_to_screen = function(_, x, y) return 96 + x, 600 + y end }
    game = {
        item_name = "game",
        store = st,
        game_scale = 1.0,
        game_ref_origin = { x = 0, y = 0 },
        ref_h = 768,
        screen_w = 1280,
        screen_h = 720,
        game_gui = {
            window = { origin = { x = 0, y = 0 } },
            heroes = { hp1, hp2 },
            victoryview = { hidden = true },
            defeatview = { hidden = true },
        },
    }
    main = { handler = { active_item = game } }

    coop.active = true
    coop.local_pid = 1
    coop.cfg = { heroes = { [1] = 53, [2] = 54 }, hero_skills = nil }
    coop.hero_ids = { [1] = 11, [2] = 12 }
    coop.reinf_ready_tick = { [1] = 0, [2] = 900 } -- 300 ticks = 5s remaining for P2
    coop.hero_ult_ready_tick = { a = 1500 }       -- 900 ticks = 15s remaining for P2
    local orig_get_psi = coop.get_power_slot_info
    coop.get_power_slot_info = function(_, idx)
        if idx == 3 then return { kind = "hero_ult", owner = 1 } end
        if idx == "a" then return { kind = "hero_ult", owner = 2 } end
        if idx == 2 then return { kind = "reinforcement", owner = nil } end
        return { kind = "shared_spell", owner = 1 }
    end

    local status = coop_hud.read_teammate_status(coop, st, game.game_gui, sim_clock)
    check(status.peer_pid == 2 and status.hero_dead == true and math.abs(status.respawn_sec - 11.0) < 0.01,
        "2a: teammate status reads dead hero respawn countdown accurately (11s)")
    check(status.reinf_ok == false and math.abs(status.reinf_sec - 5.0) < 0.01,
        "2b: teammate status reads reinforcement remaining CD (5s)")
    check(status.has_ult == true and status.ult_ok == false and math.abs(status.ult_sec - 15.0) < 0.01,
        "2c: teammate status reads hero ultimate remaining CD (15s)")

    -- Ready state + alive hero
    h2.health.dead = false
    h2.health.hp = 200
    coop.reinf_ready_tick[2] = 500
    coop.hero_ult_ready_tick.a = 500
    local st2 = coop_hud.read_teammate_status(coop, st, game.game_gui, sim_clock)
    check(st2.hero_dead == false and math.abs(st2.hp_ratio - 0.5) < 0.01 and st2.reinf_ok == true and st2.ult_ok == true,
        "2d: alive teammate hero & ready reinf/ult detected accurately")

    -- locked_hero = true (Iron/Heroic stage without heroes) never crashes
    st.level.locked_hero = true
    coop.hero_ids = { [1] = nil, [2] = nil }
    local st_locked = coop_hud.read_teammate_status(coop, st, game.game_gui, sim_clock)
    check(st_locked.hero_locked == true and st_locked.hero_present == false and st_locked.has_ult == false,
        "2e: locked_hero stage cleanly reports no hero and no crash")
    st.level.locked_hero = false
    coop.hero_ids = { [1] = 11, [2] = 12 }

    -- Render full world overlays (pulses + portraits + teammate badge) -> zero entity creation, zero PRNG
    coop_draw.push_local_feedback("cast", 320, 320)
    coop_draw.push_peer_intent(2, "peer_build", 500, 350, "建/升塔")
    coop_draw.push_gold_req_pulse(2, 520, 360, 85, "奥术法师", true)
    local ent_cnt_before = 0
    for _ in pairs(st.entities) do ent_cnt_before = ent_cnt_before + 1 end
    mock_draw_calls = 0
    coop_draw.draw_world_overlays(coop)
    local ent_cnt_after = 0
    for _ in pairs(st.entities) do ent_cnt_after = ent_cnt_after + 1 end
    check(mock_draw_calls > 10, "2f: draw_world_overlays rendered visual elements cleanly")
    check(ent_cnt_before == ent_cnt_after, "2g: draw_world_overlays created ZERO store.entities")
    check(prng.sim_calls == rng_before, "2h: draw_world_overlays consumed ZERO sim PRNG")
    coop.get_power_slot_info = orig_get_psi
end

-- =========================================================================
-- 3. Remote command intent pulses & single-click wave toast (commands.lua)
-- =========================================================================
do
    coop_draw.reset_visuals()
    toasts = {}
    local p2_hero = {
        id = 21,
        pos = { x = 150, y = 200 },
        nav_rally = { pos = { x = 150, y = 200 }, center = { x = 150, y = 200 } },
        nav_grid = { ignore_waypoints = true },
        _mp_owner = 2,
    }
    local p2_barrack = {
        id = 22,
        pos = { x = 400, y = 250 },
        tower = { type = "barrack" },
        barrack = { rally_pos = { x = 410, y = 260 } },
        _mp_owner = 2,
    }
    local st = { tick = 100, wave_group_number = 0, entities = { [21] = p2_hero, [22] = p2_barrack }, player_gold = 500 }
    local g = { store = st, game_gui = {}, simulation = { insert_entity = function(_, e) st.entities[e.id] = e end } }
    coop.active = true
    coop.local_pid = 1
    coop.tower_mode = "owned"
    lockstep.active = true
    lockstep.phase = "RUNNING"

    commands:execute({ op = "HERO_RALLY", id = 21, wx = 500, wy = 320, player = 2 }, g, fake_boot)
    commands:execute({ op = "TW_RALLY", id = 22, wx = 460, wy = 280, player = 2 }, g, fake_boot)
    local active_p = coop_draw.get_active_pulses(sim_clock)
    check(#active_p == 2, "3a: remote HERO_RALLY + TW_RALLY emitted 2 peer intent pulses")

    -- Local player executing commands does NOT emit peer intent pulses
    coop_draw.reset_visuals()
    p2_hero._mp_owner = 1
    commands:execute({ op = "HERO_RALLY", id = 21, wx = 520, wy = 340, player = 1 }, g, fake_boot)
    check(coop_draw.get_pulse_count(sim_clock) == 0, "3b: local player exec emits no duplicate peer intent pulse")

    -- Catching up emits ZERO intent pulses and ZERO wave toasts
    p2_hero._mp_owner = 2
    lockstep.phase = "CATCHING_UP"
    toasts = {}
    commands:execute({ op = "HERO_RALLY", id = 21, wx = 560, wy = 360, player = 2 }, g, fake_boot)
    commands:execute({ op = "SEND_WAVE", player = 2 }, g, fake_boot)
    check(coop_draw.get_pulse_count(sim_clock) == 0 and #toasts == 0, "3c: catching up suppresses peer pulses and wave toasts")

    -- Normal RUNNING wave 0 & wave > 0 SEND_WAVE executes immediately with crisp toast (NO double-click gate!)
    lockstep.phase = "RUNNING"
    st.send_next_wave = false
    st.wave_group_number = 0
    toasts = {}
    commands:execute({ op = "SEND_WAVE", player = 2 }, g, fake_boot)
    check(st.send_next_wave == true and #toasts == 1 and toasts[1]:find("第 1 波", 1, true) ~= nil,
        "3d: wave 0 SEND_WAVE fires immediately on single click with clear first-wave toast")
    st.send_next_wave = false
    st.wave_group_number = 3
    toasts = {}
    commands:execute({ op = "SEND_WAVE", player = 1 }, g, fake_boot)
    check(st.send_next_wave == true and #toasts == 1 and toasts[1]:find("提前召唤", 1, true) ~= nil,
        "3e: mid-game SEND_WAVE emits early-wave toast")
end

-- =========================================================================
-- 4. Lockstep same-turn safe idempotent deduplication
-- =========================================================================
do
    lockstep:begin_loading(1, { match_id = "dedup-1", level_idx = 101, seed = 42, turn_ticks = 3, input_delay_turns = 2 })
    lockstep.phase = "RUNNING"
    lockstep.local_cmd_buf = {}

    -- Repeated HERO_RALLY on hero #11 -> collapses to last point (333, 444)
    lockstep:queue_local_command({ op = "HERO_RALLY", id = 11, wx = 100, wy = 100 })
    lockstep:queue_local_command({ op = "HERO_RALLY", id = 11, wx = 200, wy = 200 })
    lockstep:queue_local_command({ op = "HERO_RALLY", id = 11, wx = 333, wy = 444 })
    check(#lockstep.local_cmd_buf == 1 and lockstep.local_cmd_buf[1].wx == 333 and lockstep.local_cmd_buf[1].wy == 444,
        "4a: repeated HERO_RALLY for same hero collapses to final destination")

    -- Different TW_RALLY ids are preserved; duplicate same TW_RALLY id collapses to last point
    lockstep:queue_local_command({ op = "TW_RALLY", id = 50, wx = 10, wy = 20 })
    lockstep:queue_local_command({ op = "TW_RALLY", id = 51, wx = 30, wy = 40 })
    lockstep:queue_local_command({ op = "TW_RALLY", id = 50, wx = 90, wy = 95 })
    check(#lockstep.local_cmd_buf == 3 and lockstep.local_cmd_buf[2].id == 51 and lockstep.local_cmd_buf[3].id == 50 and lockstep.local_cmd_buf[3].wx == 90,
        "4b: TW_RALLY deduplicates per tower id while preserving distinct towers")

    -- Duplicate SEND_WAVE collapses to 1
    lockstep:queue_local_command({ op = "SEND_WAVE" })
    lockstep:queue_local_command({ op = "SEND_WAVE" })
    local wave_cnt = 0
    for _, c in ipairs(lockstep.local_cmd_buf) do if c.op == "SEND_WAVE" then wave_cnt = wave_cnt + 1 end end
    check(wave_cnt == 1, "4c: repeated SEND_WAVE in same turn collapses to 1")

    -- Multi-click non-idempotent commands MUST NEVER be dropped!
    lockstep.local_cmd_buf = {}
    lockstep:queue_local_command({ op = "TW_POWER", id = 60, arg = "skill_a" })
    lockstep:queue_local_command({ op = "TW_POWER", id = 60, arg = "skill_a" })
    lockstep:queue_local_command({ op = "POWER_FIRE", idx = 2, wx = 100, wy = 100 })
    lockstep:queue_local_command({ op = "POWER_FIRE", idx = 1, wx = 100, wy = 100 })
    lockstep:queue_local_command({ op = "SEND_GOLD", amount = 50 })
    lockstep:queue_local_command({ op = "SEND_GOLD", amount = 50 })
    lockstep:queue_local_command({ op = "CLICK_ENTITY", id = 99 })
    lockstep:queue_local_command({ op = "CLICK_ENTITY", id = 99 })
    check(#lockstep.local_cmd_buf == 8, "4d: TW_POWER, POWER_FIRE, SEND_GOLD, CLICK_ENTITY are NEVER deduplicated")
end

-- =========================================================================
-- 5. Elastic gold transfer + gray-button GOLD_REQ over VOICE l=-1 tunnel
-- =========================================================================
do
    coop_draw.reset_visuals()
    toasts = {}
    sent_pkts = {}
    local st = { tick = 200, entities = {}, player_gold = 400 }
    local g = { store = st }

    coop.active = true
    coop.local_pid = 1
    coop.econ_mode = "independent"
    coop.tower_mode = "owned"
    coop.gold = { [1] = 300, [2] = 100 }
    lockstep.active = true
    lockstep.phase = "RUNNING"
    lockstep.local_pid = 1
    lockstep.local_cmd_buf = {}

    -- 5a. Arbitrary positive int + legacy 50/200 + clamping + "half"
    local ok1, amt1 = commands.send_gold(85)
    check(ok1 == true and amt1 == 85 and lockstep.local_cmd_buf[1].op == "SEND_GOLD" and lockstep.local_cmd_buf[1].amount == 85,
        "5a: commands.send_gold(85) queues arbitrary positive amount 85")
    local ok2, amt2 = commands.enqueue_send_gold(999)
    check(ok2 == true and amt2 == 300, "5b: enqueue_send_gold clamps oversized amount to available purse (300)")
    local ok3, amt3 = commands.send_gold("half")
    check(ok3 == true and amt3 == 150, "5c: send_gold('half') resolves to floor(300/2)=150")
    coop.gold[1] = 1
    local ok4, amt4 = commands.send_gold("half")
    check(ok4 == true and amt4 == 1, "5d: send_gold('half') with 1g sends minimum 1g")
    coop.gold[1] = 300

    -- 5e. Gray-button click on unaffordable tower upgrade sends GOLD_REQ over VOICE l=-1
    local holder = { id = 80, pos = { x = 420, y = 310 }, tower = { type = "holder" } }
    local fake_hooks = {
        boot = fake_boot,
        coop = coop,
        overlay = fake_overlay,
        is_mp_active = function() return true end,
        is_sync_active = function() return true end,
    }
    coop.local_pid = 2 -- 2P has 100g, tower_arcane_wizard costs 250g -> gap = 150g
    sent_pkts = {}
    local ok_req, req_st, req_need = coop_hud.try_request_gold_gap(
        fake_hooks, { click_disabled = true }, holder, { action = "tw_upgrade", action_arg = "tower_arcane_wizard" }
    )
    check(ok_req == true and req_st == "sent" and req_need == 150,
        "5e: gray-button unaffordable upgrade computes exact 150g gap and transmits")
    check(#sent_pkts == 1 and sent_pkts[1].t == "VOICE" and sent_pkts[1].l == -1,
        "5f: GOLD_REQ travels through VOICE l=-1 compat tunnel")

    -- Verify old v2.5.13 client compat: decodes as "patch" (silently ignored in battle, never hits voice!)
    local dec_kind, dec_payload = transport.decode_compat(sent_pkts[1])
    check(dec_kind == "patch" and type(dec_payload) == "table" and type(dec_payload.gold_req) == "table"
        and dec_payload.gold_req.needed == 150,
        "5g: VOICE l=-1 envelope cleanly decodes as compat patch with gold_req=150 (safe on legacy clients & servers)")

    -- Rate-limit guard (1.5s cooldown)
    local ok_spam, spam_reason = coop_hud.try_request_gold_gap(
        fake_hooks, { click_disabled = true }, holder, { action = "tw_upgrade", action_arg = "tower_arcane_wizard" }
    )
    check(ok_spam == false and spam_reason == "cooldown", "5h: rapid gray-button clicks respect 1.5s cooldown")

    -- 5i. 1P receives 2P's VOICE l=-1 gold_req via lockstep:on_message -> updates get_active_gold_gap()
    coop.local_pid = 1
    lockstep.local_pid = 1
    coop_draw.reset_visuals()
    toasts = {}
    local relay_pkt = { t = "VOICE", pid = 2, l = -1, d = sent_pkts[1].d }
    local handled = lockstep:on_message(relay_pkt)
    check(handled == true, "5i: lockstep:on_message intercepts gold_req VOICE l=-1 packet")
    local gap = coop_draw.get_active_gold_gap()
    check(gap ~= nil and gap.needed == 150 and gap.from_pid == 2 and type(gap.tower_name) == "string"
        and gap.expires_in > 11.5 and gap.expires_in <= 12.0,
        "5j: coop_draw.get_active_gold_gap returns exact { needed=150, tower_name, from_pid=2, expires_in }")

    -- Normal audio VOICE & !CHAT VOICE are NOT intercepted by lockstep!
    check(lockstep:on_message({ t = "VOICE", pid = 2, l = 45, d = "AAAA" }) == false,
        "5k: normal audio VOICE passes through lockstep untouched")
    check(lockstep:on_message({ t = "VOICE", pid = 2, l = -1, d = "!CHAT:aGVsbG8=" }) == false,
        "5l: !CHAT VOICE compat passes through lockstep untouched")

    -- 5m. 1P clicks "gap" fill -> queues exact 150g and execution clears active gap!
    lockstep.local_cmd_buf = {}
    local ok_gap, amt_gap = commands.send_gold("gap")
    check(ok_gap == true and amt_gap == 150, "5m: commands.send_gold('gap') queues exact gap amount 150")
    commands:execute({ op = "SEND_GOLD", amount = 150, player = 1 }, g, fake_boot)
    check(coop.gold[1] == 150 and coop.gold[2] == 250 and coop_draw.get_active_gold_gap() == nil,
        "5n: executing SEND_GOLD(150) transfers 150g deterministically and clears fulfilled gap")

    -- 5o. Gold gap expires cleanly after 12s & !GOLDREQ: format also works
    local h_alt = lockstep:on_message({ t = "VOICE", pid = 2, l = -1, d = "!GOLDREQ:75:320.5:210.0:魔法塔" })
    check(h_alt == true and coop_draw.get_active_gold_gap() ~= nil and coop_draw.get_active_gold_gap().needed == 75,
        "5o: !GOLDREQ direct compat format also parsed cleanly")
    sim_clock = sim_clock + 12.1
    check(coop_draw.get_active_gold_gap() == nil, "5p: gold gap expires to nil after 12 seconds")
    local ok_nogap, _, nogap_r = commands.send_gold("gap")
    check(ok_nogap == false and nogap_r == "no_gap", "5q: send_gold('gap') after expiry returns no_gap")

    -- 5r. Shared economy ignores gray-button gold request cleanly
    coop.econ_mode = "shared"
    sim_clock = sim_clock + 2.0
    local ok_sh, sh_r = coop_hud.try_request_gold_gap(
        fake_hooks, { click_disabled = true }, holder, { action = "tw_upgrade", action_arg = "tower_arcane_wizard" }
    )
    check(ok_sh == false and sh_r == "shared_econ", "5r: shared economy skips gold-gap requests")
    coop.econ_mode = "independent"
end

-- =========================================================================
-- 6. Level modes (Campaign / Heroic / Iron / KR6 Blitz) across catalog, lobby_room, stage_flow
-- =========================================================================
do
    -- 6a. Offline fallback (no getInfo / isFile) -> guarantees mode 1 only
    love.filesystem.getInfo = nil
    love.filesystem.isFile = nil
    catalog.clear_mode_cache()
    local m_off = catalog.get_supported_modes(101)
    check(#m_off == 1 and m_off[1].id == 1 and m_off[1].label == "战役",
        "6a: offline environment without fs probe safely falls back to Campaign (1)")

    -- 6b. LÖVE 0.10.2 PC probe (isFile) + LÖVE 11+ Android probe (getInfo)
    mock_wave_files = {
        ["kr3/data/waves/level101_waves_campaign.lua"] = true,
        ["kr3/data/waves/level101_waves_heroic.lua"] = true,
        ["kr3/data/waves/level101_waves_iron.lua"] = true,
        ["kr3/data/waves/level102_waves_campaign.lua"] = true,
        ["kr3/data/waves/level102_waves_heroic.lua"] = true,
        ["kr3/data/waves/level102_waves_iron.lua"] = true,
        ["kr3/data/waves/level103_waves_campaign.lua"] = true, -- campaign-only stage for fallback test!
        ["kr3/data/waves/level251_waves_campaign.tsv"] = true,
        ["kr3/data/waves/level251_waves_blitz.tsv"] = true,
        ["kr3/data/waves/level251_waves_iron.tsv"] = true,
    }
    love.filesystem.isFile = function(p) return mock_wave_files[p] == true end
    catalog.clear_mode_cache()

    local m_kr5 = catalog.get_supported_modes(101)
    check(#m_kr5 == 3 and m_kr5[1].label == "战役" and m_kr5[2].label == "英雄" and m_kr5[3].label == "钢铁",
        "6b: KR5 stage 101 detects Campaign(1), Heroic(2), Iron(3) via isFile")

    local m_kr6 = catalog.get_supported_modes(251)
    check(#m_kr6 == 3 and m_kr6[1].id == 1 and m_kr6[1].label == "战役"
        and m_kr6[2].id == 2 and m_kr6[2].label == "闪电战"
        and m_kr6[3].id == 3 and m_kr6[3].label == "钢铁",
        "6c: KR6 stage 251 detects Campaign(1), Blitz(2=闪电战), Iron(3=钢铁) matching FL director.lua")

    local m_camp = catalog.get_supported_modes(103)
    check(#m_camp == 1 and m_camp[1].id == 1, "6d: campaign-only stage 103 exposes only mode 1")

    -- Android getInfo probe
    love.filesystem.getInfo = function(p) return mock_wave_files[p] and { type = "file" } or nil end
    local m_and = catalog.get_supported_modes(251)
    check(#m_and == 3 and m_and[2].label == "闪电战", "6e: Android love.filesystem.getInfo probe works identically")

    -- 6f. lobby_room contract: get_level_mode, get_level_mode_label, cycle_level_mode (Host + Guest + bare room)
    local bare_room = { level_idx = 251, level_mode = 1 }
    check(lobby_room.get_level_mode(bare_room) == 1 and lobby_room.get_level_mode_label(bare_room) == "战役",
        "6f: lobby_room.get_level_mode / label default to 1 / 战役")
    local id2, lb2 = lobby_room.cycle_level_mode(bare_room)
    check(id2 == 2 and lb2 == "闪电战" and bare_room.level_mode == 2 and lobby_room.get_level_mode_label(bare_room) == "闪电战",
        "6g: cycle_level_mode(bare_room) on KR6 advances 1 -> 2 (闪电战)")
    local id3, lb3 = lobby_room.cycle_level_mode(bare_room)
    check(id3 == 3 and lb3 == "钢铁" and bare_room.level_mode == 3,
        "6h: cycle_level_mode(bare_room) advances 2 -> 3 (钢铁)")
    local id1, lb1 = lobby_room.cycle_level_mode(bare_room)
    check(id1 == 1 and lb1 == "战役" and bare_room.level_mode == 1,
        "6i: cycle_level_mode wraps cleanly 3 -> 1 (战役)")

    -- Host sync + Guest room_patch sync + stage-change fallback to 1
    local bcast_cnt, pref_cnt = 0, 0
    local mock_lobby = {
        role = "host",
        view = "room",
        peer_connected = true,
        transport = fake_tr,
        overlay = fake_overlay,
        boot = fake_boot,
        coop = coop,
        room = { level_idx = 101, level_mode = 1, heroes = { 53, 54 }, towers = { 1, 2 } },
        save_prefs = function() pref_cnt = pref_cnt + 1 end,
        broadcast_room_state = function() bcast_cnt = bcast_cnt + 1; return true end,
        is_room_link_alive = function() return true end,
        host_start_match = function(self, is_chain) return lobby_room.host_start_match(self, is_chain) end,
    }
    local hid, hlbl = lobby_room.cycle_level_mode(mock_lobby)
    check(hid == 2 and hlbl == "英雄" and bcast_cnt == 1 and pref_cnt == 1,
        "6j: Host cycle_level_mode auto-saves prefs and broadcasts room state")

    -- Guest patch sets level_mode=3, then switching to campaign-only stage 103 auto-resets level_mode=1!
    local ch_m = lobby_room.apply_guest_patch(mock_lobby, { level_mode = 3 })
    check(ch_m == true and mock_lobby.room.level_mode == 3, "6k: apply_guest_patch accepts valid level_mode=3")
    local ch_s = lobby_room.apply_guest_patch(mock_lobby, { level_idx = 103 })
    check(ch_s == true and mock_lobby.room.level_idx == 103 and mock_lobby.room.level_mode == 1,
        "6l: switching to campaign-only stage 103 automatically resets level_mode to 1")

    -- Guest calling cycle_level_mode sends SET_GUEST room_patch
    mock_lobby.role = "client"
    mock_lobby.room.level_idx = 101
    mock_lobby.room.level_mode = 1
    sent_pkts = {}
    local gid, glbl = lobby_room.cycle_level_mode(mock_lobby)
    check(gid == 2 and glbl == "英雄" and #sent_pkts == 1 and sent_pkts[1].t == "SET_GUEST"
        and sent_pkts[1].room_patch and sent_pkts[1].room_patch.level_mode == 2,
        "6m: Guest cycle_level_mode syncs { level_mode = 2 } via room_patch")

    -- 6n. stage_flow preserves Heroic/Iron across next-stage & restart, and falls back to 1 when next stage lacks mode!
    mock_lobby.role = "host"
    mock_lobby.local_pid = 1
    mock_lobby.open = false
    mock_lobby.room.level_idx = 101
    mock_lobby.room.level_mode = 3
    coop.active = true
    coop.cfg = { level_idx = 101, level_mode = 3, auto_next_stage = true }
    game.store.level_idx = 101
    game.store.level_mode = 3
    game.store.game_outcome = { victory = true, stars = 3 }
    stage_flow:init(fake_boot, mock_lobby, coop, lockstep, fake_overlay)
    stage_flow:reset()
    stage_flow:on_outcome("victory", game.store)
    check(stage_flow.cur_level_mode == 3 and stage_flow.next_level_idx == 102 and stage_flow.next_level_mode == 3,
        "6n: stage_flow preserves Iron(3) when next stage 102 supports Iron")

    -- Advance to stage 102 -> next stage is 103 (campaign-only!) -> safe fallback to mode 1!
    coop.cfg.level_idx = 102
    game.store.level_idx = 102
    game.store.level_mode = 3
    stage_flow:reset()
    stage_flow:on_outcome("victory", game.store)
    check(stage_flow.cur_level_mode == 3 and stage_flow.next_level_idx == 103 and stage_flow.next_level_mode == 1,
        "6o: stage_flow safely falls back to Campaign(1) when next stage 103 lacks Iron")

    -- Defeat restart preserves Iron(3) on stage 102!
    local chained = {}
    mock_lobby.launch_chain_stage = function(_, lvl, reason, by_pid, mode)
        chained[#chained + 1] = { lvl = lvl, reason = reason, mode = mode }
        return true
    end
    stage_flow:reset()
    stage_flow:on_outcome("defeat", game.store)
    stage_flow:request_restart()
    check(#chained == 1 and chained[1].lvl == 102 and chained[1].reason == "restart" and chained[1].mode == 3,
        "6p: defeat restart preserves current level_mode=3")

    -- 6q. coop:prepare_match + on_after_sim_init safe on Iron mode with locked_hero=true (0 heroes)
    coop:prepare_match(1, { level_idx = 101, level_mode = 3, level_difficulty = 3, seed = 12345, heroes = { 53, 54 }, towers = { 1, 2 } })
    check(coop._pending_launch_args and coop._pending_launch_args.level_mode == 3,
        "6q: coop:prepare_match forwards validated level_mode=3 to director args")
    local st_iron = { player_gold = 400, level = { locked_hero = true }, entities = {}, pending_inserts = {} }
    coop:on_after_sim_init(st_iron)
    check(coop.hero_ids[1] == nil and coop.hero_ids[2] == nil and coop.gold[1] == 200 and coop.gold[2] == 200,
        "6r: Iron mode with locked_hero=true initializes cleanly with 0 heroes and 200/200 gold")
end

-- =========================================================================
-- 7. End-to-end hooks_gui_actions integration (local feedback + gray-button click)
-- =========================================================================
do
    coop_draw.reset_visuals()
    sim_clock = sim_clock + 5.0
    sent_pkts = {}
    toasts = {}

    Power1Button = { fire = function() end, on_click = function() end }
    Power2Button = { fire = function() end, on_click = function() end }
    Power3Button = { fire = function() end, on_click = function() end }
    HeroUltimateButton = { fire = function() end, on_click = function() end }
    HeroPortrait = { initialize = function() end, on_click = function() end }
    PickView = {
        rally_tower = function() end,
        rally_hero = function() end,
        rally_reinforcement = function() end,
        on_down = function() end,
    }
    TowerMenuButton = {
        update = function() end,
        on_click = function() end,
    }
    NextWaveButton = { on_click = function() end }
    WaveFlag = { on_click = function() end }
    GUI_MODE_IDLE = "IDLE"
    GUI_MODE_SELECT_POINT = "SELECT_POINT"
    GUI_MODE_SWAP_TOWER = "SWAP_TOWER"

    local p2_hero = {
        id = 901,
        pos = { x = 200, y = 240 },
        nav_rally = { pos = { x = 200, y = 240 }, center = { x = 200, y = 240 }, requires_node_nearby = false },
        nav_grid = { valid_terrains = 1, valid_terrains_dest = 1, ignore_waypoints = true },
        _mp_owner = 2,
    }
    local p2_holder = { id = 902, pos = { x = 420, y = 300 }, tower = { type = "holder" } }
    local mock_gui = {
        mode = GUI_MODE_IDLE,
        selected_entity = p2_hero,
        game = { store = { level_idx = 101, player_gold = 100, entities = { [901] = p2_hero, [902] = p2_holder } } },
        u2g = function(_, pt) return pt.x, pt.y end,
        g2u = function(_, pt) return pt.x, pt.y end,
        set_mode = function() end,
        show_point_confirm = function() end,
        show_rally_flag = function() end,
        hide_rally_range = function() end,
        show_invalid_point_cross = function() end,
        deselect_entity = function() end,
        c_swap_tower = function() end,
        keypressed = function() end,
    }

    local submitted = {}
    local wrapped_tags = {}
    local mock_hooks = {
        boot = fake_boot,
        coop = coop,
        lockstep = lockstep,
        overlay = fake_overlay,
        orig_pairs = pairs,
        local_entity_depth = 0,
        is_mp_active = function() return true end,
        is_sync_active = function() return true end,
        submit_command = function(_, cmd)
            submitted[#submitted + 1] = cmd
            return true
        end,
        wrap_once = function(tbl, key, tag, builder)
            local rk = tostring(tbl) .. ":" .. tostring(tag) .. ":" .. tostring(key)
            if wrapped_tags[rk] then return false end
            wrapped_tags[rk] = true
            tbl[key] = builder(tbl[key])
            return true
        end,
    }

    coop.active = true
    coop.local_pid = 2
    coop.econ_mode = "independent"
    coop.tower_mode = "owned"
    coop.gold = { [1] = 300, [2] = 100 }
    lockstep.active = true
    lockstep.phase = "RUNNING"

    hooks_gui_actions.install(mock_hooks, mock_gui)

    -- 7a. PickView:rally_hero submits HERO_RALLY and pushes local "move" feedback pulse
    PickView:rally_hero(350, 280)
    local pulses_a = coop_draw.get_active_pulses(sim_clock)
    check(#submitted == 1 and submitted[1].op == "HERO_RALLY" and #pulses_a == 1 and pulses_a[1].category == "local" and pulses_a[1].kind == "move",
        "7a: PickView:rally_hero triggers immediate local 'move' confirmation ring")

    -- 7b. Power2Button:fire submits POWER_FIRE and pushes local "cast" feedback pulse
    Power2Button:fire(510, 320)
    local pulses_b = coop_draw.get_active_pulses(sim_clock)
    check(#submitted == 2 and submitted[2].op == "POWER_FIRE" and #pulses_b == 2 and pulses_b[2].kind == "cast",
        "7b: Power2Button:fire triggers immediate local 'cast' confirmation ring")

    -- 7c. Clicking disabled unaffordable TowerMenuButton triggers GOLD_REQ over VOICE l=-1
    sent_pkts = {}
    local gray_btn = {
        parent = { tweening = false },
        click_disabled = true,
        entity = p2_holder,
        item = { action = "tw_upgrade", action_arg = "tower_arcane_wizard" },
    }
    TowerMenuButton.on_click(gray_btn)
    check(#sent_pkts == 1 and sent_pkts[1].t == "VOICE" and sent_pkts[1].l == -1,
        "7c: clicking gray TowerMenuButton sends GOLD_REQ through VOICE l=-1")
    check(#submitted == 2, "7d: gray button click did NOT enqueue an illegal TW_UPGRADE command")
end

print(string.format("P1_COOP_AND_MODES_VERIFIER: %d PASS, %d FAIL", pass_cnt, fail_cnt))
if fail_cnt > 0 then error("suite failed: " .. tostring(fail_cnt) .. " failures") end
