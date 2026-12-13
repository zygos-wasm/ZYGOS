const std = @import("std");
const types = @import("../types.zig");
const BlockingMutex = @import("../module.zig").BlockingMutex;

/// WebAssembly 3.0 W3C Garbage Collection (GC Proposal) Engine
pub const Wasm3GcTypeKind = enum {
    struct_type,
    array_type,
    i31_type,
    none_type,
};

pub const FieldType = struct {
    storage_type: types.ValType,
    is_mutable: bool,
};

pub const StructType = struct {
    fields: []FieldType,
};

pub const ArrayType = struct {
    element_type: FieldType,
};

pub const GcTypeDefinition = union(Wasm3GcTypeKind) {
    struct_type: StructType,
    array_type: ArrayType,
    i31_type: void,
    none_type: void,
};

pub const GcObjectHeader = struct {
    kind: enum(u8) { struct_obj, array_obj },
    type_index: u32,
    ref_count: std.atomic.Value(usize) = std.atomic.Value(usize).init(1),
    is_marked: bool = false,
};

pub const GcStructObject = struct {
    header: GcObjectHeader,
    field_values: []types.Value,

    pub fn deinit(self: *GcStructObject, allocator: std.mem.Allocator) void {
        allocator.free(self.field_values);
        allocator.destroy(self);
    }
};

pub const GcArrayObject = struct {
    header: GcObjectHeader,
    elements: []types.Value,

    pub fn deinit(self: *GcArrayObject, allocator: std.mem.Allocator) void {
        allocator.free(self.elements);
        allocator.destroy(self);
    }
};

