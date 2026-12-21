const std = @import("std");
const builtin = @import("builtin");
const atomic64 = @import("../sync/atomic64.zig");
pub const amx_capability = @import("amx_capability.zig");
const AtomicU64 = atomic64.AtomicU64;

/// Hardware Inference Acceleration Target
pub const ExecutionTarget = enum {
    cpu_scalar,
    x86_sse2_simd,
    x86_avx2_simd,
    x86_avx512_vnni,
    x86_intel_amx,
    arm_neon_dotprod,
    apple_amx_metal,
    onnx_runtime,
    tensorrt,
    openvino,
};

/// Tensor Data Types
pub const TensorDataType = enum(u32) {
    fp32 = 1,
    fp16 = 2,
    int8 = 3,
    int4 = 4,
    int32 = 5,
    bf16 = 6,
};

/// Multidimensional Tensor Shape and Strides Descriptor (Up to 8 Dimensions)
pub const TensorShape = struct {
    dims: [8]u32 = @splat(0),
    rank: usize = 0,

    pub fn init(dimensions: []const u32) TensorShape {
        var s = TensorShape{ .rank = @min(dimensions.len, 8) };
        for (0..s.rank) |i| {
            s.dims[i] = dimensions[i];
        }
        return s;
    }

    pub fn totalElements(self: TensorShape) usize {
        const r = @min(self.rank, 8);
        if (r == 0) return 0;
        var count: usize = 1;
        for (0..r) |i| {
            count = std.math.mul(usize, count, self.dims[i]) catch return 0;
        }
        return count;
    }

    pub fn computeStrides(self: TensorShape, strides: *[8]usize) void {
        const r = @min(self.rank, 8);
        if (r == 0) return;
        strides[r - 1] = 1;
        var i = r - 1;
        while (i > 0) {
            i -= 1;
            strides[i] = std.math.mul(usize, strides[i + 1], self.dims[i + 1]) catch 0;
        }
    }
};

/// Tensor Dimension & Buffer Descriptor
pub const WasiNnTensor = struct {
    shape: TensorShape = .{},
    dimensions: [8]u32 = @splat(0),
    dim_count: usize = 0,
    data_type: TensorDataType = .fp32,
    data_bytes: []u8,

    pub fn init(dimensions_slice: []const u32, data_type: TensorDataType, bytes: []u8) WasiNnTensor {
        var res = WasiNnTensor{
            .shape = TensorShape.init(dimensions_slice),
            .dim_count = @min(dimensions_slice.len, 8),
            .data_type = data_type,
            .data_bytes = bytes,
        };
        for (0..res.dim_count) |i| {
            res.dimensions[i] = dimensions_slice[i];
        }
        return res;
    }

    pub fn getElementCount(self: WasiNnTensor) usize {
        if (self.shape.rank > 0) return self.shape.totalElements();
        const dcount = @min(self.dim_count, 8);
        if (dcount == 0) return 0;
        var count: usize = 1;
        for (0..dcount) |i| {
            count = std.math.mul(usize, count, self.dimensions[i]) catch return 0;
        }
        return count;
    }
};

pub const JitOperatorFusor = struct {
    pub fn fuseMatMulAddRelu(a: []const f32, b: []const f32, bias: f32, out_relu: []f32) void {
        const len = @min(out_relu.len, @min(a.len, b.len));
        for (0..len) |i| {
            const v = (a[i] * b[i]) + bias;
            out_relu[i] = if (v > 0) v else 0;
        }
    }
    pub fn fuseGemmSilu(a: []const f32, b: []const f32, bias: f32, out_silu: []f32) void {
        const len = @min(out_silu.len, @min(a.len, b.len));
        for (0..len) |i| {
            const v = (a[i] * b[i]) + bias;
            const sig = 1.0 / (1.0 + std.math.exp(-v));
            out_silu[i] = v * sig;
        }
    }
};

