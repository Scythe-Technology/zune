const std = @import("std");
const luau = @import("luau");

const Zune = @import("zune");

const VM = luau.VM;

const Ed25519 = std.crypto.sign.Ed25519;

pub fn lua_generateKeyPair(L: *VM.lua.State) !i32 {
    const seed = try L.Zcheckvalue(?[]const u8, 1, null);
    const kp = if (seed) |s| blk: {
        if (s.len != Ed25519.KeyPair.seed_length)
            return L.Zerror("seed must be 32 bytes");
        break :blk try Ed25519.KeyPair.generateDeterministic(s[0..Ed25519.KeyPair.seed_length].*);
    } else Ed25519.KeyPair.generate(Zune.io());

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
    const msg = try L.Zcheckvalue([]const u8, 1, null);
    const key = try L.Zcheckvalue([]const u8, 2, null);

    const kp = if (key.len == Ed25519.SecretKey.encoded_length) blk: {
        const sk = Ed25519.SecretKey.fromBytes(key[0..Ed25519.SecretKey.encoded_length].*) catch
            return L.Zerror("invalid secret key");
        break :blk Ed25519.KeyPair.fromSecretKey(sk) catch
            return L.Zerror("invalid secret key");
    } else if (key.len == Ed25519.KeyPair.seed_length) blk: {
        break :blk Ed25519.KeyPair.generateDeterministic(key[0..Ed25519.KeyPair.seed_length].*) catch
            return L.Zerror("invalid secret key");
    } else return L.Zerror("secret key must be 32 or 64 bytes");

    const sig = try kp.sign(msg, null);
    try L.Zpushbuffer(&sig.toBytes());
    return 1;
}

pub fn lua_verify(L: *VM.lua.State) !i32 {
    const sig_bytes = try L.Zcheckvalue([]const u8, 1, null);
    const msg = try L.Zcheckvalue([]const u8, 2, null);
    const pk_bytes = try L.Zcheckvalue([]const u8, 3, null);

    if (sig_bytes.len != Ed25519.Signature.encoded_length or pk_bytes.len != Ed25519.PublicKey.encoded_length) {
        L.pushboolean(false);
        return 1;
    }

    const pk = Ed25519.PublicKey.fromBytes(pk_bytes[0..Ed25519.PublicKey.encoded_length].*) catch {
        L.pushboolean(false);
        return 1;
    };

    const sig = Ed25519.Signature.fromBytes(sig_bytes[0..Ed25519.Signature.encoded_length].*);
    L.pushboolean(if (sig.verify(msg, pk)) |_| true else |_| false);
    return 1;
}
