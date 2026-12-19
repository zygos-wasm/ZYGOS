const std = @import("std");
const vm = @import("../vm.zig");
const types = @import("../types.zig");
const Snapshot = @import("snapshot.zig").Snapshot;
const WASM_PAGE_SIZE: usize = @import("dirty_pages.zig").WASM_PAGE_SIZE;
pub const live_migration = @import("live_migration.zig");
pub const migration_session = @import("migration_session.zig");
pub const Lz4Block = @import("../live_migration.zig").Lz4Block;
pub const Lz4MemoryDeltaCompressor = @import("../live_migration.zig").Lz4MemoryDeltaCompressor;

pub const MigrationPackage = struct {
    signature: [64]u8,
    pub_key: [32]u8,
    state_data: []u8,

    pub fn deinit(self: *MigrationPackage, allocator: std.mem.Allocator) void {
        allocator.free(self.state_data);
    }
};

pub const TrustedKeyStore = struct {
    allocator: std.mem.Allocator,
    trusted_keys: std.ArrayList([32]u8) = .empty,

    pub fn init(allocator: std.mem.Allocator) TrustedKeyStore {
        return .{ .allocator = allocator, .trusted_keys = .empty };
    }

    pub fn deinit(self: *TrustedKeyStore) void {
        self.trusted_keys.deinit(self.allocator);
    }

    pub fn addTrustedKey(self: *TrustedKeyStore, key: [32]u8) !void {
        try self.trusted_keys.append(self.allocator, key);
    }

    pub fn isTrusted(self: *const TrustedKeyStore, key: [32]u8) bool {
        const ct = @import("../security/crypto_pq.zig").ConstantTimeEngine;
        for (self.trusted_keys.items) |k| {
            if (ct.constantTimeEql(&k, &key)) return true;
        }
        return false;
    }
};

/// Result of a snapshot delta production: the incrementally captured
/// child snapshot and the signed serialized delta from its parent.
pub const SnapshotDelta = struct {
    child_snapshot: *Snapshot,
    payload: []u8,

    pub fn deinit(self: *SnapshotDelta, allocator: std.mem.Allocator) void {
        allocator.free(self.payload);
        self.child_snapshot.deinit();
    }
};

/// The captured memory image of a snapshot at the given length: the CoW
/// snapshot bytes when present, otherwise the baseline view. Returns null
/// when the snapshot does not cover `len` bytes (for example when the
/// memory grew after the capture).
fn snapshotMemoryImage(snap: *const Snapshot, len: usize) ?[]const u8 {
    if (snap.cow_snapshot) |*cs| {
        if (cs.size < len) return null;
        return cs.base_ptr[0..len];
    }
    if (snap.baseline_view) |bv| {
        if (bv.len < len) return null;
        return bv[0..len];
    }
    return null;
}

