const std = @import("std");
const gl = @import("goldilocks.zig");
const schema = @import("trace_schema.zig");
const pvk = @import("wasm_program_vk.zig");
const fri = @import("fri.zig");
const mmcs = @import("multi_matrix_tree.zig");

pub const Fp = gl.Fp;
pub const Fp2 = gl.Fp2;
pub const Hash = gl.Hash;

pub const FRI_BLOWUP: usize = schema.FRI_BLOWUP;
pub const DEFAULT_NUM_QUERIES: usize = 27;
pub const HIGH_SEC_NUM_QUERIES: usize = 45;
pub const DEFAULT_GRIND_BITS: usize = 20;
pub const DEFAULT_MAX_REMAINDER_LEN: usize = 64;
pub const TRANSCRIPT_DOMAIN_LABEL = "ZYGOS-ZKWASM-STARK-V3";

pub fn friConfig() fri.FriConfig {
    return .{
        .blowup_factor = FRI_BLOWUP,
        .num_queries = DEFAULT_NUM_QUERIES,
        .max_remainder_len = DEFAULT_MAX_REMAINDER_LEN,
        .grind_bits = DEFAULT_GRIND_BITS,
        .domain_offset = Fp.init(gl.GENERATOR),
    };
}

pub fn friConfigHighSecurity() fri.FriConfig {
    return .{
        .blowup_factor = FRI_BLOWUP,
        .num_queries = HIGH_SEC_NUM_QUERIES,
        .max_remainder_len = DEFAULT_MAX_REMAINDER_LEN,
        .grind_bits = DEFAULT_GRIND_BITS,
        .domain_offset = Fp.init(gl.GENERATOR),
    };
}

pub fn isValidFriConfig(cfg: fri.FriConfig) bool {
    return cfg.blowup_factor == FRI_BLOWUP and
        cfg.num_queries >= DEFAULT_NUM_QUERIES and
        cfg.num_queries <= 256 and
        cfg.max_remainder_len >= FRI_BLOWUP and
        cfg.max_remainder_len <= DEFAULT_MAX_REMAINDER_LEN and
        std.math.isPowerOfTwo(cfg.max_remainder_len) and
        cfg.grind_bits >= DEFAULT_GRIND_BITS and
        cfg.domain_offset.eql(Fp.init(gl.GENERATOR));
}

pub fn sameFriConfig(a: fri.FriConfig, b: fri.FriConfig) bool {
    return a.blowup_factor == b.blowup_factor and
        a.num_queries == b.num_queries and
        a.max_remainder_len == b.max_remainder_len and
        a.grind_bits == b.grind_bits and
        a.domain_offset.eql(b.domain_offset);
}

