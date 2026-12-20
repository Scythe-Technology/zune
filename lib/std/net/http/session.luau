--!strict
--!optimize 2
--!native

local net = zune.net
local mem = zune.mem
local task = zune.task
local crypto = zune.crypto

local uri = require("@zune/net/uri")

local CLOSED_ERRORS: { [string]: boolean } = {
    ["socket closed"] = true,
    ["ConnectionResetByPeer"] = true,
    ["BrokenPipe"] = true,
    ["ConnectionAborted"] = true,
    ["Canceled"] = true,
    ["EndOfStream"] = true,
    ["UnexpectedEof"] = true,
    ["SocketNotConnected"] = true,
    ["SocketShutdown"] = true,
    ["ConnectionRefused"] = true,
}

export type ParsedUrl = {
    scheme: string,
    tls: boolean,
    host: string,
    port: number,
    target: string,
}

export type TlsOptions = {
    host: string?,
    ca: TlsCertBundle?,
}

type Gate = {
    timed_out: boolean,
    socket: Socket?,
    deadline: number?,
}

type TlsState = {
    tls: CryptoTls,
    cipher: buffer,
    spare: buffer,
    cipher_len: number,
    plain: buffer,
    plain_pos: number,
    plain_len: number,
    outgoing: buffer,
    saw_close: boolean,
}

type SessionData = {
    socket: Socket,
    tls_state: TlsState?,
    gate: Gate,
    watchdog: thread?,
    closed: boolean,
}

type SessionImpl = {
    __index: SessionImpl,
    read: (self: Session, dest: buffer, offset: number, count: number, timeout: number?) -> number,
    write: (self: Session, message: string | buffer) -> (),
    writeSlice: (self: Session, src: string | buffer, offset: number, count: number) -> (),
    close: (self: Session) -> (),
    releaseDeadline: (self: Session) -> (),
    timedOut: (self: Session) -> boolean,
}

export type Session = typeof(setmetatable({} :: SessionData, {} :: SessionImpl))

local SessionMethods = {} :: SessionImpl
SessionMethods.__index = SessionMethods

local session = {}

session.user_agent = `zune/{_RUNTIME.version.display}`

function session.isClosed(err: any): boolean
    return type(err) == "string" and CLOSED_ERRORS[err] == true
end

local function isIpLiteral(host: string): ("ipv4" | "ipv6")?
    local len = #host
    if len == 0 then
        return nil
    end
    if mem.findScalar(host, 58) then -- ':'
        return "ipv6"
    end
    if len > 15 then
        return nil
    end
    local dots, value, digits = 0, 0, 0
    for i = 1, len do
        local byte = string.byte(host, i)
        if byte == 46 then -- '.'
            if digits == 0 or value > 255 or dots == 3 then
                return nil
            end
            dots += 1
            value, digits = 0, 0
        elseif byte >= 0x30 and byte <= 0x39 then -- '0', '9'
            value = value * 10 + (byte - 0x30)
            digits += 1
            if digits > 3 then
                return nil
            end
        else
            return nil
        end
    end
    if dots == 3 and digits > 0 and value <= 255 then
        return "ipv4"
    end
    return nil
end

local function remaining(gate: Gate): number?
    if gate.timed_out then
        error("timed out", 0)
    end
    local deadline = gate.deadline
    if not deadline then
        return nil
    end
    local left = deadline - os.clock()
    if left < 0.001 then
        gate.timed_out = true
        error("timed out", 0)
    end
    return left
end

function session.parseUrl(raw: string): ParsedUrl
    local parsed = uri.parse(raw)
    local scheme = parsed.scheme
    local tls = scheme == "https" or scheme == "wss"
    if scheme ~= "http" and scheme ~= "https" and scheme ~= "ws" and scheme ~= "wss" then
        error("unsupported URI scheme", 0)
    end
    local host = parsed.host
    if not host or host == "" then
        error("URI missing host", 0)
    end
    local port = parsed.port or (if tls then 443 else 80)
    local target = parsed.path
    if target == "" then
        target = "/"
    end
    local query = parsed.query
    if query then
        target = `{target}?{query}`
    end
    return {
        scheme = scheme,
        tls = tls,
        host = host,
        port = port,
        target = target,
    }
end

