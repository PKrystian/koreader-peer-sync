local rapidjson = require("rapidjson")
local socket = require("socket")
local UIManager = require("ui/uimanager")
local logger = require("logger")

local Server = {}
Server.__index = Server

local DISCOVERY_PORT = 52178
local HEADER_LIMIT = 32768
local BODY_LIMIT = 8 * 1024 * 1024
local MAX_CLIENTS = 12

local function safeDecode(value)
    local ok, decoded = pcall(rapidjson.decode, value)
    if ok and type(decoded) == "table" then
        return decoded
    end
end

local function jsonResponse(status, body)
    local encoded = rapidjson.encode(body or {})
    local labels = {
        [200] = "OK",
        [400] = "Bad Request",
        [401] = "Unauthorized",
        [404] = "Not Found",
        [413] = "Payload Too Large",
        [500] = "Internal Server Error",
    }
    return "HTTP/1.1 " .. status .. " " .. (labels[status] or "Error") .. "\r\n"
        .. "Content-Type: application/json; charset=utf-8\r\n"
        .. "Content-Length: " .. #encoded .. "\r\n"
        .. "Connection: close\r\n"
        .. "Cache-Control: no-store\r\n\r\n"
        .. encoded
end

local function parseHeaders(header_block)
    local headers = {}
    local first_line = header_block:match("^([^\r\n]+)")
    local method, path
    if first_line then
        method, path = first_line:match("^(%u+)%s+([^%s]+)")
    end
    if not method or not path then
        return nil
    end

    for line in header_block:gmatch("[^\r\n]+") do
        local key, value = line:match("^([^:]+):%s*(.*)$")
        if key then
            headers[key:lower()] = value
        end
    end

    return method, path, headers
end

function Server.new(plugin)
    local self = setmetatable({ plugin = plugin, clients = {}, discovered = {} }, Server)
    self.poll_task = function()
        self:poll()
    end
    return self
end

function Server:start()
    if self.running then
        return true
    end
    self:stop()

    -- Peer addresses are IPv4 addresses. `socket.tcp()` may resolve `*` to an
    -- IPv6-only listener on macOS, which makes IPv4 Kindle peers get refused.
    local listener, socket_err = socket.tcp4()
    if not listener then return nil, socket_err end
    listener:setoption("reuseaddr", true)
    listener:settimeout(0)
    local bound, bind_err = listener:bind("*", self.plugin.port)
    if not bound then
        listener:close()
        return nil, bind_err
    end

    local listening, listen_err = listener:listen(8)
    if not listening then
        listener:close()
        return nil, listen_err
    end
    self.listener = listener

    local discovery = socket.udp4()
    if discovery then
        discovery:setoption("reuseaddr", true)
        discovery:settimeout(0)
        if discovery:setsockname("*", DISCOVERY_PORT) then
            self.discovery_listener = discovery
        else
            discovery:close()
        end
    end
    self.running = true
    UIManager:scheduleIn(0.1, self.poll_task)
    return true
end

function Server:stop()
    self.running = false
    UIManager:unschedule(self.poll_task)

    if self.listener then
        pcall(self.listener.close, self.listener)
        self.listener = nil
    end
    if self.discovery_listener then
        pcall(self.discovery_listener.close, self.discovery_listener)
        self.discovery_listener = nil
    end
    if self.discovery then
        pcall(self.discovery.socket.close, self.discovery.socket)
        self.discovery = nil
    end

    for _, client in ipairs(self.clients) do
        self:closeClient(client)
    end
    self.clients = {}
end

function Server:discover()
    if self.discovery then
        pcall(self.discovery.socket.close, self.discovery.socket)
    end

    local udp = socket.udp4()
    udp:setoption("broadcast", true)
    udp:settimeout(0)
    local bound, bind_err = udp:setsockname("*", 0)
    if not bound then
        udp:close()
        return nil, bind_err
    end

    local nonce = tostring(os.time()) .. "-" .. tostring(math.random(100000, 999999))
    self.discovered = {}
    self.discovery = {
        socket = udp,
        nonce = nonce,
        expires = os.time() + 4,
    }

    local packet = rapidjson.encode({ kind = "discover", nonce = nonce })
    local sent, send_err = udp:sendto(packet, "255.255.255.255", DISCOVERY_PORT)
    if not sent then
        udp:close()
        self.discovery = nil
        return nil, send_err
    end
    return true
