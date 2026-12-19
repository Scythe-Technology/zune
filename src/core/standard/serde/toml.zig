const std = @import("std");
const luau = @import("luau");

const Zune = @import("zune");

const Scheduler = Zune.Runtime.Scheduler;

const Parser = @import("../../utils/parser.zig");

const json = @import("json.zig");

const VM = luau.VM;

const Error = std.mem.Allocator.Error || error{
    InvalidString,
    InvalidIndexString,
    InvalidNumber,
    InvalidLiteral,
    InvalidArray,
    InvalidTable,
    InvalidCharacter,
    InvalidStringEof,
    InvalidArrayEof,
    InvalidTableEof,
    MissingString,
    MissingArray,
    MissingTable,

    NoSpaceLeft,
    InvalidLength,
    TooDeep,
};

const MAX_DEPTH: usize = 256;

const charset = "0123456789abcdef";
fn escapeStringImpl(writer: *std.Io.Writer, str: []const u8, allow_multi: bool) !void {
    const multi = allow_multi and std.mem.indexOfScalar(u8, str, '\n') != null;
    try writer.writeByte('"');

    if (str.len == 0) {
        try writer.writeByte('"');
        return;
    }

    if (multi)
        try writer.writeAll("\"\"");

    if (multi and str[0] == '\n')
        try writer.writeByte(str[0])
    else if (multi and str.len > 1 and str[0] == '\r' and str[1] == '\n')
        try writer.writeAll("\r\n");

    for (str) |c| switch (c) {
        0...9, 11...12, 14...31, '"', '\\' => {
            switch (c) {
                8 => try writer.writeAll("\\b"),
                '\t' => try writer.writeAll("\\t"),
                12 => try writer.writeAll("\\f"),
                '"', '\\' => {
                    try writer.writeByte('\\');
                    try writer.writeByte(c);
                },
                else => {
                    try writer.writeAll("\\u00");
                    try writer.writeByte(charset[c >> 4]);
                    try writer.writeByte(charset[c & 15]);
                },
            }
        },
        '\n' => if (multi) try writer.writeByte('\n') else try writer.writeAll("\\n"),
        '\r' => if (multi) try writer.writeByte('\r') else try writer.writeAll("\\r"),
        else => try writer.writeByte(c),
    };
    try writer.writeByte('"');
    if (multi)
        try writer.writeAll("\"\"");
}

fn escapeString(writer: *std.Io.Writer, str: []const u8) !void {
    return escapeStringImpl(writer, str, true);
}

const EncodeInfo = struct {
    root: bool = true,
    isName: bool = false,
    keyName: []const u8 = "",
    tracked: *std.AutoHashMapUnmanaged(*const anyopaque, void),
    tagged: *std.array_hash_map.String([]const u8),
};

fn createIndex(allocator: std.mem.Allocator, all: []const u8, key: []const u8) ![]const u8 {
    if (!Parser.isPlainText(key)) {
        var allocating: std.Io.Writer.Allocating = try .initCapacity(allocator, key.len + 2);
        defer allocating.deinit();
        try escapeStringImpl(&allocating.writer, key, false);
        if (all.len == 0)
            return try allocator.dupe(u8, allocating.written());
        return try std.mem.join(allocator, ".", &[_][]const u8{
            all,
            allocating.written(),
        });
    }
    if (all.len == 0)
        return try allocator.dupe(u8, key);
    return try std.mem.join(allocator, ".", &[_][]const u8{ all, key });
}

