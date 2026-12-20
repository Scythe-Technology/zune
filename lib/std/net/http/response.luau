--!strict
--!optimize 2
--!native

local mem = zune.mem
local ascii = zune.ascii

local parse = require("./parse")

export type Response = {
    headers: { [string]: string }?,
    status: number?,
    reason: string?,
    body: (buffer | string | BufferArray)?,
}

export type ParserLimits = {
    body: number?,
    headers: number?,
    header_bytes: number?,
}

type BodyMode = "none" | "length" | "chunked"

type ParserState = {
    leftover: buffer?,
    headers_count: number,
    body_mode: BodyMode?,
    content_length: number?,
    body_got: number,

    chunk_remain: number?,
    chunk_len: number,
    chunk_buf: buffer?,
    chunk_large: BufferArray?,
}

export type Parser = {
    pos: number,
    size: number,
    stage: "status" | "headers" | "body" | "done",
    protocol: ("HTTP/1.0" | "HTTP/1.1")?,
    status: number?,
    reason: string?,
    headers: { [string]: string },
    body: (buffer | BufferArray)?,

    spill: buffer?,
    max_body_size: number,
    max_header_size: number,
    max_headers: number,
    state: ParserState,
}

local DEFAULT_BODY = 1048576
local DEFAULT_HEADERS = 128
local DEFAULT_HEADER_BYTES = 16384

local HTTP = parse.HTTP
local V1P0 = parse.V1P0
local V1P1 = parse.V1P1

local function parseStatus(self: Parser, buf: buffer): boolean
    if self.size < 12 then
        return parse.needMore(self, buf, 0)
    end
    local line_end = parse.crlf(buf, 0, self.size)
    if not line_end then
        if self.size > 64 then
            error("status line too large", 0)
        end
        return parse.needMore(self, buf, 0)
    end
    if line_end < 12 then
        error("invalid status code", 0)
    end

    if buffer.readu32(buf, 0) ~= HTTP then
        error("unknown protocol", 0)
    end
    local version = buffer.readu32(buf, 4)
    if version == V1P1 then
        self.protocol = "HTTP/1.1"
    elseif version == V1P0 then
        self.protocol = "HTTP/1.0"
    else
        error("unsupported protocol", 0)
    end
    if buffer.readu8(buf, 8) ~= 0x20 then -- ' '
        error("invalid status code", 0)
    end

    local code = 0
    for i = 0, 2 do
        local byte = buffer.readu8(buf, 9 + i)
        if byte < 0x30 or byte > 0x39 then -- '0', '9'
            error("invalid status code", 0)
        end
        code = code * 10 + (byte - 0x30)
    end
    if code < 100 or code > 599 then
        error("invalid status code", 0)
    end
    self.status = code

    local after = buffer.readu8(buf, 12)
    if after == 0x20 and line_end >= 13 then -- ' '
        self.reason = if line_end > 13 then buffer.readstring(buf, 13, line_end - 13) else nil
    elseif after == 0x0D and line_end == 12 then -- '\r'
        self.reason = nil
    else
        error("invalid status code", 0)
    end
    self.pos = line_end + 2
    return false
end

local response = {}

local DIGIT_SCRATCH = buffer.create(24)

local function writeUint(buf: buffer, pos: number, n: number): number
    if n < 10 then
        buffer.writeu8(buf, pos, 0x30 + n)
        return pos + 1
    end
    if n < 100 then
        local q = n // 10
        buffer.writeu8(buf, pos, 0x30 + q)
        buffer.writeu8(buf, pos + 1, 0x30 + (n - q * 10))
        return pos + 2
    end
    if n < 1000 then
        local q1 = n // 100
        local rem = n - q1 * 100
        local q2 = rem // 10
        buffer.writeu8(buf, pos, 0x30 + q1)
        buffer.writeu8(buf, pos + 1, 0x30 + q2)
        buffer.writeu8(buf, pos + 2, 0x30 + (rem - q2 * 10))
        return pos + 3
    end
    local count, value = 0, n
    while value > 0 do
        local q = value // 10
        buffer.writeu8(DIGIT_SCRATCH, count, 0x30 + (value - q * 10))
        count += 1
        value = q
    end
    for i = count - 1, 0, -1 do
        buffer.writeu8(buf, pos, buffer.readu8(DIGIT_SCRATCH, i))
        pos += 1
    end
    return pos
end

local function ensureCap(buf: buffer, need: number, used: number): buffer
    local cap = buffer.len(buf)
    if cap >= need then
        return buf
    end
    while cap < need do
        cap *= 2
    end
    local grown = buffer.create(cap)
    if used > 0 then
        buffer.copy(grown, 0, buf, 0, used)
    end
    return grown
end

function response.writeText(buf: buffer, text: string): (buffer, number)
    local body_len = #text
    buf = ensureCap(buf, 48 + body_len, 0)
    buffer.writestring(buf, 0, "HTTP/1.1 200\r\nContent-Length: ", 30)
    local pos = writeUint(buf, 30, body_len)
    buffer.writeu32(buf, pos, 0x0A0D0A0D) -- "\r\n\r\n"
    pos += 4
    if body_len > 0 then
        buffer.writestring(buf, pos, text, body_len)
        pos += body_len
    end
    return buf, pos
