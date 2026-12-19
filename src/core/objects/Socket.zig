const std = @import("std");
const zio = @import("zio");
const luau = @import("luau");
const builtin = @import("builtin");

const Zune = @import("zune");

const Scheduler = Zune.Runtime.Scheduler;
const Scripting = Zune.Runtime.Scripting;

const VM = luau.VM;

const Socket = @This();

pub const OBJECT_TAG = Zune.Tags.get("NET_SOCKET").?;
pub fn PlatformSupported() ?Zune.PlatformSupportKind {
    return switch (comptime builtin.os.tag) {
        .linux, .macos, .windows => .Full,
        .freebsd, .openbsd, .netbsd => .Full,
        else => null,
    };
}

socket: zio.net.Socket,
state: State = .{},
staged: Scheduler.Async.Staged = .{},
ref: Scripting.CountedReference = .{},

const State = packed struct {
    binded: bool = false,
    connected: bool = false,
    listening: bool = false,
    closed: bool = false,
    pending_close: bool = false,

    pub const Enum = enum {
        nothing,
        binded,
        connected,
        listening,
        closed,
    };

    pub fn top(self: *State) Enum {
        if (self.closed)
            return .closed;
        if (self.listening)
            return .listening;
        if (self.connected)
            return .connected;
        if (self.binded)
            return .binded;
        return .nothing;
    }
};

pub fn pushAddress(L: *VM.lua.State, address: zio.net.Address) !void {
    var fixed: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&fixed);

    address.format(&writer) catch unreachable;

    const written = writer.buffered();
    switch (address.getType()) {
        .ip => try L.Zpushvalue(.{
            .address = written[0 .. std.mem.findScalarLast(u8, written, ':') orelse written.len],
            .port = address.ip.getPort(),
        }),
        .unix => try L.Zpushvalue(.{
            .address = written,
        }),
    }
}

pub fn getUnixSockAddrLen(un: zio.os.net.sockaddr.un) zio.os.net.socklen_t {
    const path_off = @offsetOf(zio.os.net.sockaddr.un, "path");
    // The abstract namespace is Linux-only: only there does a leading NUL select
    // an abstract (or unnamed/autobind) name whose length must exclude the
    // trailing NUL padding. Everywhere else a name is always a pathname.
    if (builtin.os.tag == .linux and un.path[0] == 0) {
        var len = un.path.len;
        while (len > 0 and un.path[len - 1] == 0) len -= 1;
        return @intCast(path_off + len);
    }
    // Pathname socket: NUL-terminated string; the terminator is part of the length.
    return @intCast(path_off + std.mem.sliceTo(&un.path, 0).len + 1);
}

pub fn getSockAddrLen(addr: zio.net.Address) zio.os.net.socklen_t {
    return switch (addr.any.family) {
        zio.os.net.AF.INET => @sizeOf(zio.os.net.sockaddr.in),
        zio.os.net.AF.INET6 => @sizeOf(zio.os.net.sockaddr.in6),
        zio.os.net.AF.UNIX => if (zio.os.net.has_unix_sockets) getUnixSockAddrLen(addr.unix.un) else unreachable,
        else => unreachable,
    };
}

fn getErrorWithTimeout(timer: ?zio.ev.Timer, err: anyerror) anyerror {
    if (err == error.Canceled and timer != null) {
        timer.?.getResult() catch |time_err|
            return time_err;
        return error.Timeout;
    }
    return err;
}

fn getTimeoutMs(L: *VM.lua.State, idx: i32) !?u64 {
    const timeout = try L.Zcheckvalue(?f64, idx, "invalid timeout") orelse return null;
    if (timeout <= 0 or std.math.isNan(timeout))
        return L.Zerror("timeout must be greater than 0");
    const raw_ms = @trunc(timeout * std.time.ms_per_s);
    if (raw_ms >= @as(f64, @floatFromInt(std.math.maxInt(u64))))
        return L.Zerror("timeout too large");
    const ms: u64 = @intFromFloat(raw_ms);
    if (ms == 0)
        return L.Zerror("timeout must be greater than 0");
    return ms;
}

