const std = @import("std");
const builtin = @import("builtin");
const Sha256 = std.crypto.hash.sha2.Sha256;

const has_threads = !builtin.single_threaded and
    !builtin.cpu.arch.isWasm() and
    builtin.os.tag != .freestanding and
    builtin.os.tag != .uefi;

pub const MAX_PAR_WORKERS: usize = 16;

pub fn optimalWorkers(total: usize, min_per_worker: usize) usize {
    if (!has_threads or total == 0 or total < min_per_worker * 2) return 1;
    const cpus = std.Thread.getCpuCount() catch 1;
    const max_by_work = total / @max(min_per_worker, 1);
    return @max(1, @min(@min(cpus, max_by_work), MAX_PAR_WORKERS));
}

pub fn parallelForRange(
    total: usize,
    min_per_worker: usize,
    ctx: anytype,
    comptime body: fn (@TypeOf(ctx), usize, usize, usize) void,
) void {
    if (total == 0) return;
    const workers = optimalWorkers(total, min_per_worker);

    if (workers <= 1) {
        body(ctx, 0, 0, total);
        return;
    }

    var threads_buf: [MAX_PAR_WORKERS - 1]std.Thread = undefined;
    var spawned: usize = 0;
    const base_chunk = total / workers;
    const rem = total % workers;
    const w0_end = base_chunk + @as(usize, @intFromBool(0 < rem));
    var offset = w0_end;

    for (1..workers) |wid| {
        const len = base_chunk + @as(usize, @intFromBool(wid < rem));
        const s = offset;
        const e = s + len;
        offset = e;
        if (std.Thread.spawn(.{}, body, .{ ctx, wid, s, e })) |t| {
            threads_buf[spawned] = t;
            spawned += 1;
        } else |_| {
            body(ctx, 0, s, e);
        }
    }
    body(ctx, 0, 0, w0_end);
    for (threads_buf[0..spawned]) |t| t.join();
}

pub const Hash = [32]u8;

pub const MerkleProof = struct {
    leaf_index: usize,
    leaf_hash: Hash,
    siblings: []Hash,

    pub fn deinit(self: *MerkleProof, allocator: std.mem.Allocator) void {
        allocator.free(self.siblings);
    }
};

pub const BatchMerkleProof = struct {
    siblings: []Hash,

    pub fn deinit(self: *BatchMerkleProof, allocator: std.mem.Allocator) void {
        allocator.free(self.siblings);
    }
};