local function socketRecv(self: Session, dest: buffer, offset: number, count: number, timeout: number?): number
    if count <= 0 or not self.socket.open then
        return 0
    end
    local limit = if timeout and timeout > 0 then timeout else nil
    if not limit then
        limit = remaining(self.gate)
    end
    local amount, err = self.socket:recv(dest, offset, count, limit)
    if err then
        if self.gate.timed_out or err == "Timeout" then
            if not timeout then
                self.gate.timed_out = true
            end
            error("timed out", 0)
        end
        if session.isClosed(err) then
            return 0
        end
        error(err, 0)
    end
    return amount
end

local function sendRange(self: Session, src: string | buffer, offset: number, count: number)
    local sock = self.socket
    local written = 0
    while written < count do
        if not sock.open then
            error("connection closed", 0)
        end
        local timeout = remaining(self.gate)
        local amount, err = sock:send(src, offset + written, count - written, timeout)
        if err then
            if self.gate.timed_out or err == "Timeout" then
                self.gate.timed_out = true
                error("timed out", 0)
            end
            error(err, 0)
        end
        if amount == 0 then
            local this = coroutine.running()
            task.defer(task.spawn, this)
            coroutine.yield()
            if self.gate.timed_out then
                error("timed out", 0)
            end
        else
            written += amount
        end
    end
end

function SessionMethods.writeSlice(self: Session, message: string | buffer, start_offset: number, total: number)
    local state = self.tls_state
    if not state then
        local sock, gate, written = self.socket, self.gate, 0
        while written < total do
            if not sock.open then
                error("connection closed", 0)
            end
            if gate.timed_out then
                error("timed out", 0)
            end
            local amount, err = sock:send(message, start_offset + written, total - written)
            if err then
                if gate.timed_out or err == "Timeout" then
                    gate.timed_out = true
                    error("timed out", 0)
                end
                error(err, 0)
            end
            if amount == 0 then
                local this = coroutine.running()
                task.defer(task.spawn, this)
                coroutine.yield()
                if gate.timed_out then
                    error("timed out", 0)
                end
            else
                written += amount
            end
        end
        return
    end
    local outgoing = state.outgoing
    local out_len = buffer.len(outgoing)
    local offset = 0
    while offset < total do
        local count = math.min(8192, total - offset)
        local consumed, produced = state.tls:encrypt(message, start_offset + offset, count, outgoing, 0, out_len)
        if produced > 0 then
            sendRange(self, outgoing, 0, produced)
        end
        if consumed == 0 then
            error("connection closed", 0)
        end
        offset += consumed
    end
end

function SessionMethods.write(self: Session, message: string | buffer)
    local total = if type(message) == "buffer" then buffer.len(message) else #message
    self:writeSlice(message, 0, total)
end

local function dropFront(state: TlsState, drop: number, len: number): number
    local remain = len - drop
    if remain <= 0 then
        return 0
    end
    if drop <= 0 then
        return len
    end
    local cipher, spare = state.cipher, state.spare
    if buffer.len(spare) < remain then
        spare = buffer.create(remain)
        state.spare = spare
    end
    buffer.copy(spare, 0, cipher, drop, remain)
    state.cipher, state.spare = spare, cipher
    return remain
end

local function ensureRoom(state: TlsState, needed: number): boolean
    local cipher = state.cipher
    if buffer.len(cipher) >= needed then
        return true
    end
    local limit = crypto.tls.MAX_RECORD_SIZE * 4
    if needed > limit then
        return false
    end
    local cap = buffer.len(cipher)
    while cap < needed do
        cap += (cap / 2) // 1
    end
    if cap > limit then
        cap = limit
    end
    local grown = buffer.create(cap)
    if state.cipher_len > 0 then
        buffer.copy(grown, 0, cipher, 0, state.cipher_len)
    end
    state.cipher = grown
    state.spare = buffer.create(cap)
    return true
end

