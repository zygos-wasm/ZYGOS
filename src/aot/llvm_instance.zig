const std = @import("std");
const builtin = @import("builtin");
const aot = @import("../aot.zig");
const types = @import("../types.zig");
const loader = @import("loader.zig");
const instance = @import("instance.zig");
const traps = @import("../vm/traps.zig");
const module_pkg = @import("../module.zig");
const vm = @import("../vm.zig");
const llvm_relocs = @import("../jit/dispatcher/llvm_relocations.zig");

const win_temp = struct {
    extern "kernel32" fn GetTempPathA(nBufferLength: u32, lpBuffer: [*]u8) callconv(.winapi) u32;
};

/// Returns the operating-system temporary directory path without a trailing separator.
pub fn getOsTempDir(buf: *[512]u8) []const u8 {
    if (comptime builtin.os.tag == .windows) {
        const len = win_temp.GetTempPathA(@intCast(buf.len), buf);
        if (len > 0 and len < buf.len) {
            var end: usize = len;
            while (end > 0 and (buf[end - 1] == '\\' or buf[end - 1] == '/')) {
                end -= 1;
            }
            if (end > 0) return buf[0..end];
        }
        return ".";
    }
    if (std.c.getenv("TMPDIR")) |p| return std.mem.span(p);
    return "/tmp";
}

fn valueToRawBits(val: types.Value) u64 {
    return switch (val) {
        .i32 => |v| @as(u64, @as(u32, @bitCast(v))),
        .i64 => |v| @bitCast(v),
        .f32 => |v| @as(u64, @as(u32, @bitCast(v))),
        .f64 => |v| @bitCast(v),
        else => 0,
    };
}

fn armAndMapTrap(trap_code: i32) anyerror {
    if (traps.pending_trap_error) |pe| return pe;
    return switch (trap_code) {
        3 => error.EpochDeadlineExceeded,
        4 => error.CallStackExhausted,
        else => error.MemoryOutOfBounds,
    };
}

