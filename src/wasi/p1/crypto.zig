const std = @import("std");
const vm = @import("../../vm.zig");
const types = @import("../../types.zig");
const errors = @import("../../errors.zig");
const p1_types = @import("types.zig");
const fs_io = @import("fs_io.zig");
const Value = types.Value;
const Store = vm.Store;
const WasmError = errors.WasmError;
const WasiError = p1_types.WasiError;
const WasiContext = p1_types.WasiContext;
const getMemory = fs_io.getMemory;
const CryptoAlgorithm = @import("../crypto.zig").CryptoAlgorithm;

pub fn wasi_crypto_symmetric_key_generate(
    userdata: ?*anyopaque,
    allocator: std.mem.Allocator,
    store: *Store,
    args: []const Value,
    results: []Value,
) WasmError!void {
    _ = userdata;
    _ = allocator;
    const alg_id = @as(u32, @bitCast(args[0].i32));
    const handle_ptr = @as(u32, @bitCast(args[1].i32));

    const mem = getMemory(store) orelse {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
        return;
    };
    if (@as(u64, handle_ptr) + 4 > mem.len) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
        return;
    }

    const ctx_ptr = store.wasi_ctx orelse {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.badf)) };
        return;
    };
    const ctx = @as(*WasiContext, @ptrCast(@alignCast(ctx_ptr)));

    const alg = std.enums.fromInt(CryptoAlgorithm, alg_id) orelse {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
        return;
    };

    const crypto_ctx = ctx.getOrInitCryptoCtx();
    const key_id = crypto_ctx.generateSymmetricKey(alg) catch |err| {
        const werr: WasiError = if (err == error.InvalidAlgorithm) .inval else .io;
        results[0] = .{ .i32 = @intCast(@backingInt(werr)) };
        return;
    };

    std.mem.writeInt(u32, mem[handle_ptr..][0..4], key_id, .little);
    results[0] = .{ .i32 = @intCast(@backingInt(WasiError.success)) };
}

pub fn wasi_crypto_symmetric_state_encrypt(
    userdata: ?*anyopaque,
    allocator: std.mem.Allocator,
    store: *Store,
    args: []const Value,
    results: []Value,
) WasmError!void {
    _ = userdata;
    _ = allocator;
    const key_id = @as(u32, @bitCast(args[0].i32));
    const in_ptr = @as(u32, @bitCast(args[1].i32));
    const in_len = @as(u32, @bitCast(args[2].i32));
    const out_ptr = @as(u32, @bitCast(args[3].i32));

    const mem = getMemory(store) orelse {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
        return;
    };
    const ctx_ptr = store.wasi_ctx orelse {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.badf)) };
        return;
    };
    const ctx = @as(*WasiContext, @ptrCast(@alignCast(ctx_ptr)));

    if (@as(u64, in_ptr) + @as(u64, in_len) > mem.len) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
        return;
    }
    const out_total: u64 = 12 + @as(u64, in_len) + 16;
    if (@as(u64, out_ptr) + out_total > mem.len) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.nospc)) };
        return;
    }

    var nonce: [12]u8 = undefined;
    std.Io.Threaded.global_single_threaded.io().random(&nonce);
    const out_off: usize = out_ptr;
    @memcpy(mem[out_off .. out_off + 12], &nonce);
    var tag: [16]u8 = undefined;

    const crypto_ctx = ctx.getOrInitCryptoCtx();
    crypto_ctx.encryptAes256Gcm(
        key_id,
        nonce,
        mem[in_ptr .. in_ptr + in_len],
        mem[out_off + 12 .. out_off + 12 + in_len],
        &tag,
    ) catch {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
        return;
    };
    @memcpy(mem[out_off + 12 + in_len .. out_off + 12 + in_len + 16], &tag);
    results[0] = .{ .i32 = @intCast(@backingInt(WasiError.success)) };
}

