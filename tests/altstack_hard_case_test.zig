const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");
const vm = zygos.vm;
const traps = vm.traps;

// The hard case for the alternate signal stack: a thread running a
// guest whose native stack is exhausted while a trap handler is the
// only way out. The runner installs a 32 KiB alternate stack on every
// spawned thread and the trap handlers ask for it (SA_ONSTACK), so a
// stack overflow fault is delivered on that stack, the handler
// classifies it as a stack fault and longjmps to the recovery point,
// and the thread ends through the normal exit path. Without the flag
// the kernel cannot build the handler frame on the exhausted stack
// and the process dies by SIGSEGV before the handler's first
// instruction.
//
// The case runs in a forked child because the failure mode on the
// unlinked tree is the death of the process. Part one drives the
// production spawn path twice (two full recoveries in one execution):
// the guest calls a host function that recurses natively without
// bound, and the spawn thread draining at all — the recursion never
// returns — is the recovery, observed by the child.
//
// Part two derives the size: the production handler runs the same
// overflow on a harness-owned alternate stack of the same 32 KiB,
// over a fill pattern, and the recovery longjmp (the setjmp landing
// must report the stack-fault code) returns control to the harness
// thread, which reads the high-water mark off the pattern before
// anything is freed. The mark is read there, and not off the
// runner's own block after the thread exits, because in this build
// mode the allocator interface fills freed memory with a pattern
// byte, which would erase the mark before any reader could run.

const alt_stack_size = 32 * 1024;
const fill_byte: u8 = 0xA5;
const repetitions = 2;
const child_ok: u8 = 42;
const child_drain_timeout: u8 = 43;
const child_internal_error: u8 = 44;
const child_wrong_code: u8 = 48;

/// Raw libc descriptor and process calls the child protocol needs.
const c_fd = struct {
    extern "c" fn close(fd: std.posix.fd_t) c_int;
    extern "c" fn read(fd: std.posix.fd_t, buf: [*]u8, count: usize) isize;
    extern "c" fn write(fd: std.posix.fd_t, buf: [*]const u8, count: usize) isize;
};

fn sleepMs(ms: u32) void {
    if (comptime builtin.os.tag == .windows) {
        const kernel32 = struct {
            pub extern "kernel32" fn Sleep(dwMilliseconds: u32) callconv(.winapi) void;
        };
        kernel32.Sleep(ms);
    } else {
        const ts: std.c.timespec = if (comptime @hasField(std.c.timespec, "sec"))
            .{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * 1_000_000) }
        else
            .{ .tv_sec = @intCast(ms / 1000), .tv_nsec = @intCast((ms % 1000) * 1_000_000) };
        _ = std.c.nanosleep(&ts, null);
    }
}

/// Poll until the store's active-thread count equals `want`.
fn waitActiveCount(store: *vm.Store, want: usize) bool {
    var polls: usize = 0;
    while (polls < 30000) : (polls += 1) {
        if (store.thread_manager.active_count.load(.acquire) == want) return true;
        sleepMs(1);
    }
    return false;
}

/// Encode `i32.const value; end` into `buf` and return the used slice.
fn constExpr(buf: *[8]u8, value: i32) []u8 {
    buf[0] = 0x41; // i32.const
    var v: u64 = @bitCast(@as(i64, value));
    var n: usize = 1;
    while (true) {
        const byte: u8 = @truncate(v & 0x7F);
        v >>= 7;
        const sign_set = (byte & 0x40) != 0;
        const done = (v == 0 and !sign_set) or (v == 0xFFFF_FFFF_FFFF_FFFF and sign_set);
        if (done) {
            buf[n] = byte;
            n += 1;
            break;
        }
        buf[n] = byte | 0x80;
        n += 1;
    }
    buf[n] = 0x0B; // end
    return buf[0 .. n + 1];
}

var burn_calls: usize = 0;
var burn_depth_max: usize = 0;
var burn_returned: bool = false;
var burn_sink: u8 = 0;

