-- KR-MP 2P Co-op Gameplay Layer (M1)
-- Manages: Dual-hero ownership, independent/shared gold ledger, red/blue tower ownership,
-- independent reinforcements cooldowns, gold transfer, map pings, and world-space overlays.
local signal = require("hump.signal")
local E = require("entity_db")
local km = require("klua.macros")
local fonts = require("kr_mp.fonts")
local proto = require("kr_mp.proto")
local catalog = require("kr_mp.catalog")
local loadout = require("kr_mp.coop_loadout")
local hero_skills = require("kr_mp.hero_skills")
local stage_flow = require("kr_mp.stage_flow")
local coop_draw = require("kr_mp.coop_draw")
local coop_snapshot = require("kr_mp.coop_snapshot")

local coop = {
    boot = nil,
    lockstep = nil,
    overlay = nil,

    active = false,
    local_pid = 1,
    cfg = nil,
    slot_snapshot = nil,

    econ_mode = "independent", -- "independent" | "shared"
    tower_mode = "owned",      -- "owned" | "open"
    cataclysm = loadout.DEFAULT_CATACLYSM,
    reinforcements = { [1] = loadout.DEFAULT_REINF, [2] = loadout.DEFAULT_REINF },
    max_tech = true,
    local_ult_slot = nil,
    _active_power_actor = nil,
    _active_g4_branch = nil,
    _active_g5_branch = nil,

    gold = { [1] = 0, [2] = 0 },
    shared_gold = 0,
    gold_split_parity = 0,

    hero_ids = { [1] = nil, [2] = nil },
    reinf_ready_tick = { [1] = 0, [2] = 0 },
    shared_power_ready_tick = {},
    hero_ult_ready_tick = {},

    pings = {}, -- { { wx, wy, pid, start_ts, end_ts }, ... }
    signal_registered = false,
    _pending_tower_ops = nil,
    show_tower_marks = true, -- Local-only visual toggle for 1P/2P pedestal arc & mini badge
}

-- Curated Alliance + Genesis FL 8.2.0 dual-hero roster for quick cycling
coop.HERO_ROSTER = {
    { idx = 53, name = "Vesper",    tpl = "hero_vesper" },
    { idx = 54, name = "Raelyn",    tpl = "hero_raelyn" },
    { idx = 55, name = "Nyru",      tpl = "hero_muyrn" },
    { idx = 61, name = "Lumenir",   tpl = "hero_lumenir" },
    { idx = 63, name = "Kosmyr",    tpl = "hero_dragon_gem" },
    { idx = 65, name = "Bonehart",  tpl = "hero_dragon_bone" },
    { idx = 70, name = "Wukong",    tpl = "hero_wukong" },
    { idx = 84, name = "Eiskalt",   tpl = "hero_eiskalt" },
    { idx = 85, name = "Dianyun",   tpl = "hero_dianyun" },
    { idx = 91, name = "Gerald G6", tpl = "hero_gerald_g6" },
    { idx = 92, name = "Zefira",    tpl = "hero_zefira" },
    { idx = 98, name = "Ashbite",   tpl = "hero_ashbite" },
    { idx = 99, name = "Drakkan",   tpl = "hero_drakkan" },
}

coop.LEVEL_PRESETS = {
    { idx = 251, label = "KR6-251 Linirea Castle" },
    { idx = 101, label = "KR5-101 Sea of Trees 1" },
    { idx = 150, label = "KR4-150 Vez'nan's Tower" },
    { idx = 1,   label = "KR3-01 Elven Woods 1" },
}

local deep_copy = proto.deep_copy

