const std = @import("std");
const builtin = @import("builtin");
const module_pkg = @import("../module.zig");
const CompilationCache = @import("compilation_cache.zig").CompilationCache;
const AotCompiler = @import("compiler.zig").AotCompiler;
const AotInstance = @import("instance.zig").AotInstance;
const binary_image = @import("binary_image.zig");

const win_mmap = if (builtin.os.tag == .windows) struct {
    pub extern "kernel32" fn CreateFileMappingA(
        hFile: std.os.windows.HANDLE,
        lpFileMappingAttributes: ?*anyopaque,
        flProtect: u32,
        dwMaximumSizeHigh: u32,
        dwMaximumSizeLow: u32,
        lpName: ?[*:0]const u8,
    ) callconv(.winapi) ?std.os.windows.HANDLE;
    pub extern "kernel32" fn MapViewOfFile(
        hFileMappingObject: std.os.windows.HANDLE,
        dwDesiredAccess: u32,
        dwFileOffsetHigh: u32,
        dwFileOffsetLow: u32,
        dwNumberOfBytesToMap: usize,
    ) callconv(.winapi) ?*anyopaque;
    pub extern "kernel32" fn UnmapViewOfFile(lpBaseAddress: *const anyopaque) callconv(.winapi) i32;
    pub extern "kernel32" fn CloseHandle(hObject: std.os.windows.HANDLE) callconv(.winapi) i32;
} else struct {};

/// OS read-only file mapping handle backed by `mmap` (POSIX) or `CreateFileMappingA`/`MapViewOfFile` (Windows).
pub const MappedFile = struct {
    ptr: [*]const u8,
    len: usize,
    mapping_handle: if (builtin.os.tag == .windows) ?std.os.windows.HANDLE else ?*anyopaque = null,

    pub fn open(file_path: []const u8, min_bytes: u64, max_bytes: u64) !MappedFile {
        var cwd = std.Io.Dir.cwd();
        var file = cwd.openFile(std.Options.debug_io, file_path, .{}) catch return error.FileNotFound;
        defer file.close(std.Options.debug_io);

        const file_size = file.length(std.Options.debug_io) catch return error.FileReadError;
        if (file_size < min_bytes or file_size > max_bytes) return error.InvalidBinaryImage;
        const size_usize = std.math.cast(usize, file_size) orelse return error.InvalidBinaryImage;

        if (comptime builtin.os.tag == .windows) {
            const mapping = win_mmap.CreateFileMappingA(file.handle, null, 0x02, 0, 0, null) orelse return error.MmapFailed;
            errdefer _ = win_mmap.CloseHandle(mapping);
            const view = win_mmap.MapViewOfFile(mapping, 0x0004, 0, 0, size_usize) orelse return error.MmapFailed;
            return .{
                .ptr = @ptrCast(view),
                .len = size_usize,
                .mapping_handle = mapping,
            };
        } else {
            const mapped = std.posix.mmap(
                null,
                size_usize,
                std.posix.PROT{ .READ = true },
                .{ .TYPE = .SHARED },
                file.handle,
                0,
            ) catch return error.MmapFailed;
            return .{
                .ptr = mapped.ptr,
                .len = size_usize,
                .mapping_handle = null,
            };
        }
    }

    pub fn slice(self: *const MappedFile) []const u8 {
        return self.ptr[0..self.len];
    }

    pub fn deinit(self: *MappedFile) void {
        if (comptime builtin.os.tag == .windows) {
            _ = win_mmap.UnmapViewOfFile(@ptrCast(self.ptr));
            if (self.mapping_handle) |h| {
                _ = win_mmap.CloseHandle(h);
            }
        } else {
            const aligned: [*]align(std.heap.page_size_min) const u8 = @alignCast(self.ptr);
            std.posix.munmap(aligned[0..self.len]);
        }
        self.* = undefined;
    }
};

/// Zero-copy OS-mapped WebAssembly module handle backed by `MappedFile`.
fn sliceContainsPtr(slice: []const u8, ptr: [*]const u8) bool {
    if (slice.len == 0) return false;
    const p = @intFromPtr(ptr);
    const start = @intFromPtr(slice.ptr);
    return p >= start and p < start + slice.len;
}