fn asyncCallback(loop: *zio.ev.Loop, completion: *zio.ev.Completion) void {
    const async: *Scheduler.Async = Scheduler.Async.fromCompletion(completion);
    const scheduler: *Scheduler = @alignCast(@fieldParentPtr("loop", loop));
    defer async.deinit(scheduler);

    const L = async.ref.value;

    const socket: *Socket = @ptrCast(@alignCast(completion.userdata));

    socket.staged.remove(async);
    if (socket.state.pending_close and socket.staged.list.first == null) {
        socket.state.pending_close = false;
        socket.socket.close();
    }
    socket.ref.deref(L);

    switch (async.op) {
        inline .net_send,
        .net_send_to,
        => |*e| {
            for (&e.buffer) |b| b.derefUnretained(L);

            if (L.status() != .Yield)
                return;

            const bytes = e.op_work.getResult() catch |err| {
                L.pushunsigned(0);
                L.pushlstring(@errorName(getErrorWithTimeout(e.op_timeout, err))) catch |oom|
                    return Scheduler.resumeStateError(L, null, oom) catch {};
                _ = Scheduler.resumeState(L, null, 2) catch {};
                return;
            };

            L.pushunsigned(@truncate(bytes));
            _ = Scheduler.resumeState(L, null, 1) catch {};
        },
        .net_recv,
        => |*e| {
            e.buffer_ref.deref(L);

            if (L.status() != .Yield)
                return;

            const bytes = e.op_work.getResult() catch |err| {
                L.pushunsigned(0);
                L.pushlstring(@errorName(getErrorWithTimeout(e.op_timeout, err))) catch |oom|
                    return Scheduler.resumeStateError(L, null, oom) catch {};
                _ = Scheduler.resumeState(L, null, 2) catch {};
                return;
            };

            L.pushunsigned(@truncate(bytes));
            _ = Scheduler.resumeState(L, null, 1) catch {};
        },
        .net_recv_from => |*e| {
            e.buffer_ref.deref(L);

            if (L.status() != .Yield)
                return;

            const len = e.op_work.getResult() catch |err| {
                L.pushunsigned(0);
                L.pushnil();
                L.pushlstring(@errorName(getErrorWithTimeout(e.op_timeout, err))) catch |oom|
                    return Scheduler.resumeStateError(L, null, oom) catch {};
                _ = Scheduler.resumeState(L, null, 3) catch {};
                return;
            };

            L.pushunsigned(@intCast(len));
            pushAddress(L, .fromPosix(&e.addr.any, e.addr_len)) catch |err| {
                L.pop(1);
                return Scheduler.resumeStateError(L, null, err) catch {};
            };
            _ = Scheduler.resumeState(L, null, 2) catch {};
        },
        .net_accept => |*e| {
            const handle = e.op_work.getResult() catch |err| {
                if (L.status() != .Yield)
                    return;
                return Scheduler.resumeStateError(L, null, getErrorWithTimeout(e.op_timeout, err)) catch {};
            };

            const accepted: zio.net.Socket = .{
                .handle = handle,
                .address = .fromPosix(&e.addr.any, e.addr_len),
            };
            if (L.status() != .Yield) {
                accepted.close();
                return;
            }

            _ = create(L, accepted, .{ .connected = true }) catch |err| {
                accepted.close();
                return Scheduler.resumeStateError(L, null, err) catch {};
            };

            _ = Scheduler.resumeState(L, null, 1) catch {};
        },
        .net_connect => |*e| {
            e.op_work.getResult() catch |err| {
                if (L.status() != .Yield)
                    return;
                return Scheduler.resumeStateError(L, null, getErrorWithTimeout(e.op_timeout, err)) catch {};
            };

            socket.state.connected = true;
            socket.socket.address = e.addr;

            if (L.status() != .Yield)
                return;

            _ = Scheduler.resumeState(L, null, 0) catch {};
        },
        inline .net_listen,
        .net_bind,
        .net_shutdown,
        => |*e, T| {
            e.op.getResult() catch |err| {
                if (L.status() != .Yield)
                    return;
                return Scheduler.resumeStateError(L, null, err) catch {};
            };

            switch (T) {
                .net_listen => socket.state.listening = true,
                .net_bind => {
                    socket.state.binded = true;
                    socket.socket.address = e.addr;
                },
                else => {},
            }

            if (L.status() != .Yield)
                return;

            _ = Scheduler.resumeState(L, null, 0) catch {};
        },
        .net_close => |*e| {
            e.op.getResult() catch |err| switch (err) {
                error.Canceled => socket.socket.close(),
            };

            if (L.status() != .Yield)
                return;

            if (e.canceled)
                _ = scheduler.deferThread(.take(&async.ref), null, 0) catch {}
            else
                _ = Scheduler.resumeState(L, null, 0) catch {};
        },
        else => unreachable,
    }
}

