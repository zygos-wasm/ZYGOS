const std = @import("std");
const vm = @import("vm.zig");
const types = @import("types.zig");
const errors = @import("errors.zig");
const Value = types.Value;
const Store = vm.Store;
const Instance = vm.Instance;
const WasmError = errors.WasmError;

pub const p1_types = @import("wasi/p1/types.zig");
pub const p1_fs_io = @import("wasi/p1/fs_io.zig");
pub const p1_path = @import("wasi/p1/path.zig");
pub const p1_fs = @import("wasi/p1/fs.zig");
pub const p1_proc = @import("wasi/p1/proc.zig");
pub const p1_environ = @import("wasi/p1/environ.zig");
pub const p1_clocks = @import("wasi/p1/clocks.zig");
pub const p1_net = @import("wasi/p1/net.zig");
pub const p1_crypto = @import("wasi/p1/crypto.zig");

// Rights constants
pub const RIGHTS_FD_DATASYNC = p1_types.RIGHTS_FD_DATASYNC;
pub const RIGHTS_FD_READ = p1_types.RIGHTS_FD_READ;
pub const RIGHTS_FD_SEEK = p1_types.RIGHTS_FD_SEEK;
pub const RIGHTS_FD_FDSTAT_SET_FLAGS = p1_types.RIGHTS_FD_FDSTAT_SET_FLAGS;
pub const RIGHTS_FD_SYNC = p1_types.RIGHTS_FD_SYNC;
pub const RIGHTS_FD_TELL = p1_types.RIGHTS_FD_TELL;
pub const RIGHTS_FD_WRITE = p1_types.RIGHTS_FD_WRITE;
pub const RIGHTS_FD_ADVISE = p1_types.RIGHTS_FD_ADVISE;
pub const RIGHTS_FD_ALLOCATE = p1_types.RIGHTS_FD_ALLOCATE;
pub const RIGHTS_PATH_CREATE_DIRECTORY = p1_types.RIGHTS_PATH_CREATE_DIRECTORY;
pub const RIGHTS_PATH_CREATE_FILE = p1_types.RIGHTS_PATH_CREATE_FILE;
pub const RIGHTS_PATH_LINK_SOURCE = p1_types.RIGHTS_PATH_LINK_SOURCE;
pub const RIGHTS_PATH_LINK_TARGET = p1_types.RIGHTS_PATH_LINK_TARGET;
pub const RIGHTS_PATH_OPEN = p1_types.RIGHTS_PATH_OPEN;
pub const RIGHTS_FD_READDIR = p1_types.RIGHTS_FD_READDIR;
pub const RIGHTS_PATH_READLINK = p1_types.RIGHTS_PATH_READLINK;
pub const RIGHTS_PATH_RENAME_SOURCE = p1_types.RIGHTS_PATH_RENAME_SOURCE;
pub const RIGHTS_PATH_RENAME_TARGET = p1_types.RIGHTS_PATH_RENAME_TARGET;
pub const RIGHTS_PATH_FILESTAT_GET = p1_types.RIGHTS_PATH_FILESTAT_GET;
pub const RIGHTS_PATH_FILESTAT_SET_SIZE = p1_types.RIGHTS_PATH_FILESTAT_SET_SIZE;
pub const RIGHTS_PATH_FILESTAT_SET_TIMES = p1_types.RIGHTS_PATH_FILESTAT_SET_TIMES;
pub const RIGHTS_FD_FILESTAT_GET = p1_types.RIGHTS_FD_FILESTAT_GET;
pub const RIGHTS_FD_FILESTAT_SET_SIZE = p1_types.RIGHTS_FD_FILESTAT_SET_SIZE;
pub const RIGHTS_FD_FILESTAT_SET_TIMES = p1_types.RIGHTS_FD_FILESTAT_SET_TIMES;
pub const RIGHTS_PATH_SYMLINK = p1_types.RIGHTS_PATH_SYMLINK;
pub const RIGHTS_PATH_REMOVE_DIRECTORY = p1_types.RIGHTS_PATH_REMOVE_DIRECTORY;
pub const RIGHTS_PATH_UNLINK_FILE = p1_types.RIGHTS_PATH_UNLINK_FILE;
pub const RIGHTS_POLL_FD_READWRITE = p1_types.RIGHTS_POLL_FD_READWRITE;
pub const RIGHTS_SOCK_SHUTDOWN = p1_types.RIGHTS_SOCK_SHUTDOWN;
pub const RIGHTS_SOCK_ACCEPT = p1_types.RIGHTS_SOCK_ACCEPT;

