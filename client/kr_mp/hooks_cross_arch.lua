-- KR-MP Cross-Architecture (Windows x86_64 <-> Android ARM64) Determinism Guards
-- Extracted from hooks_sim_compat.lua so cross-arch math & sort tie-breakers live in one focused module:
--   1. path_db / path_db_123 predict_enemy_node_advance: guard math.ceil(flight_time * speed / avg) with -1e-9
--      so exact-integer ratios (e.g. enemy_fremen 54/6 = 9.0) never jump 9 -> 10 on +1 ULP (9.0000000000000018).
--   2. U.walk across all 8 utils* modules: pure IEEE-754 unit vector (vx/v_len, vy/v_len) instead of libm
--      atan2/cos/sin so Windows UCRT vs Android Bionic never drift enemy/unit coordinates.
--   3. Canonical tie-breakers on path_db:nearest_nodes and U.find_foremost_enemy across differing LuaJIT versions.
local M = {}

local ALL_XARCH_UTILS = {
    "utils", "utils_123", "utils_4", "utils_5", "utils_57", "utils_6", "utils_pld", "utils_v",
}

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
            return function(...)
                local first, enemies, ppos = orig_ffe(...)
                if hooks:is_sync_active() and type(enemies) == "table" and #enemies > 1
                    and enemies[1] and (enemies[1].nav_path ~= nil or enemies[1].__ffe_ntg ~= nil) then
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
                return first, enemies, ppos
            end
        end)
    end
end

function M.install(hooks)
    local P_main = package.loaded["path_db"]
    if not P_main then
        local ok_p, p = pcall(require, "path_db")
        if ok_p then P_main = p end
    end
    install_path_db_xarch_guards(hooks, P_main)
    if type(package.loaded["path_db_123"]) == "table" then
        install_path_db_xarch_guards(hooks, package.loaded["path_db_123"])
    end
    for i = 1, #ALL_XARCH_UTILS do
        local uname = ALL_XARCH_UTILS[i]
        local U = package.loaded[uname]
        if type(U) == "table" then
            install_utils_xarch_guards(hooks, U, P_main)
        end
    end
end

return M
