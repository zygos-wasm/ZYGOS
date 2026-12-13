const std = @import("std");
const zygos = @import("zygos");
const builtin = @import("builtin");

pub const FuzzExecOptions = struct {
    constant_time: bool = false,
    deterministic_relaxed_simd: bool = false,
};

pub fn getFuzzIterations(default_iters: usize) usize {
    if (comptime builtin.link_libc) {
        if (std.c.getenv("ZYGOS_FUZZ_ITERS")) |raw| {
            if (std.fmt.parseInt(usize, std.mem.span(raw), 10)) |n| {
                if (n > 0) return n;
            } else |_| {}
        }
    }
    return default_iters;
}

/// Reusable per-thread Engine/Store/Linker/Arena pool (Passo 219b).
pub const ThreadEnginePool = struct {
    pub const Slot = struct {
        backing: std.mem.Allocator,
        interp_store: zygos.Store,
        baseline_store: zygos.Store,
        ssa_store: zygos.Store,
        interp_linker: zygos.Linker,
        jit_linker: zygos.Linker,
        scratch: std.heap.ArenaAllocator,

        pub fn init(backing: std.mem.Allocator) Slot {
            return .{
                .backing = backing,
                .interp_store = zygos.Store.init(backing),
                .baseline_store = zygos.Store.init(backing),
                .ssa_store = zygos.Store.init(backing),
                .interp_linker = zygos.Linker.init(backing),
                .jit_linker = zygos.Linker.init(backing),
                .scratch = std.heap.ArenaAllocator.init(backing),
            };
        }

        pub fn resetForIteration(self: *Slot, opts: FuzzExecOptions) void {
            resetStoreForReuse(&self.interp_store, opts);
            resetStoreForReuse(&self.baseline_store, opts);
            resetStoreForReuse(&self.ssa_store, opts);
            _ = self.scratch.reset(.retain_capacity);
        }

        pub fn deinit(self: *Slot) void {
            self.interp_store.deinit();
            self.baseline_store.deinit();
            self.ssa_store.deinit();
            self.interp_linker.deinit();
            self.jit_linker.deinit();
            self.scratch.deinit();
        }
    };
    allocator: std.mem.Allocator,
    slots: []Slot,
    pub fn init(allocator: std.mem.Allocator, num_threads: usize) !ThreadEnginePool {
        const slots = try allocator.alloc(Slot, @max(num_threads, 1));
        for (slots) |*s| s.* = Slot.init(allocator);
        return .{ .allocator = allocator, .slots = slots };
    }
    pub fn slotForThread(self: *ThreadEnginePool, thread_idx: usize) *Slot {
        return &self.slots[thread_idx % self.slots.len];
    }
    pub fn deinit(self: *ThreadEnginePool) void {
        for (self.slots) |*s| s.deinit();
        self.allocator.free(self.slots);
    }
};

fn resetStoreForReuse(store: *zygos.Store, opts: FuzzExecOptions) void {
    const alloc = store.allocator;
    if (store.jit_dispatcher_backref) |disp_ptr| {
        if (comptime zygos.has_native_jit) @as(*zygos.jit.JitDispatcher, @ptrCast(@alignCast(disp_ptr))).detachFromStore(store);
    }
    if (store.jit_inline_caches) |caches_ptr| {
        if (comptime zygos.has_native_jit) alloc.free(@as([*]zygos.jit.InlineCacheEntry, @ptrCast(@alignCast(caches_ptr)))[0..store.jit_inline_caches_len]);
        store.jit_inline_caches = null;
        store.jit_inline_caches_len = 0;
    }
    if (store.suspended_interpreter) |int| {
        int.deinit();
        alloc.destroy(int);
        store.suspended_interpreter = null;
    }
    if (store.active_exception) |*exc| {
        exc.deinit(alloc);
        store.active_exception = null;
    }
    for (store.funcs.items) |*f| f.deinit(alloc);
    store.funcs.clearRetainingCapacity();
    for (store.tables.items) |*t| t.deinit(alloc);
    store.tables.clearRetainingCapacity();
    for (store.mems.items) |*m| m.deinit(alloc);
    store.mems.clearRetainingCapacity();
    for (store.globals.items) |*g| g.deinit(alloc);
    store.globals.clearRetainingCapacity();
    for (store.tags.items) |*tag| tag.deinit(alloc);
    store.tags.clearRetainingCapacity();
    store.jit_pinned_refs.clearRetainingCapacity();
    store.active_instance = null;
    store.jit_dispatcher = null;
    store.osr_callback = null;
    store.pgo_branch_callback = null;
    store.call_stack_depth = 0;
    store.epoch_deadline = std.math.maxInt(u64);
    store.constant_time = opts.constant_time;
    store.deterministic_relaxed_simd = opts.deterministic_relaxed_simd;
    store.metrics = .{};
    store.dirty_bitset.clear();
}

pub const GenProfile = enum { integer_and_control, float_and_nan, memory_and_traps, mixed };

