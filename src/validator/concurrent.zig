const std = @import("std");
const builtin = @import("builtin");
const types = @import("../types.zig");
const errors = @import("../errors.zig");
const module = @import("../module.zig");

const WasmError = errors.WasmError;
const Module = module.Module;

const INVALID_TYPE_IDX: u32 = std.math.maxInt(u32);

/// Lock-free type and function-signature resolution table shared across worker threads
/// during concurrent validation. Uses acquire/release atomic loads and @cmpxchgStrong.
pub const LockFreeSigCache = struct {
    allocator: std.mem.Allocator,
    mod: *const Module,
    type_ptrs: []std.atomic.Value(usize),
    func_type_indices: []std.atomic.Value(u32),
    imported_func_count: u32,
    imported_func_types: []const u32,

    pub fn init(allocator: std.mem.Allocator, mod: *const Module) WasmError!LockFreeSigCache {
        const type_ptrs = try allocator.alloc(std.atomic.Value(usize), mod.types.len);
        errdefer allocator.free(type_ptrs);
        for (type_ptrs) |*slot| {
            slot.* = std.atomic.Value(usize).init(0);
        }

        var imp_count: u32 = 0;
        for (mod.imports) |imp| {
            if (imp.desc == .func) imp_count += 1;
        }

        const total_funcs: usize = @as(usize, imp_count) + mod.functions.len;
        const func_type_indices = try allocator.alloc(std.atomic.Value(u32), total_funcs);
        errdefer allocator.free(func_type_indices);
        for (func_type_indices) |*slot| {
            slot.* = std.atomic.Value(u32).init(INVALID_TYPE_IDX);
        }

        const imp_types = try allocator.alloc(u32, imp_count);
        errdefer allocator.free(imp_types);
        var idx: usize = 0;
        for (mod.imports) |imp| {
            if (imp.desc == .func) {
                imp_types[idx] = imp.desc.func;
                idx += 1;
            }
        }

        return .{
            .allocator = allocator,
            .mod = mod,
            .type_ptrs = type_ptrs,
            .func_type_indices = func_type_indices,
            .imported_func_count = imp_count,
            .imported_func_types = imp_types,
        };
    }

    pub fn deinit(self: *LockFreeSigCache) void {
        self.allocator.free(self.imported_func_types);
        self.allocator.free(self.func_type_indices);
        self.allocator.free(self.type_ptrs);
    }

    pub fn resolveFuncTypeIdx(self: *const LockFreeSigCache, func_idx: u32) WasmError!u32 {
        if (func_idx >= self.func_type_indices.len) return error.ValidationError;
        const cached = self.func_type_indices[func_idx].load(.acquire);
        if (cached != INVALID_TYPE_IDX) return cached;

        const resolved: u32 = if (func_idx < self.imported_func_count)
            self.imported_func_types[func_idx]
        else
            self.mod.functions[func_idx - self.imported_func_count];

        if (resolved >= self.mod.types.len) return error.ValidationError;
        _ = self.func_type_indices[func_idx].cmpxchgStrong(INVALID_TYPE_IDX, resolved, .acq_rel, .acquire);
        return resolved;
    }

    pub fn resolveType(self: *const LockFreeSigCache, type_idx: u32) WasmError!types.FuncType {
        if (type_idx >= self.type_ptrs.len) return error.ValidationError;
        const ptr_val = self.type_ptrs[type_idx].load(.acquire);
        if (ptr_val != 0) {
            const ft_ptr: *const types.FuncType = @ptrFromInt(ptr_val);
            return ft_ptr.*;
        }

        const ft_ptr: *const types.FuncType = switch (self.mod.types[type_idx].def) {
            .func => |*f| f,
            else => return error.ValidationError,
        };
        const addr = @intFromPtr(ft_ptr);
        _ = self.type_ptrs[type_idx].cmpxchgStrong(0, addr, .acq_rel, .acquire);
        return ft_ptr.*;
    }

    pub fn resolveFuncType(self: *const LockFreeSigCache, func_idx: u32) WasmError!types.FuncType {
        const type_idx = try self.resolveFuncTypeIdx(func_idx);
        return self.resolveType(type_idx);
    }
};

