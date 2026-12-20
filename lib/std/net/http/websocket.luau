--!strict
--!optimize 2
--!native

local io = zune.io
local mem = zune.mem
local task = zune.task
local serde = zune.serde
local crypto = zune.crypto

local spec = require("@zune/spec")

local head = require("./head")
local session = require("./session")
local Response = require("./response")

local RECV_CHUNK = 8192
local LARGE = 16384
local STREAM_CHUNK = 65536
local MAX_MESSAGE = 8 * 1024 * 1024

local OP_CONT = 0
local OP_TEXT = 1
local OP_BIN = 2
local OP_CLOSE = 8
local OP_PING = 9
local OP_PONG = 10

local MASK_SCRATCH = buffer.create(4)
local EMPTY_BUFFER = buffer.create(0)

local BLOCKED: { [string]: string } = {
    ["sec-websocket-protocol"] = "sec-websocket-protocol must be set in protocols, not headers",
    ["sec-websocket-version"] = "sec-websocket-version cannot be set",
    ["sec-websocket-key"] = "sec-websocket-key cannot be set",
    ["upgrade"] = "upgrade cannot be set",
    ["connection"] = "connection cannot be set",
    ["content-length"] = "content-length cannot be set",
}

export type Handshake = {
    status_code: number,
    reason: string,
    headers: { [string]: string },
}

export type Message = string | buffer | BufferArray

export type Socket = {
    send: (self: Socket, message: Message) -> (),
    close: (self: Socket, code: number?) -> (),
    isConnected: (self: Socket) -> boolean,
}

export type ConnectOptions = {
    timeout: number?,
    headers: { [string]: string }?,
    protocols: { string }?,
    max_message: number?,
    tls: {
        host: string?,
        ca: TlsCertBundle?,
    }?,
    accept: ((socket: Socket, response: Handshake) -> boolean)?,
    message: ((socket: Socket, message: Message) -> ())?,
    close: ((socket: Socket, code: number) -> ())?,
    error: ((socket: Socket, scope: string, err: string) -> ())?,
}

export type UpgradeRequest = {
    method: string,
    path: string,
    headers: { [string]: string },
    body: (buffer | BufferArray)?,
}

export type ServerHandlers = {
    upgrade: ((request: UpgradeRequest) -> boolean)?,
    open: ((socket: Socket) -> ())?,
    message: ((socket: Socket, message: Message) -> ())?,
    close: ((socket: Socket, code: number) -> ())?,
}

type Outgoing = {
    opcode: number,
    payload: Message,
    close: boolean,
}

type Stage = "opening" | "active" | "closing" | "closed"

type PeerOpts = {
    mask_out: boolean,
    mask_in: boolean,
    max_message: number,
    on_message: ((socket: Socket, message: Message) -> ())?,
    on_close: ((socket: Socket, code: number) -> ())?,
    on_error: ((socket: Socket, scope: string, err: string) -> ())?,
}

type Peer = {
    conn: session.Session,
    socket: Socket,
    mask_out: boolean,
    max_message: number,
    on_message: ((socket: Socket, message: Message) -> ())?,
    on_close: ((socket: Socket, code: number) -> ())?,
    on_error: ((socket: Socket, scope: string, err: string) -> ())?,

    stage: Stage,
    close_code: number,
    failed: boolean,
    remote_closed: boolean,
    close_queued: boolean,
    close_written: boolean,
    close_timer: thread?,
    read_thread: thread?,
    sending: boolean,
    queue: { Outgoing },
    queue_head: number,
    queue_tail: number,
}

type Phase = "header" | "length" | "mask" | "payload"

type Reader = {
    mask_in: boolean,
    phase: Phase,
    filled: number,
    mask_key: number,
    mask_buf: buffer,
    header_byte: number,
    length_byte: number,
    extended_size: number,
    extended: buffer,
    opcode: number,
    is_final: boolean,
    payload_size: number,
    payload_offset: number,
    payload: (buffer | BufferArray)?,
    message_opcode: number?,
    message_size: number,
    message: (buffer | BufferArray)?,
}

local function acceptValue(key: string): string
    local hasher = crypto.createHash("sha1")
    hasher:update(key)
    hasher:update("258EAFA5-E914-47DA-95CA-C5AB0DC85B11")
    return hasher:digest("base64") :: string
end

local function closePayload(code: number): buffer
    local out = buffer.create(2)
    buffer.writeu8(out, 0, bit32.rshift(code, 8))
    buffer.writeu8(out, 1, bit32.band(code, 0xFF))
    return out
end

