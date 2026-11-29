-- KR-MP Global Determinism Hooks
-- Ensures canonical iteration order (pairs/filter/SSO), dual entity ID spaces,
-- visual sound PRNG isolation, A* cache bypass, comic skip, and deterministic slot loading.
local prng = require("kr_mp.prng")

local M = {}

local function sorted_entities_pairs(hooks, entities)
    local ids = hooks.entity_ids
    local idx = 0
    local n = #ids
    local function iter()
        while idx < n do
            idx = idx + 1
            local id = ids[idx]
            local e = entities[id]
            if e ~= nil then
                return id, e
            end
        end
        return nil
    end
    return iter, entities, nil
end

local function sorted_waves_pairs(hooks, waves_tbl)
    local list = {}
    local n = 0
    for k in hooks.orig_pairs(waves_tbl) do
        n = n + 1
        list[n] = k
    end
    table.sort(list, function(a, b)
        return (hooks.co_seq[a] or 0) < (hooks.co_seq[b] or 0)
    end)
    local idx = 0
    local function iter()
        idx = idx + 1
        local k = list[idx]
        if k ~= nil then
            return k, waves_tbl[k]
        end
        return nil
    end
    return iter, waves_tbl, nil
end

local function sorted_string_pairs(hooks, tbl)
    local list = {}
    local n = 0
    for k in hooks.orig_pairs(tbl) do
        n = n + 1
        list[n] = k
    end
    table.sort(list, function(a, b)
        return tostring(a) < tostring(b)
    end)
    local idx = 0
    local function iter()
        idx = idx + 1
        local k = list[idx]
        if k ~= nil then
            return k, tbl[k]
        end
        return nil
    end
    return iter, tbl, nil
end

local sso_sorted_cache = setmetatable({}, { __mode = "k" })

local KEY_TYPE_RANK = {
    number = 1,
    string = 2,
    boolean = 3,
    thread = 4,
    table = 5,
    ["function"] = 6,
    userdata = 7,
    cdata = 8,
}

local function safe_key_str(k)
    if type(k) == "table" then
        local mt = getmetatable(k)
        if type(mt) == "table" and rawget(mt, "__tostring") ~= nil then
            return "table_mt"
        end
    end
    return tostring(k)
end

local function make_det_key_lt(hooks)
    local co_seq = hooks.co_seq
    return function(a, b)
        if a == b then return false end
        local ta, tb = type(a), type(b)
        if ta ~= tb then
            return (KEY_TYPE_RANK[ta] or 9) < (KEY_TYPE_RANK[tb] or 9)
        end
        if ta == "number" or ta == "string" then
            return a < b
        elseif ta == "boolean" then
            return (not a) and b
        elseif ta == "thread" then
            local sa, sb = co_seq[a] or 0, co_seq[b] or 0
            if sa ~= sb then return sa < sb end
            return tostring(a) < tostring(b)
        elseif ta == "table" then
            local ia = rawget(a, "id")
            local ib = rawget(b, "id")
            if type(ia) ~= "number" then ia = nil end
            if type(ib) ~= "number" then ib = nil end
            if ia ~= nil or ib ~= nil then
                if ia == nil then return false end
                if ib == nil then return true end
                if ia ~= ib then return ia < ib end
            end
            local na = rawget(a, "name")
            local nb = rawget(b, "name")
            if type(na) ~= "string" then na = nil end
            if type(nb) ~= "string" then nb = nil end
            if na ~= nil or nb ~= nil then
                if na == nil then return false end
                if nb == nil then return true end
                if na ~= nb then return na < nb end
            end
            local tna = rawget(a, "template_name")
            local tnb = rawget(b, "template_name")
            if type(tna) ~= "string" then tna = nil end
            if type(tnb) ~= "string" then tnb = nil end
            if tna ~= nil or tnb ~= nil then
                if tna == nil then return false end
                if tnb == nil then return true end
                if tna ~= tnb then return tna < tnb end
            end
            return safe_key_str(a) < safe_key_str(b)
        end
        return tostring(a) < tostring(b)
    end
end