pub const PairedSliceData = struct {
    fp_cols: usize,
    fp2_cols: usize,
    fp_a: []Fp = &.{},
    fp_b: []Fp = &.{},
    fp2_a: []Fp2 = &.{},
    fp2_b: []Fp2 = &.{},

    pub fn deinit(self: *PairedSliceData, allocator: std.mem.Allocator) void {
        if (self.fp_a.len > 0) allocator.free(self.fp_a);
        if (self.fp_b.len > 0) allocator.free(self.fp_b);
        if (self.fp2_a.len > 0) allocator.free(self.fp2_a);
        if (self.fp2_b.len > 0) allocator.free(self.fp2_b);
    }

    pub fn byteSize(self: *const PairedSliceData) usize {
        return (self.fp_a.len + self.fp_b.len) * 8 + (self.fp2_a.len + self.fp2_b.len) * 16;
    }

    pub fn extract(
        allocator: std.mem.Allocator,
        fp_lde_cols: []const []const Fp,
        fp2_lde_cols: []const []const Fp2,
        pair_indices: []const usize,
        half_len: usize,
    ) !PairedSliceData {
        const n_pairs = pair_indices.len;
        const fp_cols = fp_lde_cols.len;
        const fp2_cols = fp2_lde_cols.len;
        const fp_a: []Fp = if (fp_cols > 0) try allocator.alloc(Fp, n_pairs * fp_cols) else &.{};
        errdefer if (fp_cols > 0) allocator.free(fp_a);
        const fp_b: []Fp = if (fp_cols > 0) try allocator.alloc(Fp, n_pairs * fp_cols) else &.{};
        errdefer if (fp_cols > 0) allocator.free(fp_b);
        const fp2_a: []Fp2 = if (fp2_cols > 0) try allocator.alloc(Fp2, n_pairs * fp2_cols) else &.{};
        errdefer if (fp2_cols > 0) allocator.free(fp2_a);
        const fp2_b: []Fp2 = if (fp2_cols > 0) try allocator.alloc(Fp2, n_pairs * fp2_cols) else &.{};
        errdefer if (fp2_cols > 0) allocator.free(fp2_b);

        for (pair_indices, 0..) |pi, slot| {
            for (fp_lde_cols, 0..) |col, c| {
                fp_a[slot * fp_cols + c] = col[pi];
                fp_b[slot * fp_cols + c] = col[pi + half_len];
            }
            for (fp2_lde_cols, 0..) |col, c| {
                fp2_a[slot * fp2_cols + c] = col[pi];
                fp2_b[slot * fp2_cols + c] = col[pi + half_len];
            }
        }
        return .{ .fp_cols = fp_cols, .fp2_cols = fp2_cols, .fp_a = fp_a, .fp_b = fp_b, .fp2_a = fp2_a, .fp2_b = fp2_b };
    }

    pub fn computePairHashes(self: *const PairedSliceData, allocator: std.mem.Allocator, n_pairs: usize) ![]Hash {
        if (self.fp_a.len != n_pairs * self.fp_cols or self.fp_b.len != n_pairs * self.fp_cols) return error.InvalidStarkProof;
        if (self.fp2_a.len != n_pairs * self.fp2_cols or self.fp2_b.len != n_pairs * self.fp2_cols) return error.InvalidStarkProof;
        const hashes = try allocator.alloc(Hash, n_pairs);
        for (0..n_pairs) |slot| {
            const ra_f = if (self.fp_cols > 0) self.fp_a[slot * self.fp_cols .. (slot + 1) * self.fp_cols] else &.{};
            const rb_f = if (self.fp_cols > 0) self.fp_b[slot * self.fp_cols .. (slot + 1) * self.fp_cols] else &.{};
            const ra_2 = if (self.fp2_cols > 0) self.fp2_a[slot * self.fp2_cols .. (slot + 1) * self.fp2_cols] else &.{};
            const rb_2 = if (self.fp2_cols > 0) self.fp2_b[slot * self.fp2_cols .. (slot + 1) * self.fp2_cols] else &.{};
            hashes[slot] = mmcs.hashPairedFlatRows(self.fp_cols, self.fp2_cols, ra_f, ra_2, rb_f, rb_2);
        }
        return hashes;
    }

    pub fn rowFp(self: *const PairedSliceData, slot: usize, second_half: bool) []const Fp {
        const src = if (second_half) self.fp_b else self.fp_a;
        return src[slot * self.fp_cols .. (slot + 1) * self.fp_cols];
    }

    pub fn rowFp2(self: *const PairedSliceData, slot: usize, second_half: bool) []const Fp2 {
        const src = if (second_half) self.fp2_b else self.fp2_a;
        return src[slot * self.fp2_cols .. (slot + 1) * self.fp2_cols];
    }

    pub fn wireByteSize(self: *const PairedSliceData) usize {
        return 12 + self.byteSize();
    }

    pub fn writeWire(self: *const PairedSliceData, w: *gl.WireWriter) !void {
        const fp_cols_u32 = std.math.cast(u32, self.fp_cols) orelse return error.InvalidWireFormat;
        const fp2_cols_u32 = std.math.cast(u32, self.fp2_cols) orelse return error.InvalidWireFormat;
        const n_pairs: usize = if (self.fp_cols > 0)
            self.fp_a.len / self.fp_cols
        else if (self.fp2_cols > 0)
            self.fp2_a.len / self.fp2_cols
        else
            0;
        if (self.fp_a.len != n_pairs * self.fp_cols or self.fp_b.len != n_pairs * self.fp_cols) return error.InvalidWireFormat;
        if (self.fp2_a.len != n_pairs * self.fp2_cols or self.fp2_b.len != n_pairs * self.fp2_cols) return error.InvalidWireFormat;
        const n_pairs_u32 = std.math.cast(u32, n_pairs) orelse return error.InvalidWireFormat;
        try w.writeU32(fp_cols_u32);
        try w.writeU32(fp2_cols_u32);
        try w.writeU32(n_pairs_u32);
        for (self.fp_a) |v| try w.writeFp(v);
        for (self.fp_b) |v| try w.writeFp(v);
        for (self.fp2_a) |v| try w.writeFp2(v);
        for (self.fp2_b) |v| try w.writeFp2(v);
    }

    pub fn readWire(allocator: std.mem.Allocator, r: *gl.WireReader) !PairedSliceData {
        const fp_cols: usize = @intCast(try r.readU32());
        const fp2_cols: usize = @intCast(try r.readU32());
        const n_pairs: usize = @intCast(try r.readU32());
        if (fp_cols == 0 and fp2_cols == 0 and n_pairs > 0) return error.InvalidWireFormat;
        const fp_count = std.math.mul(usize, n_pairs, fp_cols) catch return error.InvalidWireFormat;
        const fp2_count = std.math.mul(usize, n_pairs, fp2_cols) catch return error.InvalidWireFormat;
        const fp_bytes = std.math.mul(usize, fp_count, 16) catch return error.InvalidWireFormat;
        const fp2_bytes = std.math.mul(usize, fp2_count, 32) catch return error.InvalidWireFormat;
        const total_bytes = std.math.add(usize, fp_bytes, fp2_bytes) catch return error.InvalidWireFormat;
        if (total_bytes > r.remaining()) return error.InvalidWireFormat;

        const fp_a: []Fp = if (fp_count > 0) try allocator.alloc(Fp, fp_count) else &.{};
        errdefer if (fp_count > 0) allocator.free(fp_a);
        const fp_b: []Fp = if (fp_count > 0) try allocator.alloc(Fp, fp_count) else &.{};
        errdefer if (fp_count > 0) allocator.free(fp_b);
        const fp2_a: []Fp2 = if (fp2_count > 0) try allocator.alloc(Fp2, fp2_count) else &.{};
        errdefer if (fp2_count > 0) allocator.free(fp2_a);
        const fp2_b: []Fp2 = if (fp2_count > 0) try allocator.alloc(Fp2, fp2_count) else &.{};
        errdefer if (fp2_count > 0) allocator.free(fp2_b);

        for (0..fp_count) |i| fp_a[i] = try r.readFp();
        for (0..fp_count) |i| fp_b[i] = try r.readFp();
        for (0..fp2_count) |i| fp2_a[i] = try r.readFp2();
        for (0..fp2_count) |i| fp2_b[i] = try r.readFp2();

        return .{
            .fp_cols = fp_cols,
            .fp2_cols = fp2_cols,
            .fp_a = fp_a,
            .fp_b = fp_b,
            .fp2_a = fp2_a,
            .fp2_b = fp2_b,
        };
    }
};

