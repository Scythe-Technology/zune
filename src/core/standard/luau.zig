const std = @import("std");
const luau = @import("luau");
const json = @import("json");

const Zune = @import("zune");

const Scheduler = Zune.Runtime.Scheduler;
const Scripting = Zune.Runtime.Scripting;

const SerdeJson = @import("./serde/json.zig");

const VM = luau.VM;

pub const LIB_NAME = "luau";

pub fn lua_compile(L: *VM.lua.State) !i32 {
    const source = try L.Zcheckvalue([]const u8, 1, null);

    var compileOpts = luau.CompileOptions{
        .debugLevel = Zune.State.options.runtime.luau.debug_level,
        .optimizationLevel = Zune.State.options.runtime.luau.optimization_level,
    };

    if (try L.Zcheckvalue(?struct {
        debug_level: ?i32,
        optimization_level: ?i32,
        coverage_level: ?i32,
        type_info_level: ?i32,
        // vector_ctor: ?[:0]const u8,
        // vector_lib: ?[:0]const u8,
        // vector_type: ?[:0]const u8,
    }, 2, null)) |opts| {
        compileOpts.debugLevel = opts.debug_level orelse compileOpts.debugLevel;
        if (compileOpts.debugLevel < 0 or compileOpts.debugLevel > 2)
            return L.Zerrorf("invalid debug level {d} (expected 0..2)", .{compileOpts.debugLevel});

        compileOpts.optimizationLevel = opts.optimization_level orelse compileOpts.optimizationLevel;
        if (compileOpts.optimizationLevel < 0 or compileOpts.optimizationLevel > 2)
            return L.Zerrorf("invalid optimization level {d} (expected 0..2)", .{compileOpts.optimizationLevel});

        compileOpts.coverageLevel = opts.coverage_level orelse compileOpts.coverageLevel;
        if (compileOpts.coverageLevel < 0 or compileOpts.coverageLevel > 2)
            return L.Zerrorf("invalid coverage level {d} (expected 0..2)", .{compileOpts.coverageLevel});

        compileOpts.typeInfoLevel = opts.type_info_level orelse compileOpts.typeInfoLevel;
        if (compileOpts.typeInfoLevel < 0 or compileOpts.typeInfoLevel > 1)
            return L.Zerrorf("invalid type info level {d} (expected 0..1)", .{compileOpts.typeInfoLevel});

        // TODO: Enable after tests are added
        // compileOpts.vector_ctor = opts.vector_ctor orelse compileOpts.vector_ctor;
        // compileOpts.vector_lib = opts.vector_lib orelse compileOpts.vector_lib;
        // compileOpts.vector_type = opts.vector_type orelse compileOpts.vector_type;
    }

    const allocator = Scheduler.fromState(L).allocator();
    const bytecode = try luau.compile(allocator, source, compileOpts);
    defer allocator.free(bytecode);

    if (bytecode.len < 2)
        return error.LuauCompileError;

    const version = bytecode[0];
    const success = version != 0;
    if (!success) {
        try L.pushlstring(bytecode[1..]);
        return error.RaiseLuauError;
    }

    try L.Zpushbuffer(bytecode);

    return 1;
}

pub fn lua_load(L: *VM.lua.State) !i32 {
    const bytecode = try L.Zcheckvalue([]const u8, 1, null);

    var use_code_gen = false;

    if (try L.Zcheckvalue(?struct {
        native_code_gen: bool = false,
        chunk_name: [:0]const u8 = "(load)",
    }, 2, null)) |opts| jmp: {
        use_code_gen = opts.native_code_gen;
        switch (L.rawgetfield(2, "env")) {
            .Table => {
                // TODO: should allow env to have a metatable?
                if (L.getmetatable(-1)) {
                    use_code_gen = false; // dynamic env, disable codegen
                    L.pop(1); // drop metatable
                }
                if (use_code_gen)
                    L.setsafeenv(-1, true);
                L.load(opts.chunk_name, bytecode, -1) catch {
                    return L.Zerrorf("load error: {s}", .{L.tostring(-1) orelse "unknown error"});
                };
                break :jmp;
            },
            else => L.pop(1),
        }
        L.load(opts.chunk_name, bytecode, 0) catch {
            return L.Zerrorf("load error: {s}", .{L.tostring(-1) orelse "unknown error"});
        };
    } else {
        L.load("(load)", bytecode, 0) catch {
            return L.Zerrorf("load error: {s}", .{L.tostring(-1) orelse "unknown error"});
        };
    }

    if (L.typeOf(-1) != .Function)
        return L.Zerror("luau error (bad load)");

    if (use_code_gen and luau.CodeGen.Supported() and Zune.State.options.runtime.luau.jit_enabled)
        luau.CodeGen.Compile(L, -1);

    return 1;
}

fn getcoverage(L: *VM.lua.State, fnname: ?[:0]const u8, line: i32, depth: i32, hits: []const i32) !void {
    try L.createtable(0, 3);
    if (fnname) |name|
        try L.Zsetfield("name", name);
    try L.Zsetfield("line", line);
    try L.Zsetfield("depth", depth);
    for (hits, 0..) |hit, i| {
        if (hit != -1) {
            L.pushinteger(hit);
            try L.rawseti(-2, @intCast(i));
        }
    }
    try L.rawseti(-2, @intCast(L.objlen(-2) + 1));
}

pub fn lua_coverage(L: *VM.lua.State) !i32 {
    try L.Zchecktype(1, .Function);

    try L.newtable();
    L.getcoverage(VM.lua.State, L, 1, struct {
        fn inner(l: *VM.lua.State, fnname: ?[:0]const u8, line: i32, depth: i32, hits: []const i32) void {
            getcoverage(l, fnname, line, depth, hits) catch luau.VM.ldo.throw(l, .ErrMem); // only memory errors would occur
        }
    }.inner);

    return 1;
}

pub fn lua_sync(L: *VM.lua.State) !i32 {
    try L.Zchecktype(1, .Function);

    L.call(@intCast(L.gettop() - 1), VM.lua.MULTRET);

    return @intCast(L.gettop());
}

pub fn lua_garbagecollect(L: *VM.lua.State) !i32 {
    const step = try L.Zcheckvalue(?bool, 1, null);
    _ = L.gc(if (step orelse false) .Step else .Collect, 0);
    return 0;
}

pub const lua_fflag = struct {
    pub fn lua_get(L: *VM.lua.State) !i32 {
        const name = try L.Zcheckvalue([]const u8, 1, null);
        if (luau.FFlags.GetByName(bool, name)) |fflag| {
            try L.Zpushvalue(.{
                .name = std.mem.span(fflag.name),
                .type = "boolean",
                .value = fflag.value,
                .dynamic = fflag.dynamic,
            });
            return 1;
        } else if (luau.FFlags.GetByName(i32, name)) |fflag| {
            try L.Zpushvalue(.{
                .name = std.mem.span(fflag.name),
                .type = "integer",
                .value = fflag.value,
                .dynamic = fflag.dynamic,
            });
            return 1;
        } else return L.Zerrorf("unknown fflag '{s}'", .{name});
    }

    pub fn lua_set(L: *VM.lua.State) !i32 {
        const name = try L.Zcheckvalue([]const u8, 1, null);
        switch (L.typeOf(2)) {
            .Boolean => {
                const value = L.toboolean(2);
                luau.FFlags.SetByName(bool, name, value) catch |err| switch (err) {
                    error.UnknownFlag => {
                        if (luau.FFlags.GetByName(i32, name) != null)
                            return L.Zerrorf("invalid type for fflag '{s}' (expected number, got boolean)", .{name});
                        return L.Zerrorf("unknown fflag '{s}'", .{name});
                    },
                };
                return 0;
            },
            .Number => {
                const value = L.tointeger(2) orelse unreachable;
                luau.FFlags.SetByName(i32, name, @intCast(value)) catch |err| switch (err) {
                    error.UnknownFlag => {
                        if (luau.FFlags.GetByName(bool, name) != null)
                            return L.Zerrorf("invalid type for fflag '{s}' (expected boolean, got number)", .{name});
                        return L.Zerrorf("unknown fflag '{s}'", .{name});
                    },
                };
                return 0;
            },
            else => |t| return L.Zerrorf("invalid argument #2 (expected boolean or number, got {s})", .{VM.lapi.typename(t)}),
        }
    }

    pub fn lua_list(L: *VM.lua.State) !i32 {
        const bool_node = luau.FFlags.Get(bool);
        const int_node = luau.FFlags.Get(i32);

        var bool_iterator = bool_node.iterator();
        var int_iterator = int_node.iterator();

        var count: u32 = 0;
        while (bool_iterator.next()) |_|
            count += 1;
        while (int_iterator.next()) |_|
            count += 1;

        bool_iterator = .{
            .consumed = false,
            .state = bool_node,
        };

        int_iterator = .{
            .consumed = false,
            .state = int_node,
        };

        try L.createtable(count, 0);

        var index: i32 = 1;
        while (bool_iterator.next()) |fflag| : (index += 1) {
            try L.Zpushvalue(.{
                .name = std.mem.span(fflag.name),
                .type = "boolean",
                .value = fflag.value,
                .dynamic = fflag.dynamic,
            });
            try L.rawseti(-2, index);
        }

        while (int_iterator.next()) |fflag| : (index += 1) {
            try L.Zpushvalue(.{
                .name = std.mem.span(fflag.name),
                .type = "integer",
                .value = fflag.value,
                .dynamic = fflag.dynamic,
            });
            try L.rawseti(-2, index);
        }

        return 1;
    }
};

fn computeLineOffsets(allocator: std.mem.Allocator, source: []const u8) ![]const u32 {
    var offests: std.ArrayList(u32) = .empty;
    defer offests.deinit(allocator);

    try offests.append(allocator, 0);

    if (source.len > std.math.maxInt(u32))
        return error.LargeSource;

    var i: usize = 0;
    while (i < source.len) : (i += 1) {
        const c = source[i];
        switch (c) {
            '\r' => if (i + 1 < source.len and source[i + 1] == '\n') {
                i += 1;
            },
            '\n' => {},
            else => continue,
        }
        try offests.append(allocator, @intCast(i + 1));
    }

    return offests.toOwnedSlice(allocator);
}