/// Dynamic loader representation for LLVM AOT compiled modules.
pub const LlvmAotInstance = struct {
    pub const Relocations = llvm_relocs;
    pub const Loader = loader.AotModuleLoader;

    dyn_lib: loader.DynLib,
    temp_file_path: []const u8,
    mapped_bytes: usize,
    allocator: std.mem.Allocator,
    function_pointers: []const *const anyopaque,
    import_relocs: llvm_relocs.LlvmImportRelocations = .{},

    /// Auto-binds imported functions from `store.active_instance` and injects `vmctx.imported_funcs`.
    pub fn bindImports(self: *LlvmAotInstance, store: *vm.Store, mod: *const module_pkg.Module, vmctx: *aot.VmContext) !void {
        const relocs = try llvm_relocs.buildLlvmImportRelocations(self.allocator, store, mod);
        self.import_relocs.deinit(self.allocator);
        self.import_relocs = relocs;
        vmctx.imported_funcs = if (self.import_relocs.ptrs.len > 0) self.import_relocs.ptrs.ptr else null;
    }

    /// Auto-binds imported functions via `linker` for standalone AOT instances without `JitDispatcher`.
    pub fn bindImportsWithLinker(
        self: *LlvmAotInstance,
        store: *vm.Store,
        linker: *const vm.Linker,
        mod: *const module_pkg.Module,
        vmctx: *aot.VmContext,
    ) !void {
        const relocs = try llvm_relocs.buildLlvmImportRelocationsWithLinker(self.allocator, store, linker, mod);
        self.import_relocs.deinit(self.allocator);
        self.import_relocs = relocs;
        vmctx.imported_funcs = if (self.import_relocs.ptrs.len > 0) self.import_relocs.ptrs.ptr else null;
    }

    pub fn invoke(self: *LlvmAotInstance, func_idx: u32, vmctx: ?*anyopaque, args: []const i64) !i64 {
        traps.enforceMonotonicRoundingMode();
        if (func_idx >= self.function_pointers.len) return error.InvalidFunctionIndex;
        const func_ptr = self.function_pointers[func_idx];

        const prev_jmp_buf = traps.active_jmp_buf;
        const prev_armed = aot.is_trap_jmp_armed;
        const prev_pending = traps.pending_trap_error;
        traps.pending_trap_error = null;
        defer {
            traps.active_jmp_buf = prev_jmp_buf;
            aot.is_trap_jmp_armed = prev_armed;
            traps.pending_trap_error = prev_pending;
        }
        aot.is_trap_jmp_armed = true;

        const setjmp_res = traps.zygosSetJmp(&traps.active_jmp_buf);
        if (setjmp_res != 0) {
            return armAndMapTrap(setjmp_res);
        }

        if (comptime builtin.cpu.arch == .x86_64) {
            var stack_buf: std.ArrayList(u64) = .empty;
            defer stack_buf.deinit(self.allocator);

            var call_args = instance.NativeCallArgs{ .func_ptr = func_ptr };
            call_args.gp[0] = @intFromPtr(vmctx);

            const gp_limit: usize = if (comptime builtin.os.tag == .windows) 4 else 6;
            for (args, 0..) |arg, i| {
                const raw: u64 = @bitCast(arg);
                if (1 + i < gp_limit) {
                    call_args.gp[1 + i] = raw;
                } else {
                    try stack_buf.append(self.allocator, raw);
                }
            }
            if (stack_buf.items.len > 0) {
                call_args.stack_ptr = stack_buf.items.ptr;
                call_args.stack_count = stack_buf.items.len;
            }
            instance.invokeNativeAbi(&call_args);
            return @bitCast(call_args.out_rax);
        }

        return switch (args.len) {
            0 => (@as(*const fn (?*anyopaque) callconv(.c) i64, @ptrCast(func_ptr)))(vmctx),
            1 => (@as(*const fn (?*anyopaque, i64) callconv(.c) i64, @ptrCast(func_ptr)))(vmctx, args[0]),
            2 => (@as(*const fn (?*anyopaque, i64, i64) callconv(.c) i64, @ptrCast(func_ptr)))(vmctx, args[0], args[1]),
            3 => (@as(*const fn (?*anyopaque, i64, i64, i64) callconv(.c) i64, @ptrCast(func_ptr)))(vmctx, args[0], args[1], args[2]),
            4 => (@as(*const fn (?*anyopaque, i64, i64, i64, i64) callconv(.c) i64, @ptrCast(func_ptr)))(vmctx, args[0], args[1], args[2], args[3]),
            5 => (@as(*const fn (?*anyopaque, i64, i64, i64, i64, i64) callconv(.c) i64, @ptrCast(func_ptr)))(vmctx, args[0], args[1], args[2], args[3], args[4]),
            6 => (@as(*const fn (?*anyopaque, i64, i64, i64, i64, i64, i64) callconv(.c) i64, @ptrCast(func_ptr)))(vmctx, args[0], args[1], args[2], args[3], args[4], args[5]),
            else => error.TooManyArguments,
        };
    }

    pub fn invokeGeneric(
        self: *LlvmAotInstance,
        func_idx: u32,
        vmctx: ?*anyopaque,
        args: []const types.Value,
        ret_type: ?types.ValType,
    ) !types.Value {
        traps.enforceMonotonicRoundingMode();
        if (func_idx >= self.function_pointers.len) return error.InvalidFunctionIndex;
        const func_ptr = self.function_pointers[func_idx];

        const prev_jmp_buf = traps.active_jmp_buf;
        const prev_armed = aot.is_trap_jmp_armed;
        const prev_pending = traps.pending_trap_error;
        traps.pending_trap_error = null;
        defer {
            traps.active_jmp_buf = prev_jmp_buf;
            aot.is_trap_jmp_armed = prev_armed;
            traps.pending_trap_error = prev_pending;
        }
        aot.is_trap_jmp_armed = true;

        const setjmp_res = traps.zygosSetJmp(&traps.active_jmp_buf);
        if (setjmp_res != 0) {
            return armAndMapTrap(setjmp_res);
        }

        if (comptime builtin.cpu.arch == .x86_64) {
            var stack_buf: std.ArrayList(u64) = .empty;
            defer stack_buf.deinit(self.allocator);

            var call_args = instance.NativeCallArgs{ .func_ptr = func_ptr };
            call_args.gp[0] = @intFromPtr(vmctx);

            if (comptime builtin.os.tag == .windows) {
                for (args, 0..) |arg, i| {
                    const raw = valueToRawBits(arg);
                    const pos = 1 + i;
                    const is_fp = (arg == .f32 or arg == .f64);
                    if (pos < 4) {
                        if (is_fp) {
                            call_args.fp[pos] = raw;
                        } else {
                            call_args.gp[pos] = raw;
                        }
                    } else {
                        try stack_buf.append(self.allocator, raw);
                    }
                }
            } else {
                var gp_idx: usize = 1;
                var fp_idx: usize = 0;
                for (args) |arg| {
                    const raw = valueToRawBits(arg);
                    const is_fp = (arg == .f32 or arg == .f64);
                    if (is_fp) {
                        if (fp_idx < 8) {
                            call_args.fp[fp_idx] = raw;
                            fp_idx += 1;
                        } else {
                            try stack_buf.append(self.allocator, raw);
                        }
                    } else if (gp_idx < 6) {
                        call_args.gp[gp_idx] = raw;
                        gp_idx += 1;
                    } else {
                        try stack_buf.append(self.allocator, raw);
                    }
                }
            }

            if (stack_buf.items.len > 0) {
                call_args.stack_ptr = stack_buf.items.ptr;
                call_args.stack_count = stack_buf.items.len;
            }

            instance.invokeNativeAbi(&call_args);

            if (ret_type) |rt| {
                return switch (rt) {
                    .i32 => .{ .i32 = @bitCast(@as(u32, @truncate(call_args.out_rax))) },
                    .i64 => .{ .i64 = @bitCast(call_args.out_rax) },
                    .f32 => .{ .f32 = @bitCast(@as(u32, @truncate(call_args.out_xmm0))) },
                    .f64 => .{ .f64 = @bitCast(call_args.out_xmm0) },
                    else => error.Unsupported,
                };
            }
            return .{ .i32 = 0 };
        }

        // Fallback C-ABI dispatch for non-x86_64 targets.
        if (ret_type == .f64 and args.len <= 2) {
            return switch (args.len) {
                0 => .{ .f64 = (@as(*const fn (?*anyopaque) callconv(.c) f64, @ptrCast(func_ptr)))(vmctx) },
                1 => .{ .f64 = (@as(*const fn (?*anyopaque, f64) callconv(.c) f64, @ptrCast(func_ptr)))(vmctx, args[0].f64) },
                2 => .{ .f64 = (@as(*const fn (?*anyopaque, f64, f64) callconv(.c) f64, @ptrCast(func_ptr)))(vmctx, args[0].f64, args[1].f64) },
                else => unreachable,
            };
        }
        if (ret_type == .f32 and args.len <= 2) {
            return switch (args.len) {
                0 => .{ .f32 = (@as(*const fn (?*anyopaque) callconv(.c) f32, @ptrCast(func_ptr)))(vmctx) },
                1 => .{ .f32 = (@as(*const fn (?*anyopaque, f32) callconv(.c) f32, @ptrCast(func_ptr)))(vmctx, args[0].f32) },
                2 => .{ .f32 = (@as(*const fn (?*anyopaque, f32, f32) callconv(.c) f32, @ptrCast(func_ptr)))(vmctx, args[0].f32, args[1].f32) },
                else => unreachable,
            };
        }
        if (ret_type == null or ret_type == .i32 or ret_type == .i64) {
            var i64_args: [6]i64 = undefined;
            if (args.len > 6) return error.TooManyArguments;
            for (args, 0..) |arg, idx| {
                i64_args[idx] = switch (arg) {
                    .i64 => |v| v,
                    .i32 => |v| @as(i64, v),
                    else => 0,
                };
            }
            const raw_res = try self.invoke(func_idx, vmctx, i64_args[0..args.len]);
            if (ret_type == null) return .{ .i32 = 0 };
            if (ret_type == .i32) return .{ .i32 = @truncate(raw_res) };
            return .{ .i64 = raw_res };
        }
        return error.Unsupported;
    }

    pub fn deinit(self: *LlvmAotInstance) void {
        self.import_relocs.deinit(self.allocator);
        self.dyn_lib.close();
        std.Io.Dir.cwd().deleteFile(std.Options.debug_io, self.temp_file_path) catch {};
        self.allocator.free(self.temp_file_path);
        self.allocator.free(self.function_pointers);
    }
};

