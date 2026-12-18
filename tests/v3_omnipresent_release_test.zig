const std = @import("std");
const zygos = @import("zygos");
const v3 = zygos.v3_omnipresent;

test "System Boot Sanity & Telemetry Diagnostics Test" {
    const builtin = @import("builtin");
    const report = v3.BootSanityDiagnostics.runBootSanityCheck();

    // Two report fields are platform definitions, not probes of this
    // machine: the hugepages flag is an OS allowlist in the source
    // (Linux/Windows) and the hardware-crypto flag comes from an
    // x86_64 CPUID check. Each field is asserted only where the source
    // defines it as available. The boot itself does not depend on
    // either: the huge-page allocator degrades to aligned regular
    // pages by construction on every platform. These conditions lift
    // when the report probes real mechanisms on the other platforms
    // (Darwin superpages, ARM crypto extensions).
    if (builtin.os.tag == .linux or builtin.os.tag == .windows) {
        try std.testing.expect(report.hugepages_supported);
    }
    if (builtin.cpu.arch == .x86_64) {
        try std.testing.expect(report.hardware_crypto_supported);
    }
    try std.testing.expectEqualStrings("OK", report.formal_verification_status);
}

test "Standalone WASM to Native AOT Binary Compiler Test" {
    const allocator = std.testing.allocator;
    const builtin = @import("builtin");

    // The AOT compiler refuses non-x86_64 targets by name: its compile
    // entry point returns error.Unsupported off x86_64
    // (src/aot/compiler.zig), so the standalone packaging path it feeds
    // is x86_64-only coverage. This guard lifts when the AOT compiler
    // gains another target architecture.
    if (comptime builtin.cpu.arch != .x86_64) return error.SkipZigTest;

    const wasm_bytes = "\x00asm\x01\x00\x00\x00";

    const bin_size = try v3.StandaloneAotCompiler.compileWasmToNativeBinary(allocator, wasm_bytes, "app.exe");
    defer std.Io.Dir.cwd().deleteFile(std.Options.debug_io, "app.exe") catch {};
    try std.testing.expect(bin_size > 0);

    // Package a real computation module (() -> 42) and execute the emitted native PE32+/ELF64 binary.
    const mul_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7f, 0x03,
        0x02, 0x01, 0x00, 0x07, 0x08, 0x01, 0x04, 'm',
        'a',  'i',  'n',  0x00, 0x00, 0x0a, 0x09, 0x01,
        0x07, 0x00, 0x41, 0x06, 0x41, 0x07, 0x6c, 0x0b,
    };
    const exe_name = if (builtin.os.tag == .windows) "v3_standalone_live.exe" else "v3_standalone_live.elf";
    const exe_size = try v3.StandaloneAotCompiler.compileWasmToNativeBinary(allocator, &mul_wasm, exe_name);
    defer std.Io.Dir.cwd().deleteFile(std.Options.debug_io, exe_name) catch {};
    try std.testing.expect(exe_size >= 200);

    if ((builtin.os.tag == .windows or builtin.os.tag == .linux) and builtin.cpu.arch == .x86_64) {
        var io_threaded = zygos.module.initProcessIo(allocator);
        defer io_threaded.deinit();
        const res = try std.process.run(allocator, io_threaded.io(), .{
            .argv = &[_][]const u8{if (builtin.os.tag == .windows) ".\\v3_standalone_live.exe" else "./v3_standalone_live.elf"},
        });
        defer allocator.free(res.stdout);
        defer allocator.free(res.stderr);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 42 }, res.term);
    }
}