local function maskCopy(
    dest: buffer,
    dest_off: number,
    src: buffer,
    src_off: number,
    count: number,
    key32: number,
    mask_off: number
)
    local shift = (mask_off % 4) * 8
    local rot = if shift == 0 then key32 else bit32.rrotate(key32, shift)
    local i, limit = 0, count - 3
    while i < limit do
        buffer.writeu32(dest, dest_off + i, bit32.bxor(buffer.readu32(src, src_off + i), rot))
        i += 4
    end
    while i < count do
        local byte_mask = bit32.band(bit32.rshift(rot, (i % 4) * 8), 0xFF)
        buffer.writeu8(dest, dest_off + i, bit32.bxor(buffer.readu8(src, src_off + i), byte_mask))
        i += 1
    end
end

local function writeHeader(out: buffer, opcode: number, plen: number, do_mask: boolean): (number, number)
    local len7 = if plen < 126 then plen elseif plen <= 65535 then 126 else 127
    buffer.writeu8(out, 0, opcode + 0x80)
    buffer.writeu8(out, 1, if do_mask then len7 + 0x80 else len7)

    local pos = 2
    if len7 == 126 then
        buffer.writeu8(out, pos, bit32.rshift(plen, 8))
        buffer.writeu8(out, pos + 1, bit32.band(plen, 0xFF))
        pos += 2
    elseif len7 == 127 then
        local n = plen
        for i = 7, 0, -1 do
            buffer.writeu8(out, pos + i, n % 256)
            n = math.floor(n / 256)
        end
        pos += 8
    end

    local key32 = 0
    if do_mask then
        crypto.random.fill(MASK_SCRATCH, 0, 4)
        key32 = buffer.readu32(MASK_SCRATCH, 0)
        buffer.writeu32(out, pos, key32)
        pos += 4
    end
    return pos, key32
end

local function writeFrame(conn: session.Session, opcode: number, payload: Message, plen: number, do_mask: boolean)
    local ext = if plen < 126 then 0 elseif plen <= 65535 then 2 else 8
    local header_len = 2 + ext + (if do_mask then 4 else 0)

    if typeof(payload) == "BufferArray" then
        local header = buffer.create(header_len)
        local _, key32 = writeHeader(header, opcode, plen, do_mask)
        conn:writeSlice(header, 0, header_len)
        if plen <= 0 then
            return
        end
        local chunk = buffer.create(math.min(STREAM_CHUNK, plen))
        local off = 0
        while off < plen do
            local got, err = payload:readPositional(off, chunk, 0, math.min(STREAM_CHUNK, plen - off))
            if err or got == 0 then
                error(err or "short read", 0)
            end
            if do_mask then
                maskCopy(chunk, 0, chunk, 0, got, key32, off)
            end
            conn:writeSlice(chunk, 0, got)
            off += got
        end
        return
    end

    if plen <= LARGE then
        local out = buffer.create(header_len + plen)
        local pos, key32 = writeHeader(out, opcode, plen, do_mask)
        if plen > 0 then
            if type(payload) == "string" then
                buffer.writestring(out, pos, payload, plen)
                if do_mask then
                    maskCopy(out, pos, out, pos, plen, key32, 0)
                end
            elseif do_mask then
                maskCopy(out, pos, payload, 0, plen, key32, 0)
            else
                buffer.copy(out, pos, payload, 0, plen)
            end
        end
        conn:writeSlice(out, 0, header_len + plen)
        return
    end

    local header = buffer.create(header_len)
    local _, key32 = writeHeader(header, opcode, plen, do_mask)
    conn:writeSlice(header, 0, header_len)
    if not do_mask then
        conn:writeSlice(payload, 0, plen)
        return
    end

    local chunk = buffer.create(LARGE)
    local off = 0
    while off < plen do
        local count = math.min(LARGE, plen - off)
        if type(payload) == "string" then
            buffer.writestring(chunk, 0, string.sub(payload, off + 1, off + count), count)
            maskCopy(chunk, 0, chunk, 0, count, key32, off)
        else
            maskCopy(chunk, 0, payload, off, count, key32, off)
        end
        conn:writeSlice(chunk, 0, count)
        off += count
    end
end

local function optionalFunction(options: ConnectOptions, field: string): ((...any) -> ...any)?
    local value = (options :: any)[field]
    if not value then
        return nil
    end
    if not spec.fn(value) then
        error(`{field} must be a function`, 0)
    end
    return value
end

local function timeoutSeconds(opts: ConnectOptions): number?
    local timeout_seconds: number? = 30
    if not opts.timeout then
        return timeout_seconds
    end
    if not spec.number(opts.timeout) then
        error("timeout must be a number", 0)
    end
    if opts.timeout == 0 then
        error("timeout cannot be 0", 0)
    end
    if opts.timeout < 0 then
        return nil
    end
    return opts.timeout
