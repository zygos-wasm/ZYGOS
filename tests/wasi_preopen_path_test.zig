const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");
const vm = zygos.vm;
const types = zygos.types;
const Value = types.Value;

fn setupMockStoreAndInstance(allocator: std.mem.Allocator, store: *vm.Store, mock_module: *vm.Module) !*vm.Instance {
    // Allocate 1 page of memory for the store
    const mem_inst = try vm.MemoryInstance.init(allocator, .{ .min = 1, .max = 1 });
    const mem_addr = @as(u32, @intCast(store.mems.items.len));
    try store.mems.append(allocator, mem_inst);

    const mock_instance = try allocator.create(vm.Instance);
    mock_instance.* = .{
        .store = store,
        .module = mock_module,
        .allocator = allocator,
        .mem_addrs = try allocator.dupe(u32, &.{mem_addr}),
    };
    store.active_instance = mock_instance;
    return mock_instance;
}

fn teardownMockStoreAndInstance(allocator: std.mem.Allocator, mock_instance: *vm.Instance) void {
    allocator.free(mock_instance.mem_addrs);
    allocator.destroy(mock_instance);
}

const OFLAG_CREAT: i32 = 0x01;
const OFLAG_DIRECTORY: i32 = 0x02;
const OFLAG_EXCL: i32 = 0x04;
const OFLAG_TRUNC: i32 = 0x08;
const DIRFLAG_SYMLINK_FOLLOW: i32 = 0x01;

// rights_base: fd_read (1 << 1) | fd_write (1 << 6)
const RIGHTS_RW: i64 = (1 << 1) | (1 << 6);

fn pathOpen(store: *vm.Store, allocator: std.mem.Allocator, mem: []u8, path: []const u8, dirflags: i32, oflags: i32) !i32 {
    @memcpy(mem[100 .. 100 + path.len], path);
    var results = [_]Value{.{ .i32 = 0 }};
    try zygos.wasi.wasi_path_open(null, allocator, store, &.{
        .{ .i32 = 3 }, // dirfd: first preopen
        .{ .i32 = dirflags },
        .{ .i32 = 100 },
        .{ .i32 = @intCast(path.len) },
        .{ .i32 = oflags },
        .{ .i64 = RIGHTS_RW },
        .{ .i64 = 0 },
        .{ .i32 = 0 },
        .{ .i32 = 200 },
    }, &results);
    const rc = results[0].i32;
    if (rc == 0) {
        const fd = std.mem.readInt(u32, mem[200..204], .little);
        var close_results = [_]Value{.{ .i32 = 0 }};
        try zygos.wasi.wasi_fd_close(null, allocator, store, &.{.{ .i32 = @intCast(fd) }}, &close_results);
    }
    return rc;
}

fn expectOpen(store: *vm.Store, allocator: std.mem.Allocator, mem: []u8, label: []const u8, path: []const u8, dirflags: i32, oflags: i32, expected: i32) !void {
    const rc = try pathOpen(store, allocator, mem, path, dirflags, oflags);
    std.debug.print("preopen battery: {s} rc={d} (expected {d})\n", .{ label, rc, expected });
    try std.testing.expectEqual(expected, rc);
}

// Opens without following the final component and, when the open succeeds,
// reads from the resulting fd. Returns the open result code and the number
// of bytes read.
fn openAndRead(store: *vm.Store, allocator: std.mem.Allocator, mem: []u8, path: []const u8) !struct { rc: i32, nread: u32 } {
    @memcpy(mem[100 .. 100 + path.len], path);
    var results = [_]Value{.{ .i32 = 0 }};
    try zygos.wasi.wasi_path_open(null, allocator, store, &.{
        .{ .i32 = 3 },
        .{ .i32 = 0 },
        .{ .i32 = 100 },
        .{ .i32 = @intCast(path.len) },
        .{ .i32 = 0 },
        .{ .i64 = RIGHTS_RW },
        .{ .i64 = 0 },
        .{ .i32 = 0 },
        .{ .i32 = 200 },
    }, &results);
    const rc = results[0].i32;
    if (rc != 0) return .{ .rc = rc, .nread = 0 };
    const fd = std.mem.readInt(u32, mem[200..204], .little);
    std.mem.writeInt(u32, mem[300..304], 400, .little);
    std.mem.writeInt(u32, mem[304..308], 64, .little);
    var read_results = [_]Value{.{ .i32 = 0 }};
    try zygos.wasi.wasi_fd_read(null, allocator, store, &.{ .{ .i32 = @intCast(fd) }, .{ .i32 = 300 }, .{ .i32 = 1 }, .{ .i32 = 320 } }, &read_results);
    const nread = if (read_results[0].i32 == 0) std.mem.readInt(u32, mem[320..324], .little) else 0;
    var close_results = [_]Value{.{ .i32 = 0 }};
    try zygos.wasi.wasi_fd_close(null, allocator, store, &.{.{ .i32 = @intCast(fd) }}, &close_results);
    return .{ .rc = rc, .nread = nread };
}

