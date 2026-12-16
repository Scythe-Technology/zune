const std = @import("std");
const luau = @import("luau");

const Zune = @import("zune");

const Scheduler = Zune.Runtime.Scheduler;

const VM = luau.VM;

const ml_kem = std.crypto.kem.ml_kem;
const hybrid = std.crypto.kem.hybrid;

fn GenerateMlKem(comptime Algo: type) type {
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

        pub fn lua_encapsulate(L: *VM.lua.State) !i32 {
            const allocator = Scheduler.fromState(L).allocator();
            const pk_slice = try L.Zcheckvalue([]const u8, 1, null);
            const seed = try L.Zcheckvalue(?[]const u8, 2, null);

            if (pk_slice.len != Algo.PublicKey.encoded_length)
                return L.Zerrorf("public key must be {d} bytes", .{Algo.PublicKey.encoded_length});

            const pk = try allocator.create(Algo.PublicKey);
            defer allocator.destroy(pk);
            pk.* = Algo.PublicKey.fromBytes(pk_slice[0..Algo.PublicKey.encoded_length]) catch
                return L.Zerror("invalid public key");

            const res = if (seed) |s| blk: {
                if (s.len != Algo.encaps_seed_length)
                    return L.Zerrorf("seed must be {d} bytes", .{Algo.encaps_seed_length});
                break :blk pk.encapsDeterministic(s[0..Algo.encaps_seed_length]);
            } else pk.encaps(Zune.io());

            try L.createtable(0, 2);
            {
                try L.Zpushbuffer(&res.shared_secret);
                try L.rawsetfield(-2, "shared_secret");
                try L.Zpushbuffer(&res.ciphertext);
                try L.rawsetfield(-2, "ciphertext");
            }
            return 1;
        }

        pub fn lua_decapsulate(L: *VM.lua.State) !i32 {
            const allocator = Scheduler.fromState(L).allocator();
            const ct_slice = try L.Zcheckvalue([]const u8, 1, null);
            const sk_slice = try L.Zcheckvalue([]const u8, 2, null);

            if (ct_slice.len != Algo.ciphertext_length)
                return L.Zerrorf("ciphertext must be {d} bytes", .{Algo.ciphertext_length});
            if (sk_slice.len != Algo.SecretKey.encoded_length)
                return L.Zerrorf("secret key must be {d} bytes", .{Algo.SecretKey.encoded_length});

            const sk = try allocator.create(Algo.SecretKey);
            defer allocator.destroy(sk);
            sk.* = Algo.SecretKey.fromBytes(sk_slice[0..Algo.SecretKey.encoded_length]) catch
                return L.Zerror("invalid secret key");

            const shared = sk.decaps(ct_slice[0..Algo.ciphertext_length]) catch
                return L.Zerror("invalid ciphertext");
            try L.Zpushbuffer(&shared);
            return 1;
        }
    };
}

fn GenerateHybridKem(comptime Algo: type) type {
    return struct {
        const seed_len = Algo.SecretKey.encoded_length;
        const ct_len = Algo.EncapsulatedSecret.ciphertext_length;

        pub fn lua_generateKeyPair(L: *VM.lua.State) !i32 {
            const allocator = Scheduler.fromState(L).allocator();
            const seed = try L.Zcheckvalue(?[]const u8, 1, null);

            const kp = try allocator.create(Algo.KeyPair);
            defer allocator.destroy(kp);

            kp.* = if (seed) |s| blk: {
                if (s.len != seed_len)
                    return L.Zerrorf("seed must be {d} bytes", .{seed_len});
                break :blk try Algo.KeyPair.generateDeterministic(s[0..seed_len].*);
            } else try Algo.KeyPair.generate(Zune.io());

            try L.createtable(0, 2);
            {
                try L.Zpushbuffer(&kp.public_key.toBytes());
                try L.rawsetfield(-2, "public_key");
                try L.Zpushbuffer(&kp.secret_key.toBytes());
                try L.rawsetfield(-2, "secret_key");
            }
            return 1;
        }

        pub fn lua_encapsulate(L: *VM.lua.State) !i32 {
            const allocator = Scheduler.fromState(L).allocator();
            const pk_slice = try L.Zcheckvalue([]const u8, 1, null);
            const seed = try L.Zcheckvalue(?[]const u8, 2, null);

            if (pk_slice.len != Algo.PublicKey.encoded_length)
                return L.Zerrorf("public key must be {d} bytes", .{Algo.PublicKey.encoded_length});

            const pk = try allocator.create(Algo.PublicKey);
            defer allocator.destroy(pk);
            pk.* = Algo.PublicKey.fromBytes(pk_slice[0..Algo.PublicKey.encoded_length]);

            const res = if (seed) |s| blk: {
                if (s.len != Algo.encaps_seed_length)
                    return L.Zerrorf("seed must be {d} bytes", .{Algo.encaps_seed_length});
                break :blk pk.encapsDeterministic(s[0..Algo.encaps_seed_length]) catch
                    return L.Zerror("invalid public key");
            } else pk.encaps(Zune.io()) catch
                return L.Zerror("invalid public key");

            try L.createtable(0, 2);
            {
                try L.Zpushbuffer(&res.shared_secret);
                try L.rawsetfield(-2, "shared_secret");
                try L.Zpushbuffer(&res.ciphertext);
                try L.rawsetfield(-2, "ciphertext");
            }
            return 1;
        }

        pub fn lua_decapsulate(L: *VM.lua.State) !i32 {
            const ct_slice = try L.Zcheckvalue([]const u8, 1, null);
            const sk_slice = try L.Zcheckvalue([]const u8, 2, null);

            if (ct_slice.len != ct_len)
                return L.Zerrorf("ciphertext must be {d} bytes", .{ct_len});
            if (sk_slice.len != Algo.SecretKey.encoded_length)
                return L.Zerrorf("secret key must be {d} bytes", .{Algo.SecretKey.encoded_length});

            const sk = Algo.SecretKey.fromBytes(sk_slice[0..Algo.SecretKey.encoded_length]);
            const shared = sk.decaps(ct_slice[0..ct_len]) catch
                return L.Zerror("invalid ciphertext or secret key");
            try L.Zpushbuffer(&shared);
            return 1;
        }
    };
}

pub const lua_MlKem512 = GenerateMlKem(ml_kem.MLKem512);
pub const lua_MlKem768 = GenerateMlKem(ml_kem.MLKem768);
pub const lua_MlKem1024 = GenerateMlKem(ml_kem.MLKem1024);

pub const lua_MlKem768X25519 = GenerateHybridKem(hybrid.MlKem768X25519);
pub const lua_MlKem768P256 = GenerateHybridKem(hybrid.MlKem768P256);
pub const lua_MlKem1024P384 = GenerateHybridKem(hybrid.MlKem1024P384);
