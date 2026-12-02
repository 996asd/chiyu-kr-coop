-- KR-MP System-Level Hot-Path Accelerators (Entity Clone, Tween, SSO Pool, Render Animation)
-- Zero-patch runtime hooks preserving 100% deterministic parity with FL 8.2.0 while cutting
-- per-frame GC allocations, O(N) full-entity scans, loadstring compiles, and string.format churn.
local M = {}

local math_ceil = math.ceil
local math_floor = math.floor
local math_min = math.min
local math_max = math.max
local math_pi = math.pi
local math_huge = math.huge
local str_format = string.format

function M.make_fast_deepclone(orig_pairs)
    local function fast_deepclone(t)
        if type(t) ~= "table" then
            return t
        end
        local out = {}
        for k, v in orig_pairs(t) do
            if type(v) == "table" then
                out[k] = fast_deepclone(v)
            else
                out[k] = v
            end
        end
        return out
    end
    return fast_deepclone
end

-- 1. Bypass all/entity_db.lua:7 stale `local copy = table.deepclone` upvalue in clone_c / add_comps,
--    and trigger lazy tween-bucket resync whenever any script dynamically clones/adds a "tween" component.
function M.install_entity_db_clone_accel(hooks, perf, fast_deepclone)
    local E = require("entity_db")
    if type(E) ~= "table" then return end

    if type(E.clone_c) == "function" then
        hooks.wrap_once(E, "clone_c", "perf_edb_clone", function(orig_clone_c)
            return function(self_e, name)
                local comp = self_e.components and self_e.components[name]
                if not comp then
                    return orig_clone_c(self_e, name)
                end
                if perf and perf.mark_comp_scan_needed then
                    perf.mark_comp_scan_needed(hooks.active_store, name)
                elseif name == "tween" and perf and perf.mark_tween_scan_needed then
                    perf.mark_tween_scan_needed(hooks.active_store)
                end
                return fast_deepclone(comp)
            end
        end)
    end

    if type(E.add_comps) == "function" then
        hooks.wrap_once(E, "add_comps", "perf_edb_clone", function(orig_add_comps)
            return function(self_e, entity, ...)
                if entity == nil or not self_e.components then
                    return orig_add_comps(self_e, entity, ...)
                end
                local n = select("#", ...)
                for i = 1, n do
                    local cname = select(i, ...)
                    local comp = self_e.components[cname]
                    if not comp then
                        return orig_add_comps(self_e, entity, select(i, ...))
                    end
                    entity[cname] = fast_deepclone(comp)
                    if perf and perf.on_add_comp then
                        perf.on_add_comp(hooks.active_store, entity, cname)
                    elseif cname == "tween" and perf and perf.mark_tween_scan_needed then
                        perf.mark_tween_scan_needed(hooks.active_store)
                    end
                end
            end
        end)
    end
end

-- 2. Zero-GC SSO spatial grid reuse + numeric cell loops (no pairs() in reset/filter).
--    Installed BEFORE det_sso so det_sso's canonical (0,0,2048,1280) bounds and ascending e.id sort sit outside.
local function sso_filter_fast(self_s, orig_filter, out, name, x, y, range, filter_fn)
    local g = self_s.bb_grids and self_s.bb_grids[name]
    if not g then
        return orig_filter(self_s, out, name, x, y, range, filter_fn)
    end
    local box, boy, bstep = g.x, g.y, self_s.bb_step
    local ix0 = math_max(g.min_ix, math_ceil((x - range - box) / bstep))
    local ix1 = math_min(g.max_ix, math_ceil((x + range - box) / bstep))
    local iy0 = math_max(g.min_iy, math_ceil((y - range - boy) / bstep))
    local iy1 = math_min(g.max_iy, math_ceil((y + range - boy) / bstep))
    local gg = g.grid
    local out_n = #out
    if filter_fn then
        for ix = ix0, ix1 do
            local col = gg[ix]
            if col then
                for iy = iy0, iy1 do
                    local cell = col[iy]
                    if cell then
                        for k = 1, #cell do
                            local v = cell[k]
                            if v and filter_fn(k, v) then
                                out_n = out_n + 1
                                out[out_n] = v
                            end
                        end
                    end
                end
            end
        end
    else
        for ix = ix0, ix1 do
            local col = gg[ix]
            if col then
                for iy = iy0, iy1 do
                    local cell = col[iy]
                    if cell then
                        for k = 1, #cell do
                            local v = cell[k]
                            if v then
                                out_n = out_n + 1
                                out[out_n] = v
                            end
                        end
                    end
                end
            end
        end
    end