pub fn startAsync(self: *Socket, async: *Scheduler.Async, L: *VM.lua.State, scheduler: *Scheduler) void {
    self.ref.ref(L, 1);

    const common: *Scheduler.Async.Operation.Common = @ptrCast(@alignCast(&async.op));

    common.op.c.userdata = @ptrCast(@alignCast(self));
    common.op.c.callback = asyncCallback;

    self.staged.append(async);
    scheduler.loop.add(&common.op.c);
}

pub fn lua_send(self: *Socket, L: *VM.lua.State) !i32 {
    switch (self.state.top()) {
        .closed => return L.Zerror("socket closed"),
        .connected => {},
        else => return L.Zerror("socket not connected"),
    }
    if (!L.isyieldable())
        return L.Zyielderror();
    const buf = Scripting.getControlledBuffer(L, []const u8, 2) catch |err| switch (err) {
        error.NoSpace => {
            L.pushnumber(0);
            return 1;
        },
        else => return err,
    };
    const timeout_ms = try getTimeoutMs(L, 5);

    const scheduler = Scheduler.fromState(L);

    const async = try scheduler.createAsync();

    async.* = .{
        .ref = .init(L),
        .op = .{
            .net_send = .{
                .op = .init(.race),
            },
        },
    };

    const send = &async.op.net_send;

    send.buffer[0] = .init(L, 2);

    send.op_work = .init(self.socket.handle, .fromSlice(buf, &send.iovec), .{});

    send.op.add(&send.op_work.c);
    if (timeout_ms) |ms| {
        send.op_timeout = .init(.fromMilliseconds(ms));
        send.op.add(&send.op_timeout.?.c);
    }

    self.startAsync(async, L, scheduler);

    return L.yield(0) catch unreachable;
}

pub fn lua_sendVec(self: *Socket, L: *VM.lua.State) !i32 {
    switch (self.state.top()) {
        .closed => return L.Zerror("socket closed"),
        .connected => {},
        else => return L.Zerror("socket not connected"),
    }
    if (!L.isyieldable())
        return L.Zyielderror();

    const size = @typeInfo(@FieldType(Scheduler.Async.Operation.NetSend, "buffer")).array.len;
    var slices: [size][]const u8 = undefined;
    var refs: [size]Scripting.Reference = @splat(.empty);
    const amount = try Scripting.collectVec(L, 2, &slices, &refs);
    errdefer for (refs[0..amount]) |r| r.derefUnretained(L);
    if (amount == 0) {
        L.pushnumber(0);
        return 1;
    }

    const timeout_ms = try getTimeoutMs(L, 3);

    const scheduler = Scheduler.fromState(L);

    const async = try scheduler.createAsync();

    async.* = .{
        .ref = .init(L),
        .op = .{
            .net_send = .{
                .op = .init(.race),
                .buffer = refs,
            },
        },
    };

    const send = &async.op.net_send;

    send.op_work = .init(self.socket.handle, .fromSlices(slices[0..amount], &send.iovec), .{});

    send.op.add(&send.op_work.c);
    if (timeout_ms) |ms| {
        send.op_timeout = .init(.fromMilliseconds(ms));
        send.op.add(&send.op_timeout.?.c);
    }

    self.startAsync(async, L, scheduler);

    return L.yield(0) catch unreachable;
}

