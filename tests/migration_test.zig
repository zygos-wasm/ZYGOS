const std = @import("std");
const zygos = @import("zygos");
const vm = zygos.vm;
const wasi = zygos.wasi;
const types = zygos.types;
const errors = zygos.errors;

fn writeVarUint(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), val: u32) !void {
    var value = val;
    while (true) {
        var byte = @as(u8, @intCast(value & 0x7F));
        value >>= 7;
        if (value != 0) {
            byte |= 0x80;
        }
        try buf.append(allocator, byte);
        if (value == 0) break;
    }
}

fn writeVarInt(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), val: i64) !void {
    var value = val;
    var more = true;
    while (more) {
        var byte = @as(u8, @intCast(@as(u64, @bitCast(value)) & 0x7F));
        value >>= 7;
        if ((value == 0 and (byte & 0x40) == 0) or (value == -1 and (byte & 0x40) != 0)) {
            more = false;
        } else {
            byte |= 0x80;
        }
        try buf.append(allocator, byte);
    }
}

test "ZYGOS - Deterministic Time and Logical Clocks" {
    const allocator = std.testing.allocator;
    var store = vm.Store.init(allocator);
    defer store.deinit();

    // WASI context with deterministic time enabled
    var wasi_ctx = try wasi.WasiContext.initAdvanced(allocator, true, null, null, null, null);
    defer wasi_ctx.deinit();
    store.wasi_ctx = &wasi_ctx;

    // Create instance
    var params = [_]types.ValType{ .i32, .i64, .i32 };
    var results = [_]types.ValType{.i32};
    const ft = types.FuncType{ .params = &params, .results = &results };
    const func_addr = try vm.createHostFunction(allocator, &store, ft, wasi.wasi_clock_time_get, null);

    // Minimal WASM module to allocate linear memory in VM
    // NOTE: MemoryInstance is copied by value into store.mems.
    // store.deinit() calls m.deinit() on each entry, which frees shared_state.
    // Do NOT call memory_inst.deinit() here — that would double-free shared_state.
    const memory_inst = try vm.MemoryInstance.init(allocator, .{ .min = 1, .max = 2 });
    try store.mems.append(allocator, memory_inst);

    const mock_instance = try allocator.create(vm.Instance);
    defer {
        allocator.free(mock_instance.mem_addrs);
        allocator.destroy(mock_instance);
    }
    const mem_addr = @as(u32, @intCast(store.mems.items.len - 1));
    mock_instance.* = .{
        .allocator = allocator,
        .store = &store,
        .module = undefined,
        .mem_addrs = try allocator.dupe(u32, &[_]u32{mem_addr}),
    };
    store.active_instance = mock_instance;

    // Configure arguments for wasi_clock_time_get(clock_id = 0, precision = 0, time_ptr = 10)
    const args = [_]types.Value{ .{ .i32 = 0 }, .{ .i64 = 0 }, .{ .i32 = 10 } };
    var res_vals = [_]types.Value{.{ .i32 = 0 }};

    // Call 1
    const host_func = store.funcs.items[func_addr].host;
    try host_func.func(host_func.userdata, allocator, &store, &args, &res_vals);
    try std.testing.expectEqual(@backingInt(wasi.WasiError.success), res_vals[0].i32);

    const mem_data = store.mems.items[mem_addr].data;
    const time1 = std.mem.readInt(u64, mem_data[10..18][0..8], .little);
    try std.testing.expectEqual(@as(u64, 1000), time1); // initial clock_tick_increment

    // Call 2 (must increment deterministically)
    try host_func.func(host_func.userdata, allocator, &store, &args, &res_vals);
    const time2 = std.mem.readInt(u64, mem_data[10..18][0..8], .little);
    try std.testing.expectEqual(@as(u64, 2000), time2);
}

