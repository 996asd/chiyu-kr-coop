-- KR-MP Windows Chinese IME Candidate List Bridge (TSF UI-Less + IMM32 Fallback)
-- Why needed: FL 8.2.0 ships LÖVE 0.10.2 paired with SDL 2.28.5. SDL_VideoInit + love.window.setMode
-- runs IME_Init() BEFORE UH.lua loads, with SDL_HINT_IME_SHOW_UI unset (default "0"). That locks
-- Windows TSF into UI-Less mode (suppressing the native OS candidate popup while SDL2 never renders
-- its bitmap). Reading ITfUIElementMgr::EnumUIElements (plus IMM32 ImmGetCandidateListW fallback)
-- exposes the live candidate list cleanly in windowed, borderless, AND exclusive-fullscreen modes.
-- Safe no-op on Android / macOS / Linux or when LuaJIT FFI is unavailable.
local win_util = require("kr_mp.win_util")
local proto = require("kr_mp.proto")

local M = {
    _inited = false,
    _ok = false,
    _ffi = nil,
    _ole32 = nil,
    _oleaut32 = nil,
    _imm32 = nil,
    _user32 = nil,
    _sdl2 = nil,
    _ui_mgr = nil,
    _guids = nil,
    _saved_himcs = {},   -- hwnd_key -> { hwnd = ptr, himc = ptr } for Win32 IMM32 detach/restore
    _desired_enabled = nil, -- nil | true | false (single source of truth for text-input state)
    _sdl_ime_primed = false, -- true once SDL2's lazy IME_Init ran with keyboard focus + valid HIMC
    _mock_provider = nil, -- optional test hook: fn() -> { candidates={...}, selection=1, page=1, page_count=1, reading="" }
    _mock_win_ime = nil,  -- optional test hook for headless Win32 HIMC / SDL focus unit tests
}

local MAX_SHOW_CANDIDATES = 9

