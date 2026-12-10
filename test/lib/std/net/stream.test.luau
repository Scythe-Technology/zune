--!strict

local net = zune.net
local task = zune.task

local testing = require("@zune/testing")
local Stream = require("@zune/net/Stream")

local expect = testing.expect
local test = testing.test

local function pair(): (Stream.Stream, Stream.Stream, Socket)
    local listener = net.openSocket("ipv4", "stream", "tcp")
    listener:setReuseAddress(true)
    listener:bindAddress("127.0.0.1", 0)
    listener:listen(1)
    local port = listener:address().port
    if not port then
        error("missing port", 0)
    end
    local accepted: Socket? = nil
    task.spawn(function()
        local conn = listener:accept()
        conn:setNoDelay(true)
        accepted = conn
    end)
    local client = net.openSocket("ipv4", "stream", "tcp")
    client:setNoDelay(true)
    client:connectAddress("127.0.0.1", port)
    while not accepted do
        task.wait()
    end
    local server = accepted
    if not server then
        error("missing server", 0)
    end
    return Stream.create(client), Stream.create(server), listener
end

test("round trip", function()
    local client, server, listener = pair()
    for _, size in { 1, 9, 4096, 65536 } do
        local payload = buffer.create(size)
        buffer.writeu8(payload, 0, 65) -- 'A'
        if size > 1 then
            buffer.writeu8(payload, size - 1, 66) -- 'B'
        end
        expect(client:writeAll(payload)).toBeNil()
        local got, err = server:readExact(size)
        expect(err).toBeNil()
        expect(buffer.len(got)).toBe(size)
        expect(buffer.readu8(got, 0)).toBe(65)
        if size > 1 then
            expect(buffer.readu8(got, size - 1)).toBe(66)
        end
    end
    client:close()
    server:close()
    listener:close()
end)

test("writes a string", function()
    local client, server, listener = pair()
    expect(client:writeAll("xxhelloyy", 2, 5)).toBeNil()
    local got, err = server:readExact(5)
    expect(err).toBeNil()
    expect(buffer.tostring(got)).toBe("hello")
    client:close()
    server:close()
    listener:close()
end)

test("closed", function()
    local client, server, listener = pair()
    client:close()
    local _, err = server:readExact(1)
    expect(err).toBe("connection closed")
    expect(server:readAll(buffer.create(1))).toBe("connection closed")
    server:close()
    listener:close()
end)

return nil
