const std = @import("std");
const builtin = @import("builtin");
const telemetry = @import("../debug/telemetry.zig");
const fx = @import("stack_switching_fx.zig");

pub const CpuFiberRegisters = fx.CpuFiberRegisters;
pub const BenchmarkResult = fx.FiberSwitchBenchmark.BenchmarkResult;

/// Cooperative JIT-to-JIT fiber context switch.
/// Unlike `switchFiberContext`, the JIT register allocator explicitly spills or
/// clobbers live registers across managed `suspend`/`resume` boundaries, so only
/// stack pointer (`rsp`/`sp`) and continuation resume address (`rip`/`pc`) are swapped.
pub inline fn switchFiberContextFast(from: *CpuFiberRegisters, to: *const CpuFiberRegisters) void {
    if (comptime builtin.cpu.arch == .x86_64) {
        asm volatile (
            \\ movq %%rsp, (%%rcx)
            \\ leaq 1f(%%rip), %%rax
            \\ movq %%rax, 8(%%rcx)
            \\ movq (%%rdx), %%rsp
            \\ jmpq *8(%%rdx)
            \\ 1:
            :
            : [from] "{rcx}" (from),
              [to] "{rdx}" (to),
            : .{
              .rax = true,
              .rbx = true,
              .rsi = true,
              .rdi = true,
              .r8 = true,
              .r9 = true,
              .r10 = true,
              .r11 = true,
              .r12 = true,
              .r13 = true,
              .r14 = true,
              .r15 = true,
              .cc = true,
              .memory = true,
            });
    } else if (comptime builtin.cpu.arch == .aarch64) {
        asm volatile (
            \\ mov x9, sp
            \\ str x9, [%[from], #0]
            \\ adr x9, 1f
            \\ str x9, [%[from], #8]
            \\ ldr x9, [%[to], #0]
            \\ mov sp, x9
            \\ ldr x16, [%[to], #8]
            \\ br x16
            \\ 1:
            :
            : [from] "{x0}" (from),
              [to] "{x1}" (to),
            : .{
              .x9 = true,
              .x10 = true,
              .x11 = true,
              .x12 = true,
              .x13 = true,
              .x14 = true,
              .x15 = true,
              .x16 = true,
              .x17 = true,
              .x19 = true,
              .x20 = true,
              .x21 = true,
              .x22 = true,
              .x23 = true,
              .x24 = true,
              .x25 = true,
              .x26 = true,
              .x27 = true,
              .x28 = true,
              .x30 = true,
              .nzcv = true,
              .memory = true,
            });
    } else if (comptime builtin.cpu.arch == .riscv64) {
        asm volatile (
            \\ sd sp, 0(%[from])
            \\ lla t0, 1f
            \\ sd t0, 8(%[from])
            \\ ld sp, 0(%[to])
            \\ ld t1, 8(%[to])
            \\ jr t1
            \\ 1:
            :
            : [from] "{a0}" (from),
              [to] "{a1}" (to),
            : .{
              .x1 = true,
              .x5 = true,
              .x6 = true,
              .x7 = true,
              .x9 = true,
              .x12 = true,
              .x13 = true,
              .x14 = true,
              .x15 = true,
              .x16 = true,
              .x17 = true,
              .x18 = true,
              .x19 = true,
              .x20 = true,
              .x21 = true,
              .x22 = true,
              .x23 = true,
              .x24 = true,
              .x25 = true,
              .x26 = true,
              .x27 = true,
              .x28 = true,
              .x29 = true,
              .x30 = true,
              .x31 = true,
              .memory = true,
            });
    } else {
        @panic("switchFiberContextFast is not supported on this CPU architecture");
    }
}

fn benchmarkFastFiberLoop() callconv(.naked) void {
    if (comptime builtin.cpu.arch == .x86_64) {
        // Expects rcx = &host_regs, rdx = &fiber_regs from switchFiberContextFast
        asm volatile (
            \\ 1:
            \\ movq %%rsp, (%%rdx)
            \\ leaq 2f(%%rip), %%rax
            \\ movq %%rax, 8(%%rdx)
            \\ movq (%%rcx), %%rsp
            \\ jmpq *8(%%rcx)
            \\ 2:
            \\ jmp 1b
        );
    } else if (comptime builtin.cpu.arch == .aarch64) {
        // Expects x0 = &host_regs, x1 = &fiber_regs from switchFiberContextFast
        asm volatile (
            \\ 1:
            \\ mov x9, sp
            \\ str x9, [x1, #0]
            \\ adr x9, 2f
            \\ str x9, [x1, #8]
            \\ ldr x9, [x0, #0]
            \\ mov sp, x9
            \\ ldr x16, [x0, #8]
            \\ br x16
            \\ 2:
            \\ b 1b
        );
    } else if (comptime builtin.cpu.arch == .riscv64) {
        // Expects a0 = &host_regs, a1 = &fiber_regs from switchFiberContextFast
        asm volatile (
            \\ 1:
            \\ sd sp, 0(a1)
            \\ lla t0, 2f
            \\ sd t0, 8(a1)
            \\ ld sp, 0(a0)
            \\ ld t1, 8(a0)
            \\ jr t1
            \\ 2:
            \\ j 1b
        );
    } else {
        @panic("benchmarkFastFiberLoop is not supported on this CPU architecture");
    }
}

inline fn noopFastSwitchStub(from: *CpuFiberRegisters, to: *const CpuFiberRegisters) void {
    if (comptime builtin.cpu.arch == .x86_64) {
        asm volatile (""
            :
            : [from] "{rcx}" (from),
              [to] "{rdx}" (to),
            : .{
              .rax = true,
              .rbx = true,
              .rsi = true,
              .rdi = true,
              .r8 = true,
              .r9 = true,
              .r10 = true,
              .r11 = true,
              .r12 = true,
              .r13 = true,
              .r14 = true,
              .r15 = true,
              .cc = true,
              .memory = true,
            });
    } else if (comptime builtin.cpu.arch == .aarch64) {
        asm volatile (""
            :
            : [from] "{x0}" (from),
              [to] "{x1}" (to),
            : .{
              .x9 = true,
              .x10 = true,
              .x11 = true,
              .x12 = true,
              .x13 = true,
              .x14 = true,
              .x15 = true,
              .x16 = true,
              .x17 = true,
              .x19 = true,
              .x20 = true,
              .x21 = true,
              .x22 = true,
              .x23 = true,
              .x24 = true,
              .x25 = true,
              .x26 = true,
              .x27 = true,
              .x28 = true,
              .x30 = true,
              .nzcv = true,
              .memory = true,
            });
    } else if (comptime builtin.cpu.arch == .riscv64) {
        asm volatile (""
            :
            : [from] "{a0}" (from),
              [to] "{a1}" (to),
            : .{
              .x1 = true,
              .x5 = true,
              .x6 = true,
              .x7 = true,
              .x9 = true,
              .x12 = true,
              .x13 = true,
              .x14 = true,
              .x15 = true,
              .x16 = true,
              .x17 = true,
              .x18 = true,
              .x19 = true,
              .x20 = true,
              .x21 = true,
              .x22 = true,
              .x23 = true,
              .x24 = true,
              .x25 = true,
              .x26 = true,
              .x27 = true,
              .x28 = true,
              .x29 = true,
              .x30 = true,
              .x31 = true,
              .memory = true,
            });
    } else {
        std.mem.doNotOptimizeAway(from);
        std.mem.doNotOptimizeAway(to);
    }
}

/// Measures cooperative JIT-to-JIT fast fiber switch latency with serialized hardware counters and noop calibration.
pub fn measureFastJitSwitchLatency(
    host_regs: *CpuFiberRegisters,
    fiber_regs: *CpuFiberRegisters,
    fiber_stack: []align(16) u8,
) BenchmarkResult {
    const iterations: u64 = 100_000;
    const warmup_iterations: u64 = 2_000;
    const total_switches = iterations * 2;

    const stack_low = @intFromPtr(fiber_stack.ptr);
    const stack_top = stack_low + fiber_stack.len;
    const aligned_sp = if (comptime builtin.cpu.arch == .x86_64)
        ((stack_top - 64) & ~@as(usize, 15)) - 8
    else
        (stack_top - 64) & ~@as(usize, 15);

    fiber_regs.* = .{
        .rsp = aligned_sp,
        .rip = @intFromPtr(&benchmarkFastFiberLoop),
        .teb_stack_base = stack_top,
        .teb_stack_limit = stack_low,
        .teb_dealloc_stack = stack_low,
    };
    host_regs.* = .{};

    var w: u64 = 0;
    while (w < warmup_iterations) : (w += 1) {
        noopFastSwitchStub(host_regs, fiber_regs);
        noopFastSwitchStub(fiber_regs, host_regs);
    }
    w = 0;
    while (w < warmup_iterations) : (w += 1) {
        switchFiberContextFast(host_regs, fiber_regs);
    }

    const cal_c_start = fx.FiberSwitchBenchmark.readHardwareCounter();
    var i: u64 = 0;
    while (i < iterations) : (i += 1) {
        noopFastSwitchStub(host_regs, fiber_regs);
        noopFastSwitchStub(fiber_regs, host_regs);
    }
    const cal_c_end = fx.FiberSwitchBenchmark.readHardwareCounter();
    const cal_cycles = if (cal_c_end > cal_c_start) cal_c_end - cal_c_start else 0;

    const c_start = fx.FiberSwitchBenchmark.readHardwareCounter();
    i = 0;
    while (i < iterations) : (i += 1) {
        switchFiberContextFast(host_regs, fiber_regs);
    }
    const c_end = fx.FiberSwitchBenchmark.readHardwareCounter();
    const raw_cycles = if (c_end > c_start) c_end - c_start else 1;

    const net_cycles = if (raw_cycles > cal_cycles) raw_cycles - cal_cycles else raw_cycles;

    const cal_t_start = telemetry.getNsTimestamp();
    i = 0;
    while (i < iterations) : (i += 1) {
        noopFastSwitchStub(host_regs, fiber_regs);
        noopFastSwitchStub(fiber_regs, host_regs);
    }
    const cal_t_end = telemetry.getNsTimestamp();
    const cal_ns = if (cal_t_end > cal_t_start) cal_t_end - cal_t_start else 0;

    const t_start = telemetry.getNsTimestamp();
    i = 0;
    while (i < iterations) : (i += 1) {
        switchFiberContextFast(host_regs, fiber_regs);
    }
    const t_end = telemetry.getNsTimestamp();
    const raw_ns = if (t_end > t_start) t_end - t_start else 1;

    const net_ns = if (raw_ns > cal_ns) raw_ns - cal_ns else raw_ns;

    return .{
        .cycles_per_switch = @max(1, net_cycles / total_switches),
        .raw_cycles_per_switch = @max(1, raw_cycles / total_switches),
        .overhead_cycles_per_switch = cal_cycles / total_switches,
        .ns_per_switch = @as(f64, @floatFromInt(net_ns)) / @as(f64, @floatFromInt(total_switches)),
    };
}