pub fn deinitZeroCopyModule(a: std.mem.Allocator, mapped_slice: []const u8, mod: *module_pkg.Module) void {
    for (mod.types) |*t| {
        switch (t.def) {
            .func => |*f| {
                if (f.params.len > 0 and !sliceContainsPtr(mapped_slice, @ptrCast(f.params.ptr))) a.free(f.params);
                if (f.results.len > 0 and !sliceContainsPtr(mapped_slice, @ptrCast(f.results.ptr))) a.free(f.results);
                if (f.param_metas.len > 0) a.free(f.param_metas);
                if (f.result_metas.len > 0) a.free(f.result_metas);
            },
            .struct_type => |*s| s.deinit(a),
            .array => {},
        }
        if (t.super_types.len > 0) a.free(t.super_types);
        if (t.display_vector.len > 0) a.free(t.display_vector);
    }
    if (mod.types.len > 0) a.free(mod.types);
    if (mod.imports.len > 0) a.free(mod.imports);
    if (mod.functions.len > 0 and !sliceContainsPtr(mapped_slice, @ptrCast(mod.functions.ptr))) a.free(mod.functions);
    if (mod.tables.len > 0) a.free(mod.tables);
    if (mod.memories.len > 0) a.free(mod.memories);
    if (mod.globals.len > 0) a.free(mod.globals);
    if (mod.tags.len > 0) a.free(mod.tags);
    if (mod.exports.len > 0) a.free(mod.exports);
    for (mod.elements) |el| {
        if (el.func_indices.len > 0) a.free(el.func_indices);
        if (el.is_null.len > 0) a.free(el.is_null);
        if (el.init_exprs.len > 0) a.free(el.init_exprs);
    }
    if (mod.elements.len > 0) a.free(mod.elements);
    if (mod.datas.len > 0) a.free(mod.datas);
    for (mod.codes) |c| {
        if (c.locals.len > 0) a.free(c.locals);
    }
    if (mod.codes.len > 0) a.free(mod.codes);
}

pub const MappedBinaryImage = struct {
    allocator: std.mem.Allocator,
    mapped_file: MappedFile,
    mapped_len: usize,
    mod: module_pkg.Module,
    used_flat_v3_fast_path: bool = false,

    pub fn containsPtr(self: *const MappedBinaryImage, ptr: [*]const u8) bool {
        return sliceContainsPtr(self.mapped_file.ptr[0..self.mapped_len], ptr);
    }

    pub fn usedFlatV3FastPath(self: *const MappedBinaryImage) bool {
        return self.used_flat_v3_fast_path;
    }

    pub fn deinit(self: *MappedBinaryImage) void {
        deinitZeroCopyModule(self.allocator, self.mapped_file.ptr[0..self.mapped_len], &self.mod);
        self.mapped_file.deinit();
        self.* = undefined;
    }
};

