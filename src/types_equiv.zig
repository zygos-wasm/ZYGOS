// Recursive-group type equivalence, evaluated iteratively.
//
// The check descends once per level of nested recursive-group
// references. A recursive evaluation spends several native frames
// per level (measured at roughly 4.7 KiB per level in Debug builds),
// so a depth budget of 1024 only fit host stacks of several MiB and
// a module validated on a small embedder thread could exhaust the
// stack before the budget refused it. This engine keeps one small
// frame per level in a fixed-size array instead: the stack cost of
// the full budget is the frame array plus the caller's own path,
// independent of the build profile's per-frame costs. Measured end
// to end through module validation, a chain at the ceiling
// validates and a far deeper chain is refused on a thread with a
// 512 KiB stack in Debug and ReleaseSafe builds alike, and the
// validator tests exercise the bound directly on a 1 MiB thread.

const types = @import("types.zig");
const CompositeType = types.CompositeType;
const RefMeta = types.RefMeta;
const ValType = types.ValType;

fn recGroupBounds(all_types: []const CompositeType, idx: u32) struct { start: usize, end: usize } {
    const rg = all_types[idx].rec_group_id;
    var start: usize = idx;
    while (start > 0 and all_types[start - 1].rec_group_id == rg) {
        start -= 1;
    }
    var end: usize = idx + 1;
    while (end < all_types.len and all_types[end].rec_group_id == rg) {
        end += 1;
    }
    return .{ .start = start, .end = end };
}

/// How a referenced type index pair compares against the recursive
/// groups currently being matched: resolved positionally inside the
/// groups, resolved as different, or needing a descent into the
/// referenced groups.
const PairStep = enum { equal, not_equal, descend };

fn classifyTypeIdxPair(
    idx_a: u32,
    start_a: usize,
    end_a: usize,
    idx_b: u32,
    start_b: usize,
    end_b: usize,
) PairStep {
    const a_in = idx_a >= start_a and idx_a < end_a;
    const b_in = idx_b >= start_b and idx_b < end_b;
    if (a_in != b_in) return .not_equal;
    if (a_in) return if ((idx_a - start_a) == (idx_b - start_b)) .equal else .not_equal;
    return .descend;
}

fn isTypeIdxEquivalentInGroups(
    types_a: []const CompositeType,
    idx_a: u32,
    start_a: usize,
    end_a: usize,
    types_b: []const CompositeType,
    idx_b: u32,
    start_b: usize,
    end_b: usize,
    remaining_depth: u32,
) bool {
    return switch (classifyTypeIdxPair(idx_a, start_a, end_a, idx_b, start_b, end_b)) {
        .equal => true,
        .not_equal => false,
        .descend => areRecTypesEquivalentBounded(types_a, idx_a, types_b, idx_b, remaining_depth),
    };
}

/// One value-type comparison step: either the pair is resolved, or
/// it is a concrete reference pair that needs a descent.
const ValStep = union(enum) {
    resolved: bool,
    descend: struct { idx_a: u32, idx_b: u32 },
};

fn stepValTypePair(
    vt_a: ValType,
    meta_a_raw: RefMeta,
    start_a: usize,
    end_a: usize,
    vt_b: ValType,
    meta_b_raw: RefMeta,
    start_b: usize,
    end_b: usize,
) ValStep {
    if (!vt_a.isRef() and !vt_b.isRef()) return .{ .resolved = vt_a == vt_b };
    if (vt_a.isRef() != vt_b.isRef()) return .{ .resolved = false };
    const ma = RefMeta.resolve(vt_a, meta_a_raw);
    const mb = RefMeta.resolve(vt_b, meta_b_raw);
    if (ma.nullable != mb.nullable or ma.kind != mb.kind) return .{ .resolved = false };
    if (ma.kind == .concrete) {
        return switch (classifyTypeIdxPair(ma.type_idx, start_a, end_a, mb.type_idx, start_b, end_b)) {
            .equal => .{ .resolved = true },
            .not_equal => .{ .resolved = false },
            .descend => .{ .descend = .{ .idx_a = ma.type_idx, .idx_b = mb.type_idx } },
        };
    }
    return .{ .resolved = true };
}

