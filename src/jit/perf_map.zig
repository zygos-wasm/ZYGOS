const std = @import("std");
const builtin = @import("builtin");
const module_pkg = @import("../module.zig");

pub const PerfMapEntry = struct {
    start_addr: usize,
    size: usize,
    symbol_name: []const u8,
};

pub const PerfMapGenerator = struct {
    allocator: std.mem.Allocator,
    file_path: ?[]const u8 = null,
    entries: std.ArrayList(PerfMapEntry),
    is_in_memory: bool = false,
    in_memory_buf: std.ArrayList(u8),
    mutex: module_pkg.BlockingMutex = .{},

    fn lock(self: *PerfMapGenerator) void {
        self.mutex.lock();
    }

    fn unlock(self: *PerfMapGenerator) void {
        self.mutex.unlock();
    }

    pub fn init(allocator: std.mem.Allocator, is_container: bool) !PerfMapGenerator {
        var path_copy: ?[]const u8 = null;
        if (!is_container) {
            const pid: u64 = if (comptime builtin.os.tag == .windows)
                std.os.windows.GetCurrentProcessId()
            else if (comptime builtin.os.tag == .linux)
                @intCast(std.os.linux.getpid())
            else s: {
                const c = struct {
                    pub extern "c" fn getpid() c_int;
                };
                break :s @intCast(c.getpid());
            };
            path_copy = try std.fmt.allocPrint(allocator, "/tmp/perf-{d}.map", .{pid});
        }

        return .{
            .allocator = allocator,
            .file_path = path_copy,
            .entries = .empty,
            .is_in_memory = is_container or (path_copy == null),
            .in_memory_buf = .empty,
        };
    }

    pub fn deinit(self: *PerfMapGenerator) void {
        self.lock();
        defer self.unlock();

        if (self.file_path) |p| self.allocator.free(p);
        for (self.entries.items) |e| {
            self.allocator.free(e.symbol_name);
        }
        self.entries.deinit(self.allocator);
        self.in_memory_buf.deinit(self.allocator);
    }

    /// Register compiled JIT code symbol address range into Linux perf map.
    pub fn registerJitSymbol(self: *PerfMapGenerator, code_addr: usize, code_size: usize, symbol_name: []const u8) !void {
        self.lock();
        defer self.unlock();

        const line = try std.fmt.allocPrint(self.allocator, "{x} {x} {s}\n", .{ code_addr, code_size, symbol_name });
        defer self.allocator.free(line);

        const sym_copy = try self.allocator.dupe(u8, symbol_name);
        errdefer self.allocator.free(sym_copy);

        try self.in_memory_buf.appendSlice(self.allocator, line);
        errdefer self.in_memory_buf.shrinkRetainingCapacity(self.in_memory_buf.items.len - line.len);

        try self.entries.append(self.allocator, .{
            .start_addr = code_addr,
            .size = code_size,
            .symbol_name = sym_copy,
        });

        if (!self.is_in_memory) {
            if (self.file_path) |path| {
                const f = std.Io.Dir.cwd().createFile(std.Options.debug_io, path, .{ .truncate = false }) catch return;
                defer f.close(std.Options.debug_io);
                const end_pos = f.length(std.Options.debug_io) catch 0;
                f.writePositionalAll(std.Options.debug_io, line, end_pos) catch {};
            }
        }
    }

    /// Returns a slice of the in-memory map buffer; caller must ensure no concurrent writes occur while reading.
    pub fn getInMemoryMap(self: *PerfMapGenerator) []const u8 {
        self.lock();
        defer self.unlock();
        return self.in_memory_buf.items;
    }

    /// Thread-safe snapshot copy of the in-memory perf map buffer owned by caller.
    pub fn copyInMemoryMap(self: *PerfMapGenerator, allocator: std.mem.Allocator) ![]u8 {
        self.lock();
        defer self.unlock();
        return allocator.dupe(u8, self.in_memory_buf.items);
    }

    /// Dump in-memory symbol map buffer to custom target path.
    pub fn dumpToBuffer(self: *PerfMapGenerator, out_list: *std.ArrayList(u8)) !void {
        self.lock();
        defer self.unlock();
        try out_list.appendSlice(self.allocator, self.in_memory_buf.items);
    }
};