function coop:init(boot, lockstep, overlay)
    self.boot = boot
    self.lockstep = lockstep
    self.overlay = overlay

    if not self.signal_registered then
        self.signal_registered = true
        signal.register("tower-upgraded", function(ne, e)
            if self.active and ne and e then
                local owner = e._mp_owner or (e.tower and e.tower._mp_actor)
                if owner then
                    ne._mp_owner = owner
                end
            end
        end)
        -- Keep deterministic Co-op power cooldown ticks aligned with FL 8.2.0's early-wave & skill cooldown reductions
        signal.register("early-wave-called", function(_group, _reward, remaining_time)
            if self.active and type(remaining_time) == "number" and remaining_time > 1 then
                local dt_ticks = math.floor(remaining_time / (TICK_LENGTH or (1 / 60)) + 0.5)
                for p = 1, 2 do
                    self.reinf_ready_tick[p] = math.max(0, (self.reinf_ready_tick[p] or 0) - dt_ticks)
                end
                for k, v in pairs(self.shared_power_ready_tick) do
                    self.shared_power_ready_tick[k] = math.max(0, (v or 0) - dt_ticks)
                end
                for k, v in pairs(self.hero_ult_ready_tick) do
                    self.hero_ult_ready_tick[k] = math.max(0, (v or 0) - dt_ticks)
                end
            end
        end)
        signal.register("reduce-user-power-cooldown", function(power_idx, amount)
            if self.active and power_idx ~= nil and type(amount) == "number" and amount > 0 then
                local dt_ticks = math.floor(amount / (TICK_LENGTH or (1 / 60)) + 0.5)
                local info = self:get_power_slot_info(power_idx)
                if info and info.kind == "reinforcement" then
                    for p = 1, 2 do
                        self.reinf_ready_tick[p] = math.max(0, (self.reinf_ready_tick[p] or 0) - dt_ticks)
                    end
                elseif info and info.kind == "hero_ult" then
                    self.hero_ult_ready_tick[power_idx] = math.max(0, (self.hero_ult_ready_tick[power_idx] or 0) - dt_ticks)
                else
                    self.shared_power_ready_tick[power_idx] = math.max(0, (self.shared_power_ready_tick[power_idx] or 0) - dt_ticks)
                end
            end
        end)
        -- Scheme B: automatically scale KR2..5 non-ultimate hero skills at Hero Lv.4 (Lv.2) and Lv.7 (Lv.3)
        signal.register("hero-level-increased", function(hero)
            if self.active and hero and game and game.store then
                loadout.upgrade_hero_skills_for_level(hero, game.store, self)
            end
        end)
        -- Post-match Victory / Defeat seamless stage chaining
        signal.register("game-victory", function(st)
            if self.active then
                stage_flow:on_outcome("victory", st)
            end
        end)
        signal.register("game-defeat", function(st)
            if self.active then
                stage_flow:on_outcome("defeat", st)
            end
        end)
    end
end

function coop:log(fmt, ...)
    if self.boot and self.boot.log then
        self.boot:log("[COOP] " .. fmt, ...)
    end
end

function coop:is_active()
    return self.active
end

function coop:is_slot_override_bypassed()
    return self._bypass_slot_override == true
end

function coop:with_slot_bypass(fn)
    local prev = self._bypass_slot_override
    self._bypass_slot_override = true
    local ok, r1, r2 = pcall(fn)
    self._bypass_slot_override = prev
    if not ok then error(r1) end
    return r1, r2
end

function coop:get_active_power_actor()
    return self._active_power_actor or self.local_pid or 1
end

function coop:get_active_g4_branch()
    return self._active_g4_branch
end

function coop:get_active_g5_branch()
    return self._active_g5_branch
end

function coop:with_power_context(actor_pid, fn)
    local prev_actor = self._active_power_actor
    local prev_g4 = self._active_g4_branch
    local prev_g5 = self._active_g5_branch
    self._active_power_actor = actor_pid
    local spec = self:get_player_reinf_spec(actor_pid)
    self._active_g4_branch = (spec and spec.gen == 4 and spec.branch) or nil
    self._active_g5_branch = (spec and spec.gen == 5 and spec.branch) or nil
    local ok, res = pcall(fn)
    self._active_power_actor = prev_actor
    self._active_g4_branch = prev_g4
    self._active_g5_branch = prev_g5
    return ok, res
end

function coop:with_g5_branch(branch, fn)
    local prev = self._active_g5_branch
    self._active_g5_branch = branch
    local ok, res = pcall(fn)
    self._active_g5_branch = prev
    return ok, res
end

function coop:get_tick_reserved_gold(pid)
    local res = self._tick_reserved_gold
    if not res then return 0 end
    if self.econ_mode == "shared" then
        return (res[1] or 0) + (res[2] or 0)
    end
    return res[pid] or 0
end

function coop:get_slot_override()
    if self.active and self.slot_snapshot and not self._bypass_slot_override then
        return deep_copy(self.slot_snapshot)
    end
    return nil
end

function coop:ensure_valid_disk_slot()
    return coop_snapshot.ensure_valid_disk_slot(self)
end

function coop:build_host_slot_snapshot(heroes, towers, room_loadout)
    return coop_snapshot.build_host_slot_snapshot(self, heroes, towers, room_loadout)
end

