const std = @import("std");

/// One operation of a projected SSA sequence, in the vocabulary of the
/// Lean model the exporter writes (SSAOp in formal_lean4.zig). The
/// adapter's graph projection produces these values; the theorem
/// generator consumes them. Payloads mirror the model constructors:
/// load and store carry the memory offset, phi carries the predecessor
/// block list and branch carries the target block.
pub const SeqOp = union(enum) {
    add,
    sub,
    mul,
    div,
    load: u64,
    store: u64,
    phi: []const u32,
    branch: u32,

    /// Renders the operation name the way the exporter's block writer
    /// interpolates it after "SSAOp.": "add", "load 4", "phi [0, 1]",
    /// "branch 2". This is the single rendering of a projected
    /// operation; the exporter and the theorem generator both use it,
    /// so the two artifacts cannot drift apart.
    pub fn nameText(self: SeqOp, allocator: std.mem.Allocator) ![]const u8 {
        return switch (self) {
            .add => try allocator.dupe(u8, "add"),
            .sub => try allocator.dupe(u8, "sub"),
            .mul => try allocator.dupe(u8, "mul"),
            .div => try allocator.dupe(u8, "div"),
            .load => |offset| try std.fmt.allocPrint(allocator, "load {d}", .{offset}),
            .store => |offset| try std.fmt.allocPrint(allocator, "store {d}", .{offset}),
            .phi => |preds| try formatPhiName(allocator, preds),
            .branch => |target| try std.fmt.allocPrint(allocator, "branch {d}", .{target}),
        };
    }

    /// Renders the operation as a model value: "SSAOp.add",
    /// "SSAOp.load 4", "SSAOp.phi [0, 1]", "SSAOp.branch 2".
    pub fn leanText(self: SeqOp, allocator: std.mem.Allocator) ![]const u8 {
        const name = try self.nameText(allocator);
        defer allocator.free(name);
        return std.fmt.allocPrint(allocator, "SSAOp.{s}", .{name});
    }
};

fn formatPhiName(allocator: std.mem.Allocator, predecessors: []const u32) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    try text.appendSlice(allocator, "phi [");
    var num_buf: [24]u8 = undefined;
    for (predecessors, 0..) |pred, i| {
        if (i > 0) try text.appendSlice(allocator, ", ");
        try text.appendSlice(allocator, try std.fmt.bufPrint(&num_buf, "{d}", .{pred}));
    }
    try text.appendSlice(allocator, "]");
    return text.toOwnedSlice(allocator);
}

/// Frees the owned payloads inside a sequence (the phi predecessor
/// lists). The sequence slice itself stays with the caller.
pub fn freeSeqPayloads(allocator: std.mem.Allocator, seq: []const SeqOp) void {
    for (seq) |op| {
        switch (op) {
            .phi => |preds| if (preds.len > 0) allocator.free(preds),
            else => {},
        }
    }
}

/// Parses one operation name in the exact form the adapter emits. The
/// match is exact and total: a payload-free operation takes no payload,
/// a payload operation requires its payload in canonical form, and any
/// other name is refused with error.UnrecognizedOpName. Nothing is
/// approximated and nothing is dropped: an atomic read-modify-write is
/// not an add, and an IR opcode name is not a model name.
pub fn parseOpName(allocator: std.mem.Allocator, name: []const u8) !SeqOp {
    if (std.mem.eql(u8, name, "add")) return .add;
    if (std.mem.eql(u8, name, "sub")) return .sub;
    if (std.mem.eql(u8, name, "mul")) return .mul;
    if (std.mem.eql(u8, name, "div")) return .div;
    if (std.mem.startsWith(u8, name, "load ")) return .{ .load = try parseNat(u64, name["load ".len..]) };
    if (std.mem.startsWith(u8, name, "store ")) return .{ .store = try parseNat(u64, name["store ".len..]) };
    if (std.mem.startsWith(u8, name, "branch ")) return .{ .branch = try parseNat(u32, name["branch ".len..]) };
    if (std.mem.startsWith(u8, name, "phi ")) return .{ .phi = try parsePhiList(allocator, name["phi ".len..]) };
    return error.UnrecognizedOpName;
}

fn parseNat(comptime T: type, text: []const u8) !T {
    if (text.len == 0) return error.UnrecognizedOpName;
    for (text) |ch| {
        if (!std.ascii.isDigit(ch)) return error.UnrecognizedOpName;
    }
    return std.fmt.parseInt(T, text, 10) catch return error.UnrecognizedOpName;
}

fn parsePhiList(allocator: std.mem.Allocator, text: []const u8) ![]const u32 {
    if (text.len < 2 or text[0] != '[' or text[text.len - 1] != ']') return error.UnrecognizedOpName;
    const inner = text[1 .. text.len - 1];
    if (inner.len == 0) return &.{};
    var list: std.ArrayList(u32) = .empty;
    errdefer list.deinit(allocator);
    var parts = std.mem.splitSequence(u8, inner, ", ");
    while (parts.next()) |part| {
        try list.append(allocator, try parseNat(u32, part));
    }
    return list.toOwnedSlice(allocator);
}

