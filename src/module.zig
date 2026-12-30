const std = @import("std");
const types = @import("types.zig");

pub const Limits = struct {
    min: u32,
    max: ?u32 = null,
    is_64: bool = false,
    shared: bool = false,
};

pub const TableType = struct {
    ref_type: types.RefType,
    limits: Limits,
    ref_meta: types.RefMeta = .{},
    has_init_expr: bool = false,
    init_expr: []const u8 = &.{},
};

pub const MemoryType = struct {
    limits: Limits,
};

pub const GlobalType = struct {
    val_type: types.ValType,
    mutable: bool,
    ref_meta: types.RefMeta = .{},
};

pub const Global = struct {
    type: GlobalType,
    init_expr: []const u8,
};

pub const ImportDesc = union(enum) {
    func: u32, // type_idx
    table: TableType,
    memory: MemoryType,
    global: GlobalType,
    tag: TagType,
};

pub const Import = struct {
    module: []const u8,
    name: []const u8,
    desc: ImportDesc,
};

pub const ExportDesc = union(enum) {
    func: u32,
    table: u32,
    memory: u32,
    global: u32,
    tag: u32,
};

pub const Export = struct {
    name: []const u8,
    desc: ExportDesc,
};

pub const Element = struct {
    table_index: u32,
    offset_expr: []const u8,
    func_indices: []u32,
    is_null: []const bool = &.{},
    init_exprs: []const []const u8 = &.{},
    ref_type: types.RefType = .funcref,
    ref_meta: types.RefMeta = .{},
    passive: bool = false,
    declarative: bool = false,
};

pub const Locals = struct {
    count: u32,
    type: types.ValType,
    ref_meta: types.RefMeta = .{},
};

pub const FuncBody = struct {
    locals: []Locals,
    code: []const u8,
    non_escaping_pcs: ?[]const u32 = null,
};

pub const Data = struct {
    memory_index: u32,
    offset_expr: []const u8,
    init_data: []const u8,
    passive: bool = false,
};

pub const TagType = struct {
    attribute: u8,
    type_idx: u32,
};

pub const Tag = struct {
    type: TagType,
};

pub const CustomSection = struct {
    name: []const u8,
    data: []const u8,
};

pub const Module = struct {
    allocator: std.mem.Allocator,
    is_component: bool = false,
    component: ?*@import("component.zig").Component = null,

    types: []types.CompositeType = &.{},
    imports: []Import = &.{},
    functions: []u32 = &.{}, // type indices
    tables: []TableType = &.{},
    memories: []MemoryType = &.{},
    globals: []Global = &.{},
    tags: []Tag = &.{},
    exports: []Export = &.{},
    start: ?u32 = null,
    elements: []Element = &.{},
    codes: []FuncBody = &.{},
    datas: []Data = &.{},
    custom_sections: []CustomSection = &.{},
    func_names: ?std.AutoHashMap(u32, []const u8) = null,
    data_count: ?u32 = null,
    jit_dispatcher: ?*anyopaque = null,

    /// Total number of memories in the module's memory index space:
    /// imported memories first, then defined ones, in index order.
    pub fn memoryCount(self: *const Module) usize {
        var total: usize = self.memories.len;
        for (self.imports) |imp| {
            if (imp.desc == .memory) total += 1;
        }
        return total;
    }

    pub fn deinit(self: *Module) void {
        const allocator = self.allocator;

        if (self.jit_dispatcher) |disp_ptr| {
            // Runtime import to prevent import dependency cycle
            const jit = @import("jit.zig");
            if (jit.has_native_jit) {
                const disp = @as(*jit.impl.JitDispatcher, @ptrCast(@alignCast(disp_ptr)));
                if (disp.decRef()) {
                    disp.deinit();
                    allocator.destroy(disp);
                }
            }
        }

        if (self.func_names) |*names| {
            var it = names.iterator();
            while (it.next()) |entry| {
                allocator.free(entry.value_ptr.*);
            }
            names.*.deinit();
        }

        if (self.is_component) {
            if (self.component) |comp| {
                comp.deinit();
                allocator.destroy(comp);
            }
            return;
        }

        for (self.custom_sections) |sec| {
            allocator.free(sec.name);
            allocator.free(sec.data);
        }
        allocator.free(self.custom_sections);

        for (self.types) |*t| {
            t.deinit(allocator);
        }
        allocator.free(self.types);

        for (self.imports) |imp| {
            allocator.free(imp.module);
            allocator.free(imp.name);
        }
        allocator.free(self.imports);
        allocator.free(self.functions);
        for (self.tables) |tab| {
            if (tab.has_init_expr and tab.init_expr.len > 0) {
                allocator.free(tab.init_expr);
            }
        }
        allocator.free(self.tables);
        allocator.free(self.memories);

        for (self.globals) |glob| {
            allocator.free(glob.init_expr);
        }
        allocator.free(self.globals);
        allocator.free(self.tags);

        for (self.exports) |exp| {
            allocator.free(exp.name);
        }
        allocator.free(self.exports);

        for (self.elements) |elem| {
            if (elem.offset_expr.len > 0) allocator.free(elem.offset_expr);
            if (elem.func_indices.len > 0) allocator.free(elem.func_indices);
            if (elem.is_null.len > 0) allocator.free(elem.is_null);
            for (elem.init_exprs) |expr| {
                allocator.free(expr);
            }
            if (elem.init_exprs.len > 0) allocator.free(elem.init_exprs);
        }
        allocator.free(self.elements);

        for (self.codes) |code| {
            allocator.free(code.locals);
            allocator.free(code.code);
            if (code.non_escaping_pcs) |pcs| allocator.free(pcs);
        }
        allocator.free(self.codes);

        for (self.datas) |data| {
            if (data.offset_expr.len > 0) allocator.free(data.offset_expr);
            if (data.init_data.len > 0) allocator.free(data.init_data);
        }
        allocator.free(self.datas);
    }
};