test "ZYGOS - Deterministic Entropy and PRNG Isolation" {
    const allocator = std.testing.allocator;
    var store = vm.Store.init(allocator);
    defer store.deinit();

    // WASI context with deterministic PRNG seed
    var wasi_ctx = try wasi.WasiContext.initAdvanced(allocator, false, 42, null, null, null);
    defer wasi_ctx.deinit();
    store.wasi_ctx = &wasi_ctx;

    var params = [_]types.ValType{ .i32, .i32 };
    var results = [_]types.ValType{.i32};
    const ft = types.FuncType{ .params = &params, .results = &results };
    const func_addr = try vm.createHostFunction(allocator, &store, ft, wasi.wasi_random_get, null);

    const memory_inst = try vm.MemoryInstance.init(allocator, .{ .min = 1, .max = 2 });
    try store.mems.append(allocator, memory_inst);

    const mock_instance = try allocator.create(vm.Instance);
    defer {
        allocator.free(mock_instance.mem_addrs);
        allocator.destroy(mock_instance);
    }
    const mem_addr = @as(u32, @intCast(store.mems.items.len - 1));
    mock_instance.* = .{
        .allocator = allocator,
        .store = &store,
        .module = undefined,
        .mem_addrs = try allocator.dupe(u32, &[_]u32{mem_addr}),
    };
    store.active_instance = mock_instance;

    // random_get(buf_ptr = 100, buf_len = 16)
    const args = [_]types.Value{ .{ .i32 = 100 }, .{ .i32 = 16 } };
    var res_vals = [_]types.Value{.{ .i32 = 0 }};

    const host_func = store.funcs.items[func_addr].host;
    try host_func.func(host_func.userdata, allocator, &store, &args, &res_vals);
    try std.testing.expectEqual(@backingInt(wasi.WasiError.success), res_vals[0].i32);

    const mem_data = store.mems.items[mem_addr].data;
    var rand_bytes1: [16]u8 = undefined;
    @memcpy(&rand_bytes1, mem_data[100..116]);

    // Reset context with identical seed
    wasi_ctx.prng = std.Random.DefaultPrng.init(42);
    wasi_ctx.thread_prngs.clearRetainingCapacity();
    try host_func.func(host_func.userdata, allocator, &store, &args, &res_vals);

    var rand_bytes2: [16]u8 = undefined;
    @memcpy(&rand_bytes2, mem_data[100..116]);

    // Must be strictly identical
    try std.testing.expectEqualSlices(u8, &rand_bytes1, &rand_bytes2);
}

test "ZYGOS - File Write Size Quota" {
    const allocator = std.testing.allocator;
    var store = vm.Store.init(allocator);
    defer store.deinit();

    // Context with 10-byte file write limit
    var wasi_ctx = try wasi.WasiContext.initAdvanced(allocator, false, null, 10, null, null);
    defer wasi_ctx.deinit();
    store.wasi_ctx = &wasi_ctx;

    var params = [_]types.ValType{ .i32, .i32, .i32, .i32 };
    var results = [_]types.ValType{.i32};
    const ft = types.FuncType{ .params = &params, .results = &results };
    const func_addr = try vm.createHostFunction(allocator, &store, ft, wasi.wasi_fd_write, null);

    const memory_inst = try vm.MemoryInstance.init(allocator, .{ .min = 1, .max = 2 });
    try store.mems.append(allocator, memory_inst);

    const mock_instance = try allocator.create(vm.Instance);
    defer {
        allocator.free(mock_instance.mem_addrs);
        allocator.destroy(mock_instance);
    }
    const mem_addr = @as(u32, @intCast(store.mems.items.len - 1));
    mock_instance.* = .{
        .allocator = allocator,
        .store = &store,
        .module = undefined,
        .mem_addrs = try allocator.dupe(u32, &[_]u32{mem_addr}),
    };
    store.active_instance = mock_instance;

    const mem_data = store.mems.items[mem_addr].data;

    // Configure iovs
    // iov[0].ptr = 20, iov[0].len = 8
    std.mem.writeInt(u32, mem_data[0..4][0..4], 20, .little);
    std.mem.writeInt(u32, mem_data[4..8][0..4], 8, .little);
    // Fill buffer with 8 bytes
    @memset(mem_data[20..28], 'X');

    // wasi_fd_write(fd = 1 (stdout), iovs_ptr = 0, iovs_len = 1, nwritten_ptr = 50)
    const args1 = [_]types.Value{ .{ .i32 = 1 }, .{ .i32 = 0 }, .{ .i32 = 1 }, .{ .i32 = 50 } };
    var res_vals = [_]types.Value{.{ .i32 = 0 }};

    const host_func = store.funcs.items[func_addr].host;
    try host_func.func(host_func.userdata, allocator, &store, &args1, &res_vals);
    try std.testing.expectEqual(@backingInt(wasi.WasiError.success), res_vals[0].i32);
    try std.testing.expectEqual(@as(u64, 8), wasi_ctx.total_written_bytes);

    // Next write with 8 more bytes exceeds 10-byte quota
    try host_func.func(host_func.userdata, allocator, &store, &args1, &res_vals);
    try std.testing.expect(res_vals[0].i32 == @backingInt(wasi.WasiError.nospc) or res_vals[0].i32 == @backingInt(wasi.WasiError.fbig));
}