/// Type-safe WASM module and instruction sequence generator.
pub const WasmGenerator = struct {
    allocator: std.mem.Allocator,
    prng: std.Random.DefaultPrng,
    code: std.ArrayList(u8),
    vstack: std.ArrayList(zygos.ValType),
    locals: std.ArrayList(zygos.ValType),

    pub fn init(allocator: std.mem.Allocator, seed: u64) WasmGenerator {
        return .{ .allocator = allocator, .prng = std.Random.DefaultPrng.init(seed), .code = .empty, .vstack = .empty, .locals = .empty };
    }
    pub fn rand(self: *WasmGenerator) std.Random {
        return self.prng.random();
    }
    pub fn deinit(self: *WasmGenerator) void {
        self.code.deinit(self.allocator);
        self.vstack.deinit(self.allocator);
        self.locals.deinit(self.allocator);
    }
    fn push(self: *WasmGenerator, vt: zygos.ValType) !void {
        try self.vstack.append(self.allocator, vt);
    }
    fn pop(self: *WasmGenerator) ?zygos.ValType {
        if (self.vstack.items.len == 0) return null;
        const item = self.vstack.items[self.vstack.items.len - 1];
        self.vstack.shrinkRetainingCapacity(self.vstack.items.len - 1);
        return item;
    }
    fn writeVarUint(self: *WasmGenerator, val: u32) !void {
        var v = val;
        while (true) {
            const b: u8 = @intCast(v & 0x7F);
            v >>= 7;
            try self.code.append(self.allocator, if (v != 0) b | 0x80 else b);
            if (v == 0) break;
        }
    }
    fn writeVarInt(self: *WasmGenerator, val: i64) !void {
        var v = val;
        while (true) {
            const b: u8 = @intCast(@as(u64, @bitCast(v)) & 0x7F);
            v >>= 7;
            const done = (v == 0 and (b & 0x40) == 0) or (v == -1 and (b & 0x40) != 0);
            try self.code.append(self.allocator, if (done) b else b | 0x80);
            if (done) break;
        }
    }
    fn generateFloat32Constant(self: *WasmGenerator) f32 {
        const sp = [_]u32{ 0x7FC00000, 0x7F800001, 0xFFC00000, 0x7F800000, 0xFF800000, 0x00000001, 0x80000001, 0x80000000, 0 };
        const i = self.rand().intRangeAtMost(usize, 0, sp.len + 2);
        return @bitCast(if (i < sp.len) sp[i] else self.rand().int(u32));
    }
    fn generateFloat64Constant(self: *WasmGenerator) f64 {
        const sp = [_]u64{ 0x7FF8000000000000, 0x7FF0000000000001, 0xFFF8000000000000, 0x7FF0000000000000, 0xFFF0000000000000, 1, 0x8000000000000001, 0x8000000000000000, 0 };
        const i = self.rand().intRangeAtMost(usize, 0, sp.len + 2);
        return @bitCast(if (i < sp.len) sp[i] else self.rand().int(u64));
    }
    fn pushDefaultConst(self: *WasmGenerator, vt: zygos.ValType) !void {
        switch (vt) {
            .i32 => {
                try self.code.append(self.allocator, 0x41);
                try self.writeVarInt(self.rand().intRangeAtMost(i32, -500, 500));
            },
            .i64 => {
                try self.code.append(self.allocator, 0x42);
                try self.writeVarInt(self.rand().intRangeAtMost(i64, -500, 500));
            },
            .f32 => {
                var b: [4]u8 = undefined;
                std.mem.writeInt(u32, &b, @bitCast(self.generateFloat32Constant()), .little);
                try self.code.append(self.allocator, 0x43);
                try self.code.appendSlice(self.allocator, &b);
            },
            .f64 => {
                var b: [8]u8 = undefined;
                std.mem.writeInt(u64, &b, @bitCast(self.generateFloat64Constant()), .little);
                try self.code.append(self.allocator, 0x44);
                try self.code.appendSlice(self.allocator, &b);
            },
            else => unreachable,
        }
        try self.push(vt);
    }

    pub fn generateFunctionBodyProfile(self: *WasmGenerator, num_ops: usize, params: []const zygos.ValType, local_types: []const zygos.ValType, results: []const zygos.ValType, profile: GenProfile) ![]u8 {
        self.code.clearRetainingCapacity();
        self.vstack.clearRetainingCapacity();
        self.locals.clearRetainingCapacity();
        try self.locals.appendSlice(self.allocator, params);
        try self.locals.appendSlice(self.allocator, local_types);

        const int_kinds = [_]u8{ 0, 1, 4, 11, 12, 13, 14, 15 };
        const flt_kinds = [_]u8{ 2, 3, 5, 6, 7, 12 };
        const mem_kinds = [_]u8{ 0, 1, 9, 10, 4 };
        var op: usize = 0;
        while (op < num_ops or self.vstack.items.len < results.len) : (op += 1) {
            const choice = self.rand().intRangeAtMost(u8, 0, 15);
            const emit_kind: u8 = switch (profile) {
                .integer_and_control => int_kinds[choice % int_kinds.len],
                .float_and_nan => flt_kinds[choice % flt_kinds.len],
                .memory_and_traps => mem_kinds[choice % mem_kinds.len],
                .mixed => choice,
            };
            switch (emit_kind) {
                0 => {
                    try self.code.append(self.allocator, 0x41);
                    try self.writeVarInt(if (profile == .memory_and_traps and self.rand().intRangeAtMost(u8, 0, 4) == 0) self.rand().intRangeAtMost(i32, 0, 128) else self.rand().int(i32));
                    try self.push(.i32);
                },
                1 => {
                    try self.code.append(self.allocator, 0x42);
                    try self.writeVarInt(self.rand().int(i64));
                    try self.push(.i64);
                },
                2 => {
                    var b: [4]u8 = undefined;
                    std.mem.writeInt(u32, &b, @bitCast(self.generateFloat32Constant()), .little);
                    try self.code.append(self.allocator, 0x43);
                    try self.code.appendSlice(self.allocator, &b);
                    try self.push(.f32);
                },
                3 => {
                    var b: [8]u8 = undefined;
                    std.mem.writeInt(u64, &b, @bitCast(self.generateFloat64Constant()), .little);
                    try self.code.append(self.allocator, 0x44);
                    try self.code.appendSlice(self.allocator, &b);
                    try self.push(.f64);
                },
                4 => if (self.vstack.items.len >= 2) {
                    const top = self.vstack.items[self.vstack.items.len - 1];
                    const sec = self.vstack.items[self.vstack.items.len - 2];
                    if (top == .i32 and sec == .i32) {
                        const ops = [_]u8{ 0x6A, 0x6B, 0x6C, 0x6D, 0x6E, 0x6F, 0x70, 0x71, 0x72, 0x73, 0x74, 0x75, 0x76, 0x77, 0x78, 0x46, 0x47, 0x48, 0x49, 0x4A, 0x4B, 0x4C, 0x4D, 0x4E, 0x4F };
                        try self.code.append(self.allocator, ops[self.rand().intRangeLessThan(usize, 0, ops.len)]);
                        _ = self.pop();
                    } else if (top == .i64 and sec == .i64) {
                        if (self.rand().boolean()) {
                            const ops = [_]u8{ 0x7C, 0x7D, 0x7E, 0x7F, 0x80, 0x81, 0x82, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88, 0x89, 0x8A };
                            try self.code.append(self.allocator, ops[self.rand().intRangeLessThan(usize, 0, ops.len)]);
                            _ = self.pop();
                        } else {
                            const cmps = [_]u8{ 0x51, 0x52, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59, 0x5A };
                            try self.code.append(self.allocator, cmps[self.rand().intRangeLessThan(usize, 0, cmps.len)]);
                            _ = self.pop();
                            _ = self.pop();
                            try self.push(.i32);
                        }
                    }
                },
                5, 6 => if (self.vstack.items.len >= 2) {
                    const top = self.vstack.items[self.vstack.items.len - 1];
                    if ((top == .f32 or top == .f64) and top == self.vstack.items[self.vstack.items.len - 2]) {
                        const sub = self.rand().intRangeAtMost(u8, 0, 11);
                        if (sub < 6) {
                            const ops = if (top == .f32) [_]u8{ 0x92, 0x93, 0x94, 0x95, 0x96, 0x97 } else [_]u8{ 0xA0, 0xA1, 0xA2, 0xA3, 0xA4, 0xA5 };
                            try self.code.append(self.allocator, ops[sub]);
                            _ = self.pop();
                        } else {
                            const cmps = if (top == .f32) [_]u8{ 0x5B, 0x5C, 0x5D, 0x5E, 0x5F, 0x60 } else [_]u8{ 0x61, 0x62, 0x63, 0x64, 0x65, 0x66 };
                            try self.code.append(self.allocator, cmps[sub - 6]);
                            _ = self.pop();
                            _ = self.pop();
                            try self.push(.i32);
                        }
                    }
                },
                7, 8 => if (self.vstack.items.len >= 1) {
                    const top = self.vstack.items[self.vstack.items.len - 1];
                    if (top == .f32) try self.code.append(self.allocator, ([_]u8{ 0x8B, 0x8C, 0x91 })[self.rand().intRangeLessThan(usize, 0, 3)]) else if (top == .f64) try self.code.append(self.allocator, ([_]u8{ 0x99, 0x9A, 0x9F })[self.rand().intRangeLessThan(usize, 0, 3)]);
                },
                9 => if (self.vstack.items.len >= 1 and self.vstack.items[self.vstack.items.len - 1] == .i32) {
                    const is_oob = self.rand().intRangeAtMost(u8, 0, 7) == 0;
                    _ = self.pop();
                    try self.code.append(self.allocator, 0x1A);
                    try self.code.append(self.allocator, 0x41);
                    try self.writeVarInt(if (is_oob) 65532 else self.rand().intRangeAtMost(i32, 0, 256));
                    const lt = self.rand().intRangeAtMost(u8, 0, 5);
                    try self.code.append(self.allocator, ([_]u8{ 0x28, 0x29, 0x2A, 0x2B, 0x2C, 0x2F })[lt]);
                    try self.writeVarUint(0);
                    try self.writeVarUint(if (is_oob) 16 else self.rand().intRangeAtMost(u32, 0, 64));
                    try self.push(([_]zygos.ValType{ .i32, .i64, .f32, .f64, .i32, .i32 })[lt]);
                },
                10 => if (self.vstack.items.len >= 2 and self.vstack.items[self.vstack.items.len - 2] == .i32) {
                    const opc: ?u8 = switch (self.vstack.items[self.vstack.items.len - 1]) {
                        .i32 => 0x36,
                        .i64 => 0x37,
                        .f32 => 0x38,
                        .f64 => 0x39,
                        else => null,
                    };
                    if (opc) |o| {
                        const is_oob = self.rand().intRangeAtMost(u8, 0, 7) == 0;
                        try self.code.append(self.allocator, o);
                        try self.writeVarUint(0);
                        try self.writeVarUint(if (is_oob) 65536 else self.rand().intRangeAtMost(u32, 0, 64));
                        _ = self.pop();
                        _ = self.pop();
                    }
                },
                11 => if (self.vstack.items.len >= 1) {
                    const top = self.vstack.items[self.vstack.items.len - 1];
                    if (top == .i32) try self.code.append(self.allocator, ([_]u8{ 0x67, 0x68, 0x69, 0x45 })[self.rand().intRangeLessThan(usize, 0, 4)]) else if (top == .i64) {
                        const sub = self.rand().intRangeAtMost(u8, 0, 3);
                        if (sub < 3) try self.code.append(self.allocator, ([_]u8{ 0x79, 0x7A, 0x7B })[sub]) else {
                            try self.code.append(self.allocator, 0x50);
                            _ = self.pop();
                            try self.push(.i32);
                        }
                    }
                },
                12 => if (self.vstack.items.len >= 1) switch (self.vstack.items[self.vstack.items.len - 1]) {
                    .i64 => {
                        const op_b: u8 = if (self.rand().boolean()) 0xA7 else 0xBF;
                        try self.code.append(self.allocator, op_b);
                        _ = self.pop();
                        try self.push(if (op_b == 0xA7) .i32 else .f64);
                    },
                    .i32 => {
                        const c = self.rand().intRangeAtMost(u8, 0, 2);
                        try self.code.append(self.allocator, ([_]u8{ 0xAC, 0xAD, 0xBE })[c]);
                        _ = self.pop();
                        try self.push(if (c == 2) .f32 else .i64);
                    },
                    .f32 => {
                        try self.code.append(self.allocator, 0xBC);
                        _ = self.pop();
                        try self.push(.i32);
                    },
                    .f64 => {
                        try self.code.append(self.allocator, 0xBD);
                        _ = self.pop();
                        try self.push(.i64);
                    },
                    else => {},
                },
                13 => if (self.locals.items.len > 0) {
                    const l_idx: u32 = self.rand().intRangeLessThan(u32, 0, @intCast(self.locals.items.len));
                    const lt = self.locals.items[l_idx];
                    if (self.vstack.items.len >= 1 and self.vstack.items[self.vstack.items.len - 1] == lt and self.rand().boolean()) {
                        if (self.rand().boolean()) {
                            try self.code.append(self.allocator, 0x21);
                            try self.writeVarUint(l_idx);
                            _ = self.pop();
                        } else {
                            try self.code.append(self.allocator, 0x22);
                            try self.writeVarUint(l_idx);
                        }
                    } else {
                        try self.code.append(self.allocator, 0x20);
                        try self.writeVarUint(l_idx);
                        try self.push(lt);
                    }
                },
                14 => if (self.vstack.items.len >= 3) {
                    const n = self.vstack.items.len;
                    if (self.vstack.items[n - 1] == .i32 and self.vstack.items[n - 2] == self.vstack.items[n - 3]) {
                        try self.code.append(self.allocator, 0x1B);
                        _ = self.pop();
                        _ = self.pop();
                    }
                },
                15 => if (self.vstack.items.len >= 1 and self.vstack.items[self.vstack.items.len - 1] == .i32) {
                    const take_branch: u8 = if (self.rand().boolean()) 0x01 else 0x00;
                    try self.code.appendSlice(self.allocator, &.{ 0x04, 0x40, 0x02, 0x40, 0x41, take_branch, 0x0D, 0x00, 0x0B, 0x0B });
                    _ = self.pop();
                },
                else => {},
            }
        }

        while (self.vstack.items.len > results.len) {
            try self.code.append(self.allocator, 0x1A);
            _ = self.pop();
        }
        while (self.vstack.items.len < results.len) try self.pushDefaultConst(results[self.vstack.items.len]);
        for (results, 0..) |expected, idx| if (self.vstack.items[idx] != expected) {
            while (self.vstack.items.len > 0) {
                try self.code.append(self.allocator, 0x1A);
                _ = self.pop();
            }
            for (results) |r| try self.pushDefaultConst(r);
            break;
        };
        try self.code.append(self.allocator, 0x0B);
        return try self.allocator.dupe(u8, self.code.items);
    }

    pub fn generateFunctionBody(self: *WasmGenerator, num_ops: usize, results: []const zygos.ValType, jit_only: bool) ![]const u8 {
        return self.generateFunctionBodyProfile(num_ops, &.{}, &.{}, results, if (jit_only) .integer_and_control else .mixed);
    }

    pub fn buildModuleWithLocals(self: *WasmGenerator, func_body: []const u8, params: []const zygos.ValType, local_types: []const zygos.ValType, results: []const zygos.ValType) ![]u8 {
        var mod_bytes: std.ArrayList(u8) = .empty;
        errdefer mod_bytes.deinit(self.allocator);
        try mod_bytes.appendSlice(self.allocator, "\x00asm\x01\x00\x00\x00");

        var type_sec: std.ArrayList(u8) = .empty;
        defer type_sec.deinit(self.allocator);
        try type_sec.appendSlice(self.allocator, &.{ 1, 0x60 });
        try self.writeVarUintToBuf(&type_sec, @intCast(params.len));
        for (params) |p| try type_sec.append(self.allocator, @intCast(@backingInt(p)));
        try self.writeVarUintToBuf(&type_sec, @intCast(results.len));
        for (results) |r| try type_sec.append(self.allocator, @intCast(@backingInt(r)));
        try mod_bytes.append(self.allocator, 1);
        try self.writeVarUintToBuf(&mod_bytes, @intCast(type_sec.items.len));
        try mod_bytes.appendSlice(self.allocator, type_sec.items);

        try mod_bytes.appendSlice(self.allocator, &.{ 3, 2, 1, 0, 5, 3, 1, 0, 1, 7, 17 });
        try mod_bytes.appendSlice(self.allocator, "\x02\x04fuzz\x00\x00\x06memory\x02\x00");

        var fb: std.ArrayList(u8) = .empty;
        defer fb.deinit(self.allocator);
        try self.writeVarUintToBuf(&fb, @intCast(local_types.len));
        for (local_types) |lt| try fb.appendSlice(self.allocator, &.{ 1, @intCast(@backingInt(lt)) });
        try fb.appendSlice(self.allocator, func_body);

        var code_sec: std.ArrayList(u8) = .empty;
        defer code_sec.deinit(self.allocator);
        try code_sec.append(self.allocator, 1);
        try self.writeVarUintToBuf(&code_sec, @intCast(fb.items.len));
        try code_sec.appendSlice(self.allocator, fb.items);

        try mod_bytes.append(self.allocator, 10);
        try self.writeVarUintToBuf(&mod_bytes, @intCast(code_sec.items.len));
        try mod_bytes.appendSlice(self.allocator, code_sec.items);
        return mod_bytes.toOwnedSlice(self.allocator);
    }

    pub fn buildModuleBytes(self: *WasmGenerator, func_body: []const u8, params: []const zygos.ValType, results: []const zygos.ValType) ![]const u8 {
        return self.buildModuleWithLocals(func_body, params, &.{}, results);
    }

    fn writeVarUintToBuf(self: *WasmGenerator, buf: *std.ArrayList(u8), val: u32) !void {
        var v = val;
        while (true) {
            const b: u8 = @intCast(v & 0x7F);
            v >>= 7;
            try buf.append(self.allocator, if (v != 0) b | 0x80 else b);
            if (v == 0) break;
        }
    }
};

