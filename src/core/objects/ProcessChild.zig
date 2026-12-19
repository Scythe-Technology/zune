const std = @import("std");
const zio = @import("zio");
const luau = @import("luau");
const builtin = @import("builtin");

const Zune = @import("zune");

const Scheduler = Zune.Runtime.Scheduler;
const Scripting = Zune.Runtime.Scripting;

const File = Zune.objects.File;

const VM = luau.VM;

const Child = @This();

pub const OBJECT_TAG = Zune.Tags.get("PROCESS_CHILD").?;
pub fn PlatformSupported() ?Zune.PlatformSupportKind {
    return if (std.process.can_spawn) .Full else null;
}

child: std.process.Child,
status: union(enum) {
    none,
    exited: zio.ev.ProcessWait.ExitStatus,
    error_code: u8,
} = .none,
staged: Scheduler.Async.Staged = .{},
ref: Scripting.CountedReference = .{},
waiters: std.ArrayList(Scheduler.ThreadRef) = .empty,

stdin_file: Scripting.ValueReference(*VM.lstate.GCObject) = .empty,
stdout_file: Scripting.ValueReference(*VM.lstate.GCObject) = .empty,
stderr_file: Scripting.ValueReference(*VM.lstate.GCObject) = .empty,

fn windows_closeHandles(self: *Child) void {
    if (comptime builtin.os.tag != .windows)
        return;
    if (self.child.id) |handle| {
        std.os.windows.CloseHandle(handle);
        self.child.id = null;
        std.os.windows.CloseHandle(self.child.thread_handle);
        self.child.thread_handle = undefined;
    }
}

pub fn lua_direct_stdin(self: *Child, res: *VM.lobject.TValue) void {
    if (!self.stdin_file.valid())
        return res.setnilvalue();
    res.value.gc = self.stdin_file.value;
    res.settype(.Userdata);
}

pub fn lua_direct_stdout(self: *Child, res: *VM.lobject.TValue) void {
    if (!self.stdout_file.valid())
        return res.setnilvalue();
    res.value.gc = self.stdout_file.value;
    res.settype(.Userdata);
}

pub fn lua_direct_stderr(self: *Child, res: *VM.lobject.TValue) void {
    if (!self.stderr_file.valid())
        return res.setnilvalue();
    res.value.gc = self.stderr_file.value;
    res.settype(.Userdata);
}

pub fn lua_direct_pid(self: *Child, res: *VM.lobject.TValue) void {
    res.setnvalue(@floatFromInt(switch (comptime builtin.os.tag) {
        .windows => if (self.child.id) |handle| blk: {
            const WinApi = struct {
                extern "kernel32" fn GetProcessId(Process: std.os.windows.HANDLE) callconv(.winapi) std.os.windows.DWORD;
            };
            break :blk WinApi.GetProcessId(handle);
        } else 0,
        .wasi => 0,
        else => self.child.id orelse 0,
    }));
}

pub fn pushStatus(self: *Child, L: *VM.lua.State) !void {
    switch (self.status) {
        .none => unreachable,
        .exited => |res| if (res.signal) |sig|
            try L.Zpushvalue(.{
                .code = sig,
                .ok = false,
                .kind = "signal",
            })
        else
            try L.Zpushvalue(.{
                .code = res.code,
                .ok = res.code == 0,
                .kind = "exited",
            }),
        .error_code => |err| try L.Zpushvalue(.{
            .code = err,
            .ok = false,
            .kind = "error",
        }),
    }
}