pub fn host_trap_oob(vmctx: ?*anyopaque) callconv(.c) void {
    _ = vmctx;
    if (aot.is_trap_jmp_armed) {
        traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    }
    @trap();
}

pub fn host_trap_epoch(vmctx: ?*anyopaque) callconv(.c) void {
    _ = vmctx;
    if (aot.is_trap_jmp_armed) {
        traps.zygosLongJmp(&traps.active_jmp_buf, 3);
    }
    @trap();
}

pub fn host_trap_stack(vmctx: ?*anyopaque) callconv(.c) void {
    _ = vmctx;
    if (aot.is_trap_jmp_armed) {
        traps.zygosLongJmp(&traps.active_jmp_buf, 4);
    }
    @trap();
}

pub fn loadSignedModule(allocator: std.mem.Allocator, input_path: []const u8, trusted_public_key: [32]u8) !LlvmAotInstance {
    const header_len = 32 + 64 + @sizeOf(u64);
    const max_signed_len = 64 * 1024 * 1024 + header_len;
    const signed_bytes = try std.Io.Dir.cwd().readFileAlloc(
        std.Options.debug_io,
        input_path,
        allocator,
        .limited(max_signed_len),
    );
    defer allocator.free(signed_bytes);

    if (signed_bytes.len < header_len) return error.InvalidAotCache;

    const pub_key: [32]u8 = signed_bytes[0..32].*;
    const sig: [64]u8 = signed_bytes[32..96].*;

    if (!std.mem.eql(u8, &pub_key, &trusted_public_key)) {
        return error.UntrustedPublicKey;
    }

    const data_len_u64 = std.mem.readInt(u64, signed_bytes[96..104], .little);
    const data_len = std.math.cast(usize, data_len_u64) orelse return error.InvalidAotCache;
    if (data_len > 64 * 1024 * 1024) return error.InvalidAotCache;
    const expected_len = std.math.add(usize, header_len, data_len) catch return error.InvalidAotCache;
    if (signed_bytes.len != expected_len) return error.InvalidAotCache;

    const dll_data = signed_bytes[header_len..];

    const pub_key_struct = try std.crypto.sign.Ed25519.PublicKey.fromBytes(pub_key);
    const sig_struct = std.crypto.sign.Ed25519.Signature.fromBytes(sig);
    try sig_struct.verify(dll_data, pub_key_struct);

    const ext = if (comptime builtin.os.tag == .windows) ".dll" else if (comptime builtin.os.tag == .macos) ".dylib" else ".so";
    var tmp_dir_buf: [512]u8 = undefined;
    const tmp_dir_slice = getOsTempDir(&tmp_dir_buf);

    var abs_buf: [1024]u8 = undefined;
    var temp_path: []u8 = undefined;
    var attempts: usize = 0;
    while (true) : (attempts += 1) {
        var rand_bytes: [8]u8 = undefined;
        std.Options.debug_io.random(&rand_bytes);
        temp_path = try std.fmt.bufPrint(&abs_buf, "{s}/zygos_aot_{X}{s}", .{ tmp_dir_slice, std.mem.readInt(u64, &rand_bytes, .little), ext });
        var temp_file = std.Io.Dir.cwd().createFile(std.Options.debug_io, temp_path, .{ .exclusive = true }) catch |err| {
            if (err == error.PathAlreadyExists and attempts < 8) continue;
            return err;
        };
        defer temp_file.close(std.Options.debug_io);
        try temp_file.writeStreamingAll(std.Options.debug_io, dll_data);
        break;
    }

    errdefer std.Io.Dir.cwd().deleteFile(std.Options.debug_io, temp_path) catch {};

    const saved_path = try allocator.dupe(u8, temp_path);
    errdefer allocator.free(saved_path);

    var dyn_lib = try loader.DynLib.open(saved_path);
    errdefer dyn_lib.close();

    var func_ptr_list = std.ArrayList(*const anyopaque).empty;
    defer func_ptr_list.deinit(allocator);

    var func_idx: u32 = 0;
    while (true) {
        var sym_buf: [32]u8 = undefined;
        const sym_slice = try std.fmt.bufPrint(&sym_buf, "fn_{d}", .{func_idx});
        sym_buf[sym_slice.len] = 0;
        const sym_name: [:0]const u8 = sym_buf[0..sym_slice.len :0];
        const ptr = dyn_lib.lookup(*const anyopaque, sym_name);
        if (ptr == null) break;
        try func_ptr_list.append(allocator, ptr.?);
        func_idx += 1;
    }

    return LlvmAotInstance{
        .dyn_lib = dyn_lib,
        .temp_file_path = saved_path,
        .mapped_bytes = dll_data.len,
        .allocator = allocator,
        .function_pointers = try func_ptr_list.toOwnedSlice(allocator),
    };
}