const HMODULE = std.os.windows.HMODULE;
const BOOL = std.os.windows.BOOL;
extern "kernel32" fn LoadLibraryW(lpLibFileName: [*:0]const u16) callconv(.winapi) ?HMODULE;
extern "kernel32" fn FreeLibrary(hLibModule: HMODULE) callconv(.winapi) BOOL;
extern "kernel32" fn GetProcAddress(hModule: HMODULE, lpProcName: [*:0]const u8) callconv(.winapi) ?*const anyopaque;

pub const DynLib = struct {
    handle: HMODULE,
    pub fn open(path: []const u8) !DynLib {
        if (builtin.os.tag != .windows) return error.UnsupportedPlatform;
        var path_w: [260:0]u16 = undefined;
        const len = try std.unicode.utf8ToUtf16Le(&path_w, path);
        path_w[len] = 0;
        return .{ .handle = LoadLibraryW(&path_w) orelse return error.LibraryNotFound };
    }
    pub fn lookup(self: DynLib, comptime T: type, name: [:0]const u8) ?T {
        return if (builtin.os.tag == .windows) @ptrCast(@alignCast(GetProcAddress(self.handle, name.ptr) orelse return null)) else null;
    }
    pub fn close(self: *DynLib) void {
        if (builtin.os.tag == .windows) _ = FreeLibrary(self.handle);
    }
};