end

function M.install_sso_core(hooks)
    local ok_sso, SSO = pcall(require, "klove.sso")
    if not ok_sso or type(SSO) ~= "table" then
        ok_sso, SSO = pcall(require, "sso")
    end
    if not ok_sso or type(SSO) ~= "table" or not SSO.bb_mode then
        return
    end

    hooks.wrap_once(SSO, "reset", "perf_sso", function()
        return function(self_s, entities)
            self_s.bb_all_entities = entities
            local grids = self_s.bb_grids
            local names = self_s._kr_mp_grid_names
            if type(grids) == "table" and names then
                for i = 1, #names do
                    grids[names[i]] = nil
                end
            else
                self_s.bb_grids = {}
            end
        end
    end)

    hooks.wrap_once(SSO, "create", "perf_sso", function()
        return function(self_s, name, x, y, w, h)
            local pool = self_s._kr_mp_grid_pool
            if not pool then
                pool = {}
                self_s._kr_mp_grid_pool = pool
                self_s._kr_mp_grid_names = {}
            end
            local g = pool[name]
            if g then
                local used = g._used_cells
                local ucnt = g._used_count or 0
                for u = 1, ucnt do
                    local cell = used[u]
                    for k = 1, #cell do
                        cell[k] = nil
                    end
                    used[u] = nil
                end
                g._used_count = 0
                g.x, g.y, g.w, g.h = x, y, w, h
                g.min_ix, g.max_ix, g.min_iy, g.max_iy = 0, 0, 0, 0
            else
                g = {
                    x = x, y = y, w = w, h = h,
                    min_ix = 0, max_ix = 0, min_iy = 0, max_iy = 0,
                    grid = {}, name = name, _used_cells = {}, _used_count = 0,
                }
                pool[name] = g
                local names = self_s._kr_mp_grid_names
                names[#names + 1] = name
            end
            if type(self_s.bb_grids) ~= "table" then
                self_s.bb_grids = {}
            end
            self_s.bb_grids[name] = g
            return g
        end
    end)

    hooks.wrap_once(SSO, "insert", "perf_sso", function()
        return function(self_s, g, x, y, v)
            local bstep = self_s.bb_step
            local ix = math_ceil((x - g.x) / bstep)
            local iy = math_ceil((y - g.y) / bstep)
            local gg = g.grid
            local col = gg[ix]
            if not col then
                col = {}
                gg[ix] = col
            end
            local gxy = col[iy]
            if not gxy then
                gxy = {}
                col[iy] = gxy
            end
            local cn = #gxy
            if cn == 0 and g._used_cells then
                local u = (g._used_count or 0) + 1
                g._used_count = u
                g._used_cells[u] = gxy
            end
            gxy[cn + 1] = v
            if ix < g.min_ix then g.min_ix = ix end
            if ix > g.max_ix then g.max_ix = ix end
            if iy < g.min_iy then g.min_iy = iy end
            if iy > g.max_iy then g.max_iy = iy end
        end
    end)

    hooks.wrap_once(SSO, "filter", "perf_sso", function(orig_filter)
        return function(self_s, out, name, x, y, range, filter_fn)
            return sso_filter_fast(self_s, orig_filter, out, name, x, y, range, filter_fn)
        end
    end)
end

-- 3. sys.sso:on_update scans freshly-compacted comp_health (~180 entities) instead of all store.entities (833+)
local function install_sso_sim_fastpath(hooks, S_sys, perf)
    local sso_sys = S_sys and S_sys.sso
    if not sso_sys or type(sso_sys.on_update) ~= "function" then return end
    local SSO = hooks.sso_ref or package.loaded["klove.sso"] or package.loaded["sso"]
    if type(SSO) ~= "table" or not SSO.bb_mode then return end

    hooks.wrap_once(sso_sys, "on_update", "perf_sso_upd", function(orig_upd)
        return function(self_s, dt, ts, store)
            if not store or not store._kr_mp_perf_ready then
                return orig_upd(self_s, dt, ts, store)
            end
            SSO:reset(store.entities)
            local vc = store.visible_coords
            local rx = vc.left
            local ry = vc.bottom
            local rw = vc.right - vc.left
            local rh = vc.top - vc.bottom
            local st = SSO:create("targets", rx, ry, rw, rh)
            local bucket = perf.get_comp_bucket(store, "health")
            if bucket then
                for i = 1, #bucket do
                    local e = bucket[i]
                    if not e.pending_removal and e.health and e.vis and e.pos then
                        SSO:insert(st, e.pos.x, e.pos.y, e)
                    end
                end
            end
        end
    end)
end

-- 4. Cached loadstring compilation in sys.tween:on_insert + zero-table-alloc sys.tween:on_update
local tween_expr_cache = {}

local function tween_interp_val(fn, s)
    if not fn or fn == "linear" then
        return s
    elseif fn == "quad" then
        return s * s
    elseif fn == "sine" then
        return 0.5 * (1 - math.cos(s * math_pi))
    elseif fn == "step" then
        return 0
    end
    return s
end

local function tween_lerp(a, b, t, fn, V)
    if type(a) == "table" then
        return V.v(tween_lerp(a.x, b.x, t, fn, V), tween_lerp(a.y, b.y, t, fn, V))
    elseif type(a) == "boolean" then
        return a
    end
    return a + (b - a) * tween_interp_val(fn, t)
end

local function step_tween_sprite(e, t, sid, store, km, V)
    local s = e.render.sprites[sid]
    local keys = t.keys
    local klen = #keys
    local ka = keys[1]
    local kb = keys[klen]
    local start_time = ka[1]
    local end_time = kb[1]
    local duration = end_time - start_time
    local time_ref = t.ts or e.tween.ts or s.ts
    local time = store.tick_ts - time_ref

    if t.time_offset then
        time = time + t.time_offset
    end
    if t.loop then
        time = time % duration
    end
    if e.tween.reverse and not t.ignore_reverse then
        time = duration - time
    end
    time = km.clamp(start_time, end_time, time)

    for i = 1, klen do
        local ki = keys[i]
        if time >= ki[1] then
            ka = ki
        end
        if time <= ki[1] then
            kb = ki
            break
        end
    end

    local value
    if ka == kb then
        value = ka[2]
    else
        value = tween_lerp(ka[2], kb[2], (time - ka[1]) / (kb[1] - ka[1]), ka[3] or t.interp, V)
    end

    local pname = t.name
    if t.multiply then
        if type(value) == "boolean" then
            s[pname] = value and s[pname]
        elseif type(value) == "table" then
            s[pname].x = value.x * s[pname].x
            s[pname].y = value.y * s[pname].y
        else
            s[pname] = value * s[pname]
        end
    else
        s[pname] = value
    end

    if t.loop then
        return t.loop
    elseif e.tween.reverse then
        return kb == keys[1]
    else
        return ka == keys[klen]
    end
end

local function step_tween_prop(e, t, store, km, V, orig_next)
    if t.disabled then
        return true
    end
    local sid_spec = t.sprite_id
    if type(sid_spec) == "table" then
        local finished = true
        local sn = #sid_spec
        if sn > 0 and orig_next(sid_spec, sn) == nil then
            for si = 1, sn do
                local f = step_tween_sprite(e, t, sid_spec[si], store, km, V)
                finished = finished and f
            end
        else
            for _, sid in pairs(sid_spec) do
                local f = step_tween_sprite(e, t, sid, store, km, V)
                finished = finished and f
            end
        end
        return finished
    end
    return step_tween_sprite(e, t, sid_spec, store, km, V)
end

local function install_tween_fastpath(hooks, S_sys, perf)
    local tsys = S_sys and S_sys.tween
    if not tsys then return end
    local ok_km, km = pcall(require, "klua.macros")
    local ok_v, V = pcall(require, "klua.vector")
    local ok_u, U = pcall(require, "utils")
    local sim = require("simulation")
    if not (ok_km and ok_v and ok_u and sim) then return end

    local orig_next = hooks.orig_next
    local shared_env = { math = math, U = U, V = V }

    local function eval_tween_expr(expr, entity, store)
        local fn = tween_expr_cache[expr]
        if fn == nil then
            local compiled = loadstring("return " .. expr)
            if not compiled then
                tween_expr_cache[expr] = false
                return nil, false
            end
            tween_expr_cache[expr] = compiled
            fn = compiled
        end
        if fn == false then
            return nil, false
        end
        local prev_this = shared_env.this
        local prev_store = shared_env.store
        shared_env.this = entity
        shared_env.store = store
        setfenv(fn, shared_env)
        local ok_r, res = pcall(fn)
        shared_env.this = prev_this
        shared_env.store = prev_store
        if not ok_r then
            error(res)
        end
        return res, true
    end

    local function eval_prop_keys(p, entity, store)
        local keys = p and p.keys
        if type(keys) ~= "table" then return true end
        for ki = 1, #keys do
            local n = keys[ki]
            if n then
                for i = 1, 2 do
                    local v = n[i]
                    if type(v) == "string" then
                        local val, ok = eval_tween_expr(v, entity, store)
                        if not ok then
                            return false
                        end
                        n[i] = val
                    end
                end
            end
        end
        return true
    end

    if type(tsys.on_insert) == "function" then
        hooks.wrap_once(tsys, "on_insert", "perf_tween_ins", function(orig_ins)
            return function(self_t, entity, store)
                local tw = entity and entity.tween
                if not tw then return true end
                local props = tw.props
                if type(props) ~= "table" then
                    return orig_ins(self_t, entity, store)
                end
                if #props > 0 and orig_next(props, #props) == nil then
                    for pi = 1, #props do
                        if not eval_prop_keys(props[pi], entity, store) then
                            return orig_ins(self_t, entity, store)
                        end
                    end
                else
                    for _, p in pairs(props) do
                        if not eval_prop_keys(p, entity, store) then
                            return orig_ins(self_t, entity, store)
                        end
                    end
                end
                if tw.random_ts then
                    tw.ts = U.frandom(-1 * tw.random_ts, 0)
                end
                return true
            end
        end)
    end

    if type(tsys.on_update) == "function" then
        hooks.wrap_once(tsys, "on_update", "perf_tween_upd", function(orig_upd)
            return function(self_t, dt, ts, store)
                if not store or not store._kr_mp_perf_ready then
                    return orig_upd(self_t, dt, ts, store)
                end
                local bucket = perf.get_comp_bucket(store, "tween")
                if not bucket then
                    return orig_upd(self_t, dt, ts, store)
                end
                local entities = store.entities
                for bi = 1, #bucket do
                    local e = bucket[bi]
                    local tw = e and entities[e.id] == e and e.tween
                    if tw and not tw.disabled then
                        local finished = true
                        local props = tw.props
                        if #props > 0 and orig_next(props, #props) == nil then
                            for pi = 1, #props do
                                local f = step_tween_prop(e, props[pi], store, km, V, orig_next)
                                finished = finished and f
                            end
                        else
                            for _, t in pairs(props) do
                                local f = step_tween_prop(e, t, store, km, V, orig_next)
                                finished = finished and f
                            end
                        end
                        if finished then
                            if tw.remove then
                                sim:queue_remove_entity(e)
                            end
                            if tw.run_once then
                                tw.disabled = true
                            end
                        end
                    end
                end
            end
        end)
    end
end

-- 5. animation_db:fni frame-name string cache + compact sys.render:on_update (zero string.format / concat churn)
local function wrap_animation_db_fni(hooks, A)
    if type(A) ~= "table" or type(A.fni) ~= "function" then return end
    hooks.wrap_once(A, "fni", "perf_anim_fni", function(orig_fni)
        return function(self_a, animation, time_offset, loop, fps, tick_length)
            local a = animation
            if type(a) ~= "table" then
                return orig_fni(self_a, animation, time_offset, loop, fps, tick_length)
            end
            local frames = a.frames
            if not frames then
                -- Let original build & cache a.frames cleanly
                return orig_fni(self_a, a, time_offset, loop, fps, tick_length)
            end
            local len = #frames
            if len == 0 then
                return orig_fni(self_a, a, time_offset, loop, fps, tick_length)
            end

            local fnames = a._kr_mp_fnames
            if not fnames or a._kr_mp_prefix ~= a.prefix or a._kr_mp_frames ~= frames then
                fnames = {}
                a._kr_mp_fnames = fnames
                a._kr_mp_prefix = a.prefix
                a._kr_mp_frames = frames
            end

            local afps = fps or self_a.fps
            local atl = tick_length or self_a.tick_length
            local eps = 1e-09
            local elapsed_frames = math_ceil(time_offset * afps + eps)
            local next_elapsed = math_ceil((time_offset + atl) * afps + eps)
            local runs = math_floor((next_elapsed - 1) / len)
            if runs < 0 then runs = 0 end

            local idx
            if loop then
                idx = math_floor(time_offset * afps + eps) % len + 1
            else
                if elapsed_frames < 1 then
                    idx = 1
                elseif elapsed_frames > len then
                    idx = len
                else
                    idx = elapsed_frames
                end
            end

            local fn = fnames[idx]
            if not fn then
                fn = str_format("%s_%04i", a.prefix, frames[idx])
                fnames[idx] = fn
            end
            return fn, runs, idx
        end
    end)
end

local function eval_anim_inline(A, a, s, ts, def_fps, def_tl)
    local frames = a.frames
    local fnames = a._kr_mp_fnames
    if frames and fnames and a._kr_mp_prefix == a.prefix and a._kr_mp_frames == frames then
        local len = #frames
        if len > 0 then
            local to = ts - s.ts + (s.time_offset or 0)
            local afps = s.fps or def_fps
            local elapsed = math_ceil(to * afps + 1e-09)
            local next_e = math_ceil((to + def_tl) * afps + 1e-09)
            local runs = math_floor((next_e - 1) / len)
            if runs < 0 then runs = 0 end
            local idx
            if s.loop then
                idx = math_floor(to * afps + 1e-09) % len + 1
            elseif elapsed < 1 then
                idx = 1
            elseif elapsed > len then
                idx = len
            else
                idx = elapsed
            end
            local fn = fnames[idx]
            if not fn then
                fn = str_format("%s_%04i", a.prefix, frames[idx])
                fnames[idx] = fn
            end
            return fn, runs, idx
        end
    end
    return A:fni(a, ts - s.ts + (s.time_offset or 0), s.loop, s.fps)
end

-- 2-level interned animation-name caches: ZERO extra keys added onto sprite tables (avoids sprite hash rehash!)
local anim_pair_cache = {}
local anim_suf_cache = {}

local function resolve_anim_name(prefix, name, anim_suf, adb)
    local base_name
    if prefix then
        local pt = anim_pair_cache[prefix]
        if not pt then
            pt = {}
            anim_pair_cache[prefix] = pt
        end
        base_name = pt[name]
        if not base_name then
            base_name = prefix .. "_" .. name
            pt[name] = base_name
        end
    else
        base_name = name
    end
    if anim_suf and base_name then
        local st = anim_suf_cache[base_name]
        if not st then
            st = {}
            anim_suf_cache[base_name] = st
        end
        local cand = st[anim_suf]
        if not cand then
            cand = base_name .. anim_suf
            st[anim_suf] = cand
        end
        if adb[cand] ~= nil then
            return cand
        end
    end
    return base_name
end

local function install_render_anim_fastpath(hooks, S_sys, perf)
    local ok_a, A = pcall(require, "animation_db")
    if ok_a and type(A) == "table" then
        wrap_animation_db_fni(hooks, A)
    end
    local Ak = package.loaded["klove.animation_db"]
    if type(Ak) == "table" and Ak ~= A then
        wrap_animation_db_fni(hooks, Ak)
    end

    local rsys = S_sys and S_sys.render
    if not (ok_a and type(A) == "table" and rsys and type(rsys.on_update) == "function") then
        return
    end

    hooks.wrap_once(rsys, "on_update", "perf_render_upd", function(orig_upd)
        return function(self_r, dt, ts, store)
            if not store or not store._kr_mp_perf_ready then
                return orig_upd(self_r, dt, ts, store)
            end
            local bucket = perf.get_comp_bucket(store, "render")
            if not bucket then
                return orig_upd(self_r, dt, ts, store)
            end
            local adb = A.db
            local def_fps = A.fps
            local def_tl = A.tick_length
            for bi = 1, #bucket do
                local e = bucket[bi]
                local render = e.render
                if render then
                    local sprites = render.sprites
                    local anim_suf = e.animation_suffix
                    for si = 1, #sprites do
                        local s = sprites[si]
                        if s._render_state_ts ~= ts then
                            local last_runs = s.runs
                            local fn, runs, idx
                            local is_animated = s.animation or s.animated
                            if s.animation then
                                fn, runs, idx = eval_anim_inline(A, s.animation, s, ts, def_fps, def_tl)
                            elseif s.animated then
                                local full_name = resolve_anim_name(s.prefix, s.name, anim_suf, adb)
                                local a = adb[full_name]
                                if a then
                                    fn, runs, idx = eval_anim_inline(A, a, s, ts, def_fps, def_tl)
                                else
                                    fn, runs, idx = A:fn(full_name, ts - s.ts + (s.time_offset or 0), s.loop, s.fps)
                                end
                                s.frame_name = fn
                            else
                                fn = s.name
                            end

                            local animation_missing = is_animated and not fn
                            s.runs = animation_missing and math_huge or runs or 0
                            s.frame_idx = idx or 1
                            s._animation_missing = animation_missing or nil

                            if s.sync_idx then
                                s.sync_flag = (s.frame_idx == s.sync_idx)
                            elseif s.sync_flag == nil then
                                s.sync_flag = (s.frame_idx == 1)
                            else
                                s.sync_flag = (last_runs ~= s.runs)
                            end

                            if s.hide_after_runs and (s.runs or 0) >= s.hide_after_runs then
                                s.hidden = true
                            end

                            s._render_state_ts = ts
                            s._render_frame_name = fn
                        end
                    end
                end
            end
        end
    end)
end

-- 6. Direct array fast-path for table.filter(store.entities / compact index arrays) & E:filter / filter_iter
function M.install_table_filter_fastpath(hooks)
    pcall(require, "klua.table")
    if type(table.filter) ~= "function" then return end
    hooks.wrap_once(table, "filter", "perf_tfilter", function(orig_filter)
        return function(t, filter)
            local st = hooks.active_store
            if st then
                if t == st.entities then
                    local ids = hooks.entity_ids
                    local out = {}
                    local r = 0
                    for i = 1, #ids do
                        local id = ids[i]
                        local v = t[id]
                        if v ~= nil and filter(id, v) then
                            r = r + 1
                            out[r] = v
                        end
                    end
                    return out
                elseif st._kr_mp_ordered_set and st._kr_mp_ordered_set[t] then
                    local out = {}
                    local r = 0
                    for i = 1, #t do
                        local v = t[i]
                        if v ~= nil and filter(v.id, v) then
                            r = r + 1
                            out[r] = v
                        end
                    end
                    return out
                end
            end
            return orig_filter(t, filter)
        end
    end)
end

function M.filter_entities(hooks, perf, entities, c1, c2, c3, c4, c5)
    local st = hooks.active_store
    local bucket = perf.pick_smallest_bucket(st, c1, c2, c3, hooks.entity_ids)
    local result = {}
    local r = 0
    if bucket then
        for i = 1, #bucket do
            local e = bucket[i]
            if e and entities[e.id] == e
                and (not c1 or e[c1]) and (not c2 or e[c2]) and (not c3 or e[c3])
                and (not c4 or e[c4]) and (not c5 or e[c5]) then
                r = r + 1
                result[r] = e
            end
        end
        return result
    end
    local ids = hooks.entity_ids
    for i = 1, #ids do
        local e = entities[ids[i]]
        if e and (not c1 or e[c1]) and (not c2 or e[c2]) and (not c3 or e[c3])
            and (not c4 or e[c4]) and (not c5 or e[c5]) then
            r = r + 1
            result[r] = e
        end
    end
    return result
end

-- Bucket-accelerated E:filter_iter:
-- 1) Single-component hit on health/timed/nav_path/tower/particle_system/render/tween -> zero-closure stateless iterator!
-- 2) Multi-component hit -> scans only the smallest matching compact bucket in ascending e.id order.
-- 3) Unbucketed fallback -> ascending hooks.entity_ids scan.
function M.filter_entities_iter(hooks, perf, entities, c1, c2, c3)
    local st = hooks.active_store
    if st and entities == st.entities and st._kr_mp_perf_ready then
        if c1 ~= nil and c2 == nil and c3 == nil and perf.get_single_bucket_iter then
            local it, state, init = perf.get_single_bucket_iter(st, c1, hooks.entity_ids)
            if it then
                return it, state, init
            end
        else
            local bucket = perf.pick_smallest_bucket(st, c1, c2, c3, hooks.entity_ids)
            if bucket then
                local idx, n = 0, #bucket
                local function next_b()
                    while idx < n do
                        idx = idx + 1
                        local e = bucket[idx]
                        if e and entities[e.id] == e
                            and (not c1 or e[c1]) and (not c2 or e[c2]) and (not c3 or e[c3]) then
                            return e.id, e
                        end
                    end
                    return nil
                end
                return next_b, entities, nil
            end
        end
    end
    local ids = hooks.entity_ids
    local idx, n = 0, #ids
    local function next_e()
        while idx < n do
            idx = idx + 1
            local id = ids[idx]
            local e = entities[id]
            if e and (not c1 or e[c1]) and (not c2 or e[c2]) and (not c3 or e[c3]) then
                return id, e
            end
        end
        return nil
    end
    return next_e, entities, nil
