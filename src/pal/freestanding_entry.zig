//! freestanding_entry.zig — Self-contained WASM32-Freestanding Root & Runtime Entry
//!
//! Provides a pure static freestanding WebAssembly evaluator and deterministic
//! static heap allocator backed by wasm_ring0_decoder, wasm_ring0_vm, and
//! wasm32_freestanding PAL without OS dependencies, WASI, JIT, or std.fmt.

const std = @import("std");
const builtin = @import("builtin");
const decoder = @import("wasm_ring0_decoder.zig");
const vm_mod = @import("wasm_ring0_vm.zig");
const pal = @import("pal.zig");

pub const ActivePAL = pal.ActiveFreestandingPAL;
pub const Wasm32FreestandingPAL = pal.wasm32_freestanding.Wasm32FreestandingPAL;
pub const WasmModule = decoder.WasmModule;
pub const WasmValue = decoder.WasmValue;
pub const WasmVm = vm_mod.WasmVm;

pub const FREESTANDING_VERSION: u32 = 1_000;

pub const Status = struct {
    pub const ok: i32 = 0;
    pub const invalid_argument: i32 = -1;
    pub const invalid_module: i32 = -2;
    pub const export_not_found: i32 = -3;
    pub const trap_division_by_zero: i32 = -4;
    pub const trap_integer_overflow: i32 = -5;
    pub const trap_memory_oob: i32 = -6;
    pub const trap_unreachable: i32 = -7;
    pub const trap_stack: i32 = -8;
    pub const unsupported: i32 = -9;
};

const HEAP_SIZE: usize = 32768;
const BLOCK_ALIGN: usize = 16;
const HEADER_SIZE: usize = 16;

pub const STATIC_HEAP_BYTES: usize = HEAP_SIZE;
pub const STATIC_VM_BYTES: usize = @sizeOf(WasmVm);
pub const STATIC_VM_CONTROL_BYTES: usize = @sizeOf(WasmVm) - 65536;

const BlockHeader = struct {
    size_and_flag: usize,

    inline fn size(self: *const BlockHeader) usize {
        return self.size_and_flag & ~@as(usize, 1);
    }

    inline fn isAllocated(self: *const BlockHeader) bool {
        return (self.size_and_flag & 1) != 0;
    }

    inline fn set(self: *BlockHeader, block_size: usize, allocated: bool) void {
        self.size_and_flag = (block_size & ~@as(usize, 1)) | @intFromBool(allocated);
    }
};

var heap_buf: [HEAP_SIZE]u8 align(BLOCK_ALIGN) = @splat(0);
var heap_initialized: bool = false;
var vm_instance: WasmVm = .{};

fn initHeap() void {
    const root: *BlockHeader = @ptrCast(@alignCast(&heap_buf[0]));
    root.set(HEAP_SIZE, false);
    heap_initialized = true;
}

fn coalesceFrom(offset: usize) void {
    const hdr: *BlockHeader = @ptrCast(@alignCast(&heap_buf[offset]));
    var blk_size = hdr.size();
    while (offset + blk_size + HEADER_SIZE <= HEAP_SIZE) {
        const next_hdr: *BlockHeader = @ptrCast(@alignCast(&heap_buf[offset + blk_size]));
        const next_size = next_hdr.size();
        if (next_hdr.isAllocated() or next_size < HEADER_SIZE or offset + blk_size + next_size > HEAP_SIZE) {
            break;
        }
        blk_size += next_size;
    }
    hdr.set(blk_size, false);
}

fn mapVmErrorToStatus(err: anyerror) i32 {
    return switch (err) {
        error.InvalidMagic,
        error.InvalidVersion,
        error.TruncatedSection,
        error.MalformedLeb128,
        => Status.invalid_module,
        error.ExportNotFound,
        error.FunctionNotFound,
        => Status.export_not_found,
        error.DivisionByZero => Status.trap_division_by_zero,
        error.IntegerOverflow => Status.trap_integer_overflow,
        error.MemoryOutOfBounds => Status.trap_memory_oob,
        error.Trap => Status.trap_unreachable,
        error.StackOverflow,
        error.StackUnderflow,
        => Status.trap_stack,
        else => Status.unsupported,
    };
}

var last_trap_code: u32 = 0;

fn recordFailure(status: i32, fault_addr: usize, msg: []const u8) i32 {
    const code_u32: u32 = @bitCast(status);
    last_trap_code = code_u32;
    if (comptime @hasDecl(ActivePAL, "recordTrap")) {
        ActivePAL.recordTrap(code_u32, fault_addr);
    }
    ActivePAL.writeErr(msg);
    return status;
}

pub export fn zygos_freestanding_version() callconv(.c) u32 {
    return FREESTANDING_VERSION;
}

pub export fn zygos_freestanding_alloc(size: usize) callconv(.c) ?[*]u8 {
    if (size == 0) return null;
    if (size > HEAP_SIZE - HEADER_SIZE) return null;
    if (!heap_initialized) initHeap();

    const aligned_payload = std.mem.alignForward(usize, size, BLOCK_ALIGN);
    const req_size = HEADER_SIZE + aligned_payload;
    if (req_size > HEAP_SIZE) return null;

    var offset: usize = 0;
    while (offset + HEADER_SIZE <= HEAP_SIZE) {
        const hdr: *BlockHeader = @ptrCast(@alignCast(&heap_buf[offset]));
        var blk_size = hdr.size();
        if (blk_size < HEADER_SIZE or offset + blk_size > HEAP_SIZE) return null;

        if (!hdr.isAllocated()) {
            coalesceFrom(offset);
            blk_size = hdr.size();
            if (blk_size >= req_size) {
                if (blk_size - req_size >= HEADER_SIZE + BLOCK_ALIGN) {
                    const rem_hdr: *BlockHeader = @ptrCast(@alignCast(&heap_buf[offset + req_size]));
                    rem_hdr.set(blk_size - req_size, false);
                    hdr.set(req_size, true);
                } else {
                    hdr.set(blk_size, true);
                }
                return @ptrCast(&heap_buf[offset + HEADER_SIZE]);
            }
        }
        offset += blk_size;
    }
    return null;
}

