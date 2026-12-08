-- Deterministic 32-bit FNV-1a State Checksum (every 30 ticks)
-- Produces compact hex checksum + diagnostics to locate first diverging tick/field.
local bit = require("bit")
local bxor = bit.bxor
local band = bit.band
local lshift = bit.lshift
local rshift = bit.rshift
local tobit = bit.tobit
local math_floor = math.floor
local str_byte = string.byte
local det_math = require("kr_mp.det_math")
local stable_sort = det_math.stable_sort

local state_hash = {}

local FNV_OFFSET = tobit(0x811c9dc5)
local LOCAL_ID_BASE = 100000000

-- Exact 32-bit multiply by FNV_PRIME (0x01000193 = 2^24 + 2^8 + 147) in IEEE-754 double (|sum| < 2^39 < 2^53).
local function fnv_u8(h, byte_val)
    local x = bxor(h, band(byte_val, 0xff))
    return tobit(lshift(x, 24) + lshift(x, 8) + x * 147)
end

local function fnv_int(h, n)
    local v = tobit(math_floor((n or 0) + 0.5))
    local x = bxor(h, band(v, 0xff))
    h = tobit(lshift(x, 24) + lshift(x, 8) + x * 147)
    x = bxor(h, band(rshift(v, 8), 0xff))
    h = tobit(lshift(x, 24) + lshift(x, 8) + x * 147)
    x = bxor(h, band(rshift(v, 16), 0xff))
    h = tobit(lshift(x, 24) + lshift(x, 8) + x * 147)
    x = bxor(h, band(rshift(v, 24), 0xff))
    return tobit(lshift(x, 24) + lshift(x, 8) + x * 147)
end

local str_bytes_cache = {}
local function fnv_str(h, s)
    if not s then return fnv_u8(h, 0) end
    local b = str_bytes_cache[s]
    if not b then
        local len = #s
        b = { len }
        for i = 1, len do
            b[i + 1] = str_byte(s, i)
        end
        str_bytes_cache[s] = b
    end
    local len = b[1]
    for i = 2, len + 1 do
        local x = bxor(h, b[i])
        h = tobit(lshift(x, 24) + lshift(x, 8) + x * 147)
    end
    local x = bxor(h, 0xff)
    return tobit(lshift(x, 24) + lshift(x, 8) + x * 147)
end

local function q100(v)
    if not v or v ~= v then return 0 end
    return math_floor(v * 100 + 0.5)
end

local function to_hex32(h)
    local u = tobit(h)
    if u < 0 then u = u + 4294967296 end
    return string.format("%08X", u)
end

local function get_fast_entity_ids(store)
    local hk = package.loaded["kr_mp.hooks"]
    if hk and hk.active_store == store and hk.entity_ids and #hk.entity_ids > 0 then
        return hk.entity_ids
    end
    return nil
end

local tmp_ids = {}
local tmp_ents = {}
local tmp_diag_ids = {}
local tmp_diag_ents = {}

local function hash_sub_extra(h_sub, health, e)
    if health then
        h_sub = fnv_int(h_sub, q100(health.armor))
        h_sub = fnv_int(h_sub, q100(health.magic_armor))
    end
    local mot = e.motion
    local dest = mot and mot.dest
    if dest then
        h_sub = fnv_int(fnv_int(h_sub, q100(dest.x)), q100(dest.y))
    end
    return h_sub
end

-- Must stay aligned with hooks.is_combat_particle_entity so combat particle_system entities
-- (e.g. ps_nine_tailed_fox_underground_trail) are counted & hashed instead of skipped as pure visual emitters.
local function is_combat_entity(e)
    if e.enemy or e.soldier or e.hero or e.tower or e.bullet or e.modifier or e.health then
        return true
    end
    if e.particle_system and (e.motion or e.nav_path or e.spawner
        or e.dps or e.hps or e.attacks or e.ranged or e.melee
        or e.timed_attacks or e.powers
        or e.damage_min ~= nil or e.damage_max ~= nil
        or e.damage_type ~= nil or e.damage_radius ~= nil) then
        return true
    end
    return false