/// Apple Silicon AMX/Metal Matrix Multiplication Accelerator.
///
/// Attempts macOS `Accelerate.framework` (`cblas_sgemm`, which dispatches to Apple AMX silicon
/// on M-series hardware) first, falling back cleanly to `MultidimensionalTensorOps.gemm` when absent.
pub const AppleAmxAccelerator = struct {
    pub fn executeAmxMatMul(m: usize, k: usize, n: usize, a: []const f32, b: []const f32, c: []f32) void {
        if (comptime builtin.os.tag == .macos) {
            if (tryAccelerateSgemm(m, k, n, a, b, c)) return;
        }
        MultidimensionalTensorOps.gemm(m, n, k, a, b, c, null);
    }

    fn tryAccelerateSgemm(m: usize, k: usize, n: usize, a: []const f32, b: []const f32, c: []f32) bool {
        var lib = std.DynLib.open("/System/Library/Frameworks/Accelerate.framework/Accelerate") catch return false;
        defer lib.close();
        const CblasSgemmFn = *const fn (c_int, c_int, c_int, c_int, c_int, c_int, f32, [*]const f32, c_int, [*]const f32, c_int, f32, [*]f32, c_int) callconv(.c) void;
        const sgemm = lib.lookup(CblasSgemmFn, "cblas_sgemm") orelse return false;
        const mi = std.math.cast(c_int, m) orelse return false;
        const ni = std.math.cast(c_int, n) orelse return false;
        const ki = std.math.cast(c_int, k) orelse return false;
        if (mi <= 0 or ni <= 0 or ki <= 0) return false;
        if (a.len < m * k or b.len < k * n or c.len < m * n) return false;
        sgemm(101, 111, 111, mi, ni, ki, 1.0, a.ptr, ki, b.ptr, ni, 0.0, c.ptr, ni);
        return true;
    }
};

pub const Avx512VnniEmitter = struct {
    fn encodeEvexVnni(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, opcode: u8, dst: u8, src1: u8, src2: u8) !void {
        const r_bit: u8 = if ((dst & 8) != 0) 0 else 0x80;
        const x_bit: u8 = if ((src2 & 16) != 0) 0 else 0x40;
        const b_bit: u8 = if ((src2 & 8) != 0) 0 else 0x20;
        const rp_bit: u8 = if ((dst & 16) != 0) 0 else 0x10;
        const p0: u8 = r_bit | x_bit | b_bit | rp_bit | 0x02;
        const vvvv: u8 = (~src1) & 0x0F;
        const p1: u8 = (vvvv << 3) | 0x05;
        const vp_bit: u8 = if ((src1 & 16) != 0) 0 else 0x08;
        const p2: u8 = 0x40 | vp_bit;
        const modrm: u8 = 0xC0 | ((dst & 7) << 3) | (src2 & 7);
        try buf.appendSlice(allocator, &[_]u8{ 0x62, p0, p1, p2, opcode, modrm });
    }

    pub fn emitVpdpbusd(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, dst: u8, src1: u8, src2: u8) !void {
        try encodeEvexVnni(buf, allocator, 0x50, dst, src1, src2);
    }

    pub fn emitVpdpwssd(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, dst: u8, src1: u8, src2: u8) !void {
        try encodeEvexVnni(buf, allocator, 0x52, dst, src1, src2);
    }
};

pub const ArmDotProductEmitter = struct {
    pub fn emitSdot(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, rd: u8, rn: u8, rm: u8) !void {
        const word: u32 = 0x4E809400 |
            (@as(u32, rm & 31) << 16) |
            (@as(u32, rn & 31) << 5) |
            @as(u32, rd & 31);
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, word, .little);
        try buf.appendSlice(allocator, &bytes);
    }
};

