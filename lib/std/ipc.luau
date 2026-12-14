--!strict
--!optimize 2

local Stream = require("@zune/net/Stream")

local ipc = {}

export type Frame = {
    opcode: number,
    request_id: number,
    payload: buffer,
}

export type Hello = {
    protocol_version: number,
    mode: number,
    process_id: number,
    luau_major: number,
    luau_minor: number,
    zune_version: string,
}

export type Error = {
    code: number,
    message: string,
}

ipc.protocol_version = 1
ipc.header_bytes = 9
ipc.max_frame_bytes = 1024 * 1024
ipc.hello_prefix = 17
ipc.metatable_id = 0

ipc.opcode = table.freeze({
    hello = 0x01,
    ack = 0x02,
    result = 0x03,
    error = 0x04,
    run = 0x10,
    set_breakpoints = 0x11,
    set_exception_breakpoints = 0x12,
    ["continue"] = 0x13,
    pause = 0x14,
    step = 0x15,
    step_over = 0x16,
    step_out = 0x17,
    step_instruction = 0x18,
    stack_trace = 0x20,
    variables = 0x21,
    modules = 0x22,
    exception = 0x23,
    set_value = 0x24,
    read_memory = 0x25,
    write_memory = 0x26,
    evaluate = 0x27,
    memory_snapshot = 0x28,
    started = 0x30,
    paused = 0x31,
    continued = 0x32,
    exited = 0x33,
    runtime_created = 0x34,
    runtime_exited = 0x35,
    breakpoints_resolved = 0x36,
    module_loaded = 0x37,
})

ipc.mode = table.freeze({
    run = 0,
    debug = 1,
})

ipc.error_code = table.freeze({
    invalid_state = 1,
    unsupported = 2,
    invalid_payload = 3,
    unknown_opcode = 4,
    internal = 5,
})

ipc.memory = table.freeze({
    baseline = 0,
    detail = bit32.lshift(1, 0),
    collect = bit32.bor(bit32.lshift(1, 0), bit32.lshift(1, 1)),
})

ipc.scope = table.freeze({
    locals = 0,
    params = 1,
    upvalues = 2,
    globals = 3,
})

ipc.value_kind = table.freeze({
    ["nil"] = 0,
    boolean = 1,
    number = 2,
    string = 3,
    buffer = 4,
    vector = 5,
})

local OPCODE_AT = 0
local REQUEST_AT = 1
local LENGTH_AT = 5

local function checkStreamError(err: string?)
    if err == "connection closed" then
        error("ipc connection closed", 0)
    elseif err then
        error(err, 0)
    end
end

local function readExact(stream: Stream.Stream, size: number, timeout: number?): buffer
    local result, err = stream:readExact(size, timeout)
    checkStreamError(err)
    return result
end

function ipc.encodeFrame(opcode: number, request_id: number, payload: buffer?): buffer
    local size = if payload then buffer.len(payload) else 0
    if size > ipc.max_frame_bytes then
        error("ipc frame too large", 0)
    end
    local data = buffer.create(ipc.header_bytes + size)
    buffer.writeu8(data, OPCODE_AT, opcode)
    buffer.writeu32(data, REQUEST_AT, request_id)
    buffer.writeu32(data, LENGTH_AT, size)
    if payload and size > 0 then
        buffer.copy(data, ipc.header_bytes, payload)
    end
    return data
end

function ipc.decodeFrame(data: buffer): Frame
    if buffer.len(data) < ipc.header_bytes then
        error("ipc frame is shorter than its header", 0)
    end
    local size = buffer.readu32(data, LENGTH_AT)
    if size > ipc.max_frame_bytes then
        error("ipc frame too large", 0)
    end
    if buffer.len(data) ~= ipc.header_bytes + size then
        error("ipc frame payload length does not match data", 0)
    end
    local payload = buffer.create(size)
    buffer.copy(payload, 0, data, ipc.header_bytes, size)
    return {
        opcode = buffer.readu8(data, OPCODE_AT),
        request_id = buffer.readu32(data, REQUEST_AT),
        payload = payload,
    }
end

function ipc.recvFrame(stream: Stream.Stream, timeout: number?): Frame
    local header = readExact(stream, ipc.header_bytes, timeout)
    local size = buffer.readu32(header, LENGTH_AT)
    if size > ipc.max_frame_bytes then
        error("ipc frame too large", 0)
    end
    return {
        opcode = buffer.readu8(header, OPCODE_AT),
        request_id = buffer.readu32(header, REQUEST_AT),
        payload = readExact(stream, size, timeout),
    }
end

function ipc.sendFrame(stream: Stream.Stream, opcode: number, request_id: number, payload: buffer?)
    checkStreamError(stream:writeAll(ipc.encodeFrame(opcode, request_id, payload)))
end

function ipc.decodeError(payload: buffer): Error
    if buffer.len(payload) == 0 then
        error("ipc error payload is empty", 0)
    end
    return {
        code = buffer.readu8(payload, 0),
        message = buffer.readstring(payload, 1, buffer.len(payload) - 1),
    }
end

function ipc.decodeHello(payload: buffer): Hello
    local prefix = ipc.hello_prefix
    if buffer.len(payload) < prefix then
        error("ipc hello payload is too short", 0)
    end
    local version_length = buffer.readu16(payload, 15)
    if buffer.len(payload) ~= prefix + version_length then
        error("ipc hello version length does not match data", 0)
    end
    return {
        protocol_version = buffer.readu16(payload, 0),
        mode = buffer.readu8(payload, 2),
        process_id = buffer.readu32(payload, 3) + buffer.readu32(payload, 7) * 4294967296,
        luau_major = buffer.readu16(payload, 11),
        luau_minor = buffer.readu16(payload, 13),
        zune_version = buffer.readstring(payload, prefix, version_length),
    }