pub const ConstOpening = struct {
    num_cols: usize,
    rows: []Fp,
    merkle: gl.BatchMerkleProof,

    pub fn deinit(self: *ConstOpening, allocator: std.mem.Allocator) void {
        allocator.free(self.rows);
        self.merkle.deinit(allocator);
    }

    pub fn byteSize(self: *const ConstOpening) usize {
        return self.rows.len * 8 + self.merkle.siblings.len * 32;
    }

    pub fn open(
        allocator: std.mem.Allocator,
        tree: *const gl.MerkleTree,
        lde_cols: []const []const Fp,
        pairs: []const usize,
        half_len: usize,
    ) !ConstOpening {
        const ncols = lde_cols.len;
        const n_pairs = pairs.len;
        const rows = try allocator.alloc(Fp, n_pairs * 2 * ncols);
        errdefer allocator.free(rows);
        for (pairs, 0..) |pi, slot| {
            for (lde_cols, 0..) |col, c| {
                rows[slot * ncols + c] = col[pi];
                rows[(n_pairs + slot) * ncols + c] = col[pi + half_len];
            }
        }
        const proof = try tree.openBatch(allocator, pairs);
        return .{ .num_cols = ncols, .rows = rows, .merkle = proof };
    }

    pub fn verify(
        self: *const ConstOpening,
        allocator: std.mem.Allocator,
        expected_root: Hash,
        half_len: usize,
        pairs: []const usize,
        expected_cols: usize,
    ) !void {
        const n_pairs = pairs.len;
        if (self.num_cols != expected_cols or self.rows.len != n_pairs * 2 * expected_cols) return error.InvalidStarkProof;
        const hashes = try allocator.alloc(Hash, n_pairs);
        defer allocator.free(hashes);
        for (0..n_pairs) |slot| {
            const ra = self.rows[slot * expected_cols .. (slot + 1) * expected_cols];
            const rb = self.rows[(n_pairs + slot) * expected_cols .. (n_pairs + slot + 1) * expected_cols];
            hashes[slot] = gl.MerkleTree.hashPairedRows(ra, rb);
        }
        if (!gl.MerkleTree.verifyBatch(allocator, expected_root, half_len, pairs, hashes, self.merkle)) return error.InvalidStarkProof;
    }

    pub fn row(self: *const ConstOpening, slot: usize, second_half: bool, n_pairs: usize) []const Fp {
        const idx = if (second_half) n_pairs + slot else slot;
        return self.rows[idx * self.num_cols .. (idx + 1) * self.num_cols];
    }

    pub fn wireByteSize(self: *const ConstOpening) usize {
        return 12 + self.byteSize();
    }

    pub fn writeWire(self: *const ConstOpening, w: *gl.WireWriter) !void {
        const num_cols_u32 = std.math.cast(u32, self.num_cols) orelse return error.InvalidWireFormat;
        const rows_len_u32 = std.math.cast(u32, self.rows.len) orelse return error.InvalidWireFormat;
        if (self.num_cols > 0 and self.rows.len % self.num_cols != 0) return error.InvalidWireFormat;
        try w.writeU32(num_cols_u32);
        try w.writeU32(rows_len_u32);
        for (self.rows) |v| try w.writeFp(v);
        try w.writeBatchMerkle(self.merkle);
    }

    pub fn readWire(allocator: std.mem.Allocator, r: *gl.WireReader) !ConstOpening {
        const num_cols: usize = @intCast(try r.readU32());
        const rows_len = try r.readCheckedLen(8);
        if (num_cols == 0 and rows_len > 0) return error.InvalidWireFormat;
        if (num_cols > 0 and rows_len % num_cols != 0) return error.InvalidWireFormat;
        const rows = try allocator.alloc(Fp, rows_len);
        errdefer allocator.free(rows);
        for (0..rows_len) |i| rows[i] = try r.readFp();
        const merkle = try r.readBatchMerkle(allocator);
        return .{ .num_cols = num_cols, .rows = rows, .merkle = merkle };
    }
};

