const std = @import("std");

// Java JNI bridge wiring (scope study option B: a separate zygos_jni.dll).
//
// Compiles c_api/zygos.c and c_api/zygos_jni.c into their own shared
// library linked against the official zygos library, which stays
// untouched. The bridge is built only when a usable 64-bit JDK is
// detected; without one the build logs a clear skip message and still
// succeeds, so machines without a JDK are never broken by this wiring.

const Jdk = struct {
    home: []const u8,
    major: u32,
    source: []const u8,
};

fn pathExists(b: *std.Build, path: []const u8) bool {
    std.Io.Dir.accessAbsolute(b.graph.io, path, .{}) catch return false;
    return true;
}

// Parses the major version out of a JDK directory name such as
// "jdk-21.0.10.7-hotspot", "jdk-8.0.482.8-hotspot" or the legacy
// "jdk1.8.0_482" spelling. Returns null when no version is recognizable.
fn parseMajorVersion(dir_name: []const u8) ?u32 {
    var rest = dir_name;
    if (std.mem.startsWith(u8, rest, "jdk-")) {
        rest = rest["jdk-".len..];
    } else if (std.mem.startsWith(u8, rest, "jdk")) {
        rest = rest["jdk".len..];
    } else {
        return null;
    }
    // Legacy versioning: 1.8 means major version 8.
    if (std.mem.startsWith(u8, rest, "1.")) {
        rest = rest["1.".len..];
    }
    const end = std.mem.indexOfAny(u8, rest, "._-+") orelse rest.len;
    if (end == 0) return null;
    return std.fmt.parseInt(u32, rest[0..end], 10) catch null;
}

// A JDK home is usable when it ships jni.h and a 64-bit HotSpot layout.
// The 64-bit check looks for the server VM directory (bin/server on
// Windows, lib/server elsewhere): 32-bit installs ship only a client VM,
// and a 32-bit JVM cannot load the 64-bit ZYGOS library, so such installs
// are rejected even when PATH or JAVA_HOME points at them.
fn probeJdkHome(b: *std.Build, home: []const u8) ?Jdk {
    if (std.mem.indexOf(u8, home, "Program Files (x86)") != null) return null;
    if (!pathExists(b, b.pathJoin(&.{ home, "include", "jni.h" }))) return null;
    const has_server_vm = pathExists(b, b.pathJoin(&.{ home, "bin", "server" })) or
        pathExists(b, b.pathJoin(&.{ home, "lib", "server" }));
    if (!has_server_vm) return null;
    const base = std.fs.path.basename(home);
    return .{
        .home = home,
        .major = parseMajorVersion(base) orelse 0,
        .source = "probe",
    };
}

fn probeRoot(b: *std.Build, root: []const u8, best: *?Jdk) void {
    var dir = std.Io.Dir.openDirAbsolute(b.graph.io, root, .{ .iterate = true }) catch return;
    defer dir.close(b.graph.io);
    var it = dir.iterate();
    while (it.next(b.graph.io) catch null) |entry| {
        if (entry.kind != .directory and entry.kind != .sym_link) continue;
        if (!std.mem.startsWith(u8, entry.name, "jdk")) continue;
        const home = b.pathJoin(&.{ root, entry.name });
        const jdk = probeJdkHome(b, home) orelse continue;
        const better = if (best.*) |current|
            jdk.major > current.major or
                (jdk.major == current.major and std.mem.order(u8, home, current.home) == .gt)
        else
            true;
        if (better) {
            best.* = .{ .home = home, .major = jdk.major, .source = "probed install locations" };
        }
    }
}

// Detection order: an explicit -Djdk option wins, then well-known
// install locations (highest version first), then JAVA_HOME. The java
// executable on PATH is never consulted: on the development machine it
// is a 32-bit JRE that cannot load the 64-bit library.
fn detectJdk(b: *std.Build) ?Jdk {
    if (b.option([]const u8, "jdk", "Path to a JDK home for the Java JNI bridge (default: auto-detect)")) |jdk_opt| {
        if (probeJdkHome(b, jdk_opt)) |jdk| {
            return .{ .home = jdk.home, .major = jdk.major, .source = "-Djdk option" };
        }
        std.debug.print("java-jni: -Djdk path '{s}' is not a usable 64-bit JDK (needs include/jni.h and a server VM); falling back to auto-detection\n", .{jdk_opt});
    }

    const roots: []const []const u8 = if (b.graph.host.result.os.tag == .windows) &.{
        "C:\\Program Files\\Eclipse Adoptium",
        "C:\\Program Files\\Microsoft",
        "C:\\Program Files\\Java",
        "C:\\Program Files\\Amazon Corretto",
    } else &.{ "/usr/lib/jvm", "/opt/java" };
    var best: ?Jdk = null;
    for (roots) |root| probeRoot(b, root, &best);
    if (best) |jdk| return jdk;

    if (b.graph.environ_map.get("JAVA_HOME")) |java_home| {
        if (probeJdkHome(b, java_home)) |jdk| {
            return .{ .home = jdk.home, .major = jdk.major, .source = "JAVA_HOME" };
        }
    }
    return null;
}

