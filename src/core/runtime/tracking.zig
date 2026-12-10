const std = @import("std");

const Zune = @import("zune");

pub var snapshots: std.DoublyLinkedList = .{};
pub var mutex: std.Io.Mutex = .init;
pub var track_modules = std.atomic.Value(bool).init(false);
var next_runtime_id = std.atomic.Value(u32).init(1);

pub const Snapshot = struct {
    node: std.DoublyLinkedList.Node = .{},
    mutex: std.Io.Mutex = .init,
    modules: std.ArrayListUnmanaged([]u8) = .empty,

    pub fn from(node: *std.DoublyLinkedList.Node) *Snapshot {
        return @alignCast(@fieldParentPtr("node", node));
    }

    pub fn append(self: *Snapshot, allocator: std.mem.Allocator, path: []const u8) !void {
        self.mutex.lockUncancelable(Zune.io());
        defer self.mutex.unlock(Zune.io());
        for (self.modules.items) |module| {
            if (std.mem.eql(u8, module, path))
                return;
        }

        const copy = try allocator.dupe(u8, path);
        errdefer allocator.free(copy);
        try self.modules.append(allocator, copy);
    }
};

pub fn nextRuntimeId() u32 {
    return next_runtime_id.fetchAdd(1, .acq_rel);
}

pub fn createSnapshot(allocator: std.mem.Allocator) !*Snapshot {
    const snapshot = try allocator.create(Snapshot);
    snapshot.* = .{};
    mutex.lockUncancelable(Zune.io());
    defer mutex.unlock(Zune.io());
    snapshots.append(&snapshot.node);
    return snapshot;
}

pub fn unlinkSnapshot(snapshot: *Snapshot) void {
    mutex.lockUncancelable(Zune.io());
    defer mutex.unlock(Zune.io());
    snapshots.remove(&snapshot.node);
}

pub fn deinit(allocator: std.mem.Allocator) void {
    mutex.lockUncancelable(Zune.io());
    defer mutex.unlock(Zune.io());

    var node = snapshots.popFirst();
    while (node) |n| {
        const snapshot = Snapshot.from(n);
        for (snapshot.modules.items) |module|
            allocator.free(module);
        snapshot.modules.deinit(allocator);
        allocator.destroy(snapshot);
        node = snapshots.popFirst();
    }
}
