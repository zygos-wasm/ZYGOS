const std = @import("std");
const builtin = @import("builtin");
const BlockingMutex = @import("../module.zig").BlockingMutex;

const ORT_CALLCONV: std.builtin.CallingConvention = if (builtin.os.tag == .windows) .winapi else .c;
const OV_CALLCONV: std.builtin.CallingConvention = .c;

fn openDynLib(comptime names: []const [*:0]const u8) ?struct { lib: ?std.DynLib, win_h: ?*anyopaque } {
    if (comptime builtin.os.tag == .windows) {
        const k32 = struct {
            pub extern "kernel32" fn LoadLibraryA(lpLibFileName: [*:0]const u8) callconv(.winapi) ?*anyopaque;
        };
        inline for (names) |n| {
            if (k32.LoadLibraryA(n)) |h| return .{ .lib = null, .win_h = h };
        }
        return null;
    } else if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
        inline for (names) |n| {
            if (std.DynLib.open(std.mem.span(n))) |l| {
                return .{ .lib = l, .win_h = null };
            } else |_| {}
        }
        return null;
    }
    return null;
}

fn closeDyn(lib: *?std.DynLib, win_h: ?*anyopaque) void {
    if (comptime builtin.os.tag == .windows) {
        if (win_h) |h| {
            const k32 = struct {
                pub extern "kernel32" fn FreeLibrary(hLibModule: *anyopaque) callconv(.winapi) i32;
            };
            _ = k32.FreeLibrary(h);
        }
    } else if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
        if (lib.*) |*l| {
            l.close();
            lib.* = null;
        }
    }
}

fn lookupFn(comptime T: type, lib: *?std.DynLib, win_h: ?*anyopaque, sym: [*:0]const u8) ?T {
    if (comptime builtin.os.tag == .windows) {
        const k32 = struct {
            pub extern "kernel32" fn GetProcAddress(hModule: *anyopaque, lpProcName: [*:0]const u8) callconv(.winapi) ?*const anyopaque;
        };
        const h = win_h orelse return null;
        const p = k32.GetProcAddress(h, sym) orelse return null;
        return @ptrCast(p);
    } else if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
        if (lib.*) |*l| return l.lookup(T, std.mem.span(sym));
    }
    return null;
}

