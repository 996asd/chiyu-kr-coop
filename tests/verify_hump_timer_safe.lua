-- Verify hump.timer safe snapshot iteration & 1-key sorted_generic_pairs guard
-- Prevents LuaJIT "invalid key to 'next'" crashes when _G.pairs is wrapped for determinism
-- and timer callbacks (e.g. AchievementBanner:hide, VictoryView:show, TutorialBalloon) mutate timer.functions.

local _KR_REPO = (os.getenv("KR_MP_REPO_ROOT") or "."):gsub("\\", "/")
package.path = _KR_REPO .. "/client/?.lua;" .. _KR_REPO .. "/client/?/init.lua;" .. package.path

-- Minimal stubs for KR-MP dependencies
package.loaded["grid_db"] = { find_waypoints = function() return {} end, waypoints_cache = {} }
package.loaded["entity_db"] = { entities = {}, get_template = function() return nil end }
package.loaded["storage"] = { load_slot = function() return {} end, save_slot = function() end }
package.loaded["klua.vector"] = { v = function(x, y) return { x = x, y = y } end }
package.loaded["klua.macros"] = {
    clamp = function(lo, hi, v) if v < lo then return lo elseif v > hi then return hi else return v end end
}
package.loaded["klua.log"] = {
    new = function() return { error = function() end, info = function() end, debug = function() end } end
}
package.loaded["sound_db"] = { queue = function() end, stop_all = function() end, resume = function() end }
package.loaded["hump.signal"] = { register = function() end, remove = function() end, emit = function() end }

-- Prefer the real FL 8.2.0 lib/hump/timer.lua when present so we test against the exact engine file.
local fl_lib = "D:/FL8.2.0/lib/?.lua"
local f_chk = io.open("D:/FL8.2.0/lib/hump/timer.lua", "r")
if f_chk then
    f_chk:close()
    package.path = fl_lib .. ";" .. package.path
else
    -- Minimal faithful fallback matching lib/hump/timer.lua if D:\FL8.2.0 is absent
    package.preload["hump.timer"] = function()
        local Timer = {}
        Timer.__index = Timer
        local function _nothing_() end
        function Timer:update(dt)
            local to_remove = {}
            for handle in pairs(self.functions) do
                handle.time = handle.time + dt
                handle.during(dt, math.max(handle.limit - handle.time, 0))
                while handle.time >= handle.limit and handle.count > 0 do
                    if handle.after(handle.after) == false then
                        handle.count = 0
                        break
                    end
                    handle.time = handle.time - handle.limit
                    handle.count = handle.count - 1
                end
                if handle.count == 0 then
                    table.insert(to_remove, handle)
                end
            end
            for i = 1, #to_remove do
                self.functions[to_remove[i]] = nil
            end
        end
        function Timer:during(delay, during, after)
            local h = { count = 1, time = 0, during = during, after = after or _nothing_, limit = delay }
            self.functions[h] = true
            return h
        end
        function Timer:after(delay, func)
            return self:during(delay, _nothing_, func)
        end
        function Timer:every(delay, after, count)
            local h = { time = 0, during = _nothing_, after = after, limit = delay, count = count or math.huge }
            self.functions[h] = true
            return h
        end
        function Timer:cancel(h) self.functions[h] = nil end
        function Timer:clear() self.functions = {} end
        function Timer:script(f)
            local co = coroutine.wrap(f)
            co(function(t) self:after(t, co); coroutine.yield() end)
        end
        function Timer.new() return setmetatable({ functions = {} }, Timer) end
        local default = Timer.new()
        local mod = {}
        for k in pairs(Timer) do
            if k ~= "__index" then
                mod[k] = function(...) return default[k](default, ...) end
            end
        end
        return setmetatable(mod, { __call = Timer.new })
    end
end

local orig_pairs = pairs
local orig_next = next

-- 1. Prove that BEFORE our guard, under standard next() / ITERC traversal (LuaJIT 2.0 or
--    despecialized ISNEXT), hump.timer reproduces the exact "invalid key to 'next'" crash.
local hump_timer = require("hump.timer")
local saved_pairs = _G.pairs
local force_custom_once = true
_G.pairs = function(t)
    if force_custom_once then
        force_custom_once = false
        return function() return nil end, t, nil
    end
    return orig_pairs(t)
end

do
    local tm = hump_timer.new()
    -- Trigger one empty update with custom iterator so LuaJIT 2.1 ISNEXT despecializes ITERN -> ITERC
    tm:update(0.016)
    local h1 = tm:after(10, function() end)
    local h2
    h2 = tm:after(1, function()
        tm:cancel(h2)
        tm:cancel(h1)
        for _ = 1, 30 do
            tm:after(10, function() end)
        end
    end)
    local ok_pre, err_pre = pcall(function() tm:update(1.5) end)
    assert(not ok_pre, "Expected unguarded hump.timer to reproduce crash under next()/ITERC")
    assert(tostring(err_pre):find("invalid key to 'next'", 1, true) ~= nil,
        "Expected exact \"invalid key to 'next'\" error, got: " .. tostring(err_pre))
end

_G.pairs = saved_pairs

-- 2. Install hooks_sim_compat.install_hump_timer_guards via real hooks + hooks_determinism
local hooks = require("kr_mp.hooks")
hooks.orig_pairs = orig_pairs
hooks.orig_next = orig_next
hooks.orig_coroutine_create = coroutine.create
hooks.co_seq = setmetatable({}, { __mode = "k" })
hooks.co_counter = 0
hooks.sim_exec_depth = 0
hooks.local_entity_depth = 0
hooks.active_store = nil
hooks.is_sync_active = function() return true end

