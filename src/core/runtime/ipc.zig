const std = @import("std");
const builtin = @import("builtin");
const luau = @import("luau");

const Zune = @import("zune");

pub const VERSION: u16 = 1;
pub const HEADER_BYTES: usize = 9;
pub const MAX_FRAME_BYTES: usize = 1 << 20;

pub fn PlatformSupported() ?Zune.PlatformSupportKind {
    return switch (comptime builtin.os.tag) {
        .linux, .macos, .windows, .freebsd, .openbsd, .netbsd => .Full,
        else => null,
    };
}

pub const Opcode = enum(u8) {
    hello = 0x01,
    ack = 0x02,
    result = 0x03,
    @"error" = 0x04,

    run = 0x10,
    set_breakpoints = 0x11,
    set_exception_breakpoints = 0x12,
    @"continue" = 0x13,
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
};

pub const Mode = enum(u8) {
    run = 0,
    debug = 1,
};

pub const ErrorCode = enum(u8) {
    invalid_state = 1,
    unsupported = 2,
    invalid_payload = 3,
    unknown_opcode = 4,
    internal = 5,
};

pub const MemoryFlags = packed struct(u8) {
    detail: bool = false,
    collect_gc: bool = false,
    reserved: u6 = 0,

    pub fn fromByte(value: u8) error{InvalidPayload}!MemoryFlags {
        const flags: MemoryFlags = @bitCast(value);
        if (flags.reserved != 0 or (flags.collect_gc and !flags.detail))
            return error.InvalidPayload;
        return flags;
    }
};

pub const Scope = enum(u8) {
    locals = 0,
    params = 1,
    upvalues = 2,
    globals = 3,
};

pub const ValueKind = enum(u8) {
    nil = 0,
    boolean = 1,
    number = 2,
    string = 3,
    buffer = 4,
    vector = 5,
};

pub const Frame = struct {
    opcode: u8,
    request_id: u32,
    payload: []u8,

    pub fn deinit(self: Frame, allocator: std.mem.Allocator) void {
        allocator.free(self.payload);
    }
};

pub const Decoder = struct {
    data: []const u8,
    at: usize = 0,

    pub fn take(self: *Decoder, len: usize) error{InvalidPayload}![]const u8 {
        if (len > self.data.len - self.at)
            return error.InvalidPayload;
        const data = self.data[self.at .. self.at + len];
        self.at += len;
        return data;
    }

    pub fn takeInt(self: *Decoder, comptime T: type) error{InvalidPayload}!T {
        const data = try self.take(@sizeOf(T));
        return std.mem.readInt(T, data[0..@sizeOf(T)], .little);
    }

    pub fn remaining(self: Decoder) []const u8 {
        return self.data[self.at..];
    }

    pub fn expectEnd(self: Decoder) error{InvalidPayload}!void {
        if (self.at != self.data.len)
            return error.InvalidPayload;
    }
};

pub const Target = struct {
    runtime_id: u32,
    pause_id: u32,

    pub fn decode(decoder: *Decoder) error{InvalidPayload}!Target {
        return .{
            .runtime_id = try decoder.takeInt(u32),
            .pause_id = try decoder.takeInt(u32),
        };
    }
};

pub const VarPath = struct {
    pub const MAX_DEPTH: usize = 64;

    scope: Scope,
    level: i32,
    len: u8,
    ids: [MAX_DEPTH]u32,

    pub fn slice(self: *const VarPath) []const u32 {
        return self.ids[0..self.len];
    }

    pub fn decode(decoder: *Decoder) error{InvalidPayload}!VarPath {
        const scope = std.enums.fromInt(Scope, try decoder.takeInt(u8)) orelse return error.InvalidPayload;
        const level = try decoder.takeInt(i32);
        const len = try decoder.takeInt(u8);
        if (level < 0 or len > MAX_DEPTH)
            return error.InvalidPayload;
        var path: VarPath = .{
            .scope = scope,
            .level = level,
            .len = len,
            .ids = undefined,
        };
        for (path.ids[0..len], 0..) |*id, i| {
            id.* = try decoder.takeInt(u32);
            if ((i == 0 and id.* == 0) or id.* > std.math.maxInt(i32))
                return error.InvalidPayload;
        }
        return path;
    }
};

pub const ProcessMemory = struct {
    rss_bytes: ?u64 = null,
    virtual_bytes: ?u64 = null,
};