/// Fixed-worker thread pool with dynamic atomic work-stealing over validation items.
pub const ValidatorThreadPool = struct {
    pub fn runParallel(
        allocator: std.mem.Allocator,
        thread_count: usize,
        total_items: usize,
        ctx_ptr: *anyopaque,
        worker_fn: *const fn (ctx: *anyopaque, item_idx: usize) WasmError!void,
    ) WasmError!void {
        if (total_items == 0) return;

        const WorkerShared = struct {
            next_idx: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
            has_error: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
            first_error: WasmError = error.ValidationError,
            err_lock: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
            total: usize,
            ctx: *anyopaque,
            func: *const fn (ctx: *anyopaque, item_idx: usize) WasmError!void,

            fn recordError(self: *@This(), err: WasmError) void {
                while (self.err_lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {}
                defer self.err_lock.store(0, .release);
                if (self.has_error.load(.monotonic) == 0) {
                    self.first_error = err;
                    self.has_error.store(1, .release);
                }
            }

            fn workerMain(self: *@This()) void {
                while (true) {
                    if (self.has_error.load(.acquire) != 0) return;
                    const idx = self.next_idx.fetchAdd(1, .monotonic);
                    if (idx >= self.total) return;
                    self.func(self.ctx, idx) catch |err| {
                        self.recordError(err);
                        return;
                    };
                }
            }
        };

        var shared = WorkerShared{
            .total = total_items,
            .ctx = ctx_ptr,
            .func = worker_fn,
        };

        if (comptime builtin.single_threaded) {
            shared.workerMain();
        } else {
            const workers = try allocator.alloc(std.Thread, thread_count);
            defer allocator.free(workers);

            var spawned: usize = 0;
            for (0..thread_count) |_| {
                if (std.Thread.spawn(.{}, WorkerShared.workerMain, .{&shared})) |t| {
                    workers[spawned] = t;
                    spawned += 1;
                } else |_| {
                    break;
                }
            }

            // Calling thread participates in work draining so fallback to 0 spawned threads still finishes cleanly.
            shared.workerMain();

            for (workers[0..spawned]) |w| {
                w.join();
            }
        }

        if (shared.has_error.load(.acquire) != 0) {
            return shared.first_error;
        }
    }
};

test "LockFreeSigCache atomic concurrent resolution and validation thread pool" {
    const allocator = std.testing.allocator;
    const Validator = @import("../validator.zig").Validator;

    var wasm = std.ArrayList(u8).empty;
    defer wasm.deinit(allocator);
    try wasm.appendSlice(allocator, &.{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00 });
    // Type section: 1 type (i32) -> i32
    try wasm.appendSlice(allocator, &.{ 0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F });
    // Function section: 24 functions referencing type 0
    const fn_count: u8 = 24;
    try wasm.appendSlice(allocator, &.{ 0x03, fn_count + 1, fn_count });
    for (0..fn_count) |_| try wasm.append(allocator, 0x00);
    // Code section: each body = len 4, 0 locals, local.get 0, end
    const body_size: usize = @as(usize, fn_count) * 5;
    try wasm.append(allocator, 0x0A);
    try wasm.append(allocator, @intCast(body_size + 1));
    try wasm.append(allocator, fn_count);
    for (0..fn_count) |_| {
        try wasm.appendSlice(allocator, &.{ 0x04, 0x00, 0x20, 0x00, 0x0B });
    }

    var dec = @import("../decoder.zig").Decoder.init(wasm.items);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var sig_cache = try LockFreeSigCache.init(allocator, &mod);
    defer sig_cache.deinit();

    const Probe = struct {
        cache: *const LockFreeSigCache,
        fn run(ctx: *anyopaque, idx: usize) WasmError!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const ft = try self.cache.resolveFuncType(@intCast(idx));
            if (ft.params.len != 1 or ft.results.len != 1) return error.ValidationError;
        }
    };
    var probe = Probe{ .cache = &sig_cache };
    try ValidatorThreadPool.runParallel(allocator, 4, fn_count, &probe, Probe.run);

    var val = Validator.init(allocator, &mod);
    try val.validate();
}
