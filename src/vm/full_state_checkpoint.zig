const std = @import("std");
const vm = @import("../vm.zig");
const types = @import("../types.zig");

/// Deterministic Full-State VM Checkpoint (Version + Linear Memory + Globals + Tables + Call Frames + BLAKE3).
pub const FullStateCheckpoint = struct {
    pub const MAGIC: [8]u8 = "ZYGOSCKP".*;
    pub const FORMAT_VERSION: u32 = 1;
    const Blake3 = std.crypto.hash.Blake3;

    pub fn verifyIntegrity(bytes: []const u8) ![32]u8 {
        if (bytes.len < 48 or !std.mem.eql(u8, bytes[0..8], &MAGIC)) return error.InvalidCheckpointFormat;
        if (std.mem.readInt(u32, bytes[8..12], .little) != FORMAT_VERSION) return error.UnsupportedCheckpointVersion;
        var actual: [32]u8 = undefined;
        Blake3.hash(bytes[0 .. bytes.len - 32], &actual, .{});
        if (!std.mem.eql(u8, &actual, bytes[bytes.len - 32 ..][0..32])) return error.CheckpointIntegrityMismatch;
        return actual;
    }

    fn normalizeFuncAddr(inst: *const vm.Instance, func_addr: u32) u32 {
        for (inst.func_addrs, 0..) |addr, idx| if (addr == func_addr) return @intCast(idx);
        return std.math.maxInt(u32);
    }

    fn writeValue(w: *std.Io.Writer, inst: *const vm.Instance, val: types.Value) !void {
        const tag: u8 = switch (val) {
            .i32 => 0,
            .i64 => 1,
            .f32 => 2,
            .f64 => 3,
            .v128 => 4,
            .funcref => 5,
            .externref => 6,
            .i31ref => 7,
            else => 8,
        };
        try w.writeByte(tag);
        switch (val) {
            .i32 => |v| try w.writeInt(i32, v, .little),
            .i64 => |v| try w.writeInt(i64, v, .little),
            .f32 => |v| try w.writeInt(u32, @bitCast(v), .little),
            .f64 => |v| try w.writeInt(u64, @bitCast(v), .little),
            .v128 => |v| try w.writeInt(u128, v, .little),
            .funcref => |a| try w.writeInt(u32, if (a) |x| normalizeFuncAddr(inst, x) else std.math.maxInt(u32), .little),
            .externref => |idx| try w.writeInt(u32, idx orelse std.math.maxInt(u32), .little),
            .i31ref => |v| try w.writeInt(u32, v, .little),
            else => try w.writeInt(u32, 0, .little),
        }
    }

    fn readValue(r: *std.Io.Reader, inst: *const vm.Instance) !types.Value {
        return switch (try r.takeByte()) {
            0 => .{ .i32 = try r.takeInt(i32, .little) },
            1 => .{ .i64 = try r.takeInt(i64, .little) },
            2 => .{ .f32 = @bitCast(try r.takeInt(u32, .little)) },
            3 => .{ .f64 = @bitCast(try r.takeInt(u64, .little)) },
            4 => .{ .v128 = try r.takeInt(u128, .little) },
            5 => blk: {
                const idx = try r.takeInt(u32, .little);
                break :blk .{ .funcref = if (idx < inst.func_addrs.len) inst.func_addrs[idx] else null };
            },
            6 => blk: {
                const idx = try r.takeInt(u32, .little);
                break :blk .{ .externref = if (idx == std.math.maxInt(u32)) null else idx };
            },
            7 => .{ .i31ref = @truncate(try r.takeInt(u32, .little)) },
            8 => blk: {
                _ = try r.takeInt(u32, .little);
                break :blk .{ .anyref = null };
            },
            else => error.InvalidCheckpointFormat,
        };
    }

    pub fn capture(allocator: std.mem.Allocator, store: *const vm.Store, inst: *const vm.Instance, opt_interp: ?*const vm.Interpreter) ![]u8 {
        const interp = opt_interp orelse store.suspended_interpreter;
        var aw: std.Io.Writer.Allocating = .init(allocator);
        errdefer aw.deinit();
        const w = &aw.writer;

        try w.writeAll(&MAGIC);
        try w.writeInt(u32, FORMAT_VERSION, .little);
        try w.writeInt(u32, @intFromBool(interp != null), .little);

        try w.writeInt(u32, @intCast(inst.mem_addrs.len), .little);
        for (inst.mem_addrs) |m_addr| {
            const mem = &store.mems.items[m_addr];
            const flags: u8 = @as(u8, @intFromBool(mem.limits.max != null)) | (@as(u8, @intFromBool(mem.limits.is_64)) << 1) | (@as(u8, @intFromBool(mem.limits.shared)) << 2);
            try w.writeByte(flags);
            try w.writeInt(u32, mem.limits.min, .little);
            try w.writeInt(u32, mem.limits.max orelse 0, .little);
            try w.writeInt(u64, mem.data.len, .little);
            try w.writeAll(mem.data);
        }

        try w.writeInt(u32, @intCast(inst.global_addrs.len), .little);
        for (inst.global_addrs) |g_addr| {
            const g = store.globals.items[g_addr];
            try w.writeAll(&.{ @backingInt(g.val_type), @intFromBool(g.mutable) });
            try writeValue(w, inst, g.value);
        }

        try w.writeInt(u32, @intCast(inst.table_addrs.len), .little);
        for (inst.table_addrs) |t_addr| {
            const tab = &store.tables.items[t_addr];
            try w.writeByte(@backingInt(tab.ref_type));
            try w.writeInt(u32, tab.limits.min, .little);
            try w.writeInt(u32, @intCast(tab.elements.len), .little);
            for (tab.elements) |elem| {
                try w.writeByte(@intFromBool(elem != null));
                try w.writeInt(u32, if (elem) |f_addr| normalizeFuncAddr(inst, f_addr) else 0, .little);
            }
        }

        try w.writeByte(@intFromBool(store.fuel != null));
        try w.writeInt(u64, store.fuel orelse 0, .little);
        try w.writeInt(u64, store.epoch, .little);
        try w.writeInt(u64, store.epoch_deadline, .little);
        try w.writeInt(u64, store.call_stack_depth, .little);

        if (interp) |ip| {
            try w.writeAll(&.{ 1, @intFromBool(ip.is_suspended) });
            try w.writeInt(u64, ip.current_pc, .little);
            try w.writeInt(u64, ip.suspended_pc, .little);
            try w.writeInt(u64, ip.suspended_results_len, .little);
            try w.writeInt(u64, ip.suspended_epoch, .little);
            try w.writeInt(u32, normalizeFuncAddr(inst, ip.func_addr), .little);
            try w.writeInt(u32, @intCast(ip.stack.values.items.len), .little);
            for (ip.stack.values.items) |sv| try writeValue(w, inst, sv);
            try w.writeInt(u32, @intCast(ip.frame_stack.frames.items.len), .little);
            for (ip.frame_stack.frames.items) |fr| {
                try w.writeInt(u64, fr.pc, .little);
                try w.writeInt(u32, normalizeFuncAddr(inst, fr.func_addr), .little);
                try w.writeInt(u32, @intCast(fr.locals.len), .little);
                for (fr.locals) |lv| try writeValue(w, inst, lv);
            }
            try w.writeInt(u32, @intCast(ip.control_frames.items.len), .little);
            for (ip.control_frames.items) |cf| {
                try w.writeInt(u64, cf.pc, .little);
                try w.writeByte(cf.opcode);
                try w.writeInt(u64, cf.stack_size, .little);
                try w.writeInt(u32, cf.arity, .little);
                try w.writeInt(u64, cf.try_pc, .little);
            }
        } else try w.writeByte(0);

        var digest: [32]u8 = undefined;
        Blake3.hash(aw.written(), &digest, .{});
        try w.writeAll(&digest);
        return try aw.toOwnedSlice();
    }

    pub fn restore(allocator: std.mem.Allocator, bytes: []const u8, store: *vm.Store, inst: *vm.Instance, opt_interp: ?*vm.Interpreter) !void {
        _ = try verifyIntegrity(bytes);
        var r = std.Io.Reader.fixed(bytes[16 .. bytes.len - 32]);

        if ((try r.takeInt(u32, .little)) != inst.mem_addrs.len) return error.CheckpointLayoutMismatch;
        for (inst.mem_addrs) |m_addr| {
            _ = try r.take(9);
            const data_len: usize = @intCast(try r.takeInt(u64, .little));
            const mem = &store.mems.items[m_addr];
            if (mem.data.len != data_len) return error.CheckpointMemorySizeMismatch;
            @memcpy(mem.data, try r.take(data_len));
            mem.dirty_bitset.clear();
        }

        if ((try r.takeInt(u32, .little)) != inst.global_addrs.len) return error.CheckpointLayoutMismatch;
        for (inst.global_addrs) |g_addr| {
            _ = try r.take(2);
            store.globals.items[g_addr].value = try readValue(&r, inst);
        }

        if ((try r.takeInt(u32, .little)) != inst.table_addrs.len) return error.CheckpointLayoutMismatch;
        for (inst.table_addrs) |t_addr| {
            _ = try r.take(5);
            const elem_cnt = try r.takeInt(u32, .little);
            const tab = &store.tables.items[t_addr];
            if (elem_cnt != tab.elements.len) return error.CheckpointLayoutMismatch;
            for (tab.elements) |*elem| {
                const present = try r.takeByte();
                const f_idx = try r.takeInt(u32, .little);
                elem.* = if (present != 0 and f_idx < inst.func_addrs.len) inst.func_addrs[f_idx] else null;
            }
        }

        const has_fuel = try r.takeByte();
        const fuel_val = try r.takeInt(u64, .little);
        store.fuel = if (has_fuel != 0) @intCast(fuel_val) else null;
        store.epoch = try r.takeInt(u64, .little);
        store.epoch_deadline = try r.takeInt(u64, .little);
        store.call_stack_depth = @intCast(try r.takeInt(u64, .little));

        if ((try r.takeByte()) != 0) {
            const is_susp = (try r.takeByte()) != 0;
            const cur_pc = try r.takeInt(u64, .little);
            const susp_pc = try r.takeInt(u64, .little);
            const susp_res_len = try r.takeInt(u64, .little);
            const susp_epoch = try r.takeInt(u64, .little);
            const f_idx = try r.takeInt(u32, .little);

            const stack_cnt = try r.takeInt(u32, .little);
            var r_stack: std.ArrayList(types.Value) = .empty;
            defer r_stack.deinit(allocator);
            for (0..stack_cnt) |_| try r_stack.append(allocator, try readValue(&r, inst));

            const target_ip = opt_interp orelse store.suspended_interpreter;
            const frame_alloc = if (target_ip) |ip| ip.allocator else allocator;
            const frame_cnt = try r.takeInt(u32, .little);
            var r_frames: std.ArrayList(vm.Frame) = .empty;
            var moved_frames = false;
            defer if (!moved_frames) {
                for (r_frames.items) |f| frame_alloc.free(f.locals);
                r_frames.deinit(frame_alloc);
            };
            for (0..frame_cnt) |_| {
                const f_pc = try r.takeInt(u64, .little);
                const fr_fidx = try r.takeInt(u32, .little);
                const locals = try frame_alloc.alloc(types.Value, try r.takeInt(u32, .little));
                errdefer frame_alloc.free(locals);
                for (locals) |*lv| lv.* = try readValue(&r, inst);
                try r_frames.append(frame_alloc, .{
                    .module_instance = inst,
                    .locals = locals,
                    .pc = @intCast(f_pc),
                    .func_addr = if (fr_fidx < inst.func_addrs.len) inst.func_addrs[fr_fidx] else 0,
                });
            }

            const cf_cnt = try r.takeInt(u32, .little);
            var r_cfs: std.ArrayList(vm.RuntimeControlFrame) = .empty;
            defer r_cfs.deinit(allocator);
            for (0..cf_cnt) |_| {
                try r_cfs.append(allocator, .{
                    .pc = @intCast(try r.takeInt(u64, .little)),
                    .opcode = try r.takeByte(),
                    .stack_size = @intCast(try r.takeInt(u64, .little)),
                    .arity = try r.takeInt(u32, .little),
                    .try_pc = @intCast(try r.takeInt(u64, .little)),
                });
            }

            if (target_ip) |ip| {
                ip.current_pc = @intCast(cur_pc);
                ip.is_suspended = is_susp;
                ip.suspended_pc = @intCast(susp_pc);
                ip.suspended_results_len = @intCast(susp_res_len);
                ip.suspended_epoch = susp_epoch;
                if (f_idx < inst.func_addrs.len) ip.func_addr = inst.func_addrs[f_idx];
                ip.stack.values.clearRetainingCapacity();
                try ip.stack.values.appendSlice(ip.allocator, r_stack.items);
                for (ip.frame_stack.frames.items) |*old_f| ip.allocator.free(old_f.locals);
                ip.frame_stack.frames.deinit(ip.allocator);
                ip.frame_stack.frames = r_frames;
                moved_frames = true;
                ip.control_frames.clearRetainingCapacity();
                try ip.control_frames.appendSlice(ip.allocator, r_cfs.items);
            }
        }
    }
};
