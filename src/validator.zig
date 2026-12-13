const std = @import("std");
pub const types = @import("types.zig");
pub const opcodes = @import("opcodes.zig");
pub const errors = @import("errors.zig");
pub const module = @import("module.zig");
pub const val_types = @import("validator/types.zig");
pub const module_validator = @import("validator/module_validator.zig");
pub const func_validator = @import("validator/func_validator.zig");
pub const opcodes_core = @import("validator/opcodes_core.zig");
pub const opcodes_simd_atomic = @import("validator/opcodes_simd_atomic.zig");
pub const opcodes_gc_misc = @import("validator/opcodes_gc_misc.zig");
pub const concurrent = @import("validator/concurrent.zig");

pub const StackMeta = val_types.StackMeta;
pub const StackVal = val_types.StackVal;
pub const ControlFrame = val_types.ControlFrame;
pub const ValType = types.ValType;
pub const RefType = types.RefType;
pub const Opcode = opcodes.Opcode;
pub const WasmError = errors.WasmError;
pub const Module = module.Module;

pub const Validator = struct {
    allocator: std.mem.Allocator,
    module: *const Module,
    sig_cache: ?*const concurrent.LockFreeSigCache = null,
    stack_meta: std.ArrayList(StackMeta) = .empty,

    pub fn init(allocator: std.mem.Allocator, mod: *const Module) Validator {
        return .{
            .allocator = allocator,
            .module = mod,
        };
    }

    pub fn initWithCache(allocator: std.mem.Allocator, mod: *const Module, sig_cache: ?*const concurrent.LockFreeSigCache) Validator {
        return .{
            .allocator = allocator,
            .module = mod,
            .sig_cache = sig_cache,
        };
    }

    pub fn peekMeta(self: *const Validator, idx: usize) StackMeta {
        if (idx < self.stack_meta.items.len) return self.stack_meta.items[idx];
        return .{};
    }

    pub fn shrinkStack(self: *Validator, type_stack: *std.ArrayList(ValType), len: usize) void {
        type_stack.shrinkRetainingCapacity(len);
        if (self.stack_meta.items.len > len) {
            self.stack_meta.shrinkRetainingCapacity(len);
        }
    }

    pub fn pushTypeEx(self: *Validator, type_stack: *std.ArrayList(ValType), vt: ValType, meta: types.RefMeta, is_poly: bool) WasmError!void {
        while (self.stack_meta.items.len < type_stack.items.len) {
            try self.stack_meta.append(self.allocator, .{});
        }
        try type_stack.append(self.allocator, vt);
        try self.stack_meta.append(self.allocator, .{ .meta = meta, .is_poly = is_poly });
    }

    pub fn pushTypesWithMetas(
        self: *Validator,
        type_stack: *std.ArrayList(ValType),
        vals: []const ValType,
        metas: []const types.RefMeta,
    ) WasmError!void {
        for (vals, 0..) |vt, i| {
            const m = if (i < metas.len) types.RefMeta.resolve(vt, metas[i]) else types.RefMeta.fromValType(vt);
            try self.pushTypeEx(type_stack, vt, m, false);
        }
    }

    pub fn validate(self: *Validator) WasmError!void {
        const start_time = @import("debug/telemetry.zig").getNsTimestamp();

        if (self.module.is_component) {
            if (self.module.component) |comp| {
                for (comp.modules.items) |nested_mod| {
                    var val = Validator.init(self.allocator, nested_mod);
                    try val.validate();
                }
            }
            return;
        }

        try self.validateTypes();
        try module_validator.validateImports(self.module);
        if (self.module.functions.len != self.module.codes.len) return error.ValidationError;
        if (self.module.data_count) |dc| {
            if (dc != self.module.datas.len) return error.MalformedSection;
        }
        try self.validateMemoryCount();
        try self.validateMemories();
        try self.validateTables();
        try self.validateStart();
        try self.validateTags();
        try module_validator.validateExports(self.allocator, self.module);
        try module_validator.validateTableInits(self.allocator, self.module);
        try module_validator.validateGlobals(self.allocator, self.module);
        try module_validator.validateDatas(self.allocator, self.module);
        try module_validator.validateElements(self.allocator, self.module);

        const count = self.module.codes.len;
        const num_cpus = std.Thread.getCpuCount() catch 1;
        const thread_count = @min(num_cpus, @min(@as(usize, 8), count / 16 + 1));

        if (!@import("builtin").single_threaded and thread_count > 1 and count > 16) {
            var ts_alloc = module.ThreadSafeAllocator{ .child = self.allocator };
            const safe_alloc = ts_alloc.allocator();

            var sig_cache = try concurrent.LockFreeSigCache.init(self.allocator, self.module);
            defer sig_cache.deinit();

            const PoolCtx = struct {
                allocator: std.mem.Allocator,
                mod: *const Module,
                cache: *const concurrent.LockFreeSigCache,

                fn validateOne(raw_ctx: *anyopaque, idx: usize) WasmError!void {
                    const ctx: *@This() = @ptrCast(@alignCast(raw_ctx));
                    var worker_val = Validator.initWithCache(ctx.allocator, ctx.mod, ctx.cache);
                    try worker_val.validateFunction(idx, ctx.mod.codes[idx]);
                }
            };

            var pool_ctx = PoolCtx{
                .allocator = safe_alloc,
                .mod = self.module,
                .cache = &sig_cache,
            };
            try concurrent.ValidatorThreadPool.runParallel(self.allocator, thread_count, count, &pool_ctx, PoolCtx.validateOne);
        } else {
            for (self.module.codes, 0..) |code, i| {
                try self.validateFunction(i, code);
            }
        }

        const duration = @import("debug/telemetry.zig").getNsTimestamp() - start_time;
        _ = @import("debug/telemetry.zig").global_validation_time_ns.fetchAdd(@intCast(duration), .monotonic);
    }

    pub inline fn validateTypes(self: *const Validator) WasmError!void {
        return module_validator.validateTypes(self.module);
    }

    pub inline fn validateMemoryCount(self: *const Validator) WasmError!void {
        return module_validator.validateMemoryCount(self.module);
    }

    pub inline fn validateMemories(self: *const Validator) WasmError!void {
        return module_validator.validateMemories(self.module);
    }

    pub inline fn validateTables(self: *const Validator) WasmError!void {
        return module_validator.validateTables(self.module);
    }

    pub inline fn validateTags(self: *const Validator) WasmError!void {
        return module_validator.validateTags(self.module);
    }

    pub inline fn validateStart(self: *const Validator) WasmError!void {
        return module_validator.validateStart(self.module);
    }

    pub inline fn hasMemory(self: *const Validator) bool {
        return module_validator.hasMemory(self.module);
    }

    pub inline fn getFuncType(self: *const Validator, func_idx: u32) WasmError!types.FuncType {
        if (self.sig_cache) |cache| return cache.resolveFuncType(func_idx);
        return module_validator.getFuncType(self.module, func_idx);
    }

    pub inline fn getFuncTypeIdx(self: *const Validator, func_idx: u32) WasmError!u32 {
        if (self.sig_cache) |cache| return cache.resolveFuncTypeIdx(func_idx);
        return module_validator.getFuncTypeIdx(self.module, func_idx);
    }

    pub inline fn getBlockTypeSig(self: *const Validator, block_type: types.BlockType) WasmError!types.FuncType {
        return module_validator.getBlockTypeSig(self.module, block_type);
    }

    pub inline fn getGlobalType(self: *const Validator, global_idx: u32) WasmError!module.GlobalType {
        return module_validator.getGlobalType(self.module, global_idx);
    }

    pub inline fn getMemoryType(self: *const Validator, mem_idx: u32) WasmError!module.MemoryType {
        return module_validator.getMemoryType(self.module, mem_idx);
    }

    pub inline fn getTagType(self: *const Validator, tag_idx: u32) WasmError!types.FuncType {
        return module_validator.getTagType(self.module, tag_idx);
    }

    pub inline fn getTableRefType(self: *const Validator, table_idx: u32) WasmError!types.RefType {
        return module_validator.getTableRefType(self.module, table_idx);
    }

    pub inline fn getTableRefMeta(self: *const Validator, table_idx: u32) WasmError!types.RefMeta {
        return module_validator.getTableRefMeta(self.module, table_idx);
    }

    pub inline fn popTypeEx(self: *Validator, type_stack: *std.ArrayList(ValType), current_frame: anytype) WasmError!StackVal {
        return func_validator.popTypeEx(self, type_stack, current_frame);
    }

    pub inline fn popExpectedEx(self: *Validator, type_stack: *std.ArrayList(ValType), current_frame: anytype, expected: ValType, expected_meta: types.RefMeta) WasmError!void {
        return func_validator.popExpectedEx(self, type_stack, current_frame, expected, expected_meta);
    }

    pub inline fn popType(self: *Validator, type_stack: *std.ArrayList(ValType), current_frame: anytype) WasmError!ValType {
        return func_validator.popType(self, type_stack, current_frame);
    }

    pub inline fn popExpected(self: *Validator, type_stack: *std.ArrayList(ValType), current_frame: anytype, expected: ValType) WasmError!void {
        return func_validator.popExpected(self, type_stack, current_frame, expected);
    }

    pub inline fn validateFunction(self: *Validator, func_idx: usize, code: module.FuncBody) WasmError!void {
        return func_validator.validateFunction(self, func_idx, code);
    }
};

test {
    _ = concurrent;
}