end

local function messageLimit(opts: ConnectOptions): number
    if not opts.max_message then
        return MAX_MESSAGE
    end
    if not spec.number(opts.max_message) or opts.max_message < 0 then
        error("invalid limit", 0)
    end
    return math.floor(opts.max_message)
end

local function protocolHeader(protocols: { string }?): string?
    if not protocols then
        return nil
    end
    if not spec.table(protocols) then
        error("protocols must be a table", 0)
    end
    local parts: { string } = {}
    local index = 1
    while protocols[index] do
        if not spec.string(protocols[index]) then
            error(`protocol value is not a string (got {type(protocols[index])})`, 0)
        end
        table.insert(parts, protocols[index])
        index += 1
    end
    if #parts == 0 then
        return nil
    end
    return table.concat(parts, ", ")
end

local function upgradeHead(
    parsed: session.ParsedUrl,
    key: string,
    extra: { string },
    host_handled: boolean,
    user_agent_handled: boolean,
    protocols: string?
): buffer
    local lines: { string } = { `GET {parsed.target} HTTP/1.1` }
    if not host_handled then
        table.insert(lines, `Host: {head.host(parsed.host)}`)
    end
    for _, line in extra do
        table.insert(lines, line)
    end
    table.insert(lines, "Upgrade: websocket")
    table.insert(lines, "Connection: keep-alive, Upgrade")
    table.insert(lines, "Sec-WebSocket-Version: 13")
    table.insert(lines, `Sec-WebSocket-Key: {key}`)
    if protocols then
        table.insert(lines, `Sec-WebSocket-Protocol: {protocols}`)
    end
    if not user_agent_handled then
        table.insert(lines, `User-Agent: {session.user_agent}`)
    end
    table.insert(lines, "\r\n")
    return buffer.fromstring(table.concat(lines, "\r\n"))
end

local function readUpgrade(conn: session.Session): (Handshake, buffer?)
    local parser = Response.newParser({ body = 0 })
    local recv_buf = buffer.create(RECV_CHUNK)
    while true do
        local n = conn:read(recv_buf, 0, RECV_CHUNK)
        if n == 0 then
            error("connection closed", 0)
        end
        local ok, done = pcall(Response.parse, parser, mem.slice(recv_buf, 0, n))
        if not ok then
            if (done :: any) == "body too large" and parser.status and parser.status ~= 101 then
                return {
                    status_code = parser.status,
                    reason = parser.reason or "",
                    headers = parser.headers,
                },
                    nil
            end
            error(done)
        end
        if done == true then
            break
        end
    end
    local status = parser.status
    if not status then
        error("connection closed", 0)
    end
    return {
        status_code = status,
        reason = parser.reason or "",
        headers = parser.headers,
    },
        parser.spill
end

local function emit(peer: Peer, scope: string, err: string)
    local on_error = peer.on_error
    if not on_error then
        return
    end
    pcall(on_error, peer.socket, scope, err)
end

local function finish(peer: Peer)
    if peer.stage == "closed" then
        return
    end
    peer.stage = "closed"
    if peer.close_timer then
        pcall(task.cancel, peer.close_timer)
        peer.close_timer = nil
    end
    peer.conn:close()
    local on_close = peer.on_close
    if on_close then
        pcall(on_close, peer.socket, peer.close_code)
    end
    local waiting = peer.read_thread
    peer.read_thread = nil
    if waiting then
        task.spawn(waiting)
    end
end

local function pump(peer: Peer)
    while peer.queue_head <= peer.queue_tail do
        local item = peer.queue[peer.queue_head]
        peer.queue[peer.queue_head] = nil :: any
        peer.queue_head += 1
        local payload = item.payload
        local plen = if type(payload) == "string"
            then #payload
            elseif type(payload) == "buffer" then buffer.len(payload)
            else payload.len
        local wrote, err = pcall(writeFrame, peer.conn, item.opcode, payload, plen, peer.mask_out)
        if not wrote then
            peer.sending = false
            if peer.stage ~= "closed" then
                emit(peer, "send", tostring(err))
                if peer.stage == "active" then
                    peer.close_code = 1006
                end
                finish(peer)
            end
            return
        end
        if item.close then
            peer.close_written = true
            peer.sending = false
            if peer.remote_closed or peer.failed then
                finish(peer)
            else
                peer.close_timer = task.delay(3, function()
                    peer.close_timer = nil
                    if peer.stage ~= "closed" then
                        finish(peer)
                    end
                end)
            end
            return
        end
    end
    peer.queue_head, peer.queue_tail = 1, 0
    peer.sending = false
end