pub const BlockingMutex = struct {
    state: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    fallback: if (@import("builtin").os.tag != .linux and @import("builtin").os.tag != .windows) std.atomic.Mutex else void =
        if (@import("builtin").os.tag != .linux and @import("builtin").os.tag != .windows) .unlocked else {},

    pub fn lock(self: *BlockingMutex) void {
        const os_tag = @import("builtin").os.tag;
        if (comptime os_tag == .linux) {
            if (self.state.cmpxchgStrong(0, 1, .acquire, .monotonic) == null) return;
            while (self.state.swap(2, .acquire) != 0) {
                _ = @import("sync/futex_linux.zig").wait(&self.state.raw, 2, null);
            }
        } else if (comptime os_tag == .windows) {
            if (self.state.cmpxchgStrong(0, 1, .acquire, .monotonic) == null) return;
            while (self.state.swap(2, .acquire) != 0) {
                const expected: u32 = 2;
                _ = std.os.windows.ntdll.RtlWaitOnAddress(&self.state.raw, &expected, @sizeOf(u32), null);
            }
        } else {
            while (!self.fallback.tryLock()) {
                std.atomic.spinLoopHint();
            }
        }
    }

    pub fn unlock(self: *BlockingMutex) void {
        const os_tag = @import("builtin").os.tag;
        if (comptime os_tag == .linux) {
            if (self.state.swap(0, .release) == 2) {
                _ = @import("sync/futex_linux.zig").wake(&self.state.raw, 1);
            }
        } else if (comptime os_tag == .windows) {
            if (self.state.swap(0, .release) == 2) {
                std.os.windows.ntdll.RtlWakeAddressSingle(&self.state.raw);
            }
        } else {
            self.fallback.unlock();
        }
    }
};

pub fn futexWait(ptr: *const std.atomic.Value(u32), expected: u32) void {
    const os_tag = @import("builtin").os.tag;
    if (comptime os_tag == .linux) {
        _ = @import("sync/futex_linux.zig").wait(&ptr.raw, expected, null);
    } else if (comptime os_tag == .windows) {
        var exp = expected;
        _ = std.os.windows.ntdll.RtlWaitOnAddress(&ptr.raw, &exp, @sizeOf(u32), null);
    } else {
        std.atomic.spinLoopHint();
        if (comptime @import("builtin").os.tag != .freestanding) {
            std.Thread.yield() catch {};
        }
    }
}

pub fn futexWake(ptr: *const std.atomic.Value(u32), wake_all: bool) void {
    const os_tag = @import("builtin").os.tag;
    if (comptime os_tag == .linux) {
        const n: usize = if (wake_all) std.math.maxInt(i32) else 1;
        _ = @import("sync/futex_linux.zig").wake(&ptr.raw, n);
    } else if (comptime os_tag == .windows) {
        if (wake_all) {
            std.os.windows.ntdll.RtlWakeAddressAll(&ptr.raw);
        } else {
            std.os.windows.ntdll.RtlWakeAddressSingle(&ptr.raw);
        }
    }
}

pub fn currentProcessEnviron() std.process.Environ {
    const os_tag = @import("builtin").os.tag;
    const link_libc = @import("builtin").link_libc;
    if (comptime os_tag == .windows) {
        return .{ .block = .global };
    } else if (comptime link_libc and os_tag != .freestanding and os_tag != .uefi) {
        const raw_env: [*:null]?[*:0]const u8 = @ptrCast(std.c.environ);
        var count: usize = 0;
        while (raw_env[count] != null) : (count += 1) {}
        return .{ .block = .{ .slice = raw_env[0..count :null] } };
    } else {
        return .empty;
    }
}

pub fn initProcessIo(allocator: std.mem.Allocator) (if (@import("builtin").os.tag == .freestanding) void else std.Io.Threaded) {
    if (comptime @import("builtin").os.tag == .freestanding) {
        return;
    } else {
        return std.Io.Threaded.init(allocator, .{
            .async_limit = .nothing,
            .concurrent_limit = .nothing,
            .environ = currentProcessEnviron(),
        });
    }
}

pub const ThreadSafeAllocator = struct {
    child: std.mem.Allocator,
    mutex: BlockingMutex = .{},

    pub fn allocator(self: *ThreadSafeAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = allocFn,
                .resize = resizeFn,
                .remap = remapFn,
                .free = freeFn,
            },
        };
    }

    fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *ThreadSafeAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.child.rawAlloc(len, alignment, ret_addr);
    }

    fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *ThreadSafeAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.child.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *ThreadSafeAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.child.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *ThreadSafeAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lock();
        defer self.mutex.unlock();
        self.child.rawFree(memory, alignment, ret_addr);
    }
};
