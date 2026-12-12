--!strict
-- HTTP utilities for test suite.

local net = zune.net
local task = zune.task

local HttpServer = require("@zune/net/http/server")
local HttpClient = require("@zune/net/http/client")
local Stream = require("@zune/net/Stream")

export type Server = HttpServer.Server
export type Response = HttpServer.Response
export type ClientResponse = HttpClient.Response

export type Incoming = {
    method: string,
    path: string,
    headers: { [string]: string },
    body: (buffer | BufferArray)?,
}

export type Seen = {
    method: string,
    path: string,
    host: string?,
    connection: string?,
    content_type: string?,
    content_length: string?,
    user_agent: string?,
    body: string?,
}

export type ServeExtra = {
    max_body_size: number?,
    max_connections: number?,
    client_timeout: number?,
}

local support = {}

support.client = HttpClient

function support.agent(): string
    local version = string.match(_VERSION, "^zune%s+([^%+]+)") or "0.0.0"
    return `zune/{version}`
end

function support.text(body: (buffer | BufferArray)?): string
    if not body then
        return ""
    end
    if type(body) == "buffer" then
        return buffer.tostring(body)
    end
    local out = buffer.create(body.len)
    if body.len > 0 then
        local _, err = body:readPositional(0, out, 0, body.len)
        if err then
            error(err, 0)
        end
    end
    return buffer.tostring(out)
end

function support.url(server: Server, path: string?): string
    return `http://127.0.0.1:{server.port}{path or "/"}`
end

function support.serve(request: (incoming: Incoming) -> string | Response, extra: ServeExtra?): Server
    local opts: HttpServer.ServeOptions = {
        port = 0,
        address = "127.0.0.1",
        reuse_address = true,
        request = request,
    }
    if extra then
        opts.max_body_size = extra.max_body_size
        opts.max_connections = extra.max_connections
        opts.client_timeout = extra.client_timeout
    end
    return HttpServer.serve(opts)
end

function support.record(incoming: Incoming): Seen
    local headers = incoming.headers
    return {
        method = incoming.method,
        path = incoming.path,
        host = headers.host,
        connection = headers.connection,
        content_type = headers["content-type"],
        content_length = headers["content-length"],
        user_agent = headers["user-agent"],
        body = if incoming.body then support.text(incoming.body) else nil,
    }
end

--- Creates a socket, closes it, and returns the `port` number that was bound.
function support.closedPort(): number
    local socket = net.openSocket("ipv4", "stream", "tcp")
    socket:bindAddress("127.0.0.1", 0)
    local port = socket:address().port
    socket:close()
    if not port then
        error("missing port", 0)
    end
    return port
end

--- Writes `data`, then reads until the peer closes. A transfer error is raised.
function support.exchange(port: number, data: string, timeout: number?): string
    local socket = net.openSocket("ipv4", "stream", "tcp")
    socket:connectAddress("127.0.0.1", port)
    local stream = Stream.create(socket)
    local err = stream:writeAll(data)
    if err then
        error(err, 0)
    end
    local incoming = buffer.create(8192)
    local got = 0
    while got < buffer.len(incoming) do
        local n, read_err = stream:read(incoming, got, nil, timeout or 2)
        if read_err then
            error(read_err, 0)
        end
        if n == 0 then
            break
        end
        got += n
    end
    stream:close()
    return buffer.readstring(incoming, 0, got)
end

--- Accepts one request and writes `response` unchanged. The caller closes `listener`.
function support.rawServe(response: string): Socket
    local listener = net.openSocket("ipv4", "stream", "tcp")
    listener:bindAddress("127.0.0.1", 0)
    listener:listen(4)
    task.spawn(function()
        local accepted, conn = pcall(function()
            return listener:accept()
        end)
        if not accepted then
            return
        end
        local peer = Stream.create(conn)
        local buf = buffer.create(4096)
        local got = 0
        while got < buffer.len(buf) do
            local n, err = peer:read(buf, got, nil, 2)
            if err then
                error(err, 0)
            end
            if n == 0 then
                break
            end
            got += n
            if string.find(buffer.readstring(buf, 0, got), "\r\n\r\n", 1, true) then
                break
            end
        end
        local err = peer:writeAll(response)
        if err then
            error(err, 0)
        end
        peer:close()
    end)
    return listener
end

return support
