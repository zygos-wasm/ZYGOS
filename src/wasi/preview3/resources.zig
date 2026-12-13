const std = @import("std");
const BlockingMutex = @import("../../module.zig").BlockingMutex;
const streams = @import("streams.zig");

const CanonicalTypeTag = streams.CanonicalTypeTag;
const ResourceHandle = streams.ResourceHandle;
const ZeroCopyStreamMultiplexer = streams.ZeroCopyStreamMultiplexer;
const WasmFxAsyncResource = streams.WasmFxAsyncResource;

pub const ComponentResourceTable = struct {
    handles: std.AutoHashMap(u32, ResourceHandle),
    streams: std.AutoHashMap(u32, *ZeroCopyStreamMultiplexer),
    futures: std.AutoHashMap(u32, *WasmFxAsyncResource),
    next_handle_id: u32 = 1,
    mutex: BlockingMutex = .{},
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) ComponentResourceTable {
        return .{
            .handles = std.AutoHashMap(u32, ResourceHandle).init(allocator),
            .streams = std.AutoHashMap(u32, *ZeroCopyStreamMultiplexer).init(allocator),
            .futures = std.AutoHashMap(u32, *WasmFxAsyncResource).init(allocator),
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *ComponentResourceTable) void {
        var iter = self.handles.valueIterator();
        while (iter.next()) |res| {
            if (res.destructor_fn) |destr| {
                destr(res.handle_id);
            }
        }
        var s_it = self.streams.valueIterator();
        while (s_it.next()) |strm| {
            strm.*.deinit();
            self.allocator.destroy(strm.*);
        }
        var f_it = self.futures.valueIterator();
        while (f_it.next()) |fut| {
            fut.*.deinit();
            self.allocator.destroy(fut.*);
        }
        self.streams.deinit();
        self.futures.deinit();
        self.handles.deinit();
    }

    fn createHandleLocked(self: *ComponentResourceTable, type_tag: u32, parent: ?u32) !u32 {
        while (self.handles.contains(self.next_handle_id)) {
            if (self.next_handle_id == std.math.maxInt(u32)) return error.ResourceTableFull;
            self.next_handle_id += 1;
        }
        const id = self.next_handle_id;
        if (parent) |p| {
            if (p == id or !self.handles.contains(p)) return error.InvalidParentHandle;
        }
        if (self.next_handle_id == std.math.maxInt(u32)) return error.ResourceTableFull;
        try self.handles.put(id, .{
            .handle_id = id,
            .parent_handle = parent,
            .resource_type_tag = type_tag,
            .ref_count = 1,
            .destructor_fn = null,
        });
        self.next_handle_id += 1;
        return id;
    }

    pub fn createResource(self: *ComponentResourceTable, type_tag: u32, parent: ?u32) !u32 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return try self.createHandleLocked(type_tag, parent);
    }

    pub fn createStreamResource(self: *ComponentResourceTable, capacity: usize, parent: ?u32) !u32 {
        const strm = try self.allocator.create(ZeroCopyStreamMultiplexer);
        errdefer self.allocator.destroy(strm);
        strm.* = try ZeroCopyStreamMultiplexer.init(self.allocator, capacity);
        errdefer strm.deinit();

        self.mutex.lock();
        defer self.mutex.unlock();

        const id = try self.createHandleLocked(@backingInt(CanonicalTypeTag.stream), parent);
        errdefer _ = self.handles.remove(id);
        try self.streams.put(id, strm);
        return id;
    }

    pub fn createFutureResource(self: *ComponentResourceTable, parent: ?u32) !u32 {
        const fut = try self.allocator.create(WasmFxAsyncResource);
        errdefer self.allocator.destroy(fut);
        fut.* = .{ .resource_id = 0, .allocator = self.allocator };

        self.mutex.lock();
        defer self.mutex.unlock();

        const id = try self.createHandleLocked(@backingInt(CanonicalTypeTag.future), parent);
        errdefer _ = self.handles.remove(id);
        fut.resource_id = id;
        try self.futures.put(id, fut);
        return id;
    }

    pub fn retainResource(self: *ComponentResourceTable, id: u32) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.handles.getPtr(id)) |res| {
            if (res.ref_count == std.math.maxInt(u32)) return error.RefCountOverflow;
            res.ref_count += 1;
        } else {
            return error.InvalidResourceHandle;
        }
    }

    pub fn retainStream(self: *ComponentResourceTable, id: u32) ?*ZeroCopyStreamMultiplexer {
        self.mutex.lock();
        defer self.mutex.unlock();
        const strm = self.streams.get(id) orelse return null;
        if (self.handles.getPtr(id)) |res| {
            if (res.ref_count == std.math.maxInt(u32)) return null;
            res.ref_count += 1;
        }
        return strm;
    }

    pub fn retainFuture(self: *ComponentResourceTable, id: u32) ?*WasmFxAsyncResource {
        self.mutex.lock();
        defer self.mutex.unlock();
        const fut = self.futures.get(id) orelse return null;
        if (self.handles.getPtr(id)) |res| {
            if (res.ref_count == std.math.maxInt(u32)) return null;
            res.ref_count += 1;
        }
        return fut;
    }

    const DestroyItem = struct {
        handle_id: u32,
        dtor: ?*const fn (handle_id: u32) void,
        strm: ?*ZeroCopyStreamMultiplexer,
        fut: ?*WasmFxAsyncResource,
    };

    pub fn releaseResource(self: *ComponentResourceTable, id: u32) void {
        var worklist = std.ArrayListUnmanaged(u32).empty;
        defer worklist.deinit(self.allocator);
        var destroy_list = std.ArrayListUnmanaged(DestroyItem).empty;
        defer destroy_list.deinit(self.allocator);

        self.mutex.lock();
        var stack_fallback = [_]u32{id};
        var use_heap_worklist = true;
        worklist.append(self.allocator, id) catch {
            use_heap_worklist = false;
        };

        if (use_heap_worklist) {
            while (worklist.pop()) |curr_id| {
                const res = self.handles.getPtr(curr_id) orelse continue;
                if (res.ref_count > 1) {
                    res.ref_count -= 1;
                    continue;
                }
                const dtor = res.destructor_fn;
                const strm = if (self.streams.fetchRemove(curr_id)) |kv| kv.value else null;
                const fut = if (self.futures.fetchRemove(curr_id)) |kv| kv.value else null;
                _ = self.handles.remove(curr_id);

                destroy_list.append(self.allocator, .{
                    .handle_id = curr_id,
                    .dtor = dtor,
                    .strm = strm,
                    .fut = fut,
                }) catch {
                    if (strm) |s| {
                        s.deinit();
                        self.allocator.destroy(s);
                    }
                    if (fut) |f| {
                        f.deinit();
                        self.allocator.destroy(f);
                    }
                };

                var iter = self.handles.valueIterator();
                while (iter.next()) |child| {
                    if (child.parent_handle == curr_id) {
                        child.parent_handle = null;
                        worklist.append(self.allocator, child.handle_id) catch {};
                    }
                }
            }
        } else {
            for (stack_fallback[0..1]) |curr_id| {
                const res = self.handles.getPtr(curr_id) orelse continue;
                if (res.ref_count > 1) {
                    res.ref_count -= 1;
                    continue;
                }
                if (self.streams.fetchRemove(curr_id)) |kv| {
                    kv.value.deinit();
                    self.allocator.destroy(kv.value);
                }
                if (self.futures.fetchRemove(curr_id)) |kv| {
                    kv.value.deinit();
                    self.allocator.destroy(kv.value);
                }
                _ = self.handles.remove(curr_id);
            }
        }
        self.mutex.unlock();

        for (destroy_list.items) |item| {
            if (item.dtor) |destr| {
                destr(item.handle_id);
            }
            if (item.strm) |s| {
                s.deinit();
                self.allocator.destroy(s);
            }
            if (item.fut) |f| {
                f.deinit();
                self.allocator.destroy(f);
            }
        }
    }
};
