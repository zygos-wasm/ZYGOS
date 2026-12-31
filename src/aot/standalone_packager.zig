const std = @import("std");
const builtin = @import("builtin");
const AotInstance = @import("instance.zig").AotInstance;

pub const TargetFormat = enum {
    pe32_plus_x86_64,
    elf64_x86_64,
    elf64_aarch64,

    pub fn hostDefault() TargetFormat {
        return switch (builtin.os.tag) {
            .windows => .pe32_plus_x86_64,
            else => switch (builtin.cpu.arch) {
                .aarch64 => .elf64_aarch64,
                else => .elf64_x86_64,
            },
        };
    }

    pub fn arch(self: TargetFormat) std.Target.Cpu.Arch {
        return switch (self) {
            .pe32_plus_x86_64, .elf64_x86_64 => .x86_64,
            .elf64_aarch64 => .aarch64,
        };
    }
};

pub const PackageError = error{
    EmptyMachineCode,
    InvalidFunctionIndex,
    NoEntryFunction,
    TargetArchitectureMismatch,
    ImportsNotSupportedInStandalone,
    CodeTooLarge,
    RelocationOverflow,
    OutOfMemory,
    FileCreateError,
    FileWriteError,
};

fn alignUp(val: u32, alignment: u32) u32 {
    return (val + alignment - 1) & ~(alignment - 1);
}

fn writeU16(buf: *std.ArrayList(u8), alloc: std.mem.Allocator, v: u16) !void {
    var b: [2]u8 = undefined;
    std.mem.writeInt(u16, &b, v, .little);
    try buf.appendSlice(alloc, &b);
}

fn writeU32(buf: *std.ArrayList(u8), alloc: std.mem.Allocator, v: u32) !void {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, v, .little);
    try buf.appendSlice(alloc, &b);
}

fn writeU64(buf: *std.ArrayList(u8), alloc: std.mem.Allocator, v: u64) !void {
    var b: [8]u8 = undefined;
    std.mem.writeInt(u64, &b, v, .little);
    try buf.appendSlice(alloc, &b);
}

fn patchRel32(buf: []u8, disp_pos: usize, target_pos: usize) PackageError!void {
    const next_pc = disp_pos + 4;
    const rel_i64 = @as(i64, @intCast(target_pos)) - @as(i64, @intCast(next_pc));
    const rel = std.math.cast(i32, rel_i64) orelse return error.RelocationOverflow;
    std.mem.writeInt(i32, buf[disp_pos..][0..4], rel, .little);
}