-- Universal deterministic pairs() for arbitrary simulation tables (e.g., this.powers, this.hero.skills,
-- modifiers, table.filter/keys/find/maxv/minv). Zero allocation fast-path for empty, 1-key, and dense 1..N arrays.
local function sorted_generic_pairs(hooks, tbl, det_key_lt)
    local orig_next = hooks.orig_next
    local k1 = orig_next(tbl)
    if k1 == nil then
        return orig_next, tbl, nil
    end
    local k2 = orig_next(tbl, k1)
    if k2 == nil then
        return orig_next, tbl, nil
    end
    local list = nil
    local n = 0
    if k1 == 1 and k2 == 2 then
        local expected = 2
        local k = k2
        while true do
            k = orig_next(tbl, k)
            if k == nil then
                return orig_next, tbl, nil
            end
            expected = expected + 1
            if k ~= expected then
                list = {}
                for i = 1, expected - 1 do
                    list[i] = i
                end
                n = expected
                list[n] = k
                break
            end
        end
        while true do
            k = orig_next(tbl, k)
            if k == nil then break end
            n = n + 1
            list[n] = k
        end
    else
        list = { k1, k2 }
        n = 2
        local k = k2
        while true do
            k = orig_next(tbl, k)
            if k == nil then break end
            n = n + 1
            list[n] = k
        end
    end
    hooks._in_det_pairs = true
    local ok_s = pcall(table.sort, list, det_key_lt)
    hooks._in_det_pairs = false
    if not ok_s then
        table.sort(list, function(a, b) return safe_key_str(a) < safe_key_str(b) end)
    end
    local idx = 0
    local function iter()
        while idx < n do
            idx = idx + 1
            local k = list[idx]
            local v = tbl[k]
            if v ~= nil then
                return k, v
            end
        end
        return nil
    end
    return iter, tbl, nil
end

-- Keep E:create_entity's table.clone/deepclone hot path at native LuaJIT speed (key copy is order-independent)
local function install_fast_table_clone_hooks(hooks)
    pcall(require, "klua.table")
    local orig_pairs = hooks.orig_pairs
    if type(table.clone) == "function" then
        hooks.wrap_once(table, "clone", "det_raw_clone", function()
            return function(t)
                local t2 = {}
                for k, v in orig_pairs(t) do
                    t2[k] = v
                end
                return t2
            end
        end)
    end
    if type(table.deepclone) == "function" then
        hooks.wrap_once(table, "deepclone", "det_raw_clone", function()
            local function fast_deepclone(t)
                if type(t) == "table" then
                    local out = {}
                    for k, v in orig_pairs(t) do
                        out[k] = fast_deepclone(v)
                    end
                    return out
                end
                return t
            end
            return fast_deepclone
        end)
    end
end