-- Client writes ClientHello before the first read. Server reads first.
-- `timeout` is per recv. Nil uses the gate deadline (the client handshake).
local function handshake(self: Session, read_first: boolean, timeout: number?)
    local state = self.tls_state
    if not state then
        return
    end
    local tls = state.tls
    local outgoing = state.outgoing
    local out_len = buffer.len(outgoing)
    local primed = read_first
    while not tls.established do
        if primed then
            local space = buffer.len(state.cipher) - state.cipher_len
            if space == 0 then
                if not ensureRoom(state, state.cipher_len + 1) then
                    error("connection closed", 0)
                end
                space = buffer.len(state.cipher) - state.cipher_len
            end
            local n = socketRecv(self, state.cipher, state.cipher_len, space, timeout)
            if n == 0 then
                error("connection closed", 0)
            end
            state.cipher_len += n
        end
        primed = true
        local done, consumed, produced = tls:handshake(state.cipher, 0, state.cipher_len, outgoing, 0, out_len)
        if consumed > 0 then
            state.cipher_len = dropFront(state, consumed, state.cipher_len)
        end
        if produced > 0 then
            sendRange(self, outgoing, 0, produced)
        end
        if done then
            return
        end
    end
end

function SessionMethods.read(self: Session, dest: buffer, dest_offset: number, count: number, timeout: number?): number
    local state = self.tls_state
    if not state then
        if count <= 0 or not self.socket.open then
            return 0
        end
        local gate = self.gate
        local limit = if timeout and timeout > 0 then timeout else remaining(gate)
        local amount, err = self.socket:recv(dest, dest_offset, count, limit)
        if err then
            if gate.timed_out or err == "Timeout" then
                if not timeout then
                    gate.timed_out = true
                end
                error("timed out", 0)
            end
            if session.isClosed(err) then
                return 0
            end
            error(err, 0)
        end
        return amount
    end
    if state.plain_pos < state.plain_len then
        local take = math.min(count, state.plain_len - state.plain_pos)
        buffer.copy(dest, dest_offset, state.plain, state.plain_pos, take)
        state.plain_pos += take
        if state.plain_pos >= state.plain_len then
            state.plain_pos, state.plain_len = 0, 0
        end
        return take
    end
    if state.saw_close then
        return 0
    end
    local tls = state.tls
    while true do
        if state.cipher_len == 0 then
            local n = socketRecv(self, state.cipher, 0, buffer.len(state.cipher), timeout)
            if n == 0 then
                return 0
            end
            state.cipher_len = n
        end
        if buffer.len(state.plain) < state.cipher_len then
            state.plain = buffer.create(state.cipher_len)
        end
        local consumed, produced, closed =
            tls:decrypt(state.cipher, 0, state.cipher_len, state.plain, 0, buffer.len(state.plain))
        if consumed > 0 then
            state.cipher_len = dropFront(state, consumed, state.cipher_len)
        end
        if produced > 0 then
            state.saw_close = closed
            local take = math.min(count, produced)
            buffer.copy(dest, dest_offset, state.plain, 0, take)
            if take < produced then
                state.plain_pos, state.plain_len = take, produced
            else
                state.plain_pos, state.plain_len = 0, 0
            end
            return take
        end
        if closed then
            state.saw_close = true
            return 0
        end
        local space = buffer.len(state.cipher) - state.cipher_len
        if space == 0 then
            if not ensureRoom(state, state.cipher_len + 1) then
                return 0
            end
            space = buffer.len(state.cipher) - state.cipher_len
        end
        local n = socketRecv(self, state.cipher, state.cipher_len, space, timeout)
        if n == 0 then
            return 0
        end
        state.cipher_len += n
    end
end

local function tryConnect(gate: Gate, domain: "ipv4" | "ipv6", addr: string, port: number): Socket?
    if gate.timed_out then
        error("timed out", 0)
    end
    local sock = net.openSocket(domain, "stream", "tcp")
    gate.socket = sock
    local connected, err = pcall(sock.connectAddress, sock, addr, port, nil)
    if connected then
        sock:setNoDelay(true)
        return sock
    end
    gate.socket = nil
    if sock.open then
        pcall(sock.close, sock)
    end
    if gate.timed_out or err == "Timeout" then
        gate.timed_out = true
        error("timed out", 0)
    end
    return nil
end

