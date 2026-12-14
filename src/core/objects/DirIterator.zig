const std = @import("std");
const luau = @import("luau");
const builtin = @import("builtin");

const Zune = @import("zune");

const Scripting = Zune.Runtime.Scripting;

const Dir = Zune.objects.Dir;

const VM = luau.VM;

const DirIterator = @This();

pub const OBJECT_TAG = Zune.Tags.get("FS_DIR_ITER").?;
pub fn PlatformSupported() ?Zune.PlatformSupportKind {
    return switch (comptime builtin.os.tag) {
        .linux, .macos, .windows, .wasi => .Full,
        .freebsd, .openbsd, .netbsd => .Full,
        else => null,
    };
}

iter: std.Io.Dir.Iterator,
dir: Scripting.ValueReference(*Dir),

pub fn lua_next(self: *DirIterator, L: *VM.lua.State) !i32 {
    if (!self.dir.valid()) {
        L.pushnil();
        return 1;
    }
    if (!self.dir.value.mode.isOpen())
        return L.Zerror("directory closed");

    if (try self.iter.next(Zune.io())) |entry| {
        try L.Zpushvalue(.{
            .name = entry.name,
            .kind = @tagName(entry.kind),
        });
        return 1;
    }

    self.dir.deref(L);
    L.pushnil();
    return 1;
}

pub fn lua_close(self: *DirIterator, L: *VM.lua.State) !i32 {
    self.dir.deref(L);
    return 0;
}

pub fn __dtor(L: *VM.lua.State, self: *DirIterator) void {
    self.dir.deref(L);
}

pub fn create(L: *VM.lua.State, dir: Scripting.ValueReference(*Dir)) !*DirIterator {
    const self = try L.newuserdatataggedwithmetatable(DirIterator, OBJECT_TAG);
    self.* = .{
        .iter = dir.value.dir.iterate(),
        .dir = dir,
    };
    return self;
}