/// Attempts real in-memory inference via ONNX Runtime C API (`OrtGetApiBase` -> `CreateSessionFromArray` -> `Run`).
pub fn tryOnnxRuntimeRun(
    allocator: std.mem.Allocator,
    model_bytes: []const u8,
    dimensions: []const u32,
    in_floats: []const f32,
    out_floats: []f32,
) bool {
    if (model_bytes.len < 8 or in_floats.len == 0 or out_floats.len == 0) return false;

    const loaded = openDynLib(switch (builtin.os.tag) {
        .windows => &.{"onnxruntime.dll"},
        .linux => &.{ "libonnxruntime.so.1", "libonnxruntime.so" },
        .macos => &.{"libonnxruntime.dylib"},
        else => return false,
    }) orelse return false;
    var lib = loaded.lib;
    defer closeDyn(&lib, loaded.win_h);

    const OrtApiBase = extern struct {
        GetApi: *const fn (u32) callconv(ORT_CALLCONV) ?[*]const ?*const anyopaque,
        GetVersionString: *const fn () callconv(ORT_CALLCONV) [*:0]const u8,
    };
    const OrtGetApiBaseFn = *const fn () callconv(ORT_CALLCONV) ?*const OrtApiBase;
    const get_api_base = lookupFn(OrtGetApiBaseFn, &lib, loaded.win_h, "OrtGetApiBase") orelse return false;
    const base = get_api_base() orelse return false;
    const api = base.GetApi(14) orelse return false;

    const CreateEnvFn = *const fn (i32, [*:0]const u8, *?*anyopaque) callconv(ORT_CALLCONV) ?*anyopaque;
    const CreateSessArrayFn = *const fn (?*anyopaque, *const anyopaque, usize, ?*anyopaque, *?*anyopaque) callconv(ORT_CALLCONV) ?*anyopaque;
    const RunFn = *const fn (?*anyopaque, ?*const anyopaque, [*]const [*:0]const u8, [*]const ?*anyopaque, usize, [*]const [*:0]const u8, usize, [*]?*anyopaque) callconv(ORT_CALLCONV) ?*anyopaque;
    const CreateOptsFn = *const fn (*?*anyopaque) callconv(ORT_CALLCONV) ?*anyopaque;
    const GetInNameFn = *const fn (?*anyopaque, usize, ?*anyopaque, *[*:0]u8) callconv(ORT_CALLCONV) ?*anyopaque;
    const GetOutNameFn = *const fn (?*anyopaque, usize, ?*anyopaque, *[*:0]u8) callconv(ORT_CALLCONV) ?*anyopaque;
    const CreateTensorFn = *const fn (?*const anyopaque, *anyopaque, usize, [*]const i64, usize, i32, *?*anyopaque) callconv(ORT_CALLCONV) ?*anyopaque;
    const GetMutDataFn = *const fn (?*anyopaque, *?*anyopaque) callconv(ORT_CALLCONV) ?*anyopaque;
    const CreateCpuMemFn = *const fn (i32, i32, *?*anyopaque) callconv(ORT_CALLCONV) ?*anyopaque;
    const AllocFreeFn = *const fn (?*anyopaque, ?*anyopaque) callconv(ORT_CALLCONV) ?*anyopaque;
    const GetDefAllocFn = *const fn (*?*anyopaque) callconv(ORT_CALLCONV) ?*anyopaque;
    const ReleasePtrFn = *const fn (?*anyopaque) callconv(ORT_CALLCONV) void;

    const createEnv: CreateEnvFn = @ptrCast(@alignCast(api[3] orelse return false));
    const createSessFromArray: CreateSessArrayFn = @ptrCast(@alignCast(api[8] orelse return false));
    const runFn: RunFn = @ptrCast(@alignCast(api[9] orelse return false));
    const createSessOpts: CreateOptsFn = @ptrCast(@alignCast(api[10] orelse return false));
    const getInName: GetInNameFn = @ptrCast(@alignCast(api[36] orelse return false));
    const getOutName: GetOutNameFn = @ptrCast(@alignCast(api[37] orelse return false));
    const createTensor: CreateTensorFn = @ptrCast(@alignCast(api[49] orelse return false));
    const getMutData: GetMutDataFn = @ptrCast(@alignCast(api[51] orelse return false));
    const createCpuMem: CreateCpuMemFn = @ptrCast(@alignCast(api[69] orelse return false));
    const allocFree: AllocFreeFn = @ptrCast(@alignCast(api[76] orelse return false));
    const getDefAlloc: GetDefAllocFn = @ptrCast(@alignCast(api[78] orelse return false));
    const releaseEnv: ReleasePtrFn = @ptrCast(@alignCast(api[92] orelse return false));
    const releaseStatus: ReleasePtrFn = @ptrCast(@alignCast(api[93] orelse return false));
    const releaseMemInfo: ReleasePtrFn = @ptrCast(@alignCast(api[94] orelse return false));
    const releaseSession: ReleasePtrFn = @ptrCast(@alignCast(api[95] orelse return false));
    const releaseValue: ReleasePtrFn = @ptrCast(@alignCast(api[96] orelse return false));
    const releaseOpts: ReleasePtrFn = @ptrCast(@alignCast(api[100] orelse return false));

    var env: ?*anyopaque = null;
    if (createEnv(3, "zygos-nn", &env)) |st| {
        releaseStatus(st);
        return false;
    }
    defer if (env) |e| releaseEnv(e);

    var opts: ?*anyopaque = null;
    if (createSessOpts(&opts)) |st| {
        releaseStatus(st);
        return false;
    }
    defer if (opts) |o| releaseOpts(o);

    var sess: ?*anyopaque = null;
    if (createSessFromArray(env, model_bytes.ptr, model_bytes.len, opts, &sess)) |st| {
        releaseStatus(st);
        return false;
    }
    defer if (sess) |s| releaseSession(s);

    var ort_alloc: ?*anyopaque = null;
    if (getDefAlloc(&ort_alloc)) |st| {
        releaseStatus(st);
        return false;
    }
    var in_name: [*:0]u8 = undefined;
    if (getInName(sess, 0, ort_alloc, &in_name)) |st| {
        releaseStatus(st);
        return false;
    }
    defer _ = allocFree(ort_alloc, in_name);

    var out_name: [*:0]u8 = undefined;
    if (getOutName(sess, 0, ort_alloc, &out_name)) |st| {
        releaseStatus(st);
        return false;
    }
    defer _ = allocFree(ort_alloc, out_name);

    var mem_info: ?*anyopaque = null;
    if (createCpuMem(1, 0, &mem_info)) |st| {
        releaseStatus(st);
        return false;
    }
    defer if (mem_info) |m| releaseMemInfo(m);

    var shape_buf = allocator.alloc(i64, if (dimensions.len > 0) dimensions.len else 1) catch return false;
    defer allocator.free(shape_buf);
    if (dimensions.len > 0) {
        for (dimensions, 0..) |d, idx| shape_buf[idx] = @intCast(d);
    } else {
        shape_buf[0] = @intCast(in_floats.len);
    }

    const in_copy = allocator.dupe(f32, in_floats) catch return false;
    defer allocator.free(in_copy);

    var in_val: ?*anyopaque = null;
    if (createTensor(mem_info, in_copy.ptr, in_copy.len * @sizeOf(f32), shape_buf.ptr, shape_buf.len, 1, &in_val)) |st| {
        releaseStatus(st);
        return false;
    }
    defer if (in_val) |v| releaseValue(v);

    const in_names = [_][*:0]const u8{in_name};
    const out_names = [_][*:0]const u8{out_name};
    const in_vals = [_]?*anyopaque{in_val};
    var out_vals = [_]?*anyopaque{null};

    if (runFn(sess, null, &in_names, &in_vals, 1, &out_names, 1, &out_vals)) |st| {
        releaseStatus(st);
        return false;
    }
    defer if (out_vals[0]) |v| releaseValue(v);

    var raw_out: ?*anyopaque = null;
    if (getMutData(out_vals[0], &raw_out)) |st| {
        releaseStatus(st);
        return false;
    }
    const out_ptr: [*]const f32 = @ptrCast(@alignCast(raw_out orelse return false));
    @memcpy(out_floats, out_ptr[0..out_floats.len]);
    return true;
}