end

function response.writeHead(buf: buffer, info: Response, body_len: number): (buffer, number)
    local status, reason, headers = info.status or 200, info.reason, info.headers

    local pos = 0
    if status == 200 and not reason then
        buf = ensureCap(buf, 64, 0)
        buffer.writestring(buf, 0, "HTTP/1.1 200\r\n", 14)
        pos = 14
    elseif status == 200 and reason == "OK" then
        buf = ensureCap(buf, 64, 0)
        buffer.writestring(buf, 0, "HTTP/1.1 200 OK\r\n", 17)
        pos = 17
    else
        local reason_len = if reason then #reason + 1 else 0
        buf = ensureCap(buf, 16 + reason_len, 0)
        buffer.writestring(buf, 0, "HTTP/1.1 ", 9)
        pos = writeUint(buf, 9, status)
        if reason then
            buffer.writeu8(buf, pos, 0x20) -- ' '
            pos += 1
            local rlen = #reason
            buffer.writestring(buf, pos, reason, rlen)
            pos += rlen
        end
        buffer.writeu16(buf, pos, 0x0A0D) -- "\r\n"
        pos += 2
    end

    if headers then
        for key, value in headers do
            if body_len >= 0 and ascii.eqlIgnoreCase(key, "content-length") then
                continue
            end
            local klen, vlen = #key, #value
            buf = ensureCap(buf, pos + klen + vlen + 4, pos)
            buffer.writestring(buf, pos, key, klen)
            pos += klen
            buffer.writeu16(buf, pos, 0x203A) -- ": "
            pos += 2
            buffer.writestring(buf, pos, value, vlen)
            pos += vlen
            buffer.writeu16(buf, pos, 0x0A0D) -- "\r\n"
            pos += 2
        end
    end

    if body_len >= 0 then
        buf = ensureCap(buf, pos + 40, pos)
        buffer.writestring(buf, pos, "Content-Length: ", 16)
        pos = writeUint(buf, pos + 16, body_len)
        buffer.writeu32(buf, pos, 0x0A0D0A0D) -- "\r\n\r\n"
        pos += 4
    else
        buf = ensureCap(buf, pos + 2, pos)
        buffer.writeu16(buf, pos, 0x0A0D) -- "\r\n"
        pos += 2
    end

    return buf, pos
end

function response.writeInto(buf: buffer, info: Response): (buffer, number)
    local body = info.body
    local body_len = if type(body) == "buffer" then buffer.len(body) elseif type(body) == "string" then #body else -1

    local pos: number
    buf, pos = response.writeHead(buf, info, body_len)
    if body_len > 0 then
        buf = ensureCap(buf, pos + body_len, pos)
        if type(body) == "buffer" then
            buffer.copy(buf, pos, body, 0, body_len)
        elseif type(body) == "string" then
            buffer.writestring(buf, pos, body, body_len)
        end
        pos += body_len
    end
    return buf, pos
end

local scratch_out = buffer.create(1024)

function response.from(info: Response): string
    local buf, len = response.writeInto(scratch_out, info)
    scratch_out = buf
    return buffer.readstring(buf, 0, len)
end

function response.newParser(limits: ParserLimits?): Parser
    local opts: ParserLimits = limits or {}
    local body, headers, header_bytes = opts.body, opts.headers, opts.header_bytes
    return {
        pos = 0,
        size = 0,
        stage = "status",
        protocol = nil,
        status = nil,
        reason = nil,
        headers = {},
        body = nil,
        spill = nil,
        max_body_size = if not body then DEFAULT_BODY else body,
        max_header_size = if not header_bytes then DEFAULT_HEADER_BYTES else header_bytes,
        max_headers = if not headers then DEFAULT_HEADERS else headers,
        state = {
            leftover = nil,
            headers_count = 0,
            body_mode = nil,
            content_length = nil,
            body_got = 0,
            chunk_remain = nil,
            chunk_len = 0,
            chunk_buf = nil,
            chunk_large = nil,
        },
    }
end

function response.parse(self: Parser, incoming: buffer): boolean
    if self.stage == "done" then
        return true
    end
    if buffer.len(incoming) == 0 then
        return false
    end
    local buf = parse.withLeftover(self, incoming)
    self.pos = 0
    self.size = buffer.len(buf)
    if self.stage == "status" then
        if parseStatus(self, buf) then
            return false
        end
        self.stage = "headers"
    end
    if self.stage == "headers" then
        if parse.headers(self, buf, true) then
            return false
        end
    end
    if self.stage == "body" then
        if parse.body(self, buf) then
            return false
        end
    end
    if self.stage == "done" then
        if self.pos < self.size then
            self.spill = mem.slice(buf, self.pos, self.size - self.pos)
        end
        return true
    end
    return false
end

return response