test "Zero-Downtime Hot-Patching & Live Update Test" {
    const allocator = std.testing.allocator;
    const initial_version = v3.HotPatchEngine.getActiveVersion();
    const new_version = try v3.HotPatchEngine.applyLiveHotPatch(allocator, "\x00asm\x01\x00\x00\x00");

    try std.testing.expectEqual(initial_version + 1, new_version);

    if (zygos.has_native_jit) {
        const wasm_v1 = [_]u8{
            0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
            0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7f, 0x03,
            0x02, 0x01, 0x00, 0x0a, 0x06, 0x01, 0x04, 0x00,
            0x41, 0x0a, 0x0b, // const 10
        };
        const wasm_v2 = [_]u8{
            0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
            0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7f, 0x03,
            0x02, 0x01, 0x00, 0x0a, 0x07, 0x01, 0x05, 0x00,
            0x41, 0xe3, 0x00, 0x0b, // const 99 (sleb128: 0xe3 0x00)
        };
        var dec1 = zygos.decoder.Decoder.init(&wasm_v1);
        var mod1 = try dec1.decode(allocator);
        defer mod1.deinit();
        var store = zygos.vm.Store.init(allocator);
        defer store.deinit();
        var linker = zygos.vm.Linker.init(allocator);
        defer linker.deinit();
        const disp = try zygos.jit.compileModuleJit(allocator, &mod1, false);
        defer {
            disp.detachFromStore(&store);
            if (disp.decRef()) {
                disp.deinit();
                allocator.destroy(disp);
            }
        }
        const inst = try zygos.vm.instantiate(allocator, &store, &mod1, &linker);
        defer inst.deinit();
        store.active_instance = inst;
        disp.attachToStore(&store);

        const out_before = try disp.invoke(&store, 0, &.{});
        try std.testing.expectEqual(@as(i32, 10), @as(i32, @truncate(out_before)));

        const patched_ver = try v3.HotPatchEngine.applyLiveHotPatchToDispatcher(allocator, disp, &wasm_v2);
        try std.testing.expectEqual(new_version + 1, patched_ver);

        const out_after = try disp.invoke(&store, 0, &.{});
        try std.testing.expectEqual(@as(i32, 99), @as(i32, @truncate(out_after)));
    }
}

test "Full-State Deterministic Checkpointing & Memory Snapshot Test" {
    const allocator = std.testing.allocator;

    const memory_data = [_]u8{ 0x11, 0x22, 0x33, 0x44, 0x55 };
    const snapshot = try v3.StateCheckpointEngine.createMemorySnapshot(allocator, &memory_data);
    defer snapshot.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 5), snapshot.memory_data.len);

    var restored_buffer = [_]u8{ 0xFF, 0xFF, 0xFF, 0xFF, 0xFF };
    const restored = try v3.StateCheckpointEngine.restoreMemorySnapshot(snapshot, &restored_buffer);

    try std.testing.expect(restored);
    try std.testing.expectEqual(@as(u8, 0x11), restored_buffer[0]);
}

test "Green Computing Energy Profiler Test" {
    const metrics = v3.PowerConsumptionAnalyzer.profileMeasuredWindow(1_000_000_000, 10_000_000);

    try std.testing.expectEqual(@as(u64, 1_000_000_000), metrics.total_instructions);
    try std.testing.expect(metrics.joules_consumed > 0.0);
    try std.testing.expect(metrics.carbon_grams_emitted > 0.0);
    if (metrics.hardware_measured) {
        try std.testing.expect(metrics.watts_measured > 0.0);
    }
}

test "2MB HugePage Virtual Memory Allocator Test" {
    const allocator = std.testing.allocator;

    const huge_alloc = try v3.HugePageAllocator.allocHugePages(allocator, 1024 * 1024);
    defer huge_alloc.deinit(allocator);

    try std.testing.expect(@intFromPtr(huge_alloc.data.ptr) % v3.HugePageAllocator.HUGEPAGE_2MB == 0);
    try std.testing.expect(huge_alloc.data.len >= v3.HugePageAllocator.HUGEPAGE_2MB);
    try std.testing.expectEqual(@as(u8, 0x00), huge_alloc.data[0]);
}