-- Make hump.signal dispatch handlers in deterministic registration order instead of function-pointer hash order
local function install_signal_hooks(hooks)
    local ok_sig, sig = pcall(require, "hump.signal")
    if not ok_sig or type(sig) ~= "table" or type(sig.new) ~= "function" then return end
    local sample = sig.new()
    local Reg = getmetatable(sample)
    if type(Reg) ~= "table" or type(Reg.emit) ~= "function" then return end

    local orig_pairs = hooks.orig_pairs
    local reg_orders = setmetatable({}, { __mode = "k" })

    local function get_order_map(self_r)
        local om = reg_orders[self_r]
        if not om then
            om = {}
            reg_orders[self_r] = om
        end
        return om
    end

    local function fn_sort_key(fn)
        if debug and debug.getinfo then
            local info = debug.getinfo(fn, "S")
            if info then
                return string.format("%s:%06d", tostring(info.short_src or ""), tonumber(info.linedefined) or 0)
            end
        end
        return tostring(fn)
    end

    hooks.wrap_once(Reg, "register", "det_sig", function(orig_reg)
        return function(self_r, s, f)
            local map = self_r[s]
            if f ~= nil and map[f] == nil then
                local om = get_order_map(self_r)
                local list = om[s]
                if not list then
                    list = {}
                    om[s] = list
                end
                list[#list + 1] = f
            end
            return orig_reg(self_r, s, f)
        end
    end)

    hooks.wrap_once(Reg, "clear", "det_sig", function(orig_clear)
        return function(self_r, ...)
            local om = reg_orders[self_r]
            if om then
                local args = { ... }
                for i = 1, select("#", ...) do
                    om[args[i]] = nil
                end
            end
            return orig_clear(self_r, ...)
        end
    end)

    hooks.wrap_once(Reg, "emit", "det_sig", function()
        return function(self_r, s, ...)
            local map = rawget(self_r, s)
            if not map then return end
            local om = reg_orders[self_r]
            local list = om and om[s]
            local snap = {}
            local sn = 0
            local seen = {}
            if list then
                local write_i = 0
                for i = 1, #list do
                    local f = list[i]
                    if map[f] ~= nil and not seen[f] then
                        seen[f] = true
                        write_i = write_i + 1
                        list[write_i] = f
                        sn = sn + 1
                        snap[sn] = f
                    end
                end
                for i = write_i + 1, #list do
                    list[i] = nil
                end
            end
            -- Pick up any pre-hook handlers deterministically by source:line
            local extra = nil
            for f in orig_pairs(map) do
                if not seen[f] then
                    if not extra then extra = {} end
                    extra[#extra + 1] = f
                end
            end
            if extra then
                if #extra > 1 then
                    table.sort(extra, function(a, b)
                        local ka, kb = fn_sort_key(a), fn_sort_key(b)
                        if ka ~= kb then return ka < kb end
                        return tostring(a) < tostring(b)
                    end)
                end
                om = get_order_map(self_r)
                if not list then
                    list = {}
                    om[s] = list
                end
                for i = 1, #extra do
                    local f = extra[i]
                    list[#list + 1] = f
                    sn = sn + 1
                    snap[sn] = f
                end
            end
            for i = 1, sn do
                local f = snap[i]
                if map[f] ~= nil then
                    f(...)
                end
            end
        end
    end)

    hooks.wrap_once(Reg, "emitPattern", "det_sig", function()
        return function(self_r, p, ...)
            local names = {}
            for s in orig_pairs(self_r) do
                if type(s) == "string" and s:match(p) then
                    names[#names + 1] = s
                end
            end
            if #names > 1 then table.sort(names) end
            for i = 1, #names do
                self_r:emit(names[i], ...)
            end
        end
    end)
end

local function sorted_sso_pairs(hooks, tbl)
    local gen = hooks.sso_mutation_gen or 0
    local rec = sso_sorted_cache[tbl]
    local list, n
    if rec and rec.gen == gen then
        list = rec.keys
        n = rec.n
    else
        list = {}
        n = 0
        for k in hooks.orig_pairs(tbl) do
            n = n + 1
            list[n] = k
        end
        if n > 1 then
            table.sort(list, function(a, b)
                local ta, tb = type(a), type(b)
                if ta == "number" and tb == "number" then
                    return a < b
                end
                return tostring(a) < tostring(b)
            end)
        end
        sso_sorted_cache[tbl] = { gen = gen, keys = list, n = n }
    end
    local idx = 0
    local function iter()
        while idx < n do
            idx = idx + 1
            local k = list[idx]
            local v = tbl[k]
            if v ~= nil then
                return k, v
            end
        end
        return nil
    end
    return iter, tbl, nil
end

local function install_sso_hooks(hooks)
    local ok_sso, SSO = pcall(require, "klove.sso")
    if not ok_sso or type(SSO) ~= "table" then
        ok_sso, SSO = pcall(require, "sso")
    end
    if not ok_sso or type(SSO) ~= "table" then return end

    hooks.sso_ref = SSO
    hooks.wrap_once(SSO, "reset_p_lists", "det_sso", function(orig_reset_p)
        return function(self_s, ...)
            hooks.sso_mutation_gen = (hooks.sso_mutation_gen or 0) + 1
            return orig_reset_p(self_s, ...)
        end
    end)
    hooks.wrap_once(SSO, "create", "det_sso", function(orig_sso_create)
        return function(self_s, name, x, y, w, h)
            -- Canonical fixed grid origin (0,0) during sync so different aspect ratios produce identical spatial buckets
            if hooks:is_sync_active() then
                return orig_sso_create(self_s, name, 0, 0, 2048, 1280)
            end
            return orig_sso_create(self_s, name, x, y, w, h)
        end
    end)

    hooks.wrap_once(SSO, "filter", "det_sso", function(orig_sso_filter)
        return function(self_s, out, name, x, y, range, filter_fn)
            local prev_n = (type(out) == "table") and #out or 0
            local r = orig_sso_filter(self_s, out, name, x, y, range, filter_fn)
            if hooks:is_sync_active() and type(out) == "table" then
                local new_n = #out
                if new_n - prev_n > 1 then
                    if prev_n == 0 then
                        table.sort(out, function(a, b)
                            return (a and a.id or 0) < (b and b.id or 0)
                        end)
                    else
                        local slice = {}
                        for i = prev_n + 1, new_n do
                            slice[#slice + 1] = out[i]
                        end
                        table.sort(slice, function(a, b)
                            return (a and a.id or 0) < (b and b.id or 0)
                        end)
                        for i = 1, #slice do
                            out[prev_n + i] = slice[i]
                        end
                    end
                end
            end
            return r
        end
    end)
end

local function install_entity_db_hooks(hooks)
    local E = require("entity_db")
    if not E then return end
    local trace_ents = (os.getenv("KR_MP_TRACE_ENTITIES") == "1")
    local trace_from = tonumber(os.getenv("KR_MP_TRACE_TICK_FROM") or "290") or 290
    local trace_to = tonumber(os.getenv("KR_MP_TRACE_TICK_TO") or "400") or 400

    hooks.wrap_once(E, "create_entity", "det_edb", function(orig_create_entity)
        return function(self_e, t)
            local use_local = (hooks.local_entity_depth > 0)
                or hooks.is_local_template(t)
                or (hooks.sim_exec_depth == 0 and hooks:is_sync_active())
            if use_local then
                local saved_last_id = self_e.last_id
                local out = orig_create_entity(self_e, t)
                self_e.last_id = saved_last_id
                if out then
                    hooks.local_entity_id = hooks.local_entity_id + 1
                    out.id = hooks.local_entity_id
                    out._kr_mp_local = true
                end
                if trace_ents and hooks.active_store and hooks.boot then
                    local tk = hooks.active_store.tick or 0
                    if tk >= trace_from and tk <= trace_to then
                        hooks.boot:log("TRACE_ENT [LOCAL] tick=%d tpl=%s id=%s last_id=%s sim_d=%d loc_d=%d",
                            tk, tostring(out and out.template_name or t), tostring(out and out.id),
                            tostring(self_e.last_id), hooks.sim_exec_depth, hooks.local_entity_depth)
                    end
                end
                return out
            end
            local out = orig_create_entity(self_e, t)
            if trace_ents and hooks.active_store and hooks.boot then
                local tk = hooks.active_store.tick or 0
                if tk >= trace_from and tk <= trace_to then
                    hooks.boot:log("TRACE_ENT [SIM]   tick=%d tpl=%s id=%s last_id=%s ps=%s timed=%s tween=%s",
                        tk, tostring(out and out.template_name or t), tostring(out and out.id),
                        tostring(self_e.last_id), tostring(out and out.particle_system ~= nil),
                        tostring(out and out.timed ~= nil), tostring(out and out.tween ~= nil))
                end
            end
            return out
        end
    end)

    hooks.wrap_once(E, "clone_entity", "det_edb", function(orig_clone_entity)
        return function(self_e, e)
            local use_local = (hooks.local_entity_depth > 0)
                or (e and e._kr_mp_local)
                or hooks.is_local_template(e)
                or (hooks.sim_exec_depth == 0 and hooks:is_sync_active())
            if use_local then
                local saved_last_id = self_e.last_id
                local saved_eid = e and e.id
                local out = orig_clone_entity(self_e, e)
                self_e.last_id = saved_last_id
                if e and saved_eid ~= nil then
                    e.id = saved_eid
                end
                if out then
                    hooks.local_entity_id = hooks.local_entity_id + 1
                    out.id = hooks.local_entity_id
                    out._kr_mp_local = true
                end
                return out
            end
            return orig_clone_entity(self_e, e)
        end
    end)

    hooks.wrap_once(E, "filter", "det_edb", function(orig_filter)
        return function(self_e, entities, ...)
            local st = hooks.active_store
            if st and entities == st.entities then
                local comps = { ... }
                local ncomp = #comps
                local result = {}
                local ids = hooks.entity_ids
                local r = 0
                for i = 1, #ids do
                    local e = entities[ids[i]]
                    if e then
                        local ok = true
                        for c = 1, ncomp do
                            if not e[comps[c]] then
                                ok = false
                                break
                            end
                        end
                        if ok then
                            r = r + 1
                            result[r] = e
                        end
                    end
                end
                return result
            end
            return orig_filter(self_e, entities, ...)
        end
    end)

    hooks.wrap_once(E, "filter_iter", "det_edb", function(orig_filter_iter)
        return function(self_e, entities, c1, c2, c3)
            local st = hooks.active_store
            if st and entities == st.entities then
                local ids = hooks.entity_ids
                local idx = 0
                local n = #ids
                local function next_e()
                    while idx < n do
                        idx = idx + 1
                        local id = ids[idx]
                        local e = entities[id]
                        if e then
                            if (not c1 or e[c1]) and (not c2 or e[c2]) and (not c3 or e[c3]) then
                                return id, e
                            end
                        end
                    end
                    return nil
                end
                return next_e, entities, nil
            end
            return orig_filter_iter(self_e, entities, c1, c2, c3)
        end
    end)
end

local function ensure_fl_slot_defaults(hooks, slot)
    if not slot or type(slot) ~= "table" then return slot end
    local want_double = (os.getenv("KR_MP_AUTO_DOUBLE_HERO") == "1")
    if slot.liuhui_hero == nil then
        slot.liuhui_hero = {
            usedoublehero = want_double,
            herolist = { [1] = 53, [2] = 54 },
            rallylist = { 53, 54, 55, 56 },
        }
    else
        if slot.liuhui_hero.usedoublehero == nil then slot.liuhui_hero.usedoublehero = want_double end
        if want_double then slot.liuhui_hero.usedoublehero = true end
        if slot.liuhui_hero.herolist == nil then slot.liuhui_hero.herolist = { [1] = 53, [2] = 54 } end
        if slot.liuhui_hero.rallylist == nil then slot.liuhui_hero.rallylist = { 53, 54, 55, 56 } end
    end
    if slot.liuhui == nil then
        slot.liuhui = {
            use3tower = true,
            use3tower_count = 0,
            tower_generations = { true, true, true, true, true },
            impossiblerate = 1.5,
            cheat = false,
            cheat5 = false,
            cheat6 = false,
            cheat5_special = false,
            cheat5_dragon = false,
            cheathero = false,
            rand_hero = 0,
            rand_tower = 0,
            hero_auto_rally = false,
            g3_hprate = false,
            balance = false,
            enemy_count = 1,
            g5_hero_dark_count = 2,
            cp_mode = false,
        }
    else
        if slot.liuhui.use3tower_count == nil then slot.liuhui.use3tower_count = 0 end
        if slot.liuhui.tower_generations == nil then
            slot.liuhui.tower_generations = { true, true, true, true, true }
        end
        if hooks:is_sync_active() then
            slot.liuhui.rand_hero = 0
            slot.liuhui.rand_tower = 0
            slot.liuhui.hero_auto_rally = false
        end
    end
    if slot.towers == nil or #slot.towers == 0 then
        slot.towers = { 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 }
    end
    if slot.tower_pick == nil or slot.tower_pick > #slot.towers then
        slot.tower_pick = #slot.towers
    end
    if screen_map == nil then
        screen_map = { user_data = slot }
    elseif screen_map.user_data == nil then
        screen_map.user_data = slot
    end
    return slot
end

local function install_misc_determinism_hooks(hooks)
    -- Isolate sound_db RNG from battle simulation PRNG
    local S = require("sound_db")
    hooks.wrap_once(S, "queue", "det_sound", function(orig_s_queue)
        return function(...)
            prng:enter_visual()
            local r1, r2, r3 = orig_s_queue(...)
            prng:exit_visual()
            return r1, r2, r3
        end
    end)

    -- Disable cell-only GR.waypoints_cache so unquantized UI hover/validate never leaks into sim pathing
    local GR = require("grid_db")
    hooks.wrap_once(GR, "find_waypoints", "det_grid", function(orig_find_wp)
        return function(self_gr, from, from_fallback, to, valid_terrains, force_recalc)
            return orig_find_wp(self_gr, from, from_fallback, to, valid_terrains, true)
        end
    end)

    -- Auto-skip campaign intro comics in Co-op / Replay across ALL FL 8.2.0 generations (KR1..KR6)
    for _, lu_mod in ipairs({ "level_utils", "level_utils_5", "level_utils_57", "level_utils_6" }) do
        local ok_lu, LU = pcall(require, lu_mod)
        if ok_lu and LU then
            hooks.wrap_once(LU, "load_level", "det_comic", function(orig_load_level)
                return function(store, name)
                    local lvl = orig_load_level(store, name)
                    if lvl then
                        if lvl._kr_mp_orig_comic_idx == nil and lvl.show_comic_idx ~= nil then
                            lvl._kr_mp_orig_comic_idx = lvl.show_comic_idx
                        end
                        if hooks:is_sync_active() then
                            lvl.show_comic_idx = nil
                        elseif lvl._kr_mp_orig_comic_idx ~= nil then
                            lvl.show_comic_idx = lvl._kr_mp_orig_comic_idx
                        end
                    end
                    return lvl
                end
            end)
        end
    end

    -- Hook storage:load_slot / save_slot so replay & Co-op inject exact initial hero/upgrade snapshot safely
    -- and active-slot lookups (idx == nil) NEVER return nil (prevents FL 8.2.0 game_gui.lua:3599 nil-slot crash!).
    local function make_fallback_slot()
        local ok_t, tpl = pcall(require, "data.slot_template")
        if ok_t and type(tpl) == "table" and table and table.deepclone then
            local ok_c, cloned = pcall(table.deepclone, tpl)
            if ok_c and type(cloned) == "table" then
                return cloned
            end
        end
        return {
            levels = {},
            upgrades = { archers = 0, barracks = 0, mages = 0, rocks = 0, thunder = 0, reinforcements = 0 },
            heroes = { selected = "hero_vesper", status = {} },
            bag = {},
            gems = 0,
            seen = {},
        }
    end

    local storage = require("storage")
    hooks.wrap_once(storage, "load_slot", "det_storage", function(orig_load_slot)
        return function(self_s, idx, force)
            local bypass = hooks.coop and hooks.coop:is_slot_override_bypassed()
            if not bypass then
                if hooks.coop then
                    local mp_snap = hooks.coop:get_slot_override()
                    if mp_snap then
                        return ensure_fl_slot_defaults(hooks, mp_snap)
                    end
                end
                if hooks.replay then
                    local snap = hooks.replay:get_slot_override()
                    if snap then
                        return ensure_fl_slot_defaults(hooks, snap)
                    end
                end
            end
            local res = orig_load_slot(self_s, idx, force)
            if res == nil and idx == nil and not bypass then
                for i = 1, 3 do
                    local cand = orig_load_slot(self_s, i, force)
                    if type(cand) == "table" then
                        self_s.active_slot_idx = i
                        res = cand
                        break
                    end
                end
                if res == nil then
                    res = make_fallback_slot()
                    res._kr_mp_fallback = true
                end
            end
            return ensure_fl_slot_defaults(hooks, res)
        end
    end)

    hooks.wrap_once(storage, "save_slot", "det_storage", function(orig_save_slot)
        return function(self_s, data_table, idx, should_sync)
            local bypass = hooks.coop and hooks.coop:is_slot_override_bypassed()
            if not bypass and ((hooks.coop and hooks.coop:is_active()) or (hooks.replay and hooks.replay:is_replaying())) then
                return true -- never overwrite disk save during Co-op or replay
            end
            if type(data_table) == "table" and data_table._kr_mp_fallback then
                return true -- never persist synthetic fallback slot to disk
            end
            if data_table == nil then
                return false
            end
            return orig_save_slot(self_s, data_table, idx, should_sync)
        end
    end)

    -- Co-op per-player Slot 2 Reinforcements, dual-peer asset preloading & dual G5 branch templates
    local loadout = require("kr_mp.coop_loadout")
    local ok_ps, psel = pcall(require, "power_selection")
    if ok_ps and type(psel) == "table" then
        hooks.wrap_once(psel, "get", "coop_psel", function(orig_get)
            return function(user_data, slot)
                if hooks:is_mp_active() and slot == 2 then
                    local actor = hooks.coop:get_active_power_actor()
                    local spec = hooks.coop:get_player_reinf_spec(actor)
                    if spec and spec.option_id and psel.options and psel.options[spec.option_id] then
                        return psel.options[spec.option_id], spec.option_id
                    end
                end
                return orig_get(user_data, slot)
            end
        end)
        hooks.wrap_once(psel, "get_selected_dependencies", "coop_psel", function(orig_deps)
            return function(user_data)
                local base = orig_deps(user_data)
                if hooks:is_mp_active() then
                    return loadout.merge_power_dependencies(base, psel, hooks.coop)
                end
                return base
            end
        end)
    end

    local ok_gu, gen_up = pcall(require, "generation_upgrades")
    if ok_gu and type(gen_up) == "table" then
        hooks.wrap_once(gen_up, "g4_reinforcement_branch", "coop_reinf_br", function(orig_g4_br)
            return function(user_data)
                local g4_br = hooks:is_mp_active() and hooks.coop:get_active_g4_branch() or nil
                if g4_br then return g4_br end
                return orig_g4_br(user_data)
            end
        end)
        hooks.wrap_once(gen_up, "g5_reinforcement_branch", "coop_reinf_br", function(orig_g5_br)
            return function(user_data)
                local g5_br = hooks:is_mp_active() and hooks.coop:get_active_g5_branch() or nil
                if g5_br then return g5_br end
                return orig_g5_br(user_data)
            end
        end)
    end

    local ok_up, UP = pcall(require, "upgrades")
    if ok_up and type(UP) == "table" then
        hooks.wrap_once(UP, "patch_templates", "coop_up", function(orig_patch)
            return function(self_up, max_level)
                local res = orig_patch(self_up, max_level)
                if hooks:is_mp_active() and hooks.coop.max_tech then
                    loadout.patch_both_g5_reinf_templates()
                end
                return res
            end
        end)
        hooks.wrap_once(UP, "get_upgrade", "coop_up", function(orig_get_u)
            return function(self_up, name)
                local br = (hooks:is_mp_active() and hooks.coop.max_tech) and hooks.coop:get_active_g5_branch() or nil
                if br == "dark" then
                    if name == "reinforcements_shadow_archer" or name == "reinforcements_power_trio_dark" then
                        return (ok_gu and gen_up and gen_up.get and gen_up.get(name)) or orig_get_u(self_up, name)
                    elseif name == "reinforcements_rebel_militia" or name == "reinforcements_power_trio" then
                        return nil
                    end
                elseif br == "royal" then
                    if name == "reinforcements_rebel_militia" or name == "reinforcements_power_trio" then
                        return (ok_gu and gen_up and gen_up.get and gen_up.get(name)) or orig_get_u(self_up, name)
                    elseif name == "reinforcements_shadow_archer" or name == "reinforcements_power_trio_dark" then
                        return nil
                    end
                end
                return orig_get_u(self_up, name)
            end
        end)
    end
    -- Guard FL 8.2.0's screen_credits:destroy() & screen_comics:destroy() against nil self.window.
    -- Original screen_kr1_end / kr2_end / kr3_end / kr5_end / kr1_fa unconditionally call both
    -- screen_comics:destroy() and screen_credits:destroy() even when unloaded during the comic phase
    -- before screen_credits:init() ran, crashing at all/screen_credits.lua:620 (`self.window:destroy()`).
    local function guard_screen_destroy(mod_name)
        local scr = package.loaded[mod_name]
        if type(scr) ~= "table" then return end
        hooks.wrap_once(scr, "destroy", "safe_destroy", function(orig_destroy)
            return function(self_s, ...)
                if not self_s or self_s.window == nil then
                    return
                end
                return orig_destroy(self_s, ...)
            end
        end)
    end
    guard_screen_destroy("screen_credits")
    guard_screen_destroy("screen_comics")

    -- Fast batch game unload + safe non-game screen destroy guard + Co-op director escape guard.
    -- FL 8.2.0's 'slots' screen has show_loading=false, so returning from 'game' -> 'slots' calls
    -- director:unload_item(game, nil) synchronously (~130 purge_atlas + GC cycles = ~14s freeze).
    -- Deferring purge/GC to a single pass cuts War Table return from ~14s to <0.4s.
    local dir = director or package.loaded["director"]
    if type(dir) == "table" then
        hooks.wrap_once(dir, "item_done_callback", "coop_done_guard", function(orig_done_cb)
            return function(self_d, item_name, outcome, ...)
                if hooks:is_mp_active() and item_name == "game" and type(outcome) == "table" then
                    local nxt = tostring(outcome.next_item_name or "")
                    if nxt == "map" or nxt == "kr1_fa" or nxt:sub(-4) == "_end" then
                        if hooks.boot and hooks.boot.log then
                            hooks.boot:log("[COOP] Blocked unexpected game->%s escape in Co-op; keeping match in game screen", nxt)
                        end
                        local st = game and game.store
                        if st and st.game_outcome and st.game_outcome.victory then
                            local ok_sf, sf = pcall(require, "kr_mp.stage_flow")
                            if ok_sf and sf and sf.on_victory_view_shown then
                                pcall(sf.on_victory_view_shown, sf)
                            end
                        end
                        return
                    end
                end
                return orig_done_cb(self_d, item_name, outcome, ...)
            end
        end)

        hooks.wrap_once(dir, "unload_item", "fast_unload", function(orig_unload)
            return function(self_d, item, async)
                guard_screen_destroy("screen_credits")
                guard_screen_destroy("screen_comics")
                if not async and type(item) == "table" and item.item_name == "game" then
                    local ok_idb, I_db = pcall(require, "klove.image_db")
                    local ok_sdb, S_db = pcall(require, "sound_db")
                    local orig_ua = ok_idb and type(I_db) == "table" and I_db.unload_atlas or nil
                    local orig_ug = ok_sdb and type(S_db) == "table" and S_db.unload_group or nil
                    if orig_ua then
                        I_db.unload_atlas = function(self_i, name, ref_scale)
                            return orig_ua(self_i, name, ref_scale, true)
                        end
                    end
                    if orig_ug then
                        S_db.unload_group = function(self_s, name)
                            return orig_ug(self_s, name, true)
                        end
                    end
                    local ok_u, res_u = pcall(orig_unload, self_d, item, async)
                    if orig_ua then I_db.unload_atlas = orig_ua end
                    if orig_ug then S_db.unload_group = orig_ug end
                    if ok_idb and type(I_db) == "table" and I_db.purge_atlas then
                        pcall(I_db.purge_atlas, I_db)
                    end
                    collectgarbage()
                    if not ok_u then error(res_u) end
                    return res_u
                end
                return orig_unload(self_d, item, async)
            end
        end)
    end
end

function M.install(hooks)
    if hooks._determinism_installed then return end
    hooks._determinism_installed = true

    -- 1. Monotonic coroutine tagging
    local orig_co_create = hooks.orig_coroutine_create
    coroutine.create = function(fn)
        local co = orig_co_create(fn)
        hooks.co_counter = hooks.co_counter + 1
        hooks.co_seq[co] = hooks.co_counter
        return co
    end

    -- 2. SSO spatial index determinism
    install_sso_hooks(hooks)

    -- 3. Deterministic pairs(): fast-path store/SSO tables + universal sim-time sorting for all hash tables
    -- (fixes 475+ FL 8.2.0 scripts iterating pairs(this.powers), pairs(this.hero.skills), table.filter/keys, etc.)
    local orig_pairs = hooks.orig_pairs
    local det_key_lt = make_det_key_lt(hooks)
    pairs = function(t)
        if hooks._in_det_pairs or type(t) ~= "table" then
            return orig_pairs(t)
        end
        local st = hooks.active_store
        if st ~= nil then
            if t == st.entities then
                return sorted_entities_pairs(hooks, t)
            elseif t == st.waves_active then
                return sorted_waves_pairs(hooks, t)
            elseif t == st.manual_wave_cos then
                return sorted_string_pairs(hooks, t)
            end
            local sso = hooks.sso_ref
            if sso and sso.persistent_lists then
                local pl = sso.persistent_lists
                if t == pl.alive_enemies or t == pl.graveyards or t == pl.modifiers or t == pl.towers then
                    return sorted_sso_pairs(hooks, t)
                end
            end
            if hooks.sim_exec_depth > 0 and hooks.local_entity_depth == 0 and hooks:is_sync_active() then
                return sorted_generic_pairs(hooks, t, det_key_lt)
            end
        end
        return orig_pairs(t)
    end

    -- 3b. Native-speed raw table.clone/deepclone + deterministic hump.signal dispatch order
    install_fast_table_clone_hooks(hooks)
    install_signal_hooks(hooks)

    -- 4. Entity DB dual ID space + deterministic filter
    install_entity_db_hooks(hooks)

    -- 5. Sound PRNG, Grid cache bypass, Comic skip, Storage snapshot override
    install_misc_determinism_hooks(hooks)
end

return M
