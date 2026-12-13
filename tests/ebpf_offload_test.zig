const std = @import("std");
const zygos = @import("zygos");
const ebpf = zygos.jit.ebpf_codegen;

// eBPF Network Acceleration Test Suite
// Validates eBPF 64-bit instruction encoding, AF_XDP zero-copy UMEM setup,
// static safety verifier checks, XDP firewall compilation, and RingBuffer metrics.

test "eBPF 64-bit Instruction Encoding & Verifier Validation" {
    const allocator = std.testing.allocator;
    var enc = ebpf.EbpfEncoder.init(allocator);
    defer enc.deinit();

    // 1. Emit ALU64 and memory access instructions
    try enc.emitAlu64Imm(ebpf.BPF_ALU_ADD, .r0, 42);
    try enc.emitLdx(.r2, .r1, 0);
    try enc.emitStx(.r10, .r2, -8);
    try enc.emitJmpImm(ebpf.BPF_JMP_JEQ, .r2, 42, 1);
    try enc.emitAlu64Imm(ebpf.BPF_ALU_ADD, .r0, 1);
    try enc.emitExit();

    // 6 instructions * 8 bytes = 48 bytes total (JEQ +1 skips fallthrough ADD and lands on EXIT)
    const bytecode = enc.getBytecode();
    try std.testing.expectEqual(@as(usize, 48), bytecode.len);

    // 2. Static Safety Verifier Check
    try ebpf.EbpfVerifier.verifyProgram(enc.instructions.items);
}

test "AF_XDP Zero-Copy UMEM Allocation & Frame Pointer Test" {
    const allocator = std.testing.allocator;
    var xdp_adapter = try ebpf.AfXdpAdapter.init(allocator, 16);
    defer xdp_adapter.deinit(allocator);

    const frame0 = xdp_adapter.getFramePointer(0);
    const frame15 = xdp_adapter.getFramePointer(15);
    const frame_oob = xdp_adapter.getFramePointer(16);

    try std.testing.expect(frame0 != null);
    try std.testing.expect(frame15 != null);
    try std.testing.expectEqual(@as(?[*]u8, null), frame_oob);
}

test "Kernel XDP Firewall Filter Compilation & RingBuffer Test" {
    const allocator = std.testing.allocator;
    var filter_enc = try ebpf.KernelFirewallOffloader.compileXdpFilter(allocator, 8080);
    defer filter_enc.deinit();

    try ebpf.EbpfVerifier.verifyProgram(filter_enc.instructions.items);

    var ring_buf = try ebpf.EbpfRingBuffer.init(allocator, 1024);
    defer ring_buf.deinit(allocator);

    const metric_data = "PACKET_DROP_PORT_8080";
    try std.testing.expect(ring_buf.pushMetric(metric_data));
}

test "Preview2Context offloadFirewallToKernel verifies and compiles eBPF XDP program" {
    const allocator = std.testing.allocator;
    var el = zygos.async_net.EventLoop.init(allocator);
    defer el.deinit();
    var fw = try zygos.async_net.Firewall.init(allocator, .{ .allowed_ports = &.{ 443, 8443 } });
    defer fw.deinit();

    var p2 = zygos.wasi_preview2.Preview2Context.init(allocator, &el, &fw);
    defer p2.deinit();

    const insn_count = try p2.offloadFirewallToKernel();
    try std.testing.expect(insn_count > 0);
}

test "Preview2Context registerImports triggers eBPF firewall verification in production path" {
    const allocator = std.testing.allocator;
    var el = zygos.async_net.EventLoop.init(allocator);
    defer el.deinit();
    var fw = try zygos.async_net.Firewall.init(allocator, .{ .allowed_ports = &.{ 443, 8443 } });
    defer fw.deinit();

    var p2 = zygos.wasi_preview2.Preview2Context.init(allocator, &el, &fw);
    defer p2.deinit();

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.vm.Linker.init(allocator);
    defer linker.deinit();

    try p2.registerImports(&store, &linker);
    try std.testing.expect(p2.ebpf_verified_insns > 0);
}
