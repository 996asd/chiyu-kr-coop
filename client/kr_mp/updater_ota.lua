-- KR-MP Transactional OTA Staging, Backup, Atomic Commit & Boot Confirmation Helper
-- Flat sibling module extracted from updater.lua to keep every client module <= 1,000 lines.
-- Guarantees:
--   1. All incoming files are written into same-volume staging and SHA-256 re-verified on disk
--      BEFORE any live file is modified.
--   2. Every overwritten live file is backed up to .ota_backup/ (PC) or kr_mp_ota_backup/ (SaveDir).
--   3. kr_mp_ota_pending.json is persisted atomically before swapping; any mid-swap error triggers
--      immediate in-process rollback; post-restart boot failure or early crash triggers UH.lua auto-rollback.
--   4. boot.lua clears kr_mp_ota_pending.json & backup only after surviving 30 healthy love.update frames.
local proto = require("kr_mp.proto")
local win_util = require("kr_mp.win_util")

local M = {
    PENDING_FILE  = "kr_mp_ota_pending.json",
    BAD_VER_FILE  = "kr_mp_ota_bad_ver.json",
    PC_STAGE_REL  = "kr_mp/.ota_stage",
    PC_BACKUP_REL = "kr_mp/.ota_backup",
    SD_STAGE_DIR  = "kr_mp_ota_stage",
    SD_BACKUP_DIR = "kr_mp_ota_backup",
}

local function fs_exists(FS, rel)
    if not FS then return false end
    if FS.getInfo then
        local ok, info = pcall(FS.getInfo, rel)
        return ok and info ~= nil
    elseif FS.isFile then
        local ok, isf = pcall(FS.isFile, rel)
        return ok and isf == true
    end
    return false
end

function M.has_savedir_ota_marker()
    return fs_exists(love and love.filesystem, "kr_mp_ota_active.txt")
end

local function fs_rm_tree(FS, dir)
    if not FS or not dir or #dir == 0 then return end
    local ok, items = pcall(FS.getDirectoryItems, dir)
    if ok and type(items) == "table" then
        for _, name in ipairs(items) do
            local p = dir .. "/" .. name
            local is_dir = false
            if FS.getInfo then
                local ok_i, info = pcall(FS.getInfo, p)
                is_dir = ok_i and type(info) == "table" and info.type == "directory"
            elseif FS.isDirectory then
                local ok_d, d = pcall(FS.isDirectory, p)
                is_dir = ok_d and d == true
            end
            if is_dir then
                fs_rm_tree(FS, p)
            else
                pcall(FS.remove, p)
            end
        end
    end
    pcall(FS.remove, dir)
end

function M.clear_stale_savedir_ota()
    if proto.is_android() or not M.has_savedir_ota_marker() then return end
    local FS = love and love.filesystem
    if not FS then return end
    fs_rm_tree(FS, "kr_mp")
    fs_rm_tree(FS, M.SD_STAGE_DIR)
    fs_rm_tree(FS, M.SD_BACKUP_DIR)
    pcall(FS.remove, "kr_mp_ota_active.txt")
    pcall(FS.remove, M.PENDING_FILE)
end

function M.pc_client_path(rel)
    local base = win_util.get_base_dir()
    return base:gsub("[/\\]+$", "") .. "\\" .. tostring(rel or ""):gsub("/", "\\")
end

function M.probe_pc_gamedir_writable()
    local probe = M.pc_client_path("kr_mp/.ota_write_probe")
    local dir = probe:match("^(.+)\\[^\\]+$")
    if dir then win_util.ensure_dir(dir) end
    local ok = win_util.write_file_utf8(probe, "ok")
    if ok then
        win_util.delete_file_utf8(probe)
        return true
    end
    return false
end

function M.read_local_client_file(rel)
    if proto.is_android() or M.has_savedir_ota_marker() then
        if love and love.filesystem and love.filesystem.read then
            local ok, data = pcall(love.filesystem.read, rel)
            if ok and type(data) == "string" then return data end
        end
        if proto.is_android() then return nil end
    end
    local data = win_util.read_file_utf8(M.pc_client_path(rel))
    if type(data) == "string" then return data end
    if love and love.filesystem and love.filesystem.read then
        local ok, ldata = pcall(love.filesystem.read, rel)
        if ok and type(ldata) == "string" then return ldata end
    end
    return nil
