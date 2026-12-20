--!strict
--!optimize 2
--!native

local io = zune.io
local net = zune.net
local mem = zune.mem

local spec = require("@zune/spec")

local head = require("./head")
local session = require("./session")
local Response = require("./response")

local RECV_CHUNK = 8192
local STREAM_CHUNK = 65536
local DEFAULT_BODY_BYTES = 1048576 -- 1 MiB
local DEFAULT_HEADERS = 128
local DEFAULT_HEADER_BYTES = 16384

local BLOCKED: { [string]: string } = {
    ["content-length"] = "content-length cannot be set",
}

export type RequestBody = string | buffer | BufferArray

export type RequestOptions = {
    method: string?,
    headers: { [string]: string }?,
    body: RequestBody?,
    timeout: number?,
    max_body_size: number?,
    max_header_size: number?,
    max_headers: number?,
    tls: {
        host: string?,
        ca: TlsCertBundle?,
    }?,
}

export type Response = {
    ok: boolean,
    code: number,
    reason: string,
    headers: { [string]: string },
    body: (buffer | BufferArray)?,
}

type ParsedUrl = session.ParsedUrl

local function buildHead(method: string, url: ParsedUrl, headers: { [string]: string }?, body: RequestBody?): string
    if not headers then
        local host = head.host(url.host)
        if not body then
            return `{method} {url.target} HTTP/1.1\r\nHost: {host}\r\nConnection: close\r\nUser-Agent: {session.user_agent}\r\n\r\n`
        end
        return `{method} {url.target} HTTP/1.1\r\nHost: {host}\r\nConnection: close\r\nUser-Agent: {session.user_agent}\r\nContent-Length: {head.bytes(
            body
        )}\r\n\r\n`
    end

    local lines, saw_host, saw_agent = head.lines(headers, BLOCKED)
    local out: { string } = { `{method} {url.target} HTTP/1.1` }
    if not saw_host then
        table.insert(out, `Host: {head.host(url.host)}`)
    end
    for _, line in lines do
        table.insert(out, line)
    end
    table.insert(out, "Connection: close")
    if not saw_agent then
        table.insert(out, `User-Agent: {session.user_agent}`)
    end
    if body then
        table.insert(out, `Content-Length: {head.bytes(body)}`)
    end
    table.insert(out, "\r\n")
    return table.concat(out, "\r\n")
end

local function buildResponse(parser: Response.Parser): Response
    local status = parser.status
    if not status then
        error("connection closed", 0)
    end
    return {
        ok = status >= 200 and status < 300,
        code = status,
        reason = parser.reason or "",
        headers = parser.headers,
        body = parser.body,
    }
end

local function readBody(
    conn: session.Session,
    init_buf: buffer,
    init_off: number,
    init_len: number,
    total: number
): buffer | BufferArray
    if total <= mem.MAX_SIZE then
        local dest = buffer.create(total)
        if init_len > 0 then
            buffer.copy(dest, 0, init_buf, init_off, init_len)
        end
        local got = init_len
        while got < total do
            local n = conn:read(dest, got, total - got)
            if n == 0 then
                error("connection closed", 0)
            end
            got += n
        end
        return dest
    end
    local dest = io.createBufferArray({ limit = total })
    if init_len > 0 then
        local _, err = dest:append(init_buf, init_off, init_len)
        if err then
            error(err, 0)
        end
    end
    local scratch = buffer.create(STREAM_CHUNK)
    local got = init_len
    while got < total do
        local n = conn:read(scratch, 0, math.min(STREAM_CHUNK, total - got))
        if n == 0 then
            error("connection closed", 0)
        end
        local _, err = dest:append(scratch, 0, n)
        if err then
            error(err, 0)
        end
        got += n
    end
    return dest
end

local function hasNoBody(method: string, status: number): boolean
    return method == "HEAD" or (status >= 100 and status < 200) or status == 204 or status == 304
end

