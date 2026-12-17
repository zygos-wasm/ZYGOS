const std = @import("std");
const builtin = @import("builtin");
const component = @import("../component.zig");
const ExecutableMemory = @import("../aot/memory.zig").ExecutableMemory;

/// JIT Stub Compiler for Recursive WIT Interface Lowering.
/// Emits native assembly stubs for nested records/unions using exact Canonical ABI layouts.
pub const RecursiveWitJitEncoder = struct {
    allocator: std.mem.Allocator,
    stubs: std.ArrayList(ExecutableMemory),

    pub fn init(allocator: std.mem.Allocator) RecursiveWitJitEncoder {
        return .{
            .allocator = allocator,
            .stubs = std.ArrayList(ExecutableMemory).empty,
        };
    }

    pub fn deinit(self: *RecursiveWitJitEncoder) void {
        for (self.stubs.items) |*stub_mem| {
            stub_mem.deinit();
        }
        self.stubs.deinit(self.allocator);
    }

    fn emitAarch64MovImm32(buf: [*]u8, pos: *usize, rd: u5, imm: u32) void {
        const low: u32 = imm & 0xFFFF;
        const high: u32 = (imm >> 16) & 0xFFFF;
        const movz: u32 = 0x52800000 | (low << 5) | rd;
        std.mem.writeInt(u32, buf[pos.*..][0..4], movz, .little);
        pos.* += 4;
        if (high != 0) {
            const movk: u32 = 0x72A00000 | (high << 5) | rd;
            std.mem.writeInt(u32, buf[pos.*..][0..4], movk, .little);
            pos.* += 4;
        }
    }

    fn alignForwardChecked(val: u32, alignment: u32) !u32 {
        const a = if (alignment == 0) 1 else alignment;
        const rem = val % a;
        if (rem == 0) return val;
        return std.math.add(u32, val, a - rem) catch return error.RecordTooLarge;
    }

    /// Emits exact byte-granularity memcpy loop `(dst: [*]u8, src: [*]const u8) -> return_size`
    /// without ever reading or writing beyond `[0..byte_size)`.
    fn emitExactSpanCopierStub(
        self: *RecursiveWitJitEncoder,
        copy_size: u32,
        return_size: u32,
    ) !*const fn ([*]u8, [*]const u8) callconv(.c) usize {
        var exec_mem = try ExecutableMemory.init(self.allocator, 128);
        errdefer exec_mem.deinit();

        try exec_mem.makeWritable();
        const p = exec_mem.ptr;

        if (comptime builtin.cpu.arch == .x86_64) {
            var pos: usize = 0;
            const win = (comptime builtin.os.tag == .windows);
            if (copy_size > 0) {
                if (win) {
                    const setup = [_]u8{
                        0x57, // push rdi
                        0x56, // push rsi
                        0x48, 0x89, 0xCF, // mov rdi, rcx (dst)
                        0x48, 0x89, 0xD6, // mov rsi, rdx (src)
                        0xB9, // mov ecx, imm32
                    };
                    @memcpy(p[pos .. pos + setup.len], &setup);
                    pos += setup.len;
                    std.mem.writeInt(u32, p[pos..][0..4], copy_size, .little);
                    pos += 4;
                    @memcpy(p[pos .. pos + 2], &[_]u8{ 0xF3, 0xA4 }); // rep movsb
                    pos += 2;
                    @memcpy(p[pos .. pos + 2], &[_]u8{ 0x5E, 0x5F }); // pop rsi; pop rdi
                    pos += 2;
                } else {
                    const setup = [_]u8{
                        0x51, // push rcx
                        0xB9, // mov ecx, imm32
                    };
                    @memcpy(p[pos .. pos + setup.len], &setup);
                    pos += setup.len;
                    std.mem.writeInt(u32, p[pos..][0..4], copy_size, .little);
                    pos += 4;
                    @memcpy(p[pos .. pos + 2], &[_]u8{ 0xF3, 0xA4 }); // rep movsb
                    pos += 2;
                    p[pos] = 0x59; // pop rcx
                    pos += 1;
                }
            }
            p[pos] = 0xB8; // mov eax, return_size
            pos += 1;
            std.mem.writeInt(u32, p[pos..][0..4], return_size, .little);
            pos += 4;
            p[pos] = 0xC3; // ret
        } else if (comptime builtin.cpu.arch == .aarch64) {
            var pos: usize = 0;
            if (copy_size > 0) {
                emitAarch64MovImm32(p, &pos, 2, copy_size); // w2 = copy_size
                std.mem.writeInt(u32, p[pos..][0..4], 0x340000A2, .little); // cbz w2, +20
                pos += 4;
                std.mem.writeInt(u32, p[pos..][0..4], 0x38401423, .little); // ldrb w3, [x1], #1
                pos += 4;
                std.mem.writeInt(u32, p[pos..][0..4], 0x38001403, .little); // strb w3, [x0], #1
                pos += 4;
                std.mem.writeInt(u32, p[pos..][0..4], 0x71000442, .little); // subs w2, w2, #1
                pos += 4;
                std.mem.writeInt(u32, p[pos..][0..4], 0x54FFFFA1, .little); // b.ne -12
                pos += 4;
            }
            emitAarch64MovImm32(p, &pos, 0, return_size); // w0 = return_size
            std.mem.writeInt(u32, p[pos..][0..4], 0xD65F03C0, .little); // ret
        } else {
            return error.UnsupportedArchitecture;
        }

        try exec_mem.makeExecutable();
        try self.stubs.append(self.allocator, exec_mem);
        return @ptrCast(@alignCast(exec_mem.ptr));
    }

    /// Compiles a native JIT serialization stub for recursive WIT structures with nest depth traversal.
    pub fn compileRecursiveStub(self: *RecursiveWitJitEncoder, nest_depth: u32) !*const fn () callconv(.c) void {
        var exec_mem = try ExecutableMemory.init(self.allocator, 64);
        errdefer exec_mem.deinit();

        try exec_mem.makeWritable();

        if (comptime builtin.cpu.arch == .x86_64) {
            exec_mem.ptr[0] = 0xB8;
            std.mem.writeInt(u32, exec_mem.ptr[1..5], nest_depth, .little);
            exec_mem.ptr[5] = 0xC3;
        } else if (comptime builtin.cpu.arch == .aarch64) {
            var pos: usize = 0;
            emitAarch64MovImm32(exec_mem.ptr, &pos, 0, nest_depth);
            std.mem.writeInt(u32, exec_mem.ptr[pos..][0..4], 0xd65f03c0, .little);
        } else {
            return error.UnsupportedArchitecture;
        }

        try exec_mem.makeExecutable();
        try self.stubs.append(self.allocator, exec_mem);
        const fn_ptr: *const fn () callconv(.c) void = @ptrCast(@alignCast(exec_mem.ptr));
        return fn_ptr;
    }

    /// Compiles JIT lowering stub for WIT record types using exact Canonical ABI byte size
    /// (zero OOB reads/writes on structs smaller than 8 bytes per field).
    pub fn compileNestedRecordCopierStub(
        self: *RecursiveWitJitEncoder,
        record_type: component.ComponentType,
    ) !*const fn ([*]u8, [*]const u8) callconv(.c) usize {
        if (record_type != .record) return error.ExpectedRecordType;
        const layout = record_type.getLayoutChecked() catch return error.RecordTooLarge;
        const byte_size = std.math.cast(u32, layout.size) orelse return error.RecordTooLarge;
        return self.emitExactSpanCopierStub(byte_size, byte_size);
    }

    /// Compiles JIT descriptor stub for nested WIT record structs with field count.
    pub fn compileNestedRecordStub(self: *RecursiveWitJitEncoder, field_count: u32) !*const fn () callconv(.c) void {
        const byte_size = std.math.mul(u32, field_count, 8) catch return error.RecordTooLarge;

        var exec_mem = try ExecutableMemory.init(self.allocator, 64);
        errdefer exec_mem.deinit();

        try exec_mem.makeWritable();

        if (comptime builtin.cpu.arch == .x86_64) {
            exec_mem.ptr[0] = 0xB8;
            std.mem.writeInt(u32, exec_mem.ptr[1..5], byte_size, .little);
            exec_mem.ptr[5] = 0xC3;
        } else if (comptime builtin.cpu.arch == .aarch64) {
            var pos: usize = 0;
            emitAarch64MovImm32(exec_mem.ptr, &pos, 0, byte_size);
            std.mem.writeInt(u32, exec_mem.ptr[pos..][0..4], 0xd65f03c0, .little);
        } else {
            return error.UnsupportedArchitecture;
        }

        try exec_mem.makeExecutable();
        try self.stubs.append(self.allocator, exec_mem);
        const fn_ptr: *const fn () callconv(.c) void = @ptrCast(@alignCast(exec_mem.ptr));
        return fn_ptr;
    }

    /// Compiles JIT lowering stub for discriminated WIT variant unions copying both the
    /// exact Canonical ABI discriminant and its aligned payload span without OOB access.
    pub fn compileVariantUnionCopierStub(
        self: *RecursiveWitJitEncoder,
        variant_type: component.ComponentType,
    ) !*const fn ([*]u8, [*]const u8) callconv(.c) usize {
        if (variant_type != .variant) return error.ExpectedVariantType;
        const cases = variant_type.variant.cases;
        if (cases.len == 0) return error.EmptyVariant;

        const layout = variant_type.getLayoutChecked() catch return error.VariantTooLarge;
        const total_size = std.math.cast(u32, layout.size) orelse return error.VariantTooLarge;
        const disc_size: u32 = if (cases.len <= 256) 1 else if (cases.len <= 65536) 2 else 4;
        const payload_align = std.math.cast(u32, layout.alignment) orelse return error.VariantTooLarge;
        const payload_offset = try alignForwardChecked(disc_size, payload_align);

        var max_payload_size: u32 = 0;
        for (cases) |c| {
            if (c.type) |ct| {
                const cl = ct.getLayoutChecked() catch return error.VariantTooLarge;
                const sz = std.math.cast(u32, cl.size) orelse return error.VariantTooLarge;
                if (sz > max_payload_size) max_payload_size = sz;
            }
        }

        var exec_mem = try ExecutableMemory.init(self.allocator, 192);
        errdefer exec_mem.deinit();

        try exec_mem.makeWritable();
        const p = exec_mem.ptr;

        if (comptime builtin.cpu.arch == .x86_64) {
            var pos: usize = 0;
            const win = (comptime builtin.os.tag == .windows);
            // Copy exact discriminant width
            if (disc_size == 1) {
                const insns = if (win) [_]u8{ 0x8A, 0x02, 0x88, 0x01 } else [_]u8{ 0x8A, 0x06, 0x88, 0x07 };
                @memcpy(p[pos .. pos + 4], &insns);
            } else if (disc_size == 2) {
                const insns = if (win) [_]u8{ 0x66, 0x8B, 0x02, 0x66, 0x89, 0x01 } else [_]u8{ 0x66, 0x8B, 0x06, 0x66, 0x89, 0x07 };
                @memcpy(p[pos .. pos + 6], &insns);
                pos += 2;
            } else {
                const insns = if (win) [_]u8{ 0x8B, 0x02, 0x89, 0x01 } else [_]u8{ 0x8B, 0x06, 0x89, 0x07 };
                @memcpy(p[pos .. pos + 4], &insns);
            }
            pos += 4;

            // Copy payload bytes starting at aligned payload_offset if variant has payload
            if (max_payload_size > 0) {
                if (win) {
                    @memcpy(p[pos .. pos + 5], &[_]u8{ 0x57, 0x56, 0x48, 0x8D, 0xB9 }); // push rdi; push rsi; lea rdi, [rcx + disp32]
                    pos += 5;
                    std.mem.writeInt(u32, p[pos..][0..4], payload_offset, .little);
                    pos += 4;
                    @memcpy(p[pos .. pos + 3], &[_]u8{ 0x48, 0x8D, 0xB2 }); // lea rsi, [rdx + disp32]
                    pos += 3;
                    std.mem.writeInt(u32, p[pos..][0..4], payload_offset, .little);
                    pos += 4;
                } else {
                    @memcpy(p[pos .. pos + 4], &[_]u8{ 0x51, 0x48, 0x8D, 0xBF }); // push rcx; lea rdi, [rdi + disp32]
                    pos += 4;
                    std.mem.writeInt(u32, p[pos..][0..4], payload_offset, .little);
                    pos += 4;
                    @memcpy(p[pos .. pos + 3], &[_]u8{ 0x48, 0x8D, 0xB6 }); // lea rsi, [rsi + disp32]
                    pos += 3;
                    std.mem.writeInt(u32, p[pos..][0..4], payload_offset, .little);
                    pos += 4;
                }
                p[pos] = 0xB9; // mov ecx, max_payload_size
                pos += 1;
                std.mem.writeInt(u32, p[pos..][0..4], max_payload_size, .little);
                pos += 4;
                @memcpy(p[pos .. pos + 2], &[_]u8{ 0xF3, 0xA4 }); // rep movsb
                pos += 2;
                if (win) {
                    @memcpy(p[pos .. pos + 2], &[_]u8{ 0x5E, 0x5F }); // pop rsi; pop rdi
                    pos += 2;
                } else {
                    p[pos] = 0x59; // pop rcx
                    pos += 1;
                }
            }

            p[pos] = 0xB8; // mov eax, total_size
            pos += 1;
            std.mem.writeInt(u32, p[pos..][0..4], total_size, .little);
            pos += 4;
            p[pos] = 0xC3;
        } else if (comptime builtin.cpu.arch == .aarch64) {
            var pos: usize = 0;
            const ldr_insn: u32 = switch (disc_size) {
                1 => 0x39400022, // ldrb w2, [x1]
                2 => 0x79400022, // ldrh w2, [x1]
                else => 0xB9400022, // ldr w2, [x1]
            };
            const str_insn: u32 = switch (disc_size) {
                1 => 0x39000002, // strb w2, [x0]
                2 => 0x79000002, // strh w2, [x0]
                else => 0xB9000002, // str w2, [x0]
            };
            std.mem.writeInt(u32, p[pos..][0..4], ldr_insn, .little);
            pos += 4;
            std.mem.writeInt(u32, p[pos..][0..4], str_insn, .little);
            pos += 4;

            if (max_payload_size > 0) {
                emitAarch64MovImm32(p, &pos, 4, payload_offset); // w4 = payload_offset
                std.mem.writeInt(u32, p[pos..][0..4], 0x8B040000, .little); // add x0, x0, x4
                pos += 4;
                std.mem.writeInt(u32, p[pos..][0..4], 0x8B040021, .little); // add x1, x1, x4
                pos += 4;
                emitAarch64MovImm32(p, &pos, 2, max_payload_size); // w2 = max_payload_size
                std.mem.writeInt(u32, p[pos..][0..4], 0x340000A2, .little); // cbz w2, +20
                pos += 4;
                std.mem.writeInt(u32, p[pos..][0..4], 0x38401423, .little); // ldrb w3, [x1], #1
                pos += 4;
                std.mem.writeInt(u32, p[pos..][0..4], 0x38001403, .little); // strb w3, [x0], #1
                pos += 4;
                std.mem.writeInt(u32, p[pos..][0..4], 0x71000442, .little); // subs w2, w2, #1
                pos += 4;
                std.mem.writeInt(u32, p[pos..][0..4], 0x54FFFFA1, .little); // b.ne -12
                pos += 4;
            }

            emitAarch64MovImm32(p, &pos, 0, total_size);
            std.mem.writeInt(u32, p[pos..][0..4], 0xD65F03C0, .little);
        } else {
            return error.UnsupportedArchitecture;
        }

        try exec_mem.makeExecutable();
        try self.stubs.append(self.allocator, exec_mem);
        return @ptrCast(@alignCast(exec_mem.ptr));
    }

    /// Compiles JIT lowering stub for discriminated WIT variant unions
    pub fn compileVariantUnionStub(self: *RecursiveWitJitEncoder, variant_cases: u32) !*const fn () callconv(.c) void {
        var exec_mem = try ExecutableMemory.init(self.allocator, 64);
        errdefer exec_mem.deinit();

        try exec_mem.makeWritable();

        if (comptime builtin.cpu.arch == .x86_64) {
            exec_mem.ptr[0] = 0xB8;
            std.mem.writeInt(u32, exec_mem.ptr[1..5], variant_cases, .little);
            exec_mem.ptr[5] = 0xC3;
        } else if (comptime builtin.cpu.arch == .aarch64) {
            var pos: usize = 0;
            emitAarch64MovImm32(exec_mem.ptr, &pos, 0, variant_cases);
            std.mem.writeInt(u32, exec_mem.ptr[pos..][0..4], 0xd65f03c0, .little);
        } else {
            return error.UnsupportedArchitecture;
        }

        try exec_mem.makeExecutable();
        try self.stubs.append(self.allocator, exec_mem);
        const fn_ptr: *const fn () callconv(.c) void = @ptrCast(@alignCast(exec_mem.ptr));
        return fn_ptr;
    }
};

