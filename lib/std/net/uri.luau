--!strict
--!optimize 2
--!native

local mem = zune.mem

local uri = {}

export type Uri = {
    scheme: string,
    host: string?,
    port: number?,
    path: string,
    query: string?,
    fragment: string?,
}

local function parsePort(raw: string, start: number, stop: number): number
    if start > stop then
        error("URI missing host", 0)
    end
    local port = 0
    for i = start, stop do
        local byte = string.byte(raw, i)
        if byte < 0x30 or byte > 0x39 then -- '0', '9'
            error("URI missing host", 0)
        end
        port = port * 10 + (byte - 0x30)
        if port > 65535 then
            error(`invalid port ({string.sub(raw, start, stop)})`, 0)
        end
    end
    return port
end

local function readHost(raw: string, start: number, stop: number): (string?, number?)
    if start > stop then
        return nil, nil
    end
    local at = mem.findScalarPos(raw, start - 1, 64, stop - start + 1) -- '@'
    if at then
        start = at + 2
        if start > stop then
            error("URI missing host", 0)
        end
    end
    if string.byte(raw, start) == 91 then -- '['
        local end_bracket = mem.findScalarPos(raw, start, 93, stop - start) -- ']'
        if not end_bracket or end_bracket < start + 1 then
            error("URI missing host", 0)
        end
        local host = string.sub(raw, start + 1, end_bracket)
        local next_pos = end_bracket + 2
        if next_pos > stop then
            return host, nil
        end
        if string.byte(raw, next_pos) ~= 58 then -- ':'
            error("URI missing host", 0)
        end
        return host, parsePort(raw, next_pos + 1, stop)
    end

    local colon = mem.findScalarPos(raw, start - 1, 58, stop - start + 1) -- ':'
    if colon then
        local i = colon + 1
        if i == start then
            error("URI missing host", 0)
        end
        return string.sub(raw, start, i - 1), parsePort(raw, i + 1, stop)
    end
    return string.sub(raw, start, stop), nil
end

function uri.parse(raw: string): Uri
    if raw == "" then
        error("bad URI", 0)
    end
    local stop = #raw

    local scheme: string
    local start: number
    if mem.startsWith(raw, "http://") then
        scheme, start = "http", 8
    elseif mem.startsWith(raw, "https://") then
        scheme, start = "https", 9
    else
        local sep = mem.findPos(raw, 0, "://")
        if not sep or sep == 0 then
            error("bad URI", 0)
        end
        local first = string.byte(raw, 1)
        if not ((first >= 0x41 and first <= 0x5A) or (first >= 0x61 and first <= 0x7A)) then -- 'A', 'Z', 'a', 'z'
            error("bad URI", 0)
        end
        local has_upper = first <= 0x5A
        for i = 2, sep do
            local byte = string.byte(raw, i)
            local valid = (byte >= 0x41 and byte <= 0x5A) -- 'A', 'Z'
                or (byte >= 0x61 and byte <= 0x7A) -- 'a', 'z'
                or (byte >= 0x30 and byte <= 0x39) -- '0', '9'
                or byte == 0x2B -- '+'
                or byte == 0x2D -- '-'
                or byte == 0x2E -- '.'
            if not valid then
                error("bad URI", 0)
            end
            if byte >= 0x41 and byte <= 0x5A then -- 'A', 'Z'
                has_upper = true
            end
        end
        scheme = string.sub(raw, 1, sep)
        if has_upper then
            scheme = string.lower(scheme)
        end
        start = sep + 4
    end

    local fragment: string? = nil
    local left = stop - start + 1
    if left > 0 then
        local hash = mem.findScalarPos(raw, start - 1, 35, left) -- '#'
        if hash then
            fragment = string.sub(raw, hash + 2, stop)
            stop = hash
            left = stop - start + 1
        end
    end

    local query: string? = nil
    if left > 0 then
        local mark = mem.findScalarPos(raw, start - 1, 63, left) -- '?'
        if mark then
            query = string.sub(raw, mark + 2, stop)
            stop = mark
            left = stop - start + 1
        end
    end

    local auth_stop = stop
    local path = ""
    if left > 0 then
        local slash = mem.findScalarPos(raw, start - 1, 47, left) -- '/'
        if slash then
            auth_stop = slash
            local path_start = slash + 1
            path = if path_start == stop then "/" else string.sub(raw, path_start, stop)
        end
    end

    local host, port = readHost(raw, start, auth_stop)
    return {
        scheme = scheme,
        host = host,
        port = port,
        path = path,
        query = query,
        fragment = fragment,
    }
end

return uri