pub fn lua_sendToAddress(self: *Socket, L: *VM.lua.State) !i32 {
    switch (self.state.top()) {
        .closed => return L.Zerror("socket closed"),
        .connected => return L.Zerror("socket has peer"),
        .listening => return L.Zerror("socket is listening"),
        .binded, .nothing => {},
    }
    if (!L.isyieldable())
        return L.Zyielderror();

    const address_ip = try L.Zcheckvalue([:0]const u8, 2, "invalid address");
    const port = try L.Zcheckvalue(u32, 3, "invalid port");
    if (port > std.math.maxInt(u16))
        return L.Zerror("port out of range");

    const address = zio.net.IpAddress.parseIp(address_ip, @intCast(port)) catch
        return L.Zerrorf("invalid IP address '{s}'", .{address_ip});

    const buf = Scripting.getControlledBuffer(L, []const u8, 4) catch |err| switch (err) {
        error.NoSpace => {
            L.pushnumber(0);
            return 1;
        },
        else => return err,
    };
    const timeout_ms = try getTimeoutMs(L, 7);

    const scheduler = Scheduler.fromState(L);

    const async = try scheduler.createAsync();

    async.* = .{
        .ref = .init(L),
        .op = .{
            .net_send_to = .{
                .op = .init(.race),
                .addr = .{ .ip = address },
            },
        },
    };

    const send_to = &async.op.net_send_to;

    send_to.buffer[0] = .init(L, 4);

    send_to.op_work = .init(self.socket.handle, .fromSlice(buf, &send_to.iovec), .{}, &send_to.addr.any, getSockAddrLen(send_to.addr));

    send_to.op.add(&send_to.op_work.c);
    if (timeout_ms) |ms| {
        send_to.op_timeout = .init(.fromMilliseconds(ms));
        send_to.op.add(&send_to.op_timeout.?.c);
    }

    self.startAsync(async, L, scheduler);

    return L.yield(0) catch unreachable;
}

pub fn lua_sendToUnix(self: *Socket, L: *VM.lua.State) !i32 {
    if (comptime !zio.os.net.has_unix_sockets)
        return L.Zerror("unix sockets not supported");
    switch (self.state.top()) {
        .closed => return L.Zerror("socket closed"),
        .connected => return L.Zerror("socket has peer"),
        .listening => return L.Zerror("socket is listening"),
        .binded, .nothing => {},
    }
    if (!L.isyieldable())
        return L.Zyielderror();

    const path = try L.Zcheckvalue([:0]const u8, 2, "invalid path");

    const address = zio.net.UnixAddress.init(path) catch |err| switch (err) {
        error.NameTooLong => return L.Zerror("unix socket path too long"),
    };

    const buf = Scripting.getControlledBuffer(L, []const u8, 3) catch |err| switch (err) {
        error.NoSpace => {
            L.pushnumber(0);
            return 1;
        },
        else => return err,
    };
    const timeout_ms = try getTimeoutMs(L, 6);

    const scheduler = Scheduler.fromState(L);

    const async = try scheduler.createAsync();

    async.* = .{
        .ref = .init(L),
        .op = .{
            .net_send_to = .{
                .op = .init(.race),
                .addr = .{ .unix = address },
            },
        },
    };

    const send_to = &async.op.net_send_to;

    send_to.buffer[0] = .init(L, 3);

    send_to.op_work = .init(self.socket.handle, .fromSlice(buf, &send_to.iovec), .{}, &send_to.addr.any, getSockAddrLen(send_to.addr));

    send_to.op.add(&send_to.op_work.c);
    if (timeout_ms) |ms| {
        send_to.op_timeout = .init(.fromMilliseconds(ms));
        send_to.op.add(&send_to.op_timeout.?.c);
    }

    self.startAsync(async, L, scheduler);

    return L.yield(0) catch unreachable;
}

pub fn lua_recv(self: *Socket, L: *VM.lua.State) !i32 {
    switch (self.state.top()) {
        .closed => return L.Zerror("socket closed"),
        .connected => {},
        else => return L.Zerror("socket not connected"),
    }
    if (!L.isyieldable())
        return L.Zyielderror();
    const buf = Scripting.getControlledBuffer(L, []u8, 2) catch |err| switch (err) {
        error.NoSpace => {
            L.pushnumber(0);
            return 1;
        },
        else => return err,
    };
    const timeout_ms = try getTimeoutMs(L, 5);

    const scheduler = Scheduler.fromState(L);

    const async = try scheduler.createAsync();

    async.* = .{
        .ref = .init(L),
        .op = .{
            .net_recv = .{
                .op = .init(.race),
                .buffer_ref = .init(L, 2),
            },
        },
    };

    const recv = &async.op.net_recv;

    recv.op_work = .init(self.socket.handle, .fromSlice(buf, &recv.iovec), .{});

    recv.op.add(&recv.op_work.c);
    if (timeout_ms) |ms| {
        recv.op_timeout = .init(.fromMilliseconds(ms));
        recv.op.add(&recv.op_timeout.?.c);
    }

    self.startAsync(async, L, scheduler);

    return L.yield(0) catch unreachable;
}