// Stateful host function signaling VM suspension once, then completing on replay
const AsyncYieldState = struct {
    yielded: bool = false,
};

fn mockAsyncYield(
    userdata: ?*anyopaque,
    allocator: std.mem.Allocator,
    store: *vm.Store,
    args: []const types.Value,
    results: []types.Value,
) errors.WasmError!void {
    _ = allocator;
    _ = args;
    _ = store;
    if (userdata) |ud| {
        const state: *AsyncYieldState = @ptrCast(@alignCast(ud));
        if (!state.yielded) {
            state.yielded = true;
            return error.Suspended;
        }
        results[0] = .{ .i32 = 10 };
        return;
    }
    return error.Suspended;
}

test "ZYGOS - Async Execution Suspend and Resume" {
    const allocator = std.testing.allocator;
    var store = vm.Store.init(allocator);
    defer store.deinit();

    // Register asynchronous host function
    var yield_state = AsyncYieldState{};
    var p0 = [_]types.ValType{};
    var r1 = [_]types.ValType{.i32};
    const ft = types.FuncType{ .params = &p0, .results = &r1 };
    const func_addr = try vm.createHostFunction(allocator, &store, ft, mockAsyncYield, &yield_state);
    try std.testing.expect(func_addr >= 0);

    // i32.add
    // end
    var code_bytes = std.ArrayList(u8).empty;
    defer code_bytes.deinit(allocator);

    // 0x10 = call, func_addr in LEB128
    try code_bytes.append(allocator, 0x10);
    try writeVarUint(allocator, &code_bytes, func_addr);
    // 0x41 = i32.const 42
    try code_bytes.append(allocator, 0x41);
    try writeVarInt(allocator, &code_bytes, @as(i32, 42));
    // 0x6a = i32.add
    try code_bytes.append(allocator, 0x6a);
    // 0x0b = end
    try code_bytes.append(allocator, 0x0b);

    const func_addrs = try allocator.alloc(u32, func_addr + 1);
    @memset(func_addrs, 0);
    func_addrs[func_addr] = func_addr;
    const mock_instance = try allocator.create(vm.Instance);
    mock_instance.* = .{
        .allocator = allocator,
        .store = &store,
        .module = undefined,
        .func_addrs = func_addrs,
    };
    defer mock_instance.deinit();

    const jump_table = try vm.buildJumpTable(allocator, code_bytes.items, ft);
    const cloned_ft = try vm.cloneFuncType(allocator, ft);
    const func_inst = vm.FunctionInstance{
        .wasm = .{
            .type = cloned_ft,
            .module_instance = mock_instance,
            .code = .{
                .locals = &.{},
                .code = code_bytes.items,
            },
            .jump_table = jump_table,
        },
    };
    const wasm_func_addr = @as(u32, @intCast(store.funcs.items.len));
    try store.funcs.append(allocator, func_inst);

    // Initial invocation (must suspend at call and return error.Suspended)
    const run_res = vm.invoke(allocator, &store, wasm_func_addr, &.{});
    try std.testing.expectError(error.Suspended, run_res);
    try std.testing.expect(store.suspended_interpreter != null);
    try std.testing.expect(yield_state.yielded);

    // Resume execution: call replays against completed async host state (returns 10)
    const results_res = try vm.resumeExecution(&store);
    try std.testing.expectEqual(@as(usize, 1), results_res.len);
    try std.testing.expectEqual(@as(i32, 52), results_res[0].i32); // 10 + 42 = 52 [OK]
    allocator.free(results_res);
}

