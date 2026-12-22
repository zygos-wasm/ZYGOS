const std = @import("std");
const types = @import("../types.zig");
const errors = @import("../errors.zig");
const module = @import("../module.zig");
const Value = types.Value;
const WasmError = errors.WasmError;

// Pre-declaration to resolve circular references
const vm_module = @import("../vm.zig");
const Instance = vm_module.Instance;

pub const Frame = struct {
    module_instance: *Instance,
    locals: []Value,
    pc: usize = 0,
    func_addr: u32 = 0,
};

pub const Stack = struct {
    values: std.ArrayList(Value) = .empty,

    pub fn deinit(self: *Stack, allocator: std.mem.Allocator) void {
        self.values.deinit(allocator);
    }

    /// Shrinks the stack to `target_len`. A target above the current
    /// height means the module consumed values it never pushed, which
    /// only an invalid module can do: report it as a validation error
    /// instead of trusting the recorded frame height.
    pub fn shrinkTo(self: *Stack, target_len: usize) WasmError!void {
        if (self.values.items.len < target_len) return error.ValidationError;
        self.values.shrinkRetainingCapacity(target_len);
    }

    /// Pops the top value, which must sit above `floor` -- the height
    /// at which the current frame started. A pop at or below the floor
    /// means the module consumed a value it never pushed inside the
    /// frame, which only an invalid module can do: report it as a
    /// validation error instead of handing back a value that belongs
    /// to an enclosing frame.
    pub fn popAbove(self: *Stack, floor: usize) WasmError!Value {
        if (self.values.items.len <= floor) return error.ValidationError;
        return self.values.pop().?;
    }
};

pub const FrameStack = struct {
    frames: std.ArrayList(Frame) = .empty,

    pub fn deinit(self: *FrameStack, allocator: std.mem.Allocator) void {
        for (self.frames.items) |*f| {
            allocator.free(f.locals);
        }
        self.frames.deinit(allocator);
    }
};

/// Tag address carried by an exception object materialized from the
/// host exception channel (zygos_set_host_exception). Tag addresses
/// are dense indices into Store.tags, assigned at instantiation, so
/// the largest u32 never names a module tag: no named catch clause
/// can match it, no guest throw can forge it, and only catch_all /
/// catch_all_ref (and the legacy try) receive it -- the treatment the
/// spec gives an exception whose tag the guest cannot name.
pub const host_exception_tag_addr: u32 = std.math.maxInt(u32);

pub const ExceptionInstance = struct {
    tag_addr: u32,
    values: []Value,
    stack_trace: []const usize = &.{},

    pub fn deinit(self: *ExceptionInstance, allocator: std.mem.Allocator) void {
        allocator.free(self.values);
        allocator.free(self.stack_trace);
    }
};

pub const CatchClause = struct {
    kind: u8,
    tag_idx: u32,
    label_idx: u32,
};

pub const RuntimeControlFrame = struct {
    pc: usize,
    opcode: u8,
    stack_size: usize,
    arity: u32,
    try_pc: usize = 0,
    caught_exception: ?ExceptionInstance = null,
    catch_clauses: []const CatchClause = &.{},
};
