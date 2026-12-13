const std = @import("std");

const EntryInfo = struct {
    name: []const u8,
    size: u64,
    mtime_ns: i96,
    deleted: bool = false,
};

fn scanTree(io: std.Io, dir: std.Io.Dir) struct { size: u64, mtime_ns: i96 } {
    var total_size: u64 = 0;
    var max_mtime: i96 = 0;

    var iter = dir.iterate();
    while (iter.next(io) catch null) |entry| {
        if (entry.kind == .directory) {
            var sub = dir.openDir(io, entry.name, .{ .iterate = true }) catch continue;
            defer sub.close(io);
            const sub_info = scanTree(io, sub);
            total_size +|= sub_info.size;
            if (sub_info.mtime_ns > max_mtime) max_mtime = sub_info.mtime_ns;
        } else if (entry.kind == .file) {
            const st = dir.statFile(io, entry.name, .{}) catch continue;
            total_size +|= st.size;
            if (st.mtime.nanoseconds > max_mtime) max_mtime = st.mtime.nanoseconds;
        }
    }
    return .{ .size = total_size, .mtime_ns = max_mtime };
}

fn cleanDir(io: std.Io, path: []const u8) void {
    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return;
    defer dir.close(io);

    var iter = dir.iterate();
    while (iter.next(io) catch null) |entry| {
        if (entry.kind == .directory) {
            dir.deleteTree(io, entry.name) catch {};
        } else {
            dir.deleteFile(io, entry.name) catch {};
        }
    }
}

fn getSelfCacheEntryName(io: std.Io, dir_path: []const u8, out_buf: *[std.Io.Dir.max_path_bytes]u8) ?[]const u8 {
    const exe_len = std.process.executablePath(io, out_buf) catch return null;
    const exe_path = out_buf[0..exe_len];

    var normalized_dir_buf: [256]u8 = undefined;
    if (dir_path.len >= normalized_dir_buf.len) return null;
    for (dir_path, 0..) |ch, i| {
        normalized_dir_buf[i] = if (ch == '\\') '/' else ch;
    }
    const norm_dir = std.mem.trimEnd(u8, normalized_dir_buf[0..dir_path.len], "/");

    var norm_exe_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    for (exe_path, 0..) |ch, i| {
        norm_exe_buf[i] = if (ch == '\\') '/' else ch;
    }
    const norm_exe = norm_exe_buf[0..exe_len];

    const idx = std.mem.indexOf(u8, norm_exe, norm_dir) orelse return null;
    const after = norm_exe[idx + norm_dir.len ..];
    const trimmed = std.mem.trimStart(u8, after, "/");
    const slash = std.mem.indexOfScalar(u8, trimmed, '/') orelse return trimmed;
    return out_buf[idx + norm_dir.len + 1 .. idx + norm_dir.len + 1 + slash];
}

fn pruneDir(io: std.Io, alloc: std.mem.Allocator, path: []const u8, max_bytes: u64, min_age_secs: u64) !void {
    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return;
    defer dir.close(io);

    var self_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const self_entry = getSelfCacheEntryName(io, path, &self_buf);

    var entries: std.ArrayList(EntryInfo) = .empty;
    defer entries.deinit(alloc);

    var total_bytes: u64 = 0;
    var iter = dir.iterate();
    while (iter.next(io) catch null) |entry| {
        if (self_entry) |se| {
            if (std.mem.eql(u8, entry.name, se)) continue;
        }
        const dup_name = try alloc.dupe(u8, entry.name);
        if (entry.kind == .directory) {
            var sub = dir.openDir(io, entry.name, .{ .iterate = true }) catch continue;
            defer sub.close(io);
            const info = scanTree(io, sub);
            total_bytes +|= info.size;
            try entries.append(alloc, .{ .name = dup_name, .size = info.size, .mtime_ns = info.mtime_ns });
        } else if (entry.kind == .file) {
            const st = dir.statFile(io, entry.name, .{}) catch continue;
            total_bytes +|= st.size;
            try entries.append(alloc, .{ .name = dup_name, .size = st.size, .mtime_ns = st.mtime.nanoseconds });
        }
    }

    if (total_bytes <= max_bytes) return;

    std.mem.sort(EntryInfo, entries.items, {}, struct {
        fn lessThan(_: void, a: EntryInfo, b: EntryInfo) bool {
            return a.mtime_ns < b.mtime_ns;
        }
    }.lessThan);

    const now_ns: i96 = std.Io.Clock.real.now(io).nanoseconds;
    const min_age_ns: i96 = @as(i96, min_age_secs) * 1_000_000_000;
    const target_bytes: u64 = (max_bytes * 3) / 4;

    var pruned_any = false;
    // Pass 1: prune entries >= 1 MiB first to reclaim bulk cache space quickly
    for (entries.items) |*item| {
        if (total_bytes <= target_bytes) break;
        if (item.deleted or item.size < 1024 * 1024) continue;
        if (min_age_ns > 0 and item.mtime_ns + min_age_ns > now_ns) continue;
        dir.deleteTree(io, item.name) catch dir.deleteFile(io, item.name) catch continue;
        item.deleted = true;
        pruned_any = true;
        total_bytes -|= item.size;
    }

    // Pass 2: remove remaining older entries regardless of size if still above target
    if (total_bytes > target_bytes) {
        for (entries.items) |*item| {
            if (total_bytes <= target_bytes) break;
            if (item.deleted) continue;
            if (min_age_ns > 0 and item.mtime_ns + min_age_ns > now_ns) continue;
            dir.deleteTree(io, item.name) catch dir.deleteFile(io, item.name) catch continue;
            item.deleted = true;
            pruned_any = true;
            total_bytes -|= item.size;
        }
    }

    // Invalidate sibling manifest hashes so Zig does not reference pruned o/<hash> artifacts.
    if (pruned_any and (std.mem.endsWith(u8, path, "/o") or std.mem.endsWith(u8, path, "\\o"))) {
        cleanDir(io, ".zig-cache/h");
    }
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const args = try init.minimal.args.toSlice(alloc);
    if (args.len < 3) return;

    const cmd = args[1];
    if (std.mem.eql(u8, cmd, "clean")) {
        for (args[2..]) |dir_path| {
            cleanDir(init.io, dir_path);
        }
    } else if (std.mem.eql(u8, cmd, "prune")) {
        if (args.len < 5) return;
        const max_mb = std.fmt.parseInt(u64, args[2], 10) catch 3072;
        const min_age_secs = std.fmt.parseInt(u64, args[3], 10) catch 120;
        for (args[4..]) |dir_path| {
            try pruneDir(init.io, alloc, dir_path, max_mb * 1024 * 1024, min_age_secs);
        }
    }
}
