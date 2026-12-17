//! gdb/server.zig - GDB Remote Serial Protocol (RSP) Server Engine
const std = @import("std");
const vm = @import("../vm.zig");
const types = @import("../types.zig");
const transport = @import("transport.zig");
const registers = @import("registers.zig");
const native_breakpoints = @import("native_breakpoints.zig");
const native_snapshot = @import("native_snapshot.zig");
const thread_info = @import("thread_info.zig");
const module_pkg = @import("../module.zig");
const atomic64 = @import("../sync/atomic64.zig");
const AtomicU64 = atomic64.AtomicU64;
const AtomicI64 = atomic64.AtomicI64;
const BlockingMutex = module_pkg.BlockingMutex;
const futexWait = module_pkg.futexWait;
const futexWake = module_pkg.futexWake;

const SocketHandle = transport.SocketHandle;
pub const HardwareDebugRegisters = registers.HardwareDebugRegisters;
pub const SoftwareBreakpointPatch = registers.SoftwareBreakpointPatch;

pub const GdbState = struct {
    pub const WatchpointKind = enum { write, read, access };
    pub const Watchpoint = struct { address: u64, size: usize, kind: WatchpointKind };
    pub const WasmBpPatch = struct { func_addr: u32, pc: usize, orig_opcode: u8 };
    const RspParserState = enum { idle, reading_payload, reading_csum_hi, reading_csum_lo, overflow_drain };

    allocator: std.mem.Allocator,
    store: ?*vm.Store = null,
    port: u16 = 0,
    server_fd: SocketHandle = transport.INVALID_HANDLE,
    client_fd: AtomicI64 = AtomicI64.init(-1),

    running: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    has_client: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    listener_thread: ?std.Thread = null,

    mutex: BlockingMutex = .{},
    single_step: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    interrupt_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    breakpoints: std.AutoHashMap(u64, void),
    bp_count: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    watchpoints: std.ArrayList(Watchpoint) = std.ArrayList(Watchpoint).empty,
    wp_count: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    sw_patches: std.AutoHashMap(u64, SoftwareBreakpointPatch),
    wasm_bp_opcodes: std.AutoHashMap(u64, WasmBpPatch),
    patched_func_codes: std.AutoHashMap(u32, []u8),
    has_hw_watchpoint_traps: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    hw_watchpoints_armed_in_cpu: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    hw_regs: HardwareDebugRegisters = .{},
    regs_cache: [20]u64 = @splat(0),
    jit_reg_snapshot: ?[]u64 = null,
    /// Register context captured by a platform trap handler at a native
    /// stop (native_snapshot.zig); jit_reg_snapshot points here while
    /// that stop is in effect.
    jit_reg_storage: [20]u64 = @splat(0),
    jit_ctx_pending: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    interp_paused: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    pause_epoch: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    active_waiters: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    inspect_mutex: BlockingMutex = .{},
    active_interp_ptr: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    current_pc: AtomicU64 = AtomicU64.init(0),

    /// Native software breakpoint stop/step-over state (native_breakpoints.zig).
    native_bp_state: native_breakpoints.State = .{},

    pub fn init(allocator: std.mem.Allocator) !*GdbState {
        const self = try allocator.create(GdbState);
        self.* = .{
            .allocator = allocator,
            .breakpoints = std.AutoHashMap(u64, void).init(allocator),
            .sw_patches = std.AutoHashMap(u64, SoftwareBreakpointPatch).init(allocator),
            .wasm_bp_opcodes = std.AutoHashMap(u64, WasmBpPatch).init(allocator),
            .patched_func_codes = std.AutoHashMap(u32, []u8).init(allocator),
        };
        return self;
    }

    pub fn start(allocator: std.mem.Allocator, store: *vm.Store, port: u16) !*GdbState {
        const self = try init(allocator);
        errdefer self.deinit();
        self.store = store;
        try self.startServer(port);
        store.gdb_state = self;
        vm.traps.setCodeRetiredHook(self, native_breakpoints.codeRetiredHook);
        return self;
    }

    pub fn deinit(self: *GdbState) void {
        vm.traps.clearCodeRetiredHook(self);
        self.running.store(false, .release);
        const cfd = self.client_fd.load(.acquire);
        if (cfd >= 0) transport.netShutdown(@intCast(cfd));
        if (self.server_fd != transport.INVALID_HANDLE) transport.netShutdown(self.server_fd);
        if (self.listener_thread != null and self.port != 0) {
            if (transport.netSocket()) |dummy| {
                transport.netConnect127(dummy, self.port);
                transport.netClose(dummy);
            } else |_| {}
        }
        self.resumeExecution(false);
        if (self.listener_thread) |t| t.join();
        if (self.server_fd != transport.INVALID_HANDLE) transport.netClose(self.server_fd);
        while (true) {
            const waiters = self.active_waiters.load(.acquire);
            if (waiters == 0) break;
            _ = self.pause_epoch.fetchAdd(1, .acq_rel);
            futexWake(&self.pause_epoch, true);
            futexWait(&self.active_waiters, waiters);
        }
        var patch_it = self.sw_patches.valueIterator();
        while (patch_it.next()) |p| if (p.active) SoftwareBreakpointPatch.restoreNativeAddress(p) catch {};
        self.sw_patches.deinit();
        var code_it = self.patched_func_codes.valueIterator();
        while (code_it.next()) |buf| self.allocator.free(buf.*);
        self.patched_func_codes.deinit();
        self.wasm_bp_opcodes.deinit();
        self.breakpoints.deinit();
        self.watchpoints.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    fn resolveFuncAndPc(self: *const GdbState, bp_addr: u64) ?struct { func_addr: u32, pc: usize } {
        const st = self.store orelse return null;
        const hi: u32 = @intCast((bp_addr >> 32) & 0xFFFFFFFF);
        const lo: usize = @intCast(bp_addr & 0xFFFFFFFF);
        const inst_fn: u32 = if (st.active_instance) |inst| (if (inst.func_addrs.len > 0) inst.func_addrs[0] else 0) else 0;
        const func_addr: u32 = if (hi != 0) hi else inst_fn;
        if (func_addr >= st.funcs.items.len) return null;
        return switch (st.funcs.items[func_addr]) {
            .wasm => |w| if (lo < w.code.code.len) .{ .func_addr = func_addr, .pc = lo } else null,
            else => null,
        };
    }

    fn patchWasmBreakpointLocked(self: *GdbState, bp_addr: u64) !void {
        if (self.wasm_bp_opcodes.contains(bp_addr)) return;
        const target = self.resolveFuncAndPc(bp_addr) orelse return;
        const orig_slice = self.store.?.funcs.items[target.func_addr].wasm.code.code;
        const gop = try self.patched_func_codes.getOrPut(target.func_addr);
        if (!gop.found_existing) gop.value_ptr.* = try self.allocator.dupe(u8, orig_slice);
        const buf = gop.value_ptr.*;
        try self.wasm_bp_opcodes.put(bp_addr, .{ .func_addr = target.func_addr, .pc = target.pc, .orig_opcode = buf[target.pc] });
        buf[target.pc] = 0x00;
    }

    fn restoreWasmBreakpointLocked(self: *GdbState, bp_addr: u64) void {
        if (self.wasm_bp_opcodes.fetchRemove(bp_addr)) |kv| {
            if (self.patched_func_codes.get(kv.value.func_addr)) |buf| {
                if (kv.value.pc < buf.len) buf[kv.value.pc] = kv.value.orig_opcode;
            }
        }
    }

    pub fn getPatchedCode(self: *GdbState, func_addr: u32) ?[]const u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.patched_func_codes.get(func_addr);
    }

    pub fn resolvePatchedOpcode(self: *GdbState, func_addr: u32, pc: usize) ?u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.wasm_bp_opcodes.get((@as(u64, func_addr) << 32) | @as(u64, pc))) |e| return e.orig_opcode;
        if (self.wasm_bp_opcodes.get(@intCast(pc))) |e| if (e.func_addr == func_addr) return e.orig_opcode;
        return null;
    }

    pub fn getOriginalOpcode(self: *GdbState, bp_addr: u64) ?u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return if (self.wasm_bp_opcodes.get(bp_addr)) |e| e.orig_opcode else null;
    }

    pub fn addBreakpoint(self: *GdbState, pc: u64) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        try self.breakpoints.put(pc, {});
        errdefer _ = self.breakpoints.remove(pc);
        try self.patchWasmBreakpointLocked(pc);
        self.bp_count.store(self.breakpoints.count(), .release);
    }

    pub fn removeBreakpoint(self: *GdbState, pc: u64) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.restoreWasmBreakpointLocked(pc);
        _ = self.breakpoints.remove(pc);
        self.bp_count.store(self.breakpoints.count(), .release);
    }

    pub fn installNativeBreakpoint(self: *GdbState, native_addr: usize) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        try native_breakpoints.installLocked(self, native_addr);
    }

    pub fn removeNativeBreakpoint(self: *GdbState, native_addr: usize) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        try native_breakpoints.removeLocked(self, native_addr);
    }

    pub fn syncHostThreadDebugContext(self: *GdbState, thread_handle: usize) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.hw_regs.syncHardwareRegistersToHostThread(thread_handle) catch |err| {
            self.hw_watchpoints_armed_in_cpu.store(false, .release);
            self.has_hw_watchpoint_traps.store(false, .release);
            return err;
        };
        const has_wp = self.wp_count.load(.acquire) > 0 or self.hw_regs.hasActivePointsAtomic();
        self.has_hw_watchpoint_traps.store(thread_handle != 0, .release);
        self.hw_watchpoints_armed_in_cpu.store(thread_handle != 0 and has_wp, .release);
    }

    pub inline fn needsSoftwareWatchpointCheck(self: *const GdbState) bool {
        if (self.has_hw_watchpoint_traps.load(.acquire) and self.hw_watchpoints_armed_in_cpu.load(.acquire)) {
            return false;
        }
        return self.wp_count.load(.acquire) > 0 or self.hw_regs.hasActivePointsAtomic();
    }

    pub inline fn needsInstructionHook(self: *const GdbState) bool {
        return self.single_step.load(.acquire) or
            self.interrupt_requested.load(.acquire) or
            self.bp_count.load(.acquire) > 0;
    }

    pub fn setJitRegSnapshot(self: *GdbState, snapshot: ?[]u64) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.jit_reg_snapshot = snapshot;
    }

    pub fn resumeExecution(self: *GdbState, single_step_next: bool) void {
        native_snapshot.clear(self);
        const step = native_breakpoints.resumeStep(self, single_step_next);
        self.single_step.store(step, .release);
        self.interp_paused.store(false, .release);
        _ = self.pause_epoch.fetchAdd(1, .acq_rel);
        futexWake(&self.pause_epoch, true);
    }

    pub fn requestInterrupt(self: *GdbState) void {
        self.interrupt_requested.store(true, .release);
    }

    pub fn checkWatchpointHit(self: *GdbState, address: u64, size: usize, is_write: bool) ?u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        for (self.watchpoints.items) |wp| {
            const matches = switch (wp.kind) {
                .write => is_write,
                .read => !is_write,
                .access => true,
            };
            if (matches and HardwareDebugRegisters.rangesOverlap(address, size, wp.address, wp.size)) return wp.address;
        }
        if (self.hw_regs.isWatchpointRangeHit(address, size, is_write)) return address;
        return null;
    }

    pub fn acquireActiveInterp(self: *GdbState) ?*vm.Interpreter {
        self.inspect_mutex.lock();
        const ptr_val = self.active_interp_ptr.load(.acquire);
        if (ptr_val != 0 and self.running.load(.acquire) and self.interp_paused.load(.acquire)) return @ptrFromInt(ptr_val);
        self.inspect_mutex.unlock();
        return null;
    }

    pub fn releaseActiveInterp(self: *GdbState) void {
        self.inspect_mutex.unlock();
    }

    pub fn isHardwareDebugActive(self: *GdbState) bool {
        return self.needsInstructionHook() or self.wp_count.load(.acquire) > 0 or self.hw_regs.hasActivePointsAtomic();
    }

    fn waitUntilPausedClear(self: *GdbState, interp: ?*vm.Interpreter, pc: u64, msg: []const u8) void {
        _ = self.active_waiters.fetchAdd(1, .acq_rel);
        defer {
            self.inspect_mutex.lock();
            self.active_interp_ptr.store(0, .release);
            self.interp_paused.store(false, .release);
            self.inspect_mutex.unlock();
            const rem = self.active_waiters.fetchSub(1, .acq_rel) - 1;
            if (rem == 0) futexWake(&self.active_waiters, false);
        }
        if (!self.running.load(.acquire)) return;

        self.active_interp_ptr.store(if (interp) |i| @intFromPtr(i) else 0, .release);
        self.current_pc.store(pc, .release);
        self.interp_paused.store(true, .release);

        const cfd = self.client_fd.load(.acquire);
        if (cfd >= 0) self.sendPacketRaw(@intCast(cfd), msg);

        while (self.interp_paused.load(.acquire) and self.running.load(.acquire)) {
            const epoch = self.pause_epoch.load(.acquire);
            if (!self.interp_paused.load(.acquire) or !self.running.load(.acquire)) break;
            futexWait(&self.pause_epoch, epoch);
        }
    }

    fn matchWatchpointKindLocked(self: *const GdbState, addr: u64) ?registers.TrapKind {
        for (self.watchpoints.items) |wp| {
            if (HardwareDebugRegisters.rangesOverlap(addr, 1, wp.address, wp.size)) {
                return if (wp.kind == .write) .write_watchpoint else .access_watchpoint;
            }
        }
        if (self.hw_regs.isWatchpointRangeHit(addr, 1, false)) return .access_watchpoint;
        if (self.hw_regs.isWatchpointRangeHit(addr, 1, true)) return .write_watchpoint;
        return null;
    }

    pub fn handleHardwareException(self: *GdbState, interp: ?*vm.Interpreter, pc: u64, trap_code: u32, is_watchpoint: bool, fault_addr: u64) !void {
        return self.handleHardwareExceptionWithSiCode(interp, pc, trap_code, 0, is_watchpoint, fault_addr);
    }

    pub fn handleHardwareExceptionWithSiCode(self: *GdbState, interp: ?*vm.Interpreter, pc: u64, trap_code: u32, si_code: i32, is_watchpoint: bool, fault_addr: u64) !void {
        if (!self.has_client.load(.acquire)) return;
        const have_ctx = native_snapshot.takePending(self);
        const step_outcome = native_breakpoints.consumeStepOver(self, trap_code);
        if (step_outcome == .silent) return;
        const skip_patch_recognition = step_outcome == .report;
        var buf: [64]u8 = undefined;
        self.mutex.lock();
        var trap_info = self.hw_regs.mapHostTrap(trap_code, si_code, self.hw_regs.dr6, fault_addr);
        if (is_watchpoint) {
            trap_info = .{
                .signal = registers.SIGTRAP,
                .kind = self.matchWatchpointKindLocked(fault_addr) orelse .write_watchpoint,
                .fault_addr = fault_addr,
            };
        } else if (trap_info.kind == .hardware_breakpoint or
            (trap_code == registers.WIN_EXCEPTION_SINGLE_STEP and (self.hw_regs.dr6 & 0x400F) == 0 and !self.single_step.load(.acquire)))
        {
            if (self.matchWatchpointKindLocked(fault_addr)) |wp_kind| trap_info.kind = wp_kind;
        }
        self.mutex.unlock();
        const msg = switch (trap_info.kind) {
            .write_watchpoint => try std.fmt.bufPrint(&buf, "T{x:0>2}watch:{x};", .{ trap_info.signal, trap_info.fault_addr }),
            .access_watchpoint => try std.fmt.bufPrint(&buf, "T{x:0>2}awatch:{x};", .{ trap_info.signal, trap_info.fault_addr }),
            else => try std.fmt.bufPrint(&buf, "T{x:0>2}", .{trap_info.signal}),
        };
        var stop_pc = pc;
        if (!is_watchpoint and !skip_patch_recognition) {
            if (native_breakpoints.noteStop(self, pc)) |patch_addr| stop_pc = patch_addr;
        }
        if (have_ctx) native_snapshot.publish(self, stop_pc);
        self.waitUntilPausedClear(interp, stop_pc, msg);
    }

    pub fn triggerStop(self: *GdbState, interp: ?*vm.Interpreter, pc: u64, signal: u8) !void {
        if (!self.has_client.load(.acquire)) return;
        var buf: [32]u8 = undefined;
        self.waitUntilPausedClear(interp, pc, try std.fmt.bufPrint(&buf, "T{x:0>2}", .{signal}));
    }

    pub fn handleInstructionHook(self: *GdbState, interp: *anyopaque, pc: u64) !void {
        if (!self.needsInstructionHook()) return;
        const interp_typed: *vm.Interpreter = @ptrCast(@alignCast(interp));
        if (self.interrupt_requested.swap(false, .acq_rel)) {
            _ = self.single_step.swap(false, .acq_rel);
            try self.triggerStop(interp_typed, pc, registers.SIGINT);
            return;
        }
        var has_bp = false;
        if (self.bp_count.load(.acquire) > 0) {
            const composite_key = (@as(u64, interp_typed.func_addr) << 32) | pc;
            self.mutex.lock();
            has_bp = self.breakpoints.contains(pc) or self.breakpoints.contains(composite_key);
            self.mutex.unlock();
        }
        const was_step = self.single_step.swap(false, .acq_rel);
        if (was_step or has_bp) try self.triggerStop(interp_typed, pc, registers.SIGTRAP);
    }

    pub fn startServer(self: *GdbState, port: u16) !void {
        self.server_fd = try transport.netSocket();
        errdefer {
            transport.netClose(self.server_fd);
            self.server_fd = transport.INVALID_HANDLE;
        }
        try transport.netBind(self.server_fd, port);
        self.port = if (port == 0) transport.netGetSockPort(self.server_fd) else port;
        self.running.store(true, .release);
        self.listener_thread = try std.Thread.spawn(.{}, listenerLoop, .{self});
    }

    fn sendErr(self: *GdbState, fd: SocketHandle) void {
        self.sendPacketRaw(fd, "E01");
    }

    pub fn sendPacketRaw(self: *GdbState, fd: SocketHandle, data: []const u8) void {
        if (!self.has_client.load(.acquire)) return;
        var checksum: u8 = 0;
        for (data) |b| checksum +%= b;
        var buf: [4200]u8 = undefined;
        const pkt = std.fmt.bufPrint(&buf, "${s}#{x:0>2}", .{ data, checksum }) catch return;
        transport.netSendAll(fd, pkt) catch self.has_client.store(false, .release);
    }

    fn listenerLoop(self: *GdbState) void {
        while (self.running.load(.acquire)) {
            const ready = transport.netPollReadable(self.server_fd, 50) catch break;
            if (!self.running.load(.acquire)) break;
            if (!ready) continue;
            const client = transport.netAccept(self.server_fd) catch break;
            if (!self.running.load(.acquire)) {
                transport.netClose(client);
                break;
            }
            self.client_fd.store(@intCast(client), .release);
            self.has_client.store(true, .release);
            self.sendPacketRaw(client, "S05");
            self.commandLoop(client);
            self.native_bp_state = .{};
            transport.netClose(client);
            self.client_fd.store(-1, .release);
            self.has_client.store(false, .release);
        }
    }

    fn parseHexNibble(ch: u8) ?u8 {
        return switch (ch) {
            '0'...'9' => ch - '0',
            'a'...'f' => ch - 'a' + 10,
            'A'...'F' => ch - 'A' + 10,
            else => null,
        };
    }

    fn parseHexByte(s: []const u8) ?u8 {
        if (s.len < 2) return null;
        return ((parseHexNibble(s[0]) orelse return null) << 4) | (parseHexNibble(s[1]) orelse return null);
    }

    fn isCommandWithinLimit(cmd: []const u8) bool {
        if (cmd.len == 0) return true;
        return switch (cmd[0]) {
            '?', 'g' => cmd.len == 1,
            'G' => cmd.len <= 1 + 20 * 16,
            'c', 's' => cmd.len <= 20,
            'H', 'T', 'D' => cmd.len <= 32,
            'Z', 'z', 'm' => cmd.len <= 64,
            'q', 'v' => cmd.len <= 512,
            'M' => cmd.len <= 4096,
            else => cmd.len <= 256,
        };
    }

    fn commandLoop(self: *GdbState, fd: SocketHandle) void {
        var cmd_buf: [4096]u8 = undefined;
        var state: RspParserState = .idle;
        var len: usize = 0;
        var overflow = false;
        var drain_count: usize = 0;
        var calc_checksum: u8 = 0;
        var chk_hi: u8 = 0;
        while (self.running.load(.acquire) and self.has_client.load(.acquire)) {
            const ready = transport.netPollReadable(fd, 50) catch break;
            if (!self.running.load(.acquire) or !self.has_client.load(.acquire)) break;
            if (!ready) continue;
            const b = transport.netRecvByte(fd) catch break;
            if (b == '$') {
                len = 0;
                overflow = false;
                drain_count = 0;
                calc_checksum = 0;
                state = .reading_payload;
                continue;
            }
            switch (state) {
                .idle => if (b == 0x03) {
                    if (self.interp_paused.load(.acquire)) self.sendPacketRaw(fd, "T02") else self.requestInterrupt();
                },
                .reading_payload, .overflow_drain => if (b == '#') {
                    state = .reading_csum_hi;
                } else {
                    calc_checksum +%= b;
                    if (state == .reading_payload and len < cmd_buf.len) {
                        cmd_buf[len] = b;
                        len += 1;
                    } else {
                        overflow = true;
                        state = .overflow_drain;
                        drain_count += 1;
                        if (drain_count > 65536) {
                            state = .idle;
                            self.sendErr(fd);
                        }
                    }
                },
                .reading_csum_hi => {
                    chk_hi = b;
                    state = .reading_csum_lo;
                },
                .reading_csum_lo => {
                    state = .idle;
                    const hi = parseHexNibble(chk_hi);
                    const lo = parseHexNibble(b);
                    if (hi == null or lo == null or ((hi.? << 4) | lo.?) != calc_checksum) {
                        transport.netSendAll(fd, "-") catch {};
                        continue;
                    }
                    transport.netSendAll(fd, "+") catch {};
                    if (overflow or !isCommandWithinLimit(cmd_buf[0..len])) self.sendErr(fd) else self.handleCommand(fd, cmd_buf[0..len]) catch self.sendErr(fd);
                },
            }
        }
        self.has_client.store(false, .release);
    }

    fn handleCommand(self: *GdbState, fd: SocketHandle, cmd: []const u8) !void {
        if (cmd.len == 0) return self.sendPacketRaw(fd, "");
        switch (cmd[0]) {
            '?' => self.sendPacketRaw(fd, if (self.interp_paused.load(.acquire)) "T05" else "S05"),
            'g' => if (cmd.len != 1) self.sendErr(fd) else self.handleReadRegisters(fd),
            'G' => self.handleWriteRegisters(fd, cmd[1..]),
            'm' => self.handleReadMemory(fd, cmd[1..]),
            'M' => self.handleWriteMemory(fd, cmd[1..]),
            'c', 's' => self.handleContinueOrStep(fd, cmd[1..], cmd[0] == 's'),
            'v' => self.handleVCommand(fd, cmd),
            'Z', 'z' => try self.handlePointOp(fd, cmd, cmd[0] == 'Z'),
            'q' => self.handleQueryCommand(fd, cmd),
            'H' => if (cmd.len < 3 or (cmd[1] != 'g' and cmd[1] != 'c')) self.sendErr(fd) else self.sendPacketRaw(fd, if (thread_info.isThreadValid(self, cmd[2..])) "OK" else "E01"),
            'T' => if (cmd.len < 2) self.sendErr(fd) else self.sendPacketRaw(fd, if (thread_info.isThreadValid(self, cmd[1..])) "OK" else "E01"),
            'D' => {
                self.sendPacketRaw(fd, "OK");
                self.has_client.store(false, .release);
                self.resumeExecution(false);
            },
            else => self.sendPacketRaw(fd, ""),
        }
    }

    fn handleContinueOrStep(self: *GdbState, fd: SocketHandle, arg: []const u8, single_step: bool) void {
        if (arg.len > 0) {
            const target_pc = std.fmt.parseInt(u64, arg, 16) catch return self.sendErr(fd);
            self.current_pc.store(target_pc, .release);
            if (self.acquireActiveInterp()) |interp| {
                defer self.releaseActiveInterp();
                if (std.math.cast(usize, target_pc)) |pc_usize| interp.current_pc = pc_usize;
            }
        }
        self.resumeExecution(single_step);
    }

    fn handleVCommand(self: *GdbState, fd: SocketHandle, cmd: []const u8) void {
        if (std.mem.eql(u8, cmd, "vCont?")) return self.sendPacketRaw(fd, "vCont;c;s");
        if (std.mem.startsWith(u8, cmd, "vCont;c")) return self.resumeExecution(false);
        if (std.mem.startsWith(u8, cmd, "vCont;s")) return self.resumeExecution(true);
        self.sendPacketRaw(fd, "");
    }

    fn parsePointArgs(rest: []const u8) ?struct { addr: u64, len: usize } {
        var it = std.mem.splitScalar(u8, rest, ',');
        const addr_str = it.next() orelse return null;
        const len_str = it.next() orelse return null;
        if (addr_str.len == 0 or len_str.len == 0 or it.next() != null) return null;
        return .{
            .addr = std.fmt.parseInt(u64, addr_str, 16) catch return null,
            .len = std.fmt.parseInt(usize, len_str, 16) catch return null,
        };
    }

    fn handlePointOp(self: *GdbState, fd: SocketHandle, cmd: []const u8, insert: bool) !void {
        if (cmd.len < 5 or cmd[2] != ',') return self.sendErr(fd);
        const parsed = parsePointArgs(cmd[3..]) orelse return self.sendErr(fd);
        self.mutex.lock();
        defer self.mutex.unlock();
        switch (cmd[1]) {
            '0' => {
                if (insert) {
                    // Discrimination order: a registered JIT code region
                    // first. Native addresses never enter the wasm
                    // breakpoint map: its escape check matches on the high
                    // key bits, which a native pointer could collide with.
                    if (vm.traps.isPcInCodeRegions(@intCast(parsed.addr))) {
                        try native_breakpoints.installLocked(self, @intCast(parsed.addr));
                    } else {
                        try self.breakpoints.put(parsed.addr, {});
                        errdefer _ = self.breakpoints.remove(parsed.addr);
                        try self.patchWasmBreakpointLocked(parsed.addr);
                    }
                } else if (self.sw_patches.contains(parsed.addr) or vm.traps.isPcInCodeRegions(@intCast(parsed.addr))) {
                    // Record first: a still-planted patch always takes the
                    // native route. The region check also covers a patch
                    // whose record retirement already dropped while its
                    // region lives on.
                    try native_breakpoints.removeLocked(self, @intCast(parsed.addr));
                } else {
                    self.restoreWasmBreakpointLocked(parsed.addr);
                    _ = self.breakpoints.remove(parsed.addr);
                }
                self.bp_count.store(self.breakpoints.count(), .release);
            },
            '1' => if (insert) {
                _ = self.hw_regs.setHardwareBreakpoint(parsed.addr) catch return self.sendErr(fd);
            } else self.hw_regs.clearHardwarePoint(parsed.addr),
            '2', '3', '4' => if (insert) {
                if (parsed.len == 0) return self.sendErr(fd);
                const kind: WatchpointKind = switch (cmd[1]) {
                    '2' => .write,
                    '3' => .read,
                    else => .access,
                };
                _ = self.hw_regs.setHardwareWatchpoint(parsed.addr, parsed.len, kind == .write) catch return self.sendErr(fd);
                try self.watchpoints.append(self.allocator, .{ .address = parsed.addr, .size = parsed.len, .kind = kind });
                self.wp_count.store(self.watchpoints.items.len, .release);
                self.hw_watchpoints_armed_in_cpu.store(false, .release);
            } else {
                self.hw_regs.clearHardwarePoint(parsed.addr);
                var idx: usize = self.watchpoints.items.len;
                while (idx > 0) {
                    idx -= 1;
                    if (self.watchpoints.items[idx].address == parsed.addr) _ = self.watchpoints.orderedRemove(idx);
                }
                self.wp_count.store(self.watchpoints.items.len, .release);
                if (self.watchpoints.items.len == 0 and !self.hw_regs.hasActivePoints()) self.hw_watchpoints_armed_in_cpu.store(false, .release);
            },
            else => return self.sendPacketRaw(fd, ""),
        }
        self.sendPacketRaw(fd, "OK");
    }

    fn handleQueryCommand(self: *GdbState, fd: SocketHandle, cmd: []const u8) void {
        if (std.mem.startsWith(u8, cmd, "qSupported")) return self.sendPacketRaw(fd, "PacketSize=1000;swbreak+;hwbreak+;vContSupported+");
        if (std.mem.startsWith(u8, cmd, "qAttached")) return self.sendPacketRaw(fd, "1");
        if (std.mem.eql(u8, cmd, "qC")) return self.sendPacketRaw(fd, "QC1");
        if (std.mem.eql(u8, cmd, "qfThreadInfo")) return thread_info.handleThreadInfoQuery(self, fd);
        if (std.mem.eql(u8, cmd, "qsThreadInfo")) return self.sendPacketRaw(fd, "l");
        self.sendPacketRaw(fd, "");
    }

    fn valueToU64(loc: types.Value) u64 {
        return switch (loc) {
            .i32 => |v| @intCast(@as(u32, @bitCast(v))),
            .i64 => |v| @bitCast(v),
            .f32 => |v| @intCast(@as(u32, @bitCast(v))),
            .f64 => |v| @bitCast(v),
            .v128 => |v| @intCast(v & 0xFFFFFFFFFFFFFFFF),
            .funcref, .externref => |v| v orelse 0,
            .anyref, .eqref, .structref, .arrayref => |v| if (v) |p| @intFromPtr(p) else 0,
            .contref => |v| if (v) |p| @intFromPtr(p) else 0,
            .i31ref => |v| v,
        };
    }

    fn writeU64ToValue(loc: *types.Value, raw: u64) void {
        switch (loc.*) {
            .i32 => loc.* = .{ .i32 = @bitCast(@as(u32, @truncate(raw))) },
            .i64 => loc.* = .{ .i64 = @bitCast(raw) },
            .f32 => loc.* = .{ .f32 = @bitCast(@as(u32, @truncate(raw))) },
            .f64 => loc.* = .{ .f64 = @bitCast(raw) },
            .i31ref => loc.* = .{ .i31ref = @truncate(raw) },
            else => {},
        }
    }

    fn decodeHexBytes(hex: []const u8, out: []u8) bool {
        if (hex.len != out.len * 2) return false;
        for (out, 0..) |*dst, i| dst.* = parseHexByte(hex[i * 2 .. i * 2 + 2]) orelse return false;
        return true;
    }

    fn handleReadRegisters(self: *GdbState, fd: SocketHandle) void {
        var reg_data: [1024]u8 = undefined;
        var h_pos: usize = 0;
        self.mutex.lock();
        var regs: [20]u64 = self.regs_cache;
        const has_jit_snap = self.jit_reg_snapshot != null;
        if (self.jit_reg_snapshot) |snap| @memcpy(regs[0..@min(snap.len, regs.len)], snap[0..@min(snap.len, regs.len)]);
        self.mutex.unlock();

        const pc = self.current_pc.load(.acquire);
        if (!has_jit_snap) {
            regs[0] = pc;
            regs[16] = pc;
        } else if (pc != 0) regs[16] = pc;
        if (self.acquireActiveInterp()) |interp| {
            defer self.releaseActiveInterp();
            regs[0] = pc;
            regs[16] = pc;
            regs[1] = interp.stack.values.items.len;
            regs[2] = interp.frame_stack.frames.items.len;
            if (interp.frame_stack.frames.items.len > 0) {
                const fr = interp.frame_stack.frames.items[interp.frame_stack.frames.items.len - 1];
                for (fr.locals, 0..) |loc, idx| {
                    if (idx + 3 >= 16) break;
                    regs[idx + 3] = valueToU64(loc);
                }
            }
        }
        for (regs) |r| {
            for (std.mem.asBytes(&r)) |b| {
                const bh = std.fmt.bufPrint(reg_data[h_pos..], "{x:0>2}", .{b}) catch break;
                h_pos += bh.len;
            }
        }
        self.sendPacketRaw(fd, reg_data[0..h_pos]);
    }

    fn handleWriteRegisters(self: *GdbState, fd: SocketHandle, hex_data: []const u8) void {
        if (hex_data.len == 0 or hex_data.len % 16 != 0 or hex_data.len > 20 * 16) return self.sendErr(fd);
        const reg_count = hex_data.len / 16;
        var decoded: [20]u64 = @splat(0);
        for (0..reg_count) |r_idx| {
            var bytes: [8]u8 = undefined;
            if (!decodeHexBytes(hex_data[r_idx * 16 .. (r_idx + 1) * 16], &bytes)) return self.sendErr(fd);
            decoded[r_idx] = std.mem.readInt(u64, &bytes, .little);
        }
        const old_pc = self.current_pc.load(.acquire);
        const new_pc = if (reg_count > 16 and decoded[16] != old_pc) decoded[16] else decoded[0];
        self.mutex.lock();
        for (0..reg_count) |i| self.regs_cache[i] = decoded[i];
        self.regs_cache[0] = new_pc;
        self.regs_cache[16] = new_pc;
        if (self.jit_reg_snapshot) |snap| {
            const n = @min(reg_count, snap.len);
            @memcpy(snap[0..n], decoded[0..n]);
            if (snap.len > 16) snap[16] = new_pc;
        }
        self.mutex.unlock();
        self.current_pc.store(new_pc, .release);
        if (self.acquireActiveInterp()) |interp| {
            defer self.releaseActiveInterp();
            if (std.math.cast(usize, new_pc)) |pc_usize| interp.current_pc = pc_usize;
            if (interp.frame_stack.frames.items.len > 0) {
                const fr = interp.frame_stack.frames.items[interp.frame_stack.frames.items.len - 1];
                for (fr.locals, 0..) |*loc, idx| {
                    if (idx + 3 >= reg_count or idx + 3 >= 16) break;
                    writeU64ToValue(loc, decoded[idx + 3]);
                }
            }
        }
        self.sendPacketRaw(fd, "OK");
    }

    fn getGuestMemSlice(interp: *vm.Interpreter, addr: u64, len: usize) ?[]u8 {
        const mem = interp.getMemory(0) catch return null;
        const a = std.math.cast(usize, addr) orelse return null;
        const end_a = std.math.add(usize, a, len) catch return null;
        return if (end_a <= mem.data.len) mem.data[a..end_a] else null;
    }

    fn handleReadMemory(self: *GdbState, fd: SocketHandle, args: []const u8) void {
        const parsed = parsePointArgs(args) orelse return self.sendErr(fd);
        var hex_buf: [4096]u8 = undefined;
        if (parsed.len > hex_buf.len / 2) return self.sendErr(fd);
        var tmp: [2048]u8 = undefined;
        const bytes: []const u8 = blk: {
            if (native_breakpoints.readCodeBytes(self, parsed.addr, tmp[0..parsed.len])) break :blk tmp[0..parsed.len];
            const interp = self.acquireActiveInterp() orelse return self.sendErr(fd);
            defer self.releaseActiveInterp();
            const slice = getGuestMemSlice(interp, parsed.addr, parsed.len) orelse return self.sendErr(fd);
            @memcpy(tmp[0..parsed.len], slice);
            break :blk tmp[0..parsed.len];
        };
        var hp: usize = 0;
        for (bytes) |b| {
            const bh = std.fmt.bufPrint(hex_buf[hp..], "{x:0>2}", .{b}) catch return self.sendErr(fd);
            hp += bh.len;
        }
        self.sendPacketRaw(fd, hex_buf[0..hp]);
    }

    fn handleWriteMemory(self: *GdbState, fd: SocketHandle, args: []const u8) void {
        var it = std.mem.splitScalar(u8, args, ':');
        const header = it.next() orelse return self.sendErr(fd);
        const hex_bytes = it.next() orelse return self.sendErr(fd);
        if (it.next() != null) return self.sendErr(fd);
        const parsed = parsePointArgs(header) orelse return self.sendErr(fd);
        if (parsed.len > 2048 or hex_bytes.len != parsed.len * 2) return self.sendErr(fd);
        var tmp: [2048]u8 = undefined;
        if (!decodeHexBytes(hex_bytes, tmp[0..parsed.len])) return self.sendErr(fd);
        if (native_breakpoints.writeCodeBytes(self, parsed.addr, tmp[0..parsed.len])) return self.sendPacketRaw(fd, "OK");
        {
            const interp = self.acquireActiveInterp() orelse return self.sendErr(fd);
            defer self.releaseActiveInterp();
            const slice = getGuestMemSlice(interp, parsed.addr, parsed.len) orelse return self.sendErr(fd);
            @memcpy(slice, tmp[0..parsed.len]);
        }
        self.sendPacketRaw(fd, "OK");
    }
};

pub const GdbHandle = ?*GdbState;
