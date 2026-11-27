local socket = require("socket")

local Client = {}
local CHUNK_SIZE = 65536

-- Each request runs in a coroutine driven by the UI scheduler. A stalled
-- outbound request must not prevent this device from serving its peer.
function Client.request(job, peer, method, path, key, body, sink, timeout)
    local connection, err = socket.tcp4()
    if not connection then
        return nil, err
    end
    job.socket = connection
    connection:settimeout(0)
    local deadline = socket.gettime() + timeout
    local function waitForIO()
        if socket.gettime() >= deadline then
            return nil, "Peer request timed out."
        end
        coroutine.yield()
        return true
    end

    local connected
    connected, err = connection:connect(peer.host, peer.port)
    if not connected and err == "timeout" then
        while true do
            local _, writable = socket.select(nil, { connection }, 0)
            if #writable > 0 then
                connected, err = connection:connect(peer.host, peer.port)
                break
            end
            local ready
            ready, err = waitForIO()
            if not ready then return nil, err end
        end
    end
    if not connected and err ~= "already connected" then
        return nil, err
    end

    local request = method .. " " .. path .. " HTTP/1.1\r\n"
        .. "Host: " .. peer.host .. ":" .. peer.port .. "\r\n"
        .. "Connection: close\r\n"
        .. "X-Peer-Sync-Key: " .. key .. "\r\n"
    if body then
        request = request .. "Content-Type: application/json\r\nContent-Length: " .. #body .. "\r\n"
    end
    request = request .. "\r\n" .. (body or "")
    local offset = 1
    while offset <= #request do
        local sent, send_err, last = connection:send(request, offset)
        if sent then
            offset = sent + 1
        elseif send_err == "timeout" then
            offset = last + 1
            local ready, wait_err = waitForIO()
            if not ready then return nil, wait_err end
        else
            return nil, send_err
        end
    end

    local function receive(pattern)
        local partial
        while true do
            local data, read_err, received = connection:receive(pattern, partial)
            if data or read_err ~= "timeout" then
                return data, read_err
            end
            if pattern == "*l" and #received > 32768 then
                return nil, "Peer response headers are too large."
            end
            partial = received
            local ready, wait_err = waitForIO()
            if not ready then return nil, wait_err end
        end
    end

    local status
    status, err = receive("*l")
    if not status then return nil, err end
    local code = tonumber(status:match("^HTTP/%d%.%d (%d%d%d)"))
    if not code then return nil, "Invalid response from peer." end

    local length, header_size = nil, #status
    while true do
        local line, read_err = receive("*l")
        if not line then return nil, read_err end
        if line == "" then break end
        header_size = header_size + #line + 2
        if header_size > 32768 then return nil, "Peer response headers are too large." end
        local field, value = line:match("^([^:]+):%s*(.*)$")
        if field and field:lower() == "content-length" then
            length = tonumber(value)
        end
    end

    local output = {}
    local stream = code == 200 and sink
    if not length or length < 0 or length ~= math.floor(length)
        or (not stream and length > 8 * 1024 * 1024) then
        return nil, "Invalid response length from peer."
    end
    local bytes, chunks = 0, 0
    while bytes < length do
        local data, read_err = receive(math.min(length - bytes, CHUNK_SIZE))
        if not data then return nil, read_err end
        if stream then
            local written, write_err = stream(data)
            if not written then return nil, write_err end
        else
            output[#output + 1] = data
        end
        bytes = bytes + #data
        chunks = chunks + 1
        -- Long downloads may make continuous progress. Let the reader draw
        -- and the server handle incoming connections even then.
        if chunks == 4 and bytes < length then
            chunks = 0
            coroutine.yield()
        end
        deadline = socket.gettime() + timeout
    end

    return { body = table.concat(output), size = length, status = status, code = code }
end

return Client