pub const OodEvalSet = struct {
    exec_main_curr: [schema.NUM_EXEC_MAIN_COLS]Fp2,
    exec_main_next: [schema.NUM_EXEC_MAIN_COLS]Fp2,
    exec_aux_curr: [schema.NUM_EXEC_AUX_COLS]Fp2,
    exec_aux_next: [schema.NUM_EXEC_AUX_COLS]Fp2,
    exec_q_curr: [4]Fp2,
    rom_const_curr: [pvk.NUM_ROM_COLS]Fp2,
    rom_mult_curr: [schema.NUM_ROM_MULT_COLS]Fp2,
    rom_aux_curr: [schema.NUM_ROM_AUX_COLS]Fp2,
    rom_aux_next: [schema.NUM_ROM_AUX_COLS]Fp2,
    rom_q_curr: [4]Fp2,
    init_const_curr: [pvk.NUM_INIT_MEM_COLS]Fp2,
    init_aux_curr: [schema.NUM_INIT_AUX_COLS]Fp2,
    init_aux_next: [schema.NUM_INIT_AUX_COLS]Fp2,
    init_q_curr: [4]Fp2,
    lookup_const_curr: [schema.NUM_LOOKUP_CONST_COLS]Fp2,
    lookup_mult_curr: [schema.NUM_LOOKUP_MULT_COLS]Fp2,
    lookup_aux_curr: [schema.NUM_LOOKUP_AUX_COLS]Fp2,
    lookup_aux_next: [schema.NUM_LOOKUP_AUX_COLS]Fp2,
    lookup_q_curr: [4]Fp2,

    pub fn byteSize() usize {
        return comptime blk: {
            var count: usize = 0;
            for (@typeInfo(OodEvalSet).@"struct".field_types) |ft| {
                count += @typeInfo(ft).array.len;
            }
            break :blk count * 16;
        };
    }

    pub fn writeWire(self: *const OodEvalSet, w: *gl.WireWriter) !void {
        inline for (@typeInfo(OodEvalSet).@"struct".field_names) |fname| {
            for (@field(self, fname)) |v| try w.writeFp2(v);
        }
    }

    pub fn readWire(r: *gl.WireReader) !OodEvalSet {
        var out: OodEvalSet = undefined;
        inline for (@typeInfo(OodEvalSet).@"struct".field_names) |fname| {
            for (&@field(out, fname)) |*slot| slot.* = try r.readFp2();
        }
        return out;
    }
};

