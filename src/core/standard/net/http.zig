const std = @import("std");
const luau = @import("luau");

const Zune = @import("zune");

const Scheduler = Zune.Runtime.Scheduler;
const Scripting = Zune.Runtime.Scripting;

const VM = luau.VM;

const ParsedHeaders = struct {
    end_pos: usize,
    content_length: i64 = -1,
    is_chunked: bool = false,
    connection_close: bool = false,
};

const HeaderOutcome = union(enum) {
    done: ParsedHeaders,
    need_more,
    err: []const u8,
};

const HeaderCapture = union(enum) {
    none,
    single: []const u8,
    merged,
};

const TOKEN_LOWER: [256]u8 = blk: {
    var table: [256]u8 = @splat(0);
    for ('A'..('Z' + 1)) |c|
        table[c] = c + 32;
    for ('a'..('z' + 1)) |c|
        table[c] = c;
    for ('0'..('9' + 1)) |c|
        table[c] = c;
    table['-'] = '-';
    table['_'] = '_';
    break :blk table;
};

const VALUE_OK: [256]bool = blk: {
    var table: [256]bool = @splat(false);
    table['\t'] = true;
    for (0x20..0x7F) |c| table[c] = true;
    break :blk table;
};

inline fn asU32(comptime s: *const [4]u8) u32 {
    return @bitCast(s.*);
}

fn hasConnectionClose(value: []const u8) bool {
    var iter = std.mem.splitScalar(u8, value, ',');
    while (iter.next()) |part| {
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, part, " \t"), "close"))
            return true;
    }
    return false;
}

fn parseDecimal(slice: []const u8) ?u64 {
    if (slice.len == 0 or slice.len > 15)
        return null;

    var n: u64 = 0;
    for (slice) |b| {
        if (b < '0' or b > '9')
            return null;
        n = n * 10 + (b - '0');
    }
    return n;
}

fn pushErrorResult(L: *VM.lua.State, msg: []const u8) !i32 {
    L.pushnil();
    try L.pushlstring(msg);
    return 2;
}

fn pushNeedMore(L: *VM.lua.State) i32 {
    L.pushnil();
    return 1;
}

fn parseMethod(buf: []const u8) ?[]const u8 {
    if (buf.len < 8)
        return null;
    return switch (@as(u32, @bitCast(buf[0..4].*))) {
        asU32("GET ") => "GET",
        asU32("PUT ") => "PUT",
        asU32("POST") => if (buf[4] == ' ') "POST" else null,
        asU32("HEAD") => if (buf[4] == ' ') "HEAD" else null,
        asU32("PATC") => if (buf[4] == 'H' and buf[5] == ' ') "PATCH" else null,
        asU32("DELE") => if (@as(u32, @bitCast(buf[3..7].*)) == asU32("ETE ")) "DELETE" else null,
        asU32("OPTI") => if (@as(u32, @bitCast(buf[4..8].*)) == asU32("ONS ")) "OPTIONS" else null,
        asU32("CONN") => if (@as(u32, @bitCast(buf[4..8].*)) == asU32("ECT ")) "CONNECT" else null,
        else => null,
    };
}

