const std = @import("std");
const BlockingMutex = @import("../module.zig").BlockingMutex;

pub const WasiKeyValueEngine = struct {
    allocator: std.mem.Allocator,
    store: std.StringHashMap([]u8),
    mutex: BlockingMutex = .{},

    fn lock(self: *WasiKeyValueEngine) void {
        self.mutex.lock();
    }

    fn unlock(self: *WasiKeyValueEngine) void {
        self.mutex.unlock();
    }

    pub fn init(allocator: std.mem.Allocator) WasiKeyValueEngine {
        return .{
            .allocator = allocator,
            .store = std.StringHashMap([]u8).init(allocator),
        };
    }

    pub fn deinit(self: *WasiKeyValueEngine) void {
        self.lock();
        defer self.unlock();

        var it = self.store.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.store.deinit();
    }

    pub fn set(self: *WasiKeyValueEngine, key: []const u8, value: []const u8) !void {
        self.lock();
        defer self.unlock();

        if (self.store.fetchRemove(key)) |old| {
            self.allocator.free(old.key);
            self.allocator.free(old.value);
        }

        const k_copy = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(k_copy);
        const v_copy = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(v_copy);

        try self.store.put(k_copy, v_copy);
    }

    pub fn get(self: *WasiKeyValueEngine, key: []const u8, out_buf: []u8) ?usize {
        self.lock();
        defer self.unlock();

        const val = self.store.get(key) orelse return null;
        const copy_len = @min(out_buf.len, val.len);
        @memcpy(out_buf[0..copy_len], val[0..copy_len]);
        return copy_len;
    }

    pub fn exists(self: *WasiKeyValueEngine, key: []const u8) bool {
        self.lock();
        defer self.unlock();
        return self.store.contains(key);
    }

    pub fn delete(self: *WasiKeyValueEngine, key: []const u8) void {
        self.lock();
        defer self.unlock();
        if (self.store.fetchRemove(key)) |entry| {
            self.allocator.free(entry.key);
            self.allocator.free(entry.value);
        }
    }
};

pub const WasiBlobStoreEngine = struct {
    allocator: std.mem.Allocator,
    containers: std.StringHashMap(std.StringHashMap([]u8)),
    container_ids: std.StringHashMap(i32),
    next_container_id: i32 = 1,
    mutex: BlockingMutex = .{},

    fn lock(self: *WasiBlobStoreEngine) void {
        self.mutex.lock();
    }

    fn unlock(self: *WasiBlobStoreEngine) void {
        self.mutex.unlock();
    }

    pub fn init(allocator: std.mem.Allocator) WasiBlobStoreEngine {
        return .{
            .allocator = allocator,
            .containers = std.StringHashMap(std.StringHashMap([]u8)).init(allocator),
            .container_ids = std.StringHashMap(i32).init(allocator),
        };
    }

    pub fn deinit(self: *WasiBlobStoreEngine) void {
        self.lock();
        defer self.unlock();

        var c_it = self.containers.iterator();
        while (c_it.next()) |c_entry| {
            self.allocator.free(c_entry.key_ptr.*);
            var b_it = c_entry.value_ptr.iterator();
            while (b_it.next()) |b_entry| {
                self.allocator.free(b_entry.key_ptr.*);
                self.allocator.free(b_entry.value_ptr.*);
            }
            c_entry.value_ptr.deinit();
        }
        self.containers.deinit();
        self.container_ids.deinit();
    }

    pub fn createContainer(self: *WasiBlobStoreEngine, container: []const u8) !void {
        self.lock();
        defer self.unlock();

        if (self.containers.contains(container)) return;
        if (self.next_container_id == std.math.maxInt(i32)) return error.TooManyContainers;
        const c_copy = try self.allocator.dupe(u8, container);
        errdefer self.allocator.free(c_copy);
        try self.containers.put(c_copy, std.StringHashMap([]u8).init(self.allocator));
        errdefer _ = self.containers.remove(c_copy);
        try self.container_ids.put(c_copy, self.next_container_id);
        self.next_container_id += 1;
    }

    pub fn getContainerId(self: *WasiBlobStoreEngine, container: []const u8) ?i32 {
        self.lock();
        defer self.unlock();
        return self.container_ids.get(container);
    }

    pub fn writeBlob(self: *WasiBlobStoreEngine, container: []const u8, blob_name: []const u8, data: []const u8) !void {
        self.lock();
        defer self.unlock();

        var c_map = self.containers.getPtr(container) orelse return error.ContainerNotFound;

        if (c_map.fetchRemove(blob_name)) |old| {
            self.allocator.free(old.key);
            self.allocator.free(old.value);
        }

        const b_copy = try self.allocator.dupe(u8, blob_name);
        errdefer self.allocator.free(b_copy);
        const d_copy = try self.allocator.dupe(u8, data);
        errdefer self.allocator.free(d_copy);

        try c_map.put(b_copy, d_copy);
    }

    pub fn readBlob(self: *WasiBlobStoreEngine, container: []const u8, blob_name: []const u8, out_buf: []u8) !usize {
        self.lock();
        defer self.unlock();

        const c_map = self.containers.get(container) orelse return error.ContainerNotFound;
        const data = c_map.get(blob_name) orelse return error.BlobNotFound;

        const copy_len = @min(out_buf.len, data.len);
        @memcpy(out_buf[0..copy_len], data[0..copy_len]);

        return copy_len;
    }
};

