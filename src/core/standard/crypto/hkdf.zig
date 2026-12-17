const std = @import("std");
const luau = @import("luau");

const VM = luau.VM;

const HkdfSha256 = std.crypto.kdf.hkdf.HkdfSha256;
const HkdfSha512 = std.crypto.kdf.hkdf.HkdfSha512;

const Algorithm = enum {
    sha256,
    sha512,
};

const AlgorithmMap = std.StaticStringMap(Algorithm).initComptime(.{
    .{ "sha256", .sha256 },
    .{ "sha512", .sha512 },
});

pub fn lua_extract(L: *VM.lua.State) !i32 {
    const name = try L.Zcheckvalue([:0]const u8, 1, null);
    const algo = AlgorithmMap.get(name) orelse return L.Zerrorf("invalid algorithm: {s}", .{name});
    const salt = try L.Zcheckvalue([]const u8, 2, null);
    const ikm = try L.Zcheckvalue([]const u8, 3, null);

    switch (algo) {
        .sha256 => {
            const prk = HkdfSha256.extract(salt, ikm);
            try L.Zpushbuffer(&prk);
        },
        .sha512 => {
            const prk = HkdfSha512.extract(salt, ikm);
            try L.Zpushbuffer(&prk);
        },
    }
    return 1;
}

pub fn lua_expand(L: *VM.lua.State) !i32 {
    const name = try L.Zcheckvalue([:0]const u8, 1, null);
    const algo = AlgorithmMap.get(name) orelse return L.Zerrorf("invalid algorithm: {s}", .{name});
    const prk = try L.Zcheckvalue([]const u8, 2, null);
    const info = try L.Zcheckvalue([]const u8, 3, null);
    const length = try L.Zcheckvalue(u32, 4, null);

    switch (algo) {
        .sha256 => {
            if (prk.len != HkdfSha256.prk_length)
                return L.Zerror("prk must be 32 bytes");
            if (length > 255 * HkdfSha256.prk_length)
                return L.Zerrorf("length exceeds maximum of {d} bytes", .{255 * HkdfSha256.prk_length});
            const out = try L.newbuffer(length);
            HkdfSha256.expand(out, info, prk[0..HkdfSha256.prk_length].*);
        },
        .sha512 => {
            if (prk.len != HkdfSha512.prk_length)
                return L.Zerror("prk must be 64 bytes");
            if (length > 255 * HkdfSha512.prk_length)
                return L.Zerrorf("length exceeds maximum of {d} bytes", .{255 * HkdfSha512.prk_length});
            const out = try L.newbuffer(length);
            HkdfSha512.expand(out, info, prk[0..HkdfSha512.prk_length].*);
        },
    }
    return 1;
}