end

-- 7. Exact same-tick AABB pre-filter for non-SSO range searches (zero 1-tick lag, zero GC via pooled buffers)
function M.wrap_entities_aabb_swap(hooks, tbl, fn_names, tag, getter, has_prediction_arg)
    local is_enemy_swap = (tag == "perf_u_enemy")
    for i = 1, #fn_names do
        local fn_name = fn_names[i]
        if type(tbl[fn_name]) == "function" then
            hooks.wrap_once(tbl, fn_name, tag, function(orig_fn)
                return function(entities, origin, min_range, max_range, a5, a6, a7, a8, a9, a10)
                    local st = hooks.active_store
                    if st and entities == st.entities and st._kr_mp_perf_ready
                        and not (is_enemy_swap and hooks.is_possession_context and hooks.is_possession_context(st)) then
                        local compact = getter(st)
                        if compact then
                            local use_aabb = type(origin) == "table" and origin.x and origin.y
                                and type(max_range) == "number" and max_range < 750
                                and (not has_prediction_arg or not a5)
                            if use_aabb then
                                local depth = (st._kr_mp_aabb_depth or 0) + 1
                                local pool = st._kr_mp_aabb_pool
                                local buf = pool and pool[depth]
                                if buf then
                                    local ox, oy = origin.x, origin.y
                                    local r = max_range
                                    local w = 0
                                    for j = 1, #compact do
                                        local e = compact[j]
                                        local p = e.pos
                                        if p then
                                            local dx = p.x - ox
                                            if dx <= r and dx >= -r then
                                                local dy = p.y - oy
                                                if dy <= r and dy >= -r then
                                                    w = w + 1
                                                    buf[w] = e
                                                end
                                            end
                                        end
                                    end
                                    if w == 0 then
                                        return orig_fn(st._kr_mp_aabb_empty, origin, min_range, max_range, a5, a6, a7, a8, a9, a10)
                                    end
                                    st._kr_mp_aabb_depth = depth
                                    local r1, r2, r3 = orig_fn(buf, origin, min_range, max_range, a5, a6, a7, a8, a9, a10)
                                    for j = 1, w do buf[j] = nil end
                                    st._kr_mp_aabb_depth = depth - 1
                                    return r1, r2, r3
                                end
                            end
                            return orig_fn(compact, origin, min_range, max_range, a5, a6, a7, a8, a9, a10)
                        end
                    end
                    return orig_fn(entities, origin, min_range, max_range, a5, a6, a7, a8, a9, a10)
                end
            end)
        end
    end
