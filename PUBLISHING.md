# ZYGOS Package Registry & Integration Guide

To import and use **ZYGOS** as a package in other Zig projects (such as plugin engines, host shells, or target runtimes), you can register and pull it via the native Zig package manager.

## Package Manifest Configuration (`build.zig.zon`)

Your `build.zig.zon` should specify the name, version, and the target files/directories to be packed. Here is the official configuration of ZYGOS:

```zig
.{
    .fingerprint = 0x5866a2e75066b66,
    .name = .zygos,
    .version = "0.1.0-dev",
    .minimum_zig_version = "0.17.1",
    .paths = .{
        "build.zig",
        "build.zig.zon",
        "build",
        "src",
        "tools",
        "README.md",
        "LICENSE",
        "LICENSE-APACHE",
        "LICENSE-MIT",
        "GOVERNANCE.md",
        "CONTRIBUTING.md",
        "CHANGELOG.md",
        "SECURITY.md",
        "c_api",
        "crates",
        "benchmarks",
        "rfcs",
    },
}
```

---

## Importing ZYGOS as a Dependency

In your host application's `build.zig.zon`, declare ZYGOS under the `.dependencies` section.

### 1. Using a Git URL or Tarball

```zig
.{
    .name = .my_wasm_host,
    .version = "0.1.0",
    .dependencies = .{
        .zygos = .{
            .url = "https://github.com/zygos-wasm/ZYGOS/archive/refs/tags/v1.0.0.tar.gz",
            .hash = "120ec011120284fc050000000000000000000000000000000000000000000000", // Replace with the actual SHA-256 hash computed by Zig
        },
    },
}
```

To fetch the package and compute the correct hash, run:
```bash
zig build --fetch
```
If the hash is incorrect or missing, Zig will output the expected hash, which you can then copy and paste into your `build.zig.zon`.

### 2. Using the Package Index (e.g. `packages.zig.guide` or `pkg.zig.land`)

Once published to a package registry:
- **`pkg.zig.land`**: Submit the repository URL to `pkg.zig.land`. It will automatically generate a version tag and a lockable SHA-256 hash.
- **`packages.zig.guide`**: Submit a pull request to add `zygos` to the official community packages list.

---

## Linking ZYGOS in `build.zig`

To compile and link ZYGOS into your host application:

```zig
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // 1. Resolve ZYGOS dependency
    const zygos_dep = b.dependency("zygos", .{
        .target = target,
        .optimize = optimize,
    });

    // 2. Obtain the module exposed by ZYGOS
    const zygos_module = zygos_dep.module("zygos");

    // 3. Create your executable/library
    const exe = b.addExecutable(.{
        .name = "wasm_host",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    // 4. Inject ZYGOS module as an import
    exe.root_module.addImport("zygos", zygos_module);

    b.installArtifact(exe);
}
```

In your Zig source code (`src/main.zig`), import it directly:
```zig
const zygos = @import("zygos");
```