/// Emits a self-contained Windows PE32+ x86_64 console executable (`.exe`).
/// The entry point allocates a zeroed 128-byte VmContext on the stack, calls the
/// target AOT function, and returns EAX directly to `RtlUserThreadStart` as the exit code.
fn buildPe32PlusX86_64(
    allocator: std.mem.Allocator,
    machine_code: []const u8,
    entry_func_offset: usize,
) ![]u8 {
    // 41-byte Win64 entry stub padded with NOPs to 48 bytes
    var stub = [_]u8{
        0x48, 0x81, 0xEC, 0xA8, 0x00, 0x00, 0x00, // sub rsp, 168 (32B shadow + 128B VmContext + 8B align)
        0x31, 0xC0, // xor eax, eax
        0xB9, 0x0F, 0x00, 0x00, 0x00, // mov ecx, 15
        0x48, 0x89, 0x44, 0xCC, 0x20, // mov [rsp + rcx*8 + 32], rax
        0xFF, 0xC9, // dec ecx
        0x79, 0xF7, // jns -9
        0x48, 0x8D, 0x4C, 0x24, 0x20, // lea rcx, [rsp + 32]
        0xE8, 0x00, 0x00, 0x00, 0x00, // call rel32 (disp at offset 29)
        0x48, 0x81, 0xC4, 0xA8, 0x00, 0x00, 0x00, // add rsp, 168
        0xC3, // ret
        0x90, 0x90, 0x90, 0x90, 0x90, 0x90, 0x90, // nop pad to 48
    };
    try patchRel32(&stub, 29, stub.len + entry_func_offset);

    const text_len_u32 = std.math.cast(u32, stub.len + machine_code.len) orelse return error.CodeTooLarge;
    const file_align: u32 = 0x200;
    const sect_align: u32 = 0x1000;
    const size_of_headers: u32 = 0x200;
    const raw_text_size = alignUp(text_len_u32, file_align);
    const virt_text_aligned = alignUp(text_len_u32, sect_align);
    const size_of_image = sect_align + virt_text_aligned;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, size_of_headers + raw_text_size);

    // 1. DOS Header (64 bytes)
    try writeU16(&out, allocator, 0x5A4D); // "MZ"
    try out.appendNTimes(allocator, 0, 58);
    try writeU32(&out, allocator, 0x40); // e_lfanew = 64

    // 2. PE Signature (4 bytes)
    try out.appendSlice(allocator, "PE\x00\x00");

    // 3. COFF File Header (20 bytes)
    try writeU16(&out, allocator, 0x8664); // IMAGE_FILE_MACHINE_AMD64
    try writeU16(&out, allocator, 1); // NumberOfSections
    try writeU32(&out, allocator, 0); // TimeDateStamp
    try writeU32(&out, allocator, 0); // PointerToSymbolTable
    try writeU32(&out, allocator, 0); // NumberOfSymbols
    try writeU16(&out, allocator, 240); // SizeOfOptionalHeader (PE32+)
    try writeU16(&out, allocator, 0x0022); // EXECUTABLE_IMAGE | LARGE_ADDRESS_AWARE

    // 4. Optional Header PE32+ (240 bytes)
    try writeU16(&out, allocator, 0x020B); // PE32+ Magic
    try out.append(allocator, 14); // MajorLinkerVersion
    try out.append(allocator, 0); // MinorLinkerVersion
    try writeU32(&out, allocator, raw_text_size); // SizeOfCode
    try writeU32(&out, allocator, 0); // SizeOfInitializedData
    try writeU32(&out, allocator, 0); // SizeOfUninitializedData
    try writeU32(&out, allocator, sect_align); // AddressOfEntryPoint (0x1000)
    try writeU32(&out, allocator, sect_align); // BaseOfCode (0x1000)
    try writeU64(&out, allocator, 0x0000000140000000); // ImageBase
    try writeU32(&out, allocator, sect_align); // SectionAlignment
    try writeU32(&out, allocator, file_align); // FileAlignment
    try writeU16(&out, allocator, 6); // MajorOperatingSystemVersion
    try writeU16(&out, allocator, 0); // MinorOperatingSystemVersion
    try writeU16(&out, allocator, 0); // MajorImageVersion
    try writeU16(&out, allocator, 0); // MinorImageVersion
    try writeU16(&out, allocator, 6); // MajorSubsystemVersion
    try writeU16(&out, allocator, 0); // MinorSubsystemVersion
    try writeU32(&out, allocator, 0); // Win32VersionValue
    try writeU32(&out, allocator, size_of_image); // SizeOfImage
    try writeU32(&out, allocator, size_of_headers); // SizeOfHeaders
    try writeU32(&out, allocator, 0); // CheckSum
    try writeU16(&out, allocator, 3); // Subsystem: IMAGE_SUBSYSTEM_WINDOWS_CUI
    try writeU16(&out, allocator, 0x8100); // DllCharacteristics: NX_COMPAT | TERMINAL_SERVER_AWARE
    try writeU64(&out, allocator, 0x100000); // SizeOfStackReserve
    try writeU64(&out, allocator, 0x1000); // SizeOfStackCommit
    try writeU64(&out, allocator, 0x100000); // SizeOfHeapReserve
    try writeU64(&out, allocator, 0x1000); // SizeOfHeapCommit
    try writeU32(&out, allocator, 0); // LoaderFlags
    try writeU32(&out, allocator, 16); // NumberOfRvaAndSizes
    try out.appendNTimes(allocator, 0, 16 * 8); // Data Directories

    // 5. Section Header: .text (40 bytes)
    try out.appendSlice(allocator, ".text\x00\x00\x00");
    try writeU32(&out, allocator, text_len_u32); // VirtualSize
    try writeU32(&out, allocator, sect_align); // VirtualAddress (0x1000)
    try writeU32(&out, allocator, raw_text_size); // SizeOfRawData
    try writeU32(&out, allocator, size_of_headers); // PointerToRawData (0x200)
    try writeU32(&out, allocator, 0); // PointerToRelocations
    try writeU32(&out, allocator, 0); // PointerToLinenumbers
    try writeU16(&out, allocator, 0); // NumberOfRelocations
    try writeU16(&out, allocator, 0); // NumberOfLinenumbers
    try writeU32(&out, allocator, 0x60000020); // CNT_CODE | MEM_EXECUTE | MEM_READ

    // Pad headers to FileAlignment (0x200)
    if (out.items.len < size_of_headers) {
        try out.appendNTimes(allocator, 0, size_of_headers - out.items.len);
    }

    // 6. .text Section Content
    try out.appendSlice(allocator, &stub);
    try out.appendSlice(allocator, machine_code);
    const total_file_len = size_of_headers + raw_text_size;
    if (out.items.len < total_file_len) {
        try out.appendNTimes(allocator, 0, total_file_len - out.items.len);
    }

    return out.toOwnedSlice(allocator);
}

