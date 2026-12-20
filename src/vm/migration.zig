const std = @import("std");
const vm = @import("../vm.zig");
const types = @import("../types.zig");
const Snapshot = @import("snapshot.zig").Snapshot;
const FullStateCheckpoint = @import("full_state_checkpoint.zig").FullStateCheckpoint;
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

    /// Refuses to freeze state the single record format cannot carry
    /// exactly. The format stores reference values by index or as
    /// null, so a non-null heap reference in a global, on the
    /// suspended interpreter's stack, or in a suspended frame's locals
    /// would be silently written as null; freezing refuses by name
    /// instead, preserving the contract this manager has always kept:
    /// migrate exactly, or refuse.
    fn refuseNonNullHeapRefs(store: *vm.Store, instance: *vm.Instance) !void {
        for (instance.global_addrs) |addr| {
            if (addr >= store.globals.items.len) return error.MigrationMismatch;
            if (FullStateCheckpoint.containsNonNullHeapRef(store.globals.items[addr].value)) {
                return error.UnsupportedGcReferenceMigration;
            }
        }
        if (store.suspended_interpreter) |interp| {
            for (interp.stack.values.items) |v| {
                if (FullStateCheckpoint.containsNonNullHeapRef(v)) {
                    return error.UnsupportedGcReferenceMigration;
                }
            }
            for (interp.frame_stack.frames.items) |frame| {
                for (frame.locals) |v| {
                    if (FullStateCheckpoint.containsNonNullHeapRef(v)) {
                        return error.UnsupportedGcReferenceMigration;
                    }
                }
            }
        }
    }

    /// Serializes full instance state as a migration-state record of
    /// the single state format (FullStateCheckpoint) and signs the
    /// record bytes via Ed25519. The record carries memories, globals,
    /// tables, fuel/epoch and the suspended interpreter wholesale; the
    /// manager adds no serialization of its own.
    pub fn freezeAndSign(self: *MigrationManager, store: *vm.Store, instance: *vm.Instance, secret_key: [64]u8) !MigrationPackage {
        try refuseNonNullHeapRefs(store, instance);

        const state_data = try FullStateCheckpoint.captureMigrationState(self.allocator, store, instance, null);
        errdefer self.allocator.free(state_data);

        const pair = try std.crypto.sign.Ed25519.KeyPair.fromSecretKey(.{ .bytes = secret_key });
        const sig = try pair.sign(state_data, null);

        return MigrationPackage{
            .signature = sig.toBytes(),
            .pub_key = pair.public_key.toBytes(),
            .state_data = state_data,
        };
    }

    /// Verifies the package (trusted signer, Ed25519 signature) and
    /// restores its state record into the target store and instance.
    /// The record itself is verified again on the way in: kind must be
    /// migration_state and the format's BLAKE3 trailer must match, so
    /// a tampered record fails even under a valid signature.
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

        // 3. Restore the single-format record.
        try FullStateCheckpoint.restoreMigrationState(self.allocator, pkg.state_data, store, instance, null);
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
