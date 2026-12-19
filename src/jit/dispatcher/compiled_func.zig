const disp = @import("../dispatcher.zig");
const gc_sp = @import("../gc_statepoints.zig");

const JitTier = disp.JitTier;

/// Compiled entry of a JIT function in cache.
pub const JitCompiledFunc = struct {
    pub const JitExceptionTableEntry = struct {
        start_offset: usize,
        end_offset: usize,
        landing_pad_offset: usize,
        tag_idx: ?u32,
    };

    /// Function start offset inside JIT buffer
    code_offset: usize,
    /// Generated code size
    code_size: usize,
    /// Prolog size in bytes (for Windows SEH)
    prolog_size: u8 = 0,
    /// Corresponding WASM function index
    func_idx: u32,
    /// Parameter count
    num_params: u8,
    /// Returns a result
    has_return: bool,
    tier: JitTier = .baseline,
    opt_ptr: ?[*]u8 = null,
    exception_table: []const JitExceptionTableEntry = &.{},
    ic_index_offset: u32 = 0,
    neuro_embedding: [64]i8 = @splat(0),
    has_neuro_embedding: bool = false,
    is_lazy: bool = false,
    /// GC statepoint sites emitted in this function's code and the
    /// root locations they share (GC Phase 2); empty when the
    /// function has no allocation statepoints.
    gc_statepoints: []const gc_sp.GcStatepointSite = &.{},
    gc_root_locations: []const gc_sp.GcRootLocation = &.{},
};