pub fn lua_recvFrom(self: *Socket, L: *VM.lua.State) !i32 {
    switch (self.state.top()) {
        .closed => return L.Zerror("socket closed"),
        .connected => return L.Zerror("socket has peer"),
        .listening => return L.Zerror("socket is listening"),
        .binded, .nothing => {},
    }
    if (!L.isyieldable())
        return L.Zyielderror();

    const buf = Scripting.getControlledBuffer(L, []u8, 2) catch |err| switch (err) {
        error.NoSpace => {
            L.pushnumber(0);
            return 1;
        },
        else => return err,
    };
    const timeout_ms = try getTimeoutMs(L, 5);

    const scheduler = Scheduler.fromState(L);

    const async = try scheduler.createAsync();

    async.* = .{
        .ref = .init(L),
        .op = .{
            .net_recv_from = .{
                .op = .init(.race),
                .addr_len = @sizeOf(zio.net.Address),
                .buffer_ref = .init(L, 2),
            },
        },
    };

    const recv_from = &async.op.net_recv_from;

    recv_from.op_work = .init(self.socket.handle, .fromSlice(buf, &recv_from.iovec), .{}, &recv_from.addr.any, &recv_from.addr_len);

    recv_from.op.add(&recv_from.op_work.c);
    if (timeout_ms) |ms| {
        recv_from.op_timeout = .init(.fromMilliseconds(ms));
        recv_from.op.add(&recv_from.op_timeout.?.c);
    }

    self.startAsync(async, L, scheduler);

    return L.yield(0) catch unreachable;
}

pub fn lua_accept(self: *Socket, L: *VM.lua.State) !i32 {
    switch (self.state.top()) {
        .closed => return L.Zerror("socket closed"),
        .connected => return L.Zerror("socket already connected"),
        .nothing => return L.Zerror("socket not binded"),
        .binded => return L.Zerror("socket not listening"),
        .listening => {},
    }
    if (!L.isyieldable())
        return L.Zyielderror();

    const timeout_ms = try getTimeoutMs(L, 2);

    const scheduler = Scheduler.fromState(L);

    const async = try scheduler.createAsync();

    async.* = .{
        .ref = .init(L),
        .op = .{
            .net_accept = .{
                .op = .init(.race),
                .addr_len = @sizeOf(zio.net.Address),
            },
        },
    };

    const accept = &async.op.net_accept;

    accept.op_work = .init(self.socket.handle, &accept.addr.any, &accept.addr_len);
    accept.op.add(&accept.op_work.c);
    if (timeout_ms) |ms| {
        accept.op_timeout = .init(.fromMilliseconds(ms));
        accept.op.add(&accept.op_timeout.?.c);
    }

    self.startAsync(async, L, scheduler);

    return L.yield(0) catch unreachable;
}

pub fn lua_connectAddress(self: *Socket, L: *VM.lua.State) !i32 {
    switch (self.state.top()) {
        .closed => return L.Zerror("socket closed"),
        .connected => return L.Zerror("socket already connected"),
        .listening => return L.Zerror("socket already listening"),
        .nothing, .binded => {},
    }
    if (!L.isyieldable())
        return L.Zyielderror();

    const address_ip = try L.Zcheckvalue([:0]const u8, 2, null);
    const port = try L.Zcheckvalue(u32, 3, null);
    if (port > std.math.maxInt(u16))
        return L.Zerror("port out of range");
    const timeout_ms = try getTimeoutMs(L, 4);

    const address = zio.net.IpAddress.parseIp(address_ip, @intCast(port)) catch
        return L.Zerrorf("invalid IP address '{s}'", .{address_ip});

    const scheduler = Scheduler.fromState(L);

    const async = try scheduler.createAsync();

    async.* = .{
        .ref = .init(L),
        .op = .{
            .net_connect = .{
                .op = .init(.race),
                .addr = .{ .ip = address },
            },
        },
    };

    const connect = &async.op.net_connect;

    connect.op_work = .init(self.socket.handle, &connect.addr.any, getSockAddrLen(connect.addr));
    connect.op.add(&connect.op_work.c);
    if (timeout_ms) |ms| {
        connect.op_timeout = .init(.fromMilliseconds(ms));
        connect.op.add(&connect.op_timeout.?.c);
    }

    self.startAsync(async, L, scheduler);

    return L.yield(0) catch unreachable;
}

