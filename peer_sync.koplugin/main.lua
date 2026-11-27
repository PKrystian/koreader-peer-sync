local ConfirmBox = require("ui/widget/confirmbox")
local DataStorage = require("datastorage")
local DocSettings = require("docsettings")
local Event = require("ui/event")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local LuaSettings = require("luasettings")
local Menu = require("ui/widget/menu")
local UIManager = require("ui/uimanager")
local Utf8Proc = require("ffi/utf8proc")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local rapidjson = require("rapidjson")
local util = require("util")
local socket = require("socket")

local Catalog = require("peer_sync_catalog")
local Client = require("peer_sync_client")
local Server = require("peer_sync_server")

local PeerSync = WidgetContainer:extend{
    name = "peer_sync",
    is_doc_only = false,
    port = 52177,
}

local CATALOG_TIMEOUT = 15
local BOOK_STATE_TIMEOUT = 10
local AUTO_SYNC_TIMEOUT = 2
local MANUAL_SYNC_TIMEOUT = 10
local AUTO_SYNC_INTERVAL = 8
local DOWNLOAD_NAME_LIMIT = 120
local active_instance

local DEFAULTS = {
    device_name = "KOReader",
    shared_key = "",
    library_root = "",
    download_dir = DataStorage:getDataDir() .. "/peer_sync_downloads",
    peers = {},
    pending_states = {},
    auto_sync = true,
}

local function parentPath(path)
    return path and path:match("^(.*)[/\\][^/\\]+$") or ""
end

local function copyTable(value)
    if type(value) ~= "table" then
        return value
    end
    local ok, encoded = pcall(rapidjson.encode, value)
    if not ok then
        return {}
    end
    local decoded_ok, decoded = pcall(rapidjson.decode, encoded)
    return decoded_ok and decoded or {}
end

local function stableValue(value)
    local kind = type(value)
    if kind ~= "table" then
        return kind .. ":" .. tostring(value)
    end

    local keys = {}
    for key in pairs(value) do
        table.insert(keys, key)
    end
    table.sort(keys, function(left, right)
        return tostring(left) < tostring(right)
    end)

    local parts = {}
    for _, key in ipairs(keys) do
        table.insert(parts, stableValue(key) .. "=" .. stableValue(value[key]))
    end
    return "{" .. table.concat(parts, ";") .. "}"
end

local function annotationKey(item)
    return table.concat({
        tostring(item.datetime or ""),
        stableValue(item.page),
        stableValue(item.pos0),
        stableValue(item.pos1),
    }, "|")
end

local function annotationUpdatedAt(item)
    return tostring(item.datetime_updated or item.datetime or "")
end

local function mergeAnnotations(local_items, remote_items)
    local result, positions = {}, {}
    for _, item in ipairs(type(local_items) == "table" and local_items or {}) do
        local copy = copyTable(item)
        local key = annotationKey(copy)
        positions[key] = #result + 1
        table.insert(result, copy)
    end

    for _, item in ipairs(type(remote_items) == "table" and remote_items or {}) do
        local copy = copyTable(item)
        local key = annotationKey(copy)
        local index = positions[key]
        if not index then
            table.insert(result, copy)
            positions[key] = #result
        elseif annotationUpdatedAt(copy) > annotationUpdatedAt(result[index]) then
            result[index] = copy
        end
    end
    return result
end

local function mergeStates(local_state, remote_state)
    local merged = copyTable(local_state or {})
    local local_time = tonumber(merged.updated_at) or 0
    local remote_time = tonumber(remote_state.updated_at) or 0
    local local_percent = tonumber(merged.percent) or 0
    local remote_percent = tonumber(remote_state.percent) or 0
    local take_remote = remote_state.position and (
        not merged.position or remote_time > local_time
        or (remote_time == local_time and (
            remote_percent > local_percent
            or (remote_percent == local_percent and stableValue(remote_state.position) > stableValue(merged.position))
        ))
    )
    if take_remote then
        merged.position = copyTable(remote_state.position)
        merged.percent = remote_percent
        merged.updated_at = remote_time
    end
    merged.updated_at = tonumber(merged.updated_at) or 0
    merged.annotations = mergeAnnotations(merged.annotations, remote_state.annotations)
    merged.id = remote_state.id
    merged.name = merged.name or remote_state.name
    return merged