test "ZYGOS - Store Heap Limit (DoS Defense)" {
    const allocator = std.testing.allocator;

    // Initialize Store limited to 10KB host heap
    var store = try vm.Store.initLimited(allocator, 10240);
    defer store.deinit();

    // Attempting to allocate 1 page (64KB) linear memory must fail with OutOfMemory
    const mem_res = vm.MemoryInstance.init(store.allocator, .{ .min = 1, .max = 1 });
    try std.testing.expectError(error.OutOfMemory, mem_res);
}

test "ZYGOS - Socket Sandboxing and IP/Port Filtering" {
    const allocator = std.testing.allocator;
    var store = vm.Store.init(allocator);
    defer store.deinit();

    // Configure allowed IP ("127.0.0.1") and allowed Port (8080), connection limit = 4 (to allow adding these 3 sockets)
    var allowed_ips = [_][]const u8{"127.0.0.1"};
    var allowed_ports = [_]u16{8080};
    var wasi_ctx = try wasi.WasiContext.initAdvanced(allocator, false, null, null, null, 4);
    defer wasi_ctx.deinit();
    wasi_ctx.allowed_ips = &allowed_ips;
    wasi_ctx.allowed_ports = &allowed_ports;
    store.wasi_ctx = &wasi_ctx;

    var params = [_]types.ValType{ .i32, .i32, .i32, .i32, .i32, .i32 };
    var results = [_]types.ValType{.i32};
    const ft = types.FuncType{ .params = &params, .results = &results };
    const func_addr = try vm.createHostFunction(allocator, &store, ft, wasi.wasi_sock_recv, null);

    const memory_inst = try vm.MemoryInstance.init(allocator, .{ .min = 1, .max = 2 });
    try store.mems.append(allocator, memory_inst);

    const mock_instance = try allocator.create(vm.Instance);
    defer {
        allocator.free(mock_instance.mem_addrs);
        allocator.destroy(mock_instance);
    }
    const mem_addr = @as(u32, @intCast(store.mems.items.len - 1));
    mock_instance.* = .{
        .allocator = allocator,
        .store = &store,
        .module = undefined,
        .mem_addrs = try allocator.dupe(u32, &[_]u32{mem_addr}),
    };
    store.active_instance = mock_instance;

    const builtin = @import("builtin");
    var os_sock_fd: i32 = -1;
    var win_sock_handle: ?std.posix.socket_t = null;
    if (comptime builtin.os.tag == .windows) {
        const ws2 = struct {
            const WSADATA = extern struct { data: [408]u8 };
            extern "ws2_32" fn WSAStartup(ver: u16, data: *WSADATA) callconv(.winapi) i32;
            extern "ws2_32" fn socket(af: i32, sock_type: i32, proto: i32) callconv(.winapi) std.posix.socket_t;
            extern "ws2_32" fn closesocket(s: std.posix.socket_t) callconv(.winapi) i32;
        };
        var wsa: ws2.WSADATA = undefined;
        _ = ws2.WSAStartup(0x0202, &wsa);
        const s = ws2.socket(2, 2, 17);
        const invalid = @as(std.posix.socket_t, @ptrFromInt(std.math.maxInt(usize)));
        if (s != invalid) {
            win_sock_handle = s;
            os_sock_fd = @intCast(@intFromPtr(s));
        }
    } else {
        os_sock_fd = std.c.socket(2, 2, 0);
    }
    defer {
        if (comptime builtin.os.tag == .windows) {
            if (win_sock_handle) |s| {
                const ws2 = struct {
                    extern "ws2_32" fn closesocket(s: std.posix.socket_t) callconv(.winapi) i32;
                };
                _ = ws2.closesocket(s);
            }
        } else if (os_sock_fd >= 0) {
            _ = std.c.close(os_sock_fd);
        }
    }
    try std.testing.expect(os_sock_fd >= 0);

    // Add test sockets to WASI context (valid OS handle for the allowed loopback socket)
    const ok_socket_idx = wasi_ctx.sockets.items.len;
    try wasi_ctx.sockets.append(allocator, .{
        .addr = "127.0.0.1",
        .port = 8080,
        .os_handle = os_sock_fd,
    });

    const bad_ip_socket_idx = wasi_ctx.sockets.items.len;
    try wasi_ctx.sockets.append(allocator, .{
        .addr = "192.168.1.1",
        .port = 8080,
    });

    const bad_port_socket_idx = wasi_ctx.sockets.items.len;
    try wasi_ctx.sockets.append(allocator, .{
        .addr = "127.0.0.1",
        .port = 9090,
    });

    const args_ok = [_]types.Value{ .{ .i32 = @intCast(ok_socket_idx) }, .{ .i32 = 0 }, .{ .i32 = 0 }, .{ .i32 = 0 }, .{ .i32 = 0 }, .{ .i32 = 0 } };
    var res_vals = [_]types.Value{.{ .i32 = 0 }};

    const host_func = store.funcs.items[func_addr].host;
    try host_func.func(host_func.userdata, allocator, &store, &args_ok, &res_vals);
    try std.testing.expectEqual(@backingInt(wasi.WasiError.success), res_vals[0].i32);

    // test sock_recv for bad IP socket (should fail with perm error)
    const args_bad_ip = [_]types.Value{ .{ .i32 = @intCast(bad_ip_socket_idx) }, .{ .i32 = 0 }, .{ .i32 = 0 }, .{ .i32 = 0 }, .{ .i32 = 0 }, .{ .i32 = 0 } };
    try host_func.func(host_func.userdata, allocator, &store, &args_bad_ip, &res_vals);
    try std.testing.expectEqual(@backingInt(wasi.WasiError.perm), res_vals[0].i32);

    // test sock_recv for bad port socket (should fail with perm error)
    const args_bad_port = [_]types.Value{ .{ .i32 = @intCast(bad_port_socket_idx) }, .{ .i32 = 0 }, .{ .i32 = 0 }, .{ .i32 = 0 }, .{ .i32 = 0 }, .{ .i32 = 0 } };
    try host_func.func(host_func.userdata, allocator, &store, &args_bad_port, &res_vals);
    try std.testing.expectEqual(@backingInt(wasi.WasiError.perm), res_vals[0].i32);

    // Test maximum connection quota limit
    wasi_ctx.max_connections = 1;
    try host_func.func(host_func.userdata, allocator, &store, &args_ok, &res_vals);
    try std.testing.expectEqual(@backingInt(wasi.WasiError.inval), res_vals[0].i32);
}