pub fn wasi_crypto_symmetric_state_decrypt(
    userdata: ?*anyopaque,
    allocator: std.mem.Allocator,
    store: *Store,
    args: []const Value,
    results: []Value,
) WasmError!void {
    _ = userdata;
    _ = allocator;
    const key_id = @as(u32, @bitCast(args[0].i32));
    const in_ptr = @as(u32, @bitCast(args[1].i32));
    const in_len = @as(u32, @bitCast(args[2].i32));
    const out_ptr = @as(u32, @bitCast(args[3].i32));

    const mem = getMemory(store) orelse {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
        return;
    };
    const ctx_ptr = store.wasi_ctx orelse {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.badf)) };
        return;
    };
    const ctx = @as(*WasiContext, @ptrCast(@alignCast(ctx_ptr)));

    if (in_len < 28 or @as(u64, in_ptr) + @as(u64, in_len) > mem.len) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
        return;
    }
    const pt_len = in_len - 28;
    if (@as(u64, out_ptr) + @as(u64, pt_len) > mem.len) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.nospc)) };
        return;
    }

    const in_off: usize = in_ptr;
    const nonce = mem[in_off..][0..12].*;
    const tag = mem[in_off + 12 + pt_len ..][0..16].*;
    const crypto_ctx = ctx.getOrInitCryptoCtx();
    crypto_ctx.decryptAes256Gcm(
        key_id,
        nonce,
        mem[in_off + 12 .. in_off + 12 + pt_len],
        tag,
        mem[out_ptr .. out_ptr + pt_len],
    ) catch {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.perm)) };
        return;
    };
    results[0] = .{ .i32 = @intCast(@backingInt(WasiError.success)) };
}

pub fn defineWasiCrypto(allocator: std.mem.Allocator, store: *Store, linker: *vm.Linker) !void {
    var r1 = [_]types.ValType{.i32};
    var p2 = [_]types.ValType{ .i32, .i32 };
    const type_i32_2_i32 = types.FuncType{ .params = &p2, .results = &r1 };
    var p4 = [_]types.ValType{ .i32, .i32, .i32, .i32 };
    const type_i32_4_i32 = types.FuncType{ .params = &p4, .results = &r1 };

    const f_keygen = try vm.createHostFunction(allocator, store, type_i32_2_i32, wasi_crypto_symmetric_key_generate, null);
    const f_enc = try vm.createHostFunction(allocator, store, type_i32_4_i32, wasi_crypto_symmetric_state_encrypt, null);
    const f_dec = try vm.createHostFunction(allocator, store, type_i32_4_i32, wasi_crypto_symmetric_state_decrypt, null);

    const mods = [_][]const u8{ "wasi_ephemeral_crypto", "wasi_crypto" };
    for (mods) |mod| {
        try linker.define(mod, "symmetric_key_generate", .{ .func = f_keygen });
        try linker.define(mod, "symmetric_state_encrypt", .{ .func = f_enc });
        try linker.define(mod, "symmetric_state_decrypt", .{ .func = f_dec });
    }
}

