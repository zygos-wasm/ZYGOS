//! checkpoint.zig — Checkpoint and watchpoint mechanisms for interpreter time-travel and debugging

const std = @import("std");
const types = @import("../../types.zig");
const vm = @import("../../vm.zig");

const Value = types.Value;
const Frame = vm.Frame;
const RuntimeControlFrame = vm.RuntimeControlFrame;

pub const Checkpoint = struct {
    current_pc: usize,
    stack_values: []Value,
    frames: []Frame,
    control_frames: []RuntimeControlFrame,

    pub fn deinit(self: *Checkpoint, allocator: std.mem.Allocator) void {
        allocator.free(self.stack_values);
        for (self.frames) |f| {
            allocator.free(f.locals);
        }
        allocator.free(self.frames);
        for (self.control_frames) |*cf| {
            if (cf.caught_exception) |*exc| {
                exc.deinit(allocator);
            }
        }
        allocator.free(self.control_frames);
    }
};

fn cloneControlFrames(allocator: std.mem.Allocator, src: []const RuntimeControlFrame) ![]RuntimeControlFrame {
    const dst = try allocator.alloc(RuntimeControlFrame, src.len);
    var cloned_len: usize = 0;
    errdefer {
        for (dst[0..cloned_len]) |*cf| {
            if (cf.caught_exception) |*exc| {
                exc.deinit(allocator);
            }
        }
        allocator.free(dst);
    }
    for (src, 0..) |cf, i| {
        dst[i] = cf;
        if (cf.caught_exception) |exc| {
            const vals_copy = try allocator.dupe(Value, exc.values);
            errdefer allocator.free(vals_copy);
            const trace_copy = if (exc.stack_trace.len > 0)
                try allocator.dupe(usize, exc.stack_trace)
            else
                &.{};
            dst[i].caught_exception = .{
                .tag_addr = exc.tag_addr,
                .values = vals_copy,
                .stack_trace = trace_copy,
            };
        }
        cloned_len += 1;
    }
    return dst;
}

pub fn createCheckpoint(interp: anytype, allocator: std.mem.Allocator) !Checkpoint {
    const stack_copy = try allocator.alloc(Value, interp.stack.values.items.len);
    errdefer allocator.free(stack_copy);
    @memcpy(stack_copy, interp.stack.values.items);

    const frames_copy = try allocator.alloc(Frame, interp.frame_stack.frames.items.len);
    var allocated_count: usize = 0;
    errdefer {
        for (frames_copy[0..allocated_count]) |f| {
            allocator.free(f.locals);
        }
        allocator.free(frames_copy);
    }
    for (interp.frame_stack.frames.items, 0..) |frame, i| {
        const locals_copy = try allocator.alloc(Value, frame.locals.len);
        @memcpy(locals_copy, frame.locals);
        frames_copy[i] = .{
            .module_instance = frame.module_instance,
            .locals = locals_copy,
            .pc = frame.pc,
        };
        allocated_count += 1;
    }

    const cf_copy = try cloneControlFrames(allocator, interp.control_frames.items);

    return Checkpoint{
        .current_pc = interp.current_pc,
        .stack_values = stack_copy,
        .frames = frames_copy,
        .control_frames = cf_copy,
    };
}

pub fn rollback(interp: anytype, checkpoint: Checkpoint) !void {
    try interp.stack.values.ensureTotalCapacity(interp.allocator, checkpoint.stack_values.len);
    try interp.frame_stack.frames.ensureTotalCapacity(interp.allocator, checkpoint.frames.len);
    try interp.control_frames.ensureTotalCapacity(interp.allocator, checkpoint.control_frames.len);

    const new_frames = try interp.allocator.alloc(Frame, checkpoint.frames.len);
    var built_frames: usize = 0;
    errdefer {
        for (new_frames[0..built_frames]) |f| {
            interp.allocator.free(f.locals);
        }
        interp.allocator.free(new_frames);
    }
    for (checkpoint.frames, 0..) |frame, i| {
        const locals_copy = try interp.allocator.alloc(Value, frame.locals.len);
        @memcpy(locals_copy, frame.locals);
        new_frames[i] = .{
            .module_instance = frame.module_instance,
            .locals = locals_copy,
            .pc = frame.pc,
        };
        built_frames += 1;
    }

    const new_cfs = try cloneControlFrames(interp.allocator, checkpoint.control_frames);
    defer interp.allocator.free(new_cfs);
    defer interp.allocator.free(new_frames);

    interp.stack.values.clearRetainingCapacity();
    interp.stack.values.appendSliceAssumeCapacity(checkpoint.stack_values);

    for (interp.frame_stack.frames.items) |*f| {
        interp.allocator.free(f.locals);
    }
    interp.frame_stack.frames.clearRetainingCapacity();
    interp.frame_stack.frames.appendSliceAssumeCapacity(new_frames);

    for (interp.control_frames.items) |*cf| {
        if (cf.caught_exception) |*exc| {
            exc.deinit(interp.allocator);
        }
    }
    interp.control_frames.clearRetainingCapacity();
    interp.control_frames.appendSliceAssumeCapacity(new_cfs);

    interp.current_pc = checkpoint.current_pc;
}

pub fn checkWatchpoint(interp: anytype, is_write: bool, address: u64, size: usize) void {
    if (comptime @import("build_options").wasm_freestanding_minimal) return;
    if (interp.store.gdb_state) |opaque_gdb| {
        const GdbState = @import("../../gdb.zig").GdbState;
        const gdb = @as(*GdbState, @ptrCast(@alignCast(opaque_gdb)));
        if (gdb.checkWatchpointHit(address, size, is_write)) |_| {
            gdb.triggerStop(interp, interp.current_pc, 5) catch {};
        }
    }
}
