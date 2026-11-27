local DataStorage = require("datastorage")
local Device = require("device")
local DocSettings = require("docsettings")
local Event = require("ui/event")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local LuaSettings = require("luasettings")
local Menu = require("ui/widget/menu")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local rapidjson = require("rapidjson")
local util = require("util")
local http = require("socket.http")
local ltn12 = require("ltn12")

local Catalog = require("peer_sync_catalog")
local Server = require("peer_sync_server")

local PeerSync = WidgetContainer:extend{
    name = "peer_sync",
    is_doc_only = false,
    port = 52177,
}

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
    remote_state = remote_state or {}

    local local_time = tonumber(merged.updated_at) or 0
    local remote_time = tonumber(remote_state.updated_at) or 0
    local remote_has_only_position = remote_state.position ~= nil and merged.position == nil
    if remote_time > local_time or (remote_time == local_time and remote_has_only_position) then
        merged.position = copyTable(remote_state.position)
        merged.percent = tonumber(remote_state.percent) or merged.percent
    end
    merged.updated_at = math.max(local_time, remote_time)
    merged.annotations = mergeAnnotations(merged.annotations, remote_state.annotations)
    merged.id = remote_state.id or merged.id
    merged.name = remote_state.name or merged.name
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
    name = name:gsub("%.%.", "_"):gsub("[%. ]+$", "")
    if name == "" then
        name = fallback or "book"
    end
    return name
end

local function ensureDirectory(path)
    if path and path ~= "" then
        util.makePath(path)
    end
end

local function fileExists(path)
    local attributes = lfs.attributes(path)
    return attributes and attributes.mode == "file"
end

function PeerSync:init()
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
    self.server = Server.new(self)
    self.auto_sync_task = function()
        self:syncCurrentBook(false)
    end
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
    if not self.server then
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
    return Catalog.find(self, id)
end

function PeerSync:getLocalState(id)
    local entry = self:findLocalBook(id)
    if entry then
        return Catalog.getState(self, entry.path, id)
    end
    return self.settings.pending_states[id]
end

function PeerSync:currentBookId()
    if not (self.ui and self.ui.document and self.ui.document.file) then
        return nil
    end
    local path = self.ui.document.file
    if self.current_book_file == path and self.current_book_id then
        return self.current_book_id
    end
    local ok, digest = pcall(util.partialMD5, path)
    if not ok or not digest then
        return nil
    end
    self.current_book_file = path
    self.current_book_id = digest:lower()
    return self.current_book_id
end

function PeerSync:captureCurrentState()
    if not (self.ui and self.ui.document and self.ui.document.file) then
        return nil
    end

    local id = self:currentBookId()
    if not id then
        return nil
    end

    local path = self.ui.document.file
    local state = Catalog.getState(self, path, id)
    state.updated_at = os.time()
    local doc_settings = self.ui.doc_settings

    if state.position then
        if state.position.kind == "page" then
            doc_settings:saveSetting("last_page", state.position.value)
        elseif state.position.kind == "xpointer" then
            doc_settings:saveSetting("last_xpointer", state.position.value)
        end
    end
    doc_settings:saveSetting("percent_finished", state.percent or 0)
    doc_settings:saveSetting("annotations", state.annotations or {})
    doc_settings:saveSetting("peer_sync_updated_at", state.updated_at)
    doc_settings:flush()
    return state
end