test "ZYGOS - FD Quota Limit (max_open_fds)" {
    const allocator = std.testing.allocator;
    var store = vm.Store.init(allocator);
    defer store.deinit();

    var wasi_ctx = try wasi.WasiContext.initAdvanced(allocator, false, null, null, 3, null);
    defer wasi_ctx.deinit();
    store.wasi_ctx = &wasi_ctx;

    try wasi_ctx.fds.append(allocator, wasi.WasiFd{
        .kind = .preopen_dir,
        // guest_path must be allocator-owned so deinit() can safely free it
        .guest_path = try allocator.dupe(u8, ""),
    });

    var params = [_]types.ValType{ .i32, .i32, .i32, .i32, .i32, .i64, .i64, .i32, .i32 };
    var results = [_]types.ValType{.i32};
    const ft = types.FuncType{ .params = &params, .results = &results };
    const func_addr = try vm.createHostFunction(allocator, &store, ft, wasi.wasi_path_open, null);

    const memory_inst = try vm.MemoryInstance.init(allocator, .{ .min = 1, .max = 2 });
    try store.mems.append(allocator, memory_inst);

    const mock_instance = try allocator.create(vm.Instance);
    defer {
        allocator.free(mock_instance.mem_addrs);
        allocator.destroy(mock_instance);
    }
    const mem_addr = @as(u32, @intCast(store.mems.items.len - 1));
    mock_instance.* = .{
        .allocator = allocator,
        .store = &store,
        .module = undefined,
        .mem_addrs = try allocator.dupe(u32, &[_]u32{mem_addr}),
    };
    store.active_instance = mock_instance;

    const mem_data = store.mems.items[mem_addr].data;
    @memcpy(mem_data[100..108], "test.txt");

    const args = [_]types.Value{
        .{ .i32 = 3 },
        .{ .i32 = 0 },
        .{ .i32 = 100 },
        .{ .i32 = 8 },
        .{ .i32 = 0 },
        .{ .i64 = 0 },
        .{ .i64 = 0 },
        .{ .i32 = 0 },
        .{ .i32 = 200 },
    };
    var res_vals = [_]types.Value{.{ .i32 = 0 }};

    const host_func = store.funcs.items[func_addr].host;
    try host_func.func(host_func.userdata, allocator, &store, &args, &res_vals);

    try std.testing.expectEqual(@backingInt(wasi.WasiError.mfile), res_vals[0].i32);
}