/// Intel AMX (Advanced Matrix Extensions) TMM Tile Configuration (64 bytes, 64-byte aligned).
/// The field offsets are the architectural TILECFG layout (Intel SDM,
/// LDTILECFG): colsb at byte 16, rows at byte 48, and every reserved
/// byte zero. An image that places the row counts anywhere else is an
/// invalid configuration, and LDTILECFG faults on it with #GP.
pub const AmxTileConfig = extern struct {
    palette_id: u8 align(64) = 1,
    start_row: u8 = 0,
    reserved: [14]u8 = @splat(0),
    colsb: [8]u16 = @splat(0), // bytes per row for tiles 0..7 (up to 64 bytes)
    reserved2: [16]u8 = @splat(0),
    rows: [8]u8 = @splat(0), // number of rows for tiles 0..7 (up to 16 rows)
    reserved3: [8]u8 = @splat(0),
};

/// Intel AMX Acceleration Engine
pub const IntelAmxEngine = struct {
    pub const ARCH_GET_XCOMP_PERM: c_int = 0x1022;
    pub const ARCH_REQ_XCOMP_PERM: c_int = 0x1023;
    pub const XFEATURE_XTILECFG: c_ulong = 17;
    pub const XFEATURE_XTILEDATA: c_ulong = 18;

    pub const CpuFeatures = amx_capability.CpuFeatures;
    pub const Capability = amx_capability.Capability;

    /// Raw CPUID predicate for AMX-TILE only. This is one layer of the
    /// capability decision, never a licence to execute AMX instructions;
    /// `hardwarePathUsable` is the gate for that.
    pub fn isAmxSupported() bool {
        return amx_capability.detectCpuFeatures().tile;
    }

    /// True when every capability layer the AMX instructions need is
    /// present on this host (CPU features, OS-enabled tile state and OS
    /// permission; see `amx_capability.Capability.usable`).
    pub fn hardwarePathUsable() bool {
        return amx_capability.detect().usable();
    }

    /// Requests kernel permission for AMX instructions via Linux arch_prctl
    pub fn enableAmxPermission() bool {
        return amx_capability.requestOsPermission();
    }

    extern fn zygosAmxLoadTileConfig(config: *const AmxTileConfig) callconv(.c) void;
    extern fn zygosAmxReleaseTiles() callconv(.c) void;
    extern fn zygosAmxBf16GemmTile(
        a_bf16: *const anyopaque,
        stride_a: usize,
        b_vnni_bf16: *const anyopaque,
        stride_b: usize,
        c_f32: *anyopaque,
        stride_c: usize,
    ) callconv(.c) void;

    fn f32ToBf16(val: f32) u16 {
        const bits: u32 = @bitCast(val);
        const lsb: u32 = (bits >> 16) & 1;
        const rounded = bits +% 0x7FFF +% lsb;
        return @truncate(rounded >> 16);
    }

    /// Loads 64-byte tile configuration using ldtilecfg. Gated on the
    /// full capability decision: the instruction faults when the OS has
    /// not enabled tile state, whatever CPUID advertises.
    pub fn loadTileConfig(config: *const AmxTileConfig) void {
        if (comptime builtin.cpu.arch == .x86_64) {
            if (hardwarePathUsable()) {
                zygosAmxLoadTileConfig(config);
            }
        }
    }

    /// Tile config load for a caller that already holds a usable
    /// capability decision for this call.
    fn loadTileConfigUnchecked(config: *const AmxTileConfig) void {
        if (comptime builtin.cpu.arch == .x86_64) {
            zygosAmxLoadTileConfig(config);
        }
    }

    /// Releases tile registers using tilerelease
    pub fn releaseTiles() void {
        if (comptime builtin.cpu.arch == .x86_64) {
            if (hardwarePathUsable()) {
                zygosAmxReleaseTiles();
            }
        }
    }

    /// Tile release for a caller that already holds a usable capability
    /// decision for this call.
    fn releaseTilesUnchecked() void {
        if (comptime builtin.cpu.arch == .x86_64) {
            zygosAmxReleaseTiles();
        }
    }

    fn gemmBuffersValid(
        m: usize,
        n: usize,
        k: usize,
        a: []align(1) const f32,
        b: []align(1) const f32,
        c: []align(1) const f32,
        bias: ?[]align(1) const f32,
    ) bool {
        if (m == 0 or n == 0) return false;
        const a_need = std.math.mul(usize, m, k) catch return false;
        const b_need = std.math.mul(usize, k, n) catch return false;
        const c_need = std.math.mul(usize, m, n) catch return false;
        if (a.len < a_need or b.len < b_need or c.len < c_need) return false;
        if (bias) |bs| {
            if (bs.len < n) return false;
        }
        return true;
    }

    /// Executes tiled matrix multiplication using AMX TMM registers or tiled microkernel fallback
    pub fn executeAmxGemm(
        m: usize,
        n: usize,
        k: usize,
        a: []align(1) const f32,
        b: []align(1) const f32,
        c: []align(1) f32,
        bias: ?[]align(1) const f32,
    ) void {
        executeAmxGemmWithCapability(amx_capability.detect(), m, n, k, a, b, c, bias);
    }

    /// `executeAmxGemm` under an explicit capability decision. The AMX
    /// instructions (ldtilecfg, the tile GEMM, tilerelease) execute only
    /// when `cap` is usable; otherwise the tiled scalar fallback below
    /// computes the result and no AMX instruction is issued.
    pub fn executeAmxGemmWithCapability(
        cap: Capability,
        m: usize,
        n: usize,
        k: usize,
        a: []align(1) const f32,
        b: []align(1) const f32,
        c: []align(1) f32,
        bias: ?[]align(1) const f32,
    ) void {
        if (!gemmBuffersValid(m, n, k, a, b, c, bias)) return;

        // Tiled block GEMM computation: C = A * B + bias (executes hardware tdpbf16ps when OS grants XTILEDATA)
        const block_m = 16;
        const block_n = 16;
        const block_k = 16;
        const use_hw_amx = cap.usable() and k > 0;
        if (use_hw_amx and comptime builtin.cpu.arch == .x86_64) {
            var tile_cfg = AmxTileConfig{};
            // Tile 0 (C accumulator): 16 rows, 64 bytes (16x16 f32)
            tile_cfg.rows[0] = 16;
            tile_cfg.colsb[0] = 64;
            // Tile 1 (A operand): 16 rows, 64 bytes
            tile_cfg.rows[1] = 16;
            tile_cfg.colsb[1] = 64;
            // Tile 2 (B operand): 16 rows, 64 bytes
            tile_cfg.rows[2] = 16;
            tile_cfg.colsb[2] = 64;

            loadTileConfigUnchecked(&tile_cfg);
            defer releaseTilesUnchecked();
            var i_hw: usize = 0;
            while (i_hw < m) : (i_hw += block_m) {
                const imax = @min(i_hw + block_m, m);
                var j_hw: usize = 0;
                while (j_hw < n) : (j_hw += block_n) {
                    const jmax = @min(j_hw + block_n, n);
                    var c_tile: [16 * 16]f32 align(64) = @splat(0.0);
                    for (0..(imax - i_hw)) |ri| {
                        for (0..(jmax - j_hw)) |ci| {
                            c_tile[ri * 16 + ci] = if (bias) |bs| bs[j_hw + ci] else 0.0;
                        }
                    }
                    var kk: usize = 0;
                    while (kk < k) : (kk += 32) {
                        const kmax = @min(kk + 32, k);
                        var a_tile: [16 * 32]u16 align(64) = @splat(0);
                        var b_tile: [16 * 32]u16 align(64) = @splat(0);
                        for (0..(imax - i_hw)) |ri| {
                            for (0..(kmax - kk)) |ki| {
                                a_tile[ri * 32 + ki] = f32ToBf16(a[(i_hw + ri) * k + (kk + ki)]);
                            }
                        }
                        for (0..(kmax - kk)) |ki| {
                            for (0..(jmax - j_hw)) |ci| {
                                b_tile[(ki >> 1) * 32 + (ci * 2) + (ki & 1)] = f32ToBf16(b[(kk + ki) * n + (j_hw + ci)]);
                            }
                        }
                        zygosAmxBf16GemmTile(&a_tile, 64, &b_tile, 64, &c_tile, 64);
                    }
                    for (0..(imax - i_hw)) |ri| {
                        for (0..(jmax - j_hw)) |ci| {
                            c[(i_hw + ri) * n + (j_hw + ci)] = c_tile[ri * 16 + ci];
                        }
                    }
                }
            }
            return;
        }

        var i: usize = 0;
        while (i < m) : (i += block_m) {
            const imax = @min(i + block_m, m);
            var j: usize = 0;
            while (j < n) : (j += block_n) {
                const jmax = @min(j + block_n, n);
                if (k == 0) {
                    var ii = i;
                    while (ii < imax) : (ii += 1) {
                        var jj = j;
                        while (jj < jmax) : (jj += 1) {
                            c[ii * n + jj] = if (bias) |bs| bs[jj] else 0.0;
                        }
                    }
                    continue;
                }
                var kk: usize = 0;
                while (kk < k) : (kk += block_k) {
                    const kmax = @min(kk + block_k, k);

                    var ii = i;
                    while (ii < imax) : (ii += 1) {
                        var jj = j;
                        while (jj < jmax) : (jj += 1) {
                            var sum: f32 = 0.0;
                            var k_idx = kk;
                            while (k_idx < kmax) : (k_idx += 1) {
                                sum += a[ii * k + k_idx] * b[k_idx * n + jj];
                            }
                            if (kk == 0) {
                                const b_val = if (bias) |bs| bs[jj] else 0.0;
                                c[ii * n + jj] = sum + b_val;
                            } else {
                                c[ii * n + jj] += sum;
                            }
                        }
                    }
                }
            }
        }
    }
};

