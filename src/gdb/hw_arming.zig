//! gdb/hw_arming.zig - Production arming of hardware debug registers
//!
//! GdbState.hw_regs holds the hardware breakpoint and watchpoint state
//! a client plants with the Z1/Z2/Z3/Z4 packets, and
//! GdbState.syncHostThreadDebugContext copies that state into one host
//! thread's debug registers. Before this module the sync had no
//! production caller: the state changed, nothing armed, and a hardware
//! point planted by a client never fired, while the qSupported reply
//! advertised hwbreak+.
//!
//! The caller is derived from the paths the tree supports. On Windows
//! x86_64 a running thread may open a handle to itself and set its own
//! debug registers with SetThreadContext, no suspension needed; the
//! trap then arrives on that same thread, where the trap handler
//! already routes it to the server. So every thread that executes guest
//! code arms itself:
//!
//!   - on entry to an execution (dispatcher invoke, interpreter run),
//!     when the server's hardware state generation has moved since
//!     this thread last synced;
//!   - on the way out of a debugger stop (GdbState.waitUntilPausedClear),
//!     so a point planted or removed while the thread was parked is in
//!     effect before guest code resumes;
//!   - on the outermost exit, a thread that armed a non-empty state
//!     clears its own debug registers again, so an armed state never
//!     outlives guest execution on that thread.
//!
//! The generation counter lives in GdbState (hw_state_gen) and is
//! bumped by the packet handler on every committed Z1/Z2/Z3/Z4 change.
//! Arming is best-effort by design: a failed sync leaves the generation
//! stale, the software watchpoint fallback stays in effect for that
//! thread (see selfSyncCurrent), and execution never fails because
//! debugging could not arm.
//!
//! Platform reach: the self-sync executes on Windows x86_64, the only
//! platform where the tree's sync primitive can act on the calling
//! thread itself. On Linux the primitive drives ptrace against a
//! stopped tracee; a thread cannot ptrace itself and the tree has no
//! in-process attach/stop protocol, so the production caller is inert
//! there and the software watchpoint check remains the mechanism (the
//! primitive itself is exercised against a TRACEME child by the test
//! suite). On macOS the primitive has no branch. In both cases the
//! generation still advances and the per-thread check below never
//! claims a bypass the CPU does not have.

const std = @import("std");
const builtin = @import("builtin");
const server = @import("server.zig");
const registers = @import("registers.zig");

const GdbState = server.GdbState;

/// The last server this thread synced, the generation it synced, how
/// deep in nested executions it is, and whether the state it armed was
/// non-empty (the outermost exit clears the registers only then).
threadlocal var tls_state: ?*GdbState = null;
threadlocal var tls_gen: u32 = 0;
threadlocal var tls_depth: u32 = 0;
threadlocal var tls_armed_nonempty: bool = false;

/// Read by the packet handler (server.zig): on platforms without
/// the self-sync, a hardware execution point in a JIT code region
/// falls back to the software patch machinery so the point fires.
pub const self_sync_supported = builtin.os.tag == .windows and builtin.cpu.arch == .x86_64;

const win32 = struct {
    pub extern "kernel32" fn OpenThread(dwDesiredAccess: u32, bInheritHandle: i32, dwThreadId: u32) callconv(.winapi) ?*anyopaque;
    pub extern "kernel32" fn GetCurrentThreadId() callconv(.winapi) u32;
    pub extern "kernel32" fn CloseHandle(hObject: *anyopaque) callconv(.winapi) i32;
};
const THREAD_ALL_ACCESS: u32 = 0x001F03FF;

/// Copy the server's desired hardware state into the calling thread's
/// debug registers when the state moved since this thread last synced.
/// Never fails the caller: a sync error leaves the generation stale so
/// the next entry or resume retries. The only thread whose context is
/// ever written is the caller's own, through a handle opened from its
/// own thread id, so the surgery cannot land on the wrong thread.
pub fn syncSelfIfStale(gdb: *GdbState) void {
    if (!self_sync_supported) return;
    const gen = gdb.hw_state_gen.load(.acquire);
    if (tls_state == gdb and tls_gen == gen) return;
    const handle = win32.OpenThread(THREAD_ALL_ACCESS, 0, win32.GetCurrentThreadId()) orelse return;
    defer _ = win32.CloseHandle(handle);
    gdb.syncHostThreadDebugContext(@intFromPtr(handle)) catch return;
    tls_state = gdb;
    tls_gen = gen;
    tls_armed_nonempty = gdb.hw_regs.hasActivePointsAtomic();
}

/// Execution entry hook (dispatcher invoke and interpreter run): track
/// the nesting depth and arm this thread if the state moved.
pub fn enterExecution(gdb: *GdbState) void {
    tls_depth += 1;
    syncSelfIfStale(gdb);
}

/// Execution exit hook, paired with enterExecution. On the outermost
/// exit a thread that armed a non-empty state clears its own debug
/// registers: outside guest execution the thread has no active store,
/// so a late write to a watched address would surface as an unhandled
/// debug exception instead of a debugger stop.
pub fn exitExecution(gdb: *GdbState) void {
    if (tls_depth > 0) tls_depth -= 1;
    if (tls_depth != 0) return;
    if (tls_state == gdb and tls_armed_nonempty and self_sync_supported) {
        if (win32.OpenThread(THREAD_ALL_ACCESS, 0, win32.GetCurrentThreadId())) |handle| {
            defer _ = win32.CloseHandle(handle);
            const empty = registers.HardwareDebugRegisters{};
            empty.syncHardwareRegistersToHostThread(@intFromPtr(handle)) catch {};
        }
    }
    tls_state = null;
    tls_armed_nonempty = false;
}

/// Resume path for a stop entered from the Windows trap handler: the
/// context the operating system resumes the thread with is the
/// exception context record, not whatever a SetThreadContext wrote
/// while the thread was parked inside its own handler, so the current
/// hardware state is written into that record directly. This is the
/// same channel the trap handler already uses for its other resume
/// effects (the Dr6 import and clearing, the single-step TF flag, the
/// INT3 instruction-pointer advance). Called by the trap handler after
/// the stop has been served and the client has resumed the thread;
/// updates this thread's sync bookkeeping to the state written.
pub fn syncExceptionContext(gdb: *GdbState, ctx: *registers.HardwareDebugRegisters.WinContextX64) void {
    if (!self_sync_supported) return;
    gdb.mutex.lock();
    ctx.Dr0 = gdb.hw_regs.dr0;
    ctx.Dr1 = gdb.hw_regs.dr1;
    ctx.Dr2 = gdb.hw_regs.dr2;
    ctx.Dr3 = gdb.hw_regs.dr3;
    ctx.Dr7 = gdb.hw_regs.dr7;
    const nonempty = gdb.hw_regs.hasActivePoints();
    gdb.mutex.unlock();
    tls_state = gdb;
    tls_gen = gdb.hw_state_gen.load(.acquire);
    tls_armed_nonempty = nonempty;
}

/// Whether the calling thread's own debug registers hold the server's
/// current hardware state. Threads outside an execution entry (depth
/// zero, e.g. a test's main thread driving a worker by hand) report
/// true: the global armed flags are the only signal they have, and the
/// manual-sync behavior the flags were built for is preserved for
/// them. An executing thread whose generation is stale reports false,
/// so it keeps the software watchpoint check even after another thread
/// armed its own registers and raised the global flags.
pub fn selfSyncCurrent(gdb: *const GdbState) bool {
    if (tls_depth == 0) return true;
    return tls_state == @as(*GdbState, @constCast(gdb)) and
        tls_gen == gdb.hw_state_gen.load(.acquire);
}
