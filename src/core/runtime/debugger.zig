const std = @import("std");
const luau = @import("luau");

const Zune = @import("zune");

const Ipc = Zune.Runtime.Ipc;
const Scheduler = Zune.Runtime.Scheduler;
const Debug = Scheduler.Debug;
const Tracking = Zune.Runtime.Tracking;
const ModuleMemory = Zune.Runtime.ModuleMemory;

const VM = luau.VM;

pub const PlatformSupported = Ipc.PlatformSupported;

const BreakKind = enum(u8) {
    none = 0,
    breakpoint = 1,
    step = 2,
    handled_exception = 3,
    unhandled_exception = 4,
    pause = 5,
};

const LuaBreakpoint = struct {
    line: i32,
    active: bool = true,
};

const MAX_INLINE_STRING: usize = 4096;

var BREAKPOINTS = std.hash_map.StringHashMap(std.ArrayList(LuaBreakpoint)).init(Zune.DEFAULT_ALLOCATOR);
var BREAKPOINT_MUTEX: std.Io.Mutex = .init;
var BREAKPOINT_GENERATION = std.atomic.Value(u32).init(0);
var DEBUG_ACTIVE = std.atomic.Value(bool).init(false);
var HANDLED_EXCEPTIONS = std.atomic.Value(bool).init(false);
var UNHANDLED_EXCEPTIONS = std.atomic.Value(bool).init(true);
var RUN_IPC_SESSION: ?*Ipc.Session = null;
var ACTIVE_CONTROLLER: ?*Controller = null;

pub fn deinit() void {
    var iter = BREAKPOINTS.iterator();
    while (iter.next()) |entry| {
        entry.value_ptr.deinit(BREAKPOINTS.allocator);
        BREAKPOINTS.allocator.free(entry.key_ptr.*);
    }
    BREAKPOINTS.deinit();
}

pub const IpcConfig = struct {
    mode: Ipc.Mode,
    port: u16,
    listen: bool = false,
    module_memory: bool = false,
};

pub fn notifyModuleLoaded(path: []const u8) void {
    const session = RUN_IPC_SESSION orelse if (ACTIVE_CONTROLLER) |controller| controller.session else return;
    session.send(.module_loaded, 0, path);
}

pub const Connection = struct {
    session: Ipc.Session = undefined,
    mode: Ipc.Mode = .run,
    module_memory: bool = false,
    allocator: std.mem.Allocator,
    controller: Controller = undefined,
    attached: bool = false,
    run_scheduler: ?*Scheduler = null,
    run_notified: std.atomic.Value(bool) = .init(false),
    run_sync: Scheduler.Synchronization.Context = .{
        .complete = runSyncComplete,
    },

    pub fn open(allocator: std.mem.Allocator, config: IpcConfig, optimization_set: bool) !*Connection {
        if (comptime Ipc.PlatformSupported() == null)
            Zune.quitMsg("<red>error<clear>: platform not supported\n", .{});

        const self = try allocator.create(Connection);
        errdefer allocator.destroy(self);
        self.* = .{
            .mode = config.mode,
            .module_memory = config.module_memory,
            .allocator = allocator,
        };

        Tracking.track_modules.store(true, .release);
        errdefer {
            DEBUG_ACTIVE.store(false, .release);
            Tracking.track_modules.store(false, .release);
            Tracking.deinit(allocator);
            deinit();
        }

        if (config.listen) {
            try self.session.initListen(allocator, config.port);
        } else {
            try self.session.init(allocator, config.port, config.mode);
            errdefer self.session.deinit();
            self.session.sendHello();
        }

        if (self.mode == .debug) {
            @branchHint(.cold);
            DEBUG_ACTIVE.store(true, .release);
            Zune.State.options.runtime.luau.debug_level = 2;
            if (!optimization_set)
                Zune.State.options.runtime.luau.optimization_level = 0;
            Zune.State.options.runtime.luau.default_ncg = false;
            Zune.State.options.runtime.luau.jit_enabled = false;
        }
        return self;
    }

    fn wakeRun(userdata: *anyopaque) void {
        const self: *Connection = @ptrCast(@alignCast(userdata));
        if (self.run_notified.cmpxchgStrong(false, true, .acq_rel, .acquire) != null)
            return;
        const scheduler = self.run_scheduler orelse return;
        scheduler.notifySynchronization(&self.run_sync);
    }

    fn runSyncComplete(sync: *Scheduler.Synchronization.Context, scheduler: *Scheduler) void {
        const self: *Connection = @fieldParentPtr("run_sync", sync);
        self.run_notified.store(false, .release);
        ipcRunSafePoint(scheduler, scheduler.global);
    }

    pub fn attach(self: *Connection, scheduler: *Scheduler, L: *VM.lua.State) void {
        if (self.mode == .debug) {
            @branchHint(.cold);
            self.controller.init(&self.session, self.allocator);
            ACTIVE_CONTROLLER = &self.controller;
            self.controller.attachMain(scheduler, L);
            self.session.setWake(@ptrCast(&self.controller), Controller.wake);
            self.attached = true;
        }
    }

    pub fn fail(self: *Connection, message: []const u8) void {
        self.session.sendError(0, .internal, message);
        self.session.sendExited(1);
    }

    pub fn start(self: *Connection, scheduler: *Scheduler, L: *VM.lua.State) !void {
        if (self.module_memory)
            try ModuleMemory.configure(L, true);

        if (self.mode == .run) {
            RUN_IPC_SESSION = &self.session;
            self.run_scheduler = scheduler;
            self.session.setWake(@ptrCast(self), wakeRun);
            scheduler.safe_point = ipcRunSafePoint;
            if (self.session.isListen()) {
                try self.session.startAccept();
            } else {
                self.session.sendStarted();
            }
            return;
        }

        try ipcWaitRun(&self.session, L, self.allocator);
        self.controller.publishEvents();
        self.session.sendStarted();
        scheduler.safe_point = ipcSafePoint;
    }

    pub fn finish(self: *Connection, result: anyerror!void) void {
        self.session.clearWake();
        self.run_scheduler = null;
        var execution_error: ?anyerror = null;
        result catch |err| {
            execution_error = err;
        };
        if (self.mode == .debug) {
            if (self.controller.getIpcError()) |err|
                execution_error = err;
            self.controller.publishEvents();
        }
        if (execution_error) |err|
            self.session.sendError(0, .internal, @errorName(err));
        self.session.sendExited(if (execution_error == null) 0 else 1);
        if (execution_error != null)
            std.process.exit(1);
    }

    pub fn close(self: *Connection) void {
        const allocator = self.allocator;
        self.session.clearWake();
        self.run_scheduler = null;
        DEBUG_ACTIVE.store(false, .release);
        ACTIVE_CONTROLLER = null;
        RUN_IPC_SESSION = null;
        if (self.attached)
            self.controller.deinit();
        deinit();
        self.session.deinit();
        Tracking.track_modules.store(false, .release);
        Tracking.deinit(allocator);
        ModuleMemory.reset();
        allocator.destroy(self);
    }
};

