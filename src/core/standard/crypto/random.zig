const std = @import("std");
const luau = @import("luau");

const Zune = @import("zune");

const VM = luau.VM;

pub threadlocal var rng: std.Random.IoSource = .{ .io = undefined };

fn csprng() std.Random {
    return rng.interface();
}

pub fn lua_boolean(L: *VM.lua.State) i32 {
    L.pushboolean(csprng().boolean());
    return 1;
}

pub fn lua_nextInteger(L: *VM.lua.State) !i32 {
    const min = L.tointeger(1) orelse {
        L.pushinteger(csprng().int(i32));
        return 1;
    };
    const max = try L.Zcheckvalue(i32, 2, null);
    if (min > max)
        return L.Zerror("invalid range (min > max)");
    L.pushinteger(csprng().intRangeAtMost(i32, min, max));
    return 1;
}

pub fn lua_nextNumber(L: *VM.lua.State) !i32 {
    const min = L.tonumber(1) orelse {
        L.pushnumber(csprng().float(f64));
        return 1;
    };
    const max = try L.Zcheckvalue(f64, 2, null);
    if (!(min <= max))
        return L.Zerror("invalid range (min > max)");
    const v = csprng().float(f64);
    const diff = max - min;
    L.pushnumber(if (std.math.isInf(diff)) min * (1.0 - v) + max * v else min + (v * diff));
    return 1;
}

pub fn lua_fill(L: *VM.lua.State) !i32 {
    const buffer = try L.Zcheckvalue([]u8, 1, null);
    const offset = try L.Zcheckvalue(i32, 2, null);
    const length = try L.Zcheckvalue(i32, 3, null);

    if (offset < 0)
        return L.Zerror("invalid offset (offset < 0)");
    if (length < 0)
        return L.Zerror("invalid length (length < 0)");
    const off: usize = @intCast(offset);
    const len: usize = @intCast(length);
    if (off > buffer.len or len > buffer.len - off)
        return L.Zerror("invalid length (offset + length > buffer size)");

    csprng().bytes(buffer[off..][0..len]);

    return 0;
}