fn parseHeadersTable(
    L: *VM.lua.State,
    buf: []const u8,
    start_pos: usize,
    max_headers: u32,
    max_header_size: u32,
    count_all: bool,
) !HeaderOutcome {
    const size = buf.len;
    var pos = start_pos;
    var headers_count: u32 = 0;
    var content_length: i64 = -1;
    var is_chunked = false;
    var connection_close = false;
    var cl_val: HeaderCapture = .none;
    var te_val: HeaderCapture = .none;
    var conn_val: HeaderCapture = .none;

    try L.createtable(0, 8);
    const tbl_idx: i32 = @intCast(L.gettop());
    var keep_table = false;
    defer if (!keep_table) L.settop(tbl_idx - 1);

    var name_stack: [256]u8 = undefined;

    while (true) {
        if (pos >= size)
            return .need_more;
        if (buf[pos] == '\r') {
            if (pos + 1 >= size)
                return .need_more;
            if (buf[pos + 1] != '\n')
                return .{ .err = "invalid header line" };
            pos += 2;
            break;
        }

        const max_line = @as(usize, max_header_size) + 1;
        const line_limit = pos + @min(size - pos, max_line);

        var i = pos;
        var colon: ?usize = null;
        while (i < line_limit) : (i += 1) {
            const b = buf[i];
            const low = TOKEN_LOWER[b];
            if (low != 0) {
                if (i - pos < name_stack.len)
                    name_stack[i - pos] = low;
            } else if (b == ':') {
                colon = i;
                break;
            } else {
                return .{ .err = "invalid header line" };
            }
        }
        const colon_pos = colon orelse {
            if (i - pos == max_line)
                return .{ .err = "header too large" };
            return .need_more;
        };

        var j = colon_pos + 1;
        if (j + 1 < line_limit and buf[j] == ' ' and buf[j + 1] != ' ' and buf[j + 1] != '\t') {
            j += 1;
        } else {
            while (j < line_limit and (buf[j] == ' ' or buf[j] == '\t'))
                j += 1;
        }
        if (j >= line_limit) {
            if (j - pos >= max_line)
                return .{ .err = "header too large" };
            return .need_more;
        }

        const value_start = j;
        var value_end: ?usize = null;
        while (j < line_limit) : (j += 1) {
            const b = buf[j];
            if (VALUE_OK[b]) {
                continue;
            } else if (b == '\r') {
                if (j + 1 >= size)
                    return .need_more;
                if (buf[j + 1] != '\n')
                    return .{ .err = "invalid header line" };
                value_end = j;
                break;
            } else {
                return .{ .err = "invalid header line" };
            }
        }
        const val_end = value_end orelse {
            if (j - pos == max_line)
                return .{ .err = "header too large" };
            return .need_more;
        };

        const name_len = colon_pos - pos;
        const value = buf[value_start..val_end];

        var heap_name: ?[]u8 = null;
        defer if (heap_name) |hn| Scheduler.fromState(L).allocator().free(hn);

        const lower_name: []const u8 = if (name_len <= name_stack.len)
            name_stack[0..name_len]
        else blk: {
            const dup = try std.ascii.allocLowerString(Scheduler.fromState(L).allocator(), buf[pos..colon_pos]);
            heap_name = dup;
            break :blk dup;
        };

        switch (name_len) {
            10 => if (std.mem.eql(u8, lower_name, "connection")) {
                conn_val = if (conn_val == .none) .{ .single = value } else .merged;
            },
            14 => if (std.mem.eql(u8, lower_name, "content-length")) {
                cl_val = if (cl_val == .none) .{ .single = value } else .merged;
            },
            17 => if (std.mem.eql(u8, lower_name, "transfer-encoding")) {
                te_val = if (te_val == .none) .{ .single = value } else .merged;
            },
            else => {},
        }

        try L.pushlstring(lower_name);
        if (headers_count == 0) {
            if (max_headers == 0)
                return .{ .err = "too many headers" };
            try L.pushlstring(value);
            try L.rawset(tbl_idx);
            headers_count = 1;
        } else {
            L.pushvalue(-1);
            if (L.rawget(tbl_idx) == .Nil) {
                L.pop(1);
                if (headers_count >= max_headers)
                    return .{ .err = "too many headers" };
                headers_count += 1;
                try L.pushlstring(value);
                try L.rawset(tbl_idx);
            } else {
                if (count_all and headers_count >= max_headers)
                    return .{ .err = "too many headers" };
                const existing = L.tolstring(-1) orelse "";
                if (existing.len + value.len > max_header_size)
                    return .{ .err = "header too large" };

                var joined_stack: [512]u8 = undefined;
                const joined_len = existing.len + 1 + value.len;
                const use_heap = joined_len > joined_stack.len;
                const joined = if (use_heap)
                    try Scheduler.fromState(L).allocator().alloc(u8, joined_len)
                else
                    joined_stack[0..joined_len];
                defer if (use_heap) Scheduler.fromState(L).allocator().free(joined);

                @memcpy(joined[0..existing.len], existing);
                joined[existing.len] = ',';
                @memcpy(joined[existing.len + 1 ..], value);
                L.pop(1);
                try L.pushlstring(joined);
                try L.rawset(tbl_idx);
                if (count_all)
                    headers_count += 1;
            }
        }

        pos = val_end + 2;
    }

    if (cl_val != .none and te_val != .none)
        return .{ .err = "conflicting content length and transfer encoding" };

    switch (cl_val) {
        .single => |v| {
            const parsed = parseDecimal(v) orelse return .{ .err = "invalid content length" };
            content_length = @intCast(parsed);
        },
        .merged => {
            if (L.rawgetfield(tbl_idx, "content-length") == .String) {
                const parsed = parseDecimal(L.tolstring(-1) orelse "") orelse
                    return .{ .err = "invalid content length" };
                content_length = @intCast(parsed);
            }
            L.pop(1);
        },
        .none => switch (te_val) {
            .single => |v| {
                if (!std.ascii.eqlIgnoreCase(v, "chunked"))
                    return .{ .err = "unsupported transfer encoding" };
                is_chunked = true;
            },
            .merged => {
                if (L.rawgetfield(tbl_idx, "transfer-encoding") == .String) {
                    if (!std.ascii.eqlIgnoreCase(L.tolstring(-1) orelse "", "chunked"))
                        return .{ .err = "unsupported transfer encoding" };
                    is_chunked = true;
                }
                L.pop(1);
            },
            .none => {},
        },
    }

    switch (conn_val) {
        .single => |v| connection_close = hasConnectionClose(v),
        .merged => {
            if (L.rawgetfield(tbl_idx, "connection") == .String)
                connection_close = hasConnectionClose(L.tolstring(-1) orelse "");
            L.pop(1);
        },
        .none => {},
    }

    keep_table = true;
    return .{ .done = .{
        .end_pos = pos,
        .content_length = content_length,
        .is_chunked = is_chunked,
        .connection_close = connection_close,
    } };
}

