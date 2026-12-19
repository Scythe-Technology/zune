const std = @import("std");
const builtin = @import("builtin");

const posix = std.posix;
const windows = std.os.windows;

pub const SystemMemoryError = std.process.TotalSystemMemoryError || error{
    UnknownFreeSystemMemory,
};

pub const BYTES_PER_MB = 1024 * 1024;

pub fn getTotalSystemMemory() SystemMemoryError!u64 {
    switch (comptime builtin.os.tag) {
        .linux => {
            var info: std.os.linux.Sysinfo = undefined;
            const result: usize = std.os.linux.sysinfo(&info);
            if (std.os.linux.errno(result) != .SUCCESS) {
                return error.UnknownTotalSystemMemory;
            }
            return @as(u64, info.totalram) * info.mem_unit;
        },
        .freebsd => {
            var physmem: c_ulong = undefined;
            var len: usize = @sizeOf(c_ulong);
            switch (posix.errno(posix.system.sysctlbyname("hw.physmem", &physmem, &len, null, 0))) {
                .SUCCESS => {},
                .FAULT, .PERM, .NOMEM, .NOENT => unreachable,
                else => return error.UnknownTotalSystemMemory,
            }
            return @as(usize, @intCast(physmem));
        },
        // whole Darwin family
        .driverkit, .ios, .macos, .tvos, .visionos, .watchos => {
            // "hw.memsize" returns uint64_t
            var physmem: u64 = undefined;
            var len: usize = @sizeOf(u64);
            switch (posix.errno(posix.system.sysctlbyname("hw.memsize", &physmem, &len, null, 0))) {
                .SUCCESS => {},
                .FAULT, .PERM, .NOMEM, .NOENT => unreachable,
                else => return error.UnknownTotalSystemMemory,
            }
            return physmem;
        },
        .openbsd => {
            const mib: [2]c_int = [_]c_int{
                posix.CTL.HW,
                posix.HW.PHYSMEM64,
            };
            var physmem: i64 = undefined;
            var len: usize = @sizeOf(@TypeOf(physmem));
            posix.sysctl(&mib, &physmem, &len, null, 0) catch |err| switch (err) {
                error.NameTooLong => unreachable, // constant, known good value
                error.PermissionDenied => unreachable, // only when setting values,
                error.SystemResources => unreachable, // memory already on the stack
                error.UnknownName => unreachable, // constant, known good value
                else => return error.UnknownTotalSystemMemory,
            };
            std.debug.assert(physmem >= 0);
            return @as(u64, @bitCast(physmem));
        },
        .netbsd => {
            const CTL_HW: c_int = 6;
            const HW_PHYSMEM64: c_int = 13;
            const mib: [2]c_int = .{
                CTL_HW,
                HW_PHYSMEM64,
            };
            var physmem: i64 = undefined;
            var len: usize = @sizeOf(@TypeOf(physmem));
            posix.sysctl(&mib, &physmem, &len, null, 0) catch |err| switch (err) {
                error.NameTooLong => unreachable, // constant, known good value
                error.PermissionDenied => unreachable, // only when setting values
                error.SystemResources => unreachable, // memory already on the stack
                error.UnknownName => unreachable, // constant, known good value
                else => return error.UnknownTotalSystemMemory,
            };
            if (physmem < 0)
                return error.UnknownTotalSystemMemory;
            return @as(u64, @intCast(physmem));
        },
        .windows => {
            var sbi: windows.SYSTEM.BASIC_INFORMATION = undefined;
            const rc = windows.ntdll.NtQuerySystemInformation(
                .Basic,
                &sbi,
                @sizeOf(windows.SYSTEM.BASIC_INFORMATION),
                null,
            );
            if (rc != .SUCCESS) {
                return error.UnknownTotalSystemMemory;
            }
            return @as(u64, sbi.NumberOfPhysicalPages) * sbi.PageSize;
        },
        else => return error.UnknownTotalSystemMemory,
    }
}

