const std = @import("std");
const builtin = @import("builtin");

pub const IO_COUNTERS = extern struct {
    ReadOperationCount: u64 = 0,
    WriteOperationCount: u64 = 0,
    OtherOperationCount: u64 = 0,
    ReadTransferCount: u64 = 0,
    WriteTransferCount: u64 = 0,
    OtherTransferCount: u64 = 0,
};

pub const JOBOBJECT_BASIC_LIMIT_INFORMATION = extern struct {
    PerProcessUserTimeLimit: i64 = 0,
    PerJobUserTimeLimit: i64 = 0,
    LimitFlags: u32 = 0,
    MinimumWorkingSetSize: usize = 0,
    MaximumWorkingSetSize: usize = 0,
    ActiveProcessLimit: u32 = 0,
    Affinity: usize = 0,
    PriorityClass: u32 = 0,
    SchedulingClass: u32 = 0,
};

pub const JOBOBJECT_EXTENDED_LIMIT_INFORMATION = extern struct {
    BasicLimitInformation: JOBOBJECT_BASIC_LIMIT_INFORMATION = .{},
    IoInfo: IO_COUNTERS = .{},
    ProcessMemoryLimit: usize = 0,
    JobMemoryLimit: usize = 0,
    PeakProcessMemoryUsed: usize = 0,
    PeakJobMemoryUsed: usize = 0,
};

pub const JOBOBJECT_BASIC_ACCOUNTING_INFORMATION = extern struct {
    TotalUserTime: i64 = 0,
    TotalKernelTime: i64 = 0,
    ThisPeriodTotalUserTime: i64 = 0,
    ThisPeriodTotalKernelTime: i64 = 0,
    TotalPageFaultCount: u32 = 0,
    TotalProcesses: u32 = 0,
    ActiveProcesses: u32 = 0,
    TotalTerminatedProcesses: u32 = 0,
};

pub const JOBOBJECT_CPU_RATE_CONTROL_INFORMATION = extern struct {
    ControlFlags: u32 = 0,
    Rate: u32 = 0,
};

pub const JOBOBJECT_ASSOCIATE_COMPLETION_PORT = extern struct {
    CompletionKey: ?*anyopaque = null,
    CompletionPort: ?*anyopaque = null,
};

const HANDLE = ?*anyopaque;

const JOB_OBJECT_LIMIT_ACTIVE_PROCESS: u32 = 0x00000008;
const JOB_OBJECT_LIMIT_PROCESS_MEMORY: u32 = 0x00000100;
const JOB_OBJECT_LIMIT_JOB_MEMORY: u32 = 0x00000200;
const JOB_OBJECT_LIMIT_DIE_ON_UNHANDLED_EXCEPTION: u32 = 0x00000400;
const JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE: u32 = 0x00002000;

const JOB_OBJECT_CPU_RATE_CONTROL_ENABLE: u32 = 0x00000001;
const JOB_OBJECT_CPU_RATE_CONTROL_HARD_CAP: u32 = 0x00000004;

const JobObjectBasicAccountingInformation: u32 = 1;
const JobObjectAssociateCompletionPortInformation: u32 = 7;
const JobObjectExtendedLimitInformation: u32 = 9;
const JobObjectCpuRateControlInformation: u32 = 15;

const STARTUPINFOW = extern struct {
    cb: u32 = @sizeOf(STARTUPINFOW),
    lpReserved: ?[*:0]u16 = null,
    lpDesktop: ?[*:0]u16 = null,
    lpTitle: ?[*:0]u16 = null,
    dwX: u32 = 0,
    dwY: u32 = 0,
    dwXSize: u32 = 0,
    dwYSize: u32 = 0,
    dwXCountChars: u32 = 0,
    dwYCountChars: u32 = 0,
    dwFillAttribute: u32 = 0,
    dwFlags: u32 = 0,
    wShowWindow: u16 = 0,
    cbReserved2: u16 = 0,
    lpReserved2: ?*u8 = null,
    hStdInput: HANDLE = null,
    hStdOutput: HANDLE = null,
    hStdError: HANDLE = null,
};

const PROCESS_INFORMATION = extern struct {
    hProcess: HANDLE = null,
    hThread: HANDLE = null,
    dwProcessId: u32 = 0,
    dwThreadId: u32 = 0,
};

const CREATE_SUSPENDED: u32 = 0x00000004;
const WAIT_OBJECT_0: u32 = 0x00000000;
const WAIT_TIMEOUT: u32 = 0x00000102;

