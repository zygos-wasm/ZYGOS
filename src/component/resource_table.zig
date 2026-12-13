const std = @import("std");
const BlockingMutex = @import("../module.zig").BlockingMutex;

/// Resource Handle Status & Lifecycle Tracking
/// Enforces Borrow, Share, Ownership transfer and Drop invariants for Component Model resources.
pub const ResourceState = enum {
    owned,
    borrowed,
    shared,
};

pub const DestructorFn = *const fn (?*anyopaque) void;

pub const ResourceEntry = struct {
    id: u32,
    state: ResourceState,
    borrow_count: u32 = 0,
    host_ptr: ?*anyopaque = null,
    type_idx: u32,
    owner_handle: ?u32 = null,
    parent_handle: ?u32 = null,
    children: std.ArrayListUnmanaged(u32) = .empty,
    destructor: ?DestructorFn = null,
};

pub const ResourceTable = struct {
    allocator: std.mem.Allocator,
    entries: std.AutoHashMap(u32, ResourceEntry),
    destructors: std.AutoHashMap(u32, DestructorFn),
    next_handle_id: u32 = 1,
    mutex: BlockingMutex = .{},

    pub fn init(allocator: std.mem.Allocator) ResourceTable {
        return .{
            .allocator = allocator,
            .entries = std.AutoHashMap(u32, ResourceEntry).init(allocator),
            .destructors = std.AutoHashMap(u32, DestructorFn).init(allocator),
        };
    }

    pub fn registerDestructor(self: *ResourceTable, type_idx: u32, dtor: DestructorFn) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        try self.destructors.put(type_idx, dtor);
    }

    fn allocHandleIdLocked(self: *ResourceTable) u32 {
        while (self.next_handle_id == 0 or self.entries.contains(self.next_handle_id)) {
            self.next_handle_id = self.next_handle_id +% 1;
        }
        const handle_id = self.next_handle_id;
        self.next_handle_id = self.next_handle_id +% 1;
        return handle_id;
    }

    pub fn createResource(self: *ResourceTable, type_idx: u32, host_ptr: ?*anyopaque) !u32 {
        return self.createResourceWithDestructor(type_idx, host_ptr, null);
    }

    pub fn createResourceWithDestructor(
        self: *ResourceTable,
        type_idx: u32,
        host_ptr: ?*anyopaque,
        destructor: ?DestructorFn,
    ) !u32 {
        return self.createChildResource(null, type_idx, host_ptr, destructor);
    }

    /// Creates a resource optionally parented to an existing owned resource for nested destructor cascading.
    pub fn createChildResource(
        self: *ResourceTable,
        parent_handle: ?u32,
        type_idx: u32,
        host_ptr: ?*anyopaque,
        destructor: ?DestructorFn,
    ) !u32 {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (parent_handle) |pid| {
            const p_entry = self.entries.get(pid) orelse return error.InvalidParentHandle;
            if (p_entry.owner_handle != null) return error.CannotParentUnderBorrow;
        }

        const handle_id = self.allocHandleIdLocked();
        const effective_dtor = destructor orelse self.destructors.get(type_idx);

        try self.entries.put(handle_id, .{
            .id = handle_id,
            .state = .owned,
            .borrow_count = 0,
            .host_ptr = host_ptr,
            .type_idx = type_idx,
            .owner_handle = null,
            .parent_handle = parent_handle,
            .children = .empty,
            .destructor = effective_dtor,
        });

        if (parent_handle) |pid| {
            const parent_entry = self.entries.getPtr(pid).?;
            parent_entry.children.append(self.allocator, handle_id) catch |err| {
                _ = self.entries.remove(handle_id);
                return err;
            };
        }

        return handle_id;
    }

    /// Creates a distinct borrowed handle referencing an existing owned handle.
    /// Dropping the returned borrow handle releases the borrow without dropping the owned resource.
    pub fn createBorrowHandle(self: *ResourceTable, owned_handle_id: u32, expected_type_idx: u32) !u32 {
        self.mutex.lock();
        defer self.mutex.unlock();

        const owner = self.entries.getPtr(owned_handle_id) orelse return error.InvalidResourceHandle;
        if (owner.type_idx != expected_type_idx) return error.ResourceTypeMismatch;
        if (owner.owner_handle != null) return error.CannotBorrowBorrowedHandle;
        if (owner.borrow_count == std.math.maxInt(u32)) return error.ResourceBorrowOverflow;

        const borrow_id = self.allocHandleIdLocked();
        const host_ptr = owner.host_ptr;
        const type_idx = owner.type_idx;

        try self.entries.put(borrow_id, .{
            .id = borrow_id,
            .state = .borrowed,
            .borrow_count = 0,
            .host_ptr = host_ptr,
            .type_idx = type_idx,
            .owner_handle = owned_handle_id,
            .destructor = null,
        });

        // Re-fetch owner in case HashMap rehashed during put
        const owner_after = self.entries.getPtr(owned_handle_id).?;
        owner_after.borrow_count += 1;
        if (owner_after.state == .owned) {
            owner_after.state = .borrowed;
        }
        return borrow_id;
    }

    pub fn borrowResource(self: *ResourceTable, handle_id: u32) !?*anyopaque {
        self.mutex.lock();
        defer self.mutex.unlock();

        const entry = self.entries.getPtr(handle_id) orelse return error.InvalidResourceHandle;
        if (entry.borrow_count == std.math.maxInt(u32)) return error.ResourceBorrowOverflow;

        entry.borrow_count += 1;
        if (entry.state == .owned) {
            entry.state = .borrowed;
        }
        return entry.host_ptr;
    }

    pub fn borrowResourceTyped(self: *ResourceTable, handle_id: u32, expected_type_idx: u32) !?*anyopaque {
        self.mutex.lock();
        defer self.mutex.unlock();

        const entry = self.entries.getPtr(handle_id) orelse return error.InvalidResourceHandle;
        if (entry.type_idx != expected_type_idx) return error.ResourceTypeMismatch;
        if (entry.borrow_count == std.math.maxInt(u32)) return error.ResourceBorrowOverflow;

        entry.borrow_count += 1;
        if (entry.state == .owned) {
            entry.state = .borrowed;
        }
        return entry.host_ptr;
    }

    pub fn releaseBorrow(self: *ResourceTable, handle_id: u32) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        const entry = self.entries.getPtr(handle_id) orelse return error.InvalidResourceHandle;
        if (entry.borrow_count == 0) return error.ResourceBorrowUnderflow;
        entry.borrow_count -= 1;
        if (entry.borrow_count == 0 and entry.owner_handle == null and entry.state == .borrowed) {
            entry.state = .owned;
        }
    }

    pub fn releaseBorrowTyped(self: *ResourceTable, handle_id: u32, expected_type_idx: u32) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        const entry = self.entries.getPtr(handle_id) orelse return error.InvalidResourceHandle;
        if (entry.type_idx != expected_type_idx) return error.ResourceTypeMismatch;
        if (entry.borrow_count == 0) return error.ResourceBorrowUnderflow;
        entry.borrow_count -= 1;
        if (entry.borrow_count == 0 and entry.owner_handle == null and entry.state == .borrowed) {
            entry.state = .owned;
        }
    }

    pub fn transferOwnership(self: *ResourceTable, handle_id: u32, expected_type_idx: u32) !u32 {
        self.mutex.lock();
        defer self.mutex.unlock();

        const entry = self.entries.getPtr(handle_id) orelse return error.InvalidResourceHandle;
        if (entry.type_idx != expected_type_idx) return error.ResourceTypeMismatch;
        if (entry.owner_handle != null or entry.state != .owned) return error.CannotTransferBorrowedResource;
        if (entry.borrow_count > 0) return error.ResourceBorrowedCannotDrop;

        const moved = entry.*;
        _ = self.entries.remove(handle_id);

        const new_id = self.allocHandleIdLocked();
        var new_entry = moved;
        new_entry.id = new_id;
        try self.entries.put(new_id, new_entry);
        return new_id;
    }

    pub fn dropResource(self: *ResourceTable, handle_id: u32) !?*anyopaque {
        return self.dropResourceInternal(handle_id, null);
    }

    pub fn dropResourceTyped(self: *ResourceTable, handle_id: u32, expected_type_idx: u32) !?*anyopaque {
        return self.dropResourceInternal(handle_id, expected_type_idx);
    }

    const DestroyItem = struct {
        host_ptr: ?*anyopaque,
        dtor: ?DestructorFn,
    };

    fn checkSubtreeBorrowFreeLocked(self: *const ResourceTable, handle_id: u32) !void {
        const entry = self.entries.get(handle_id) orelse return error.InvalidResourceHandle;
        if (entry.borrow_count > 0) return error.ResourceBorrowedCannotDrop;
        for (entry.children.items) |child_id| {
            try self.checkSubtreeBorrowFreeLocked(child_id);
        }
    }

    fn collectSubtreePostOrderLocked(
        self: *ResourceTable,
        handle_id: u32,
        destroy_list: *std.ArrayListUnmanaged(DestroyItem),
    ) !void {
        const entry_ptr = self.entries.getPtr(handle_id) orelse return;
        // Copy children slice ownership out before recursion so map rehashing/removal is safe
        var children = entry_ptr.children;
        entry_ptr.children = .empty;
        errdefer children.deinit(self.allocator);

        for (children.items) |child_id| {
            try self.collectSubtreePostOrderLocked(child_id, destroy_list);
        }
        children.deinit(self.allocator);

        if (self.entries.fetchRemove(handle_id)) |kv| {
            const dtor = kv.value.destructor orelse self.destructors.get(kv.value.type_idx);
            try destroy_list.append(self.allocator, .{
                .host_ptr = kv.value.host_ptr,
                .dtor = dtor,
            });
        }
    }

    fn dropResourceInternal(self: *ResourceTable, handle_id: u32, expected_type_idx: ?u32) !?*anyopaque {
        var destroy_list = std.ArrayListUnmanaged(DestroyItem).empty;
        defer destroy_list.deinit(self.allocator);
        var root_host_ptr: ?*anyopaque = null;

        {
            self.mutex.lock();
            defer self.mutex.unlock();

            const entry = self.entries.getPtr(handle_id) orelse return error.InvalidResourceHandle;
            if (expected_type_idx) |exp_type| {
                if (entry.type_idx != exp_type) return error.ResourceTypeMismatch;
            }
            try self.checkSubtreeBorrowFreeLocked(handle_id);

            root_host_ptr = entry.host_ptr;
            const owner_handle = entry.owner_handle;
            const parent_handle = entry.parent_handle;

            if (owner_handle != null) {
                var children = entry.children;
                children.deinit(self.allocator);
                _ = self.entries.remove(handle_id);

                if (self.entries.getPtr(owner_handle.?)) |owner_entry| {
                    if (owner_entry.borrow_count > 0) {
                        owner_entry.borrow_count -= 1;
                        if (owner_entry.borrow_count == 0 and owner_entry.state == .borrowed) {
                            owner_entry.state = .owned;
                        }
                    }
                }
                return root_host_ptr;
            }

            if (parent_handle) |pid| {
                if (self.entries.getPtr(pid)) |parent_entry| {
                    for (parent_entry.children.items, 0..) |cid, idx| {
                        if (cid == handle_id) {
                            _ = parent_entry.children.orderedRemove(idx);
                            break;
                        }
                    }
                }
            }

            try self.collectSubtreePostOrderLocked(handle_id, &destroy_list);
        }

        // Invoke destructors outside the lock (children first, then parent)
        for (destroy_list.items) |item| {
            if (item.dtor) |fn_ptr| {
                fn_ptr(item.host_ptr);
            }
        }

        return root_host_ptr;
    }

    pub fn deinit(self: *ResourceTable) void {
        var destroy_list = std.ArrayListUnmanaged(DestroyItem).empty;
        defer destroy_list.deinit(self.allocator);

        {
            self.mutex.lock();
            defer self.mutex.unlock();

            var roots = std.ArrayListUnmanaged(u32).empty;
            defer roots.deinit(self.allocator);

            var it = self.entries.valueIterator();
            while (it.next()) |entry| {
                if (entry.owner_handle == null and entry.parent_handle == null) {
                    roots.append(self.allocator, entry.id) catch {};
                }
            }

            for (roots.items) |rid| {
                self.collectSubtreePostOrderLocked(rid, &destroy_list) catch {};
            }

            var rem_it = self.entries.valueIterator();
            while (rem_it.next()) |entry| {
                entry.children.deinit(self.allocator);
                if (entry.owner_handle == null) {
                    const dtor = entry.destructor orelse self.destructors.get(entry.type_idx);
                    destroy_list.append(self.allocator, .{
                        .host_ptr = entry.host_ptr,
                        .dtor = dtor,
                    }) catch {};
                }
            }
            self.entries.deinit();
            self.destructors.deinit();
        }

        for (destroy_list.items) |item| {
            if (item.dtor) |fn_ptr| {
                fn_ptr(item.host_ptr);
            }
        }
    }
};