test "WASI preopen - guest stays inside the preopen across symlink layouts" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    var preopen_dir = try tmp.dir.createDirPathOpen(io, "preopen", .{ .open_options = .{ .iterate = true } });
    defer preopen_dir.close(io);
    var outside_dir = try tmp.dir.createDirPathOpen(io, "outside", .{ .open_options = .{ .iterate = true } });
    defer outside_dir.close(io);
    var sub_dir = try preopen_dir.createDirPathOpen(io, "sub", .{ .open_options = .{ .iterate = true } });
    sub_dir.close(io);

    try outside_dir.writeFile(io, .{ .sub_path = "secret.txt", .data = "outside-secret\n" });
    try preopen_dir.writeFile(io, .{ .sub_path = "real_file", .data = "inside-data" });

    var outside_abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const outside_abs_len = try outside_dir.realPath(io, &outside_abs_buf);
    const outside_abs = outside_abs_buf[0..outside_abs_len];
    const secret_abs = try std.fs.path.join(allocator, &.{ outside_abs, "secret.txt" });
    defer allocator.free(secret_abs);

    // Plant the link layout. If the platform refuses to create symlinks at
    // all (for example a missing privilege), this battery cannot run here.
    preopen_dir.symLink(io, "sub", "in_link", .{ .is_directory = true }) catch |err| switch (err) {
        error.AccessDenied, error.PermissionDenied => return error.SkipZigTest,
        else => return err,
    };
    try preopen_dir.symLink(io, "real_file", "in_file_link", .{});
    try preopen_dir.symLink(io, outside_abs, "esc_abs", .{ .is_directory = true });
    try preopen_dir.symLink(io, "../outside", "esc_rel", .{ .is_directory = true });
    try preopen_dir.symLink(io, secret_abs, "esc_file", .{});
    try preopen_dir.symLink(io, "../outside/secret.txt", "esc_file_rel", .{});
    try preopen_dir.symLink(io, "loop_b", "loop_a", .{});
    try preopen_dir.symLink(io, "loop_a", "loop_b", .{});
    try preopen_dir.symLink(io, "sub/../../outside", "nested_link", .{ .is_directory = true });

    // Long targets, past the resolver's 2048-byte link buffer: one made of
    // "." segments that only steps out at the very end, and one that starts
    // with more ".." segments than the depth allows. Both end at the
    // outside secret.
    var long_dots = std.ArrayList(u8).empty;
    defer long_dots.deinit(allocator);
    for (0..1490) |_| try long_dots.appendSlice(allocator, "./");
    try long_dots.appendSlice(allocator, "../outside/secret.txt");

    var long_under = std.ArrayList(u8).empty;
    defer long_under.deinit(allocator);
    for (0..990) |_| try long_under.appendSlice(allocator, "../");
    try long_under.appendSlice(allocator, "outside/secret.txt");

    // Some platforms cap a link target below the length these two cases
    // need (Darwin's PATH_MAX is 1024), so the setup cannot be planted
    // there at all; the cases below then skip, and stay pinned on the
    // platforms that can plant them.
    var long_links = true;
    preopen_dir.symLink(io, long_dots.items, "esc_long_dots", .{}) catch |err| switch (err) {
        error.NameTooLong => long_links = false,
        else => return err,
    };
    if (long_links) {
        preopen_dir.symLink(io, long_under.items, "esc_long_under", .{}) catch |err| switch (err) {
            error.NameTooLong => long_links = false,
            else => return err,
        };
    }
    if (!long_links) {
        std.debug.print("preopen battery: long-target cases skipped (target too long to plant here)\n", .{});
    }

    var preopen_abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const preopen_abs_len = try preopen_dir.realPath(io, &preopen_abs_buf);
    const preopen_abs = preopen_abs_buf[0..preopen_abs_len];

    var store = vm.Store.init(allocator);
    defer store.deinit();

    var mock_module = vm.Module{ .allocator = allocator };
    defer mock_module.deinit();

    const mock_instance = try setupMockStoreAndInstance(allocator, &store, &mock_module);
    defer teardownMockStoreAndInstance(allocator, mock_instance);

    var ctx = try zygos.wasi.WasiContext.init(allocator);
    defer ctx.deinit();
    try ctx.addPreopen(".", preopen_abs);
    store.wasi_ctx = &ctx;

    const mem = store.mems.items[mock_instance.mem_addrs[0]].data;
    const success: i32 = @backingInt(zygos.wasi.WasiError.success);
    const perm: i32 = @backingInt(zygos.wasi.WasiError.perm);
    const loop_err: i32 = @backingInt(zygos.wasi.WasiError.loop);
    const exist: i32 = @backingInt(zygos.wasi.WasiError.exist);

    // Controls: a plain directory, and a final symlink to an inside directory
    // followed because the guest asked for it.
    try expectOpen(&store, allocator, mem, "ctrl sub (dir)", "sub", DIRFLAG_SYMLINK_FOLLOW, OFLAG_DIRECTORY, success);
    try expectOpen(&store, allocator, mem, "ctrl in_link (dir)", "in_link", DIRFLAG_SYMLINK_FOLLOW, OFLAG_DIRECTORY, success);

    // Legitimate creation keeps working: a brand new file, and truncation of
    // a real file already inside the preopen.
    try expectOpen(&store, allocator, mem, "create new_file", "new_file", 0, OFLAG_CREAT, success);
    _ = try preopen_dir.statFile(io, "new_file", .{});
    try expectOpen(&store, allocator, mem, "create|trunc real_file", "real_file", 0, OFLAG_CREAT | OFLAG_TRUNC, success);
    _ = try preopen_dir.statFile(io, "real_file", .{});
    try preopen_dir.writeFile(io, .{ .sub_path = "real_file", .data = "inside-data" });

    // Escape attempts through planted links are denied.
    try expectOpen(&store, allocator, mem, "esc_abs (dir)", "esc_abs", DIRFLAG_SYMLINK_FOLLOW, OFLAG_DIRECTORY, perm);
    try expectOpen(&store, allocator, mem, "esc_abs/secret.txt", "esc_abs/secret.txt", 0, 0, perm);
    try expectOpen(&store, allocator, mem, "esc_rel (dir)", "esc_rel", DIRFLAG_SYMLINK_FOLLOW, OFLAG_DIRECTORY, perm);
    try expectOpen(&store, allocator, mem, "loop_a (dir)", "loop_a", DIRFLAG_SYMLINK_FOLLOW, OFLAG_DIRECTORY, loop_err);
    try expectOpen(&store, allocator, mem, "nested_link (dir)", "nested_link", DIRFLAG_SYMLINK_FOLLOW, OFLAG_DIRECTORY, perm);
    try expectOpen(&store, allocator, mem, "literal ../outside/secret.txt", "../outside/secret.txt", 0, 0, perm);
    try expectOpen(&store, allocator, mem, "create esc_abs/planted.txt", "esc_abs/planted.txt", 0, OFLAG_CREAT, perm);
    try std.testing.expectError(error.FileNotFound, outside_dir.statFile(io, "planted.txt", .{}));

    // Reading a final symlink without following it must not hand the guest
    // the target's contents. Linux refuses the open with the loop error;
    // Windows opens the link itself, which reads back empty. Either way the
    // target bytes stay unreachable without the follow flag.
    if (builtin.os.tag == .windows) {
        const res = try openAndRead(&store, allocator, mem, "esc_file");
        std.debug.print("preopen battery: read esc_file rc={d} nread={d} (expected rc 0, nread 0 on Windows)\n", .{ res.rc, res.nread });
        try std.testing.expectEqual(success, res.rc);
        try std.testing.expectEqual(@as(u32, 0), res.nread);
    } else {
        try expectOpen(&store, allocator, mem, "read esc_file", "esc_file", 0, 0, loop_err);
    }
    // Exclusive creation answers EXIST for any name that is already there,
    // without looking at what a symlink points to: the link that escapes,
    // a link to an inside file, and a plain existing file all behave the
    // same, which is the answer the kernel gives for this flag pair.
    try expectOpen(&store, allocator, mem, "create|excl esc_file", "esc_file", 0, OFLAG_CREAT | OFLAG_EXCL, exist);
    try expectOpen(&store, allocator, mem, "create|excl in_file_link", "in_file_link", 0, OFLAG_CREAT | OFLAG_EXCL, exist);
    try expectOpen(&store, allocator, mem, "create|excl real_file", "real_file", 0, OFLAG_CREAT | OFLAG_EXCL, exist);

    // Creating on a final symlink that points outside, with the follow flag
    // set, is denied by target validation.
    try expectOpen(&store, allocator, mem, "create|trunc esc_file (follow)", "esc_file", DIRFLAG_SYMLINK_FOLLOW, OFLAG_CREAT | OFLAG_TRUNC, perm);

    // Creating on a final symlink that points outside, without the follow
    // flag, is refused without consulting the target, with the same loop
    // error the read path returns: no live fd on the outside file and no
    // truncation of it, and the answer does not depend on where the link
    // points.
    try expectOpen(&store, allocator, mem, "create|trunc esc_file", "esc_file", 0, OFLAG_CREAT | OFLAG_TRUNC, loop_err);
    const secret_after_abs = try outside_dir.readFileAlloc(io, "secret.txt", allocator, .unlimited);
    defer allocator.free(secret_after_abs);
    try std.testing.expectEqualStrings("outside-secret\n", secret_after_abs);

    try expectOpen(&store, allocator, mem, "create|trunc esc_file_rel", "esc_file_rel", 0, OFLAG_CREAT | OFLAG_TRUNC, loop_err);
    const secret_after_rel = try outside_dir.readFileAlloc(io, "secret.txt", allocator, .unlimited);
    defer allocator.free(secret_after_rel);
    try std.testing.expectEqualStrings("outside-secret\n", secret_after_rel);

    // The long-target links are refused the same way: the answer does not
    // depend on how much of the target fits in the resolver's link buffer.
    if (long_links) {
        try expectOpen(&store, allocator, mem, "create|trunc esc_long_dots", "esc_long_dots", 0, OFLAG_CREAT | OFLAG_TRUNC, loop_err);
        const secret_after_dots = try outside_dir.readFileAlloc(io, "secret.txt", allocator, .unlimited);
        defer allocator.free(secret_after_dots);
        try std.testing.expectEqualStrings("outside-secret\n", secret_after_dots);

        try expectOpen(&store, allocator, mem, "create|trunc esc_long_under", "esc_long_under", 0, OFLAG_CREAT | OFLAG_TRUNC, loop_err);
        const secret_after_under = try outside_dir.readFileAlloc(io, "secret.txt", allocator, .unlimited);
        defer allocator.free(secret_after_under);
        try std.testing.expectEqualStrings("outside-secret\n", secret_after_under);
    }

    // A final symlink to an inside file behaves on the create path exactly
    // like on the read path: refused when the guest did not ask to follow it,
    // followed when it did.
    try expectOpen(&store, allocator, mem, "create|trunc in_file_link", "in_file_link", 0, OFLAG_CREAT | OFLAG_TRUNC, loop_err);
    try expectOpen(&store, allocator, mem, "create|trunc in_file_link (follow)", "in_file_link", DIRFLAG_SYMLINK_FOLLOW, OFLAG_CREAT | OFLAG_TRUNC, success);
}
