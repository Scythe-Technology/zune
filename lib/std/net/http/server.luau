--!strict
--!optimize 2
--!native

local io = zune.io
local net = zune.net
local task = zune.task
local crypto = zune.crypto
local mem = zune.mem
local zdebug = zune.debug

local ansi = require("@zune/ansi").auto()
local spec = require("@zune/spec")

local Encoding = require("./encoding")
local Request = require("./request")
local Response = require("./response")
local session = require("./session")
local websocket = require("./websocket")

local RECV_CHUNK = 8192
local INLINE_BODY_LIMIT = 16384
local STREAM_CHUNK = 65536
local HEADER_LIMIT = 8192
local URI_LIMIT = 256
local HEADER_COUNT_LIMIT = 100

local RESP_408 = "HTTP/1.1 408 Request Timeout\r\nConnection: close\r\n\r\n"
local RESP_400 =
    "HTTP/1.1 400 Bad Request\r\nConnection: close\r\nContent-Type: text/plain\r\nContent-Length: 11\r\n\r\nBad Request"
local RESP_413 =
    "HTTP/1.1 413 Content Too Large\r\nConnection: close\r\nContent-Type: text/plain\r\nContent-Length: 17\r\n\r\nContent Too Large"
local RESP_414 =
    "HTTP/1.1 414 URI Too Large\r\nConnection: close\r\nContent-Type: text/plain\r\nContent-Length: 13\r\n\r\nURI Too Large"
local RESP_431 =
    "HTTP/1.1 431 Request Header Fields Too Large\r\nConnection: close\r\nContent-Type: text/plain\r\nContent-Length: 31\r\n\r\nRequest Header Fields Too Large"
local RESP_500 =
    "HTTP/1.1 500 Internal Server Error\r\nConnection: close\r\nContent-Type: text/plain\r\nContent-Length: 31\r\n\r\nAn error occurred on the server"

export type Response = Response.Response

export type ServeOptions = {
    --- The port to listen on.
    --- OS picks the port if set to `0`.
    --- - Default: `80`
    port: number?,
    --- The address to bind to.
    --- - Default: `127.0.0.1`
    address: string?,
    --- Whether to reuse the address and port.
    --- - Default: `false`
    reuse_address: boolean?,
    --- The maximum size of the request body.
    --- - Default: `4096`
    max_body_size: number?,
    --- The maximum number of simultaneous connections.
    --- - Default: `1024`
    max_connections: number?,
    --- The maximum number of connections the server will backlog to the OS.
    --- - Default: `512`
    max_backlog: number?,
    --- The idle timeout for the first request, in seconds.
    --- Also used for later requests when `keep_alive.timeout` is `0`.
    --- - Default: `60`
    client_timeout: number?,
    --- The keep-alive configuration for the server.
    keep_alive: {
        --- - Default: `true`
        enabled: boolean?,
        --- - Default: `0` (fall back to `client_timeout`)
        timeout: number?,
    }?,
    --- The TLS configuration for the server.
    tls: {
        auth: TlsCertKeyPair,
    }?,
    --- The function to call when a request is received.
    request: (request: Request.Request) -> string | Response,
    --- The handlers for WebSocket connections.
    websocket: websocket.ServerHandlers?,
}

type IdleSlot = {
    deadline: number,
}

export type Server = {
    socket: Socket,

    stopped: boolean,
    running: boolean,
    waiting: boolean,
    thread: thread?,
    active: number,
    address: string,
    port: number,

    waiter: thread?,
    clients: { [Socket]: boolean },
    idle_slots: { [Socket]: IdleSlot },
    now: number,
    sweep_thread: thread?,
    stop: (self: Server) -> (),
}

local function sendBuf(socket: Socket, conn: session.Session?, buf: buffer | string, len: number): boolean
    if conn then
        if not conn.socket.open then
            return false
        end
        local ok = pcall(conn.writeSlice, conn, buf, 0, len)
        return ok
    end
    local written = 0
    while written < len do
        if not socket.open then
            return false
        end
        local sent, err = socket:send(buf, written, len - written)
        if err then
            return false
        end
        if sent == 0 then
            local this = coroutine.running()
            task.defer(task.spawn, this)
            coroutine.yield()
        else
            written += sent
        end
    end
    return true
end

