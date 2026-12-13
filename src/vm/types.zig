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