fn encodeArrayPartial(L: *VM.lua.State, allocator: std.mem.Allocator, arraySize: usize, writer: *std.Io.Writer, info: EncodeInfo) anyerror!void {
    try L.rawcheckstack(5);
    if (info.tracked.count() >= MAX_DEPTH)
        return L.Zerror("table is too deep");
    var size: usize = 0;
    var i: i32 = L.rawiter(-1, 0);
    while (i >= 0) : (i = L.rawiter(-1, i)) {
        switch (L.typeOf(-2)) {
            .Number => {},
            else => |t| return L.Zerrorf("invalid key type (expected number, got {s})", .{(VM.lapi.typename(t))}),
        }
        switch (L.typeOf(-1)) {
            .String => {
                size += 1;
                const value = L.tostring(-1) orelse unreachable;
                try escapeString(writer, value);
                if (size != arraySize) try writer.writeAll(", ");
            },
            .Number => {
                size += 1;
                const num = L.Lchecknumber(-1);
                if (std.math.isNan(num) or std.math.isInf(num))
                    return L.Zerror("invalid number value (cannot be inf or nan)");
                const value = L.tostring(-1) orelse std.debug.panic("Number failed to convert to string\n", .{});
                try writer.writeAll(value);
                if (size != arraySize)
                    try writer.writeAll(", ");
            },
            .Boolean => {
                size += 1;
                if (L.toboolean(-1))
                    try writer.writeAll("true")
                else
                    try writer.writeAll("false");
                if (size != arraySize)
                    try writer.writeAll(", ");
            },
            .Table => {
                size += 1;
                const tablePtr = L.topointer(-1).?;

                if (info.tracked.contains(tablePtr))
                    return L.Zerror("table circular reference");
                try info.tracked.put(allocator, tablePtr, undefined);
                defer std.debug.assert(info.tracked.remove(tablePtr));

                const tableSize = L.objlen(-1);
                const j: i32 = L.rawiter(-1, 0);
                if (tableSize > 0 or j < 0) {
                    if (j >= 0) {
                        switch (L.typeOf(-2)) {
                            .Number => {},
                            else => |t| return L.Zerrorf("invalid key type (expected number, got {s})", .{(VM.lapi.typename(t))}),
                        }
                        L.pop(2);
                        try writer.writeByte('[');
                        try encodeArrayPartial(L, allocator, tableSize, writer, .{
                            .root = false,
                            .tracked = info.tracked,
                            .tagged = info.tagged,
                        });
                        try writer.writeByte(']');
                    } else {
                        try writer.writeAll("[]");
                    }
                    if (size != arraySize)
                        try writer.writeAll(", ");
                } else {
                    L.pop(2);
                    try writer.writeAll("{");
                    try encodeTable(L, allocator, writer, .{
                        .root = false,
                        .tracked = info.tracked,
                        .tagged = info.tagged,
                    });
                    try writer.writeAll("}");
                    if (size != arraySize)
                        try writer.writeAll(", ");
                }
            },
            else => |t| return L.Zerrorf("unsupported value type (got {s})", .{(VM.lapi.typename(t))}),
        }
        L.pop(2);
    }

    if (arraySize != size)
        return L.Zerrorf("array size mismatch (expected {d}, got {d})", .{ arraySize, size });
}