local function sendBufferArray(socket: Socket, conn: session.Session?, ba: BufferArray, total: number): boolean
    local chunk = buffer.create(math.min(STREAM_CHUNK, total))
    local offset = 0
    while offset < total do
        local take = math.min(STREAM_CHUNK, total - offset)
        local got, err = ba:readPositional(offset, chunk, 0, take)
        if err or got == 0 then
            return false
        end
        if not sendBuf(socket, conn, chunk, got) then
            return false
        end
        offset += got
    end
    return true
end

local function rejectParseError(socket: Socket, conn: session.Session?, err: any)
    if err == "too many headers" or err == "header too large" then
        sendBuf(socket, conn, RESP_431, #RESP_431)
    elseif err == "body too large" then
        sendBuf(socket, conn, RESP_413, #RESP_413)
    elseif err == "URI too large" then
        sendBuf(socket, conn, RESP_414, #RESP_414)
    end
end

local function expireSocket(sock: Socket)
    if sock.open then
        sendBuf(sock, nil, RESP_408, #RESP_408)
        if sock.open then
            pcall(sock.close, sock)
        end
    end
end

local function sweepLoop(server: Server, tick: number)
    while not server.stopped do
        task.wait(tick)
        if server.stopped then
            break
        end
        local now = os.clock()
        server.now = now
        for sock, slot in server.idle_slots do
            if now >= slot.deadline then
                slot.deadline = math.huge
                task.spawn(expireSocket, sock)
            end
        end
    end
end

local function pullTls(
    conn: session.Session,
    buf: buffer,
    offset: number,
    count: number,
    timeout: number?
): (number, boolean)
    local ok, result = pcall(conn.read, conn, buf, offset, count, timeout)
    if not ok then
        local err: any = result
        if err == "timed out" then
            return 0, true
        end
        if err and err ~= "connection closed" and not session.isClosed(err) then
            print(`Error(Unhandled): {err}`)
        end
        return 0, false
    end
    return result, false
end

local function pullChunk(
    server: Server,
    socket: Socket,
    conn: session.Session?,
    idle_slot: IdleSlot?,
    buf: buffer,
    offset: number,
    count: number,
    timeout: number
): (number, boolean)
    if conn then
        return pullTls(conn, buf, offset, count, if timeout > 0 then timeout else nil)
    end
    if idle_slot and timeout > 0 then
        idle_slot.deadline = server.now + timeout
    end
    local read_n, err = socket:recv(buf, offset, count)
    if idle_slot then
        idle_slot.deadline = math.huge
    end
    if err then
        if not session.isClosed(err) then
            print(`Error(Unhandled): {err}`)
        end
        return 0, false
    end
    return read_n, false
end

local function readExactBody(
    server: Server,
    socket: Socket,
    conn: session.Session?,
    idle_slot: IdleSlot?,
    timeout: number,
    init_buf: buffer,
    init_off: number,
    init_len: number,
    total: number
): ((buffer | BufferArray)?, boolean)
    if total <= mem.MAX_SIZE then
        local dest = buffer.create(total)
        if init_len > 0 then
            buffer.copy(dest, 0, init_buf, init_off, init_len)
        end
        local got = init_len
        while got < total do
            if not socket.open then
                return nil, false
            end
            local n, timed_out = pullChunk(server, socket, conn, idle_slot, dest, got, total - got, timeout)
            if timed_out then
                return nil, true
            end
            if n == 0 then
                return nil, false
            end
            got += n
        end
        return dest, false
    end

    local dest = io.createBufferArray({ limit = total })
    if init_len > 0 then
        local _, err = dest:append(init_buf, init_off, init_len)
        if err then
            return nil, false
        end
    end
    local scratch = buffer.create(STREAM_CHUNK)
    local got = init_len
    while got < total do
        if not socket.open then
            return nil, false
        end
        local n, timed_out =
            pullChunk(server, socket, conn, idle_slot, scratch, 0, math.min(STREAM_CHUNK, total - got), timeout)
        if timed_out then
            return nil, true
        end
        if n == 0 then
            return nil, false
        end
        local _, append_err = dest:append(scratch, 0, n)
        if append_err then
            return nil, false
        end
        got += n
    end
    return dest, false
end

local function listen(
    server: Server,
    socket: Socket,
    tls: CryptoTls?,
    max_body_size: number,
    client_timeout: number,
    keep_alive_timeout: number,
    keep_alive_enabled: boolean,
    callback: (request: Request.Request) -> string | Response,
    handlers: websocket.ServerHandlers?
): any
    local conn: session.Session? = nil
    local idle_slot: IdleSlot? = nil
    if tls then
        local ok, accepted = pcall(session.accept, socket, tls, if client_timeout > 0 then client_timeout else nil)
        if not ok then
            local err: any = accepted
            if err ~= "timed out" and err ~= "connection closed" and not session.isClosed(err) then
                print(`Error(Unhandled): {err}`)
            end
            return
        end
        conn = accepted
    elseif client_timeout > 0 or keep_alive_timeout > 0 then
        local slot: IdleSlot = { deadline = math.huge }
        idle_slot = slot
        server.idle_slots[socket] = slot
    end

    local parser: Request.Parser? = nil
    local requests = 0
    local recv_buf, send_buf = buffer.create(RECV_CHUNK), buffer.create(4096)

    local pending_buf: buffer? = nil
    local pending_pos, pending_len = 0, 0

    local cached_text: string? = nil
    local cached_len = 0

    while socket.open do
        local chunk_buf: buffer
        local chunk_off: number
        local chunk_len: number

        local timeout = if requests > 0 and keep_alive_timeout > 0 then keep_alive_timeout else client_timeout
        if pending_buf then
            chunk_buf, chunk_off, chunk_len = pending_buf, pending_pos, pending_len
            pending_buf = nil
        else
            local n: number
            local timed_out = false
            if conn then
                n, timed_out = pullTls(conn, recv_buf, 0, RECV_CHUNK, if timeout > 0 then timeout else nil)
            else
                if idle_slot and timeout > 0 then
                    idle_slot.deadline = server.now + timeout
                end
                local got, err = socket:recv(recv_buf, 0, RECV_CHUNK)
                if idle_slot then
                    idle_slot.deadline = math.huge
                end
                if err then
                    if not session.isClosed(err) then
                        print(`Error(Unhandled): {err}`)
                    end
                    n = 0
                else
                    n = got
                end
            end
            if timed_out then
                if not tls or tls.established then
                    sendBuf(socket, conn, RESP_408, #RESP_408)
                end
                break
            end
            if n == 0 or not socket.open then
                break
            end
            chunk_buf, chunk_off, chunk_len = recv_buf, 0, n
        end

        local method, path = "", ""
        local uri_encoded = false
        local headers: { [string]: string }
        local body: (buffer | BufferArray)? = nil
        local keep_alive = false
        local active_buf: buffer? = nil
        local spill_pos, spill_size = 0, 0
        local fast_done = false

        if not parser then
            local next_pos, m_or_err, uri, encoded, req_ka, hdrs, content_len, chunked =
                net.http.parseRequestHead(chunk_buf, chunk_off, chunk_len, URI_LIMIT, HEADER_COUNT_LIMIT, HEADER_LIMIT)
            if next_pos and m_or_err and uri and hdrs and content_len then
                if content_len > max_body_size then
                    sendBuf(socket, conn, RESP_413, #RESP_413)
                    break
                end
                if not chunked then
                    local chunk_end = chunk_off + chunk_len
                    local avail = chunk_end - next_pos
                    method = m_or_err
                    path = uri
                    uri_encoded = encoded == true
                    headers = hdrs
                    keep_alive = keep_alive_enabled and req_ka == true
                    if content_len <= 0 then
                        active_buf = chunk_buf
                        spill_pos, spill_size = next_pos, chunk_end
                        fast_done = true
                    elseif avail >= content_len then
                        local b = buffer.create(content_len)
                        buffer.copy(b, 0, chunk_buf, next_pos, content_len)
                        body = b
                        active_buf = chunk_buf
                        spill_pos, spill_size = next_pos + content_len, chunk_end
                        fast_done = true
                    else
                        local read_body, body_timed_out = readExactBody(
                            server,
                            socket,
                            conn,
                            idle_slot,
                            timeout,
                            chunk_buf,
                            next_pos,
                            avail,
                            content_len
                        )
                        if body_timed_out then
                            if not tls or tls.established then
                                sendBuf(socket, conn, RESP_408, #RESP_408)
                            end
                            break
                        end
                        if not read_body then
                            break
                        end
                        body = read_body
                        fast_done = true
                    end
                end
            elseif m_or_err then
                rejectParseError(socket, conn, m_or_err)
                break
            end
        end

        if not fast_done then
            local p = parser
                or Request.newParser({
                    uri = URI_LIMIT,
                    headers = HEADER_COUNT_LIMIT,
                    header_bytes = HEADER_LIMIT,
                    body = max_body_size,
                })
            parser = p
            local parsed_ok, parsed = pcall(Request.parse, p, mem.slice(chunk_buf, chunk_off, chunk_len))
            if not parsed_ok then
                rejectParseError(socket, conn, parsed)
                break
            end
            if parsed ~= true then
                continue
            end
            if not p.method or not p.uri then
                break
            end
            method = p.method
            path = p.uri
            uri_encoded = mem.findScalar(path, 37) ~= nil -- '%'
            headers = p.headers
            body = p.body
            keep_alive = keep_alive_enabled and Request.canKeepAlive(p)
            local spill = p.spill
            if spill then
                active_buf = spill
                spill_pos = 0
                spill_size = buffer.len(spill)
            end
            Request.resetParser(p)
            parser = nil
        end

        requests += 1
        if uri_encoded then
            local decoded_ok, decoded = pcall(Encoding.url.decode, path)
            if not decoded_ok then
                sendBuf(socket, conn, RESP_400, #RESP_400)
                break
            end
            path = decoded
        end

        local incoming: Request.Request = {
            method = method,
            path = path,
            headers = headers,
            body = body,
        }

        if handlers and websocket.handles(method, incoming.headers) then
            if idle_slot then
                server.idle_slots[socket] = nil
            end
            local spill: buffer? = nil
            if active_buf and spill_pos < spill_size then
                spill = mem.slice(active_buf, spill_pos, spill_size - spill_pos)
            end
            local ws_conn = conn or session.wrap(socket)
            websocket.accept(ws_conn, incoming, spill, handlers)
            return nil
        end

        local call_ok, response = pcall(callback, incoming)
        if not call_ok then
            sendBuf(socket, conn, RESP_500, #RESP_500)
            break
        end
        if type(response) == "string" then
            local text_len = #response
            if text_len <= INLINE_BODY_LIMIT then
                if cached_text ~= response then
                    send_buf, cached_len = Response.writeText(send_buf, response)
                    cached_text = response
                end
                if not sendBuf(socket, conn, send_buf, cached_len) then
                    break
                end
            else
                cached_text = nil
                local head_len: number
                send_buf, head_len = Response.writeHead(send_buf, { status = 200 }, text_len)
                if not sendBuf(socket, conn, send_buf, head_len) or not sendBuf(socket, conn, response, text_len) then
                    break
                end
            end
        elseif type(response) == "table" then
            cached_text = nil
            local res_body = response.body
            local len: number
            if not res_body then
                local code = response.status or 200
                local no_body = incoming.method == "HEAD" or (code >= 100 and code < 200) or code == 204 or code == 304
                send_buf, len = Response.writeHead(send_buf, response, if no_body then -1 else 0)
                if not sendBuf(socket, conn, send_buf, len) then
                    break
                end
            elseif type(res_body) == "string" or type(res_body) == "buffer" then
                local blen = if type(res_body) == "buffer" then buffer.len(res_body) else #res_body
                if blen <= INLINE_BODY_LIMIT then
                    send_buf, len = Response.writeInto(send_buf, response)
                    if not sendBuf(socket, conn, send_buf, len) then
                        break
                    end
                else
                    send_buf, len = Response.writeHead(send_buf, response, blen)
                    if not sendBuf(socket, conn, send_buf, len) or not sendBuf(socket, conn, res_body, blen) then
                        break
                    end
                end
            elseif typeof(res_body) == "BufferArray" then
                local blen = res_body.len
                send_buf, len = Response.writeHead(send_buf, response, blen)
                if not sendBuf(socket, conn, send_buf, len) then
                    break
                end
                if blen > 0 and not sendBufferArray(socket, conn, res_body, blen) then
                    break
                end
            else
                sendBuf(socket, conn, RESP_500, #RESP_500)
                break
            end
        else
            sendBuf(socket, conn, RESP_500, #RESP_500)
            break
        end
        if not keep_alive then
            break
        end
        if active_buf and spill_pos < spill_size then
            pending_buf, pending_pos, pending_len = active_buf, spill_pos, spill_size - spill_pos
        end
    end

    return nil
end

local function noteQuiet(server: Server)
    local waiter = server.waiter
    if not waiter or server.running or server.active > 0 then
        return
    end
    server.waiter = nil
    if coroutine.status(waiter) == "suspended" then
        task.spawn(waiter)
    end
end

local function waitUntilQuiet(self: Server)
    while self.running or self.active > 0 do
        self.waiter = coroutine.running()
        coroutine.yield()
    end
end

local function finishConnection(server: Server, socket: Socket)
    server.clients[socket] = nil
    server.idle_slots[socket] = nil
    if socket.open then
        pcall(socket.close, socket)
    end
    server.active -= 1
    if server.waiting and server.thread and coroutine.status(server.thread) == "suspended" then
        server.waiting = false
        task.spawn(server.thread)
    end
    noteQuiet(server)
end

local function formatTrace(e: any): string
    return `{ansi.paint(ansi.red, "error")}: {tostring(e)}\n{zdebug.dumpStacktrace(2)}`
end

local function runConnection(
    server: Server,
    conn: Socket,
    tls_auth: TlsCertKeyPair?,
    max_body_size: number,
    client_timeout: number,
    keep_alive_timeout: number,
    keep_alive_enabled: boolean,
    callback: (request: Request.Request) -> string | Response,
    handlers: websocket.ServerHandlers?
)
    local tls: CryptoTls? = nil
    if tls_auth then
        tls = crypto.tls.createServer({
            auth = tls_auth,
        })
    end
    local call_ok, call_err = xpcall(
        listen,
        formatTrace,
        server,
        conn,
        tls,
        max_body_size,
        client_timeout,
        keep_alive_timeout,
        keep_alive_enabled,
        callback,
        handlers
    )
    if not call_ok then
        print(call_err)
    end
    finishConnection(server, conn)
end

local function stopServer(self: Server)
    if not self.stopped then
        self.stopped = true
        local sweep = self.sweep_thread
        if sweep then
            self.sweep_thread = nil
            pcall(task.cancel, sweep)
        end
        if self.socket.open then
            pcall(self.socket.close, self.socket)
        end
        if self.waiting and self.thread and coroutine.status(self.thread) == "suspended" then
            self.waiting = false
            task.spawn(self.thread)
        end
        local pending: { Socket } = {}
        for sock in self.clients do
            table.insert(pending, sock)
        end
        for _, sock in pending do
            if sock.open then
                pcall(sock.close, sock)
            end
        end
    end
    waitUntilQuiet(self)
end

local function acceptLoop(
    server: Server,
    tls_auth: TlsCertKeyPair?,
    max_body_size: number,
    max_connections: number,
    client_timeout: number,
    keep_alive_timeout: number,
    keep_alive_enabled: boolean,
    callback: (request: Request.Request) -> string | Response,
    handlers: websocket.ServerHandlers?
): any
    local listener = server.socket
    local accept = listener.accept
    while not server.stopped do
        if server.active >= max_connections then
            server.waiting = true
            coroutine.yield()
            server.waiting = false
            continue
        end
        local accepted_ok, conn = pcall(accept, listener, nil)
        if not accepted_ok then
            if not server.stopped and conn and not session.isClosed(conn) then
                print(`Error(Unhandled): {conn}`)
            end
            server.stopped = true
            break
        end
        if server.stopped then
            if conn.open then
                pcall(conn.close, conn)
            end
            break
        end
        if not (pcall(conn.setNoDelay, conn, true)) then
            if conn.open then
                pcall(conn.close, conn)
            end
            continue
        end
        if server.active == 0 then
            server.now = os.clock()
        end
        server.active += 1
        server.clients[conn] = true
        task.spawn(
            runConnection,
            server,
            conn,
            tls_auth,
            max_body_size,
            client_timeout,
            keep_alive_timeout,
            keep_alive_enabled,
            callback,
            handlers
        )
    end
    return nil
end

local function startServer(
    server: Server,
    tls_auth: TlsCertKeyPair?,
    max_body_size: number,
    max_connections: number,
    client_timeout: number,
    keep_alive_timeout: number,
    keep_alive_enabled: boolean,
    callback: (request: Request.Request) -> string | Response,
    handlers: websocket.ServerHandlers?
)
    server.running = true
    server.thread = coroutine.running()
    local ok, err = xpcall(
        acceptLoop,
        formatTrace,
        server,
        tls_auth,
        max_body_size,
        max_connections,
        client_timeout,
        keep_alive_timeout,
        keep_alive_enabled,
        callback,
        handlers
    )
    if not ok then
        print(err)
        server.stopped = true
    end
    if server.stopped then
        if server.sweep_thread then
            pcall(task.cancel, server.sweep_thread)
            server.sweep_thread = nil
        end
        if server.socket.open then
            pcall(server.socket.close, server.socket)
        end
        for client in server.clients do
            if client.open then
                pcall(client.close, client)
            end
        end
    end
    server.running = false
    noteQuiet(server)
end

local server = {}

function server.serve(opts: ServeOptions): Server
    assert((spec.table(opts)), "expected opts to be a table")

    local port = if not opts.port then 80 else opts.port
    local address = opts.address or "127.0.0.1"
    local max_backlog = opts.max_backlog or 512
    local max_body_size = opts.max_body_size or 4096
    local reuse_address = opts.reuse_address or false
    local client_timeout = if not opts.client_timeout then 60 else opts.client_timeout
    local max_connections = opts.max_connections or 1024
    local keep_alive = opts.keep_alive or { enabled = true, timeout = 0 }
    local callback = opts.request
    local tls_auth = if opts.tls then opts.tls.auth else nil

    assert((spec.number(port)), "expected port to be a number")
    assert((spec.string(address)), "expected address to be a string")
    assert((spec.number(max_backlog)), "expected max_backlog to be a number")
    assert((spec.number(max_body_size)), "expected max_body_size to be a number")
    assert((spec.boolean(reuse_address)), "expected reuse_address to be a boolean")
    assert((spec.number(client_timeout)), "expected client_timeout to be a number")
    assert((spec.number(max_connections)), "expected max_connections to be a number")
    assert((spec.table(keep_alive)), "expected keep_alive to be a table")
    assert((spec.fn(callback)), "expected request to be a function")
    if opts.tls then
        assert((spec.table(opts.tls)), "expected tls to be a table")
        assert(tls_auth, "expected tls.auth")
    end

    local handlers: websocket.ServerHandlers? = nil
    if opts.websocket then
        assert((spec.table(opts.websocket)), "expected websocket to be a table")
        local ws = opts.websocket
        local function check(value: any, name: string)
            if value and not spec.fn(value) then
                error(`expected websocket.{name} to be a function`, 0)
            end
        end
        check(ws.upgrade, "upgrade")
        check(ws.open, "open")
        check(ws.message, "message")
        check(ws.close, "close")
        if ws.upgrade or ws.open or ws.message or ws.close then
            handlers = ws
        end
    end

    local keep_alive_timeout = keep_alive.timeout or 0
    local keep_alive_enabled = if keep_alive.enabled == nil then true else keep_alive.enabled
    assert((spec.number(keep_alive_timeout)), "expected keep_alive.timeout to be a number")
    assert((spec.boolean(keep_alive_enabled)), "expected keep_alive.enabled to be a boolean")

    local domain: "ipv4" | "ipv6" = if mem.findScalar(address, 58) then "ipv6" else "ipv4" -- ':'
    local socket = net.openSocket(domain, "stream", "tcp")
    if reuse_address then
        socket:setReuseAddress(true)
        socket:setReusePort(true)
    end
    socket:bindAddress(address, port)
    socket:listen(max_backlog)

    local bound = socket:address()
    local self: Server = {
        socket = socket,
        stopped = false,
        running = false,
        waiting = false,
        thread = nil,
        active = 0,
        address = address,
        port = bound.port or port,
        waiter = nil,
        clients = {},
        idle_slots = {},
        now = os.clock(),
        sweep_thread = nil,
        stop = stopServer,
    }

    if not tls_auth and (client_timeout > 0 or keep_alive_timeout > 0) then
        local min_timeout = client_timeout
        if keep_alive_timeout > 0 and (min_timeout <= 0 or keep_alive_timeout < min_timeout) then
            min_timeout = keep_alive_timeout
        end
        local tick = math.clamp(min_timeout / 4, 0.05, 1.0)
        self.sweep_thread = task.spawn(sweepLoop, self, tick)
    end

    task.spawn(
        startServer,
        self,
        tls_auth,
        max_body_size,
        max_connections,
        client_timeout,
        keep_alive_timeout,
        keep_alive_enabled,
        callback,
        handlers
    )

    return self
end

return server