local CDEFS = {
    [[typedef struct {
        uint32_t Data1;
        uint16_t Data2;
        uint16_t Data3;
        uint8_t  Data4[8];
    } KR_IME_GUID;]],

    [[typedef struct KR_IME_IUnknownVtbl {
        int32_t  (__stdcall *QueryInterface)(void*, const KR_IME_GUID*, void**);
        uint32_t (__stdcall *AddRef)(void*);
        uint32_t (__stdcall *Release)(void*);
    } KR_IME_IUnknownVtbl;]],
    [[typedef struct { const KR_IME_IUnknownVtbl* lpVtbl; } KR_IME_IUnknown;]],

    [[typedef struct KR_IME_ITfUIElementMgrVtbl {
        int32_t  (__stdcall *QueryInterface)(void*, const KR_IME_GUID*, void**);
        uint32_t (__stdcall *AddRef)(void*);
        uint32_t (__stdcall *Release)(void*);
        int32_t  (__stdcall *BeginUIElement)(void*, void*, int32_t*, uint32_t*);
        int32_t  (__stdcall *UpdateUIElement)(void*, uint32_t);
        int32_t  (__stdcall *EndUIElement)(void*, uint32_t);
        int32_t  (__stdcall *GetUIElement)(void*, uint32_t, void**);
        int32_t  (__stdcall *EnumUIElements)(void*, void**);
    } KR_IME_ITfUIElementMgrVtbl;]],
    [[typedef struct { const KR_IME_ITfUIElementMgrVtbl* lpVtbl; } KR_IME_ITfUIElementMgr;]],

    [[typedef struct KR_IME_IEnumTfUIElementsVtbl {
        int32_t  (__stdcall *QueryInterface)(void*, const KR_IME_GUID*, void**);
        uint32_t (__stdcall *AddRef)(void*);
        uint32_t (__stdcall *Release)(void*);
        int32_t  (__stdcall *Clone)(void*, void**);
        int32_t  (__stdcall *Next)(void*, uint32_t, void**, uint32_t*);
        int32_t  (__stdcall *Reset)(void*);
        int32_t  (__stdcall *Skip)(void*, uint32_t);
    } KR_IME_IEnumTfUIElementsVtbl;]],
    [[typedef struct { const KR_IME_IEnumTfUIElementsVtbl* lpVtbl; } KR_IME_IEnumTfUIElements;]],

    [[typedef struct KR_IME_ITfCandidateListUIElementVtbl {
        int32_t  (__stdcall *QueryInterface)(void*, const KR_IME_GUID*, void**);
        uint32_t (__stdcall *AddRef)(void*);
        uint32_t (__stdcall *Release)(void*);
        int32_t  (__stdcall *GetDescription)(void*, uint16_t**);
        int32_t  (__stdcall *GetGUID)(void*, KR_IME_GUID*);
        int32_t  (__stdcall *Show)(void*, int32_t);
        int32_t  (__stdcall *IsShown)(void*, int32_t*);
        int32_t  (__stdcall *GetUpdatedFlags)(void*, uint32_t*);
        int32_t  (__stdcall *GetDocumentMgr)(void*, void**);
        int32_t  (__stdcall *GetCount)(void*, uint32_t*);
        int32_t  (__stdcall *GetSelection)(void*, uint32_t*);
        int32_t  (__stdcall *GetString)(void*, uint32_t, uint16_t**);
        int32_t  (__stdcall *GetPageIndex)(void*, uint32_t*, uint32_t, uint32_t*);
        int32_t  (__stdcall *SetPageIndex)(void*, uint32_t*, uint32_t);
        int32_t  (__stdcall *GetCurrentPage)(void*, uint32_t*);
    } KR_IME_ITfCandidateListUIElementVtbl;]],
    [[typedef struct { const KR_IME_ITfCandidateListUIElementVtbl* lpVtbl; } KR_IME_ITfCandidateListUIElement;]],

    [[typedef struct KR_IME_ITfReadingInfoVtbl {
        int32_t  (__stdcall *QueryInterface)(void*, const KR_IME_GUID*, void**);
        uint32_t (__stdcall *AddRef)(void*);
        uint32_t (__stdcall *Release)(void*);
        int32_t  (__stdcall *GetDescription)(void*, uint16_t**);
        int32_t  (__stdcall *GetGUID)(void*, KR_IME_GUID*);
        int32_t  (__stdcall *Show)(void*, int32_t);
        int32_t  (__stdcall *IsShown)(void*, int32_t*);
        int32_t  (__stdcall *GetUpdatedFlags)(void*, uint32_t*);
        int32_t  (__stdcall *GetContext)(void*, void**);
        int32_t  (__stdcall *GetString)(void*, uint16_t**);
    } KR_IME_ITfReadingInfoVtbl;]],
    [[typedef struct { const KR_IME_ITfReadingInfoVtbl* lpVtbl; } KR_IME_ITfReadingInfo;]],

    [[typedef struct {
        uint32_t dwSize;
        uint32_t dwStyle;
        uint32_t dwCount;
        uint32_t dwSelection;
        uint32_t dwPageStart;
        uint32_t dwPageSize;
        uint32_t dwOffset[1];
    } KR_IME_CANDIDATELIST;]],

    "int32_t CoInitializeEx(void* pvReserved, uint32_t dwCoInit);",
    "int32_t CoCreateInstance(const KR_IME_GUID* rclsid, void* pUnkOuter, uint32_t dwClsContext, const KR_IME_GUID* riid, void** ppv);",
    "void SysFreeString(uint16_t* bstrString);",
    "void* GetActiveWindow(void);",
    "void* GetFocus(void);",
    "int32_t IsWindow(void* hWnd);",
    "void* ImmGetContext(void* hWnd);",
    "int32_t ImmReleaseContext(void* hWnd, void* hIMC);",
    "void* ImmAssociateContext(void* hWnd, void* hIMC);",
    "int32_t ImmAssociateContextEx(void* hWnd, void* hIMC, uint32_t dwFlags);",
    "uint32_t ImmGetCandidateListW(void* hIMC, uint32_t deIndex, void* lpCandList, uint32_t dwBufLen);",
    "int32_t ImmNotifyIME(void* hIMC, uint32_t dwAction, uint32_t dwIndex, uint32_t dwValue);",
    "void SDL_ClearComposition(void);",
    "void* SDL_GetKeyboardFocus(void);",
    "const char* SDL_GetHint(const char* name);",
}

local function make_guid(ffi, d1, d2, d3, b0, b1, b2, b3, b4, b5, b6, b7)
    return ffi.new("KR_IME_GUID", { d1, d2, d3, { b0, b1, b2, b3, b4, b5, b6, b7 } })
end

local function release_com(ffi, ptr)
    if ptr == nil then return end
    local unk = ffi.cast("KR_IME_IUnknown*", ptr)
    if unk ~= nil and unk.lpVtbl ~= nil then
        pcall(unk.lpVtbl.Release, ptr)
    end
end

