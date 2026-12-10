--!strict

local process = zune.process

local ipc = require("@zune/ipc")
local testing = require("@zune/testing")

local support = require("./support")

local describe = testing.describe
local test = testing.test

describe("debug", function()
    test("breakpoints, stepping, and pause", function()
        local release = `{support.TEMP_PATH}/pause-release`
        local mod_path = support.script(
            "bp-mod.luau",
            [[--!strict

local M = {}
function M.hi()
    return 42
end
return M
]]
        )
        local script = support.script(
            "bp-main.luau",
            string.format(
                [[--!strict

local mod = require("./bp-mod")
local x = 1
local function below()
    return 2
end
below()
assert(coroutine.resume(coroutine.create(below)))
zune.task.spawn(below)
assert(mod.hi() == 42)
local cwd = zune.io.cwd()
local deadline = os.clock() + 10
while os.clock() < deadline and not pcall(cwd.statFile, cwd, %q) do
end
error("boom")
]],
                release
            )
        )

        local child, socket, hello = support.connect(script)
        assert(hello.mode == ipc.mode.debug)
        testing.defer(function()
            pcall(support.touch, release)
            pcall(function()
                socket:close()
            end)
        end)
        support.rejected(
            socket,
            ipc.opcode.set_breakpoints,
            ipc.payload.breakpoints("/nonexistent/zune-ipc-missing.luau", { 1 }),
            ipc.error_code.invalid_payload
        )

        local pre_run = support.resolved(socket, script, { 2, 4 })
        assert(pre_run[1].resolved == 3 and pre_run[2].resolved == 4)
        assert(support.resolved(socket, mod_path, { 1 })[1].resolved == 1)
        support.resolved(socket, script, { 4 })
        support.start(socket)

        local mod_pause = support.stopped(socket)
        assert(mod_pause.reason == "breakpoint" and mod_pause.line == 3)
        assert(#support.breakpoints_resolved >= 1 and support.breakpoints_resolved[1].breakpoints[1].resolved == 3)
        support.proceed(socket)

        local paused = support.stopped(socket)
        assert(paused.reason == "breakpoint" and paused.line == 4)
        assert(support.memory(socket, ipc.memory.detail, true).debug ~= nil)

        assert(support.resolved(socket, mod_path, { 1 })[1].resolved == 3)

        assert(support.proceed(socket, ipc.opcode.step).reason == "step")
        assert(support.proceed(socket, ipc.opcode.step_instruction).reason == "step")

        support.proceed(socket)
        support.ack(socket, ipc.opcode.pause, support.u32(0))
        local manual = support.stopped(socket)
        assert(manual.reason == "pause" and manual.runtime_id == 0 and manual.line ~= nil)
        support.rejected(socket, ipc.opcode.pause, support.u32(0), ipc.error_code.invalid_state)
        support.rejected(socket, ipc.opcode["continue"], ipc.payload.target(99, 1), ipc.error_code.invalid_state)

        support.proceed(socket)
        support.touch(release)
        local exc_pause = support.stopped(socket)
        assert(exc_pause.reason == "unhandled_exception", `expected unhandled_exception, got {exc_pause.reason}`)
        local exc = support.exception(socket)
        assert(exc.kind == "unhandled_exception" and exc.reason:find("boom", 1, true), "exception info mismatch")
        support.proceed(socket)
        socket:close()
        local status, text = support.reap(child)
        assert(not status.ok, `expected non-zero exit after unhandled error: {text}`)
    end)

    test("inspection, mutation, and buffer memory", function()
        local script = support.script(
            "inspect-main.luau",
            [[--!strict
local globals = getfenv()
globals.MUT_G = 0
local captured = "before"
local vec = vector.create(0, 0, 0)
local opt: number? = 1

local function hold(param: number, ...)
    local num = param + 1
    local flag = false
    local text = "old"
    local buf = buffer.create(4)
    buffer.writeu8(buf, 0, 7)
    local list = { 10, 20, 30, 40 }
    local big = string.rep("z", 6000) .. "END"
    local bag = setmetatable({ nested = { value = 1, raw = buffer.fromstring("abcd") } }, { tag = "meta" })
    assert(param == 9 and num == 42 and flag and text == "changed")
    assert(buffer.readu8(buf, 0) == 7 and buffer.readu8(buf, 1) == 0xAA and buffer.readu8(buf, 2) == 0xBB)
    assert(vec.x == 1 and vec.y == 2 and vec.z == 3 and opt == nil)
    assert(captured == "upvalue" and globals.MUT_G == 7)
    assert(bag.nested.value == 9 and buffer.tostring(bag.nested.raw) == "aXYd")
    assert(#list == 4 and #big == 6003)
    return ...
end

(function()
    assert(hold(3, true) == true)
end)()
]]
        )

        local child, socket = support.openDebug(script, script, 17)

        local frames = support.stackTrace(socket)
        assert(#frames == 3 and frames[1].name == "hold" and frames[1].what == "lua")
        assert(frames[2].name == nil and frames[3].name == nil)
        assert(#support.stackTrace(socket, 1) == 1 and #support.stackTrace(socket, 2) == 2)

        local scope = ipc.scope
        local locals = support.variables(socket, scope.locals)
        local params = support.variables(socket, scope.params)
        local upvalues = support.variables(socket, scope.upvalues)
        local globals = support.variables(socket, scope.globals)
        assert(support.entry(params, "param1").value == "3" and support.entry(params, "var1").value == "true")
        assert(#support.variables(socket, scope.globals, { 99999 }) == 0)

        local buf_entry = support.entry(locals, "buf")
        assert(buf_entry.size == 4)
        local init_bytes = support.readMemory(socket, scope.locals, { buf_entry.id }, 0, 4)
        assert(buffer.len(init_bytes) == 4 and buffer.readu8(init_bytes, 0) == 7)
        support.writeMemory(socket, scope.locals, { buf_entry.id }, 1, "\xAA\xBB")
        support.rejected(
            socket,
            ipc.opcode.write_memory,
            ipc.payload.writeMemory(
                support.selected.runtime_id,
                support.selected.pause_id,
                scope.locals,
                0,
                { buf_entry.id },
                3,
                "xx"
            ),
            ipc.error_code.invalid_payload
        )

        local list_entry = support.entry(locals, "list")
        assert(list_entry.length == 4)
        local page = support.variables(socket, scope.locals, { list_entry.id }, 1, 2)
        assert(#page == 2 and page[1].id == 2 and page[1].value == "20" and page[2].id == 3 and page[2].value == "30")

        local big_entry = support.entry(locals, "big")
        assert(big_entry.truncated == true and big_entry.size == 6003 and #big_entry.value == 4096)
        assert(buffer.tostring(support.readMemory(socket, scope.locals, { big_entry.id }, 6000, 3)) == "END")

        local bag_entry = support.entry(locals, "bag")
        assert(bag_entry.has_metatable == true)
        local meta = support.variables(socket, scope.locals, { bag_entry.id, ipc.metatable_id })
        assert(support.entry(meta, "tag").value == "meta")

        local eval_ok = support.evaluate(socket, "bag.nested.value + num + #list")
        assert(eval_ok.ok == true and eval_ok.value == "9" and eval_ok.type == "number")
        local eval_up = support.evaluate(socket, 'captured .. "!"')
        assert(eval_up.ok == true and eval_up.value == "before!")
        local eval_err = support.evaluate(socket, "1 + nil")
        assert(eval_err.ok == false and type(eval_err.error) == "string")

        local bag = bag_entry.id
        local nested = support.entry(support.variables(socket, scope.locals, { bag }), "nested").id
        local fields = support.variables(socket, scope.locals, { bag, nested })
        support.assign(socket, scope.locals, { bag, nested, support.entry(fields, "value").id }, "number", 9)
        support.writeMemory(socket, scope.locals, { bag, nested, support.entry(fields, "raw").id }, 1, "XY")
        assert(
            buffer.tostring(
                support.readMemory(socket, scope.locals, { bag, nested, support.entry(fields, "raw").id }, 0, 4)
            ) == "aXYd"
        )

        local function set(s: number, rows: { any }, name: string, kind: string, value: any)
            support.assign(socket, s, { support.entry(rows, name).id }, kind, value)
        end
        set(scope.params, params, "param1", "number", 9)
        set(scope.locals, locals, "num", "number", 42)
        set(scope.locals, locals, "flag", "boolean", true)
        set(scope.locals, locals, "text", "string", "changed")
        set(scope.upvalues, upvalues, "vec", "vector", { 1, 2, 3 })
        set(scope.upvalues, upvalues, "opt", "nil", nil)
        set(scope.upvalues, upvalues, "captured", "string", "upvalue")
        set(scope.globals, globals, "MUT_G", "number", 7)

        support.proceed(socket)
        support.succeeded(socket, child)
    end)

    test("workers", function()
        local worker_path = support.script(
            "mt-worker.luau",
            [[--!strict
local value = 40
local buf = buffer.fromstring("ab")
value += 1
assert(buffer.tostring(buf) == "aZ")
zune.thread.send(value)
]]
        )
        local script = support.script(
            "mt-main.luau",
            [[--!strict
local first = zune.thread.fromModule("./mt-worker")
local second = zune.thread.fromModule("./mt-worker")
first:start()
second:start()
zune.task.wait(0.05)
first:join()
second:join()
assert(first:receive() == 42 and second:receive() == 42)
]]
        )

        local child, socket, hello = support.connect(script)
        assert(hello.mode == ipc.mode.debug)
        support.resolved(socket, worker_path, { 5 })
        support.resolved(socket, script, { 7 })
        support.start(socket)

        local pauses: { [number]: number } = {}
        local worker_ids: { number } = {}
        for _ = 1, 3 do
            local p = support.stopped(socket)
            pauses[p.runtime_id] = p.pause_id
            if p.runtime_id > 0 then
                table.insert(worker_ids, p.runtime_id)
            end
        end
        assert(pauses[0] ~= nil and #worker_ids == 2)

        for idx, rid in worker_ids do
            support.selected.runtime_id = rid
            support.selected.pause_id = pauses[rid]
            if idx == 1 then
                assert(#support.stackTrace(socket) >= 1)
                assert(support.memory(socket, ipc.memory.detail, true).debug ~= nil)
                assert(support.evaluate(socket, "value + 1").value == "42")
                local stale = ipc.payload.variables(rid + 1000, pauses[rid], ipc.scope.locals, 0)
                support.rejected(socket, ipc.opcode.variables, stale, ipc.error_code.invalid_state)
            end
            local locals = support.variables(socket, ipc.scope.locals)
            support.assign(socket, ipc.scope.locals, { support.entry(locals, "value").id }, "number", 42)
            local buf_id = support.entry(locals, "buf").id
            support.writeMemory(socket, ipc.scope.locals, { buf_id }, 1, "Z")
            if idx == 1 then
                assert(buffer.tostring(support.readMemory(socket, ipc.scope.locals, { buf_id }, 0, 2)) == "aZ")
            end
            support.proceed(socket)
        end

        support.selected.runtime_id = 0
        support.selected.pause_id = pauses[0]
        support.proceed(socket)
        support.succeeded(socket, child)
        assert(
            support.runtime_created[0]
                and support.runtime_created[worker_ids[1]]
                and support.runtime_created[worker_ids[2]]
        )
        assert(support.runtime_exited[worker_ids[1]] and support.runtime_exited[worker_ids[2]])
    end)
end)

return nil