/// Attempts real in-memory inference via OpenVINO C API 2.0 (`ov_core_create` -> `ov_infer_request_infer`).
pub fn tryOpenVinoRun(
    allocator: std.mem.Allocator,
    model_bytes: []const u8,
    dimensions: []const u32,
    in_floats: []const f32,
    out_floats: []f32,
    prefer_gpu: bool,
) bool {
    if (model_bytes.len < 8 or in_floats.len == 0 or out_floats.len == 0) return false;

    const loaded = openDynLib(switch (builtin.os.tag) {
        .windows => &.{"openvino_c.dll"},
        .linux => &.{ "libopenvino_c.so", "libopenvino.so" },
        .macos => &.{"libopenvino_c.dylib"},
        else => return false,
    }) orelse return false;
    var lib = loaded.lib;
    defer closeDyn(&lib, loaded.win_h);

    const OvShape = extern struct { rank: i64, dims: [*]i64 };
    const OvCoreCreateFn = *const fn (*?*anyopaque) callconv(OV_CALLCONV) i32;
    const OvCoreFreeFn = *const fn (?*anyopaque) callconv(OV_CALLCONV) void;
    const OvReadMemFn = *const fn (?*anyopaque, [*]const u8, usize, ?*anyopaque, *?*anyopaque) callconv(OV_CALLCONV) i32;
    const OvModelFreeFn = *const fn (?*anyopaque) callconv(OV_CALLCONV) void;
    const OvCompilePropsFn = *const fn (?*anyopaque, ?*anyopaque, [*:0]const u8, usize, ?*const anyopaque, *?*anyopaque) callconv(OV_CALLCONV) i32;
    const OvCompiledFreeFn = *const fn (?*anyopaque) callconv(OV_CALLCONV) void;
    const OvCreateReqFn = *const fn (?*anyopaque, *?*anyopaque) callconv(OV_CALLCONV) i32;
    const OvReqFreeFn = *const fn (?*anyopaque) callconv(OV_CALLCONV) void;
    const OvTensorHostFn = *const fn (u32, OvShape, *anyopaque, *?*anyopaque) callconv(OV_CALLCONV) i32;
    const OvTensorFreeFn = *const fn (?*anyopaque) callconv(OV_CALLCONV) void;
    const OvSetInIdxFn = *const fn (?*anyopaque, usize, ?*anyopaque) callconv(OV_CALLCONV) i32;
    const OvInferFn = *const fn (?*anyopaque) callconv(OV_CALLCONV) i32;
    const OvGetOutIdxFn = *const fn (?*anyopaque, usize, *?*anyopaque) callconv(OV_CALLCONV) i32;
    const OvTensorDataFn = *const fn (?*anyopaque, *?*anyopaque) callconv(OV_CALLCONV) i32;
    const OvTensorSizeFn = *const fn (?*anyopaque, *usize) callconv(OV_CALLCONV) i32;

    const coreCreate = lookupFn(OvCoreCreateFn, &lib, loaded.win_h, "ov_core_create") orelse return false;
    const coreFree = lookupFn(OvCoreFreeFn, &lib, loaded.win_h, "ov_core_free") orelse return false;
    const readMem = lookupFn(OvReadMemFn, &lib, loaded.win_h, "ov_core_read_model_from_memory_buffer") orelse return false;
    const modelFree = lookupFn(OvModelFreeFn, &lib, loaded.win_h, "ov_model_free") orelse return false;
    const compileProps = lookupFn(OvCompilePropsFn, &lib, loaded.win_h, "ov_core_compile_model_props") orelse return false;
    const compiledFree = lookupFn(OvCompiledFreeFn, &lib, loaded.win_h, "ov_compiled_model_free") orelse return false;
    const createReq = lookupFn(OvCreateReqFn, &lib, loaded.win_h, "ov_compiled_model_create_infer_request") orelse return false;
    const reqFree = lookupFn(OvReqFreeFn, &lib, loaded.win_h, "ov_infer_request_free") orelse return false;
    const tensorHost = lookupFn(OvTensorHostFn, &lib, loaded.win_h, "ov_tensor_create_from_host_ptr") orelse return false;
    const tensorFree = lookupFn(OvTensorFreeFn, &lib, loaded.win_h, "ov_tensor_free") orelse return false;
    const setIn = lookupFn(OvSetInIdxFn, &lib, loaded.win_h, "ov_infer_request_set_input_tensor_by_index") orelse return false;
    const infer = lookupFn(OvInferFn, &lib, loaded.win_h, "ov_infer_request_infer") orelse return false;
    const getOut = lookupFn(OvGetOutIdxFn, &lib, loaded.win_h, "ov_infer_request_get_output_tensor_by_index") orelse return false;
    const tensorData = lookupFn(OvTensorDataFn, &lib, loaded.win_h, "ov_tensor_data") orelse return false;
    const tensorSize = lookupFn(OvTensorSizeFn, &lib, loaded.win_h, "ov_tensor_get_size") orelse return false;

    var core: ?*anyopaque = null;
    if (coreCreate(&core) != 0) return false;
    defer if (core) |c| coreFree(c);

    var model: ?*anyopaque = null;
    if (readMem(core, model_bytes.ptr, model_bytes.len, null, &model) != 0) return false;
    defer if (model) |m| modelFree(m);

    var compiled: ?*anyopaque = null;
    const dev: [*:0]const u8 = if (prefer_gpu) "GPU" else "CPU";
    if (compileProps(core, model, dev, 0, null, &compiled) != 0) {
        if (!prefer_gpu or compileProps(core, model, "CPU", 0, null, &compiled) != 0) return false;
    }
    defer if (compiled) |cm| compiledFree(cm);

    var req: ?*anyopaque = null;
    if (createReq(compiled, &req) != 0) return false;
    defer if (req) |r| reqFree(r);

    var shape_buf = allocator.alloc(i64, if (dimensions.len > 0) dimensions.len else 1) catch return false;
    defer allocator.free(shape_buf);
    if (dimensions.len > 0) {
        for (dimensions, 0..) |d, idx| shape_buf[idx] = @intCast(d);
    } else {
        shape_buf[0] = @intCast(in_floats.len);
    }

    const in_copy = allocator.dupe(f32, in_floats) catch return false;
    defer allocator.free(in_copy);

    var in_tensor: ?*anyopaque = null;
    if (tensorHost(4, .{ .rank = @intCast(shape_buf.len), .dims = shape_buf.ptr }, in_copy.ptr, &in_tensor) != 0) return false;
    defer if (in_tensor) |t| tensorFree(t);

    if (setIn(req, 0, in_tensor) != 0) return false;
    if (infer(req) != 0) return false;

    var out_tensor: ?*anyopaque = null;
    if (getOut(req, 0, &out_tensor) != 0) return false;
    defer if (out_tensor) |t| tensorFree(t);

    var elem_count: usize = 0;
    if (tensorSize(out_tensor, &elem_count) != 0 or elem_count < out_floats.len) return false;
    var raw_ptr: ?*anyopaque = null;
    if (tensorData(out_tensor, &raw_ptr) != 0) return false;
    const out_ptr: [*]const f32 = @ptrCast(@alignCast(raw_ptr orelse return false));
    @memcpy(out_floats, out_ptr[0..out_floats.len]);
    return true;
}