// Types re-exports
pub const WasiError = p1_types.WasiError;
pub const WasiFileType = p1_types.WasiFileType;
pub const WasiFd = p1_types.WasiFd;
pub const WasiIO = p1_types.WasiIO;
pub const WasiHostBackend = p1_types.WasiHostBackend;
pub const VirtualSocket = p1_types.VirtualSocket;
pub const WasiContext = p1_types.WasiContext;

// Filesystem re-exports
pub const syncRead = p1_fs_io.syncRead;
pub const syncWrite = p1_fs_io.syncWrite;
pub const decryptHostFile = p1_fs_io.decryptHostFile;
pub const encryptHostFile = p1_fs_io.encryptHostFile;
pub const wasi_fd_write = p1_fs_io.wasi_fd_write;
pub const wasi_fd_read = p1_fs_io.wasi_fd_read;
pub const wasmSeek = p1_fs_io.wasmSeek;
pub const wasi_fd_seek = p1_fs_io.wasi_fd_seek;
pub const wasi_fd_tell = p1_fs_io.wasi_fd_tell;
pub const wasi_fd_prestat_get = p1_fs.wasi_fd_prestat_get;
pub const wasi_fd_prestat_dir_name = p1_fs.wasi_fd_prestat_dir_name;
pub const wasi_path_open = p1_path.wasi_path_open;
pub const wasi_fd_close = p1_fs.wasi_fd_close;
pub const wasi_fd_fdstat_get = p1_fs.wasi_fd_fdstat_get;

// Process re-exports
pub const wasi_proc_exit = p1_proc.wasi_proc_exit;

// Environment and args re-exports
pub const wasi_environ_sizes_get = p1_environ.wasi_environ_sizes_get;
pub const wasi_environ_get = p1_environ.wasi_environ_get;
pub const wasi_args_sizes_get = p1_environ.wasi_args_sizes_get;
pub const wasi_args_get = p1_environ.wasi_args_get;

// Clocks and randomness re-exports
pub const wasi_random_get = p1_clocks.wasi_random_get;
pub const wasi_clock_time_get = p1_clocks.wasi_clock_time_get;

// Sockets and network re-exports
pub const wasi_sock_send = p1_net.wasi_sock_send;
pub const wasi_sock_recv = p1_net.wasi_sock_recv;

// Crypto and cloud re-exports
pub const wasi_crypto_symmetric_key_generate = p1_crypto.wasi_crypto_symmetric_key_generate;
pub const driver_symmetric_state_encrypt = p1_crypto.wasi_crypto_symmetric_state_encrypt;
pub const wasi_crypto_symmetric_state_encrypt = p1_crypto.wasi_crypto_symmetric_state_encrypt;
pub const wasi_crypto_symmetric_state_decrypt = p1_crypto.wasi_crypto_symmetric_state_decrypt;
pub const defineWasiCrypto = p1_crypto.defineWasiCrypto;
pub const defineWasiCloud = p1_crypto.defineWasiCloud;