const Controller = struct {
    const QueuedEvent = struct {
        opcode: Ipc.Opcode,
        payload: []u8,
    };

    session: *Ipc.Session,
    allocator: std.mem.Allocator,
    main: Debug.Context = .{},
    mutex: std.Io.Mutex = .init,
    runtimes: std.DoublyLinkedList = .{},
    events: std.ArrayList(QueuedEvent) = .empty,
    main_scheduler: ?*Scheduler = null,
    ipc_error: ?anyerror = null,
    closing: bool = false,
    active_pauses: usize = 0,
    pauses_drained: std.Io.Event = .is_set,
    notified: std.atomic.Value(bool) = .init(false),
    next_pause_id: std.atomic.Value(u32) = .init(1),
    sync: Scheduler.Synchronization.Context = .{
        .complete = syncComplete,
    },
    hooks: Debug.Hooks = undefined,

    fn init(self: *Controller, session: *Ipc.Session, allocator: std.mem.Allocator) void {
        self.* = .{
            .session = session,
            .allocator = allocator,
        };
        self.hooks = .{
            .userdata = @ptrCast(self),
            .attach = attachRuntime,
            .release = releaseRuntime,
        };
        self.main = .{
            .hooks = &self.hooks,
            .allocator = allocator,
        };
    }

    fn attachMain(self: *Controller, scheduler: *Scheduler, L: *VM.lua.State) void {
        self.main_scheduler = scheduler;
        scheduler.debug = &self.main;
        attachRuntime(self, &self.main, L);
    }

    fn deinit(self: *Controller) void {
        const need_wait = blk: {
            self.mutex.lockUncancelable(Zune.io());
            defer self.mutex.unlock(Zune.io());
            self.closing = true;
            self.abortPausedLocked();
            break :blk self.active_pauses > 0;
        };
        if (need_wait)
            self.pauses_drained.waitUncancelable(Zune.io());

        // Ensure waking workers have exited pauseWorker's mutex critical section.
        self.mutex.lockUncancelable(Zune.io());
        defer self.mutex.unlock(Zune.io());
        for (self.events.items) |ev|
            self.allocator.free(ev.payload);
        self.events.deinit(self.allocator);
        var link = self.runtimes.first;
        while (nextRuntime(&link)) |context| {
            if (context.paused_payload) |payload| {
                context.allocator.free(payload);
                context.paused_payload = null;
            }
        }
    }

    fn setIpcError(self: *Controller, err: anyerror) void {
        self.mutex.lockUncancelable(Zune.io());
        defer self.mutex.unlock(Zune.io());
        if (self.ipc_error == null)
            self.ipc_error = err;
    }

    fn getIpcError(self: *Controller) ?anyerror {
        self.mutex.lockUncancelable(Zune.io());
        defer self.mutex.unlock(Zune.io());
        return self.ipc_error;
    }

    fn queueEventLocked(self: *Controller, opcode: Ipc.Opcode, payload: []const u8) !void {
        const copy = try self.allocator.dupe(u8, payload);
        errdefer self.allocator.free(copy);
        try self.events.append(self.allocator, .{
            .opcode = opcode,
            .payload = copy,
        });
    }

    fn queueEvent(self: *Controller, opcode: Ipc.Opcode, payload: []const u8) void {
        self.mutex.lockUncancelable(Zune.io());
        self.queueEventLocked(opcode, payload) catch |err| {
            if (self.ipc_error == null)
                self.ipc_error = err;
        };
        self.mutex.unlock(Zune.io());
        self.session.poke();
        self.notify();
    }

    fn attachRuntime(userdata: *anyopaque, context: *Debug.Context, L: *VM.lua.State) void {
        const self: *Controller = @ptrCast(@alignCast(userdata));
        context.hooks = &self.hooks;
        context.state.store(.running, .release);
        L.singlestep(true);
        const callbacks = L.callbacks();
        callbacks.*.debugbreak = debugbreak;
        callbacks.*.debugstep = debugstep;
        callbacks.*.debugprotectederror = debugprotectederror;

        const gen = BREAKPOINT_GENERATION.load(.acquire);
        syncBreakpoints(L);
        context.breakpoint_gen = gen;

        var buffer: [128]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        const kind = if (context.runtime_id == 0) "main" else "worker";
        if (context.parent_id) |parent_id| {
            writer.print("{{\"runtime_id\":{d},\"parent_id\":{d},\"kind\":\"{s}\"}}", .{ context.runtime_id, parent_id, kind }) catch unreachable;
        } else {
            writer.print("{{\"runtime_id\":{d},\"parent_id\":null,\"kind\":\"{s}\"}}", .{ context.runtime_id, kind }) catch unreachable;
        }

        self.mutex.lockUncancelable(Zune.io());
        self.runtimes.append(&context.node);
        self.queueEventLocked(.runtime_created, writer.buffered()) catch |err| {
            self.unlinkRuntime(context);
            if (self.ipc_error == null)
                self.ipc_error = err;
        };
        self.mutex.unlock(Zune.io());
        self.session.poke();
        self.notify();
    }

    fn unlinkRuntime(self: *Controller, context: *Debug.Context) void {
        const node = &context.node;
        if (self.runtimes.first != node and node.prev == null and node.next == null)
            return;
        self.runtimes.remove(node);
        node.prev = null;
        node.next = null;
    }

    fn releaseRuntime(userdata: *anyopaque, context: *Debug.Context) void {
        const self: *Controller = @ptrCast(@alignCast(userdata));
        context.state.store(.dead, .release);
        const wait_cmd = blk: {
            self.mutex.lockUncancelable(Zune.io());
            defer self.mutex.unlock(Zune.io());
            context.shutdown.store(true, .release);
            self.unlinkRuntime(context);
            if (context.command_inflight) {
                context.command = null;
                context.reply_ready.set(Zune.io());
            }
            if (context.runtime_id != 0) {
                var buffer: [64]u8 = undefined;
                var writer: std.Io.Writer = .fixed(&buffer);
                writer.print("{{\"runtime_id\":{d}}}", .{context.runtime_id}) catch unreachable;
                self.queueEventLocked(.runtime_exited, writer.buffered()) catch |err| {
                    if (self.ipc_error == null)
                        self.ipc_error = err;
                };
            }
            break :blk context.command_inflight;
        };
        if (wait_cmd)
            context.command_done.waitUncancelable(Zune.io());
        if (context.runtime_id != 0) {
            self.session.poke();
            self.notify();
        }
    }

    fn abortPausedLocked(self: *Controller) void {
        var link = self.runtimes.first;
        while (nextRuntime(&link)) |context| {
            context.shutdown.store(true, .release);
            if (context.state.load(.acquire) == .paused) {
                context.state.store(.running, .release);
                context.command_ready.set(Zune.io());
            }
            if (context.command_inflight) {
                context.command = null;
                context.reply_ready.set(Zune.io());
            }
        }
    }

    fn abortPaused(self: *Controller) void {
        self.mutex.lockUncancelable(Zune.io());
        defer self.mutex.unlock(Zune.io());
        self.abortPausedLocked();
    }

    fn notify(self: *Controller) void {
        if (self.notified.cmpxchgStrong(false, true, .acq_rel, .acquire) != null)
            return;
        const scheduler = self.main_scheduler orelse return;
        scheduler.notifySynchronization(&self.sync);
    }

    fn wake(userdata: *anyopaque) void {
        const self: *Controller = @ptrCast(@alignCast(userdata));
        self.notify();
    }

    fn syncComplete(sync: *Scheduler.Synchronization.Context, scheduler: *Scheduler) void {
        const self: *Controller = @fieldParentPtr("sync", sync);
        self.notified.store(false, .release);
        ipcSafePoint(scheduler, scheduler.global);
        if (self.getIpcError() != null)
            return;
        if (self.hasPendingEvents())
            self.notify();
    }

    fn hasPendingEvents(self: *Controller) bool {
        self.mutex.lockUncancelable(Zune.io());
        defer self.mutex.unlock(Zune.io());
        var link = self.runtimes.first;
        while (nextRuntime(&link)) |context| {
            if (context.state.load(.acquire) == .paused and !context.published)
                return true;
        }
        return self.events.items.len > 0;
    }

    fn runtimeByIdLocked(self: *Controller, runtime_id: u32) ?*Debug.Context {
        var link = self.runtimes.first;
        while (nextRuntime(&link)) |context| {
            if (context.runtime_id == runtime_id)
                return context;
        }
        return null;
    }

    fn publishEvents(self: *Controller) void {
        self.mutex.lockUncancelable(Zune.io());
        defer self.mutex.unlock(Zune.io());

        for (self.events.items) |ev| {
            self.session.send(ev.opcode, 0, ev.payload);
            self.allocator.free(ev.payload);
        }
        self.events.clearRetainingCapacity();

        var link = self.runtimes.first;
        while (nextRuntime(&link)) |context| {
            if (context.state.load(.acquire) != .paused or context.published)
                continue;
            if (context.paused_payload) |payload| {
                self.session.send(.paused, 0, payload);
                context.published = true;
            }
        }
    }
};

fn nextRuntime(link: *?*std.DoublyLinkedList.Node) ?*Debug.Context {
    const node = link.* orelse return null;
    link.* = node.next;
    return @fieldParentPtr("node", node);
}

fn controllerFor(L: *VM.lua.State) ?*Controller {
    const context = Scheduler.fromState(L).debug orelse return null;
    const hooks = context.hooks orelse return null;
    return @ptrCast(@alignCast(hooks.userdata));
}

fn requestOpcode(session: *Ipc.Session, frame: Ipc.Frame) ?Ipc.Opcode {
    if (frame.request_id == 0) {
        session.sendError(0, .invalid_payload, "request id must be nonzero");
        return null;
    }
    return std.enums.fromInt(Ipc.Opcode, frame.opcode) orelse {
        session.sendError(frame.request_id, .unknown_opcode, "unknown opcode");
        return null;
    };
}

fn ipcWaitRun(session: *Ipc.Session, L: *VM.lua.State, allocator: std.mem.Allocator) !void {
    while (true) {
        const frame = try session.read(allocator);
        defer frame.deinit(allocator);

        const request_id = frame.request_id;
        const opcode = requestOpcode(session, frame) orelse continue;
        switch (opcode) {
            .set_breakpoints => try handleSetBreakpoints(session, L, allocator, request_id, frame.payload),
            .set_exception_breakpoints => handleSetExceptionBreakpoints(session, request_id, frame.payload),
            .run => {
                if (frame.payload.len != 0) {
                    session.sendError(request_id, .invalid_payload, "run payload must be empty");
                    continue;
                }
                session.state.store(.running, .release);
                session.sendAck(request_id);
                return;
            },
            .modules => ipcSendModules(session, L, allocator, request_id, frame.payload),
            .memory_snapshot => ipcSendBaselineMemory(session, L, allocator, request_id, frame.payload),
            else => session.sendError(request_id, .invalid_state, "operation is unavailable before run"),
        }
    }
}

fn ipcSafePoint(scheduler: *Scheduler, L: *VM.lua.State) void {
    const controller = controllerFor(L) orelse return;
    const session = controller.session;
    controller.publishEvents();
    if (session.state.load(.acquire) != .running)
        return;

    const allocator = scheduler.allocator();
    while (true) {
        const frame = (session.tryRead(allocator) catch |err| {
            scheduler.safe_point = null;
            controller.setIpcError(err);
            controller.abortPaused();
            return;
        }) orelse return;
        defer frame.deinit(allocator);

        const opcode = requestOpcode(session, frame) orelse continue;
        switch (opcode) {
            .modules => ipcSendModules(session, L, allocator, frame.request_id, frame.payload),
            .memory_snapshot => {
                if (isBaselineMemory(frame.payload)) {
                    ipcSendBaselineMemory(session, L, allocator, frame.request_id, frame.payload);
                } else {
                    sendWorkerCommand(controller, frame.request_id, frame);
                }
            },
            .@"continue", .step, .step_over, .step_out, .step_instruction, .stack_trace, .variables, .exception, .set_value, .read_memory, .write_memory, .evaluate => {
                sendWorkerCommand(controller, frame.request_id, frame);
            },
            .pause => acceptPause(controller, frame),
            .set_breakpoints => handleSetBreakpoints(session, L, allocator, frame.request_id, frame.payload) catch |err| {
                controller.setIpcError(err);
            },
            .set_exception_breakpoints => handleSetExceptionBreakpoints(session, frame.request_id, frame.payload),
            else => session.sendError(frame.request_id, .invalid_state, "operation requires a debug pause"),
        }
        controller.publishEvents();
    }
}