const AstSerializer = struct {
    // Based on https://github.com/luau-lang/lute/blob/76fa819ee3cf202d979b59c477241c3968fe8b1a/lute/luau/src/luau.cpp#L135
    const Ast = luau.Ast.Ast;
    const Cst = luau.Ast.Cst;
    const Parser = luau.Ast.Parser;
    const Location = luau.Ast.Location.Location;

    allocator: std.mem.Allocator,

    L: *VM.lua.State,
    cst_node_map: *Parser.CstNodeMap,
    source: []const u8,
    current_position: Location.Position = .zeros,
    comment_locations: []const Parser.Comment,
    local_table_index: i32,
    last_token_ref: ?i32 = null,
    line_offsets: []const u32,

    fn Used(a: type, b: []const []const u8) void {
        comptime {
            const names = @typeInfo(a).@"struct".field_names;
            @setEvalBranchQuota(2000);
            for (names) |field_name| jmp: {
                if (std.mem.eql(u8, field_name, "vtable") or std.mem.eql(u8, field_name, "classIndex"))
                    break :jmp;
                for (b) |str|
                    if (std.mem.eql(u8, str, field_name))
                        break :jmp;
                @compileError("unused field: " ++ field_name);
            }
            for (b) |str| jmp: {
                for (names) |field_name|
                    if (std.mem.eql(u8, str, field_name))
                        break :jmp;
                @compileError("unknown field: " ++ str);
            }
        }
    }

    /// max stack: 1
    fn setSpanLocation(L: *VM.lua.State, loc: Location, comptime prefix: []const u8) !void {
        comptime Used(Location, &.{ "begin", "end" });
        comptime Used(Location.Position, &.{ "column", "line" });
        try L.Zsetfield(prefix ++ "_start", @Vector(3, f32){ @floatFromInt(loc.begin.column), @floatFromInt(loc.begin.line), 0 });
        try L.Zsetfield(prefix ++ "_stop", @Vector(3, f32){ @floatFromInt(loc.end.column), @floatFromInt(loc.end.line), 0 });
    }

    fn advancePosition(self: *@This(), contents: []const u8) void {
        if (contents.len == 0)
            return;

        var index: usize = 0;
        var numLines: usize = 0;
        while (true) {
            const newlinePos = std.mem.indexOfScalar(u8, contents[index..], '\n') orelse break;
            numLines += 1;
            index += newlinePos + 1;
        }

        self.current_position.line += @intCast(numLines);
        if (numLines > 0)
            self.current_position.column = @intCast(contents.len - index)
        else
            self.current_position.column += @intCast(contents.len);
    }

    fn serializeLocal(self: *@This(), local: *Ast.Local, createToken: bool, colonPosition: ?Location.Position) !void {
        comptime Used(Ast.Local, &.{
            "name",
            "location",
            "shadow",
            "functionDepth",
            "loopDepth",
            "isConst",
            "isExported",
            "annotation",
        });
        try self.L.rawcheckstack(3);

        self.L.pushlightuserdata(@ptrCast(@alignCast(local)));

        if (self.L.rawget(self.local_table_index).isnoneornil()) {
            self.L.pop(1);
            try self.L.createtable(0, 4);

            self.L.pushlightuserdata(@ptrCast(@alignCast(local)));
            self.L.pushvalue(-2);
            try self.L.rawset(self.local_table_index);

            if (createToken) {
                try self.serializeToken(local.location.begin, std.mem.span(local.name.value), null);
                try self.L.rawsetfield(-2, "name");

                try self.L.Zsetfield("is_const", local.isConst);
                try self.L.Zsetfield("is_exported", local.isExported);

                if (local.annotation) |annotation| {
                    std.debug.assert(colonPosition != null);
                    try self.serializeToken(colonPosition.?, ":", null);
                    try self.L.rawsetfield(-2, "colon");

                    try annotation.visit(self);
                    try self.L.rawsetfield(-2, "annotation");
                }
            }

            if (local.shadow) |shadow| {
                try self.serializeLocal(shadow, true, null);
                try self.L.rawsetfield(-2, "shadows");
            }
        }
    }

    fn serializeExprTableItem(self: *@This(), item: Ast.ExprTable.Item, cstNode: *Cst.ExprTable.Item) !void {
        comptime Used(Ast.ExprTable.Item, &.{ "kind", "key", "value" });
        comptime Used(Cst.ExprTable.Item, &.{
            "indexerOpenPosition",
            "indexerClosePosition",
            "equalsPosition",
            "separator",
            "separatorPosition",
        });
        try self.L.rawcheckstack(2);
        switch (item.kind) {
            .List => {
                try self.L.createtable(0, 3);
                try self.L.Zsetfield("kind", "list");

                _ = try self.visitExpr(item.value);
                try self.L.rawsetfield(-2, "value");
            },
            .Record => {
                try self.L.createtable(0, 5);
                try self.L.Zsetfield("kind", "record");

                const value = item.key.?.as(.expr_constant_string).?.value;
                try self.serializeToken(item.key.?.location.begin, value.slice(), null);
                try self.L.rawsetfield(-2, "key");

                std.debug.assert(cstNode.equalsPosition.hasValue());
                try self.serializeToken(cstNode.equalsPosition, "=", null);
                try self.L.rawsetfield(-2, "equals");

                _ = try self.visitExpr(item.value);
                try self.L.rawsetfield(-2, "value");
            },
            .General => {
                try self.L.createtable(0, 7);
                try self.L.Zsetfield("kind", "general");

                std.debug.assert(cstNode.indexerOpenPosition.hasValue());
                try self.serializeToken(cstNode.indexerOpenPosition, "[", null);
                try self.L.rawsetfield(-2, "indexer_open");

                _ = try self.visitExpr(item.key.?);
                try self.L.rawsetfield(-2, "key");

                std.debug.assert(cstNode.indexerClosePosition.hasValue());
                try self.serializeToken(cstNode.indexerClosePosition, "]", null);
                try self.L.rawsetfield(-2, "indexer_close");

                std.debug.assert(cstNode.equalsPosition.hasValue());
                try self.serializeToken(cstNode.equalsPosition, "=", null);
                try self.L.rawsetfield(-2, "equals");

                _ = try self.visitExpr(item.value);
                try self.L.rawsetfield(-2, "value");
            },
        }
        if (cstNode.separator != .missing) {
            try self.serializeToken(cstNode.separatorPosition, if (cstNode.separator == .comma) "," else ";", null);
            try self.L.rawsetfield(-2, "separator");
        }
    }

    pub const Trivia = struct {
        kind: enum {
            Whitespace,
            SingleLineComment,
            MultiLineComment,
        },
        location: Location,
        text: []const u8,
    };

    fn extractWhitespace(self: *@This(), results: *std.ArrayList(Trivia), newPos: Location.Position) !void {
        std.debug.assert(self.current_position.lessThan(newPos));
        std.debug.assert(self.current_position.line < self.line_offsets.len);
        std.debug.assert(newPos.line < self.line_offsets.len);

        const start_offset = self.line_offsets[self.current_position.line] + self.current_position.column;
        const end_offset = self.line_offsets[newPos.line] + newPos.column;

        var begin_position = self.current_position;

        var trivia = self.source[start_offset..end_offset];
        while (trivia.len > 0) {
            const index = std.mem.indexOfScalar(u8, trivia, '\n');
            var part: []const u8 = trivia;
            if (index) |idx| {
                part = trivia[0 .. idx + 1];
                trivia = trivia[idx + 1 ..];
            }
            self.advancePosition(part);
            try results.append(self.allocator, Trivia{
                .kind = .Whitespace,
                .location = .{ .begin = begin_position, .end = self.current_position },
                .text = part,
            });
            begin_position = self.current_position;
            if (index == null)
                break;
        }
        std.debug.assert(self.current_position.eq(newPos));
    }

    fn extractTrivia(self: *@This(), newPos: Location.Position) ![]Trivia {
        std.debug.assert(self.current_position.lessThanOrEq(newPos));
        if (self.current_position.eq(newPos))
            return &.{};

        var results: std.ArrayList(Trivia) = .empty;
        errdefer results.deinit(self.allocator);
        const span: Location = .{ .begin = self.current_position, .end = newPos };
        for (self.comment_locations) |comment| {
            if (!span.encloses(comment.location))
                continue;

            if (self.current_position.lessThan(comment.location.begin))
                try self.extractWhitespace(&results, comment.location.begin);

            const start_offset = self.line_offsets[comment.location.begin.line] + comment.location.begin.column;
            const end_offset = self.line_offsets[comment.location.end.line] + comment.location.end.column;

            const comment_text = self.source[start_offset..end_offset];

            self.advancePosition(comment_text);

            try results.append(self.allocator, .{
                .kind = if (comment.type == .Comment) .SingleLineComment else .MultiLineComment,
                .location = comment.location,
                .text = comment_text,
            });
        }

        if (self.current_position.lessThan(newPos))
            try self.extractWhitespace(&results, newPos);

        return try results.toOwnedSlice(self.allocator);
    }

    fn splitTrivia(self: *@This(), trivia: []Trivia) !struct { []Trivia, []Trivia } {
        var split: usize = 0;
        for (trivia, 0..) |t, i| {
            split = i;
            if (t.kind == .Whitespace and std.mem.indexOfScalar(u8, t.text, '\n') != null)
                break;
        }

        if (split == trivia.len)
            return .{ trivia, &.{} };

        defer self.allocator.free(trivia);

        const trailing = try self.allocator.alloc(Trivia, trivia.len - split);
        errdefer self.allocator.free(trailing);
        const leading = try self.allocator.alloc(Trivia, split);
        errdefer self.allocator.free(leading);

        @memcpy(leading, trivia[0..split]);
        @memcpy(trailing, trivia[split..]);

        return .{ leading, trailing };
    }

    pub fn serializeTrivia(self: *@This(), trivia: []Trivia) !void {
        try self.L.rawcheckstack(3);
        try self.L.createtable(@truncate(trivia.len), 0);

        for (trivia, 0..) |t, i| {
            try self.L.Zpushvalue(.{
                .tag = switch (t.kind) {
                    .Whitespace => "whitespace",
                    .SingleLineComment => "comment",
                    .MultiLineComment => "blockcomment",
                },
                .text = t.text,
            });
            try setSpanLocation(self.L, t.location, "span");
            try self.L.rawseti(-2, @intCast(i + 1));
        }
    }

    pub fn serializeToken(self: *@This(), position: Location.Position, text: []const u8, nrec: ?u32) !void {
        try self.L.rawcheckstack(3);
        try self.L.createtable(0, (nrec orelse 0) + 4);

        const trivia = try self.extractTrivia(position);
        if (self.last_token_ref) |ref| {
            const trailing_trivia, const leading_trivia = try self.splitTrivia(trivia);
            defer self.allocator.free(trailing_trivia);
            defer self.allocator.free(leading_trivia);

            std.debug.assert(self.L.getref(ref) == .Table);
            {
                defer self.L.unref(ref);
                try self.serializeTrivia(trailing_trivia);
                try self.L.rawsetfield(-2, "trailing_trivia");
                self.L.pop(1);
            }
            self.last_token_ref = null;

            try self.serializeTrivia(leading_trivia);
        } else {
            defer self.allocator.free(trivia);
            try self.serializeTrivia(trivia);
        }
        try self.L.rawsetfield(-2, "leading_trivia");

        try self.L.Zsetfield("position", @Vector(3, f32){ @floatFromInt(position.column), @floatFromInt(position.line), 0 });
        try self.L.Zsetfield("text", text);
        self.advancePosition(text);

        try self.L.createtable(0, 0);
        try self.L.rawsetfield(-2, "trailing_trivia");

        self.last_token_ref = try self.L.ref(-1);
    }

    fn serializeExprs(self: *@This(), exprs: Ast.Array(*Ast.Expr), nrec: u32) !void {
        try self.L.rawcheckstack(2);
        try self.L.createtable(@truncate(exprs.size), nrec);

        for (exprs.slice(), 1..) |expr, i| {
            try expr.visit(self);
            try self.L.rawseti(-2, @intCast(i));
        }
    }

    fn serializeStats(self: *@This(), stats: Ast.Array(*Ast.Stat), nrec: u32) !void {
        try self.L.rawcheckstack(2);
        try self.L.createtable(@truncate(stats.size), nrec);

        for (stats.slice(), 1..) |stat, i| {
            try stat.visit(self);
            try self.L.rawseti(-2, @intCast(i));
        }
    }

    fn serializeAttributes(self: *@This(), attrs: Ast.Array(*Ast.Attr), nrec: u32) !void {
        comptime Used(Ast.Attr, &.{ "location", "type", "args", "name" });
        try self.L.rawcheckstack(4);
        try self.L.createtable(@truncate(attrs.size), nrec);

        for (attrs.slice(), 1..) |attr, i| {
            // TODO: handle "@[" and "]" but at the moment there is no position for it
            // it will show up as whitespace

            if (attr.args.size > 0) {
                try self.L.createtable(0, 7);
                const start_offset = self.line_offsets[self.current_position.line] + self.current_position.column;
                const end_offset = self.line_offsets[attr.location.begin.line] + attr.location.begin.column;

                var remaining = self.source[start_offset..end_offset];
                const idx = std.mem.indexOf(u8, remaining, "@[") orelse @panic("bad luau parse: expected @[ in attribute with args");
                const whitespace = remaining[0..idx];
                const line_count = std.mem.count(u8, whitespace, "\n");
                const line = self.current_position.line + line_count;
                const column = if (std.mem.lastIndexOfScalar(u8, whitespace, '\n')) |last_nl|
                    whitespace.len - last_nl - 1
                else
                    self.current_position.column + whitespace.len;

                try self.serializeToken(.{
                    .line = @intCast(line),
                    .column = @intCast(column),
                }, "@[", null);
                try self.L.rawsetfield(-2, "attr_open");
            } else {
                try self.L.createtable(0, 5);
            }

            try self.L.Zsetfield("tag", "attribute");
            try setSpanLocation(self.L, attr.location, "span");

            // try self.L.Zsetfield("name", std.mem.span(attr.name.value));
            try self.serializeToken(attr.location.begin, switch (attr.type) {
                .Checked => if (attr.args.size > 0) "checked" else "@checked",
                .Native => if (attr.args.size > 0) "native" else "@native",
                .Deprecated => if (attr.args.size > 0) "deprecated" else "@deprecated",
                .NoInline => if (attr.args.size > 0) "debug_noinline" else "@debug_noinline",
                .Unknown => @panic("unreachable"), // parse error?
            }, null);
            try self.L.rawsetfield(-2, "type");

            try self.L.createtable(@truncate(attr.args.size), 0);
            for (attr.args.slice(), 1..) |arg, j| {
                try arg.visit(self);
                try self.L.rawseti(-2, @intCast(j));
            }
            try self.L.rawsetfield(-2, "args");

            if (attr.args.size > 0) {
                const start_offset = self.line_offsets[self.current_position.line] + self.current_position.column;

                var remaining = self.source[start_offset..];
                const idx = std.mem.indexOfScalar(u8, remaining, ']') orelse @panic("bad luau parse: expected ] in attribute");
                const whitespace = remaining[0..idx];
                const line_count = std.mem.count(u8, whitespace, "\n");
                const line = self.current_position.line + line_count;
                const column = if (std.mem.lastIndexOfScalar(u8, whitespace, '\n')) |last_nl|
                    whitespace.len - last_nl - 1
                else
                    self.current_position.column + whitespace.len;

                try self.serializeToken(.{
                    .line = @intCast(line),
                    .column = @intCast(column),
                }, "]", null);
                try self.L.rawsetfield(-2, "attr_close");
            }

            try self.L.rawseti(-2, @intCast(i));
        }
    }

    fn serializePunctuated(self: *@This(), nodes: anytype, separators: []const Location.Position, separatorText: []const u8) !void {
        try self.L.rawcheckstack(3);
        try self.L.createtable(@truncate(nodes.size), 0);

        for (nodes.slice(), 0..) |arg, i| {
            try self.L.createtable(0, 2);

            try arg.visit(self);
            try self.L.rawsetfield(-2, "node");

            if (i < separators.len) {
                try self.serializeToken(separators[i], separatorText, null);
                try self.L.rawsetfield(-2, "separator");
            }

            try self.L.rawseti(-2, @intCast(i + 1));
        }
    }

    fn serializePunctuatedTypeOrPack(
        self: *@This(),
        nodes: Ast.Array(Ast.TypeOrPack),
        separators: []const Location.Position,
        separatorText: []const u8,
    ) !void {
        comptime Used(Ast.TypeOrPack, &.{ "type", "typePack" });
        try self.L.rawcheckstack(3);
        try self.L.createtable(@truncate(nodes.size), 0);

        for (nodes.slice(), 0..) |arg, i| {
            try self.L.createtable(0, 2);

            if (arg.type) |@"type"|
                try @"type".visit(self)
            else
                try arg.typePack.?.visit(self);
            try self.L.rawsetfield(-2, "node");

            if (i < separators.len) {
                try self.serializeToken(separators[i], separatorText, null);
                try self.L.rawsetfield(-2, "separator");
            }

            try self.L.rawseti(-2, @intCast(i + 1));
        }
    }

    fn serializePunctuatedLocal(
        self: *@This(),
        nodes: Ast.Array(*Ast.Local),
        separators: []const Location.Position,
        separatorText: []const u8,
        colonPositions: Ast.Array(Location.Position),
    ) !void {
        try self.L.rawcheckstack(3);
        try self.L.createtable(@truncate(nodes.size), 0);

        for (nodes.slice(), 0..) |arg, i| {
            try self.L.createtable(0, 2);

            try self.serializeLocal(arg, true, if (colonPositions.size > i) colonPositions.data.?[i] else null);
            try self.L.rawsetfield(-2, "node");

            if (i < separators.len) {
                try self.serializeToken(separators[i], separatorText, null);
                try self.L.rawsetfield(-2, "separator");
            }

            try self.L.rawseti(-2, @intCast(i + 1));
        }
    }

    pub fn visitExpr(self: *@This(), node: *Ast.Expr) !bool {
        try node.visit(self);
        return false;
    }
    pub fn visitExprGroup(self: *@This(), node: *Ast.ExprGroup) !bool {
        comptime Used(Ast.ExprGroup, &.{ "location", "expr" });
        try self.L.rawcheckstack(2);
        try self.L.createtable(0, 6);

        try self.L.Zsetfield("tag", "group");
        try setSpanLocation(self.L, node.location, "span");

        try self.serializeToken(node.location.begin, "(", null);
        try self.L.rawsetfield(-2, "open_parens");

        try node.expr.visit(self);
        try self.L.rawsetfield(-2, "expression");

        try self.serializeToken(.{ .line = node.location.end.line, .column = node.location.end.column - 1 }, ")", null);
        try self.L.rawsetfield(-2, "close_parens");

        return false;
    }
    pub fn visitExprConstantNil(self: *@This(), node: *Ast.ExprConstantNil) !bool {
        comptime Used(Ast.ExprConstantNil, &.{"location"});
        try self.serializeToken(node.location.begin, "nil", 4);
        try self.L.Zsetfield("tag", "nil");
        try setSpanLocation(self.L, node.location, "span");
        return false;
    }
    pub fn visitExprConstantBool(self: *@This(), node: *Ast.ExprConstantBool) !bool {
        comptime Used(Ast.ExprConstantBool, &.{ "location", "value" });
        try self.serializeToken(node.location.begin, if (node.value) "true" else "false", 4);
        try self.L.Zsetfield("tag", "boolean");
        try setSpanLocation(self.L, node.location, "span");

        try self.L.Zsetfield("value", node.value);
        return false;
    }
    pub fn visitExprConstantNumber(self: *@This(), node: *Ast.ExprConstantNumber) !bool {
        comptime Used(Ast.ExprConstantNumber, &.{ "location", "value", "parseResult" });
        comptime Used(Cst.ExprConstantNumber, &.{"value"});
        const cstNode = self.cst_node_map.find(@ptrCast(node)).?.second.*.as(.expr_constant_number).?;

        try self.serializeToken(node.location.begin, cstNode.value.slice(), 4);
        try self.L.Zsetfield("tag", "number");
        try setSpanLocation(self.L, node.location, "span");

        try self.L.Zsetfield("value", node.value);
        return false;
    }
    pub fn visitExprConstantInteger(self: *@This(), node: *Ast.ExprConstantInteger) !bool {
        comptime Used(Ast.ExprConstantInteger, &.{ "location", "value", "parseResult" });
        comptime Used(Cst.ExprConstantInteger, &.{"value"});
        const cstNode = self.cst_node_map.find(@ptrCast(node)).?.second.*.as(.expr_constant_integer).?;

        try self.serializeToken(node.location.begin, cstNode.value.slice(), 4);
        try self.L.Zsetfield("tag", "number");
        try setSpanLocation(self.L, node.location, "span");

        try self.L.Zsetfield("value", node.value);

        return false;
    }
    pub fn visitExprConstantString(self: *@This(), node: *Ast.ExprConstantString) !bool {
        comptime Used(Ast.ExprConstantString, &.{ "location", "value", "quoteStyle" });
        comptime Used(Cst.ExprConstantString, &.{ "sourceString", "quoteStyle", "blockDepth" });
        const cstNode = self.cst_node_map.find(@ptrCast(node)).?.second.*.as(.expr_constant_string).?;

        try self.serializeToken(node.location.begin, cstNode.sourceString.slice(), 5);
        try self.L.Zsetfield("tag", "string");
        try setSpanLocation(self.L, node.location, "span");

        try self.L.Zsetfield("quote_style", switch (cstNode.quoteStyle) {
            .quoted_single => "single",
            .quoted_double => "double",
            .quoted_raw => "block",
            .quoted_interp => "interp",
        });
        try self.L.Zsetfield("block_depth", cstNode.blockDepth);

        self.current_position = node.location.end;
        return false;
    }
    pub fn visitExprLocal(self: *@This(), node: *Ast.ExprLocal) !bool {
        comptime Used(Ast.ExprLocal, &.{ "location", "local", "upvalue" });
        try self.L.rawcheckstack(2);
        try self.L.createtable(0, 6);

        try self.L.Zsetfield("tag", "local");
        try setSpanLocation(self.L, node.location, "span");

        try self.serializeToken(node.location.begin, std.mem.span(node.local.?.name.value), null);
        try self.L.rawsetfield(-2, "token");

        try self.serializeLocal(node.local.?, true, null);
        try self.L.rawsetfield(-2, "local_node");

        try self.L.Zsetfield("upvalue", node.upvalue);
        return false;
    }
    pub fn visitExprGlobal(self: *@This(), node: *Ast.ExprGlobal) !bool {
        comptime Used(Ast.ExprGlobal, &.{ "location", "name" });
        try self.L.rawcheckstack(2);
        try self.L.createtable(0, 4);

        try self.L.Zsetfield("tag", "global");
        try setSpanLocation(self.L, node.location, "span");

        try self.serializeToken(node.location.begin, std.mem.span(node.name.value), null);
        try self.L.rawsetfield(-2, "name");
        return false;
    }
    pub fn visitExprVarargs(self: *@This(), node: *Ast.ExprVarargs) !bool {
        comptime Used(Ast.ExprVarargs, &.{"location"});
        try self.serializeToken(node.location.begin, "...", 3);
        try self.L.Zsetfield("tag", "vararg");
        try setSpanLocation(self.L, node.location, "span");
        return false;
    }
    pub fn visitExprCall(self: *@This(), node: *Ast.ExprCall) !bool {
        comptime Used(Ast.ExprCall, &.{ "location", "func", "args", "typeArguments", "self", "argLocation", "tableCall" });
        comptime Used(Cst.ExprCall, &.{ "openParens", "commaPositions", "explicitTypes", "closeParens" });
        const cstNode = self.cst_node_map.find(@ptrCast(node)).?.second.*.as(.expr_call).?;
        try self.L.rawcheckstack(2);
        try self.L.createtable(0, 10);

        try self.L.Zsetfield("tag", "call");
        try setSpanLocation(self.L, node.location, "span");

        try self.L.Zsetfield("table_call", node.tableCall);

        try node.func.visit(self);
        try self.L.rawsetfield(-2, "func");

        if (cstNode.openParens.hasValue()) {
            try self.serializeToken(cstNode.openParens, "(", null);
            try self.L.rawsetfield(-2, "open_parens");
        }

        try self.serializePunctuated(node.args, cstNode.commaPositions.slice(), ",");
        try self.L.rawsetfield(-2, "arguments");

        if (cstNode.explicitTypes) |types| {
            try self.serializePunctuatedTypeOrPack(node.typeArguments, types.commaPositions.slice(), ",");
            try self.L.rawsetfield(-2, "type_arguments");
        }

        try self.L.Zsetfield("self", node.self);

        try setSpanLocation(self.L, node.argLocation, "arg_span");

        if (cstNode.closeParens.hasValue()) {
            try self.serializeToken(cstNode.closeParens, ")", null);
            try self.L.rawsetfield(-2, "close_parens");
        }
        return false;
    }
    pub fn visitExprIndexName(self: *@This(), node: *Ast.ExprIndexName) !bool {
        comptime Used(Ast.ExprIndexName, &.{ "location", "expr", "opPosition", "index", "indexLocation", "op", "privateAccess" });
        try self.L.rawcheckstack(2);
        try self.L.createtable(0, 7);

        try self.L.Zsetfield("tag", "indexname");
        try setSpanLocation(self.L, node.location, "span");

        try node.expr.visit(self);
        try self.L.rawsetfield(-2, "expression");

        try self.serializeToken(node.opPosition, &[1]u8{node.op}, null);
        try self.L.rawsetfield(-2, "accessor");

        try self.serializeToken(node.indexLocation.begin, std.mem.span(node.index.value), 2);
        try setSpanLocation(self.L, node.indexLocation, "span");
        try self.L.rawsetfield(-2, "index");

        try self.L.Zsetfield("private_access", node.privateAccess);

        return false;
    }
    pub fn visitExprIndexExpr(self: *@This(), node: *Ast.ExprIndexExpr) !bool {
        comptime Used(Ast.ExprIndexExpr, &.{ "location", "expr", "index" });
        comptime Used(Cst.ExprIndexExpr, &.{ "openBracketPosition", "closeBracketPosition" });
        const cstNode = self.cst_node_map.find(@ptrCast(node)).?.second.*.as(.expr_index_expr).?;
        try self.L.rawcheckstack(2);
        try self.L.createtable(0, 7);

        try self.L.Zsetfield("tag", "index");
        try setSpanLocation(self.L, node.location, "span");

        try node.expr.visit(self);
        try self.L.rawsetfield(-2, "expression");

        try self.serializeToken(cstNode.openBracketPosition, "[", null);
        try self.L.rawsetfield(-2, "open_brackets");

        try node.index.visit(self);
        try self.L.rawsetfield(-2, "index");

        try self.serializeToken(cstNode.closeBracketPosition, "]", null);
        try self.L.rawsetfield(-2, "close_brackets");
        return false;
    }
    pub fn serializeFunctionBody(self: *@This(), node: *Ast.ExprFunction) !void {
        comptime Used(Ast.ExprFunction, &.{
            "location",
            "attributes",
            "generics",
            "genericPacks",
            "self",
            "argLocation",
            "args",
            "vararg",
            "varargLocation",
            "varargAnnotation",
            "returnAnnotation",
            "body",
            "debugname", // ignored
            "functionDepth", // ignored
        });
        comptime Used(Cst.ExprFunction, &.{
            "attrLists",
            "functionKeywordPosition",
            "openGenericsPosition",
            "closeGenericsPosition",
            "genericsCommaPositions",
            "argsCommaPositions",
            "argsAnnotationColonPositions",
            "varargAnnotationColonPosition",
            "returnSpecifierPosition",
        });
        const cstNode = self.cst_node_map.find(@ptrCast(node)).?.second.*.as(.expr_function).?;
        try self.L.rawcheckstack(2);
        try self.L.createtable(0, 15);

        if (node.generics.size > 0 or node.genericPacks.size > 0) {
            try self.serializeToken(cstNode.openGenericsPosition, "<", null);
            try self.L.rawsetfield(-2, "open_generics");

            const commas = cstNode.genericsCommaPositions;
            const slice = commas.slice();
            try self.serializePunctuated(node.generics, slice, ",");
            try self.L.rawsetfield(-2, "generics");

            try self.serializePunctuated(node.genericPacks, if (slice.len < node.generics.size) slice else slice[node.generics.size..], ",");
            try self.L.rawsetfield(-2, "generic_packs");

            try self.serializeToken(cstNode.closeGenericsPosition, ">", null);
            try self.L.rawsetfield(-2, "close_generics");
        }

        if (node.self) |s| {
            try self.serializeLocal(s, false, null);
            try self.L.rawsetfield(-2, "self");
        }

        if (node.argLocation.to()) |argLocation| {
            try self.serializeToken(argLocation.begin, "(", null);
            try self.L.rawsetfield(-2, "open_parens");
        }

        try self.serializePunctuatedLocal(node.args, cstNode.argsCommaPositions.slice(), ",", cstNode.argsAnnotationColonPositions);
        try self.L.rawsetfield(-2, "parameters");

        if (node.vararg) {
            try self.serializeToken(node.varargLocation.begin, "...", null);
            try self.L.rawsetfield(-2, "vararg");
        }

        if (node.varargAnnotation) |varargAnnotation| {
            try self.serializeToken(cstNode.varargAnnotationColonPosition, ":", null);
            try self.L.rawsetfield(-2, "vararg_colon");

            if (varargAnnotation.as(.type_pack_variadic)) |variadic|
                try self.serializeTypePackVariadic(variadic, true)
            else
                try varargAnnotation.visit(self);
            try self.L.rawsetfield(-2, "vararg_annotation");
        }

        if (node.argLocation.to()) |argLocation| {
            try self.serializeToken(.{
                .line = argLocation.end.line,
                .column = argLocation.end.column - 1,
            }, ")", null);
            try self.L.rawsetfield(-2, "close_parens");
        }

        if (node.returnAnnotation) |returnAnnotation| {
            try self.serializeToken(cstNode.returnSpecifierPosition, ":", null);
            try self.L.rawsetfield(-2, "return_specifier");

            try returnAnnotation.visit(self);
            try self.L.rawsetfield(-2, "return_annotation");
        }

        try node.body.visit(self);
        try self.L.rawsetfield(-2, "body");

        try self.serializeToken(node.body.location.end, "end", null);
        try self.L.rawsetfield(-2, "end_keyword");
    }
    pub fn visitExprFunction(self: *@This(), node: *Ast.ExprFunction) !bool {
        try self.L.rawcheckstack(2);
        try self.L.createtable(0, 6);

        try self.L.Zsetfield("tag", "function");
        try setSpanLocation(self.L, node.location, "span");

        try self.serializeAttributes(node.attributes, 0);
        try self.L.rawsetfield(-2, "attributes");

        const cstNode = self.cst_node_map.find(@ptrCast(node)).?.second.*.as(.expr_function).?;

        try self.serializeToken(cstNode.functionKeywordPosition, "function", null);
        try self.L.rawsetfield(-2, "function_keyword");

        try self.serializeFunctionBody(node);
        try self.L.rawsetfield(-2, "body");
        return false;
    }
    pub fn visitExprTable(self: *@This(), node: *Ast.ExprTable) !bool {
        comptime Used(Ast.ExprTable, &.{ "location", "items" });
        comptime Used(Cst.ExprTable, &.{"items"});
        const cstNode = self.cst_node_map.find(@ptrCast(node)).?.second.*.as(.expr_table).?;
        try self.L.rawcheckstack(4);
        try self.L.createtable(0, 6);

        try self.L.Zsetfield("tag", "table");
        try setSpanLocation(self.L, node.location, "span");

        try self.serializeToken(node.location.begin, "{", null);
        try self.L.rawsetfield(-2, "open_brace");

        try self.L.createtable(@truncate(node.items.size), 0);
        for (node.items.slice(), 0..) |item, i| {
            try self.serializeExprTableItem(item, &cstNode.items.data.?[i]);
            try self.L.rawseti(-2, @intCast(i + 1));
        }
        try self.L.rawsetfield(-2, "entries");

        try self.serializeToken(.{
            .line = node.location.end.line,
            .column = node.location.end.column - 1,
        }, "}", null);
        try self.L.rawsetfield(-2, "close_brace");
        return false;
    }
    pub fn visitExprUnary(self: *@This(), node: *Ast.ExprUnary) !bool {
        comptime Used(Ast.ExprUnary, &.{ "location", "expr", "op" });
        comptime Used(Cst.ExprOp, &.{"opPosition"});
        try self.L.rawcheckstack(2 + 4);
        try self.L.createtable(0, 4);

        try self.L.Zsetfield("tag", "unary");
        try setSpanLocation(self.L, node.location, "span");

        const cstNode = self.cst_node_map.find(@ptrCast(node)).?.second.*.as(.expr_op).?;
        try self.serializeToken(cstNode.opPosition, node.op.toString(), null);
        try self.L.rawsetfield(-2, "operator");

        try node.expr.visit(self);
        try self.L.rawsetfield(-2, "operand");
        return false;
    }
    pub fn visitExprBinary(self: *@This(), node: *Ast.ExprBinary) !bool {
        comptime Used(Ast.ExprBinary, &.{ "location", "left", "right", "op" });
        comptime Used(Cst.ExprOp, &.{"opPosition"});
        try self.L.rawcheckstack(2);
        try self.L.createtable(0, 6);

        try self.L.Zsetfield("tag", "binary");
        try setSpanLocation(self.L, node.location, "span");

        try node.left.visit(self);
        try self.L.rawsetfield(-2, "lhsoperand");

        const cstNode = self.cst_node_map.find(@ptrCast(node)).?.second.*.as(.expr_op).?;
        try self.serializeToken(cstNode.opPosition, node.op.toString(), null);
        try self.L.rawsetfield(-2, "operator");

        try node.right.visit(self);
        try self.L.rawsetfield(-2, "rhsoperand");
        return false;
    }
    pub fn visitExprTypeAssertion(self: *@This(), node: *Ast.ExprTypeAssertion) !bool {
        comptime Used(Ast.ExprTypeAssertion, &.{ "location", "expr", "annotation" });
        comptime Used(Cst.ExprTypeAssertion, &.{"opPosition"});
        try self.L.rawcheckstack(2);
        try self.L.createtable(0, 6);

        try self.L.Zsetfield("tag", "cast");
        try setSpanLocation(self.L, node.location, "span");

        try node.expr.visit(self);
        try self.L.rawsetfield(-2, "operand");

        const cstNode = self.cst_node_map.find(@ptrCast(node)).?.second.*.as(.expr_type_assertion).?;
        try self.serializeToken(cstNode.opPosition, "::", null);
        try self.L.rawsetfield(-2, "operator");

        try node.annotation.visit(self);
        try self.L.rawsetfield(-2, "annotation");
        return false;
    }
    pub fn serializeIfLocalBinding(self: *@This(), comptime CstType: Cst.Node.Kind, node: anytype) !void {
        if (node.conditionLocal != null) {
            std.debug.assert(node.conditionKeywordLocation.has);
            try self.serializeToken(node.conditionKeywordLocation.to().?.begin, if (node.conditionIsConst) "const" else "local", null);
            try self.L.rawsetfield(-2, "local_keyword");

            const cstNode = self.cst_node_map.find(@ptrCast(node)).?.second.*.as(CstType).?;
            try self.serializeLocal(node.conditionLocal.?, true, cstNode.annotationColonPosition);
            try self.L.rawsetfield(-2, "condition_local");

            std.debug.assert(node.conditionEqualsLocation.has);
            try self.serializeToken(node.conditionEqualsLocation.to().?.begin, "=", null);
            try self.L.rawsetfield(-2, "equals");
        }
    }
    pub fn visitExprIfElse(self: *@This(), node: *Ast.ExprIfElse) !bool {
        comptime Used(Ast.ExprIfElse, &.{
            "location",
            "condition",
            "trueExpr",
            "falseExpr",
            "hasThen",
            "hasElse",
            "conditionLocal",
            "conditionIsConst",
            "conditionKeywordLocation",
            "conditionEqualsLocation",
        });
        comptime Used(Cst.ExprIfElse, &.{
            "thenPosition",
            "isElseIf",
            "elsePosition",
            "annotationColonPosition",
        });
        const cstNode = self.cst_node_map.find(@ptrCast(node)).?.second.*.as(.expr_if_else).?;
        try self.L.rawcheckstack(4);
        try self.L.createtable(0, 10);

        try self.L.Zsetfield("tag", "conditional");
        try setSpanLocation(self.L, node.location, "span");

        try self.serializeToken(node.location.begin, "if", null);
        try self.L.rawsetfield(-2, "if_keyword");

        try self.serializeIfLocalBinding(.expr_if_else, node);

        try node.condition.visit(self);
        try self.L.rawsetfield(-2, "condition");

        if (node.hasThen) {
            try self.serializeToken(cstNode.thenPosition, "then", null);
            try self.L.rawsetfield(-2, "then_keyword");

            try node.trueExpr.visit(self);
            try self.L.rawsetfield(-2, "consequent");
        }

        try self.L.createtable(0, 6);

        var currentNode = node;
        var currentCstNode = cstNode;
        var i: usize = 1;
        while (currentNode.hasElse and currentNode.falseExpr.is(.expr_if_else) and currentCstNode.isElseIf) : (i += 1) {
            try self.L.createtable(0, 4);

            currentNode = currentNode.falseExpr.as(.expr_if_else).?;
            currentCstNode = self.cst_node_map.find(@ptrCast(currentNode)).?.second.*.as(.expr_if_else).?;

            try self.serializeToken(currentNode.location.begin, "elseif", null);
            try self.L.rawsetfield(-2, "elseif_keyword");

            try self.serializeIfLocalBinding(.expr_if_else, currentNode);

            try currentNode.condition.visit(self);
            try self.L.rawsetfield(-2, "condition");

            if (currentNode.hasThen) {
                try self.serializeToken(currentCstNode.thenPosition, "then", null);
                try self.L.rawsetfield(-2, "then_keyword");
                try currentNode.trueExpr.visit(self);
                try self.L.rawsetfield(-2, "consequent");
            }

            try self.L.rawseti(-2, @intCast(i));
        }
        try self.L.rawsetfield(-2, "elseifs");

        if (currentNode.hasElse) {
            try self.serializeToken(currentCstNode.elsePosition, "else", null);
            try self.L.rawsetfield(-2, "else_keyword");
            try currentNode.falseExpr.visit(self);
            try self.L.rawsetfield(-2, "antecedent");
        }
        return false;
    }
    pub fn visitExprInterpString(self: *@This(), node: *Ast.ExprInterpString) !bool {
        comptime Used(Ast.ExprInterpString, &.{ "location", "strings", "expressions" });
        comptime Used(Cst.ExprInterpString, &.{ "stringPositions", "sourceStrings" });
        const cstNode = self.cst_node_map.find(@ptrCast(node)).?.second.*.as(.expr_interp_string).?;
        try self.L.rawcheckstack(4);
        try self.L.createtable(0, 5);

        try self.L.Zsetfield("tag", "interpolated_string");
        try setSpanLocation(self.L, node.location, "span");

        try self.L.createtable(@truncate(node.strings.size), 0);
        try self.L.createtable(@truncate(node.expressions.size), 0);

        for (0..node.strings.size) |i| {
            const position = if (i > 0) cstNode.stringPositions.data.?[i] else node.location.begin;
            try self.serializeToken(position, cstNode.sourceStrings.data.?[i].slice(), null);
            try self.L.rawseti(-3, @intCast(i + 1));

            self.current_position.column += if (position.line == self.current_position.line) 2 else 1;

            if (i < node.expressions.size) {
                try node.expressions.data.?[i].visit(self);
                try self.L.rawseti(-2, @intCast(i + 1));
            }
        }

        try self.L.rawsetfield(-3, "expressions");
        try self.L.rawsetfield(-2, "strings");

        return false;
    }
    pub fn visitExprInstantiate(self: *@This(), node: *Ast.ExprInstantiate) !bool {
        comptime Used(Ast.ExprInstantiate, &.{ "location", "expr", "typeArguments" });
        comptime Used(Cst.ExprExplicitTypeInstantiation, &.{"instantiation"});
        try self.L.rawcheckstack(2);
        try self.L.createtable(0, 6);

        try self.L.Zsetfield("tag", "instantiate");
        try setSpanLocation(self.L, node.location, "span");

        try node.expr.visit(self);
        try self.L.rawsetfield(-2, "expression");

        const cstNode = self.cst_node_map.find(@ptrCast(node)).?.second.*.as(.expr_explicit_type_instantiation).?;

        try self.serializePunctuatedTypeOrPack(node.typeArguments, cstNode.instantiation.commaPositions.slice(), ",");
        try self.L.rawsetfield(-2, "type_arguments");
        return false;
    }
    pub fn visitExprError(self: *@This(), node: *Ast.ExprError) !bool {
        comptime Used(Ast.ExprError, &.{
            "location",
            "expressions",
            "messageIndex", // ignored
        });
        try self.L.rawcheckstack(2);
        try self.L.createtable(0, 4);

        try self.L.Zsetfield("tag", "error");
        try setSpanLocation(self.L, node.location, "span");

        try self.serializeExprs(node.expressions, 0);
        try self.L.rawsetfield(-2, "expressions");
        return false;
    }
    pub fn visitStat(self: *@This(), node: *Ast.Stat) !bool {
        try node.visit(self);
        return false;
    }
    pub fn visitStatBlock(self: *@This(), node: *Ast.StatBlock) !bool {
        comptime Used(Ast.StatBlock, &.{
            "location",
            "body",
            "hasEnd", // ignored
            "hasSemicolon", // ignored
        });
        try self.L.rawcheckstack(2 + 4);
        try self.L.createtable(0, 3);

        try self.L.Zsetfield("tag", "block");
        try setSpanLocation(self.L, node.location, "span");

        {
            try self.L.rawcheckstack(2);
            try self.L.createtable(@truncate(node.body.size), 0);
            for (node.body.slice(), 1..) |stat, i| {
                try stat.visit(self);
                try self.L.rawseti(-2, @intCast(i));
            }
        }
        try self.L.rawsetfield(-2, "statements");

        return false;
    }
    pub fn visitStatIf(self: *@This(), node: *Ast.StatIf) !bool {
        comptime Used(Ast.StatIf, &.{
            "location",
            "condition",
            "thenLocation",
            "thenbody",
            "elseLocation",
            "elsebody",
            "conditionLocal",
            "conditionIsConst",
            "conditionKeywordLocation",
            "conditionEqualsLocation",
            "hasSemicolon", // ignored
        });
        comptime Used(Cst.StatIf, &.{
            "annotationColonPosition",
        });
        try self.L.rawcheckstack(4);
        try self.L.createtable(0, 11);

        try self.L.Zsetfield("tag", "conditional");
        try setSpanLocation(self.L, node.location, "span");

        try self.serializeToken(node.location.begin, "if", null);
        try self.L.rawsetfield(-2, "if_keyword");

        try self.serializeIfLocalBinding(.stat_if, node);

        try node.condition.visit(self);
        try self.L.rawsetfield(-2, "condition");

        try self.serializeToken(node.thenLocation.value.begin, "then", null);
        try self.L.rawsetfield(-2, "then_keyword");

        try node.thenbody.visit(self);
        try self.L.rawsetfield(-2, "consequent");

        try self.L.createtable(0, 6);

        var currentNode = node;
        var i: usize = 1;
        while (currentNode.elsebody) |elsebody| : (i += 1) {
            if (!elsebody.is(.stat_if))
                break;
            try self.L.createtable(0, 4);

            const elseif = elsebody.as(.stat_if).?;
            try self.serializeToken(elseif.location.begin, "elseif", null);
            try self.L.rawsetfield(-2, "elseif_keyword");

            try self.serializeIfLocalBinding(.stat_if, elseif);

            try elseif.condition.visit(self);
            try self.L.rawsetfield(-2, "condition");

            try self.serializeToken(elseif.thenLocation.value.begin, "then", null);
            try self.L.rawsetfield(-2, "then_keyword");

            try elseif.thenbody.visit(self);
            try self.L.rawsetfield(-2, "consequent");

            try self.L.rawseti(-2, @intCast(i));
            currentNode = elseif;
        }
        try self.L.rawsetfield(-2, "elseifs");

        if (currentNode.elsebody) |elsebody| {
            std.debug.assert(currentNode.elseLocation.has);
            try self.serializeToken(currentNode.elseLocation.value.begin, "else", null);
            try self.L.rawsetfield(-2, "else_keyword");
            try currentNode.elsebody.?.visit(self);
            try self.L.rawsetfield(-2, "antecedent");

            try self.serializeToken(elsebody.location.end, "end", null);
            try self.L.rawsetfield(-2, "end_keyword");
        } else {
            try self.serializeToken(currentNode.thenbody.location.end, "end", null);
            try self.L.rawsetfield(-2, "end_keyword");
        }
        return false;
    }
    pub fn visitStatWhile(self: *@This(), node: *Ast.StatWhile) !bool {
        comptime Used(Ast.StatWhile, &.{
            "location",
            "condition",
            "hasDo",
            "doLocation",
            "body",
            "hasSemicolon", // ignored
            "conditionLocal",
            "conditionIsConst",
            "conditionKeywordLocation",
            "conditionEqualsLocation",
        });
        try self.L.rawcheckstack(2);
        try self.L.createtable(0, 8);

        try self.L.Zsetfield("tag", "while");
        try setSpanLocation(self.L, node.location, "span");

        try self.serializeToken(node.location.begin, "while", null);
        try self.L.rawsetfield(-2, "while_keyword");

        try self.serializeIfLocalBinding(.stat_while, node);

        try node.condition.visit(self);
        try self.L.rawsetfield(-2, "condition");

        if (node.hasDo) {
            try self.serializeToken(node.doLocation.begin, "do", null);
            try self.L.rawsetfield(-2, "do_keyword");
        }

        try node.body.visit(self);
        try self.L.rawsetfield(-2, "body");

        try self.serializeToken(node.body.location.end, "end", null);
        try self.L.rawsetfield(-2, "end_keyword");
        return false;
    }
    pub fn visitStatRepeat(self: *@This(), node: *Ast.StatRepeat) !bool {
        comptime Used(Ast.StatRepeat, &.{
            "location",
            "body",
            "condition",
            "DEPRECATED_hasUntil",
            "hasSemicolon", // ignored
        });
        comptime Used(Cst.StatRepeat, &.{"untilPosition"});
        try self.L.rawcheckstack(2);
        try self.L.createtable(0, 7);

        try self.L.Zsetfield("tag", "repeat");
        try setSpanLocation(self.L, node.location, "span");

        try self.serializeToken(node.location.begin, "repeat", null);
        try self.L.rawsetfield(-2, "repeat_keyword");

        try node.body.visit(self);
        try self.L.rawsetfield(-2, "body");

        const cstNode = self.cst_node_map.find(@ptrCast(node)).?.second.*.as(.stat_repeat).?;
        try self.serializeToken(cstNode.untilPosition, "until", null);
        try self.L.rawsetfield(-2, "until_keyword");

        try node.condition.visit(self);
        try self.L.rawsetfield(-2, "condition");
        return false;
    }
    pub fn visitStatBreak(self: *@This(), node: *Ast.StatBreak) !bool {
        comptime Used(Ast.StatBreak, &.{
            "location",
            "hasSemicolon", // ignored
        });
        try self.L.rawcheckstack(2);
        try self.serializeToken(node.location.begin, "break", 3);

        try self.L.Zsetfield("tag", "break");
        try setSpanLocation(self.L, node.location, "span");
        return false;
    }
    pub fn visitStatContinue(self: *@This(), node: *Ast.StatContinue) !bool {
        comptime Used(Ast.StatContinue, &.{
            "location",
            "hasSemicolon", // ignored
        });
        try self.L.rawcheckstack(2);
        try self.serializeToken(node.location.begin, "continue", 3);
        try self.L.Zsetfield("tag", "continue");
        try setSpanLocation(self.L, node.location, "span");
        return false;
    }
    pub fn visitStatReturn(self: *@This(), node: *Ast.StatReturn) !bool {
        comptime Used(Ast.StatReturn, &.{
            "location",
            "list",
            "hasSemicolon", // ignored
        });
        try self.L.rawcheckstack(2);
        try self.L.createtable(0, 5);

        try self.L.Zsetfield("tag", "return");
        try setSpanLocation(self.L, node.location, "span");

        try self.serializeToken(node.location.begin, "return", null);
        try self.L.rawsetfield(-2, "return_keyword");

        const cstNode = self.cst_node_map.find(@ptrCast(node)).?.second.*.as(.stat_return).?;
        try self.serializePunctuated(node.list, cstNode.commaPositions.slice(), ",");
        try self.L.rawsetfield(-2, "expressions");
        return false;
    }
    pub fn visitStatExpr(self: *@This(), node: *Ast.StatExpr) !bool {
        comptime Used(Ast.StatExpr, &.{
            "location",
            "expr",
            "hasSemicolon", // ignored
        });
        try self.L.rawcheckstack(2);
        try self.L.createtable(0, 4);

        try self.L.Zsetfield("tag", "expression");
        try setSpanLocation(self.L, node.location, "span");

        try node.expr.visit(self);
        try self.L.rawsetfield(-2, "expression");
        return false;
    }
    pub fn visitStatLocal(self: *@This(), node: *Ast.StatLocal) !bool {
        comptime Used(Ast.StatLocal, &.{
            "location",
            "isExported",
            "keywordLocation",
            "isConst",
            "vars",
            "equalsSignLocation",
            "values",
            "hasSemicolon", // ignored
        });
        comptime Used(Cst.StatLocal, &.{ "varsCommaPositions", "varsAnnotationColonPositions", "valuesCommaPositions" });
        try self.L.rawcheckstack(2);
        try self.L.createtable(0, 7);

        try self.L.Zsetfield("tag", "local");
        try setSpanLocation(self.L, node.location, "span");

        if (node.isExported) {
            try self.serializeToken(node.location.begin, "export", null);
            try self.L.rawsetfield(-2, "exported_keyword");
        }
        try self.serializeToken(
            if (node.isExported) node.keywordLocation.value.begin else node.location.begin,
            if (node.isConst) "const" else "local",
            null,
        );
        try self.L.rawsetfield(-2, if (node.isConst) "const_keyword" else "local_keyword");

        const cstNode = self.cst_node_map.find(@ptrCast(node)).?.second.*.as(.stat_local).?;
        try self.serializePunctuatedLocal(node.vars, cstNode.varsCommaPositions.slice(), ",", cstNode.varsAnnotationColonPositions);
        try self.L.rawsetfield(-2, "variables");

        if (node.equalsSignLocation.to()) |equalsSignLocation| {
            try self.serializeToken(equalsSignLocation.begin, "=", null);
            try self.L.rawsetfield(-2, "equals");
        }

        try self.serializePunctuated(node.values, cstNode.valuesCommaPositions.slice(), ",");
        try self.L.rawsetfield(-2, "values");
        return false;
    }
    pub fn visitStatFor(self: *@This(), node: *Ast.StatFor) !bool {
        comptime Used(Ast.StatFor, &.{
            "location",
            "variable",
            "from",
            "to",
            "step",
            "hasDo",
            "doLocation",
            "body",
            "hasSemicolon", // ignored
        });
        comptime Used(Cst.StatFor, &.{ "annotationColonPosition", "equalsPosition", "endCommaPosition", "stepCommaPosition" });
        try self.L.rawcheckstack(2);
        try self.L.createtable(0, 14);

        const cstNode = self.cst_node_map.find(@ptrCast(node)).?.second.*.as(.stat_for).?;

        try self.L.Zsetfield("tag", "for");
        try setSpanLocation(self.L, node.location, "span");

        try self.serializeToken(node.location.begin, "for", null);
        try self.L.rawsetfield(-2, "for_keyword");

        try self.serializeLocal(node.variable, true, cstNode.annotationColonPosition);
        try self.L.rawsetfield(-2, "variable");

        try self.serializeToken(cstNode.equalsPosition, "=", null);
        try self.L.rawsetfield(-2, "equals");

        try node.from.visit(self);
        try self.L.rawsetfield(-2, "from");

        try self.serializeToken(cstNode.endCommaPosition, ",", null);
        try self.L.rawsetfield(-2, "to_comma");

        try node.to.visit(self);
        try self.L.rawsetfield(-2, "to");

        if (cstNode.stepCommaPosition.hasValue()) {
            try self.serializeToken(cstNode.stepCommaPosition, ",", null);
            try self.L.rawsetfield(-2, "step_comma");
        }

        if (node.step) |step| {
            try step.visit(self);
            try self.L.rawsetfield(-2, "step");
        }

        if (node.hasDo) {
            try self.serializeToken(node.doLocation.begin, "do", null);
            try self.L.rawsetfield(-2, "do_keyword");
        }

        try node.body.visit(self);
        try self.L.rawsetfield(-2, "body");

        try self.serializeToken(node.body.location.end, "end", null);
        try self.L.rawsetfield(-2, "end_keyword");
        return false;
    }
    pub fn visitStatForIn(self: *@This(), node: *Ast.StatForIn) !bool {
        comptime Used(Ast.StatForIn, &.{
            "location",
            "vars",
            "hasIn",
            "inLocation",
            "values",
            "hasDo",
            "doLocation",
            "body",
            "hasSemicolon", // ignored
        });
        comptime Used(Cst.StatForIn, &.{ "varsCommaPositions", "varsAnnotationColonPositions", "valuesCommaPositions" });
        try self.L.rawcheckstack(2);
        try self.L.createtable(0, 10);

        const cstNode = self.cst_node_map.find(@ptrCast(node)).?.second.*.as(.stat_for_in).?;

        try self.L.Zsetfield("tag", "forin");
        try setSpanLocation(self.L, node.location, "span");

        try self.serializeToken(node.location.begin, "for", null);
        try self.L.rawsetfield(-2, "for_keyword");

        try self.serializePunctuatedLocal(node.vars, cstNode.varsCommaPositions.slice(), ",", cstNode.varsAnnotationColonPositions);
        try self.L.rawsetfield(-2, "variables");

        if (node.hasIn) {
            try self.serializeToken(node.inLocation.begin, "in", null);
            try self.L.rawsetfield(-2, "in_keyword");
        }

        try self.serializePunctuated(node.values, cstNode.valuesCommaPositions.slice(), ",");
        try self.L.rawsetfield(-2, "values");

        if (node.hasDo) {
            try self.serializeToken(node.doLocation.begin, "do", null);
            try self.L.rawsetfield(-2, "do_keyword");
        }

        try node.body.visit(self);
        try self.L.rawsetfield(-2, "body");

        try self.serializeToken(node.body.location.end, "end", null);
        try self.L.rawsetfield(-2, "end_keyword");
        return false;
    }
    pub fn visitStatAssign(self: *@This(), node: *Ast.StatAssign) !bool {
        comptime Used(Ast.StatAssign, &.{
            "location",
            "vars",
            "values",
            "hasSemicolon", // ignored
        });
        comptime Used(Cst.StatAssign, &.{ "varsCommaPositions", "equalsPosition", "valuesCommaPositions" });
        try self.L.rawcheckstack(2);
        try self.L.createtable(0, 6);

        const cstNode = self.cst_node_map.find(@ptrCast(node)).?.second.*.as(.stat_assign).?;

        try self.L.Zsetfield("tag", "assign");
        try setSpanLocation(self.L, node.location, "span");

        try self.serializePunctuated(node.vars, cstNode.varsCommaPositions.slice(), ",");
        try self.L.rawsetfield(-2, "variables");

        try self.serializeToken(cstNode.equalsPosition, "=", null);
        try self.L.rawsetfield(-2, "equals");

        try self.serializePunctuated(node.values, cstNode.valuesCommaPositions.slice(), ",");
        try self.L.rawsetfield(-2, "values");
        return false;
    }
    pub fn visitStatCompoundAssign(self: *@This(), node: *Ast.StatCompoundAssign) !bool {
        comptime Used(Ast.StatCompoundAssign, &.{
            "location",
            "variable",
            "op",
            "value",
            "hasSemicolon", // ignored
        });
        comptime Used(Cst.StatCompoundAssign, &.{"opPosition"});
        try self.L.rawcheckstack(2);
        try self.L.createtable(0, 6);

        try self.L.Zsetfield("tag", "compoundassign");
        try setSpanLocation(self.L, node.location, "span");

        try node.variable.visit(self);
        try self.L.rawsetfield(-2, "variable");

        const cstNode = self.cst_node_map.find(@ptrCast(node)).?.second.*.as(.stat_compound_assign).?;
        const op = node.op.toString();
        var op_buf: [3]u8 = undefined;
        @memcpy(op_buf[0..op.len], op);
        op_buf[op.len] = '=';
        try self.serializeToken(cstNode.opPosition, op_buf[0 .. op.len + 1], null);
        try self.L.rawsetfield(-2, "operand");

        try node.value.visit(self);
        try self.L.rawsetfield(-2, "value");
        return false;
    }
    pub fn visitStatFunction(self: *@This(), node: *Ast.StatFunction) !bool {
        comptime Used(Ast.StatFunction, &.{
            "location",
            "func",
            "name",
            "hasSemicolon", // ignored
        });
        comptime Used(Cst.StatFunction, &.{ "attrLists", "functionKeywordPosition" });
        try self.L.rawcheckstack(2);
        try self.L.createtable(0, 7);

        try self.L.Zsetfield("tag", "function");
        try setSpanLocation(self.L, node.location, "span");

        const cstNode = self.cst_node_map.find(@ptrCast(node)).?.second.*.as(.stat_function).?;

        try self.serializeAttributes(node.func.attributes, 0);
        try self.L.rawsetfield(-2, "attributes");

        try self.serializeToken(cstNode.functionKeywordPosition, "function", null);
        try self.L.rawsetfield(-2, "function_keyword");

        try node.name.visit(self);
        try self.L.rawsetfield(-2, "name");

        try self.serializeFunctionBody(node.func);
        try self.L.rawsetfield(-2, "body");
        return false;
    }
    pub fn visitStatLocalFunction(self: *@This(), node: *Ast.StatLocalFunction) !bool {
        comptime Used(Ast.StatLocalFunction, &.{
            "location",
            "func",
            "name",
            "isConst",
            "constKeywordBegin",
            "hasSemicolon", // ignored
        });
        comptime Used(Cst.StatLocalFunction, &.{ "attrLists", "localKeywordPosition", "functionKeywordPosition" });
        try self.L.rawcheckstack(2);
        try self.L.createtable(0, 8);

        try self.L.Zsetfield("tag", "localfunction");
        try setSpanLocation(self.L, node.location, "span");

        try self.serializeAttributes(node.func.attributes, 0);
        try self.L.rawsetfield(-2, "attributes");

        const cstNode = self.cst_node_map.find(@ptrCast(node)).?.second.*.as(.stat_local_function).?;

        if (node.isConst) {
            try self.serializeToken(node.constKeywordBegin, "const", null);
            try self.L.rawsetfield(-2, "const_keyword");
        } else {
            try self.serializeToken(cstNode.localKeywordPosition, "local", null);
            try self.L.rawsetfield(-2, "local_keyword");
        }

        try self.serializeToken(cstNode.functionKeywordPosition, "function", null);
        try self.L.rawsetfield(-2, "function_keyword");

        try self.serializeLocal(node.name, true, null);
        try self.L.rawsetfield(-2, "name");

        try self.serializeFunctionBody(node.func);
        try self.L.rawsetfield(-2, "body");
        return false;
    }
    pub fn visitStatTypeAlias(self: *@This(), node: *Ast.StatTypeAlias) !bool {
        comptime Used(Ast.StatTypeAlias, &.{
            "location",
            "exported",
            "nameLocation",
            "name",
            "generics",
            "genericPacks",
            "type",
            "hasSemicolon", // ignored
        });
        comptime Used(Cst.StatTypeAlias, &.{
            "typeKeywordPosition",
            "genericsOpenPosition",
            "genericsCommaPositions",
            "genericsClosePosition",
            "equalsPosition",
        });
        try self.L.rawcheckstack(2);
        try self.L.createtable(0, 12);

        try self.L.Zsetfield("tag", "typealias");
        try setSpanLocation(self.L, node.location, "span");

        const cstNode = self.cst_node_map.find(@ptrCast(node)).?.second.*.as(.stat_type_alias).?;

        if (node.exported) {
            try self.serializeToken(node.location.begin, "export", null);
            try self.L.rawsetfield(-2, "export");
        }

        try self.serializeToken(cstNode.typeKeywordPosition, "type", null);
        try self.L.rawsetfield(-2, "type_token");

        try self.serializeToken(node.nameLocation.begin, std.mem.span(node.name.value), null);
        try self.L.rawsetfield(-2, "name");

        if (node.generics.size > 0 or node.genericPacks.size > 0) {
            try self.serializeToken(cstNode.genericsOpenPosition, "<", null);
            try self.L.rawsetfield(-2, "open_generics");

            const commas = cstNode.genericsCommaPositions;
            const slice = commas.slice();
            try self.serializePunctuated(node.generics, slice, ",");
            try self.L.rawsetfield(-2, "generics");

            try self.serializePunctuated(node.genericPacks, if (slice.len < node.generics.size) slice else slice[node.generics.size..], ",");
            try self.L.rawsetfield(-2, "generic_packs");

            try self.serializeToken(cstNode.genericsClosePosition, ">", null);
            try self.L.rawsetfield(-2, "close_generics");
        }

        try self.serializeToken(cstNode.equalsPosition, "=", null);
        try self.L.rawsetfield(-2, "equals");

        try node.type.visit(self);
        try self.L.rawsetfield(-2, "type");
        return false;
    }
    pub fn visitStatTypeFunction(self: *@This(), node: *Ast.StatTypeFunction) !bool {
        comptime Used(Ast.StatTypeFunction, &.{
            "location",
            "exported",
            "nameLocation",
            "name",
            "body",
            "hasSemicolon", // ignored
            "hasErrors", // ignored
        });
        comptime Used(Cst.StatTypeFunction, &.{ "typeKeywordPosition", "functionKeywordPosition" });
        try self.L.rawcheckstack(2);
        try self.L.createtable(0, 8);

        const cstNode = self.cst_node_map.find(@ptrCast(node)).?.second.*.as(.stat_type_function).?;

        try self.L.Zsetfield("tag", "typefunction");
        try setSpanLocation(self.L, node.location, "span");

        if (node.exported) {
            try self.serializeToken(node.location.begin, "export", null);
            try self.L.rawsetfield(-2, "export");
        }

        try self.serializeToken(cstNode.typeKeywordPosition, "type", null);
        try self.L.rawsetfield(-2, "type");

        try self.serializeToken(cstNode.functionKeywordPosition, "function", null);
        try self.L.rawsetfield(-2, "function_keyword");

        try self.serializeToken(node.nameLocation.begin, std.mem.span(node.name.value), null);
        try self.L.rawsetfield(-2, "name");

        try self.serializeFunctionBody(node.body);
        try self.L.rawsetfield(-2, "body");
        return false;
    }
    pub fn visitStatDeclareFunction(self: *@This(), node: *Ast.StatDeclareFunction) !bool {
        _ = self;
        _ = node;
        return false;
    }
    pub fn visitStatDeclareGlobal(self: *@This(), node: *Ast.StatDeclareGlobal) !bool {
        _ = self;
        _ = node;
        return false;
    }
    pub fn visitStatClass(self: *@This(), node: *Ast.StatClass) !bool {
        _ = self;
        _ = node;
        return false;
    }
    pub fn visitStatDeclareExternType(self: *@This(), node: *Ast.StatDeclareExternType) !bool {
        _ = self;
        _ = node;
        return false;
    }
    pub fn visitStatError(self: *@This(), node: *Ast.StatError) !bool {
        comptime Used(Ast.StatError, &.{
            "location",
            "expressions",
            "statements",
            "MAYBE_hasSemicolon", //ignored
            "messageIndex", //ignored
        });
        try self.L.rawcheckstack(2);
        try self.L.createtable(0, 6);

        try self.L.Zsetfield("tag", "error");
        try setSpanLocation(self.L, node.location, "span");

        try self.serializeExprs(node.expressions, 0);
        try self.L.rawsetfield(-2, "expressions");

        try self.serializeStats(node.statements, 0);
        try self.L.rawsetfield(-2, "statements");
        return false;
    }
    pub fn visitType(_: *@This(), _: *Ast.Type) !bool {
        return true;
    }
    pub fn visitTypeReference(self: *@This(), node: *Ast.TypeReference) !bool {
        comptime Used(Ast.TypeReference, &.{
            "location",
            "prefix",
            "prefixLocation",
            "prefixLocal",
            "nameLocation",
            "name",
            "hasParameterList",
            "parameters",
        });
        comptime Used(Cst.TypeReference, &.{
            "prefixPointPosition",
            "openParametersPosition",
            "parametersCommaPositions",
            "closeParametersPosition",
        });
        try self.L.rawcheckstack(2);
        try self.L.createtable(0, 9);

        try self.L.Zsetfield("tag", "reference");
        try setSpanLocation(self.L, node.location, "span");

        const cstNode = if (node.prefix.has or node.hasParameterList)
            self.cst_node_map.find(@ptrCast(node)).?.second.*.as(.type_reference).?
        else
            null;

        if (node.prefix.to()) |prefix| {
            std.debug.assert(node.prefixLocation.has);
            try self.serializeToken(node.prefixLocation.value.begin, std.mem.span(prefix.value), null);
            try self.L.rawsetfield(-2, "prefix");

            std.debug.assert(cstNode != null);
            std.debug.assert(cstNode.?.prefixPointPosition.hasValue());
            try self.serializeToken(cstNode.?.prefixPointPosition, ".", null);
            try self.L.rawsetfield(-2, "prefix_point");
        }

        try self.serializeToken(node.nameLocation.begin, std.mem.span(node.name.value), null);
        try self.L.rawsetfield(-2, "name");

        if (node.hasParameterList) {
            std.debug.assert(cstNode != null);
            try self.serializeToken(cstNode.?.openParametersPosition, "<", null);
            try self.L.rawsetfield(-2, "open_parameters");

            try self.serializePunctuatedTypeOrPack(node.parameters, cstNode.?.parametersCommaPositions.slice(), ",");
            try self.L.rawsetfield(-2, "parameters");

            try self.serializeToken(cstNode.?.closeParametersPosition, ">", null);
            try self.L.rawsetfield(-2, "close_parameters");
        }
        return false;
    }
    pub fn visitTypeTable(self: *@This(), node: *Ast.TypeTable) !bool {
        comptime Used(Ast.TypeTable, &.{ "location", "indexer", "props" });
        comptime Used(Cst.TypeTable, &.{ "items", "isArray" });
        const cstNode = self.cst_node_map.find(@ptrCast(node)).?.second.*.as(.type_table).?;
        try self.L.rawcheckstack(2);
        if (cstNode.isArray) {
            try self.L.createtable(0, 7);

            try self.L.Zsetfield("tag", "array");
            try setSpanLocation(self.L, node.location, "span");

            try self.serializeToken(node.location.begin, "{", null);
            try self.L.rawsetfield(-2, "open_brace");

            if (node.indexer.?.accessLocation.to()) |accessLocation| {
                std.debug.assert(node.indexer.?.access != .ReadWrite);
                try self.serializeToken(accessLocation.begin, if (node.indexer.?.access == .Read) "read" else "write", null);
                try self.L.rawsetfield(-2, "access");
            }

            try node.indexer.?.resultType.visit(self);
            try self.L.rawsetfield(-2, "type");

            try self.serializeToken(.{
                .line = node.location.end.line,
                .column = node.location.end.column - 1,
            }, "}", null);
            try self.L.rawsetfield(-2, "close_brace");
            return false;
        }
        try self.L.createtable(0, 5);

        try self.L.Zsetfield("tag", "table");
        try setSpanLocation(self.L, node.location, "span");

        try self.serializeToken(node.location.begin, "{", null);
        try self.L.rawsetfield(-2, "open_brace");

        try self.L.createtable(@truncate(cstNode.items.size), 0);
        const props = node.props.slice();
        var prop_idx: usize = 0;
        for (cstNode.items.slice(), 0..) |item, i| {
            try self.L.rawcheckstack(2);
            try self.L.createtable(0, 8);

            if (item.kind == .indexer) {
                std.debug.assert(node.indexer != null);

                try self.L.Zsetfield("kind", "indexer");

                if (node.indexer.?.accessLocation.to()) |accessLocation| {
                    std.debug.assert(node.indexer.?.access != .ReadWrite);
                    try self.serializeToken(accessLocation.begin, if (node.indexer.?.access == .Read) "read" else "write", null);
                    try self.L.rawsetfield(-2, "access");
                }

                try self.serializeToken(item.indexerOpenPosition, "[", null);
                try self.L.rawsetfield(-2, "indexer_open");

                try node.indexer.?.indexType.visit(self);
                try self.L.rawsetfield(-2, "key");

                try self.serializeToken(item.indexerClosePosition, "]", null);
                try self.L.rawsetfield(-2, "indexer_close");

                try self.serializeToken(item.colonPosition, ":", null);
                try self.L.rawsetfield(-2, "colon");

                try node.indexer.?.resultType.visit(self);
                try self.L.rawsetfield(-2, "value");

                if (item.separator != .missing) {
                    try self.serializeToken(item.separatorPosition, if (item.separator == .comma) "," else ";", null);
                    try self.L.rawsetfield(-2, "separator");
                }
            } else {
                const prop = props[prop_idx];
                prop_idx += 1;

                try self.L.Zsetfield("kind", if (item.kind == .string_property) "stringproperty" else "property");

                if (prop.accessLocation.to()) |accessLocation| {
                    std.debug.assert(prop.access != .ReadWrite);
                    try self.serializeToken(accessLocation.begin, if (prop.access == .Read) "read" else "write", null);
                    try self.L.rawsetfield(-2, "access");
                }

                if (item.kind == .string_property) {
                    try self.serializeToken(item.indexerOpenPosition, "[", null);
                    try self.L.rawsetfield(-2, "indexer_open");
                    {
                        try self.serializeToken(item.stringPosition, item.stringInfo.?.sourceString.slice(), null);

                        switch (item.stringInfo.?.quoteStyle) {
                            .quoted_single => try self.L.Zsetfield("quote_style", "single"),
                            .quoted_double => try self.L.Zsetfield("quote_style", "double"),
                            else => unreachable,
                        }

                        if (item.stringPosition.line == self.current_position.line)
                            self.current_position.column += 2
                        else
                            self.current_position.column += 1;
                    }
                    try self.L.rawsetfield(-2, "key");

                    try self.serializeToken(item.indexerClosePosition, "]", null);
                    try self.L.rawsetfield(-2, "indexer_close");
                } else {
                    try self.serializeToken(prop.location.begin, std.mem.span(prop.name.value), null);
                    try self.L.rawsetfield(-2, "key");
                }

                try self.serializeToken(item.colonPosition, ":", null);
                try self.L.rawsetfield(-2, "colon");

                try prop.type.visit(self);
                try self.L.rawsetfield(-2, "value");

                if (item.separator != .missing) {
                    try self.serializeToken(item.separatorPosition, if (item.separator == .comma) "," else ";", null);
                    try self.L.rawsetfield(-2, "separator");
                }
            }
            try self.L.rawseti(-2, @intCast(i + 1));
        }
        try self.L.rawsetfield(-2, "entries");

        try self.serializeToken(.{
            .line = node.location.end.line,
            .column = node.location.end.column - 1,
        }, "}", null);
        try self.L.rawsetfield(-2, "close_brace");
        return false;
    }
    pub fn visitTypeFunction(self: *@This(), node: *Ast.TypeFunction) !bool {
        comptime Used(Ast.TypeFunction, &.{
            "location",
            "generics",
            "genericPacks",
            "argTypes",
            "argNames",
            "returnTypes",
            "attributes", // ignored
        });
        comptime Used(Cst.TypeFunction, &.{
            "openGenericsPosition",
            "genericsCommaPositions",
            "closeGenericsPosition",
            "openArgsPosition",
            "argumentNameColonPositions",
            "argumentsCommaPositions",
            "closeArgsPosition",
            "returnArrowPosition",
        });
        try self.L.rawcheckstack(2);
        try self.L.createtable(0, 13);

        try self.L.Zsetfield("tag", "function");
        try setSpanLocation(self.L, node.location, "span");

        // try self.serializeAttributes(node.attributes);
        // try self.L.rawsetfield(-2, "attributes");

        const cstNode = self.cst_node_map.find(@ptrCast(node)).?.second.*.as(.type_function).?;

        if (node.generics.size > 0 or node.genericPacks.size > 0) {
            try self.serializeToken(cstNode.openGenericsPosition, "<", null);
            try self.L.rawsetfield(-2, "open_generics");

            const commas = cstNode.genericsCommaPositions;
            const slice = commas.slice();
            try self.serializePunctuated(node.generics, slice, ",");
            try self.L.rawsetfield(-2, "generics");

            try self.serializePunctuated(node.genericPacks, if (slice.len < node.generics.size) slice else slice[node.generics.size..], ",");
            try self.L.rawsetfield(-2, "generic_packs");

            try self.serializeToken(cstNode.closeGenericsPosition, ">", null);
            try self.L.rawsetfield(-2, "close_generics");
        }

        try self.serializeToken(cstNode.openArgsPosition, "(", null);
        try self.L.rawsetfield(-2, "open_parens");

        try self.L.createtable(@truncate(node.argTypes.types.size), 0);
        for (node.argTypes.types.slice(), 0..) |argType, i| {
            try self.L.rawcheckstack(4);
            try self.L.createtable(0, 2);

            {
                try self.L.createtable(0, 3);
                if (i < node.argNames.size and node.argNames.data.?[i].has) {
                    try self.serializeToken(node.argNames.data.?[i].value.location.begin, std.mem.span(node.argNames.data.?[i].value.name.value), null);
                    try self.L.rawsetfield(-2, "name");
                }

                if (i < cstNode.argumentNameColonPositions.size and cstNode.argumentNameColonPositions.data.?[i].hasValue()) {
                    try self.serializeToken(cstNode.argumentNameColonPositions.data.?[i], ":", null);
                    try self.L.rawsetfield(-2, "colon");
                }

                try argType.visit(self);
                try self.L.rawsetfield(-2, "type");
            }
            try self.L.rawsetfield(-2, "node");

            if (i < cstNode.argumentsCommaPositions.size) {
                try self.serializeToken(cstNode.argumentsCommaPositions.data.?[i], ",", null);
                try self.L.rawsetfield(-2, "separator");
            }

            try self.L.rawseti(-2, @intCast(i + 1));
        }
        try self.L.rawsetfield(-2, "parameters");

        if (node.argTypes.tailType) |tailType| {
            try tailType.visit(self);
            try self.L.rawsetfield(-2, "vararg");
        }

        try self.serializeToken(cstNode.closeArgsPosition, ")", null);
        try self.L.rawsetfield(-2, "close_parens");

        try self.serializeToken(cstNode.returnArrowPosition, "->", null);
        try self.L.rawsetfield(-2, "return_arrow");

        try node.returnTypes.visit(self);
        try self.L.rawsetfield(-2, "return_types");
        return false;
    }
    pub fn visitTypeTypeof(self: *@This(), node: *Ast.TypeTypeof) !bool {
        comptime Used(Ast.TypeTypeof, &.{ "location", "expr" });
        comptime Used(Cst.TypeTypeof, &.{ "openPosition", "closePosition" });
        try self.L.rawcheckstack(2);
        try self.L.createtable(0, 7);

        try self.L.Zsetfield("tag", "typeof");
        try setSpanLocation(self.L, node.location, "span");

        try self.serializeToken(node.location.begin, "typeof", null);
        try self.L.rawsetfield(-2, "typeof");

        const cstNode = self.cst_node_map.find(@ptrCast(node)).?.second.*.as(.type_typeof).?;
        try self.serializeToken(cstNode.openPosition, "(", null);
        try self.L.rawsetfield(-2, "open_parens");

        try node.expr.visit(self);
        try self.L.rawsetfield(-2, "expression");

        try self.serializeToken(cstNode.closePosition, ")", null);
        try self.L.rawsetfield(-2, "close_parens");
        return false;
    }
    pub fn visitTypeUnion(self: *@This(), node: *Ast.TypeUnion) !bool {
        comptime Used(Ast.TypeUnion, &.{ "location", "types" });
        comptime Used(Cst.TypeUnion, &.{ "leadingPosition", "separatorPositions" });
        const cstNode = self.cst_node_map.find(@ptrCast(node)).?.second.*.as(.type_union).?;

        try self.L.rawcheckstack(4);
        try self.L.createtable(0, 5);

        try self.L.Zsetfield("tag", "union");
        try setSpanLocation(self.L, node.location, "span");

        if (cstNode.leadingPosition.hasValue()) {
            try self.serializeToken(cstNode.leadingPosition, "|", null);
            try self.L.rawsetfield(-2, "leading");
        }

        try self.L.createtable(@truncate(node.types.size), 0);
        var separatorPositions: usize = 0;
        for (node.types.slice(), 0..) |typeNode, i| {
            try self.L.createtable(0, 2);

            if (typeNode.is(.type_optional)) {
                try self.serializeToken(typeNode.location.begin, "?", 1);
                try self.L.Zsetfield("tag", "optional");
                try self.L.rawsetfield(-2, "node");
            } else {
                try typeNode.visit(self);
                try self.L.rawsetfield(-2, "node");
            }

            if (i < node.types.size - 1 and !node.types.data.?[i + 1].is(.type_optional) and
                separatorPositions < cstNode.separatorPositions.size)
            {
                try self.serializeToken(cstNode.separatorPositions.data.?[separatorPositions], "|", null);
                try self.L.rawsetfield(-2, "separator");
                separatorPositions += 1;
            }

            try self.L.rawseti(-2, @intCast(i + 1));
        }
        try self.L.rawsetfield(-2, "types");
        return false;
    }
    pub fn visitTypeIntersection(self: *@This(), node: *Ast.TypeIntersection) !bool {
        comptime Used(Ast.TypeIntersection, &.{ "location", "types" });
        comptime Used(Cst.TypeIntersection, &.{ "leadingPosition", "separatorPositions" });
        const cstNode = self.cst_node_map.find(@ptrCast(node)).?.second.*.as(.type_intersection).?;

        try self.L.rawcheckstack(2);
        try self.L.createtable(0, 5);

        try self.L.Zsetfield("tag", "intersection");
        try setSpanLocation(self.L, node.location, "span");

        if (cstNode.leadingPosition.hasValue()) {
            try self.serializeToken(cstNode.leadingPosition, "&", null);
            try self.L.rawsetfield(-2, "leading");
        }

        try self.serializePunctuated(node.types, cstNode.separatorPositions.slice(), "&");
        try self.L.rawsetfield(-2, "types");
        return false;
    }
    pub fn visitTypeSingletonBool(self: *@This(), node: *Ast.TypeSingletonBool) !bool {
        comptime Used(Ast.TypeSingletonBool, &.{ "location", "value" });
        try self.serializeToken(node.location.begin, if (node.value) "true" else "false", 4);
        try self.L.Zsetfield("tag", "boolean");
        try setSpanLocation(self.L, node.location, "span");

        try self.L.Zsetfield("value", node.value);
        return false;
    }
    pub fn visitTypeSingletonString(self: *@This(), node: *Ast.TypeSingletonString) !bool {
        comptime Used(Ast.TypeSingletonString, &.{ "location", "value" });
        comptime Used(Cst.TypeSingletonString, &.{ "sourceString", "quoteStyle", "blockDepth" });
        try self.L.rawcheckstack(2);
        const cstNode = self.cst_node_map.find(@ptrCast(node)).?.second.*.as(.type_singleton_string).?;
        try self.serializeToken(node.location.begin, cstNode.sourceString.slice(), 4);

        try self.L.Zsetfield("tag", "string");
        try setSpanLocation(self.L, node.location, "span");

        switch (cstNode.quoteStyle) {
            .quoted_single => try self.L.Zsetfield("quote_style", "single"),
            .quoted_double => try self.L.Zsetfield("quote_style", "double"),
            else => unreachable,
        }
        try self.L.Zsetfield("block_depth", cstNode.blockDepth);

        std.debug.assert(self.current_position.lessThanOrEq(node.location.end));
        self.current_position = node.location.end;
        return false;
    }
    pub fn visitTypeError(_: *@This(), _: *Ast.TypeError) !bool {
        return true;
    }
    pub fn visitTypePack(_: *@This(), _: *Ast.TypePack) !bool {
        return true;
    }
    pub fn visitTypePackExplicit(self: *@This(), node: *Ast.TypePackExplicit) !bool {
        comptime Used(Ast.TypePackExplicit, &.{ "location", "typeList" });
        comptime Used(Cst.TypePackExplicit, &.{ "openParenthesesPosition", "closeParenthesesPosition", "commaPositions" });
        try self.L.rawcheckstack(2);
        try self.L.createtable(0, 7);

        try self.L.Zsetfield("tag", "explicit");
        try setSpanLocation(self.L, node.location, "span");

        const cstNode = self.cst_node_map.find(@ptrCast(node)).?.second.*.as(.type_pack_explicit).?;

        const hasParentheses = cstNode.openParenthesesPosition.hasValue() and cstNode.closeParenthesesPosition.hasValue();
        if (hasParentheses) {
            try self.serializeToken(cstNode.openParenthesesPosition, "(", null);
            try self.L.rawsetfield(-2, "open_parens");
        }

        try self.serializePunctuated(node.typeList.types, cstNode.commaPositions.slice(), ",");
        try self.L.rawsetfield(-2, "types");

        if (node.typeList.tailType) |tailType| {
            try tailType.visit(self);
            try self.L.rawsetfield(-2, "tail_type");
        }

        if (hasParentheses) {
            try self.serializeToken(cstNode.closeParenthesesPosition, ")", null);
            try self.L.rawsetfield(-2, "close_parens");
        }

        return false;
    }
    fn serializeTypePackVariadic(self: *@This(), node: *Ast.TypePackVariadic, forVarArg: bool) !void {
        comptime Used(Ast.TypePackVariadic, &.{ "location", "variadicType" });
        try self.L.rawcheckstack(2);
        try self.L.createtable(0, 5);

        try self.L.Zsetfield("tag", "variadic");
        try setSpanLocation(self.L, node.location, "span");

        if (!forVarArg) {
            try self.serializeToken(node.location.begin, "...", null);
            try self.L.rawsetfield(-2, "ellipsis");
        }

        try node.variadicType.visit(self);
        try self.L.rawsetfield(-2, "type");
    }
    pub fn visitTypePackVariadic(self: *@This(), node: *Ast.TypePackVariadic) !bool {
        try self.serializeTypePackVariadic(node, false);
        return false;
    }
    pub fn visitTypePackGeneric(self: *@This(), node: *Ast.TypePackGeneric) !bool {
        comptime Used(Ast.TypePackGeneric, &.{ "location", "genericName" });
        comptime Used(Cst.TypePackGeneric, &.{"ellipsisPosition"});
        try self.L.rawcheckstack(2 + 4);
        try self.L.createtable(0, 4);

        try self.L.Zsetfield("tag", "generic");
        try setSpanLocation(self.L, node.location, "span");

        try self.serializeToken(node.location.begin, std.mem.span(node.genericName.value), null);
        try self.L.rawsetfield(-2, "name");

        const cstNode = self.cst_node_map.find(@ptrCast(node)).?.second.*.as(.type_pack_generic).?;
        try self.serializeToken(cstNode.ellipsisPosition, "...", null);
        try self.L.rawsetfield(-2, "ellipsis");
        return false;
    }
    pub fn visitTypeGroup(self: *@This(), node: *Ast.TypeGroup) !bool {
        comptime Used(Ast.TypeGroup, &.{ "location", "type" });
        try self.L.rawcheckstack(2);
        try self.L.createtable(0, 6);

        try self.L.Zsetfield("tag", "group");
        try setSpanLocation(self.L, node.location, "span");

        try self.serializeToken(node.location.begin, "(", null);
        try self.L.rawsetfield(-2, "open_parens");

        try node.type.visit(self);
        try self.L.rawsetfield(-2, "type");

        try self.serializeToken(.{
            .line = node.location.end.line,
            .column = node.location.end.column - 1,
        }, ")", null);
        try self.L.rawsetfield(-2, "close_parens");
        return false;
    }
    pub fn visitGenericType(self: *@This(), node: *Ast.GenericType) !bool {
        comptime Used(Ast.GenericType, &.{ "location", "name", "defaultValue" });
        comptime Used(Cst.GenericType, &.{"defaultEqualsPosition"});
        try self.L.rawcheckstack(2);
        try self.L.createtable(0, 6);

        try self.L.Zsetfield("tag", "generic");
        try setSpanLocation(self.L, node.location, "span");

        const cstNode = self.cst_node_map.find(@ptrCast(node)).?.second.*.as(.generic_type).?;

        try self.serializeToken(node.location.begin, std.mem.span(node.name.value), null);
        try self.L.rawsetfield(-2, "name");

        if (node.defaultValue) |defaultValue| {
            try self.serializeToken(cstNode.defaultEqualsPosition, "=", null);
            try self.L.rawsetfield(-2, "equals");

            try defaultValue.visit(self);
            try self.L.rawsetfield(-2, "default");
        }
        return false;
    }
    pub fn visitGenericTypePack(self: *@This(), node: *Ast.GenericTypePack) !bool {
        comptime Used(Ast.GenericTypePack, &.{ "location", "name", "defaultValue" });
        comptime Used(Cst.GenericTypePack, &.{ "ellipsisPosition", "defaultEqualsPosition" });
        try self.L.rawcheckstack(2);
        try self.L.createtable(0, 5);

        try self.L.Zsetfield("tag", "generic");
        try setSpanLocation(self.L, node.location, "span");

        const cstNode = self.cst_node_map.find(@ptrCast(node)).?.second.*.as(.generic_type_pack).?;
        try self.serializeToken(node.location.begin, std.mem.span(node.name.value), null);
        try self.L.rawsetfield(-2, "name");

        try self.serializeToken(cstNode.ellipsisPosition, "...", null);
        try self.L.rawsetfield(-2, "ellipsis");

        if (node.defaultValue) |defaultValue| {
            try self.serializeToken(cstNode.defaultEqualsPosition, "=", null);
            try self.L.rawsetfield(-2, "equals");

            try defaultValue.visit(self);
            try self.L.rawsetfield(-2, "default");
        }
        return false;
    }
};