/// Integrated AOT Loader bridging `CompilationCache`, `AotCompiler`, and zero-copy `.zygos_mod` mapping.
pub const AotModuleLoader = struct {
    allocator: std.mem.Allocator,
    cache: ?*CompilationCache = null,
    secret_key: ?[64]u8 = null,
    public_key: ?[32]u8 = null,
    last_cache_hit: bool = false,

    pub fn init(allocator: std.mem.Allocator) AotModuleLoader {
        return .{ .allocator = allocator };
    }

    pub fn initWithCache(
        allocator: std.mem.Allocator,
        cache: *CompilationCache,
        secret_key: [64]u8,
        public_key: [32]u8,
    ) AotModuleLoader {
        return .{
            .allocator = allocator,
            .cache = cache,
            .secret_key = secret_key,
            .public_key = public_key,
        };
    }

    pub fn loadZeroCopyModule(self: *AotModuleLoader, file_path: []const u8) !binary_image.MappedBinaryImage {
        return try binary_image.BinaryImageLoader.mapBinaryImageZeroCopy(self.allocator, file_path);
    }

    pub fn loadZeroCopyModuleExt(
        self: *AotModuleLoader,
        file_path: []const u8,
        verify_checksum: bool,
    ) !binary_image.MappedBinaryImage {
        return try binary_image.BinaryImageLoader.mapBinaryImageZeroCopyExt(self.allocator, file_path, verify_checksum);
    }

    pub fn loadOrCompileModule(self: *AotModuleLoader, mod: *const module_pkg.Module, source_bytes: ?[]const u8) !AotInstance {
        var compiler = if (self.cache) |c|
            AotCompiler.initWithCache(
                self.allocator,
                c,
                self.secret_key orelse @splat(0),
                self.public_key orelse @splat(0),
            )
        else
            AotCompiler.init(self.allocator);

        const inst = try compiler.compileWithCache(mod, source_bytes);
        self.last_cache_hit = compiler.last_cache_hit;
        return inst;
    }

    pub fn tryLookupCachedModule(self: *AotModuleLoader, mod: *const module_pkg.Module, source_bytes: ?[]const u8) !?AotInstance {
        try AotCompiler.ensureSingleMemory(mod);
        self.last_cache_hit = false;
        const cache = self.cache orelse return null;
        const pub_key = self.public_key orelse return null;
        const key = if (source_bytes) |bytes|
            CompilationCache.computeCacheKey(bytes)
        else
            AotCompiler.computeModuleKey(mod);

        const cached = (try cache.fetchFromCacheMmap(key, pub_key)) orelse return null;
        defer self.allocator.free(cached);
        var reader = std.Io.Reader.fixed(cached);
        var inst = try AotInstance.deserialize(self.allocator, &reader, pub_key);
        inst.module = mod;
        self.last_cache_hit = true;
        return inst;
    }

    pub fn loadOrCompileZygosMod(
        self: *AotModuleLoader,
        zygos_mod_path: []const u8,
    ) !struct { mapped: binary_image.MappedBinaryImage, instance: AotInstance } {
        var mapped = try self.loadZeroCopyModule(zygos_mod_path);
        errdefer mapped.deinit();
        const inst = try self.loadOrCompileModule(&mapped.mod, mapped.mapped_file.slice());
        return .{ .mapped = mapped, .instance = inst };
    }

    /// Binds imported host/wasm functions from `store` onto a standalone `LlvmAotInstance` and its `VmContext`.
    pub fn bindLlvmAotImports(
        _: *AotModuleLoader,
        aot_inst: anytype,
        store: anytype,
        mod: *const module_pkg.Module,
        vmctx: anytype,
    ) !void {
        try aot_inst.bindImports(store, mod, vmctx);
    }

    /// Binds imported functions via a `Linker` onto a standalone `LlvmAotInstance` and its `VmContext`.
    pub fn bindLlvmAotImportsWithLinker(
        _: *AotModuleLoader,
        aot_inst: anytype,
        store: anytype,
        linker: anytype,
        mod: *const module_pkg.Module,
        vmctx: anytype,
    ) !void {
        try aot_inst.bindImportsWithLinker(store, linker, mod, vmctx);
    }
};

/// Platform-independent OS dynamic library loader.
pub const DynLib = struct {
    handle: *anyopaque,

    pub const Error = error{
        LibraryNotFound,
        SymbolNotFound,
        NameTooLong,
        InvalidPath,
    };

    pub fn open(path: []const u8) Error!DynLib {
        if (comptime builtin.os.tag == .windows) {
            var wbuf: [4096:0]u16 = undefined;
            const wlen = std.unicode.utf8ToUtf16Le(&wbuf, path) catch |err| switch (err) {
                error.InvalidUtf8 => return error.InvalidPath,
                error.Utf8TooLong => return error.NameTooLong,
            };
            if (wlen >= wbuf.len) return error.NameTooLong;
            wbuf[wlen] = 0;
            const handle = kernel32.LoadLibraryW(&wbuf) orelse return error.LibraryNotFound;
            return DynLib{ .handle = handle };
        } else {
            var path_buf: [4096:0]u8 = undefined;
            if (path.len >= path_buf.len) return error.NameTooLong;
            @memcpy(path_buf[0..path.len], path);
            path_buf[path.len] = 0;
            const RTLD_LAZY = 1;
            const handle = dl.dlopen(&path_buf, RTLD_LAZY) orelse return error.LibraryNotFound;
            return DynLib{ .handle = handle };
        }
    }

    pub fn openZ(path_c: [*:0]const u8) Error!DynLib {
        const path = std.mem.span(path_c);
        return open(path);
    }

    pub fn lookup(self: DynLib, comptime T: type, name: [:0]const u8) ?T {
        if (comptime builtin.os.tag == .windows) {
            const symbol = kernel32.GetProcAddress(self.handle, name.ptr) orelse return null;
            return @as(T, @ptrCast(@alignCast(symbol)));
        } else {
            const symbol = dl.dlsym(self.handle, name.ptr) orelse return null;
            return @as(T, @ptrCast(@alignCast(symbol)));
        }
    }

    pub fn close(self: *DynLib) void {
        if (comptime builtin.os.tag == .windows) {
            _ = kernel32.FreeLibrary(self.handle);
        } else {
            _ = dl.dlclose(self.handle);
        }
        self.* = undefined;
    }
};