fn openingWireSize(self: anytype) usize {
    var total: usize = 4;
    inline for (@typeInfo(@TypeOf(self.*)).@"struct".field_names) |fname| {
        if (comptime std.mem.eql(u8, fname, "merkle")) {
            total += @field(self, fname).siblings.len * 32;
        } else {
            total += @field(self, fname).wireByteSize();
        }
    }
    return total;
}

fn writeOpeningStruct(self: anytype, w: *gl.WireWriter) !void {
    inline for (@typeInfo(@TypeOf(self.*)).@"struct".field_names) |fname| {
        if (comptime std.mem.eql(u8, fname, "merkle")) {
            try w.writeBatchMerkle(@field(self, fname));
        } else {
            try @field(self, fname).writeWire(w);
        }
    }
}

fn readOpeningStruct(comptime T: type, allocator: std.mem.Allocator, r: *gl.WireReader) !T {
    var out: T = undefined;
    var initialized: usize = 0;
    const field_names = @typeInfo(T).@"struct".field_names;
    errdefer inline for (field_names, 0..) |fname, idx| {
        if (idx < initialized) @field(out, fname).deinit(allocator);
    };
    inline for (field_names) |fname| {
        if (comptime std.mem.eql(u8, fname, "merkle")) {
            @field(out, fname) = try r.readBatchMerkle(allocator);
        } else {
            @field(out, fname) = try PairedSliceData.readWire(allocator, r);
        }
        initialized += 1;
    }
    return out;
}

pub const Phase1Openings = struct {
    exec_main: PairedSliceData,
    rom_mult: PairedSliceData,
    lookup_mult: PairedSliceData,
    merkle: gl.BatchMerkleProof,

    pub fn deinit(self: *Phase1Openings, a: std.mem.Allocator) void {
        self.exec_main.deinit(a);
        self.rom_mult.deinit(a);
        self.lookup_mult.deinit(a);
        self.merkle.deinit(a);
    }

    pub fn byteSize(self: *const Phase1Openings) usize {
        return self.exec_main.byteSize() + self.rom_mult.byteSize() + self.lookup_mult.byteSize() + self.merkle.siblings.len * 32;
    }
};