local function enqueue(peer: Peer, item: Outgoing)
    if peer.close_written or peer.stage == "closed" then
        return
    end
    peer.queue_tail += 1
    peer.queue[peer.queue_tail] = item
    if peer.sending then
        return
    end
    peer.sending = true
    task.spawn(pump, peer)
end

local function sendMessage(peer: Peer, message: Message)
    if peer.stage ~= "active" then
        error("closed", 0)
    end
    local payload: Message
    local opcode: number
    local plen: number
    if type(message) == "string" then
        payload, plen, opcode = message, #message, OP_TEXT
    elseif type(message) == "buffer" then
        plen = buffer.len(message)
        local copy = buffer.create(plen)
        if plen > 0 then
            buffer.copy(copy, 0, message, 0, plen)
        end
        payload, opcode = copy, OP_BIN
    elseif typeof(message) == "BufferArray" then
        payload, plen, opcode = message, message.len, OP_BIN
    else
        error("message must be a string, buffer, or BufferArray", 0)
    end
    if plen > peer.max_message then
        error("message too large", 0)
    end
    enqueue(peer, {
        opcode = opcode,
        payload = payload,
        close = false,
    })
end

local closeCodeSpec = spec.union(spec.minInteger(0), spec.maxInteger(65535))
local reservedCloseSpec = spec.oneOf(1005, 1006, 1015)
local function sendClose(peer: Peer, close_code: number?)
    if peer.stage ~= "active" then
        return
    end
    local chosen = if not close_code then 1000 else close_code
    if not closeCodeSpec(chosen) then
        error("invalid close code, cannot be used", 0)
    end
    if reservedCloseSpec(chosen) then
        error("invalid close code, cannot be used", 0)
    end
    peer.stage = "closing"
    peer.close_code = chosen
    peer.close_queued = true
    enqueue(peer, {
        opcode = OP_CLOSE,
        payload = closePayload(chosen),
        close = true,
    })
end

local function failProtocol(peer: Peer, scope: string, name: string, close_code: number)
    if peer.failed or peer.stage == "closed" then
        return
    end
    peer.failed = true
    peer.close_code = close_code
    emit(peer, scope, name)
    if peer.close_written then
        finish(peer)
        return
    end
    if not peer.close_queued then
        peer.stage = "closing"
        peer.close_queued = true
        peer.remote_closed = true
        enqueue(peer, {
            opcode = OP_CLOSE,
            payload = closePayload(close_code),
            close = true,
        })
    end
end

local function deliver(peer: Peer, op: number, payload: buffer | BufferArray, len: number)
    if peer.stage ~= "active" or not peer.on_message then
        return
    end
    if typeof(payload) == "BufferArray" then
        pcall(peer.on_message, peer.socket, payload)
    elseif op == OP_TEXT then
        pcall(peer.on_message, peer.socket, buffer.readstring(payload, 0, len))
    elseif buffer.len(payload) == len then
        pcall(peer.on_message, peer.socket, payload)
    else
        pcall(peer.on_message, peer.socket, mem.slice(payload, 0, len))
    end
end

local function appendToArray(peer: Peer, dest: BufferArray, piece: (buffer | BufferArray)?, piece_len: number): boolean
    if not piece or piece_len == 0 then
        return true
    end
    if type(piece) == "buffer" then
        local _, err = dest:append(piece, 0, piece_len)
        if err then
            failProtocol(peer, "protocol", err, 1009)
            return false
        end
        return true
    end
    local scratch = buffer.create(math.min(STREAM_CHUNK, piece_len))
    local off = 0
    while off < piece_len do
        local got, err = piece:readPositional(off, scratch, 0, math.min(STREAM_CHUNK, piece_len - off))
        if err or got == 0 then
            failProtocol(peer, "protocol", err or "message too large", 1009)
            return false
        end
        local _, aerr = dest:append(scratch, 0, got)
        if aerr then
            failProtocol(peer, "protocol", aerr, 1009)
            return false
        end
        off += got
    end
    return true
end

