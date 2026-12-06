-- KR-MP Cross-Architecture (Windows x86_64 <-> Android ARM64) Determinism Guards
-- Extracted from hooks_sim_compat.lua so cross-arch math & sort tie-breakers live in one focused module:
--   1. path_db / path_db_123 predict_enemy_node_advance: guard math.ceil(flight_time * speed / avg) with -1e-9
--      so exact-integer ratios (e.g. enemy_fremen 54/6 = 9.0) never jump 9 -> 10 on +1 ULP (9.0000000000000018).
--   2. U.walk across all 8 utils* modules: pure IEEE-754 unit vector (vx/v_len, vy/v_len) instead of libm
--      atan2/cos/sin so Windows UCRT vs Android Bionic never drift enemy/unit coordinates.
--   3. Canonical tie-breakers on path_db:nearest_nodes, U.find_foremost_enemy (including possession_skill),
--      and utils_lh.sort_by_strongest_enemy / sort_by_backmost_enemy across differing LuaJIT versions.
--   4. Pure IEEE-754 deterministic trig (det_sin/det_cos/det_atan2 via det_math.lua) + hump.vector-light
--      rebind, gated by optional room handshake capability `det_trig = 1` for 100% v2.5.13 backward compat.
--   5. Weak-keyed instance registries so modules orphaned by hero_enhance_mod:clear_hero_script_packages()
--      (e.g. U_0 captured by game_scripts-45h.lua across double E:load()) remain 100% guarded.
local det_math = require("kr_mp.det_math")

local M = {}

local math_sqrt = math.sqrt
local math_ceil = math.ceil
local math_floor = math.floor
local math_huge = math.huge
local det_sin = det_math.det_sin
local det_cos = det_math.det_cos
local det_atan2 = det_math.det_atan2
local orig_sin = det_math.orig_sin
local orig_cos = det_math.orig_cos
local orig_atan2 = det_math.orig_atan2
local stable_sort = det_math.stable_sort

local det_trig_active = false

-- Single source of truth for FL 8.2.0 simulation utility module names (re-exported by hooks.lua).
M.FL_UTILS_MODULES = {
    "utils", "utils_123", "utils_4", "utils_5", "utils_57", "utils_6", "utils_pld", "utils_v",
}

-- Single source of truth for FL 8.2.0 possession_skill active context check (re-exported by hooks.lua).
function M.is_possession_context(st)
    if not st then return false end
    if (st._kr_mp_poss_depth or 0) > 0 then return true end
    local dom = st._dominant_entity
    return dom ~= nil and (dom._possession_skill_active == true or dom._possession_skill_effect == true)
end

function M.is_det_trig_active()
    return det_trig_active
end

function M.should_use_det_trig(hooks)
    if not hooks then return false end
    if hooks._force_det_trig == true then return true end
    if hooks._force_det_trig == false then return false end
    if hooks.is_mp_active and hooks:is_mp_active() then
        local cfg = hooks.coop and hooks.coop.cfg
        return type(cfg) == "table" and (cfg.det_trig == 1 or cfg.det_trig == true)
    end
    if hooks.replay and hooks.replay.is_active and hooks.replay:is_active() then
        if os.getenv("KR_MP_DET_TRIG") == "1" then return true end
        local meta = hooks.replay.loaded_rep and hooks.replay.loaded_rep.meta
        if type(meta) == "table" and (meta.det_trig == 1 or meta.det_trig == true) then return true end
        if hooks.replay.det_trig == 1 or hooks.replay.det_trig == true then return true end
    end
    return false
end

function M.set_det_trig_active(enabled)
    local want = (enabled == true)
    if want == det_trig_active then
        if want then
            math.sin = det_sin
            math.cos = det_cos
            math.atan2 = det_atan2
        end
        return det_trig_active
    end
    det_trig_active = want
    if want then
        math.sin = det_sin
        math.cos = det_cos
        math.atan2 = det_atan2
    else
        math.sin = orig_sin
        math.cos = orig_cos
        math.atan2 = orig_atan2
    end
    return det_trig_active
end