fn ipcRunSafePoint(scheduler: *Scheduler, L: *VM.lua.State) void {
    const session = RUN_IPC_SESSION orelse return;
    if (session.state.load(.acquire) != .running)
        return;

    const allocator = scheduler.allocator();
    while (true) {
        const frame = (session.tryRead(allocator) catch {
            if (!session.isListen())
                scheduler.safe_point = null;
            return;
        }) orelse return;
        defer frame.deinit(allocator);

        const opcode = requestOpcode(session, frame) orelse continue;
        switch (opcode) {
            .modules => ipcSendModules(session, L, allocator, frame.request_id, frame.payload),
            .memory_snapshot => ipcSendBaselineMemory(session, L, allocator, frame.request_id, frame.payload),
            .pause => session.sendError(frame.request_id, .unsupported, "pause requires debug mode"),
            else => session.sendError(frame.request_id, .invalid_state, "operation requires debug mode"),
        }
    }
}

fn targetRuntimeId(payload: []const u8) ?u32 {
    if (payload.len < @sizeOf(u32))
        return null;
    return std.mem.readInt(u32, payload[0..4], .little);
}

fn promptMain(controller: *Controller, context: *Debug.Context, L: *VM.lua.State, kind: BreakKind, debug_info: ?*VM.lua.c.lua_Debug) !void {
    const session = controller.session;
    const allocator = Scheduler.fromState(L).allocator();
    context.pause_id.store(controller.next_pause_id.fetchAdd(1, .acq_rel), .release);
    context.state.store(.paused, .release);
    context.published = true;

    controller.publishEvents();
    var allocating: std.Io.Writer.Allocating = .init(allocator);
    defer allocating.deinit();
    try pausedJson(L, &allocating.writer, kind, debug_info);
    std.debug.assert(session.mode == .debug and session.state.load(.acquire) == .running);
    session.state.store(.paused, .release);
    session.send(.paused, 0, allocating.written());

    while (true) {
        const frame = (try session.readInterruptible(allocator)) orelse {
            controller.publishEvents();
            continue;
        };
        defer frame.deinit(allocator);
        const opcode = requestOpcode(session, frame) orelse continue;
        switch (opcode) {
            .@"continue", .step, .step_over, .step_out, .step_instruction, .stack_trace, .variables, .exception, .set_value, .read_memory, .write_memory, .evaluate => {
                if ((targetRuntimeId(frame.payload) orelse 0) != 0) {
                    sendWorkerCommand(controller, frame.request_id, frame);
                    controller.publishEvents();
                    continue;
                }
                const reply = runtimeCommand(controller, L, kind, debug_info, frame.opcode, frame.payload);
                if (reply == .continued)
                    session.state.store(.running, .release);
                sendCommandReply(session, context, context.pause_id.load(.acquire), frame.request_id, reply);
                if (reply == .continued)
                    return;
            },
            .modules => ipcSendModules(session, L, allocator, frame.request_id, frame.payload),
            .set_breakpoints => try handleSetBreakpoints(session, L, allocator, frame.request_id, frame.payload),
            .set_exception_breakpoints => handleSetExceptionBreakpoints(session, frame.request_id, frame.payload),
            .memory_snapshot => {
                if (isBaselineMemory(frame.payload)) {
                    ipcSendBaselineMemory(session, L, allocator, frame.request_id, frame.payload);
                } else if ((targetRuntimeId(frame.payload) orelse 0) != 0) {
                    sendWorkerCommand(controller, frame.request_id, frame);
                } else {
                    const reply = runtimeCommand(controller, L, kind, debug_info, frame.opcode, frame.payload);
                    sendCommandReply(session, context, context.pause_id.load(.acquire), frame.request_id, reply);
                }
            },
            .pause => acceptPause(controller, frame),
            else => session.sendError(frame.request_id, .invalid_state, "operation is unavailable while paused"),
        }
        controller.publishEvents();
    }
}

fn errorReply(code: Ipc.ErrorCode, message: []const u8) Debug.Reply {
    return .{ .@"error" = .{
        .code = @backingInt(code),
        .message = message,
    } };
}

fn commandErrorReply(err: anyerror) Debug.Reply {
    const code: Ipc.ErrorCode = switch (err) {
        error.InvalidPayload, error.InvalidCharacter, error.Overflow => .invalid_payload,
        else => .internal,
    };
    return errorReply(code, @errorName(err));
}

fn setResumeMode(context: *Debug.Context, L: *VM.lua.State, opcode: Ipc.Opcode, debug_info: ?*VM.lua.c.lua_Debug) void {
    const line: ?usize = if (debug_info) |ar|
        if (ar.currentline > 0) @intCast(ar.currentline) else null
    else
        null;
    switch (opcode) {
        .@"continue" => context.step = .Run,
        .step => {
            context.step = .Step;
            if (line) |l| context.line = l;
        },
        .step_over => {
            context.step = .Step;
            context.depth = L.stackdepth();
            if (line) |l| context.line = l;
        },
        .step_out => {
            context.step = .Step;
            const depth = L.stackdepth();
            if (depth > 0)
                context.depth = depth - 1;
        },
        .step_instruction => context.step = .Instruction,
        else => unreachable,
    }
}

fn runtimeCommand(
    controller: *Controller,
    L: *VM.lua.State,
    kind: BreakKind,
    debug_info: ?*VM.lua.c.lua_Debug,
    opcode_byte: u8,
    payload: []const u8,
) Debug.Reply {
    const opcode = std.enums.fromInt(Ipc.Opcode, opcode_byte) orelse return errorReply(.unknown_opcode, "unknown opcode");
    const context = Scheduler.fromState(L).debug.?;
    var target_decoder: Ipc.Decoder = .{ .data = payload };
    const target = Ipc.Target.decode(&target_decoder) catch return errorReply(.invalid_payload, "invalid runtime target");
    if (target.runtime_id != context.runtime_id)
        return errorReply(.invalid_state, "command targets a different runtime");
    if (target.pause_id != context.pause_id.load(.acquire))
        return errorReply(.invalid_state, "pause target is stale");
    const body = target_decoder.remaining();

    switch (opcode) {
        .@"continue", .step, .step_over, .step_out, .step_instruction => {
            if (body.len != 0)
                return errorReply(.invalid_payload, "resume payload has trailing data");
            setResumeMode(context, L, opcode, debug_info);
            context.state.store(.running, .release);
            return .continued;
        },
        .stack_trace, .variables, .exception => {
            const result = inspectionResult(L, context.allocator, opcode, body, kind) catch |err|
                return commandErrorReply(err);
            return .{ .result = result };
        },
        .set_value => {
            ipcSetValue(L, body) catch |err| return commandErrorReply(err);
            return .ack;
        },
        .read_memory => {
            const result = ipcReadMemory(L, context.allocator, body) catch |err|
                return commandErrorReply(err);
            return .{ .result = result };
        },
        .write_memory => {
            ipcWriteMemory(L, body) catch |err| return commandErrorReply(err);
            return .ack;
        },
        .evaluate => {
            const result = ipcEvaluate(L, context.allocator, body) catch |err|
                return commandErrorReply(err);
            return .{ .result = result };
        },
        .memory_snapshot => {
            if (body.len != 1)
                return errorReply(.invalid_payload, "invalid memory snapshot payload");
            const flags = Ipc.MemoryFlags.fromByte(body[0]) catch return errorReply(.invalid_payload, "invalid memory flags");
            if (!flags.detail)
                return errorReply(.invalid_payload, "targeted memory requires detail");
            var allocating: std.Io.Writer.Allocating = .init(context.allocator);
            errdefer allocating.deinit();
            writeMemorySnapshot(controller.session, L, &allocating.writer, flags) catch |err|
                return commandErrorReply(err);
            const result = allocating.toOwnedSlice() catch |err| return commandErrorReply(err);
            return .{ .result = result };
        },
        else => return errorReply(.invalid_state, "operation requires main runtime"),
    }
}

fn sendCommandReply(session: *Ipc.Session, context: *Debug.Context, pause_id: u32, request_id: u32, reply: Debug.Reply) void {
    switch (reply) {
        .ack => session.sendAck(request_id),
        .result => |payload| {
            defer context.allocator.free(payload);
            session.sendResult(request_id, payload);
        },
        .@"error" => |err| session.sendError(request_id, @fromBackingInt(@intCast(err.code)), err.message),
        .continued => {
            var buffer: [64]u8 = undefined;
            var writer: std.Io.Writer = .fixed(&buffer);
            writer.print("{{\"runtime_id\":{d},\"pause_id\":{d}}}", .{
                context.runtime_id,
                pause_id,
            }) catch unreachable;
            session.sendAck(request_id);
            session.send(.continued, 0, writer.buffered());
        },
    }
}