pub fn isValTypeEquivalentBounded(
    types_a: []const CompositeType,
    vt_a: ValType,
    meta_a_raw: RefMeta,
    start_a: usize,
    end_a: usize,
    types_b: []const CompositeType,
    vt_b: ValType,
    meta_b_raw: RefMeta,
    start_b: usize,
    end_b: usize,
    remaining_depth: u32,
) bool {
    return switch (stepValTypePair(vt_a, meta_a_raw, start_a, end_a, vt_b, meta_b_raw, start_b, end_b)) {
        .resolved => |r| r,
        .descend => |d| areRecTypesEquivalentBounded(types_a, d.idx_a, types_b, d.idx_b, remaining_depth),
    };
}

/// One level of the iterative equivalence check: the pair of
/// recursive groups being compared, the depth budget the level was
/// entered with, and where its member-by-member comparison stopped.
const EquivFrame = struct {
    idx_a: u32,
    idx_b: u32,
    depth: u32,
    start_a: usize = 0,
    end_a: usize = 0,
    start_b: usize = 0,
    end_b: usize = 0,
    member: usize = 0,
    pos: usize = 0,
    phase: Phase = .enter,

    const Phase = enum { enter, member_enter, supertypes, func_leaves, fields, elem };
};

pub fn areRecTypesEquivalentBounded(
    types_a: []const CompositeType,
    idx_a: u32,
    types_b: []const CompositeType,
    idx_b: u32,
    remaining_depth: u32,
) bool {
    // A request above the ceiling is clamped to it: the ceiling is
    // the documented budget, and the frame array is sized by it.
    // The array holds one frame per budget unit plus the final
    // zero-depth frame that refuses the descent past the budget.
    var frames: [types.max_equivalence_depth + 1]EquivFrame = undefined;
    var sp: usize = 0;
    frames[sp] = .{ .idx_a = idx_a, .idx_b = idx_b, .depth = @min(remaining_depth, types.max_equivalence_depth) };
    sp += 1;
    while (sp > 0) {
        const f = &frames[sp - 1];
        switch (f.phase) {
            .enter => {
                if (f.depth == 0) return false;
                if (f.idx_a >= types_a.len or f.idx_b >= types_b.len) return false;
                const b_a = recGroupBounds(types_a, f.idx_a);
                const b_b = recGroupBounds(types_b, f.idx_b);
                if (b_a.end - b_a.start != b_b.end - b_b.start) return false;
                if ((f.idx_a - b_a.start) != (f.idx_b - b_b.start)) return false;
                f.start_a = b_a.start;
                f.end_a = b_a.end;
                f.start_b = b_b.start;
                f.end_b = b_b.end;
                f.phase = .member_enter;
            },
            .member_enter => {
                if (f.member >= f.end_a - f.start_a) {
                    // Every member matched: this pair is equivalent.
                    sp -= 1;
                    continue;
                }
                const ta = &types_a[f.start_a + f.member];
                const tb = &types_b[f.start_b + f.member];
                if (ta.is_final != tb.is_final) return false;
                if (ta.super_types.len != tb.super_types.len) return false;
                f.pos = 0;
                f.phase = .supertypes;
            },
            .supertypes => {
                const ta = &types_a[f.start_a + f.member];
                const tb = &types_b[f.start_b + f.member];
                if (f.pos < ta.super_types.len) {
                    const sa = ta.super_types[f.pos];
                    const sb = tb.super_types[f.pos];
                    f.pos += 1;
                    switch (classifyTypeIdxPair(sa, f.start_a, f.end_a, sb, f.start_b, f.end_b)) {
                        .equal => {},
                        .not_equal => return false,
                        .descend => {
                            frames[sp] = .{ .idx_a = sa, .idx_b = sb, .depth = f.depth - 1 };
                            sp += 1;
                        },
                    }
                    continue;
                }
                // Supertypes matched: structural body checks first,
                // then the body phase that walks the leaf references.
                switch (ta.def) {
                    .func => |fa| {
                        if (tb.def != .func) return false;
                        const fb = tb.def.func;
                        if (fa.params.len != fb.params.len or fa.results.len != fb.results.len) return false;
                        f.pos = 0;
                        f.phase = .func_leaves;
                    },
                    .struct_type => |sa| {
                        if (tb.def != .struct_type) return false;
                        if (sa.fields.len != tb.def.struct_type.fields.len) return false;
                        f.pos = 0;
                        f.phase = .fields;
                    },
                    .array => |aa| {
                        if (tb.def != .array) return false;
                        const ab = tb.def.array;
                        if (aa.element.mutable != ab.element.mutable) return false;
                        switch (aa.element.storage) {
                            .i8 => if (ab.element.storage != .i8) return false,
                            .i16 => if (ab.element.storage != .i16) return false,
                            .val => {
                                if (ab.element.storage != .val) return false;
                                f.phase = .elem;
                                continue;
                            },
                        }
                        // Packed element resolved locally: member done.
                        f.member += 1;
                        f.phase = .member_enter;
                    },
                }
            },
            .func_leaves => {
                const fa = types_a[f.start_a + f.member].def.func;
                const fb = types_b[f.start_b + f.member].def.func;
                if (f.pos >= fa.params.len + fa.results.len) {
                    f.member += 1;
                    f.phase = .member_enter;
                    continue;
                }
                const i = f.pos;
                f.pos += 1;
                const step = if (i < fa.params.len)
                    stepValTypePair(fa.params[i], fa.paramMetaAt(i), f.start_a, f.end_a, fb.params[i], fb.paramMetaAt(i), f.start_b, f.end_b)
                else
                    stepValTypePair(fa.results[i - fa.params.len], fa.resultMetaAt(i - fa.params.len), f.start_a, f.end_a, fb.results[i - fa.params.len], fb.resultMetaAt(i - fa.params.len), f.start_b, f.end_b);
                switch (step) {
                    .resolved => |r| if (!r) return false,
                    .descend => |d| {
                        frames[sp] = .{ .idx_a = d.idx_a, .idx_b = d.idx_b, .depth = f.depth - 1 };
                        sp += 1;
                    },
                }
            },
            .fields => {
                const sa = types_a[f.start_a + f.member].def.struct_type;
                const sb = types_b[f.start_b + f.member].def.struct_type;
                if (f.pos >= sa.fields.len) {
                    f.member += 1;
                    f.phase = .member_enter;
                    continue;
                }
                const i = f.pos;
                f.pos += 1;
                const fa = sa.fields[i];
                const fb = sb.fields[i];
                if (fa.mutable != fb.mutable) return false;
                switch (fa.storage) {
                    .i8 => if (fb.storage != .i8) return false,
                    .i16 => if (fb.storage != .i16) return false,
                    .val => |va| {
                        if (fb.storage != .val) return false;
                        switch (stepValTypePair(va, fa.ref_meta, f.start_a, f.end_a, fb.storage.val, fb.ref_meta, f.start_b, f.end_b)) {
                            .resolved => |r| if (!r) return false,
                            .descend => |d| {
                                frames[sp] = .{ .idx_a = d.idx_a, .idx_b = d.idx_b, .depth = f.depth - 1 };
                                sp += 1;
                            },
                        }
                    },
                }
            },
            .elem => {
                const aa = types_a[f.start_a + f.member].def.array;
                const ab = types_b[f.start_b + f.member].def.array;
                const step = stepValTypePair(aa.element.storage.val, aa.element.ref_meta, f.start_a, f.end_a, ab.element.storage.val, ab.element.ref_meta, f.start_b, f.end_b);
                f.member += 1;
                f.phase = .member_enter;
                switch (step) {
                    .resolved => |r| if (!r) return false,
                    .descend => |d| {
                        frames[sp] = .{ .idx_a = d.idx_a, .idx_b = d.idx_b, .depth = f.depth - 1 };
                        sp += 1;
                    },
                }
            },
        }
    }
    return true;
}