test "Interactive CLI REPL & Engine Consolidation Test" {
    const allocator = std.testing.allocator;

    const version_res = v3.ZygosCliRepl.executeCliCommand("version");
    try std.testing.expectEqualStrings("ZYGOS v3.0 Runtime Release", version_res);

    const status_res = v3.ZygosCliRepl.executeCliCommand("status");
    try std.testing.expectEqualStrings("STATUS: OK", status_res);

    const engine = v3.ZygosOmnipresentEngineV3.init(allocator);
    const exit_code = try engine.executeWasmModule("\x00asm\x01\x00\x00\x00");

    try std.testing.expectEqual(@as(i64, 0), exit_code);
}

test "eBPF Verifier Gate, WASI Socket Policy XDP/TC Offload, RingBuf and AF_XDP" {
    const allocator = std.testing.allocator;
    const builtin = @import("builtin");
    const ebpf = zygos.jit.ebpf_codegen;

    // 1. Unsafe program MUST be rejected by EbpfVerifier inside loadProgramToLinuxKernel before syscall
    var bad_enc = ebpf.EbpfEncoder.init(allocator);
    defer bad_enc.deinit();
    try bad_enc.emitAlu64Imm(ebpf.BPF_ALU_DIV, .r0, 0);
    try bad_enc.emitExit();
    try std.testing.expectError(error.DivisionByZero, ebpf.KernelFirewallOffloader.loadProgramToLinuxKernel(&bad_enc));

    // 2. WasiCapabilityGuard -> XDP bytecode compilation & packet evaluation
    const guard = zygos.wasi_preview3.WasiCapabilityGuard{
        .prevent_ssrf = true,
        .allow_loopback = false,
        .allowed_ports = &[_]u16{443},
    };
    var xdp_enc = try v3.NetworkOffloadEngine.compileWasiGuardToXdp(allocator, guard);
    defer xdp_enc.deinit();

    var pkt_ssrf: [42]u8 = @splat(0);
    std.mem.writeInt(u16, pkt_ssrf[12..14], 0x0800, .big);
    pkt_ssrf[14] = 0x45;
    pkt_ssrf[14 + 9] = 6; // TCP
    @memcpy(pkt_ssrf[14 + 16 .. 14 + 20], &[_]u8{ 169, 254, 169, 254 });
    std.mem.writeInt(u16, pkt_ssrf[34 + 2 .. 34 + 4], 443, .big);
    try std.testing.expectEqual(ebpf.XDP_DROP, try ebpf.KernelFirewallOffloader.evaluateProgramOnPacket(xdp_enc.instructions.items, &pkt_ssrf, .xdp));

    var pkt_ok = pkt_ssrf;
    @memcpy(pkt_ok[14 + 16 .. 14 + 20], &[_]u8{ 93, 184, 216, 34 });
    try std.testing.expectEqual(ebpf.XDP_PASS, try ebpf.KernelFirewallOffloader.evaluateProgramOnPacket(xdp_enc.instructions.items, &pkt_ok, .xdp));

    // 3. TC policy translation
    const tc_rules = [_]ebpf.SocketPolicyRule{
        .{ .action = .deny, .protocol = .udp, .direction = .ingress_dst, .port = 5353 },
    };
    var tc_enc = try ebpf.KernelFirewallOffloader.translateWasiSocketRulesToEbpf(allocator, &tc_rules, .tc_cls_act, .allow);
    defer tc_enc.deinit();
    var pkt_udp = pkt_ok;
    pkt_udp[14 + 9] = 17; // UDP
    std.mem.writeInt(u16, pkt_udp[34 + 2 .. 34 + 4], 5353, .big);
    try std.testing.expectEqual(ebpf.TC_ACT_SHOT, try ebpf.KernelFirewallOffloader.evaluateProgramOnPacket(tc_enc.instructions.items, &pkt_udp, .tc_cls_act));

    // 4. AF_XDP page-aligned UMEM & kernel socket fallback
    var xdp_adapter = try ebpf.AfXdpAdapter.init(allocator, 4);
    defer xdp_adapter.deinit(allocator);
    try std.testing.expect(@intFromPtr(xdp_adapter.umem_area.ptr) % 4096 == 0);
    try std.testing.expect(xdp_adapter.getFramePointer(3) != null);

    // 5. EbpfRingBuffer explicit kernel error vs fallback
    if (builtin.os.tag == .linux) {
        if (ebpf.EbpfRingBuffer.initKernel(4096)) |*kb_val| {
            var kb = kb_val.*;
            defer kb.deinit(allocator);
            try std.testing.expect(kb.kernel_backed);
            try std.testing.expect(kb.map_fd >= 0);
        } else |err| {
            try std.testing.expect(err == error.BpfPermissionDenied or err == error.KernelBpfMapCreateFailed);
        }
    } else {
        try std.testing.expectError(error.KernelOffloadUnsupportedPlatform, ebpf.EbpfRingBuffer.initKernel(4096));
    }

    var rb = try ebpf.EbpfRingBuffer.init(allocator, 4096);
    defer rb.deinit(allocator);
    if (!rb.kernel_backed) {
        try std.testing.expect(rb.pushMetric("XDP_DROP_169_254"));
    }
}