const CachedOrtSession = struct {
    sess: *anyopaque,
    in_name: [*:0]u8,
    out_name: [*:0]u8,
};

const OrtState = struct {
    const ReleasePtrFn = *const fn (?*anyopaque) callconv(ORT_CALLCONV) void;
    const CreateSessArrayFn = *const fn (?*anyopaque, *const anyopaque, usize, ?*anyopaque, *?*anyopaque) callconv(ORT_CALLCONV) ?*anyopaque;
    const RunFn = *const fn (?*anyopaque, ?*const anyopaque, [*]const [*:0]const u8, [*]const ?*anyopaque, usize, [*]const [*:0]const u8, usize, [*]?*anyopaque) callconv(ORT_CALLCONV) ?*anyopaque;
    const GetNameFn = *const fn (?*anyopaque, usize, ?*anyopaque, *[*:0]u8) callconv(ORT_CALLCONV) ?*anyopaque;
    const CreateTensorFn = *const fn (?*const anyopaque, *anyopaque, usize, [*]const i64, usize, i32, *?*anyopaque) callconv(ORT_CALLCONV) ?*anyopaque;
    const GetMutDataFn = *const fn (?*anyopaque, *?*anyopaque) callconv(ORT_CALLCONV) ?*anyopaque;
    const AllocFreeFn = *const fn (?*anyopaque, ?*anyopaque) callconv(ORT_CALLCONV) ?*anyopaque;

    allocator: std.mem.Allocator,
    lib: ?std.DynLib,
    win_h: ?*anyopaque,
    env: *anyopaque,
    opts: *anyopaque,
    ort_alloc: *anyopaque,
    mem_info: *anyopaque,
    createSessFromArray: CreateSessArrayFn,
    runFn: RunFn,
    getInName: GetNameFn,
    getOutName: GetNameFn,
    createTensor: CreateTensorFn,
    getMutData: GetMutDataFn,
    allocFree: AllocFreeFn,
    releaseEnv: ReleasePtrFn,
    releaseStatus: ReleasePtrFn,
    releaseMemInfo: ReleasePtrFn,
    releaseSession: ReleasePtrFn,
    releaseValue: ReleasePtrFn,
    releaseOpts: ReleasePtrFn,
    sessions: std.AutoHashMapUnmanaged(u64, CachedOrtSession) = .empty,
    rejected: std.AutoHashMapUnmanaged(u64, void) = .empty,

    fn init(allocator: std.mem.Allocator) !OrtState {
        const loaded = openDynLib(switch (builtin.os.tag) {
            .windows => &.{"onnxruntime.dll"},
            .linux => &.{ "libonnxruntime.so.1", "libonnxruntime.so" },
            .macos => &.{"libonnxruntime.dylib"},
            else => return error.OrtUnavailable,
        }) orelse return error.OrtUnavailable;
        var lib = loaded.lib;
        errdefer closeDyn(&lib, loaded.win_h);

        const OrtApiBase = extern struct {
            GetApi: *const fn (u32) callconv(ORT_CALLCONV) ?[*]const ?*const anyopaque,
            GetVersionString: *const fn () callconv(ORT_CALLCONV) [*:0]const u8,
        };
        const OrtGetApiBaseFn = *const fn () callconv(ORT_CALLCONV) ?*const OrtApiBase;
        const get_api_base = lookupFn(OrtGetApiBaseFn, &lib, loaded.win_h, "OrtGetApiBase") orelse return error.OrtUnavailable;
        const base = get_api_base() orelse return error.OrtUnavailable;
        const api = base.GetApi(14) orelse return error.OrtUnavailable;

        const CreateEnvFn = *const fn (i32, [*:0]const u8, *?*anyopaque) callconv(ORT_CALLCONV) ?*anyopaque;
        const CreateOptsFn = *const fn (*?*anyopaque) callconv(ORT_CALLCONV) ?*anyopaque;
        const CreateCpuMemFn = *const fn (i32, i32, *?*anyopaque) callconv(ORT_CALLCONV) ?*anyopaque;
        const GetDefAllocFn = *const fn (*?*anyopaque) callconv(ORT_CALLCONV) ?*anyopaque;

        const createEnv: CreateEnvFn = @ptrCast(@alignCast(api[3] orelse return error.OrtUnavailable));
        const createSessFromArray: CreateSessArrayFn = @ptrCast(@alignCast(api[8] orelse return error.OrtUnavailable));
        const runFn: RunFn = @ptrCast(@alignCast(api[9] orelse return error.OrtUnavailable));
        const createSessOpts: CreateOptsFn = @ptrCast(@alignCast(api[10] orelse return error.OrtUnavailable));
        const getInName: GetNameFn = @ptrCast(@alignCast(api[36] orelse return error.OrtUnavailable));
        const getOutName: GetNameFn = @ptrCast(@alignCast(api[37] orelse return error.OrtUnavailable));
        const createTensor: CreateTensorFn = @ptrCast(@alignCast(api[49] orelse return error.OrtUnavailable));
        const getMutData: GetMutDataFn = @ptrCast(@alignCast(api[51] orelse return error.OrtUnavailable));
        const createCpuMem: CreateCpuMemFn = @ptrCast(@alignCast(api[69] orelse return error.OrtUnavailable));
        const allocFree: AllocFreeFn = @ptrCast(@alignCast(api[76] orelse return error.OrtUnavailable));
        const getDefAlloc: GetDefAllocFn = @ptrCast(@alignCast(api[78] orelse return error.OrtUnavailable));
        const releaseEnv: ReleasePtrFn = @ptrCast(@alignCast(api[92] orelse return error.OrtUnavailable));
        const releaseStatus: ReleasePtrFn = @ptrCast(@alignCast(api[93] orelse return error.OrtUnavailable));
        const releaseMemInfo: ReleasePtrFn = @ptrCast(@alignCast(api[94] orelse return error.OrtUnavailable));
        const releaseSession: ReleasePtrFn = @ptrCast(@alignCast(api[95] orelse return error.OrtUnavailable));
        const releaseValue: ReleasePtrFn = @ptrCast(@alignCast(api[96] orelse return error.OrtUnavailable));
        const releaseOpts: ReleasePtrFn = @ptrCast(@alignCast(api[100] orelse return error.OrtUnavailable));

        var env: ?*anyopaque = null;
        if (createEnv(3, "zygos-nn", &env)) |st| {
            releaseStatus(st);
            return error.OrtUnavailable;
        }
        errdefer if (env) |e| releaseEnv(e);

        var opts: ?*anyopaque = null;
        if (createSessOpts(&opts)) |st| {
            releaseStatus(st);
            return error.OrtUnavailable;
        }
        errdefer if (opts) |o| releaseOpts(o);

        var ort_alloc: ?*anyopaque = null;
        if (getDefAlloc(&ort_alloc)) |st| {
            releaseStatus(st);
            return error.OrtUnavailable;
        }

        var mem_info: ?*anyopaque = null;
        if (createCpuMem(1, 0, &mem_info)) |st| {
            releaseStatus(st);
            return error.OrtUnavailable;
        }

        return .{
            .allocator = allocator,
            .lib = lib,
            .win_h = loaded.win_h,
            .env = env orelse return error.OrtUnavailable,
            .opts = opts orelse return error.OrtUnavailable,
            .ort_alloc = ort_alloc orelse return error.OrtUnavailable,
            .mem_info = mem_info orelse return error.OrtUnavailable,
            .createSessFromArray = createSessFromArray,
            .runFn = runFn,
            .getInName = getInName,
            .getOutName = getOutName,
            .createTensor = createTensor,
            .getMutData = getMutData,
            .allocFree = allocFree,
            .releaseEnv = releaseEnv,
            .releaseStatus = releaseStatus,
            .releaseMemInfo = releaseMemInfo,
            .releaseSession = releaseSession,
            .releaseValue = releaseValue,
            .releaseOpts = releaseOpts,
        };
    }

    fn deinit(self: *OrtState) void {
        var it = self.sessions.valueIterator();
        while (it.next()) |cs| {
            _ = self.allocFree(self.ort_alloc, cs.out_name);
            _ = self.allocFree(self.ort_alloc, cs.in_name);
            self.releaseSession(cs.sess);
        }
        self.sessions.deinit(self.allocator);
        self.rejected.deinit(self.allocator);
        self.releaseMemInfo(self.mem_info);
        self.releaseOpts(self.opts);
        self.releaseEnv(self.env);
        closeDyn(&self.lib, self.win_h);
    }

    fn run(
        self: *OrtState,
        model_bytes: []const u8,
        dimensions: []const u32,
        in_floats: []const f32,
        out_floats: []f32,
        hits: *std.atomic.Value(usize),
        misses: *std.atomic.Value(usize),
    ) bool {
        const key = std.hash.Wyhash.hash(0, model_bytes);
        if (self.rejected.contains(key)) return false;
        const cs: CachedOrtSession = if (self.sessions.get(key)) |cached| blk: {
            _ = hits.fetchAdd(1, .release);
            break :blk cached;
        } else blk: {
            var sess: ?*anyopaque = null;
            if (self.createSessFromArray(self.env, model_bytes.ptr, model_bytes.len, self.opts, &sess)) |st| {
                self.releaseStatus(st);
                _ = self.rejected.put(self.allocator, key, {}) catch {};
                return false;
            }
            const s_ptr = sess orelse {
                _ = self.rejected.put(self.allocator, key, {}) catch {};
                return false;
            };
            var in_name: [*:0]u8 = undefined;
            if (self.getInName(s_ptr, 0, self.ort_alloc, &in_name)) |st| {
                self.releaseStatus(st);
                self.releaseSession(s_ptr);
                return false;
            }
            var out_name: [*:0]u8 = undefined;
            if (self.getOutName(s_ptr, 0, self.ort_alloc, &out_name)) |st| {
                self.releaseStatus(st);
                _ = self.allocFree(self.ort_alloc, in_name);
                self.releaseSession(s_ptr);
                return false;
            }
            const entry = CachedOrtSession{ .sess = s_ptr, .in_name = in_name, .out_name = out_name };
            self.sessions.put(self.allocator, key, entry) catch {
                _ = self.allocFree(self.ort_alloc, out_name);
                _ = self.allocFree(self.ort_alloc, in_name);
                self.releaseSession(s_ptr);
                return false;
            };
            _ = misses.fetchAdd(1, .release);
            break :blk entry;
        };
        var shape_buf = self.allocator.alloc(i64, if (dimensions.len > 0) dimensions.len else 1) catch return false;
        defer self.allocator.free(shape_buf);
        if (dimensions.len > 0) {
            for (dimensions, 0..) |d, idx| shape_buf[idx] = @intCast(d);
        } else {
            shape_buf[0] = @intCast(in_floats.len);
        }
        const in_copy = self.allocator.dupe(f32, in_floats) catch return false;
        defer self.allocator.free(in_copy);

        var in_val: ?*anyopaque = null;
        if (self.createTensor(self.mem_info, in_copy.ptr, in_copy.len * @sizeOf(f32), shape_buf.ptr, shape_buf.len, 1, &in_val)) |st| {
            self.releaseStatus(st);
            return false;
        }
        defer if (in_val) |v| self.releaseValue(v);

        const in_names = [_][*:0]const u8{cs.in_name};
        const out_names = [_][*:0]const u8{cs.out_name};
        const in_vals = [_]?*anyopaque{in_val};
        var out_vals = [_]?*anyopaque{null};
        if (self.runFn(cs.sess, null, &in_names, &in_vals, 1, &out_names, 1, &out_vals)) |st| {
            self.releaseStatus(st);
            return false;
        }
        defer if (out_vals[0]) |v| self.releaseValue(v);

        var raw_out: ?*anyopaque = null;
        if (self.getMutData(out_vals[0], &raw_out)) |st| {
            self.releaseStatus(st);
            return false;
        }
        const out_ptr: [*]const f32 = @ptrCast(@alignCast(raw_out orelse return false));
        @memcpy(out_floats, out_ptr[0..out_floats.len]);
        return true;
    }
};

