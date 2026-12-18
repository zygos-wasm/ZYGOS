const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");

// Host process for the gdb end-to-end CI layer (tools/gdb-e2e/run.sh).
//
// The gdb server is a library surface with no executable mode, so this
// host stands it up next to a compiled fixture function and lets a real
// gdb client drive the session from outside the process. Choreography
// mirrors the in-process E2E tests: the fixture is compiled to the
// baseline tier before any point exists, the promotion thresholds are
// pinned so the code under a breakpoint cannot change tier mid-session,
// and the function is invoked on a worker thread once the client has
// planted a native patch.
//
// The host invokes once per round, in phase order, each round armed by
// the point class its phase plants: a software patch (func 0), a
// hardware execution point (func 0 again), a data watchpoint (the
// writer, func 1), and a software patch again (func 0). Each round
// reports whether a debugger stop was served while its invocation ran:
// the script reads that host-side measurement for the phases whose
// stop mechanism is platform-dependent.
//
// Protocol with the driving script, on stdout:
//   ZYGOS-GDB-E2E READY port=<p> code_addr=0x<a> guest_addr=0x<g> guest_off=0x<o> orig_byte=0x<bb> os=<tag>
//   ZYGOS-GDB-E2E RESULT phase=<n> value=<v> stop=<served|absent> stack_ref=0x<a>   (n = 2..5)
//   ZYGOS-GDB-E2E FAIL phase=<n> reason=<name>   (exit code 3)
// The host exits 0 after the last invocation completes and the session
// is closed (client detach/quit, stdin EOF, or a bounded grace period).

const watchdog_ms: i64 = 120_000;
const grace_ms: i64 = 30_000;
const poll_ms: u32 = 10;

// The argument the watchpoint round makes the writer store at the
// guest address: distinct from the validation probe's word, so the
// client's old/new value report separates the two writes.
const watch_value: i64 = 0x55667788;

// The writer's store offset inside the fixture's linear memory. The
// READY line publishes it next to the host address of the same word:
// the two name the two address models the server's memory and
// watchpoint routes speak (host addresses for code and debug
// registers, memory offsets for the interpreter's own checks).
const writer_offset: u64 = 0x40;

var io_handle: std.Io = undefined;
var out_buf: [4096]u8 = undefined;

fn say(comptime fmt: []const u8, args: anytype) void {
    var fw = std.Io.File.stdout().writerStreaming(io_handle, &out_buf);
    const w = &fw.interface;
    w.print(fmt ++ "\n", args) catch {};
    w.flush() catch {};
}

fn fail(phase: u32, reason: []const u8) noreturn {
    say("ZYGOS-GDB-E2E FAIL phase={d} reason={s}", .{ phase, reason });
    std.process.exit(3);
}

fn nowMs() i64 {
    return std.Io.Clock.awake.now(io_handle).toMilliseconds();
}

// The sleep idiom used across this codebase on Zig 0.17.1 (see
// src/cdp/transport.zig): std.posix has no nanosleep in this version.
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

fn stdinClosed() bool {
    if (comptime builtin.os.tag == .windows) return false;
    var fds = [_]std.posix.pollfd{.{ .fd = std.posix.STDIN_FILENO, .events = std.posix.POLL.IN, .revents = 0 }};
    const n = std.posix.poll(&fds, 0) catch return false;
    if (n == 0) return false;
    if (fds[0].revents & (std.posix.POLL.ERR | std.posix.POLL.HUP) != 0) return true;
    if (fds[0].revents & std.posix.POLL.IN != 0) {
        var b: [1]u8 = undefined;
        const r = std.posix.read(std.posix.STDIN_FILENO, &b) catch return true;
        return r == 0;
    }
    return false;
}

fn plantedPatchCount(server: *zygos.gdb.GdbState) usize {
    server.mutex.lock();
    defer server.mutex.unlock();
    return server.sw_patches.count();
}