pub const WasiMessagingEngine = struct {
    pub const TopicMessage = struct {
        topic: []u8,
        payload: []u8,
    };

    allocator: std.mem.Allocator,
    published_messages: std.ArrayList(TopicMessage),
    mutex: BlockingMutex = .{},

    fn lock(self: *WasiMessagingEngine) void {
        self.mutex.lock();
    }

    fn unlock(self: *WasiMessagingEngine) void {
        self.mutex.unlock();
    }

    pub fn init(allocator: std.mem.Allocator) WasiMessagingEngine {
        return .{
            .allocator = allocator,
            .published_messages = .empty,
        };
    }

    pub fn deinit(self: *WasiMessagingEngine) void {
        self.lock();
        defer self.unlock();

        for (self.published_messages.items) |msg| {
            self.allocator.free(msg.topic);
            self.allocator.free(msg.payload);
        }
        self.published_messages.deinit(self.allocator);
    }

    pub fn publish(self: *WasiMessagingEngine, topic: []const u8, payload: []const u8) !void {
        self.lock();
        defer self.unlock();

        const topic_copy = try self.allocator.dupe(u8, topic);
        errdefer self.allocator.free(topic_copy);
        const payload_copy = try self.allocator.dupe(u8, payload);
        errdefer self.allocator.free(payload_copy);

        try self.published_messages.append(self.allocator, .{
            .topic = topic_copy,
            .payload = payload_copy,
        });
    }

    pub fn poll(self: *WasiMessagingEngine, topic: []const u8, out_buf: []u8) ?usize {
        self.lock();
        defer self.unlock();

        for (self.published_messages.items, 0..) |msg, i| {
            if (std.mem.eql(u8, msg.topic, topic)) {
                const copy_len = @min(out_buf.len, msg.payload.len);
                @memcpy(out_buf[0..copy_len], msg.payload[0..copy_len]);
                const removed = self.published_messages.orderedRemove(i);
                self.allocator.free(removed.topic);
                self.allocator.free(removed.payload);
                return copy_len;
            }
        }
        return null;
    }

    pub fn getMessageCount(self: *WasiMessagingEngine, topic: ?[]const u8) usize {
        self.lock();
        defer self.unlock();

        if (topic == null) return self.published_messages.items.len;

        var count: usize = 0;
        for (self.published_messages.items) |msg| {
            if (std.mem.eql(u8, msg.topic, topic.?)) count += 1;
        }
        return count;
    }
};

pub const WasiConfigEngine = struct {
    allocator: std.mem.Allocator,
    configs: std.StringHashMap([]u8),
    mutex: BlockingMutex = .{},

    fn lock(self: *WasiConfigEngine) void {
        self.mutex.lock();
    }

    fn unlock(self: *WasiConfigEngine) void {
        self.mutex.unlock();
    }

    pub fn init(allocator: std.mem.Allocator) WasiConfigEngine {
        return .{
            .allocator = allocator,
            .configs = std.StringHashMap([]u8).init(allocator),
        };
    }

    pub fn deinit(self: *WasiConfigEngine) void {
        self.lock();
        defer self.unlock();

        var it = self.configs.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.configs.deinit();
    }

    pub fn set(self: *WasiConfigEngine, key: []const u8, val: []const u8) !void {
        self.lock();
        defer self.unlock();

        if (self.configs.fetchRemove(key)) |old| {
            self.allocator.free(old.key);
            self.allocator.free(old.value);
        }

        const k_copy = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(k_copy);
        const v_copy = try self.allocator.dupe(u8, val);
        errdefer self.allocator.free(v_copy);

        try self.configs.put(k_copy, v_copy);
    }

    pub fn get(self: *WasiConfigEngine, key: []const u8, out_buf: []u8) ?usize {
        self.lock();
        defer self.unlock();

        const v = self.configs.get(key) orelse return null;
        const copy_len = @min(out_buf.len, v.len);
        @memcpy(out_buf[0..copy_len], v[0..copy_len]);
        return copy_len;
    }
};