end

function M.install_possession_hooks(hooks, perf)
    local PS = package.loaded["possession_skill"]
    if type(PS) ~= "table" then return end

    if type(PS.convert_enemy) == "function" then
        hooks.wrap_once(PS, "convert_enemy", "perf_poss", function(orig_conv)
            return function(entity, permanent)
                local ok = orig_conv(entity, permanent)
                if ok and perf and perf.sync_entity_faction then
                    perf.sync_entity_faction(hooks.active_store, entity)
                end
                return ok
            end
        end)
    end

    if type(PS.restore_enemy) == "function" then
        hooks.wrap_once(PS, "restore_enemy", "perf_poss", function(orig_rest)
            return function(entity, store)
                local res = orig_rest(entity, store)
                if perf and perf.sync_entity_faction then
                    perf.sync_entity_faction(store or hooks.active_store, entity)
                end
                return res
            end
        end)
    end

    if type(PS.install) == "function" then
        hooks.wrap_once(PS, "install", "perf_poss", function(orig_inst)
            return function(...)
                local res = orig_inst(...)
                if hooks and hooks.refresh_runtime_hooks then
                    hooks:refresh_runtime_hooks()
                elseif perf and perf.install_util_hooks then
                    perf.install_util_hooks(hooks)
                end
                return res
            end
        end)
    end
end

function M.install_sim_systems(hooks, S_sys, perf)
    install_sso_sim_fastpath(hooks, S_sys, perf)
    install_tween_fastpath(hooks, S_sys, perf)
    install_render_anim_fastpath(hooks, S_sys, perf)
end

return M