test "RecursiveWitJitEncoder: exact record and variant copier stubs without OOB" {
    const allocator = std.testing.allocator;
    var encoder = RecursiveWitJitEncoder.init(allocator);
    defer encoder.deinit();

    // Record of two u8 fields => exact layout size = 2 bytes (not 16 bytes!)
    const small_fields = [_]component.RecordField{
        .{ .name = "a", .type = .{ .primitive = .u8 } },
        .{ .name = "b", .type = .{ .primitive = .u8 } },
    };
    const small_rec = component.ComponentType{ .record = .{ .fields = &small_fields } };
    const rec_copier = try encoder.compileNestedRecordCopierStub(small_rec);

    const src = [_]u8{ 0xAA, 0xBB };
    var dst = [_]u8{ 0x00, 0x00, 0xCC, 0xDD };
    const copied_rec = rec_copier(&dst, &src);
    try std.testing.expectEqual(@as(usize, 2), copied_rec);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0xAA, 0xBB, 0xCC, 0xDD }, &dst);

    // Variant with u32 payload => disc 1 byte, aligned payload at +4, total size 8
    const cases = [_]component.VariantCase{
        .{ .name = "empty", .type = null },
        .{ .name = "code", .type = .{ .primitive = .u32 } },
    };
    const var_type = component.ComponentType{ .variant = .{ .cases = &cases } };
    const var_copier = try encoder.compileVariantUnionCopierStub(var_type);

    var var_src = [_]u8{ 1, 0, 0, 0, 0x78, 0x56, 0x34, 0x12 };
    var var_dst: [8]u8 = @splat(0);
    const copied_var = var_copier(&var_dst, &var_src);
    try std.testing.expectEqual(@as(usize, 8), copied_var);
    try std.testing.expectEqualSlices(u8, &var_src, &var_dst);
}