local function appendFragment(peer: Peer, reader: Reader, piece: (buffer | BufferArray)?, piece_len: number): boolean
    local have = reader.message_size
    local need = have + piece_len
    local prev = reader.message
    if have == 0 and typeof(piece) == "BufferArray" then
        reader.message, reader.message_size = piece, piece_len
        return true
    end
    if typeof(prev) == "BufferArray" or typeof(piece) == "BufferArray" or need > mem.MAX_SIZE then
        local dest: BufferArray
        if typeof(prev) == "BufferArray" then
            dest = prev
        else
            dest = io.createBufferArray({ limit = peer.max_message })
            if prev and have > 0 then
                local _, err = dest:append(prev, 0, have)
                if err then
                    failProtocol(peer, "protocol", err, 1009)
                    return false
                end
            end
            reader.message = dest
        end
        if not appendToArray(peer, dest, piece, piece_len) then
            return false
        end
        reader.message_size = need
        return true
    end

    local dest: buffer
    if prev and buffer.len(prev) >= need then
        dest = prev
    else
        local cap = if prev then buffer.len(prev) else math.max(need, 64)
        while cap < need do
            cap *= 2
        end
        if cap > peer.max_message then
            cap = peer.max_message
        end
        if cap > mem.MAX_SIZE then
            cap = mem.MAX_SIZE
        end
        local grown = buffer.create(cap)
        if prev and have > 0 then
            buffer.copy(grown, 0, prev, 0, have)
        end
        reader.message = grown
        dest = grown
    end
    if type(piece) == "buffer" and piece_len > 0 then
        buffer.copy(dest, have, piece, 0, piece_len)
    end
    reader.message_size = need
    return true
end

local function onFrame(peer: Peer, reader: Reader): boolean
    local piece, piece_len, opcode = reader.payload, reader.payload_size, reader.opcode
    reader.payload = nil
    reader.phase = "header"
    reader.filled = 0

    if opcode >= 8 then
        if opcode == OP_PING then
            if peer.stage == "active" or peer.stage == "closing" then
                enqueue(peer, {
                    opcode = OP_PONG,
                    payload = piece or EMPTY_BUFFER,
                    close = false,
                })
            end
        elseif opcode == OP_CLOSE then
            if piece_len == 1 then
                failProtocol(peer, "protocol", "InvalidClose", 1002)
                return false
            end
            local remote_code = 1000
            if piece_len >= 2 and type(piece) == "buffer" then
                remote_code = buffer.readu8(piece, 0) * 256 + buffer.readu8(piece, 1)
            end
            peer.close_code = remote_code
            peer.remote_closed = true
            if peer.close_written then
                finish(peer)
            elseif not peer.close_queued then
                peer.stage = "closing"
                peer.close_queued = true
                enqueue(peer, {
                    opcode = OP_CLOSE,
                    payload = closePayload(remote_code),
                    close = true,
                })
            end
        elseif opcode ~= OP_PONG then
            failProtocol(peer, "protocol", "InvalidOpcode", 1002)
        end
        return not peer.failed
    end

    local msg_op, data_op = reader.message_opcode, opcode
    if opcode == OP_CONT then
        if not msg_op then
            failProtocol(peer, "protocol", "UnexpectedContinuation", 1002)
            return false
        end
        data_op = msg_op
    elseif opcode == OP_TEXT or opcode == OP_BIN then
        if msg_op then
            failProtocol(peer, "protocol", "FragmentInProgress", 1002)
            return false
        end
    else
        failProtocol(peer, "protocol", "InvalidOpcode", 1002)
        return false
    end

    if reader.message_size + piece_len > peer.max_message then
        failProtocol(peer, "protocol", "message too large", 1009)
        return false
    end

    if reader.is_final and not msg_op then
        deliver(peer, data_op, piece or EMPTY_BUFFER, piece_len)
        return not peer.failed
    end

    if not msg_op then
        reader.message_opcode = data_op
    end
    if not appendFragment(peer, reader, piece, piece_len) then
        return false
    end
    if reader.is_final then
        local payload = reader.message or EMPTY_BUFFER
        local total = reader.message_size
        reader.message_opcode, reader.message_size, reader.message = nil, 0, nil
        deliver(peer, data_op, payload, total)
    end
    return not peer.failed
end

local function beginPayload(peer: Peer, reader: Reader, size: number): boolean
    if reader.opcode < 8 and (size > peer.max_message or reader.message_size + size > peer.max_message) then
        failProtocol(peer, "protocol", "message too large", 1009)
        return false
    end
    reader.payload_size, reader.payload_offset = size, 0
    reader.payload = if size > mem.MAX_SIZE
        then io.createBufferArray({ limit = size })
        elseif size > 0 then buffer.create(size)
        else nil
    if reader.mask_in then
        reader.phase, reader.filled = "mask", 0
        return true
    end
    reader.phase = "payload"
    if size == 0 then
        return onFrame(peer, reader)
    end
    return true
end

