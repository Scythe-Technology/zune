--!strict
--- @description Start interactive debug session for Luau scripts

local net = zune.net
local process = zune.process

local fs = require("@zune/fs")
local io = require("@zune/io")
local ipc = require("@zune/ipc")

local ansi = require("@zune/ansi").auto()

local Stream = require("@zune/net/Stream")
local Editor = require("@zune/tui/editor")

local HELP = table.concat({
    "run                      start execution",
    "continue, c              continue execution",
    "step, s                  step into",
    "next, n                  step over",
    "out                      step out",
    "pauses                   list paused runtimes",
    "pause <id>               select a pause",
    "break <source>:<line>    replace/add a breakpoint",
    "delete <source>:<line>   remove a breakpoint",
    "break list               show breakpoints",
    "stack                    show stack trace",
    "locals <level>           show locals",
    "params <level>           show parameters",
    "upvalues <level>         show upvalues",
    "globals <level>          show globals",
    "eval <expr>              evaluate an expression in frame",
    "set <scope> <level> <id> <type> [value]",
    "                         types: nil boolean number string buffer(base64) vector",
    "modules                  show loaded modules",
    "exception                show paused exception",
    "exceptions on|off on|off set handled and unhandled exception breakpoints",
    "memory                   show a baseline snapshot",
    "memory detail            show paused debug detail",
    "memory collect           collect GC and show detailed memory",
    "restart, r               restart the zune process",
    "quit, q                  exit the debug session",
}, "\n") .. "\n"

type Pause = {
    runtime_id: number,
    pause_id: number,
    reason: string,
    source: string?,
    line: number?,
}

type Action = "stay" | "quit" | "restart" | "run"
type Command = (socket: Stream.Stream, rest: string) -> Action

local USAGE = "debug [--break <source>:<line>] <file> [args...]"

local out = io.createWriter(io.stdout)
local err = io.createWriter(io.stderr)

local sequence = 0
local breakpoints: { [string]: { number } } = {}
local handled_exceptions = false
local unhandled_exceptions = true
local target = ""
local target_args: { string } = {}
local state = "closed"
local pauses: { [number]: Pause } = {}
local selected: Pause? = nil
local finished = false

local scope_id: { [string]: number } = {
    locals = ipc.scope.locals,
    ["local"] = ipc.scope.locals,
    params = ipc.scope.params,
    param = ipc.scope.params,
    upvalues = ipc.scope.upvalues,
    upvalue = ipc.scope.upvalues,
    globals = ipc.scope.globals,
    global = ipc.scope.globals,
}

local function fail(label: string, message: string): never
    err:writeAll(`{ansi.paint(ansi.red, label)}: {message}\n`)
    return process.exit(1)
end

local function runtimeName(runtime_id: number): string
    return if runtime_id == 0 then "main" else `worker-{runtime_id}`
end

local function selectedPause(): Pause?
    if not selected then
        err:writeAll("no selected pause\n")
        return nil
    end
    return selected
end

local function splitLine(spec: string): (string?, number?)
    local path, line = string.match(spec, "^(.*):(%d+)$")
    return path, if line then tonumber(line) else nil
end

local function addBreakpoint(path: string, line: number): boolean
    local list = breakpoints[path]
    if not list then
        list = {}
        breakpoints[path] = list
    end
    if table.find(list, line) then
        return false
    end
    table.insert(list, line)
    table.sort(list)
    return true
end

local function exceptionPayload(): buffer
    local data = buffer.create(2)
    buffer.writeu8(data, 0, if handled_exceptions then 1 else 0)
    buffer.writeu8(data, 1, if unhandled_exceptions then 1 else 0)
    return data
end

local function printResult(label: string, frame: ipc.Frame?)
    if frame and frame.opcode == ipc.opcode.result then
        out:writeAll(`{ansi.paint(ansi.bold, label)}\n{zune.fmt.format(zune.serde.json.decode(frame.payload))}\n`)
    end
end