end

function M.write_local_client_file(rel, bytes, use_savedir)
    if proto.is_android() or use_savedir then
        local FS = love and love.filesystem
        if not FS or not FS.write then return false, "no_love_fs" end
        local dir = rel:match("^(.+)/[^/]+$")
        if dir and dir ~= "" then pcall(FS.createDirectory, dir) end
        local ok, err = FS.write(rel, bytes)
        return ok == true, err
    end
    local p = M.pc_client_path(rel)
    local dir = p:match("^(.+)\\[^\\]+$")
    if dir and dir ~= "" then win_util.ensure_dir(dir) end
    return win_util.write_file_atomic_utf8(p, bytes)
end

local function safe_rel(rel)
    return type(rel) == "string" and rel:sub(1, 6) == "kr_mp/" and (not rel:find("..", 1, true))
end

local function sub_rel(rel)
    return rel:sub(7) -- strip leading "kr_mp/"
end

local function pc_pending_path() return M.pc_client_path("kr_mp/" .. M.PENDING_FILE) end
local function pc_bad_ver_path() return M.pc_client_path("kr_mp/" .. M.BAD_VER_FILE) end

function M.read_pending()
    local FS = love and love.filesystem
    if FS and FS.read and fs_exists(FS, M.PENDING_FILE) then
        local ok, raw = pcall(FS.read, M.PENDING_FILE)
        if ok and type(raw) == "string" and #raw > 0 then
            local obj = proto.decode(raw)
            if type(obj) == "table" then return obj, "savedir" end
        end
    end
    if not proto.is_android() then
        local raw = win_util.read_file_utf8(pc_pending_path())
        if type(raw) == "string" and #raw > 0 then
            local obj = proto.decode(raw)
            if type(obj) == "table" then return obj, "pc_gamedir" end
        end
    end
    return nil, nil
end

function M.read_bad_version()
    local FS = love and love.filesystem
    if FS and FS.read and fs_exists(FS, M.BAD_VER_FILE) then
        local ok, raw = pcall(FS.read, M.BAD_VER_FILE)
        if ok and type(raw) == "string" and #raw > 0 then
            local obj = proto.decode(raw)
            if type(obj) == "table" and type(obj.version) == "string" and #obj.version > 0 then
                return obj, "savedir"
            end
        end
    end
    if not proto.is_android() then
        local raw = win_util.read_file_utf8(pc_bad_ver_path())
        if type(raw) == "string" and #raw > 0 then
            local obj = proto.decode(raw)
            if type(obj) == "table" and type(obj.version) == "string" and #obj.version > 0 then
                return obj, "pc_gamedir"
            end
        end
    end
    return nil, nil
end

function M.write_bad_version(ver, prev_ver, reason, use_savedir)
    local obj = {
        version = tostring(ver or ""),
        prev_version = tostring(prev_ver or proto.MOD_VERSION),
        reason = tostring(reason or "boot_failed"),
        rolled_back_at = os.time(),
    }
    local payload = proto.encode(obj)
    if proto.is_android() or use_savedir then
        local FS = love and love.filesystem
        if FS and FS.write then
            return pcall(FS.write, M.BAD_VER_FILE, payload)
        end
        return false
    end
    return win_util.write_file_atomic_utf8(pc_bad_ver_path(), payload)
end

function M.clear_bad_version()
    local FS = love and love.filesystem
    if FS and FS.remove and fs_exists(FS, M.BAD_VER_FILE) then
        pcall(FS.remove, M.BAD_VER_FILE)
    end
    if not proto.is_android() then
        win_util.delete_file_utf8(pc_bad_ver_path())
    end
end