extern "kernel32" fn CreateJobObjectW(lpJobAttributes: ?*anyopaque, lpName: ?[*:0]const u16) callconv(.winapi) HANDLE;
extern "kernel32" fn SetInformationJobObject(hJob: HANDLE, JobObjectInformationClass: u32, lpJobObjectInformation: *const anyopaque, cbJobObjectInformationLength: u32) callconv(.winapi) bool;
extern "kernel32" fn QueryInformationJobObject(hJob: HANDLE, JobObjectInformationClass: u32, lpJobObjectInformation: *anyopaque, cbJobObjectInformationLength: u32, lpReturnLength: ?*u32) callconv(.winapi) bool;
extern "kernel32" fn AssignProcessToJobObject(hJob: HANDLE, hProcess: HANDLE) callconv(.winapi) bool;
extern "kernel32" fn TerminateJobObject(hJob: HANDLE, uExitCode: u32) callconv(.winapi) bool;
extern "kernel32" fn CloseHandle(hObject: HANDLE) callconv(.winapi) bool;
extern "kernel32" fn CreateIoCompletionPort(FileHandle: HANDLE, ExistingCompletionPort: HANDLE, CompletionKey: usize, NumberOfConcurrentThreads: u32) callconv(.winapi) HANDLE;
extern "kernel32" fn GetQueuedCompletionStatus(
    CompletionPort: HANDLE,
    lpNumberOfBytesTransferred: *u32,
    lpCompletionKey: *usize,
    lpOverlapped: *?*anyopaque,
    dwMilliseconds: u32,
) callconv(.winapi) bool;
extern "kernel32" fn CreateProcessW(
    lpApplicationName: ?[*:0]const u16,
    lpCommandLine: ?[*:0]u16,
    lpProcessAttributes: ?*anyopaque,
    lpThreadAttributes: ?*anyopaque,
    bInheritHandles: bool,
    dwCreationFlags: u32,
    lpEnvironment: ?*anyopaque,
    lpCurrentDirectory: ?[*:0]const u16,
    lpStartupInfo: *const STARTUPINFOW,
    lpProcessInformation: *PROCESS_INFORMATION,
) callconv(.winapi) bool;
extern "kernel32" fn ResumeThread(hThread: HANDLE) callconv(.winapi) u32;
extern "kernel32" fn TerminateProcess(hProcess: HANDLE, uExitCode: u32) callconv(.winapi) bool;
extern "kernel32" fn WaitForSingleObject(hHandle: HANDLE, dwMilliseconds: u32) callconv(.winapi) u32;
extern "kernel32" fn GetExitCodeProcess(hProcess: HANDLE, lpExitCode: *u32) callconv(.winapi) bool;

pub const JobObjectLimits = struct {
    memory_max_bytes: ?usize = null,
    cpu_rate_percent: ?u32 = null,
    active_processes_max: ?u32 = null,
    kill_on_close: bool = true,
    die_on_unhandled_exception: bool = true,
};

pub const JobNotification = enum(u32) {
    end_of_job_time = 1,
    end_of_process_time = 2,
    active_process_limit = 3,
    active_process_zero = 4,
    new_process = 6,
    exit_process = 7,
    abnormal_exit_process = 8,
    process_memory_limit = 9,
    job_memory_limit = 10,
    notification_limit = 11,
    other,
};

pub const WorkerProcess = struct {
    h_process: HANDLE,
    pid: u32,

    pub fn wait(self: *WorkerProcess, timeout_ms: u32) !u32 {
        if (comptime builtin.os.tag != .windows) return error.PlatformNotSupported;
        const res = WaitForSingleObject(self.h_process, timeout_ms);
        if (res == WAIT_OBJECT_0) {
            var exit_code: u32 = 0;
            if (GetExitCodeProcess(self.h_process, &exit_code)) {
                return exit_code;
            }
            return error.GetExitCodeFailed;
        } else if (res == WAIT_TIMEOUT) {
            return error.Timeout;
        }
        return error.WaitFailed;
    }

    pub fn terminate(self: *WorkerProcess, exit_code: u32) !void {
        if (comptime builtin.os.tag != .windows) return error.PlatformNotSupported;
        if (!TerminateProcess(self.h_process, exit_code)) {
            return error.TerminateFailed;
        }
    }

    pub fn deinit(self: *WorkerProcess) void {
        if (comptime builtin.os.tag == .windows) {
            if (self.h_process) |h| {
                _ = CloseHandle(h);
                self.h_process = null;
            }
        }
    }
};