pub fn lua_parse(L: *VM.lua.State) !i32 {
    const allocator = Scheduler.fromState(L).allocator();
    const source = try L.Zcheckvalue([]const u8, 1, null);

    var lallocator = try luau.Ast.Allocator.init();
    defer lallocator.deinit();

    var astNameTable = try luau.Ast.Lexer.AstNameTable.init(&lallocator);
    defer astNameTable.deinit();

    const parseResult = luau.Ast.Parser.parse(source, &astNameTable, &lallocator, .{
        .captureComments = true,
        .allowDeclarationSyntax = false,
        .storeCstData = true, // doesn't do anything with AstJsonEncoder
    });
    defer parseResult.deinit();

    if (!parseResult.errors.empty()) {
        try L.createtable(0, 6);
        {
            try L.createtable(@truncate(parseResult.errors.size()), 0);
            var iter = parseResult.errors.iterator();
            var count: i32 = 1;
            while (iter.next()) |err| : (count += 1) {
                try L.createtable(0, 3);
                try L.Zsetfield("message", err.value.message.slice());
                try AstSerializer.setSpanLocation(L, err.value.location, "span");
                try L.rawseti(-2, count);
            }
        }
        try L.rawsetfield(-2, "errors");

        try L.createtable(0, 0);
        try L.rawsetfield(-2, "root");

        L.pushnumber(0);
        try L.rawsetfield(-2, "lines");

        try L.createtable(0, 0);
        try L.rawsetfield(-2, "line_offsets");

        try L.createtable(0, 0);
        try L.rawsetfield(-2, "hotcomments");

        try L.Zpushvalue(.{
            .text = "",
            .tag = "eof",
            .position = @Vector(3, f32){ 0, 0, 0 },
            .trailing_trivia = .{},
            .leading_trivia = .{},
        });
        try L.rawsetfield(-2, "eof");

        return 1;
    }

    const line_offsets = try computeLineOffsets(allocator, source);
    defer allocator.free(line_offsets);

    try L.createtable(0, 0);
    try L.createtable(0, 4);
    var serializer: AstSerializer = .{
        .L = L,
        .allocator = allocator,
        .cst_node_map = &parseResult.cstNodeMap,
        .source = source,
        .local_table_index = L.absindex(-2),
        .comment_locations = parseResult.commentLocations.begin[0..parseResult.commentLocations.size()],
        .line_offsets = line_offsets,
    };
    try parseResult.root.visit(&serializer);

    try L.rawsetfield(-2, "root");

    try serializer.serializeToken(parseResult.root.location.end, "", null);
    if (serializer.last_token_ref) |ref|
        L.unref(ref);
    try L.Zsetfield("tag", "eof");
    try L.rawsetfield(-2, "eof");

    try L.Zsetfield("lines", @as(f64, @floatFromInt(parseResult.lines)));
    try L.createtable(@intCast(line_offsets.len), 0);
    for (line_offsets, 0..) |offset, i| {
        L.pushunsigned(offset);
        try L.rawseti(-2, @intCast(i + 1));
    }
    try L.rawsetfield(-2, "line_offsets");
    {
        try L.createtable(@truncate(parseResult.hotcomments.size()), 0);
        var iter = parseResult.hotcomments.iterator();
        var count: i32 = 1;
        while (iter.next()) |hc| : (count += 1) {
            try L.createtable(0, 4);
            try L.Zsetfield("header", hc.header);
            try L.Zsetfield("content", hc.content.slice());
            try AstSerializer.setSpanLocation(L, hc.location, "span");
            try L.rawseti(-2, count);
        }
    }
    try L.rawsetfield(-2, "hotcomments");

    return 1;
}

