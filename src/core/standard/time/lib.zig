const std = @import("std");
const luau = @import("luau");
const time = @import("datetime");
const builtin = @import("builtin");

const Zune = @import("zune");

const Scheduler = Zune.Runtime.Scheduler;
const Scripting = Zune.Runtime.Scripting;

const parse = @import("parse.zig");

const VM = luau.VM;

const Datetime = Zune.objects.Datetime;

pub const LIB_NAME = "time";
pub fn PlatformSupported() ?Zune.PlatformSupportKind {
    switch (comptime builtin.cpu.arch) {
        .x86_64,
        .aarch64,
        .aarch64_be,
        .riscv64,
        .wasm64,
        .powerpc64,
        .powerpc64le,
        .loongarch64,
        .mips64,
        .mips64el,
        .spirv64,
        .sparc64,
        .nvptx64,
        => return .Full,
        else => return null,
    }
}

pub const lua_date = struct {
    pub fn lua_now(L: *VM.lua.State) !i32 {
        const datetime = try time.Datetime.now(Zune.io(), null);
        const self = try L.newuserdatataggedwithmetatable(Datetime, Datetime.OBJECT_TAG);
        self.* = .{
            .datetime = datetime,
            .timezone = null,
        };
        return 1;
    }

    pub fn lua_parse(L: *VM.lua.State) !i32 {
        const allocator = Scheduler.fromState(L).allocator();
        const date_string = L.Lcheckstring(1);

        const self = try L.newuserdatataggedwithmetatable(Datetime, Datetime.OBJECT_TAG);
        self.timezone = null;
        errdefer if (self.timezone) |*tz| {
            tz.deinit();
            self.timezone = null;
        };
        parse.parse(self, allocator, date_string) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return L.Zerrorf("invalid date string '{s}' ({s})", .{ date_string, @errorName(err) }),
        };

        return 1;
    }

    fn getTimeFields(L: *VM.lua.State) !time.Datetime.Fields {
        const year = std.math.cast(i16, L.Loptinteger(1, 1970)) orelse
            return L.Zerror("invalid date/time fields (YearOutOfRange)");
        const month = std.math.cast(u8, L.Loptinteger(2, 1)) orelse
            return L.Zerror("invalid date/time fields (MonthOutOfRange)");
        const day = std.math.cast(u8, L.Loptinteger(3, 1)) orelse
            return L.Zerror("invalid date/time fields (DayOutOfRange)");
        const hour = std.math.cast(u8, L.Loptinteger(4, 0)) orelse
            return L.Zerror("invalid date/time fields (HourOutOfRange)");
        const minute = std.math.cast(u8, L.Loptinteger(5, 0)) orelse
            return L.Zerror("invalid date/time fields (MinuteOutOfRange)");
        const second = std.math.cast(u8, L.Loptinteger(6, 0)) orelse
            return L.Zerror("invalid date/time fields (SecondOutOfRange)");
        const millisecond = L.Loptinteger(7, 0);
        if (millisecond < 0 or millisecond > 999)
            return L.Zerror("invalid date/time fields (NanosecondOutOfRange)");

        return .{
            .year = year,
            .month = month,
            .day = day,
            .hour = hour,
            .minute = minute,
            .second = second,
            .nanosecond = @as(u32, @intCast(millisecond)) * std.time.ns_per_ms,
        };
    }

    pub fn lua_fromUnixTimestamp(L: *VM.lua.State) !i32 {
        const timestamp = L.Lchecknumber(1);
        if (!(timestamp >= -0x1p127 and timestamp < 0x1p127))
            return L.Zerror("unix timestamp out of range");

        const datetime = time.Datetime.fromUnix(@intFromFloat(timestamp), .second, null) catch |err|
            return L.Zerrorf("unix timestamp out of range ({s})", .{@errorName(err)});
        const self = try L.newuserdatataggedwithmetatable(Datetime, Datetime.OBJECT_TAG);
        self.* = .{
            .datetime = datetime,
            .timezone = null,
        };
        return 1;
    }

    pub fn lua_fromUnixTimestampMillis(L: *VM.lua.State) !i32 {
        const timestamp = L.Lchecknumber(1);
        if (!(timestamp >= -0x1p127 and timestamp < 0x1p127))
            return L.Zerror("unix timestamp out of range");

        const datetime = time.Datetime.fromUnix(@intFromFloat(timestamp), .millisecond, null) catch |err|
            return L.Zerrorf("unix timestamp out of range ({s})", .{@errorName(err)});
        const self = try L.newuserdatataggedwithmetatable(Datetime, Datetime.OBJECT_TAG);
        self.* = .{
            .datetime = datetime,
            .timezone = null,
        };
        return 1;
    }

    pub fn lua_fromUniversalTime(L: *VM.lua.State) !i32 {
        const fields = try getTimeFields(L);

        const datetime = time.Datetime.fromFields(fields) catch |err|
            return L.Zerrorf("invalid date/time fields ({s})", .{@errorName(err)});

        const self = try L.newuserdatataggedwithmetatable(Datetime, Datetime.OBJECT_TAG);
        self.* = .{
            .datetime = datetime,
            .timezone = null,
        };
        return 1;
    }

    pub fn lua_fromLocalTime(L: *VM.lua.State) !i32 {
        var fields = try getTimeFields(L);

        const allocator = Scheduler.fromState(L).allocator();

        const self = try L.newuserdatataggedwithmetatable(Datetime, Datetime.OBJECT_TAG);
        self.timezone = null;
        self.timezone = try time.Timezone.tzLocal(Zune.io(), allocator);
        errdefer {
            self.timezone.?.deinit();
            self.timezone = null;
        }

        fields.tz_options = if (self.timezone) |*tz| .{ .tz = tz } else null;
        self.datetime = time.Datetime.fromFields(fields) catch |err|
            return L.Zerrorf("invalid date/time fields ({s})", .{@errorName(err)});
        return 1;
    }

    pub fn lua_fromIsoDate(L: *VM.lua.State) !i32 {
        const iso_date = L.Lcheckstring(1);

        const datetime = time.Datetime.fromISO8601(iso_date) catch |err|
            return L.Zerrorf("invalid ISO 8601 date '{s}' ({s})", .{ iso_date, @errorName(err) });
        const self = try L.newuserdatataggedwithmetatable(Datetime, Datetime.OBJECT_TAG);
        self.* = .{
            .datetime = datetime,
            .timezone = null,
        };
        return 1;
    }
};