fn appendElf64Headers(
    out: *std.ArrayList(u8),
    alloc: std.mem.Allocator,
    e_machine: u16,
    code_offset: u64,
    total_size: u64,
) !void {
    const base_vaddr: u64 = 0x400000;
    // Elf64_Ehdr (64 bytes)
    try out.appendSlice(alloc, "\x7fELF");
    try out.append(alloc, 2); // ELFCLASS64
    try out.append(alloc, 1); // ELFDATA2LSB
    try out.append(alloc, 1); // EV_CURRENT
    try out.append(alloc, 0); // ELFOSABI_NONE
    try out.appendNTimes(alloc, 0, 8); // EI_ABIVERSION + EI_PAD
    try writeU16(out, alloc, 2); // ET_EXEC
    try writeU16(out, alloc, e_machine);
    try writeU32(out, alloc, 1); // e_version
    try writeU64(out, alloc, base_vaddr + code_offset); // e_entry
    try writeU64(out, alloc, 64); // e_phoff
    try writeU64(out, alloc, 0); // e_shoff
    try writeU32(out, alloc, 0); // e_flags
    try writeU16(out, alloc, 64); // e_ehsize
    try writeU16(out, alloc, 56); // e_phentsize
    try writeU16(out, alloc, 1); // e_phnum
    try writeU16(out, alloc, 64); // e_shentsize
    try writeU16(out, alloc, 0); // e_shnum
    try writeU16(out, alloc, 0); // e_shstrndx

    // Elf64_Phdr (56 bytes)
    try writeU32(out, alloc, 1); // PT_LOAD
    try writeU32(out, alloc, 5); // PF_R | PF_X
    try writeU64(out, alloc, 0); // p_offset
    try writeU64(out, alloc, base_vaddr); // p_vaddr
    try writeU64(out, alloc, base_vaddr); // p_paddr
    try writeU64(out, alloc, total_size); // p_filesz
    try writeU64(out, alloc, total_size); // p_memsz
    try writeU64(out, alloc, 0x1000); // p_align

    if (out.items.len < code_offset) {
        try out.appendNTimes(alloc, 0, @as(usize, @intCast(code_offset)) - out.items.len);
    }
}

/// Emits a self-contained Linux ELF64 x86_64 executable (`PT_LOAD` RX at `0x400000`).
fn buildElf64X86_64(
    allocator: std.mem.Allocator,
    machine_code: []const u8,
    entry_func_offset: usize,
) ![]u8 {
    // 41-byte SysV _start stub padded to 48 bytes
    var stub = [_]u8{
        0x48, 0x81, 0xEC, 0x80, 0x00, 0x00, 0x00, // sub rsp, 128
        0x31, 0xC0, // xor eax, eax
        0xB9, 0x0F, 0x00, 0x00, 0x00, // mov ecx, 15
        0x48, 0x89, 0x04, 0xCC, // mov [rsp + rcx*8], rax
        0xFF, 0xC9, // dec ecx
        0x79, 0xF8, // jns -8
        0x48, 0x89, 0xE7, // mov rdi, rsp
        0xE8, 0x00, 0x00, 0x00, 0x00, // call rel32 (disp at offset 26)
        0x89, 0xC7, // mov edi, eax
        0xB8, 0x3C, 0x00, 0x00, 0x00, // mov eax, 60 (SYS_exit)
        0x0F, 0x05, // syscall
        0x0F, 0x0B, // ud2
        0x90, 0x90, 0x90, 0x90, 0x90, 0x90, 0x90, // nop pad to 48
    };
    try patchRel32(&stub, 26, stub.len + entry_func_offset);

    const code_offset: u64 = 0x80;
    const total_size: u64 = code_offset + stub.len + machine_code.len;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, @intCast(total_size));

    try appendElf64Headers(&out, allocator, 62, code_offset, total_size);
    try out.appendSlice(allocator, &stub);
    try out.appendSlice(allocator, machine_code);
    return out.toOwnedSlice(allocator);
}