end

function Server:pollDiscovery()
    local listener = self.discovery_listener
    if listener then
        for _ = 1, 8 do
            local data, host, port = listener:receivefrom()
            if not data then
                break
            end
            local packet = safeDecode(data)
            if packet and packet.kind == "discover" and type(packet.nonce) == "string" then
                local response = rapidjson.encode({
                    kind = "announce",
                    nonce = packet.nonce,
                    id = self.plugin.device_id,
                    name = self.plugin.settings.device_name or "KOReader",
                    port = self.plugin.port,
                })
                listener:sendto(response, host, port)
            end
        end
    end

    local discovery = self.discovery
    if discovery then
        if os.time() > discovery.expires then
            discovery.socket:close()
            self.discovery = nil
            return
        end

        for _ = 1, 16 do
            local data, host = discovery.socket:receivefrom()
            if not data then
                break
            end
            local packet = safeDecode(data)
            if packet and packet.kind == "announce" and packet.nonce == discovery.nonce
                and packet.id ~= self.plugin.device_id then
                local peer = {
                    id = packet.id,
                    name = packet.name or "KOReader peer",
                    host = host,
                    port = tonumber(packet.port) or self.plugin.port,
                }
                if peer.host and peer.port then
                    self.discovered[peer.host .. ":" .. peer.port] = peer
                end
            end
        end
    end
end

function Server:closeClient(client)
    if client.file then
        pcall(client.file.close, client.file)
        client.file = nil
    end
    if client.socket then
        pcall(client.socket.close, client.socket)
        client.socket = nil
    end
    client.closed = true
end

function Server:makeResponse(client, status, body)
    client.response = jsonResponse(status, body)
    client.response_offset = 1
    client.phase = "send"
end

function Server:handleRequest(client, method, path, headers, body)
    if path == "/v1/ping" and method == "GET" then
        self:makeResponse(client, 200, {
            ok = true,
            id = self.plugin.device_id,
            name = self.plugin.settings.device_name or "KOReader",
            version = "1",
        })
        return
    end

    local expected_key = self.plugin.settings.shared_key or ""
    if expected_key == "" or headers["x-peer-sync-key"] ~= expected_key then
        self:makeResponse(client, 401, { error = "Peer sync key is missing or does not match." })
        return
    end

    if method == "GET" and path == "/v1/catalog" then
        local ok, books = pcall(self.plugin.getCatalog, self.plugin)
        if not ok then
            self:makeResponse(client, 500, { error = "Could not read the shared library." })
            return
        end
        self:makeResponse(client, 200, { books = books })
        return
    end

    local id = path:match("^/v1/state/([%x]+)$")
    if method == "GET" and id then
        local state = self.plugin:getLocalState(id)
        if not state then
            self:makeResponse(client, 404, { error = "Book not found." })
        else
            self:makeResponse(client, 200, state)
        end
        return
    end

    if method == "POST" and (path == "/v1/state" or path == "/v1/exchange") then
        local payload = safeDecode(body)
        if not payload or type(payload.id) ~= "string" then
            self:makeResponse(client, 400, { error = "Invalid state document." })
            return
        end
        local accepted, err = self.plugin:applyState(payload)
        if not accepted then
            self:makeResponse(client, 400, { error = tostring(err or "State was rejected.") })
        else
            self:makeResponse(client, 200, path == "/v1/exchange" and accepted or { ok = true })
        end
        return
    end

    id = path:match("^/v1/book/([%x]+)$")
    if method == "GET" and id then
        local entry = self.plugin:findLocalBook(id)
        if not entry then
            self:makeResponse(client, 404, { error = "Book not found." })
            return
        end

        local file, open_err = io.open(entry.path, "rb")
        if not file then
            self:makeResponse(client, 404, { error = tostring(open_err or "Book file could not be opened.") })
            return
        end
        client.file = file
        client.response = "HTTP/1.1 200 OK\r\n"
            .. "Content-Type: application/octet-stream\r\n"
            .. "Content-Length: " .. tostring(entry.size or 0) .. "\r\n"
            .. "Connection: close\r\n\r\n"
        client.response_offset = 1
        client.phase = "send"
        return
    end

    self:makeResponse(client, 404, { error = "Unknown endpoint." })
