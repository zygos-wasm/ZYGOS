const std = @import("std");
const types = @import("../types.zig");

/// WASM 3.0 Exception Tag Definition (e.g. tag $e0 (param i32))
pub const WasmTag = struct {
    tag_index: u32,
    param_types: []types.ValType,
};

/// Active Exception Package thrown at runtime
pub const WasmException = struct {
    tag_index: u32,
    payload_values: []types.Value,

    pub fn deinit(self: *WasmException, allocator: std.mem.Allocator) void {
        allocator.free(self.payload_values);
    }
};

/// WASM 3.0 Catch Handler Clause in try_table
pub const CatchClauseKind = enum {
    catch_single,
    catch_ref,
    catch_all,
    catch_all_ref,
};

pub const CatchClause = struct {
    kind: CatchClauseKind,
    tag_index: u32 = 0,
    label_target: u32,
};

/// Exception Handling Unwind Handler Stack
pub const ExceptionUnwindStack = struct {
    allocator: std.mem.Allocator,
    active_exception: ?WasmException = null,
    handler_frames: std.ArrayList(CatchClause),

    pub fn init(allocator: std.mem.Allocator) ExceptionUnwindStack {
        return .{
            .allocator = allocator,
            .handler_frames = std.ArrayList(CatchClause).empty,
        };
    }

    pub fn deinit(self: *ExceptionUnwindStack) void {
        if (self.active_exception) |*exc| {
            exc.deinit(self.allocator);
        }
        self.handler_frames.deinit(self.allocator);
    }

    /// WASM 3.0 Opcode: throw $tag_idx
    pub fn throwException(self: *ExceptionUnwindStack, tag_idx: u32, payload: []const types.Value) !void {
        const duped_payload = try self.allocator.dupe(types.Value, payload);
        if (self.active_exception) |*exc| {
            exc.deinit(self.allocator);
        }
        self.active_exception = .{
            .tag_index = tag_idx,
            .payload_values = duped_payload,
        };
    }

    /// WASM 3.0 Opcode: rethrow
    pub fn rethrowCurrent(self: *ExceptionUnwindStack) !void {
        if (self.active_exception == null) {
            return error.InvalidRethrowContext;
        }
    }

    /// Match thrown exception against catch clauses in try_table
    pub fn findMatchingCatchClause(self: *ExceptionUnwindStack) ?CatchClause {
        const exc = self.active_exception orelse return null;
        var i: usize = self.handler_frames.items.len;
        while (i > 0) {
            i -= 1;
            const clause = self.handler_frames.items[i];
            switch (clause.kind) {
                .catch_single, .catch_ref => {
                    if (clause.tag_index == exc.tag_index) return clause;
                },
                .catch_all, .catch_all_ref => return clause,
            }
        }
        return null;
    }
};

test "WASM 3.0 Exception Throw & Catch matching" {
    const allocator = std.testing.allocator;
    var unwind_stack = ExceptionUnwindStack.init(allocator);
    defer unwind_stack.deinit();

    try unwind_stack.handler_frames.append(allocator, .{
        .kind = .catch_single,
        .tag_index = 42,
        .label_target = 1,
    });

    const payload = [_]types.Value{.{ .i32 = 99 }};
    try unwind_stack.throwException(42, &payload);

    const match_found = unwind_stack.findMatchingCatchClause();
    try std.testing.expect(match_found != null);
    try std.testing.expectEqual(@as(u32, 1), match_found.?.label_target);
}