pub fn processMemory() !ProcessMemory {
    const usage = @import("../standard/platform/memory.zig").getProcessMemoryUsage(Zune.io()) catch |err| switch (err) {
        error.UnsupportedPlatform => return .{},
        else => return err,
    };
    return .{
        .rss_bytes = usage.rss,
        .virtual_bytes = usage.virtual,
    };
}

pub fn writeJsonString(writer: *std.Io.Writer, bytes: []const u8) !void {
    try writer.writeByte('"');
    var i: usize = 0;
    while (i < bytes.len) {
        const c = bytes[i];
        switch (c) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            0x00...0x08, 0x0b, 0x0c, 0x0e...0x1f => try writer.print("\\u{x:04}", .{c}),
            0x20...0x21, 0x23...0x5b, 0x5d...0x7f => try writer.writeByte(c),
            else => {
                const n = std.unicode.utf8ByteSequenceLength(c) catch 0;
                if (n > 0 and i + n <= bytes.len and std.unicode.utf8ValidateSlice(bytes[i .. i + n])) {
                    try writer.writeAll(bytes[i .. i + n]);
                    i += n;
                    continue;
                }
                try writer.print("\\u{x:04}", .{c});
            },
        }
        i += 1;
    }
    try writer.writeByte('"');
}

fn writeHeader(writer: *std.Io.Writer, opcode: Opcode, request_id: u32, payload_len: usize) !void {
    if (payload_len > MAX_FRAME_BYTES)
        return error.FrameTooLarge;

    try writer.writeByte(@backingInt(opcode));
    try writer.writeInt(u32, request_id, .little);
    try writer.writeInt(u32, @intCast(payload_len), .little);
}

fn currentProcessId() u64 {
    return switch (comptime builtin.os.tag) {
        .windows => std.os.windows.GetCurrentProcessId(),
        .linux, .macos, .freebsd, .openbsd, .netbsd => @intCast(std.c.getpid()),
        else => 0,
    };
}

fn writeHello(writer: *std.Io.Writer, mode: Mode) void {
    writer.writeInt(u16, VERSION, .little) catch unreachable;
    writer.writeByte(@backingInt(mode)) catch unreachable;
    writer.writeInt(u64, currentProcessId(), .little) catch unreachable;
    writer.writeInt(u16, luau.LUAU_VERSION.major, .little) catch unreachable;
    writer.writeInt(u16, luau.LUAU_VERSION.minor, .little) catch unreachable;
    writer.writeInt(u16, @intCast(Zune.VERSION_STR.len), .little) catch unreachable;
    writer.writeAll(Zune.VERSION_STR) catch unreachable;
}