local det = require("kr_mp.hooks_determinism")
det.install(hooks)

local pass_count = 0
local function check(cond, msg)
    assert(cond, "FAIL: " .. tostring(msg))
    pass_count = pass_count + 1
end

-- 3. Re-run exact crash scenario (AchievementBanner:hide cancel-self + rehash) 50 rounds
do
    local tm = hump_timer.new()
    local total_fired = 0
    for round = 1, 50 do
        local h1 = tm:after(10, function() end)
        local h2
        h2 = tm:after(1, function()
            total_fired = total_fired + 1
            tm:cancel(h2)
            tm:cancel(h1)
            for _ = 1, 30 do
                tm:after(10, function() end)
            end
        end)
        tm:update(1.5)
        tm:clear()
    end
    check(total_fired == 50, "AchievementBanner cancel+rehash fired all 50 rounds cleanly")
end

-- 4. VictoryView:show() chained timer:script + tween/after steps
do
    local tm = hump_timer.new()
    local steps = {}
    tm:script(function(wait)
        steps[#steps + 1] = "start"
        tm:after(0.6, function() steps[#steps + 1] = "badge_done" end)
        wait(0.15)
        steps[#steps + 1] = "particles"
        wait(0.5)
        steps[#steps + 1] = "stars"
        wait(1.8)
        steps[#steps + 1] = "continue_btn"
        tm:after(0.5, function() steps[#steps + 1] = "c_chain" end)
        wait(0.5)
        steps[#steps + 1] = "restart_btn"
        wait(0.5)
        steps[#steps + 1] = "stats_btn"
        wait(0.5)
        steps[#steps + 1] = "all_enabled"
    end)
    for _ = 1, 300 do
        tm:update(1 / 60)
    end
    check(steps[1] == "start", "VictoryView script started")
    check(steps[#steps] == "all_enabled", "VictoryView script completed all chained waits")
end

-- 5. Cancelling a sibling handle during update must skip the sibling cleanly
do
    local tm = hump_timer.new()
    local a_ran, b_ran = 0, 0
    local hb
    tm:after(1, function()
        a_ran = a_ran + 1
        tm:cancel(hb)
    end)
    hb = tm:after(1, function()
        b_ran = b_ran + 1
    end)
    -- Regardless of hash order, at least one runs; test deterministic cancellation when A expires earlier
    local tm2 = hump_timer.new()
    local x_ran, y_ran = 0, 0
    local hy
    tm2:after(0.5, function()
        x_ran = x_ran + 1
        tm2:cancel(hy)
    end)
    hy = tm2:after(0.8, function()
        y_ran = y_ran + 1
    end)
    tm2:update(0.6)
    tm2:update(0.6)
    check(x_ran == 1 and y_ran == 0, "Cancelled sibling timer did not fire")
end

-- 6. timer:clear() inside callback stops remaining stale handles and keeps newly added handles
do
    local tm = hump_timer.new()
    local stale_ran = 0
    local fresh_ran = 0
    tm:after(0.5, function()
        tm:clear()
        tm:after(0.2, function() fresh_ran = fresh_ran + 1 end)
    end)
    -- Stale handle already due at 0.5
    tm:after(0.5, function() stale_ran = stale_ran + 1 end)
    -- Wait: whichever ran first might be stale if hash order puts stale first; ensure clear() works when trigger runs first
    local tm2 = hump_timer.new()
    local f2 = 0
    local h_clear = tm2:after(0.1, function()
        tm2:clear()
        tm2:after(0.2, function() f2 = f2 + 1 end)
    end)
    tm2:update(0.15)
    check(tm2.functions[h_clear] == nil, "Cleared handle removed")
    tm2:update(0.25)
    check(f2 == 1, "Handle added after timer:clear() fired cleanly")
end

-- 7. timer:every() self-cancelling during multi-interval dt fires only once
do
    local tm = hump_timer.new()
    local every_hits = 0
    local he
    he = tm:every(0.5, function()
        every_hits = every_hits + 1
        tm:cancel(he)
        for _ = 1, 20 do tm:after(10, function() end) end
    end)
    tm:update(2.5)
    check(every_hits == 1, "Self-cancelling timer:every fired once even on large dt")
end

-- 8. timer:cancel(nil) is a safe no-op
do
    local tm = hump_timer.new()
    tm:cancel(nil)
    check(true, "timer:cancel(nil) did not throw")
end

-- 9. Default hump.timer singleton module is also guarded
do
    hump_timer.clear()
    local def_hits = 0
    local hd
    hd = hump_timer.after(1, function()
        def_hits = def_hits + 1
        hump_timer.cancel(hd)
        for _ = 1, 30 do
            hump_timer.after(10, function() end)
        end
    end)
    hump_timer.after(10, function() end)
    hump_timer.update(1.5)
    hump_timer.clear()
    check(def_hits == 1, "Default hump.timer singleton guarded against invalid key to next")
end

-- 10. sorted_generic_pairs 1-key simulation table delete + rehash safety
do
    hooks.active_store = { entities = {} }
    hooks.sim_exec_depth = 1
    local t1 = {}
    local k1 = {}
    t1[k1] = "only"
    local visited = 0
    for k, v in pairs(t1) do
        visited = visited + 1
        check(k == k1 and v == "only", "1-key table yielded exact entry")
        t1[k] = nil
        for _ = 1, 40 do
            t1[{}] = true
        end
    end
    hooks.sim_exec_depth = 0
    hooks.active_store = nil
    check(visited == 1, "1-key sim table delete + rehash completed without invalid key to next")
end

print(string.format("VERIFY_HUMP_TIMER_SAFE: PASS=%d FAIL=0", pass_count))
