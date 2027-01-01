//! table_store.zig — WebAssembly table instance storage

const std = @import("std");
const types = @import("../../types.zig");
const module = @import("../../module.zig");

const RefType = types.RefType;
const Limits = module.Limits;

pub const TableInstance = struct {
    ref_type: RefType,
    ref_meta: types.RefMeta = .{},
    owner_types: []const types.CompositeType = &.{},
    limits: Limits,
    elements: []?u32,
    tenant_quota: ?*@import("../tenant_quota.zig").TenantQuota = null,

    pub fn init(allocator: std.mem.Allocator, ref_type: RefType, limits: Limits) !TableInstance {
        if (limits.shared) return error.TableOutOfBounds;
        const max_entries: u64 = if (limits.is_64) std.math.maxInt(u64) else std.math.maxInt(u32);
        if (limits.min > max_entries) return error.TableOutOfBounds;
        if (limits.max) |max| {
            if (max > max_entries or max < limits.min) return error.TableOutOfBounds;
        }

        const initial_len = std.math.cast(usize, limits.min) orelse return error.OutOfMemory;
        const elements = try allocator.alloc(?u32, initial_len);
        @memset(elements, null);

        return TableInstance{
            .ref_type = ref_type,
            .ref_meta = types.RefMeta.fromRefType(ref_type),
            .limits = limits,
            .elements = elements,
        };
    }

    pub fn deinit(self: *TableInstance, allocator: std.mem.Allocator) void {
        if (self.tenant_quota) |tq| {
            tq.releaseTableElements(@intCast(self.elements.len));
            tq.unref();
            self.tenant_quota = null;
        }
        allocator.free(self.elements);
        self.elements = &.{};
    }

    pub fn grow(allocator: std.mem.Allocator, self: *TableInstance, delta: u32, init_val: ?u32) !i32 {
        const current_size = self.elements.len;
        const new_size = std.math.add(u64, @as(u64, current_size), delta) catch return -1;

        if (self.limits.max) |max| {
            if (new_size > max) return -1;
        }

        const max_entries: u64 = if (self.limits.is_64) std.math.maxInt(u64) else std.math.maxInt(u32);
        if (new_size > max_entries) return -1;
        if (new_size > std.math.maxInt(usize)) return -1;

        if (self.tenant_quota) |tq| {
            if (!tq.reserveTableElements(delta)) return -1;
        }

        const new_elements = allocator.realloc(self.elements, @intCast(new_size)) catch {
            if (self.tenant_quota) |tq| tq.releaseTableElements(delta);
            return -1;
        };
        @memset(new_elements[current_size..], init_val);
        self.elements = new_elements;

        return @intCast(current_size);
    }
};