function coop:prepare_match(local_pid, cfg, reconnect_data)
    self.active = true
    self.local_pid = local_pid
    self.cfg = deep_copy(cfg)
    self.slot_snapshot = deep_copy(cfg.slot_snapshot)
    -- Defensively sanitize hero indexes even if received from an older client or stale config
    if self.slot_snapshot and self.slot_snapshot.liuhui_hero and type(self.slot_snapshot.liuhui_hero.herolist) == "table" then
        local hl = self.slot_snapshot.liuhui_hero.herolist
        hl[1] = catalog.sanitize_hero_idx(hl[1], catalog.DEFAULT_HERO_1 or 53)
        hl[2] = catalog.sanitize_hero_idx(hl[2], catalog.DEFAULT_HERO_2 or 54)
        self.slot_snapshot.liuhui_hero.rallylist = { hl[1], hl[2], hl[1], hl[2] }
        loadout.ensure_hero_silent_runtime(true, hl)
    else
        loadout.ensure_hero_silent_runtime(true, nil)
    end
    self.econ_mode = cfg.econ_mode or "independent"
    self.tower_mode = cfg.tower_mode or "owned"
    self.cataclysm = loadout.normalize_cataclysm(cfg.cataclysm)
    self.reinforcements = {
        [1] = loadout.normalize_reinf(cfg.reinforcements and cfg.reinforcements[1]),
        [2] = loadout.normalize_reinf(cfg.reinforcements and cfg.reinforcements[2]),
    }
    self.max_tech = (cfg.max_tech ~= false)
    self.local_ult_slot = nil
    self._active_power_actor = nil
    self._active_g4_branch = nil
    self._active_g5_branch = nil
    self.gold = { [1] = 0, [2] = 0 }
    self.shared_gold = 0
    self.gold_split_parity = 0
    self.hero_ids = { [1] = nil, [2] = nil }
    self.reinf_ready_tick = { [1] = 0, [2] = 0 }
    self.shared_power_ready_tick = {}
    self.hero_ult_ready_tick = {}
    self.pings = {}
    coop_draw.reset_visuals()
    stage_flow:reset()
    local ok_sdb, S_db = pcall(require, "sound_db")
    if ok_sdb and S_db and S_db.stop_all then
        pcall(S_db.stop_all, S_db)
        if S_db.resume then pcall(S_db.resume, S_db) end
    end

    if self.lockstep then
        if reconnect_data then
            self.lockstep:begin_reconnect(local_pid, cfg, reconnect_data)
        else
            self.lockstep:begin_loading(local_pid, cfg)
        end
    end

    -- Ensure a real disk save slot is active BEFORE director loads 'game' (bypasses Co-op override so
    -- Android 2P phones without Slot 1 never end up with active_slot_idx pointing at a missing file!).
    self:ensure_valid_disk_slot()
    local storage = require("storage")
    -- Clear direct storage.slot cache so hero_enhance_mod always reads the synced Co-op slot_snapshot
    storage.slot = nil
    local compat = require("kr_mp.hooks_sim_compat")
    local h_ref = self.hooks or (self.boot and self.boot.hooks)
    if compat and compat.enforce_canonical_60hz then
        compat.enforce_canonical_60hz(h_ref, nil)
    end
    if compat and compat.guard_hero_enhance_mod then
        compat.guard_hero_enhance_mod(h_ref)
    end
    if compat and compat.install_wave_editor_guard then
        compat.install_wave_editor_guard(h_ref)
    end
    local ok_hem, hem = pcall(require, "hero_enhance_mod")
    if ok_hem and hem and hem.set_enabled and hem.is_enabled then
        pcall(hem.set_enabled, hem, false)
    end

    if screen_map == nil then
        screen_map = { user_data = deep_copy(self.slot_snapshot), reinforcement_skins = 0 }
    else
        screen_map.user_data = deep_copy(self.slot_snapshot)
        screen_map.reinforcement_skins = 0
    end

    -- Synchronize FL 8.2.0 global difficulty multipliers identically on both clients
    -- (prevents DESYNC if either player tweaked Impossible HP rate or debug speed factor in single-player!)
    local ok_gs, GS = pcall(require, "game_settings")
    if ok_gs and GS then
        local imp_rate = (self.slot_snapshot and self.slot_snapshot.liuhui and tonumber(self.slot_snapshot.liuhui.impossiblerate)) or 1.5
        if GS.difficulty_enemy_hp_max_factor then
            GS.difficulty_enemy_hp_max_factor[1] = 0.8
            GS.difficulty_enemy_hp_max_factor[2] = 1
            GS.difficulty_enemy_hp_max_factor[3] = 1.2
            GS.difficulty_enemy_hp_max_factor[4] = imp_rate
        end
        if GS.difficulty_enemy_speed_factor then
            GS.difficulty_enemy_speed_factor[1] = 1
            GS.difficulty_enemy_speed_factor[2] = 1
            GS.difficulty_enemy_speed_factor[3] = 1
            GS.difficulty_enemy_speed_factor[4] = 1.1
        end
        loadout.apply_coop_xp_boost(GS)
    end

    if main and main.handler then
        local lvl_idx = cfg.level_idx or 101
        local lm = math.floor(tonumber(cfg.level_mode) or 1)
        if lm < 1 or lm > 3 then lm = 1 end
        if catalog.can_probe_modes() then lm = catalog.sanitize_level_mode(lvl_idx, lm) end
        self.cfg.level_mode = lm
        self:log("Scheduling synced Co-op level=%d mode=%d diff=%d econ=%s tower=%s heroes=(%s,%s)",
            lvl_idx, lm, cfg.level_difficulty or 2,
            self.econ_mode, self.tower_mode,
            tostring(cfg.heroes and cfg.heroes[1]), tostring(cfg.heroes and cfg.heroes[2]))
        self._pending_launch_args = {
            level_idx = lvl_idx,
            level_mode = lm,
            level_difficulty = cfg.level_difficulty or 2,
        }
        self:try_launch_pending()
    end
end

