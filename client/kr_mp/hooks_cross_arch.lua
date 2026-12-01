-- KR-MP Cross-Architecture (Windows x86_64 <-> Android ARM64) Determinism Guards
-- Extracted from hooks_sim_compat.lua so cross-arch math & sort tie-breakers live in one focused module:
--   1. path_db / path_db_123 predict_enemy_node_advance: guard math.ceil(flight_time * speed / avg) with -1e-9
--      so exact-integer ratios (e.g. enemy_fremen 54/6 = 9.0) never jump 9 -> 10 on +1 ULP (9.0000000000000018).
--   2. U.walk across all 8 utils* modules: pure IEEE-754 unit vector (vx/v_len, vy/v_len) instead of libm
--      atan2/cos/sin so Windows UCRT vs Android Bionic never drift enemy/unit coordinates.
--   3. Canonical tie-breakers on path_db:nearest_nodes, U.find_foremost_enemy (including possession_skill),
--      and utils_lh.sort_by_strongest_enemy / sort_by_backmost_enemy across differing LuaJIT versions.
--   4. Weak-keyed instance registries so modules orphaned by hero_enhance_mod:clear_hero_script_packages()
--      (e.g. U_0 captured by game_scripts-45h.lua across double E:load()) remain 100% guarded.
local M = {}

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

local seen_path_dbs = setmetatable({}, { __mode = "k" })
local seen_utils = setmetatable({}, { __mode = "k" })
local seen_utils_lh = setmetatable({}, { __mode = "k" })

local function install_path_db_xarch_guards(hooks, P)
    if type(P) ~= "table" then return end
    local math_sqrt, math_ceil, math_floor = math.sqrt, math.ceil, math.floor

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
            return function(self_p, ...)
                local nodes = orig_nn(self_p, ...)
                if hooks:is_sync_active() and type(nodes) == "table" and #nodes > 1 then
                    table.sort(nodes, function(a, b)
                        local da = math_floor((a[4] or 0) * 1e6 + 0.5)
                        local db = math_floor((b[4] or 0) * 1e6 + 0.5)
                        if da ~= db then return da < db end
                        if (a[1] or 0) ~= (b[1] or 0) then return (a[1] or 0) < (b[1] or 0) end
                        if (a[2] or 0) ~= (b[2] or 0) then return (a[2] or 0) < (b[2] or 0) end
                        return (a[3] or 0) < (b[3] or 0)
                    end)
                end
                return nodes
            end
        end)
    end
end

local function install_utils_xarch_guards(hooks, U, P_fallback)
    if type(U) ~= "table" then return end
    local math_sqrt, math_atan2 = math.sqrt, math.atan2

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
                    e.heading.angle = math_atan2(vy, vx)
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
            return function(entities, origin, ...)
                local first, enemies, ppos = orig_ffe(entities, origin, ...)
                if hooks:is_sync_active() and type(enemies) == "table" and #enemies > 1 and enemies[1] then
                    if M.is_possession_context(hooks.active_store) then
                        if type(origin) == "table" and origin.x and origin.y then
                            local ox, oy = origin.x, origin.y
                            table.sort(enemies, function(e1, e2)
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
                        table.sort(enemies, cmp_ffe_det)
                        first = enemies[1]
                        ppos = first and first.__ffe_pos or ppos
                    end
                end
                return first, enemies, ppos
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
                table.sort(out, function(e1, e2)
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
                table.sort(out, function(e1, e2)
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
    if type(package.loaded["path_db_123"]) == "table" then
        seen_path_dbs[package.loaded["path_db_123"]] = true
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
    if type(ULH) == "table" then
        seen_utils_lh[ULH] = true
    end
    for ULH_tbl in orig_pairs(seen_utils_lh) do
        install_utils_lh_xarch_guards(hooks, ULH_tbl, P_main)
    end
end

return M