fn pauseWorker(controller: *Controller, context: *Debug.Context, L: *VM.lua.State, kind: BreakKind, debug_info: ?*VM.lua.c.lua_Debug) !void {
    context.pause_id.store(controller.next_pause_id.fetchAdd(1, .acq_rel), .release);
    var allocating: std.Io.Writer.Allocating = .init(context.allocator);
    defer allocating.deinit();
    try pausedJson(L, &allocating.writer, kind, debug_info);
    const payload = try allocating.toOwnedSlice();

    {
        controller.mutex.lockUncancelable(Zune.io());
        defer controller.mutex.unlock(Zune.io());
        if (controller.closing or context.shutdown.load(.acquire)) {
            context.allocator.free(payload);
            return;
        }
        context.paused_payload = payload;
        context.published = false;
        context.state.store(.paused, .release);
        controller.active_pauses += 1;
        controller.pauses_drained.reset();
    }
    controller.session.poke();
    controller.notify();

    defer {
        controller.mutex.lockUncancelable(Zune.io());
        if (context.paused_payload) |owned| {
            context.allocator.free(owned);
            context.paused_payload = null;
        }
        context.published = false;
        if (context.state.load(.acquire) == .paused)
            context.state.store(.running, .release);
        controller.active_pauses -= 1;
        if (controller.active_pauses == 0)
            controller.pauses_drained.set(Zune.io());
        controller.mutex.unlock(Zune.io());
    }

    while (true) {
        context.command_ready.waitUncancelable(Zune.io());
        const command = blk: {
            controller.mutex.lockUncancelable(Zune.io());
            defer controller.mutex.unlock(Zune.io());
            context.command_ready.reset();
            if (controller.closing or context.shutdown.load(.acquire))
                return;
            const cmd = context.command orelse break :blk null;
            context.command = null;
            break :blk cmd;
        } orelse continue;

        const reply = runtimeCommand(controller, L, kind, debug_info, command.opcode, command.payload);
        {
            controller.mutex.lockUncancelable(Zune.io());
            defer controller.mutex.unlock(Zune.io());
            context.reply = reply;
            context.reply_ready.set(Zune.io());
        }
        if (reply == .continued)
            return;
    }
}

fn sendWorkerCommand(controller: *Controller, request_id: u32, frame: Ipc.Frame) void {
    var decoder: Ipc.Decoder = .{ .data = frame.payload };
    const target = Ipc.Target.decode(&decoder) catch
        return controller.session.sendError(request_id, .invalid_payload, "invalid runtime target");

    var err_msg: ?[]const u8 = null;
    const context: *Debug.Context = blk: {
        controller.mutex.lockUncancelable(Zune.io());
        defer controller.mutex.unlock(Zune.io());
        const ctx = controller.runtimeByIdLocked(target.runtime_id) orelse {
            err_msg = "runtime is unavailable";
            break :blk null;
        };
        if (ctx.runtime_id == 0) {
            err_msg = "main runtime is not paused";
            break :blk null;
        }
        if (ctx.shutdown.load(.acquire) or ctx.state.load(.acquire) != .paused or target.pause_id != ctx.pause_id.load(.acquire)) {
            err_msg = "pause target is stale";
            break :blk null;
        }
        ctx.command_inflight = true;
        ctx.command_done.reset();
        ctx.reply_ready.reset();
        ctx.reply = null;
        ctx.command = .{
            .opcode = frame.opcode,
            .payload = frame.payload,
        };
        ctx.command_ready.set(Zune.io());
        break :blk ctx;
    } orelse return controller.session.sendError(request_id, .invalid_state, err_msg.?);

    defer {
        controller.mutex.lockUncancelable(Zune.io());
        context.command_inflight = false;
        context.command_done.set(Zune.io());
        controller.mutex.unlock(Zune.io());
    }

    context.reply_ready.waitUncancelable(Zune.io());

    const reply = blk: {
        controller.mutex.lockUncancelable(Zune.io());
        defer controller.mutex.unlock(Zune.io());
        const taken = context.reply;
        context.reply = null;
        break :blk taken;
    } orelse return controller.session.sendError(request_id, .invalid_state, "runtime is unavailable");

    sendCommandReply(controller.session, context, target.pause_id, request_id, reply);
}

fn enterPause(L: *VM.lua.State, kind: BreakKind, debug_info: ?*VM.lua.c.lua_Debug) void {
    const context = Scheduler.fromState(L).debug orelse return;
    if (context.state.load(.acquire) == .dead)
        return;
    const controller = controllerFor(L) orelse return;
    const result = if (context.runtime_id == 0)
        promptMain(controller, context, L, kind, debug_info)
    else
        pauseWorker(controller, context, L, kind, debug_info);
    result catch |err| {
        controller.setIpcError(err);
        controller.abortPaused();
        context.state.store(.dead, .release);
        L.curr_status = @backingInt(VM.lua.Status.Break);
    };
}

fn acceptPause(controller: *Controller, frame: Ipc.Frame) void {
    if (frame.payload.len != @sizeOf(u32))
        return controller.session.sendError(frame.request_id, .invalid_payload, "invalid pause payload");
    const runtime_id = std.mem.readInt(u32, frame.payload[0..4], .little);
    const err_msg: ?[]const u8 = blk: {
        controller.mutex.lockUncancelable(Zune.io());
        defer controller.mutex.unlock(Zune.io());
        const context = controller.runtimeByIdLocked(runtime_id) orelse
            break :blk "runtime is unavailable";
        const state = context.state.load(.acquire);
        if (state == .dead)
            break :blk "runtime is unavailable";
        if (state != .running)
            break :blk "pause is unavailable while paused";
        context.force_pause.store(true, .release);
        break :blk null;
    };
    if (err_msg) |msg|
        return controller.session.sendError(frame.request_id, .invalid_state, msg);
    controller.session.sendAck(frame.request_id);
}

fn drainHookCommands(controller: *Controller, allocator: std.mem.Allocator) !void {
    const session = controller.session;
    while (true) {
        const head = (try session.peekHead()) orelse return;
        {
            const opcode = std.enums.fromInt(Ipc.Opcode, head.opcode) orelse return;
            const prefix = head.prefix[0..head.prefix_len];
            switch (opcode) {
                .set_exception_breakpoints => {},
                .memory_snapshot => {
                    if (head.payload_len == 9 and prefix.len >= 9 and isBaselineMemory(prefix[0..9]))
                        return;
                    const runtime_id = targetRuntimeId(prefix) orelse return;
                    if (runtime_id == 0)
                        return;
                },
                .@"continue", .step, .step_over, .step_out, .step_instruction, .stack_trace, .variables, .exception, .set_value, .read_memory, .write_memory, .evaluate => {
                    const runtime_id = targetRuntimeId(prefix) orelse return;
                    if (runtime_id == 0)
                        return;
                },
                else => return,
            }
        }
        const frame = (try session.tryRead(allocator)) orelse return;
        defer frame.deinit(allocator);
        const opcode = requestOpcode(session, frame) orelse continue;
        switch (opcode) {
            .@"continue", .step, .step_over, .step_out, .step_instruction, .stack_trace, .variables, .exception, .set_value, .read_memory, .write_memory, .evaluate, .memory_snapshot => {
                sendWorkerCommand(controller, frame.request_id, frame);
            },
            .set_exception_breakpoints => handleSetExceptionBreakpoints(session, frame.request_id, frame.payload),
            else => unreachable,
        }
    }
}

fn pollPause(L: *VM.lua.State, ar: *VM.lua.c.lua_Debug) bool {
    const context = Scheduler.fromState(L).debug orelse return false;
    if (context.state.load(.acquire) != .running)
        return false;
    const controller = controllerFor(L) orelse return false;
    if (context.runtime_id == 0 and controller.hasPendingEvents())
        controller.publishEvents();
    if (context.force_pause.swap(false, .acq_rel)) {
        enterPause(L, .pause, ar);
        return true;
    }

    const seq = controller.session.inbox_seq.load(.acquire);
    if (seq == context.seen_inbox)
        return false;

    if (context.runtime_id == 0) {
        drainHookCommands(controller, context.allocator) catch |err| {
            controller.setIpcError(err);
            controller.abortPaused();
            context.state.store(.dead, .release);
            L.curr_status = @backingInt(VM.lua.Status.Break);
            return true;
        };
    }

    const taken = (controller.session.takePause(context.allocator, context.runtime_id) catch |err| {
        controller.setIpcError(err);
        controller.abortPaused();
        context.state.store(.dead, .release);
        L.curr_status = @backingInt(VM.lua.Status.Break);
        return true;
    }) orelse {
        context.seen_inbox = seq;
        return false;
    };
    defer taken.deinit(context.allocator);
    if (taken.request_id == 0) {
        controller.session.sendError(0, .invalid_payload, "request id must be nonzero");
        return false;
    }
    if (taken.payload.len != @sizeOf(u32)) {
        controller.session.sendError(taken.request_id, .invalid_payload, "invalid pause payload");
        return false;
    }
    controller.session.sendAck(taken.request_id);
    enterPause(L, .pause, ar);
    return true;
}

pub fn debugstep(L: *VM.lua.State, ar: *VM.lua.c.lua_Debug) callconv(.c) void {
    const context = Scheduler.fromState(L).debug orelse return;
    const gen = BREAKPOINT_GENERATION.load(.acquire);
    if (context.breakpoint_gen != gen) {
        syncBreakpoints(L);
        context.breakpoint_gen = gen;
    }
    if (context.state.load(.acquire) == .dead)
        return;
    if (pollPause(L, ar))
        return;
    if (context.step == .Instruction) {
        context.step = .Run;
        enterPause(L, .step, ar);
        return;
    }
    if (context.step == .Run)
        return;
    if (context.line) |line| {
        if (ar.currentline < 0 or @as(usize, @intCast(ar.currentline)) == line)
            return;
        context.line = null;
    }
    if (context.depth) |depth| {
        if (L.stackdepth() > depth)
            return;
        context.depth = null;
    }
    enterPause(L, .step, ar);
}