local function onHeader(peer: Peer, reader: Reader): boolean
    reader.is_final = bit32.band(reader.header_byte, 0x80) ~= 0
    local reserved = bit32.band(reader.header_byte, 0x70)
    reader.opcode = bit32.band(reader.header_byte, 0x0F)
    local masked = bit32.band(reader.length_byte, 0x80) ~= 0
    local short_length = bit32.band(reader.length_byte, 0x7F)
    if reserved ~= 0 then
        failProtocol(peer, "protocol", "ReservedBits", 1002)
        return false
    end
    if reader.mask_in then
        if not masked then
            failProtocol(peer, "protocol", "UnmaskedMessage", 1002)
            return false
        end
    elseif masked then
        failProtocol(peer, "protocol", "MaskedMessage", 1002)
        return false
    end
    if reader.opcode >= 8 and (not reader.is_final or short_length > 125) then
        failProtocol(peer, "protocol", "InvalidControl", 1002)
        return false
    end
    if short_length < 126 then
        return beginPayload(peer, reader, short_length)
    end
    reader.extended_size = if short_length == 126 then 2 else 8
    reader.phase, reader.filled = "length", 0
    return true
end

local function consume(peer: Peer, reader: Reader, buf: buffer, count: number): boolean
    local i = 0
    while i < count do
        if peer.failed or peer.stage == "closed" then
            return false
        end
        if reader.phase == "header" then
            if reader.filled == 0 and count - i >= 2 then
                reader.header_byte, reader.length_byte = buffer.readu8(buf, i), buffer.readu8(buf, i + 1)
                i += 2
            else
                local take = math.min(2 - reader.filled, count - i)
                for j = 0, take - 1 do
                    local byte = buffer.readu8(buf, i + j)
                    if reader.filled + j == 0 then
                        reader.header_byte = byte
                    else
                        reader.length_byte = byte
                    end
                end
                reader.filled += take
                i += take
                if reader.filled < 2 then
                    return true
                end
                reader.filled = 0
            end
            if not onHeader(peer, reader) then
                return false
            end
        elseif reader.phase == "length" then
            local take = math.min(reader.extended_size - reader.filled, count - i)
            buffer.copy(reader.extended, reader.filled, buf, i, take)
            reader.filled += take
            i += take
            if reader.filled < reader.extended_size then
                return true
            end
            if reader.extended_size == 8 and buffer.readu8(reader.extended, 0) >= 128 then
                failProtocol(peer, "protocol", "message too large", 1009)
                return false
            end
            local size = 0
            for j = 0, reader.extended_size - 1 do
                size = size * 256 + buffer.readu8(reader.extended, j)
            end
            reader.filled = 0
            if not beginPayload(peer, reader, size) then
                return false
            end
        elseif reader.phase == "mask" then
            if reader.filled == 0 and count - i >= 4 then
                reader.mask_key = buffer.readu32(buf, i)
                i += 4
            else
                local take = math.min(4 - reader.filled, count - i)
                buffer.copy(reader.mask_buf, reader.filled, buf, i, take)
                reader.filled += take
                i += take
                if reader.filled < 4 then
                    return true
                end
                reader.filled = 0
                reader.mask_key = buffer.readu32(reader.mask_buf, 0)
            end
            reader.phase = "payload"
            if reader.payload_size == 0 and not onFrame(peer, reader) then
                return false
            end
        else
            local take = math.min(reader.payload_size - reader.payload_offset, count - i)
            if take > 0 then
                local dest = reader.payload
                if type(dest) == "buffer" then
                    if reader.mask_in then
                        maskCopy(dest, reader.payload_offset, buf, i, take, reader.mask_key, reader.payload_offset)
                    else
                        buffer.copy(dest, reader.payload_offset, buf, i, take)
                    end
                elseif dest then
                    local src_buf, src_off = buf, i
                    if reader.mask_in then
                        src_buf, src_off = buffer.create(take), 0
                        maskCopy(src_buf, 0, buf, i, take, reader.mask_key, reader.payload_offset)
                    end
                    local _, err = dest:append(src_buf, src_off, take)
                    if err then
                        failProtocol(peer, "protocol", err, 1009)
                        return false
                    end
                end
                reader.payload_offset += take
                i += take
            end
            if reader.payload_offset < reader.payload_size then
                return true
            end
            if not onFrame(peer, reader) then
                return false
            end
        end
    end
    return true
end

local function readLoop(peer: Peer, reader: Reader, spill: buffer?)
    local ok, err = pcall(function()
        if spill and buffer.len(spill) > 0 then
            if not consume(peer, reader, spill, buffer.len(spill)) then
                return
            end
        end
        local buf = buffer.create(RECV_CHUNK)
        while peer.stage == "active" or (peer.stage == "closing" and not peer.failed) do
            local n = peer.conn:read(buf, 0, RECV_CHUNK)
            if n == 0 then
                if peer.stage == "active" then
                    peer.close_code = 1006
                end
                break
            end
            if not consume(peer, reader, buf, n) then
                return
            end
        end
    end)
    if not ok and peer.stage ~= "closed" and not peer.failed then
        if peer.stage == "active" then
            emit(peer, "receive", tostring(err))
            peer.close_code = 1006
        end
    end
    if not peer.failed then
        finish(peer)
    end
    if peer.stage ~= "closed" then
        peer.read_thread = coroutine.running()
        coroutine.yield()
    end