pub const lua_instant = struct {
    const Parts = struct {
        sec: f64,
        nsec: u32,
    };

    fn readInstant(L: *VM.lua.State, idx: i32) !Parts {
        const bytes = L.Lcheckbuffer(idx);
        if (bytes.len != 12)
            return L.Zerror("invalid instant buffer");
        return .{
            .sec = @bitCast(bytes[0..8].*),
            .nsec = @bitCast(bytes[8..12].*),
        };
    }

    pub fn lua_now(L: *VM.lua.State) !i32 {
        const now_ts = std.Io.Clock.now(.awake, Zune.io());
        const bytes = try L.newbuffer(12);
        const ns = now_ts.nanoseconds;
        const sec: i64 = @intCast(@divTrunc(ns, std.time.ns_per_s));
        const nsec: u32 = @intCast(@mod(ns, std.time.ns_per_s));
        const float_bytes: [8]u8 = @bitCast(@as(f64, @floatFromInt(sec)));
        @memcpy(bytes[0..8], &float_bytes);
        const int_bytes: [4]u8 = @bitCast(nsec);
        @memcpy(bytes[8..12], &int_bytes);
        return 1;
    }

    pub fn lua_diff(L: *VM.lua.State) !i32 {
        const after = try readInstant(L, 1);
        const before = try readInstant(L, 2);
        const secs = (after.sec - before.sec) + (@as(f64, @floatFromInt(after.nsec)) - @as(f64, @floatFromInt(before.nsec))) / std.time.ns_per_s;
        L.pushnumber(secs);
        return 1;
    }

    pub fn lua_elapsed(L: *VM.lua.State) !i32 {
        const since = try readInstant(L, 1);
        const ns = std.Io.Clock.now(.awake, Zune.io()).nanoseconds;
        const now_sec: f64 = @floatFromInt(@as(i64, @intCast(@divTrunc(ns, std.time.ns_per_s))));
        const now_nsec: u32 = @intCast(@mod(ns, std.time.ns_per_s));
        const secs = (now_sec - since.sec) + (@as(f64, @floatFromInt(now_nsec)) - @as(f64, @floatFromInt(since.nsec))) / std.time.ns_per_s;
        L.pushnumber(secs);
        return 1;
    }
};

pub const lua_process = struct {
    pub fn lua_now(L: *VM.lua.State) !i32 {
        const us = std.Io.Clock.now(.cpu_process, Zune.io()).nanoseconds;
        L.pushnumber(@as(f64, @floatFromInt(us)) / std.time.ns_per_s);
        return 1;
    }
};

pub const lua_thread = struct {
    pub fn lua_now(L: *VM.lua.State) !i32 {
        const ns = std.Io.Clock.now(.cpu_thread, Zune.io()).nanoseconds;
        L.pushnumber(@as(f64, @floatFromInt(ns)) / std.time.ns_per_s);
        return 1;
    }
};

pub fn lua_timestamp(L: *VM.lua.State) !i32 {
    const ns = std.Io.Clock.now(.real, Zune.io()).nanoseconds;
    L.pushnumber(@floatFromInt(@divTrunc(ns, std.time.ns_per_s)));
    return 1;
}

pub fn lua_timestampMillis(L: *VM.lua.State) !i32 {
    const ns = std.Io.Clock.now(.real, Zune.io()).nanoseconds;
    L.pushnumber(@floatFromInt(@divTrunc(ns, std.time.ns_per_ms)));
    return 1;
}

test {
    if (comptime PlatformSupported() == null) return error.SkipZigTest;

    _ = parse;
}
