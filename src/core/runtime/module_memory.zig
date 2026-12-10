const std = @import("std");
const luau = @import("luau");

const Zune = @import("zune");

const Ipc = Zune.Runtime.Ipc;

const VM = luau.VM;

const Module = struct {
    path: []u8,
    bytes: usize,
};

const Block = struct {
    module: *Module,
    size: usize,
};

const Book = struct {
    blocks: std.AutoHashMapUnmanaged(usize, Block) = .empty,
    threads: std.AutoHashMapUnmanaged(usize, *Module) = .empty,
    modules: std.ArrayListUnmanaged(*Module) = .empty,
    allocator: std.mem.Allocator,

    fn moduleFor(self: *Book, path: []const u8) !*Module {
        for (self.modules.items) |module| {
            if (std.mem.eql(u8, module.path, path))
                return module;
        }

        const copy = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(copy);
        const module = try self.allocator.create(Module);
        errdefer self.allocator.destroy(module);
        module.* = .{
            .path = copy,
            .bytes = 0,
        };
        try self.modules.append(self.allocator, module);
        return module;
    }

    fn destroy(self: *Book) void {
        const allocator = self.allocator;
        self.blocks.deinit(allocator);
        self.threads.deinit(allocator);
        for (self.modules.items) |module| {
            allocator.free(module.path);
            allocator.destroy(module);
        }
        self.modules.deinit(allocator);
        allocator.destroy(self);
    }
};

threadlocal var pending: ?*Module = null;
var enabled = std.atomic.Value(bool).init(false);

fn bookFrom(L: *VM.lua.State) ?*Book {
    const userdata = L.callbacks().userdata orelse return null;
    return @ptrCast(@alignCast(userdata));
}

fn onAllocate(
    L: *VM.lua.State,
    block: *anyopaque,
    osize: usize,
    nsize: usize,
    memcat: u8,
    tt: i32,
    tag: i32,
) callconv(.c) void {
    _ = memcat;
    _ = tt;
    _ = tag;
    if (nsize == 0) {
        pending = null;
        return;
    }

    const book = bookFrom(L) orelse {
        pending = null;
        return;
    };
    const module = if (osize != 0) blk: {
        const found = pending;
        pending = null;
        break :blk found;
    } else blk: {
        pending = null;
        break :blk book.threads.get(@intFromPtr(L));
    };
    const tracked = module orelse return;

    book.blocks.put(book.allocator, @intFromPtr(block), .{
        .module = tracked,
        .size = nsize,
    }) catch return;
    tracked.bytes += nsize;
}

fn onFree(L: *VM.lua.State, block: ?*anyopaque) callconv(.c) void {
    const ptr = block orelse {
        pending = null;
        return;
    };
    const book = bookFrom(L) orelse {
        pending = null;
        return;
    };
    const removed = book.blocks.fetchRemove(@intFromPtr(ptr)) orelse {
        pending = null;
        return;
    };
    std.debug.assert(removed.value.module.bytes >= removed.value.size);
    removed.value.module.bytes -= removed.value.size;
    pending = removed.value.module;
}

pub fn isEnabled() bool {
    return enabled.load(.acquire);
}

pub fn install(L: *VM.lua.State) !void {
    if (bookFrom(L) != null)
        return;

    const callbacks = L.callbacks();
    if (callbacks.userdata != null)
        return error.UnexpectedUserdata;

    const book = try Zune.DEFAULT_ALLOCATOR.create(Book);
    book.* = .{ .allocator = Zune.DEFAULT_ALLOCATOR };
    callbacks.userdata = book;
    callbacks.onallocate = onAllocate;
    callbacks.onfree = onFree;
}

fn uninstall(L: *VM.lua.State) void {
    const callbacks = L.callbacks();
    const book = bookFrom(L) orelse return;
    if (callbacks.onallocate == onAllocate)
        callbacks.onallocate = null;
    if (callbacks.onfree == onFree)
        callbacks.onfree = null;
    callbacks.userdata = null;
    pending = null;
    book.destroy();
}

pub fn configure(L: *VM.lua.State, on: bool) !void {
    if (!on) {
        enabled.store(false, .release);
        uninstall(L);
        return;
    }
    try install(L);
    enabled.store(true, .release);
}

pub fn bind(L: *VM.lua.State, path: []const u8) void {
    const book = bookFrom(L) orelse return;
    const module = book.moduleFor(path) catch return;
    book.threads.put(book.allocator, @intFromPtr(L), module) catch return;
}

pub fn unbind(L: *VM.lua.State) void {
    const book = bookFrom(L) orelse return;
    _ = book.threads.fetchRemove(@intFromPtr(L));
}

pub fn close(L: *VM.lua.State) void {
    const book = bookFrom(L);
    L.deinit();
    if (book) |owned|
        owned.destroy();
}

pub fn reset() void {
    enabled.store(false, .release);
}

pub fn writeJson(L: *VM.lua.State, writer: *std.Io.Writer) !void {
    const book = bookFrom(L) orelse return;
    try writer.writeAll(",\"module_memory\":[");
    for (book.modules.items, 0..) |module, index| {
        if (index > 0)
            try writer.writeByte(',');
        try writer.writeAll("{\"module\":");
        try Ipc.writeJsonString(writer, module.path);
        try writer.print(",\"bytes\":{d}}}", .{module.bytes});
    }
    try writer.writeByte(']');
}