test "ZYGOS - resumeExecution Store Epoch validation" {
    const allocator = std.testing.allocator;
    var store = vm.Store.init(allocator);
    defer store.deinit();

    var interpreter = try allocator.create(vm.Interpreter);
    interpreter.* = vm.Interpreter.init(allocator, &store, 0);

    interpreter.is_suspended = true;
    interpreter.suspended_pc = 0;
    interpreter.suspended_code = &[_]u8{ 0x01, 0x0B };
    const jump_table = std.AutoHashMap(usize, usize).init(allocator);
    interpreter.suspended_jump_table = jump_table;

    interpreter.suspended_epoch = 1;
    store.epoch = 2;
    store.suspended_interpreter = interpreter;

    const resume_res = vm.resumeExecution(&store);
    // epoch mismatch → ValidationError (interpreter NOT freed by resumeExecution in this path)
    try std.testing.expectError(error.ValidationError, resume_res);

    // Manual cleanup — resumeExecution returned early without freeing interpreter
    if (interpreter.suspended_jump_table) |*jt| jt.deinit();
    interpreter.suspended_jump_table = null;
    interpreter.deinit();
    allocator.destroy(interpreter);
    store.suspended_interpreter = null;
}

test "ZYGOS - QuotaAllocator concurrency and TOCTOU defense" {
    const allocator = std.testing.allocator;

    var qa = vm.QuotaAllocator.init(allocator, 1000);
    const tracking_alloc = qa.allocator();

    const ThreadContext = struct {
        alloc: std.mem.Allocator,
        backing_alloc: std.mem.Allocator,
        allocated_pointers: std.ArrayList([]u8),
        mutex: std.atomic.Mutex,

        fn run(self: *@This()) void {
            var i: usize = 0;
            while (i < 100) : (i += 1) {
                if (self.alloc.alloc(u8, 50)) |ptr| {
                    while (!self.mutex.tryLock()) {
                        std.Thread.yield() catch {};
                    }
                    self.allocated_pointers.append(self.backing_alloc, ptr) catch {};
                    self.mutex.unlock();
                } else |_| {}
                std.Thread.yield() catch {};
            }
        }
    };

    var ctx = ThreadContext{
        .alloc = tracking_alloc,
        .backing_alloc = allocator,
        .allocated_pointers = std.ArrayList([]u8).empty,
        .mutex = .unlocked,
    };
    defer {
        for (ctx.allocated_pointers.items) |ptr| {
            tracking_alloc.free(ptr);
        }
        ctx.allocated_pointers.deinit(allocator);
    }

    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| {
        t.* = try std.Thread.spawn(.{}, ThreadContext.run, .{&ctx});
    }

    for (threads) |t| {
        t.join();
    }

    const total_allocated = qa.allocated_memory.load(.monotonic);
    try std.testing.expect(total_allocated <= 1000);
}