pub fn debugbreak(L: *VM.lua.State, ar: *VM.lua.c.lua_Debug) callconv(.c) void {
    enterPause(L, .breakpoint, ar);
}

pub fn luau_panic(L: *VM.lua.State, errcode: i32) void {
    _ = errcode;
    if (!UNHANDLED_EXCEPTIONS.load(.acquire))
        return;
    enterPause(L, .unhandled_exception, null);
}

pub fn debugprotectederror(L: *VM.lua.State) callconv(.c) void {
    if (!HANDLED_EXCEPTIONS.load(.acquire))
        return;
    enterPause(L, .handled_exception, null);
}

fn pushChunkFunction(L: *VM.lua.State, abs_path: []const u8) bool {
    L.rawcheckstack(2) catch return false;
    _ = L.Lfindtable(VM.lua.REGISTRYINDEX, "_DEBUG_CHUNKS", 1) catch return false;
    L.pushlstring(abs_path) catch {
        L.pop(1);
        return false;
    };
    const tag = L.rawget(-2);
    L.remove(-2);
    if (tag == .Function)
        return true;
    L.pop(1);
    return false;
}

fn applyChunkBreakpoints(L: *VM.lua.State, fn_idx: i32, breakpoints: []const LuaBreakpoint) void {
    for (breakpoints) |breakpoint| {
        if (!breakpoint.active)
            _ = L.breakpoint(fn_idx, breakpoint.line, false);
    }
    for (breakpoints) |breakpoint| {
        if (breakpoint.active)
            _ = L.breakpoint(fn_idx, breakpoint.line, true);
    }
}

pub fn registerChunk(L: *VM.lua.State, source: []const u8) void {
    if (!DEBUG_ACTIVE.load(.acquire) or !std.mem.startsWith(u8, source, "@"))
        return;
    const file_path = source[1..];
    if (file_path.len == 0)
        return;

    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = std.Io.Dir.cwd().realPathFile(Zune.io(), file_path, &buf) catch return;
    const abs_path = buf[0..len];

    const base = L.gettop();
    defer L.settop(@intCast(base));
    if (base == 0 or L.typeOf(-1) != .Function)
        return;
    const fn_idx = L.absindex(-1);
    L.rawcheckstack(3) catch return;
    _ = L.Lfindtable(VM.lua.REGISTRYINDEX, "_DEBUG_CHUNKS", 1) catch return;
    L.pushlstring(abs_path) catch return;
    L.pushvalue(fn_idx);
    L.rawset(-3) catch return;

    var resolved_event: std.Io.Writer.Allocating = .init(Zune.DEFAULT_ALLOCATOR);
    defer resolved_event.deinit();
    var has_resolved = false;

    {
        BREAKPOINT_MUTEX.lockUncancelable(Zune.io());
        defer BREAKPOINT_MUTEX.unlock(Zune.io());
        if (BREAKPOINTS.getPtr(abs_path)) |breakpoints| {
            for (breakpoints.items) |breakpoint| {
                if (!breakpoint.active)
                    _ = L.breakpoint(fn_idx, breakpoint.line, false);
            }
            const writer = &resolved_event.writer;
            var first = true;
            for (breakpoints.items) |breakpoint| {
                if (!breakpoint.active)
                    continue;
                const target = L.breakpoint(fn_idx, breakpoint.line, true);
                const resolved = if (target >= 0) target else breakpoint.line;
                if (ACTIVE_CONTROLLER != null) {
                    if (first) {
                        writer.writeAll("{\"source\":") catch continue;
                        Ipc.writeJsonString(writer, abs_path) catch continue;
                        writer.writeAll(",\"breakpoints\":[") catch continue;
                        first = false;
                        has_resolved = true;
                    } else {
                        writer.writeByte(',') catch continue;
                    }
                    writer.print("{{\"line\":{d},\"resolved\":{d}}}", .{ breakpoint.line, resolved }) catch continue;
                }
            }
            if (has_resolved)
                writer.writeAll("]}") catch {
                    has_resolved = false;
                };
        }
    }
    if (has_resolved) {
        if (ACTIVE_CONTROLLER) |controller|
            controller.queueEvent(.breakpoints_resolved, resolved_event.written());
    }
}

fn syncBreakpoints(L: *VM.lua.State) void {
    const base = L.gettop();
    defer L.settop(@intCast(base));
    L.rawcheckstack(4) catch return;
    _ = L.Lfindtable(VM.lua.REGISTRYINDEX, "_DEBUG_CHUNKS", 1) catch return;
    const chunks_idx = L.absindex(-1);

    BREAKPOINT_MUTEX.lockUncancelable(Zune.io());
    defer BREAKPOINT_MUTEX.unlock(Zune.io());
    var iter = L.rawiter(chunks_idx, 0);
    while (iter >= 0) : (iter = L.rawiter(chunks_idx, iter)) {
        defer L.pop(2);
        if (L.typeOf(-2) != .String or L.typeOf(-1) != .Function)
            continue;
        const abs_path = L.tolstring(-2) orelse continue;
        const breakpoints = BREAKPOINTS.getPtr(abs_path) orelse continue;
        applyChunkBreakpoints(L, -1, breakpoints.items);
    }
}

fn decodeBreakpoints(allocator: std.mem.Allocator, payload: []const u8, lines: *std.ArrayList(i32)) ![]const u8 {
    var decoder: Ipc.Decoder = .{ .data = payload };
    const path = try decoder.take(try decoder.takeInt(u32));
    const count = try decoder.takeInt(u32);
    if (count > 65535)
        return error.InvalidPayload;
    try lines.ensureTotalCapacity(allocator, count);
    for (0..count) |_| {
        const line = try decoder.takeInt(i32);
        if (line <= 0)
            return error.InvalidPayload;
        lines.appendAssumeCapacity(line);
    }
    try decoder.expectEnd();
    return path;
}

fn handleSetBreakpoints(session: *Ipc.Session, L: *VM.lua.State, allocator: std.mem.Allocator, request_id: u32, payload: []const u8) error{OutOfMemory}!void {
    var lines: std.ArrayList(i32) = .empty;
    defer lines.deinit(allocator);
    const path = decodeBreakpoints(allocator, payload, &lines) catch |err| switch (err) {
        error.InvalidPayload => return session.sendError(request_id, .invalid_payload, "invalid breakpoint payload"),
        error.OutOfMemory => return error.OutOfMemory,
    };

    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = std.Io.Dir.cwd().realPathFile(Zune.io(), path, &path_buffer) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return session.sendError(request_id, .invalid_payload, "breakpoint source not found"),
        else => return session.sendError(request_id, .internal, @errorName(err)),
    };
    const source_path = path_buffer[0..len];

    var allocating: std.Io.Writer.Allocating = .init(allocator);
    defer allocating.deinit();
    const writer = &allocating.writer;

    {
        const base = L.gettop();
        defer L.settop(@intCast(base));
        BREAKPOINT_MUTEX.lockUncancelable(Zune.io());
        defer BREAKPOINT_MUTEX.unlock(Zune.io());

        const bp_alloc = BREAKPOINTS.allocator;
        const breakpoints = BREAKPOINTS.getPtr(source_path) orelse blk: {
            const key = try bp_alloc.dupe(u8, source_path);
            errdefer bp_alloc.free(key);
            try BREAKPOINTS.put(key, .empty);
            break :blk BREAKPOINTS.getPtr(key).?;
        };
        for (breakpoints.items) |*breakpoint|
            breakpoint.active = std.mem.indexOfScalar(i32, lines.items, breakpoint.line) != null;
        try breakpoints.ensureTotalCapacity(bp_alloc, breakpoints.items.len + lines.items.len);
        for (lines.items) |line| {
            for (breakpoints.items) |breakpoint| {
                if (breakpoint.line == line)
                    break;
            } else breakpoints.appendAssumeCapacity(.{ .line = line });
        }
        _ = BREAKPOINT_GENERATION.fetchAdd(1, .acq_rel);

        const loaded = pushChunkFunction(L, source_path);
        if (loaded) {
            for (breakpoints.items) |breakpoint| {
                if (!breakpoint.active)
                    _ = L.breakpoint(-1, breakpoint.line, false);
            }
        }
        writer.writeByte('[') catch return error.OutOfMemory;
        for (lines.items, 0..) |line, index| {
            if (index > 0)
                writer.writeByte(',') catch return error.OutOfMemory;
            const resolved = if (loaded) blk: {
                const target = L.breakpoint(-1, line, true);
                break :blk if (target >= 0) target else line;
            } else line;
            writer.print("{{\"line\":{d},\"resolved\":{d}}}", .{ line, resolved }) catch return error.OutOfMemory;
        }
        writer.writeByte(']') catch return error.OutOfMemory;
    }

    session.send(.ack, request_id, allocating.written());
}

fn handleSetExceptionBreakpoints(session: *Ipc.Session, request_id: u32, payload: []const u8) void {
    if (payload.len != 2 or payload[0] > 1 or payload[1] > 1)
        return session.sendError(request_id, .invalid_payload, "invalid exception breakpoint payload");
    HANDLED_EXCEPTIONS.store(payload[0] == 1, .release);
    UNHANDLED_EXCEPTIONS.store(payload[1] == 1, .release);
    session.sendAck(request_id);
}

fn breakpointCount() usize {
    BREAKPOINT_MUTEX.lockUncancelable(Zune.io());
    defer BREAKPOINT_MUTEX.unlock(Zune.io());
    var count: usize = 0;
    var iter = BREAKPOINTS.iterator();
    while (iter.next()) |entry| {
        for (entry.value_ptr.items) |breakpoint| {
            if (breakpoint.active)
                count += 1;
        }
    }
    return count;
}