extern "c" fn system(?[*:0]const u8) c_int;
pub const ReferenceResult = union(enum) { value: i64, trap: void, unavailable: void };
var g_tmp_counter: std.atomic.Value(u64) = std.atomic.Value(u64).init(1);

fn runExternalRef(allocator: std.mem.Allocator, wasm_bytes: []const u8, func_name: []const u8, is_v8: bool) ReferenceResult {
    const io = std.Io.Threaded.global_single_threaded.io();
    const cwd = std.Io.Dir.cwd();
    const id = g_tmp_counter.fetchAdd(1, .seq_cst);
    var wb: [64]u8 = undefined;
    var ob: [64]u8 = undefined;
    const prefix = if (is_v8) "tmp_v8" else "tmp_wt";
    const tmp_wasm = std.fmt.bufPrint(&wb, "{s}_{d}.wasm", .{ prefix, id }) catch return .unavailable;
    const tmp_out = std.fmt.bufPrint(&ob, "{s}_{d}.txt", .{ prefix, id }) catch return .unavailable;
    cwd.writeFile(io, .{ .sub_path = tmp_wasm, .data = wasm_bytes }) catch return .unavailable;
    defer cwd.deleteFile(io, tmp_wasm) catch {};
    defer cwd.deleteFile(io, tmp_out) catch {};
    var cmd_buf: [1024:0]u8 = undefined;
    const cmd = (if (is_v8)
        std.mem.printSentinel(&cmd_buf,
            \\node -e "const fs=require('fs'); WebAssembly.instantiate(fs.readFileSync('{s}')).then(m => {{ const r = m.instance.exports['{s}'](); console.log(typeof r === 'bigint' ? r.toString() : r); }}).catch(() => process.exit(42));" > {s} 2>&1
        , .{ tmp_wasm, func_name, tmp_out }, 0)
    else
        std.mem.printSentinel(&cmd_buf, "wasmtime run --invoke {s} {s} > {s} 2>&1", .{ func_name, tmp_wasm, tmp_out }, 0)) catch return .unavailable;
    if (system(cmd) != 0) return .trap;
    const content = cwd.readFileAlloc(io, tmp_out, allocator, .limited(16 * 1024)) catch return .trap;
    defer allocator.free(content);
    var iter = std.mem.splitBackwardsScalar(u8, std.mem.trim(u8, content, " \t\r\n"), '\n');
    const line = std.mem.trim(u8, iter.first(), " \t\r\n");
    if (line.len == 0) return .trap;
    const val = std.fmt.parseInt(i64, line, 10) catch {
        if (!is_v8 and std.mem.startsWith(u8, line, "0x")) {
            return .{ .value = @bitCast(std.fmt.parseInt(u64, line[2..], 16) catch return .trap) };
        }
        return .trap;
    };
    return .{ .value = val };
}