// A hardware execution point is armed at the fixture entry when one of
// the four debug slots holds that address with its enable bits set and
// its type field selecting execution (src/gdb/registers.zig DR7
// layout). Watchpoint slots share the register file, so the address
// and the type field both have to match.
fn hwExecPointArmed(server: *zygos.gdb.GdbState, code_addr: u64) bool {
    server.mutex.lock();
    defer server.mutex.unlock();
    const regs = &server.hw_regs;
    const addrs = [_]u64{ regs.dr0, regs.dr1, regs.dr2, regs.dr3 };
    for (addrs, 0..) |addr, slot| {
        if (addr != code_addr) continue;
        const enable: u64 = (regs.dr7 >> @intCast(2 * slot)) & 0b11;
        if (enable == 0) continue;
        const rw: u64 = (regs.dr7 >> @intCast(16 + 4 * slot)) & 0b1111;
        if (rw == 0) return true;
    }
    return false;
}

const PlantKind = enum { sw_patch, hw_exec, watchpoint };

// Wait until the client plants the point class the round is armed by.
// Returns false when the driver went away first (stdin closed): the
// session is already lost on the script side, and the host leaves
// quietly instead of stamping a failure over it.
fn waitForPlant(server: *zygos.gdb.GdbState, kind: PlantKind, code_addr: u64, phase: u32) bool {
    const deadline = nowMs() + watchdog_ms;
    while (true) {
        const planted = switch (kind) {
            .sw_patch => plantedPatchCount(server) > 0,
            .hw_exec => hwExecPointArmed(server, code_addr),
            .watchpoint => server.wp_count.load(.acquire) > 0,
        };
        if (planted) return true;
        if (stdinClosed()) return false;
        if (nowMs() > deadline) fail(phase, "no-plant-before-watchdog");
        sleepMs(poll_ms);
    }
}

const InvokeWorker = struct {
    disp: *zygos.jit.JitDispatcher,
    store: *zygos.vm.Store,
    func_idx: u32 = 0,
    args_buf: [2]i64 = .{ 0, 0 },
    arg_len: usize = 0,
    result: i64 = 0,
    failed: bool = false,
    completed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    // Address of a frame local of this worker's own stack, published
    // so the script can check the stack pointer the client reads at
    // a stop against the stack the invocation really ran on.
    stack_anchor: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

    fn run(self: *@This()) void {
        zygos.vm.setActiveStore(self.store);
        defer zygos.vm.setActiveStore(null);
        var anchor: u8 = 0;
        self.stack_anchor.store(@intFromPtr(&anchor), .release);
        if (self.disp.invoke(self.store, self.func_idx, self.args_buf[0..self.arg_len])) |res| {
            self.result = res;
        } else |_| {
            self.failed = true;
        }
        self.completed.store(true, .release);
    }
};

const RoundOutcome = struct { value: i64, stop_served: bool, stack_ref: u64 = 0 };

// Invoke once for a round and report the outcome. A stop is served
// when the server parks the worker in a debugger stop at any point
// during the invocation; the flag is sampled on the poll loop, and a
// client-held stop lasts orders of magnitude longer than the poll.
fn runRound(
    server: *zygos.gdb.GdbState,
    disp: *zygos.jit.JitDispatcher,
    store: *zygos.vm.Store,
    phase: u32,
    func_idx: u32,
    args: []const i64,
) RoundOutcome {
    // No settle before invoking: the server holds a trap stop reply
    // for its command loop, which sends it only after the client has
    // been quiet for a full poll interval, or as the answer to the
    // client's own resume -- so a stop can no longer land in place
    // of the ack a real client is waiting for (its thread-set packet
    // between the plant and the resume used to discard the stop, and
    // the session hung). The invocation starts the moment the plant
    // is visible; if the server regresses to emitting the stop from
    // the executing thread, or to emitting it the moment it fires,
    // this round is where the session loses it.
    var worker = InvokeWorker{ .disp = disp, .store = store, .func_idx = func_idx };
    for (args, 0..) |a, i| worker.args_buf[i] = a;
    worker.arg_len = args.len;
    const t = std.Thread.spawn(.{}, InvokeWorker.run, .{&worker}) catch fail(phase, "worker-spawn-failed");
    var stop_served = false;
    const done_deadline = nowMs() + watchdog_ms;
    while (!worker.completed.load(.acquire)) {
        if (server.interp_paused.load(.acquire)) stop_served = true;
        if (nowMs() > done_deadline) fail(phase, "invocation-incomplete-at-watchdog");
        sleepMs(poll_ms);
    }
    t.join();
    if (worker.failed) fail(phase, "invocation-failed");
    return .{ .value = worker.result, .stop_served = stop_served, .stack_ref = worker.stack_anchor.load(.acquire) };
}