const CachedOvModel = struct {
    compiled: *anyopaque,
    req: *anyopaque,
};

const OvState = struct {
    const OvShape = extern struct { rank: i64, dims: [*]i64 };
    const OvCoreFreeFn = *const fn (?*anyopaque) callconv(OV_CALLCONV) void;
    const OvReadMemFn = *const fn (?*anyopaque, [*]const u8, usize, ?*anyopaque, *?*anyopaque) callconv(OV_CALLCONV) i32;
    const OvModelFreeFn = *const fn (?*anyopaque) callconv(OV_CALLCONV) void;
    const OvCompilePropsFn = *const fn (?*anyopaque, ?*anyopaque, [*:0]const u8, usize, ?*const anyopaque, *?*anyopaque) callconv(OV_CALLCONV) i32;
    const OvCompiledFreeFn = *const fn (?*anyopaque) callconv(OV_CALLCONV) void;
    const OvCreateReqFn = *const fn (?*anyopaque, *?*anyopaque) callconv(OV_CALLCONV) i32;
    const OvReqFreeFn = *const fn (?*anyopaque) callconv(OV_CALLCONV) void;
    const OvTensorHostFn = *const fn (u32, OvShape, *anyopaque, *?*anyopaque) callconv(OV_CALLCONV) i32;
    const OvTensorFreeFn = *const fn (?*anyopaque) callconv(OV_CALLCONV) void;
    const OvSetInIdxFn = *const fn (?*anyopaque, usize, ?*anyopaque) callconv(OV_CALLCONV) i32;
    const OvInferFn = *const fn (?*anyopaque) callconv(OV_CALLCONV) i32;
    const OvGetOutIdxFn = *const fn (?*anyopaque, usize, *?*anyopaque) callconv(OV_CALLCONV) i32;
    const OvTensorDataFn = *const fn (?*anyopaque, *?*anyopaque) callconv(OV_CALLCONV) i32;
    const OvTensorSizeFn = *const fn (?*anyopaque, *usize) callconv(OV_CALLCONV) i32;

    allocator: std.mem.Allocator,
    lib: ?std.DynLib,
    win_h: ?*anyopaque,
    core: *anyopaque,
    coreFree: OvCoreFreeFn,
    readMem: OvReadMemFn,
    modelFree: OvModelFreeFn,
    compileProps: OvCompilePropsFn,
    compiledFree: OvCompiledFreeFn,
    createReq: OvCreateReqFn,
    reqFree: OvReqFreeFn,
    tensorHost: OvTensorHostFn,
    tensorFree: OvTensorFreeFn,
    setIn: OvSetInIdxFn,
    infer: OvInferFn,
    getOut: OvGetOutIdxFn,
    tensorData: OvTensorDataFn,
    tensorSize: OvTensorSizeFn,
    models: std.AutoHashMapUnmanaged(u64, CachedOvModel) = .empty,
    rejected: std.AutoHashMapUnmanaged(u64, void) = .empty,

    fn init(allocator: std.mem.Allocator) !OvState {
        const loaded = openDynLib(switch (builtin.os.tag) {
            .windows => &.{"openvino_c.dll"},
            .linux => &.{ "libopenvino_c.so", "libopenvino.so" },
            .macos => &.{"libopenvino_c.dylib"},
            else => return error.OvUnavailable,
        }) orelse return error.OvUnavailable;
        var lib = loaded.lib;
        errdefer closeDyn(&lib, loaded.win_h);

        const OvCoreCreateFn = *const fn (*?*anyopaque) callconv(OV_CALLCONV) i32;
        const coreCreate = lookupFn(OvCoreCreateFn, &lib, loaded.win_h, "ov_core_create") orelse return error.OvUnavailable;
        const coreFree = lookupFn(OvCoreFreeFn, &lib, loaded.win_h, "ov_core_free") orelse return error.OvUnavailable;
        const readMem = lookupFn(OvReadMemFn, &lib, loaded.win_h, "ov_core_read_model_from_memory_buffer") orelse return error.OvUnavailable;
        const modelFree = lookupFn(OvModelFreeFn, &lib, loaded.win_h, "ov_model_free") orelse return error.OvUnavailable;
        const compileProps = lookupFn(OvCompilePropsFn, &lib, loaded.win_h, "ov_core_compile_model_props") orelse return error.OvUnavailable;
        const compiledFree = lookupFn(OvCompiledFreeFn, &lib, loaded.win_h, "ov_compiled_model_free") orelse return error.OvUnavailable;
        const createReq = lookupFn(OvCreateReqFn, &lib, loaded.win_h, "ov_compiled_model_create_infer_request") orelse return error.OvUnavailable;
        const reqFree = lookupFn(OvReqFreeFn, &lib, loaded.win_h, "ov_infer_request_free") orelse return error.OvUnavailable;
        const tensorHost = lookupFn(OvTensorHostFn, &lib, loaded.win_h, "ov_tensor_create_from_host_ptr") orelse return error.OvUnavailable;
        const tensorFree = lookupFn(OvTensorFreeFn, &lib, loaded.win_h, "ov_tensor_free") orelse return error.OvUnavailable;
        const setIn = lookupFn(OvSetInIdxFn, &lib, loaded.win_h, "ov_infer_request_set_input_tensor_by_index") orelse return error.OvUnavailable;
        const infer = lookupFn(OvInferFn, &lib, loaded.win_h, "ov_infer_request_infer") orelse return error.OvUnavailable;
        const getOut = lookupFn(OvGetOutIdxFn, &lib, loaded.win_h, "ov_infer_request_get_output_tensor_by_index") orelse return error.OvUnavailable;
        const tensorData = lookupFn(OvTensorDataFn, &lib, loaded.win_h, "ov_tensor_data") orelse return error.OvUnavailable;
        const tensorSize = lookupFn(OvTensorSizeFn, &lib, loaded.win_h, "ov_tensor_get_size") orelse return error.OvUnavailable;

        var core: ?*anyopaque = null;
        if (coreCreate(&core) != 0 or core == null) return error.OvUnavailable;

        return .{
            .allocator = allocator,
            .lib = lib,
            .win_h = loaded.win_h,
            .core = core.?,
            .coreFree = coreFree,
            .readMem = readMem,
            .modelFree = modelFree,
            .compileProps = compileProps,
            .compiledFree = compiledFree,
            .createReq = createReq,
            .reqFree = reqFree,
            .tensorHost = tensorHost,
            .tensorFree = tensorFree,
            .setIn = setIn,
            .infer = infer,
            .getOut = getOut,
            .tensorData = tensorData,
            .tensorSize = tensorSize,
        };
    }

    fn deinit(self: *OvState) void {
        var it = self.models.valueIterator();
        while (it.next()) |cm| {
            self.reqFree(cm.req);
            self.compiledFree(cm.compiled);
        }
        self.models.deinit(self.allocator);
        self.rejected.deinit(self.allocator);
        self.coreFree(self.core);
        closeDyn(&self.lib, self.win_h);
    }

    fn run(
        self: *OvState,
        model_bytes: []const u8,
        dimensions: []const u32,
        in_floats: []const f32,
        out_floats: []f32,
        prefer_gpu: bool,
        hits: *std.atomic.Value(usize),
        misses: *std.atomic.Value(usize),
    ) bool {
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(&.{@intFromBool(prefer_gpu)});
        hasher.update(model_bytes);
        const key = hasher.final();
        if (self.rejected.contains(key)) return false;

        const cm: CachedOvModel = if (self.models.get(key)) |cached| blk: {
            _ = hits.fetchAdd(1, .release);
            break :blk cached;
        } else blk: {
            var model: ?*anyopaque = null;
            if (self.readMem(self.core, model_bytes.ptr, model_bytes.len, null, &model) != 0 or model == null) {
                _ = self.rejected.put(self.allocator, key, {}) catch {};
                return false;
            }
            defer self.modelFree(model);

            var compiled: ?*anyopaque = null;
            const dev: [*:0]const u8 = if (prefer_gpu) "GPU" else "CPU";
            if (self.compileProps(self.core, model, dev, 0, null, &compiled) != 0) {
                if (!prefer_gpu or self.compileProps(self.core, model, "CPU", 0, null, &compiled) != 0) {
                    _ = self.rejected.put(self.allocator, key, {}) catch {};
                    return false;
                }
            }
            const c_ptr = compiled orelse return false;
            var req: ?*anyopaque = null;
            if (self.createReq(c_ptr, &req) != 0 or req == null) {
                self.compiledFree(c_ptr);
                return false;
            }
            const entry = CachedOvModel{ .compiled = c_ptr, .req = req.? };
            self.models.put(self.allocator, key, entry) catch {
                self.reqFree(entry.req);
                self.compiledFree(entry.compiled);
                return false;
            };
            _ = misses.fetchAdd(1, .release);
            break :blk entry;
        };

        var shape_buf = self.allocator.alloc(i64, if (dimensions.len > 0) dimensions.len else 1) catch return false;
        defer self.allocator.free(shape_buf);
        if (dimensions.len > 0) {
            for (dimensions, 0..) |d, idx| shape_buf[idx] = @intCast(d);
        } else {
            shape_buf[0] = @intCast(in_floats.len);
        }
        const in_copy = self.allocator.dupe(f32, in_floats) catch return false;
        defer self.allocator.free(in_copy);

        var in_tensor: ?*anyopaque = null;
        if (self.tensorHost(4, .{ .rank = @intCast(shape_buf.len), .dims = shape_buf.ptr }, in_copy.ptr, &in_tensor) != 0) return false;
        defer if (in_tensor) |t| self.tensorFree(t);

        if (self.setIn(cm.req, 0, in_tensor) != 0) return false;
        if (self.infer(cm.req) != 0) return false;

        var out_tensor: ?*anyopaque = null;
        if (self.getOut(cm.req, 0, &out_tensor) != 0) return false;
        defer if (out_tensor) |t| self.tensorFree(t);

        var elem_count: usize = 0;
        if (self.tensorSize(out_tensor, &elem_count) != 0 or elem_count < out_floats.len) return false;
        var raw_ptr: ?*anyopaque = null;
        if (self.tensorData(out_tensor, &raw_ptr) != 0) return false;
        const out_ptr: [*]const f32 = @ptrCast(@alignCast(raw_ptr orelse return false));
        @memcpy(out_floats, out_ptr[0..out_floats.len]);
        return true;
    }
};