pub export fn zygos_freestanding_free(ptr: ?[*]u8, size: usize) callconv(.c) void {
    const p = ptr orelse return;
    if (!heap_initialized) return;

    const base_addr = @intFromPtr(&heap_buf[0]);
    const ptr_addr = @intFromPtr(p);
    if (ptr_addr < base_addr + HEADER_SIZE or ptr_addr >= base_addr + HEAP_SIZE) return;

    const rel = ptr_addr - base_addr;
    if ((rel & (BLOCK_ALIGN - 1)) != 0) return;

    var offset: usize = 0;
    while (offset + HEADER_SIZE <= HEAP_SIZE) {
        const hdr: *BlockHeader = @ptrCast(@alignCast(&heap_buf[offset]));
        const blk_size = hdr.size();
        if (blk_size < HEADER_SIZE or offset + blk_size > HEAP_SIZE) return;

        if (offset + HEADER_SIZE == rel) {
            if (!hdr.isAllocated()) return;
            if (size > blk_size - HEADER_SIZE) return;
            hdr.set(blk_size, false);
            coalesceFrom(offset);
            return;
        }
        offset += blk_size;
    }
}

pub export fn zygos_freestanding_eval_i32(
    wasm_ptr: ?[*]const u8,
    wasm_len: usize,
    export_name_ptr: ?[*]const u8,
    export_name_len: usize,
    args_ptr: ?[*]const i32,
    args_len: usize,
    out_result: ?*i32,
) callconv(.c) i32 {
    const wasm_base = wasm_ptr orelse return recordFailure(Status.invalid_argument, 0, "[ERR:null_wasm]");
    const exp_base = export_name_ptr orelse return recordFailure(Status.invalid_argument, 0, "[ERR:null_export]");
    const result_ptr = out_result orelse return recordFailure(Status.invalid_argument, 0, "[ERR:null_out]");

    if (wasm_len == 0 or export_name_len == 0) {
        return recordFailure(Status.invalid_argument, @intFromPtr(wasm_base), "[ERR:empty_input]");
    }
    if (args_len > decoder.MAX_LOCALS) {
        return recordFailure(Status.invalid_argument, args_len, "[ERR:too_many_args]");
    }
    if (args_len > 0 and args_ptr == null) {
        return recordFailure(Status.invalid_argument, 0, "[ERR:null_args]");
    }

    const wasm_bytes = wasm_base[0..wasm_len];
    const export_name = exp_base[0..export_name_len];

    const mod = WasmModule.init(wasm_bytes) catch |err| {
        return recordFailure(mapVmErrorToStatus(err), @intFromPtr(wasm_base), "[ERR:invalid_module]");
    };
    const func_idx = mod.findExport(export_name) catch |err| {
        return recordFailure(mapVmErrorToStatus(err), @intFromPtr(exp_base), "[ERR:export_not_found]");
    };
    const sig = mod.getFunctionSignature(func_idx) catch |err| {
        return recordFailure(mapVmErrorToStatus(err), func_idx, "[ERR:sig_not_found]");
    };
    if (sig.params != args_len) {
        return recordFailure(Status.invalid_argument, sig.params, "[ERR:arity_mismatch]");
    }
    const code = mod.getFunctionCode(func_idx) catch |err| {
        return recordFailure(mapVmErrorToStatus(err), func_idx, "[ERR:code_not_found]");
    };

    var wasm_args: [decoder.MAX_LOCALS]WasmValue = undefined;
    if (args_len > 0) {
        const raw_args = args_ptr.?[0..args_len];
        for (raw_args, 0..) |arg, idx| {
            wasm_args[idx] = .{ .i32 = arg };
        }
    }

    vm_instance.sp = 0;
    vm_instance.locals_count = 0;
    vm_instance.block_depth = 0;
    vm_instance.call_depth = 0;
    vm_instance.module = &mod;
    defer vm_instance.module = null;
    @memset(&vm_instance.memory, 0);

    const res = vm_instance.executeFunction(code, wasm_args[0..args_len]) catch |err| {
        return recordFailure(mapVmErrorToStatus(err), func_idx, "[TRAP:wasm_exec]");
    };

    result_ptr.* = res.asI32() catch |err| {
        return recordFailure(mapVmErrorToStatus(err), func_idx, "[TRAP:wasm_type_mismatch]");
    };
    return Status.ok;
}

pub export fn zygos_freestanding_last_trap_code() callconv(.c) u32 {
    if (comptime @hasDecl(ActivePAL, "getLastTrapCode")) {
        return ActivePAL.getLastTrapCode();
    }
    return last_trap_code;
}

pub export fn zygos_freestanding_get_timestamp_ns() callconv(.c) i64 {
    return @truncate(ActivePAL.getTimestampNs());
}

pub export fn zygos_freestanding_platform_id() callconv(.c) u32 {
    return @backingInt(pal.active_platform);
}

fn _start() callconv(.c) void {}

comptime {
    if (builtin.cpu.arch.isWasm() and builtin.os.tag == .freestanding and !builtin.is_test and @import("root") == @This()) {
        @export(&_start, .{ .name = "_start" });
    }
}