function PeerSync:applyState(state)
    if type(state) ~= "table" or type(state.id) ~= "string" or not state.id:match("^[%x]+$") then
        return nil, "The received book identifier is invalid."
    end
    if state.position and (type(state.position) ~= "table" or type(state.position.kind) ~= "string") then
        return nil, "The received reading position is invalid."
    end
    if state.annotations ~= nil and type(state.annotations) ~= "table" then
        return nil, "The received annotations are invalid."
    end

    local entry = self:findLocalBook(state.id)
    if not entry then
        self.settings.pending_states[state.id] = mergeStates(self.settings.pending_states[state.id], state)
        self:saveSettings()
        return true
    end

    local local_state = Catalog.getState(self, entry.path, state.id)
    local merged = mergeStates(local_state, state)
    local state_time = tonumber(state.updated_at) or 0
    local local_time = tonumber(local_state.updated_at) or 0
    local remote_is_newer = state_time > local_time
        or (state_time == local_time and state.position ~= nil and local_state.position == nil)
    local active = self.ui and self.ui.document and self.ui.document.file == entry.path
    local doc_settings = active and self.ui.doc_settings or DocSettings:open(entry.path)

    if merged.position then
        if merged.position.kind == "page" then
            doc_settings:saveSetting("last_page", tonumber(merged.position.value) or merged.position.value)
        elseif merged.position.kind == "xpointer" then
            doc_settings:saveSetting("last_xpointer", tostring(merged.position.value or ""))
        elseif merged.position.kind == "epubcfi" then
            doc_settings:saveSetting("last_epubcfi", tostring(merged.position.value or ""))
        end
    end
    doc_settings:saveSetting("percent_finished", tonumber(merged.percent) or 0)
    doc_settings:saveSetting("annotations", merged.annotations or {})
    doc_settings:saveSetting("peer_sync_updated_at", merged.updated_at or os.time())

    if active then
        self.applying_remote = true
        self.live_updated_at = tonumber(merged.updated_at) or self.live_updated_at
        if self.ui.annotation then
            self.ui.annotation.annotations = copyTable(merged.annotations or {})
            self.ui.annotation:updateAnnotations(true, true)
        end
        if remote_is_newer and merged.position then
            if merged.position.kind == "page" then
                self.ui:handleEvent(Event:new("GotoPage", tonumber(merged.position.value)))
            elseif merged.position.kind == "xpointer" then
                self.ui:handleEvent(Event:new("GotoXPointer", tostring(merged.position.value)))
            end
        end
        UIManager:nextTick(function()
            if self.ui and self.ui.document and self.ui.document.file == entry.path then
                self.ui:saveSettings()
                local current_state = Catalog.getState(self, entry.path, state.id)
                self.last_position_signature = stableValue(current_state.position)
                self.last_annotations_signature = stableValue(current_state.annotations)
            end
            self.applying_remote = false
        end)
    else
        doc_settings:flush()
    end

    self.settings.pending_states[state.id] = nil
    self:saveSettings()
    return true
end

function PeerSync:receiveState(state)
    return self:applyState(state)
end