local function connect(gate: Gate, host: string, port: number): Socket
    local literal_domain = isIpLiteral(host)
    if literal_domain then
        local sock = tryConnect(gate, literal_domain, host, port)
        if sock then
            return sock
        end
        error("connection refused", 0)
    end

    local ok, list = pcall(net.getAddressList, host, port)
    if not ok then
        error(list, 0)
    end
    if #list == 0 then
        error("unknown host name", 0)
    end

    for _, addr in list do
        local domain: "ipv4" | "ipv6" = if mem.findScalar(addr.address, 58) then "ipv6" else "ipv4" -- ':'
        local sock = tryConnect(gate, domain, addr.address, port)
        if sock then
            return sock
        end
    end
    error("connection refused", 0)
end

function SessionMethods.close(self: Session)
    if self.closed then
        return
    end
    self.closed = true
    local watchdog = self.watchdog
    if watchdog then
        pcall(task.cancel, watchdog)
        self.watchdog = nil
    end
    local sock = self.gate.socket
    self.gate.socket = nil
    if sock and sock.open then
        pcall(sock.close, sock)
    end
end

function SessionMethods.releaseDeadline(self: Session)
    local watchdog = self.watchdog
    if watchdog then
        pcall(task.cancel, watchdog)
        self.watchdog = nil
    end
    self.gate.deadline = nil
end

function SessionMethods.timedOut(self: Session): boolean
    return self.gate.timed_out
end

local function newConnection(sock: Socket, tls: CryptoTls?, gate: Gate): Session
    local tls_state: TlsState? = nil
    if tls then
        local record = crypto.tls.MAX_RECORD_SIZE
        tls_state = {
            tls = tls,
            cipher = buffer.create(record),
            spare = buffer.create(record),
            cipher_len = 0,
            plain = buffer.create(record),
            plain_pos = 0,
            plain_len = 0,
            outgoing = buffer.create(record),
            saw_close = false,
        }
    end
    local data: SessionData = {
        socket = sock,
        tls_state = tls_state,
        gate = gate,
        watchdog = nil,
        closed = false,
    }
    return setmetatable(data, SessionMethods)
end

local function timeoutClose(gate: Gate)
    gate.timed_out = true
    local sock = gate.socket
    if sock and sock.open then
        pcall(sock.close, sock)
    end
end

local function openConnect(gate: Gate, host: string, port: number, tls: CryptoTls?, watchdog: thread?): Session
    local sock = connect(gate, host, port)
    local conn = newConnection(sock, tls, gate)
    if tls then
        handshake(conn, false)
    end
    conn.watchdog = watchdog
    return conn
end

function session.open(parsed: ParsedUrl, timeout_seconds: number?, tls_opts: TlsOptions?): Session
    local sni = parsed.host
    local ca: TlsCertBundle? = nil
    if tls_opts then
        if tls_opts.host then
            sni = tls_opts.host
        end
        ca = tls_opts.ca
    end

    local tls: CryptoTls? = nil
    if parsed.tls or tls_opts then
        tls = crypto.tls.createClient({
            host = sni,
            ca = ca or crypto.tls.bundleFromSystem(),
        })
    end

    local limit = if timeout_seconds and timeout_seconds > 0 then timeout_seconds else nil
    local gate: Gate = {
        timed_out = false,
        socket = nil,
        deadline = if limit then os.clock() + limit else nil,
    }
    local watchdog: thread? = nil
    if limit then
        watchdog = task.delay(limit, timeoutClose, gate)
    end

    local ok, result = pcall(openConnect, gate, parsed.host, parsed.port, tls, watchdog)
    if not ok then
        if watchdog then
            pcall(task.cancel, watchdog)
        end
        local sock = gate.socket
        gate.socket = nil
        if sock and sock.open then
            pcall(sock.close, sock)
        end
        if gate.timed_out then
            error("timed out", 0)
        end
        error(result, 0)
    end
    return result
end

function session.wrap(sock: Socket): Session
    local gate: Gate = {
        timed_out = false,
        socket = sock,
        deadline = nil,
    }
    return newConnection(sock, nil, gate)
end

function session.accept(sock: Socket, tls: CryptoTls?, timeout: number?): Session
    local gate: Gate = {
        timed_out = false,
        socket = sock,
        deadline = nil,
    }
    local conn = newConnection(sock, tls, gate)
    local limit = if timeout and timeout > 0 then timeout else nil
    local ok, err = pcall(handshake, conn, true, limit)
    if not ok then
        conn:close()
        error(err, 0)
    end
    return conn
end

return session