end

function state_hash.compute(store, prng, coop)
    local h = FNV_OFFSET
    local tick = store.tick or 0
    local gold = math_floor((store.player_gold or 0) + 0.5)
    local lives = store.lives or 0
    local wave = store.wave_group_number or 0
    local rng_calls = prng and prng:get_sim_calls() or 0
    local rng_state = prng and prng:get_sim_state_u32() or 0
    local g1, g2 = nil, nil
    if coop and coop:is_active() then
        g1 = coop:get_player_gold(1)
        g2 = coop:get_player_gold(2)
        gold = coop:get_canonical_gold()
    end

    local sim_ent_count = 0
    local n = 0
    local dn = 0
    local entities = store.entities
    local h_ids = get_fast_entity_ids(store)
    if h_ids then
        local hn = #h_ids
        for i = 1, hn do
            local id = h_ids[i]
            if id >= LOCAL_ID_BASE then break end
            local e = entities[id]
            if e and not e._kr_mp_local then
                local is_combat = is_combat_entity(e)
                if is_combat or not e.particle_system then
                    sim_ent_count = sim_ent_count + 1
                end
                if is_combat then
                    n = n + 1
                    tmp_ids[n] = id
                    tmp_ents[n] = e
                elseif e.aura or e.spawner then
                    dn = dn + 1
                    tmp_diag_ids[dn] = id
                    tmp_diag_ents[dn] = e
                end
            end
        end
    else
        local prev_id = -1
        local need_sort = false
        local prev_did = -1
        local need_diag_sort = false
        for id, e in pairs(entities) do
            if type(id) == "number" and e and not e._kr_mp_local and id < LOCAL_ID_BASE then
                local is_combat = is_combat_entity(e)
                -- In FL 8.2.0, particle_system ticks inside render-rate prepare_render() with visual PRNG lifetimes,
                -- so pure visual emitters (no combat components) may expire on slightly different ticks without affecting sim.
                if is_combat or not e.particle_system then
                    sim_ent_count = sim_ent_count + 1
                end
                if is_combat then
                    if id < prev_id then need_sort = true end
                    prev_id = id
                    n = n + 1
                    tmp_ids[n] = id
                elseif e.aura or e.spawner then
                    if id < prev_did then need_diag_sort = true end
                    prev_did = id
                    dn = dn + 1
                    tmp_diag_ids[dn] = id
                end
            end
        end
        for i = n + 1, #tmp_ids do
            tmp_ids[i] = nil
        end
        if need_sort then
            stable_sort(tmp_ids)
        end
        for i = 1, n do
            tmp_ents[i] = entities[tmp_ids[i]]
        end
        for i = dn + 1, #tmp_diag_ids do
            tmp_diag_ids[i] = nil
        end
        if need_diag_sort then
            stable_sort(tmp_diag_ids)
        end
        for i = 1, dn do
            tmp_diag_ents[i] = entities[tmp_diag_ids[i]]
        end
    end

    local h_econ = FNV_OFFSET
    h = fnv_int(h, tick)
    h = fnv_int(h, gold)
    if g1 ~= nil then
        h = fnv_int(h, g1)
        h = fnv_int(h, g2)
    end
    h = fnv_int(h, lives)
    h = fnv_int(h, wave)
    h = fnv_int(h, sim_ent_count)
    h = fnv_int(h, rng_calls)
    h = fnv_int(h, rng_state)

    h_econ = fnv_int(h_econ, tick)
    h_econ = fnv_int(h_econ, gold)
    if g1 ~= nil then
        h_econ = fnv_int(h_econ, g1)
        h_econ = fnv_int(h_econ, g2)
    end
    h_econ = fnv_int(h_econ, lives)
    h_econ = fnv_int(h_econ, wave)
    h_econ = fnv_int(h_econ, sim_ent_count)
    h_econ = fnv_int(h_econ, rng_calls)
    h_econ = fnv_int(h_econ, rng_state)

    local h_hero, h_tower, h_ally, h_enemy, h_proj = FNV_OFFSET, FNV_OFFSET, FNV_OFFSET, FNV_OFFSET, FNV_OFFSET
    local enemy_cnt, soldier_cnt, tower_cnt, bullet_cnt, hero_cnt = 0, 0, 0, 0, 0
    local hp_sum = 0

    for i = 1, n do
        local id = tmp_ids[i]
        local e = tmp_ents[i]
        tmp_ents[i] = nil
        local tpl = e.template_name
        h = fnv_int(h, id)
        h = fnv_str(h, tpl)

        local px_q, py_q = nil, nil
        local pos = e.pos
        if pos then
            px_q = q100(pos.x)
            py_q = q100(pos.y)
            h = fnv_int(h, px_q)
            h = fnv_int(h, py_q)
        end
        local hp_q, dead_b = nil, nil
        local health = e.health
        if health then
            hp_q = q100(health.hp)
            dead_b = health.dead and 1 or 0
            hp_sum = hp_sum + hp_q
            h = fnv_int(h, hp_q)
            h = fnv_u8(h, dead_b)
        end
        local np = e.nav_path
        if np then
            h = fnv_int(h, np.pi or 0)
            h = fnv_int(h, np.spi or 0)
            h = fnv_int(h, np.ni or 0)
        end
        local tw = e.tower
        if tw then
            tower_cnt = tower_cnt + 1
            h = fnv_int(h, tw.spent or 0)
            if e._mp_owner then
                h = fnv_u8(h, e._mp_owner)
            end
            if tw.holder_id then
                h = fnv_str(h, tostring(tw.holder_id))
            end
        end
        local hr = e.hero
        if hr then
            hero_cnt = hero_cnt + 1
            h = fnv_int(h, hr.xp or 0)
            h = fnv_int(h, hr.level or 0)
        end
        if e.enemy then enemy_cnt = enemy_cnt + 1 end
        if e.soldier then soldier_cnt = soldier_cnt + 1 end
        if e.bullet then bullet_cnt = bullet_cnt + 1 end

        -- Independent subsystem hashes (zero extra pass; overall snap.hash remains bit-for-bit unchanged)
        if hr then
            h_hero = fnv_int(h_hero, id)
            h_hero = fnv_str(h_hero, tpl)
            if px_q then h_hero = fnv_int(fnv_int(h_hero, px_q), py_q) end
            if hp_q then h_hero = fnv_u8(fnv_int(h_hero, hp_q), dead_b) end
            h_hero = fnv_int(fnv_int(h_hero, hr.xp or 0), hr.level or 0)
            h_hero = hash_sub_extra(h_hero, health, e)
        elseif tw then
            h_tower = fnv_int(h_tower, id)
            h_tower = fnv_str(h_tower, tpl)
            h_tower = fnv_int(h_tower, tw.spent or 0)
            if e._mp_owner then h_tower = fnv_u8(h_tower, e._mp_owner) end
            if tw.holder_id then h_tower = fnv_str(h_tower, tostring(tw.holder_id)) end
        elseif e.enemy then
            h_enemy = fnv_int(h_enemy, id)
            h_enemy = fnv_str(h_enemy, tpl)
            if px_q then h_enemy = fnv_int(fnv_int(h_enemy, px_q), py_q) end
            if hp_q then h_enemy = fnv_u8(fnv_int(h_enemy, hp_q), dead_b) end
            if np then h_enemy = fnv_int(fnv_int(fnv_int(h_enemy, np.pi or 0), np.spi or 0), np.ni or 0) end
            h_enemy = hash_sub_extra(h_enemy, health, e)
        elseif e.soldier then
            h_ally = fnv_int(h_ally, id)
            h_ally = fnv_str(h_ally, tpl)
            if px_q then h_ally = fnv_int(fnv_int(h_ally, px_q), py_q) end
            if hp_q then h_ally = fnv_u8(fnv_int(h_ally, hp_q), dead_b) end
            h_ally = hash_sub_extra(h_ally, health, e)
        else
            h_proj = fnv_int(h_proj, id)
            h_proj = fnv_str(h_proj, tpl)
            if px_q then h_proj = fnv_int(fnv_int(h_proj, px_q), py_q) end
            if hp_q then h_proj = fnv_u8(fnv_int(h_proj, hp_q), dead_b) end
            local tid = (e.bullet and e.bullet.target_id) or (e.modifier and e.modifier.target_id)
            if type(tid) == "number" then h_proj = fnv_int(h_proj, tid) end
            h_proj = hash_sub_extra(h_proj, health, e)
        end
    end

    -- Diagnostic-only sub extensions (NEVER touch main snap.hash): pure aura, spawner & damage_queue
    for i = 1, dn do
        local id = tmp_diag_ids[i]
        local e = tmp_diag_ents[i]
        tmp_diag_ents[i] = nil
        local tag = e.aura and 0xA1 or 0x53
        h_proj = fnv_int(fnv_u8(h_proj, tag), id)
        h_proj = fnv_str(h_proj, e.template_name)
        local pos = e.pos
        if pos then
            h_proj = fnv_int(fnv_int(h_proj, q100(pos.x)), q100(pos.y))
        end
        if type(e.aura) == "table" and type(e.aura.source_id) == "number" then
            h_proj = fnv_int(h_proj, e.aura.source_id)
        end
        if type(e.spawner) == "table" and type(e.spawner.count) == "number" then
            h_proj = fnv_int(h_proj, e.spawner.count)
        end
    end
    local dq = store.damage_queue
    if type(dq) == "table" then
        local dqn = #dq
        h_proj = fnv_int(fnv_u8(h_proj, 0xD1), dqn)
        for i = 1, dqn do
            local dm = dq[i]
            if type(dm) == "table" then
                h_proj = fnv_int(h_proj, type(dm.target_id) == "number" and dm.target_id or 0)
                h_proj = fnv_int(h_proj, q100(dm.value))
                h_proj = fnv_int(h_proj, type(dm.damage_type) == "number" and dm.damage_type or 0)
            end
        end
    end

    return {
        tick = tick,
        hash = to_hex32(h),
        sub = {
            econ = to_hex32(h_econ),
            hero = to_hex32(h_hero),
            tower = to_hex32(h_tower),
            ally = to_hex32(h_ally),
            enemy = to_hex32(h_enemy),
            proj = to_hex32(h_proj),
        },
        gold = gold,
        g1 = g1,
        g2 = g2,
        lives = lives,
        wave = wave,
        ents = sim_ent_count,
        tracked = n,
        enemies = enemy_cnt,
        soldiers = soldier_cnt,
        towers = tower_cnt,
        bullets = bullet_cnt,
        heroes = hero_cnt,
        hp_sum = hp_sum,
        rng = rng_calls,
        rng_s = string.format("%08X", rng_state),
    }