/// Emits a self-contained Linux ELF64 AArch64 executable (`PT_LOAD` RX at `0x400000`).
fn buildElf64Aarch64(
    allocator: std.mem.Allocator,
    machine_code: []const u8,
    entry_func_offset: usize,
) ![]u8 {
    if ((entry_func_offset & 3) != 0) return error.InvalidFunctionIndex;
    const stub_words: usize = 14;
    const stub_bytes_len: usize = stub_words * 4;
    const bl_word_idx: usize = 10;
    const branch_byte_delta = @as(i64, @intCast(stub_bytes_len + entry_func_offset)) - @as(i64, @intCast(bl_word_idx * 4));
    const branch_imm26 = std.math.cast(i26, @divExact(branch_byte_delta, 4)) orelse return error.RelocationOverflow;
    const bl_insn: u32 = 0x94000000 | @as(u32, @as(u26, @bitCast(branch_imm26)));

    var insns = [stub_words]u32{
        0xD10203FF, // sub sp, sp, #128
        0xA9007FFF, // stp xzr, xzr, [sp, #0]
        0xA9017FFF, // stp xzr, xzr, [sp, #16]
        0xA9027FFF, // stp xzr, xzr, [sp, #32]
        0xA9037FFF, // stp xzr, xzr, [sp, #48]
        0xA9047FFF, // stp xzr, xzr, [sp, #64]
        0xA9057FFF, // stp xzr, xzr, [sp, #80]
        0xA9067FFF, // stp xzr, xzr, [sp, #96]
        0xA9077FFF, // stp xzr, xzr, [sp, #112]
        0x910003E0, // mov x0, sp
        bl_insn, // bl target
        0x52800BA8, // mov w8, #93 (SYS_exit)
        0xD4000001, // svc #0
        0xD4200000, // brk #0
    };

    const code_offset: u64 = 0x80;
    const total_size: u64 = code_offset + stub_bytes_len + machine_code.len;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, @intCast(total_size));

    try appendElf64Headers(&out, allocator, 183, code_offset, total_size);
    for (&insns) |insn| {
        try writeU32(&out, allocator, insn);
    }
    try out.appendSlice(allocator, machine_code);
    return out.toOwnedSlice(allocator);
}

/// Packages raw compiled native machine code into a standalone OS executable (`PE32+` or `ELF64`).
pub fn packageExecutable(
    allocator: std.mem.Allocator,
    machine_code: []const u8,
    entry_func_offset: usize,
    target: TargetFormat,
) ![]u8 {
    if (machine_code.len == 0) return error.EmptyMachineCode;
    if (entry_func_offset >= machine_code.len) return error.InvalidFunctionIndex;

    return switch (target) {
        .pe32_plus_x86_64 => buildPe32PlusX86_64(allocator, machine_code, entry_func_offset),
        .elf64_x86_64 => buildElf64X86_64(allocator, machine_code, entry_func_offset),
        .elf64_aarch64 => buildElf64Aarch64(allocator, machine_code, entry_func_offset),
    };
}

/// Packages compiled machine code whose architecture is `code_arch` into a
/// standalone executable, refusing any mismatch with `target.arch()`.
pub fn packageCompiledCode(
    allocator: std.mem.Allocator,
    machine_code: []const u8,
    function_offsets: []const usize,
    imported_funcs: usize,
    code_arch: std.Target.Cpu.Arch,
    func_idx: u32,
    target: TargetFormat,
) ![]u8 {
    if (code_arch != target.arch()) return error.TargetArchitectureMismatch;
    if (imported_funcs != 0) return error.ImportsNotSupportedInStandalone;
    if (func_idx >= function_offsets.len) return error.InvalidFunctionIndex;
    return packageExecutable(allocator, machine_code, function_offsets[func_idx], target);
}

/// Packages a compiled `AotInstance` function `() -> i32` into a standalone OS executable.
pub fn packageAotInstance(
    allocator: std.mem.Allocator,
    inst: *const AotInstance,
    func_idx: u32,
    target: TargetFormat,
) ![]u8 {
    const code_slice = inst.memory.ptr[0..inst.memory.len];
    return packageCompiledCode(allocator, code_slice, inst.function_offsets, inst.imported_funcs, builtin.cpu.arch, func_idx, target);
}

/// Writes an emitted standalone executable to `out_path` and marks it executable on POSIX.
pub fn writeExecutableToFile(exe_bytes: []const u8, out_path: []const u8) !void {
    var cwd = std.Io.Dir.cwd();
    var file = cwd.createFile(std.Options.debug_io, out_path, .{}) catch return error.FileCreateError;
    defer file.close(std.Options.debug_io);
    file.writeStreamingAll(std.Options.debug_io, exe_bytes) catch return error.FileWriteError;
    if (comptime builtin.os.tag == .linux) {
        if (builtin.link_libc) {
            _ = std.c.fchmod(file.handle, 0o755);
        } else {
            _ = std.os.linux.syscall2(.fchmod, @as(usize, @bitCast(@as(isize, file.handle))), 0o755);
        }
    } else if (comptime builtin.os.tag != .windows and builtin.os.tag != .freestanding) {
        _ = std.c.fchmod(file.handle, 0o755);
    }
}
