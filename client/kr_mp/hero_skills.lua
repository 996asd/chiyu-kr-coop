-- KR-MP Hero Skill Customization & Cancellation Module (All 105 FL 8.2.0 Heroes)
-- Supports:
--   * KR2..5 (70 heroes): per-skill free level selection (auto / 0=off / 1 / 2 / 3), including ultimate
--   * KR1    (20 heroes): per-skill free level selection (auto / 0=off / 1 / 2 / 3) via xp_level_steps override
--   * KR6    (15 heroes): full hero_upgrades_6 tree control (skill A/B/C 0..3, ulti on/off, talent 1/2/off, upg A..E)
-- Zero DESYNC: synced via room.hero_skills -> cfg.hero_skills & slot_snapshot; applied deterministically before tick 1.

local catalog = require("kr_mp.catalog")

local M = {}

M.HERO_SILENT_IDX = 105

M.KR6_CHAINS = {
    { id = "skill_a", label = "技能 A", nodes = { "skill_a", "upg_sa1", "upg_sa2" } },
    { id = "skill_b", label = "技能 B", nodes = { "skill_b", "upg_sb1", "upg_sb2" } },
    { id = "skill_c", label = "技能 C", nodes = { "skill_c", "upg_sc1", "upg_sc2" } },
}

M.KR6_PASSIVES = { "upg_a", "upg_b", "upg_c", "upg_d", "upg_e" }

M.KR6_NODE_ORDER = {
    "skill_a", "upg_sa1", "upg_sa2",
    "skill_b", "upg_sb1", "upg_sb2",
    "skill_c", "upg_sc1", "upg_sc2",
    "talent_1", "talent_2", "ulti",
    "upg_a", "upg_b", "upg_c", "upg_d", "upg_e",
}

local KR6_NODE_SET = {}
for _, nid in ipairs(M.KR6_NODE_ORDER) do
    KR6_NODE_SET[nid] = true
end

-- Authentic Chinese display titles for all 20 KR1 heroes' 40 xp_level_steps skills
-- (FL 8.2.0 stores KR1 skill names only in combined HERO_*_SPECIAL strings, not per-skill _TITLE keys).
local KR1_SKILL_NAMES = {
    hero_gerald = { block_counter = "惩戒之盾", courage = "鼓舞" },
    hero_alleria = { multishot = "多重射击", callofwild = "野性呼唤" },
    hero_malik = { smash = "粉碎重锤", fissure = "地震" },
    hero_bolin = { tar = "焦油炸弹", mines = "布雷专家" },
    hero_magnus = { mirage = "幻影", arcane_rain = "奥术风暴" },
    hero_ignus = { surge_of_flame = "烈焰喷涌", flaming_frenzy = "暴怒狂焰" },
    hero_denas = { tower_buff = "皇家号令", catapult = "投石弹幕" },
    hero_elora = { chill = "永恒冻土", ice_storm = "寒冰风暴" },
    hero_ingvar = { ancestors_call = "先祖召唤", bear = "巨熊形态" },
    hero_hacksaw = { sawblade = "飞锯", timber = "伐木锯" },
    hero_oni = { death_strike = "灭魂斩", torment = "千本刃" },
    hero_thor = { chainlightning = "雷神之锤", thunderclap = "雷霆一击" },
    hero_10yr = { buffed = "钢铁时间", rain = "火焰冲刺" },
    hero_viper = { shuriken = "剧毒手里剑", curse = "死亡诅咒" },
    hero_voltaire = { toss = "球形闪电", tesla = "磁暴线圈" },
    hero_oberon = { roots = "深根不拔", enchant = "森林附魔" },
    hero_ember = { crack = "末日裂隙", volcano = "喀拉喀托火山" },
    hero_penumbra = { dive = "吞世俯冲", flap = "暗影海啸" },
    hero_zezitra = { double_shadow = "无光护盾", wormtongue = "巧舌如簧" },
    hero_deadeye = { shotgun = "霰弹齐射", bounty = "赏金猎杀" },
}

