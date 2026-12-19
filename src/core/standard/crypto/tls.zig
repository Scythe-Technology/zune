const std = @import("std");
const luau = @import("luau");
const tls = @import("tls");

const Zune = @import("zune");

const Scheduler = Zune.Runtime.Scheduler;
const Scripting = Zune.Runtime.Scripting;

const LuaHelper = Zune.Utils.LuaHelper;

const CryptoTls = Zune.objects.CryptoTls;
const CryptoTlsCertBundle = Zune.objects.CryptoTlsCertBundle;
const CryptoTlsCertKeyPair = Zune.objects.CryptoTlsCertKeyPair;

const VM = luau.VM;

pub const lua_MAX_RECORD_SIZE = tls.max_ciphertext_record_len;

pub fn lua_bundleFromSystem(L: *VM.lua.State) !i32 {
    const allocator = Scheduler.fromState(L).allocator();

    var bundle = try tls.config.cert.fromSystem(allocator, Zune.io());
    errdefer bundle.deinit(allocator);

    _ = try CryptoTlsCertBundle.create(L, bundle);

    return 1;
}

pub fn lua_bundleFromFile(L: *VM.lua.State) !i32 {
    const allocator = Scheduler.fromState(L).allocator();

    const path = try L.Zcheckvalue([]const u8, 1, null);
    const dir = std.Io.Dir.cwd();

    var bundle = try tls.config.cert.fromFilePath(allocator, Zune.io(), dir, path);
    errdefer bundle.deinit(allocator);

    _ = try CryptoTlsCertBundle.create(L, bundle);

    return 1;
}

pub fn lua_bundleFromMemory(L: *VM.lua.State) !i32 {
    const allocator = Scheduler.fromState(L).allocator();

    const pem = try L.Zcheckvalue([]const u8, 1, null);

    var bundle = try tls.config.cert.fromSlice(allocator, Zune.io(), pem);
    errdefer bundle.deinit(allocator);

    _ = try CryptoTlsCertBundle.create(L, bundle);

    return 1;
}

pub fn lua_keyPairFromFile(L: *VM.lua.State) !i32 {
    const allocator = Scheduler.fromState(L).allocator();

    const cert_path = try L.Zcheckvalue([]const u8, 1, null);
    const key_path = try L.Zcheckvalue([]const u8, 2, null);

    const dir = std.Io.Dir.cwd();

    var key_pair = try tls.config.CertKeyPair.fromFilePath(allocator, Zune.io(), dir, cert_path, key_path);
    errdefer key_pair.deinit(allocator);

    _ = try CryptoTlsCertKeyPair.create(L, key_pair);

    return 1;
}

pub fn lua_keyPairFromMemory(L: *VM.lua.State) !i32 {
    const allocator = Scheduler.fromState(L).allocator();

    const cert_pem = try L.Zcheckvalue([]const u8, 1, null);
    const key_pem = try L.Zcheckvalue([]const u8, 2, null);

    var key_pair = try tls.config.CertKeyPair.fromSlice(allocator, Zune.io(), cert_pem, key_pem);
    errdefer key_pair.deinit(allocator);

    _ = try CryptoTlsCertKeyPair.create(L, key_pair);

    return 1;
}

fn readAlpnProtocols(allocator: std.mem.Allocator, L: *VM.lua.State, idx: i32) !?[][]const u8 {
    const ty = L.rawgetfield(idx, "alpn");
    if (ty.isnoneornil()) {
        L.pop(1);
        return null;
    }
    if (ty != .Table) {
        L.pop(1);
        return L.Zerror("argument #1 field 'alpn' must be a table of strings");
    }

    const tbl_idx: i32 = @intCast(L.gettop());

    var list: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (list.items) |p| allocator.free(p);
        list.deinit(allocator);
    }

    var iter: Scripting.ArrayIterator = .{ .L = L, .idx = tbl_idx };
    while (try iter.next()) |item_ty| {
        if (item_ty != .String)
            return L.Zerror("alpn protocol must be a string");
        const proto = L.tostring(-1).?;
        if (proto.len == 0 or proto.len > 255)
            return L.Zerror("alpn protocol length must be between 1 and 255 bytes");
        const duped = try allocator.dupe(u8, proto);
        errdefer allocator.free(duped);
        try list.append(allocator, duped);
    }

    L.pop(1);
    if (list.items.len == 0) {
        list.deinit(allocator);
        return null;
    }
    return try list.toOwnedSlice(allocator);
}

threadlocal var rng: std.Random.IoSource = .{ .io = undefined };
pub fn lua_createClient(L: *VM.lua.State) !i32 {
    const options = try L.Zcheckvalue(struct {
        host: [:0]const u8,
        insecure_skip_verify: bool = false,
    }, 1, null);

    const ca_type = L.rawgetfield(1, "ca");
    var root_ca: tls.config.cert.Bundle = .empty;
    var ref: Scripting.Reference = .empty;
    if (ca_type == .Nil or ca_type == .None) {
        L.pop(1);
        if (!options.insecure_skip_verify)
            return L.Zerror("argument #1 field 'ca' must be a CertBundle");
    } else if (ca_type == .Userdata and L.userdatatag(-1) == CryptoTlsCertBundle.OBJECT_TAG) {
        const ca_bundle = L.touserdatatagged(CryptoTlsCertBundle, -1, CryptoTlsCertBundle.OBJECT_TAG).?;
        root_ca = ca_bundle.bundle;
        ref = .init(L, -1);
        L.pop(1);
    } else {
        L.pop(1);
        return L.Zerror("argument #1 field 'ca' must be a CertBundle");
    }
    errdefer ref.deref(L);

    const allocator = Scheduler.fromState(L).allocator();

    const alpn = try readAlpnProtocols(allocator, L, 1);
    errdefer if (alpn) |p| CryptoTls.freeAlpnProtocols(allocator, p);

    const host = try allocator.dupe(u8, options.host);
    errdefer allocator.free(host);

    rng = .{ .io = Zune.io() };
    _ = try CryptoTls.create(L, ref, alpn, .{
        .client = .init(.{
            .rng = rng.interface(),
            .now = std.Io.Clock.now(.real, Zune.io()),
            .host = host,
            .root_ca = root_ca,
            .insecure_skip_verify = options.insecure_skip_verify,
            .alpn_protocols = alpn orelse &.{},
            .cipher_suites = tls.config.cipher_suites.secure,
        }),
    });

    return 1;
}

pub fn lua_createServer(L: *VM.lua.State) !i32 {
    try L.Zchecktype(1, .Table);

    if (L.rawgetfield(1, "auth") != .Userdata or L.userdatatag(-1) != CryptoTlsCertKeyPair.OBJECT_TAG)
        return L.Zerror("argument #1 field 'auth' must be a CertKeyPair");

    const ca_keypair = L.touserdatatagged(CryptoTlsCertKeyPair, -1, CryptoTlsCertKeyPair.OBJECT_TAG).?;

    var ref: Scripting.Reference = .init(L, -1);
    L.pop(1);
    errdefer ref.deref(L);

    const allocator = Scheduler.fromState(L).allocator();

    const alpn = try readAlpnProtocols(allocator, L, 1);
    errdefer if (alpn) |p| CryptoTls.freeAlpnProtocols(allocator, p);

    rng = .{ .io = Zune.io() };
    _ = try CryptoTls.create(L, ref, alpn, .{
        .server = .init(.{
            .rng = rng.interface(),
            .now = std.Io.Clock.now(.real, Zune.io()),
            .auth = &ca_keypair.key_pair,
            .alpn_protocols = alpn orelse &.{},
        }),
    });

    return 1;
}
