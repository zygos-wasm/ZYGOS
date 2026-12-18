//! gdb/target_description.zig - The target description the server
//! serves over qXfer:features:read (advertised in qSupported on
//! x86_64). The text is the canonical x86-64 description, the same
//! one the end-to-end layer keeps at tools/gdb-e2e/target.xml; the
//! register handlers answer 'g' and 'G' in exactly this layout, so a
//! client that fetches the description and a client that brings the
//! file agree with the server about every field. The text contains
//! no '$', '#' or '}' bytes, so chunks go on the wire verbatim, with
//! no RSP escaping.

const builtin = @import("builtin");

/// The description is served only where the register handlers use
/// the canonical layout it describes.
pub const served = builtin.cpu.arch == .x86_64;

pub const xml =
    \\<?xml version="1.0"?>
    \\<!DOCTYPE target SYSTEM "gdb-target.dtd">
    \\<!--
    \\  Target description for the gdb end-to-end session
    \\  (tools/gdb-e2e/run.sh) and for the server's own
    \\  qXfer:features:read answer (src/gdb/target_description.zig
    \\  carries the same text). It is the canonical i386:x86-64
    \\  description: gdb validates a register-bearing description for
    \\  this architecture against its own register order and feature
    \\  set, and rejects any other layout (measured against gdb 15:
    \\  reordered, reduced and custom-feature variants are all refused
    \\  at load). The server answers 'g' in this order, so every
    \\  register it carries reads under its true name; registers it
    \\  does not carry (segments, x87, SSE) are reported unavailable
    \\  in the reply instead of being read as another register's
    \\  value.
    \\-->
    \\<target>
    \\  <architecture>i386:x86-64</architecture>
    \\  <osabi>GNU/Linux</osabi>
    \\  <feature name="org.gnu.gdb.i386.core">
    \\    <flags id="i386_eflags" size="4">
    \\      <field name="CF" start="0" end="0" type="bool"/>
    \\      <field name="" start="1" end="1" type="bool"/>
    \\      <field name="PF" start="2" end="2" type="bool"/>
    \\      <field name="AF" start="4" end="4" type="bool"/>
    \\      <field name="ZF" start="6" end="6" type="bool"/>
    \\      <field name="SF" start="7" end="7" type="bool"/>
    \\      <field name="TF" start="8" end="8" type="bool"/>
    \\      <field name="IF" start="9" end="9" type="bool"/>
    \\      <field name="DF" start="10" end="10" type="bool"/>
    \\      <field name="OF" start="11" end="11" type="bool"/>
    \\      <field name="NT" start="14" end="14" type="bool"/>
    \\      <field name="RF" start="16" end="16" type="bool"/>
    \\      <field name="VM" start="17" end="17" type="bool"/>
    \\      <field name="AC" start="18" end="18" type="bool"/>
    \\      <field name="VIF" start="19" end="19" type="bool"/>
    \\      <field name="VIP" start="20" end="20" type="bool"/>
    \\      <field name="ID" start="21" end="21" type="bool"/>
    \\    </flags>
    \\    <reg name="rax" bitsize="64" type="int64"/>
    \\    <reg name="rbx" bitsize="64" type="int64"/>
    \\    <reg name="rcx" bitsize="64" type="int64"/>
    \\    <reg name="rdx" bitsize="64" type="int64"/>
    \\    <reg name="rsi" bitsize="64" type="int64"/>
    \\    <reg name="rdi" bitsize="64" type="int64"/>
    \\    <reg name="rbp" bitsize="64" type="data_ptr"/>
    \\    <reg name="rsp" bitsize="64" type="data_ptr"/>
    \\    <reg name="r8" bitsize="64" type="int64"/>
    \\    <reg name="r9" bitsize="64" type="int64"/>
    \\    <reg name="r10" bitsize="64" type="int64"/>
    \\    <reg name="r11" bitsize="64" type="int64"/>
    \\    <reg name="r12" bitsize="64" type="int64"/>
    \\    <reg name="r13" bitsize="64" type="int64"/>
    \\    <reg name="r14" bitsize="64" type="int64"/>
    \\    <reg name="r15" bitsize="64" type="int64"/>
    \\    <reg name="rip" bitsize="64" type="code_ptr"/>
    \\    <reg name="eflags" bitsize="32" type="i386_eflags"/>
    \\    <reg name="cs" bitsize="32" type="int32"/>
    \\    <reg name="ss" bitsize="32" type="int32"/>
    \\    <reg name="ds" bitsize="32" type="int32"/>
    \\    <reg name="es" bitsize="32" type="int32"/>
    \\    <reg name="fs" bitsize="32" type="int32"/>
    \\    <reg name="gs" bitsize="32" type="int32"/>
    \\    <reg name="st0" bitsize="80" type="i387_ext"/>
    \\    <reg name="st1" bitsize="80" type="i387_ext"/>
    \\    <reg name="st2" bitsize="80" type="i387_ext"/>
    \\    <reg name="st3" bitsize="80" type="i387_ext"/>
    \\    <reg name="st4" bitsize="80" type="i387_ext"/>
    \\    <reg name="st5" bitsize="80" type="i387_ext"/>
    \\    <reg name="st6" bitsize="80" type="i387_ext"/>
    \\    <reg name="st7" bitsize="80" type="i387_ext"/>
    \\    <reg name="fctrl" bitsize="32" type="int"/>
    \\    <reg name="fstat" bitsize="32" type="int"/>
    \\    <reg name="ftag" bitsize="32" type="int"/>
    \\    <reg name="fiseg" bitsize="32" type="int"/>
    \\    <reg name="fioff" bitsize="32" type="int"/>
    \\    <reg name="foseg" bitsize="32" type="int"/>
    \\    <reg name="fooff" bitsize="32" type="int"/>
    \\    <reg name="fop" bitsize="32" type="int"/>
    \\  </feature>
    \\  <feature name="org.gnu.gdb.i386.sse">
    \\    <vector id="v8bf16" type="bfloat16" count="8"/>
    \\    <vector id="v8h" type="ieee_half" count="8"/>
    \\    <vector id="v4f" type="ieee_single" count="4"/>
    \\    <vector id="v2d" type="ieee_double" count="2"/>
    \\    <vector id="v16i8" type="int8" count="16"/>
    \\    <vector id="v8i16" type="int16" count="8"/>
    \\    <vector id="v4i32" type="int32" count="4"/>
    \\    <vector id="v2i64" type="int64" count="2"/>
    \\    <union id="vec128">
    \\      <field name="v8_bfloat16" type="v8bf16"/>
    \\      <field name="v8_half" type="v8h"/>
    \\      <field name="v4_float" type="v4f"/>
    \\      <field name="v2_double" type="v2d"/>
    \\      <field name="v16_int8" type="v16i8"/>
    \\      <field name="v8_int16" type="v8i16"/>
    \\      <field name="v4_int32" type="v4i32"/>
    \\      <field name="v2_int64" type="v2i64"/>
    \\      <field name="uint128" type="uint128"/>
    \\    </union>
    \\    <flags id="i386_mxcsr" size="4">
    \\      <field name="IE" start="0" end="0" type="bool"/>
    \\      <field name="DE" start="1" end="1" type="bool"/>
    \\      <field name="ZE" start="2" end="2" type="bool"/>
    \\      <field name="OE" start="3" end="3" type="bool"/>
    \\      <field name="UE" start="4" end="4" type="bool"/>
    \\      <field name="PE" start="5" end="5" type="bool"/>
    \\      <field name="DAZ" start="6" end="6" type="bool"/>
    \\      <field name="IM" start="7" end="7" type="bool"/>
    \\      <field name="DM" start="8" end="8" type="bool"/>
    \\      <field name="ZM" start="9" end="9" type="bool"/>
    \\      <field name="OM" start="10" end="10" type="bool"/>
    \\      <field name="UM" start="11" end="11" type="bool"/>
    \\      <field name="PM" start="12" end="12" type="bool"/>
    \\      <field name="FZ" start="15" end="15" type="bool"/>
    \\    </flags>
    \\    <reg name="xmm0" bitsize="128" type="vec128"/>
    \\    <reg name="xmm1" bitsize="128" type="vec128"/>
    \\    <reg name="xmm2" bitsize="128" type="vec128"/>
    \\    <reg name="xmm3" bitsize="128" type="vec128"/>
    \\    <reg name="xmm4" bitsize="128" type="vec128"/>
    \\    <reg name="xmm5" bitsize="128" type="vec128"/>
    \\    <reg name="xmm6" bitsize="128" type="vec128"/>
    \\    <reg name="xmm7" bitsize="128" type="vec128"/>
    \\    <reg name="xmm8" bitsize="128" type="vec128"/>
    \\    <reg name="xmm9" bitsize="128" type="vec128"/>
    \\    <reg name="xmm10" bitsize="128" type="vec128"/>
    \\    <reg name="xmm11" bitsize="128" type="vec128"/>
    \\    <reg name="xmm12" bitsize="128" type="vec128"/>
    \\    <reg name="xmm13" bitsize="128" type="vec128"/>
    \\    <reg name="xmm14" bitsize="128" type="vec128"/>
    \\    <reg name="xmm15" bitsize="128" type="vec128"/>
    \\    <reg name="mxcsr" bitsize="32" type="i386_mxcsr"/>
    \\  </feature>
    \\  <feature name="org.gnu.gdb.i386.linux">
    \\    <reg name="orig_rax" bitsize="64" type="int"/>
    \\  </feature>
    \\  <feature name="org.gnu.gdb.i386.segments">
    \\    <reg name="fs_base" bitsize="64" type="int"/>
    \\    <reg name="gs_base" bitsize="64" type="int"/>
    \\  </feature>
    \\</target>