fn writeLuaValueString(writer: *std.Io.Writer, L: *VM.lua.State, idx: i32, max_len: ?usize) !void {
    switch (L.typeOf(idx)) {
        .Nil => try writer.writeAll("\"nil\""),
        .Boolean => try writer.writeAll(if (L.toboolean(idx)) "\"true\"" else "\"false\""),
        .Number => {
            var s: [std.fmt.float.bufferSize(.decimal, f64)]u8 = undefined;
            const buf = std.fmt.bufPrint(&s, "{d}", .{L.tonumber(idx).?}) catch unreachable;
            try Ipc.writeJsonString(writer, buf);
        },
        .Vector => {
            const vec = L.tovector(idx).?;
            var s: [(std.fmt.float.bufferSize(.decimal, f64) * VM.lua.config.VECTOR_SIZE) + ((VM.lua.config.VECTOR_SIZE - 1) * 2)]u8 = undefined;
            const buf = if (VM.lua.config.VECTOR_SIZE == 3)
                std.fmt.bufPrint(&s, "{d}, {d}, {d}", .{ vec[0], vec[1], vec[2] }) catch unreachable
            else
                std.fmt.bufPrint(&s, "{d}, {d}, {d}, {d}", .{ vec[0], vec[1], vec[2], vec[3] }) catch unreachable;
            try Ipc.writeJsonString(writer, buf);
        },
        .String => {
            const s = L.tolstring(idx).?;
            const shown = if (max_len) |cap| s[0..@min(s.len, cap)] else s;
            try Ipc.writeJsonString(writer, shown);
        },
        else => {
            const ptr = L.topointer(idx).?;
            const max_name = comptime blk: {
                var large: usize = 0;
                for (VM.ltm.typenames) |name|
                    large = @max(large, name.len);
                break :blk large;
            };
            var s: [20 + max_name]u8 = undefined;
            const buf = std.fmt.bufPrint(&s, "{s}: 0x{x:016}", .{ VM.lapi.typename(L.typeOf(idx)), @intFromPtr(ptr) }) catch unreachable;
            try Ipc.writeJsonString(writer, buf);
        },
    }
}

fn writeValueMeta(writer: *std.Io.Writer, L: *VM.lua.State, idx: i32) !void {
    try writer.writeAll("\"value\":");
    try writeLuaValueString(writer, L, idx, MAX_INLINE_STRING);
    const val_type = L.typeOf(idx);
    try writer.print(",\"type\":\"{s}\"", .{VM.lapi.typename(val_type)});
    switch (val_type) {
        .Buffer => try writer.print(",\"size\":{d}", .{L.tobuffer(idx).?.len}),
        .String => {
            const len = L.tolstring(idx).?.len;
            try writer.print(",\"size\":{d}", .{len});
            if (len > MAX_INLINE_STRING)
                try writer.writeAll(",\"truncated\":true");
        },
        .Table => try writer.print(",\"length\":{d}", .{L.objlen(idx)}),
        else => {},
    }
    if ((val_type == .Table or val_type == .Userdata) and L.getmetatable(idx)) {
        L.pop(1);
        try writer.writeAll(",\"has_metatable\":true");
    }
}

fn writeEntry(writer: *std.Io.Writer, L: *VM.lua.State, first: *bool, id: i64, literal_name: ?[]const u8) !void {
    if (first.*)
        try writer.writeByte(',');
    first.* = true;
    try writer.print("{{\"id\":{d},\"name\":", .{id});
    if (literal_name) |name| {
        try Ipc.writeJsonString(writer, name);
        try writer.writeAll(",\"key_type\":\"literal\",");
    } else {
        try writeLuaValueString(writer, L, -2, MAX_INLINE_STRING);
        try writer.print(",\"key_type\":\"{s}\",", .{VM.lapi.typename(L.typeOf(-2))});
    }
    try writeValueMeta(writer, L, -1);
    try writer.writeByte('}');
}

fn writeTableEntries(writer: *std.Io.Writer, L: *VM.lua.State, start: u32, count: u32) !void {
    const table_idx = L.absindex(-1);
    var first = false;
    var order: u32 = 0;
    var emitted: u32 = 0;
    var iter = L.rawiter(table_idx, 0);
    while (iter >= 0) : (iter = L.rawiter(table_idx, iter)) {
        defer L.pop(2);
        order += 1;
        if (order <= start)
            continue;
        try writeEntry(writer, L, &first, order, null);
        emitted += 1;
        if (count != 0 and emitted >= count)
            break;
    }
}

const EntryPick = enum { value, key };

fn selectTableEntry(L: *VM.lua.State, slot: u32, pick: EntryPick) bool {
    const table_idx = L.absindex(-1);
    var order: u32 = 0;
    var iter = L.rawiter(table_idx, 0);
    while (iter >= 0) : (iter = L.rawiter(table_idx, iter)) {
        order += 1;
        if (order == slot) {
            switch (pick) {
                .value => {
                    L.remove(-2);
                    L.remove(table_idx);
                },
                .key => L.pop(1),
            }
            return true;
        }
        L.pop(2);
    }
    return false;
}

fn pushScopeValue(L: *VM.lua.State, scope: Ipc.Scope, level: i32, slot: u32) bool {
    switch (scope) {
        .locals => return L.getlocal(level, @intCast(slot)) != null,
        .params => return L.getargument(level, @intCast(slot)),
        .upvalues => {
            var ar: VM.lua.Debug = .{ .ssbuf = undefined };
            if (!L.getinfo(level, "f", &ar))
                return false;
            if (L.getupvalue(@intCast(L.gettop()), slot) == null) {
                L.pop(1);
                return false;
            }
            L.remove(-2);
            return true;
        },
        .globals => {
            var ar: VM.lua.Debug = .{ .ssbuf = undefined };
            if (!L.getinfo(level, "f", &ar))
                return false;
            L.getfenv(-1);
            L.remove(-2);
            if (L.typeOf(-1) != .Table or !selectTableEntry(L, slot, .value)) {
                L.pop(1);
                return false;
            }
            return true;
        },
    }
}

fn resolveVarPath(L: *VM.lua.State, scope: Ipc.Scope, level: i32, ids: []const u32) bool {
    if (ids.len == 0 or !pushScopeValue(L, scope, level, ids[0]))
        return false;
    for (ids[1..]) |id| {
        if (id == 0) {
            if (!L.getmetatable(-1))
                return false;
            L.remove(-2);
        } else {
            if (L.typeOf(-1) != .Table or !selectTableEntry(L, id, .value))
                return false;
        }
    }
    return true;
}

fn listVariablesJson(L: *VM.lua.State, writer: *std.Io.Writer, path: *const Ipc.VarPath, start: u32, count: u32) !void {
    try L.rawcheckstack(8);
    const base = L.gettop();
    defer L.settop(@intCast(base));

    try writer.writeByte('[');
    if (path.len > 0) {
        if (resolveVarPath(L, path.scope, path.level, path.slice()) and L.typeOf(-1) == .Table)
            try writeTableEntries(writer, L, start, count);
        try writer.writeByte(']');
        return;
    }

    var ar: VM.lua.Debug = .{ .ssbuf = undefined };
    var first = false;
    var emitted: u32 = 0;
    switch (path.scope) {
        .locals => {
            var i: i32 = 1;
            while (L.getlocal(path.level, i)) |name| : (i += 1) {
                defer L.pop(1);
                if (@as(u32, @intCast(i)) <= start)
                    continue;
                try writeEntry(writer, L, &first, i, name);
                emitted += 1;
                if (count != 0 and emitted >= count)
                    break;
            }
        },
        .params => if (L.getinfo(path.level, "a", &ar)) {
            var i: i32 = 1;
            while (L.getargument(path.level, i)) : (i += 1) {
                defer L.pop(1);
                if (@as(u32, @intCast(i)) <= start)
                    continue;
                var name_buf: [16]u8 = undefined;
                const key_name = if (i > ar.nparams)
                    std.fmt.bufPrint(&name_buf, "var{d}", .{i - @as(i32, ar.nparams)}) catch unreachable
                else
                    std.fmt.bufPrint(&name_buf, "param{d}", .{i}) catch unreachable;
                try writeEntry(writer, L, &first, i, key_name);
                emitted += 1;
                if (count != 0 and emitted >= count)
                    break;
            }
        },
        .upvalues => if (L.getinfo(path.level, "af", &ar)) {
            const fn_idx: i32 = @intCast(L.gettop());
            var i: u32 = 1;
            while (L.getupvalue(fn_idx, i)) |name| : (i += 1) {
                defer L.pop(1);
                if (i <= start)
                    continue;
                try writeEntry(writer, L, &first, i, name);
                emitted += 1;
                if (count != 0 and emitted >= count)
                    break;
            }
        },
        .globals => if (L.getinfo(path.level, "af", &ar)) {
            L.getfenv(-1);
            if (L.typeOf(-1) == .Table)
                try writeTableEntries(writer, L, start, count);
        },
    }
    try writer.writeByte(']');
}