pub fn defineWasiCloud(allocator: std.mem.Allocator, store: *Store, linker: *vm.Linker) !void {
    var r1 = [_]types.ValType{.i32};
    var p2 = [_]types.ValType{ .i32, .i32 };
    const type_i32_2_i32 = types.FuncType{ .params = &p2, .results = &r1 };
    var p4 = [_]types.ValType{ .i32, .i32, .i32, .i32 };
    const type_i32_4_i32 = types.FuncType{ .params = &p4, .results = &r1 };

    const handlers = struct {
        fn kvGet(u: ?*anyopaque, a: std.mem.Allocator, s: *Store, args: []const Value, res: []Value) WasmError!void {
            _ = u;
            _ = a;
            const mem = getMemory(s) orelse {
                res[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
                return;
            };
            const key_ptr = @as(u32, @bitCast(args[0].i32));
            const key_len = @as(u32, @bitCast(args[1].i32));
            const out_ptr = @as(u32, @bitCast(args[2].i32));
            const out_cap = @as(u32, @bitCast(args[3].i32));
            if (@as(u64, key_ptr) + @as(u64, key_len) > mem.len or @as(u64, out_ptr) + @as(u64, out_cap) > mem.len) {
                res[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
                return;
            }
            const ctx_ptr = s.wasi_ctx orelse {
                res[0] = .{ .i32 = @intCast(@backingInt(WasiError.badf)) };
                return;
            };
            const ctx = @as(*WasiContext, @ptrCast(@alignCast(ctx_ptr)));
            const key = mem[key_ptr .. key_ptr + key_len];
            const kv = ctx.getOrInitKvEngine();
            if (kv.get(key, mem[out_ptr .. out_ptr + out_cap])) |_| {
                res[0] = .{ .i32 = @intCast(@backingInt(WasiError.success)) };
                return;
            }
            res[0] = .{ .i32 = @intCast(@backingInt(WasiError.noent)) };
        }

        fn kvSet(u: ?*anyopaque, a: std.mem.Allocator, s: *Store, args: []const Value, res: []Value) WasmError!void {
            _ = u;
            _ = a;
            const mem = getMemory(s) orelse {
                res[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
                return;
            };
            const key_ptr = @as(u32, @bitCast(args[0].i32));
            const key_len = @as(u32, @bitCast(args[1].i32));
            const val_ptr = @as(u32, @bitCast(args[2].i32));
            const val_len = @as(u32, @bitCast(args[3].i32));
            if (@as(u64, key_ptr) + @as(u64, key_len) > mem.len or @as(u64, val_ptr) + @as(u64, val_len) > mem.len) {
                res[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
                return;
            }
            const ctx_ptr = s.wasi_ctx orelse {
                res[0] = .{ .i32 = @intCast(@backingInt(WasiError.badf)) };
                return;
            };
            const ctx = @as(*WasiContext, @ptrCast(@alignCast(ctx_ptr)));
            const kv = ctx.getOrInitKvEngine();
            kv.set(mem[key_ptr .. key_ptr + key_len], mem[val_ptr .. val_ptr + val_len]) catch {
                res[0] = .{ .i32 = @intCast(@backingInt(WasiError.nomem)) };
                return;
            };
            res[0] = .{ .i32 = @intCast(@backingInt(WasiError.success)) };
        }

        fn blobGetContainer(u: ?*anyopaque, a: std.mem.Allocator, s: *Store, args: []const Value, res: []Value) WasmError!void {
            _ = u;
            _ = a;
            const mem = getMemory(s) orelse {
                res[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
                return;
            };
            const name_ptr = @as(u32, @bitCast(args[0].i32));
            const name_len = @as(u32, @bitCast(args[1].i32));
            if (name_len == 0 or @as(u64, name_ptr) + @as(u64, name_len) > mem.len) {
                res[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
                return;
            }
            const ctx_ptr = s.wasi_ctx orelse {
                res[0] = .{ .i32 = @intCast(@backingInt(WasiError.badf)) };
                return;
            };
            const ctx = @as(*WasiContext, @ptrCast(@alignCast(ctx_ptr)));
            const container_name = mem[name_ptr .. name_ptr + name_len];
            const bs = ctx.getOrInitBlobEngine();
            if (bs.getContainerId(container_name)) |cid| {
                res[0] = .{ .i32 = cid };
                return;
            }
            res[0] = .{ .i32 = -@as(i32, @intCast(@backingInt(WasiError.noent))) };
        }
    };

    const f_get = try vm.createHostFunction(allocator, store, type_i32_4_i32, handlers.kvGet, null);
    const f_set = try vm.createHostFunction(allocator, store, type_i32_4_i32, handlers.kvSet, null);
    const f_container = try vm.createHostFunction(allocator, store, type_i32_2_i32, handlers.blobGetContainer, null);

    try linker.define("wasi:keyvalue/readwrite", "get", .{ .func = f_get });
    try linker.define("wasi:keyvalue/readwrite", "set", .{ .func = f_set });
    try linker.define("wasi:blobstore/blobstore", "get-container", .{ .func = f_container });
}