fn encodeTable(L: *VM.lua.State, allocator: std.mem.Allocator, writer: *std.Io.Writer, info: EncodeInfo) anyerror!void {
    try L.rawcheckstack(5);
    if (info.tracked.count() >= MAX_DEPTH)
        return L.Zerror("table is too deep");
    var emitted = false;
    var i: i32 = L.rawiter(-1, 0);
    while (i >= 0) : (i = L.rawiter(-1, i)) {
        switch (L.typeOf(-2)) {
            .String => {},
            else => |t| return L.Zerrorf("invalid key type (expected string, got {s})", .{(VM.lapi.typename(t))}),
        }
        const key = L.tostring(-2) orelse unreachable;
        switch (L.typeOf(-1)) {
            .String => {
                const name = try createIndex(allocator, "", key);
                defer allocator.free(name);
                if (!info.root) {
                    if (emitted)
                        try writer.writeAll(", ");
                    emitted = true;
                }
                try writer.writeAll(name);
                try writer.writeAll(" = ");
                const value = L.tostring(-1) orelse unreachable;
                try escapeString(writer, value);
                if (info.root)
                    try writer.writeByte('\n');
            },
            .Number => {
                const num = L.Lchecknumber(-1);
                if (std.math.isNan(num) or std.math.isInf(num))
                    return L.Zerror("invalid number value (cannot be inf or nan)");
                const name = try createIndex(allocator, "", key);
                defer allocator.free(name);
                if (!info.root) {
                    if (emitted)
                        try writer.writeAll(", ");
                    emitted = true;
                }
                try writer.writeAll(name);
                try writer.writeAll(" = ");
                const value = L.tostring(-1) orelse std.debug.panic("Number failed to convert to string\n", .{});
                try writer.writeAll(value);

                if (info.root)
                    try writer.writeByte('\n');
            },
            .Boolean => {
                const name = try createIndex(allocator, "", key);
                defer allocator.free(name);
                if (!info.root) {
                    if (emitted)
                        try writer.writeAll(", ");
                    emitted = true;
                }
                try writer.writeAll(name);
                try writer.writeAll(" = ");
                if (L.toboolean(-1))
                    try writer.writeAll("true")
                else
                    try writer.writeAll("false");

                if (info.root)
                    try writer.writeByte('\n');
            },
            .Table => {},
            else => |t| return L.Zerrorf("unsupported value type (got {s})", .{(VM.lapi.typename(t))}),
        }
        L.pop(2);
    }

    i = L.rawiter(-1, 0);
    while (i >= 0) : (i = L.rawiter(-1, i)) {
        switch (L.typeOf(-2)) {
            .String => {},
            else => |t| return L.Zerrorf("invalid key type (expected string, got {s})", .{(VM.lapi.typename(t))}),
        }
        switch (L.typeOf(-1)) {
            .String, .Number, .Boolean => {},
            .Table => {
                const key = L.tostring(-2).?;
                const tablePtr = L.topointer(-1).?;

                if (info.tracked.contains(tablePtr))
                    return L.Zerror("table circular reference");
                try info.tracked.put(allocator, tablePtr, undefined);
                defer std.debug.assert(info.tracked.remove(tablePtr));

                const tableSize = L.objlen(-1);
                const j: i32 = L.rawiter(-1, 0);
                if (tableSize > 0 or j < 0) {
                    if (!info.root) {
                        if (emitted)
                            try writer.writeAll(", ");
                        emitted = true;
                    }
                    const name = try createIndex(allocator, "", key);
                    defer allocator.free(name);
                    try writer.writeAll(name);
                    try writer.writeAll(" = ");
                    if (j >= 0) {
                        L.pop(2);
                        try writer.writeByte('[');
                        try encodeArrayPartial(L, allocator, tableSize, writer, .{
                            .root = false,
                            .tracked = info.tracked,
                            .tagged = info.tagged,
                        });
                        try writer.writeByte(']');
                        if (info.root)
                            try writer.writeByte('\n');
                    } else {
                        try writer.writeAll("[]");
                        if (info.root)
                            try writer.writeByte('\n');
                    }
                } else {
                    L.pop(2);
                    if (!info.root) {
                        const name = try createIndex(allocator, "", key);
                        defer allocator.free(name);
                        if (emitted)
                            try writer.writeAll(", ");
                        emitted = true;
                        try writer.writeAll(name);
                        try writer.writeAll(" = {");
                        try encodeTable(L, allocator, writer, .{
                            .root = false,
                            .tracked = info.tracked,
                            .tagged = info.tagged,
                        });
                        try writer.writeByte('}');
                    } else {
                        const name = try createIndex(allocator, info.keyName, key);
                        defer allocator.free(name);
                        var allocating: std.Io.Writer.Allocating = .init(allocator);
                        defer allocating.deinit();
                        try encodeTable(L, allocator, &allocating.writer, .{
                            .tracked = info.tracked,
                            .tagged = info.tagged,
                            .keyName = name,
                        });
                        if (allocating.written().len > 0) {
                            const nameCopy = try allocator.dupe(u8, name);
                            errdefer allocator.free(nameCopy);
                            const valueCopy = try allocating.toOwnedSlice();
                            errdefer allocator.free(valueCopy);
                            if (try info.tagged.fetchPut(allocator, nameCopy, valueCopy)) |old| {
                                allocator.free(nameCopy);
                                allocator.free(old.value);
                            }
                        }
                    }
                }
            },
            else => unreachable, // checked first loop above
        }
        L.pop(2);
    }
}