/// Multidimensional Tensor Math Operations (GEMM, Conv2D, Activations)
pub const MultidimensionalTensorOps = struct {
    /// General Matrix Multiply: C = A * B + bias
    pub fn gemm(
        m: usize,
        n: usize,
        k: usize,
        a: []align(1) const f32,
        b: []align(1) const f32,
        c: []align(1) f32,
        bias: ?[]align(1) const f32,
    ) void {
        if (!IntelAmxEngine.gemmBuffersValid(m, n, k, a, b, c, bias)) return;
        if (IntelAmxEngine.hardwarePathUsable()) {
            IntelAmxEngine.executeAmxGemm(m, n, k, a, b, c, bias);
            return;
        }

        var i: usize = 0;
        while (i < m) : (i += 1) {
            var j: usize = 0;
            while (j + 8 <= n) : (j += 8) {
                var acc: @Vector(8, f32) = if (bias) |bs| blk: {
                    var bv: [8]f32 = undefined;
                    inline for (0..8) |lane| bv[lane] = bs[j + lane];
                    break :blk bv;
                } else @splat(0.0);
                var p: usize = 0;
                while (p < k) : (p += 1) {
                    const av: @Vector(8, f32) = @splat(a[i * k + p]);
                    var bv: [8]f32 = undefined;
                    inline for (0..8) |lane| bv[lane] = b[p * n + j + lane];
                    acc += av * @as(@Vector(8, f32), bv);
                }
                const res: [8]f32 = acc;
                inline for (0..8) |lane| c[i * n + j + lane] = res[lane];
            }
            while (j < n) : (j += 1) {
                var sum: f32 = if (bias) |bs| bs[j] else 0.0;
                var p: usize = 0;
                while (p < k) : (p += 1) {
                    sum += a[i * k + p] * b[p * n + j];
                }
                c[i * n + j] = sum;
            }
        }
    }

    /// 2D Convolution: input [N, C_in, H, W], weight [C_out, C_in, K_h, K_w], output [N, C_out, H_out, W_out]
    pub fn conv2d(
        batch: usize,
        c_in: usize,
        h_in: usize,
        w_in: usize,
        c_out: usize,
        k_h: usize,
        k_w: usize,
        input: []const f32,
        weight: []const f32,
        output: []f32,
    ) void {
        if (batch == 0 or c_in == 0 or c_out == 0 or k_h == 0 or k_w == 0) return;
        if (h_in < k_h or w_in < k_w) return;
        const h_out = h_in - k_h + 1;
        const w_out = w_in - k_w + 1;

        const in_plane = std.math.mul(usize, h_in, w_in) catch return;
        const in_batch = std.math.mul(usize, c_in, in_plane) catch return;
        const in_need = std.math.mul(usize, batch, in_batch) catch return;

        const wt_k = std.math.mul(usize, k_h, k_w) catch return;
        const wt_cin = std.math.mul(usize, c_in, wt_k) catch return;
        const wt_need = std.math.mul(usize, c_out, wt_cin) catch return;

        const out_plane = std.math.mul(usize, h_out, w_out) catch return;
        const out_batch = std.math.mul(usize, c_out, out_plane) catch return;
        const out_need = std.math.mul(usize, batch, out_batch) catch return;

        if (input.len < in_need or weight.len < wt_need or output.len < out_need) return;

        var b: usize = 0;
        while (b < batch) : (b += 1) {
            var co: usize = 0;
            while (co < c_out) : (co += 1) {
                var ho: usize = 0;
                while (ho < h_out) : (ho += 1) {
                    var wo: usize = 0;
                    while (wo < w_out) : (wo += 1) {
                        var sum: f32 = 0.0;
                        var ci: usize = 0;
                        while (ci < c_in) : (ci += 1) {
                            var kh: usize = 0;
                            while (kh < k_h) : (kh += 1) {
                                var kw: usize = 0;
                                while (kw < k_w) : (kw += 1) {
                                    const in_idx = ((b * c_in + ci) * h_in + (ho + kh)) * w_in + (wo + kw);
                                    const wt_idx = ((co * c_in + ci) * k_h + kh) * k_w + kw;
                                    sum += input[in_idx] * weight[wt_idx];
                                }
                            }
                        }
                        const out_idx = ((b * c_out + co) * h_out + ho) * w_out + wo;
                        output[out_idx] = sum;
                    }
                }
            }
        }
    }

    /// SiLU / Swish Activation: x * sigmoid(x)
    pub fn silu(data: []align(1) f32) void {
        for (data) |*x| {
            const sig = 1.0 / (1.0 + std.math.exp(-x.*));
            x.* = x.* * sig;
        }
    }

    /// Epilogue activation applied by `fuseGemm` to each reduced element.
    pub const Activation = enum {
        none,
        silu,
        relu,
    };

    /// Number of times `fuseGemm` passed buffer validation and executed.
    /// Read by tests to prove the fused path ran; a call rejected by the
    /// shared buffer validation does not count, matching `gemm`, which
    /// also returns without writing in that case.
    pub var fused_gemm_dispatches: AtomicU64 = .init(0);

    /// Fused GEMM + epilogue: out = act(A * B + bias) in a single pass.
    ///
    /// Each output element is reduced over k and the activation is
    /// applied to the accumulator before the store, so the pre-activation
    /// matrix is never materialized. The accumulator starts from the bias
    /// element (or zero) and adds products in ascending k order, the same
    /// order `gemm` uses on its scalar path, so results there match
    /// `gemm` followed by the matching in-place activation bit for bit.
    /// Unlike `gemm`, this kernel never takes the AMX tiled path.
    pub fn fuseGemm(
        m: usize,
        n: usize,
        k: usize,
        a: []align(1) const f32,
        b: []align(1) const f32,
        bias: ?[]align(1) const f32,
        activation: Activation,
        out: []align(1) f32,
    ) void {
        if (!IntelAmxEngine.gemmBuffersValid(m, n, k, a, b, out, bias)) return;
        _ = fused_gemm_dispatches.fetchAdd(1, .monotonic);

        var i: usize = 0;
        while (i < m) : (i += 1) {
            var j: usize = 0;
            while (j < n) : (j += 1) {
                var acc: f32 = if (bias) |bs| bs[j] else 0.0;
                var p: usize = 0;
                while (p < k) : (p += 1) {
                    acc += a[i * k + p] * b[p * n + j];
                }
                out[i * n + j] = switch (activation) {
                    .none => acc,
                    .silu => acc * (1.0 / (1.0 + std.math.exp(-acc))),
                    .relu => if (acc > 0) acc else 0,
                };
            }
        }
    }

    /// Softmax activation across the last dimension
    pub fn softmax(data: []align(1) f32, rows: usize, cols: usize) void {
        if (rows == 0 or cols == 0) return;
        const total = std.math.mul(usize, rows, cols) catch return;
        if (data.len < total) return;

        var r: usize = 0;
        while (r < rows) : (r += 1) {
            const slice = data[r * cols .. (r + 1) * cols];
            var max_val: f32 = slice[0];
            for (slice[1..]) |v| {
                if (!std.math.isNan(v) and (std.math.isNan(max_val) or v > max_val)) {
                    max_val = v;
                }
            }
            if (std.math.isNan(max_val)) {
                @memset(slice, 0.0);
                continue;
            }
            var sum: f32 = 0.0;
            for (slice) |*v| {
                if (std.math.isNan(v.*)) {
                    v.* = 0.0;
                } else {
                    v.* = std.math.exp(v.* - max_val);
                    sum += v.*;
                }
            }
            if (sum > 0.0 and std.math.isFinite(sum)) {
                for (slice) |*v| {
                    v.* /= sum;
                }
            }
        }
    }
};