function M.init()
    if M._inited then return M._ok end
    M._inited = true
    if not win_util.is_windows() then return false end
    local ok_w32, ffi = win_util.init_win32()
    if not ok_w32 or not ffi then return false end

    for _, decl in ipairs(CDEFS) do
        pcall(ffi.cdef, decl)
    end
    M._ffi = ffi
    local ok_o, ole32 = pcall(ffi.load, "ole32")
    local ok_a, oleaut32 = pcall(ffi.load, "oleaut32")
    local ok_i, imm32 = pcall(ffi.load, "imm32")
    local ok_u, user32 = pcall(ffi.load, "user32")
    local ok_s, sdl2 = pcall(ffi.load, "SDL2")
    if ok_o then M._ole32 = ole32 end
    if ok_a then M._oleaut32 = oleaut32 end
    if ok_i then M._imm32 = imm32 end
    if ok_u then M._user32 = user32 end
    if ok_s then M._sdl2 = sdl2 end

    M._guids = {
        clsid_threadmgr = make_guid(ffi, 0x529A9E6B, 0x6587, 0x4F23, 0xAB, 0x9E, 0x9C, 0x7D, 0x68, 0x3E, 0x3C, 0x50),
        iid_threadmgr   = make_guid(ffi, 0xAA80E801, 0x2021, 0x11D2, 0x93, 0xE0, 0x00, 0x60, 0xB0, 0x67, 0xB8, 0x6E),
        iid_uielem_mgr  = make_guid(ffi, 0xEA1EA135, 0x19DF, 0x11D7, 0xA6, 0xD2, 0x00, 0x06, 0x5B, 0x84, 0x43, 0x5C),
        iid_candlist    = make_guid(ffi, 0xEA1EA138, 0x19DF, 0x11D7, 0xA6, 0xD2, 0x00, 0x06, 0x5B, 0x84, 0x43, 0x5C),
        iid_reading     = make_guid(ffi, 0xEA1EA139, 0x19DF, 0x11D7, 0xA6, 0xD2, 0x00, 0x06, 0x5B, 0x84, 0x43, 0x5C),
    }
    M._ok = (M._ole32 ~= nil and M._oleaut32 ~= nil) or (M._imm32 ~= nil and M._user32 ~= nil)
    return M._ok
end

local function ensure_ui_mgr()
    if M._ui_mgr ~= nil then return M._ui_mgr end
    if not M._ole32 or not M._ffi or not M._guids then return nil end
    local ffi = M._ffi
    local ppv = ffi.new("void*[1]")
    local hr = M._ole32.CoCreateInstance(M._guids.clsid_threadmgr, nil, 1, M._guids.iid_threadmgr, ppv)
    if hr < 0 then
        -- Retry once after ensuring COM apartment on main thread
        pcall(M._ole32.CoInitializeEx, nil, 2)
        hr = M._ole32.CoCreateInstance(M._guids.clsid_threadmgr, nil, 1, M._guids.iid_threadmgr, ppv)
    end
    if hr < 0 or ppv[0] == nil then return nil end
    local tm_ptr = ppv[0]
    local tm_unk = ffi.cast("KR_IME_IUnknown*", tm_ptr)
    local mgr_ppv = ffi.new("void*[1]")
    local hr_m = tm_unk.lpVtbl.QueryInterface(tm_ptr, M._guids.iid_uielem_mgr, mgr_ppv)
    release_com(ffi, tm_ptr)
    if hr_m < 0 or mgr_ppv[0] == nil then return nil end
    M._ui_mgr = ffi.cast("KR_IME_ITfUIElementMgr*", mgr_ppv[0])
    return M._ui_mgr
end

local function is_sdl_native_ime_ui_enabled()
    if not M._sdl2 or not M._ffi then return false end
    local ok, ptr = pcall(function() return M._sdl2.SDL_GetHint("SDL_IME_SHOW_UI") end)
    if not ok or ptr == nil then return false end
    local val = M._ffi.string(ptr)
    return val == "1" or val:lower() == "true"
end