fn encode(L: *VM.lua.State, allocator: std.mem.Allocator, writer: *std.Io.Writer, info: EncodeInfo) !void {
    try encodeTable(L, allocator, writer, info);

    const tagged_count = info.tagged.count();
    if (writer.end > 0 and tagged_count > 0)
        try writer.writeByte('\n');

    var iter = info.tagged.iterator();
    var pos: usize = 0;
    while (iter.next()) |k| {
        pos += 1;
        const key = k.key_ptr.*;
        const value = k.value_ptr.*;

        try writer.writeByte('[');
        try writer.writeAll(key);
        try writer.writeAll("]\n");
        try writer.writeAll(value);
        if (tagged_count != pos)
            try writer.writeByte('\n');
    }
}
const WHITESPACE = [_]u8{ 32, '\t' };
const WHITESPACE_LINE = [_]u8{ 32, '\t', '\r', '\n' };
const DELIMITER = [_]u8{ 32, '\t', '\r', '\n', '}', ']', ',' };
const NEWLINE = [_]u8{ '\r', '\n' };

fn decodeGenerateName(L: *VM.lua.State, name: []const u8, comptime includeLast: bool) !void {
    var last_pos: usize = 0;
    var p: usize = 0;
    var segments: usize = 0;
    while (p < name.len) switch (name[p]) {
        '"', '\'' => {
            if (segments >= MAX_DEPTH)
                return Error.TooDeep;
            segments += 1;
            try L.rawcheckstack(4);
            const slice = name[last_pos..];
            try L.newtable();
            var tempInfo = DecodeInfo{};
            const str_p = try decodeString(L, slice, false, &tempInfo);
            if (slice.len == str_p) {
                L.pop(2);
                break;
            }
            p += str_p;
            L.pushvalue(-1);
            const ttype = L.rawget(-4);
            if (ttype.isnoneornil()) {
                L.pop(1);
                L.pushvalue(-2);
                try L.rawset(-4);
            } else if (ttype != .Table) return Error.InvalidTable else {
                L.remove(-2);
                L.remove(-2);
            }
            p += Parser.nextNonCharacter(name[p..], &WHITESPACE);
            if (p < name.len and name[p] == '.') {
                p += 1;
                p += Parser.nextNonCharacter(name[p..], &WHITESPACE);
            }
            last_pos = p;
        },
        '.' => {
            if (segments >= MAX_DEPTH)
                return Error.TooDeep;
            segments += 1;
            try L.rawcheckstack(4);
            const slice = name[last_pos..p];
            p += 1;
            try L.newtable();
            try validateWord(slice);
            try L.pushlstring(slice);
            L.pushvalue(-1);
            const ttype = L.rawget(-4);
            if (ttype.isnoneornil()) {
                L.pop(1);
                L.pushvalue(-2);
                try L.rawset(-4);
            } else if (ttype != .Table) return Error.InvalidTable else {
                L.remove(-2);
                L.remove(-2);
            }
            last_pos = p;
        },
        else => p += 1,
    };

    if (last_pos >= name.len)
        return Error.InvalidTable;

    try L.rawcheckstack(4);
    const slice = name[last_pos..];
    if (includeLast)
        try L.newtable();
    if (slice[0] == '\'' or slice[0] == '"') {
        var tempInfo = DecodeInfo{};
        _ = decodeString(L, slice, false, &tempInfo) catch return Error.InvalidIndexString;
    } else {
        try validateWord(slice);
        try L.pushlstring(slice);
    }
    if (includeLast) {
        L.pushvalue(-1);
        const ttype = L.rawget(-4);
        if (ttype.isnoneornil()) {
            L.pop(1);
            L.pushvalue(-2);
            try L.rawset(-4);
        } else if (ttype != .Table) return Error.InvalidTable else {
            L.remove(-2);
            L.remove(-2);
        }
    }
}