/// 64-Byte Cache-Line Aligned Memory Allocator for NPU/GPU
pub const AlignedVectorAllocator = struct {
    pub const ALIGNMENT: usize = 64;

    pub fn allocAligned(allocator: std.mem.Allocator, size: usize) ![]align(ALIGNMENT) u8 {
        return try allocator.alignedAlloc(u8, .fromByteUnits(ALIGNMENT), size);
    }

    pub fn freeAligned(allocator: std.mem.Allocator, slice: []align(ALIGNMENT) u8) void {
        allocator.free(slice);
    }
};

/// Dynamic Weight Quantizer Engine (FP32 -> FP16 / INT8 / INT4 Packed)
pub const WeightQuantizer = struct {
    pub fn quantizeFp32ToInt8(weights_fp32: []const f32, out_int8: []i8, scale: f32) void {
        if (!std.math.isFinite(scale) or scale <= 0.0) return;
        const count = @min(weights_fp32.len, out_int8.len);
        for (0..count) |i| {
            const w = weights_fp32[i];
            const clamped = if (std.math.isNan(w)) 0.0 else std.math.clamp(w / scale, -128.0, 127.0);
            const val = @as(i32, @intFromFloat(@round(clamped)));
            out_int8[i] = @intCast(val);
        }
    }

    pub fn quantizeFp32ToFp16(weights_fp32: []const f32, out_fp16: []u16) void {
        const count = @min(weights_fp32.len, out_fp16.len);
        for (0..count) |i| {
            out_fp16[i] = @bitCast(@as(f16, @floatCast(weights_fp32[i])));
        }
    }

    fn quantizeInt4Nibble(w: f32, scale: f32) u8 {
        const clamped = if (std.math.isNan(w)) 0.0 else std.math.clamp(w / scale, -8.0, 7.0);
        return @intCast(@as(i32, @intFromFloat(@round(clamped))) & 0x0F);
    }

    pub fn quantizeFp32ToInt4Packed(weights_fp32: []const f32, out_int4_packed: []u8, scale: f32) void {
        if (!std.math.isFinite(scale) or scale <= 0.0) return;
        var idx: usize = 0;
        while (idx + 1 < weights_fp32.len and idx / 2 < out_int4_packed.len) : (idx += 2) {
            const w1 = quantizeInt4Nibble(weights_fp32[idx], scale);
            const w2 = quantizeInt4Nibble(weights_fp32[idx + 1], scale);
            out_int4_packed[idx / 2] = (w1 << 4) | w2;
        }
        if (idx < weights_fp32.len and idx / 2 < out_int4_packed.len) {
            const w1 = quantizeInt4Nibble(weights_fp32[idx], scale);
            out_int4_packed[idx / 2] = w1 << 4;
        }
    }
};