fn asyncCallback(loop: *zio.ev.Loop, completion: *zio.ev.Completion) void {
    const async: *Scheduler.Async = Scheduler.Async.fromCompletion(completion);
    const scheduler: *Scheduler = @alignCast(@fieldParentPtr("loop", loop));
    defer async.deinit(scheduler);

    const L = async.ref.value;

    const proc: *Child = @ptrCast(@alignCast(completion.userdata));

    proc.ref.deref(L);
    proc.staged.remove(async);

    switch (async.op) {
        .process_wait => |*e| {
            if (proc.status == .none) jmp: {
                proc.status = .{
                    .exited = e.op.getResult() catch |err| {
                        proc.status = switch (err) {
                            error.Canceled => .{ .error_code = 0 },
                            error.ProcessNotFound => .{ .error_code = 1 },
                            error.SystemResources => .{ .error_code = 2 },
                            error.Unexpected => .{ .error_code = 3 },
                        };
                        break :jmp;
                    },
                };
            }
            proc.windows_closeHandles();

            if (L.status() == .Yield) {
                proc.pushStatus(L) catch |err| std.debug.panic("{}", .{err});
                _ = Scheduler.resumeState(L, null, 1) catch {};
            }

            var waiters = proc.waiters;
            proc.waiters = .empty;
            defer waiters.deinit(scheduler.allocator());
            for (waiters.items) |*waiter| {
                defer waiter.deref();
                if (waiter.value.status() != .Yield)
                    continue;
                proc.pushStatus(waiter.value) catch |err| std.debug.panic("{}", .{err});
                _ = Scheduler.resumeState(waiter.value, null, 1) catch {};
            }
        },
        else => unreachable,
    }
}

fn startAsync(self: *Child, async: *Scheduler.Async, L: *VM.lua.State, scheduler: *Scheduler) void {
    self.ref.ref(L, 1);

    const common: *Scheduler.Async.Operation.Common = @ptrCast(@alignCast(&async.op));

    common.op.c.userdata = @ptrCast(@alignCast(self));
    common.op.c.callback = asyncCallback;

    self.staged.append(async);
    scheduler.loop.add(&common.op.c);
}

fn waitSync(self: *Child) void {
    var proc = self.child;
    proc.stdin = null;
    proc.stdout = null;
    proc.stderr = null;
    const term = proc.wait(Zune.io()) catch {
        if (self.status == .none)
            self.status = .{ .error_code = 3 };
        return;
    };
    if (comptime builtin.os.tag == .windows) {
        self.child.id = proc.id;
        self.child.thread_handle = proc.thread_handle;
    }
    if (self.status == .none) {
        self.status = switch (term) {
            .exited => |code| .{ .exited = .{ .code = code } },
            .signal => |sig| .{ .exited = .{ .code = 0, .signal = @intCast(@backingInt(sig)) } },
            .stopped, .unknown => .{ .error_code = 3 },
        };
    }
}

fn waitAsync(self: *Child, L: *VM.lua.State, scheduler: *Scheduler) !i32 {
    if (self.staged.list.first != null) {
        try self.waiters.append(scheduler.allocator(), .init(L));
        return L.yield(0) catch unreachable;
    }

    const async = try scheduler.createAsync();
    async.* = .{
        .ref = .init(L),
        .op = .{
            .process_wait = .{
                .op = .init(self.child.id orelse unreachable),
            },
        },
    };
    self.startAsync(async, L, scheduler);
    return L.yield(0) catch unreachable;
}

const Signal = enum {
    TERM,
    KILL,
    INT,
    HUP,
    QUIT,
    USR1,
    USR2,
};

const SignalMap = std.StaticStringMap(Signal).initComptime(.{
    .{ "TERM", .TERM },
    .{ "KILL", .KILL },
    .{ "INT", .INT },
    .{ "HUP", .HUP },
    .{ "QUIT", .QUIT },
    .{ "USR1", .USR1 },
    .{ "USR2", .USR2 },
});