pub const Session = struct {
    server: ?std.Io.net.Server = null,
    stream: ?std.Io.net.Stream = null,
    stream_id: std.atomic.Value(u32) = .init(0),
    read_id: std.atomic.Value(u32) = .init(0),
    reader: ?std.Io.Future(void) = null,
    allocator: std.mem.Allocator = undefined,
    inbox: std.ArrayList(u8) = .empty,
    inbox_at: usize = 0,
    inbox_mutex: std.Io.Mutex = .init,
    inbox_ready: std.Io.Condition = .init,

    inbox_seq: std.atomic.Value(u32) = .init(0),
    poke_pending: std.atomic.Value(bool) = .init(false),
    closing: std.atomic.Value(bool) = .init(false),

    send_mutex: std.Io.Mutex = .init,
    pump_error: ?anyerror = null,
    wake_ctx: *anyopaque = undefined,
    wake_fn: ?*const fn (*anyopaque) void = null,
    mode: Mode = .run,
    state: std.atomic.Value(State) = .init(.closed),

    snapshot_sequence: std.atomic.Value(u32) = .init(0),

    pub const State = enum(u8) {
        configured,
        running,
        paused,
        exited,
        closed,
    };

    pub fn init(self: *Session, allocator: std.mem.Allocator, port: u16, mode: Mode) !void {
        self.* = .{
            .allocator = allocator,
            .mode = mode,
        };

        const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", port);
        const stream = try address.connect(Zune.io(), .{ .mode = .stream });
        self.stream = stream;
        self.state.store(if (mode == .debug) .configured else .running, .release);
        errdefer {
            stream.close(Zune.io());
            self.stream = null;
            self.state.store(.closed, .release);
        }
        self.reader = try Zune.io().concurrent(receive, .{self});
    }

    pub fn initListen(self: *Session, allocator: std.mem.Allocator, port: u16) !void {
        self.* = .{
            .allocator = allocator,
            .mode = .run,
        };

        const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", port);
        self.server = try address.listen(Zune.io(), .{ .reuse_address = true });
        self.state.store(.running, .release);
    }

    pub fn startAccept(self: *Session) !void {
        std.debug.assert(self.server != null);
        self.reader = try Zune.io().concurrent(acceptLoop, .{self});
    }

    pub fn isListen(self: *const Session) bool {
        return self.server != null;
    }

    pub fn deinit(self: *Session) void {
        if (self.state.swap(.closed, .acq_rel) == .closed)
            return;
        self.clearWake();

        self.send_mutex.lockUncancelable(Zune.io());
        self.closing.store(true, .release);
        if (self.stream) |stream|
            stream.shutdown(Zune.io(), .both) catch {};
        self.send_mutex.unlock(Zune.io());

        if (self.reader) |*reader| {
            reader.cancel(Zune.io());
            self.reader = null;
        }
        if (self.stream) |stream| {
            stream.close(Zune.io());
            self.stream = null;
        }
        if (self.server) |*server| {
            server.deinit(Zune.io());
            self.server = null;
        }
        self.inbox.deinit(self.allocator);
    }

    pub fn setWake(self: *Session, ctx: *anyopaque, wake_fn: *const fn (*anyopaque) void) void {
        self.inbox_mutex.lockUncancelable(Zune.io());
        defer self.inbox_mutex.unlock(Zune.io());
        self.wake_ctx = ctx;
        self.wake_fn = wake_fn;
    }

    pub fn clearWake(self: *Session) void {
        self.inbox_mutex.lockUncancelable(Zune.io());
        defer self.inbox_mutex.unlock(Zune.io());
        self.wake_fn = null;
    }

    pub fn read(self: *Session, allocator: std.mem.Allocator) !Frame {
        self.inbox_mutex.lockUncancelable(Zune.io());
        defer self.inbox_mutex.unlock(Zune.io());
        while (true) {
            if (try self.lockedFrame()) |total|
                return try self.takeLocked(allocator, total);
            self.inbox_ready.waitUncancelable(Zune.io(), &self.inbox_mutex);
        }
    }

    pub fn readInterruptible(self: *Session, allocator: std.mem.Allocator) !?Frame {
        self.inbox_mutex.lockUncancelable(Zune.io());
        defer self.inbox_mutex.unlock(Zune.io());
        while (true) {
            if (try self.lockedFrame()) |total|
                return try self.takeLocked(allocator, total);
            if (self.poke_pending.swap(false, .acq_rel))
                return null;
            self.inbox_ready.waitUncancelable(Zune.io(), &self.inbox_mutex);
        }
    }

    pub fn poke(self: *Session) void {
        self.inbox_mutex.lockUncancelable(Zune.io());
        defer self.inbox_mutex.unlock(Zune.io());
        self.poke_pending.store(true, .release);
        self.inbox_ready.signal(Zune.io());
    }

    fn extractFrame(allocator: std.mem.Allocator, bytes: []const u8) !Frame {
        const payload = try allocator.dupe(u8, bytes[HEADER_BYTES..]);
        return .{
            .opcode = bytes[0],
            .request_id = std.mem.readInt(u32, bytes[1..5], .little),
            .payload = payload,
        };
    }

    fn takeLocked(self: *Session, allocator: std.mem.Allocator, total: usize) !Frame {
        const frame = try extractFrame(allocator, self.inbox.items[self.inbox_at..][0..total]);
        self.read_id.store(self.stream_id.load(.acquire), .release);
        self.consume(total);
        return frame;
    }

    pub const Head = struct {
        opcode: u8,
        payload_len: usize,
        prefix: [9]u8,
        prefix_len: usize,
    };

    pub fn peekHead(self: *Session) !?Head {
        self.inbox_mutex.lockUncancelable(Zune.io());
        defer self.inbox_mutex.unlock(Zune.io());
        const total = (try self.lockedFrame()) orelse return null;
        const bytes = self.inbox.items[self.inbox_at..][0..total];
        const payload = bytes[HEADER_BYTES..];
        const prefix_len = @min(payload.len, 9);

        var prefix: [9]u8 = @splat(0);
        @memcpy(prefix[0..prefix_len], payload[0..prefix_len]);
        return .{
            .opcode = bytes[0],
            .payload_len = payload.len,
            .prefix = prefix,
            .prefix_len = prefix_len,
        };
    }

    pub fn tryRead(self: *Session, allocator: std.mem.Allocator) !?Frame {
        self.inbox_mutex.lockUncancelable(Zune.io());
        defer self.inbox_mutex.unlock(Zune.io());
        const total = (try self.lockedFrame()) orelse return null;
        return try self.takeLocked(allocator, total);
    }

    pub fn takePause(self: *Session, allocator: std.mem.Allocator, runtime_id: u32) !?Frame {
        self.inbox_mutex.lockUncancelable(Zune.io());
        defer self.inbox_mutex.unlock(Zune.io());
        if (self.state.load(.acquire) != .running)
            return null;

        var offset = self.inbox_at;
        while (offset < self.inbox.items.len) {
            const total = nextFrame(self.inbox.items[offset..]) catch |err| {
                if (self.pump_error == null)
                    self.pump_error = err;
                return err;
            } orelse break;
            const bytes = self.inbox.items[offset..][0..total];
            if (bytes[0] == @backingInt(Opcode.pause)) {
                const payload = bytes[HEADER_BYTES..];
                const matches = payload.len == @sizeOf(u32) and std.mem.readInt(u32, payload[0..4], .little) == runtime_id;
                if (matches or payload.len != @sizeOf(u32)) {
                    const frame = try extractFrame(allocator, bytes);
                    self.removeBytes(offset, total);
                    return frame;
                }
            }
            offset += total;
        }
        if (self.pump_error) |err|
            return err;
        return null;
    }

    fn lockedFrame(self: *Session) !?usize {
        const pending = self.inbox.items[self.inbox_at..];
        if (try nextFrame(pending)) |total|
            return total;
        if (self.pump_error) |err|
            return err;
        return null;
    }

    fn nextFrame(bytes: []const u8) error{FrameTooLarge}!?usize {
        if (bytes.len < HEADER_BYTES)
            return null;
        const payload_len = std.mem.readInt(u32, bytes[5..9], .little);
        if (payload_len > MAX_FRAME_BYTES)
            return error.FrameTooLarge;
        const total = HEADER_BYTES + @as(usize, payload_len);
        if (bytes.len < total)
            return null;
        return total;
    }

    fn removeBytes(self: *Session, at: usize, len: usize) void {
        const tail = self.inbox.items[at + len ..];
        std.mem.copyForwards(u8, self.inbox.items[at..][0..tail.len], tail);
        self.inbox.shrinkRetainingCapacity(self.inbox.items.len - len);
    }

    fn consume(self: *Session, total: usize) void {
        self.inbox_at += total;
        if (self.inbox_at == self.inbox.items.len) {
            self.inbox.clearRetainingCapacity();
            self.inbox_at = 0;
            return;
        }
        if (self.inbox_at < 4096)
            return;
        const rest = self.inbox.items[self.inbox_at..];
        std.mem.copyForwards(u8, self.inbox.items[0..rest.len], rest);
        self.inbox.shrinkRetainingCapacity(rest.len);
        self.inbox_at = 0;
    }

    fn acceptLoop(session: *Session) void {
        while (!session.closing.load(.acquire)) {
            const client = session.server.?.accept(Zune.io()) catch {
                if (session.closing.load(.acquire))
                    return;
                continue;
            };
            if (!session.attachClient(client)) {
                client.close(Zune.io());
                if (session.closing.load(.acquire))
                    return;
                continue;
            }
            session.receiveStream(client);
            session.detachClient();
        }
    }

    fn attachClient(self: *Session, client: std.Io.net.Stream) bool {
        self.send_mutex.lockUncancelable(Zune.io());
        defer self.send_mutex.unlock(Zune.io());
        if (self.closing.load(.acquire))
            return false;

        self.inbox_mutex.lockUncancelable(Zune.io());
        self.inbox.clearRetainingCapacity();
        self.inbox_at = 0;
        self.pump_error = null;
        _ = self.stream_id.fetchAdd(1, .acq_rel);
        self.inbox_mutex.unlock(Zune.io());

        self.stream = client;

        var hello_buf: [1024]u8 = undefined;
        var hello_writer: std.Io.Writer = .fixed(&hello_buf);
        writeHello(&hello_writer, self.mode);
        writePartsLocked(client, .hello, 0, &.{hello_writer.buffered()}) catch {
            self.stream = null;
            return false;
        };
        writePartsLocked(client, .started, 0, &.{&.{@backingInt(self.mode)}}) catch {
            self.stream = null;
            return false;
        };
        return true;
    }

    fn detachClient(self: *Session) void {
        self.inbox_mutex.lockUncancelable(Zune.io());
        self.inbox.clearRetainingCapacity();
        self.inbox_at = 0;
        self.pump_error = null;
        self.inbox_mutex.unlock(Zune.io());

        self.send_mutex.lockUncancelable(Zune.io());
        const old = self.stream;
        self.stream = null;
        self.send_mutex.unlock(Zune.io());

        if (old) |stream|
            stream.close(Zune.io());
    }

    fn receive(session: *Session) void {
        const stream = session.stream orelse return;
        session.receiveStream(stream);
    }

    fn receiveStream(session: *Session, stream: std.Io.net.Stream) void {
        var buffer: [4096]u8 = undefined;
        var reader = stream.reader(Zune.io(), &buffer);
        while (true) {
            const data = reader.interface.peekGreedy(1) catch |err| switch (err) {
                error.EndOfStream => {
                    if (session.server == null and !session.closing.load(.acquire))
                        session.fail(error.EndOfStream);
                    return;
                },
                error.ReadFailed => {
                    if (session.server == null and !session.closing.load(.acquire))
                        session.fail(reader.err orelse error.ReadFailed);
                    return;
                },
            };
            if (!session.push(data))
                return;
            reader.interface.toss(data.len);
        }
    }

    fn push(self: *Session, chunk: []const u8) bool {
        self.inbox_mutex.lockUncancelable(Zune.io());
        var keep_reading = true;
        const notify = blk: {
            if (self.pump_error != null)
                break :blk false;
            self.inbox.appendSlice(self.allocator, chunk) catch |err| {
                self.pump_error = err;
                self.inbox_ready.signal(Zune.io());
                keep_reading = false;
                break :blk true;
            };
            const pending = self.inbox.items[self.inbox_at..];
            if (nextFrame(pending)) |ready| {
                if (ready == null)
                    break :blk false;
            } else |err| {
                self.pump_error = err;
                keep_reading = false;
            }
            self.inbox_ready.signal(Zune.io());
            break :blk true;
        };
        const wake_fn = if (notify) self.wake_fn else null;
        const wake_ctx = self.wake_ctx;
        if (notify)
            _ = self.inbox_seq.fetchAdd(1, .release);
        self.inbox_mutex.unlock(Zune.io());
        if (wake_fn) |wake|
            wake(wake_ctx);
        return keep_reading;
    }

    fn fail(self: *Session, err: anyerror) void {
        self.inbox_mutex.lockUncancelable(Zune.io());
        if (self.pump_error == null)
            self.pump_error = err;
        self.inbox_ready.signal(Zune.io());
        const wake_fn = self.wake_fn;
        const wake_ctx = self.wake_ctx;
        self.inbox_mutex.unlock(Zune.io());
        if (wake_fn) |wake|
            wake(wake_ctx);
    }

    fn writePartsLocked(stream: std.Io.net.Stream, opcode: Opcode, request_id: u32, parts: []const []const u8) !void {
        var total_len: usize = 0;
        for (parts) |part|
            total_len += part.len;

        var buffer: [4096]u8 = undefined;
        var stream_writer = stream.writer(Zune.io(), &buffer);
        const writer = &stream_writer.interface;
        try writeHeader(writer, opcode, request_id, total_len);
        for (parts) |part|
            try writer.writeAll(part);
        try writer.flush();
    }

    fn sendParts(self: *Session, opcode: Opcode, request_id: u32, parts: []const []const u8) void {
        self.send_mutex.lockUncancelable(Zune.io());
        const stream = self.stream orelse {
            self.send_mutex.unlock(Zune.io());
            return;
        };
        if (self.server != null and request_id != 0 and self.stream_id.load(.acquire) != self.read_id.load(.acquire)) {
            self.send_mutex.unlock(Zune.io());
            return;
        }
        const write_result = writePartsLocked(stream, opcode, request_id, parts);
        if (write_result) |_| {
            self.send_mutex.unlock(Zune.io());
            return;
        } else |err| {
            stream.shutdown(Zune.io(), .both) catch {};
            self.send_mutex.unlock(Zune.io());
            if (self.server == null)
                self.fail(err);
        }
    }

    pub fn send(self: *Session, opcode: Opcode, request_id: u32, payload: []const u8) void {
        self.sendParts(opcode, request_id, &.{payload});
    }

    pub fn sendAck(self: *Session, request_id: u32) void {
        self.send(.ack, request_id, &.{});
    }

    pub fn sendResult(self: *Session, request_id: u32, payload: []const u8) void {
        self.send(.result, request_id, payload);
    }

    pub fn sendError(self: *Session, request_id: u32, code: ErrorCode, message: []const u8) void {
        self.sendParts(.@"error", request_id, &.{ &.{@backingInt(code)}, message });
    }

    pub fn sendHello(self: *Session) void {
        var buffer: [1024]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        writeHello(&writer, self.mode);
        self.send(.hello, 0, writer.buffered());
    }

    pub fn sendStarted(self: *Session) void {
        self.send(.started, 0, &.{@backingInt(self.mode)});
    }

    pub fn sendExited(self: *Session, status: i32) void {
        var payload: [@sizeOf(i32)]u8 = undefined;
        std.mem.writeInt(i32, &payload, status, .little);
        self.send(.exited, 0, &payload);
        if (self.state.load(.acquire) != .closed)
            self.state.store(.exited, .release);
    }

    pub fn nextSnapshotSequence(self: *Session) u32 {
        return self.snapshot_sequence.fetchAdd(1, .acq_rel) +% 1;
    }
};

