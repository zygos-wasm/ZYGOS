const std = @import("std");
pub const smt_export = @import("smt_export.zig");
pub const formal_verifier_z3 = @import("formal_verifier_z3.zig");
pub const SmtExporter = smt_export.SmtExporter;
pub const FormalVerifierZ3 = formal_verifier_z3.FormalVerifierZ3;

pub const VerificationResult = enum {
    proved_valid,
    counter_example_found,
    solver_timeout,
};

/// Formal Verification Dispatcher Substrate:
/// Connects SSA IR compilation graphs to SMT-LIB2 theorem prover pipelines for mathematical verification.
pub const FormalVerificationDispatcher = struct {
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) FormalVerificationDispatcher {
        return .{ .allocator = allocator };
    }

    /// Emits SMT-LIB2 assertions for bounds checking invariant verification
    pub fn emitBoundsCheckAssertion(self: FormalVerificationDispatcher, index_reg: u32, bound_limit: u32) ![]u8 {
        var buf = std.ArrayList(u8).empty;
        errdefer buf.deinit(self.allocator);
        try buf.appendSlice(self.allocator, "(assert (bvult ");
        var num_buf: [16]u8 = undefined;
        const reg_str = try std.fmt.bufPrint(&num_buf, "r{d}", .{index_reg});
        try buf.appendSlice(self.allocator, reg_str);
        try buf.appendSlice(self.allocator, " ");
        const bound_str = try std.fmt.bufPrint(&num_buf, "#x{x:0>8}", .{bound_limit});
        try buf.appendSlice(self.allocator, bound_str);
        try buf.appendSlice(self.allocator, "))\n");
        return buf.toOwnedSlice(self.allocator);
    }
};

pub const JitFormalVerifier = struct {
    allocator: std.mem.Allocator,
    z3_verifier: FormalVerifierZ3,

    pub fn init(allocator: std.mem.Allocator) JitFormalVerifier {
        return .{
            .allocator = allocator,
            .z3_verifier = FormalVerifierZ3.init(allocator),
        };
    }

    pub fn verifySemanticsPreserved(self: *JitFormalVerifier, cfg1: anytype, cfg2: anytype) bool {
        const proof = self.z3_verifier.proveEquivalence(cfg1, cfg2) catch return false;
        return proof.provedByAnyParty();
    }
};