pub fn lua_connectUnix(self: *Socket, L: *VM.lua.State) !i32 {
    if (comptime !zio.os.net.has_unix_sockets)
        return L.Zerror("unix sockets not supported");
    switch (self.state.top()) {
        .closed => return L.Zerror("socket closed"),
        .connected => return L.Zerror("socket already connected"),
        .listening => return L.Zerror("socket already listening"),
        .nothing, .binded => {},
    }
    if (!L.isyieldable())
        return L.Zyielderror();

    const path = try L.Zcheckvalue([:0]const u8, 2, null);
    const timeout_ms = try getTimeoutMs(L, 3);

    const address = zio.net.UnixAddress.init(path) catch |err| switch (err) {
        error.NameTooLong => return L.Zerror("unix socket path too long"),
    };

    const scheduler = Scheduler.fromState(L);

    const async = try scheduler.createAsync();

    async.* = .{
        .ref = .init(L),
        .op = .{
            .net_connect = .{
                .op = .init(.race),
                .addr = .{ .unix = address },
            },
        },
    };

    const connect = &async.op.net_connect;

    connect.op_work = .init(self.socket.handle, &connect.addr.any, getSockAddrLen(connect.addr));
    connect.op.add(&connect.op_work.c);
    if (timeout_ms) |ms| {
        connect.op_timeout = .init(.fromMilliseconds(ms));
        connect.op.add(&connect.op_timeout.?.c);
    }

    self.startAsync(async, L, scheduler);

    return L.yield(0) catch unreachable;
}

pub fn lua_listen(self: *Socket, L: *VM.lua.State) !i32 {
    switch (self.state.top()) {
        .closed => return L.Zerror("socket closed"),
        .connected => return L.Zerror("socket already connected"),
        .listening => return L.Zerror("socket already listening"),
        .nothing => return L.Zerror("socket not binded"),
        .binded => {},
    }
    const backlog = L.Loptunsigned(2, 128);
    if (backlog > std.math.maxInt(u31))
        return L.Zerror("backlog too large");

    if (!L.isyieldable()) {
        // [SYNC]
        try self.socket.listen(@intCast(backlog));
        self.state.listening = true;
        return 0;
    }

    // [ASYNC]
    const scheduler = Scheduler.fromState(L);

    const async = try scheduler.createAsync();

    async.* = .{
        .ref = .init(L),
        .op = .{
            .net_listen = .{
                .op = .init(self.socket.handle, @intCast(backlog)),
            },
        },
    };

    self.startAsync(async, L, scheduler);

    return L.yield(0) catch unreachable;
}

pub fn lua_bindAddress(self: *Socket, L: *VM.lua.State) !i32 {
    switch (self.state.top()) {
        .closed => return L.Zerror("socket closed"),
        .connected => return L.Zerror("socket already connected"),
        .listening => return L.Zerror("socket already listening"),
        .binded => return L.Zerror("socket already binded"),
        .nothing => {},
    }

    const address_ip = try L.Zcheckvalue([:0]const u8, 2, null);
    const port = try L.Zcheckvalue(u32, 3, null);
    if (port > std.math.maxInt(u16))
        return L.Zerror("port out of range");

    const address = zio.net.IpAddress.parseIp(address_ip, @intCast(port)) catch
        return L.Zerrorf("invalid IP address '{s}'", .{address_ip});

    if (!L.isyieldable()) {
        // [SYNC]
        try self.socket.bind(.{ .ip = address });
        self.state.binded = true;
        return 0;
    }
    const scheduler = Scheduler.fromState(L);

    const async = try scheduler.createAsync();

    async.* = .{
        .ref = .init(L),
        .op = .{
            .net_bind = .{
                .addr = .{ .ip = address },
                .addr_len = getSockAddrLen(.{ .ip = address }),
            },
        },
    };

    const bind = &async.op.net_bind;

    bind.op = .init(self.socket.handle, &bind.addr.any, &bind.addr_len);

    self.startAsync(async, L, scheduler);

    return L.yield(0) catch unreachable;
}