/// Unbounded native recursion. Each frame writes its own scratch
/// buffer before and after the recursive call, so the frame is real
/// in every build mode and the descent cannot be optimized into a
/// loop. The only exits are the stack guard page (the case under
/// test) or the depth cap, which is sized far past the point where
/// a 1 MiB thread stack is already gone.
fn burnNative(depth: usize) void {
    var frame: [256]u8 = undefined;
    @memset(&frame, @truncate(depth));
    if (depth > burn_depth_max) burn_depth_max = depth;
    if (depth < 4_000_000) burnNative(depth + 1);
    frame[0] +%= 1;
    burn_sink = frame[0];
}

/// The guest's only job is to call this host function, which burns
/// the native stack of the thread running it. Control never comes
/// back on the hard path: the overflow is delivered to the trap
/// handler, which longjmps to the recovery point and abandons every
/// frame between here and there.
fn burnStackHostFn(userdata: ?*anyopaque, host_alloc: std.mem.Allocator, store: *zygos.Store, args: []const zygos.types.Value, results: []zygos.types.Value) zygos.errors.WasmError!void {
    _ = userdata;
    _ = host_alloc;
    _ = store;
    _ = args;
    _ = results;
    burn_calls += 1;
    burnNative(1);
    burn_returned = true;
}

/// Worker body: call the imported burn function (function 0), then
/// return. The worker itself is defined function 1, of type
/// (i32) -> (), with the guest TLS declaration the spawn path needs.
const burn_worker = [_]u8{ 0x10, 0x00, 0x0B };