test "ZYGOS - Event Loop Rate Limiting and Timer Bounds" {
    if (comptime !zygos.has_native_jit) return;
    const allocator = std.testing.allocator;
    var el = zygos.async_net.EventLoop.init(allocator);
    defer el.deinit();

    // 1. Testar limite de eventos pendentes/sockets
    el.setMaxPendingEvents(2);

    const dummy_fd: std.posix.socket_t = if (comptime @import("builtin").os.tag == .windows)
        @ptrFromInt(@as(usize, @bitCast(@as(isize, -1))))
    else
        -1;

    var socket1 = zygos.async_net.AsyncSocket{
        .allocator = allocator,
        .fd = dummy_fd,
        .state = .connected,
        .sock_type = .tcp,
        .read_buf = &.{},
        .write_buf = &.{},
    };
    var socket2 = zygos.async_net.AsyncSocket{
        .allocator = allocator,
        .fd = dummy_fd,
        .state = .connected,
        .sock_type = .tcp,
        .read_buf = &.{},
        .write_buf = &.{},
    };
    var socket3 = zygos.async_net.AsyncSocket{
        .allocator = allocator,
        .fd = dummy_fd,
        .state = .connected,
        .sock_type = .tcp,
        .read_buf = &.{},
        .write_buf = &.{},
    };

    try el.register(&socket1);
    try el.register(&socket2);

    const reg_res = el.register(&socket3);
    try std.testing.expectError(error.TooManyPendingEvents, reg_res);

    el.unregister(&socket1);
    el.unregister(&socket2);

    // 2. Testar limite de timers
    el.setMaxTimers(3);
    try el.registerTimer();
    try el.registerTimer();
    try el.registerTimer();

    const timer_res = el.registerTimer();
    try std.testing.expectError(error.TooManyTimers, timer_res);

    el.unregisterTimer();
    el.unregisterTimer();
    el.unregisterTimer();

    // 3. Test rate limiting in poll
    el.setRateLimitEventsPerSec(5);
    el.events_this_second.store(5, .release);
    el.last_second_timestamp.store(@intCast(zygos.telemetry.getNsTimestamp() / 1_000_000_000), .release);

    const poll_res = el.poll(0);
    try std.testing.expectError(error.RateLimitExceeded, poll_res);

    // 4. Test DNS resolver queue quota exhaustion
    const dns = zygos.async_net.AsyncDnsResolver;

    // Simulate full queue by setting counter to 256
    dns.pending_requests_count.store(256, .release);
    defer dns.pending_requests_count.store(0, .release);

    const mock = struct {
        fn cb(a: std.mem.Allocator, ip: ?std.Io.net.IpAddress, err: ?anyerror, ctx: ?*anyopaque) void {
            _ = a;
            _ = ip;
            _ = err;
            _ = ctx;
        }
    };

    // Calling resolveAsync must fail immediately with TooManyPendingDnsRequests
    var mock_cb_calls: usize = 0;
    const dns_res = dns.resolveAsync(allocator, "localhost", 80, mock.cb, &mock_cb_calls);
    try std.testing.expectError(error.TooManyPendingDnsRequests, dns_res);
}

test "ZYGOS - Hot Quota Scaling" {
    const allocator = std.testing.allocator;

    // 1. Validate hot RAM adjustment
    var store = try zygos.Store.initLimited(allocator, 1024 * 1024); // 1MB limit
    defer store.deinit();

    const qa = store.quota_allocator.?;
    const qa_allocator = qa.allocator();

    // Allocate 800KB (must succeed)
    const block1 = try qa_allocator.alloc(u8, 800 * 1024);
    defer qa_allocator.free(block1);

    // Attempting to allocate 300KB more must fail due to 1MB quota
    const block2_res = qa_allocator.alloc(u8, 300 * 1024);
    try std.testing.expectError(error.OutOfMemory, block2_res);

    // Hot-scale limit to 2MB
    store.setDynamicMemoryLimit(2 * 1024 * 1024);

    // Allocating 300KB must now succeed
    const block2 = try qa_allocator.alloc(u8, 300 * 1024);
    defer qa_allocator.free(block2);

    // 2. Validate hot thread adjustment
    try std.testing.expectEqual(@as(i32, 100), store.thread_manager.max_threads.load(.acquire));
    store.setDynamicThreadLimit(5);
    try std.testing.expectEqual(@as(i32, 5), store.thread_manager.max_threads.load(.acquire));

    // 3. Validate hot rate limit adjustment in EventLoop
    var el = zygos.async_net.EventLoop.init(allocator);
    defer el.deinit();

    try std.testing.expectEqual(@as(usize, 10000), el.rate_limit_events_per_sec.load(.acquire));
    el.setRateLimitEventsPerSec(50);
    try std.testing.expectEqual(@as(usize, 50), el.rate_limit_events_per_sec.load(.acquire));
}