end

function Server:readClient(client)
    for _ = 1, 8 do
        local data, err, partial = client.socket:receive(8192)
        data = data or partial
        if data and #data > 0 then
            client.buffer = client.buffer .. data
            client.last_activity = socket.gettime()
        elseif err and err ~= "timeout" then
            self:closeClient(client)
            return
        else
            break
        end

        local header_end = client.buffer:find("\r\n\r\n", 1, true)
        if header_end then
            local header_block = client.buffer:sub(1, header_end - 1)
            local method, path, headers = parseHeaders(header_block)
            if not method then
                self:makeResponse(client, 400, { error = "Malformed request." })
                return
            end

            local content_length = tonumber(headers["content-length"] or "0")
            if header_end > HEADER_LIMIT or not content_length or content_length ~= math.floor(content_length)
                or content_length < 0 or content_length > BODY_LIMIT then
                self:makeResponse(client, 413, { error = "Request body is too large." })
                return
            end

            local body_start = header_end + 4
            local body = client.buffer:sub(body_start)
            if #body >= content_length then
                local ok, err = pcall(self.handleRequest, self, client, method, path, headers, body:sub(1, content_length))
                if not ok then
                    logger.warn("Peer Sync: request handler failed:", err)
                    self:makeResponse(client, 500, { error = "Could not process the request." })
                end
                return
            end
        elseif #client.buffer > HEADER_LIMIT then
            self:makeResponse(client, 413, { error = "Request headers are too large." })
            return
        end
    end
end

function Server:writeClient(client)
    if client.response and client.response_offset <= #client.response then
        local sent, err, last = client.socket:send(client.response, client.response_offset, #client.response)
        if sent then
            client.response_offset = sent + 1
        elseif last and last >= client.response_offset then
            client.response_offset = last + 1
        elseif err ~= "timeout" then
            self:closeClient(client)
            return
        end
        if client.response_offset <= #client.response then
            return
        end
        client.response = nil
    end

    if not client.file then
        self:closeClient(client)
        return
    end
    -- Limit work per poll while sending multiple chunks when the socket is writable.
    for _ = 1, 8 do
        if not client.file_pending then
            client.file_pending = client.file:read(65536)
            client.file_offset = 1
            if not client.file_pending then
                self:closeClient(client)
                return
            end
        end
        local sent, err, last = client.socket:send(client.file_pending, client.file_offset)
        if sent then
            client.file_pending = nil
            client.last_activity = socket.gettime()
        elseif err == "timeout" then
            if last >= client.file_offset then
                client.file_offset = last + 1
                client.last_activity = socket.gettime()
            end
            return
        else
            self:closeClient(client)
            return
        end
    end
end

function Server:poll()
    if not self.running then
        return
    end

    self:pollDiscovery()

    if self.listener then
        for _ = 1, 4 do
            local client_socket = self.listener:accept()
            if not client_socket then
                break
            end
            if #self.clients >= MAX_CLIENTS then
                client_socket:close()
            else
                client_socket:settimeout(0)
                table.insert(self.clients, {
                    socket = client_socket,
                    buffer = "",
                    phase = "read",
                    last_activity = socket.gettime(),
                })
            end
        end
    end

    for _, client in ipairs(self.clients) do
        if not client.closed then
            if socket.gettime() - client.last_activity > 30 then
                self:closeClient(client)
            elseif client.phase == "read" then
                self:readClient(client)
            elseif client.phase == "send" then
                self:writeClient(client)
            end
        end
    end

    local active = {}
    for _, client in ipairs(self.clients) do
        if not client.closed then
            table.insert(active, client)
        end
    end
    self.clients = active

    UIManager:scheduleIn(#active > 0 and 0.025 or 0.1, self.poll_task)
end

return Server
