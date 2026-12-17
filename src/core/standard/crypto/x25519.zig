const std = @import("std");
const luau = @import("luau");

const Zune = @import("zune");

const VM = luau.VM;

const X25519 = std.crypto.dh.X25519;

pub fn lua_generateKeyPair(L: *VM.lua.State) !i32 {
    const seed = try L.Zcheckvalue(?[]const u8, 1, null);
    const kp = if (seed) |s| blk: {
        if (s.len != X25519.seed_length)
            return L.Zerror("seed must be 32 bytes");
        break :blk X25519.KeyPair.generateDeterministic(s[0..X25519.seed_length].*);
    } else X25519.KeyPair.generate(Zune.io());

    try L.createtable(0, 2);
    {
        try L.Zpushbuffer(&kp.public_key);
        try L.rawsetfield(-2, "public_key");
        try L.Zpushbuffer(&kp.secret_key);
        try L.rawsetfield(-2, "secret_key");
    }
    return 1;
}

pub fn lua_recoverPublicKey(L: *VM.lua.State) !i32 {
    const sk = try L.Zcheckvalue([]const u8, 1, null);
    if (sk.len != X25519.secret_length)
        return L.Zerror("secret key must be 32 bytes");

    try L.Zpushbuffer(&X25519.recoverPublicKey(sk[0..X25519.secret_length].*));
    return 1;
}

pub fn lua_scalarmult(L: *VM.lua.State) !i32 {
    const sk = try L.Zcheckvalue([]const u8, 1, null);
    const pk = try L.Zcheckvalue([]const u8, 2, null);
    if (sk.len != X25519.secret_length)
        return L.Zerror("secret key must be 32 bytes");
    if (pk.len != X25519.public_length)
        return L.Zerror("public key must be 32 bytes");

    const shared = X25519.scalarmult(
        sk[0..X25519.secret_length].*,
        pk[0..X25519.public_length].*,
    ) catch return L.Zerror("invalid public key");
    try L.Zpushbuffer(&shared);
    return 1;
}