// WASI extensions
pub const WasiCryptoCtx = @import("wasi/crypto.zig").WasiCryptoCtx;
pub const WasiNnEngine = @import("wasi/wasi_nn.zig").WasiNnEngine;
pub const WasiWebGpuEngine = @import("wasi/wasi_webgpu.zig").WasiWebGpuEngine;
pub const WasiHttpEngine = @import("wasi/wasi_http.zig").WasiHttpEngine;
pub const HeaderEntry = @import("wasi/wasi_http.zig").HeaderEntry;
pub const TcpSocket = @import("wasi/wasi_http.zig").TcpSocket;
pub const Http2MultiplexedClient = @import("wasi/wasi_http.zig").Http2MultiplexedClient;
pub const Http2LoopbackServer = @import("wasi/wasi_http.zig").Http2LoopbackServer;
pub const Http2Codec = @import("wasi/wasi_http.zig").Http2Codec;
pub const Http2Flags = @import("wasi/wasi_http.zig").Http2Flags;
pub const Http2FrameType = @import("wasi/wasi_http.zig").Http2FrameType;
pub const QuicHttp3Engine = @import("wasi/wasi_http.zig").QuicHttp3Engine;
pub const hpack = @import("wasi/hpack.zig");
pub const qpack = @import("wasi/qpack.zig");
pub const IncomingHttpRequest = @import("wasi/wasi_http.zig").IncomingHttpRequest;
pub const OutgoingResponseWriter = @import("wasi/wasi_http.zig").OutgoingResponseWriter;
pub const WasiKeyValueEngine = @import("wasi/wasi_cloud.zig").WasiKeyValueEngine;
pub const WasiBlobStoreEngine = @import("wasi/wasi_cloud.zig").WasiBlobStoreEngine;
pub const WasiMessagingEngine = @import("wasi/wasi_cloud.zig").WasiMessagingEngine;
pub const WasiConfigEngine = @import("wasi/wasi_cloud.zig").WasiConfigEngine;

/// Helper function to register WASI snapshot preview 1 host functions into linker
pub const defineWasi = linkWasi;
pub fn linkWasi(allocator: std.mem.Allocator, store: *Store, linker: *vm.Linker) !void {
    const default_backend: ?*const WasiHostBackend = if (comptime @import("builtin").os.tag == .wasi)
        &WasiHostBackend.native_wasi
    else
        null;
    try linkWasiWithBackend(allocator, store, linker, default_backend);
}