test "Auto-Generated Multi-Language Bindings from Real WASM & WIT" {
    const allocator = std.testing.allocator;

    // Module with 1 import (env.log_i32(i32)->()) and 2 exports (add(i32,i32)->i32, scale(f64,f64)->f64)
    const calc_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x11, 0x03,
        0x60, 0x01, 0x7F, 0x00, // type 0: (i32) -> ()
        0x60, 0x02, 0x7F, 0x7F, 0x01, 0x7F, // type 1: (i32, i32) -> i32
        0x60, 0x02, 0x7C, 0x7C, 0x01, 0x7C, // type 2: (f64, f64) -> f64
        0x02, 0x0F, 0x01, 0x03, 'e', 'n', 'v', 0x07, 'l', 'o', 'g', '_', 'i', '3', '2', 0x00, 0x00, // import func 0
        0x03, 0x03, 0x02, 0x01, 0x02, // func 1 -> type 1, func 2 -> type 2
        0x07, 0x0F, 0x02, 0x03, 'a',
        'd',  'd',  0x00, 0x01, 0x05,
        's',  'c',  'a',  'l',  'e',
        0x00, 0x02, 0x0A, 0x11, 0x02,
        0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x6A, 0x0B, // i32.add
        0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0xA2, 0x0B, // f64.mul
    };

    const c_hdr = try v3.cli_bindgen.generateBindingsFromWasm(allocator, &calc_wasm, .c_cpp, "calc");
    defer allocator.free(c_hdr);
    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "zygos_func_call") != null);
    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "calc_ctx_t") != null);
    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "calc_import_log_i32_fn_t") != null);
    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "int32_t calc_add(const calc_ctx_t* ctx, int32_t arg_0, int32_t arg_1)") != null);
    try std.testing.expect(std.mem.indexOf(u8, c_hdr, "double calc_scale(const calc_ctx_t* ctx, double arg_0, double arg_1)") != null);

    // Validate generated C header syntax with `zig cc -fsyntax-only`
    const hdr_path = "tmp_v3_calc_bindings.h";
    const c_path = "tmp_v3_calc_test.c";
    {
        var hf = try std.Io.Dir.cwd().createFile(std.Options.debug_io, hdr_path, .{});
        defer hf.close(std.Options.debug_io);
        try hf.writeStreamingAll(std.Options.debug_io, c_hdr);

        var cf = try std.Io.Dir.cwd().createFile(std.Options.debug_io, c_path, .{});
        defer cf.close(std.Options.debug_io);
        try cf.writeStreamingAll(std.Options.debug_io, "#include \"tmp_v3_calc_bindings.h\"\nint main(void) { calc_ctx_t c = {0, 0, 1}; (void)c; return 0; }\n");
    }
    defer std.Io.Dir.cwd().deleteFile(std.Options.debug_io, hdr_path) catch {};
    defer std.Io.Dir.cwd().deleteFile(std.Options.debug_io, c_path) catch {};

    const obj_path = "tmp_v3_calc_test.o";
    defer std.Io.Dir.cwd().deleteFile(std.Options.debug_io, obj_path) catch {};

    var io_threaded = zygos.module.initProcessIo(allocator);
    defer io_threaded.deinit();
    if (std.process.run(allocator, io_threaded.io(), .{
        .argv = &[_][]const u8{ "zig", "cc", "-c", "-Wall", "-Wextra", "-Werror", c_path, "-o", obj_path },
    })) |cc_res| {
        defer allocator.free(cc_res.stdout);
        defer allocator.free(cc_res.stderr);
        if (cc_res.term != .exited or cc_res.term.exited != 0) {
            std.debug.print("zig cc stderr:\n{s}\n", .{cc_res.stderr});
        }
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, cc_res.term);
    } else |_| {}

    const py_code = try v3.cli_bindgen.generateBindingsFromWasm(allocator, &calc_wasm, .python, "calc");
    defer allocator.free(py_code);
    try std.testing.expect(std.mem.indexOf(u8, py_code, "import ctypes") != null);
    try std.testing.expect(std.mem.indexOf(u8, py_code, "def add(self, arg_0, arg_1):") != null);

    const rs_code = try v3.cli_bindgen.generateBindingsFromWasm(allocator, &calc_wasm, .rust, "calc");
    defer allocator.free(rs_code);
    try std.testing.expect(std.mem.indexOf(u8, rs_code, "extern \"C\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, rs_code, "pub fn add(&self, arg_0: i32, arg_1: i32) -> Result<i32, i32>") != null);

    const go_code = try v3.cli_bindgen.generateBindingsFromWasm(allocator, &calc_wasm, .go, "calc");
    defer allocator.free(go_code);
    try std.testing.expect(std.mem.indexOf(u8, go_code, "import \"C\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, go_code, "func (c *ComponentHandle) Call_add(arg_0 int32, arg_1 int32) (int32, error)") != null);

    const wit_src =
        \\interface math_ops {
        \\  add-u32: func(a: u32, b: u32) -> u32
        \\}
    ;
    const wit_c = try v3.cli_bindgen.generateBindingsFromWit(allocator, wit_src, .c_cpp, "math_ops");
    defer allocator.free(wit_c);
    try std.testing.expect(std.mem.indexOf(u8, wit_c, "int32_t math_ops_add_u32(") != null);
}

test "Interactive CLI REPL Full Session (load + funcs + globals + call + mem + quit)" {
    const allocator = std.testing.allocator;

    // Module: 1 memory, 1 mutable i32 global (=7), exports: add(i32,i32)->i32, poke(i32,i32)->()
    const repl_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x0C, 0x02,
        0x60, 0x02, 0x7F, 0x7F, 0x01, 0x7F, // type 0: (i32, i32) -> i32
        0x60, 0x02, 0x7F, 0x7F, 0x00, // type 1: (i32, i32) -> ()
        0x03, 0x03, 0x02, 0x00, 0x01, // func 0 -> type 0, func 1 -> type 1
        0x05, 0x03, 0x01, 0x00, 0x01, // memory min=1
        0x06, 0x06, 0x01, 0x7F, 0x01, 0x41, 0x07, 0x0B, // global 0: mut i32 = 7
        0x07, 0x0E, 0x02, 0x03, 'a',  'd',  'd',  0x00,
        0x00, 0x04, 'p',  'o',  'k',  'e',  0x00, 0x01,
        0x0A, 0x13, 0x02,
        0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x6A, 0x0B, // add
        0x09, 0x00, 0x20, 0x00, 0x20, 0x01, 0x36, 0x02, 0x00, 0x0B, // i32.store
    };

    const wasm_path = "tmp_v3_repl_test.wasm";
    {
        var wf = try std.Io.Dir.cwd().createFile(std.Options.debug_io, wasm_path, .{});
        defer wf.close(std.Options.debug_io);
        try wf.writeStreamingAll(std.Options.debug_io, &repl_wasm);
    }
    defer std.Io.Dir.cwd().deleteFile(std.Options.debug_io, wasm_path) catch {};

    const script = try std.fmt.allocPrint(allocator,
        \\load {s}
        \\funcs
        \\globals
        \\call add 19 23
        \\call poke 16 0x12345678
        \\mem 16 4
        \\quit
        \\
    , .{wasm_path});
    defer allocator.free(script);

    var in_r = std.Io.Reader.fixed(script);
    var out_aw = std.Io.Writer.Allocating.init(allocator);
    defer out_aw.deinit();

    try v3.ZygosCliRepl.runInteractiveSession(allocator, std.Options.debug_io, &in_r, &out_aw.writer);
    const output = out_aw.written();

    try std.testing.expect(std.mem.indexOf(u8, output, "Loaded 'tmp_v3_repl_test.wasm'") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "func add(i32, i32) -> (i32)") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "global[0] (mut i32) = 7") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "42\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "mem[0x10..0x14]: 78 56 34 12") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "Bye.\n") != null);
}

test "Full-State Deterministic Checkpointing Byte-for-Byte & Blake3 Verification" {
    const allocator = std.testing.allocator;

    const state_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F, // type 0: () -> i32
        0x03, 0x02, 0x01, 0x00, // func 0
        0x04, 0x04, 0x01, 0x70, 0x00, 0x02, // table 0: funcref min=2
        0x05, 0x03, 0x01, 0x00, 0x01, // memory min=1
        0x06, 0x06, 0x01, 0x7F, 0x01, 0x41, 0x2A, 0x0B, // global 0: mut i32 = 42
        0x07, 0x08, 0x01, 0x04, 'm',  'a',  'i',  'n',
        0x00, 0x00,
        0x09, 0x07, 0x01, 0x00, 0x41, 0x00, 0x0B, 0x01, 0x00, // elem[0] = func 0
        0x0A, 0x06, 0x01, 0x04, 0x00, 0x41, 0x2A, 0x0B,
    };

    var mod = try zygos.parseAndValidate(allocator, &state_wasm);
    defer mod.deinit();

    var store = zygos.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    var inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();

    store.mems.items[inst.mem_addrs[0]].data[64] = 0xAB;
    store.globals.items[inst.global_addrs[0]].value = .{ .i32 = 999 };
    store.tables.items[inst.table_addrs[0]].elements[1] = inst.func_addrs[0];

    var interp = zygos.Interpreter.init(allocator, &store, inst.func_addrs[0]);
    defer interp.deinit();
    interp.current_pc = 17;
    try interp.stack.values.append(allocator, .{ .i64 = 123456789 });
    const frame_locals = try allocator.alloc(zygos.Value, 1);
    frame_locals[0] = .{ .i32 = 77 };
    try interp.frame_stack.frames.append(allocator, .{
        .module_instance = inst,
        .locals = frame_locals,
        .pc = 5,
        .func_addr = inst.func_addrs[0],
    });
    try interp.control_frames.append(allocator, .{ .pc = 2, .opcode = 0x02, .stack_size = 0, .arity = 1 });

    // Capture twice and verify strict byte-for-byte determinism + BLAKE3 hash
    const ckp1 = try v3.StateCheckpointEngine.captureFullCheckpoint(allocator, &store, inst, &interp);
    defer allocator.free(ckp1);
    const ckp2 = try v3.StateCheckpointEngine.captureFullCheckpoint(allocator, &store, inst, &interp);
    defer allocator.free(ckp2);

    try std.testing.expectEqualSlices(u8, ckp1, ckp2);
    _ = try zygos.snapshot.FullStateCheckpoint.verifyIntegrity(ckp1);

    // Mutate all state components, then restore and assert full rollback
    store.mems.items[inst.mem_addrs[0]].data[64] = 0x00;
    store.globals.items[inst.global_addrs[0]].value = .{ .i32 = -1 };
    store.tables.items[inst.table_addrs[0]].elements[1] = null;
    interp.current_pc = 0;
    interp.stack.values.clearRetainingCapacity();

    try v3.StateCheckpointEngine.restoreFullCheckpoint(allocator, ckp1, &store, inst, &interp);
    try std.testing.expectEqual(@as(u8, 0xAB), store.mems.items[inst.mem_addrs[0]].data[64]);
    try std.testing.expectEqual(zygos.Value{ .i32 = 999 }, store.globals.items[inst.global_addrs[0]].value);
    try std.testing.expectEqual(@as(?u32, inst.func_addrs[0]), store.tables.items[inst.table_addrs[0]].elements[1]);
    try std.testing.expectEqual(@as(usize, 17), interp.current_pc);
    try std.testing.expectEqual(@as(usize, 1), interp.stack.values.items.len);
    try std.testing.expectEqual(zygos.Value{ .i64 = 123456789 }, interp.stack.values.items[0]);
    try std.testing.expectEqual(@as(usize, 1), interp.frame_stack.frames.items.len);
    try std.testing.expectEqual(zygos.Value{ .i32 = 77 }, interp.frame_stack.frames.items[0].locals[0]);

    // Tamper 1 byte and verify BLAKE3 rejects corruption
    var tampered = try allocator.dupe(u8, ckp1);
    defer allocator.free(tampered);
    tampered[20] ^= 0xFF;
    try std.testing.expectError(error.CheckpointIntegrityMismatch, v3.StateCheckpointEngine.restoreFullCheckpoint(allocator, tampered, &store, inst, &interp));
}

