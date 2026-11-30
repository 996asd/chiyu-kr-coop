-- KR-MP Host Save-Slot Snapshot Builder & Disk-Slot Safety Helper
-- Extracted from coop.lua to keep coop gameplay core concise and cohesive.
local proto = require("kr_mp.proto")
local catalog = require("kr_mp.catalog")
local loadout = require("kr_mp.coop_loadout")
local hero_skills = require("kr_mp.hero_skills")

local deep_copy = proto.deep_copy
local M = {}

-- Ensure storage.active_slot_idx always points to a REAL disk save slot without clobbering
-- an existing active slot (e.g. Android auto-created Slot 2/3 while Slot 1 is empty).
-- Must run inside with_slot_bypass so Co-op snapshot/save-suppression hooks do not
-- mask a missing disk file or block initial slot creation.
function M.ensure_valid_disk_slot(coop)
    local ok_st, storage = pcall(require, "storage")
    if not ok_st or type(storage) ~= "table" then return nil end
    local ok_find, chosen_idx = pcall(coop.with_slot_bypass, coop, function()
        local chosen = nil
        local cur = storage.active_slot_idx
        if cur and storage:load_slot(cur) then
            chosen = cur
        else
            for i = 1, 3 do
                if storage:load_slot(i) then
                    chosen = i
                    break
                end
            end
        end
        if not chosen then
            if love and love.filesystem and love.filesystem.createDirectory then
                pcall(love.filesystem.createDirectory, "fl_save")
            end
            storage:create_slot(1)
            if storage:load_slot(1) then
                chosen = 1
            end
        end
        if chosen and storage.active_slot_idx ~= chosen then
            storage:set_active_slot(chosen)
        end
        return chosen
    end)
    return ok_find and chosen_idx or nil
end

function M.build_host_slot_snapshot(coop, heroes, towers, room_loadout)
    local storage = require("storage")
    local chosen_idx = M.ensure_valid_disk_slot(coop)
    local raw = coop:with_slot_bypass(function()
        return (chosen_idx and storage:load_slot(chosen_idx, true)) or storage:load_slot(nil, true) or {}
    end)
    local snap = deep_copy(raw)

    -- Keep packet compact by trimming bulky history tables not needed during battle
    snap.seen = snap.seen or {}
    snap.bag = snap.bag or {}
    snap.upgrades = snap.upgrades or {
        archers = 0, barracks = 0, mages = 0, rocks = 0, thunder = 0, reinforcements = 0
    }
    snap.heroes = snap.heroes or { selected = "hero_vesper", status = {} }
    snap.heroes.status = snap.heroes.status or {}

    -- Apply room's custom tower deck (1..59 in FL 8.2.0, up to 12 towers)
    local max_tower_id = catalog.MAX_TOWER_ID or 59
    local deck = {}
    if type(towers) == "table" and #towers > 0 then
        local seen_t = {}
        for i = 1, math.min(#towers, 12) do
            local tid = tonumber(towers[i])
            if tid and tid >= 1 and tid <= max_tower_id and not seen_t[tid] then
                seen_t[tid] = true
                deck[#deck + 1] = tid
            end
        end
    end
    if #deck == 0 then
        for i = 1, #catalog.DEFAULT_TOWERS do
            deck[i] = catalog.DEFAULT_TOWERS[i]
        end
    end
    local ld = type(room_loadout) == "table" and room_loadout or {}
    local era_cnt = loadout.tower_era_to_count(ld.tower_era)
    snap.towers = deck
    snap.tower_pick = #deck
    snap.liuhui = snap.liuhui or {}
    snap.liuhui.use3tower = (era_cnt ~= 2)
    snap.liuhui.use3tower_count = era_cnt
    snap.liuhui.tower_generations = { true, true, true, true, true }
    snap.liuhui.impossiblerate = 1.5
    snap.liuhui.cheat = false
    snap.liuhui.cheat5 = false
    snap.liuhui.cheat6 = false
    snap.liuhui.cheat5_special = false
    snap.liuhui.cheat5_dragon = false
    snap.liuhui.cheathero = false
    snap.liuhui.rand_hero = 0
    snap.liuhui.rand_tower = 0
    snap.liuhui.hero_auto_rally = false
    snap.liuhui.hero_enhance = false
    snap.liuhui.g3_hprate = false
    snap.liuhui.balance = false
    snap.liuhui.g4range_balance = true
    snap.liuhui.enemy_count = 1
    snap.liuhui.g5_hero_dark_count = 2
    snap.liuhui.cp_mode = false
    snap.liuhui.reinforcement_skins = 0
    snap.liuhui.rand_creep = 0
    snap.liuhui.g1_level10 = false
    snap.reinforcement_count = 0
    snap.campaign_variant = "regular"
    snap.xingyu = { balance = 0 }

    local want_max_tech = (ld.max_tech ~= false)

    -- Apply Slot 1 (Cataclysm) + Slot 2 (P1 Reinforcement) + Slot 3 (Hero Ultimate)
    loadout.apply_power_slots_to_snapshot(snap, ld)

    -- Apply 1..6 gen maxed tech upgrades to in-memory snapshot only (when enabled)
    if want_max_tech then
        loadout.apply_max_tech_to_snapshot(snap, ld)
    end

    local ok_gu, gen_up = pcall(require, "generation_upgrades")
    if ok_gu and gen_up and gen_up.normalize then
        pcall(gen_up.normalize, snap)
    end
    local ok_h6, h6 = pcall(require, "hero_upgrades_6")
    if ok_h6 and h6 and h6.normalize then
        pcall(h6.normalize, snap)
    end
    local ok_ps, psel = pcall(require, "power_selection")
    if ok_ps and psel and psel.normalize then
        pcall(psel.normalize, snap)
    end

    -- Force dual-hero mode with the room's exact 2 selected heroes (sanitized against live map_data.hero_data)!
    local h1 = catalog.sanitize_hero_idx(heroes and heroes[1], catalog.DEFAULT_HERO_1 or 53)
    local h2 = catalog.sanitize_hero_idx(heroes and heroes[2], catalog.DEFAULT_HERO_2 or 54)
    snap.liuhui_hero = {
        usedoublehero = true,
        herolist = { [1] = h1, [2] = h2 },
        rallylist = { h1, h2, h1, h2 },
    }
    -- Scheme B hero initialization + per-player custom skill levels / cancellations
    loadout.apply_hero_scheme_b_to_snapshot(snap, { h1, h2 })
    hero_skills.apply_to_snapshot(snap, { h1, h2 }, ld.hero_skills)
    return snap
end

return M