local function read_tsf_candidates()
    if not M._ole32 or not M._oleaut32 then return nil end
    local ffi = M._ffi
    local mgr = ensure_ui_mgr()
    if mgr == nil or mgr.lpVtbl == nil then return nil end

    local enum_ppv = ffi.new("void*[1]")
    if mgr.lpVtbl.EnumUIElements(mgr, enum_ppv) < 0 or enum_ppv[0] == nil then
        return nil
    end
    local enum = ffi.cast("KR_IME_IEnumTfUIElements*", enum_ppv[0])
    local elem_arr = ffi.new("void*[1]")
    local fetched = ffi.new("uint32_t[1]")
    local cand_result = nil
    local reading_str = nil

    for _ = 1, 16 do
        elem_arr[0] = nil
        fetched[0] = 0
        local hr_n = enum.lpVtbl.Next(enum, 1, elem_arr, fetched)
        if hr_n ~= 0 or fetched[0] == 0 or elem_arr[0] == nil then
            break
        end
        local elem_ptr = elem_arr[0]
        local elem_unk = ffi.cast("KR_IME_IUnknown*", elem_ptr)

        if not cand_result then
            local cand_ppv = ffi.new("void*[1]")
            if elem_unk.lpVtbl.QueryInterface(elem_ptr, M._guids.iid_candlist, cand_ppv) >= 0 and cand_ppv[0] ~= nil then
                local cl = ffi.cast("KR_IME_ITfCandidateListUIElement*", cand_ppv[0])
                local cnt_b = ffi.new("uint32_t[1]")
                local sel_b = ffi.new("uint32_t[1]")
                local cur_pg = ffi.new("uint32_t[1]")
                local pg_cnt = ffi.new("uint32_t[1]")
                local shown_b = ffi.new("int32_t[1]")
                cl.lpVtbl.IsShown(cl, shown_b)
                if cl.lpVtbl.GetCount(cl, cnt_b) >= 0 and cnt_b[0] > 0 then
                    local total = tonumber(cnt_b[0]) or 0
                    cl.lpVtbl.GetSelection(cl, sel_b)
                    cl.lpVtbl.GetCurrentPage(cl, cur_pg)
                    local sel_abs = tonumber(sel_b[0]) or 0
                    local page = tonumber(cur_pg[0]) or 0

                    local pg_start, pg_size, total_pages = 0, math.min(total, MAX_SHOW_CANDIDATES), 1
                    if cl.lpVtbl.GetPageIndex(cl, nil, 0, pg_cnt) >= 0 and pg_cnt[0] > 0 then
                        total_pages = tonumber(pg_cnt[0]) or 1
                        local idx_list = ffi.new("uint32_t[?]", total_pages)
                        if cl.lpVtbl.GetPageIndex(cl, idx_list, total_pages, pg_cnt) >= 0 then
                            local p = math.max(0, math.min(total_pages - 1, page))
                            pg_start = tonumber(idx_list[p]) or 0
                            if p < total_pages - 1 then
                                pg_size = math.min(total, tonumber(idx_list[p + 1]) or total) - pg_start
                            else
                                pg_size = total - pg_start
                            end
                            page = p
                        end
                    elseif total > MAX_SHOW_CANDIDATES then
                        page = math.floor(sel_abs / MAX_SHOW_CANDIDATES)
                        pg_start = page * MAX_SHOW_CANDIDATES
                        pg_size = math.min(MAX_SHOW_CANDIDATES, total - pg_start)
                        total_pages = math.ceil(total / MAX_SHOW_CANDIDATES)
                    end
                    pg_size = math.max(0, math.min(MAX_SHOW_CANDIDATES, pg_size))

                    local items = {}
                    local bstr_p = ffi.new("uint16_t*[1]")
                    for i = pg_start, math.min(total - 1, pg_start + pg_size - 1) do
                        bstr_p[0] = nil
                        if cl.lpVtbl.GetString(cl, i, bstr_p) >= 0 and bstr_p[0] ~= nil then
                            local utf8 = win_util.wide_to_utf8(bstr_p[0], -1)
                            M._oleaut32.SysFreeString(bstr_p[0])
                            items[#items + 1] = utf8 or ""
                        end
                    end
                    if #items > 0 then
                        cand_result = {
                            candidates = items,
                            selection = math.max(1, math.min(#items, (sel_abs - pg_start) + 1)),
                            page = page + 1,
                            page_count = math.max(1, total_pages),
                            native_shown = is_sdl_native_ime_ui_enabled() and (shown_b[0] ~= 0),
                            source = "tsf",
                        }
                    end
                end
                release_com(ffi, cand_ppv[0])
            end
        end

        if not reading_str then
            local rd_ppv = ffi.new("void*[1]")
            if elem_unk.lpVtbl.QueryInterface(elem_ptr, M._guids.iid_reading, rd_ppv) >= 0 and rd_ppv[0] ~= nil then
                local rd = ffi.cast("KR_IME_ITfReadingInfo*", rd_ppv[0])
                local bstr_p = ffi.new("uint16_t*[1]")
                if rd.lpVtbl.GetString(rd, bstr_p) >= 0 and bstr_p[0] ~= nil then
                    reading_str = win_util.wide_to_utf8(bstr_p[0], -1)
                    M._oleaut32.SysFreeString(bstr_p[0])
                end
                release_com(ffi, rd_ppv[0])
            end
        end

        release_com(ffi, elem_ptr)
    end

    release_com(ffi, enum_ppv[0])
    if cand_result and reading_str and #reading_str > 0 then
        cand_result.reading = reading_str
    elseif reading_str and #reading_str > 0 then
        return { candidates = {}, selection = 0, page = 1, page_count = 1, reading = reading_str, source = "tsf" }
    end
    return cand_result
end

local function read_imm32_candidates()
    if not M._imm32 or not M._user32 or not M._ffi then return nil end
    local ffi = M._ffi
    local hwnd = M._user32.GetFocus()
    if hwnd == nil then hwnd = M._user32.GetActiveWindow() end
    if hwnd == nil then return nil end

    local himc = M._imm32.ImmGetContext(hwnd)
    if himc == nil then return nil end

    local res = nil
    local sz = M._imm32.ImmGetCandidateListW(himc, 0, nil, 0)
    if sz >= 28 and sz <= 65536 then
        local raw = ffi.new("uint8_t[?]", sz)
        local got = M._imm32.ImmGetCandidateListW(himc, 0, raw, sz)
        if got >= 28 then
            local cl = ffi.cast("KR_IME_CANDIDATELIST*", raw)
            local total = tonumber(cl.dwCount) or 0
            local pg_start = tonumber(cl.dwPageStart) or 0
            local pg_size = tonumber(cl.dwPageSize) or 0
            local sel_abs = tonumber(cl.dwSelection) or 0
            if pg_size <= 0 then pg_size = math.min(total, MAX_SHOW_CANDIDATES) end
            pg_size = math.min(MAX_SHOW_CANDIDATES, pg_size)
            if total > 0 and pg_start < total then
                local items = {}
                local last_idx = math.min(total - 1, pg_start + pg_size - 1)
                for i = pg_start, last_idx do
                    local off_pos = 24 + i * 4
                    if off_pos + 4 <= got then
                        local str_off = tonumber(cl.dwOffset[i]) or 0
                        if str_off >= 24 and str_off + 2 <= got then
                            local wptr = ffi.cast("const uint16_t*", raw + str_off)
                            local utf8 = win_util.wide_to_utf8(wptr, -1)
                            items[#items + 1] = utf8 or ""
                        end
                    end
                end
                if #items > 0 then
                    local step = math.max(1, pg_size)
                    res = {
                        candidates = items,
                        selection = math.max(1, math.min(#items, (sel_abs - pg_start) + 1)),
                        page = math.floor(pg_start / step) + 1,
                        page_count = math.max(1, math.ceil(total / step)),
                        native_shown = false,
                        source = "imm32",
                    }
                end
            end
        end
    end
    M._imm32.ImmReleaseContext(hwnd, himc)
    return res
end

function M.poll_candidates()
    if type(M._mock_provider) == "function" then
        return M._mock_provider()
    end
    if not M.init() then return nil end
    local ok_t, tsf_res = pcall(read_tsf_candidates)
    if ok_t and tsf_res and ((tsf_res.candidates and #tsf_res.candidates > 0) or (tsf_res.reading and #tsf_res.reading > 0)) then
        return tsf_res
    end
    local ok_i, imm_res = pcall(read_imm32_candidates)
    if ok_i and imm_res and imm_res.candidates and #imm_res.candidates > 0 then
        return imm_res
    end
    return nil
end

local NI_CLOSECANDIDATE = 0x0011
local NI_COMPOSITIONSTR = 0x0015
local CPS_CANCEL = 0x0004
local IACE_DEFAULT = 0x0010

local function resolve_win_hwnd()
    local mk = M._mock_win_ime
    if type(mk) == "table" and type(mk.get_hwnd) == "function" then
        return mk.get_hwnd()
    end
    if not M.init() or not M._user32 then return nil end
    local ok, hwnd = pcall(function()
        local h = M._user32.GetFocus()
        if h == nil then h = M._user32.GetActiveWindow() end
        return h
    end)
    return ok and hwnd or nil
end

local function has_sdl_keyboard_focus()
    local mk = M._mock_win_ime
    if type(mk) == "table" and type(mk.has_sdl_focus) == "function" then
        return mk.has_sdl_focus() == true
    end
    if not M.init() or not M._sdl2 then return false end
    local ok, kf = pcall(function() return M._sdl2.SDL_GetKeyboardFocus() end)
    return ok and kf ~= nil
end

local function prune_dead_himcs()
    if type(M._mock_win_ime) == "table" then return end
    if not M._user32 then return end
    for k, rec in pairs(M._saved_himcs) do
        if type(rec) ~= "table" or rec.hwnd == nil then
            M._saved_himcs[k] = nil
        else
            local ok, alive = pcall(function() return M._user32.IsWindow(rec.hwnd) end)
            if ok and alive == 0 then
                M._saved_himcs[k] = nil
            end
        end
    end
end

local function detach_win_ime(hwnd)
    if hwnd == nil then return false end
    local key = tostring(hwnd)
    local mk = M._mock_win_ime
    if type(mk) == "table" then
        local cur = mk.get_himc and mk.get_himc(hwnd) or nil
        if cur == nil then return false end
        if mk.cancel_comp then mk.cancel_comp(cur) end
        M._saved_himcs[key] = { hwnd = hwnd, himc = cur }
        local prev = mk.associate and mk.associate(hwnd, nil) or nil
        if prev ~= nil then M._saved_himcs[key] = { hwnd = hwnd, himc = prev } end
        return true
    end
    if not M._imm32 then return false end
    local changed = false
    pcall(function()
        local cur = M._imm32.ImmGetContext(hwnd)
        if cur == nil then return end
        M._imm32.ImmNotifyIME(cur, NI_COMPOSITIONSTR, CPS_CANCEL, 0)
        M._imm32.ImmNotifyIME(cur, NI_CLOSECANDIDATE, 0, 0)
        M._imm32.ImmReleaseContext(hwnd, cur)
        prune_dead_himcs()
        M._saved_himcs[key] = { hwnd = hwnd, himc = cur }
        local prev = M._imm32.ImmAssociateContext(hwnd, nil)
        if prev ~= nil then M._saved_himcs[key] = { hwnd = hwnd, himc = prev } end
        changed = true
    end)
    return changed
end

local function attach_win_ime(hwnd)
    if hwnd == nil then return false end
    local key = tostring(hwnd)
    local mk = M._mock_win_ime
    if type(mk) == "table" then
        local cur = mk.get_himc and mk.get_himc(hwnd) or nil
        if cur ~= nil then return false end
        local rec = M._saved_himcs[key]
        if rec and rec.himc ~= nil and mk.associate then
            mk.associate(hwnd, rec.himc)
            if mk.get_himc and mk.get_himc(hwnd) ~= nil then return true end
        end
        if mk.associate_default then
            mk.associate_default(hwnd)
            return true
        end
        return false
    end
    if not M._imm32 then return false end
    local changed = false
    pcall(function()
        local cur = M._imm32.ImmGetContext(hwnd)
        if cur ~= nil then
            M._imm32.ImmReleaseContext(hwnd, cur)
            return
        end
        local rec = M._saved_himcs[key]
        if rec and rec.himc ~= nil then
            M._imm32.ImmAssociateContext(hwnd, rec.himc)
            local chk = M._imm32.ImmGetContext(hwnd)
            if chk ~= nil then
                M._imm32.ImmReleaseContext(hwnd, chk)
                changed = true
                return
            end
        end
        M._imm32.ImmAssociateContextEx(hwnd, nil, IACE_DEFAULT)
        changed = true
    end)
    return changed
end

local function sync_win_ime(want)
    if type(M._mock_win_ime) ~= "table" and not win_util.is_windows() then
        return false
    end
    local hwnd = resolve_win_hwnd()
    if hwnd == nil then return false end
    if want then
        return attach_win_ime(hwnd)
    end
    return detach_win_ime(hwnd)
end

function M.clear_composition()
    local mk = M._mock_win_ime
    if type(mk) == "table" then
        local hwnd = mk.get_hwnd and mk.get_hwnd() or nil
        local himc = hwnd and mk.get_himc and mk.get_himc(hwnd) or nil
        if himc ~= nil and mk.cancel_comp then mk.cancel_comp(himc) end
        return
    end
    if not M.init() then return end
    if M._sdl2 then
        pcall(function() M._sdl2.SDL_ClearComposition() end)
    end
    if M._imm32 and M._user32 then
        pcall(function()
            local hwnd = M._user32.GetFocus()
            if hwnd == nil then hwnd = M._user32.GetActiveWindow() end
            if hwnd ~= nil then
                local himc = M._imm32.ImmGetContext(hwnd)
                if himc ~= nil then
                    M._imm32.ImmNotifyIME(himc, NI_COMPOSITIONSTR, CPS_CANCEL, 0)
                    M._imm32.ImmNotifyIME(himc, NI_CLOSECANDIDATE, 0, 0)
                    M._imm32.ImmReleaseContext(hwnd, himc)
                end
            end
        end)
    end
end

-- Single source of truth for enabling/disabling LÖVE text input + Windows IMM32 context isolation.
-- Works around two SDL 2.28.5 Windows bugs that left the OS Default IME white box stuck at (0,0):
--   1. WIN_StopTextInput skips IME_Disable when SDL_GetKeyboardFocus()==NULL (e.g. during boot:init).
--   2. After FL 8.2.0's screen_settings -> load_director setMode() recreates HWND #2, SDL's
--      IME_Enable/IME_Disable stay locked to destroyed HWND #1 and never detach HWND #2's HIMC.
function M.set_text_input(enabled, x, y, w, h)
    local want = (enabled == true)
    M._desired_enabled = want
    if want then
        -- Restore Win32 HIMC BEFORE SDL_StartTextInput so SDL's lazy IME_Init sees a valid HIMC.
        sync_win_ime(true)
        if love and love.keyboard and love.keyboard.setTextInput then
            if x ~= nil and y ~= nil and w ~= nil and h ~= nil then
                pcall(love.keyboard.setTextInput, true, x, y, w, h)
            else
                pcall(love.keyboard.setTextInput, true)
            end
        end
        sync_win_ime(true)
        if has_sdl_keyboard_focus() then
            M._sdl_ime_primed = true
        end
        return
    end

    M.clear_composition()
    local sdl_focused = has_sdl_keyboard_focus()
    -- If SDL's lazy IME_Init hasn't run while focused yet, ensure HIMC is present during
    -- SDL_StopTextInput so IME_Init records a valid ime_himc (never poisoning ime_available=false).
    if sdl_focused and not M._sdl_ime_primed then
        sync_win_ime(true)
    end
    if love and love.keyboard and love.keyboard.setTextInput then
        pcall(love.keyboard.setTextInput, false)
    end
    if sdl_focused then
        M._sdl_ime_primed = true
    end
    -- Guarantee current HWND has HIMC detached even when SDL skipped IME_Disable or targeted HWND #1.
    sync_win_ime(false)
end

-- Lightweight self-healing guard for focus gain, initial post-boot frames, setMode(), and stray IME events.
function M.enforce_state(want, force_sdl)
    local desired = (want == true)
    local prev = M._desired_enabled
    M._desired_enabled = desired
    if desired then
        if force_sdl or prev ~= true then
            M.set_text_input(true)
            return true
        end
        return sync_win_ime(true)
    end
    local sdl_active = false
    if love and love.keyboard and love.keyboard.hasTextInput then
        local ok_h, v = pcall(love.keyboard.hasTextInput)
        if ok_h and v == true then sdl_active = true end
    end
    local need_prime = (not M._sdl_ime_primed) and has_sdl_keyboard_focus()
    if force_sdl or sdl_active or prev ~= false or need_prime then
        M.set_text_input(false)
        return true
    end
    return sync_win_ime(false)
end

function M.draw_candidate_bar(G, T, ui, fm, info, anchor_x, anchor_y, max_w, opts)
    if not info or type(info.candidates) ~= "table" or #info.candidates == 0 then return nil end
    local items = info.candidates
    local sel = tonumber(info.selection) or 1
    local f_item = fm.small
    local f_num = fm.tiny_bold
    local fh = ui.font_h(f_item)
    local bar_h = math.max(26, math.ceil(fh + 10))
    local pad_x, gap = 8, 6
    local page_txt = ((tonumber(info.page_count) or 1) > 1)
        and string.format("%d/%d", tonumber(info.page) or 1, tonumber(info.page_count) or 1) or nil
    local page_w = page_txt and (ui.font_w(f_num, page_txt) + 12) or 0
    local limit_w = math.max(160, tonumber(max_w) or 360)

    local cells, cur_w = {}, pad_x * 2 + page_w
    for i = 1, #items do
        local word = tostring(items[i] or "")
        if #word > 0 then
            local num_s = tostring(i) .. "."
            local cw = math.ceil(ui.font_w(f_num, num_s) + 3 + ui.font_w(f_item, word) + 10)
            local add_w = (#cells > 0 and gap or 0) + cw
            if #cells > 0 and (cur_w + add_w) > limit_w then break end
            cells[#cells + 1] = { idx = i, num = num_s, word = word, w = cw }
            cur_w = cur_w + add_w
        end
    end
    if #cells == 0 then return nil end

    local bar_w = math.min(limit_w, math.max(110, math.ceil(cur_w)))
    local bar_x, bar_y = anchor_x, anchor_y - bar_h - 4
    -- Clamp horizontally & auto-flip below input box when near the top viewport edge
    local tf_s, tf_ox, tf_oy = 1, 0, 0
    if ui and ui.get_transform then tf_s, tf_ox, tf_oy = ui.get_transform() end
    tf_s = (tonumber(tf_s) and tf_s > 0) and tf_s or 1
    local sw = (G and G.getWidth and G.getWidth()) or 1280
    local sh = (G and G.getHeight and G.getHeight()) or 720
    local min_lx = (4 - tf_ox) / tf_s
    local max_lx = (sw - 4 - tf_ox) / tf_s
    local min_ly = (4 - tf_oy) / tf_s
    local max_ly = (sh - 4 - tf_oy) / tf_s
    if bar_x + bar_w > max_lx then bar_x = max_lx - bar_w end
    if bar_x < min_lx then bar_x = min_lx end
    if bar_y < min_ly then
        local in_h = (type(opts) == "table" and tonumber(opts.input_h)) or 26
        bar_y = anchor_y + in_h + 4
        if bar_y + bar_h > max_ly then
            bar_y = math.max(min_ly, max_ly - bar_h)
        end
    end

    G.setColor(0, 0, 0, 145)
    G.rectangle("fill", bar_x - 1, bar_y + 3, bar_w + 2, bar_h + 1, 7, 7)
    ui.draw_parchment_card(bar_x, bar_y, bar_w, bar_h, {
        top = { 255, 250, 234, 252 },
        bot = { 242, 228, 194, 252 },
        border = T.gold_bright,
        border_w = 1.6,
        radius = 6,
    })

    local cx = bar_x + pad_x
    local num_y = bar_y + math.floor((bar_h - ui.font_h(f_num)) * 0.5)
    local txt_y = bar_y + math.floor((bar_h - fh) * 0.5)
    for _, cell in ipairs(cells) do
        local is_sel = (cell.idx == sel)
        if is_sel then
            G.setColor(34, 96, 176, 238)
            G.rectangle("fill", cx, bar_y + 3, cell.w, bar_h - 6, 4, 4)
            G.setColor(168, 214, 255, 210)
            G.setLineWidth(1.0)
            G.rectangle("line", cx, bar_y + 3, cell.w, bar_h - 6, 4, 4)
        end
        local nw = ui.font_w(f_num, cell.num)
        ui.text(cell.num, cx + 5, num_y,
            is_sel and { 255, 234, 152, 255 } or { 148, 86, 22, 235 }, f_num)
        ui.text(cell.word, cx + 5 + nw + 3, txt_y,
            is_sel and { 255, 255, 255, 255 } or T.ink_text, f_item)
        cx = cx + cell.w + gap
    end

    if page_txt then
        ui.text(page_txt, bar_x + bar_w - page_w, num_y, T.ink_muted, f_num, page_w - 6, "right")
    end
    return bar_x, bar_y, bar_w, bar_h
end

-- === Android Soft-Keyboard Anti-Occlusion Safe-Area Helpers (Shared by chat.lua & lobby_draw.lua) ===

M.DEFAULT_FIELD_LY = {
    sakura_ip = 143,
    lan_ip = 143,
    server = 95,
    code = 168,
    pw = 168,
    sakura_token = 156,
    report_note = 210,
    report_server = 260,
}

-- Keep Android chat drawer in the upper half of screen when soft keyboard covers bottom 45-55%
function M.compute_android_chat_drawer_y(ctx_mode, default_y, dh, vsh)
    if not proto.is_android() then
        return default_y
    end
    local safe_y = (ctx_mode == "lobby") and 14 or 54
    local max_top = math.max(8, math.floor(((tonumber(vsh) or 486) * 0.48) - (tonumber(dh) or 180)))
    return math.max(8, math.min(safe_y, max_top))
end

-- Shift lobby panel upward on Android so focused text box always sits in the upper ~34% visible safe zone
function M.compute_android_lobby_oy(default_oy, scale, sh, focused_field, focus_ly)
    if (not proto.is_android()) or not focused_field then
        return default_oy
    end
    local s = (tonumber(scale) and scale > 0) and scale or 1
    local scr_h = tonumber(sh) or 720
    local ly = tonumber(focus_ly) or M.DEFAULT_FIELD_LY[focused_field] or 160
    local screen_field_y = default_oy + ly * s
    local safe_limit = scr_h * 0.36
    if screen_field_y <= safe_limit then
        return default_oy
    end
    local target_y = scr_h * 0.24
    local shifted = math.floor(target_y - ly * s)
    local min_oy = -math.floor(260 * s)
    return math.max(min_oy, math.min(default_oy, shifted))
end

function M.shutdown()
    -- Restore any detached HIMC on active valid window before process teardown
    sync_win_ime(true)
    M._saved_himcs = {}
    M._desired_enabled = nil
    M._sdl_ime_primed = false
    if M._ui_mgr ~= nil and M._ffi then
        release_com(M._ffi, M._ui_mgr)
        M._ui_mgr = nil
    end
end

return M