fn decodeString(L: *VM.lua.State, string: []const u8, comptime multi: bool, info: *DecodeInfo) !usize {
    if (string.len < if (multi) 6 else 2)
        return Error.InvalidString;
    if (multi) {
        if (std.mem.eql(u8, string[0..3], string[3..6])) {
            try L.pushstring("");
            return 6;
        }
    } else if (string[0] == string[1]) {
        try L.pushstring("");
        return 2;
    }

    const delim = string[0];
    const literal = delim == '\'';

    const allocator = Scheduler.fromState(L).allocator();

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);
    var end: usize = if (multi) 3 else 1;
    info.pos += end;
    try buf.ensureUnusedCapacity(allocator, string.len);
    const eof = comp: {
        while (end < string.len) {
            const c = string[end];
            if (c == '\\' and !literal) {
                end += 1;
                info.pos += 1;
                if (end >= string.len)
                    return Error.MissingString;
                if (string[end] == 'u' or string[end] == 'U') {
                    const hex_len: usize = if (string[end] == 'u') 4 else 8;
                    end += 1;
                    info.pos += 1;
                    if (end + hex_len >= string.len)
                        return Error.MissingString;
                    const hex = string[end .. end + hex_len];
                    for (hex) |ch| {
                        if (!std.ascii.isHex(ch))
                            return Error.InvalidString;
                    }
                    const cp = std.fmt.parseInt(u21, hex, 16) catch return Error.InvalidString;
                    var utf8_buf: [4]u8 = undefined;
                    const utf8_len = std.unicode.utf8Encode(cp, &utf8_buf) catch return Error.InvalidString;
                    try buf.appendSlice(allocator, utf8_buf[0..utf8_len]);
                    end += hex_len;
                    info.pos += hex_len;
                } else {
                    switch (string[end]) {
                        'b' => try buf.append(allocator, 8),
                        't' => try buf.append(allocator, 9),
                        'n' => try buf.append(allocator, 10),
                        'f' => try buf.append(allocator, 12),
                        'r' => try buf.append(allocator, 13),
                        '"' => try buf.append(allocator, '"'),
                        '\\' => try buf.append(allocator, '\\'),
                        else => return Error.InvalidString,
                    }
                    end += 1;
                    info.pos += 1;
                }
                continue;
            } else if (multi) {
                if (c == '\n' or c == '\r') {
                    if (end == 3) {
                        if (c == '\r') {
                            if (end + 2 >= string.len)
                                return Error.MissingString;
                            if (string[end + 1] == '\n')
                                end += 1;
                        }
                        end += 1;
                        info.pos += 1;
                        continue;
                    }
                } else if (c < 32)
                    return Error.InvalidString;
            } else if (c < 32)
                return Error.InvalidString;
            end += 1;
            info.pos += 1;
            if (multi and end + 2 > string.len)
                return Error.MissingString;
            if (c == delim)
                if (multi) {
                    if (std.mem.eql(u8, string[end .. end + 2], &[_]u8{ c, c })) {
                        end += 2;
                        info.pos += 2;
                        break :comp true;
                    }
                } else break :comp true;
            try buf.append(allocator, c);
        }
        break :comp false;
    };
    if (!eof)
        return Error.InvalidStringEof;
    try L.pushlstring(buf.items);
    return end;
}

fn decodeArray(L: *VM.lua.State, string: []const u8, info: *DecodeInfo) !usize {
    if (string.len < 2)
        return Error.MissingArray;
    if (info.depth >= MAX_DEPTH)
        return Error.TooDeep;
    info.depth += 1;
    defer info.depth -= 1;

    try L.rawcheckstack(2);
    try L.newtable();

    if (string[1] == ']')
        return 2;

    info.pos += 1;
    var end: usize = 1;
    var size: i32 = 0;
    const eof = comp: {
        while (end < string.len) {
            var adjustment = Parser.nextNonCharacter(string[end..], &WHITESPACE_LINE);
            end += adjustment;
            info.pos += adjustment;
            if (end >= string.len)
                return Error.MissingArray;
            if (string[end] == ']') {
                end += 1;
                break :comp true;
            }
            size += 1;

            end += try decodeValue(L, string[end..], info);

            try L.rawseti(-2, size);

            adjustment = Parser.nextNonCharacter(string[end..], &WHITESPACE_LINE);
            end += adjustment;
            info.pos += adjustment;

            if (end >= string.len)
                return Error.MissingArray;
            const c = string[end];
            end += 1;
            info.pos += 1;
            if (c == ']')
                break :comp true;
            if (c != ',')
                return Error.InvalidArray;
        }
        break :comp false;
    };
    if (!eof) return Error.InvalidArrayEof;
    return end;
}

