const std = @import("std");
const yaml = @import("yaml");
const luau = @import("luau");

const Zune = @import("zune");

const Scheduler = Zune.Runtime.Scheduler;
const Scripting = Zune.Runtime.Scripting;

const VM = luau.VM;

const json = @import("json.zig");

fn needsKeyQuote(str: []const u8) bool {
    if (str.len == 0)
        return true;
    if (std.mem.indexOfNone(u8, str, "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-") != null)
        return true;
    if (std.ascii.eqlIgnoreCase(str, "true") or
        std.ascii.eqlIgnoreCase(str, "false") or
        std.ascii.eqlIgnoreCase(str, "null") or
        std.ascii.eqlIgnoreCase(str, "yes") or
        std.ascii.eqlIgnoreCase(str, "no") or
        std.ascii.eqlIgnoreCase(str, "on") or
        std.ascii.eqlIgnoreCase(str, "off"))
        return true;
    if (std.fmt.parseInt(i64, str, 0) != error.InvalidCharacter)
        return true;
    if (std.fmt.parseFloat(f64, str) != error.InvalidCharacter)
        return true;
    return false;
}

const MAX_DEPTH: usize = 256;

fn encodeValue(L: *VM.lua.State, allocator: std.mem.Allocator, tracked: *std.AutoHashMap(*const anyopaque, void)) !yaml.Yaml.Value {
    switch (L.typeOf(-1)) {
        .String => {
            const str = L.Lcheckstring(-1);

            var allocating: std.Io.Writer.Allocating = try .initCapacity(allocator, str.len);
            defer allocating.deinit();

            const writer = &allocating.writer;

            try json.escapeString(writer, str);

            return yaml.Yaml.Value{ .scalar = try allocating.toOwnedSlice() };
        },
        .Number => {
            const num = L.Lchecknumber(-1);
            if (std.math.isNan(num) or std.math.isInf(num))
                return L.Zerror("invalid number value (cannot be inf or nan)");
            return yaml.Yaml.Value{ .scalar = try std.fmt.allocPrint(allocator, "{d}", .{num}) };
        },
        .Boolean => {
            const boolean = L.Lcheckboolean(-1);
            return yaml.Yaml.Value{ .scalar = if (boolean) "true" else "false" };
        },
        .Table => {
            const tablePtr = L.topointer(-1).?;

            try L.rawcheckstack(3);
            if (tracked.contains(tablePtr))
                return L.Zerror("table circular reference");
            if (tracked.count() >= MAX_DEPTH)
                return L.Zerror("table is too deep");
            try tracked.put(tablePtr, undefined);
            defer std.debug.assert(tracked.remove(tablePtr));

            const tableSize = L.objlen(-1);

            var i: i32 = L.rawiter(-1, 0);
            if (tableSize > 0 or i < 0) {
                const list = try allocator.alloc(yaml.Yaml.Value, @intCast(tableSize));
                errdefer allocator.free(list);
                if (i >= 0) {
                    var order: usize = 0;
                    while (i >= 0) : (i = L.rawiter(-1, i)) {
                        switch (L.typeOf(-2)) {
                            .Number => {},
                            else => |t| return L.Zerrorf("invalid key type (expected number, got {s})", .{(VM.lapi.typename(t))}),
                        }

                        if (order >= list.len)
                            return L.Zerrorf("array size mismatch (expected {d}, got more)", .{tableSize});
                        list[order] = try encodeValue(L, allocator, tracked);
                        order += 1;
                        L.pop(2); // drop: value, key
                    }

                    if (@as(i32, @intCast(order)) != tableSize)
                        return L.Zerrorf("array size mismatch (expected {d}, got {d})", .{ tableSize, order });
                }
                return yaml.Yaml.Value{ .list = list };
            } else {
                var map = std.array_hash_map.String(yaml.Yaml.Value){};
                errdefer map.deinit(allocator);
                while (i >= 0) : (i = L.rawiter(-1, i)) {
                    switch (L.typeOf(-2)) {
                        .String => {},
                        else => |t| return L.Zerrorf("invalid key type (expected string, got {s})", .{(VM.lapi.typename(t))}),
                    }

                    const str = L.tolstring(-2).?;
                    var allocating: std.Io.Writer.Allocating = try .initCapacity(allocator, str.len);
                    defer allocating.deinit();

                    const writer = &allocating.writer;

                    if (needsKeyQuote(str))
                        try json.escapeString(writer, str)
                    else
                        try writer.writeAll(str);

                    const encoded_value = try encodeValue(L, allocator, tracked);

                    try map.put(allocator, try allocating.toOwnedSlice(), encoded_value);

                    L.pop(2); // drop: value
                }
                return yaml.Yaml.Value{ .map = map };
            }
        },
        else => |e| return L.Zerrorf("unsupported type '{s}'", .{VM.lapi.typename(e)}),
    }
}