local _inspect_cache = {}
local _balance_cache = nil
local _balance6_cache = nil
local _en6_cache = nil

function M.seat_key(pid)
    return (tonumber(pid) == 2) and "p2" or "p1"
end

function M.clear_cache()
    _inspect_cache = {}
end

local function safe_translate(key)
    if type(key) ~= "string" or key == "" then return nil end
    if type(_G._) == "function" then
        local ok, txt = pcall(_G._, key)
        if ok and type(txt) == "string" and txt ~= "" and txt ~= key then
            return txt
        end
    end
    local ok_i, i18n = pcall(require, "i18n")
    if ok_i and type(i18n) == "table" and type(i18n.strings) == "table" then
        local loc = i18n.current_locale or "zh-Hans"
        local tbl = i18n.strings[loc] or i18n.strings["zh-Hans"]
        if type(tbl) == "table" and type(tbl[key]) == "string" and tbl[key] ~= "" then
            return tbl[key]
        end
    end
    return nil
end

local function format_balance_text(raw, is_kr6, replacements)
    if type(raw) ~= "string" or raw == "" then return "" end
    local ok_gu, GU = pcall(require, "gui_utils")
    if not (ok_gu and type(GU) == "table" and type(GU.balance_format) == "function") then
        return raw
    end
    local bal = nil
    if is_kr6 then
        if _balance6_cache == nil then
            local ok_b6, b6 = pcall(require, "data.balance.balance_6")
            _balance6_cache = (ok_b6 and type(b6) == "table") and b6 or false
        end
        bal = _balance6_cache or nil
    else
        if _balance_cache == nil then
            local ok_b, b = pcall(require, "balance/balance")
            _balance_cache = (ok_b and type(b) == "table") and b or false
        end
        bal = _balance_cache or nil
    end
    if not bal then return raw end
    local ok_f, res = pcall(GU.balance_format, raw, bal, replacements)
    return (ok_f and type(res) == "string" and #res > 0) and res or raw
end

local function resolve_hero_name(hero_idx)
    local idx = math.floor(tonumber(hero_idx) or 0)
    local ok_md, map_data = pcall(require, "data.map_data")
    if ok_md and type(map_data) == "table" and type(map_data.hero_data) == "table" then
        local hd = map_data.hero_data[idx]
        if hd and type(hd.name) == "string" and #hd.name > 0 then
            return hd.name, hd
        end
    end
    local info = catalog.get_hero_info(idx)
    if info and type(info.tpl) == "string" and #info.tpl > 0 then
        return info.tpl, nil
    end
    return nil, nil
end

local function ensure_entity_db()
    local ok_e, E = pcall(require, "entity_db")
    if not (ok_e and type(E) == "table") then return nil end
    if (not E.loaded or type(E.entities) ~= "table" or next(E.entities) == nil) then
        if type(E.ensure_loaded) == "function" then
            pcall(E.ensure_loaded, E)
        elseif type(E.load) == "function" then
            pcall(E.load, E)
        end
    end
    return E
end

local function get_kr6_node_copy(h6, hero_name, node_id, node)
    local bname = (h6.balance_names and h6.balance_names[hero_name]) or hero_name
    local rep = { hero_name = bname, upgrade_name = node_id }
    local title = safe_translate(node.title_key)
    local desc = safe_translate(node.description_key)
    if not title or not desc then
        if _en6_cache == nil then
            local ok_e6, e6 = pcall(require, "assets.strings.en_6")
            _en6_cache = (ok_e6 and type(e6) == "table") and e6 or false
        end
        if type(_en6_cache) == "table" then
            title = title or _en6_cache[node.title_key]
            desc = desc or _en6_cache[node.description_key]
        end
    end
    title = format_balance_text(title or node_id, true, rep)
    desc = format_balance_text(desc or "", true, rep)
    return title, desc
end

local function inspect_kr6_hero(h6, idx, name, hero_label)
    local tree = h6.data[name]
    local nodes = tree.nodes or {}
    local chains = {}
    for _, ch in ipairs(M.KR6_CHAINS) do
        local titles, descs = {}, {}
        for lvl = 1, 3 do
            local nid = ch.nodes[lvl]
            local nd = nodes[nid]
            if nd then
                titles[lvl], descs[lvl] = get_kr6_node_copy(h6, name, nid, nd)
            else
                titles[lvl], descs[lvl] = nid, ""
            end
        end
        chains[#chains + 1] = {
            id = ch.id,
            nodes = ch.nodes,
            title = titles[1] or ch.label,
            titles = titles,
            descs = descs,
        }
    end
    local ulti_t, ulti_d = "终极大招", ""
    if nodes.ulti then ulti_t, ulti_d = get_kr6_node_copy(h6, name, "ulti", nodes.ulti) end
    local t1_t, t1_d = "天赋 1", ""
    if nodes.talent_1 then t1_t, t1_d = get_kr6_node_copy(h6, name, "talent_1", nodes.talent_1) end
    local t2_t, t2_d = "天赋 2", ""
    if nodes.talent_2 then t2_t, t2_d = get_kr6_node_copy(h6, name, "talent_2", nodes.talent_2) end
    local passives = {}
    for _, nid in ipairs(M.KR6_PASSIVES) do
        local nd = nodes[nid]
        if nd then
            local pt, pd = get_kr6_node_copy(h6, name, nid, nd)
            passives[#passives + 1] = { id = nid, title = pt, desc = pd }
        end
    end
    return {
        idx = idx,
        name = name,
        label = hero_label,
        kind = "kr6",
        chains = chains,
        ulti = { id = "ulti", title = ulti_t, desc = ulti_d },
        talents = {
            { id = "talent_1", title = t1_t, desc = t1_d },
            { id = "talent_2", title = t2_t, desc = t2_d },
        },
        passives = passives,
        has_ultimate = true,
    }
end

-- Inspect any hero (#1..#105) and return structured skill metadata with localized Chinese titles & descriptions.
function M.inspect_hero(hero_idx)
    local idx = catalog.sanitize_hero_idx(hero_idx, catalog.DEFAULT_HERO_1 or 53)
    if _inspect_cache[idx] then
        return _inspect_cache[idx]
    end

    local name = resolve_hero_name(idx)
    local hero_label = catalog.get_hero_label(idx)
    if not name then
        return { idx = idx, name = nil, label = hero_label, kind = "unknown", skills = {} }
    end

    -- 1. Check KR6 hero_upgrades_6 first (no E:load() required!)
    local ok_h6, h6 = pcall(require, "hero_upgrades_6")
    if ok_h6 and type(h6) == "table" and h6.is_hero and h6.is_hero(name) and h6.data and h6.data[name] then
        local spec = inspect_kr6_hero(h6, idx, name, hero_label)
        _inspect_cache[idx] = spec
        return spec
    end

    -- 2. Inspect KR1 or KR2..5 hero from entity_db
    local E = ensure_entity_db()
    local etpl = E and E.entities and E.entities[name]
    if not (etpl and etpl.hero and type(etpl.hero.skills) == "table") then
        return { idx = idx, name = name, label = hero_label, kind = "unknown", skills = {} }
    end

    local hi = string.upper((etpl.info and etpl.info.i18n_key) or name)
    local hr_skills, xp_skills = {}, {}

    for sk, sdef in pairs(etpl.hero.skills) do
        if type(sdef) == "table" then
            if sdef.hr_cost ~= nil then
                local ski = string.upper(sdef.key or sk)
                local max_lvl = (type(sdef.hr_cost) == "table" and #sdef.hr_cost > 0) and #sdef.hr_cost or 3
                local title = safe_translate(hi .. "_" .. ski .. "_TITLE")
                    or safe_translate(hi .. "_" .. ski .. "_NAME")
                    or sk
                local descs = {}
                for lv = 1, max_lvl do
                    local d = safe_translate(string.format("%s_%s_DESCRIPTION_%d", hi, ski, lv))
                        or safe_translate(string.format("%s_%s_DESCRIPTION_1", hi, ski))
                        or ""
                    descs[lv] = format_balance_text(d, false)
                end
                hr_skills[#hr_skills + 1] = {
                    key = sk,
                    order = tonumber(sdef.hr_order) or ((sk == "ultimate") and 99 or 50),
                    max_level = max_lvl,
                    is_ult = (sk == "ultimate"),
                    title = title,
                    descs = descs,
                }
            elseif sdef.xp_level_steps ~= nil then
                local mx = 0
                for _, lv in pairs(sdef.xp_level_steps) do
                    if type(lv) == "number" and lv > mx then mx = lv end
                end
                local max_lvl = (mx > 0) and mx or 3
                local kr1_map = KR1_SKILL_NAMES[name]
                local title = (kr1_map and kr1_map[sk])
                    or safe_translate(hi .. "_" .. string.upper(sdef.key or sk) .. "_TITLE")
                    or sk
                local intro = safe_translate(hi .. "_SKILLS_INTRO") or safe_translate(hi .. "_SPECIAL") or ""
                xp_skills[#xp_skills + 1] = {
                    key = sk,
                    order = tonumber(sdef.hr_order) or 1,
                    max_level = max_lvl,
                    is_ult = false,
                    title = title,
                    descs = { [1] = intro, [2] = intro, [3] = intro },
                }
            end
        end
    end

    local kind, list
    if #hr_skills > 0 then
        kind, list = "kr25", hr_skills
    elseif #xp_skills > 0 then
        kind, list = "kr1", xp_skills
    else
        kind, list = "unknown", {}
    end

    table.sort(list, function(a, b)
        if a.order ~= b.order then return a.order < b.order end
        return a.key < b.key
    end)

    local has_ult = false
    for i = 1, #list do
        if list[i].is_ult then has_ult = true; break end
    end

    local spec = {
        idx = idx,
        name = name,
        label = hero_label,
        kind = kind,
        skills = list,
        has_ultimate = has_ult,
    }
    _inspect_cache[idx] = spec
    return spec
end

-- === Config Normalization & Mutation Helpers ===

function M.default_kr6_nodes(hero_name, saved_nodes)
    local prefer_t2
    if hero_name == "hero_silent" then
        prefer_t2 = not (type(saved_nodes) == "table" and saved_nodes.talent_1 == true and saved_nodes.talent_2 ~= true)
    else
        prefer_t2 = (type(saved_nodes) == "table" and saved_nodes.talent_2 == true) == true
    end
    local nodes = {}
    for _, nid in ipairs(M.KR6_NODE_ORDER) do
        if nid == "talent_1" then
            nodes[nid] = not prefer_t2
        elseif nid == "talent_2" then
            nodes[nid] = prefer_t2
        else
            nodes[nid] = true
        end
    end
    return nodes
end

function M.normalize_seat_config(raw, hero_idx)
    local hidx = catalog.sanitize_hero_idx(hero_idx, catalog.DEFAULT_HERO_1 or 53)
    if type(raw) ~= "table" or raw.mode ~= "custom" then
        return { mode = "auto" }
    end
    if tonumber(raw.hero) and math.floor(tonumber(raw.hero)) ~= hidx then
        return { mode = "auto" }
    end

    if type(raw.nodes) == "table" then
        local clean_nodes = {}
        local any = false
        for _, nid in ipairs(M.KR6_NODE_ORDER) do
            if raw.nodes[nid] ~= nil then
                clean_nodes[nid] = (raw.nodes[nid] == true)
                any = true
            end
        end
        if not any then return { mode = "auto" } end
        -- Enforce chain prerequisite consistency & talent mutual exclusion
        for _, ch in ipairs(M.KR6_CHAINS) do
            if not clean_nodes[ch.nodes[1]] then
                clean_nodes[ch.nodes[2]] = false
                clean_nodes[ch.nodes[3]] = false
            elseif not clean_nodes[ch.nodes[2]] then
                clean_nodes[ch.nodes[3]] = false
            end
        end
        if clean_nodes.talent_1 and clean_nodes.talent_2 then
            clean_nodes.talent_2 = false
        end
        return { mode = "custom", hero = hidx, nodes = clean_nodes }
    end

    if type(raw.levels) == "table" then
        local clean_lvls = {}
        local count = 0
        for sk, lv in pairs(raw.levels) do
            if type(sk) == "string" and #sk > 0 and #sk <= 48 then
                local n = tonumber(lv)
                if n then
                    n = math.max(0, math.min(3, math.floor(n)))
                    clean_lvls[sk] = n
                    count = count + 1
                end
            end
        end
        if count == 0 then return { mode = "auto" } end
        return { mode = "custom", hero = hidx, levels = clean_lvls }
    end

    return { mode = "auto" }
end

function M.normalize_room_hero_skills(room)
    if type(room) ~= "table" then return end
    local h1 = (room.heroes and room.heroes[1]) or (catalog.DEFAULT_HERO_1 or 53)
    local h2 = (room.heroes and room.heroes[2]) or (catalog.DEFAULT_HERO_2 or 54)
    local src = type(room.hero_skills) == "table" and room.hero_skills or {}
    room.hero_skills = {
        p1 = M.normalize_seat_config(src.p1 or src[1], h1),
        p2 = M.normalize_seat_config(src.p2 or src[2], h2),
    }
end

function M.get_seat_config(hero_skills_tbl, pid, hero_idx)
    local key = M.seat_key(pid)
    local raw = type(hero_skills_tbl) == "table" and (hero_skills_tbl[key] or hero_skills_tbl[pid]) or nil
    return M.normalize_seat_config(raw, hero_idx)
end

-- Effective level for a KR1 or KR2..5 skill: nil => auto, 0 => canceled/off, 1..3 => pinned level.
function M.get_skill_override(cfg, sk_key)
    if type(cfg) == "table" and cfg.mode == "custom" and type(cfg.levels) == "table" then
        local v = cfg.levels[sk_key]
        if type(v) == "number" then
            return math.max(0, math.min(3, math.floor(v)))
        end
    end
    return nil
end

-- Effective chain level (0..3) for a KR6 skill chain (skill_a / skill_b / skill_c).
function M.get_kr6_chain_level(cfg, hero_name, chain_idx)
    local ch = M.KR6_CHAINS[chain_idx]
    if not ch then return 3 end
    local nodes = (type(cfg) == "table" and cfg.mode == "custom" and type(cfg.nodes) == "table")
        and cfg.nodes or M.default_kr6_nodes(hero_name)
    if not nodes[ch.nodes[1]] then return 0 end
    if not nodes[ch.nodes[2]] then return 1 end
    if not nodes[ch.nodes[3]] then return 2 end
    return 3
end

function M.get_kr6_nodes(cfg, hero_name)
    if type(cfg) == "table" and cfg.mode == "custom" and type(cfg.nodes) == "table" then
        local copy = {}
        for _, nid in ipairs(M.KR6_NODE_ORDER) do
            copy[nid] = (cfg.nodes[nid] == true)
        end
        return copy
    end
    return M.default_kr6_nodes(hero_name)
end

-- Mutate a single KR1 / KR2..5 skill (lvl = nil restores auto; 0 = cancel/off; 1..3 = fixed level).
function M.set_skill_level(cfg, hero_idx, sk_key, lvl)
    local hidx = catalog.sanitize_hero_idx(hero_idx, catalog.DEFAULT_HERO_1 or 53)
    local cur = M.normalize_seat_config(cfg, hidx)
    local levels = {}
    if cur.mode == "custom" and type(cur.levels) == "table" then
        for k, v in pairs(cur.levels) do levels[k] = v end
    end
    if lvl == nil then
        levels[sk_key] = nil
    else
        levels[sk_key] = math.max(0, math.min(3, math.floor(tonumber(lvl) or 0)))
    end
    if next(levels) == nil then
        return { mode = "auto" }
    end
    return { mode = "custom", hero = hidx, levels = levels }
end

-- Presets for any hero: "auto" | "max" | "none" | "no_ult"
function M.build_preset(hero_idx, preset)
    local hidx = catalog.sanitize_hero_idx(hero_idx, catalog.DEFAULT_HERO_1 or 53)
    if preset == "auto" then
        return { mode = "auto" }
    end
    local spec = M.inspect_hero(hidx)
    if spec.kind == "kr6" then
        local nodes = M.default_kr6_nodes(spec.name)
        if preset == "none" then
            for _, nid in ipairs(M.KR6_NODE_ORDER) do nodes[nid] = false end
        elseif preset == "no_skills" then
            -- Turn off active skills A/B/C + ulti + talents, keep passive stat upgrades
            for _, ch in ipairs(M.KR6_CHAINS) do
                for _, nid in ipairs(ch.nodes) do nodes[nid] = false end
            end
            nodes.ulti = false
            nodes.talent_1 = false
            nodes.talent_2 = false
        elseif preset == "no_ult" then
            nodes.ulti = false
        end
        return { mode = "custom", hero = hidx, nodes = nodes }
    elseif spec.kind == "kr25" or spec.kind == "kr1" then
        local levels = {}
        for _, sk in ipairs(spec.skills or {}) do
            if preset == "none" then
                levels[sk.key] = 0
            elseif preset == "max" then
                levels[sk.key] = sk.max_level or 3
            elseif preset == "no_ult" then
                if sk.is_ult then levels[sk.key] = 0 end
            end
        end
        if next(levels) == nil then
            return { mode = "auto" }
        end
        return { mode = "custom", hero = hidx, levels = levels }
    end
    return { mode = "auto" }
end

function M.set_kr6_chain_level(cfg, hero_idx, hero_name, chain_idx, level)
    local hidx = catalog.sanitize_hero_idx(hero_idx, catalog.DEFAULT_HERO_1 or 53)
    local ch = M.KR6_CHAINS[chain_idx]
    if not ch then return M.normalize_seat_config(cfg, hidx) end
    local nodes = M.get_kr6_nodes(cfg, hero_name)
    local lv = math.max(0, math.min(3, math.floor(tonumber(level) or 0)))
    nodes[ch.nodes[1]] = (lv >= 1)
    nodes[ch.nodes[2]] = (lv >= 2)
    nodes[ch.nodes[3]] = (lv >= 3)
    return M.normalize_seat_config({ mode = "custom", hero = hidx, nodes = nodes }, hidx)
end

function M.set_kr6_talent(cfg, hero_idx, hero_name, talent_choice)
    local hidx = catalog.sanitize_hero_idx(hero_idx, catalog.DEFAULT_HERO_1 or 53)
    local nodes = M.get_kr6_nodes(cfg, hero_name)
    nodes.talent_1 = (talent_choice == "talent_1")
    nodes.talent_2 = (talent_choice == "talent_2")
    return M.normalize_seat_config({ mode = "custom", hero = hidx, nodes = nodes }, hidx)
end

function M.toggle_kr6_node(cfg, hero_idx, hero_name, node_id)
    local hidx = catalog.sanitize_hero_idx(hero_idx, catalog.DEFAULT_HERO_1 or 53)
    if not KR6_NODE_SET[node_id] then return M.normalize_seat_config(cfg, hidx) end
    local nodes = M.get_kr6_nodes(cfg, hero_name)
    local next_v = not (nodes[node_id] == true)
    nodes[node_id] = next_v
    if node_id == "talent_1" and next_v then nodes.talent_2 = false end
    if node_id == "talent_2" and next_v then nodes.talent_1 = false end
    return M.normalize_seat_config({ mode = "custom", hero = hidx, nodes = nodes }, hidx)
end

-- Short summary badge for War Table Hero Card (nil when default auto)
function M.get_summary_badge(hero_skills_tbl, pid, hero_idx)
    local cfg = M.get_seat_config(hero_skills_tbl, pid, hero_idx)
    if cfg.mode ~= "custom" then return nil end
    if type(cfg.levels) == "table" then
        local off_cnt, total_cnt, ult_off = 0, 0, false
        for sk, lv in pairs(cfg.levels) do
            total_cnt = total_cnt + 1
            if lv == 0 then
                off_cnt = off_cnt + 1
                if sk == "ultimate" then ult_off = true end
            end
        end
        if total_cnt >= 2 and off_cnt == total_cnt then return "技能全关" end
        if total_cnt == 1 and ult_off then return "已关大招" end
        if off_cnt > 0 then return string.format("关%d技/自选", off_cnt) end
        return "自选加点"
    elseif type(cfg.nodes) == "table" then
        local on_cnt = 0
        for _, nid in ipairs(M.KR6_NODE_ORDER) do
            if cfg.nodes[nid] then on_cnt = on_cnt + 1 end
        end
        if on_cnt == 0 then return "技能全关" end
        if not cfg.nodes.ulti and not cfg.nodes.skill_a and not cfg.nodes.skill_b and not cfg.nodes.skill_c then
            return "技能全关"
        end
        return "自选加点"
    end
    return "自选加点"
end

-- === Deterministic Battle Application (Snapshot + Entity-Level Enforcement) ===

-- Apply custom KR6 nodes or KR2..5 skill levels into host slot_snapshot during build_host_slot_snapshot().
function M.apply_to_snapshot(snap, heroes, hero_skills_tbl)
    if type(snap) ~= "table" then return end
    local ok_h6, h6 = pcall(require, "hero_upgrades_6")
    local h1 = (heroes and heroes[1]) or (catalog.DEFAULT_HERO_1 or 53)
    local h2 = (heroes and heroes[2]) or (catalog.DEFAULT_HERO_2 or 54)
    local pair = { [1] = h1, [2] = h2 }
    local name1 = resolve_hero_name(h1)
    local name2 = resolve_hero_name(h2)
    local same_hero = (name1 ~= nil and name1 == name2)

    for pid = 1, 2 do
        local hidx = pair[pid]
        local cfg = M.get_seat_config(hero_skills_tbl, pid, hidx)
        if cfg.mode == "custom" then
            local name = (pid == 1) and name1 or name2
            if name then
                if ok_h6 and type(h6) == "table" and h6.is_hero and h6.is_hero(name) and type(cfg.nodes) == "table" then
                    if h6.normalize then h6.normalize(snap) end
                    snap.hero_upgrades_6 = snap.hero_upgrades_6 or {}
                    local dst = {}
                    for _, nid in ipairs(M.KR6_NODE_ORDER) do
                        if cfg.nodes[nid] == true then
                            dst[nid] = true
                        end
                    end
                    snap.hero_upgrades_6[name] = dst
                elseif type(cfg.levels) == "table" and not same_hero then
                    -- When both players pick the exact same KR2..5 hero, keep snap.heroes.status[name] at the
                    -- clean Scheme-B baseline; apply_to_hero_entity applies per-seat overrides pre-insert so
                    -- one seat's cancellations/pins never clobber the other seat's hero instance.
                    snap.heroes = snap.heroes or { status = {} }
                    snap.heroes.status = snap.heroes.status or {}
                    local st = snap.heroes.status[name]
                    if type(st) == "table" and type(st.skills) == "table" then
                        for sk, lv in pairs(cfg.levels) do
                            if st.skills[sk] ~= nil then
                                st.skills[sk] = math.max(0, math.min(3, math.floor(lv)))
                            end
                        end
                    end
                end
            end
        end
    end
end

-- Apply per-seat custom skill levels directly onto a hero entity BEFORE orig_insert / fn_level_up / tick 1.
-- Supports two players picking the EXACT same hero with completely different skill levels,
-- and supports KR1 xp_level_steps cancellation/pinning!
function M.apply_to_hero_entity(hero_entity, pid, hero_skills_tbl, hero_idx)
    if not (hero_entity and hero_entity.hero and type(hero_entity.hero.skills) == "table") then
        return false
    end
    hero_entity._mp_skills_applied = true
    local cfg = M.get_seat_config(hero_skills_tbl, pid, hero_idx)
    if cfg.mode ~= "custom" then
        hero_entity._mp_skill_overrides = nil
        return false
    end

    if type(cfg.nodes) == "table" then
        -- KR6 hero: also reflect ulti state directly on entity in case both players picked the same KR6 hero
        local ult = hero_entity.hero.skills.ultimate
        if type(ult) == "table" and cfg.nodes.ulti == false then
            ult.active = false
            ult.level = 0
        end
        hero_entity._mp_skill_overrides = { _kr6 = true }
        return true
    end

    if type(cfg.levels) ~= "table" then
        return false
    end

    local overrides = {}
    local keys = {}
    for sk in pairs(hero_entity.hero.skills) do
        keys[#keys + 1] = sk
    end
    table.sort(keys)

    local applied = false
    for i = 1, #keys do
        local sk = keys[i]
        local ov = cfg.levels[sk]
        local s = hero_entity.hero.skills[sk]
        if type(ov) == "number" and type(s) == "table" then
            local lv = math.max(0, math.min(3, math.floor(ov)))
            overrides[sk] = lv
            if s.xp_level_steps ~= nil then
                if lv == 0 then
                    s.xp_level_steps = {}
                    s.level = 0
                else
                    local steps = {}
                    for hl = 1, 10 do steps[hl] = lv end
                    s.xp_level_steps = steps
                    s.level = lv
                end
            else
                s.level = lv
            end
            applied = true
        end
    end
    hero_entity._mp_skill_overrides = overrides
    return applied
end

-- Post-insert enforcement after orig_insert (specifically after sys.game_upgrades_6:on_insert may reset KR6 ult.active).
function M.apply_post_insert(hero_entity, pid, hero_skills_tbl, hero_idx)
    if not (hero_entity and hero_entity.hero and type(hero_entity.hero.skills) == "table") then
        return false
    end
    if hero_entity._mp_skills_applied ~= true then
        return M.apply_to_hero_entity(hero_entity, pid, hero_skills_tbl, hero_idx)
    end
    local cfg = M.get_seat_config(hero_skills_tbl, pid, hero_idx)
    if cfg.mode == "custom" and type(cfg.nodes) == "table" and cfg.nodes.ulti == false then
        local ult = hero_entity.hero.skills.ultimate
        if type(ult) == "table" then
            ult.active = false
            ult.level = 0
        end
        return true
    end
    return false
end

-- Check whether a player's hero ultimate is enabled (false when player canceled ultimate to Lv.0 / KR6 ulti=false).
function M.is_hero_ultimate_enabled(coop, pid)
    if not (coop and coop.cfg) then return true end
    local heroes = coop.cfg.heroes
    local hidx = heroes and heroes[pid]
    local cfg = M.get_seat_config(coop.cfg.hero_skills, pid, hidx)
    if cfg.mode == "custom" then
        if type(cfg.levels) == "table" and cfg.levels.ultimate == 0 then
            return false
        end
        if type(cfg.nodes) == "table" and cfg.nodes.ulti == false then
            return false
        end
    end
    local st = game and game.store
    local hid = coop.hero_ids and coop.hero_ids[pid]
    local he = hid and st and st.entities and st.entities[hid]
    if not he and st then
        he = (pid == 1) and st.main1_hero or st.main_hero
    end
    local ult = he and he.hero and he.hero.skills and he.hero.skills.ultimate
    if type(ult) == "table" then
        if ult.active == false then return false end
        if type(ult.level) == "number" and ult.level <= 0 and ult.hr_cost ~= nil then
            return false
        end
    end
    return true
end

return M