end

local function bindSocket(peer: Peer): Socket
    local socket = {} :: Socket

    function socket.send(_: Socket, message: Message)
        sendMessage(peer, message)
    end

    function socket.close(_: Socket, close_code: number?)
        sendClose(peer, close_code)
    end

    function socket.isConnected(_: Socket): boolean
        return peer.stage == "active" or peer.stage == "closing"
    end

    return socket
end

local function createReader(mask_in: boolean): Reader
    return {
        mask_in = mask_in,
        phase = "header",
        filled = 0,
        mask_key = 0,
        mask_buf = buffer.create(4),
        header_byte = 0,
        length_byte = 0,
        extended_size = 0,
        extended = buffer.create(8),
        opcode = 0,
        is_final = true,
        payload_size = 0,
        payload_offset = 0,
        payload = nil,
        message_opcode = nil,
        message_size = 0,
        message = nil,
    }
end

local function createPeer(conn: session.Session, opts: PeerOpts): (Peer, Reader)
    local peer: Peer = {
        conn = conn,
        socket = {} :: Socket,
        mask_out = opts.mask_out,
        max_message = opts.max_message,
        on_message = opts.on_message,
        on_close = opts.on_close,
        on_error = opts.on_error,
        stage = "opening",
        close_code = 1006,
        failed = false,
        remote_closed = false,
        close_queued = false,
        close_written = false,
        close_timer = nil,
        read_thread = nil,
        sending = false,
        queue = {},
        queue_head = 1,
        queue_tail = 0,
    }
    peer.socket = bindSocket(peer)
    return peer, createReader(opts.mask_in)
end

local websocket = {}

local schemeSpec = spec.oneOf("ws", "wss")
local certBundleSpec = spec.object("CryptoTlsCertBundle")
function websocket.connect(url: string, options: ConnectOptions?): Socket
    if options and not spec.table(options) then
        error("expected options to be a table", 0)
    end
    local opts: ConnectOptions = options or {}

    local on_accept = optionalFunction(opts, "accept")
    local on_message = optionalFunction(opts, "message")
    local on_close = optionalFunction(opts, "close")
    local on_error = optionalFunction(opts, "error")
    local timeout_seconds = timeoutSeconds(opts)
    local max_message = messageLimit(opts)

    local parsed = session.parseUrl(url)
    if not schemeSpec(parsed.scheme) then
        error("unsupported URI scheme", 0)
    end

    local extra, host_handled, user_agent_handled = head.lines(opts.headers, BLOCKED)
    local protocols = protocolHeader(opts.protocols)

    local force_tls = false
    local sni = parsed.host
    local ca: TlsCertBundle? = nil
    if opts.tls then
        if not spec.table(opts.tls) then
            error("expected field 'tls' to be a table", 0)
        end
        force_tls = true
        if opts.tls.host then
            if not spec.string(opts.tls.host) then
                error("expected field 'tls.host' to be a string", 0)
            end
            sni = opts.tls.host
        end
        if opts.tls.ca then
            if not certBundleSpec(opts.tls.ca) then
                error("expected field 'tls.ca' to be a CertBundle", 0)
            end
            ca = opts.tls.ca
        end
    end

    local raw_key = buffer.create(16)
    local key_buf = buffer.create(serde.base64.calcSize(16))

    crypto.random.fill(raw_key, 0, 16)

    local wrote = serde.base64.encode(key_buf, 0, raw_key, 0)

    local key = buffer.readstring(key_buf, 0, wrote)

    local expect_accept = acceptValue(key)
    local req_head = upgradeHead(parsed, key, extra, host_handled, user_agent_handled, protocols)

    local tls_arg: session.TlsOptions? = if parsed.tls or force_tls then { host = sni, ca = ca } else nil
    local conn = session.open(parsed, timeout_seconds, tls_arg)
    local peer, reader = createPeer(conn, {
        mask_out = true,
        mask_in = false,
        max_message = max_message,
        on_message = on_message :: any,
        on_close = on_close :: any,
        on_error = on_error :: any,
    })
    local socket = peer.socket

    local ok, upgrade = pcall(function(): { info: Handshake, spill: buffer? }
        conn:write(req_head)
        local info, spill = readUpgrade(conn)
        return {
            info = info,
            spill = spill,
        }
    end)
    if not ok then
        conn:close()
        if conn:timedOut() then
            error("timed out", 0)
        end
        error(upgrade, 0)
    end
    local info = upgrade.info

    local accepted = true
    if on_accept then
        local accept_ok, accept_result = pcall(on_accept, socket, info)
        if not accept_ok then
            conn:close()
            error("upgrade failed", 0)
        end
        accepted = accept_result == true
    end
    if conn:timedOut() then
        conn:close()
        error("timed out", 0)
    end
    if not accepted then
        conn:close()
        error("upgrade rejected", 0)
    end
    if info.status_code ~= 101 or info.headers["sec-websocket-accept"] ~= expect_accept then
        conn:close()
        error("upgrade failed", 0)
    end

    conn:releaseDeadline()
    peer.stage = "active"
    task.defer(readLoop, peer, reader, upgrade.spill)
    return socket