fn testCountDestructor(ptr: ?*anyopaque) void {
    if (ptr) |p| {
        const counter: *u32 = @ptrCast(@alignCast(p));
        counter.* += 1;
    }
}

test "ResourceTable: lifecycle borrow and drop" {
    const allocator = std.testing.allocator;

    var table = ResourceTable.init(allocator);
    defer table.deinit();

    var dummy: u32 = 42;
    const handle = try table.createResource(1, &dummy);

    const ptr = try table.borrowResource(handle);
    try std.testing.expectEqual(@as(*anyopaque, &dummy), ptr.?);
    try std.testing.expectEqual(ResourceState.borrowed, table.entries.get(handle).?.state);

    // Type mismatch must fail
    try std.testing.expectError(error.ResourceTypeMismatch, table.borrowResourceTyped(handle, 2));
    try std.testing.expectError(error.ResourceTypeMismatch, table.dropResourceTyped(handle, 2));

    // Dropping while borrowed must fail
    try std.testing.expectError(error.ResourceBorrowedCannotDrop, table.dropResource(handle));

    try table.releaseBorrow(handle);
    try std.testing.expectEqual(ResourceState.owned, table.entries.get(handle).?.state);

    // Drop must succeed
    const dropped_ptr = try table.dropResourceTyped(handle, 1);
    try std.testing.expectEqual(@as(*anyopaque, &dummy), dropped_ptr.?);

    // Double free must fail
    try std.testing.expectError(error.InvalidResourceHandle, table.dropResource(handle));
}

test "ResourceTable: borrow handle and destructor on deinit" {
    const allocator = std.testing.allocator;
    var destroyed_count: u32 = 0;

    {
        var table = ResourceTable.init(allocator);
        defer table.deinit();

        const owned_h = try table.createResourceWithDestructor(7, &destroyed_count, testCountDestructor);
        const borrow_h = try table.createBorrowHandle(owned_h, 7);

        // Cannot drop owned while borrow handle is active
        try std.testing.expectError(error.ResourceBorrowedCannotDrop, table.dropResource(owned_h));
        // Cannot transfer owned while borrowed
        try std.testing.expectError(error.CannotTransferBorrowedResource, table.transferOwnership(owned_h, 7));

        // Dropping borrow handle releases borrow without destroying resource
        _ = try table.dropResource(borrow_h);
        try std.testing.expectEqual(@as(u32, 0), destroyed_count);
        try std.testing.expectEqual(ResourceState.owned, table.entries.get(owned_h).?.state);
    }

    // Deinit must invoke destructor once for the remaining owned handle
    try std.testing.expectEqual(@as(u32, 1), destroyed_count);
}