pub const Phase2Openings = struct {
    exec_aux: PairedSliceData,
    rom_aux: PairedSliceData,
    init_aux: PairedSliceData,
    lookup_aux: PairedSliceData,
    merkle: gl.BatchMerkleProof,

    pub fn deinit(self: *Phase2Openings, a: std.mem.Allocator) void {
        self.exec_aux.deinit(a);
        self.rom_aux.deinit(a);
        self.init_aux.deinit(a);
        self.lookup_aux.deinit(a);
        self.merkle.deinit(a);
    }

    pub fn byteSize(self: *const Phase2Openings) usize {
        return self.exec_aux.byteSize() + self.rom_aux.byteSize() + self.init_aux.byteSize() + self.lookup_aux.byteSize() + self.merkle.siblings.len * 32;
    }
};

pub const Phase3Openings = struct {
    exec_q: PairedSliceData,
    rom_q: PairedSliceData,
    init_q: PairedSliceData,
    lookup_q: PairedSliceData,
    merkle: gl.BatchMerkleProof,

    pub fn deinit(self: *Phase3Openings, a: std.mem.Allocator) void {
        self.exec_q.deinit(a);
        self.rom_q.deinit(a);
        self.init_q.deinit(a);
        self.lookup_q.deinit(a);
        self.merkle.deinit(a);
    }

    pub fn byteSize(self: *const Phase3Openings) usize {
        return self.exec_q.byteSize() + self.rom_q.byteSize() + self.init_q.byteSize() + self.lookup_q.byteSize() + self.merkle.siblings.len * 32;
    }
};