test "ipc frame parsing" {
    var bytes: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&bytes);
    try writeHeader(&writer, .pause, 42, 4);
    try writer.writeInt(u32, 7, .little);
    const encoded = writer.buffered();

    try std.testing.expectEqual(@as(?usize, null), try Session.nextFrame(encoded[0..4]));
    try std.testing.expectEqual(@as(?usize, encoded.len), try Session.nextFrame(encoded));

    const frame = try Session.extractFrame(std.testing.allocator, encoded);
    defer frame.deinit(std.testing.allocator);
    try std.testing.expectEqual(@backingInt(Opcode.pause), frame.opcode);
    try std.testing.expectEqual(42, frame.request_id);
    try std.testing.expectEqual(@as(u32, 7), std.mem.readInt(u32, frame.payload[0..4], .little));

    var oversized: [HEADER_BYTES]u8 = undefined;
    oversized[0] = @backingInt(Opcode.run);
    std.mem.writeInt(u32, oversized[1..5], 1, .little);
    std.mem.writeInt(u32, oversized[5..9], MAX_FRAME_BYTES + 1, .little);
    try std.testing.expectError(error.FrameTooLarge, Session.nextFrame(&oversized));
}

test "ipc memory flags" {
    const baseline = try MemoryFlags.fromByte(0);
    try std.testing.expect(!baseline.detail and !baseline.collect_gc);
    const detail = try MemoryFlags.fromByte(1);
    try std.testing.expect(detail.detail and !detail.collect_gc);
    const collect = try MemoryFlags.fromByte(3);
    try std.testing.expect(collect.detail and collect.collect_gc);
    try std.testing.expectError(error.InvalidPayload, MemoryFlags.fromByte(2));
    try std.testing.expectError(error.InvalidPayload, MemoryFlags.fromByte(4));
}

