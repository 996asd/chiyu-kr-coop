-- KR-MP Shared Windows FFI, Path & WinINet Helpers (Single Source of Truth)
-- Consumed by sakura.lua, server_host.lua, sakura_workers.lua, and updater.lua.
-- Safe to require on all platforms (Android / Linux / macOS gracefully degrade to no-ops).
local proto = require("kr_mp.proto")

local M = {
    _win32_ready = false,
    _ffi = nil,
    _k32 = nil,
    _shell32 = nil,
}

function M.is_windows()
    if proto.is_android() then return false end
    local ok_ffi, ffi = pcall(require, "ffi")
    return ok_ffi and ffi and ffi.os == "Windows"
end

function M.file_exists(path)
    if type(path) ~= "string" or #path == 0 then return false end
    local f = io.open(path, "rb")
    if f then
        f:close()
        return true
    end
    return false
end

function M.now_sec()
    if love and love.timer and love.timer.getTime then
        return love.timer.getTime()
    end
    return os.clock()
end

function M.get_base_dir()
    if love and love.filesystem and love.filesystem.getSourceBaseDirectory then
        local ok, base = pcall(love.filesystem.getSourceBaseDirectory)
        if ok and type(base) == "string" and #base > 0 then
            return base:gsub("/", "\\"):gsub("\\+$", "")
        end
    end
    return "."
end

function M.get_save_dir()
    if love and love.filesystem and love.filesystem.getSaveDirectory then
        local ok, sd = pcall(love.filesystem.getSaveDirectory)
        if ok and type(sd) == "string" and #sd > 0 then
            return sd:gsub("/", "\\"):gsub("\\+$", "")
        end
    end
    return (os.getenv("TEMP") or "."):gsub("/", "\\"):gsub("\\+$", "")
end

function M.is_ascii_path(p)
    return type(p) == "string" and #p > 0 and (p:find("[\128-\255]") == nil)
end