end

state_hash.SUB_ORDER = { "econ", "hero", "tower", "ally", "enemy", "proj" }

function state_hash.format_sub(sub)
    if type(sub) ~= "table" then return "" end
    return string.format("econ=%s hero=%s tower=%s ally=%s enemy=%s proj=%s",
        tostring(sub.econ or "-"), tostring(sub.hero or "-"), tostring(sub.tower or "-"),
        tostring(sub.ally or "-"), tostring(sub.enemy or "-"), tostring(sub.proj or "-"))
end

function state_hash.diff_sub(a, b)
    local out = {}
    if type(a) ~= "table" or type(b) ~= "table" then return out end
    for i = 1, #state_hash.SUB_ORDER do
        local k = state_hash.SUB_ORDER[i]
        if a[k] and b[k] and a[k] ~= b[k] then
            out[#out + 1] = k
        end
    end
    return out
end

function state_hash.format_line(snap)
    local line = string.format(
        "tick=%d hash=%s gold=%d lives=%d wave=%d ents=%d tracked=%d E=%d S=%d T=%d B=%d H=%d hp=%d rng=%d rng_s=%s",
        snap.tick, snap.hash, snap.gold, snap.lives, snap.wave,
        snap.ents, snap.tracked, snap.enemies, snap.soldiers, snap.towers,
        snap.bullets, snap.heroes, snap.hp_sum, snap.rng, snap.rng_s
    )
    if type(snap.g1) == "number" and type(snap.g2) == "number" then
        return string.format("%s g1=%d g2=%d", line, math_floor(snap.g1 + 0.5), math_floor(snap.g2 + 0.5))
    end
    return line
end

local function fmt_ent_compact(id, e, mode)
    local px = e.pos and math_floor(e.pos.x * 10 + 0.5) / 10 or 0
    local py = e.pos and math_floor(e.pos.y * 10 + 0.5) / 10 or 0
    local tpl = tostring(e.template_name or "?")
    if mode == "H" then
        local hp = e.health and math_floor((e.health.hp or 0) + 0.5) or -1
        local lvl = (e.hero and e.hero.level) or 0
        return string.format("#%d:%s(%.1f,%.1f,hp=%d,L=%d)", id, tpl, px, py, hp, lvl)
    elseif mode == "E" then
        local hp = e.health and math_floor((e.health.hp or 0) + 0.5) or -1
        local dead = (e.health and e.health.dead) and 1 or 0
        local ni = (e.nav_path and e.nav_path.ni) or -1
        return string.format("#%d:%s(%.1f,%.1f,hp=%d%s%s)",
            id, tpl, px, py, hp,
            dead == 1 and ",DEAD" or "",
            ni >= 0 and (",ni=" .. ni) or "")
    elseif mode == "B" then
        local tid = e.bullet and e.bullet.target_id
        return string.format("#%d:%s(%.1f,%.1f%s)",
            id, tpl, px, py, tid ~= nil and (",tid=" .. tostring(tid)) or "")
    elseif mode == "M" then
        local tid = e.modifier and e.modifier.target_id
        return string.format("#%d:%s(%s)", id, tpl, tid ~= nil and ("tid=" .. tostring(tid)) or "")
    end
    local hp = e.health and math_floor((e.health.hp or 0) + 0.5) or -1
    return string.format("#%d:%s(%.1f,%.1f,hp=%d)", id, tpl, px, py, hp)
end

local function append_group_capped(parts, label, ids, total_cnt, entities, cap, mode, need_sort)
    if total_cnt == 0 then return end
    if need_sort and #ids > 1 then
        table.sort(ids)
    end
    local lim = math.min(#ids, cap)
    local items = {}
    for i = 1, lim do
        local id = ids[i]
        local e = entities[id]
        if e then
            items[#items + 1] = fmt_ent_compact(id, e, mode)
        end
    end
    if total_cnt > lim then
        items[#items + 1] = string.format("+(%d)", total_cnt - lim)
    end
    parts[#parts + 1] = label .. "[" .. table.concat(items, ",") .. "]"
end

-- Compact deterministic entity digest captured at each 30-tick hash checkpoint.
-- Prioritizes dynamic combat entities (heroes, enemies, bullets, modifiers, recent NC) so DESYNC
-- diagnostics pinpoint the exact diverging entity on the exact mismatch tick.
function state_hash.build_diag_summary(store, max_items)
    if not store or not store.entities then return "" end
    local entities = store.entities
    local budget = max_items or 24
    local cap_h = math.max(4, math_floor(budget / 4))
    local cap_e = math.max(8, math_floor(budget / 2))
    local cap_b = math.max(6, math_floor(budget / 3))
    local cap_m = 6

    local heroes, enemies, bullets, mods = {}, {}, {}, {}
    local cnt_h, cnt_e, cnt_b, cnt_m = 0, 0, 0, 0
    local tower_cnt, soldier_cnt = 0, 0
    local extra_ids = {}
    local en = 0
    local h_ids = get_fast_entity_ids(store)
    local need_sort = (h_ids == nil)

    if h_ids then
        -- Fast sorted pass: store only first cap items per group + rolling 6-item tail for NC (zero table.sort!)
        local ring = {}
        for i = 1, #h_ids do
            local id = h_ids[i]
            if id >= LOCAL_ID_BASE then break end
            local e = entities[id]
            if e and not e._kr_mp_local then
                if e.hero then
                    cnt_h = cnt_h + 1
                    if cnt_h <= cap_h then heroes[cnt_h] = id end
                elseif e.enemy then
                    cnt_e = cnt_e + 1
                    if cnt_e <= cap_e then enemies[cnt_e] = id end
                elseif e.bullet then
                    cnt_b = cnt_b + 1
                    if cnt_b <= cap_b then bullets[cnt_b] = id end
                elseif e.tower then
                    tower_cnt = tower_cnt + 1
                elseif e.soldier then
                    soldier_cnt = soldier_cnt + 1
                elseif e.modifier then
                    cnt_m = cnt_m + 1
                    if cnt_m <= cap_m then mods[cnt_m] = id end
                elseif not e.particle_system then
                    en = en + 1
                    ring[(en - 1) % 6 + 1] = id
                end
            end
        end
        local keep = math.min(en, 6)
        local start_i = en - keep + 1
        for k = 1, keep do
            extra_ids[k] = ring[(start_i + k - 2) % 6 + 1]
        end
    else
        for id, e in pairs(entities) do
            if type(id) == "number" and e and not e._kr_mp_local and id < LOCAL_ID_BASE then
                if e.hero then
                    cnt_h = cnt_h + 1
                    heroes[cnt_h] = id
                elseif e.enemy then
                    cnt_e = cnt_e + 1
                    enemies[cnt_e] = id
                elseif e.bullet then
                    cnt_b = cnt_b + 1
                    bullets[cnt_b] = id
                elseif e.tower then
                    tower_cnt = tower_cnt + 1
                elseif e.soldier then
                    soldier_cnt = soldier_cnt + 1
                elseif e.modifier then
                    cnt_m = cnt_m + 1
                    mods[cnt_m] = id
                elseif not e.particle_system then
                    en = en + 1
                    extra_ids[en] = id
                end
            end
        end
        if en > 1 then table.sort(extra_ids) end
    end

    local parts = {
        string.format("t=%d ms=%d/%d nc=%d T=%d S=%d",
            tonumber(store.tick) or 0,
            tonumber(store.entities_with_main_script_on_update_count) or 0,
            tonumber(store.entities_with_main_script_on_update_count1) or 0,
            en, tower_cnt, soldier_cnt),
    }
    if en > 0 then
        local nc_tail = {}
        local nc_len = #extra_ids
        local nc_start = math.max(1, nc_len - 5)
        for i = nc_start, nc_len do
            local eid = extra_ids[i]
            local ee = entities[eid]
            nc_tail[#nc_tail + 1] = string.format("#%d:%s", eid, tostring(ee and ee.template_name or "?"))
        end
        parts[#parts + 1] = "NC[" .. table.concat(nc_tail, ",") .. "]"
    end
    append_group_capped(parts, "H", heroes, cnt_h, entities, cap_h, "H", need_sort)
    append_group_capped(parts, "E", enemies, cnt_e, entities, cap_e, "E", need_sort)
    append_group_capped(parts, "B", bullets, cnt_b, entities, cap_b, "B", need_sort)
    append_group_capped(parts, "M", mods, cnt_m, entities, cap_m, "M", need_sort)
    return table.concat(parts, " | ")
end

return state_hash