fn stackTraceJson(L: *VM.lua.State, writer: *std.Io.Writer, levels: u32) !void {
    try writer.writeByte('[');
    var level: u32 = 0;
    while (true) : (level += 1) {
        if (levels != 0 and level >= levels)
            break;
        var ar: VM.lua.Debug = .{ .ssbuf = undefined };
        if (!L.getinfo(@intCast(level), "sln", &ar))
            break;
        if (level > 0)
            try writer.writeByte(',');
        try writer.writeAll("{\"name\":");
        if (ar.name) |fn_name| {
            try Ipc.writeJsonString(writer, fn_name);
        } else {
            try writer.writeAll("null");
        }
        try writer.writeAll(",\"src\":");
        try Ipc.writeJsonString(writer, ar.short_src orelse "");
        const line = ar.currentline orelse ar.linedefined orelse 0;
        try writer.print(",\"line\":{d},\"what\":\"{s}\"}}", .{ line, @tagName(ar.what) });
    }
    try writer.writeByte(']');
}

fn pausedJson(L: *VM.lua.State, writer: *std.Io.Writer, kind: BreakKind, debug_info: ?*VM.lua.c.lua_Debug) !void {
    const context = Scheduler.fromState(L).debug orelse return error.InvalidState;
    try writer.print("{{\"runtime_id\":{d},\"pause_id\":{d},\"reason\":\"{s}\",\"line\":", .{
        context.runtime_id,
        context.pause_id.load(.acquire),
        @tagName(kind),
    });
    const ar = debug_info orelse return writer.writeAll("null,\"source\":null}");
    if (ar.currentline <= 0)
        return writer.writeAll("null,\"source\":null}");
    try writer.print("{d},\"source\":", .{ar.currentline});
    var stack: VM.lua.Debug = .{ .ssbuf = undefined };
    const source: []const u8 = if (L.getinfo(0, "s", &stack))
        stack.source orelse ""
    else if (ar.source) |src|
        std.mem.span(src)
    else
        "";
    try Ipc.writeJsonString(writer, source);
    try writer.writeByte('}');
}

fn inspectionResult(L: *VM.lua.State, allocator: std.mem.Allocator, opcode: Ipc.Opcode, payload: []const u8, kind: BreakKind) ![]u8 {
    var decoder: Ipc.Decoder = .{ .data = payload };
    var allocating: std.Io.Writer.Allocating = .init(allocator);
    errdefer allocating.deinit();
    const writer = &allocating.writer;

    switch (opcode) {
        .stack_trace => {
            const levels = try decoder.takeInt(u32);
            try decoder.expectEnd();
            try stackTraceJson(L, writer, levels);
        },
        .variables => {
            const path = try Ipc.VarPath.decode(&decoder);
            const start = try decoder.takeInt(u32);
            const count = try decoder.takeInt(u32);
            try decoder.expectEnd();
            try listVariablesJson(L, writer, &path, start, count);
        },
        .exception => {
            try decoder.expectEnd();
            if (L.gettop() > 0) {
                try writer.writeAll("{\"reason\":");
                try writeLuaValueString(writer, L, -1, MAX_INLINE_STRING);
                try writer.print(",\"type\":\"{s}\",\"kind\":\"{s}\"}}", .{ VM.lapi.typename(L.typeOf(-1)), @tagName(kind) });
            } else {
                try writer.print("{{\"reason\":null,\"type\":null,\"kind\":\"{s}\"}}", .{@tagName(kind)});
            }
        },
        else => unreachable,
    }

    return try allocating.toOwnedSlice();
}

fn modulesJson(L: *VM.lua.State, writer: *std.Io.Writer) !void {
    try L.rawcheckstack(3);
    _ = try L.Lfindtable(VM.lua.REGISTRYINDEX, "_MODULES", 1);
    defer L.pop(1);

    try writer.writeAll("[[");
    var count: usize = 0;
    var i: i32 = L.rawiter(-1, 0);
    while (i >= 0) : (i = L.rawiter(-1, i)) {
        defer L.pop(2);
        if (count > 0)
            try writer.writeByte(',');
        if (L.typeOf(-2) == .String) {
            try Ipc.writeJsonString(writer, L.tostring(-2).?);
        } else {
            try writer.writeAll("\"<unknown>\"");
        }
        count += 1;
    }
    try writer.writeByte(']');

    Tracking.mutex.lockUncancelable(Zune.io());
    defer Tracking.mutex.unlock(Zune.io());

    var node = Tracking.snapshots.first;
    while (node) |n| {
        node = n.next;
        const snapshot = Tracking.Snapshot.from(n);
        try writer.writeAll(",[");
        snapshot.mutex.lockUncancelable(Zune.io());
        defer snapshot.mutex.unlock(Zune.io());
        for (snapshot.modules.items, 0..) |module, module_index| {
            if (module_index > 0)
                try writer.writeByte(',');
            try Ipc.writeJsonString(writer, module);
        }
        try writer.writeByte(']');
    }
    try writer.writeByte(']');
}

fn ipcSendModules(session: *Ipc.Session, L: *VM.lua.State, allocator: std.mem.Allocator, request_id: u32, payload: []const u8) void {
    if (payload.len != 0)
        return session.sendError(request_id, .invalid_payload, "modules payload must be empty");
    var allocating: std.Io.Writer.Allocating = .init(allocator);
    defer allocating.deinit();
    modulesJson(L, &allocating.writer) catch |err|
        return session.sendError(request_id, .internal, @errorName(err));
    session.sendResult(request_id, allocating.written());
}

fn moduleCount(L: *VM.lua.State) !usize {
    const top = L.gettop();
    defer L.settop(@intCast(top));

    _ = try L.Lfindtable(VM.lua.REGISTRYINDEX, "_MODULES", 1);
    var count: usize = 0;
    var i: i32 = L.rawiter(-1, 0);
    while (i >= 0) : (i = L.rawiter(-1, i)) {
        L.pop(2);
        count += 1;
    }
    return count;
}

fn luauHeapBytes(L: *VM.lua.State) usize {
    return @as(usize, @intCast(L.gc(.Count, 0))) * 1024 + @as(usize, @intCast(L.gc(.CountB, 0)));
}

fn isBaselineMemory(payload: []const u8) bool {
    return payload.len == 9 and payload[8] == 0;
}

fn writeMemorySnapshot(session: *Ipc.Session, L: *VM.lua.State, writer: *std.Io.Writer, flags: Ipc.MemoryFlags) !void {
    const scheduler = Scheduler.fromState(L);
    const session_state = session.state.load(.acquire);
    const state = if (session_state != .configured and scheduler.debug != null)
        @tagName(scheduler.debug.?.state.load(.acquire))
    else
        @tagName(session_state);
    const process_memory = try Ipc.processMemory();
    const heap_before = luauHeapBytes(L);
    var heap_after = heap_before;
    if (flags.collect_gc) {
        _ = L.gc(.Collect, 0);
        heap_after = luauHeapBytes(L);
    }

    try writer.print(
        "{{\"mode\":\"{s}\",\"state\":\"{s}\",\"sequence\":{d},\"detail\":{},\"luau\":{{\"heap_bytes\":{d},\"gc_running\":{}}},\"scheduler\":{{\"sleeping\":{d},\"deferred\":{d},\"awaiting\":{d},\"io_active\":{d},\"io_inflight\":{d}}},\"modules\":{d},\"process\":{{",
        .{
            @tagName(session.mode),
            state,
            session.nextSnapshotSequence(),
            flags.detail,
            heap_after,
            L.gc(.IsRunning, 0) != 0,
            scheduler.sleeping.items.len,
            scheduler.deferred.count(),
            scheduler.awaiting,
            scheduler.loop.state.pool_inflight,
            @intFromBool(scheduler.loop.backend.hasInflight()),
            try moduleCount(L),
        },
    );

    if (process_memory.rss_bytes) |rss| {
        try writer.print("\"rss_bytes\":{d}", .{rss});
        if (process_memory.virtual_bytes) |virtual|
            try writer.print(",\"virtual_bytes\":{d}", .{virtual});
    } else if (process_memory.virtual_bytes) |virtual| {
        try writer.print("\"virtual_bytes\":{d}", .{virtual});
    }
    try writer.writeByte('}');

    if (flags.detail) {
        try writer.print(",\"debug\":{{\"stack_depth\":{d},\"breakpoints\":{d},\"heap_before_bytes\":{d},\"heap_after_bytes\":{d},\"reclaimed_bytes\":{d},\"memory_categories\":[", .{
            L.stackdepth(),
            breakpointCount(),
            heap_before,
            heap_after,
            if (heap_after <= heap_before) heap_before - heap_after else 0,
        });
        for (0..luau.VM.lua.config.MEMORY_CATEGORIES) |category| {
            if (category > 0)
                try writer.writeByte(',');
            try writer.print("{d}", .{L.totalbytes(@intCast(category))});
        }
        try writer.writeAll("]}");
    }
    try ModuleMemory.writeJson(L, writer);
    try writer.writeByte('}');
}

fn ipcSendBaselineMemory(session: *Ipc.Session, L: *VM.lua.State, allocator: std.mem.Allocator, request_id: u32, payload: []const u8) void {
    var decoder: Ipc.Decoder = .{ .data = payload };
    const target = Ipc.Target.decode(&decoder) catch
        return session.sendError(request_id, .invalid_payload, "invalid memory snapshot payload");
    const flags_byte = decoder.takeInt(u8) catch
        return session.sendError(request_id, .invalid_payload, "invalid memory snapshot payload");
    decoder.expectEnd() catch
        return session.sendError(request_id, .invalid_payload, "invalid memory snapshot payload");
    const flags = Ipc.MemoryFlags.fromByte(flags_byte) catch |err|
        return session.sendError(request_id, .invalid_payload, @errorName(err));
    if (flags.detail) {
        if (session.mode != .debug)
            return session.sendError(request_id, .unsupported, "detailed memory requires debug mode");
        return session.sendError(request_id, .invalid_state, "detailed memory requires a debug pause");
    }
    if (target.runtime_id != 0 or target.pause_id != 0)
        return session.sendError(request_id, .invalid_payload, "baseline memory does not take a target");

    var allocating: std.Io.Writer.Allocating = .init(allocator);
    defer allocating.deinit();
    writeMemorySnapshot(session, L, &allocating.writer, flags) catch |err|
        return session.sendError(request_id, .internal, @errorName(err));
    session.sendResult(request_id, allocating.written());
}

