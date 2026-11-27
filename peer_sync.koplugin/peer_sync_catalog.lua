local DocSettings = require("docsettings")
local ffiutil = require("ffi/util")
local lfs = require("libs/libkoreader-lfs")
local util = require("util")

local Catalog = {}
local supported = {
    azw = true, azw3 = true, cb7 = true, cbr = true, cbt = true, cbz = true,
    chm = true, djv = true, djvu = true, doc = true, docx = true,
    epub = true, epub3 = true, fb2 = true, ["fb2.zip"] = true, fb3 = true,
    html = true, htmlz = true, mobi = true, odt = true, pdb = true, pdf = true,
    prc = true, rtf = true, txt = true, xhtml = true, xps = true,
}

local function extension(path)
    local name = path:lower():match("([^/]+)$") or path
    local suffix = name:match("%.([^%.]+)$")
    if suffix == "zip" then
        suffix = name:match("%.([^%.]+%.zip)$")
    end
    return supported[suffix] and suffix or nil
end

local function basename(path)
    return path:match("([^/\\]+)$") or path
end

function Catalog.identify(plugin, path, attributes)
    if not extension(path) then return nil end
    attributes = attributes or lfs.attributes(path)
    if not attributes or attributes.mode ~= "file" then return nil end

    local cache = plugin.book_hashes
    local cached = cache[path]
    if cached and cached.size == attributes.size and cached.mtime == attributes.modification then
        return cached
    end
    local digest = util.partialMD5(path)
    if not digest then return nil end
    local entry = {
        id = digest:lower(),
        path = path,
        size = attributes.size,
        mtime = attributes.modification,
    }
    cache[path] = entry
    return entry
end

function Catalog.getLivePosition(ui)
    local reader = ui.document.info.has_pages and ui.paging or ui.rolling
    if reader then
        local progress = reader:getLastProgress()
        if progress then
            return { kind = reader == ui.paging and "page" or "xpointer", value = progress },
                reader:getLastPercent()
        end
    end
end

function Catalog.getState(plugin, path, id)
    local ui = plugin.ui
    local active = ui and ui.document and ui.document.file == path and ui.doc_settings
    local settings = active and ui.doc_settings or DocSettings:open(path)
    local data = settings.data
    local title = type(data.doc_props) == "table" and data.doc_props.title
    local state = {
        id = id,
        name = basename(path),
        title = type(title) == "string" and title ~= "" and title or nil,
        updated_at = tonumber(data.peer_sync_position_at) or 0,
        percent = tonumber(data.percent_finished) or 0,
        annotations = data.annotations or {},
    }

    if active and ui.rolling and data.last_xpointer then
        state.position = { kind = "xpointer", value = data.last_xpointer }
    elseif data.last_page then
        state.position = { kind = "page", value = data.last_page }
    elseif data.last_xpointer then
        state.position = { kind = "xpointer", value = data.last_xpointer }
    elseif data.last_epubcfi then
        state.position = { kind = "epubcfi", value = data.last_epubcfi }
    end

    if active then
        if plugin.live_position then
            state.position = plugin.live_position
            state.updated_at = plugin.live_updated_at
            state.percent = plugin.live_percent or state.percent
        end
        if ui.annotation and ui.annotation.annotations then
            state.annotations = ui.annotation.annotations
        end
    end
    return state
end

local function visitBooks(plugin, visit)
    local ui = plugin.ui
    if ui and ui.document and ui.document.file then
        if visit(ui.document.file, lfs.attributes(ui.document.file)) then return end
    end

    local directories = plugin:getSharedRoots()
    local visited = {}
    while #directories > 0 do
        local root = table.remove(directories)
        local real_root = ffiutil.realpath(root)
        if real_root and not visited[real_root] then
            visited[real_root] = true
            local ok, iterator, directory = pcall(lfs.dir, root)
            if ok and iterator then
                for name in iterator, directory do
                    if name:sub(1, 1) ~= "." then
                        local path = ffiutil.joinPath(root, name)
                        local attributes = lfs.symlinkattributes(path)
                        if attributes and attributes.mode == "directory" and not name:lower():match("%.sdr$") then
                            directories[#directories + 1] = path
                        elseif attributes and attributes.mode == "file" and extension(path) then
                            if visit(path, attributes) then
                                directory:close()
                                return
                            end
                        end
                    end
                end
            end
        end
    end
end

function Catalog.scan(plugin)
    local result, index = {}, {}
    visitBooks(plugin, function(path, attributes)
        local entry = Catalog.identify(plugin, path, attributes)
        if entry and not index[entry.id] then
            index[entry.id] = entry
            local state = Catalog.getState(plugin, path, entry.id)
            result[#result + 1] = {
                id = entry.id,
                name = state.name,
                title = state.title or state.name,
                format = extension(path),
                size = entry.size,
                modified = entry.mtime,
                percent = state.percent,
                has_annotations = #state.annotations > 0,
            }
        end
    end)
    plugin.book_index = index
    table.sort(result, function(left, right)
        return left.title:lower() < right.title:lower()
    end)
    return result, index
end

function Catalog.find(plugin, id)
    local ui = plugin.ui
    if ui and ui.document then
        local open = Catalog.identify(plugin, ui.document.file)
        if open and open.id == id then return open end
    end

    local cached = plugin.book_index[id]
    if cached then
        local entry = Catalog.identify(plugin, cached.path, lfs.symlinkattributes(cached.path))
        if entry and entry.id == id then return entry end
        plugin.book_index[id] = nil
    end

    local found
    visitBooks(plugin, function(path, attributes)
        local entry = Catalog.identify(plugin, path, attributes)
        if entry then
            plugin.book_index[entry.id] = entry
            if entry.id == id then
                found = entry
                return true
            end
        end
    end)
    return found
end

return Catalog