local function handleEvent(frame: ipc.Frame)
    if frame.opcode == ipc.opcode.paused then
        local pause = zune.serde.json.decode(frame.payload)
        local source: string? = if type(pause.source) == "string" then pause.source else nil
        local line: number? = if type(pause.line) == "number" then pause.line else nil
        local record: Pause = {
            runtime_id = pause.runtime_id,
            pause_id = pause.pause_id,
            reason = pause.reason,
            source = source,
            line = line,
        }
        pauses[pause.pause_id] = record
        if not selected then
            selected = record
        end
        state = "paused"
        out:writeAll(
            `{ansi.paint(ansi.yellow, tostring(pause.reason))} ({runtimeName(pause.runtime_id)}:{pause.pause_id}) at {line or "unknown"}\n`
        )
        if source and line then
            local path = if string.sub(source, 1, 1) == "@" then string.sub(source, 2) else source
            local ok, contents = pcall(fs.readFile, path)
            if not ok or type(contents) ~= "string" then
                out:writeAll(
                    `{ansi.paint(ansi.dim .. ansi.underline, path)}:{line} {ansi.paint(ansi.dim, "(source unavailable)")}\n`
                )
            else
                local lines = string.split(contents, "\n")
                out:writeAll(`{ansi.paint(ansi.bold .. ansi.underline, path)}:{line}\n`)
                for at = math.max(1, line - 4), math.min(#lines, line + 4) do
                    local marker = if at == line then ansi.paint(ansi.green, "›") else " "
                    out:writeAll(`{marker} {string.format("%4d", at)} | {lines[at] or ""}\n`)
                end
            end
        end
    elseif frame.opcode == ipc.opcode.continued then
        local continued = zune.serde.json.decode(frame.payload)
        pauses[continued.pause_id] = nil
        if selected and selected.pause_id == continued.pause_id then
            local first: Pause? = nil
            for _, pause in pauses do
                if not first or pause.pause_id < first.pause_id then
                    first = pause
                end
            end
            selected = first
        end
        state = if selected then "paused" else "running"
    end
end

local function request(socket: Stream.Stream, opcode: number, payload: buffer?): ipc.Frame?
    sequence += 1
    local request_id = sequence
    ipc.sendFrame(socket, opcode, request_id, payload)
    local frame = ipc.recvFrame(socket)
    while frame.request_id == 0 do
        handleEvent(frame)
        frame = ipc.recvFrame(socket)
    end
    if frame.request_id ~= request_id then
        err:writeAll(`{ansi.paint(ansi.red, "ipc")} unexpected frame for request {frame.request_id}\n`)
        return nil
    end
    if frame.opcode == ipc.opcode.error then
        local response = ipc.decodeError(frame.payload)
        err:writeAll(`{ansi.paint(ansi.red, "ipc error")} [{response.code}] {response.message}\n`)
        return nil
    end
    if frame.opcode ~= ipc.opcode.ack and frame.opcode ~= ipc.opcode.result then
        err:writeAll(`{ansi.paint(ansi.red, "ipc")} unexpected opcode {frame.opcode}\n`)
        return nil
    end
    return frame
end

local function sendBreakpoints(socket: Stream.Stream, path: string): boolean
    return request(socket, ipc.opcode.set_breakpoints, ipc.payload.breakpoints(path, breakpoints[path] or {})) ~= nil
end

local function changeBreakpoint(
    socket: Stream.Stream,
    rest: string,
    usage: string,
    change: (string, number) -> boolean
): Action
    local path, line = splitLine(rest)
    if not path or not line then
        err:writeAll(usage)
        return "stay"
    end
    if change(path, line) and (state == "configured" or state == "paused") then
        sendBreakpoints(socket, path)
    end
    return "stay"
end

local function resumeCommand(opcode: number): Command
    return function(socket: Stream.Stream, _: string): Action
        local pause = selectedPause()
        if not pause or not request(socket, opcode, ipc.payload.target(pause.runtime_id, pause.pause_id)) then
            return "stay"
        end
        while true do
            local frame = ipc.recvFrame(socket)
            if frame.opcode == ipc.opcode.continued then
                handleEvent(frame)
                return "run"
            elseif frame.request_id == 0 then
                handleEvent(frame)
            else
                err:writeAll(`{ansi.paint(ansi.red, "ipc")} expected continued event, got {frame.opcode}\n`)
                return "stay"
            end
        end
    end
end

local function scopeCommand(scope: number, label: string): Command
    return function(socket: Stream.Stream, rest: string): Action
        local pause = selectedPause()
        if pause then
            local parts: { number } = {}
            for token in string.gmatch(rest, "%S+") do
                local n = tonumber(token)
                if n then
                    table.insert(parts, n)
                end
            end
            local level = table.remove(parts, 1) or 0
            local path = if #parts > 0 then parts else nil
            local payload = ipc.payload.variables(pause.runtime_id, pause.pause_id, scope, level, path)
            printResult(label, request(socket, ipc.opcode.variables, payload))
        end
        return "stay"
    end
end

local commands: { [string]: Command } = {
    help = function(_: Stream.Stream, _: string): Action
        out:writeAll(HELP)
        return "stay"
    end,
    quit = function(_: Stream.Stream, _: string): Action
        return "quit"
    end,
    restart = function(_: Stream.Stream, _: string): Action
        return "restart"
    end,
    run = function(socket: Stream.Stream, _: string): Action
        if state ~= "configured" then
            err:writeAll("run is only available before target execution\n")
            return "stay"
        end
        if not request(socket, ipc.opcode.run) then
            return "stay"
        end
        while true do
            local frame = ipc.recvFrame(socket)
            handleEvent(frame)
            if frame.opcode == ipc.opcode.started then
                state = "running"
                return "run"
            end
            if frame.opcode == ipc.opcode.exited then
                break
            end
        end
        err:writeAll("target exited before it started\n")
        return "stay"
    end,
    ["continue"] = resumeCommand(ipc.opcode["continue"]),
    step = resumeCommand(ipc.opcode.step),
    next = resumeCommand(ipc.opcode.step_over),
    out = resumeCommand(ipc.opcode.step_out),
    pauses = function(_: Stream.Stream, _: string): Action
        local ordered: { Pause } = {}
        for _, pause in pauses do
            table.insert(ordered, pause)
        end
        table.sort(ordered, function(a: Pause, b: Pause): boolean
            return a.pause_id < b.pause_id
        end)
        for _, pause in ordered do
            local current = selected
            local marker = if current and current.pause_id == pause.pause_id then "*" else " "
            out:writeAll(
                `{marker} {pause.pause_id} {runtimeName(pause.runtime_id)} {pause.reason} at {pause.line or "unknown"}\n`
            )
        end
        if #ordered == 0 then
            out:writeAll("{none}\n")
        end
        return "stay"
    end,
    pause = function(_: Stream.Stream, rest: string): Action
        local id = tonumber(rest)
        if not id or not pauses[id] then
            err:writeAll("pause requires a queued pause id\n")
        else
            selected = pauses[id]
        end
        return "stay"
    end,
    ["break"] = function(socket: Stream.Stream, rest: string): Action
        if rest == "list" then
            local count = 0
            for path, lines in breakpoints do
                for _, line in lines do
                    out:writeAll(`{path}:{line}\n`)
                    count += 1
                end
            end
            if count == 0 then
                out:writeAll("{no breakpoints}\n")
            end
            return "stay"
        end
        return changeBreakpoint(socket, rest, "usage: break <source>:<line>\n", addBreakpoint)
    end,
    delete = function(socket: Stream.Stream, rest: string): Action
        return changeBreakpoint(
            socket,
            rest,
            "usage: delete <source>:<line>\n",
            function(path: string, line: number): boolean
                local list = breakpoints[path]
                if not list then
                    return false
                end
                local found = table.find(list, line)
                if not found then
                    return false
                end
                table.remove(list, found)
                if #list == 0 then
                    breakpoints[path] = nil
                end
                return true
            end
        )
    end,
    stack = function(socket: Stream.Stream, rest: string): Action
        local pause = selectedPause()
        if pause then
            local payload = ipc.payload.target(pause.runtime_id, pause.pause_id, 4)
            buffer.writeu32(payload, 8, tonumber(rest) or 0)
            printResult("stack", request(socket, ipc.opcode.stack_trace, payload))
        end
        return "stay"
    end,
    locals = scopeCommand(ipc.scope.locals, "locals"),
    params = scopeCommand(ipc.scope.params, "params"),
    upvalues = scopeCommand(ipc.scope.upvalues, "upvalues"),
    globals = scopeCommand(ipc.scope.globals, "globals"),
    eval = function(socket: Stream.Stream, rest: string): Action
        if rest == "" then
            err:writeAll("usage: eval <expr>\n")
            return "stay"
        end
        local pause = selectedPause()
        if pause then
            printResult(
                "eval",
                request(socket, ipc.opcode.evaluate, ipc.payload.evaluate(pause.runtime_id, pause.pause_id, 0, rest))
            )
        end
        return "stay"
    end,
    set = function(socket: Stream.Stream, rest: string): Action
        local pause = selectedPause()
        if not pause then
            return "stay"
        end
        local scope, level_s, slot_s, kind, value = string.match(rest, "^(%S+)%s+(%S+)%s+(%S+)%s+(%S+)%s*(.*)$")
        local level = if level_s then tonumber(level_s) else nil
        local slot = if slot_s then tonumber(slot_s) else nil
        if
            not scope
            or not level
            or not slot
            or slot < 1
            or slot % 1 ~= 0
            or level < 0
            or level % 1 ~= 0
            or not kind
            or value == nil
        then
            err:writeAll("usage: set <scope> <level> <id> <type> [value]\n")
            return "stay"
        end
        local id = scope_id[scope]
        if id == nil then
            err:writeAll("scope must be locals, params, upvalues, or globals\n")
            return "stay"
        end
        local kind_id: number
        local parsed: any = nil
        if kind == "nil" then
            kind_id = ipc.value_kind["nil"]
        elseif kind == "boolean" then
            if value ~= "true" and value ~= "false" then
                err:writeAll("boolean value must be true or false\n")
                return "stay"
            end
            kind_id = ipc.value_kind.boolean
            parsed = value == "true"
        elseif kind == "number" then
            local num = tonumber(value)
            if num == nil then
                err:writeAll("number value is invalid\n")
                return "stay"
            end
            kind_id = ipc.value_kind.number
            parsed = num
        elseif kind == "string" then
            kind_id = ipc.value_kind.string
            parsed = value
        elseif kind == "buffer" then
            local ok, bytes = pcall(function(): string
                local decoded = buffer.create(math.floor(#value * 3 / 4) + 3)
                local size = zune.serde.base64.decode(decoded, 0, value, 0)
                return buffer.readstring(decoded, 0, size)
            end)
            if not ok then
                err:writeAll(`buffer value is invalid: {tostring(bytes)}\n`)
                return "stay"
            end
            kind_id = ipc.value_kind.buffer
            parsed = bytes
        elseif kind == "vector" then
            local parts: { number } = {}
            for component in string.gmatch(value, "%S+") do
                local num = tonumber(component)
                if num == nil then
                    err:writeAll("vector components must be numbers\n")
                    return "stay"
                end
                table.insert(parts, num)
            end
            if #parts < 3 or #parts > 4 then
                err:writeAll("vector requires 3 or 4 components\n")
                return "stay"
            end
            kind_id = ipc.value_kind.vector
            parsed = parts
        else
            err:writeAll(`unknown value type '{kind}'\n`)
            return "stay"
        end
        local data = ipc.payload.setValue(pause.runtime_id, pause.pause_id, id, level, { slot }, kind_id, parsed)
        request(socket, ipc.opcode.set_value, data)
        return "stay"
    end,
    modules = function(socket: Stream.Stream, _: string): Action
        local frame = request(socket, ipc.opcode.modules)
        if frame and frame.opcode == ipc.opcode.result then
            local states = zune.serde.json.decode(frame.payload)
            out:writeAll(`{ansi.paint(ansi.bold, "modules")}\n`)
            for index, modules in states do
                out:writeAll(`  {if index == 1 then "main" else `thread {index - 1}`}\n`)
                if #modules == 0 then
                    out:writeAll("    {none}\n")
                else
                    for _, module in modules do
                        out:writeAll(`    {module}\n`)
                    end
                end
            end
        end
        return "stay"
    end,
    exception = function(socket: Stream.Stream, _: string): Action
        local pause = selectedPause()
        if pause then
            printResult(
                "exception",
                request(socket, ipc.opcode.exception, ipc.payload.target(pause.runtime_id, pause.pause_id))
            )
        end
        return "stay"
    end,
    memory = function(socket: Stream.Stream, rest: string): Action
        local flags = if rest == "detail"
            then ipc.memory.detail
            elseif rest == "collect" then ipc.memory.collect
            else ipc.memory.baseline
        local payload: buffer? = nil
        if flags == ipc.memory.baseline then
            payload = ipc.payload.memory(flags)
        else
            local pause = selectedPause()
            if pause then
                payload = ipc.payload.memory(flags, pause.runtime_id, pause.pause_id)
            end
        end
        local frame = if payload then request(socket, ipc.opcode.memory_snapshot, payload) else nil
        if frame and frame.opcode == ipc.opcode.result then
            local snapshot = zune.serde.json.decode(frame.payload)
            out:writeAll(`{ansi.paint(ansi.bold, "memory")} #{snapshot.sequence}\n`)
            out:writeAll(`  luau heap: {snapshot.luau.heap_bytes} bytes\n`)
            if snapshot.process.rss_bytes then
                out:writeAll(`  rss: {snapshot.process.rss_bytes} bytes\n`)
            end
            if snapshot.process.virtual_bytes then
                out:writeAll(`  virtual: {snapshot.process.virtual_bytes} bytes\n`)
            end
            out:writeAll(`  modules: {snapshot.modules}\n`)
            if snapshot.module_memory then
                out:writeAll("  module memory:\n")
                for _, entry in snapshot.module_memory do
                    out:writeAll(`    {entry.module}: {entry.bytes} bytes\n`)
                end
            end
            out:writeAll(`  scheduler: {zune.fmt.format(snapshot.scheduler)}\n`)
            if snapshot.debug then
                local categories = {}
                for index, size in snapshot.debug.memory_categories do
                    if size > 0 then
                        table.insert(categories, `{index - 1}={size}`)
                    end
                end
                out:writeAll(`  stack depth: {snapshot.debug.stack_depth}\n`)
                out:writeAll(`  breakpoints: {snapshot.debug.breakpoints}\n`)
                out:writeAll(`  gc bytes: {snapshot.debug.heap_before_bytes} -> {snapshot.debug.heap_after_bytes}\n`)
                out:writeAll(`  reclaimed: {snapshot.debug.reclaimed_bytes}\n`)
                out:writeAll(`  memory categories: {table.concat(categories, ", ")}\n`)
            end
        end
        return "stay"
    end,
    exceptions = function(socket: Stream.Stream, rest: string): Action
        local handled, unhandled = string.match(rest, "^(%a+)%s+(%a+)$")
        if (handled ~= "on" and handled ~= "off") or (unhandled ~= "on" and unhandled ~= "off") then
            err:writeAll("usage: exceptions on|off on|off\n")
            return "stay"
        end
        handled_exceptions = handled == "on"
        unhandled_exceptions = unhandled == "on"
        request(socket, ipc.opcode.set_exception_breakpoints, exceptionPayload())
        return "stay"
    end,
}

commands["?"] = commands.help
commands.q = commands.quit
commands.r = commands.restart
commands.c = commands["continue"]
commands.s = commands.step
commands.n = commands.next

local args = process.args
if not args[2] then
    fail("usage", USAGE)
    return
end
if args[2] == "-h" or args[2] == "--help" then
    out:writeAll(`usage: {USAGE}\n`)
    process.exit(0)
    return
end
local at = 2
while at <= #args do
    local arg = args[at]
    if arg == "--break" then
        at += 1
        local path, line = splitLine(args[at] or "")
        if not path or not line then
            fail("error", "--break requires <source>:<line>")
        else
            addBreakpoint(path, line)
        end
        at += 1
    elseif string.sub(arg, 1, 1) == "-" then
        fail("error", `unknown flag '{arg}'`)
    else
        target = arg
        at += 1
        while at <= #args do
            table.insert(target_args, args[at])
            at += 1
        end
    end
end
if target == "" then
    fail("error", "no target provided")
end

local listener = net.openSocket("ipv4", "stream", "tcp")
listener:bindAddress("127.0.0.1", 0)
listener:listen(1)
local port = assert(listener:address().port, "listener port missing")

local child: ProcessChild? = nil
local socket: Stream.Stream? = nil

local function stopChild()
    local sock = socket
    socket = nil
    if sock then
        local ok, close_err = pcall(sock.close, sock)
        if not ok then
            err:writeAll(`{ansi.paint(ansi.yellow, "debug")}: failed to close ipc socket: {tostring(close_err)}\n`)
        end
    end
    local proc = child
    child = nil
    if proc then
        local ok, stop_err = pcall(proc.kill, proc, nil)
        if not ok then
            err:writeAll(`{ansi.paint(ansi.yellow, "debug")}: failed to stop child: {tostring(stop_err)}\n`)
        end
    end
    state = "closed"
    selected = nil
    table.clear(pauses)
end

local function spawnChild()
    local spawn_args = { "run", `--ipc-debug={port}`, target }
    for _, arg in target_args do
        table.insert(spawn_args, arg)
    end
    child = process.create(process.getExePath(), spawn_args, {
        stdin = "ignore",
        stdout = "inherit",
        stderr = "inherit",
    })
    local active = Stream.create(listener:accept())
    socket = active
    local hello = ipc.recvFrame(active)
    if hello.opcode ~= ipc.opcode.hello or hello.request_id ~= 0 then
        fail("error", "missing ipc hello")
    end
    local handshake = ipc.decodeHello(hello.payload)
    if handshake.protocol_version ~= ipc.protocol_version or handshake.mode ~= ipc.mode.debug then
        fail("error", "unsupported ipc protocol version")
    end
    state = "configured"
    if not request(active, ipc.opcode.set_exception_breakpoints, exceptionPayload()) then
        fail("error", "failed to configure exception breakpoints")
    end
    for path in breakpoints do
        if not sendBreakpoints(active, path) then
            fail("error", "failed to configure breakpoints")
        end
    end
end

local home = process.env.HOME or process.env.USERPROFILE
local history_path = if type(home) == "string" and home ~= ""
    then fs.path.join(home, ".zune", ".debug_history")
    else nil
local editor = Editor.create(history_path)

local function finish()
    if finished then
        return
    end
    finished = true
    stopChild()
    pcall(listener.close, listener)
    local saved, save_err = pcall(editor.close, editor)
    if not saved then
        err:writeAll(`{ansi.paint(ansi.yellow, "history")}: {tostring(save_err)}\n`)
    end
    pcall(io.terminal.restoreMode)
end

process.onSignal("INT", function()
    finish()
    process.exit(130)
end)

local version = if type(_VERSION) == "string" then _VERSION else "unknown zune version"
out:writeAll(`{ansi.paint(ansi.bold, version)}\n`)

local ok, failure = pcall(function()
    spawnChild()
    while true do
        if state == "configured" or state == "paused" or state == "exited" then
            local active = socket
            local action: Action = if active then "stay" else "restart"
            while active and action == "stay" do
                local pause = selected
                local prefix = if pause
                    then `(dbg-{runtimeName(pause.runtime_id)}:{pause.pause_id}) › `
                    elseif state == "paused" then "(dbg) › "
                    else "(dbg-start) › "
                local text, reason = editor:read(prefix)
                if not text then
                    if reason == "terminal" then
                        fail("error", "failed to enable raw mode")
                    end
                    action = "quit"
                    break
                end
                local command, rest = string.match(text, "^(%S+)%s*(.*)$")
                if command and command ~= "" then
                    local handler = commands[command]
                    if not handler then
                        err:writeAll(`unknown command '{command}'\n`)
                    else
                        action = handler(active, rest or "")
                    end
                end
            end
            if action == "quit" then
                break
            elseif action == "restart" then
                stopChild()
                spawnChild()
            end
        else
            local active = socket or error("ipc socket missing")
            local frame = ipc.recvFrame(active)
            if frame.opcode == ipc.opcode.exited then
                local status = buffer.readi32(frame.payload, 0)
                active:close()
                socket = nil
                state = "exited"
                local proc = child
                child = nil
                if proc then
                    local result = proc:wait()
                    out:writeAll(`target {if result.ok then "finished" else "failed"} ({result.code})\n`)
                end
                if status ~= 0 then
                    err:writeAll(`target exited with status {status}\n`)
                end
            elseif frame.opcode == ipc.opcode.error then
                local response = ipc.decodeError(frame.payload)
                err:writeAll(`ipc error [{response.code}]: {response.message}\n`)
                break
            elseif frame.request_id == 0 then
                handleEvent(frame)
            end
        end
    end
end)

finish()
if not ok then
    fail("error", tostring(failure))
end