/// Persistent thread-safe ONNX Runtime + OpenVINO session cache owned by WasiNnEngine.
pub const PersistentNnRuntimes = struct {
    allocator: std.mem.Allocator,
    mutex: BlockingMutex = .{},
    ort: ?OrtState = null,
    ort_failed: bool = false,
    ov: ?OvState = null,
    ov_failed: bool = false,
    cache_hits: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    cache_misses: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

    pub fn init(allocator: std.mem.Allocator) PersistentNnRuntimes {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *PersistentNnRuntimes) void {
        self.mutex.lock();
        if (self.ort) |*o| o.deinit();
        if (self.ov) |*v| v.deinit();
        self.mutex.unlock();
    }

    pub fn tryRunOnnx(
        self: *PersistentNnRuntimes,
        model_bytes: []const u8,
        dimensions: []const u32,
        in_floats: []const f32,
        out_floats: []f32,
    ) bool {
        if (model_bytes.len < 8 or in_floats.len == 0 or out_floats.len == 0) return false;
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.ort == null and !self.ort_failed) {
            self.ort = OrtState.init(self.allocator) catch blk: {
                self.ort_failed = true;
                break :blk null;
            };
        }
        if (self.ort) |*o| return o.run(model_bytes, dimensions, in_floats, out_floats, &self.cache_hits, &self.cache_misses);
        return false;
    }

    pub fn tryRunOpenVino(
        self: *PersistentNnRuntimes,
        model_bytes: []const u8,
        dimensions: []const u32,
        in_floats: []const f32,
        out_floats: []f32,
        prefer_gpu: bool,
    ) bool {
        if (model_bytes.len < 8 or in_floats.len == 0 or out_floats.len == 0) return false;
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.ov == null and !self.ov_failed) {
            self.ov = OvState.init(self.allocator) catch blk: {
                self.ov_failed = true;
                break :blk null;
            };
        }
        if (self.ov) |*v| return v.run(model_bytes, dimensions, in_floats, out_floats, prefer_gpu, &self.cache_hits, &self.cache_misses);
        return false;
    }
};