test "ipc json string escaping" {
    var bytes: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&bytes);
    try writeJsonString(&writer, "a\"\\\n\x00\xff");
    try std.testing.expectEqualStrings("\"a\\\"\\\\\\n\\u0000\\u00ff\"", writer.buffered());
}

test "ipc hello layout" {
    var bytes: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&bytes);
    writeHello(&writer, .debug);
    const payload = writer.buffered();

    try std.testing.expectEqual(17 + Zune.VERSION_STR.len, payload.len);
    try std.testing.expectEqual(VERSION, std.mem.readInt(u16, payload[0..2], .little));
    try std.testing.expectEqual(@backingInt(Mode.debug), payload[2]);
    try std.testing.expectEqual(luau.LUAU_VERSION.major, std.mem.readInt(u16, payload[11..13], .little));
    try std.testing.expectEqual(luau.LUAU_VERSION.minor, std.mem.readInt(u16, payload[13..15], .little));
    try std.testing.expectEqual(Zune.VERSION_STR.len, @as(usize, std.mem.readInt(u16, payload[15..17], .little)));
    try std.testing.expectEqualStrings(Zune.VERSION_STR, payload[17..]);
}

test "ipc process memory on linux" {
    if (comptime builtin.os.tag != .linux)
        return;
    const memory = try processMemory();
    try std.testing.expect(memory.rss_bytes != null);
    try std.testing.expect(memory.virtual_bytes != null);
}
