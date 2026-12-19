const std = @import("std");
const luau = @import("luau");
const builtin = @import("builtin");

const Zune = @import("zune");

const Scheduler = Zune.Runtime.Scheduler;

const VM = luau.VM;

var active = std.atomic.Value(bool).init(false);

var ticks = std.atomic.Value(u64).init(0);
var currentTicks: u64 = 0;

var samples: u64 = 0;
var frequency: u64 = 10000;

var gcstats: [16]u64 = @splat(0);

var callbacks: ?*VM.lua.Callbacks = null;
var budget_gate: *const std.atomic.Value(u32) = undefined;

var STACK: std.ArrayList(u8) = .empty;
var DATA: std.hash_map.StringHashMapUnmanaged(u64) = .empty;

var thread: ?std.Thread = null;

// This code is based on https://github.com/luau-lang/luau/blob/946a097e93fda5df23c9afaf29b101e168a03bd5/CLI/Profiler.cpp
fn interrupt(lua_state: *VM.lua.State, gc: c_int) !void {
    const L: *VM.lua.State = lua_state;

    const currTicks = ticks.load(.acquire);
    const elapsedTicks = currTicks - currentTicks;

    const allocator = Zune.DEFAULT_ALLOCATOR;

    if (elapsedTicks > 0) {
        STACK.clearRetainingCapacity();

        if (gc > 0)
            try STACK.appendSlice(allocator, "GC,GC,");

        var level: i32 = 0;
        var ar: VM.lua.Debug = .{ .ssbuf = undefined };
        while (L.getinfo(level, "sn", &ar)) : (level += 1) {
            if (STACK.items.len > 0)
                try STACK.append(allocator, ';');

            try STACK.appendSlice(allocator, ar.short_src.?);
            try STACK.append(allocator, ',');

            if (ar.name) |name|
                try STACK.appendSlice(allocator, name);

            try STACK.append(allocator, ',');

            if (ar.linedefined) |linedefined| {
                var buf: [48]u8 = undefined;
                const slice = std.fmt.bufPrint(&buf, "{d}", .{linedefined}) catch unreachable;
                try STACK.appendSlice(allocator, slice);
            }
        }

        if (STACK.items.len > 0) {
            if (!DATA.contains(STACK.items))
                try DATA.put(allocator, try allocator.dupe(u8, STACK.items), elapsedTicks)
            else {
                const entry = DATA.getEntry(STACK.items) orelse std.debug.panic("[Profiler] entry key not found", .{});
                entry.value_ptr.* += elapsedTicks;
            }
        }

        if (gc > 0)
            gcstats[@intCast(gc)] += elapsedTicks;
    }

    currentTicks = currTicks;
}

fn lua_interrupt(lua_state: ?*VM.lua.State, gc: c_int) callconv(.c) void {
    const L: *VM.lua.State = @ptrCast(lua_state.?);
    interrupt(L, gc) catch |err| std.debug.panic("{}", .{err});
    if (budget_gate.load(.acquire) != 0) {
        Scheduler.Policy.checkLimit(L);
        if (callbacks) |cb|
            @atomicStore(@TypeOf(cb.interrupt), &cb.interrupt, Scheduler.Policy.interruptCallback, .release);
        return;
    }
    if (callbacks) |cb|
        _ = @cmpxchgStrong(@TypeOf(cb.interrupt), &cb.interrupt, lua_interrupt, null, .acq_rel, .acquire);
}

fn takeSample(L: *VM.lua.State, gc: c_int) void {
    interrupt(L, gc) catch |err| std.debug.panic("{}", .{err});
}

fn loop() void {
    const interval = 1.0 / @as(f64, @floatFromInt(frequency));
    var last = VM.lperf.clock();
    while (active.load(.acquire)) {
        const now = VM.lperf.clock();
        const elapsed = now - last;
        if (elapsed >= interval) {
            const lticks: u64 = @intFromFloat(elapsed * 1e6);

            _ = ticks.fetchAdd(lticks, .acq_rel);
            samples += 1;
            if (budget_gate.load(.acquire) != 0) {
                Scheduler.Policy.sample_due.store(true, .release);
                if (callbacks) |cb|
                    _ = @cmpxchgStrong(@TypeOf(cb.interrupt), &cb.interrupt, null, Scheduler.Policy.interruptCallback, .acq_rel, .acquire);
            } else if (callbacks) |cb| {
                _ = @cmpxchgStrong(@TypeOf(cb.interrupt), &cb.interrupt, null, lua_interrupt, .acq_rel, .acquire);
            }

            last += @as(f64, @floatFromInt(lticks)) * 1e-6;
        } else {
            std.Thread.yield() catch |err| std.debug.print("[Profiler] Failed to yield thread: {}", .{err});
        }
    }
}

pub fn start(L: *VM.lua.State, freq: u64) !void {
    if (comptime builtin.single_threaded)
        return error.UnsupportedPlatform;
    const allocator = Scheduler.fromState(L).allocator();

    frequency = if (freq == 0) 10000 else freq;
    callbacks = L.callbacks();
    budget_gate = &Scheduler.fromState(L).policy.running_count;
    Scheduler.Policy.sample_fn = takeSample;
    active.store(true, .release);

    thread = try std.Thread.spawn(.{ .allocator = allocator }, loop, .{});
}

pub fn end() void {
    active.store(false, .release);
    if (thread) |t|
        t.join();
    Scheduler.Policy.sample_fn = null;
    STACK.deinit(Zune.DEFAULT_ALLOCATOR);
}

pub fn dump(path: []const u8) void {
    const data_size = DATA.count();
    var total: u64 = 0;
    {
        const file = std.Io.Dir.cwd().createFile(Zune.io(), path, .{}) catch |err| std.debug.panic("[Profiler] Failed to create file: {}", .{err});
        defer file.close(Zune.io());

        var buffer: [1024]u8 = undefined;
        var file_writer = file.writer(Zune.io(), &buffer);

        const writer = &file_writer.interface;

        var data_iter = DATA.iterator();
        while (data_iter.next()) |entry| {
            writer.print("{d} {s}\n", .{ entry.value_ptr.*, entry.key_ptr.* }) catch |err| std.debug.panic("[Profiler] Failed to write into file: {}", .{err});
            total += entry.value_ptr.*;
            Zune.DEFAULT_ALLOCATOR.free(entry.key_ptr.*);
        }
        writer.flush() catch |err| std.debug.panic("[Profiler] Failed to flush file: {}", .{err});
        DATA.deinit(Zune.DEFAULT_ALLOCATOR);
    }
    std.debug.print("[Profiler] dump written to {s} (total runtime {d:.3} seconds, {d} samples, {d} stacks)\n", .{
        path,
        @as(f64, @floatFromInt(total)) / 1e6,
        samples,
        data_size,
    });
}