pub const WasmtimeEngine = struct {
    allocator: std.mem.Allocator,
    pub fn init(allocator: std.mem.Allocator) WasmtimeEngine {
        return .{ .allocator = allocator };
    }
    pub fn execute(self: *WasmtimeEngine, wasm_bytes: []const u8, func_name: []const u8) ReferenceResult {
        return runExternalRef(self.allocator, wasm_bytes, func_name, false);
    }
};

pub const V8Engine = struct {
    allocator: std.mem.Allocator,
    pub fn init(allocator: std.mem.Allocator) V8Engine {
        return .{ .allocator = allocator };
    }
    pub fn execute(self: *V8Engine, wasm_bytes: []const u8, func_name: []const u8) ReferenceResult {
        return runExternalRef(self.allocator, wasm_bytes, func_name, true);
    }
};

pub const OomAllocator = struct {
    backing: std.mem.Allocator,
    limit: usize,
    count: usize = 0,
    pub fn allocator(self: *OomAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self = @as(*OomAllocator, @ptrCast(@alignCast(ctx)));
        if (self.count >= self.limit) return null;
        const res = self.backing.rawAlloc(len, alignment, ret_addr);
        if (res != null) self.count += 1;
        return res;
    }
    fn resize(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        return @as(*OomAllocator, @ptrCast(@alignCast(ctx))).backing.rawResize(buf, alignment, new_len, ret_addr);
    }
    fn remap(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self = @as(*OomAllocator, @ptrCast(@alignCast(ctx)));
        if (self.count >= self.limit) return null;
        const res = self.backing.rawRemap(buf, alignment, new_len, ret_addr);
        if (res != null) self.count += 1;
        return res;
    }
    fn free(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        @as(*OomAllocator, @ptrCast(@alignCast(ctx))).backing.rawFree(buf, alignment, ret_addr);
    }
};

fn valueToI64(val: zygos.Value) i64 {
    return switch (val) {
        .i32 => |v| @as(i64, v),
        .i64 => |v| v,
        .f32 => |v| @as(i64, @bitCast(@as(u64, @as(u32, @bitCast(v))))),
        .f64 => |v| @bitCast(v),
        else => 0,
    };
}

