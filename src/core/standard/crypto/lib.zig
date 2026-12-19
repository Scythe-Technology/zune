const std = @import("std");
const luau = @import("luau");

const Zune = @import("zune");

const Scheduler = Zune.Runtime.Scheduler;

const VM = luau.VM;

const CryptoHasher = Zune.objects.CryptoHasher;

pub const LIB_NAME = "crypto";

pub fn lua_createHash(L: *VM.lua.State) !i32 {
    const allocator = Scheduler.fromState(L).allocator();

    const name = try L.Zcheckvalue([:0]const u8, 1, null);
    const secret = try L.Zcheckvalue(?[:0]const u8, 2, null);
    const algo = CryptoHasher.AlgorithmMap.get(name) orelse return L.Zerrorf("invalid algorithm: {s}", .{name});

    const block_length = algo.block_length();
    const digest_length = algo.digest_length();

    const state_alloc = allocator.rawAlloc(algo.size(), .fromByteUnits(algo.alignment()), @returnAddress()) orelse return error.OutOfMemory;
    const state = state_alloc[0..algo.size()];
    errdefer allocator.rawFree(state, .fromByteUnits(algo.alignment()), @returnAddress());

    const extra = if (secret != null) try allocator.alloc(u8, block_length) else null;
    errdefer if (extra) |e| allocator.free(e);

    algo.init(state);

    if (secret) |s| {
        // from std.crypto.auth.hmac
        const op_block_len = CryptoHasher.Algorithm.LargestBlockLength;
        var scratch: [op_block_len]u8 = undefined;
        var i_key_pad: [op_block_len]u8 = undefined;

        if (s.len > block_length) {
            algo.update(state, s);
            algo.final(state, scratch[0..digest_length]);
            algo.init(state);
            @memset(scratch[digest_length..block_length], 0);
        } else if (s.len < block_length) {
            @memcpy(scratch[0..s.len], s);
            @memset(scratch[s.len..block_length], 0);
        } else {
            @memcpy(scratch[0..block_length], s);
        }
        // Normalize key length to block size of hash
        for (extra.?, 0..) |*b, i| {
            b.* = scratch[i] ^ 0x5c;
        }

        for (i_key_pad[0..block_length], 0..) |*b, i| {
            b.* = scratch[i] ^ 0x36;
        }

        algo.update(state, i_key_pad[0..block_length]);
    }

    _ = try CryptoHasher.create(L, algo, state, extra);

    return 1;
}

pub fn lua_timingSafeEql(L: *VM.lua.State) !i32 {
    const a = try L.Zcheckvalue([]const u8, 1, null);
    const b = try L.Zcheckvalue([]const u8, 2, null);

    if (a.len != b.len) {
        L.pushboolean(false);
        return 1;
    }

    var acc: u8 = 0;
    for (a, b) |x, y|
        acc |= x ^ y;
    L.pushboolean(std.crypto.timing_safe.eql([1]u8, .{acc}, .{0}));
    return 1;
}

pub const lua_password = @import("password.zig");
pub const lua_random = @import("random.zig");
pub const lua_aead = @import("aead.zig");
pub const lua_uuid = @import("uuid.zig");
pub const lua_tls = @import("tls.zig");
pub const lua_ed25519 = @import("ed25519.zig");
pub const lua_x25519 = @import("x25519.zig");
pub const lua_hkdf = @import("hkdf.zig");
pub const lua_kem = @import("kem.zig");
pub const lua_mldsa = @import("mldsa.zig");

pub fn __setup(L: *VM.lua.State) !void {
    _ = L;
    lua_random.rng = .{ .io = Zune.io() };
}

test {
    _ = @import("tls.zig");
    _ = @import("random.zig");
    _ = @import("password.zig");
    _ = @import("aead.zig");
    _ = @import("uuid.zig");
}