local function runRequest(
    conn: session.Session,
    method: string,
    text: string,
    body: RequestBody?,
    limits: Response.ParserLimits?
): Response
    if not body then
        conn:writeSlice(text, 0, #text)
    elseif typeof(body) == "BufferArray" then
        conn:writeSlice(text, 0, #text)
        local total = body.len
        if total > 0 then
            local chunk = buffer.create(math.min(STREAM_CHUNK, total))
            local offset = 0
            while offset < total do
                local got, err = body:readPositional(offset, chunk, 0, math.min(STREAM_CHUNK, total - offset))
                if err or got == 0 then
                    error(err or "short read", 0)
                end
                conn:writeSlice(chunk, 0, got)
                offset += got
            end
        end
    else
        local blen = if type(body) == "buffer" then buffer.len(body) else #body
        if blen <= 16384 then
            local joined = head.join(text, body)
            conn:writeSlice(joined, 0, buffer.len(joined))
        else
            conn:writeSlice(text, 0, #text)
            conn:writeSlice(body, 0, blen)
        end
    end

    local max_body = if limits and limits.body then limits.body else DEFAULT_BODY_BYTES
    local max_headers = if limits and limits.headers then limits.headers else DEFAULT_HEADERS
    local max_header_bytes = if limits and limits.header_bytes then limits.header_bytes else DEFAULT_HEADER_BYTES

    local recv_buf = buffer.create(RECV_CHUNK)
    local parser: Response.Parser? = nil
    while true do
        local n = conn:read(recv_buf, 0, RECV_CHUNK)
        if n == 0 then
            error("connection closed", 0)
        end
        if not parser then
            local next_pos, status_or_err, reason, headers, content_len, chunked =
                net.http.parseResponseHead(recv_buf, 0, n, max_headers, max_header_bytes)
            if next_pos and content_len and headers then
                local status = status_or_err :: number
                if hasNoBody(method, status) then
                    return {
                        ok = status >= 200 and status < 300,
                        code = status,
                        reason = reason or "",
                        headers = headers,
                        body = nil,
                    }
                end
                if content_len > max_body then
                    error("body too large", 0)
                end
                if not chunked then
                    local res_body: (buffer | BufferArray)? = nil
                    if content_len > 0 then
                        local avail = n - next_pos
                        if avail >= content_len then
                            local b = buffer.create(content_len)
                            buffer.copy(b, 0, recv_buf, next_pos, content_len)
                            res_body = b
                        else
                            res_body = readBody(conn, recv_buf, next_pos, avail, content_len)
                        end
                    end
                    return {
                        ok = status >= 200 and status < 300,
                        code = status,
                        reason = reason or "",
                        headers = headers,
                        body = res_body,
                    }
                end
            elseif status_or_err then
                error(status_or_err, 0)
            end
        end
        local p = parser or Response.newParser(limits)
        parser = p
        if Response.parse(p, mem.slice(recv_buf, 0, n)) then
            return buildResponse(p)
        end
    end
end

local nonNegativeSpec = spec.strict(spec.minNumber(0))
local function realNumber(value: number?): number?
    if not value then
        return nil
    end
    if not nonNegativeSpec(value) then
        error("invalid number", 0)
    end
    return math.floor(value)
end

local client = {}

local schemeSpec = spec.oneOf("http", "https")
local methodSpec = spec.oneOf("GET", "HEAD", "POST", "PUT", "DELETE", "CONNECT", "OPTIONS", "TRACE", "PATCH")
local bodySpec = spec.union(spec.string, spec.buffer, spec.object("BufferArray"))
local certBundleSpec = spec.object("CryptoTlsCertBundle")
function client.request(url: string, options: RequestOptions?): Response
    local parsed = session.parseUrl(url)
    if not schemeSpec(parsed.scheme) then
        error("unsupported URI scheme", 0)
    end
    if options and not spec.table(options) then
        error("expected options to be a table", 0)
    end

    local method = "GET"
    local headers: { [string]: string }? = nil
    local body: RequestBody? = nil
    local timeout_seconds: number? = 30
    local limits: Response.ParserLimits? = nil
    local force_tls = false
    local sni = parsed.host
    local ca: TlsCertBundle? = nil

    if options then
        if options.method then
            if not methodSpec(options.method) then
                error("invalid request method", 0)
            end
            method = options.method
        end
        headers = options.headers
        if options.body then
            if not bodySpec(options.body) then
                error("body must be a string, buffer, or BufferArray", 0)
            end
            body = options.body
        end
        if options.timeout then
            if not nonNegativeSpec(options.timeout) then
                error("expected timeout to be a number", 0)
            end
            timeout_seconds = if options.timeout == 0 then nil else options.timeout
        end
        if options.max_body_size or options.max_header_size or options.max_headers then
            limits = {
                body = realNumber(options.max_body_size),
                header_bytes = realNumber(options.max_header_size),
                headers = realNumber(options.max_headers),
            }
        end
        if options.tls then
            if not spec.table(options.tls) then
                error("expected field 'tls' to be a table", 0)
            end
            force_tls = true
            if options.tls.host then
                if not spec.string(options.tls.host) then
                    error("expected field 'tls.host' to be a string", 0)
                end
                sni = options.tls.host
            end
            if options.tls.ca then
                if not certBundleSpec(options.tls.ca) then
                    error("expected field 'tls.ca' to be a CertBundle", 0)
                end
                ca = options.tls.ca
            end
        end
    end

    local text = buildHead(method, parsed, headers, body)
    local tls_arg: session.TlsOptions? = if parsed.tls or force_tls then { host = sni, ca = ca } else nil
    local conn = session.open(parsed, timeout_seconds, tls_arg)
    local ok, result = pcall(runRequest, conn, method, text, body, limits)
    local timed_out = conn:timedOut()
    conn:close()
    if not ok then
        if timed_out then
            error("timed out", 0)
        end
        error(result, 0)
    end
    return result
end

return client
