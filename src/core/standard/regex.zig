const std = @import("std");
const luau = @import("luau");
const pcre2 = @import("regex");

const Zune = @import("zune");

const Scheduler = Zune.Runtime.Scheduler;
const Scripting = Zune.Runtime.Scripting;

const VM = luau.VM;

const Regex = Zune.objects.Regex;

pub const LIB_NAME = "regex";

pub fn lua_create(L: *VM.lua.State) !i32 {
    const pattern = try L.Zcheckvalue([]const u8, 1, null);
    const flags = try L.Zcheckvalue(?[]const u8, 2, null) orelse "";

    if (flags.len > 3)
        return L.Zerror("too many flags provided (maximum 3)");

    var flag: u32 = 0;
    for (flags) |f| switch (f) {
        'i' => flag |= pcre2.Options.CASELESS,
        'm' => flag |= pcre2.Options.MULTILINE,
        'u' => flag |= pcre2.Options.UTF,
        else => return L.Zerrorf("unknown flag: '{c}' (expected 'i', 'm', or 'u')", .{f}),
    };

    var pos: usize = 0;
    const r = pcre2.compile(pattern, flag, &pos) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return L.Zerrorf("invalid regex pattern at byte {d}: {s}", .{ pos, @errorName(err) }),
    };
    errdefer r.deinit();
    _ = try Regex.create(L, r);
    return 1;
}