fn reportResult(phase: u32, outcome: RoundOutcome) void {
    say("ZYGOS-GDB-E2E RESULT phase={d} value={d} stop={s} stack_ref=0x{x}", .{
        phase, outcome.value, if (outcome.stop_served) "served" else "absent", outcome.stack_ref,
    });
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    io_handle = init.io;

    if (comptime builtin.cpu.arch != .x86_64) fail(0, "unsupported-arch");
    if (!zygos.jit.has_native_jit) fail(0, "native-jit-unavailable");

    // One fixture module with two functions:
    //   func 0(a: i32, b: i32) -> i32: a * 7 + b -- the hand-built
    //     fixture the in-process native breakpoint E2E compiles, so
    //     invoke (5, 2) is 37 by construction.
    //   func 1(v: i32) -> i32: mem[64..68] = v; return v -- the writer
    //     in the pattern of the hardware watchpoint E2E; it backs the
    //     guest address the READY line publishes (memory base + 0x40)
    //     for the watchpoint phases of the full session.
    const wasm_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x0C, 0x02, 0x60, 0x02, 0x7F, 0x7F, 0x01,
        0x7F, 0x60, 0x01, 0x7F, 0x01, 0x7F, 0x03, 0x03,
        0x02, 0x00, 0x01, 0x05, 0x03, 0x01, 0x00, 0x01,
        0x0A, 0x19, 0x02, 0x0A, 0x00, 0x20, 0x00, 0x41,
        0x07, 0x6C, 0x20, 0x01, 0x6A, 0x0B, 0x0C, 0x00,
        0x41, 0xC0, 0x00, 0x20, 0x00, 0x36, 0x02, 0x00,
        0x20, 0x00, 0x0B,
    };
    var dec = zygos.decoder.Decoder.init(&wasm_bytes);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    var inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    var jit_mem = try zygos.jit.JitMemory.alloc(allocator, 64);
    defer jit_mem.deinit();
    jit_mem.protectAndFlush() catch fail(0, "jit-memory-protect-failed");
    if (jit_mem.interpreter_fallback) fail(0, "jit-memory-fallback");

    var disp = zygos.jit.JitDispatcher.init(allocator, jit_mem);
    defer disp.deinit();
    disp.module = &mod;
    disp.interp_baseline_threshold = 4;
    disp.hotness_profiler.thresholds.baseline = 5;
    disp.attachToStore(&store);
    defer disp.detachFromStore(&store);

    // Compile func 0 to the baseline tier before any point exists.
    for (0..6) |_| {
        const v = disp.invoke(&store, 0, &.{ 5, 2 }) catch fail(0, "warmup-invoke-failed");
        if (v != 37) fail(0, "warmup-value-mismatch");
    }
    disp.waitUntilNoActiveCompilations();
    if (disp.compiled_funcs.items.len != 1) fail(0, "expected-one-compiled-func");
    if (disp.compiled_funcs.items[0].tier != .baseline) fail(0, "expected-baseline-tier");
    // Pin the tier: no promotion may swap the code under the breakpoint.
    disp.hotness_profiler.thresholds.optimizing = std.math.maxInt(u32);
    disp.hotness_profiler.thresholds.tier3 = std.math.maxInt(u32);

    const native_addr = disp.jit_code_ptrs[0].load(.acquire);
    if (native_addr == 0) fail(0, "no-jit-code-ptr");
    const code_ptr: [*]const u8 = @ptrFromInt(native_addr);
    const orig_byte = code_ptr[0];
    const mem_base = store.mems.items[inst.mem_addrs[0]].data.ptr;
    const guest_addr: u64 = @intFromPtr(mem_base) + writer_offset;

    // Validate the writer fixture once, below the compile thresholds,
    // so func 1 stays interpreted and func 0 remains the only compiled
    // function: the argument must land little-endian at guest_addr.
    const probe: u32 = 0x11223344;
    const wv = disp.invoke(&store, 1, &.{@as(i64, probe)}) catch fail(0, "writer-invoke-failed");
    if (wv != @as(i64, probe)) fail(0, "writer-value-mismatch");
    if (mem_base[0x40] != 0x44 or mem_base[0x41] != 0x33 or
        mem_base[0x42] != 0x22 or mem_base[0x43] != 0x11)
        fail(0, "writer-memory-mismatch");
    if (disp.compiled_funcs.items.len != 1) fail(0, "writer-unexpectedly-compiled");

    // Ownership: start() registers the server on the store, and
    // store.deinit() tears it down; the host must not deinit it twice.
    const gdb_server = try zygos.gdb.GdbState.start(allocator, &store, 0);

    zygos.traps.initTraps();

    say("ZYGOS-GDB-E2E READY port={d} code_addr=0x{x} guest_addr=0x{x} guest_off=0x{x} orig_byte=0x{x:0>2} os={s}", .{
        gdb_server.port, native_addr, guest_addr, writer_offset, orig_byte, @tagName(builtin.os.tag),
    });

    // Round of phases 1-2: the client plants a software patch at the
    // fixture entry, then func 0 is invoked into it.
    if (!waitForPlant(gdb_server, .sw_patch, native_addr, 1)) return;
    const r2 = runRound(gdb_server, &disp, &store, 2, 0, &.{ 5, 2 });
    if (r2.value != 37) fail(2, "result-value-mismatch");
    reportResult(2, r2);

    // Round of phase 3: the client plants a hardware execution point
    // at the same entry, then func 0 is invoked again.
    if (!waitForPlant(gdb_server, .hw_exec, native_addr, 3)) return;
    const r3 = runRound(gdb_server, &disp, &store, 3, 0, &.{ 5, 2 });
    if (r3.value != 37) fail(3, "result-value-mismatch");
    reportResult(3, r3);

    // Round of phase 4: the client plants a write watchpoint on the
    // guest address, then the writer stores the round's word there.
    if (!waitForPlant(gdb_server, .watchpoint, native_addr, 4)) return;
    const r4 = runRound(gdb_server, &disp, &store, 4, 1, &.{watch_value});
    if (r4.value != watch_value) fail(4, "result-value-mismatch");
    reportResult(4, r4);

    // Round of phase 5: the client plants a software patch again and
    // the session closes on that stop.
    if (!waitForPlant(gdb_server, .sw_patch, native_addr, 5)) return;
    const r5 = runRound(gdb_server, &disp, &store, 5, 0, &.{ 5, 2 });
    if (r5.value != 37) fail(5, "result-value-mismatch");
    reportResult(5, r5);

    // Bounded grace for the client to detach/quit before teardown.
    const grace_deadline = nowMs() + grace_ms;
    while (gdb_server.has_client.load(.acquire)) {
        if (stdinClosed()) break;
        if (nowMs() > grace_deadline) break;
        sleepMs(poll_ms);
    }
}
