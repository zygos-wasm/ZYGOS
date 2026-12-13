const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const component = @import("../component.zig");
const types = @import("../types.zig");
const ExecutableMemory = @import("../aot/memory.zig").ExecutableMemory;
const CanonicalAbi = @import("canonical.zig").CanonicalAbi;

pub const has_native_stub_codegen = !build_options.pure_interpreter and
    !build_options.wasm_freestanding_minimal and
    (builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64) and
    !builtin.cpu.arch.isWasm() and
    builtin.os.tag != .freestanding;

pub const TransitionStubFn = *const fn () callconv(.c) void;
pub const FlatBridgeFn = *const fn ([*]const u64, [*]u64) callconv(.c) u32;

pub const CachedStubEntry = struct {
    transition_stub: TransitionStubFn,
    flat_bridge: FlatBridgeFn,
    flat_param_count: u32,
    flat_result_count: u32,
    signature_hash: u64,
};

/// Direct JIT Stub Compiler for WebAssembly Component Model Canonical ABI Transitions.
/// Compiles WIT interface transition trampolines into native assembly stubs.
pub const CanonicalAbiJit = struct {
    allocator: std.mem.Allocator,
    stubs: std.ArrayList(ExecutableMemory),
    stub_cache: std.StringHashMap(CachedStubEntry),

    pub fn init(allocator: std.mem.Allocator) CanonicalAbiJit {
        return .{
            .allocator = allocator,
            .stubs = std.ArrayList(ExecutableMemory).empty,
            .stub_cache = std.StringHashMap(CachedStubEntry).init(allocator),
        };
    }

    pub fn deinit(self: *CanonicalAbiJit) void {
        var it = self.stub_cache.keyIterator();
        while (it.next()) |key_ptr| {
            self.allocator.free(key_ptr.*);
        }
        self.stub_cache.deinit();
        for (self.stubs.items) |*stub_mem| {
            stub_mem.deinit();
        }
        self.stubs.deinit(self.allocator);
    }

    pub fn supportsNativeCodegen() bool {
        return has_native_stub_codegen;
    }

    pub fn cachedStubCount(self: *const CanonicalAbiJit) usize {
        return self.stub_cache.count();
    }

    fn hashTypeList(hasher: *std.hash.Fnv1a_64, items: []const component.ComponentType, depth: usize) void {
        var len_buf: [8]u8 = undefined;
        std.mem.writeInt(u64, &len_buf, items.len, .little);
        hasher.update(&len_buf);
        if (depth > 32) return;
        for (items) |item| {
            const tag_byte: [1]u8 = .{@backingInt(std.meta.activeTag(item))};
            hasher.update(&tag_byte);
            switch (item) {
                .primitive => |p| hasher.update(&[_]u8{@backingInt(p)}),
                .own, .borrow => |r| {
                    var r_buf: [4]u8 = undefined;
                    std.mem.writeInt(u32, &r_buf, r, .little);
                    hasher.update(&r_buf);
                },
                .record => |rec| {
                    for (rec.fields) |f| {
                        hasher.update(f.name);
                        hashTypeList(hasher, &.{f.type}, depth + 1);
                    }
                },
                .tuple => |tup| hashTypeList(hasher, tup.fields, depth + 1),
                .option => |opt| hashTypeList(hasher, &.{opt.inner.*}, depth + 1),
                .list => |lst| hashTypeList(hasher, &.{lst.element.*}, depth + 1),
                .flags => |fl| {
                    for (fl.names) |n| hasher.update(n);
                },
                .@"enum" => |en| {
                    for (en.names) |n| hasher.update(n);
                },
                .variant => |v| {
                    for (v.cases) |c| {
                        hasher.update(c.name);
                        if (c.type) |ct| hashTypeList(hasher, &.{ct}, depth + 1);
                    }
                },
                .result => |res| {
                    if (res.ok) |ok_t| hashTypeList(hasher, &.{ok_t.*}, depth + 1);
                    if (res.err) |err_t| hashTypeList(hasher, &.{err_t.*}, depth + 1);
                },
            }
        }
    }

    fn computeSignatureHash(
        func_name: []const u8,
        params: []const component.ComponentType,
        results: []const component.ComponentType,
    ) u64 {
        var hasher = std.hash.Fnv1a_64.init();
        hasher.update(func_name);
        hashTypeList(&hasher, params, 0);
        hashTypeList(&hasher, results, 0);
        return hasher.final();
    }

    /// Compiles a native C-ABI bridge stub for lowering a WIT record type into flat register slots.
    pub fn compileRecordLowerStub(
        self: *CanonicalAbiJit,
        record_type: component.ComponentType,
    ) !FlatBridgeFn {
        if (record_type != .record) return error.ExpectedRecordType;
        return self.compileFlatBridgeStub(&.{record_type});
    }

    /// Compiles or retrieves a cached typed transition + flat bridge stub pair for `func_name`.
    pub fn getOrCompileTypedStub(
        self: *CanonicalAbiJit,
        func_name: []const u8,
        params: []const component.ComponentType,
        results: []const component.ComponentType,
    ) !CachedStubEntry {
        const sig_hash = computeSignatureHash(func_name, params, results);
        if (self.stub_cache.get(func_name)) |cached| {
            if (cached.signature_hash == sig_hash) {
                return cached;
            }
        }

        var flat_params = std.ArrayList(types.ValType).empty;
        defer flat_params.deinit(self.allocator);
        try CanonicalAbi.flattenParams(params, &flat_params, self.allocator);

        var flat_results = std.ArrayList(types.ValType).empty;
        defer flat_results.deinit(self.allocator);
        try CanonicalAbi.flattenResults(results, &flat_results, self.allocator);

        const transition_stub = try self.compileTypedTransitionStub(func_name, params, results);
        const flat_bridge = try self.compileFlatBridgeStub(params);

        const entry = CachedStubEntry{
            .transition_stub = transition_stub,
            .flat_bridge = flat_bridge,
            .flat_param_count = @intCast(flat_params.items.len),
            .flat_result_count = @intCast(flat_results.items.len),
            .signature_hash = sig_hash,
        };

        if (self.stub_cache.getPtr(func_name)) |existing_ptr| {
            existing_ptr.* = entry;
        } else {
            const owned_name = try self.allocator.dupe(u8, func_name);
            errdefer self.allocator.free(owned_name);
            try self.stub_cache.put(owned_name, entry);
        }
        return entry;
    }

    /// Compiles a native C-ABI trampoline stub preserving callee-saved registers
    /// and embedding a deterministic FNV-1a identity tag for `func_name`.
    pub fn compileTransitionStub(self: *CanonicalAbiJit, func_name: []const u8) !*const fn () callconv(.c) void {
        return self.compileStubInternal(func_name, false);
    }

    /// Compiles a typed transition stub after validating Canonical ABI layouts and flattening limits.
    pub fn compileTypedTransitionStub(
        self: *CanonicalAbiJit,
        func_name: []const u8,
        params: []const component.ComponentType,
        results: []const component.ComponentType,
    ) !*const fn () callconv(.c) void {
        var flat_params = std.ArrayList(@import("../types.zig").ValType).empty;
        defer flat_params.deinit(self.allocator);
        for (params) |pt| {
            _ = pt.getLayoutChecked() catch return error.LayoutOverflow;
        }
        try CanonicalAbi.flattenParams(params, &flat_params, self.allocator);

        var flat_results = std.ArrayList(@import("../types.zig").ValType).empty;
        defer flat_results.deinit(self.allocator);
        for (results) |rt| {
            _ = rt.getLayoutChecked() catch return error.LayoutOverflow;
        }
        try CanonicalAbi.flattenResults(results, &flat_results, self.allocator);

        return self.compileStubInternal(func_name, false);
    }

    /// Compiles a native C-ABI bridge stub `(src_slots: [*]const u64, dst_slots: [*]u64) -> u32`
    /// that marshals the exact flattened slot count (applying MaxFlatParams spill) and returns the slot count.
    pub fn compileFlatBridgeStub(
        self: *CanonicalAbiJit,
        params: []const component.ComponentType,
    ) !*const fn ([*]const u64, [*]u64) callconv(.c) u32 {
        var flat_params = std.ArrayList(@import("../types.zig").ValType).empty;
        defer flat_params.deinit(self.allocator);
        for (params) |pt| {
            _ = pt.getLayoutChecked() catch return error.LayoutOverflow;
        }
        try CanonicalAbi.flattenParams(params, &flat_params, self.allocator);
        const slot_count: u32 = @intCast(flat_params.items.len);
        const copy_bytes: u32 = slot_count * 8;

        var exec_mem = try ExecutableMemory.init(self.allocator, 128);
        errdefer exec_mem.deinit();
        try exec_mem.makeWritable();
        const p = exec_mem.ptr;
        var pos: usize = 0;

        if (comptime builtin.cpu.arch == .x86_64) {
            if (copy_bytes > 0) {
                if (comptime builtin.os.tag == .windows) {
                    const setup = [_]u8{
                        0x57, 0x56, // push rdi; push rsi
                        0x48, 0x89, 0xD7, // mov rdi, rdx (dst_slots)
                        0x48, 0x89, 0xCE, // mov rsi, rcx (src_slots)
                        0xB9, // mov ecx, copy_bytes
                    };
                    @memcpy(p[pos .. pos + setup.len], &setup);
                    pos += setup.len;
                    std.mem.writeInt(u32, p[pos..][0..4], copy_bytes, .little);
                    pos += 4;
                    @memcpy(p[pos .. pos + 4], &[_]u8{ 0xF3, 0xA4, 0x5E, 0x5F }); // rep movsb; pop rsi; pop rdi
                    pos += 4;
                } else {
                    const setup = [_]u8{
                        0x51, // push rcx
                        0x48, 0x87, 0xFE, // xchg rsi, rdi (rdi=dst, rsi=src)
                        0xB9, // mov ecx, copy_bytes
                    };
                    @memcpy(p[pos .. pos + setup.len], &setup);
                    pos += setup.len;
                    std.mem.writeInt(u32, p[pos..][0..4], copy_bytes, .little);
                    pos += 4;
                    @memcpy(p[pos .. pos + 3], &[_]u8{ 0xF3, 0xA4, 0x59 }); // rep movsb; pop rcx
                    pos += 3;
                }
            }
            p[pos] = 0xB8; // mov eax, slot_count
            pos += 1;
            std.mem.writeInt(u32, p[pos..][0..4], slot_count, .little);
            pos += 4;
            p[pos] = 0xC3; // ret
            pos += 1;
            @memset(p[pos..128], 0x90);
        } else if (comptime builtin.cpu.arch == .aarch64) {
            if (copy_bytes > 0) {
                // x0 = src, x1 = dst -> copy copy_bytes
                const movz_w2: u32 = 0x52800002 | ((copy_bytes & 0xFFFF) << 5);
                std.mem.writeInt(u32, p[pos..][0..4], movz_w2, .little);
                pos += 4;
                std.mem.writeInt(u32, p[pos..][0..4], 0x38401403, .little); // ldrb w3, [x0], #1
                pos += 4;
                std.mem.writeInt(u32, p[pos..][0..4], 0x38001423, .little); // strb w3, [x1], #1
                pos += 4;
                std.mem.writeInt(u32, p[pos..][0..4], 0x71000442, .little); // subs w2, w2, #1
                pos += 4;
                std.mem.writeInt(u32, p[pos..][0..4], 0x54FFFFA1, .little); // b.ne -12
                pos += 4;
            }
            const movz_w0: u32 = 0x52800000 | ((slot_count & 0xFFFF) << 5);
            std.mem.writeInt(u32, p[pos..][0..4], movz_w0, .little);
            pos += 4;
            std.mem.writeInt(u32, p[pos..][0..4], 0xD65F03C0, .little); // ret
            pos += 4;
            while (pos + 4 <= 128) : (pos += 4) {
                std.mem.writeInt(u32, p[pos..][0..4], 0xD503201F, .little);
            }
        } else {
            return error.UnsupportedArchitecture;
        }

        try exec_mem.makeExecutable();
        try self.stubs.append(self.allocator, exec_mem);
        return @ptrCast(@alignCast(exec_mem.ptr));
    }

    /// Compiles a recursive (async lift) stub that preserves callee-saved ABI state and
    /// sets up a 16-byte aligned re-entrant ABI transition frame.
    pub fn compileRecursiveStub(self: *CanonicalAbiJit, func_name: []const u8) !*const fn () callconv(.c) void {
        return self.compileStubInternal(func_name, true);
    }

    fn compileStubInternal(self: *CanonicalAbiJit, func_name: []const u8, recursive_frame: bool) !*const fn () callconv(.c) void {
        var fnv: u32 = 0x811c9dc5;
        for (func_name) |c| {
            fnv ^= @as(u32, c);
            fnv *%= 0x01000193;
        }

        var exec_mem = try ExecutableMemory.init(self.allocator, 128);
        errdefer exec_mem.deinit();

        try exec_mem.makeWritable();

        var pos: usize = 0;
        const p = exec_mem.ptr;

        if (comptime builtin.cpu.arch == .x86_64) {
            const prologue = [_]u8{
                0x55, // push rbp
                0x48, 0x89, 0xE5, // mov rbp, rsp
                0x53, // push rbx
                0x41, 0x54, // push r12
                0x41, 0x55, // push r13
                0x41, 0x56, // push r14
            };
            @memcpy(p[pos .. pos + prologue.len], &prologue);
            pos += prologue.len;

            if (recursive_frame) {
                const sub_rsp = [_]u8{ 0x48, 0x83, 0xEC, 0x20 }; // sub rsp, 32
                @memcpy(p[pos .. pos + sub_rsp.len], &sub_rsp);
                pos += sub_rsp.len;
            }

            p[pos] = 0x41;
            p[pos + 1] = 0xBB; // mov r11d, fnv
            std.mem.writeInt(u32, p[pos + 2 ..][0..4], fnv, .little);
            pos += 6;

            if (comptime builtin.os.tag == .windows) {
                @memcpy(p[pos .. pos + 3], &[_]u8{ 0x48, 0x89, 0xC8 }); // mov rax, rcx
            } else {
                @memcpy(p[pos .. pos + 3], &[_]u8{ 0x48, 0x89, 0xF8 }); // mov rax, rdi
            }
            pos += 3;

            if (recursive_frame) {
                const add_rsp = [_]u8{ 0x48, 0x83, 0xC4, 0x20 }; // add rsp, 32
                @memcpy(p[pos .. pos + add_rsp.len], &add_rsp);
                pos += add_rsp.len;
            }

            const epilogue = [_]u8{
                0x41, 0x5E, // pop r14
                0x41, 0x5D, // pop r13
                0x41, 0x5C, // pop r12
                0x5B, // pop rbx
                0x5D, // pop rbp
                0xC3, // ret
            };
            @memcpy(p[pos .. pos + epilogue.len], &epilogue);
            pos += epilogue.len;
        } else if (comptime builtin.cpu.arch == .aarch64) {
            const stp_pre_imm: u32 = if (recursive_frame) 0xA9BD7BFD else 0xA9BE7BFD; // stp x29, x30, [sp, #-frame]!
            std.mem.writeInt(u32, p[pos..][0..4], stp_pre_imm, .little);
            pos += 4;
            std.mem.writeInt(u32, p[pos..][0..4], 0x910003FD, .little); // mov x29, sp
            pos += 4;
            std.mem.writeInt(u32, p[pos..][0..4], 0xA9014FF3, .little); // stp x19, x20, [sp, #16]
            pos += 4;
            if (recursive_frame) {
                std.mem.writeInt(u32, p[pos..][0..4], 0xA90257F5, .little); // stp x21, x22, [sp, #32]
                pos += 4;
            }
            const movz_w9: u32 = 0x52800009 | ((fnv & 0xFFFF) << 5);
            const movk_w9: u32 = 0x72A00009 | (((fnv >> 16) & 0xFFFF) << 5);
            std.mem.writeInt(u32, p[pos..][0..4], movz_w9, .little);
            pos += 4;
            std.mem.writeInt(u32, p[pos..][0..4], movk_w9, .little);
            pos += 4;
            if (recursive_frame) {
                std.mem.writeInt(u32, p[pos..][0..4], 0xA94257F5, .little); // ldp x21, x22, [sp, #32]
                pos += 4;
            }
            std.mem.writeInt(u32, p[pos..][0..4], 0xA9414FF3, .little); // ldp x19, x20, [sp, #16]
            pos += 4;
            const ldp_post_imm: u32 = if (recursive_frame) 0xA8C37BFD else 0xA8C27BFD; // ldp x29, x30, [sp], #frame
            std.mem.writeInt(u32, p[pos..][0..4], ldp_post_imm, .little);
            pos += 4;
            std.mem.writeInt(u32, p[pos..][0..4], 0xD65F03C0, .little); // ret
            pos += 4;
        } else {
            return error.UnsupportedArchitecture;
        }

        if (comptime builtin.cpu.arch == .aarch64) {
            while (pos + 4 <= 128) : (pos += 4) {
                std.mem.writeInt(u32, p[pos..][0..4], 0xD503201F, .little); // ARM64 NOP
            }
        } else {
            @memset(p[pos..128], 0x90);
        }

        try exec_mem.makeExecutable();

        try self.stubs.append(self.allocator, exec_mem);
        const fn_ptr: *const fn () callconv(.c) void = @ptrCast(@alignCast(exec_mem.ptr));
        return fn_ptr;
    }
};
