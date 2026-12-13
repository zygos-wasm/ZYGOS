const std = @import("std");
pub const goldilocks = @import("goldilocks.zig");
pub const wasm_trace_vm = @import("wasm_trace_vm.zig");
pub const fri = @import("fri.zig");
pub const stark_types = @import("stark_types.zig");

pub const Fp = goldilocks.Fp;
pub const Fp2 = goldilocks.Fp2;
pub const FRI_BLOWUP: usize = stark_types.FRI_BLOWUP;

pub fn freeSliceGroup(comptime T: type, allocator: std.mem.Allocator, slices: []const []T) void {
    for (slices) |s| allocator.free(s);
}

pub fn extendColsFp(
    comptime N: usize,
    allocator: std.mem.Allocator,
    cols: *const [N][]Fp,
    shift: Fp,
) ![N][]Fp {
    var out: [N][]Fp = undefined;
    try goldilocks.extendColsParallel(Fp, allocator, cols, &out, FRI_BLOWUP, shift);
    return out;
}

pub fn extendColsFp2(
    comptime N: usize,
    allocator: std.mem.Allocator,
    cols: *const [N][]Fp2,
    shift: Fp,
) ![N][]Fp2 {
    var out: [N][]Fp2 = undefined;
    try goldilocks.extendColsParallel(Fp2, allocator, cols, &out, FRI_BLOWUP, shift);
    return out;
}

pub fn evalFpColsOod(
    allocator: std.mem.Allocator,
    cols: []const []const Fp,
    domain_len: usize,
    z: Fp2,
    zw: Fp2,
    curr_out: []Fp2,
    next_out: ?[]Fp2,
) !void {
    try goldilocks.evalColsOodParallel(Fp, allocator, cols, domain_len, z, zw, curr_out, next_out);
}

pub fn evalFp2ColsOod(
    allocator: std.mem.Allocator,
    cols: []const []const Fp2,
    domain_len: usize,
    z: Fp2,
    zw: Fp2,
    curr_out: []Fp2,
    next_out: ?[]Fp2,
) !void {
    try goldilocks.evalColsOodParallel(Fp2, allocator, cols, domain_len, z, zw, curr_out, next_out);
}

pub fn evalQuotientChunksOod(
    allocator: std.mem.Allocator,
    q_ldes: *const [4][]Fp2,
    domain_len: usize,
    z: Fp2,
    shift: Fp,
) ![4]Fp2 {
    const buf = try allocator.alloc(Fp2, domain_len);
    defer allocator.free(buf);
    const inv_shift = shift.inv();
    var out: [4]Fp2 = undefined;
    for (0..4) |c| {
        for (0..domain_len) |j| buf[j] = q_ldes[c][j * FRI_BLOWUP];
        goldilocks.inttInPlaceFp2(buf);
        var factor = Fp.ONE;
        for (0..domain_len) |k| {
            buf[k] = buf[k].mulFp(factor);
            factor = factor.mul(inv_shift);
        }
        out[c] = goldilocks.evalExtPolyAtFp2(buf, z);
    }
    return out;
}

pub fn toConstSlicesFp(comptime N: usize, cols: *const [N][]Fp) [N][]const Fp {
    var out: [N][]const Fp = undefined;
    for (0..N) |i| out[i] = cols[i];
    return out;
}

pub fn toConstSlicesFp2(comptime N: usize, cols: *const [N][]Fp2) [N][]const Fp2 {
    var out: [N][]const Fp2 = undefined;
    for (0..N) |i| out[i] = cols[i];
    return out;
}

pub const RecorderOracle = struct {
    allocator: std.mem.Allocator,
    tables: *const [4][]const Fp2,
    pts: *[4]?[]usize,

    pub fn queryTablePoints(
        self: @This(),
        alloc: std.mem.Allocator,
        ti: usize,
        _: usize,
        q_pts: []const usize,
    ) ![]Fp2 {
        if (ti >= 4) return error.InvalidStarkProof;
        if (self.pts[ti] == null) self.pts[ti] = try self.allocator.dupe(usize, q_pts);
        const out = try alloc.alloc(Fp2, q_pts.len);
        for (q_pts, 0..) |pt, i| out[i] = self.tables[ti][pt];
        return out;
    }
};

pub const ProverOptions = struct {
    fri_config: fri.FriConfig = stark_types.friConfig(),
    max_trace_steps: usize = wasm_trace_vm.MAX_TRACE_STEPS,
};
