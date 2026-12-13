//! ref_validator_regression_test.zig — Regression corpus for the (ref $t)
//! validator/execution correction (pendencia 35).
//!
//! The embedded modules are hand-assembled probes, generated and verified
//! by decode-back against the spec, with wasmtime 46 (GC + function
//! references enabled) as the acceptance oracle; the generator and the
//! study corpus are preserved in the builder workspace
//! (estudo-validador-ref/gen_probes.py). Each probe isolates one position
//! where a concrete reference type (ref $t) / (ref null $t) can appear.
//!
//! Before the correction, 13 of the valid probes were rejected at
//! validation (the body GC handlers stacked only abstract types, and block
//! results lost their concrete meta across catch frames), 7 more were
//! rejected only at execution (a concrete ref.null was born with a funcref
//! tag, and global.set/table.set compared against the type of the value
//! currently stored instead of the declared type), and the negative probe
//! n3 was wrongly ACCEPTED (a struct.new operand of an unrelated struct
//! type passed the raw field check). The valid probes must now validate,
//! instantiate and run to completion; every negative probe must be
//! rejected at validation.
//!
//! anchor_abstract is the abstract twin of the GC-pressure anchor: its
//! global is declared (ref null structref) and the body runs struct.get
//! on the abstract value. It must keep validating and running: in this
//! correction the GC handlers check field/element operands and products
//! against the concrete metas, while the struct/array receiver operand
//! of get/set/fill/copy/init stays checked at class level, as before.

const std = @import("std");
const zygos = @import("zygos");

const Probe = struct { name: []const u8, bytes: []const u8 };

const VALID = [_]Probe{
    .{ .name = "p01_global_decl", .bytes = @embedFile("ref_validator_probes/p01_global_decl.wasm") },
    .{ .name = "p03_global_set_from_new", .bytes = @embedFile("ref_validator_probes/p03_global_set_from_new.wasm") },
    .{ .name = "p04_global_get_drop", .bytes = @embedFile("ref_validator_probes/p04_global_get_drop.wasm") },
    .{ .name = "p05_global_get_to_set", .bytes = @embedFile("ref_validator_probes/p05_global_get_to_set.wasm") },
    .{ .name = "p05b_call_arg_from_global", .bytes = @embedFile("ref_validator_probes/p05b_call_arg_from_global.wasm") },
    .{ .name = "p05c_concrete_param_declared", .bytes = @embedFile("ref_validator_probes/p05c_concrete_param_declared.wasm") },
    .{ .name = "p05d_call_abstract_param", .bytes = @embedFile("ref_validator_probes/p05d_call_abstract_param.wasm") },
    .{ .name = "p06_local_flow", .bytes = @embedFile("ref_validator_probes/p06_local_flow.wasm") },
    .{ .name = "p07_local_nonnull", .bytes = @embedFile("ref_validator_probes/p07_local_nonnull.wasm") },
    .{ .name = "p08_call_arg_new", .bytes = @embedFile("ref_validator_probes/p08_call_arg_new.wasm") },
    .{ .name = "p09_return_new", .bytes = @embedFile("ref_validator_probes/p09_return_new.wasm") },
    .{ .name = "p10_param_return_identity", .bytes = @embedFile("ref_validator_probes/p10_param_return_identity.wasm") },
    .{ .name = "p11_field_store_new", .bytes = @embedFile("ref_validator_probes/p11_field_store_new.wasm") },
    .{ .name = "p12_field_set_get", .bytes = @embedFile("ref_validator_probes/p12_field_set_get.wasm") },
    .{ .name = "p13_array_elem", .bytes = @embedFile("ref_validator_probes/p13_array_elem.wasm") },
    .{ .name = "p14_array_default_null", .bytes = @embedFile("ref_validator_probes/p14_array_default_null.wasm") },
    .{ .name = "p15_table_concrete", .bytes = @embedFile("ref_validator_probes/p15_table_concrete.wasm") },
    .{ .name = "p15b_table_get_only", .bytes = @embedFile("ref_validator_probes/p15b_table_get_only.wasm") },
    .{ .name = "p15c_table_set_only", .bytes = @embedFile("ref_validator_probes/p15c_table_set_only.wasm") },
    .{ .name = "p16_block_result", .bytes = @embedFile("ref_validator_probes/p16_block_result.wasm") },
    .{ .name = "p16b_block_direct_ref", .bytes = @embedFile("ref_validator_probes/p16b_block_direct_ref.wasm") },
    .{ .name = "p16d_block_idx_dropped", .bytes = @embedFile("ref_validator_probes/p16d_block_idx_dropped.wasm") },
    .{ .name = "p16e_block_direct_returned", .bytes = @embedFile("ref_validator_probes/p16e_block_direct_returned.wasm") },
    .{ .name = "p17_if_result", .bytes = @embedFile("ref_validator_probes/p17_if_result.wasm") },
    .{ .name = "p18_subtype_global", .bytes = @embedFile("ref_validator_probes/p18_subtype_global.wasm") },
    .{ .name = "p19_subtype_call", .bytes = @embedFile("ref_validator_probes/p19_subtype_call.wasm") },
    .{ .name = "p20_refnull_local", .bytes = @embedFile("ref_validator_probes/p20_refnull_local.wasm") },
    .{ .name = "p21_upcast_eqref", .bytes = @embedFile("ref_validator_probes/p21_upcast_eqref.wasm") },
    .{ .name = "p22_return_refnull", .bytes = @embedFile("ref_validator_probes/p22_return_refnull.wasm") },
    .{ .name = "p23_global_to_local", .bytes = @embedFile("ref_validator_probes/p23_global_to_local.wasm") },
    .{ .name = "p26_call_arg_refnull", .bytes = @embedFile("ref_validator_probes/p26_call_arg_refnull.wasm") },
    .{ .name = "p27_try_catch_result", .bytes = @embedFile("ref_validator_probes/p27_try_catch_result.wasm") },
    .{ .name = "p28_select_concrete_null", .bytes = @embedFile("ref_validator_probes/p28_select_concrete_null.wasm") },
    .{ .name = "anchor_concrete", .bytes = @embedFile("ref_validator_probes/anchor_concrete.wasm") },
    .{ .name = "anchor_abstract", .bytes = @embedFile("ref_validator_probes/anchor_abstract.wasm") },
};