/// Composes the Lean 4 preservation theorems for one projected sequence.
/// The declared compiled_ops list is the input sequence, element for
/// element and in order; the model is the exporter's full vocabulary,
/// so every projected operation can be declared. Memory and control
/// operations are accumulator-neutral in this model: they consume their
/// step argument and leave the accumulator unchanged on both machines,
/// which the generated file states in its own header.
pub fn generateFromSeq(allocator: std.mem.Allocator, safe_name: []const u8, ops: []const SeqOp) ![]const u8 {
    var seq_aw: std.Io.Writer.Allocating = .init(allocator);
    defer seq_aw.deinit();
    for (ops, 0..) |op, idx| {
        if (idx > 0) try seq_aw.writer.writeAll(", ");
        const text = try op.leanText(allocator);
        defer allocator.free(text);
        try seq_aw.writer.writeAll(text);
    }

    var params_aw: std.Io.Writer.Allocating = .init(allocator);
    defer params_aw.deinit();
    try params_aw.writer.writeAll("v0");
    var args_aw: std.Io.Writer.Allocating = .init(allocator);
    defer args_aw.deinit();
    for (0..ops.len) |idx| {
        const param_num = idx + 1;
        try params_aw.writer.print(" v{d}", .{param_num});
        if (idx > 0) try args_aw.writer.writeAll(", ");
        try args_aw.writer.print("v{d}", .{param_num});
    }
    try params_aw.writer.writeAll(" : Nat");

    return try std.fmt.allocPrint(allocator,
        \\-- Formal Proof of Wasm Semantic Preservation for Function: {s} (Real Instruction Sequence)
        \\-- The sequence below is the adapter's projection of one function's
        \\-- graph: every operation the projection emitted, in order, and
        \\-- nothing else. Memory and control operations are
        \\-- accumulator-neutral in this model: they consume their step
        \\-- argument and leave the accumulator unchanged on both machines.
        \\-- Arithmetic operations carry the value.
        \\set_option linter.unusedVariables false
        \\
        \\inductive SSAOp where
        \\  | add : SSAOp
        \\  | sub : SSAOp
        \\  | mul : SSAOp
        \\  | div : SSAOp
        \\  | load : Nat -> SSAOp
        \\  | store : Nat -> SSAOp
        \\  | phi : List Nat -> SSAOp
        \\  | branch : Nat -> SSAOp
        \\  deriving Repr, DecidableEq
        \\
        \\def step_interp (stack : List Nat) (op : SSAOp) : List Nat :=
        \\  match op, stack with
        \\  | SSAOp.add, a :: b :: rest => (b + a) :: rest
        \\  | SSAOp.sub, a :: b :: rest => (b - a) :: rest
        \\  | SSAOp.mul, a :: b :: rest => (b * a) :: rest
        \\  | SSAOp.div, a :: b :: rest => (b / (if a = 0 then 1 else a)) :: rest
        \\  | SSAOp.load _, a :: rest => rest
        \\  | SSAOp.store _, a :: rest => rest
        \\  | SSAOp.phi _, a :: rest => rest
        \\  | SSAOp.branch _, a :: rest => rest
        \\  | _, _ => stack
        \\
        \\def step_jit (reg1 reg2 : Nat) (op : SSAOp) : Nat :=
        \\  match op with
        \\  | SSAOp.add => reg1 + reg2
        \\  | SSAOp.sub => reg1 - reg2
        \\  | SSAOp.mul => reg1 * reg2
        \\  | SSAOp.div => reg1 / (if reg2 = 0 then 1 else reg2)
        \\  | SSAOp.load _ => reg1
        \\  | SSAOp.store _ => reg1
        \\  | SSAOp.phi _ => reg1
        \\  | SSAOp.branch _ => reg1
        \\
        \\def compiled_ops_{s} : List SSAOp := [{s}]
        \\
        \\def exec_interp_seq (stack : List Nat) (ops : List SSAOp) (args : List Nat) : List Nat :=
        \\  match ops, args with
        \\  | op :: rest_ops, arg :: rest_args =>
        \\    exec_interp_seq (step_interp (arg :: stack) op) rest_ops rest_args
        \\  | _, _ => stack
        \\
        \\def exec_jit_seq (acc : Nat) (ops : List SSAOp) (args : List Nat) : Nat :=
        \\  match ops, args with
        \\  | op :: rest_ops, arg :: rest_args =>
        \\    exec_jit_seq (step_jit acc arg op) rest_ops rest_args
        \\  | _, _ => acc
        \\
        \\theorem wasm_jit_semantic_preservation_{s} (op : SSAOp) (v1 v2 : Nat) :
        \\  step_interp [v2, v1] op = [step_jit v1 v2 op] := by
        \\  cases op <;> rfl
        \\
        \\theorem wasm_jit_seq_preservation_{s} ({s}) :
        \\  exec_interp_seq [v0] compiled_ops_{s} [{s}] = [exec_jit_seq v0 compiled_ops_{s} [{s}]] := by
        \\  rfl
        \\
    , .{
        safe_name,
        safe_name,
        seq_aw.written(),
        safe_name,
        safe_name,
        params_aw.written(),
        safe_name,
        args_aw.written(),
        safe_name,
        args_aw.written(),
    });
}

/// The name-fed entry point: every name is classified by parseOpName
/// under the exact contract, then the artifact is the one generateFromSeq
/// produces for the parsed sequence. An unrecognized name fails the
/// whole generation; no operation is dropped and none is invented.
pub fn generateFromNames(allocator: std.mem.Allocator, safe_name: []const u8, names: []const []const u8) ![]const u8 {
    var seq: std.ArrayList(SeqOp) = .empty;
    defer {
        freeSeqPayloads(allocator, seq.items);
        seq.deinit(allocator);
    }
    for (names) |name| {
        try seq.append(allocator, try parseOpName(allocator, name));
    }
    return generateFromSeq(allocator, safe_name, seq.items);
}