pub fn lua_encode(L: *VM.lua.State) !i32 {
    const allocator = Scheduler.fromState(L).allocator();

    var base: usize = 0;
    if (!L.typeOf(2).isnoneornil()) {
        try L.Zchecktype(2, .Table);
        base = @intCast(try json.baseIndent(L));
    }

    if (L.gettop() != 1)
        L.settop(1);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var tracked: std.AutoHashMap(*const anyopaque, void) = .init(allocator);
    defer tracked.deinit();

    const value = try encodeValue(L, arena.allocator(), &tracked);

    var allocating: std.Io.Writer.Allocating = .init(allocator);
    defer allocating.deinit();

    const writer = &allocating.writer;

    try value.stringify(writer, .{ .indentation = base });

    try L.pushlstring(allocating.written());

    return 1;
}

fn decodeList(L: *VM.lua.State, list: yaml.Yaml.List, depth: usize) anyerror!void {
    try L.rawcheckstack(3);
    if (depth >= MAX_DEPTH)
        return L.Zerror("table is too deep");
    try L.createtable(@intCast(list.len), 0);

    if (list.len == 0)
        return;

    for (list, 1..) |val, key| {
        switch (val) {
            .scalar => |str| try L.pushlstring(str),
            .boolean => |b| L.pushboolean(b),
            .map => |m| try decodeMap(L, m, depth + 1),
            .list => |ls| try decodeList(L, ls, depth + 1),
            .empty => continue,
        }
        try L.rawseti(-2, @intCast(key));
    }
}

fn decodeMap(L: *VM.lua.State, map: yaml.Yaml.Map, depth: usize) anyerror!void {
    try L.rawcheckstack(4);
    if (depth >= MAX_DEPTH)
        return L.Zerror("table is too deep");
    const count = map.count();
    try L.createtable(0, @intCast(count));
    if (count == 0)
        return;

    var iter = map.iterator();
    while (iter.next()) |k| {
        const key = k.key_ptr.*;
        const value = k.value_ptr.*;
        if (value == .empty)
            continue;
        try L.pushlstring(key);
        switch (value) {
            .scalar => |str| try L.pushlstring(str),
            .boolean => |b| L.pushboolean(b),
            .map => |m| try decodeMap(L, m, depth + 1),
            .list => |ls| try decodeList(L, ls, depth + 1),
            .empty => unreachable,
        }
        try L.rawset(-3);
    }
}

pub fn lua_decode(L: *VM.lua.State) !i32 {
    const allocator = Scheduler.fromState(L).allocator();
    const buf = Scripting.getControlledBuffer(L, []const u8, 1) catch |err| switch (err) {
        error.NoSpace => {
            L.pushnil();
            return 1;
        },
        else => return err,
    };

    var raw: yaml.Yaml = .{ .source = buf };
    defer raw.deinit(allocator);
    raw.load(allocator) catch |err| {
        switch (err) {
            error.ParseFailure => return L.Zerrorf("decode error: {s}", .{raw.parse_errors.string_bytes}),
            else => return err,
        }
    };

    if (raw.docs.items.len == 0) {
        try L.createtable(0, 0);
        return 1;
    }

    switch (raw.docs.items[0]) {
        .scalar => |str| try L.pushlstring(str),
        .boolean => |b| L.pushboolean(b),
        .map => |m| try decodeMap(L, m, 0),
        .list => |ls| try decodeList(L, ls, 0),
        .empty => return 0,
    }

    return 1;
}
