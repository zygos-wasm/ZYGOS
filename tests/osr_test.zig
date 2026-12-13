const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");
const vm = zygos.vm;

pub fn main() !void {
    if (comptime builtin.cpu.arch != .x86_64 or builtin.os.tag == .freestanding) return;
    const allocator = std.heap.page_allocator;

    var store = vm.Store.init(allocator);
    defer store.deinit();

    const loop_sum_wasm = &[_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F,
        0x03, 0x02, 0x01, 0x00, 0x07, 0x07, 0x01, 0x03,
        's',  'u',  'm',  0x00, 0x00, 0x0A, 0x26, 0x01,
        0x24, 0x01, 0x02, 0x7F, 0x41, 0x01, 0x21, 0x01,
        0x41, 0x00, 0x21, 0x02, 0x03, 0x40, 0x20, 0x02,
        0x20, 0x01, 0x6A, 0x21, 0x02, 0x20, 0x01, 0x41,
        0x01, 0x6A, 0x22, 0x01, 0x20, 0x00, 0x4D, 0x0D,
        0x00, 0x0B, 0x20, 0x02, 0x0B,
    };

    var dec = zygos.Decoder.init(loop_sum_wasm);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    var instance = try vm.instantiate(allocator, &store, &mod, &linker);
    defer instance.deinit();
    store.active_instance = instance;

    const disp = try zygos.jit.compileModuleJit(allocator, &mod, false);
    disp.attachToStore(&store);
    defer {
        disp.detachFromStore(&store);
        disp.deinit();
        allocator.destroy(disp);
    }

    if (disp.osr_entries.count() == 0) {
        return error.MissingOsrEntryMetadata;
    }

    // Interpreter runs up to hotness threshold (50 iterations) and transitions via handleOsr into JIT.
    var results_buf: [1]zygos.types.Value = undefined;
    try instance.invokeFunctionIdx(0, &.{.{ .i32 = 200 }}, &results_buf);
    try std.testing.expectEqual(@as(i32, 20100), results_buf[0].i32);

    // Direct executeOsrTransition test transferring mid-loop interpreter frame state to native loop entry.
    var it = disp.osr_entries.iterator();
    const first_kv = it.next().?;
    const loop_pc = first_kv.key_ptr.wasm_pc;

    var interp = vm.Interpreter.init(allocator, &store, instance.func_addrs[0]);
    defer interp.deinit();
    const locals = try allocator.alloc(zygos.types.Value, 3);
    locals[0] = .{ .i32 = 10 };
    locals[1] = .{ .i32 = 5 };
    locals[2] = .{ .i32 = 10 }; // 1+2+3+4 already accumulated
    try interp.frame_stack.frames.append(allocator, .{
        .module_instance = instance,
        .locals = locals,
        .pc = loop_pc,
        .func_addr = instance.func_addrs[0],
    });

    var sm = zygos.jit.impl.StackMap.init(allocator);
    defer sm.deinit();
    const osr_res = try zygos.jit.impl.osr_mod.executeOsrTransition(
        allocator,
        &interp,
        loop_pc,
        &sm,
        first_kv.value_ptr.code_base.?,
    );
    try std.testing.expectEqual(@as(i64, 55), osr_res);

    std.debug.print("OSR native transition suite passed (result={d}, direct_osr={d}).\n", .{
        results_buf[0].i32,
        osr_res,
    });
}