pub fn sharedLibExt(triple_slice: []const u8) []const u8 {
    if (std.mem.indexOf(u8, triple_slice, "windows") != null) return "dll";
    if (std.mem.indexOf(u8, triple_slice, "apple") != null or std.mem.indexOf(u8, triple_slice, "darwin") != null) return "dylib";
    return "so";
}

pub fn linkObjToSharedLib(
    allocator: std.mem.Allocator,
    is_windows_target: bool,
    obj_name: []const u8,
    out_name: []const u8,
) !void {
    const argv_win = [_][]const u8{ "zig", "cc", "-shared", "-Wl,--export-all-symbols", "-o", out_name, obj_name };
    const argv_posix = [_][]const u8{ "zig", "cc", "-shared", "-o", out_name, obj_name };
    const argv: []const []const u8 = if (is_windows_target) &argv_win else &argv_posix;

    const child_environ: std.process.Environ = if (comptime builtin.os.tag == .windows)
        .{ .block = .global }
    else if (comptime builtin.link_libc) blk: {
        const posix_env = struct {
            extern var environ: [*:null]?[*:0]const u8;
        };
        break :blk .{ .block = .{ .slice = std.mem.span(posix_env.environ) } };
    } else .empty;

    var child_io = std.Io.Threaded.init(allocator, .{
        .async_limit = .nothing,
        .concurrent_limit = .nothing,
        .environ = child_environ,
    });
    defer child_io.deinit();

    const run_res = try std.process.run(allocator, child_io.io(), .{ .argv = argv });
    defer allocator.free(run_res.stdout);
    defer allocator.free(run_res.stderr);
    switch (run_res.term) {
        .exited => |code| if (code != 0) return error.LinkerFailed,
        else => return error.LinkerFailed,
    }
}

pub fn writeSignedOrRawFile(
    allocator: std.mem.Allocator,
    src_path: []const u8,
    output_path: []const u8,
    secret_key_opt: ?[64]u8,
) !void {
    const data = try std.Io.Dir.cwd().readFileAlloc(std.Options.debug_io, src_path, allocator, .limited(64 * 1024 * 1024));
    defer allocator.free(data);

    var out_file = try std.Io.Dir.cwd().createFile(std.Options.debug_io, output_path, .{});
    defer out_file.close(std.Options.debug_io);

    if (secret_key_opt) |secret_key| {
        const pair = try std.crypto.sign.Ed25519.KeyPair.fromSecretKey(.{ .bytes = secret_key });
        const sig = try pair.sign(data, null);
        var len_buf: [8]u8 = undefined;
        std.mem.writeInt(u64, &len_buf, @intCast(data.len), .little);
        try out_file.writeStreamingAll(std.Options.debug_io, &pair.public_key.bytes);
        try out_file.writeStreamingAll(std.Options.debug_io, &sig.toBytes());
        try out_file.writeStreamingAll(std.Options.debug_io, &len_buf);
    }
    try out_file.writeStreamingAll(std.Options.debug_io, data);
}