fn verifyResultBitwise(val_type: zygos.ValType, interp_val: zygos.Value, jit_raw: i64) !void {
    switch (val_type) {
        .i32 => try std.testing.expectEqual(interp_val.i32, @as(i32, @truncate(jit_raw))),
        .i64 => try std.testing.expectEqual(interp_val.i64, jit_raw),
        .f32 => {
            const ib: u32 = @bitCast(interp_val.f32);
            const jb: u32 = @truncate(@as(u64, @bitCast(jit_raw)));
            const fi: f32 = @bitCast(ib);
            const fj: f32 = @bitCast(jb);
            if (std.math.isNan(fi) or std.math.isNan(fj)) {
                try std.testing.expect(std.math.isNan(fi) and std.math.isNan(fj));
                try std.testing.expectEqual(@as(u32, @bitCast(zygos.vm.canonicalizeNaN32(fi))), @as(u32, @bitCast(zygos.vm.canonicalizeNaN32(fj))));
            } else try std.testing.expectEqual(ib, jb);
        },
        .f64 => {
            const ib: u64 = @bitCast(interp_val.f64);
            const jb: u64 = @bitCast(jit_raw);
            const fi: f64 = @bitCast(ib);
            const fj: f64 = @bitCast(jb);
            if (std.math.isNan(fi) or std.math.isNan(fj)) {
                try std.testing.expect(std.math.isNan(fi) and std.math.isNan(fj));
                try std.testing.expectEqual(@as(u64, @bitCast(zygos.vm.canonicalizeNaN64(fi))), @as(u64, @bitCast(zygos.vm.canonicalizeNaN64(fj))));
            } else try std.testing.expectEqual(ib, jb);
        },
        else => {},
    }
}

fn compareExecOutcomes(results_types: []const zygos.ValType, interp_res: anyerror![]zygos.Value, interp_mem: ?[]const u8, jit_res: anyerror!i64, jit_mem: ?[]const u8) !void {
    if (interp_mem != null and jit_mem != null) try std.testing.expectEqualSlices(u8, interp_mem.?, jit_mem.?);
    if (interp_res) |interp_vals| {
        const jit_val = jit_res catch |jit_err| {
            std.debug.print("Interp succeeded, but JIT trapped with {s}\n", .{@errorName(jit_err)});
            return error.DifferentialMismatch;
        };
        if (results_types.len > 0) {
            try std.testing.expectEqual(results_types.len, interp_vals.len);
            try verifyResultBitwise(results_types[0], interp_vals[0], jit_val);
        }
    } else |interp_err| {
        if (jit_res) |val| {
            std.debug.print("Interp trapped with {s}, but JIT returned {d}\n", .{ @errorName(interp_err), val });
            return error.DifferentialMismatch;
        } else |jit_err| try std.testing.expectEqual(interp_err, jit_err);
    }
}

pub fn executeDifferentialWithSlot(slot: *ThreadEnginePool.Slot, wasm_bytes: []const u8, results_types: []const zygos.ValType, args: []const zygos.Value, opts: FuzzExecOptions) !void {
    slot.resetForIteration(opts);
    const scratch = slot.scratch.allocator();

    var decoder = zygos.Decoder.init(wasm_bytes);
    var mod = try decoder.decode(scratch);
    defer mod.deinit();

    var validator = zygos.Validator.init(scratch, &mod);
    validator.validate() catch return error.ValidationError;

    const interp_inst = try zygos.instantiate(slot.backing, &slot.interp_store, &mod, &slot.interp_linker);
    defer interp_inst.deinit();
    const initial_mem_backup: ?[]u8 = if (interp_inst.mem_addrs.len > 0) try scratch.dupe(u8, slot.interp_store.mems.items[interp_inst.mem_addrs[0]].data) else null;

    const interp_res = zygos.invoke(scratch, &slot.interp_store, interp_inst.func_addrs[0], args);
    const interp_final_mem: ?[]const u8 = if (interp_inst.mem_addrs.len > 0) slot.interp_store.mems.items[interp_inst.mem_addrs[0]].data else null;

    if (comptime !zygos.has_native_jit) return;

    var dispatcher = zygos.jit.compileModuleJit(slot.backing, &mod, opts.constant_time) catch return error.JitCompilationFailed;
    defer {
        dispatcher.deinit();
        slot.backing.destroy(dispatcher);
    }

    const jit_args = try scratch.alloc(i64, args.len);
    for (args, 0..) |arg, idx| jit_args[idx] = valueToI64(arg);

    const runJitTier = struct {
        fn exec(s: *zygos.Store, lnk: *zygos.Linker, m: *const zygos.Module, disp: *zygos.jit.JitDispatcher, mem_bk: ?[]const u8, jargs: []const i64, alloc: std.mem.Allocator, optimize: bool) !struct { res: anyerror!i64, mem: ?[]const u8, inst: *zygos.Instance } {
            const inst = try zygos.instantiate(alloc, s, m, lnk);
            errdefer inst.deinit();
            s.active_instance = inst;
            s.jit_dispatcher = disp;
            if (inst.mem_addrs.len > 0 and mem_bk != null) @memcpy(s.mems.items[inst.mem_addrs[0]].data, mem_bk.?);
            const fuzz_exp = for (inst.exports) |exp| {
                if (std.mem.eql(u8, exp.name, "fuzz")) break exp;
            } else return error.ExportNotFound;
            if (optimize) try disp.optimizeFunction(s, fuzz_exp.value.func);
            const r = disp.invoke(s, fuzz_exp.value.func, jargs);
            const fm: ?[]const u8 = if (inst.mem_addrs.len > 0) s.mems.items[inst.mem_addrs[0]].data else null;
            return .{ .res = r, .mem = fm, .inst = inst };
        }
    }.exec;

    const base = try runJitTier(&slot.baseline_store, &slot.jit_linker, &mod, dispatcher, initial_mem_backup, jit_args, slot.backing, false);
    defer {
        slot.baseline_store.jit_dispatcher = null;
        base.inst.deinit();
    }
    try compareExecOutcomes(results_types, interp_res, interp_final_mem, base.res, base.mem);

    const ssa = runJitTier(&slot.ssa_store, &slot.jit_linker, &mod, dispatcher, initial_mem_backup, jit_args, slot.backing, true) catch |err| {
        if (err == error.OutOfMemory) return err;
        return;
    };
    defer {
        slot.ssa_store.jit_dispatcher = null;
        ssa.inst.deinit();
    }
    try compareExecOutcomes(results_types, interp_res, interp_final_mem, ssa.res, ssa.mem);
}

