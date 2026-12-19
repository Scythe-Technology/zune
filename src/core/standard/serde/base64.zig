const std = @import("std");
const luau = @import("luau");

const Zune = @import("zune");

const Scripting = Zune.Runtime.Scripting;

const Codec = @import("codec.zig");

const VM = luau.VM;

fn destWindow(L: *VM.lua.State, need: usize) ![]u8 {
    const dest = try Scripting.getWritable(L, 1);
    const dest_offset = try L.Zcheckvalue(u32, 2, null);
    if (dest_offset > dest.len)
        return L.Zerror("access out of bounds");
    if (dest.len - dest_offset < need)
        return L.Zerror("no space");

    return dest[dest_offset..][0..need];
}

const MAX_ENCODE_INPUT_LEN: u64 = (@min(@as(u64, std.math.maxInt(u53)), @as(u64, std.math.maxInt(usize))) / 4) * 3;

pub fn lua_calcSize(L: *VM.lua.State) !i32 {
    const len = try L.Zcheckvalue(u53, 1, null);
    if (len > MAX_ENCODE_INPUT_LEN)
        return L.Zerror("no space");
    const size: u53 = @intCast(std.base64.standard.Encoder.calcSize(@intCast(len)));
    L.pushnumber(@floatFromInt(size));
    return 1;
}

pub fn lua_encode(L: *VM.lua.State) !i32 {
    const src = try Codec.sourceWindow(L);
    if (src.len > MAX_ENCODE_INPUT_LEN)
        return L.Zerror("no space");
    const need = std.base64.standard.Encoder.calcSize(src.len);
    const dest = try destWindow(L, need);
    const encoded = std.base64.standard.Encoder.encode(dest, src);
    L.pushnumber(@floatFromInt(@as(u53, @intCast(encoded.len))));
    return 1;
}

pub fn lua_decode(L: *VM.lua.State) !i32 {
    const src = try Codec.sourceWindow(L);
    const need = try std.base64.standard.Decoder.calcSizeForSlice(src);
    if (need > std.math.maxInt(u53))
        return L.Zerror("no space");
    const dest = try destWindow(L, need);
    try std.base64.standard.Decoder.decode(dest, src);
    L.pushnumber(@floatFromInt(@as(u53, @intCast(need))));
    return 1;
}
