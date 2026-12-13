//! frame_helpers.zig — Shared control-frame stack helpers for the validator

const std = @import("std");
const types = @import("../types.zig");
const errors = @import("../errors.zig");
const val_types = @import("types.zig");

const ValType = types.ValType;
const WasmError = errors.WasmError;
const ControlFrame = val_types.ControlFrame;

pub fn unwindLocalInits(local_ctx: anytype, trail_start: usize) void {
    while (local_ctx.init_trail.items.len > trail_start) {
        const idx = local_ctx.init_trail.pop().?;
        if (idx < local_ctx.init_flags.len) {
            local_ctx.init_flags[idx] = false;
        }
    }
}

pub fn pushFrameOutputs(val: anytype, type_stack: *std.ArrayList(ValType), frame: ControlFrame, use_start: bool) WasmError!void {
    const slice = if (use_start) frame.start_types else frame.end_types;
    for (slice, 0..) |vt, i| {
        const meta = if (use_start) frame.startMetaAt(i) else frame.endMetaAt(i);
        try val.pushTypeEx(type_stack, vt, meta, false);
    }
}
