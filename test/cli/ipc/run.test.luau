--!strict

local net = zune.net
local process = zune.process
local task = zune.task

local fs = require("@zune/fs")
local ipc = require("@zune/ipc")
local Stream = require("@zune/net/Stream")
local testing = require("@zune/testing")

local support = require("./support")

local describe = testing.describe
local test = testing.test

local function reservePort(): number
    local probe = net.openSocket("ipv4", "stream", "tcp")
    probe:bindAddress("127.0.0.1", 0)
    local port = assert(probe:address().port, "ephemeral port missing")
    probe:close()
    return port
end

local function attachListen(port: number): (Stream.Stream, ipc.Hello)
    local deadline = os.clock() + 3
    while true do
        local sock = net.openSocket("ipv4", "stream", "tcp")
        local ok = pcall(sock.connectAddress, sock, "127.0.0.1", port, nil)
        if ok then
            local stream = Stream.create(sock)
            local hello_frame = ipc.recvFrame(stream)
            assert(hello_frame.opcode == ipc.opcode.hello and hello_frame.request_id == 0, "hello missing")
            local started = ipc.recvFrame(stream)
            assert(
                started.opcode == ipc.opcode.started
                    and started.request_id == 0
                    and buffer.readu8(started.payload, 0) == ipc.mode.run,
                "started missing"
            )
            return stream, ipc.decodeHello(hello_frame.payload)
        end
        sock:close()
        if os.clock() >= deadline then
            error("failed to connect to --ipc-inspect port", 0)
        end
        task.wait(0.02)
    end
end

describe("run", function()
    test("closed handshake", function()
        local marker = `{support.TEMP_PATH}/closed-ran`
        local script = support.script(
            "closed.luau",
            `zune.io.cwd():createFile({string.format("%q", marker)}, \{ truncate = true \}):close()\n`
        )
        local child, socket = support.connect(script)
        socket:close()
        assert(not child:wait().ok, "truncated handshake succeeded")
        assert(not fs.exists(marker), "truncated handshake ran target")
    end)

    test("mode, modules, and memory", function()
        local release = `{support.TEMP_PATH}/run-release`
        support.script(
            "heavy.luau",
            [[
local items = table.create(4000)
for i = 1, 4000 do
    items[i] = `item-{i}-{string.rep("x", 24)}`
end
return items
]]
        )
        support.script(
            "run-worker.luau",
            string.format(
                [[
require("./heavy")
local cwd = zune.io.cwd()
local deadline = os.clock() + 10
while os.clock() < deadline and not pcall(cwd.statFile, cwd, %q) do
    zune.task.wait(0.05)
end
]],
                release
            )
        )
        local script = support.script(
            "run-main.luau",
            string.format(
                [[
local heavy = require("./heavy")
local worker = zune.thread.fromModule("./run-worker")
worker:start()
local cwd = zune.io.cwd()
local deadline = os.clock() + 10
while os.clock() < deadline and not pcall(cwd.statFile, cwd, %q) do
    zune.task.wait(0.05)
end
worker:join()
return heavy
]],
                release
            )
        )

        local child, socket, hello = support.connectInspect(script, true)
        testing.defer(function()
            pcall(support.touch, release)
            pcall(socket.close, socket)
        end)
        assert(hello.protocol_version == ipc.protocol_version and hello.process_id > 0)
        assert(#hello.zune_version > 0, "zune version missing")

        support.rejected(socket, 0xFF, nil, ipc.error_code.unknown_opcode)
        support.rejected(
            socket,
            ipc.opcode.memory_snapshot,
            ipc.payload.memory(ipc.memory.detail),
            ipc.error_code.unsupported
        )
        support.rejected(socket, ipc.opcode.set_breakpoints, nil, ipc.error_code.invalid_state)

        local heavy_bytes = 0
        local deadline = os.clock() + 3
        while heavy_bytes <= 20000 and os.clock() < deadline do
            local snapshot = support.memory(socket, ipc.memory.baseline)
            if snapshot.module_memory then
                for _, entry in snapshot.module_memory do
                    if entry.module:match("[/\\]heavy") then
                        heavy_bytes = entry.bytes
                    end
                end
            end
            if heavy_bytes <= 20000 then
                task.wait(0.02)
            end
        end
        assert(heavy_bytes > 20000, `heavy module bytes {heavy_bytes}`)

        deadline = os.clock() + 3
        local ready = false
        while not ready and os.clock() < deadline do
            local loaded = support.modules(socket)
            ready = #loaded >= 2
            for _, group in loaded do
                local found = false
                for _, mod in group do
                    if mod:match("[/\\]heavy") then
                        found = true
                        break
                    end
                end
                if not found then
                    ready = false
                    break
                end
            end
        end
        assert(ready, "loaded modules missing")

        support.rejected(socket, ipc.opcode.pause, support.u32(0), ipc.error_code.unsupported)
        support.touch(release)
        support.succeeded(socket, child)
    end)

    test("disconnect and listen reconnect", function()
        local done = `{support.TEMP_PATH}/disconnect-done`
        local disconnect_script = support.script(
            "run-disconnect.luau",
            string.format(
                [[
zune.task.wait(0.1)
zune.io.cwd():createFile(%q, { truncate = true }):close()
]],
                done
            )
        )
        local child, socket = support.connectInspect(disconnect_script)
        socket:close()
        assert(child:wait().ok, "run mode failed after client disconnect")
        assert(fs.exists(done), "run mode stopped after client disconnect")

        local ready = `{support.TEMP_PATH}/listen-ready`
        local release = `{support.TEMP_PATH}/listen-release`
        support.script("listen-mod.luau", "return { ok = true }\n")
        local listen_script = support.script(
            "listen-main.luau",
            string.format(
                [[
local mod = require("./listen-mod")
local cwd = zune.io.cwd()
cwd:createFile(%q, { truncate = true }):close()
local deadline = os.clock() + 10
while os.clock() < deadline and not pcall(cwd.statFile, cwd, %q) do
    zune.task.wait(0.05)
end
return mod
]],
                ready,
                release
            )
        )

        local listen_port = reservePort()
        local server_child = process.create(
            process.getExePath(),
            { "run", `--ipc-inspect={listen_port},mmemory`, listen_script },
            { stdin = "ignore", stdout = "pipe", stderr = "pipe" }
        )
        testing.defer(function()
            pcall(support.touch, release)
        end)

        local deadline = os.clock() + 3
        while not fs.exists(ready) and os.clock() < deadline do
            task.wait(0.02)
        end
        assert(fs.exists(ready), "listen mode blocked before client connected")

        local first, hello1 = attachListen(listen_port)
        assert(
            hello1.protocol_version == ipc.protocol_version and hello1.mode == ipc.mode.run and hello1.process_id > 0
        )
        local snap1 = support.memory(first, ipc.memory.baseline)
        assert(snap1.mode == "run" and snap1.module_memory ~= nil)
        local mods1 = support.modules(first)
        assert(#mods1 >= 1 and #mods1[1] >= 1)
        first:close()

        local second, hello2 = attachListen(listen_port)
        assert(hello2.process_id == hello1.process_id and hello2.mode == ipc.mode.run)
        local snap2 = support.memory(second, ipc.memory.baseline)
        assert(snap2.mode == "run" and snap2.state == "running")
        support.rejected(second, ipc.opcode.pause, support.u32(0), ipc.error_code.unsupported)
        support.touch(release)
        support.succeeded(second, server_child)
    end)
end)

return nil