test "ZYGOS - Secure TLS Sockets Engine" {
    const allocator = std.testing.allocator;

    var tls_ctx = zygos.async_net.TlsContext.init(allocator);
    defer tls_ctx.deinit();

    try std.testing.expectEqual(false, tls_ctx.active);

    // Invalid cert paths must return false
    const loaded = try tls_ctx.loadClientCerts("", "");
    try std.testing.expectEqual(false, loaded);
}

test "ZYGOS - Stateful Socket Migration Bar" {
    const allocator = std.testing.allocator;
    const migration_key: [32]u8 = @splat(0x55);
    const wrong_key: [32]u8 = @splat(0x66);

    // 1. Create original socket
    var socket = try zygos.async_net.AsyncSocket.init(allocator, .tcp);
    defer socket.deinit();

    socket.state = .connected;
    @memcpy(socket.read_buf[0..13], "Hello Client!");
    @memcpy(socket.write_buf[0..12], "Hello Server");

    // Create associated mock TLS connection
    const tls_conn = try allocator.create(zygos.async_net.TlsConnection);
    tls_conn.* = .{
        .allocator = allocator,
        .host = try allocator.dupe(u8, "zygos-target.corp.internal"),
        .active = true,
        .tls_client = null,
        .stream = null,
        .has_active_secrets = true,
        .secrets = .{
            .master_secret = @splat(0x42),
            .client_write_key = @splat(0x11),
            .server_write_key = @splat(0x22),
            .client_write_iv = @splat(0x33),
            .server_write_iv = @splat(0x44),
            .sequence_number = 1,
        },
    };
    socket.tls_conn = tls_conn;

    // 2. Serialize socket actively with AEAD symmetric encryption
    const migration_blob = try socket.serializeMigration(allocator, migration_key);
    defer allocator.free(migration_blob);

    // 3. Deserializing with incorrect key must fail cryptographically
    const dec_err = zygos.async_net.AsyncSocket.deserializeMigration(allocator, migration_blob, null, wrong_key);
    try std.testing.expectError(error.DecryptionFailed, dec_err);

    // 4. Deserializing truncated/malformed blob must fail safely
    const trunc_err = zygos.async_net.AsyncSocket.deserializeMigration(allocator, migration_blob[0..10], null, migration_key);
    try std.testing.expectError(error.MalformedMigrationData, trunc_err);

    // 5. Restore socket from blob on destination instance
    const restored_socket = try zygos.async_net.AsyncSocket.deserializeMigration(allocator, migration_blob, null, migration_key);
    defer restored_socket.deinit();

    // 6. Validate state preservation without loss
    try std.testing.expectEqual(socket.sock_type, restored_socket.sock_type);
    try std.testing.expectEqual(socket.state, restored_socket.state);

    // Validate buffers
    try std.testing.expectEqualSlices(u8, socket.read_buf, restored_socket.read_buf);
    try std.testing.expectEqualSlices(u8, socket.write_buf, restored_socket.write_buf);

    // Validate TLS state
    try std.testing.expect(restored_socket.tls_conn != null);
    const restored_tls = restored_socket.tls_conn.?;
    try std.testing.expectEqualSlices(u8, "zygos-target.corp.internal", restored_tls.host);
    try std.testing.expect(restored_tls.active);
    try std.testing.expect(restored_tls.has_active_secrets);
    try std.testing.expect(restored_tls.stream != null);
    try std.testing.expectEqual(@as(u64, 1), restored_tls.secrets.sequence_number);
}