pub fn lua_bindUnix(self: *Socket, L: *VM.lua.State) !i32 {
    if (comptime !zio.os.net.has_unix_sockets)
        return L.Zerror("unix sockets not supported");

    switch (self.state.top()) {
        .closed => return L.Zerror("socket closed"),
        .connected => return L.Zerror("socket already connected"),
        .listening => return L.Zerror("socket already listening"),
        .binded => return L.Zerror("socket already binded"),
        .nothing => {},
    }

    const path = try L.Zcheckvalue([:0]const u8, 2, null);

    const address = zio.net.UnixAddress.init(path) catch |err| switch (err) {
        error.NameTooLong => return L.Zerror("unix socket path too long"),
    };

    if (!L.isyieldable()) {
        // [SYNC]
        try self.socket.bind(.{ .unix = address });
        self.state.binded = true;
        return 0;
    }

    // [ASYNC]
    const scheduler = Scheduler.fromState(L);

    const async = try scheduler.createAsync();

    async.* = .{
        .ref = .init(L),
        .op = .{
            .net_bind = .{
                .addr = .{ .unix = address },
                .addr_len = getSockAddrLen(.{ .unix = address }),
            },
        },
    };

    const bind = &async.op.net_bind;

    bind.op = .init(self.socket.handle, &bind.addr.any, &bind.addr_len);

    self.startAsync(async, L, scheduler);

    return L.yield(0) catch unreachable;
}

pub fn lua_setReuseAddress(self: *Socket, L: *VM.lua.State) !i32 {
    if (self.state.closed)
        return L.Zerror("socket closed");
    const reuse = try L.Zcheckvalue(bool, 2, null);
    try self.socket.setReuseAddress(reuse);
    return 0;
}

pub fn lua_setReusePort(self: *Socket, L: *VM.lua.State) !i32 {
    if (self.state.closed)
        return L.Zerror("socket closed");
    if (comptime builtin.os.tag == .windows)
        return 0;
    const reuse = try L.Zcheckvalue(bool, 2, null);
    try self.socket.setReusePort(reuse);
    return 0;
}

pub fn lua_setKeepAlive(self: *Socket, L: *VM.lua.State) !i32 {
    if (self.state.closed)
        return L.Zerror("socket closed");
    const keep_alive = try L.Zcheckvalue(bool, 2, null);
    try self.socket.setKeepAlive(keep_alive);
    return 0;
}

pub fn lua_setNoDelay(self: *Socket, L: *VM.lua.State) !i32 {
    if (self.state.closed)
        return L.Zerror("socket closed");
    const no_delay = try L.Zcheckvalue(bool, 2, null);
    try self.socket.setNoDelay(no_delay);
    return 0;
}

pub fn lua_setSendBufferSize(self: *Socket, L: *VM.lua.State) !i32 {
    if (self.state.closed)
        return L.Zerror("socket closed");
    const size = try L.Zcheckvalue(u32, 2, null);
    try self.socket.setSendBufferSize(size);
    return 0;
}

pub fn lua_setReceiveBufferSize(self: *Socket, L: *VM.lua.State) !i32 {
    if (self.state.closed)
        return L.Zerror("socket closed");
    const size = try L.Zcheckvalue(u32, 2, null);
    try self.socket.setReceiveBufferSize(size);
    return 0;
}

pub fn lua_getSendBufferSize(self: *Socket, L: *VM.lua.State) !i32 {
    if (self.state.closed)
        return L.Zerror("socket closed");
    const size = try self.socket.getSendBufferSize();
    L.pushnumber(@floatFromInt(size));
    return 1;
}

pub fn lua_getReceiveBufferSize(self: *Socket, L: *VM.lua.State) !i32 {
    if (self.state.closed)
        return L.Zerror("socket closed");
    const size = try self.socket.getReceiveBufferSize();
    L.pushnumber(@floatFromInt(size));
    return 1;
}