local function cleanup_pc_rel_list(root_rel, rels)
    local dirs = {}
    for _, rel in ipairs(rels or {}) do
        local fp = M.pc_client_path(root_rel .. "/" .. sub_rel(rel))
        win_util.delete_file_utf8(fp)
        local d = fp:match("^(.+)\\[^\\]+$")
        if d then dirs[d] = true end
    end
    local dlist = {}
    for d in pairs(dirs) do dlist[#dlist + 1] = d end
    table.sort(dlist, function(a, b) return #a > #b end)
    for _, d in ipairs(dlist) do win_util.remove_dir_utf8(d) end
    win_util.remove_dir_utf8(M.pc_client_path(root_rel .. "/assets"))
    win_util.remove_dir_utf8(M.pc_client_path(root_rel))
end

local function rollback_pc_in_process(backed_up, added_files)
    for _, rel in ipairs(backed_up or {}) do
        local bp = M.pc_client_path(M.PC_BACKUP_REL .. "/" .. sub_rel(rel))
        local lp = M.pc_client_path(rel)
        if win_util.file_exists(bp) then
            win_util.move_file_utf8(bp, lp)
        end
    end
    for _, rel in ipairs(added_files or {}) do
        win_util.delete_file_utf8(M.pc_client_path(rel))
    end
    win_util.delete_file_utf8(pc_pending_path())
    cleanup_pc_rel_list(M.PC_BACKUP_REL, backed_up)
end

local function commit_pc_atomic(all_files, rels, expect_hashes, target_ver, prev_ver, sha256_fn)
    -- 1. Stage all incoming files to same-volume kr_mp/.ota_stage/
    for _, rel in ipairs(rels) do
        local sp = M.pc_client_path(M.PC_STAGE_REL .. "/" .. sub_rel(rel))
        local ok_w, werr = win_util.write_file_atomic_utf8(sp, all_files[rel])
        if not ok_w then
            cleanup_pc_rel_list(M.PC_STAGE_REL, rels)
            return false, "stage_write_failed:" .. rel .. ":" .. tostring(werr), 0
        end
    end
    -- 2. Re-read every staged file from disk & verify SHA-256 before touching live tree
    for _, rel in ipairs(rels) do
        local sp = M.pc_client_path(M.PC_STAGE_REL .. "/" .. sub_rel(rel))
        local disk_bytes = win_util.read_file_utf8(sp)
        local want = (expect_hashes and expect_hashes[rel]) or (sha256_fn and sha256_fn(all_files[rel]))
        if not disk_bytes or (sha256_fn and want and sha256_fn(disk_bytes) ~= want) then
            cleanup_pc_rel_list(M.PC_STAGE_REL, rels)
            return false, "stage_verify_failed:" .. rel, 0
        end
    end
    -- 3. Backup every affected live file to kr_mp/.ota_backup/
    local backed_up, added_files = {}, {}
    for _, rel in ipairs(rels) do
        local lp = M.pc_client_path(rel)
        if win_util.file_exists(lp) then
            local bp = M.pc_client_path(M.PC_BACKUP_REL .. "/" .. sub_rel(rel))
            local ok_c, cerr = win_util.copy_file_utf8(lp, bp)
            if not ok_c or not win_util.file_exists(bp) then
                cleanup_pc_rel_list(M.PC_STAGE_REL, rels)
                cleanup_pc_rel_list(M.PC_BACKUP_REL, backed_up)
                return false, "backup_failed:" .. rel .. ":" .. tostring(cerr), 0
            end
            backed_up[#backed_up + 1] = rel
        else
            added_files[#added_files + 1] = rel
        end
    end
    -- 4. Persist pending confirmation marker BEFORE swapping live files (survives mid-swap power loss!)
    local pending = {
        version = target_ver,
        prev_version = prev_ver,
        mode = "pc_gamedir",
        attempts = 0,
        backup_dir = M.PC_BACKUP_REL,
        files = backed_up,
        added_files = added_files,
        created_at = os.time(),
    }
    local ok_p, perr = win_util.write_file_atomic_utf8(pc_pending_path(), proto.encode(pending))
    if not ok_p then
        cleanup_pc_rel_list(M.PC_STAGE_REL, rels)
        cleanup_pc_rel_list(M.PC_BACKUP_REL, backed_up)
        return false, "pending_write_failed:" .. tostring(perr), 0
    end
    -- 5. Atomically swap staged files into live kr_mp/ via MoveFileExW(REPLACE_EXISTING|WRITE_THROUGH)
    local swapped = 0
    for _, rel in ipairs(rels) do
        local sp = M.pc_client_path(M.PC_STAGE_REL .. "/" .. sub_rel(rel))
        local lp = M.pc_client_path(rel)
        local ok_m, merr = win_util.move_file_utf8(sp, lp)
        if not ok_m then
            rollback_pc_in_process(backed_up, added_files)
            cleanup_pc_rel_list(M.PC_STAGE_REL, rels)
            return false, "atomic_move_failed:" .. rel .. ":" .. tostring(merr), 0
        end
        swapped = swapped + 1
    end
    cleanup_pc_rel_list(M.PC_STAGE_REL, rels)
    M.clear_stale_savedir_ota()
    return true, nil, swapped
end

local function is_savedir_owned_file(FS, rel)
    if not fs_exists(FS, rel) then return false end
    if FS.getRealDirectory and FS.getSaveDirectory then
        local ok_r, rdir = pcall(FS.getRealDirectory, rel)
        local ok_s, sdir = pcall(FS.getSaveDirectory)
        if ok_r and ok_s and type(rdir) == "string" and type(sdir) == "string" then
            return rdir:gsub("[/\\]+$", "") == sdir:gsub("[/\\]+$", "")
        end
    end
    return M.has_savedir_ota_marker()
end

local function commit_savedir_atomic(all_files, rels, expect_hashes, target_ver, prev_ver, sha256_fn)
    local FS = love and love.filesystem
    if not FS or not FS.write or not FS.read then
        return false, "no_love_fs", 0
    end
    fs_rm_tree(FS, M.SD_STAGE_DIR)
    -- 1. Stage all files into SaveDir kr_mp_ota_stage/
    for _, rel in ipairs(rels) do
        local sp = M.SD_STAGE_DIR .. "/" .. rel
        local dir = sp:match("^(.+)/[^/]+$")
        if dir then pcall(FS.createDirectory, dir) end
        local ok_w, werr = FS.write(sp, all_files[rel])
        if not ok_w then
            fs_rm_tree(FS, M.SD_STAGE_DIR)
            return false, "stage_write_failed:" .. rel .. ":" .. tostring(werr), 0
        end
    end
    -- 2. Re-read staged files & verify SHA-256
    for _, rel in ipairs(rels) do
        local sp = M.SD_STAGE_DIR .. "/" .. rel
        local ok_r, disk_bytes = pcall(FS.read, sp)
        local want = (expect_hashes and expect_hashes[rel]) or (sha256_fn and sha256_fn(all_files[rel]))
        if not ok_r or type(disk_bytes) ~= "string" or (sha256_fn and want and sha256_fn(disk_bytes) ~= want) then
            fs_rm_tree(FS, M.SD_STAGE_DIR)
            return false, "stage_verify_failed:" .. rel, 0
        end
    end
    -- 3. Backup any existing SaveDir override files into kr_mp_ota_backup/
    local had_prior_ota = M.has_savedir_ota_marker()
    fs_rm_tree(FS, M.SD_BACKUP_DIR)
    local backed_up, added_files = {}, {}
    for _, rel in ipairs(rels) do
        if had_prior_ota and is_savedir_owned_file(FS, rel) then
            local ok_r, old_bytes = pcall(FS.read, rel)
            if ok_r and type(old_bytes) == "string" then
                local bp = M.SD_BACKUP_DIR .. "/" .. rel
                local bdir = bp:match("^(.+)/[^/]+$")
                if bdir then pcall(FS.createDirectory, bdir) end
                local ok_b, berr = FS.write(bp, old_bytes)
                if not ok_b then
                    fs_rm_tree(FS, M.SD_STAGE_DIR)
                    fs_rm_tree(FS, M.SD_BACKUP_DIR)
                    return false, "backup_failed:" .. rel .. ":" .. tostring(berr), 0
                end
                backed_up[#backed_up + 1] = rel
            else
                added_files[#added_files + 1] = rel
            end
        else
            added_files[#added_files + 1] = rel
        end
    end
    -- 4. Write kr_mp_ota_pending.json before flipping SaveDir overrides
    local pending = {
        version = target_ver,
        prev_version = prev_ver,
        mode = "savedir",
        attempts = 0,
        backup_dir = M.SD_BACKUP_DIR,
        had_prior_ota = had_prior_ota,
        files = backed_up,
        added_files = added_files,
        created_at = os.time(),
    }
    local ok_p, perr = FS.write(M.PENDING_FILE, proto.encode(pending))
    if not ok_p then
        fs_rm_tree(FS, M.SD_STAGE_DIR)
        fs_rm_tree(FS, M.SD_BACKUP_DIR)
        return false, "pending_write_failed:" .. tostring(perr), 0
    end
    -- 5. Commit staged files into live SaveDir paths (rollback immediately on any error)
    local written = 0
    for _, rel in ipairs(rels) do
        local dir = rel:match("^(.+)/[^/]+$")
        if dir and dir ~= "" then pcall(FS.createDirectory, dir) end
        local ok_w, werr = FS.write(rel, all_files[rel])
        if not ok_w then
            for _, brel in ipairs(backed_up) do
                local ok_rb, bdata = pcall(FS.read, M.SD_BACKUP_DIR .. "/" .. brel)
                if ok_rb and type(bdata) == "string" then pcall(FS.write, brel, bdata) end
            end
            for _, arel in ipairs(added_files) do pcall(FS.remove, arel) end
            pcall(FS.remove, M.PENDING_FILE)
            fs_rm_tree(FS, M.SD_STAGE_DIR)
            fs_rm_tree(FS, M.SD_BACKUP_DIR)
            return false, "savedir_write_failed:" .. rel .. ":" .. tostring(werr), 0
        end
        written = written + 1
    end
    pcall(FS.write, "kr_mp_ota_active.txt", tostring(target_ver) .. "\n" .. tostring(os.time()))
    fs_rm_tree(FS, M.SD_STAGE_DIR)
    return true, nil, written
end

function M.commit_files(opts)
    opts = opts or {}
    local files_map = opts.files_map
    if type(files_map) ~= "table" then return false, "invalid_files_map", 0, false end

    local all_files, rels = {}, {}
    local file_count = 0
    for rel, bytes in pairs(files_map) do
        if not safe_rel(rel) or type(bytes) ~= "string" then
            return false, "unsafe_or_invalid_rel:" .. tostring(rel), 0, false
        end
        all_files[rel] = bytes
        rels[#rels + 1] = rel
        file_count = file_count + 1
    end
    if file_count == 0 then return false, "empty_files_map", 0, false end

    if type(opts.manifest_raw) == "string" and #opts.manifest_raw > 0 and not all_files["kr_mp/manifest.json"] then
        all_files["kr_mp/manifest.json"] = opts.manifest_raw
        rels[#rels + 1] = "kr_mp/manifest.json"
    end
    table.sort(rels)

    local use_savedir = opts.use_savedir
    if use_savedir == nil then
        use_savedir = proto.is_android()
        if not use_savedir and not M.probe_pc_gamedir_writable() then
            use_savedir = true
            if opts.log_fn then
                opts.log_fn("[UPDATER] GameDir read-only/UAC; committing OTA to SaveDir fallback")
            end
        end
    end

    local target_ver = tostring(opts.target_version or proto.MOD_VERSION)
    local prev_ver = tostring(opts.prev_version or proto.MOD_VERSION)
    local ok, err, swapped
    if use_savedir then
        ok, err, swapped = commit_savedir_atomic(all_files, rels, opts.expected_hashes, target_ver, prev_ver, opts.sha256_fn)
    else
        ok, err, swapped = commit_pc_atomic(all_files, rels, opts.expected_hashes, target_ver, prev_ver, opts.sha256_fn)
    end
    if not ok then
        return false, err, 0, use_savedir
    end
    return true, nil, file_count, use_savedir
end

function M.confirm_boot_success(boot)
    local pending, loc = M.read_pending()
    if not pending then return false end

    local FS = love and love.filesystem
    if loc == "savedir" then
        if FS then
            pcall(FS.remove, M.PENDING_FILE)
            fs_rm_tree(FS, M.SD_BACKUP_DIR)
            fs_rm_tree(FS, M.SD_STAGE_DIR)
        end
    else
        win_util.delete_file_utf8(pc_pending_path())
        cleanup_pc_rel_list(M.PC_BACKUP_REL, pending.files)
        cleanup_pc_rel_list(M.PC_STAGE_REL, pending.files)
    end
    -- Clear older bad-version blacklist once a new version has cleanly confirmed healthy
    local bad = M.read_bad_version()
    if bad and bad.version ~= tostring(pending.version or "") then
        M.clear_bad_version()
    end
    if boot and boot.log then
        boot:log("[OTA] Boot confirmed healthy after 30 frames (v%s, mode=%s); cleared pending & backup.",
            tostring(pending.version or proto.MOD_VERSION), tostring(loc))
    end
    return true
end

return M
