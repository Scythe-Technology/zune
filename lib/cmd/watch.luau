--!strict
--- @description Hot reloading for Luau scripts

local net = zune.net
local task = zune.task
local process = zune.process

local fs = require("@zune/fs")
local io = require("@zune/io")
local ipc = require("@zune/ipc")

local ansi = require("@zune/ansi").auto()

local Stream = require("@zune/net/Stream")

local USAGE = "watch [--verbose] [run options] <file> [args...]"

local out = io.createWriter(io.stdout)
local err = io.createWriter(io.stderr)

local id = 0

local child: ProcessChild? = nil
local socket: Stream.Stream? = nil
local watcher: FileWatcher? = nil
local entry_path: string? = nil

local verbose = false
local finished = false
local run_args: { string } = {}

local function fail(label: string, message: string): never
    err:writeAll(`{ansi.paint(ansi.red, label)}: {message}\n`)
    return process.exit(1)
end

local function addWatch(
    path: string,
    watched: { [string]: boolean },
    watched_dirs: { [string]: boolean },
    current: FileWatcher
)
    local candidates = if fs.path.extension(path) ~= ""
        then { path }
        else { `{path}.luau`, `{path}.lua`, fs.path.join(path, "init.luau"), fs.path.join(path, "init.lua") }
    local resolved: string? = nil
    for _, candidate in candidates do
        local ok, absolute = pcall(fs.realPathFileAlloc, io.cwd(), candidate)
        if ok then
            resolved = absolute
            break
        end
    end
    if not resolved or watched[resolved] then
        return
    end
    local parent = fs.path.dirname(resolved) or "."
    if not watched_dirs[parent] then
        local added, add_err = pcall(current.add, current, parent, nil)
        if not added then
            err:writeAll(`{ansi.paint(ansi.yellow, "watch")} cannot watch {parent}: {tostring(add_err)}\n`)
            return
        end
        watched_dirs[parent] = true
    end
    watched[resolved] = true
end

local function parseArgs(args: { string }): string?
    if not args[2] then
        return fail("usage", USAGE)
    end
    for at = 2, #args do
        local arg = args[at]
        if arg == "-h" or arg == "--help" then
            return nil
        end
        if arg == "--verbose" then
            verbose = true
            continue
        end
        if arg == "-" then
            fail("error", "watch requires a file; stdin cannot be restarted")
        end
        if arg:sub(1, 1) ~= "-" then
            for i = at, #args do
                table.insert(run_args, args[i])
            end
            return arg
        end
        if arg:find("--ipc-debug=", 1, true) or arg:find("--ipc-inspect=", 1, true) then
            fail("error", "--ipc-debug and --ipc-inspect are reserved for watch")
        end
        table.insert(run_args, arg)
    end
    return fail("error", "no target provided")
end

local target = parseArgs(process.args)
if not target then
    out:writeAll(`usage: {USAGE}\n`)
    process.exit(0)
    return
end
local resolved_entry, resolved_path = pcall(fs.realPathFileAlloc, io.cwd(), target)
if resolved_entry then
    entry_path = resolved_path
end

local listener = net.openSocket("ipv4", "stream", "tcp")
listener:bindAddress("127.0.0.1", 0)
listener:listen(1)
local port = assert(listener:address().port)

local function stop()
    id += 1
    local watch_instance = watcher
    watcher = nil
    if watch_instance then
        pcall(watch_instance.stop, watch_instance)
    end
    local sock = socket
    socket = nil
    if sock then
        pcall(sock.close, sock)
    end
    local proc = child
    child = nil
    if proc then
        pcall(proc.kill, proc, nil)
    end
end

local function finish()
    if finished then
        return
    end
    finished = true
    stop()
    pcall(listener.close, listener)
end

local function spawn()
    id += 1
    local token = id
    local watched: { [string]: boolean } = {}
    local watched_dirs: { [string]: boolean } = {}
    local watch_instance = zune.fs.createWatcher()
    watcher = watch_instance
    if entry_path then
        addWatch(entry_path, watched, watched_dirs, watch_instance)
    end

    local args = { "run", `--ipc-inspect=connect:{port}` }
    for _, arg in run_args do
        table.insert(args, arg)
    end
    local proc = process.create(process.getExePath(), args, {
        stdin = "inherit",
        stdout = "inherit",
        stderr = "inherit",
    })
    child = proc

    local sock = Stream.create(listener:accept())
    socket = sock

    local hello = ipc.recvFrame(sock)
    if hello.opcode ~= ipc.opcode.hello or hello.request_id ~= 0 then
        fail("error", "incompatible ipc target")
    end
    local handshake = ipc.decodeHello(hello.payload)
    if handshake.protocol_version ~= ipc.protocol_version or handshake.mode ~= ipc.mode.run then
        fail("error", "incompatible ipc target")
    end
    if verbose then
        out:writeAll(`{ansi.paint(ansi.dim, "watch")} started (pid {proc.pid})\n`)
    end

    local thread = coroutine.running()

    task.spawn(function()
        local ok, failure = pcall(function()
            while token == id do
                local frame = ipc.recvFrame(sock)
                if frame.opcode == ipc.opcode.module_loaded then
                    addWatch(buffer.tostring(frame.payload), watched, watched_dirs, watch_instance)
                elseif frame.opcode == ipc.opcode.exited then
                    if socket == sock then
                        socket = nil
                        pcall(sock.close, sock)
                    end
                    return
                end
            end
        end)
        if not ok and token == id then
            err:writeAll(`{ansi.paint(ansi.yellow, "watch")} ipc stopped: {tostring(failure)}\n`)
        end
    end)

    if verbose then
        task.spawn(function()
            local ok, result = pcall(proc.wait, proc)
            if ok and proc == child then
                out:writeAll(`{ansi.paint(ansi.dim, "watch")} target finished ({result.code})\n`)
            end
        end)
    end

    task.spawn(function()
        local ok, path, event = pcall(function()
            while true do
                local changed, kind = watch_instance:next()
                if changed and watched[changed] then
                    return changed, kind
                end
            end
        end)
        if not ok or token ~= id then
            return
        end
        if verbose then
            out:writeAll(`{ansi.paint(ansi.cyan, "watch")} {path} {event or "changed"}, restarting...\n`)
        else
            out:writeAll(`{ansi.paint(ansi.dim, "watch restarting...")}\n`)
        end
        task.spawn(thread)
    end)
end

process.onSignal("INT", function()
    finish()
    process.exit(130)
end)

local ok, failure = pcall(function()
    while true do
        spawn()
        coroutine.yield()
        stop()
    end
end)
finish()
if not ok then
    fail("error", tostring(failure))
end