pub const MigrationManager = struct {
    allocator: std.mem.Allocator,
    trusted_keystore: ?*const TrustedKeyStore = null,

    pub fn init(allocator: std.mem.Allocator) MigrationManager {
        return .{ .allocator = allocator };
    }

    pub fn setTrustedKeyStore(self: *MigrationManager, ks: *const TrustedKeyStore) void {
        self.trusted_keystore = ks;
    }

    /// Serializes full instance state (PC, stack, locals) and signs via Ed25519.
    pub fn freezeAndSign(self: *MigrationManager, store: *vm.Store, instance: *vm.Instance, secret_key: [64]u8) !MigrationPackage {
        var buffer: std.ArrayList(u8) = .empty;
        defer buffer.deinit(self.allocator);

        // 1. Linear memory snapshot (CoW)
        const snap = try store.snapshot(self.allocator, instance);
        defer snap.deinit();

        // 2. Serialize snapshot globals count
        var count_buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &count_buf, @intCast(snap.globals.len), .little);
        try buffer.appendSlice(self.allocator, &count_buf);

        for (snap.globals) |g| {
            const tag = @backingInt(g);
            try buffer.append(self.allocator, tag);
            switch (g) {
                .v128 => |v| {
                    var val_buf: [16]u8 = undefined;
                    std.mem.writeInt(u128, &val_buf, v, .little);
                    try buffer.appendSlice(self.allocator, &val_buf);
                },
                else => {
                    const val_bits: u64 = switch (g) {
                        .i32 => |v| @as(u64, @bitCast(@as(i64, v))),
                        .i64 => |v| @bitCast(v),
                        .f32 => |v| @as(u64, @as(u32, @bitCast(v))),
                        .f64 => |v| @bitCast(v),
                        .funcref => |v| if (v) |x| x else 0,
                        .externref => |v| if (v) |x| x else 0,
                        .anyref => |v| if (v != null) return error.UnsupportedGcReferenceMigration else 0,
                        .eqref => |v| if (v != null) return error.UnsupportedGcReferenceMigration else 0,
                        .i31ref => |v| v,
                        .structref => |v| if (v != null) return error.UnsupportedGcReferenceMigration else 0,
                        .arrayref => |v| if (v != null) return error.UnsupportedGcReferenceMigration else 0,
                        .contref => |v| if (v != null) return error.UnsupportedGcReferenceMigration else 0,
                        .v128 => unreachable,
                    };
                    var val_buf: [8]u8 = undefined;
                    std.mem.writeInt(u64, &val_buf, val_bits, .little);
                    try buffer.appendSlice(self.allocator, &val_buf);
                },
            }
        }

        // 3. Serialize suspended PC
        var pc_buf: [8]u8 = undefined;
        if (store.suspended_interpreter) |interp| {
            std.mem.writeInt(u64, &pc_buf, interp.suspended_pc, .little);
        } else {
            std.mem.writeInt(u64, &pc_buf, 0, .little);
        }
        try buffer.appendSlice(self.allocator, &pc_buf);

        // 4. Serialize primary linear memory if attached (LZ4 block compressed)
        var mem_len_buf: [4]u8 = undefined;
        if (instance.mem_addrs.len > 0 and instance.mem_addrs[0] < store.mems.items.len) {
            const mem_bytes = store.mems.items[instance.mem_addrs[0]].data;
            const mem_len = std.math.cast(u32, mem_bytes.len) orelse return error.MigrationMismatch;
            std.mem.writeInt(u32, &mem_len_buf, mem_len, .little);
            try buffer.appendSlice(self.allocator, &mem_len_buf);
            if (mem_len > 0) {
                const compressed = try @import("../live_migration.zig").Lz4Block.compress(self.allocator, mem_bytes);
                defer self.allocator.free(compressed);
                const comp_len = std.math.cast(u32, compressed.len) orelse return error.MigrationMismatch;
                var comp_len_buf: [4]u8 = undefined;
                std.mem.writeInt(u32, &comp_len_buf, comp_len, .little);
                try buffer.appendSlice(self.allocator, &comp_len_buf);
                try buffer.appendSlice(self.allocator, compressed);
            }
        } else {
            std.mem.writeInt(u32, &mem_len_buf, 0, .little);
            try buffer.appendSlice(self.allocator, &mem_len_buf);
        }

        const state_data = try self.allocator.dupe(u8, buffer.items);
        errdefer self.allocator.free(state_data);

        // 4. Sign via Ed25519
        const pair = try std.crypto.sign.Ed25519.KeyPair.fromSecretKey(.{ .bytes = secret_key });
        const sig = try pair.sign(state_data, null);

        return MigrationPackage{
            .signature = sig.toBytes(),
            .pub_key = pair.public_key.toBytes(),
            .state_data = state_data,
        };
    }

    /// Verifies signature and restores state in a new Store.
    pub fn verifyAndRestore(self: *MigrationManager, pkg: MigrationPackage, store: *vm.Store, instance: *vm.Instance) !void {
        // 1. Verify key against TrustedKeyStore
        if (self.trusted_keystore) |ks| {
            if (!ks.isTrusted(pkg.pub_key)) {
                return error.UntrustedMigrationSigner;
            }
        } else {
            return error.UntrustedMigrationSigner;
        }

        // 2. Verify Ed25519 signature
        const pub_key = try std.crypto.sign.Ed25519.PublicKey.fromBytes(pkg.pub_key);
        const sig = std.crypto.sign.Ed25519.Signature.fromBytes(pkg.signature);
        try sig.verify(pkg.state_data, pub_key);

        var cursor: usize = 0;
        if (cursor + 4 > pkg.state_data.len) return error.MigrationMismatch;
        const num_globals = std.mem.readInt(u32, pkg.state_data[cursor..][0..4], .little);
        cursor += 4;

        if (num_globals != instance.global_addrs.len) return error.MigrationMismatch;

        for (instance.global_addrs) |addr| {
            if (addr >= store.globals.items.len) return error.MigrationMismatch;
            if (cursor + 1 > pkg.state_data.len) return error.MigrationMismatch;
            const tag_val = pkg.state_data[cursor];
            cursor += 1;
            const tag = std.enums.fromInt(std.meta.Tag(types.Value), tag_val) orelse return error.MigrationMismatch;
            if (tag == .v128) {
                if (cursor + 16 > pkg.state_data.len) return error.MigrationMismatch;
                const v_val = std.mem.readInt(u128, pkg.state_data[cursor..][0..16], .little);
                cursor += 16;
                store.globals.items[addr].value = .{ .v128 = v_val };
            } else {
                if (cursor + 8 > pkg.state_data.len) return error.MigrationMismatch;
                const val_bits = std.mem.readInt(u64, pkg.state_data[cursor..][0..8], .little);
                cursor += 8;

                store.globals.items[addr].value = switch (tag) {
                    .i32 => .{ .i32 = @truncate(@as(i64, @bitCast(val_bits))) },
                    .i64 => .{ .i64 = @bitCast(val_bits) },
                    .f32 => .{ .f32 = @bitCast(@as(u32, @truncate(val_bits))) },
                    .f64 => .{ .f64 = @bitCast(val_bits) },
                    .v128 => unreachable,
                    .funcref => .{ .funcref = if (val_bits == 0) null else @as(u32, @truncate(val_bits)) },
                    .externref => .{ .externref = if (val_bits == 0) null else @as(u32, @truncate(val_bits)) },
                    .anyref => if (val_bits == 0) .{ .anyref = null } else return error.UnsupportedGcReferenceMigration,
                    .eqref => if (val_bits == 0) .{ .eqref = null } else return error.UnsupportedGcReferenceMigration,
                    .i31ref => .{ .i31ref = @as(u31, @truncate(val_bits)) },
                    .structref => if (val_bits == 0) .{ .structref = null } else return error.UnsupportedGcReferenceMigration,
                    .arrayref => if (val_bits == 0) .{ .arrayref = null } else return error.UnsupportedGcReferenceMigration,
                    .contref => if (val_bits == 0) .{ .contref = null } else return error.UnsupportedGcReferenceMigration,
                };
            }
        }

        if (cursor + 8 > pkg.state_data.len) return error.MigrationMismatch;
        const pc_u64 = std.mem.readInt(u64, pkg.state_data[cursor..][0..8], .little);
        cursor += 8;
        if (store.suspended_interpreter) |interp| {
            interp.suspended_pc = std.math.cast(usize, pc_u64) orelse return error.MigrationMismatch;
        }

        if (cursor + 4 > pkg.state_data.len) return error.MigrationMismatch;
        const mem_len = std.mem.readInt(u32, pkg.state_data[cursor..][0..4], .little);
        cursor += 4;
        if (mem_len > 0) {
            if (cursor + 4 > pkg.state_data.len) return error.MigrationMismatch;
            const comp_len = std.mem.readInt(u32, pkg.state_data[cursor..][0..4], .little);
            cursor += 4;
            const end_cursor = std.math.add(usize, cursor, comp_len) catch return error.MigrationMismatch;
            if (end_cursor > pkg.state_data.len) return error.MigrationMismatch;

            if (instance.mem_addrs.len == 0 or instance.mem_addrs[0] >= store.mems.items.len) {
                return error.MigrationMismatch;
            }
            const target_mem = &store.mems.items[instance.mem_addrs[0]];
            if (target_mem.data.len < mem_len) return error.MigrationMismatch;

            const decompressed = @import("../live_migration.zig").Lz4Block.decompress(
                self.allocator,
                pkg.state_data[cursor..end_cursor],
                mem_len,
            ) catch return error.MigrationMismatch;
            defer self.allocator.free(decompressed);
            @memcpy(target_mem.data[0..mem_len], decompressed);
            target_mem.markMemoryWrite(0, mem_len);
        }
    }

    /// Live producer of an incremental migration delta between two real
    /// snapshots. Reads the memory's dirty bitset — which holds exactly
    /// the writes since the latest capture — adapts it to the migration
    /// layer's 4 KiB bitmap, captures the child snapshot incrementally
    /// from `parent`, and serializes the delta of the pages that changed
    /// between the two captures. The parent must still be the latest
    /// capture of the memory: after any newer capture the bitset no
    /// longer describes the writes since the parent, so a stale parent
    /// is refused instead of producing an incomplete delta. Only the
    /// memory delta is serialized; globals, stack, registers and socket
    /// sections are left empty for their own producers.
    pub fn captureSnapshotDelta(
        self: *MigrationManager,
        store: *vm.Store,
        instance: *vm.Instance,
        parent: *const Snapshot,
        key_pair: std.crypto.sign.Ed25519.KeyPair,
    ) !SnapshotDelta {
        if (instance.mem_addrs.len == 0 or instance.mem_addrs[0] >= store.mems.items.len) {
            return error.MigrationMismatch;
        }
        const mem = &store.mems.items[instance.mem_addrs[0]];
        if (mem.data.len == 0) return error.MigrationMismatch;
        if (parent.capture_epoch != mem.snapshot_epoch) return error.StaleParentSnapshot;

        const parent_image = snapshotMemoryImage(parent, mem.data.len) orelse return error.MigrationMismatch;

        // The bitset is read before the child capture closes the epoch.
        var dirty_map = try live_migration.PageDirtyBitmap.initFromWasmBitset(
            self.allocator,
            &mem.dirty_bitset,
            mem.data.len / WASM_PAGE_SIZE,
        );
        defer dirty_map.deinit();

        const child = try store.snapshotIncremental(self.allocator, instance, parent);
        errdefer child.deinit();

        const child_image = snapshotMemoryImage(child, mem.data.len) orelse return error.MigrationMismatch;

        var serializer = live_migration.IncrementalStateSerializer.init(self.allocator);
        const payload = try serializer.serializeIncremental(
            parent_image,
            child_image,
            dirty_map,
            &.{},
            &.{},
            .{},
            &.{},
            &.{},
            key_pair,
        );
        return .{ .child_snapshot = child, .payload = payload };
    }

    /// Migrates a suspended Interpreter thread to a target Store and Instance
    pub fn migrateThread(
        self: *MigrationManager,
        source_interp: *vm.Interpreter,
        target_store: *vm.Store,
        target_instance: *vm.Instance,
    ) !*vm.Interpreter {
        const target_interp = try self.allocator.create(vm.Interpreter);
        errdefer self.allocator.destroy(target_interp);

        const entry_func_addr: u32 = if (target_instance.func_addrs.len > 0)
            target_instance.func_addrs[0]
        else
            source_interp.func_addr;
        target_interp.* = vm.Interpreter.init(self.allocator, target_store, entry_func_addr);
        errdefer target_interp.deinit();

        target_interp.suspended_pc = source_interp.suspended_pc;
        target_interp.current_pc = source_interp.current_pc;
        target_interp.is_suspended = source_interp.is_suspended;

        try target_interp.stack.values.appendSlice(self.allocator, source_interp.stack.values.items);
        for (source_interp.frame_stack.frames.items) |frame| {
            const locals_copy = try self.allocator.dupe(types.Value, frame.locals);
            errdefer self.allocator.free(locals_copy);
            try target_interp.frame_stack.frames.append(self.allocator, .{
                .module_instance = target_instance,
                .locals = locals_copy,
                .pc = frame.pc,
            });
        }
        try target_interp.control_frames.ensureTotalCapacity(self.allocator, source_interp.control_frames.items.len);
        for (source_interp.control_frames.items) |cf| {
            var cloned_cf = cf;
            if (cf.caught_exception) |exc| {
                const cloned_vals = try self.allocator.dupe(types.Value, exc.values);
                errdefer self.allocator.free(cloned_vals);
                const cloned_trace = try self.allocator.dupe(usize, exc.stack_trace);
                cloned_cf.caught_exception = .{
                    .tag_addr = exc.tag_addr,
                    .values = cloned_vals,
                    .stack_trace = cloned_trace,
                };
            }
            target_interp.control_frames.appendAssumeCapacity(cloned_cf);
        }
        return target_interp;
    }

    pub fn handoffViaSession(
        _: *MigrationManager,
        session: *migration_session.MigrationChannelSession,
        out_buf: []u8,
        delta_payload: []const u8,
        cpu_regs: live_migration.CpuRegisterState,
    ) ![]const u8 {
        return session.sealFastHandoffInto(out_buf, delta_payload, cpu_regs);
    }

    pub fn restoreViaSession(
        self: *MigrationManager,
        session: *migration_session.MigrationChannelSession,
        packet: []const u8,
        restored_heap: []u8,
        restored_regs: *live_migration.CpuRegisterState,
    ) !live_migration.MigrationHandoffProtocol.HandoffResult {
        const ks = self.trusted_keystore orelse return error.UntrustedMigrationSigner;
        if (!ks.isTrusted(session.peer_pub_key)) {
            return error.UntrustedMigrationSigner;
        }
        return session.transferAuthenticatedHandoffFast(packet, restored_heap, restored_regs);
    }
};