pub fn registerJavaBridge(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    shared_lib: *std.Build.Step.Compile,
    shared_install: *std.Build.Step.InstallArtifact,
    host_release_strip: bool,
    test_step: *std.Build.Step,
) void {
    const jdk = detectJdk(b) orelse {
        std.debug.print("java-jni: SKIPPED - no usable 64-bit JDK found (searched the -Djdk option, known install locations and JAVA_HOME); zygos_jni.dll is not built\n", .{});
        return;
    };
    std.debug.print("java-jni: using JDK {d} at '{s}' (source: {s})\n", .{ jdk.major, jdk.home, jdk.source });

    const jni_lib = b.addLibrary(.{
        .name = "zygos_jni",
        .linkage = .dynamic,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .strip = if (host_release_strip) true else null,
        }),
    });
    jni_lib.root_module.addCSourceFiles(.{
        .files = &.{ "c_api/zygos.c", "c_api/zygos_jni.c" },
        .flags = &.{},
    });
    jni_lib.root_module.addIncludePath(.{ .cwd_relative = b.pathJoin(&.{ jdk.home, "include" }) });
    const platform_include = switch (b.graph.host.result.os.tag) {
        .windows => "win32",
        .macos => "darwin",
        else => "linux",
    };
    jni_lib.root_module.addIncludePath(.{ .cwd_relative = b.pathJoin(&.{ jdk.home, "include", platform_include }) });
    jni_lib.root_module.linkLibrary(shared_lib);
    jni_lib.root_module.link_libc = true;
    // The JNI library depends on the sibling zygos library installed
    // next to it. Windows finds a DLL's dependencies beside the DLL
    // on its own, but ELF loaders do not search the directory of the
    // library being loaded, so on Linux the sibling libzygos.so is
    // not found unless LD_LIBRARY_PATH points at the install
    // directory. Record an origin-relative runpath so the sibling is
    // always found next to the JNI library itself; Mach-O spells the
    // same idea @loader_path.
    switch (target.result.os.tag) {
        .windows => {},
        .macos => jni_lib.root_module.addRPathSpecial("@loader_path"),
        else => jni_lib.root_module.addRPathSpecial("$ORIGIN"),
    }
    const jni_install = b.addInstallArtifact(jni_lib, .{});
    b.getInstallStep().dependOn(&jni_install.step);

    // End-to-end smoke test: compile the Java binding and the smoke
    // program with the detected JDK, then run the program against the
    // installed DLLs. The Java process exits non-zero on any mismatch,
    // so this step fails whenever the bridge is missing or broken. The
    // JDK executables are invoked by absolute path on purpose: the java
    // on PATH is not trusted (it may be a 32-bit JRE).
    const exe_suffix: []const u8 = if (b.graph.host.result.os.tag == .windows) ".exe" else "";
    const javac_exe = b.pathJoin(&.{ jdk.home, "bin", b.fmt("javac{s}", .{exe_suffix}) });
    const java_exe = b.pathJoin(&.{ jdk.home, "bin", b.fmt("java{s}", .{exe_suffix}) });

    const javac = b.addSystemCommand(&.{javac_exe});
    javac.addArg("-d");
    const classes_dir = javac.addOutputDirectoryArg("classes");
    javac.addFileArg(b.path("bindings/java/com/zygos/ZygosRuntime.java"));
    javac.addFileArg(b.path("tests/java/ZygosRuntimeSmokeTest.java"));

    // System.load requires an absolute path, so the library path is
    // built from the build root. This assumes the default install
    // prefix (zig-out), which is what the project test suite uses.
    // The installed directory and file name follow the target OS:
    // the installer places dynamic libraries in bin/ on Windows and
    // in lib/ elsewhere, and the file name carries the platform
    // prefix and suffix (zygos_jni.dll on Windows, libzygos_jni.so
    // on Linux, libzygos_jni.dylib on macOS). Hardcoding the Windows
    // spelling made this step fail with FileNotFound on Linux.
    const bin_dir: std.Build.LazyPath = .{ .relative = .{ .base = .install_bin } };
    const lib_dir_name: []const u8 = if (target.result.os.tag == .windows) "bin" else "lib";
    const lib_file_name = b.fmt("{s}zygos_jni{s}", .{ target.result.libPrefix(), target.result.dynamicLibSuffix() });
    const dll_abs = b.pathJoin(&.{ b.root.root_dir.path orelse ".", "zig-out", lib_dir_name, lib_file_name });
    const run_smoke = b.addSystemCommand(&.{java_exe});
    run_smoke.addArg(b.fmt("-Dzygos.library.path={s}", .{dll_abs}));
    run_smoke.addArg("-cp");
    run_smoke.addDirectoryArg(classes_dir);
    run_smoke.addArg("ZygosRuntimeSmokeTest");
    run_smoke.setCwd(bin_dir);
    run_smoke.step.dependOn(&jni_install.step);
    run_smoke.step.dependOn(&shared_install.step);

    const java_jni_step = b.step("java-jni-test", "Run the Java JNI bridge end-to-end smoke test");
    java_jni_step.dependOn(&run_smoke.step);
    test_step.dependOn(&run_smoke.step);
}
