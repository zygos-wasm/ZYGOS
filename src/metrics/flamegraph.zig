const std = @import("std");
const BlockingMutex = @import("../module.zig").BlockingMutex;

pub const StackSample = struct {
    stack_frames: []const []const u8,
    sample_count: u64,
};

pub const FlamegraphExporter = struct {
    allocator: std.mem.Allocator,
    samples: std.StringHashMap(u64),
    mutex: BlockingMutex = .{},

    fn lock(self: *FlamegraphExporter) void {
        self.mutex.lock();
    }

    fn unlock(self: *FlamegraphExporter) void {
        self.mutex.unlock();
    }

    pub fn init(allocator: std.mem.Allocator) FlamegraphExporter {
        return .{
            .allocator = allocator,
            .samples = std.StringHashMap(u64).init(allocator),
        };
    }

    pub fn deinit(self: *FlamegraphExporter) void {
        self.lock();
        defer self.unlock();

        var it = self.samples.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
        }
        self.samples.deinit();
    }

    /// Record a call stack sample for Flamegraph aggregation (e.g. "main;compute;inner_loop").
    pub fn recordSample(self: *FlamegraphExporter, folded_stack: []const u8, count: u64) !void {
        self.lock();
        defer self.unlock();

        if (self.samples.getPtr(folded_stack)) |val_ptr| {
            val_ptr.* +|= count;
        } else {
            const key_copy = try self.allocator.dupe(u8, folded_stack);
            errdefer self.allocator.free(key_copy);
            try self.samples.put(key_copy, count);
        }
    }

    /// Export folded-stack sampling data string format ("func_a;func_b 42\n").
    pub fn exportFoldedStacks(self: *FlamegraphExporter, out_list: *std.ArrayList(u8)) !void {
        self.lock();
        defer self.unlock();

        var aw = std.Io.Writer.Allocating.init(self.allocator);
        defer aw.deinit();

        var it = self.samples.iterator();
        while (it.next()) |entry| {
            try aw.writer.print("{s} {d}\n", .{ entry.key_ptr.*, entry.value_ptr.* });
        }
        try out_list.appendSlice(self.allocator, aw.written());
    }

    fn writeXmlEscaped(aw: *std.Io.Writer.Allocating, s: []const u8) !void {
        for (s) |c| {
            switch (c) {
                '&' => try aw.writer.writeAll("&amp;"),
                '<' => try aw.writer.writeAll("&lt;"),
                '>' => try aw.writer.writeAll("&gt;"),
                '"' => try aw.writer.writeAll("&quot;"),
                '\'' => try aw.writer.writeAll("&#39;"),
                else => try aw.writer.writeByte(c),
            }
        }
    }

    /// Export standalone interactive SVG Flamegraph document.
    pub fn exportSvgHtml(self: *FlamegraphExporter, out_list: *std.ArrayList(u8)) !void {
        self.lock();
        defer self.unlock();

        var aw = std.Io.Writer.Allocating.init(self.allocator);
        defer aw.deinit();

        const svg_height = @max(@as(usize, 600), 80 + self.samples.count() * 30);
        try aw.writer.print(
            \\<?xml version="1.0" standalone="no"?>
            \\<!DOCTYPE svg PUBLIC "-//W3C//DTD SVG 1.1//EN" "http://www.w3.org/Graphics/SVG/1.1/DTD/svg11.dtd">
            \\<svg version="1.1" width="1200" height="{d}" viewBox="0 0 1200 {d}" xmlns="http://www.w3.org/2000/svg">
            \\<style>text {{ font-family: sans-serif; font-size: 12px; fill: #ffffff; }}</style>
            \\<rect width="100%" height="100%" fill="#1a1a2e"/>
            \\<text x="20" y="30" font-size="18" font-weight="bold">ZYGOS Production Flamegraph Profile</text>
            \\
        , .{ svg_height, svg_height });

        var total_samples: u64 = 0;
        var it = self.samples.iterator();
        while (it.next()) |entry| {
            total_samples +|= entry.value_ptr.*;
        }

        if (total_samples > 0) {
            var y_offset: usize = 70;
            it = self.samples.iterator();
            while (it.next()) |entry| {
                const scaled = (@as(u128, entry.value_ptr.*) * 1100) / total_samples;
                const width: usize = @intCast(scaled);
                try aw.writer.print(
                    \\<rect x="20" y="{d}" width="{d}" height="24" rx="4" fill="#e94560" opacity="0.85"/>
                    \\<text x="28" y="{d}">
                , .{ y_offset, @max(width, 20), y_offset + 16 });
                try writeXmlEscaped(&aw, entry.key_ptr.*);
                try aw.writer.print(" ({d} samples)</text>\n", .{entry.value_ptr.*});
                y_offset += 30;
            }
        }

        try aw.writer.writeAll("</svg>\n");
        try out_list.appendSlice(self.allocator, aw.written());
    }
};