end

local function hasToken(value: string?, token: string): boolean
    if not value then
        return false
    end
    local lower = string.lower(value)
    if lower == token then
        return true
    end
    local len, i = #lower, 0
    while i < len do
        local comma = mem.findScalarPos(lower, i, 44) -- ','
        local s, e = i + 1, if comma then comma else len
        while s <= e and (string.byte(lower, s) == 32 or string.byte(lower, s) == 9) do -- ' ', '\t'
            s += 1
        end
        while e >= s and (string.byte(lower, e) == 32 or string.byte(lower, e) == 9) do -- ' ', '\t'
            e -= 1
        end
        if e - s + 1 == #token and mem.eqlSlice(lower, s - 1, token, 0, #token) then
            return true
        end
        if not comma then
            return false
        end
        i = comma + 1
    end
    return false
end

function websocket.handles(method: string, headers: { [string]: string }): boolean
    if method ~= "GET" then
        return false
    end
    if not hasToken(headers.connection, "upgrade") then
        return false
    end
    local upgrade = headers.upgrade
    if not upgrade or string.lower(upgrade) ~= "websocket" then
        return false
    end
    return true
end

local function rejectHttp(
    conn: session.Session,
    status: number,
    reason: string,
    body: string,
    extra: { [string]: string }?
)
    local headers: { [string]: string } = {
        ["Connection"] = "close",
        ["Content-Type"] = "text/plain",
    }
    if extra then
        for name, value in extra do
            headers[name] = value
        end
    end
    pcall(
        conn.write,
        conn,
        Response.from({
            status = status,
            reason = reason,
            headers = headers,
            body = body,
        })
    )
end

local keySpec = spec.intersection(spec.string, spec.minLength(24), spec.maxLength(24))
local protocolSpec = spec.intersection(spec.string, spec.minLength(1))
function websocket.accept(conn: session.Session, incoming: UpgradeRequest, spill: buffer?, handlers: ServerHandlers)
    local headers = incoming.headers
    local version = headers["sec-websocket-version"]
    if not version or string.sub(version, 1, 2) ~= "13" then
        rejectHttp(conn, 426, "Upgrade Required", "Unsupported WebSocket version. Use 13.", {
            ["Sec-WebSocket-Version"] = "13",
        })
        return
    end
    local key = headers["sec-websocket-key"]
    if not keySpec(key) then
        rejectHttp(conn, 400, "Bad Request", "Invalid WebSocket key.")
        return
    end

    local upgrade = handlers.upgrade
    if upgrade then
        local ok, result = pcall(upgrade, incoming)
        if not ok or not spec.boolean(result) then
            rejectHttp(conn, 500, "Internal Server Error", "An error occurred on the server")
            return
        end
        if result ~= true then
            rejectHttp(conn, 403, "Forbidden", "WebSocket upgrade rejected")
            return
        end
    end

    local protocol = headers["sec-websocket-protocol"]
    local reply_headers: { [string]: string } = {
        ["Upgrade"] = "websocket",
        ["Connection"] = "Upgrade",
        ["Sec-WebSocket-Accept"] = acceptValue(key),
    }
    if protocolSpec(protocol) then
        reply_headers["Sec-WebSocket-Protocol"] = protocol
    end
    local peer, reader = createPeer(conn, {
        mask_out = false,
        mask_in = true,
        max_message = MAX_MESSAGE,
        on_message = handlers.message,
        on_close = handlers.close,
        on_error = nil,
    })
    local wrote = pcall(
        conn.write,
        conn,
        Response.from({
            status = 101,
            reason = "Switching Protocols",
            headers = reply_headers,
        })
    )
    if not wrote then
        conn:close()
        return
    end
    peer.stage = "active"
    local open = handlers.open
    if open then
        open(peer.socket)
    end
    readLoop(peer, reader, spill)
end

return websocket