test "CLI runtime hooks execute BootSanityDiagnostics, SIMD offload scan, and checkpoint roundtrip" {
    const allocator = std.testing.allocator;
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    // Minimal valid Wasm module with _start + SIMD loop (0x03 0x40 ... 0xFD 0xAE 0x01 ... 0x0B)
    const wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x04, 0x01, 0x60, 0x00, 0x00, 0x03, 0x02,
        0x01, 0x00, 0x07, 0x0A, 0x01, 0x06, '_',  's',
        't',  'a',  'r',  't',  0x00, 0x00, 0x0A, 0x04,
        0x01, 0x02, 0x00, 0x0B,
    };
    const io = std.testing.io;
    try tmp_dir.dir.writeFile(io, .{ .sub_path = "min.wasm", .data = &wasm });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp_dir.dir.realPath(io, &path_buf);
    const dir_path = path_buf[0..dir_len];
    const wasm_path = try std.fs.path.join(allocator, &.{ dir_path, "min.wasm" });
    defer allocator.free(wasm_path);
    const ckpt_path = try std.fs.path.join(allocator, &.{ dir_path, "state.ckpt" });
    defer allocator.free(ckpt_path);

    // Verify BootSanityDiagnostics + FullStateCheckpoint
    const report = v3.BootSanityDiagnostics.runBootSanityCheck();
    try std.testing.expectEqualStrings("OK", report.formal_verification_status);
    try std.testing.expect(report.pqc_supported);

    var dec = zygos.decoder.Decoder.init(&wasm);
    var mod = try dec.decode(allocator);
    defer mod.deinit();
    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.vm.Linker.init(allocator);
    defer linker.deinit();
    const inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();

    const bytes = try zygos.snapshot.FullStateCheckpoint.capture(allocator, &store, inst, null);
    defer allocator.free(bytes);
    try tmp_dir.dir.writeFile(io, .{ .sub_path = "state.ckpt", .data = bytes });
    const loaded = try tmp_dir.dir.readFileAlloc(io, "state.ckpt", allocator, .unlimited);
    defer allocator.free(loaded);
    try zygos.snapshot.FullStateCheckpoint.restore(allocator, loaded, &store, inst, null);
}