-- Wait until director has finished any in-flight screen load or previous 'game' unload
-- before queueing 'game', avoiding both image_db thread races and FL's singleton game.store=nil crash!
function coop:try_launch_pending()
    if not self._pending_launch_args or not main or not main.handler then return end
    local h = main.handler
    if h.queue_unload_item ~= nil or h.queued_item ~= nil or h.next_item_name ~= nil then
        return
    end
    if h.active_item == nil or h.active_item.is_transition then
        return
    end
    -- CRITICAL: FL's director shares a single 'game' table singleton. Queueing 'game' while active_item is
    -- already 'game' causes async unload_item(old game) to wipe game.store=nil BEFORE queued game:init() runs!
    -- Bounce cleanly through 'slots' first so the old match unloads completely before loading the new/reconnected match.
    if h.active_item == game or h.active_item.item_name == "game" then
        self:log("Active item is still 'game'; bouncing through 'slots' to unload cleanly before launching level=%d",
            self._pending_launch_args.level_idx or 101)
        h.next_item_name = "slots"
        h.next_item_args = {}
        return
    end
    local args = self._pending_launch_args
    self._pending_launch_args = nil
    self:log("Launching synced Co-op level=%d (director ready, active=%s)",
        args.level_idx or 101, tostring(h.active_item.item_name))
    h.next_item_name = "game"
    h.next_item_args = args
end

function coop:leave_match()
    self._pending_launch_args = nil
    -- End lockstep & freeze match diagnostics BEFORE clearing coop.active / cfg / hero_ids
    -- so capture_runtime_snapshot() captures live hero states & outcome cleanly.
    if self.lockstep then
        self.lockstep:reset()
    end
    stage_flow:reset()
    self.active = false
    self.cfg = nil
    self.slot_snapshot = nil
    self.pings = {}
    coop_draw.reset_visuals()
    self.local_ult_slot = nil
    self._active_power_actor = nil
    self._active_g4_branch = nil
    self._active_g5_branch = nil
    local ok_gs, GS = pcall(require, "game_settings")
    if ok_gs and GS then
        loadout.restore_coop_xp_boost(GS)
    end
    loadout.ensure_hero_silent_runtime(false)
    if game and game.store then
        game.store.paused = false
    end
    if game and game.game_gui and game.game_gui.pauseview then
        game.game_gui.pauseview.hidden = true
    end
    -- Always leave the Co-op battle (or any stray ending/map screen) cleanly back to 'slots' so players
    -- are never stranded inside a ghost battle or single-player screen after leaving/disconnecting.
    if main and main.handler and main.handler.active_item then
        local ai = main.handler.active_item
        local nm = ai.item_name
        if (ai == game or (nm ~= "slots" and nm ~= "splash" and not ai.is_transition))
            and main.handler.next_item_name == nil then
            main.handler.next_item_name = "slots"
            main.handler.next_item_args = {}
        end
    end
    -- Restore real local slot onto screen_map.user_data so temporary co-op snapshot never leaks to single-player map
    local ok_st, storage = pcall(require, "storage")
    if ok_st and storage and storage.load_slot then
        local ok_ld, local_slot = pcall(storage.load_slot, storage, nil, true)
        if ok_ld and type(local_slot) == "table" and screen_map then
            screen_map.user_data = local_slot
        end
    end
end

function coop:on_before_sim_init(store)
    if not self.active or not self.cfg then return end
    local prng = require("kr_mp.prng")
    prng:seed_sim(self.cfg.seed or 123456)
    self.hero_ids = { [1] = nil, [2] = nil }
    self.reinf_ready_tick = { [1] = 0, [2] = 0 }
    self.shared_power_ready_tick = {}
    self.hero_ult_ready_tick = {}
    self.pings = {}
    coop_draw.reset_visuals()
    self.gold_split_parity = 0
end

local function is_durax_clone(e)
    return e ~= nil and (e.clone == true or type(e.clone) == "table" or e.template_name == "hero_durax_clone")
end

local function is_stage_hero(e)
    return e ~= nil and e.hero ~= nil and e.hero.stage_hero == true
end