fn decodeTable(L: *VM.lua.State, string: []const u8, info: *DecodeInfo) !usize {
    if (string.len < 2)
        return Error.MissingTable;
    if (info.depth >= MAX_DEPTH)
        return Error.TooDeep;
    info.depth += 1;
    defer info.depth -= 1;

    try L.rawcheckstack(3);
    try L.newtable();

    if (string[1] == '}')
        return 2;

    const main = L.gettop();

    info.pos += 1;
    var end: usize = 1;
    const eof = comp: {
        while (end < string.len) {
            var adjustment = Parser.nextNonCharacter(string[end..], &WHITESPACE_LINE);
            end += adjustment;
            info.pos += adjustment;
            if (end >= string.len)
                return Error.MissingTable;
            if (string[end] == '}') {
                end += 1;
                break :comp true;
            }

            const pos = Parser.nextCharacter(string[end..], &[_]u8{'='});
            const variable_name = Parser.trimSpace(string[end .. end + pos]);
            end += pos + 1;
            info.pos += pos + 1;

            if (end >= string.len)
                return Error.InvalidCharacter;

            adjustment = Parser.nextNonCharacter(string[end..], &WHITESPACE_LINE);
            end += adjustment;
            info.pos += adjustment;

            try decodeGenerateName(L, variable_name, false);

            adjustment = Parser.nextNonCharacter(string[end..], &WHITESPACE_LINE);
            end += adjustment;
            info.pos += adjustment;

            end += try decodeValue(L, string[end..], info);

            try L.settable(-3);

            returnTop(L, @intCast(main));

            adjustment = Parser.nextNonCharacter(string[end..], &WHITESPACE_LINE);
            end += adjustment;
            info.pos += adjustment;

            if (end >= string.len)
                return Error.MissingTable;
            const c = string[end];
            end += 1;
            info.pos += 1;
            if (c == '}')
                break :comp true;
            if (c != ',')
                return Error.InvalidTable;
        }
        break :comp false;
    };
    if (!eof) return Error.InvalidTableEof;
    return end;
}

fn decodeValue(L: *VM.lua.State, string: []const u8, info: *DecodeInfo) anyerror!usize {
    if (string.len == 0)
        return Error.InvalidCharacter;
    switch (string[0]) {
        '"', '\'' => |c| {
            if (string.len > 2 and string[1] == c and string[2] == c)
                return decodeString(L, string, true, info) catch return Error.InvalidString;
            return decodeString(L, string, false, info) catch return Error.InvalidString;
        },
        '[' => return try decodeArray(L, string, info),
        '{' => return try decodeTable(L, string, info),
        '0'...'9', '-' => {
            const end = Parser.nextCharacter(string, &DELIMITER);
            if (std.mem.indexOfScalar(u8, string[0..end], ':') != null)
                try L.pushlstring(string[0..end])
            else {
                const num = std.fmt.parseFloat(f64, string[0..end]) catch return Error.InvalidNumber;
                L.pushnumber(num);
            }
            return end;
        },
        't' => {
            // TODO: static eql u32 == u32 [0..4] "true"
            if (string.len > 3 and std.mem.eql(u8, string[0..4], "true"))
                L.pushboolean(true)
            else
                return Error.InvalidLiteral;
            return 4;
        },
        'f' => {
            // TODO: static eql u32 == u32 [1..5] "alse"
            if (string.len > 4 and std.mem.eql(u8, string[0..5], "false"))
                L.pushboolean(false)
            else
                return Error.InvalidLiteral;
            return 5;
        },
        else => return Error.InvalidTable,
    }
}

fn validateWord(slice: []const u8) !void {
    for (slice) |b| switch (b) {
        '0'...'9', 'A'...'Z', 'a'...'z', '-', '_', '\'', '.' => {},
        else => return Error.InvalidCharacter,
    };
}

fn returnTop(L: *VM.lua.State, lastTop: i32) void {
    const diff = @as(i32, @intCast(L.gettop())) - lastTop;
    if (diff > 0)
        L.pop(diff);
}

