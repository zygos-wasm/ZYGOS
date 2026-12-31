//! wasm_ring0.zig — Freestanding WebAssembly Stack Machine & Execution Engine for Ring 0
//!
//! Provides zero-allocation Wasm binary decoding, structured control flow execution,
//! LEB128 parsing, local variable evaluation, arithmetic/logical operations, and dynamic HTTP dispatch.

const std = @import("std");
const decoder = @import("wasm_ring0_decoder.zig");
const vm_mod = @import("wasm_ring0_vm.zig");
const http = @import("wasm_ring0_http.zig");

pub const WasmValType = decoder.WasmValType;
pub const WasmValue = decoder.WasmValue;
pub const WasmError = decoder.WasmError;
pub const readVarUint32 = decoder.readVarUint32;
pub const readVarInt32 = decoder.readVarInt32;
pub const readVarUint64 = decoder.readVarUint64;
pub const readVarInt64 = decoder.readVarInt64;
pub const MAX_STACK = decoder.MAX_STACK;
pub const MAX_LOCALS = decoder.MAX_LOCALS;
pub const WasmFunction = decoder.WasmFunction;
pub const WasmModule = decoder.WasmModule;

pub const BlockFrame = vm_mod.BlockFrame;
pub const WasmVm = vm_mod.WasmVm;
pub const dispatchWasmHttp = http.dispatchWasmHttp;

test "WasmVm LEB128 decoding" {
    var pos: usize = 0;
    const u_val = try readVarUint32(&[_]u8{ 0xE5, 0x8E, 0x26 }, &pos);
    try std.testing.expectEqual(@as(u32, 624485), u_val);

    pos = 0;
    const s_val = try readVarInt32(&[_]u8{ 0xC0, 0xBB, 0x78 }, &pos);
    try std.testing.expectEqual(@as(i32, -123456), s_val);
}

test "WasmVm arithmetic and local execution" {
    var vm = WasmVm.init();
    // Bytecode: local.get 0, i32.const 10, i32.add, end
    const code = [_]u8{ 0x00, 0x20, 0x00, 0x41, 0x0a, 0x6a, 0x0b };
    const res = try vm.executeFunction(&code, &.{.{ .i32 = 32 }});
    try std.testing.expectEqual(@as(i32, 42), try res.asI32());
}

test "WasmVm module parsing and dispatchWasmHttp" {
    const wasm_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6d,
        0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60,
        0x01, 0x7f, 0x01, 0x7f,
        0x03, 0x03, 0x02, 0x00,
        0x00, 0x07, 0x0e, 0x02,
        0x03, 'r',  'u',  'n',
        0x00, 0x00, 0x04, 'c',
        'a',  'l',  'c',  0x00,
        0x01, 0x0a, 0x14, 0x02,
        0x07, 0x00, 0x20, 0x00,
        0x41, 0x2a, 0x6a, 0x0b,
        0x0a, 0x00, 0x20, 0x00,
        0x41, 0x02, 0x6c, 0x41,
        0x0a, 0x6a, 0x0b,
    };

    var out_buf: [512]u8 = undefined;
    const len1 = dispatchWasmHttp(&wasm_bytes, "GET", "/run", &out_buf);
    try std.testing.expect(len1 > 0);
    const resp1 = out_buf[0..len1];
    try std.testing.expect(std.mem.indexOf(u8, resp1, "result: 46") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp1, "Content-Length: 44") != null);

    const len2 = dispatchWasmHttp(&wasm_bytes, "GET", "/calc", &out_buf);
    try std.testing.expect(len2 > 0);
    const resp2 = out_buf[0..len2];
    try std.testing.expect(std.mem.indexOf(u8, resp2, "result: 20") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp2, "Content-Length: 44") != null);

    const len3 = dispatchWasmHttp(&wasm_bytes, "GET", "/calc?val=25", &out_buf);
    try std.testing.expect(len3 > 0);
    const resp3 = out_buf[0..len3];
    try std.testing.expect(std.mem.indexOf(u8, resp3, "result: 60") != null);
}

test "WasmVm structured control flow loop and if/else" {
    var vm = WasmVm.init();
    const loop_code = [_]u8{
        0x01, 0x01, 0x7F, // 1 local decl of count 1, type i32
        0x03, 0x40, 0x20,
        0x01, 0x20, 0x00,
        0x6A, 0x21, 0x01,
        0x20, 0x00, 0x41,
        0x01, 0x6B, 0x22,
        0x00, 0x0D, 0x00,
        0x0B, 0x20, 0x01,
        0x0B,
    };
    const res = try vm.executeFunction(&loop_code, &.{.{ .i32 = 10 }});
    try std.testing.expectEqual(@as(i32, 55), try res.asI32());
}

test "WasmVm linear memory load and store" {
    var vm = WasmVm.init();
    // i32.const 16, i32.const 0x12345678, i32.store (align 2, offset 0),
    // i32.const 16, i32.load (align 2, offset 0), end
    const mem_code = [_]u8{
        0x00, // 0 locals
        0x41, 0x10, // i32.const 16
        0x41, 0xF8, 0xAC, 0xD1, 0x91, 0x01, // i32.const 0x12345678
        0x36, 0x02, 0x00, // i32.store align=2, offset=0
        0x41, 0x10, // i32.const 16
        0x28, 0x02, 0x00, // i32.load align=2, offset=0
        0x0B, // end
    };
    const res = try vm.executeFunction(&mem_code, &.{});
    try std.testing.expectEqual(@as(i32, 0x12345678), try res.asI32());
}

test "WasmVm call instruction between functions" {
    // 2 functions: func 0 calls func 1 (double value)
    const wasm_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7f, 0x01, 0x7f, // Type 0: (i32) -> i32
        0x03, 0x03, 0x02, 0x00, 0x00, // Funcs: func 0 type 0, func 1 type 0
        0x07, 0x09, 0x01, 0x05, 'c', 'a', 'l', 'l', '0', 0x00, 0x00, // Export "call0" -> func 0
        0x0a, 0x10, 0x02, // Code section (16 bytes, 2 functions)
        // func 0: 6 bytes (locals: 0, local.get 0, call 1, end)
        0x06, 0x00, 0x20,
        0x00, 0x10, 0x01,
        0x0b,
        // func 1: 7 bytes (locals: 0, local.get 0, i32.const 2, i32.mul, end)
        0x07, 0x00,
        0x20, 0x00, 0x41,
        0x02, 0x6c, 0x0b,
    };
    var vm = WasmVm.init();
    const module = try WasmModule.init(&wasm_bytes);
    vm.module = &module;
    const code = try module.getFunctionCode(0);
    const res = try vm.executeFunction(code, &.{.{ .i32 = 21 }});
    try std.testing.expectEqual(@as(i32, 42), try res.asI32());
}