end

local function formatSize(size)
    size = tonumber(size) or 0
    if size < 1024 then
        return tostring(size) .. " B"
    elseif size < 1024 * 1024 then
        return string.format("%.1f KB", size / 1024)
    elseif size < 1024 * 1024 * 1024 then
        return string.format("%.1f MB", size / (1024 * 1024))
    end
    return string.format("%.1f GB", size / (1024 * 1024 * 1024))
end

local function safeFilename(name, fallback)
    name = tostring(name or fallback or "book")
    name = name:gsub("[/\\:%*%?\"<>|%c]", "_")
    name = name:gsub("%.%.", "_"):gsub("^[%. ]+", ""):gsub("[%. ]+$", "")
    if name == "" then
        name = fallback or "book"
    end
    return name
end

local function downloadPath(directory, book)
    local name = safeFilename(book.name, book.id)
    local ext = name:match("(%.[Ff][Bb]2%.[Zz][Ii][Pp])$") or name:match("(%.[^%.]+)$") or ""
    local base = name:sub(1, #name - #ext)
    if #name > DOWNLOAD_NAME_LIMIT then
        local title = type(book.title) == "string" and book.title ~= book.name and book.title
        base = safeFilename(title or base:match("^(.-) %-%- ") or base, book.id)
    end
    base = Utf8Proc.normalize_NFC(util.fixUtf8(base, ""))

    local index, target = 0, nil
    repeat
        local suffix = index == 0 and "" or " (" .. index .. ")"
        local shortened = util.fixUtf8(base:sub(1, DOWNLOAD_NAME_LIMIT - #ext - #suffix), "")
        target = directory .. "/" .. safeFilename(shortened, book.id) .. suffix .. ext
        index = index + 1
    until not lfs.symlinkattributes(target)
    return target
end

local function ensureDirectory(path)
    if path and path ~= "" then
        util.makePath(path)
    end
end

function PeerSync:init()
    -- KOReader builds a new plugin instance when switching between the file
    -- manager and reader. Retire the old listener before binding the same port.
    if active_instance then
        active_instance:shutdown()
    end
    active_instance = self
    self.settings_file = DataStorage:getSettingsDir() .. "/peer_sync.lua"
    self.settings_obj = LuaSettings:open(self.settings_file)
    self.settings = self.settings_obj:readSetting("preferences", copyTable(DEFAULTS))
    for key, value in pairs(DEFAULTS) do
        if self.settings[key] == nil then
            self.settings[key] = copyTable(value)
        end
    end

    local configured_id = G_reader_settings:readSetting("device_id")
    self.device_id = tostring(configured_id or ("koreader-" .. tostring(os.time())))
    self.book_hashes, self.book_index, self.jobs = {}, {}, {}
    self.server = Server.new(self)
    self.auto_sync_task = function()
        self:syncCurrentBook(false)
        self:scheduleAutoSync(AUTO_SYNC_INTERVAL)
    end
    self.progress_task = function() self:trackProgressChange() end
    ensureDirectory(self.settings.download_dir)

    if self.ui and self.ui.menu then
        self.ui.menu:registerToMainMenu(self)
    end
    self:startServer()
end

function PeerSync:saveSettings()
    self.settings_obj:saveSetting("preferences", self.settings)
    self.settings_obj:flush()
end

function PeerSync:startServer()
    if self.closed then
        return
    end
    local ok, err = self.server:start()
    if not ok then
        logger.warn("Peer Sync: could not start local listener:", err)
    end
end

function PeerSync:getSharedRoots()
    local roots, seen = {}, {}
    local function add(path)
        if type(path) == "string" and path ~= "" and not seen[path] then
            table.insert(roots, path)
            seen[path] = true
        end
    end

    add(self.settings.library_root)
    add(self.settings.download_dir)
    return roots
end

function PeerSync:getCatalog()
    return Catalog.scan(self)
end

function PeerSync:findLocalBook(id)
    if type(id) == "string" and id:match("^[%x]+$") then
        return Catalog.find(self, id:lower())
    end
end

function PeerSync:getLocalState(id, entry)
    entry = entry or self:findLocalBook(id)
    if entry then
        local state = Catalog.getState(self, entry.path, id)
        local pending = self.settings.pending_states[id]
        return pending and mergeStates(state, pending) or state
    end
    return self.settings.pending_states[id]
end

function PeerSync:currentBook()
    if self.reader_ready and self.ui.document then
        return Catalog.identify(self, self.ui.document.file)
    end
end

local function validPosition(position)
    if type(position) ~= "table" then return false end
    if position.kind == "page" then
        local page = tonumber(position.value)
        return page and page > 0 and page == math.floor(page)
    end
    return (position.kind == "xpointer" or position.kind == "epubcfi")
        and type(position.value) == "string" and position.value ~= ""
end

function PeerSync:applyState(state, entry)
    if type(state) ~= "table" or type(state.id) ~= "string" or not state.id:match("^[%x]+$") then
        return nil, "The received book identifier is invalid."
    end
    if state.position ~= nil and not validPosition(state.position) then
        return nil, "The received reading position is invalid."
    end
    if state.annotations ~= nil then
        if type(state.annotations) ~= "table" then return nil, "Invalid annotations." end
        for _, annotation in ipairs(state.annotations) do
            if type(annotation) ~= "table" or type(annotation.datetime) ~= "string" or annotation.page == nil then
                return nil, "Invalid annotation."
            end
        end
    end

    local id = state.id:lower()
    state.id = id
    entry = entry or self:findLocalBook(id)
    if not entry then
        local pending = self.settings.pending_states[id]
        local merged = mergeStates(pending, state)
        if (merged.position or #merged.annotations > 0) and stableValue(pending) ~= stableValue(merged) then
            self.settings.pending_states[id] = merged
            self:saveSettings()
        end
        return merged
    end

    local active = self.reader_ready and self.ui.document and self.ui.document.file == entry.path
    if active then
        self:trackProgressChange()
    end
    local local_state = Catalog.getState(self, entry.path, id)
    local pending = self.settings.pending_states[id]
    local merged = mergeStates(pending and mergeStates(local_state, pending) or local_state, state)
    local position_changed = merged.position and stableValue(merged.position) ~= stableValue(local_state.position)
    local timestamp_changed = merged.updated_at ~= local_state.updated_at
    local annotations_changed = stableValue(merged.annotations) ~= stableValue(local_state.annotations)
    if not (position_changed or timestamp_changed or annotations_changed) then
        if pending then
            self.settings.pending_states[id] = nil
            self:saveSettings()
        end
        return merged
    end

    local doc_settings = active and self.ui.doc_settings or DocSettings:open(entry.path)
    if active and position_changed then
        local position = merged.position
        local event
        if position.kind == "page" and self.ui.paging then
            local page = tonumber(position.value)
            if page <= self.ui.document:getPageCount() then
                event = Event:new("GotoPage", page)
            end
        elseif position.kind == "xpointer" and self.ui.rolling
            and self.ui.document:isXPointerInDocument(position.value) then
            event = Event:new("GotoXPointer", position.value)
        end
        if not event then
            return nil, "The peer's reading location is unavailable in this copy of the book."
        end
        self.applying_remote = true
        local ok, err = pcall(self.ui.handleEvent, self.ui, event)
        self.applying_remote = nil
        if not ok then return nil, err end
        local current = Catalog.getLivePosition(self.ui)
        self.last_position_signature = stableValue(current)
    end

    if merged.position then
        if merged.position.kind == "page" then
            doc_settings:saveSetting("last_page", tonumber(merged.position.value))
        elseif merged.position.kind == "xpointer" then
            doc_settings:saveSetting("last_xpointer", merged.position.value)
        elseif merged.position.kind == "epubcfi" then
            doc_settings:saveSetting("last_epubcfi", merged.position.value)
        end
        doc_settings:saveSetting("percent_finished", merged.percent or 0)
        doc_settings:saveSetting("peer_sync_position_at", merged.updated_at)
        if active then
            self.live_position, self.live_updated_at, self.live_percent = merged.position, merged.updated_at, merged.percent
        end
    end
    if annotations_changed then
        local annotations = copyTable(merged.annotations)
        if active and self.ui.annotation then
            self.ui.annotation.annotations = annotations
            self.ui.annotation:updateAnnotations(true, true)
            UIManager:setDirty(self.ui.dialog, "partial")
        end
        doc_settings:saveSetting("annotations", annotations)
    end
    if not doc_settings:flush(nil, true) then
        return nil, "Could not save book progress."
    end

    if pending then
        self.settings.pending_states[id] = nil
        self:saveSettings()
    end
    return merged
end

function PeerSync:finishJob(job)
    UIManager:unschedule(job.step)
    if job.progress and UIManager:isWidgetShown(job.progress) then
        UIManager:close(job.progress)
    end
    if job.socket then job.socket:close() end
    if job.file then job.file:close() end
    if job.temp_path then os.remove(job.temp_path) end
    self.jobs[job] = nil
end

function PeerSync:startJob(action)
    local job = {}
    local worker = coroutine.create(action)
    job.step = function()
        local ok, err = coroutine.resume(worker, job)
        if not ok or coroutine.status(worker) == "dead" then
            self:finishJob(job)
            if self.current_sync == job then
                self.current_sync = nil
                if job.manual_requested then self:syncCurrentBook(true) end
            end
            if not ok then
                logger.warn("Peer Sync:", err)
                if not job.silent then self:notify("Peer Sync failed: " .. tostring(err)) end
            end
        else
            UIManager:scheduleIn(0.025, job.step)
        end
    end
    self.jobs[job] = true
    UIManager:nextTick(job.step)
    return job
end

function PeerSync:requestJson(job, peer, method, path, body, timeout, sink)
    if self.settings.shared_key == "" then
        return nil, "Set the same shared key on each device first."
    end
    if not peer or type(peer.host) ~= "string" or not tonumber(peer.port) then
        return nil, "Peer address is incomplete."
    end
    local encoded = body and rapidjson.encode(body)
    local response, err = Client.request(job, peer, method, path, self.settings.shared_key, encoded, sink, timeout)
    if job.socket then
        job.socket:close()
        job.socket = nil
    end
    if not response then return nil, err end
    if sink and response.code == 200 then return response end
    local ok, decoded = pcall(rapidjson.decode, response.body)
    if response.code ~= 200 then
        return nil, ok and type(decoded) == "table" and decoded.error or response.status, response.code
    end
    if not ok or type(decoded) ~= "table" then
        return nil, "The peer returned invalid JSON."
    end
    return decoded
end

function PeerSync:syncBook(job, peer, entry, timeout)
    local state = self:getLocalState(entry.id, entry)
    local remote, err, code = self:requestJson(job, peer, "POST", "/v1/exchange", state, timeout)
    if code == 404 then
        -- Allow peers still running the previous version to exchange state.
        remote, err, code = self:requestJson(job, peer, "GET", "/v1/state/" .. entry.id, nil, timeout)
        if not remote and code ~= 404 then return nil, err end
        local merged = mergeStates(self:getLocalState(entry.id, entry), remote or { id = entry.id })
        local pushed
        pushed, err = self:requestJson(job, peer, "POST", "/v1/state", merged, timeout)
        if not pushed then return nil, err end
        remote = merged
    end
    if not remote then return nil, err end
    if remote.id ~= entry.id then return nil, "The peer returned a different book." end
    return self:applyState(remote, entry)
end

function PeerSync:syncCurrentBook(show_message)
    if self.current_sync then
        if show_message and self.current_sync.silent then
            self.current_sync.manual_requested = true
        end
        return
    end
    local entry = self:currentBook()
    if not entry then
        if show_message then self:notify("Open a supported book before syncing its progress.") end
        return
    end
    local peers = self.settings.peers
    if #peers == 0 then
        if show_message then self:notify("Add or discover a peer device first.") end
        return
    end

    self:trackProgressChange()
    local timeout = show_message and MANUAL_SYNC_TIMEOUT or AUTO_SYNC_TIMEOUT
    self.current_sync = self:startJob(function(job)
        local succeeded, first_error = 0, nil
        for _, peer in ipairs(peers) do
            local state, err = self:syncBook(job, peer, entry, timeout)
            if state then
                succeeded = succeeded + 1
            elseif not first_error then
                first_error = tostring(peer.name or peer.host) .. ": " .. tostring(err)
            end
        end
        if show_message then
            if succeeded > 0 then
                self:notify("Reading state synchronized with " .. succeeded .. " peer(s).")
            else
                self:notify("Sync failed: " .. first_error)
            end
        end
    end)
    self.current_sync.silent = not show_message
end

function PeerSync:addPeer(peer)
    if not peer or not peer.host or not tonumber(peer.port) then
        return
    end
    self.settings.peers = self.settings.peers or {}
    for index, existing in ipairs(self.settings.peers) do
        if (peer.id and existing.id == peer.id)
            or (existing.host == peer.host and tonumber(existing.port) == tonumber(peer.port)) then
            self.settings.peers[index] = peer
            self:saveSettings()
            return
        end
    end
    table.insert(self.settings.peers, peer)
    self:saveSettings()
end

function PeerSync:removePeer(peer)
    local kept = {}
    for _, existing in ipairs(self.settings.peers or {}) do
        if not (existing.host == peer.host and tonumber(existing.port) == tonumber(peer.port)) then
            table.insert(kept, existing)
        end
    end
    self.settings.peers = kept
    self:saveSettings()
end

function PeerSync:showPeerBooks(peer, peer_menu)
    self:notify("Reading the peer library…")
    self:startJob(function(job)
        local catalog, err = self:requestJson(job, peer, "GET", "/v1/catalog", nil, CATALOG_TIMEOUT)
        if not catalog then
            self:notify("Could not reach " .. tostring(peer.name or peer.host) .. ": " .. tostring(err))
            return
        end
        if type(catalog.books) ~= "table" or #catalog.books == 0 then
            self:notify("No supported books were found on " .. tostring(peer.name or peer.host) .. ".")
            return
        end

        local menu
        local function closeMenus()
            if UIManager:isWidgetShown(menu) then UIManager:close(menu) end
            if peer_menu and UIManager:isWidgetShown(peer_menu) then UIManager:close(peer_menu) end
        end
        local _, owned = Catalog.scan(self)
        local missing, available = {}, {}
        for _, book in ipairs(catalog.books) do
            local selected_book = book
            local id = type(book) == "table" and book.id
            if type(id) == "string" and id:match("^[%x]+$") then
                local entry = owned[id]
                local items = entry and available or missing
                local percent = math.max(0, math.min(100, math.floor((tonumber(book.percent) or 0) * 100 + 0.5)))
                local action = entry and "Sync progress / notes" or "Download to this device"
                items[#items + 1] = {
                    text = tostring(book.title or book.name or "Untitled")
                        .. " · " .. percent .. "% · " .. formatSize(book.size) .. " · " .. action,
                    callback = function()
                        if entry then
                            self:startJob(function(sync_job)
                                local state, sync_err = self:syncBook(sync_job, peer, entry, MANUAL_SYNC_TIMEOUT)
                                if state then
                                    self:showBookLocation(entry.path, "Book state synchronized.", closeMenus)
                                else
                                    self:notify("Sync failed: " .. tostring(sync_err))
                                end
                            end)
                        else
                            self:downloadBook(peer, selected_book, closeMenus)
                        end
                    end,
                }
            end
        end
        for _, item in ipairs(available) do missing[#missing + 1] = item end
        menu = Menu:new{
            title = tostring(peer.name or peer.host) .. " — shared books",
            item_table = missing,
            is_borderless = true,
        }
        UIManager:show(menu)
    end)
end

function PeerSync:showLocalFolder(directory, focused_book)
    if lfs.attributes(directory, "mode") ~= "directory" then
        self:notify("Could not open the folder: " .. directory)
        return
    end
    local ui = self.ui
    if ui.file_chooser then
        ui.file_chooser:changeToPath(directory, focused_book)
    else
        ui:handleEvent(Event:new("CloseReaderMenu"))
        if not focused_book then ui:setLastDirForFileBrowser(directory) end
        ui:onClose(false)
        ui:showFileManager(focused_book)
    end
end

function PeerSync:showBookLocation(path, message, close_menus)
    local dialog
    local function closeForAction()
        UIManager:close(dialog)
        if self.closed then return false end
        if close_menus then close_menus() end
        return true
    end
    dialog = ConfirmBox:new{
        text = message .. "\n\n" .. path,
        icon = "notice-info",
        cancel_text = "Close",
        ok_text = "Open book",
        dismissable = false,
        flush_events_on_show = true,
        keep_dialog_open = true,
        ok_callback = function()
            if closeForAction() then
                require("apps/filemanager/filemanagerutil").openFile(self.ui, path, nil, true)
            end
        end,
        other_buttons = {{
            {
                text = "Show in folder",
                callback = function()
                    if closeForAction() then self:showLocalFolder(parentPath(path), path) end
                end,
            },
        }},
    }
    UIManager:show(dialog)
end

function PeerSync:showDownloadError(message)
    UIManager:show(InfoMessage:new{
        text = message,
        honor_silent_mode = false,
        flush_events_on_show = true,
    })
end

function PeerSync:downloadBook(peer, book, close_menus)
    local directory = self.settings.download_dir
    if not directory or directory == "" then
        self:notify("Choose a download folder in Peer Sync settings first.")
        return
    end
    for active in pairs(self.jobs) do
        if active.book_id == book.id then return end
    end

    local job = self:startJob(function(job)
        local existing = self:findLocalBook(book.id)
        if existing then
            self:showBookLocation(existing.path, "This book is already on this device.", close_menus)
            return
        end
        ensureDirectory(directory)
        local temp_path = directory .. "/.peer-sync-" .. book.id .. ".part"
        local file, open_err = io.open(temp_path, "wb")
        if not file then
            self:showDownloadError("Could not create the download: " .. tostring(open_err))
            return
        end
        job.temp_path, job.file = temp_path, file

        local response, err = self:requestJson(job, peer, "GET", "/v1/book/" .. book.id, nil, 30, function(chunk)
            return file:write(chunk)
        end)
        local closed, close_err = file:close()
        job.file = nil
        if not response or not closed then
            self:showDownloadError("Download failed: " .. tostring(err or close_err))
            return
        end

        local size = lfs.attributes(temp_path, "size")
        local digest = util.partialMD5(temp_path)
        if size ~= response.size or (tonumber(book.size) and size ~= tonumber(book.size))
            or not digest or digest:lower() ~= book.id then
            self:showDownloadError("The downloaded file did not match the advertised book.")
            return
        end
        existing = self:findLocalBook(book.id)
        if existing then
            self:showBookLocation(existing.path, "This book is already on this device.", close_menus)
            return
        end
        local target = downloadPath(directory, book)
        local moved, move_err = os.rename(temp_path, target)
        if not moved then
            self:showDownloadError("Could not save the downloaded book: " .. tostring(move_err))
            return
        end
        job.temp_path = nil
        local entry = Catalog.identify(self, target)
        if not entry or entry.id ~= book.id then
            self:showDownloadError("Could not reopen the saved book at " .. target)
            return
        end
        self.book_index[entry.id] = entry
        self.settings.last_downloaded_file = target
        self:saveSettings()
        local file_chooser = self.ui.file_chooser
        if file_chooser and file_chooser.path == directory then
            file_chooser:changeToPath(directory, target)
        end

        local state, sync_err = self:syncBook(job, peer, entry, BOOK_STATE_TIMEOUT)
        if not state then
            self:showBookLocation(target, "Book downloaded. Progress sync failed: " .. tostring(sync_err), close_menus)
            return
        end
        self:showBookLocation(target, "Book downloaded.", close_menus)
    end)
    job.book_id = book.id
    job.progress = InfoMessage:new{
        text = "Downloading " .. tostring(book.title or book.name or book.id) .. "…",
        honor_silent_mode = false,
    }
    UIManager:show(job.progress)
end

function PeerSync:showPeersMenu()
    local menu
    local items = {}
    for _, peer in ipairs(self.settings.peers or {}) do
        local selected_peer = peer
        table.insert(items, {
            text = tostring(selected_peer.name or "KOReader peer") .. " (" .. selected_peer.host .. ":" .. tostring(selected_peer.port) .. ")",
            callback = function()
                self:showPeerBooks(selected_peer, menu)
            end,
            hold_callback = function()
                self:removePeer(selected_peer)
                self:notify("Peer removed.")
            end,
        })
    end
    table.insert(items, {
        text = "Find nearby devices",
        callback = function()
            self:findPeers()
        end,
    })
    table.insert(items, {
        text = "Add peer by address",
        callback = function()
            self:promptAddPeer()
        end,
    })
    table.insert(items, {
        text = "Peer Sync settings",
        callback = function()
            self:showSettingsMenu()
        end,
    })

    menu = Menu:new{
        title = "Peer Sync",
        item_table = items,
        is_borderless = true,
    }
    UIManager:show(menu)
end
function PeerSync:findPeers()
    self:startServer()
    local ok, err = self.server:discover()
    if not ok then
        self:notify("Device discovery failed: " .. tostring(err))
        return
    end
    self:notify("Searching this Wi-Fi network for KOReader peers…")
    if self.discovery_task then UIManager:unschedule(self.discovery_task) end
    self.discovery_task = function()
        local items = {}
        for _, peer in pairs(self.server.discovered or {}) do
            local selected_peer = peer
            table.insert(items, {
                text = selected_peer.name .. " (" .. selected_peer.host .. ":" .. tostring(selected_peer.port) .. ")",
                callback = function()
                    self:addPeer(selected_peer)
                    self:notify("Added " .. selected_peer.name .. ". Set the same shared key on both devices.")
                end,
            })
        end
        if #items == 0 then
            self:notify("No peers found. Check Wi-Fi or add the other device by IP address.")
            return
        end
        UIManager:show(Menu:new{
            title = "Nearby KOReader devices",
            item_table = items,
            is_borderless = true,
        })
    end
    UIManager:scheduleIn(4.5, self.discovery_task)
end
function PeerSync:promptAddPeer()
    local dialog
    dialog = InputDialog:new{
        title = "Add peer address",
        input = "",
        input_hint = "192.168.1.25:52177",
        buttons = {{
            {
                text = "Cancel",
                id = "close",
                callback = function()
                    UIManager:close(dialog)
                end,
            },
            {
                text = "Add",
                is_enter_default = true,
                callback = function()
                    local host, port = dialog:getInputText():match("^%s*([^:]+):(%d+)%s*$")
                    port = tonumber(port)
                    if not host or not port or port < 1 or port > 65535 then
                        self:notify("Enter an address in the form 192.168.1.25:52177.")
                        return
                    end
                    local peer = { host = host, port = port, name = host }
                    self:addPeer(peer)
                    UIManager:close(dialog)
                    self:notify("Peer added. Set the same shared key on both devices.")
                end,
            },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function PeerSync:promptSetting(title, key, hint, validator)
    local dialog
    dialog = InputDialog:new{
        title = title,
        input = tostring(self.settings[key] or ""),
        input_hint = hint,
        buttons = {{
            {
                text = "Cancel",
                id = "close",
                callback = function()
                    UIManager:close(dialog)
                end,
            },
            {
                text = "Save",
                is_enter_default = true,
                callback = function()
                    local value = dialog:getInputText()
                    local valid, message = validator(value)
                    if not valid then
                        self:notify(message or "The value is not valid.")
                        return
                    end
                    self.settings[key] = value
                    self:saveSettings()
                    if key == "download_dir" then
                        ensureDirectory(value)
                    end
                    if key == "library_root" or key == "download_dir" then
                        self.book_index, self.book_hashes = {}, {}
                    end
                    UIManager:close(dialog)
                    self:notify("Peer Sync setting saved.")
                end,
            },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function PeerSync:showSettingsMenu()
    local items = {
        {
            text = "Shared library folder",
            callback = function()
                self:promptSetting("Shared library folder path", "library_root", "Path to your books", function(value)
                    if value == "" then
                        return true
                    end
                    local attributes = lfs.attributes(value)
                    return attributes and attributes.mode == "directory", "The path must be an existing folder."
                end)
            end,
        },
        {
            text = "Download folder",
            callback = function()
                self:promptSetting("Download folder path", "download_dir", "Path for books received from peers", function(value)
                    if value == "" then
                        return false, "Enter a folder path."
                    end
                    return true
                end)
            end,
        },
        {
            text = "Shared key",
            callback = function()
                self:promptSetting("Shared key for your devices", "shared_key", "Use the same key on each device", function(value)
                    if #value < 12 then
                        return false, "Use a key with at least 12 characters."
                    end
                    return true
                end)
            end,
        },
        {
            text = "Device name",
            callback = function()
                self:promptSetting("Name shown to peers", "device_name", "For example: Kindle", function(value)
                    if value == "" then
                        return false, "Enter a device name."
                    end
                    return true
                end)
            end,
        },
        {
            text_func = function()
                return self.settings.auto_sync and "Automatic sync: on" or "Automatic sync: off"
            end,
            checked_func = function()
                return self.settings.auto_sync == true
            end,
            callback = function(menu)
                self.settings.auto_sync = not self.settings.auto_sync
                self:scheduleAutoSync(1)
                self:saveSettings()
                menu:updateItems()
            end,
        },
    }

    UIManager:show(Menu:new{
        title = "Peer Sync settings",
        item_table = items,
        is_borderless = true,
    })
end

function PeerSync:addToMainMenu(menu_items)
    menu_items.peer_sync = {
        text = "Peer Sync",
        sub_item_table = {
            {
                text = "Browse peer libraries",
                callback = function()
                    self:showPeersMenu()
                end,
            },
            {
                text = "Open download folder",
                callback = function()
                    local directory = self.settings.download_dir
                    local recent = self.settings.last_downloaded_file
                    if recent and (parentPath(recent) ~= directory or lfs.attributes(recent, "mode") ~= "file") then
                        recent = nil
                    end
                    self:showLocalFolder(directory, recent)
                end,
            },
            {
                text = "Sync current book",
                enabled_func = function()
                    return self.ui and self.ui.document ~= nil
                end,
                callback = function()
                    self:syncCurrentBook(true)
                end,
            },
            {
                text = "Find nearby devices",
                callback = function()
                    self:findPeers()
                end,
            },
            {
                text = "Settings",
                callback = function()
                    self:showSettingsMenu()
                end,
            },
        },
    }
end

function PeerSync:notify(message)
    UIManager:show(InfoMessage:new{
        text = tostring(message),
        timeout = 5,
    })
end

function PeerSync:onReaderReady()
    self.ui:registerPostReaderReadyCallback(function()
        self.reader_ready = true
        local position = Catalog.getLivePosition(self.ui)
        self.last_position_signature = stableValue(position)
        local entry = self:currentBook()
        local pending = entry and self.settings.pending_states[entry.id]
        if pending then self:applyState(pending, entry) end
        self:scheduleAutoSync(2)
    end)
end

function PeerSync:scheduleAutoSync(delay)
    UIManager:unschedule(self.auto_sync_task)
    if self.settings.auto_sync and self.reader_ready and not self.closed then
        UIManager:scheduleIn(delay, self.auto_sync_task)
    end
end

function PeerSync:trackProgressChange()
    if not self.reader_ready or self.applying_remote or not self.ui.document then return end
    local position, percent = Catalog.getLivePosition(self.ui)
    if not position then return end
    local signature = stableValue(position)
    if signature ~= self.last_position_signature then
        self.last_position_signature = signature
        self.live_updated_at = math.max(socket.gettime(), (self.live_updated_at
            or tonumber(self.ui.doc_settings:readSetting("peer_sync_position_at")) or 0) + 0.001)
        self.live_position, self.live_percent = position, percent
        self.ui.doc_settings:saveSetting("peer_sync_position_at", self.live_updated_at)
    end
end

function PeerSync:onPageUpdate()
    -- Rolling readers emit PageUpdate/PosUpdate before assigning the new xpointer.
    if self.reader_ready and not self.applying_remote then
        UIManager:unschedule(self.progress_task)
        UIManager:nextTick(self.progress_task)
    end
end

PeerSync.onPosUpdate = PeerSync.onPageUpdate

function PeerSync:onSaveSettings()
    if self.closed then return end
    self:trackProgressChange()
    self:saveSettings()
end

function PeerSync:onSuspend()
    self:onSaveSettings()
    UIManager:unschedule(self.auto_sync_task)
    self.server:stop()
end

function PeerSync:onResume()
    self:startServer()
    self:scheduleAutoSync(1)
end

function PeerSync:onNetworkConnected()
    self:startServer()
    self:scheduleAutoSync(1)
end

function PeerSync:shutdown()
    if self.closed then return end
    self:onSaveSettings()
    self.closed = true
    self.reader_ready = false
    UIManager:unschedule(self.auto_sync_task)
    UIManager:unschedule(self.progress_task)
    if self.discovery_task then UIManager:unschedule(self.discovery_task) end
    for job in pairs(self.jobs) do self:finishJob(job) end
    self.current_sync = nil
    self.server:stop()
    if active_instance == self then active_instance = nil end
end

PeerSync.onCloseDocument = PeerSync.shutdown
PeerSync.onCloseWidget = PeerSync.shutdown

return PeerSync