end

local payload = {}

function payload.breakpoints(path: string, lines: { number }): buffer
    local data = buffer.create(8 + #path + #lines * 4)
    buffer.writeu32(data, 0, #path)
    buffer.writestring(data, 4, path)
    buffer.writeu32(data, 4 + #path, #lines)
    local at = 8 + #path
    for _, line in lines do
        buffer.writei32(data, at, line)
        at += 4
    end
    return data
end

function payload.target(runtime_id: number, pause_id: number, extra: number?): buffer
    local data = buffer.create(8 + (extra or 0))
    buffer.writeu32(data, 0, runtime_id)
    buffer.writeu32(data, 4, pause_id)
    return data
end

function payload.memory(flags: number, runtime_id: number?, pause_id: number?): buffer
    local data = payload.target(runtime_id or 0, pause_id or 0, 1)
    buffer.writeu8(data, 8, flags)
    return data
end

local function varPath(
    runtime_id: number,
    pause_id: number,
    scope: number,
    level: number,
    path: { number }?,
    extra: number?
): (buffer, number)
    local ids = path or {}
    local data = payload.target(runtime_id, pause_id, 6 + #ids * 4 + (extra or 0))
    buffer.writeu8(data, 8, scope)
    buffer.writei32(data, 9, level)
    buffer.writeu8(data, 13, #ids)
    local at = 14
    for _, id in ids do
        buffer.writeu32(data, at, id)
        at += 4
    end
    return data, at
end

function payload.variables(
    runtime_id: number,
    pause_id: number,
    scope: number,
    level: number,
    path: { number }?,
    start: number?,
    count: number?
): buffer
    local data, at = varPath(runtime_id, pause_id, scope, level, path, 8)
    buffer.writeu32(data, at, start or 0)
    buffer.writeu32(data, at + 4, count or 0)
    return data
end

function payload.evaluate(runtime_id: number, pause_id: number, level: number, expr: string): buffer
    local data = payload.target(runtime_id, pause_id, 8 + #expr)
    buffer.writei32(data, 8, level)
    buffer.writeu32(data, 12, #expr)
    buffer.writestring(data, 16, expr)
    return data
end

function payload.setValue(
    runtime_id: number,
    pause_id: number,
    scope: number,
    level: number,
    path: { number },
    kind: number,
    value: nil | boolean | number | string | buffer | { number }
): buffer
    local value_size = 0
    if kind == ipc.value_kind.boolean then
        value_size = 1
    elseif kind == ipc.value_kind.number then
        value_size = 8
    elseif kind == ipc.value_kind.string then
        value_size = 4 + #(value :: string)
    elseif kind == ipc.value_kind.buffer then
        local bytes = value :: string | buffer
        value_size = 4 + if type(bytes) == "string" then #bytes else buffer.len(bytes)
    elseif kind == ipc.value_kind.vector then
        value_size = 1 + #(value :: { number }) * 4
    elseif kind ~= ipc.value_kind["nil"] then
        error("unknown value kind", 0)
    end

    local data, at = varPath(runtime_id, pause_id, scope, level, path, 1 + value_size)
    buffer.writeu8(data, at, kind)
    at += 1

    if kind == ipc.value_kind.boolean then
        buffer.writeu8(data, at, if value :: boolean then 1 else 0)
    elseif kind == ipc.value_kind.number then
        buffer.writef64(data, at, value :: number)
    elseif kind == ipc.value_kind.string then
        local text = value :: string
        buffer.writeu32(data, at, #text)
        buffer.writestring(data, at + 4, text)
    elseif kind == ipc.value_kind.buffer then
        local bytes = value :: string | buffer
        local size = if type(bytes) == "string" then #bytes else buffer.len(bytes)
        buffer.writeu32(data, at, size)
        if type(bytes) == "string" then
            buffer.writestring(data, at + 4, bytes)
        else
            buffer.copy(data, at + 4, bytes)
        end
    elseif kind == ipc.value_kind.vector then
        local components = value :: { number }
        buffer.writeu8(data, at, #components)
        at += 1
        for _, component in components do
            buffer.writef32(data, at, component)
            at += 4
        end
    end
    return data
end

function payload.readMemory(
    runtime_id: number,
    pause_id: number,
    scope: number,
    level: number,
    path: { number },
    offset: number,
    count: number
): buffer
    local data, at = varPath(runtime_id, pause_id, scope, level, path, 8)
    buffer.writeu32(data, at, offset)
    buffer.writeu32(data, at + 4, count)
    return data
end

function payload.writeMemory(
    runtime_id: number,
    pause_id: number,
    scope: number,
    level: number,
    path: { number },
    offset: number,
    bytes: string | buffer
): buffer
    local size = if type(bytes) == "string" then #bytes else buffer.len(bytes)
    local data, at = varPath(runtime_id, pause_id, scope, level, path, 8 + size)
    buffer.writeu32(data, at, offset)
    buffer.writeu32(data, at + 4, size)
    if type(bytes) == "string" then
        buffer.writestring(data, at + 8, bytes)
    else
        buffer.copy(data, at + 8, bytes)
    end
    return data
end

ipc.payload = table.freeze(payload)

return table.freeze(ipc)