pub fn make(comptime Fp: type, comptime Fp2: type, comptime generator: u64) type {
    _ = generator;
    return struct {
        fn hashWriteFp(hasher: *Sha256, v: Fp) void {
            var buf: [8]u8 = undefined;
            std.mem.writeInt(u64, &buf, Fp.init(v.val).val, .little);
            hasher.update(&buf);
        }

        fn hashWriteFp2(hasher: *Sha256, v: Fp2) void {
            hashWriteFp(hasher, v.c0);
            hashWriteFp(hasher, v.c1);
        }

        pub const MerkleTree = struct {
            nodes: []Hash,
            leaf_count: usize,

            pub fn hashFieldElement(v: Fp) Hash {
                var hasher = Sha256.init(.{});
                hasher.update(&[_]u8{0x00});
                hashWriteFp(&hasher, v);
                var out: Hash = undefined;
                hasher.final(&out);
                return out;
            }

            pub fn hashRow(columns: []const []const Fp, row_idx: usize) Hash {
                var hasher = Sha256.init(.{});
                hasher.update(&[_]u8{0x00});
                for (columns) |col| hashWriteFp(&hasher, col[row_idx]);
                var out: Hash = undefined;
                hasher.final(&out);
                return out;
            }

            pub fn hashRowFp(row: []const Fp) Hash {
                var hasher = Sha256.init(.{});
                hasher.update(&[_]u8{0x00});
                for (row) |v| hashWriteFp(&hasher, v);
                var out: Hash = undefined;
                hasher.final(&out);
                return out;
            }

            pub fn hashPairedRow(columns: []const []const Fp, idx: usize, half: usize) Hash {
                var hasher = Sha256.init(.{});
                hasher.update(&[_]u8{0x02});
                for (columns) |col| hashWriteFp(&hasher, col[idx]);
                for (columns) |col| hashWriteFp(&hasher, col[idx + half]);
                var out: Hash = undefined;
                hasher.final(&out);
                return out;
            }

            pub fn hashPairedRows(row_x: []const Fp, row_neg_x: []const Fp) Hash {
                var hasher = Sha256.init(.{});
                hasher.update(&[_]u8{0x02});
                for (row_x) |v| hashWriteFp(&hasher, v);
                for (row_neg_x) |v| hashWriteFp(&hasher, v);
                var out: Hash = undefined;
                hasher.final(&out);
                return out;
            }

            pub fn hashPairedRowFp2(columns: []const []const Fp2, idx: usize, half: usize) Hash {
                var hasher = Sha256.init(.{});
                hasher.update(&[_]u8{0x05});
                for (columns) |col| hashWriteFp2(&hasher, col[idx]);
                for (columns) |col| hashWriteFp2(&hasher, col[idx + half]);
                var out: Hash = undefined;
                hasher.final(&out);
                return out;
            }

            pub fn hashPairedRowsFp2(row_x: []const Fp2, row_neg_x: []const Fp2) Hash {
                var hasher = Sha256.init(.{});
                hasher.update(&[_]u8{0x05});
                for (row_x) |v| hashWriteFp2(&hasher, v);
                for (row_neg_x) |v| hashWriteFp2(&hasher, v);
                var out: Hash = undefined;
                hasher.final(&out);
                return out;
            }

            pub fn hashGroupedFp2(evals: []const Fp2) Hash {
                var hasher = Sha256.init(.{});
                hasher.update(&[_]u8{0x03});
                for (evals) |v| hashWriteFp2(&hasher, v);
                var out: Hash = undefined;
                hasher.final(&out);
                return out;
            }

            fn hashPair(left: Hash, right: Hash) Hash {
                var hasher = Sha256.init(.{});
                hasher.update(&[_]u8{0x01});
                hasher.update(&left);
                hasher.update(&right);
                var out: Hash = undefined;
                hasher.final(&out);
                return out;
            }

            fn finalizeInternalNodes(nodes: []Hash, leaf_count: usize) void {
                var lvl_size: usize = leaf_count >> 1;
                while (lvl_size >= 2048) : (lvl_size >>= 1) {
                    const Ctx = struct { nodes: []Hash, base: usize };
                    parallelForRange(lvl_size, 1024, Ctx{ .nodes = nodes, .base = lvl_size }, struct {
                        fn run(c: Ctx, _: usize, start: usize, end: usize) void {
                            for (start..end) |j| {
                                const idx = c.base + j;
                                c.nodes[idx] = hashPair(c.nodes[2 * idx], c.nodes[2 * idx + 1]);
                            }
                        }
                    }.run);
                }
                var i: usize = lvl_size * 2;
                while (i > 1) {
                    i -= 1;
                    nodes[i] = hashPair(nodes[2 * i], nodes[2 * i + 1]);
                }
            }

            pub fn buildFromFieldSlice(allocator: std.mem.Allocator, leaves: []const Fp) !MerkleTree {
                if (leaves.len == 0 or !std.math.isPowerOfTwo(leaves.len)) return error.InvalidLeafCount;
                const leaf_count = leaves.len;
                const nodes = try allocator.alloc(Hash, 2 * leaf_count);
                errdefer allocator.free(nodes);
                nodes[0] = @splat(0);
                const Ctx = struct { leaves: []const Fp, nodes: []Hash, base: usize };
                parallelForRange(leaf_count, 2048, Ctx{ .leaves = leaves, .nodes = nodes, .base = leaf_count }, struct {
                    fn run(c: Ctx, _: usize, start: usize, end: usize) void {
                        for (start..end) |i| c.nodes[c.base + i] = hashFieldElement(c.leaves[i]);
                    }
                }.run);
                finalizeInternalNodes(nodes, leaf_count);
                return .{ .nodes = nodes, .leaf_count = leaf_count };
            }

            pub fn buildFromRowSlices(allocator: std.mem.Allocator, columns: []const []const Fp, row_count: usize) !MerkleTree {
                if (row_count == 0 or !std.math.isPowerOfTwo(row_count) or columns.len == 0) return error.InvalidLeafCount;
                for (columns) |col| if (col.len != row_count) return error.ColumnLengthMismatch;
                const nodes = try allocator.alloc(Hash, 2 * row_count);
                errdefer allocator.free(nodes);
                nodes[0] = @splat(0);
                const Ctx = struct { cols: []const []const Fp, nodes: []Hash, base: usize };
                parallelForRange(row_count, 512, Ctx{ .cols = columns, .nodes = nodes, .base = row_count }, struct {
                    fn run(c: Ctx, _: usize, start: usize, end: usize) void {
                        for (start..end) |r| c.nodes[c.base + r] = hashRow(c.cols, r);
                    }
                }.run);
                finalizeInternalNodes(nodes, row_count);
                return .{ .nodes = nodes, .leaf_count = row_count };
            }

            pub fn buildPairedFromRowSlices(allocator: std.mem.Allocator, columns: []const []const Fp, row_count: usize) !MerkleTree {
                if (row_count < 2 or !std.math.isPowerOfTwo(row_count) or columns.len == 0) return error.InvalidLeafCount;
                for (columns) |col| if (col.len != row_count) return error.ColumnLengthMismatch;
                const half = row_count / 2;
                const nodes = try allocator.alloc(Hash, 2 * half);
                errdefer allocator.free(nodes);
                nodes[0] = @splat(0);
                const Ctx = struct { cols: []const []const Fp, nodes: []Hash, half: usize };
                parallelForRange(half, 512, Ctx{ .cols = columns, .nodes = nodes, .half = half }, struct {
                    fn run(c: Ctx, _: usize, start: usize, end: usize) void {
                        for (start..end) |r| c.nodes[c.half + r] = hashPairedRow(c.cols, r, c.half);
                    }
                }.run);
                finalizeInternalNodes(nodes, half);
                return .{ .nodes = nodes, .leaf_count = half };
            }

            pub fn buildPairedFromFp2Slices(allocator: std.mem.Allocator, columns: []const []const Fp2, row_count: usize) !MerkleTree {
                if (row_count < 2 or !std.math.isPowerOfTwo(row_count) or columns.len == 0) return error.InvalidLeafCount;
                for (columns) |col| if (col.len != row_count) return error.ColumnLengthMismatch;
                const half = row_count / 2;
                const nodes = try allocator.alloc(Hash, 2 * half);
                errdefer allocator.free(nodes);
                nodes[0] = @splat(0);
                const Ctx = struct { cols: []const []const Fp2, nodes: []Hash, half: usize };
                parallelForRange(half, 512, Ctx{ .cols = columns, .nodes = nodes, .half = half }, struct {
                    fn run(c: Ctx, _: usize, start: usize, end: usize) void {
                        for (start..end) |r| c.nodes[c.half + r] = hashPairedRowFp2(c.cols, r, c.half);
                    }
                }.run);
                finalizeInternalNodes(nodes, half);
                return .{ .nodes = nodes, .leaf_count = half };
            }

            pub fn buildGroupedFromFp2Slice(allocator: std.mem.Allocator, evals: []const Fp2, group_log2: u5) !MerkleTree {
                const group_size: usize = @as(usize, 1) << group_log2;
                if (group_size > 16) return error.InvalidGroupSize;
                if (evals.len < group_size or !std.math.isPowerOfTwo(evals.len)) return error.InvalidLeafCount;
                const stride = evals.len >> group_log2;
                const nodes = try allocator.alloc(Hash, 2 * stride);
                errdefer allocator.free(nodes);
                nodes[0] = @splat(0);
                const Ctx = struct { evals: []const Fp2, nodes: []Hash, stride: usize, group_size: usize };
                parallelForRange(stride, 1024, Ctx{ .evals = evals, .nodes = nodes, .stride = stride, .group_size = group_size }, struct {
                    fn run(c: Ctx, _: usize, start: usize, end: usize) void {
                        var buf: [16]Fp2 = undefined;
                        for (start..end) |i| {
                            for (0..c.group_size) |g| buf[g] = c.evals[i + g * c.stride];
                            c.nodes[c.stride + i] = hashGroupedFp2(buf[0..c.group_size]);
                        }
                    }
                }.run);
                finalizeInternalNodes(nodes, stride);
                return .{ .nodes = nodes, .leaf_count = stride };
            }

            pub fn root(self: *const MerkleTree) Hash {
                return self.nodes[1];
            }

            pub fn open(self: *const MerkleTree, allocator: std.mem.Allocator, index: usize) !MerkleProof {
                if (index >= self.leaf_count) return error.IndexOutOfBounds;
                const depth: usize = @intCast(@ctz(self.leaf_count));
                const siblings = try allocator.alloc(Hash, depth);
                var node_idx = self.leaf_count + index;
                for (0..depth) |level| {
                    siblings[level] = self.nodes[node_idx ^ 1];
                    node_idx >>= 1;
                }
                return .{ .leaf_index = index, .leaf_hash = self.nodes[self.leaf_count + index], .siblings = siblings };
            }

            pub fn verifyProof(root_hash: Hash, proof: MerkleProof) bool {
                if (proof.siblings.len >= @bitSizeOf(usize)) return false;
                const max_leaves = @as(usize, 1) << @intCast(proof.siblings.len);
                if (proof.leaf_index >= max_leaves) return false;
                var curr = proof.leaf_hash;
                var idx = proof.leaf_index;
                for (proof.siblings) |sib| {
                    curr = if ((idx & 1) == 0) hashPair(curr, sib) else hashPair(sib, curr);
                    idx >>= 1;
                }
                return std.mem.eql(u8, &curr, &root_hash);
            }

            pub fn openBatch(self: *const MerkleTree, allocator: std.mem.Allocator, leaf_indices: []const usize) !BatchMerkleProof {
                if (leaf_indices.len == 0) return error.EmptyBatchQuery;
                const depth: usize = @intCast(@ctz(self.leaf_count));
                var layer = try allocator.alloc(usize, leaf_indices.len);
                defer allocator.free(layer);
                for (leaf_indices, 0..) |idx, i| {
                    if (idx >= self.leaf_count) return error.IndexOutOfBounds;
                    layer[i] = self.leaf_count + idx;
                }
                std.mem.sort(usize, layer, {}, std.sort.asc(usize));
                var uniq_len: usize = 0;
                for (layer) |nid| {
                    if (uniq_len == 0 or layer[uniq_len - 1] != nid) {
                        layer[uniq_len] = nid;
                        uniq_len += 1;
                    }
                }
                var sibs: std.ArrayListUnmanaged(Hash) = .empty;
                errdefer sibs.deinit(allocator);
                for (0..depth) |_| {
                    var next_len: usize = 0;
                    var k: usize = 0;
                    while (k < uniq_len) {
                        const nid = layer[k];
                        if (k + 1 < uniq_len and (nid ^ 1) == layer[k + 1]) {
                            layer[next_len] = nid >> 1;
                            k += 2;
                        } else {
                            try sibs.append(allocator, self.nodes[nid ^ 1]);
                            layer[next_len] = nid >> 1;
                            k += 1;
                        }
                        next_len += 1;
                    }
                    uniq_len = next_len;
                }
                return .{ .siblings = try sibs.toOwnedSlice(allocator) };
            }

            pub fn verifyBatch(
                allocator: std.mem.Allocator,
                root_hash: Hash,
                leaf_count: usize,
                leaf_indices: []const usize,
                leaf_hashes: []const Hash,
                proof: BatchMerkleProof,
            ) bool {
                const max_leaves = @as(usize, 1) << (@bitSizeOf(usize) - 1);
                if (leaf_count == 0 or leaf_count >= max_leaves or !std.math.isPowerOfTwo(leaf_count)) return false;
                if (leaf_indices.len == 0 or leaf_indices.len != leaf_hashes.len) return false;
                const depth: usize = @intCast(@ctz(leaf_count));
                const Node = struct { id: usize, h: Hash };
                var layer = allocator.alloc(Node, leaf_indices.len) catch return false;
                defer allocator.free(layer);
                for (leaf_indices, leaf_hashes, 0..) |idx, lh, i| {
                    if (idx >= leaf_count) return false;
                    layer[i] = .{ .id = leaf_count + idx, .h = lh };
                }
                std.mem.sort(Node, layer, {}, struct {
                    fn lt(_: void, a: Node, b: Node) bool {
                        return a.id < b.id;
                    }
                }.lt);
                var uniq_len: usize = 0;
                for (layer) |n| {
                    if (uniq_len == 0) {
                        layer[0] = n;
                        uniq_len = 1;
                    } else if (layer[uniq_len - 1].id == n.id) {
                        if (!std.mem.eql(u8, &layer[uniq_len - 1].h, &n.h)) return false;
                    } else {
                        layer[uniq_len] = n;
                        uniq_len += 1;
                    }
                }
                var sib_cursor: usize = 0;
                for (0..depth) |_| {
                    var next_len: usize = 0;
                    var k: usize = 0;
                    while (k < uniq_len) {
                        const cur = layer[k];
                        const combined = if (k + 1 < uniq_len and (cur.id ^ 1) == layer[k + 1].id) blk: {
                            const sib = layer[k + 1];
                            k += 2;
                            break :blk if ((cur.id & 1) == 0) hashPair(cur.h, sib.h) else hashPair(sib.h, cur.h);
                        } else blk: {
                            if (sib_cursor >= proof.siblings.len) return false;
                            const sib_h = proof.siblings[sib_cursor];
                            sib_cursor += 1;
                            k += 1;
                            break :blk if ((cur.id & 1) == 0) hashPair(cur.h, sib_h) else hashPair(sib_h, cur.h);
                        };
                        layer[next_len] = .{ .id = cur.id >> 1, .h = combined };
                        next_len += 1;
                    }
                    uniq_len = next_len;
                }
                return uniq_len == 1 and layer[0].id == 1 and sib_cursor == proof.siblings.len and std.mem.eql(u8, &layer[0].h, &root_hash);
            }

            pub fn deinit(self: *MerkleTree, allocator: std.mem.Allocator) void {
                allocator.free(self.nodes);
            }
        };

        pub const Transcript = struct {
            state: [32]u8,
            counter: u64,

            pub fn init(domain_label: []const u8) Transcript {
                var hasher = Sha256.init(.{});
                hasher.update(&[_]u8{0x10});
                hasher.update(domain_label);
                var initial: [32]u8 = undefined;
                hasher.final(&initial);
                return .{ .state = initial, .counter = 0 };
            }

            pub fn appendBytes(self: *Transcript, data: []const u8) void {
                var hasher = Sha256.init(.{});
                hasher.update(&[_]u8{0x11});
                hasher.update(&self.state);
                var len_buf: [8]u8 = undefined;
                std.mem.writeInt(u64, &len_buf, @intCast(data.len), .little);
                hasher.update(&len_buf);
                hasher.update(data);
                hasher.final(&self.state);
                self.counter +%= 1;
            }

            pub fn appendHash(self: *Transcript, h: Hash) void {
                self.appendBytes(&h);
            }

            pub fn appendField(self: *Transcript, f: Fp) void {
                var buf: [8]u8 = undefined;
                std.mem.writeInt(u64, &buf, Fp.init(f.val).val, .little);
                self.appendBytes(&buf);
            }

            pub fn appendFp2(self: *Transcript, f: Fp2) void {
                self.appendField(f.c0);
                self.appendField(f.c1);
            }

            pub fn challengeField(self: *Transcript) Fp {
                var hasher = Sha256.init(.{});
                hasher.update(&[_]u8{0x12});
                hasher.update(&self.state);
                var cnt_buf: [8]u8 = undefined;
                std.mem.writeInt(u64, &cnt_buf, self.counter, .little);
                hasher.update(&cnt_buf);
                var digest: [32]u8 = undefined;
                hasher.final(&digest);
                self.state = digest;
                self.counter +%= 1;
                return Fp.fromU128(std.mem.readInt(u128, digest[0..16], .little));
            }

            pub fn challengeFp2(self: *Transcript) Fp2 {
                return Fp2.init(self.challengeField(), self.challengeField());
            }

            pub fn challengeIndex(self: *Transcript, bound: usize) usize {
                if (bound == 0) return 0;
                const f = self.challengeField();
                return @intCast(f.val % @as(u64, @intCast(bound)));
            }

            fn makePowBaseHasher(state: [32]u8) Sha256 {
                var hasher = Sha256.init(.{});
                hasher.update(&[_]u8{0x13});
                hasher.update(&state);
                return hasher;
            }

            inline fn evalPowWithBase(base: Sha256, nonce: u64) u64 {
                var hasher = base;
                var nonce_buf: [8]u8 = undefined;
                std.mem.writeInt(u64, &nonce_buf, nonce, .little);
                hasher.update(&nonce_buf);
                var digest: [32]u8 = undefined;
                hasher.final(&digest);
                return std.mem.readInt(u64, digest[0..8], .big);
            }

            fn grindPowSeq(base: Sha256, bits: u5) u64 {
                var nonce: u64 = 0;
                while (true) : (nonce += 1) {
                    if (@clz(evalPowWithBase(base, nonce)) >= bits) return nonce;
                }
            }

            pub fn grindPow(self: *Transcript, bits: u5) u64 {
                const base = makePowBaseHasher(self.state);
                const winner: u64 = if (has_threads and bits >= 12) blk: {
                    const cpus = std.Thread.getCpuCount() catch 1;
                    const workers = @max(1, @min(cpus, MAX_PAR_WORKERS));
                    if (workers <= 1) break :blk grindPowSeq(base, bits);

                    const AtomicU64 = @import("../sync/atomic64.zig").AtomicU64;
                    const PowCtx = struct {
                        base: Sha256,
                        bits: u5,
                        next_block: AtomicU64,
                        best_nonce: AtomicU64,
                    };
                    var ctx: PowCtx = .{
                        .base = base,
                        .bits = bits,
                        .next_block = AtomicU64.init(0),
                        .best_nonce = AtomicU64.init(std.math.maxInt(u64)),
                    };
                    const workerFn = struct {
                        fn run(c: *PowCtx) void {
                            const BATCH: u64 = 4096;
                            const max_blk = (std.math.maxInt(u64) - BATCH) / BATCH;
                            while (true) {
                                const blk_idx = c.next_block.fetchAdd(1, .monotonic);
                                if (blk_idx > max_blk) break;
                                const start = blk_idx * BATCH;
                                if (start >= c.best_nonce.load(.acquire)) break;
                                var i: u64 = 0;
                                while (i < BATCH) : (i += 1) {
                                    const nonce = start + i;
                                    if ((i & 255) == 0 and nonce >= c.best_nonce.load(.acquire)) return;
                                    if (@clz(evalPowWithBase(c.base, nonce)) >= c.bits) {
                                        _ = c.best_nonce.fetchMin(nonce, .acq_rel);
                                        return;
                                    }
                                }
                            }
                        }
                    }.run;

                    var threads_buf: [MAX_PAR_WORKERS - 1]std.Thread = undefined;
                    var spawned: usize = 0;
                    for (1..workers) |_| {
                        if (std.Thread.spawn(.{}, workerFn, .{&ctx})) |t| {
                            threads_buf[spawned] = t;
                            spawned += 1;
                        } else |_| {}
                    }
                    workerFn(&ctx);
                    for (threads_buf[0..spawned]) |t| t.join();
                    break :blk ctx.best_nonce.load(.acquire);
                } else grindPowSeq(base, bits);

                var nonce_buf: [8]u8 = undefined;
                std.mem.writeInt(u64, &nonce_buf, winner, .little);
                self.appendBytes(&nonce_buf);
                return winner;
            }

            pub fn verifyPow(self: *Transcript, nonce: u64, bits: u5) bool {
                const base = makePowBaseHasher(self.state);
                if (@clz(evalPowWithBase(base, nonce)) < bits) return false;
                var nonce_buf: [8]u8 = undefined;
                std.mem.writeInt(u64, &nonce_buf, nonce, .little);
                self.appendBytes(&nonce_buf);
                return true;
            }
        };

        pub const WireWriter = struct {
            allocator: std.mem.Allocator,
            buf: std.ArrayListUnmanaged(u8) = .empty,

            pub fn init(allocator: std.mem.Allocator) WireWriter {
                return .{ .allocator = allocator };
            }

            pub fn deinit(self: *WireWriter) void {
                self.buf.deinit(self.allocator);
            }

            pub fn toOwnedSlice(self: *WireWriter) ![]u8 {
                return self.buf.toOwnedSlice(self.allocator);
            }

            pub fn writeU8(self: *WireWriter, v: u8) !void {
                try self.buf.append(self.allocator, v);
            }

            pub fn writeU16(self: *WireWriter, v: u16) !void {
                var b: [2]u8 = undefined;
                std.mem.writeInt(u16, &b, v, .little);
                try self.buf.appendSlice(self.allocator, &b);
            }

            pub fn writeU32(self: *WireWriter, v: u32) !void {
                var b: [4]u8 = undefined;
                std.mem.writeInt(u32, &b, v, .little);
                try self.buf.appendSlice(self.allocator, &b);
            }

            pub fn writeU64(self: *WireWriter, v: u64) !void {
                var b: [8]u8 = undefined;
                std.mem.writeInt(u64, &b, v, .little);
                try self.buf.appendSlice(self.allocator, &b);
            }

            pub fn writeI64(self: *WireWriter, v: i64) !void {
                try self.writeU64(@bitCast(v));
            }

            pub fn writeBytes(self: *WireWriter, bytes: []const u8) !void {
                try self.buf.appendSlice(self.allocator, bytes);
            }

            pub fn writeHash(self: *WireWriter, h: Hash) !void {
                try self.buf.appendSlice(self.allocator, &h);
            }

            pub fn writeFp(self: *WireWriter, v: Fp) !void {
                try self.writeU64(Fp.init(v.val).val);
            }

            pub fn writeFp2(self: *WireWriter, v: Fp2) !void {
                try self.writeFp(v.c0);
                try self.writeFp(v.c1);
            }

            pub fn writeBatchMerkle(self: *WireWriter, bp: BatchMerkleProof) !void {
                const count = std.math.cast(u32, bp.siblings.len) orelse return error.InvalidWireFormat;
                try self.writeU32(count);
                for (bp.siblings) |s| try self.writeHash(s);
            }
        };

        pub const WireReader = struct {
            data: []const u8,
            pos: usize = 0,

            pub fn init(data: []const u8) WireReader {
                return .{ .data = data };
            }

            pub fn remaining(self: *const WireReader) usize {
                return self.data.len - self.pos;
            }

            pub fn ensureEof(self: *const WireReader) !void {
                if (self.pos != self.data.len) return error.InvalidWireFormat;
            }

            pub fn readBytes(self: *WireReader, len: usize) ![]const u8 {
                if (len > self.remaining()) return error.InvalidWireFormat;
                const slice = self.data[self.pos .. self.pos + len];
                self.pos += len;
                return slice;
            }

            pub fn readU8(self: *WireReader) !u8 {
                const b = try self.readBytes(1);
                return b[0];
            }

            pub fn readU16(self: *WireReader) !u16 {
                const b = try self.readBytes(2);
                return std.mem.readInt(u16, b[0..2], .little);
            }

            pub fn readU32(self: *WireReader) !u32 {
                const b = try self.readBytes(4);
                return std.mem.readInt(u32, b[0..4], .little);
            }

            pub fn readU64(self: *WireReader) !u64 {
                const b = try self.readBytes(8);
                return std.mem.readInt(u64, b[0..8], .little);
            }

            pub fn readI64(self: *WireReader) !i64 {
                return @bitCast(try self.readU64());
            }

            pub fn readHash(self: *WireReader) !Hash {
                const b = try self.readBytes(32);
                var out: Hash = undefined;
                @memcpy(&out, b);
                return out;
            }

            pub fn readFp(self: *WireReader) !Fp {
                const raw = try self.readU64();
                const canonical = Fp.init(raw);
                if (canonical.val != raw) return error.InvalidWireFormat;
                return canonical;
            }

            pub fn readFp2(self: *WireReader) !Fp2 {
                const c0 = try self.readFp();
                const c1 = try self.readFp();
                return Fp2.init(c0, c1);
            }

            pub fn readCheckedLen(self: *WireReader, elem_bytes: usize) !usize {
                const count: usize = @intCast(try self.readU32());
                const needed = std.math.mul(usize, count, elem_bytes) catch return error.InvalidWireFormat;
                if (needed > self.remaining()) return error.InvalidWireFormat;
                return count;
            }

            pub fn readBatchMerkle(self: *WireReader, allocator: std.mem.Allocator) !BatchMerkleProof {
                const count = try self.readCheckedLen(32);
                const siblings = if (count > 0) try allocator.alloc(Hash, count) else try allocator.alloc(Hash, 0);
                errdefer allocator.free(siblings);
                for (0..count) |i| siblings[i] = try self.readHash();
                return .{ .siblings = siblings };
            }
        };
    };
}
