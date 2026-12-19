//! store_metrics.zig — Store runtime metrics counters

pub const Metrics = struct {
    const AtomicU64 = @import("../../sync/atomic64.zig").AtomicU64;

    instr_count: AtomicU64 = AtomicU64.init(0),
    call_count: AtomicU64 = AtomicU64.init(0),
    memory_growth_count: AtomicU64 = AtomicU64.init(0),
    trap_count: AtomicU64 = AtomicU64.init(0),
    jit_ic_hits: AtomicU64 = AtomicU64.init(0),
    jit_ic_misses: AtomicU64 = AtomicU64.init(0),
    jit_devirt_hits: AtomicU64 = AtomicU64.init(0),
    jit_trampoline_hits: AtomicU64 = AtomicU64.init(0),

    /// Concurrent Background JIT Compilation
    bg_jit_jobs_enqueued: AtomicU64 = AtomicU64.init(0),
    bg_jit_jobs_completed: AtomicU64 = AtomicU64.init(0),
    bg_jit_jobs_dropped: AtomicU64 = AtomicU64.init(0),
    bg_jit_jobs_failed: AtomicU64 = AtomicU64.init(0),
    bg_jit_total_compile_ns: AtomicU64 = AtomicU64.init(0),

    pub fn incInstr(self: *Metrics) void {
        _ = self.instr_count.fetchAdd(1, .monotonic);
    }
    pub fn incCall(self: *Metrics) void {
        _ = self.call_count.fetchAdd(1, .monotonic);
    }
    pub fn incJitIcHit(self: *Metrics) void {
        _ = self.jit_ic_hits.fetchAdd(1, .monotonic);
    }
    pub fn incJitIcMiss(self: *Metrics) void {
        _ = self.jit_ic_misses.fetchAdd(1, .monotonic);
    }
    pub fn incJitDevirtHit(self: *Metrics) void {
        _ = self.jit_devirt_hits.fetchAdd(1, .monotonic);
    }
    pub fn incJitTrampolineHit(self: *Metrics) void {
        _ = self.jit_trampoline_hits.fetchAdd(1, .monotonic);
    }
    pub fn incBgJitEnqueued(self: *Metrics) void {
        _ = self.bg_jit_jobs_enqueued.fetchAdd(1, .monotonic);
    }
    pub fn incBgJitCompleted(self: *Metrics, compile_ns: u64) void {
        _ = self.bg_jit_jobs_completed.fetchAdd(1, .monotonic);
        _ = self.bg_jit_total_compile_ns.fetchAdd(compile_ns, .monotonic);
    }
    pub fn incBgJitDropped(self: *Metrics) void {
        _ = self.bg_jit_jobs_dropped.fetchAdd(1, .monotonic);
    }
    pub fn incBgJitFailed(self: *Metrics) void {
        _ = self.bg_jit_jobs_failed.fetchAdd(1, .monotonic);
    }
};