pub const StarkProof = struct {
    vk_digest: [32]u8,
    lookup_root: Hash,
    exec_domain_len: usize,
    rom_domain_len: usize,
    init_mem_domain_len: usize,
    lookup_domain_len: usize,
    public_output: i64,
    fri_config: fri.FriConfig = friConfig(),
    phase1_root: Hash,
    phase2_root: Hash,
    phase3_root: Hash,
    exec_sums: [schema.NUM_EXEC_AUX_COLS]Fp2,
    rom_sums: [schema.NUM_ROM_AUX_COLS]Fp2,
    init_sums: [schema.NUM_INIT_AUX_COLS]Fp2,
    lookup_sums: [schema.NUM_LOOKUP_AUX_COLS]Fp2,
    ood: OodEvalSet,
    fri_proof: fri.FriProof,
    phase1_open: Phase1Openings,
    phase2_open: Phase2Openings,
    phase3_open: Phase3Openings,
    rom_const_open: ConstOpening,
    init_const_open: ConstOpening,
    lookup_const_open: ConstOpening,

    pub fn deinit(self: *StarkProof, allocator: std.mem.Allocator) void {
        self.fri_proof.deinit(allocator);
        self.phase1_open.deinit(allocator);
        self.phase2_open.deinit(allocator);
        self.phase3_open.deinit(allocator);
        self.rom_const_open.deinit(allocator);
        self.init_const_open.deinit(allocator);
        self.lookup_const_open.deinit(allocator);
    }

    pub fn serializedSize(self: *const StarkProof) usize {
        var total: usize = 231;
        total += (schema.NUM_EXEC_AUX_COLS + schema.NUM_ROM_AUX_COLS + schema.NUM_INIT_AUX_COLS + schema.NUM_LOOKUP_AUX_COLS) * 16;
        total += OodEvalSet.byteSize();
        total += self.fri_proof.wireByteSize();
        total += openingWireSize(&self.phase1_open) + openingWireSize(&self.phase2_open) + openingWireSize(&self.phase3_open);
        total += self.rom_const_open.wireByteSize() + self.init_const_open.wireByteSize() + self.lookup_const_open.wireByteSize();
        return total;
    }

    pub fn byteSize(self: *const StarkProof) usize {
        return self.serializedSize();
    }

    pub fn toBytes(self: *const StarkProof, allocator: std.mem.Allocator) ![]u8 {
        var w = gl.WireWriter.init(allocator);
        errdefer w.deinit();
        try w.writeBytes("ZYGK");
        try w.writeU16(1);
        try w.writeHash(self.vk_digest);
        try w.writeHash(self.lookup_root);
        try w.writeU64(self.exec_domain_len);
        try w.writeU64(self.rom_domain_len);
        try w.writeU64(self.init_mem_domain_len);
        try w.writeU64(self.lookup_domain_len);
        try w.writeI64(self.public_output);

        const q_u32 = std.math.cast(u32, self.fri_config.num_queries) orelse return error.InvalidWireFormat;
        const r_u32 = std.math.cast(u32, self.fri_config.max_remainder_len) orelse return error.InvalidWireFormat;
        try w.writeU64(self.fri_config.blowup_factor);
        try w.writeU32(q_u32);
        try w.writeU32(r_u32);
        try w.writeU8(self.fri_config.grind_bits);
        try w.writeFp(self.fri_config.domain_offset);

        try w.writeHash(self.phase1_root);
        try w.writeHash(self.phase2_root);
        try w.writeHash(self.phase3_root);

        for (self.exec_sums) |v| try w.writeFp2(v);
        for (self.rom_sums) |v| try w.writeFp2(v);
        for (self.init_sums) |v| try w.writeFp2(v);
        for (self.lookup_sums) |v| try w.writeFp2(v);

        try self.ood.writeWire(&w);
        try self.fri_proof.writeWire(&w);
        try writeOpeningStruct(&self.phase1_open, &w);
        try writeOpeningStruct(&self.phase2_open, &w);
        try writeOpeningStruct(&self.phase3_open, &w);
        try self.rom_const_open.writeWire(&w);
        try self.init_const_open.writeWire(&w);
        try self.lookup_const_open.writeWire(&w);
        return w.toOwnedSlice();
    }

    pub fn fromBytes(allocator: std.mem.Allocator, data: []const u8) !StarkProof {
        var r = gl.WireReader.init(data);
        const magic = try r.readBytes(4);
        if (!std.mem.eql(u8, magic, "ZYGK")) return error.InvalidWireFormat;
        if (try r.readU16() != 1) return error.InvalidWireFormat;

        const vk_digest = try r.readHash();
        const lookup_root = try r.readHash();
        const max_dom = @as(usize, 1) << @min(28, @bitSizeOf(usize) - 5);
        const exec_domain_len = std.math.cast(usize, try r.readU64()) orelse return error.InvalidWireFormat;
        const rom_domain_len = std.math.cast(usize, try r.readU64()) orelse return error.InvalidWireFormat;
        const init_mem_domain_len = std.math.cast(usize, try r.readU64()) orelse return error.InvalidWireFormat;
        const lookup_domain_len = std.math.cast(usize, try r.readU64()) orelse return error.InvalidWireFormat;
        for ([_]usize{ exec_domain_len, rom_domain_len, init_mem_domain_len, lookup_domain_len }) |d| {
            if (d < 8 or d > max_dom or !std.math.isPowerOfTwo(d)) return error.InvalidWireFormat;
        }
        const public_output = try r.readI64();

        const blowup_factor = std.math.cast(usize, try r.readU64()) orelse return error.InvalidWireFormat;
        const num_queries: usize = @intCast(try r.readU32());
        const max_remainder_len: usize = @intCast(try r.readU32());
        const grind_u8 = try r.readU8();
        if (grind_u8 > std.math.maxInt(u5)) return error.InvalidWireFormat;
        const domain_offset = try r.readFp();
        const fri_config = fri.FriConfig{
            .blowup_factor = blowup_factor,
            .num_queries = num_queries,
            .max_remainder_len = max_remainder_len,
            .grind_bits = @intCast(grind_u8),
            .domain_offset = domain_offset,
        };
        if (!isValidFriConfig(fri_config)) return error.InvalidWireFormat;

        const phase1_root = try r.readHash();
        const phase2_root = try r.readHash();
        const phase3_root = try r.readHash();

        var exec_sums: [schema.NUM_EXEC_AUX_COLS]Fp2 = undefined;
        var rom_sums: [schema.NUM_ROM_AUX_COLS]Fp2 = undefined;
        var init_sums: [schema.NUM_INIT_AUX_COLS]Fp2 = undefined;
        var lookup_sums: [schema.NUM_LOOKUP_AUX_COLS]Fp2 = undefined;
        for (&exec_sums) |*v| v.* = try r.readFp2();
        for (&rom_sums) |*v| v.* = try r.readFp2();
        for (&init_sums) |*v| v.* = try r.readFp2();
        for (&lookup_sums) |*v| v.* = try r.readFp2();

        const ood = try OodEvalSet.readWire(&r);
        var fri_proof = try fri.FriProof.readWire(allocator, &r);
        errdefer fri_proof.deinit(allocator);

        var phase1_open = try readOpeningStruct(Phase1Openings, allocator, &r);
        errdefer phase1_open.deinit(allocator);
        var phase2_open = try readOpeningStruct(Phase2Openings, allocator, &r);
        errdefer phase2_open.deinit(allocator);
        var phase3_open = try readOpeningStruct(Phase3Openings, allocator, &r);
        errdefer phase3_open.deinit(allocator);
        var rom_const_open = try ConstOpening.readWire(allocator, &r);
        errdefer rom_const_open.deinit(allocator);
        var init_const_open = try ConstOpening.readWire(allocator, &r);
        errdefer init_const_open.deinit(allocator);
        var lookup_const_open = try ConstOpening.readWire(allocator, &r);
        errdefer lookup_const_open.deinit(allocator);

        try r.ensureEof();

        return .{
            .vk_digest = vk_digest,
            .lookup_root = lookup_root,
            .exec_domain_len = exec_domain_len,
            .rom_domain_len = rom_domain_len,
            .init_mem_domain_len = init_mem_domain_len,
            .lookup_domain_len = lookup_domain_len,
            .public_output = public_output,
            .fri_config = fri_config,
            .phase1_root = phase1_root,
            .phase2_root = phase2_root,
            .phase3_root = phase3_root,
            .exec_sums = exec_sums,
            .rom_sums = rom_sums,
            .init_sums = init_sums,
            .lookup_sums = lookup_sums,
            .ood = ood,
            .fri_proof = fri_proof,
            .phase1_open = phase1_open,
            .phase2_open = phase2_open,
            .phase3_open = phase3_open,
            .rom_const_open = rom_const_open,
            .init_const_open = init_const_open,
            .lookup_const_open = lookup_const_open,
        };
    }
};

pub fn canonicalizeArgs(allocator: std.mem.Allocator, exp: pvk.ExportInfo, raw_args: []const i64) ![]u64 {
    if (raw_args.len != exp.num_params or exp.param_is_64.len != exp.num_params) return error.ArityMismatch;
    const out = try allocator.alloc(u64, raw_args.len);
    for (raw_args, 0..) |a, i| {
        const raw: u64 = @bitCast(a);
        out[i] = if (exp.param_is_64[i]) raw else @as(u64, @as(u32, @truncate(raw)));
    }
    return out;
}

pub fn canonicalizeOutput(expected_output: i64, exp: pvk.ExportInfo) !u64 {
    if (exp.result_arity == 0) {
        if (expected_output != 0) return error.InvalidOutput;
        return 0;
    }
    if (exp.result_is_64) return @bitCast(expected_output);
    if (expected_output != @as(i64, @as(i32, @truncate(expected_output)))) return error.InvalidOutput;
    return @as(u64, @as(u32, @truncate(@as(u64, @bitCast(expected_output)))));
}