pub fn lua_shutdown(self: *Socket, L: *VM.lua.State) !i32 {
    switch (self.state.top()) {
        .closed => return L.Zerror("socket closed"),
        else => {},
    }

    const HowMap = comptime Scripting.createEnumMap(zio.os.net.ShutdownHow);
    const how = HowMap.get(try L.Zcheckvalue([:0]const u8, 2, null)) orelse return L.Zerror("invalid shutdown how option");

    if (!L.isyieldable()) {
        // [SYNC]
        try self.socket.shutdown(how);
        return 0;
    }

    // [ASYNC]
    const scheduler = Scheduler.fromState(L);

    const async = try scheduler.createAsync();

    async.* = .{
        .ref = .init(L),
        .op = .{
            .net_shutdown = .{ .op = .init(self.socket.handle, how) },
        },
    };

    self.startAsync(async, L, scheduler);

    return L.yield(0) catch unreachable;
}

pub fn lua_close(self: *Socket, L: *VM.lua.State) !i32 {
    if (!self.state.closed) {
        const scheduler = Scheduler.fromState(L);

        const canceled = blk: {
            var node = self.staged.list.first;
            const had = node != null;
            while (node) |n| {
                node = n.next;
                const async: *Scheduler.Async = @alignCast(@fieldParentPtr("node", n));
                const common: *Scheduler.Async.Operation.Common = @ptrCast(@alignCast(&async.op));
                scheduler.loop.cancel(&common.op.c);
            }
            break :blk had;
        };

        if (!L.isyieldable()) {
            // [SYNC]
            self.state.closed = true;
            if (self.staged.list.first != null) {
                self.state.pending_close = true;
                return 0;
            }
            self.socket.close();
            return 0;
        }

        // [ASYNC]
        const async = try scheduler.createAsync();

        self.state.closed = true;

        async.* = .{
            .ref = .init(L),
            .op = .{
                .net_close = .{
                    .op = .init(self.socket.handle),
                    .canceled = canceled,
                },
            },
        };

        self.startAsync(async, L, scheduler);

        return L.yield(0) catch unreachable;
    }
    return 0;
}

pub fn lua_direct_open(self: *Socket, res: *VM.lobject.TValue) void {
    res.setbvalue(!self.state.closed);
}

pub fn lua_address(self: *Socket, L: *VM.lua.State) !i32 {
    switch (self.state.top()) {
        .nothing,
        .closed,
        => {
            L.pushnil();
            return 1;
        },
        else => {},
    }

    try pushAddress(L, self.socket.address);

    return 1;
}

pub fn lua_localAddress(self: *Socket, L: *VM.lua.State) !i32 {
    if (self.state.closed)
        return L.Zerror("socket closed");

    var addr: zio.net.Address = undefined;
    var addr_len: zio.os.net.socklen_t = @sizeOf(zio.net.Address);
    try zio.os.net.getsockname(self.socket.handle, &addr.any, &addr_len);
    try pushAddress(L, .fromPosix(&addr.any, addr_len));
    return 1;
}

pub fn lua_peerAddress(self: *Socket, L: *VM.lua.State) !i32 {
    if (self.state.closed)
        return L.Zerror("socket closed");

    var addr: zio.net.Address = undefined;
    var addr_len: zio.os.net.socklen_t = @sizeOf(zio.net.Address);
    switch (comptime builtin.os.tag) {
        .windows => {
            const WinApi = struct {
                pub extern "ws2_32" fn getpeername(
                    s: zio.os.net.fd_t,
                    name: *zio.os.net.sockaddr,
                    namelen: *i32,
                ) callconv(.winapi) i32;
            };
            const rc = WinApi.getpeername(self.socket.handle, &addr.any, @ptrCast(&addr_len));
            if (rc != 0)
                return error.NotConnected;
        },
        else => {
            const rc = std.posix.system.getpeername(self.socket.handle, &addr.any, &addr_len);
            if (std.posix.errno(rc) != .SUCCESS)
                return error.NotConnected;
        },
    }
    try pushAddress(L, .fromPosix(&addr.any, addr_len));
    return 1;
}

pub fn __dtor(_: *VM.lua.State, self: *Socket) void {
    if (!self.state.closed)
        self.socket.close();
}

pub fn create(L: *VM.lua.State, value: zio.net.Socket, state: State) !*Socket {
    const self = try L.newuserdatataggedwithmetatable(Socket, OBJECT_TAG);
    self.* = .{
        .state = state,
        .socket = value,
    };
    return self;
}
