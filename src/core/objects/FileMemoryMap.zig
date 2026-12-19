const std = @import("std");
const luau = @import("luau");
const builtin = @import("builtin");

const Zune = @import("zune");

const Scripting = Zune.Runtime.Scripting;

const CPointer = Zune.objects.CPointer;

const VM = luau.VM;

const FileMemoryMap = @This();

pub const OBJECT_TAG = Zune.Tags.get("FS_MEMORYMAP").?;
pub fn PlatformSupported() ?Zune.PlatformSupportKind {
    return switch (comptime builtin.os.tag) {
        .linux, .macos, .windows => .Full,
        .freebsd, .openbsd, .netbsd => .Full,
        else => null,
    };
}

mm: std.Io.File.MemoryMap,
file_ref: Scripting.Reference = .empty,
ptr_target: ?*CPointer = null,
open: bool = true,
readable: bool = true,
writable: bool = false,

fn detachPtr(self: *FileMemoryMap) void {
    if (self.ptr_target) |cptr| {
        cptr.owner = .none;
        cptr.ptr = null;
        cptr.size = 0;
        cptr.mmap_owner = null;
    }
}

fn invalidatePtr(self: *FileMemoryMap, L: *VM.lua.State) void {
    self.detachPtr();
    self.ptr_target = null;
    if (self.mm.memory.len > 0)
        CPointer.invalidatePtr(L, @ptrCast(self.mm.memory.ptr), true);
}

pub fn lua_direct_len(self: *FileMemoryMap, res: *VM.lobject.TValue) void {
    res.setnvalue(@floatFromInt(if (self.open) self.mm.memory.len else 0));
}

pub fn lua_direct_offset(self: *FileMemoryMap, res: *VM.lobject.TValue) void {
    res.setnvalue(@floatFromInt(self.mm.offset));
}

pub fn lua_direct_open(self: *FileMemoryMap, res: *VM.lobject.TValue) void {
    res.setbvalue(self.open);
}

pub fn lua_readPositional(self: *FileMemoryMap, L: *VM.lua.State) !i32 {
    if (!self.open)
        return L.Zerror("mapping closed");
    if (!self.readable)
        return L.Zerror("mapping not readable");

    const offset_raw = try L.Zcheckvalue(u53, 2, null);
    const buf = Scripting.getControlledBuffer(L, []u8, 3) catch |err| switch (err) {
        error.NoSpace => {
            L.pushnumber(0);
            return 1;
        },
        else => return err,
    };

    if (offset_raw > self.mm.memory.len) {
        L.pushnumber(0);
        try L.pushlstring("out of bounds");
        return 2;
    }

    const offset: usize = @intCast(offset_raw);
    const len = @min(buf.len, self.mm.memory.len - offset);
    @memcpy(buf[0..len], self.mm.memory[offset .. offset + len]);
    L.pushnumber(@floatFromInt(len));
    return 1;
}

pub fn lua_writePositional(self: *FileMemoryMap, L: *VM.lua.State) !i32 {
    if (!self.open)
        return L.Zerror("mapping closed");
    if (!self.writable)
        return L.Zerror("mapping not writable");

    const offset_raw = try L.Zcheckvalue(u53, 2, null);
    const buf = Scripting.getControlledBuffer(L, []const u8, 3) catch |err| switch (err) {
        error.NoSpace => {
            L.pushnumber(0);
            return 1;
        },
        else => return err,
    };

    if (offset_raw > self.mm.memory.len) {
        L.pushnumber(0);
        try L.pushlstring("out of bounds");
        return 2;
    }

    const offset: usize = @intCast(offset_raw);
    if (buf.len > self.mm.memory.len - offset) {
        L.pushnumber(0);
        try L.pushlstring("out of bounds");
        return 2;
    }

    @memcpy(self.mm.memory[offset .. offset + buf.len], buf);
    L.pushnumber(@floatFromInt(buf.len));
    return 1;
}

pub fn lua_sync(self: *FileMemoryMap, L: *VM.lua.State) !i32 {
    if (!self.open)
        return L.Zerror("mapping closed");
    if (!self.writable)
        return L.Zerror("mapping not writable");

    try self.mm.write(Zune.io());
    return 0;
}

pub fn lua_refresh(self: *FileMemoryMap, L: *VM.lua.State) !i32 {
    if (!self.open)
        return L.Zerror("mapping closed");
    if (!self.readable)
        return L.Zerror("mapping not readable");

    try self.mm.read(Zune.io());
    return 0;
}

pub fn lua_setLength(self: *FileMemoryMap, L: *VM.lua.State) !i32 {
    if (!self.open)
        return L.Zerror("mapping closed");

    const new_len: usize = @truncate(try L.Zcheckvalue(u53, 2, null));
    if (new_len == 0)
        return L.Zerror("mapping length must be greater than 0");

    self.invalidatePtr(L);
    try self.mm.setLength(Zune.io(), new_len);
    return 0;
}

pub fn lua_ptr(self: *FileMemoryMap, L: *VM.lua.State) !i32 {
    if (comptime Zune.standard.libraries.c.PlatformSupported() == null)
        return error.UnsupportedPlatform;
    if (!self.open)
        return L.Zerror("mapping closed");

    const cptr = try CPointer.newStaticPtr(L, @ptrCast(self.mm.memory.ptr));
    cptr.size = self.mm.memory.len;
    self.ptr_target = cptr;
    cptr.mmap_owner = self;
    return 1;
}

pub fn lua_close(self: *FileMemoryMap, L: *VM.lua.State) !i32 {
    if (self.open) {
        self.invalidatePtr(L);
        self.open = false;
        self.mm.destroy(Zune.io());
        self.file_ref.deref(L);
    }
    return 0;
}

pub fn __dtor(L: *VM.lua.State, self: *FileMemoryMap) void {
    if (self.open) {
        self.detachPtr();
        self.open = false;
        self.mm.destroy(Zune.io());
        self.file_ref.deref(L);
    }
}

pub fn to(L: *VM.lua.State, idx: i32) ?*FileMemoryMap {
    return L.touserdatatagged(FileMemoryMap, idx, OBJECT_TAG);
}

pub fn create(
    L: *VM.lua.State,
    mm: std.Io.File.MemoryMap,
    file_ref: Scripting.Reference,
    readable: bool,
    writable: bool,
) !*FileMemoryMap {
    const self = try L.newuserdatataggedwithmetatable(FileMemoryMap, OBJECT_TAG);
    self.* = .{
        .mm = mm,
        .file_ref = file_ref,
        .readable = readable,
        .writable = writable,
    };
    return self;
}