function M.ascii_cache_dirs()
    local out = {}
    local pub = os.getenv("PUBLIC") or "C:\\Users\\Public"
    local pd = os.getenv("ProgramData") or "C:\\ProgramData"
    local drv = os.getenv("SystemDrive") or "C:"
    for _, d in ipairs({ pub .. "\\KR_MP_Bin", pd .. "\\KR_MP_Bin", drv .. "\\KR_MP_Bin" }) do
        if M.is_ascii_path(d) then out[#out + 1] = d end
    end
    return out
end

-- Canonical Win32 kernel32 / shell32 FFI initialization (idempotent across modules)
function M.init_win32()
    if M._win32_ready then
        return M._k32 ~= nil, M._ffi, M._k32, M._shell32
    end
    M._win32_ready = true
    local ok_ffi, ffi = pcall(require, "ffi")
    if not ok_ffi or not ffi or ffi.os ~= "Windows" then
        return false, nil, nil, nil
    end
    local cdefs = {
        "typedef struct { uint32_t dwSize; uint32_t cntUsage; uint32_t th32ProcessID; uintptr_t th32DefaultHeapID; uint32_t th32ModuleID; uint32_t cntThreads; uint32_t th32ParentProcessID; int32_t pcPriClassBase; uint32_t dwFlags; char szExeFile[260]; } KR_PROCESSENTRY32;",
        "typedef struct { uint32_t cb; const char* lpReserved; const char* lpDesktop; const char* lpTitle; uint32_t dwX; uint32_t dwY; uint32_t dwXSize; uint32_t dwYSize; uint32_t dwXCountChars; uint32_t dwYCountChars; uint32_t dwFillAttribute; uint32_t dwFlags; uint16_t wShowWindow; uint16_t cbReserved2; uint8_t* lpReserved2; void* hStdInput; void* hStdOutput; void* hStdError; } KR_STARTUPINFOA;",
        "typedef struct { void* hProcess; void* hThread; uint32_t dwProcessId; uint32_t dwThreadId; } KR_PROCESS_INFORMATION;",
        "typedef struct { uint32_t nLength; void* lpSecurityDescriptor; int32_t bInheritHandle; } KR_SECURITY_ATTRIBUTES;",
        "void* CreateToolhelp32Snapshot(uint32_t dwFlags, uint32_t th32ProcessID);",
        "int32_t Process32First(void* hSnapshot, KR_PROCESSENTRY32* lppe);",
        "int32_t Process32Next(void* hSnapshot, KR_PROCESSENTRY32* lppe);",
        "void* OpenProcess(uint32_t dwDesiredAccess, int32_t bInheritHandle, uint32_t dwProcessId);",
        "int32_t CloseHandle(void* hObject);",
        "uint32_t GetCurrentProcessId(void);",
        "int32_t CreateDirectoryA(const char* lpPathName, void* lpSecurityAttributes);",
        "void* CreateFileA(const char* lpFileName, uint32_t dwDesiredAccess, uint32_t dwShareMode, KR_SECURITY_ATTRIBUTES* lpSecurityAttributes, uint32_t dwCreationDisposition, uint32_t dwFlagsAndAttributes, void* hTemplateFile);",
        "int32_t SetEnvironmentVariableA(const char* lpName, const char* lpValue);",
        "int32_t CreateProcessA(const char* lpApplicationName, char* lpCommandLine, void* lpProcessAttributes, void* lpThreadAttributes, int32_t bInheritHandles, uint32_t dwCreationFlags, void* lpEnvironment, const char* lpCurrentDirectory, KR_STARTUPINFOA* lpStartupInfo, KR_PROCESS_INFORMATION* lpProcessInformation);",
        "int32_t GetExitCodeProcess(void* hProcess, uint32_t* lpExitCode);",
        "int32_t TerminateProcess(void* hProcess, uint32_t uExitCode);",
        "void* ShellExecuteA(void* hwnd, const char* lpOperation, const char* lpFile, const char* lpParameters, const char* lpDirectory, int32_t nShowCmd);",
        "int32_t MultiByteToWideChar(uint32_t CodePage, uint32_t dwFlags, const char* lpMultiByteStr, int32_t cbMultiByte, uint16_t* lpWideCharStr, int32_t cchWideChar);",
        "int32_t WideCharToMultiByte(uint32_t CodePage, uint32_t dwFlags, const uint16_t* lpWideCharStr, int32_t cchWideChar, char* lpMultiByteStr, int32_t cbMultiByte, const char* lpDefaultChar, int32_t* lpUsedDefaultChar);",
        "uint32_t GetFileAttributesW(const uint16_t* lpFileName);",
        "int32_t CopyFileW(const uint16_t* lpExistingFileName, const uint16_t* lpNewFileName, int32_t bFailIfExists);",
        "int32_t CreateDirectoryW(const uint16_t* lpPathName, void* lpSecurityAttributes);",
        "void* CreateFileW(const uint16_t* lpFileName, uint32_t dwDesiredAccess, uint32_t dwShareMode, void* lpSecurityAttributes, uint32_t dwCreationDisposition, uint32_t dwFlagsAndAttributes, void* hTemplateFile);",
        "int32_t WriteFile(void* hFile, const void* lpBuffer, uint32_t nNumberOfBytesToWrite, uint32_t* lpNumberOfBytesWritten, void* lpOverlapped);",
        "int32_t ReadFile(void* hFile, void* lpBuffer, uint32_t nNumberOfBytesToRead, uint32_t* lpNumberOfBytesRead, void* lpOverlapped);",
        "int32_t DeleteFileW(const uint16_t* lpFileName);",
        "uint32_t GetEnvironmentVariableW(const uint16_t* lpName, uint16_t* lpBuffer, uint32_t nSize);",
        "void* ShellExecuteW(void* hwnd, const uint16_t* lpOperation, const uint16_t* lpFile, const uint16_t* lpParameters, const uint16_t* lpDirectory, int32_t nShowCmd);",
    }
    for _, decl in ipairs(cdefs) do pcall(ffi.cdef, decl) end
    local ok_k, k32 = pcall(ffi.load, "kernel32")
    if ok_k and k32 then M._ffi, M._k32 = ffi, k32 end
    local ok_s, sh32 = pcall(ffi.load, "shell32")
    if ok_s and sh32 then M._shell32 = sh32 end
    return M._k32 ~= nil, M._ffi, M._k32, M._shell32
end

function M.attach_win32(target)
    local ok, ffi, k32, sh32 = M.init_win32()
    if target then
        target._win32_ready = true
        target._ffi = ffi
        target._k32 = k32
        target._shell32 = sh32
    end
    return ok
end

function M.utf8_to_wide(s)
    local ok, ffi, k32 = M.init_win32()
    if not ok or not k32 or not ffi or type(s) ~= "string" then return nil end
    local n = k32.MultiByteToWideChar(65001, 0, s, -1, nil, 0)
    if n <= 0 then return nil end
    local buf = ffi.new("uint16_t[?]", n)
    if k32.MultiByteToWideChar(65001, 0, s, -1, buf, n) <= 0 then return nil end
    return buf
end

function M.wide_to_utf8(wbuf, wlen)
    local ok, ffi, k32 = M.init_win32()
    if not ok or not k32 or not ffi or wbuf == nil then return nil end
    local len_in = tonumber(wlen) or -1
    local n = k32.WideCharToMultiByte(65001, 0, wbuf, len_in, nil, 0, nil, nil)
    if n <= 0 then return nil end
    local out = ffi.new("char[?]", n)
    local written = k32.WideCharToMultiByte(65001, 0, wbuf, len_in, out, n, nil, nil)
    if written <= 0 then return nil end
    if len_in < 0 and written > 0 then written = written - 1 end
    return ffi.string(out, written)
end

function M.get_env_utf8(name)
    if type(name) ~= "string" or #name == 0 then return nil end
    local ok, ffi, k32 = M.init_win32()
    if ok and k32 and ffi then
        local wn = M.utf8_to_wide(name)
        if wn then
            local req = k32.GetEnvironmentVariableW(wn, nil, 0)
            if req and req > 0 then
                local wbuf = ffi.new("uint16_t[?]", req)
                local got = k32.GetEnvironmentVariableW(wn, wbuf, req)
                if got and got > 0 then
                    return M.wide_to_utf8(wbuf, got)
                end
            end
        end
    end
    return os.getenv(name)
end

function M.dir_exists(path)
    if type(path) ~= "string" or #path == 0 then return false end
    local ok, _, k32 = M.init_win32()
    if ok and k32 then
        local bit = require("bit")
        local wp = M.utf8_to_wide(path:gsub("/", "\\"))
        if wp then
            local attr = k32.GetFileAttributesW(wp)
            return attr ~= 0xFFFFFFFF and bit.band(attr, 0x10) ~= 0
        end
    end
    return false
end

function M.ensure_dir(path)
    if type(path) ~= "string" or #path == 0 then return false end
    if proto.is_android() then
        if love and love.filesystem and love.filesystem.createDirectory then
            return pcall(love.filesystem.createDirectory, path)
        end
        return false
    end
    local norm = path:gsub("/", "\\"):gsub("\\+$", "")
    if #norm == 0 then return false end
    if M.dir_exists(norm) then return true end
    local ok, _, k32 = M.init_win32()
    if not ok or not k32 then return false end
    local prefix = ""
    local rest = norm
    local drv, tail = norm:match("^(%a:)[\\/](.*)$")
    if drv then
        prefix = drv
        rest = tail
    end
    for seg in rest:gmatch("[^\\]+") do
        prefix = (prefix ~= "") and (prefix .. "\\" .. seg) or seg
        if not M.dir_exists(prefix) then
            local wp = M.utf8_to_wide(prefix)
            if wp then pcall(k32.CreateDirectoryW, wp, nil) end
        end
    end
    return M.dir_exists(norm)
end

function M.write_file_utf8(path, bytes)
    if type(path) ~= "string" or #path == 0 or type(bytes) ~= "string" then
        return false, "invalid_args"
    end
    local ok, ffi, k32 = M.init_win32()
    if ok and k32 and ffi then
        local norm = path:gsub("/", "\\")
        local wp = M.utf8_to_wide(norm)
        if wp then
            local h = k32.CreateFileW(wp, 0x40000000, 1, nil, 2, 0x80, nil)
            local inv = ffi.cast("void*", -1)
            if h ~= nil and h ~= inv then
                local ptr = ffi.cast("const uint8_t*", bytes)
                local total = #bytes
                local off = 0
                local written = ffi.new("uint32_t[1]")
                local write_ok = true
                while off < total do
                    written[0] = 0
                    local chunk = math.min(65536, total - off)
                    local r = k32.WriteFile(h, ptr + off, chunk, written, nil)
                    local nw = tonumber(written[0]) or 0
                    if r == 0 or nw <= 0 then
                        write_ok = false
                        break
                    end
                    off = off + nw
                end
                k32.CloseHandle(h)
                if write_ok then return true, nil end
                return false, "win32_write_failed"
            end
        end
    end
    local f, err = io.open(path, "wb")
    if not f then return false, tostring(err) end
    f:write(bytes)
    f:flush()
    f:close()
    return true, nil
end

function M.read_file_utf8(path, max_bytes)
    if type(path) ~= "string" or #path == 0 then return nil, "invalid_path" end
    local ok, ffi, k32 = M.init_win32()
    if ok and k32 and ffi then
        local norm = path:gsub("/", "\\")
        local wp = M.utf8_to_wide(norm)
        if wp then
            local h = k32.CreateFileW(wp, 0x80000000, 3, nil, 3, 0x80, nil)
            local inv = ffi.cast("void*", -1)
            if h ~= nil and h ~= inv then
                local limit = tonumber(max_bytes) or (16 * 1024 * 1024)
                local buf = ffi.new("uint8_t[16384]")
                local bread = ffi.new("uint32_t[1]")
                local chunks, total = {}, 0
                while total < limit do
                    bread[0] = 0
                    local r = k32.ReadFile(h, buf, math.min(16384, limit - total), bread, nil)
                    local nr = tonumber(bread[0]) or 0
                    if r == 0 or nr <= 0 then break end
                    chunks[#chunks + 1] = ffi.string(buf, nr)
                    total = total + nr
                end
                k32.CloseHandle(h)
                return table.concat(chunks), nil
            end
        end
    end
    local f, err = io.open(path, "rb")
    if not f then return nil, tostring(err) end
    local data = f:read("*a")
    f:close()
    return data, nil
end

function M.delete_file_utf8(path)
    if type(path) ~= "string" or #path == 0 then return false end
    local ok, _, k32 = M.init_win32()
    if ok and k32 then
        local wp = M.utf8_to_wide(path:gsub("/", "\\"))
        if wp and k32.DeleteFileW(wp) ~= 0 then
            return true
        end
    end
    local ok_rm = os.remove(path)
    return ok_rm == true
end

function M.get_desktop_dir()
    if not M.is_windows() then return nil end
    local prof = M.get_env_utf8("USERPROFILE")
    if not prof or #prof == 0 then return nil end
    local desk = prof:gsub("[/\\]+$", "") .. "\\Desktop"
    if M.dir_exists(desk) then return desk end
    local od = M.get_env_utf8("OneDrive")
    if od and #od > 0 then
        local odd = od:gsub("[/\\]+$", "") .. "\\Desktop"
        if M.dir_exists(odd) then return odd end
    end
    return nil
end

function M.reveal_in_explorer(file_path)
    if type(file_path) ~= "string" or #file_path == 0 then return false end
    local ok, _, _, sh32 = M.init_win32()
    if not ok or not sh32 then return false end
    local norm = file_path:gsub("/", "\\")
    local w_op = M.utf8_to_wide("open")
    local w_exe = M.utf8_to_wide("explorer.exe")
    local w_arg = M.utf8_to_wide('/select,"' .. norm .. '"')
    if not (w_op and w_exe and w_arg) then return false end
    local ok_s = pcall(sh32.ShellExecuteW, nil, w_op, w_exe, w_arg, nil, 1)
    return ok_s == true
end

-- === Shared WinINet FFI Client (callable inside love.thread or main thread) ===

M.WININET_CDEF = [=[
    void* InternetOpenA(const char* lpszAgent, uint32_t dwAccessType, const char* lpszProxy, const char* lpszProxyBypass, uint32_t dwFlags);
    void* InternetOpenUrlA(void* hInternet, const char* lpszUrl, const char* lpszHeaders, uint32_t dwHeadersLength, uint32_t dwFlags, uintptr_t dwContext);
    int32_t HttpQueryInfoA(void* hRequest, uint32_t dwInfoLevel, void* lpBuffer, uint32_t* lpdwBufferLength, uint32_t* lpdwIndex);
    int32_t InternetReadFile(void* hFile, void* lpBuffer, uint32_t dwNumberOfBytesToRead, uint32_t* lpdwNumberOfBytesRead);
    int32_t InternetCloseHandle(void* hInternet);
    int32_t InternetSetOptionA(void* hInternet, uint32_t dwOption, void* lpBuffer, uint32_t dwBufferLength);
]=]

function M.open_wininet(user_agent, timeout_ms)
    local ok_ffi, ffi = pcall(require, "ffi")
    local ok_bit, bit = pcall(require, "bit")
    if not ok_ffi or not ffi or ffi.os ~= "Windows" or not ok_bit then
        return nil, nil, 0, "non_windows_or_no_ffi"
    end
    pcall(ffi.cdef, M.WININET_CDEF)
    local ok_lib, wi = pcall(ffi.load, "wininet")
    if not ok_lib or not wi then
        return nil, nil, 0, "无法加载 Windows 网络组件 (wininet)"
    end
    local hNet = wi.InternetOpenA(user_agent or "KR-MP-Client/2.4", 0, nil, nil, 0)
    if hNet == nil then
        return nil, nil, 0, "初始化网络句柄失败"
    end
    local timeout = ffi.new("uint32_t[1]", tonumber(timeout_ms) or 15000)
    pcall(wi.InternetSetOptionA, hNet, 2, timeout, 4)
    pcall(wi.InternetSetOptionA, hNet, 6, timeout, 4)
    local flags = bit.bor(0x00800000, 0x80000000, 0x04000000) -- SECURE | RELOAD | NO_CACHE_WRITE
    return wi, hNet, flags, nil
end

function M.wininet_get_text(wi, hNet, flags, url, headers, max_bytes)
    local ok_ffi, ffi = pcall(require, "ffi")
    if not ok_ffi or not wi or hNet == nil then return nil, 0 end
    local hdr_len = (type(headers) == "string") and #headers or 0
    local hUrl = wi.InternetOpenUrlA(hNet, url, headers, hdr_len, flags, 0)
    if hUrl == nil then return nil, 0 end
    local code = ffi.new("uint32_t[1]", 0)
    local clen = ffi.new("uint32_t[1]", 4)
    wi.HttpQueryInfoA(hUrl, 0x20000013, code, clen, nil)
    local limit = tonumber(max_bytes) or 1048576
    local chunks, total = {}, 0
    local buf = ffi.new("uint8_t[8192]")
    local bread = ffi.new("uint32_t[1]")
    while total < limit do
        bread[0] = 0
        local r = wi.InternetReadFile(hUrl, buf, 8192, bread)
        local n = tonumber(bread[0]) or 0
        if r == 0 or n <= 0 then break end
        chunks[#chunks + 1] = ffi.string(buf, n)
        total = total + n
    end
    wi.InternetCloseHandle(hUrl)
    return table.concat(chunks), tonumber(code[0]) or 0
end

-- Embeddable WinINet GET snippet for standalone love.thread workers without package.path (e.g. updater.lua)
-- Features: real HTTP status check (HttpQueryInfoA), HTTPS SECURE flag, reusable Keep-Alive hNet session,
-- and automatic PRECONFIG -> DIRECT fallback when a stale/closed local proxy breaks WinINet.
M.WININET_THREAD_GET_SRC = [===[
local function kr_wininet_open(user_agent, timeout_ms, access_type)
    local ok_ffi, ffi = pcall(require, "ffi")
    if not ok_ffi or not ffi or ffi.os ~= "Windows" then return nil, nil, nil end
    local ok_bit, bit = pcall(require, "bit")
    if not ok_bit then return nil, nil, nil end
    pcall(ffi.cdef, [=[
        void* InternetOpenA(const char* lpszAgent, uint32_t dwAccessType, const char* lpszProxy, const char* lpszProxyBypass, uint32_t dwFlags);
        void* InternetOpenUrlA(void* hInternet, const char* lpszUrl, const char* lpszHeaders, uint32_t dwHeadersLength, uint32_t dwFlags, uintptr_t dwContext);
        int32_t HttpQueryInfoA(void* hRequest, uint32_t dwInfoLevel, void* lpBuffer, uint32_t* lpdwBufferLength, uint32_t* lpdwIndex);
        int32_t InternetReadFile(void* hFile, void* lpBuffer, uint32_t dwNumberOfBytesToRead, uint32_t* lpdwNumberOfBytesRead);
        int32_t InternetCloseHandle(void* hInternet);
        int32_t InternetSetOptionA(void* hInternet, uint32_t dwOption, void* lpBuffer, uint32_t dwBufferLength);
    ]=])
    local ok_lib, wininet = pcall(ffi.load, "wininet")
    if not ok_lib or not wininet then return nil, nil, "wininet_load_fail" end
    local hNet = wininet.InternetOpenA(user_agent or "KR-MP-Updater/2.5", tonumber(access_type) or 0, nil, nil, 0)
    if hNet == nil then return nil, nil, "wininet_open_fail" end
    local timeout = ffi.new("uint32_t[1]", tonumber(timeout_ms) or 12000)
    pcall(wininet.InternetSetOptionA, hNet, 2, timeout, 4) -- CONNECT_TIMEOUT
    pcall(wininet.InternetSetOptionA, hNet, 5, timeout, 4) -- SEND_TIMEOUT
    pcall(wininet.InternetSetOptionA, hNet, 6, timeout, 4) -- RECEIVE_TIMEOUT
    return wininet, hNet, nil
end

local function kr_wininet_close(state)
    if type(state) == "table" and state.wininet and state.hNet ~= nil then
        pcall(state.wininet.InternetCloseHandle, state.hNet)
        state.hNet = nil
    end
end

local function kr_wininet_fetch_once(wininet, hNet, url, max_bytes)
    local ffi = require("ffi")
    local bit = require("bit")
    local flags = bit.bor(0x80000000, 0x04000000, 0x00000100) -- RELOAD | NO_CACHE_WRITE | PRAGMA_NOCACHE
    if url:sub(1, 8) == "https://" then
        flags = bit.bor(flags, 0x00800000) -- INTERNET_FLAG_SECURE
    end
    local hUrl = wininet.InternetOpenUrlA(hNet, url, nil, 0, flags, 0)
    if hUrl == nil then
        return nil, "wininet_openurl_fail", 0
    end
    local status = 0
    local code_buf = ffi.new("uint32_t[1]", 0)
    local code_len = ffi.new("uint32_t[1]", 4)
    if wininet.HttpQueryInfoA(hUrl, 0x20000013, code_buf, code_len, nil) ~= 0 then
        status = tonumber(code_buf[0]) or 0
    end
    if status ~= 0 and status ~= 200 then
        wininet.InternetCloseHandle(hUrl)
        return nil, "wininet_http_" .. tostring(status), status
    end
    local chunks, total = {}, 0
    local buf = ffi.new("uint8_t[16384]")
    local bytes_read = ffi.new("uint32_t[1]")
    local limit = tonumber(max_bytes) or (3 * 1024 * 1024)
    while total < limit do
        bytes_read[0] = 0
        local res = wininet.InternetReadFile(hUrl, buf, 16384, bytes_read)
        local n = tonumber(bytes_read[0]) or 0
        if res == 0 or n <= 0 then break end
        chunks[#chunks + 1] = ffi.string(buf, n)
        total = total + n
    end
    wininet.InternetCloseHandle(hUrl)
    local body = table.concat(chunks)
    if #body > 0 then return body, "wininet", status end
    return nil, "wininet_empty", status
end

local function kr_wininet_get(url, max_bytes, user_agent, timeout_ms, state)
    local ua = user_agent or "KR-MP-Updater/2.5"
    local to = tonumber(timeout_ms) or 12000
    local owns = (type(state) ~= "table")
    local st = owns and {} or state
    if not st.hNet then
        local wi, hNet, err = kr_wininet_open(ua, to, st.direct and 1 or 0)
        if not wi then return nil, err, 0 end
        st.wininet, st.hNet = wi, hNet
    end
    local body, tag, status = kr_wininet_fetch_once(st.wininet, st.hNet, url, max_bytes)
    -- If PRECONFIG (system proxy) failed to connect (e.g. stale/closed local proxy), retry DIRECT once!
    if not body and tag == "wininet_openurl_fail" and not st.direct then
        local wi2, hNet2 = kr_wininet_open(ua, to, 1)
        if wi2 and hNet2 ~= nil then
            local b2, t2, s2 = kr_wininet_fetch_once(wi2, hNet2, url, max_bytes)
            if b2 then
                kr_wininet_close(st)
                st.wininet, st.hNet, st.direct = wi2, hNet2, true
                body, tag, status = b2, "wininet_direct", s2
            else
                pcall(wi2.InternetCloseHandle, hNet2)
                if s2 and s2 ~= 0 then tag, status = t2, s2 end
            end
        end
    end
    if owns then kr_wininet_close(st) end
    return body, tag, status
end
]===]

-- Embeddable WinINet HTTPS/HTTP POST snippet for standalone love.thread workers (e.g. diagnostics_cloud.lua)
-- Supports native TLS, JSON request body, real HTTP status code + error body, and PRECONFIG -> DIRECT fallback.
M.WININET_THREAD_POST_SRC = [===[
local function kr_parse_http_url(url)
    if type(url) ~= "string" then return nil end
    local scheme, rest = url:match("^(https?)://(.+)$")
    if not scheme or not rest then return nil end
    local hostport, path = rest:match("^([^/]+)(/.*)$")
    if not hostport then
        hostport, path = rest, "/"
    end
    local host, port_str = hostport:match("^([^:]+):(%d+)$")
    local port
    if host and port_str then
        port = tonumber(port_str)
    else
        host = hostport
        port = (scheme == "https") and 443 or 80
    end
    if not host or #host == 0 or not port or port <= 0 or port > 65535 then return nil end
    return scheme, host, port, path
end

local function kr_wininet_post_once(wininet, access_type, url, body_str, content_type, user_agent, timeout_ms)
    local ffi = require("ffi")
    local bit = require("bit")
    local scheme, host, port, path = kr_parse_http_url(url)
    if not scheme then return nil, "invalid_url", 0 end

    local hNet = wininet.InternetOpenA(user_agent or "KR-MP-Diag/2.5", tonumber(access_type) or 0, nil, nil, 0)
    if hNet == nil then return nil, "wininet_open_fail", 0 end
    local to = ffi.new("uint32_t[1]", tonumber(timeout_ms) or 12000)
    pcall(wininet.InternetSetOptionA, hNet, 2, to, 4) -- CONNECT_TIMEOUT
    pcall(wininet.InternetSetOptionA, hNet, 5, to, 4) -- SEND_TIMEOUT
    pcall(wininet.InternetSetOptionA, hNet, 6, to, 4) -- RECEIVE_TIMEOUT

    local hConn = wininet.InternetConnectA(hNet, host, port, nil, nil, 3, 0, 0) -- INTERNET_SERVICE_HTTP = 3
    if hConn == nil then
        wininet.InternetCloseHandle(hNet)
        return nil, "wininet_connect_fail", 0
    end

    local flags = bit.bor(0x80000000, 0x04000000, 0x00000100, 0x00080000) -- RELOAD | NO_CACHE_WRITE | PRAGMA_NOCACHE | NO_COOKIES
    if scheme == "https" then
        flags = bit.bor(flags, 0x00800000) -- INTERNET_FLAG_SECURE
    end
    local hReq = wininet.HttpOpenRequestA(hConn, "POST", path, nil, nil, nil, flags, 0)
    if hReq == nil then
        wininet.InternetCloseHandle(hConn)
        wininet.InternetCloseHandle(hNet)
        return nil, "wininet_openreq_fail", 0
    end

    local hdrs = "Content-Type: " .. tostring(content_type or "application/json; charset=UTF-8") .. "\r\nAccept: application/json\r\n"
    local payload = tostring(body_str or "")
    local payload_ptr = (#payload > 0) and ffi.cast("void*", payload) or nil
    local sent = wininet.HttpSendRequestA(hReq, hdrs, #hdrs, payload_ptr, #payload)
    if sent == 0 then
        wininet.InternetCloseHandle(hReq)
        wininet.InternetCloseHandle(hConn)
        wininet.InternetCloseHandle(hNet)
        return nil, "wininet_send_fail", 0
    end

    local status = 0
    local code_buf = ffi.new("uint32_t[1]", 0)
    local code_len = ffi.new("uint32_t[1]", 4)
    if wininet.HttpQueryInfoA(hReq, 0x20000013, code_buf, code_len, nil) ~= 0 then
        status = tonumber(code_buf[0]) or 0
    end

    local chunks, total = {}, 0
    local buf = ffi.new("uint8_t[8192]")
    local bytes_read = ffi.new("uint32_t[1]")
    while total < 131072 do
        bytes_read[0] = 0
        local r = wininet.InternetReadFile(hReq, buf, 8192, bytes_read)
        local n = tonumber(bytes_read[0]) or 0
        if r == 0 or n <= 0 then break end
        chunks[#chunks + 1] = ffi.string(buf, n)
        total = total + n
    end
    wininet.InternetCloseHandle(hReq)
    wininet.InternetCloseHandle(hConn)
    wininet.InternetCloseHandle(hNet)
    return table.concat(chunks), "wininet", status
end

local function kr_wininet_post(url, body_str, content_type, user_agent, timeout_ms)
    local ok_ffi, ffi = pcall(require, "ffi")
    if not ok_ffi or not ffi or ffi.os ~= "Windows" then return nil, "non_windows", 0 end
    local ok_bit = pcall(require, "bit")
    if not ok_bit then return nil, "no_bit", 0 end
    pcall(ffi.cdef, [=[
        void* InternetOpenA(const char* lpszAgent, uint32_t dwAccessType, const char* lpszProxy, const char* lpszProxyBypass, uint32_t dwFlags);
        void* InternetConnectA(void* hInternet, const char* lpszServerName, uint16_t nServerPort, const char* lpszUserName, const char* lpszPassword, uint32_t dwService, uint32_t dwFlags, uintptr_t dwContext);
        void* HttpOpenRequestA(void* hConnect, const char* lpszVerb, const char* lpszObjectName, const char* lpszVersion, const char* lpszReferer, const char** lplpszAcceptTypes, uint32_t dwFlags, uintptr_t dwContext);
        int32_t HttpSendRequestA(void* hRequest, const char* lpszHeaders, uint32_t dwHeadersLength, void* lpOptional, uint32_t dwOptionalLength);
        int32_t HttpQueryInfoA(void* hRequest, uint32_t dwInfoLevel, void* lpBuffer, uint32_t* lpdwBufferLength, uint32_t* lpdwIndex);
        int32_t InternetReadFile(void* hFile, void* lpBuffer, uint32_t dwNumberOfBytesToRead, uint32_t* lpdwNumberOfBytesRead);
        int32_t InternetCloseHandle(void* hInternet);
        int32_t InternetSetOptionA(void* hInternet, uint32_t dwOption, void* lpBuffer, uint32_t dwBufferLength);
    ]=])
    local ok_lib, wininet = pcall(ffi.load, "wininet")
    if not ok_lib or not wininet then return nil, "wininet_load_fail", 0 end
    local body, tag, status = kr_wininet_post_once(wininet, 0, url, body_str, content_type, user_agent, timeout_ms)
    if not body and (tag == "wininet_connect_fail" or tag == "wininet_send_fail") then
        local b2, t2, s2 = kr_wininet_post_once(wininet, 1, url, body_str, content_type, user_agent, timeout_ms)
        if b2 or (s2 and s2 ~= 0) then
            return b2, (t2 == "wininet") and "wininet_direct" or t2, s2
        end
    end
    return body, tag, status
end
]===]

return M
