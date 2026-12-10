--!strict

local net = zune.net
local process = zune.process

local fs = require("@zune/fs")
local ipc = require("@zune/ipc")
local Stream = require("@zune/net/Stream")

local TEMP_PATH = process.env.TEMP_PATH or error("TEMP_PATH environment variable is not set")

local cwd = zune.io.cwd()
local request_id = 0
local pending: { ipc.Frame } = {}

local support = {
    TEMP_PATH = TEMP_PATH,
    selected = { runtime_id = 0, pause_id = 0 },
    runtime_created = {} :: { [number]: boolean },
    runtime_exited = {} :: { [number]: boolean },
    breakpoints_resolved = {} :: { any },
}

local listener = net.openSocket("ipv4", "stream", "tcp")
listener:bindAddress("127.0.0.1", 0)
listener:listen(4)
local port = assert(listener:address().port, "listener port missing")

local function noteLifecycle(frame: ipc.Frame): boolean
    if frame.opcode == ipc.opcode.runtime_created then
        support.runtime_created[zune.serde.json.decode(frame.payload).runtime_id] = true
        return true
    elseif frame.opcode == ipc.opcode.runtime_exited then
        support.runtime_exited[zune.serde.json.decode(frame.payload).runtime_id] = true
        return true
    elseif frame.opcode == ipc.opcode.breakpoints_resolved then
        table.insert(support.breakpoints_resolved, zune.serde.json.decode(frame.payload))
        return true
    elseif frame.opcode == ipc.opcode.module_loaded then
        return true
    end
    return false
end

local function event(socket: Stream.Stream, opcode: number): ipc.Frame
    local deferred: { ipc.Frame } = {}
    while true do
        local frame = if #pending > 0 then assert(table.remove(pending, 1)) else ipc.recvFrame(socket)
        assert(frame.request_id == 0, "event request id must be zero")
        if noteLifecycle(frame) then
            continue
        end
        if frame.opcode ~= opcode then
            table.insert(deferred, frame)
            continue
        end
        for index = #deferred, 1, -1 do
            table.insert(pending, 1, deferred[index])
        end
        if frame.opcode == ipc.opcode.paused then
            local pause = zune.serde.json.decode(frame.payload)
            support.selected.runtime_id = pause.runtime_id
            support.selected.pause_id = pause.pause_id
        end
        return frame
    end
end

local function call(socket: Stream.Stream, opcode: number, payload: buffer?): ipc.Frame
    request_id += 1
    ipc.sendFrame(socket, opcode, request_id, payload)
    while true do
        local frame = ipc.recvFrame(socket)
        if frame.request_id ~= 0 then
            assert(frame.request_id == request_id, "unexpected reply id")
            return frame
        end
        if not noteLifecycle(frame) then
            table.insert(pending, frame)
        end
    end
end

local function result(socket: Stream.Stream, opcode: number, payload: buffer?): buffer
    local frame = call(socket, opcode, payload)
    assert(frame.opcode == ipc.opcode.result, `expected result, got {frame.opcode}: {buffer.tostring(frame.payload)}`)
    return frame.payload
end

local function target(extra: number?): buffer
    return ipc.payload.target(support.selected.runtime_id, support.selected.pause_id, extra)
end

function support.script(name: string, source: string): string
    local path = `{TEMP_PATH}/{name}`
    fs.writeFile(path, source)
    return fs.realPathFileAlloc(cwd, path)
end

function support.readAll(file: File): string
    local parts = {}
    local block = buffer.create(4096)
    while true do
        local n, err = file:read(block)
        assert(err == nil, tostring(err))
        if n == 0 then
            break
        end
        table.insert(parts, buffer.readstring(block, 0, n))
    end
    return table.concat(parts)
end

function support.touch(path: string)
    cwd:createFile(path, { truncate = true }):close()
end

function support.u32(value: number): buffer
    local data = buffer.create(4)
    buffer.writeu32(data, 0, value)
    return data
end

function support.ack(socket: Stream.Stream, opcode: number, payload: buffer?)
    assert(call(socket, opcode, payload).opcode == ipc.opcode.ack, "expected ack")
end

function support.rejected(socket: Stream.Stream, opcode: number, payload: buffer?, code: number)
    local frame = call(socket, opcode, payload)
    assert(frame.opcode == ipc.opcode.error, `expected error, got {frame.opcode}: {buffer.tostring(frame.payload)}`)
    assert(ipc.decodeError(frame.payload).code == code, "unexpected error code")
end

function support.entry(rows: { any }, name: string): any
    for _, row in rows do
        if row.name == name then
            return row
        end
    end
    error(`variable missing: {name}`, 0)
end

function support.variables(
    socket: Stream.Stream,
    scope: number,
    path: { number }?,
    start: number?,
    count: number?
): { any }
    local payload =
        ipc.payload.variables(support.selected.runtime_id, support.selected.pause_id, scope, 0, path, start, count)
    return zune.serde.json.decode(result(socket, ipc.opcode.variables, payload))
end

function support.evaluate(socket: Stream.Stream, expr: string, level: number?): any
    local payload = ipc.payload.evaluate(support.selected.runtime_id, support.selected.pause_id, level or 0, expr)
    return zune.serde.json.decode(result(socket, ipc.opcode.evaluate, payload))