fn pushMutationValue(L: *VM.lua.State, decoder: *Ipc.Decoder) !void {
    const kind = std.enums.fromInt(Ipc.ValueKind, try decoder.takeInt(u8)) orelse return error.InvalidPayload;
    switch (kind) {
        .nil => L.pushnil(),
        .boolean => {
            const value = try decoder.takeInt(u8);
            if (value > 1)
                return error.InvalidPayload;
            L.pushboolean(value == 1);
        },
        .number => L.pushnumber(@bitCast(try decoder.takeInt(u64))),
        .string => try L.pushlstring(try decoder.take(try decoder.takeInt(u32))),
        .buffer => try L.Zpushbuffer(try decoder.take(try decoder.takeInt(u32))),
        .vector => {
            if (try decoder.takeInt(u8) != VM.lua.config.VECTOR_SIZE)
                return error.InvalidPayload;
            const x: f32 = @bitCast(try decoder.takeInt(u32));
            const y: f32 = @bitCast(try decoder.takeInt(u32));
            const z: f32 = @bitCast(try decoder.takeInt(u32));
            if (comptime VM.lua.config.VECTOR_SIZE == 3) {
                L.pushvector(x, y, z);
            } else {
                const w: f32 = @bitCast(try decoder.takeInt(u32));
                L.pushvector(x, y, z, w);
            }
        },
    }
    try decoder.expectEnd();
}

fn ipcSetValue(L: *VM.lua.State, payload: []const u8) !void {
    try L.rawcheckstack(8);
    const base = L.gettop();
    defer L.settop(@intCast(base));

    var decoder: Ipc.Decoder = .{ .data = payload };
    const path = try Ipc.VarPath.decode(&decoder);
    const ids = path.slice();
    if (ids.len == 0)
        return error.InvalidPayload;

    const slot = ids[0];
    if (ids.len == 1) {
        switch (path.scope) {
            .locals => {
                if (L.getlocal(path.level, @intCast(slot)) == null)
                    return error.InvalidPayload;
                L.pop(1);
                try pushMutationValue(L, &decoder);
                _ = L.setlocal(path.level, @intCast(slot)) orelse unreachable;
            },
            .params => {
                if (!L.getargument(path.level, @intCast(slot)))
                    return error.InvalidPayload;
                L.pop(1);
                const ci = L.ci orelse return error.InvalidPayload;
                if (path.level >= L.stackdepth())
                    return error.InvalidPayload;
                const frame = ci - @as(usize, @intCast(path.level));
                const proto = frame[0].p orelse return error.InvalidPayload;
                try pushMutationValue(L, &decoder);
                const target_ptr = if (slot <= proto.numparams)
                    frame[0].base + (slot - 1)
                else
                    frame[0].func + slot;
                target_ptr[0].setobj(L, &(L.top - 1)[0]);
            },
            .upvalues => {
                var ar: VM.lua.Debug = .{ .ssbuf = undefined };
                if (!L.getinfo(path.level, "f", &ar))
                    return error.InvalidPayload;
                const fn_idx: i32 = @intCast(L.gettop());
                if (L.getupvalue(fn_idx, slot) == null)
                    return error.InvalidPayload;
                L.pop(1);
                try pushMutationValue(L, &decoder);
                _ = L.setupvalue(fn_idx, slot) orelse unreachable;
            },
            .globals => {
                var ar: VM.lua.Debug = .{ .ssbuf = undefined };
                if (!L.getinfo(path.level, "f", &ar))
                    return error.InvalidPayload;
                L.getfenv(-1);
                L.remove(-2);
                if (L.typeOf(-1) != .Table or !selectTableEntry(L, slot, .key))
                    return error.InvalidPayload;
                try pushMutationValue(L, &decoder);
                try L.rawset(-3);
            },
        }
        return;
    }

    if (ids[ids.len - 1] == 0)
        return error.InvalidPayload;
    if (!resolveVarPath(L, path.scope, path.level, ids[0 .. ids.len - 1]))
        return error.InvalidPayload;
    if (L.typeOf(-1) != .Table or !selectTableEntry(L, ids[ids.len - 1], .key))
        return error.InvalidPayload;

    try pushMutationValue(L, &decoder);
    try L.rawset(-3);
}

fn ipcReadMemory(L: *VM.lua.State, allocator: std.mem.Allocator, payload: []const u8) ![]u8 {
    try L.rawcheckstack(6);
    const base = L.gettop();
    defer L.settop(@intCast(base));

    var decoder: Ipc.Decoder = .{ .data = payload };
    const path = try Ipc.VarPath.decode(&decoder);
    const offset = try decoder.takeInt(u32);
    const count = try decoder.takeInt(u32);
    try decoder.expectEnd();
    if (path.len == 0 or count > Ipc.MAX_FRAME_BYTES)
        return error.InvalidPayload;

    if (!resolveVarPath(L, path.scope, path.level, path.slice()))
        return error.InvalidPayload;
    const bytes: []const u8 = switch (L.typeOf(-1)) {
        .Buffer => L.tobuffer(-1).?,
        .String => L.tolstring(-1).?,
        else => return error.InvalidPayload,
    };
    if (offset > bytes.len)
        return error.InvalidPayload;
    const end = @min(@as(usize, offset) + @as(usize, count), bytes.len);
    return try allocator.dupe(u8, bytes[offset..end]);
}

fn ipcWriteMemory(L: *VM.lua.State, payload: []const u8) !void {
    try L.rawcheckstack(6);
    const base = L.gettop();
    defer L.settop(@intCast(base));

    var decoder: Ipc.Decoder = .{ .data = payload };
    const path = try Ipc.VarPath.decode(&decoder);
    const offset = try decoder.takeInt(u32);
    const len = try decoder.takeInt(u32);
    const bytes = try decoder.take(len);
    try decoder.expectEnd();
    if (path.len == 0)
        return error.InvalidPayload;

    if (!resolveVarPath(L, path.scope, path.level, path.slice()) or L.typeOf(-1) != .Buffer)
        return error.InvalidPayload;
    const buf = L.tobuffer(-1).?;
    if (offset > buf.len or bytes.len > buf.len - offset)
        return error.InvalidPayload;
    @memcpy(buf[offset..][0..bytes.len], bytes);
}

fn ipcEvaluate(L: *VM.lua.State, allocator: std.mem.Allocator, payload: []const u8) ![]u8 {
    try L.rawcheckstack(12);
    const base = L.gettop();
    defer L.settop(@intCast(base));

    var decoder: Ipc.Decoder = .{ .data = payload };
    const level = try decoder.takeInt(i32);
    const expr_len = try decoder.takeInt(u32);
    const expr = try decoder.take(expr_len);
    try decoder.expectEnd();
    if (level < 0 or expr_len == 0)
        return error.InvalidPayload;

    var allocating: std.Io.Writer.Allocating = .init(allocator);
    errdefer allocating.deinit();
    const writer = &allocating.writer;

    const source = try std.fmt.allocPrint(allocator, "return {s}", .{expr});
    defer allocator.free(source);

    luau.Compiler.Compiler.compileLoad(L, "=(eval)", source, .{ .debugLevel = 0, .optimizationLevel = 0 }, 0) catch {
        try writer.writeAll("{\"ok\":false,\"error\":");
        try writeLuaValueString(writer, L, -1, MAX_INLINE_STRING);
        try writer.writeByte('}');
        return try allocating.toOwnedSlice();
    };

    try L.createtable(0, 8);
    const env_idx = L.absindex(-1);
    var ar: VM.lua.Debug = .{ .ssbuf = undefined };
    if (L.getinfo(level, "f", &ar)) {
        const fn_idx = L.absindex(-1);
        try L.createtable(0, 1);
        L.getfenv(fn_idx);
        try L.rawsetfield(-2, "__index");
        _ = try L.setmetatable(env_idx);

        var u: u32 = 1;
        while (L.getupvalue(fn_idx, u)) |name| : (u += 1) {
            try L.rawsetfield(env_idx, name);
        }
        L.pop(1);
    }
    var i: i32 = 1;
    while (L.getlocal(level, i)) |name| : (i += 1) {
        try L.rawsetfield(env_idx, name);
    }
    _ = L.setfenv(-2);

    const callbacks = L.callbacks();
    const prev_break = callbacks.debugbreak;
    const prev_step = callbacks.debugstep;
    const prev_err = callbacks.debugprotectederror;
    callbacks.debugbreak = null;
    callbacks.debugstep = null;
    callbacks.debugprotectederror = null;
    L.singlestep(false);
    defer {
        callbacks.debugbreak = prev_break;
        callbacks.debugstep = prev_step;
        callbacks.debugprotectederror = prev_err;
        L.singlestep(true);
    }

    if (L.pcall(0, 1, 0) == .Ok) {
        try writer.writeAll("{\"ok\":true,");
        try writeValueMeta(writer, L, -1);
        try writer.writeByte('}');
    } else {
        try writer.writeAll("{\"ok\":false,\"error\":");
        try writeLuaValueString(writer, L, -1, MAX_INLINE_STRING);
        try writer.writeByte('}');
    }
    return try allocating.toOwnedSlice();
}