function M.sync_det_trig(hooks)
    local want = M.should_use_det_trig(hooks)
    local prev = det_trig_active
    M.set_det_trig_active(want)
    if want ~= prev and hooks and hooks.boot and hooks.boot.log then
        hooks.boot:log("[DET] Pure IEEE-754 deterministic trig %s (det_trig=%s)",
            want and "ACTIVATED" or "RESTORED to native libm", tostring(want))
    end
    return want
end

local seen_path_dbs = setmetatable({}, { __mode = "k" })
local seen_utils = setmetatable({}, { __mode = "k" })
local seen_utils_lh = setmetatable({}, { __mode = "k" })
local seen_vectors = setmetatable({}, { __mode = "k" })

local function install_vector_xarch_guards(hooks, V)
    if type(V) ~= "table" or not (hooks and hooks.wrap_once) then return end
    if type(V.rotate) == "function" then
        hooks.wrap_once(V, "rotate", "det_xarch_vec", function(orig_rot)
            return function(phi, x, y)
                if det_trig_active then
                    local c, s = det_cos(phi), det_sin(phi)
                    return c * x - s * y, s * x + c * y
                end
                return orig_rot(phi, x, y)
            end
        end)
    end
    if type(V.angleTo) == "function" then
        hooks.wrap_once(V, "angleTo", "det_xarch_vec", function(orig_ang)
            return function(x, y, u, v)
                if det_trig_active then
                    if u and v then
                        return det_atan2(y, x) - det_atan2(v, u)
                    end
                    return det_atan2(y, x)
                end
                return orig_ang(x, y, u, v)
            end
        end)
    end
    if type(V.fromPolar) == "function" then
        hooks.wrap_once(V, "fromPolar", "det_xarch_vec", function(orig_fp)
            return function(angle, radius)
                if det_trig_active then
                    return det_cos(angle) * radius, det_sin(angle) * radius
                end
                return orig_fp(angle, radius)
            end
        end)
    end
    if type(V.toPolar) == "function" then
        hooks.wrap_once(V, "toPolar", "det_xarch_vec", function(orig_tp)
            return function(x, y)
                if det_trig_active then
                    return det_atan2(y, x), math_sqrt(x * x + y * y)
                end
                return orig_tp(x, y)
            end
        end)
    end
end

local function quantize_nearest_dist(d)
    if type(d) ~= "number" or d ~= d or d == math_huge then
        return math_huge
    end
    if d == -math_huge then
        return -math_huge
    end
    return math_floor(d * 1e6 + 0.5)
end

local function cmp_nearest_node(a, b)
    local da = quantize_nearest_dist(a and a[4])
    local db = quantize_nearest_dist(b and b[4])
    if da ~= db then return da < db end
    local pi_a, pi_b = (a and a[1]) or 0, (b and b[1]) or 0
    if pi_a ~= pi_b then return pi_a < pi_b end
    local spi_a, spi_b = (a and a[2]) or 0, (b and b[2]) or 0
    if spi_a ~= spi_b then return spi_a < spi_b end
    return ((a and a[3]) or 0) < ((b and b[3]) or 0)
end

M.cmp_nearest_node = cmp_nearest_node