pub fn linkWasiWithBackend(
    allocator: std.mem.Allocator,
    store: *Store,
    linker: *vm.Linker,
    backend: ?*const WasiHostBackend,
) !void {
    const ud: ?*anyopaque = if (backend) |b| @constCast(b) else null;

    // 1. Declare function types
    // (i32, i32, i32, i32) -> i32
    var p4 = [_]types.ValType{ .i32, .i32, .i32, .i32 };
    var r1 = [_]types.ValType{.i32};
    const type_i32_4_i32 = types.FuncType{ .params = &p4, .results = &r1 };

    // (i32) -> i32 / void
    var p1 = [_]types.ValType{.i32};
    const type_i32_void = types.FuncType{ .params = &p1, .results = &.{} };
    const type_i32_1_i32 = types.FuncType{ .params = &p1, .results = &r1 };

    // (i32, i32) -> i32
    var p2 = [_]types.ValType{ .i32, .i32 };
    const type_i32_2_i32 = types.FuncType{ .params = &p2, .results = &r1 };

    // (i32, i32, i32) -> i32
    var p3 = [_]types.ValType{ .i32, .i32, .i32 };
    const type_i32_3_i32 = types.FuncType{ .params = &p3, .results = &r1 };

    // (i32, i32, i32, i32, i32, i64, i64, i32, i32) -> i32
    var p9 = [_]types.ValType{ .i32, .i32, .i32, .i32, .i32, .i64, .i64, .i32, .i32 };
    const type_path_open = types.FuncType{ .params = &p9, .results = &r1 };

    // (i32, i64, i32, i32) -> i32
    var p_seek = [_]types.ValType{ .i32, .i64, .i32, .i32 };
    const type_seek = types.FuncType{ .params = &p_seek, .results = &r1 };

    // (i32, i64, i32) -> i32
    var p_clock = [_]types.ValType{ .i32, .i64, .i32 };
    const type_clock = types.FuncType{ .params = &p_clock, .results = &r1 };

    // 2. Register functions in Store and Sets in Linker
    const addr_fd_write = try vm.createHostFunction(allocator, store, type_i32_4_i32, wasi_fd_write, ud);
    try linker.define("wasi_snapshot_preview1", "fd_write", .{ .func = addr_fd_write });

    const addr_fd_read = try vm.createHostFunction(allocator, store, type_i32_4_i32, wasi_fd_read, ud);
    try linker.define("wasi_snapshot_preview1", "fd_read", .{ .func = addr_fd_read });

    const addr_fd_seek = try vm.createHostFunction(allocator, store, type_seek, wasi_fd_seek, ud);
    try linker.define("wasi_snapshot_preview1", "fd_seek", .{ .func = addr_fd_seek });

    const addr_fd_tell = try vm.createHostFunction(allocator, store, type_i32_2_i32, wasi_fd_tell, ud);
    try linker.define("wasi_snapshot_preview1", "fd_tell", .{ .func = addr_fd_tell });

    const addr_proc_exit = try vm.createHostFunction(allocator, store, type_i32_void, wasi_proc_exit, ud);
    try linker.define("wasi_snapshot_preview1", "proc_exit", .{ .func = addr_proc_exit });

    const addr_environ_sizes = try vm.createHostFunction(allocator, store, type_i32_2_i32, wasi_environ_sizes_get, ud);
    try linker.define("wasi_snapshot_preview1", "environ_sizes_get", .{ .func = addr_environ_sizes });

    const addr_environ_get = try vm.createHostFunction(allocator, store, type_i32_2_i32, wasi_environ_get, ud);
    try linker.define("wasi_snapshot_preview1", "environ_get", .{ .func = addr_environ_get });

    const addr_args_sizes = try vm.createHostFunction(allocator, store, type_i32_2_i32, wasi_args_sizes_get, ud);
    try linker.define("wasi_snapshot_preview1", "args_sizes_get", .{ .func = addr_args_sizes });

    const addr_args_get = try vm.createHostFunction(allocator, store, type_i32_2_i32, wasi_args_get, ud);
    try linker.define("wasi_snapshot_preview1", "args_get", .{ .func = addr_args_get });

    const addr_fd_prestat_get = try vm.createHostFunction(allocator, store, type_i32_2_i32, wasi_fd_prestat_get, ud);
    try linker.define("wasi_snapshot_preview1", "fd_prestat_get", .{ .func = addr_fd_prestat_get });

    const addr_fd_prestat_dir_name = try vm.createHostFunction(allocator, store, type_i32_3_i32, wasi_fd_prestat_dir_name, ud);
    try linker.define("wasi_snapshot_preview1", "fd_prestat_dir_name", .{ .func = addr_fd_prestat_dir_name });

    const addr_path_open = try vm.createHostFunction(allocator, store, type_path_open, wasi_path_open, ud);
    try linker.define("wasi_snapshot_preview1", "path_open", .{ .func = addr_path_open });

    const addr_fd_close = try vm.createHostFunction(allocator, store, type_i32_1_i32, wasi_fd_close, ud);
    try linker.define("wasi_snapshot_preview1", "fd_close", .{ .func = addr_fd_close });

    const addr_fd_fdstat_get = try vm.createHostFunction(allocator, store, type_i32_2_i32, wasi_fd_fdstat_get, ud);
    try linker.define("wasi_snapshot_preview1", "fd_fdstat_get", .{ .func = addr_fd_fdstat_get });

    const addr_random = try vm.createHostFunction(allocator, store, type_i32_2_i32, wasi_random_get, ud);
    try linker.define("wasi_snapshot_preview1", "random_get", .{ .func = addr_random });

    const addr_clock_time = try vm.createHostFunction(allocator, store, type_clock, wasi_clock_time_get, ud);
    try linker.define("wasi_snapshot_preview1", "clock_time_get", .{ .func = addr_clock_time });

    const addr_sock_send = try vm.createHostFunction(allocator, store, type_i32_4_i32, wasi_sock_send, ud);
    try linker.define("wasi_snapshot_preview1", "sock_send", .{ .func = addr_sock_send });

    const addr_sock_recv = try vm.createHostFunction(allocator, store, type_i32_4_i32, wasi_sock_recv, ud);
    try linker.define("wasi_snapshot_preview1", "sock_recv", .{ .func = addr_sock_recv });

    try defineWasiCrypto(allocator, store, linker);
    try defineWasiCloud(allocator, store, linker);
}
