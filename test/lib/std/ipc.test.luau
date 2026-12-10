--!strict

local ipc = require("@zune/ipc")
local testing = require("@zune/testing")

local describe = testing.describe
local expect = testing.expect
local test = testing.test

describe("ipc", function()
    test("frames", function()
        local payload = buffer.create(4)
        buffer.writeu32(payload, 0, 7)
        local frame = ipc.decodeFrame(ipc.encodeFrame(ipc.opcode.pause, 42, payload))
        expect(frame.opcode).toBe(ipc.opcode.pause)
        expect(frame.request_id).toBe(42)
        expect(buffer.readu32(frame.payload, 0)).toBe(7)

        expect(function()
            ipc.decodeFrame(buffer.create(ipc.header_bytes - 1))
        end).toThrow("ipc frame is shorter than its header")

        local oversized = buffer.create(ipc.header_bytes)
        buffer.writeu32(oversized, 5, ipc.max_frame_bytes + 1)
        expect(function()
            ipc.decodeFrame(oversized)
        end).toThrow("ipc frame too large")

        local mismatched = buffer.create(ipc.header_bytes + 4)
        buffer.writeu32(mismatched, 5, 1)
        expect(function()
            ipc.decodeFrame(mismatched)
        end).toThrow("ipc frame payload length does not match data")
    end)

    test("hello and error", function()
        local version = "0.7-dev"
        local hello = buffer.create(ipc.hello_prefix + #version)
        buffer.writeu16(hello, 0, ipc.protocol_version)
        buffer.writeu8(hello, 2, ipc.mode.debug)
        buffer.writeu32(hello, 3, 1234)
        buffer.writeu16(hello, 11, 1)
        buffer.writeu16(hello, 13, 2)
        buffer.writeu16(hello, 15, #version)
        buffer.writestring(hello, ipc.hello_prefix, version)

        local decoded = ipc.decodeHello(hello)
        expect(decoded.protocol_version).toBe(ipc.protocol_version)
        expect(decoded.mode).toBe(ipc.mode.debug)
        expect(decoded.process_id).toBe(1234)
        expect(decoded.luau_major).toBe(1)
        expect(decoded.luau_minor).toBe(2)
        expect(decoded.zune_version).toBe(version)

        expect(function()
            ipc.decodeHello(buffer.create(16))
        end).toThrow("ipc hello payload is too short")

        local err_buf = buffer.create(7)
        buffer.writeu8(err_buf, 0, ipc.error_code.invalid_state)
        buffer.writestring(err_buf, 1, "paused")
        local err_decoded = ipc.decodeError(err_buf)
        expect(err_decoded.code).toBe(ipc.error_code.invalid_state)
        expect(err_decoded.message).toBe("paused")

        expect(function()
            ipc.decodeError(buffer.create(0))
        end).toThrow("ipc error payload is empty")
    end)

    test("payloads", function()
        local bp = ipc.payload.breakpoints("a.luau", { 3, 9 })
        expect(buffer.readstring(bp, 4, 6)).toBe("a.luau")
        expect(buffer.readi32(bp, 14)).toBe(3)
        expect(buffer.readi32(bp, 18)).toBe(9)

        local set = ipc.payload.setValue(2, 7, ipc.scope.locals, 0, { 4 }, ipc.value_kind.string, "hi")
        expect(buffer.readu32(set, 0)).toBe(2)
        expect(buffer.readu32(set, 4)).toBe(7)
        expect(buffer.readu8(set, 8)).toBe(ipc.scope.locals)
        expect(buffer.readu32(set, 14)).toBe(4)
        expect(buffer.readstring(set, 23, 2)).toBe("hi")

        local mem = ipc.payload.memory(ipc.memory.detail, 2, 7)
        expect(buffer.readu8(mem, 8)).toBe(ipc.memory.detail)

        local write = ipc.payload.writeMemory(2, 7, ipc.scope.locals, 0, { 3 }, 1, "xy")
        expect(buffer.readu32(write, 18)).toBe(1)
        expect(buffer.readstring(write, 26, 2)).toBe("xy")

        local vars = ipc.payload.variables(2, 7, ipc.scope.locals, 0, { 3, ipc.metatable_id }, 5, 10)
        expect(buffer.readu32(vars, 18)).toBe(0)
        expect(buffer.readu32(vars, 22)).toBe(5)
        expect(buffer.readu32(vars, 26)).toBe(10)

        local eval = ipc.payload.evaluate(2, 7, 1, "a + b")
        expect(buffer.readi32(eval, 8)).toBe(1)
        expect(buffer.readu32(eval, 12)).toBe(5)
        expect(buffer.readstring(eval, 16, 5)).toBe("a + b")
    end)
end)

return nil
