const std = @import("std");
const build_options = @import("build_options");

/// Comptime Feature Stripper Substrate:
/// Dead-code elimination engine driven by Zig `comptime` build flags,
/// enabling static stripping of unused WASM 3.0 proposals for minimal binary footprint on IoT.
pub const ComptimeFeatureConfig = struct {
    enable_gc: bool = true,
    enable_simd: bool = true,
    enable_threads: bool = true,
    enable_exception_handling: bool = true,
};

pub const ComptimeFeatureStripper = struct {
    config: ComptimeFeatureConfig = .{},

    pub fn isSimdEnabled() bool {
        if (@hasDecl(build_options, "enable_simd")) {
            return build_options.enable_simd;
        }
        return true;
    }

    pub fn isThreadsEnabled() bool {
        if (@hasDecl(build_options, "enable_threads")) {
            return build_options.enable_threads;
        }
        return true;
    }

    pub fn isGcEnabled() bool {
        if (@hasDecl(build_options, "enable_gc")) {
            return build_options.enable_gc;
        }
        return true;
    }

    pub fn isEhEnabled() bool {
        if (@hasDecl(build_options, "enable_eh")) {
            return build_options.enable_eh;
        }
        return true;
    }

    pub fn isProposalEnabled(comptime proposal_name: []const u8) bool {
        if (comptime std.mem.eql(u8, proposal_name, "gc")) {
            return isGcEnabled();
        } else if (comptime std.mem.eql(u8, proposal_name, "simd")) {
            return isSimdEnabled();
        } else if (comptime std.mem.eql(u8, proposal_name, "threads")) {
            return isThreadsEnabled();
        } else if (comptime std.mem.eql(u8, proposal_name, "eh")) {
            return isEhEnabled();
        }
        return true;
    }
};