const BurnFixture = struct {
    types_list: [2]zygos.types.CompositeType,
    params: [1]zygos.types.ValType,
    no_params: [0]zygos.types.ValType,
    results: [0]zygos.types.ValType,
    memories: [1]zygos.module.MemoryType,
    imports: [1]zygos.module.Import,
    globals: [3]zygos.module.Global,
    exports: [3]zygos.module.Export,
    functions: [1]u32,
    codes: [1]zygos.module.FuncBody,
    locals: [1]zygos.module.Locals,
    size_buf: [8]u8,
    align_buf: [8]u8,
    base_buf: [8]u8,
    mod: zygos.Module,

    fn build(self: *BurnFixture, allocator: std.mem.Allocator) void {
        self.params = .{.i32};
        self.no_params = .{};
        self.results = .{};
        self.types_list = .{
            .{ .def = .{ .func = .{ .params = &self.params, .results = &self.results } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
            .{ .def = .{ .func = .{ .params = &self.no_params, .results = &self.results } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
        };
        const mt = zygos.module.MemoryType{ .limits = .{ .min = 1, .max = 4, .shared = true } };
        self.memories = .{mt};
        self.imports = .{.{ .module = "env", .name = "burn_stack", .desc = .{ .func = 1 } }};
        self.globals = .{
            .{ .type = .{ .val_type = .i32, .mutable = false }, .init_expr = constExpr(&self.size_buf, 64) },
            .{ .type = .{ .val_type = .i32, .mutable = false }, .init_expr = constExpr(&self.align_buf, 16) },
            .{ .type = .{ .val_type = .i32, .mutable = false }, .init_expr = constExpr(&self.base_buf, 1024) },
        };
        self.exports = .{
            .{ .name = "__tls_size", .desc = .{ .global = 0 } },
            .{ .name = "__tls_align", .desc = .{ .global = 1 } },
            .{ .name = "__tls_base", .desc = .{ .global = 2 } },
        };
        self.locals = .{.{ .count = 1, .type = .i32 }};
        self.functions = .{0};
        self.codes = .{.{ .code = &burn_worker, .locals = &self.locals }};
        self.mod = .{
            .allocator = allocator,
            .types = &self.types_list,
            .imports = &self.imports,
            .functions = &self.functions,
            .tables = &.{},
            .memories = &self.memories,
            .globals = &self.globals,
            .exports = &self.exports,
            .start = null,
            .elements = &.{},
            .codes = &self.codes,
            .datas = &.{},
        };
    }
};

/// One production-path burn inside the child: spawn the burn worker
/// and wait for the thread to drain. Given an unbounded recursion
/// that never returns, a drained thread is the recovery. Returns 0
/// on the recovered shape, an exit code otherwise.
fn runOneBurn(allocator: std.mem.Allocator) u8 {
    burn_calls = 0;
    burn_depth_max = 0;
    burn_returned = false;

    var fx: BurnFixture = undefined;
    fx.build(allocator);
    var store = vm.Store.init(allocator);
    defer store.deinit();
    var linker = vm.Linker.init(allocator);
    defer linker.deinit();
    const burn_addr = vm.createHostFunction(allocator, &store, .{ .params = &.{}, .results = &.{} }, burnStackHostFn, null) catch return child_internal_error;
    linker.define("env", "burn_stack", .{ .func = burn_addr }) catch return child_internal_error;
    const instance = zygos.instantiate(allocator, &store, &fx.mod, &linker) catch return child_internal_error;
    defer instance.deinit();

    _ = store.thread_manager.spawn(allocator, &store, instance, 1, 0) catch return child_internal_error;
    if (!waitActiveCount(&store, 0)) return child_drain_timeout;
    if (burn_calls != 1 or burn_returned) return child_internal_error;
    if (burn_depth_max > child_depth_max) child_depth_max = burn_depth_max;
    return 0;
}

var child_depth_max: usize = 0;
var child_watermark_used: usize = 0;

var wm_block: [alt_stack_size]u8 align(16) = undefined;
var wm_setjmp_res: i32 = -1;

/// The watermark thread: a harness-owned alternate stack of the
/// production size, the production trap arming (the same public
/// setjmp and interpreter flag the runner uses), and the same
/// unbounded burn. The handler's recovery longjmp lands back here
/// with the stack-fault code, and the fill pattern is read while
/// the block is still installed and owned by this thread.
fn watermarkThreadMain() void {
    const posix = std.posix;
    @memset(&wm_block, fill_byte);
    var alt_stack: posix.stack_t = undefined;
    if (comptime @hasField(posix.stack_t, "ss_sp")) {
        alt_stack.ss_sp = &wm_block;
        alt_stack.ss_size = wm_block.len;
        alt_stack.ss_flags = 0;
    } else {
        alt_stack.sp = &wm_block;
        alt_stack.size = @intCast(wm_block.len);
        alt_stack.flags = 0;
    }
    _ = posix.sigaltstack(&alt_stack, null) catch {
        wm_setjmp_res = -2;
        return;
    };
    traps.initTraps();
    @atomicStore(bool, &traps.is_in_interpreter, true, .seq_cst);
    const res = traps.zygosSetJmp(&traps.active_jmp_buf);
    if (res == 0) {
        burnNative(1);
        wm_setjmp_res = -3; // the burn returned: not the hard path
    } else {
        wm_setjmp_res = res;
    }
    @atomicStore(bool, &traps.is_in_interpreter, false, .seq_cst);
    var disable_stack: posix.stack_t = undefined;
    if (comptime @hasField(posix.stack_t, "ss_sp")) {
        disable_stack.ss_sp = null;
        disable_stack.ss_flags = 2; // SS_DISABLE
        disable_stack.ss_size = 0;
    } else {
        disable_stack.sp = undefined;
        disable_stack.flags = 2; // SS_DISABLE
        disable_stack.size = 0;
    }
    _ = posix.sigaltstack(&disable_stack, null) catch {};
    var first: usize = 0;
    while (first < wm_block.len and wm_block[first] == fill_byte) : (first += 1) {}
    child_watermark_used = wm_block.len - first;
}

/// Child entry: run the production-path case the configured number
/// of times, then the watermark measurement, report over the pipe,
/// and exit with the outcome code. On the unlinked tree this
/// function never gets to report: the first burn kills the process
/// by SIGSEGV.
fn hardCaseChildMain(write_fd: std.posix.fd_t) noreturn {
    const allocator = std.heap.page_allocator;
    var completed: usize = 0;
    var code: u8 = child_ok;
    while (completed < repetitions) : (completed += 1) {
        const rc = runOneBurn(allocator);
        if (rc != 0) {
            code = rc;
            break;
        }
    }
    if (code == child_ok) {
        burn_depth_max = 0;
        const thread = std.Thread.spawn(.{ .stack_size = 1024 * 1024 }, watermarkThreadMain, .{}) catch {
            std.process.exit(child_internal_error);
        };
        thread.join();
        if (wm_setjmp_res != 4) {
            code = child_wrong_code;
        } else if (child_watermark_used == 0 or child_watermark_used >= alt_stack_size) {
            code = child_internal_error;
        }
    }
    var line_buf: [256]u8 = undefined;
    const line = std.fmt.bufPrint(&line_buf, "recoveries={d} depth={d} watermark_used={d} size={d} code={d}\n", .{ completed, child_depth_max, child_watermark_used, alt_stack_size, wm_setjmp_res }) catch "unparseable\n";
    _ = c_fd.write(write_fd, line.ptr, line.len);
    std.process.exit(code);
}

fn parseNamedUsize(line: []const u8, name: []const u8) ?usize {
    const idx = std.mem.indexOf(u8, line, name) orelse return null;
    var rest = line[idx + name.len ..];
    if (rest.len == 0 or rest[0] != '=') return null;
    rest = rest[1..];
    var end: usize = 0;
    while (end < rest.len and std.ascii.isDigit(rest[end])) : (end += 1) {}
    if (end == 0) return null;
    return std.fmt.parseInt(usize, rest[0..end], 10) catch null;
}

test "alternate signal stack: a native stack overflow in a spawned guest thread recovers through the trap path" {
    // The case needs fork and a POSIX runner; elsewhere there is no
    // alternate stack apparatus to link.
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .freestanding or !builtin.link_libc) return error.SkipZigTest;

    const c_proc = struct {
        extern "c" fn fork() std.c.pid_t;
        extern "c" fn waitpid(pid: std.c.pid_t, status: *c_int, options: c_int) std.c.pid_t;
        extern "c" fn pipe(fds: *[2]std.posix.fd_t) c_int;
    };

    var pipe_fds: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(@as(c_int, 0), c_proc.pipe(&pipe_fds));
    const pid = c_proc.fork();
    try std.testing.expect(pid >= 0);
    if (pid == 0) {
        _ = c_fd.close(pipe_fds[0]);
        hardCaseChildMain(pipe_fds[1]);
    }
    _ = c_fd.close(pipe_fds[1]);

    var status: c_int = 0;
    const waited = c_proc.waitpid(pid, &status, 0);
    try std.testing.expectEqual(pid, waited);

    var line_buf: [256]u8 = undefined;
    var line_len: usize = 0;
    while (line_len < line_buf.len) {
        const n = c_fd.read(pipe_fds[0], line_buf[line_len..].ptr, line_buf.len - line_len);
        if (n <= 0) break;
        line_len += @intCast(n);
    }
    _ = c_fd.close(pipe_fds[0]);
    const line = line_buf[0..line_len];
    std.debug.print("hard case child: status=0x{x} report={s}", .{ status, line });

    // The child must have exited through its own outcome code, not
    // died by a signal: (status & 0x7f) == 0 is WIFEXITED, and a
    // nonzero low field is the killing signal. On the unlinked tree
    // the child dies by SIGSEGV here and this expectation fails.
    try std.testing.expectEqual(@as(c_int, 0), status & 0x7f);
    try std.testing.expectEqual(@as(c_int, child_ok), (status >> 8) & 0xff);

    // The report: both burns recovered, the recursion went genuinely
    // deep before the guard page, the watermark recovery landed with
    // the stack-fault code, and the handler's high-water mark on the
    // alternate stack is a proper fraction of the block.
    try std.testing.expectEqual(@as(usize, repetitions), parseNamedUsize(line, "recoveries") orelse 0);
    try std.testing.expect((parseNamedUsize(line, "depth") orelse 0) >= 500);
    try std.testing.expectEqual(@as(usize, 4), parseNamedUsize(line, "code") orelse 0);
    const used = parseNamedUsize(line, "watermark_used") orelse 0;
    try std.testing.expect(used > 0 and used < alt_stack_size);
}