function PeerSync:request(peer, method, path, body, sink, timeout)
    if not peer or not peer.host or not peer.port then
        return nil, "Peer address is incomplete."
    end
    if not self.settings.shared_key or self.settings.shared_key == "" then
        return nil, "Set the same shared key on each device first."
    end

    local response = {}
    local request_sink = sink or ltn12.sink.table(response)
    local headers = {
        ["X-Peer-Sync-Key"] = self.settings.shared_key,
        ["Connection"] = "close",
    }
    local request_options = {
        url = "http://" .. peer.host .. ":" .. tostring(peer.port) .. path,
        method = method,
        headers = headers,
        sink = request_sink,
    }
    if body then
        headers["Content-Type"] = "application/json"
        headers["content-length"] = tostring(#body)
        request_options.source = ltn12.source.string(body)
    end

    local old_timeout = http.TIMEOUT
    local old_proxy = http.PROXY
    http.TIMEOUT = timeout or 10
    http.PROXY = nil
    local called, result, code, response_headers, status = pcall(http.request, request_options)
    http.TIMEOUT = old_timeout
    http.PROXY = old_proxy

    if not called then
        return nil, tostring(result)
    end
    if not result or tonumber(code) ~= 200 then
        local detail = table.concat(response, "")
        local decoded = detail ~= "" and pcall(rapidjson.decode, detail)
        if decoded then
            local ok, value = pcall(rapidjson.decode, detail)
            if ok and value and value.error then
                detail = value.error
            end
        end
        return nil, detail ~= "" and detail or tostring(status or code or "Peer request failed.")
    end
    return {
        headers = response_headers,
        body = table.concat(response, ""),
        status = status,
    }
end

function PeerSync:requestJson(peer, method, path, body)
    local encoded = body and rapidjson.encode(body) or nil
    local response, err = self:request(peer, method, path, encoded, nil, 10)
    if not response then
        return nil, err
    end
    local ok, decoded = pcall(rapidjson.decode, response.body)
    if not ok then
        return nil, "The peer returned invalid JSON."
    end
    return decoded
end

function PeerSync:pushState(peer, state)
    local response, err = self:requestJson(peer, "POST", "/v1/state", state)
    if not response then
        return nil, err
    end
    return true
end

function PeerSync:syncBook(peer, id, local_entry, capture_local)
    local local_state
    if self:currentBookId() == id and capture_local ~= false then
        local_state = self:captureCurrentState()
    elseif local_entry then
        local_state = Catalog.getState(self, local_entry.path, id)
    else
        local_state = self.settings.pending_states[id]
    end
    local_state = local_state or { id = id, updated_at = 0, annotations = {} }

    local remote_state, remote_err = self:requestJson(peer, "GET", "/v1/state/" .. id)
    if not remote_state then
        remote_state = { id = id, updated_at = 0, annotations = {} }
        if remote_err and not remote_err:find("404", 1, true) and not remote_err:find("Book not found", 1, true) then
            logger.warn("Peer Sync: state pull failed:", remote_err)
        end
    end

    if (tonumber(local_state.updated_at) or 0) == 0
        and (tonumber(remote_state.updated_at) or 0) == 0
        and local_state.position then
        -- On the first pairing there is no shared clock yet; the device where
        -- the user started sync supplies the initial position.
        local_state.updated_at = os.time()
    end

    local merged = mergeStates(local_state, remote_state)
    local applied, apply_err = self:applyState(merged)
    if not applied then
        return nil, apply_err
    end

    local pushed, push_err = self:pushState(peer, merged)
    if not pushed then
        return nil, push_err
    end
    return true
end

function PeerSync:syncCurrentBook(show_message, capture_local)
    local id = self:currentBookId()
    if not id then
        if show_message ~= false then
            self:notify("Open a book before syncing its progress.")
        end
        return
    end

    if capture_local ~= false then
        self:captureCurrentState()
    end
    local peers = self.settings.peers or {}
    if #peers == 0 then
        if show_message ~= false then
            self:notify("Add or discover a peer device first.")
        end
        return
    end

    local succeeded, failures = 0, {}
    for _, peer in ipairs(peers) do
        local ok, err = self:syncBook(peer, id, {
            id = id,
            path = self.ui.document.file,
        }, capture_local)
        if ok then
            succeeded = succeeded + 1
        else
            table.insert(failures, tostring(peer.name or peer.host) .. ": " .. tostring(err))
        end
    end

    if show_message ~= false then
        if succeeded > 0 then
            self:notify("Reading state synchronized with " .. succeeded .. " peer(s).")
        elseif #failures > 0 then
            self:notify("Sync failed: " .. failures[1])
        end
    end
end

function PeerSync:addPeer(peer)
    if not peer or not peer.host or not tonumber(peer.port) then
        return
    end
    self.settings.peers = self.settings.peers or {}
    for index, existing in ipairs(self.settings.peers) do
        if existing.host == peer.host and tonumber(existing.port) == tonumber(peer.port) then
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

function PeerSync:showPeerBooks(peer)
    self:notify("Reading the peer library…")
    local catalog, err = self:requestJson(peer, "GET", "/v1/catalog")
    if not catalog then
        self:notify("Could not reach " .. tostring(peer.name or peer.host) .. ": " .. tostring(err))
        return
    end
    if type(catalog.books) ~= "table" or #catalog.books == 0 then
        self:notify("No supported books were found on " .. tostring(peer.name or peer.host) .. ".")
        return
    end

    local items = {}
    for _, book in ipairs(catalog.books) do
        local selected_book = book
        local local_entry = self:findLocalBook(selected_book.id)
        local selected_entry = local_entry
        local percent = math.max(0, math.min(100, math.floor((tonumber(selected_book.percent) or 0) * 100 + 0.5)))
        local local_label = selected_entry and "Sync progress / notes" or "Download to this device"
        table.insert(items, {
            text = tostring(selected_book.title or selected_book.name or "Untitled")
                .. " · " .. percent .. "% · " .. formatSize(selected_book.size)
                .. " · " .. local_label,
            callback = function()
                if selected_entry then
                    local ok, sync_err = self:syncBook(peer, selected_book.id, selected_entry)
                    self:notify(ok and "Book state synchronized." or ("Sync failed: " .. tostring(sync_err)))
                else
                    self:downloadBook(peer, selected_book)
                end
            end,
        })
    end

    UIManager:show(Menu:new{
        title = tostring(peer.name or peer.host) .. " — shared books",
        item_table = items,
        is_borderless = true,
    })
end
function PeerSync:downloadBook(peer, book)
    local directory = self.settings.download_dir
    if not directory or directory == "" then
        self:notify("Choose a download folder in Peer Sync settings first.")
        return
    end
    ensureDirectory(directory)

    local name = safeFilename(book.name, book.id)
    local target = util.joinPath and util.joinPath(directory, name) or (directory .. "/" .. name)
    local base, ext = name:match("^(.*)(%.[^%.]+)$")
    if not base then
        base, ext = name, ""
    end
    local index = 1
    while fileExists(target) do
        target = (util.joinPath and util.joinPath(directory, base .. " (" .. index .. ")" .. ext))
            or (directory .. "/" .. base .. " (" .. index .. ")" .. ext)
        index = index + 1
    end

    local temp_path = target .. ".peer-sync-part"
    local file, open_err = io.open(temp_path, "wb")
    if not file then
        self:notify("Could not create the download file: " .. tostring(open_err))
        return
    end

    self:notify("Downloading " .. tostring(book.title or name) .. "…")
    local sink = function(chunk, sink_err)
        if chunk then
            local ok, write_err = file:write(chunk)
            if not ok then
                return nil, write_err
            end
        elseif sink_err then
            return nil, sink_err
        end
        return 1
    end
    local response, err = self:request(peer, "GET", "/v1/book/" .. book.id, nil, sink, 120)
    file:close()

    if not response then
        os.remove(temp_path)
        self:notify("Download failed: " .. tostring(err))
        return
    end

    local ok, digest = pcall(util.partialMD5, temp_path)
    if not ok or type(digest) ~= "string" or digest:lower() ~= tostring(book.id):lower() then
        os.remove(temp_path)
        self:notify("The downloaded file did not match the advertised book.")
        return
    end

    local moved, move_err = os.rename(temp_path, target)
    if not moved then
        os.remove(temp_path)
        self:notify("Could not place the downloaded book: " .. tostring(move_err))
        return
    end

    local remote_state = self:requestJson(peer, "GET", "/v1/state/" .. book.id)
    if remote_state then
        local pending = self.settings.pending_states[book.id]
        local merged = mergeStates(pending, remote_state)
        local applied, apply_err = self:applyState(merged)
        if not applied then
            self:notify("Book downloaded, but metadata could not be applied: " .. tostring(apply_err))
            return
        end
        self:pushState(peer, merged)
    end

    self:notify("Downloaded " .. tostring(book.title or name) .. " to " .. target)
end

function PeerSync:showPeersMenu()
    local items = {}
    for _, peer in ipairs(self.settings.peers or {}) do
        local selected_peer = peer
        table.insert(items, {
            text = tostring(selected_peer.name or "KOReader peer") .. " (" .. selected_peer.host .. ":" .. tostring(selected_peer.port) .. ")",
            callback = function()
                self:showPeerBooks(selected_peer)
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

    UIManager:show(Menu:new{
        title = "Peer Sync",
        item_table = items,
        is_borderless = true,
    })
end
function PeerSync:findPeers()
    self:startServer()
    local ok, err = self.server:discover()
    if not ok then
        self:notify("Device discovery failed: " .. tostring(err))
        return
    end
    self:notify("Searching this Wi-Fi network for KOReader peers…")
    UIManager:scheduleIn(4.5, function()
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
    end)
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
    self.reader_ready = true
    local id = self:currentBookId()
    if id then
        self.live_updated_at = tonumber(self.ui.doc_settings:readSetting("peer_sync_updated_at")) or 0
        local initial_state = Catalog.getState(self, self.ui.document.file, id)
        self.last_position_signature = stableValue(initial_state.position)
        self.last_annotations_signature = stableValue(initial_state.annotations)
    end
    if self.settings.auto_sync then
        UIManager:scheduleIn(2, function()
            self:syncCurrentBook(false, false)
        end)
    end
end

function PeerSync:scheduleAutoSync()
    if not self.settings.auto_sync or not (self.ui and self.ui.document) then
        return
    end
    UIManager:unschedule(self.auto_sync_task)
    UIManager:scheduleIn(10, self.auto_sync_task)
end

function PeerSync:trackProgressChange()
    if not self.reader_ready or self.applying_remote or not (self.ui and self.ui.document) then
        return
    end
    local position, kind
    if self.ui.document.info and self.ui.document.info.has_pages and self.ui.paging then
        position, kind = self.ui.paging:getLastProgress(), "page"
    elseif self.ui.rolling then
        position, kind = self.ui.rolling:getLastProgress(), "xpointer"
    end
    local signature = stableValue({ kind = kind, value = position })
    if signature ~= self.last_position_signature then
        self.live_updated_at = os.time()
        self.last_position_signature = signature
        self:scheduleAutoSync()
    end
end

function PeerSync:trackAnnotationChange()
    if not self.reader_ready or self.applying_remote or not (self.ui and self.ui.document) then
        return
    end
    local annotations = self.ui.annotation and self.ui.annotation.annotations or {}
    local signature = stableValue(annotations)
    if signature ~= self.last_annotations_signature then
        self.live_updated_at = os.time()
        self.last_annotations_signature = signature
        self:scheduleAutoSync()
    end
end

function PeerSync:onPageUpdate()
    self:trackProgressChange()
end

function PeerSync:onPosUpdate()
    self:trackProgressChange()
end

function PeerSync:onAnnotationsModified()
    self:trackAnnotationChange()
end

function PeerSync:onSaveSettings()
    self:captureCurrentState()
    self:saveSettings()
end

function PeerSync:onSuspend()
    self:captureCurrentState()
    self:saveSettings()
    if self.server then
        self.server:stop()
    end
end

function PeerSync:onResume()
    self:startServer()
end

function PeerSync:onNetworkConnected()
    self:startServer()
end

function PeerSync:onNetworkDisconnected()
    if self.server then
        self.server:stop()
    end
end

function PeerSync:onClose()
    UIManager:unschedule(self.auto_sync_task)
    if self.server then
        self.server:stop()
    end
    self:saveSettings()
end

return PeerSync