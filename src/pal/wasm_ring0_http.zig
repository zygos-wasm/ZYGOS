const std = @import("std");
const decoder = @import("wasm_ring0_decoder.zig");
const vm_mod = @import("wasm_ring0_vm.zig");

pub const WasmValue = decoder.WasmValue;
pub const WasmModule = decoder.WasmModule;
pub const WasmVm = vm_mod.WasmVm;

fn formatUnsignedDecimal(val: anytype, out: []u8) []const u8 {
    var v = val;
    var tmp: [32]u8 = undefined;
    var n: usize = 0;
    if (v == 0) {
        out[0] = '0';
        return out[0..1];
    }
    while (v > 0) : (v /= 10) {
        tmp[n] = '0' + @as(u8, @intCast(v % 10));
        n += 1;
    }
    for (0..n) |i| out[i] = tmp[n - 1 - i];
    return out[0..n];
}

/// Canonical Ring 0 HTTP Dispatcher driven by freestanding WebAssembly execution
pub fn dispatchWasmHttp(module_raw: []const u8, method: []const u8, path: []const u8, out_buf: []u8) usize {
    _ = method;
    var vm = WasmVm.init();
    const module = WasmModule.init(module_raw) catch return 0;
    vm.module = &module;

    const export_name = if (std.mem.startsWith(u8, path, "/calc")) "calc" else "run";
    const func_idx = module.findExport(export_name) catch (module.findExport("run") catch return 0);
    const code = module.getFunctionCode(func_idx) catch return 0;

    var param_val: i32 = if (std.mem.eql(u8, path, "/")) 0 else @intCast(@min(path.len, 1000));
    if (std.mem.indexOfScalar(u8, path, '=')) |eq_idx| {
        var parsed: i32 = 0;
        var has_digits = false;
        for (path[eq_idx + 1 ..]) |ch| {
            if (ch >= '0' and ch <= '9') {
                const mul_v = std.math.mul(i32, parsed, 10) catch std.math.maxInt(i32);
                parsed = std.math.add(i32, mul_v, @as(i32, ch - '0')) catch std.math.maxInt(i32);
                has_digits = true;
            } else break;
        }
        if (has_digits) param_val = parsed;
    }
    const result = vm.executeFunction(code, &.{.{ .i32 = param_val }}) catch WasmValue{ .i32 = -1 };
    const res_i32 = result.asI32() catch -1;

    var body_buf: [128]u8 = undefined;
    var num_buf: [32]u8 = undefined;
    const abs_val: u32 = if (res_i32 < 0) @bitCast(-%res_i32) else @bitCast(res_i32);
    const digits = formatUnsignedDecimal(abs_val, &num_buf);
    const body_prefix = "Hello from ZYGOS Ring 0 WASM! [result: ";
    const body_suffix = "]\r\n";
    const sign_len: usize = if (res_i32 < 0) 1 else 0;
    const body_len = body_prefix.len + sign_len + digits.len + body_suffix.len;
    if (body_buf.len < body_len) return 0;
    var bpos: usize = 0;
    @memcpy(body_buf[bpos..][0..body_prefix.len], body_prefix);
    bpos += body_prefix.len;
    if (res_i32 < 0) {
        body_buf[bpos] = '-';
        bpos += 1;
    }
    @memcpy(body_buf[bpos..][0..digits.len], digits);
    bpos += digits.len;
    @memcpy(body_buf[bpos..][0..body_suffix.len], body_suffix);
    const body = body_buf[0..body_len];

    var cl_buf: [32]u8 = undefined;
    const cl_str = formatUnsignedDecimal(body.len, &cl_buf);
    const http_status = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nServer: ZYGOS-Unikernel-WASM\r\nContent-Length: ";
    const http_sep = "\r\nConnection: close\r\n\r\n";
    const total_len = http_status.len + cl_str.len + http_sep.len + body.len;
    if (out_buf.len < total_len) return 0;

    var pos: usize = 0;
    @memcpy(out_buf[pos..][0..http_status.len], http_status);
    pos += http_status.len;
    @memcpy(out_buf[pos..][0..cl_str.len], cl_str);
    pos += cl_str.len;
    @memcpy(out_buf[pos..][0..http_sep.len], http_sep);
    pos += http_sep.len;
    @memcpy(out_buf[pos..][0..body.len], body);
    return pos + body.len;
}