function coop:on_after_sim_init(store)
    if not self.active or not self.cfg then return end

    -- 1. Initialize deterministic gold balances
    local init_g = math.floor((store.player_gold or 300) + 0.5)
    if self.econ_mode == "independent" then
        self.gold[1] = math.ceil(init_g / 2)
        self.gold[2] = math.floor(init_g / 2)
        self.shared_gold = init_g
    else
        self.shared_gold = init_g
        self.gold[1] = init_g
        self.gold[2] = init_g
    end

    -- 2. Discover player heroes (Hero 1 -> P1, Hero 2 -> P2), skipping stage companion heroes (e.g. Captain/Blackburn)
    -- Prefer explicit main1_hero / main_hero references when present; fallback to ascending ID order.
    local function is_player_hero_candidate(e)
        return e and e.hero and e.id and not e._kr_mp_local and not is_stage_hero(e) and not is_durax_clone(e)
    end
    if is_player_hero_candidate(store.main1_hero) then
        self.hero_ids[1] = store.main1_hero.id
        store.main1_hero._mp_owner = 1
        if is_player_hero_candidate(store.main_hero) and store.main_hero.id ~= self.hero_ids[1] then
            self.hero_ids[2] = store.main_hero.id
            store.main_hero._mp_owner = 2
        end
    end
    local heroes = {}
    local seen_ids = {}
    for _, e in pairs(store.entities) do
        if is_player_hero_candidate(e) and not seen_ids[e.id] then
            seen_ids[e.id] = true
            heroes[#heroes + 1] = e
        end
    end
    for _, e in ipairs(store.pending_inserts or {}) do
        if is_player_hero_candidate(e) and not seen_ids[e.id] then
            seen_ids[e.id] = true
            heroes[#heroes + 1] = e
        end
    end
    table.sort(heroes, function(a, b) return a.id < b.id end)
    for i = 1, #heroes do
        local h = heroes[i]
        if h.id ~= self.hero_ids[1] and h.id ~= self.hero_ids[2] then
            if not self.hero_ids[1] then
                self.hero_ids[1] = h.id
                h._mp_owner = 1
            elseif not self.hero_ids[2] then
                self.hero_ids[2] = h.id
                h._mp_owner = 2
            end
        end
    end
    for i = 1, #heroes do
        local h = heroes[i]
        if (h._mp_owner == 1 or h._mp_owner == 2) and not h._mp_skills_applied then
            local applied = hero_skills.apply_to_hero_entity(h, h._mp_owner, self.cfg.hero_skills, self.cfg.heroes and self.cfg.heroes[h._mp_owner])
            if applied and store.entities[h.id] == h and h.hero.fn_level_up then
                pcall(h.hero.fn_level_up, h, store, true)
            end
        end
    end

    -- Sync local display gold immediately
    store.player_gold = self:get_local_display_gold()

    -- Hold simulation paused at tick 0 until BOTH peers complete LOAD_DONE -> BEGIN_SIM
    store.paused = true

    self:log("Co-op sim ready: init_gold=%d (P1=%d P2=%d) heroes=(P1:%s, P2:%s)",
        init_g, self.gold[1], self.gold[2], tostring(self.hero_ids[1]), tostring(self.hero_ids[2]))
end

function coop:on_game_gui_ready(game_gui)
    if not self.active or not game_gui then return end
    loadout.configure_local_power_bar(self, game_gui)
end

function coop:get_player_reinf_spec(pid)
    return loadout.get_player_reinf_spec(self.reinforcements, pid or self.local_pid or 1)
end

function coop:on_game_ready()
    if not self.active then return end
    if self.lockstep then
        self.lockstep:on_local_loaded()
    end
end

local function resolve_player_hero_seat(self, e, st)
    if not e or not e.hero or not e.id or e._kr_mp_local then return nil end
    if is_durax_clone(e) or is_stage_hero(e) then return nil end
    if e._mp_owner == 1 or e._mp_owner == 2 then return e._mp_owner end
    if self.hero_ids[1] == e.id then return 1 end
    if self.hero_ids[2] == e.id then return 2 end
    if st and st.main1_hero == e and not self.hero_ids[1] then return 1 end
    if st and st.main_hero == e and st.main1_hero and st.main1_hero ~= e and not self.hero_ids[2] then return 2 end
    if st and type(st.hero_team) == "table" then
        if st.hero_team[1] == e and not self.hero_ids[1] then return 1 end
        if st.hero_team[2] == e and not self.hero_ids[2] then return 2 end
    end
    if not self.hero_ids[1] then return 1 end
    if self.hero_ids[1] ~= e.id and not self.hero_ids[2] then return 2 end
    return nil
end

local function assign_durax_clone_owner(self, e, st)
    if e and (e._mp_owner == 1 or e._mp_owner == 2) then
        return e._mp_owner
    end
    st = st or (game and game.store)
    local dom = st and st._dominant_entity
    if dom and (dom._mp_owner == 1 or dom._mp_owner == 2) then
        e._mp_owner = dom._mp_owner
        return dom._mp_owner
    end
    local best_pid, best_d2 = nil, nil
    for pid = 1, 2 do
        local hid = self.hero_ids[pid]
        local he = hid and st and st.entities and st.entities[hid]
        if he and he.template_name == "hero_durax" then
            if e and e.pos and he.pos then
                local dx = (e.pos.x or 0) - (he.pos.x or 0)
                local dy = (e.pos.y or 0) - (he.pos.y or 0)
                local d2 = dx * dx + dy * dy
                if best_d2 == nil or d2 < best_d2 then
                    best_d2, best_pid = d2, pid
                end
            elseif not best_pid then
                best_pid = pid
            end
        end
    end
    if best_pid then
        e._mp_owner = best_pid
    end
    return best_pid
end

-- Apply per-seat custom hero skills BEFORE orig_insert runs scripts.hero_*.insert -> fn_level_up(this, store, true).
-- Critical for Tick-1 / delayed-spawn heroes (LU.insert_double_hero in sys.level:on_update), KR1 xp_level_steps,
-- and same-hero 2P divergent builds, so cancelled skills never initialize or resurrect on Hero Lv.4 / Lv.7!
function coop:on_before_entity_inserted(e, st)
    if not self.active or not self.cfg or not e or not e.hero or not e.id or e._kr_mp_local then return end
    if is_durax_clone(e) then
        local pid = assign_durax_clone_owner(self, e, st)
        if pid then
            hero_skills.apply_to_hero_entity(e, pid, self.cfg.hero_skills, self.cfg.heroes and self.cfg.heroes[pid])
        end
        return
    end
    local pid = resolve_player_hero_seat(self, e, st)
    if not pid then return end
    e._mp_owner = pid
    local applied = hero_skills.apply_to_hero_entity(e, pid, self.cfg.hero_skills, self.cfg.heroes and self.cfg.heroes[pid])
    if applied and self.boot and self.boot.diagnostics and self.boot.diagnostics.add_breadcrumb then
        self.boot.diagnostics:add_breadcrumb("skill",
            string.format("pre_insert P%d %s skills_applied", pid, tostring(e.template_name)),
            (st and st.tick) or 0)
    end
end

function coop:on_entity_inserted(e, st)
    if not self.active or not e or not e.hero or not e.id or e._kr_mp_local then return end
    st = st or (game and game.store)
    -- Durax clones & temporary summoned hero copies inherit owner from their original hero rather than taking P1/P2 seat
    if is_durax_clone(e) then
        assign_durax_clone_owner(self, e, st)
        return
    end
    -- Stage companion heroes (e.g. Captain hero_steam_frigate, Blackburn, Dwarf, Vampiress, Alleria) are shared by both players
    if is_stage_hero(e) then return end

    local pid = resolve_player_hero_seat(self, e, st)
    if not pid then return end
    if self.hero_ids[pid] ~= e.id then
        self.hero_ids[pid] = e.id
        e._mp_owner = pid
        self:log("Registered P%d Hero: id=%d tpl=%s", pid, e.id, tostring(e.template_name))
        if self.boot and self.boot.diagnostics and self.boot.diagnostics.add_breadcrumb then
            self.boot.diagnostics:add_breadcrumb("hero",
                string.format("spawn P%d #%d %s lv=%d", pid, e.id, tostring(e.template_name), tonumber(e.hero.level) or 0),
                (st and st.tick) or 0)
        end
    else
        e._mp_owner = pid
    end
    if self.cfg then
        hero_skills.apply_post_insert(e, pid, self.cfg.hero_skills, self.cfg.heroes and self.cfg.heroes[pid])
    end
end

-- === Economy Ledger Helpers ===

function coop:get_player_gold(pid)
    if self.econ_mode == "shared" then
        return self.shared_gold
    end
    return self.gold[pid] or 0
end

function coop:get_canonical_gold()
    if self.econ_mode == "shared" then
        return self.shared_gold
    end
    return (self.gold[1] or 0) + (self.gold[2] or 0)
end

function coop:get_local_display_gold()
    return self:get_player_gold(self.local_pid)
end

function coop:can_afford(pid, amount)
    return self:get_player_gold(pid) >= (amount or 0)
end

function coop:spend_gold(pid, amount)
    amount = math.floor((amount or 0) + 0.5)
    if amount <= 0 then return true end
    if self.econ_mode == "shared" then
        self.shared_gold = math.max(0, self.shared_gold - amount)
        self.gold[1] = self.shared_gold
        self.gold[2] = self.shared_gold
    else
        self.gold[pid] = math.max(0, (self.gold[pid] or 0) - amount)
    end
    return true
end

function coop:spend_shared_loss(amount)
    amount = math.floor((amount or 0) + 0.5)
    if amount <= 0 then return end
    if self.econ_mode == "shared" then
        self.shared_gold = math.max(0, self.shared_gold - amount)
        self.gold[1], self.gold[2] = self.shared_gold, self.shared_gold
        return
    end
    local g1, g2 = self.gold[1] or 0, self.gold[2] or 0
    if g1 + g2 <= amount then
        self.gold[1], self.gold[2] = 0, 0
        return
    end
    local s1 = math.floor(amount / 2)
    local s2 = amount - s1
    local d1, d2 = math.min(g1, s1), math.min(g2, s2)
    local left = amount - (d1 + d2)
    if left > 0 then
        local add1 = math.min(g1 - d1, left)
        d1, left = d1 + add1, left - add1
        if left > 0 then
            d2 = d2 + math.min(g2 - d2, left)
        end
    end
    self.gold[1], self.gold[2] = g1 - d1, g2 - d2
end

function coop:add_player_gold(pid, amount)
    amount = math.floor((amount or 0) + 0.5)
    if amount <= 0 then return end
    if self.econ_mode == "shared" then
        self.shared_gold = self.shared_gold + amount
        self.gold[1] = self.shared_gold
        self.gold[2] = self.shared_gold
    else
        self.gold[pid] = (self.gold[pid] or 0) + amount
    end
end

function coop:add_shared_income(amount)
    amount = math.floor((amount or 0) + 0.5)
    if amount <= 0 then return end
    if self.econ_mode == "shared" then
        self.shared_gold = self.shared_gold + amount
        self.gold[1] = self.shared_gold
        self.gold[2] = self.shared_gold
    else
        local half = math.floor(amount / 2)
        local rem = amount - half * 2
        local p1_add = half
        local p2_add = half
        if rem > 0 then
            if self.gold_split_parity == 0 then
                p1_add = p1_add + 1
                self.gold_split_parity = 1
            else
                p2_add = p2_add + 1
                self.gold_split_parity = 0
            end
        end
        self.gold[1] = (self.gold[1] or 0) + p1_add
        self.gold[2] = (self.gold[2] or 0) + p2_add
    end
end

function coop:transfer_gold(from_pid, amount)
    if self.econ_mode ~= "independent" then return 0 end
    local to_pid = (from_pid == 1) and 2 or 1
    local avail = self.gold[from_pid] or 0
    local actual = math.min(avail, math.max(0, math.floor(amount or 0)))
    if actual > 0 then
        self.gold[from_pid] = avail - actual
        self.gold[to_pid] = (self.gold[to_pid] or 0) + actual
        local catching = self.lockstep and self.lockstep:is_catching_up()
        if self.overlay and not catching then
            self.overlay:show_toast(string.format("%dP 向 %dP 转账了 %d 金币！", from_pid, to_pid, actual), 3.0)
        end
    end
    return actual
end

-- === Ownership & Permission Checks ===

function coop:get_upgrade_price(e, upgrade_to)
    if not e or not upgrade_to then return 0 end
    local ne = E:get_template(upgrade_to)
    if not ne or not ne.tower then return 0 end
    local price = ne.tower.price or 0
    if ne.tower.type == "build_animation" and ne.build_name then
        local bt = E:get_template(ne.build_name)
        price = (bt and bt.tower and bt.tower.price) or 0
    elseif e.tower and e.tower.type == "build_animation" then
        price = 0
    elseif e.tower_holder and (e.tower_holder.unblock_price or 0) > 0 then
        price = e.tower_holder.unblock_price
    end
    if e.tower and e.tower.upgrade_price_multiplier then
        price = math.ceil(price * e.tower.upgrade_price_multiplier)
        price = math.floor(price / 10) * 10
    end
    return price
end

function coop:can_control_tower(pid, e, action_kind)
    if not self.active or not e then return true end
    -- Unowned holders can always be built on by either player
    if not e._mp_owner then return true end
    if self.tower_mode == "open" then return true end
    return e._mp_owner == pid
end

function coop:can_control_hero(pid, hero_entity)
    if not self.active or not hero_entity then return true end
    if is_stage_hero(hero_entity) then
        return true
    end
    if hero_entity._mp_owner then
        return hero_entity._mp_owner == pid
    end
    if is_durax_clone(hero_entity) then
        local st = game and game.store
        for p = 1, 2 do
            local hid = self.hero_ids[p]
            local he = hid and st and st.entities and st.entities[hid]
            if he and he.template_name == "hero_durax" then
                return p == pid
            end
        end
        return true
    end
    if hero_entity.id == self.hero_ids[1] then
        return pid == 1
    end
    if hero_entity.id == self.hero_ids[2] then
        return pid == 2
    end
    -- Any additional unowned companion hero (e.g. scripted stage ally) is shared by both players
    return true
end

-- Delegated to coop_loadout.lua so power-slot inference stays alongside power-bar layout.
function coop:get_power_slot_info(power_idx)
    return loadout.get_power_slot_info(self, E, power_idx)
end

function coop:can_use_power(pid, power_idx)
    if not self.active then return true end
    local cur_tick = (game and game.store and game.store.tick) or 0
    local info = self:get_power_slot_info(power_idx)
    if info.kind == "hero_ult" then
        if pid ~= info.owner then
            return false, info.owner, "hero_ult"
        end
        if not hero_skills.is_hero_ultimate_enabled(self, info.owner) then
            return false, info.owner, "ult_disabled"
        end
        local ready = self.hero_ult_ready_tick[power_idx] or 0
        if cur_tick < ready then
            return false, info.owner, "cooldown"
        end
        return true, info.owner, "hero_ult"
    elseif info.kind == "reinforcement" then
        -- Independent reinforcements: per-player deterministic tick cooldown
        if cur_tick < (self.reinf_ready_tick[pid] or 0) then
            return false, pid, "cooldown"
        end
        return true, pid, "reinforcement"
    elseif info.kind == "shared_spell" then
        -- Slot 1 Cataclysm is exclusively controlled by 1P Host!
        if power_idx == 1 and pid ~= 1 then
            return false, 1, "host_cataclysm"
        end
        local ready = self.shared_power_ready_tick[power_idx] or 0
        if cur_tick < ready then
            return false, nil, "cooldown"
        end
        return true, 1, "shared_spell"
    end
    return true, nil, info.kind
end

function coop:on_power_fired(pid, power_idx, btn_or_cd)
    if not self.active then return end
    local info = self:get_power_slot_info(power_idx)
    local cd_sec = (type(btn_or_cd) == "number" and btn_or_cd)
        or (type(btn_or_cd) == "table" and tonumber(btn_or_cd.cooldown_time))
        or 15
    local cd_ticks = math.max(1, math.floor(cd_sec / (TICK_LENGTH or (1 / 60)) + 0.5))
    local cur_tick = (game and game.store and game.store.tick) or 0
    if info.kind == "reinforcement" then
        self.reinf_ready_tick[pid] = cur_tick + cd_ticks
    elseif info.kind == "hero_ult" then
        self.hero_ult_ready_tick[power_idx] = cur_tick + cd_ticks
    elseif info.kind == "shared_spell" then
        self.shared_power_ready_tick[power_idx] = cur_tick + cd_ticks
        if info.opt and info.opt.kind == "mermaid_gift" then
            self.hero_ult_ready_tick = {}
        end
    end
end

function coop:add_map_ping(pid, wx, wy, kind)
    if self.lockstep and self.lockstep:is_catching_up() then
        return
    end
    local now = (love.timer and love.timer.getTime()) or 0 -- lint:allow
    self.pings[#self.pings + 1] = {
        pid = pid,
        wx = wx,
        wy = wy,
        kind = kind or "normal",
        start_ts = now,
        end_ts = now + 4.0,
    }
    if #self.pings > 16 then
        table.remove(self.pings, 1)
    end
end

-- === Per-Tick Gold Ledger Hooks (called from hooks.lua inside sim:do_tick) ===

function coop:on_tick_begin(store)
    if not self.active then return end
    self._tick_reserved_gold = { [1] = 0, [2] = 0 }
    store.player_gold = self:get_canonical_gold()
end

function coop:reserve_tick_gold(pid, amount)
    amount = math.floor((amount or 0) + 0.5)
    if amount <= 0 then return true end
    local res = self._tick_reserved_gold
    if not res then
        res = { [1] = 0, [2] = 0 }
        self._tick_reserved_gold = res
    end
    local used = (self.econ_mode == "shared") and ((res[1] or 0) + (res[2] or 0)) or (res[pid] or 0)
    if self:get_player_gold(pid) < (used + amount) then
        return false
    end
    res[pid] = (res[pid] or 0) + amount
    return true
end

function coop:before_tower_upgrade(store)
    if not self.active then return end
    local ops = {}
    for _, e in E:filter_iter(store.entities, "tower") do
        if e.tower.sell and not e.tower.slot_detached then
            local refund = (store.wave_group_number == 0) and (e.tower.spent or 0)
                or km.round((e.tower.refund_factor or 0.6) * (e.tower.spent or 0))
            local actor = e._mp_owner or e.tower._mp_actor or 1
            ops[#ops + 1] = { kind = "sell", actor = actor, delta = refund }
        elseif e.tower.upgrade_to then
            local price = self:get_upgrade_price(e, e.tower.upgrade_to)
            local actor = e.tower._mp_actor or e._mp_owner or 1
            ops[#ops + 1] = { kind = "upgrade", actor = actor, delta = -price }
        end
    end
    self._pending_tower_ops = ops
end

function coop:after_tower_upgrade(store)
    if not self.active then return end
    local ops = self._pending_tower_ops
    self._pending_tower_ops = nil
    if ops then
        for i = 1, #ops do
            local op = ops[i]
            if op.delta > 0 then
                self:add_player_gold(op.actor, op.delta)
            elseif op.delta < 0 then
                self:spend_gold(op.actor, -op.delta)
            end
        end
    end
    self._tick_reserved_gold = { [1] = 0, [2] = 0 }
    store.player_gold = self:get_canonical_gold()
end

function coop:on_system_gold_delta(store, delta, owner_hint)
    if not self.active or delta == 0 then return end
    if delta > 0 then
        self:add_shared_income(delta)
    else
        local actor = owner_hint
        local dom = store and store._dominant_entity
        if dom then
            local dom_owner = dom._mp_actor or dom._mp_owner or (dom.tower and dom.tower._mp_actor)
            actor = (dom_owner == 1 or dom_owner == 2) and dom_owner or nil
            if dom._mp_click_ephemeral then
                dom._mp_actor = nil
                dom._mp_click_ephemeral = nil
            end
        end
        if actor == 1 or actor == 2 then
            self:spend_gold(actor, -delta)
        else
            self:spend_shared_loss(-delta)
        end
    end
    store.player_gold = self:get_canonical_gold()
end

function coop:on_tick_end(store)
    if not self.active then return end
    -- Restore local player's purse so FL's native HUD & TowerMenu show YOUR affordability
    store.player_gold = self:get_local_display_gold()
end

-- === World-Space Co-op Visual Overlays (delegated to coop_draw.lua) ===

function coop:draw_world_overlays()
    return coop_draw.draw_world_overlays(self)
end

return coop
