const std = @import("std");
const zygos = @import("zygos");

pub const JitWasmHarness = struct {
    mod: zygos.Module,
    store: zygos.Store,
    linker: zygos.Linker,
    inst: *zygos.Instance,
    disp: *zygos.jit.impl.JitDispatcher,
    disp_allocator: ?std.mem.Allocator = null,

    pub fn initInPlace(self: *JitWasmHarness, allocator: std.mem.Allocator, wasm_bytes: []const u8) !void {
        self.disp_allocator = null;
        self.mod = try zygos.parseAndValidate(allocator, wasm_bytes);
        errdefer self.mod.deinit();
        self.store = zygos.Store.init(allocator);
        errdefer self.store.deinit();
        self.linker = zygos.Linker.init(allocator);
        errdefer self.linker.deinit();
        self.inst = try zygos.instantiate(allocator, &self.store, &self.mod, &self.linker);
        errdefer self.inst.deinit();
        self.store.active_instance = self.inst;
        self.disp = try zygos.jit.compileModuleJit(allocator, &self.mod, false);
        self.disp.attachToStore(&self.store);
    }

    pub fn initInPlaceWithPgo(self: *JitWasmHarness, allocator: std.mem.Allocator, wasm_bytes: []const u8) !void {
        self.mod = try zygos.parseAndValidate(allocator, wasm_bytes);
        errdefer self.mod.deinit();
        self.store = zygos.Store.init(allocator);
        errdefer self.store.deinit();
        self.linker = zygos.Linker.init(allocator);
        errdefer self.linker.deinit();
        self.inst = try zygos.instantiate(allocator, &self.store, &self.mod, &self.linker);
        errdefer self.inst.deinit();
        self.store.active_instance = self.inst;
        self.disp = try zygos.jit.impl.compileModuleJitWithPgo(allocator, &self.mod, false, true);
        self.disp_allocator = allocator;
        self.disp.attachToStore(&self.store);
    }

    pub fn deinit(self: *JitWasmHarness) void {
        self.disp.detachFromStore(&self.store);
        self.inst.deinit();
        self.linker.deinit();
        self.store.deinit();
        self.mod.deinit();
        if (self.disp_allocator) |alloc| {
            self.disp.deinit();
            alloc.destroy(self.disp);
        }
    }
};