pub fn lua_parseRequestHead(L: *VM.lua.State) !i32 {
    const raw = try Scripting.getReadable(L, 1);
    const offset = try L.Zcheckvalue(u32, 2, null);
    const count = try L.Zcheckvalue(u32, 3, null);
    const max_uri = try L.Zcheckvalue(u32, 4, null);
    const max_headers = try L.Zcheckvalue(u32, 5, null);
    const max_header_size = try L.Zcheckvalue(u32, 6, null);

    const start: usize = offset;
    const end: usize = start + count;
    if (end > raw.len)
        return L.Zerror("access out of bounds");

    const buf = raw[start..end];
    if (buf.len < 16)
        return pushNeedMore(L);

    const method = parseMethod(buf) orelse return pushErrorResult(L, "unknown method");
    var pos = method.len + 1;

    var uri_slice: []const u8 = undefined;
    var uri_encoded = false;
    switch (buf[pos]) {
        '/' => {
            if (pos + 1 < buf.len and buf[pos + 1] == ' ') {
                uri_slice = "/";
                pos += 2;
            } else {
                const max_len = @as(usize, max_uri) + 1;
                const scan_limit = pos + @min(buf.len - pos, max_len);
                var i = pos + 1;
                var space: ?usize = null;
                while (i < scan_limit) : (i += 1) {
                    const b = buf[i];
                    if (b == ' ') {
                        space = i;
                        break;
                    }
                    if (b < 0x21 or b > 0x7E or b == '\\')
                        return pushErrorResult(L, "invalid request target");
                    if (b == '%')
                        uri_encoded = true;
                }
                const sp = space orelse {
                    if (buf.len - pos > max_uri)
                        return pushErrorResult(L, "URI too large");
                    return pushNeedMore(L);
                };
                uri_slice = buf[pos..sp];
                pos = sp + 1;
            }
        },
        '*' => {
            if (pos + 1 >= buf.len)
                return pushNeedMore(L);
            if (buf[pos + 1] != ' ')
                return pushErrorResult(L, "invalid request target");
            uri_slice = "*";
            pos += 2;
        },
        else => {
            if (!std.mem.eql(u8, method, "CONNECT"))
                return pushErrorResult(L, "invalid request target");
            const max_len = @as(usize, max_uri) + 1;
            const scan_limit = pos + @min(buf.len - pos, max_len);
            var i = pos;
            var space: ?usize = null;
            var has_colon = false;
            while (i < scan_limit) : (i += 1) {
                const b = buf[i];
                if (b == ' ') {
                    space = i;
                    break;
                }
                if (b < 0x21 or b > 0x7E or b == '\\' or b == '/')
                    return pushErrorResult(L, "invalid request target");
                if (b == ':')
                    has_colon = true;
            }
            const sp = space orelse {
                if (buf.len - pos > max_uri)
                    return pushErrorResult(L, "URI too large");
                return pushNeedMore(L);
            };
            if (!has_colon or sp == pos)
                return pushErrorResult(L, "invalid request target");
            uri_slice = buf[pos..sp];
            pos = sp + 1;
        },
    }

    if (buf.len - pos < 10)
        return pushNeedMore(L);
    if (@as(u32, @bitCast(buf[pos..][0..4].*)) != asU32("HTTP"))
        return pushErrorResult(L, "unknown protocol");
    const is_http11 = switch (@as(u32, @bitCast(buf[pos + 4 ..][0..4].*))) {
        asU32("/1.1") => true,
        asU32("/1.0") => false,
        else => return pushErrorResult(L, "unsupported protocol"),
    };

    if (buf[pos + 8] != '\r' or buf[pos + 9] != '\n')
        return pushErrorResult(L, "unknown protocol");
    pos += 10;

    try L.rawcheckstack(9);
    const parsed = switch (try parseHeadersTable(L, buf, pos, max_headers, max_header_size, false)) {
        .done => |d| d,
        .need_more => return pushNeedMore(L),
        .err => |msg| return pushErrorResult(L, msg),
    };
    const tbl_idx: i32 = @intCast(L.gettop());

    L.pushunsigned(@intCast(start + parsed.end_pos));
    try L.pushlstring(method);
    try L.pushlstring(uri_slice);
    L.pushboolean(uri_encoded);
    L.pushboolean(is_http11 and !parsed.connection_close);
    L.pushvalue(tbl_idx);
    L.pushnumber(@floatFromInt(parsed.content_length));
    L.pushboolean(parsed.is_chunked);
    L.remove(tbl_idx);
    return 8;
}