const DecodeInfo = struct {
    pos: usize = 0,
    depth: usize = 0,
};

fn decode(L: *VM.lua.State, string: []const u8, info: *DecodeInfo) !void {
    try L.newtable();
    errdefer L.pop(1);
    const main = L.gettop();
    var pos = Parser.nextNonCharacter(string, &WHITESPACE);
    var scan: usize = 0;
    while (pos < string.len) switch (string[pos]) {
        '\n' => {
            pos += 1;
            scan = pos;
        },
        '#' => pos += Parser.nextCharacter(string[pos..], &NEWLINE),
        '=' => {
            const variable_name = Parser.trimSpace(string[scan..pos]);
            info.pos = pos;
            pos += 1;

            if (pos >= string.len)
                return Error.InvalidCharacter;

            pos += Parser.nextNonCharacter(string[pos..], &WHITESPACE);

            const last = L.gettop();
            info.pos = pos;
            try decodeGenerateName(L, variable_name, false);

            pos += try decodeValue(L, string[pos..], info);
            info.pos = pos;

            try L.settable(-3);

            returnTop(L, @intCast(last));

            pos += Parser.nextNonCharacter(string[pos..], &WHITESPACE);
        },
        '[' => {
            if (pos + 2 >= string.len)
                return Error.InvalidTable;

            returnTop(L, @intCast(main));

            if (string[pos + 1] == '[') {
                const slice = string[pos + 2 ..];
                const last = std.mem.indexOfScalar(u8, slice, ']') orelse slice.len;
                const array_name = Parser.trimSpace(slice[0..last]);

                info.pos = pos;
                if (!std.mem.startsWith(u8, slice[last..], "]]"))
                    return Error.InvalidArray;

                info.pos = pos + 2;
                try decodeGenerateName(L, array_name, true);
                const array_size = L.objlen(-1);
                try L.newtable();
                L.pushvalue(-1);
                try L.rawseti(-3, @intCast(array_size + 1));

                pos += 2 + last + 2;
                scan = pos;
                continue;
            }

            const slice = string[pos + 1 ..];
            info.pos = pos;
            const last = std.mem.indexOfScalar(u8, slice, ']') orelse return Error.InvalidTable;
            const table_name = Parser.trimSpace(slice[0..last]);

            info.pos = pos + 1;
            try decodeGenerateName(L, table_name, true);

            pos += 1 + last + 1;
            scan = pos;
        },
        else => pos += 1,
    };
    returnTop(L, @intCast(main));
}

pub fn lua_encode(L: *VM.lua.State) !i32 {
    try L.Zchecktype(1, .Table);
    const allocator = Scheduler.fromState(L).allocator();

    if (L.gettop() != 1)
        L.settop(1);

    var allocating: std.Io.Writer.Allocating = .init(allocator);
    defer allocating.deinit();

    var tagged: std.array_hash_map.String([]const u8) = .empty;
    defer {
        var iter = tagged.iterator();
        while (iter.next()) |entry| {
            allocator.free(entry.key_ptr.*);
            allocator.free(entry.value_ptr.*);
        }
        tagged.deinit(allocator);
    }

    var tracked: std.AutoHashMapUnmanaged(*const anyopaque, void) = .empty;
    defer tracked.deinit(allocator);

    const info = EncodeInfo{
        .tagged = &tagged,
        .tracked = &tracked,
    };

    try encode(L, allocator, &allocating.writer, info);

    try L.pushlstring(allocating.written());

    return 1;
}

pub fn lua_decode(L: *VM.lua.State) !i32 {
    const string = try L.Zcheckvalue([]const u8, 1, null);
    if (string.len == 0) {
        L.pushnil();
        return 1;
    }

    var info = DecodeInfo{};

    decode(L, string, &info) catch |err| {
        const lineInfo = Parser.getLineInfo(string, info.pos);
        switch (err) {
            else => return L.Zerrorf("{s} at line {d}, col {d}", .{ @errorName(err), lineInfo.line, lineInfo.col }),
        }
    };

    return 1;
}