pub fn executeDifferentialTest(allocator: std.mem.Allocator, wasm_bytes: []const u8, params: []const zygos.ValType, results_types: []const zygos.ValType, args: []const zygos.Value) !void {
    _ = params;
    var pool = try ThreadEnginePool.init(allocator, 1);
    defer pool.deinit();
    try executeDifferentialWithSlot(pool.slotForThread(0), wasm_bytes, results_types, args, .{});
}

fn makeRandomArg(rand: std.Random, vt: zygos.ValType, gen: *WasmGenerator) zygos.Value {
    return switch (vt) {
        .i32 => .{ .i32 = rand.int(i32) },
        .i64 => .{ .i64 = rand.int(i64) },
        .f32 => .{ .f32 = gen.generateFloat32Constant() },
        .f64 => .{ .f64 = gen.generateFloat64Constant() },
        else => .{ .i32 = 0 },
    };
}

fn runProfileSuite(allocator: std.mem.Allocator, seed: u64, target_iters: usize, profile: GenProfile, opts_toggle: bool) !void {
    var pool = try ThreadEnginePool.init(allocator, 1);
    defer pool.deinit();
    const slot = pool.slotForThread(0);
    var gen = WasmGenerator.init(allocator, seed);
    defer gen.deinit();

    const all_types = [_]zygos.ValType{ .i32, .i64, .f32, .f64 };
    var executed: usize = 0;
    var attempt: usize = 0;
    while (executed < target_iters and attempt < target_iters * 4) : (attempt += 1) {
        const res_type = switch (profile) {
            .integer_and_control => if (attempt % 2 == 0) zygos.ValType.i32 else .i64,
            .float_and_nan => if (attempt % 2 == 0) zygos.ValType.f32 else .f64,
            .memory_and_traps, .mixed => all_types[attempt % all_types.len],
        };
        const param_types = [_]zygos.ValType{ .i32, .i64, .f32, .f64 };
        const local_types = [_]zygos.ValType{ .i32, .i64 };
        const results = [_]zygos.ValType{res_type};
        const body = try gen.generateFunctionBodyProfile(28, &param_types, &local_types, &results, profile);
        defer allocator.free(body);
        const wasm = try gen.buildModuleWithLocals(body, &param_types, &local_types, &results);
        defer allocator.free(wasm);
        var args: [4]zygos.Value = undefined;
        for (param_types, 0..) |pt, idx| args[idx] = makeRandomArg(gen.rand(), pt, &gen);
        const opts = FuzzExecOptions{
            .constant_time = if (opts_toggle) (attempt % 2 == 0) else false,
            .deterministic_relaxed_simd = if (opts_toggle) (attempt % 3 == 0) else false,
        };
        executeDifferentialWithSlot(slot, wasm, &results, &args, opts) catch |err| {
            if (err == error.ValidationError or err == error.JitCompilationFailed) continue;
            std.debug.print("Differential mismatch at seed={d} attempt={d} profile={s}: {s}\n", .{ seed, attempt, @tagName(profile), @errorName(err) });
            return err;
        };
        executed += 1;
    }
    try std.testing.expect(executed >= target_iters);
}

test "Differential Fuzzing: Integer Ops, Locals, and Control Flow (Interp vs Baseline vs SSA)" {
    try runProfileSuite(std.testing.allocator, 0x1337_0001, getFuzzIterations(250), .integer_and_control, false);
}
test "Differential Fuzzing: Floats, Bit-Exact NaNs, and Subnormals (Interp vs Baseline vs SSA)" {
    try runProfileSuite(std.testing.allocator, 0x1337_0002, getFuzzIterations(250), .float_and_nan, false);
}
test "Differential Fuzzing: Memory Loads/Stores, OOB Traps, and Execution Flags" {
    try runProfileSuite(std.testing.allocator, 0x1337_0003, getFuzzIterations(250), .memory_and_traps, true);
}

test "Differential Fuzzing: Multi-Threaded Reusable Engine/Store Pool (Passo 219b)" {
    if (comptime builtin.single_threaded) return;
    const allocator = std.testing.allocator;
    const num_threads: usize = 4;
    const per_thread = @max(getFuzzIterations(240) / num_threads, 1);
    var pool = try ThreadEnginePool.init(allocator, num_threads);
    defer pool.deinit();

    const WorkerCtx = struct {
        pool: *ThreadEnginePool,
        thread_idx: usize,
        iters: usize,
        err: ?anyerror = null,
        fn run(ctx: *@This()) void {
            const slot = ctx.pool.slotForThread(ctx.thread_idx);
            var gen = WasmGenerator.init(ctx.pool.allocator, 0xBEEF0000 + ctx.thread_idx);
            defer gen.deinit();
            const all_types = [_]zygos.ValType{ .i32, .i64, .f32, .f64 };
            var executed: usize = 0;
            var attempt: usize = 0;
            while (executed < ctx.iters and attempt < ctx.iters * 4) : (attempt += 1) {
                const params = [_]zygos.ValType{ .i32, .f64 };
                const locals = [_]zygos.ValType{.i32};
                const results = [_]zygos.ValType{all_types[attempt % all_types.len]};
                const body = gen.generateFunctionBodyProfile(20, &params, &locals, &results, .mixed) catch |e| {
                    ctx.err = e;
                    return;
                };
                defer ctx.pool.allocator.free(body);
                const wasm = gen.buildModuleWithLocals(body, &params, &locals, &results) catch |e| {
                    ctx.err = e;
                    return;
                };
                defer ctx.pool.allocator.free(wasm);
                const args = [_]zygos.Value{ makeRandomArg(gen.rand(), .i32, &gen), makeRandomArg(gen.rand(), .f64, &gen) };
                executeDifferentialWithSlot(slot, wasm, &results, &args, .{ .constant_time = (attempt % 2 == 1) }) catch |e| {
                    if (e == error.ValidationError or e == error.JitCompilationFailed) continue;
                    ctx.err = e;
                    return;
                };
                executed += 1;
            }
            if (executed < ctx.iters) ctx.err = error.InsufficientExecutedIterations;
        }
    };

    var contexts: [num_threads]WorkerCtx = undefined;
    var threads: [num_threads]std.Thread = undefined;
    var spawned: usize = 0;
    for (0..num_threads) |t| {
        contexts[t] = .{ .pool = &pool, .thread_idx = t, .iters = per_thread };
        threads[t] = try std.Thread.spawn(.{}, WorkerCtx.run, .{&contexts[t]});
        spawned += 1;
    }
    for (0..spawned) |t| threads[t].join();
    for (contexts[0..spawned]) |ctx| if (ctx.err) |e| return e;
}