local function install_path_db_xarch_guards(hooks, P)
    if type(P) ~= "table" then return end

    if type(P.predict_enemy_node_advance) == "function" then
        hooks.wrap_once(P, "predict_enemy_node_advance", "det_xarch_pna", function(orig_pna)
            return function(self_p, e, flight_time)
                if not hooks:is_sync_active() then
                    return orig_pna(self_p, e, flight_time)
                end
                if not flight_time then
                    return 0
                elseif flight_time == true then
                    flight_time = 1
                end
                local sp = e and e.motion and e.motion.speed
                local vx, vy = (sp and sp.x) or 0, (sp and sp.y) or 0
                local speed = math_sqrt(vx * vx + vy * vy)
                local avg = self_p.average_node_dist or 6
                local raw = flight_time * speed / avg
                local node_offset = (raw > 1e-9) and math_ceil(raw - 1e-9) or 0
                local path = self_p:path(e.nav_path.pi)
                local max_off = path and (#path - e.nav_path.ni) or 0
                if node_offset < 0 then node_offset = 0 end
                if node_offset > max_off then node_offset = max_off end
                return node_offset
            end
        end)
    end

    if type(P.nearest_nodes) == "function" then
        hooks.wrap_once(P, "nearest_nodes", "det_xarch_nn", function(orig_nn)
            return function(self_p, a1, a2, a3, a4, a5, a6, a7, a8)
                local nodes = orig_nn(self_p, a1, a2, a3, a4, a5, a6, a7, a8)
                if hooks:is_sync_active() and type(nodes) == "table" and #nodes > 1 then
                    stable_sort(nodes, cmp_nearest_node)
                end
                return nodes
            end
        end)
    end
end

local function install_utils_xarch_guards(hooks, U, P_fallback)
    if type(U) ~= "table" then return end

    if type(U.is_inside_ellipse_old) == "function" then
        hooks.wrap_once(U, "is_inside_ellipse_old", "det_xarch_ell", function(orig_ell)
            return function(p, center, radius, aspect)
                if not hooks:is_sync_active() then
                    return orig_ell(p, center, radius, aspect)
                end
                aspect = aspect or 0.7
                if radius == 0 or aspect == 0 then return false end
                local rx = (p.x - center.x) / radius
                local ry = (p.y - center.y) / (radius * aspect)
                return rx * rx + ry * ry <= 1
            end
        end)
    end

    if type(U.walk) == "function" then
        hooks.wrap_once(U, "walk", "det_xarch_walk", function(orig_walk)
            return function(e, dt, accel, unsnapped)
                if not hooks:is_sync_active() then
                    return orig_walk(e, dt, accel, unsnapped)
                end
                local m = e.motion
                if m.arrived then return true end
                local pos = e.pos
                local vx = m.dest.x - pos.x
                local vy = m.dest.y - pos.y
                local v_len = math_sqrt(vx * vx + vy * vy)
                if accel then
                    m.max_speed = m.max_speed + accel * dt
                end
                if m.accel and m.speed_limit and m.max_speed < m.speed_limit then
                    local ns = m.max_speed + m.accel * dt
                    if ns < 0 then ns = 0 elseif ns > m.speed_limit then ns = m.speed_limit end
                    m.max_speed = ns
                end
                local step = m.max_speed * dt
                local nx, ny = 1, 0
                if v_len > 0 then
                    nx, ny = vx / v_len, vy / v_len
                end
                if v_len <= step then
                    if unsnapped then
                        pos.x = pos.x + step * nx
                        pos.y = pos.y + step * ny
                    else
                        pos.x, pos.y = m.dest.x, m.dest.y
                    end
                    m.speed.x, m.speed.y = 0, 0
                    m.arrived = true
                    return true
                end
                if e.heading then
                    e.heading.angle = det_trig_active and det_atan2(vy, vx) or orig_atan2(vy, vx)
                end
                local move = (step < v_len) and step or v_len
                local sx, sy = move * nx, move * ny
                pos.x = pos.x + sx
                pos.y = pos.y + sy
                m.speed.x, m.speed.y = sx / dt, sy / dt
                m.arrived = false
                return false
            end
        end)
    end

    if type(U.find_foremost_enemy) == "function" then
        local function cmp_ffe_det(e1, e2)
            local n1 = e1.__ffe_ntg or 0
            local n2 = e2.__ffe_ntg or 0
            if n1 ~= n2 then return n1 < n2 end
            return (e1.id or 0) < (e2.id or 0)
        end
        hooks.wrap_once(U, "find_foremost_enemy", "det_xarch_ffe", function(orig_ffe)
            return function(entities, origin, a3, a4, a5, a6, a7, a8, a9, a10)
                local first, enemies, ppos = orig_ffe(entities, origin, a3, a4, a5, a6, a7, a8, a9, a10)
                if hooks:is_sync_active() and type(enemies) == "table" and #enemies > 1 and enemies[1] then
                    if M.is_possession_context(hooks.active_store) then
                        if type(origin) == "table" and origin.x and origin.y then
                            local ox, oy = origin.x, origin.y
                            stable_sort(enemies, function(e1, e2)
                                local p1, p2 = e1 and e1.pos, e2 and e2.pos
                                local d1 = p1 and ((p1.x - ox) * (p1.x - ox) + (p1.y - oy) * (p1.y - oy)) or math.huge
                                local d2 = p2 and ((p2.x - ox) * (p2.x - ox) + (p2.y - oy) * (p2.y - oy)) or math.huge
                                if d1 ~= d2 then return d1 < d2 end
                                return (e1 and e1.id or 0) < (e2 and e2.id or 0)
                            end)
                            first = enemies[1]
                            if first and first.pos then
                                ppos = { x = first.pos.x, y = first.pos.y }
                            end
                        end
                    elseif enemies[1].nav_path ~= nil or enemies[1].__ffe_ntg ~= nil then
                        local P = P_fallback or package.loaded["path_db"]
                        if P and P.nodes_to_goal then
                            for i = 1, #enemies do
                                local e = enemies[i]
                                if e and e.nav_path then
                                    local np = e.nav_path
                                    e.__ffe_ntg = P:nodes_to_goal(np.pi, np.spi, np.ni)
                                end
                            end
                        end
                        stable_sort(enemies, cmp_ffe_det)
                        first = enemies[1]
                        ppos = first and first.__ffe_pos or ppos
                    end
                end
                return first, enemies, ppos
            end
        end)
    end

    -- Canonical e.id tie-breakers on remaining unstable table.sort targeting helpers across all 8 FL utils* modules.
    if type(U.find_nearest_enemy) == "function" then
        hooks.wrap_once(U, "find_nearest_enemy", "det_xarch_fne", function(orig_fne)
            return function(entities, origin, min_range, max_range, flags, bans, filter_func)
                local first, targets = orig_fne(entities, origin, min_range, max_range, flags, bans, filter_func)
                if hooks:is_sync_active() and type(targets) == "table" and #targets > 1
                    and type(origin) == "table" and origin.x and origin.y then
                    local ox, oy = origin.x, origin.y
                    stable_sort(targets, function(e1, e2)
                        local p1, p2 = e1 and e1.pos, e2 and e2.pos
                        local d1 = p1 and ((p1.x - ox) * (p1.x - ox) + (p1.y - oy) * (p1.y - oy)) or math.huge
                        local d2 = p2 and ((p2.x - ox) * (p2.x - ox) + (p2.y - oy) * (p2.y - oy)) or math.huge
                        if d1 ~= d2 then return d1 < d2 end
                        return (e1 and e1.id or 0) < (e2 and e2.id or 0)
                    end)
                    first = targets[1]
                end
                return first, targets
            end
        end)
    end

    if type(U.find_nearest_soldier) == "function" then
        hooks.wrap_once(U, "find_nearest_soldier", "det_xarch_fns", function(orig_fns)
            return function(entities, origin, min_range, max_range, flags, bans, filter_func)
                if not hooks:is_sync_active() or type(U.find_soldiers_in_range) ~= "function"
                    or type(origin) ~= "table" or not origin.x or not origin.y then
                    return orig_fns(entities, origin, min_range, max_range, flags, bans, filter_func)
                end
                local soldiers = U.find_soldiers_in_range(entities, origin, min_range, max_range, flags, bans, filter_func)
                if not soldiers or #soldiers == 0 then return nil end
                if #soldiers > 1 then
                    local ox, oy = origin.x, origin.y
                    stable_sort(soldiers, function(e1, e2)
                        local p1, p2 = e1 and e1.pos, e2 and e2.pos
                        local d1 = p1 and ((p1.x - ox) * (p1.x - ox) + (p1.y - oy) * (p1.y - oy)) or math.huge
                        local d2 = p2 and ((p2.x - ox) * (p2.x - ox) + (p2.y - oy) * (p2.y - oy)) or math.huge
                        if d1 ~= d2 then return d1 < d2 end
                        return (e1 and e1.id or 0) < (e2 and e2.id or 0)
                    end)
                end
                return soldiers[1]
            end
        end)
    end

    if type(U.find_enemies_in_paths) == "function" then
        hooks.wrap_once(U, "find_enemies_in_paths", "det_xarch_feip", function(orig_feip)
            return function(entities, origin, min_node_range, max_node_range, max_path_dist, flags, bans, only_upstream, filter_func)
                local result = orig_feip(entities, origin, min_node_range, max_node_range, max_path_dist, flags, bans, only_upstream, filter_func)
                if hooks:is_sync_active() and type(result) == "table" and #result > 1 then
                    local P = P_fallback or package.loaded["path_db"]
                    if P and P.nodes_to_goal then
                        stable_sort(result, function(a, b)
                            local p1 = a and a.enemy and a.enemy.nav_path
                            local p2 = b and b.enemy and b.enemy.nav_path
                            local n1 = p1 and P:nodes_to_goal(p1.pi, p1.spi, p1.ni) or math.huge
                            local n2 = p2 and P:nodes_to_goal(p2.pi, p2.spi, p2.ni) or math.huge
                            if n1 ~= n2 then return n1 < n2 end
                            local id1 = (a and a.enemy and a.enemy.id) or 0
                            local id2 = (b and b.enemy and b.enemy.id) or 0
                            if id1 ~= id2 then return id1 < id2 end
                            local o1, o2 = a and a.origin, b and b.origin
                            if o1 and o2 then
                                if (o1[1] or 0) ~= (o2[1] or 0) then return (o1[1] or 0) < (o2[1] or 0) end
                                if (o1[2] or 0) ~= (o2[2] or 0) then return (o1[2] or 0) < (o2[2] or 0) end
                                return (o1[3] or 0) < (o2[3] or 0)
                            end
                            return false
                        end)
                    end
                end
                return result
            end
        end)
    end

    if type(U.find_entity_most_surrounded) == "function" then
        hooks.wrap_once(U, "find_entity_most_surrounded", "det_xarch_fems", function(orig_fems)
            return function(entities)
                if not hooks:is_sync_active() or type(entities) ~= "table" then
                    return orig_fems(entities)
                end
                local n = #entities
                if n <= 1 then
                    return entities[1], (n == 1) and { entities[1] } or {}
                end
                local scored = {}
                for i = 1, n do
                    local e1 = entities[i]
                    local dist_sum = 0
                    if e1 and e1.health and not e1.health.dead and e1.pos then
                        local x1, y1 = e1.pos.x, e1.pos.y
                        for j = 1, n do
                            local e2 = entities[j]
                            if e2 and e1.id ~= e2.id and e2.health and not e2.health.dead and e2.pos then
                                local dx = e2.pos.x - x1
                                local dy = e2.pos.y - y1
                                dist_sum = dist_sum + math_sqrt(dx * dx + dy * dy)
                            end
                        end
                    end
                    scored[i] = { entity = e1, distance = dist_sum }
                end
                stable_sort(scored, function(a, b)
                    if a.distance ~= b.distance then return a.distance < b.distance end
                    return (a.entity and a.entity.id or 0) < (b.entity and b.entity.id or 0)
                end)
                local out = {}
                for i = 1, n do
                    out[i] = scored[i].entity
                end
                return out[1], out
            end
        end)
    end
end

local function install_utils_lh_xarch_guards(hooks, ULH, P_fallback)
    if type(ULH) ~= "table" then return end

    if type(ULH.sort_by_strongest_enemy) == "function" then
        hooks.wrap_once(ULH, "sort_by_strongest_enemy", "det_xarch_ulh", function(orig_sort)
            return function(valid_enemies, origin)
                if not hooks:is_sync_active() or type(valid_enemies) ~= "table" or #valid_enemies <= 1 then
                    return orig_sort(valid_enemies, origin)
                end
                local out = {}
                for i = 1, #valid_enemies do
                    out[i] = valid_enemies[i]
                end
                local ox = origin and origin.x or 0
                local oy = origin and origin.y or 0
                stable_sort(out, function(e1, e2)
                    local hp1 = (e1 and e1.health and e1.health.hp) or 0
                    local hp2 = (e2 and e2.health and e2.health.hp) or 0
                    if hp1 ~= hp2 then return hp1 > hp2 end
                    local p1, p2 = e1 and e1.pos, e2 and e2.pos
                    local d1 = p1 and ((p1.x - ox) * (p1.x - ox) + (p1.y - oy) * (p1.y - oy)) or math.huge
                    local d2 = p2 and ((p2.x - ox) * (p2.x - ox) + (p2.y - oy) * (p2.y - oy)) or math.huge
                    if d1 ~= d2 then return d1 < d2 end
                    return (e1 and e1.id or 0) < (e2 and e2.id or 0)
                end)
                return out
            end
        end)
    end

    if type(ULH.sort_by_backmost_enemy) == "function" then
        hooks.wrap_once(ULH, "sort_by_backmost_enemy", "det_xarch_ulh", function(orig_sort)
            return function(valid_enemies, origin)
                if not hooks:is_sync_active() or type(valid_enemies) ~= "table" or #valid_enemies <= 1 then
                    return orig_sort(valid_enemies, origin)
                end
                local P = P_fallback or package.loaded["path_db"]
                if not (P and P.nodes_to_goal) then
                    return orig_sort(valid_enemies, origin)
                end
                local out = {}
                for i = 1, #valid_enemies do
                    out[i] = valid_enemies[i]
                end
                stable_sort(out, function(e1, e2)
                    local p1, p2 = e1 and e1.nav_path, e2 and e2.nav_path
                    local n1 = p1 and P:nodes_to_goal(p1.pi, p1.spi, p1.ni) or 0
                    local n2 = p2 and P:nodes_to_goal(p2.pi, p2.spi, p2.ni) or 0
                    if n1 ~= n2 then return n1 > n2 end
                    return (e1 and e1.id or 0) < (e2 and e2.id or 0)
                end)
                return out
            end
        end)
    end
end

function M.install(hooks)
    if hooks and hooks.register_runtime_refresher then
        hooks:register_runtime_refresher("cross_arch", M.install)
    end
    local orig_pairs = (hooks and hooks.orig_pairs) or pairs
    local P_main = package.loaded["path_db"]
    if not P_main then
        local ok_p, p = pcall(require, "path_db")
        if ok_p then P_main = p end
    end
    if type(P_main) == "table" then seen_path_dbs[P_main] = true end
    local P_123 = package.loaded["path_db_123"]
    if type(P_123) ~= "table" then
        local ok_p123, p123 = pcall(require, "path_db_123")
        if ok_p123 and type(p123) == "table" then P_123 = p123 end
    end
    if type(P_123) == "table" then
        seen_path_dbs[P_123] = true
    end
    for P_tbl in orig_pairs(seen_path_dbs) do
        install_path_db_xarch_guards(hooks, P_tbl)
    end

    local util_names = (hooks and hooks.FL_UTILS_MODULES) or M.FL_UTILS_MODULES
    for i = 1, #util_names do
        local U = package.loaded[util_names[i]]
        if type(U) == "table" then
            seen_utils[U] = true
        end
    end
    for U_tbl in orig_pairs(seen_utils) do
        install_utils_xarch_guards(hooks, U_tbl, P_main)
    end

    local ULH = package.loaded["utils_lh"]
    if type(ULH) ~= "table" then
        local ok_lh, loaded_lh = pcall(require, "utils_lh")
        if ok_lh and type(loaded_lh) == "table" then ULH = loaded_lh end
    end
    if type(ULH) == "table" then
        seen_utils_lh[ULH] = true
    end
    for ULH_tbl in orig_pairs(seen_utils_lh) do
        install_utils_lh_xarch_guards(hooks, ULH_tbl, P_main)
    end

    for _, vmod in ipairs({ "hump.vector-light", "klua.vector" }) do
        local V = package.loaded[vmod]
        if type(V) ~= "table" then
            local ok_v, loaded_v = pcall(require, vmod)
            if ok_v and type(loaded_v) == "table" then V = loaded_v end
        end
        if type(V) == "table" then
            seen_vectors[V] = true
        end
    end
    for V_tbl in orig_pairs(seen_vectors) do
        install_vector_xarch_guards(hooks, V_tbl)
    end
end

return M