end

function support.stackTrace(socket: Stream.Stream, max_depth: number?): { any }
    local payload = target(4)
    buffer.writeu32(payload, 8, max_depth or 0)
    return zune.serde.json.decode(result(socket, ipc.opcode.stack_trace, payload))
end

function support.exception(socket: Stream.Stream): any
    return zune.serde.json.decode(result(socket, ipc.opcode.exception, target()))
end

function support.assign(socket: Stream.Stream, scope: number, path: { number }, kind: string, written: any)
    local kind_id = assert((ipc.value_kind :: { [string]: number })[kind], `unknown kind {kind}`)
    local body = ipc.payload.setValue(
        support.selected.runtime_id,
        support.selected.pause_id,
        scope,
        0,
        path,
        kind_id,
        if kind == "nil" then nil else written
    )
    support.ack(socket, ipc.opcode.set_value, body)
end

function support.readMemory(
    socket: Stream.Stream,
    scope: number,
    path: { number },
    offset: number,
    count: number
): buffer
    local payload =
        ipc.payload.readMemory(support.selected.runtime_id, support.selected.pause_id, scope, 0, path, offset, count)
    return result(socket, ipc.opcode.read_memory, payload)
end

function support.writeMemory(
    socket: Stream.Stream,
    scope: number,
    path: { number },
    offset: number,
    bytes: string | buffer
)
    local payload =
        ipc.payload.writeMemory(support.selected.runtime_id, support.selected.pause_id, scope, 0, path, offset, bytes)
    support.ack(socket, ipc.opcode.write_memory, payload)
end

function support.memory(socket: Stream.Stream, flags: number, paused: boolean?): any
    local payload = if paused
        then ipc.payload.memory(flags, support.selected.runtime_id, support.selected.pause_id)
        else ipc.payload.memory(flags)
    return zune.serde.json.decode(result(socket, ipc.opcode.memory_snapshot, payload))
end

function support.modules(socket: Stream.Stream): { { string } }
    return zune.serde.json.decode(result(socket, ipc.opcode.modules))
end

function support.resolved(socket: Stream.Stream, path: string, lines: { number }): any
    local frame = call(socket, ipc.opcode.set_breakpoints, ipc.payload.breakpoints(path, lines))
    assert(frame.opcode == ipc.opcode.ack, "breakpoint ack missing")
    return zune.serde.json.decode(frame.payload)
end

function support.stopped(socket: Stream.Stream): any
    return zune.serde.json.decode(event(socket, ipc.opcode.paused).payload)
end

function support.proceed(socket: Stream.Stream, opcode: number?): any
    support.ack(socket, opcode or ipc.opcode["continue"], target())
    event(socket, ipc.opcode.continued)
    return if opcode then support.stopped(socket) else nil
end

function support.connect(script: string, flag: string?): (ProcessChild, Stream.Stream, ipc.Hello)
    table.clear(pending)
    table.clear(support.runtime_created)
    table.clear(support.runtime_exited)
    table.clear(support.breakpoints_resolved)
    support.selected.runtime_id = 0
    support.selected.pause_id = 0
    local child = process.create(process.getExePath(), { "run", flag or `--ipc-debug={port}`, script }, {
        stdin = "ignore",
        stdout = "pipe",
        stderr = "pipe",
    })
    local socket = Stream.create(listener:accept())
    local frame = ipc.recvFrame(socket)
    assert(frame.opcode == ipc.opcode.hello and frame.request_id == 0, "missing hello")
    return child, socket, ipc.decodeHello(frame.payload)
end

function support.connectInspect(script: string, mmemory: boolean?): (ProcessChild, Stream.Stream, ipc.Hello)
    local suffix = if mmemory then ",mmemory" else ""
    local child, socket, hello = support.connect(script, `--ipc-inspect=connect:{port}{suffix}`)
    assert(hello.mode == ipc.mode.run, "unexpected inspect hello mode")
    assert(buffer.readu8(event(socket, ipc.opcode.started).payload, 0) == ipc.mode.run, "unexpected started mode")
    return child, socket, hello
end

function support.start(socket: Stream.Stream)
    support.ack(socket, ipc.opcode.run)
    assert(buffer.readu8(event(socket, ipc.opcode.started).payload, 0) == ipc.mode.debug, "unexpected started mode")
end

function support.openDebug(script: string, break_path: string, line: number): (ProcessChild, Stream.Stream, any)
    local child, socket, hello = support.connect(script)
    assert(hello.mode == ipc.mode.debug, "unexpected debug hello mode")
    support.resolved(socket, break_path, { line })
    support.start(socket)
    return child, socket, support.stopped(socket)
end

function support.reap(child: ProcessChild): (any, string)
    local status = child:wait()
    local stderr = if child.stderr then support.readAll(child.stderr) else ""
    local stdout = if child.stdout then support.readAll(child.stdout) else ""
    return status, `{stderr}{stdout}`
end

function support.succeeded(socket: Stream.Stream, child: ProcessChild)
    local code = buffer.readi32(event(socket, ipc.opcode.exited).payload, 0)
    socket:close()
    local status, text = support.reap(child)
    assert(code == 0 and status.ok and status.code == 0, text)
end

function support.close()
    listener:close()
end

return support
