local DocSettings = require("docsettings")
local ffiutil = require("ffi/util")
local lfs = require("libs/libkoreader-lfs")
local util = require("util")

local Catalog = {}

local SUPPORTED = { epub = true, pdf = true, cbz = true }
local hash_cache = {}

local function extension(path)
    local suffix = path:match("%.([^%.\\/]+)$")
    return suffix and suffix:lower() or nil
end

local function basename(path)
    return path:match("([^/\\]+)$") or path
end

local function fileIdentity(path, attributes)
    local cached = hash_cache[path]
    if cached and cached.size == attributes.size and cached.mtime == attributes.modification then
        return cached.id
    end

    local ok, digest = pcall(util.partialMD5, path)
    if not ok or type(digest) ~= "string" or digest == "" then
        return nil
    end

    hash_cache[path] = {
        id = digest:lower(),
        size = attributes.size or 0,
        mtime = attributes.modification or 0,
    }
    return digest:lower()
end

local function getSettings(path)
    local ok, settings = pcall(DocSettings.open, DocSettings, path)
    if ok and settings then
        return settings
    end
end

local function copyArray(source)
    local result = {}
    if type(source) == "table" then
        for i, item in ipairs(source) do
            result[i] = item
        end
    end
    return result
end

function Catalog.getState(plugin, path, id)
    local doc_settings = getSettings(path)
    local data = doc_settings and doc_settings.data or {}
    local state = {
        id = id,
        name = basename(path),
        updated_at = tonumber(data.peer_sync_updated_at) or 0,
        percent = tonumber(data.percent_finished) or 0,
        annotations = copyArray(data.annotations),
    }

    if data.last_page ~= nil then
        state.position = { kind = "page", value = data.last_page }
    elseif data.last_xpointer ~= nil then
        state.position = { kind = "xpointer", value = data.last_xpointer }
    elseif data.last_epubcfi ~= nil then
        state.position = { kind = "epubcfi", value = data.last_epubcfi }
    end

    local ui = plugin and plugin.ui
    if ui and ui.document and ui.document.file == path then
        local position, kind
        if ui.document.info and ui.document.info.has_pages and ui.paging then
            position = ui.paging:getLastProgress()
            kind = "page"
        elseif ui.rolling then
            position = ui.rolling:getLastProgress()
            kind = "xpointer"
        end
        if position ~= nil and (state.position ~= nil or (tonumber(plugin.live_updated_at) or 0) > 0) then
            state.position = { kind = kind, value = position }
        end
        if ui.view and ui.view.footer and ui.view.footer.percent_finished ~= nil then
            state.percent = tonumber(ui.view.footer.percent_finished) or state.percent
        end
        if ui.annotation and type(ui.annotation.annotations) == "table" then
            state.annotations = copyArray(ui.annotation.annotations)
        end
        state.updated_at = math.max(state.updated_at, tonumber(plugin.live_updated_at) or 0)
    end

    return state
end

local function makeEntry(plugin, path, attributes)
    local ext = extension(path)
    if not ext or not SUPPORTED[ext] then
        return nil
    end

    local id = fileIdentity(path, attributes)
    if not id then
        return nil
    end

    local doc_settings = getSettings(path)
    local summary = doc_settings and doc_settings:readSetting("summary") or {}
    local state = Catalog.getState(plugin, path, id)
    local title = type(summary) == "table" and summary.title or nil

    return {
        id = id,
        name = basename(path),
        title = type(title) == "string" and title ~= "" and title or basename(path),
        format = ext,
        size = attributes.size or 0,
        modified = attributes.modification or 0,
        percent = state.percent,
        has_annotations = #state.annotations > 0,
        path = path,
    }
end

local function skipDirectory(name)
    local lower = name:lower()
    return lower == ".git"
        or lower == "cache"
        or lower == "tmp"
        or lower:match("%.sdr$")
end

local function scanDirectory(plugin, root, books, seen_paths, visited_dirs, budget, depth)
    if budget.count >= budget.max_count or depth > budget.max_depth then
        return
    end

    local real_root = ffiutil.realpath(root) or root
    if visited_dirs[real_root] then
        return
    end
    visited_dirs[real_root] = true

    local ok, iterator, directory = pcall(lfs.dir, root)
    if not ok or not iterator then
        return
    end

    for name in iterator, directory do
        if name ~= "." and name ~= ".." and budget.count < budget.max_count then
            local path = ffiutil.joinPath(root, name)
            local attributes = lfs.attributes(path)
            if attributes and attributes.mode == "directory" then
                if not skipDirectory(name) then
                    scanDirectory(plugin, path, books, seen_paths, visited_dirs, budget, depth + 1)
                end
            elseif attributes and attributes.mode == "file" and not seen_paths[path] then
                local entry = makeEntry(plugin, path, attributes)
                if entry then
                    books[entry.id] = books[entry.id] or entry
                    seen_paths[path] = true
                    budget.count = budget.count + 1
                end
            end
        end
    end
end

function Catalog.scan(plugin)
    local books, seen_paths, visited_dirs = {}, {}, {}
    local budget = { count = 0, max_count = 1500, max_depth = 12 }

    for _, root in ipairs(plugin:getSharedRoots()) do
        if type(root) == "string" and root ~= "" then
            scanDirectory(plugin, root, books, seen_paths, visited_dirs, budget, 0)
        end
    end

    local ui = plugin.ui
    if ui and ui.document and ui.document.file then
        local path = ui.document.file
        local attributes = lfs.attributes(path)
        if attributes and attributes.mode == "file" then
            local entry = makeEntry(plugin, path, attributes)
            if entry then
                books[entry.id] = entry
            end
        end
    end

    local result = {}
    for _, entry in pairs(books) do
        table.insert(result, {
            id = entry.id,
            name = entry.name,
            title = entry.title,
            format = entry.format,
            size = entry.size,
            modified = entry.modified,
            percent = entry.percent,
            has_annotations = entry.has_annotations,
        })
    end
    table.sort(result, function(left, right)
        return left.title:lower() < right.title:lower()
    end)
    return result
end

function Catalog.find(plugin, id)
    if type(id) ~= "string" or not id:match("^[%x]+$") then
        return nil
    end

    local seen, books, visited_dirs = {}, {}, {}
    local budget = { count = 0, max_count = 1500, max_depth = 12 }
    for _, root in ipairs(plugin:getSharedRoots()) do
        scanDirectory(plugin, root, books, seen, visited_dirs, budget, 0)
        for _, entry in pairs(books) do
            if entry.id == id then
                return entry
            end
        end
    end

    local ui = plugin.ui
    if ui and ui.document and ui.document.file then
        local path = ui.document.file
        local attributes = lfs.attributes(path)
        if attributes and attributes.mode == "file" then
            local entry = makeEntry(plugin, path, attributes)
            if entry and entry.id == id then
                return entry
            end
        end
    end
end

return Catalog