pub const JobObjectTenant = struct {
    job_handle: HANDLE,
    iocp_handle: HANDLE,
    tenant_id: [64]u8,
    tenant_id_len: usize,

    pub fn init(tenant_id: []const u8, limits: JobObjectLimits) !JobObjectTenant {
        if (comptime builtin.os.tag != .windows) return error.PlatformNotSupported;

        const job = CreateJobObjectW(null, null) orelse return error.CreateJobObjectFailed;
        errdefer _ = CloseHandle(job);

        const invalid_handle_val: usize = std.math.maxInt(usize);
        const iocp = CreateIoCompletionPort(@as(HANDLE, @ptrFromInt(invalid_handle_val)), null, 0, 1) orelse return error.CreateIoCompletionPortFailed;
        errdefer _ = CloseHandle(iocp);

        var port_assoc: JOBOBJECT_ASSOCIATE_COMPLETION_PORT = .{
            .CompletionKey = job,
            .CompletionPort = iocp,
        };
        if (!SetInformationJobObject(job, JobObjectAssociateCompletionPortInformation, &port_assoc, @sizeOf(JOBOBJECT_ASSOCIATE_COMPLETION_PORT))) {
            return error.SetCompletionPortFailed;
        }

        var res = JobObjectTenant{
            .job_handle = job,
            .iocp_handle = iocp,
            .tenant_id = undefined,
            .tenant_id_len = @min(tenant_id.len, 64),
        };
        @memcpy(res.tenant_id[0..res.tenant_id_len], tenant_id[0..res.tenant_id_len]);

        try res.applyLimits(limits);
        return res;
    }

    pub fn applyLimits(self: *JobObjectTenant, limits: JobObjectLimits) !void {
        if (comptime builtin.os.tag != .windows) return error.PlatformNotSupported;

        var ext_info: JOBOBJECT_EXTENDED_LIMIT_INFORMATION = .{};
        var flags: u32 = 0;

        if (limits.kill_on_close) {
            flags |= JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        }
        if (limits.die_on_unhandled_exception) {
            flags |= JOB_OBJECT_LIMIT_DIE_ON_UNHANDLED_EXCEPTION;
        }
        if (limits.memory_max_bytes) |m| {
            flags |= JOB_OBJECT_LIMIT_JOB_MEMORY;
            flags |= JOB_OBJECT_LIMIT_PROCESS_MEMORY;
            ext_info.JobMemoryLimit = m;
            ext_info.ProcessMemoryLimit = m;
        }
        if (limits.active_processes_max) |p| {
            flags |= JOB_OBJECT_LIMIT_ACTIVE_PROCESS;
            ext_info.BasicLimitInformation.ActiveProcessLimit = p;
        }

        ext_info.BasicLimitInformation.LimitFlags = flags;

        if (!SetInformationJobObject(self.job_handle, JobObjectExtendedLimitInformation, &ext_info, @sizeOf(JOBOBJECT_EXTENDED_LIMIT_INFORMATION))) {
            return error.SetExtendedLimitFailed;
        }

        if (limits.cpu_rate_percent) |pct| {
            const clamped = @max(@min(pct, 100), 1);
            var cpu_info: JOBOBJECT_CPU_RATE_CONTROL_INFORMATION = .{
                .ControlFlags = JOB_OBJECT_CPU_RATE_CONTROL_ENABLE | JOB_OBJECT_CPU_RATE_CONTROL_HARD_CAP,
                .Rate = clamped * 100,
            };
            if (!SetInformationJobObject(self.job_handle, JobObjectCpuRateControlInformation, &cpu_info, @sizeOf(JOBOBJECT_CPU_RATE_CONTROL_INFORMATION))) {
                return error.SetCpuRateFailed;
            }
        }
    }

    fn formatCommandLine(allocator: std.mem.Allocator, argv: []const []const u8) ![]u8 {
        var buf = std.ArrayList(u8).empty;
        errdefer buf.deinit(allocator);

        for (argv, 0..) |arg, i| {
            if (std.mem.indexOfScalar(u8, arg, 0) != null) return error.InvalidArgument;
            if (i > 0) try buf.append(allocator, ' ');
            const needs_quotes = arg.len == 0 or std.mem.indexOfAny(u8, arg, " \t\n\x0b\"") != null;
            if (!needs_quotes) {
                try buf.appendSlice(allocator, arg);
            } else {
                try buf.append(allocator, '"');
                var backslashes: usize = 0;
                for (arg) |c| {
                    if (c == '\\') {
                        backslashes += 1;
                    } else if (c == '"') {
                        try buf.appendNTimes(allocator, '\\', backslashes * 2 + 1);
                        try buf.append(allocator, '"');
                        backslashes = 0;
                    } else {
                        if (backslashes > 0) {
                            try buf.appendNTimes(allocator, '\\', backslashes);
                            backslashes = 0;
                        }
                        try buf.append(allocator, c);
                    }
                }
                if (backslashes > 0) {
                    try buf.appendNTimes(allocator, '\\', backslashes * 2);
                }
                try buf.append(allocator, '"');
            }
        }
        return buf.toOwnedSlice(allocator);
    }

    pub fn spawnWorker(self: *JobObjectTenant, allocator: std.mem.Allocator, argv: []const []const u8) !WorkerProcess {
        if (comptime builtin.os.tag != .windows) return error.PlatformNotSupported;
        if (argv.len == 0) return error.EmptyCommand;

        const cmd_str = try formatCommandLine(allocator, argv);
        defer allocator.free(cmd_str);

        const utf16_cmd = try std.unicode.utf8ToUtf16LeAllocZ(allocator, cmd_str);
        defer allocator.free(utf16_cmd);

        var si: STARTUPINFOW = .{};
        var pi: PROCESS_INFORMATION = .{};

        const created = CreateProcessW(
            null,
            utf16_cmd.ptr,
            null,
            null,
            false,
            CREATE_SUSPENDED,
            null,
            null,
            &si,
            &pi,
        );
        if (!created) return error.CreateProcessFailed;

        errdefer {
            _ = TerminateProcess(pi.hProcess, 1);
            _ = CloseHandle(pi.hProcess);
            _ = CloseHandle(pi.hThread);
        }

        if (!AssignProcessToJobObject(self.job_handle, pi.hProcess)) {
            return error.AssignProcessToJobFailed;
        }

        const prev = ResumeThread(pi.hThread);
        if (prev == std.math.maxInt(u32)) return error.ResumeThreadFailed;
        _ = CloseHandle(pi.hThread);

        return WorkerProcess{
            .h_process = pi.hProcess,
            .pid = pi.dwProcessId,
        };
    }

    pub fn getActiveProcesses(self: *const JobObjectTenant) !u32 {
        if (comptime builtin.os.tag != .windows) return error.PlatformNotSupported;
        var info: JOBOBJECT_BASIC_ACCOUNTING_INFORMATION = .{};
        var ret_len: u32 = 0;
        if (!QueryInformationJobObject(self.job_handle, JobObjectBasicAccountingInformation, &info, @sizeOf(JOBOBJECT_BASIC_ACCOUNTING_INFORMATION), &ret_len)) {
            return error.QueryInformationFailed;
        }
        return info.ActiveProcesses;
    }

    pub fn getPeakMemoryBytes(self: *const JobObjectTenant) !usize {
        if (comptime builtin.os.tag != .windows) return error.PlatformNotSupported;
        var info: JOBOBJECT_EXTENDED_LIMIT_INFORMATION = .{};
        var ret_len: u32 = 0;
        if (!QueryInformationJobObject(self.job_handle, JobObjectExtendedLimitInformation, &info, @sizeOf(JOBOBJECT_EXTENDED_LIMIT_INFORMATION), &ret_len)) {
            return error.QueryInformationFailed;
        }
        return info.PeakJobMemoryUsed;
    }

    pub fn pollNotification(self: *JobObjectTenant, timeout_ms: u32) ?struct { msg: JobNotification, pid: u32 } {
        if (comptime builtin.os.tag != .windows) return null;
        var msg_id: u32 = 0;
        var key: usize = 0;
        var ov: ?*anyopaque = null;

        if (GetQueuedCompletionStatus(self.iocp_handle, &msg_id, &key, &ov, timeout_ms)) {
            const notif: JobNotification = switch (msg_id) {
                1 => .end_of_job_time,
                2 => .end_of_process_time,
                3 => .active_process_limit,
                4 => .active_process_zero,
                6 => .new_process,
                7 => .exit_process,
                8 => .abnormal_exit_process,
                9 => .process_memory_limit,
                10 => .job_memory_limit,
                11 => .notification_limit,
                else => .other,
            };
            const pid_val: u32 = @truncate(@intFromPtr(ov));
            return .{ .msg = notif, .pid = pid_val };
        }
        return null;
    }

    pub fn terminate(self: *JobObjectTenant, exit_code: u32) !void {
        if (comptime builtin.os.tag != .windows) return error.PlatformNotSupported;
        if (!TerminateJobObject(self.job_handle, exit_code)) {
            return error.TerminateJobFailed;
        }
    }

    pub fn deinit(self: *JobObjectTenant) void {
        if (comptime builtin.os.tag == .windows) {
            if (self.job_handle) |h| {
                _ = CloseHandle(h);
                self.job_handle = null;
            }
            if (self.iocp_handle) |h| {
                _ = CloseHandle(h);
                self.iocp_handle = null;
            }
        }
    }
};
