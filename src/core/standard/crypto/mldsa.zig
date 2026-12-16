const std = @import("std");
const luau = @import("luau");

const Zune = @import("zune");

const Scheduler = Zune.Runtime.Scheduler;

const VM = luau.VM;

const mldsa = std.crypto.sign.mldsa;

fn GenerateMlDsa(comptime Algo: type) type {
    return struct {
        pub fn lua_generateKeyPair(L: *VM.lua.State) !i32 {
            const allocator = Scheduler.fromState(L).allocator();
            const seed = try L.Zcheckvalue(?[]const u8, 1, null);

            const kp = try allocator.create(Algo.KeyPair);
            defer allocator.destroy(kp);

            kp.* = if (seed) |s| blk: {
                if (s.len != Algo.seed_length)
                    return L.Zerrorf("seed must be {d} bytes", .{Algo.seed_length});
                break :blk try Algo.KeyPair.generateDeterministic(s[0..Algo.seed_length].*);
            } else Algo.KeyPair.generate(Zune.io());

            try L.createtable(0, 2);
            {
                try L.Zpushbuffer(&kp.public_key.toBytes());
                try L.rawsetfield(-2, "public_key");
                try L.Zpushbuffer(&kp.secret_key.toBytes());
                try L.rawsetfield(-2, "secret_key");
            }
            return 1;
        }

        pub fn lua_sign(L: *VM.lua.State) !i32 {
            const allocator = Scheduler.fromState(L).allocator();
            const msg = try L.Zcheckvalue([]const u8, 1, null);
            const key = try L.Zcheckvalue([]const u8, 2, null);
            const context = try L.Zcheckvalue(?[]const u8, 3, null) orelse "";

            const sk = try allocator.create(Algo.SecretKey);
            defer allocator.destroy(sk);

            if (key.len == Algo.SecretKey.encoded_length) {
                sk.* = Algo.SecretKey.fromBytes(key[0..Algo.SecretKey.encoded_length].*) catch
                    return L.Zerror("invalid secret key");
            } else if (key.len == Algo.seed_length) {
                sk.* = Algo.newKeyFromSeed(key[0..Algo.seed_length]).sk;
            } else {
                return L.Zerrorf("secret key must be {d} or {d} bytes", .{ Algo.seed_length, Algo.SecretKey.encoded_length });
            }

            var noise: [Algo.noise_length]u8 = undefined;
            Zune.io().random(&noise);

            var signer = sk.signerWithContext(noise, context) catch
                return L.Zerror("context exceeds maximum length of 255 bytes");
            signer.update(msg);

            const sig = signer.finalize();
            try L.Zpushbuffer(&sig.toBytes());
            return 1;
        }

        pub fn lua_verify(L: *VM.lua.State) !i32 {
            const allocator = Scheduler.fromState(L).allocator();
            const sig_slice = try L.Zcheckvalue([]const u8, 1, null);
            const msg = try L.Zcheckvalue([]const u8, 2, null);
            const pk_slice = try L.Zcheckvalue([]const u8, 3, null);
            const context = try L.Zcheckvalue(?[]const u8, 4, null) orelse "";

            if (sig_slice.len != Algo.Signature.encoded_length or pk_slice.len != Algo.PublicKey.encoded_length) {
                L.pushboolean(false);
                return 1;
            }

            const pk = try allocator.create(Algo.PublicKey);
            defer allocator.destroy(pk);
            pk.* = Algo.PublicKey.fromBytes(pk_slice[0..Algo.PublicKey.encoded_length].*) catch {
                L.pushboolean(false);
                return 1;
            };

            const sig = try allocator.create(Algo.Signature);
            defer allocator.destroy(sig);
            sig.* = Algo.Signature.fromBytes(sig_slice[0..Algo.Signature.encoded_length].*) catch {
                L.pushboolean(false);
                return 1;
            };

            L.pushboolean(if (sig.verifyWithContext(msg, pk.*, context)) |_| true else |_| false);
            return 1;
        }
    };
}

pub const lua_MlDsa44 = GenerateMlDsa(mldsa.MLDSA44);
pub const lua_MlDsa65 = GenerateMlDsa(mldsa.MLDSA65);
pub const lua_MlDsa87 = GenerateMlDsa(mldsa.MLDSA87);