const kernel32 = if (builtin.os.tag == .windows) struct {
    pub extern "kernel32" fn LoadLibraryW(lpLibFileName: [*:0]const u16) callconv(.winapi) ?*anyopaque;
    pub extern "kernel32" fn GetProcAddress(hModule: *anyopaque, lpProcName: [*:0]const u8) callconv(.winapi) ?*anyopaque;
    pub extern "kernel32" fn FreeLibrary(hModule: *anyopaque) callconv(.winapi) i32;
} else struct {};

const dl = if (builtin.os.tag != .windows) struct {
    pub extern "c" fn dlopen(filename: [*:0]const u8, flags: c_int) callconv(.c) ?*anyopaque;
    pub extern "c" fn dlsym(handle: *anyopaque, symbol: [*:0]const u8) callconv(.c) ?*anyopaque;
    pub extern "c" fn dlclose(handle: *anyopaque) callconv(.c) c_int;
} else struct {};

test "AotModuleLoader zero-copy .zygos_mod fast path skips CRC32 while validating magic and bounds" {
    const allocator = std.testing.allocator;
    const fast_path = "test_loader_fast_startup.zygos_mod";
    const bad_magic_path = "test_loader_bad_magic.zygos_mod";
    const trunc_path = "test_loader_truncated.zygos_mod";

    var mod = module_pkg.Module{ .allocator = allocator };
    defer mod.deinit();

    const code_bytes = &[_]u8{ 0x20, 0x00, 0x20, 0x01, 0x6A, 0x0B };
    var codes = try allocator.alloc(module_pkg.FuncBody, 1);
    codes[0] = .{ .code = try allocator.dupe(u8, code_bytes), .locals = &.{}, .non_escaping_pcs = null };
    mod.codes = codes;

    try binary_image.BinaryImageLoader.saveBinaryImage(allocator, &mod, fast_path);
    defer std.Io.Dir.cwd().deleteFile(std.Options.debug_io, fast_path) catch {};

    var loader = AotModuleLoader.init(allocator);
    var mapped = try loader.loadZeroCopyModuleExt(fast_path, false);
    defer mapped.deinit();

    try std.testing.expectEqual(@as(usize, 1), mapped.mod.codes.len);
    try std.testing.expectEqualSlices(u8, code_bytes, mapped.mod.codes[0].code);
    try std.testing.expect(mapped.containsPtr(mapped.mod.codes[0].code.ptr));

    const bad_data = try std.Io.Dir.cwd().readFileAlloc(
        std.Options.debug_io,
        fast_path,
        allocator,
        .limited(1024 * 1024),
    );
    defer allocator.free(bad_data);
    bad_data[0] = 'X';
    try std.Io.Dir.cwd().writeFile(std.Options.debug_io, .{ .sub_path = bad_magic_path, .data = bad_data });
    defer std.Io.Dir.cwd().deleteFile(std.Options.debug_io, bad_magic_path) catch {};

    try std.testing.expectError(error.InvalidBinaryImageMagic, loader.loadZeroCopyModuleExt(bad_magic_path, false));

    try std.Io.Dir.cwd().writeFile(std.Options.debug_io, .{ .sub_path = trunc_path, .data = "ZYGOSMOD" });
    defer std.Io.Dir.cwd().deleteFile(std.Options.debug_io, trunc_path) catch {};

    try std.testing.expectError(error.InvalidBinaryImage, loader.loadZeroCopyModuleExt(trunc_path, false));
}