;

pub const Chunk = struct { last: bool, data: []const u8 };

/// The chunk of the description starting at offset, at most length
/// bytes; last is set when the chunk reaches the end of the text
/// (including an offset at or past it, which yields an empty final
/// chunk). qXfer replies prefix the chunk with 'm' while more
/// follow and 'l' on the last one.
pub fn chunk(offset: usize, length: usize) Chunk {
    if (offset >= xml.len) return .{ .last = true, .data = xml[0..0] };
    const n = @min(length, xml.len - offset);
    return .{ .last = offset + n == xml.len, .data = xml[offset..][0..n] };
}

test "target description chunking" {
    const std = @import("std");
    const whole = chunk(0, xml.len + 10);
    try std.testing.expect(whole.last);
    try std.testing.expectEqual(xml.len, whole.data.len);
    const head = chunk(0, 16);
    try std.testing.expect(!head.last);
    try std.testing.expectEqual(@as(usize, 16), head.data.len);
    const tail = chunk(xml.len - 4, 16);
    try std.testing.expect(tail.last);
    try std.testing.expectEqual(@as(usize, 4), tail.data.len);
    const past = chunk(xml.len + 5, 16);
    try std.testing.expect(past.last);
    try std.testing.expectEqual(@as(usize, 0), past.data.len);
}