pub fn lua_parseResponseHead(L: *VM.lua.State) !i32 {
    const raw = try Scripting.getReadable(L, 1);
    const offset = try L.Zcheckvalue(u32, 2, null);
    const count = try L.Zcheckvalue(u32, 3, null);
    const max_headers = try L.Zcheckvalue(u32, 4, null);
    const max_header_size = try L.Zcheckvalue(u32, 5, null);

    const start: usize = offset;
    const end: usize = start + count;
    if (end > raw.len)
        return L.Zerror("access out of bounds");

    const buf = raw[start..end];
    if (buf.len < 12)
        return pushNeedMore(L);

    const line_end = std.mem.indexOf(u8, buf[0..@min(buf.len, 66)], "\r\n") orelse {
        if (buf.len > 64)
            return pushErrorResult(L, "status line too large");
        return pushNeedMore(L);
    };
    if (line_end < 12)
        return pushNeedMore(L);

    if (@as(u32, @bitCast(buf[0..4].*)) != asU32("HTTP"))
        return pushErrorResult(L, "unknown protocol");
    switch (@as(u32, @bitCast(buf[4..8].*))) {
        asU32("/1.1"), asU32("/1.0") => {},
        else => return pushErrorResult(L, "unsupported protocol"),
    }
    if (buf[8] != ' ')
        return pushErrorResult(L, "invalid status code");

    var code: u32 = 0;
    for (buf[9..12]) |b| {
        if (b < '0' or b > '9')
            return pushErrorResult(L, "invalid status code");
        code = code * 10 + (b - '0');
    }
    if (code < 100 or code > 599)
        return pushErrorResult(L, "invalid status code");

    const reason: ?[]const u8 = if (buf[12] == ' ' and line_end >= 13)
        buf[13..line_end]
    else if (buf[12] == '\r' and line_end == 12)
        null
    else
        return pushErrorResult(L, "invalid status code");

    try L.rawcheckstack(7);
    const parsed = switch (try parseHeadersTable(L, buf, line_end + 2, max_headers, max_header_size, true)) {
        .done => |d| d,
        .need_more => return pushNeedMore(L),
        .err => |msg| return pushErrorResult(L, msg),
    };
    const tbl_idx: i32 = @intCast(L.gettop());

    L.pushunsigned(@intCast(start + parsed.end_pos));
    L.pushunsigned(code);
    if (reason) |r|
        try L.pushlstring(r)
    else
        L.pushnil();
    L.pushvalue(tbl_idx);
    L.pushnumber(@floatFromInt(parsed.content_length));
    L.pushboolean(parsed.is_chunked);
    L.remove(tbl_idx);
    return 6;
}
