--!strict
--!optimize 2

local Stream = {} :: StreamImpl
Stream.__index = Stream

type StreamImpl = {
    __index: StreamImpl,
    create: (socket: Socket) -> Stream,
    read: (self: Stream, dest: buffer, dest_offset: number?, count: number?, timeout: number?) -> (number, string?),
    write: (
        self: Stream,
        src: buffer | string,
        src_offset: number?,
        count: number?,
        timeout: number?
    ) -> (number, string?),
    readAll: (self: Stream, dest: buffer, dest_offset: number?, count: number?, timeout: number?) -> string?,
    readExact: (self: Stream, size: number, timeout: number?) -> (buffer, string?),
    writeAll: (
        self: Stream,
        src: buffer | string,
        src_offset: number?,
        count: number?,
        timeout: number?
    ) -> string?,
    close: (self: Stream) -> (),
}

export type Stream = setmetatable<{
    socket: Socket,
}, StreamImpl>

function Stream.create(socket: Socket): Stream
    return setmetatable({
        socket = socket,
    }, Stream)
end

function Stream.read(
    self: Stream,
    dest: buffer,
    dest_offset: number?,
    count: number?,
    timeout: number?
): (number, string?)
    return self.socket:recv(dest, dest_offset, count, timeout)
end

function Stream.write(
    self: Stream,
    src: buffer | string,
    src_offset: number?,
    count: number?,
    timeout: number?
): (number, string?)
    return self.socket:send(src, src_offset, count, timeout)
end

local function fill(socket: Socket, dest: buffer, offset: number, count: number?, timeout: number?): string?
    local total = count or buffer.len(dest) - offset
    local read = 0
    while read < total do
        local n, err = socket:recv(dest, offset + read, total - read, timeout)
        if err then
            return err
        end
        if n == 0 then
            return "connection closed"
        end
        read += n
    end
    return nil
end

local function drain(socket: Socket, src: buffer | string, offset: number, count: number?, timeout: number?): string?
    local total = count or (if type(src) == "string" then #src else buffer.len(src)) - offset
    local sent = 0
    while sent < total do
        local n, err = socket:send(src, offset + sent, total - sent, timeout)
        if err then
            return err
        end
        if n == 0 then
            return "connection closed"
        end
        sent += n
    end
    return nil
end

function Stream.readAll(self: Stream, dest: buffer, dest_offset: number?, count: number?, timeout: number?): string?
    return fill(self.socket, dest, dest_offset or 0, count, timeout)
end

function Stream.readExact(self: Stream, size: number, timeout: number?): (buffer, string?)
    local dest = buffer.create(size)
    local err = fill(self.socket, dest, 0, size, timeout)
    return dest, err
end

function Stream.writeAll(
    self: Stream,
    src: buffer | string,
    src_offset: number?,
    count: number?,
    timeout: number?
): string?
    return drain(self.socket, src, src_offset or 0, count, timeout)
end

function Stream.close(self: Stream)
    self.socket:close()
end

return Stream