pub fn getFreeMemory() SystemMemoryError!u64 {
    switch (comptime builtin.os.tag) {
        .linux => {
            var info: std.os.linux.Sysinfo = undefined;
            const result: usize = std.os.linux.sysinfo(&info);
            if (std.os.linux.errno(result) != .SUCCESS) {
                return error.UnknownFreeSystemMemory;
            }
            return @as(u64, info.freeram) * info.mem_unit;
        },
        .freebsd => {
            var free: c_int = undefined;
            var len: usize = @sizeOf(c_int);
            switch (posix.errno(posix.system.sysctlbyname("vm.stats.vm.v_free_count", &free, &len, null, 0))) {
                .SUCCESS => {},
                .FAULT, .PERM, .NOMEM, .NOENT => unreachable,
                else => return error.UnknownFreeSystemMemory,
            }
            return @as(usize, @intCast(free)) * std.heap.pageSize();
        },
        .openbsd => {
            const VM_UVMEXP: c_int = 4;
            const UVMEXP_BUFFER = 1024;
            const mib: [2]c_int = .{
                posix.CTL.VM,
                VM_UVMEXP,
            };
            const Header = extern struct {
                page_size: c_int,
                page_mask: c_int,
                page_shift: c_int,
                npages: c_int,
                free: c_int,
            };
            var buf: [UVMEXP_BUFFER]u8 align(@alignOf(Header)) = undefined;
            var len: usize = buf.len;
            posix.sysctl(&mib, &buf, &len, null, 0) catch |err| switch (err) {
                error.NameTooLong => unreachable, // constant, known good value
                error.PermissionDenied => unreachable, // only when setting values
                error.UnknownName => unreachable, // constant, known good value
                else => return error.UnknownFreeSystemMemory,
            };
            if (len < @sizeOf(Header))
                return error.UnknownFreeSystemMemory;
            const header: *const Header = @ptrCast(&buf);
            if (header.page_size <= 0 or header.free < 0)
                return error.UnknownFreeSystemMemory;
            return @as(u64, @intCast(header.free)) * @as(u64, @intCast(header.page_size));
        },
        .netbsd => {
            const CTL_VM: c_int = 2;
            const VM_UVMEXP2: c_int = 5;
            const UVMEXP_BUFFER = 1024;
            const mib: [2]c_int = .{
                CTL_VM,
                VM_UVMEXP2,
            };
            const Header = extern struct {
                page_size: i64,
                page_mask: i64,
                page_shift: i64,
                npages: i64,
                free: i64,
            };
            var buf: [UVMEXP_BUFFER]u8 align(@alignOf(Header)) = undefined;
            var len: usize = buf.len;
            posix.sysctl(&mib, &buf, &len, null, 0) catch |err| switch (err) {
                error.NameTooLong => unreachable, // constant, known good value
                error.PermissionDenied => unreachable, // only when setting values
                error.UnknownName => unreachable, // constant, known good value
                else => return error.UnknownFreeSystemMemory,
            };
            if (len < @sizeOf(Header))
                return error.UnknownFreeSystemMemory;
            const header: *const Header = @ptrCast(&buf);
            if (header.page_size <= 0 or header.free < 0)
                return error.UnknownFreeSystemMemory;
            return @as(u64, @intCast(header.free)) * @as(u64, @intCast(header.page_size));
        },
        // whole Darwin family
        .driverkit, .ios, .macos, .tvos, .visionos, .watchos => {
            const mach = @import("mach.zig");
            var stats: mach.vm_statistics64 = undefined;
            var count: c_uint = @sizeOf(mach.vm_statistics64_data_t) / @sizeOf(c_int);

            const ret = mach.KernE.from(
                mach.host_statistics64(std.c.mach_host_self(), mach.HOST_VM_INFO64, @ptrCast(&stats), &count),
            );

            if (ret != .SUCCESS) {
                return error.UnknownFreeSystemMemory;
            }

            return @as(u64, stats.free_count + stats.inactive_count) * std.heap.pageSize();
        },
        .windows => {
            const MemoryStatusEx = extern struct {
                dwLength: windows.DWORD,
                dwMemoryLoad: windows.DWORD,
                ullTotalPhys: u64,
                ullAvailPhys: u64,
                ullTotalPageFile: u64,
                ullAvailPageFile: u64,
                ullTotalVirtual: u64,
                ullAvailVirtual: u64,
                ullAvailExtendedVirtual: u64,
            };
            const WinApi = struct {
                extern "kernel32" fn GlobalMemoryStatusEx(lpBuffer: *MemoryStatusEx) callconv(.winapi) windows.BOOL;
            };
            var status: MemoryStatusEx = std.mem.zeroes(MemoryStatusEx);
            status.dwLength = @sizeOf(MemoryStatusEx);
            if (WinApi.GlobalMemoryStatusEx(&status) == .FALSE) {
                return error.UnknownFreeSystemMemory;
            }
            return status.ullAvailPhys;
        },
        else => return error.UnknownFreeSystemMemory,
    }
}