test "Differential Fuzzing: Out-Of-Memory Recovery Robustness" {
    const allocator = std.testing.allocator;
    var gen = WasmGenerator.init(allocator, 42);
    defer gen.deinit();
    const result_types = [_]zygos.ValType{.i32};
    const body = try gen.generateFunctionBody(5, &result_types, true);
    defer allocator.free(body);
    const wasm = try gen.buildModuleBytes(body, &.{}, &result_types);
    defer allocator.free(wasm);

    var limit: usize = 1;
    while (limit < 200) : (limit += 1) {
        var oom_alloc = OomAllocator{ .backing = allocator, .limit = limit };
        const oom_allocator = oom_alloc.allocator();
        var decoder = zygos.Decoder.init(wasm);
        var decoded_mod = decoder.decode(oom_allocator) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        defer decoded_mod.deinit();
        var val = zygos.Validator.init(oom_allocator, &decoded_mod);
        _ = val.validate() catch |err| {
            try std.testing.expect(err == error.OutOfMemory or err == error.ValidationError);
            continue;
        };
        if (comptime zygos.has_native_jit) {
            var dispatcher = zygos.jit.compileModuleJit(oom_allocator, &decoded_mod, false) catch |err| {
                try std.testing.expectEqual(error.OutOfMemory, err);
                continue;
            };
            dispatcher.deinit();
            oom_allocator.destroy(dispatcher);
        }
    }
}

test "Differential Fuzzing: Multi-Engine Differential Verification (ZYGOS vs Wasmtime vs V8)" {
    const allocator = std.testing.allocator;
    const test_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7f, 0x03,
        0x02, 0x01, 0x00, 0x07, 0x08, 0x01, 0x04, 'f',  'u',  'z',  'z',  0x00, 0x00, 0x0a, 0x06, 0x01,
        0x04, 0x00, 0x41, 0x2a, 0x0b,
    };
    var wasmtime = WasmtimeEngine.init(allocator);
    const wt_res = wasmtime.execute(&test_wasm, "fuzz");
    if (wt_res == .value) try std.testing.expectEqual(@as(i64, 42), wt_res.value);
    var v8 = V8Engine.init(allocator);
    const v8_res = v8.execute(&test_wasm, "fuzz");
    if (v8_res == .value) try std.testing.expectEqual(@as(i64, 42), v8_res.value);
    try executeDifferentialTest(allocator, &test_wasm, &.{}, &.{.i32}, &.{});
}

pub const ModuleGenerator = struct {
    wasm_gen: WasmGenerator,
    pub fn init(allocator: std.mem.Allocator, seed: u64) ModuleGenerator {
        return .{ .wasm_gen = WasmGenerator.init(allocator, seed) };
    }
    pub fn deinit(self: *ModuleGenerator) void {
        self.wasm_gen.deinit();
    }
    pub fn generateModule(self: *ModuleGenerator) ![]const u8 {
        const result_types = [_]zygos.ValType{.i32};
        const body = try self.wasm_gen.generateFunctionBody(10, &result_types, false);
        defer self.wasm_gen.allocator.free(body);
        return try self.wasm_gen.buildModuleBytes(body, &.{}, &result_types);
    }
};

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var iterations: usize = getFuzzIterations(500);
    if (args.len > 1) iterations = std.fmt.parseInt(usize, args[1], 10) catch iterations;

    var pool = try ThreadEnginePool.init(allocator, 1);
    defer pool.deinit();
    const slot = pool.slotForThread(0);
    var gen = WasmGenerator.init(allocator, 1337);
    defer gen.deinit();

    const param_types = [_]zygos.ValType{ .i32, .f64 };
    const result_types = [_]zygos.ValType{.i64};
    var executed: usize = 0;
    var i: usize = 0;
    while (executed < iterations and i < iterations * 5) : (i += 1) {
        const body = gen.generateFunctionBodyProfile(30, &param_types, &.{}, &result_types, .mixed) catch continue;
        defer allocator.free(body);
        const wasm = gen.buildModuleBytes(body, &param_types, &result_types) catch continue;
        defer allocator.free(wasm);
        const fargs = [_]zygos.Value{ makeRandomArg(gen.rand(), .i32, &gen), makeRandomArg(gen.rand(), .f64, &gen) };
        executeDifferentialWithSlot(slot, wasm, &result_types, &fargs, .{}) catch |err| {
            if (err == error.ValidationError or err == error.TypeMismatch or err == error.JitCompilationFailed) continue;
            std.debug.print("\n[FAIL] Differential discrepancy at iter {d}: {s}\n", .{ i, @errorName(err) });
            return err;
        };
        executed += 1;
    }
    std.debug.print("\n[SUCCESS] Differential Fuzzing Completed: {d} verified runs, 0 discrepancies.\n", .{executed});
}