pub fn lua_parseExpr(L: *VM.lua.State) !i32 {
    const allocator = Scheduler.fromState(L).allocator();
    const source = try L.Zcheckvalue([]const u8, 1, null);

    var lallocator = try luau.Ast.Allocator.init();
    defer lallocator.deinit();

    var astNameTable = try luau.Ast.Lexer.AstNameTable.init(&lallocator);
    defer astNameTable.deinit();

    const parseResult = luau.Ast.Parser.parseExpr(source, &astNameTable, &lallocator, .{
        .captureComments = true,
        .allowDeclarationSyntax = false,
        .storeCstData = true,
    });
    defer parseResult.deinit();

    if (!parseResult.errors.empty()) {
        try L.createtable(0, 6);
        {
            try L.createtable(@truncate(parseResult.errors.size()), 0);
            var iter = parseResult.errors.iterator();
            var count: i32 = 1;
            while (iter.next()) |err| : (count += 1) {
                try L.createtable(0, 3);
                try L.Zsetfield("message", err.value.message.slice());
                try AstSerializer.setSpanLocation(L, err.value.location, "span");
                try L.rawseti(-2, count);
            }
        }
        try L.rawsetfield(-2, "errors");

        try L.createtable(0, 0);
        try L.rawsetfield(-2, "root");

        L.pushnumber(0);
        try L.rawsetfield(-2, "lines");

        try L.createtable(0, 0);
        try L.rawsetfield(-2, "line_offsets");

        try L.createtable(0, 0);
        try L.rawsetfield(-2, "hotcomments");

        try L.Zpushvalue(.{
            .text = "",
            .tag = "eof",
            .position = @Vector(3, f32){ 0, 0, 0 },
            .trailing_trivia = .{},
            .leading_trivia = .{},
        });
        try L.rawsetfield(-2, "eof");

        return 1;
    }

    const line_offsets = try computeLineOffsets(allocator, source);
    defer allocator.free(line_offsets);

    try L.createtable(0, 0);
    var serializer: AstSerializer = .{
        .L = L,
        .allocator = allocator,
        .cst_node_map = &parseResult.cstNodeMap,
        .source = source,
        .local_table_index = L.absindex(-1),
        .comment_locations = parseResult.commentLocations.begin[0..parseResult.commentLocations.size()],
        .line_offsets = line_offsets,
    };
    try parseResult.expr.visit(&serializer);
    if (serializer.last_token_ref) |ref|
        L.unref(ref);
    return 1;
}