/// WASM 3.0 Managed Heap & GC Execution Primitives
pub const Wasm3GcHeap = struct {
    allocator: std.mem.Allocator,
    allocated_objects: std.ArrayList(*GcObjectHeader),
    mutex: BlockingMutex = .{},

    pub fn init(allocator: std.mem.Allocator) Wasm3GcHeap {
        return .{
            .allocator = allocator,
            .allocated_objects = std.ArrayList(*GcObjectHeader).empty,
        };
    }

    pub fn deinit(self: *Wasm3GcHeap) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        for (self.allocated_objects.items) |hdr| {
            destroyHeaderObject(self.allocator, hdr);
        }
        self.allocated_objects.deinit(self.allocator);
    }

    fn destroyHeaderObject(allocator: std.mem.Allocator, hdr: *GcObjectHeader) void {
        switch (hdr.kind) {
            .struct_obj => {
                const struct_obj: *GcStructObject = @fieldParentPtr("header", hdr);
                struct_obj.deinit(allocator);
            },
            .array_obj => {
                const array_obj: *GcArrayObject = @fieldParentPtr("header", hdr);
                array_obj.deinit(allocator);
            },
        }
    }

    /// WASM 3.0 Opcode: struct.new
    pub fn allocStruct(self: *Wasm3GcHeap, type_idx: u32, field_values: []const types.Value) !*GcStructObject {
        const obj = try self.allocator.create(GcStructObject);
        errdefer self.allocator.destroy(obj);
        const duped_fields = try self.allocator.dupe(types.Value, field_values);
        errdefer self.allocator.free(duped_fields);
        obj.* = .{
            .header = .{ .kind = .struct_obj, .type_index = type_idx },
            .field_values = duped_fields,
        };

        self.mutex.lock();
        defer self.mutex.unlock();
        try self.allocated_objects.append(self.allocator, &obj.header);
        return obj;
    }

    /// WASM 3.0 Opcode: array.new
    pub fn allocArray(self: *Wasm3GcHeap, type_idx: u32, init_val: types.Value, count: usize) !*GcArrayObject {
        const obj = try self.allocator.create(GcArrayObject);
        errdefer self.allocator.destroy(obj);
        const elems = try self.allocator.alloc(types.Value, count);
        errdefer self.allocator.free(elems);
        @memset(elems, init_val);
        obj.* = .{
            .header = .{ .kind = .array_obj, .type_index = type_idx },
            .elements = elems,
        };

        self.mutex.lock();
        defer self.mutex.unlock();
        try self.allocated_objects.append(self.allocator, &obj.header);
        return obj;
    }

    fn resolveChildHeader(self: *const Wasm3GcHeap, val: types.Value) ?*GcObjectHeader {
        const raw: ?*anyopaque = switch (val) {
            .structref => |r| r,
            .arrayref => |r| r,
            .anyref => |r| r,
            .eqref => |r| r,
            else => null,
        };
        const ptr = raw orelse return null;
        const addr = @intFromPtr(ptr);
        if (addr == 0 or (addr & 1) != 0) return null;

        for (self.allocated_objects.items) |hdr| {
            switch (hdr.kind) {
                .struct_obj => {
                    const s: *GcStructObject = @fieldParentPtr("header", hdr);
                    if (@intFromPtr(s) == addr or @intFromPtr(hdr) == addr) return hdr;
                },
                .array_obj => {
                    const a: *GcArrayObject = @fieldParentPtr("header", hdr);
                    if (@intFromPtr(a) == addr or @intFromPtr(hdr) == addr) return hdr;
                },
            }
        }
        return null;
    }

    /// Mark-and-sweep collection over managed WASM 3.0 GC objects
    pub fn collect(self: *Wasm3GcHeap, roots: []const *GcObjectHeader) !usize {
        self.mutex.lock();
        defer self.mutex.unlock();

        for (self.allocated_objects.items) |hdr| {
            hdr.is_marked = false;
        }

        var mark_stack: std.ArrayList(*GcObjectHeader) = .empty;
        defer mark_stack.deinit(self.allocator);

        for (roots) |root| {
            if (!root.is_marked) {
                root.is_marked = true;
                try mark_stack.append(self.allocator, root);
            }
        }

        while (mark_stack.items.len > 0) {
            const hdr = mark_stack.pop().?;
            const children: []const types.Value = switch (hdr.kind) {
                .struct_obj => blk: {
                    const s: *GcStructObject = @fieldParentPtr("header", hdr);
                    break :blk s.field_values;
                },
                .array_obj => blk: {
                    const a: *GcArrayObject = @fieldParentPtr("header", hdr);
                    break :blk a.elements;
                },
            };
            for (children) |child_val| {
                if (self.resolveChildHeader(child_val)) |child_hdr| {
                    if (!child_hdr.is_marked) {
                        child_hdr.is_marked = true;
                        try mark_stack.append(self.allocator, child_hdr);
                    }
                }
            }
        }

        var freed_count: usize = 0;
        var idx: usize = 0;
        while (idx < self.allocated_objects.items.len) {
            const hdr = self.allocated_objects.items[idx];
            if (!hdr.is_marked) {
                _ = self.allocated_objects.swapRemove(idx);
                destroyHeaderObject(self.allocator, hdr);
                freed_count += 1;
            } else {
                idx += 1;
            }
        }
        return freed_count;
    }

    /// WASM 3.0 Opcode: ref.i31 (Embeds 31-bit unboxed integer into reference pointer)
    pub fn makeI31Ref(val: i32) usize {
        const uval: u32 = @bitCast(val);
        const shifted = (uval & 0x7FFFFFFF) << 1;
        return @as(usize, shifted | 0x1);
    }

    /// WASM 3.0 Opcode: i31.get_s
    pub fn getI31Signed(ref: usize) i32 {
        const raw31: u32 = @as(u32, @truncate(ref >> 1)) & 0x7FFFFFFF;
        const unshifted: i32 = @bitCast(raw31);
        // Sign extend from bit 30
        if ((unshifted & 0x40000000) != 0) {
            return unshifted | @as(i32, @bitCast(@as(u32, 0x80000000)));
        }
        return unshifted;
    }

    /// WASM 3.0 Opcode: ref.eq
    pub fn refEq(ref1: ?*anyopaque, ref2: ?*anyopaque) bool {
        return ref1 == ref2;
    }
};

test "WASM 3.0 GC Struct and Array allocation, collection, and i31 truncation" {
    const allocator = std.testing.allocator;
    var heap = Wasm3GcHeap.init(allocator);
    defer heap.deinit();

    const dead_arr = try heap.allocArray(1, .{ .i32 = 7 }, 4);
    _ = dead_arr;

    const child_struct = try heap.allocStruct(0, &[_]types.Value{.{ .i32 = 55 }});
    const fields = [_]types.Value{ .{ .i32 = 100 }, .{ .structref = child_struct } };
    const root_struct = try heap.allocStruct(0, &fields);

    const freed = try heap.collect(&.{&root_struct.header});
    try std.testing.expectEqual(@as(usize, 1), freed);
    try std.testing.expectEqual(@as(usize, 2), heap.allocated_objects.items.len);

    const i31_val = Wasm3GcHeap.makeI31Ref(42);
    try std.testing.expectEqual(@as(i32, 42), Wasm3GcHeap.getI31Signed(i31_val));

    const neg_i31 = Wasm3GcHeap.makeI31Ref(-7);
    try std.testing.expectEqual(@as(i32, -7), Wasm3GcHeap.getI31Signed(neg_i31 | (@as(usize, 0xDEAD) << 32)));
}