const INVALID = [_]Probe{
    .{ .name = "n1_null_into_nonnull", .bytes = @embedFile("ref_validator_probes/n1_null_into_nonnull.wasm") },
    .{ .name = "n2_unrelated_global", .bytes = @embedFile("ref_validator_probes/n2_unrelated_global.wasm") },
    .{ .name = "n3_field_wrong_struct", .bytes = @embedFile("ref_validator_probes/n3_field_wrong_struct.wasm") },
    .{ .name = "n4_bad_index", .bytes = @embedFile("ref_validator_probes/n4_bad_index.wasm") },
    .{ .name = "n5_call_wrong_type", .bytes = @embedFile("ref_validator_probes/n5_call_wrong_type.wasm") },
    .{ .name = "n6_structget_on_array", .bytes = @embedFile("ref_validator_probes/n6_structget_on_array.wasm") },
    .{ .name = "n7_supertype_into_subtype", .bytes = @embedFile("ref_validator_probes/n7_supertype_into_subtype.wasm") },
    .{ .name = "n8_uninit_local_get", .bytes = @embedFile("ref_validator_probes/n8_uninit_local_get.wasm") },
};

fn runValidProbe(allocator: std.mem.Allocator, probe: Probe) !void {
    var dec = zygos.Decoder.init(probe.bytes);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var val = zygos.Validator.init(allocator, &mod);
    try val.validate();

    var store = zygos.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    var inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();

    const res = try inst.invokeFunctionName(allocator, &store, "_start", &.{});
    allocator.free(res);
}

test "ref validator corpus - valid probes validate, instantiate and run" {
    const allocator = std.testing.allocator;
    for (VALID) |probe| {
        runValidProbe(allocator, probe) catch |err| {
            std.debug.print("valid probe {s} failed: {s}\n", .{ probe.name, @errorName(err) });
            return err;
        };
    }
}

test "ref validator corpus - negative probes are rejected at validation" {
    const allocator = std.testing.allocator;
    for (INVALID) |probe| {
        var dec = zygos.Decoder.init(probe.bytes);
        var mod = try dec.decode(allocator);
        defer mod.deinit();
        var val = zygos.Validator.init(allocator, &mod);
        if (val.validate()) {
            std.debug.print("negative probe {s} was accepted\n", .{probe.name});
            return error.TestUnexpectedResult;
        } else |_| {}
    }
}