pub fn lua_kill(self: *Child, L: *VM.lua.State) !i32 {
    const signal_name = try L.Zcheckvalue(?[:0]const u8, 2, null);
    const signal: Signal = if (signal_name) |name|
        SignalMap.get(name) orelse return L.Zerrorf("unknown signal: {s}", .{name})
    else
        .TERM;

    if (self.status != .none) {
        try self.pushStatus(L);
        return 1;
    }

    const handle = self.child.id orelse unreachable;

    const sig_num: u32 = switch (comptime builtin.os.tag) {
        .windows => blk: {
            switch (std.os.windows.ntdll.NtTerminateProcess(handle, @fromBackingInt(1))) {
                .SUCCESS => self.status = .{ .exited = .{ .code = 0, .signal = 1 } },
                .ACCESS_DENIED => return error.AlreadyTerminated,
                else => return error.Unexpected,
            }
            break :blk 1;
        },
        else => blk: {
            const posix_sig: std.posix.SIG = switch (signal) {
                .TERM => std.posix.SIG.TERM,
                .KILL => std.posix.SIG.KILL,
                .INT => std.posix.SIG.INT,
                .HUP => std.posix.SIG.HUP,
                .QUIT => std.posix.SIG.QUIT,
                .USR1 => std.posix.SIG.USR1,
                .USR2 => std.posix.SIG.USR2,
            };
            try std.posix.kill(handle, posix_sig);
            break :blk @intCast(@backingInt(posix_sig));
        },
    };

    if (!L.isyieldable()) {
        // [SYNC]
        if (self.staged.list.first == null)
            self.waitSync();
        if (self.status != .none)
            try self.pushStatus(L)
        else
            try L.Zpushvalue(.{
                .code = sig_num,
                .ok = false,
                .kind = "signal",
            });
        return 1;
    }

    // [ASYNC]
    return self.waitAsync(L, Scheduler.fromState(L));
}

pub fn lua_wait(self: *Child, L: *VM.lua.State) !i32 {
    if (self.status != .none) {
        try self.pushStatus(L);
        return 1;
    }

    if (!L.isyieldable()) {
        if (self.staged.list.first != null)
            return L.Zyielderror();
        // [SYNC]
        self.waitSync();
        try self.pushStatus(L);
        return 1;
    }

    // [ASYNC]
    return self.waitAsync(L, Scheduler.fromState(L));
}

pub fn __dtor(L: *VM.lua.State, self: *Child) void {
    for (self.waiters.items) |*waiter|
        waiter.deref();
    self.waiters.deinit(Scheduler.fromState(L).allocator());
    self.stdin_file.deref(L);
    self.stdout_file.deref(L);
    self.stderr_file.deref(L);
    self.windows_closeHandles();
}

pub fn create(L: *VM.lua.State, child: std.process.Child) !void {
    var stdin: ?*File = null;
    var stdout: ?*File = null;
    var stderr: ?*File = null;

    var stdin_file: Scripting.ValueReference(*VM.lstate.GCObject) = .empty;
    errdefer stdin_file.deref(L);
    var stdout_file: Scripting.ValueReference(*VM.lstate.GCObject) = .empty;
    errdefer stdout_file.deref(L);
    var stderr_file: Scripting.ValueReference(*VM.lstate.GCObject) = .empty;
    errdefer stderr_file.deref(L);

    if (child.stdin) |file| {
        stdin = try File.create(L, file, .Pipe, .{ .write = true, .owned = false });
        stdin_file = .init(L, -1, VM.lapi.index2addr(L, -1).gcvalue());
        L.pop(1);
    }
    if (child.stdout) |file| {
        stdout = try File.create(L, file, .Pipe, .{ .read = true, .owned = false });
        stdout_file = .init(L, -1, VM.lapi.index2addr(L, -1).gcvalue());
        L.pop(1);
    }
    if (child.stderr) |file| {
        stderr = try File.create(L, file, .Pipe, .{ .read = true, .owned = false });
        stderr_file = .init(L, -1, VM.lapi.index2addr(L, -1).gcvalue());
        L.pop(1);
    }

    const self = try L.newuserdatataggedwithmetatable(Child, OBJECT_TAG);

    if (stdin) |f| f.mode.owned = true;
    if (stdout) |f| f.mode.owned = true;
    if (stderr) |f| f.mode.owned = true;

    self.* = .{
        .child = child,
        .stdin_file = stdin_file,
        .stdout_file = stdout_file,
        .stderr_file = stderr_file,
    };
}