/// Quantization Precision Modes
pub const QuantizationMode = enum {
    fp32,
    fp16,
    int8,
    int4_packed,
};

/// `wasi:nn` Subsystem Graph Interface
pub const WasiNnGraph = struct {
    target: ExecutionTarget,
    quantization: QuantizationMode,
    allocator: std.mem.Allocator,
    weights: ?[]f32 = null,
    bias: ?[]f32 = null,
    model_loaded: bool = false,

    pub fn init(allocator: std.mem.Allocator, target: ExecutionTarget, quant: QuantizationMode) !WasiNnGraph {
        return .{
            .target = target,
            .quantization = quant,
            .allocator = allocator,
            .weights = null,
            .bias = null,
            .model_loaded = false,
        };
    }

    pub fn deinit(self: *WasiNnGraph) void {
        if (self.weights) |w| self.allocator.free(w);
        if (self.bias) |b| self.allocator.free(b);
        self.weights = null;
        self.bias = null;
        self.model_loaded = false;
    }

    pub fn loadModel(self: *WasiNnGraph, weights: []const f32, bias: ?[]const f32) !void {
        if (self.weights) |w| {
            self.allocator.free(w);
            self.weights = null;
        }
        if (self.bias) |b| {
            self.allocator.free(b);
            self.bias = null;
        }
        self.model_loaded = false;

        const new_weights = try self.allocator.dupe(f32, weights);
        errdefer self.allocator.free(new_weights);
        const new_bias = if (bias) |b| try self.allocator.dupe(f32, b) else null;

        self.weights = new_weights;
        self.bias = new_bias;
        self.model_loaded = true;
    }

    pub fn computeInference(self: WasiNnGraph, input_tensor: []const f32, output_tensor: []f32) !void {
        if (!self.model_loaded or self.weights == null) {
            return error.BackendUnavailable;
        }

        const weights = self.weights.?;
        const m: usize = 1;
        const k: usize = input_tensor.len;
        const n: usize = output_tensor.len;

        const needed = std.math.mul(usize, k, n) catch return error.InferenceFailed;
        if (weights.len < needed) {
            return error.InferenceFailed;
        }
        if (self.bias) |bs| {
            if (bs.len < n) return error.InferenceFailed;
        }

        // Dispatch hardware-specific paths first before SIMD/tiled CPU fallback
        switch (self.target) {
            .x86_intel_amx => IntelAmxEngine.executeAmxGemm(m, n, k, input_tensor, weights, output_tensor, self.bias),
            .apple_amx_metal => {
                AppleAmxAccelerator.executeAmxMatMul(m, k, n, input_tensor, weights, output_tensor);
                if (self.bias) |bs| {
                    for (0..n) |col| output_tensor[col] += bs[col];
                }
            },
            else => MultidimensionalTensorOps.gemm(m, n, k, input_tensor, weights, output_tensor, self.bias),
        }
    }
};