pub const ProcessMemoryUsage = struct {
    rss: u64,
    peak_rss: u64,
    virtual: ?u64 = null,
};

pub fn getProcessMemoryUsage(io: std.Io) error{ UnsupportedPlatform, Unexpected }!ProcessMemoryUsage {
    switch (comptime builtin.os.tag) {
        .linux => {
            const usage = posix.getrusage(posix.rusage.SELF);
            const peak_rss: u64 = if (usage.maxrss > 0) @as(u64, @intCast(usage.maxrss)) * 1024 else 0;
            var rss: u64 = peak_rss;
            var virtual: ?u64 = null;
            if (std.Io.Dir.openFileAbsolute(io, "/proc/self/statm", .{})) |file| {
                defer file.close(io);
                var buf: [128]u8 = undefined;
                if (file.readPositional(io, &.{&buf}, 0)) |n| {
                    var it = std.mem.tokenizeAny(u8, buf[0..n], " \n");
                    const page_size: u64 = @intCast(std.heap.pageSize());
                    if (it.next()) |virt_pages_str| {
                        if (std.fmt.parseInt(u64, virt_pages_str, 10)) |pages| {
                            virtual = pages * page_size;
                        } else |_| {}
                    }
                    if (it.next()) |res_pages_str| {
                        if (std.fmt.parseInt(u64, res_pages_str, 10)) |pages| {
                            rss = pages * page_size;
                        } else |_| {}
                    }
                } else |_| {}
            } else |_| {}
            return .{ .rss = rss, .peak_rss = peak_rss, .virtual = virtual };
        },
        .driverkit, .ios, .macos, .tvos, .visionos, .watchos => {
            const mach = @import("mach.zig");
            const MACH_TASK_BASIC_INFO = 20;
            const MachTaskBasicInfo = extern struct {
                virtual_size: u64,
                resident_size: u64,
                resident_size_max: u64,
                user_time: extern struct { seconds: u32, microseconds: i32 },
                system_time: extern struct { seconds: u32, microseconds: i32 },
                policy: i32,
                suspend_count: i32,
            };
            const MachApi = struct {
                pub extern "c" fn mach_task_self() mach.mach_port_t;
                pub extern "c" fn task_info(
                    target_task: mach.mach_port_t,
                    flavor: mach.integer_t,
                    task_info_out: *mach.integer_t,
                    task_info_outCnt: *mach.mach_msg_type_number_t,
                ) std.c.kern_return_t;
            };
            var info: MachTaskBasicInfo = undefined;
            var count: mach.mach_msg_type_number_t = @sizeOf(MachTaskBasicInfo) / @sizeOf(mach.natural_t);
            const ret = mach.KernE.from(
                MachApi.task_info(MachApi.mach_task_self(), MACH_TASK_BASIC_INFO, @ptrCast(&info), &count),
            );
            if (ret == .SUCCESS) {
                return .{
                    .rss = info.resident_size,
                    .peak_rss = info.resident_size_max,
                    .virtual = info.virtual_size,
                };
            }
            const usage = posix.getrusage(posix.rusage.SELF);
            const peak: u64 = if (usage.maxrss > 0) @intCast(usage.maxrss) else 0;
            return .{ .rss = peak, .peak_rss = peak };
        },
        .freebsd, .openbsd, .netbsd => {
            const usage = posix.getrusage(posix.rusage.SELF);
            const rss: u64 = if (usage.maxrss > 0) @as(u64, @intCast(usage.maxrss)) * 1024 else 0;
            return .{ .rss = rss, .peak_rss = rss };
        },
        .windows => {
            var counters: windows.PROCESS.VM_COUNTERS = undefined;
            const rc = windows.ntdll.NtQueryInformationProcess(
                windows.GetCurrentProcess(),
                .VmCounters,
                &counters,
                @sizeOf(windows.PROCESS.VM_COUNTERS),
                null,
            );
            if (rc != .SUCCESS)
                return error.Unexpected;
            return .{
                .rss = counters.WorkingSetSize,
                .peak_rss = counters.PeakWorkingSetSize,
                .virtual = counters.VirtualSize,
            };
        },
        else => return error.UnsupportedPlatform,
    }
}
