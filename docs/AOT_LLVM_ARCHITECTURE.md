# ZYGOS AOT & LLVM Tier 3 Architecture

This document describes the Ahead-of-Time (AOT), binary image, cryptographic caching, LLVM Tier 3 optimization, and Lazy JIT subsystems implemented in ZYGOS.

---

## 1. Zero-Copy `.zygos_mod` Binary Image (`src/aot/binary_image.zig`, `src/aot/loader.zig`)

`.zygos_mod` is ZYGOS's pre-decoded binary module format designed to eliminate WebAssembly LEB128 decoding and bytecode validation overhead at startup.

### On-Disk Layout (`ZygosBinaryHeader`, 36 bytes)

| Offset | Size | Field | Description |
| --- | --- | --- | --- |
| `0` | `8` | `magic` | Fixed magic `"ZYGOSMOD"` |
| `8` | `4` | `version` | Format version (`2`, little-endian) |
| `12` | `4` | `checksum` | CRC-32 of the serialized payload (`data[36..]`) |
| `16` | `4` | `module_flags` | Bit `0`: has `start`; Bit `1`: has `data_count` |
| `20` | `4` | `func_count` | Number of local function bodies |
| `24` | `4` | `type_count` | Number of composite types |
| `28` | `4` | `memory_count` | Number of linear memories |
| `32` | `4` | `table_count` | Number of tables |

### Zero-Copy Mapping (`MappedFile` & `MappedBinaryImage`)

- **POSIX**: maps the file directly with `PROT_READ` and `MAP_SHARED` (`std.posix.mmap`), up to `MAX_IMAGE_BYTES` (256 MiB).
- **Windows**: maps the file with `CreateFileMappingA` (`PAGE_READONLY`) and `MapViewOfFile` (`FILE_MAP_READ`).
- **Slice aliasing**: in `zero_copy = true` mode (`BinaryImageLoader.mapBinaryImageZeroCopy` / `mapBinaryImageZeroCopyExt`), function bytecodes, active/passive data segment payloads, init expressions, and import/export strings point directly into the OS-mapped read-only view without heap allocation or copying. `MappedBinaryImage.containsPtr` verifies pointer residency inside the mapping.
- **Verification modes**:
  - `mapBinaryImageZeroCopy(allocator, path)` (default) verifies the full payload CRC-32 before parsing sections.
  - `mapBinaryImageZeroCopyExt(allocator, path, false)` (`AotModuleLoader.loadZeroCopyModuleExt`) skips O(N) CRC-32 hashing for pre-verified trusted images while enforcing O(1) checks on `magic`, `version`, header bounds, and per-section lengths.
- **CLI auto-detection (`src/main.zig`)**: `zygos run <file>` detects `.zygos_mod` either by filename suffix or by peeking the 8-byte `"ZYGOSMOD"` magic header and maps the module directly via `mapBinaryImageZeroCopy`, bypassing `parseAndValidate`.

---

## 2. Ed25519 Signed AOT Cache & Artifact Envelopes

ZYGOS enforces cryptographic authenticity and CPU ISA compatibility on all cached and AOT-compiled native artifacts.

### Local Content-Keyed `.zaot` Cache (`src/aot/compilation_cache.zig`)

- **Cache Key**: SHA-256 hex digest mixing `CACHE_SCHEMA_TAG` (`"zygos-aot-cache-v2"`), target architecture, OS tag, `cpu.getFingerprint()`, and Wasm bytes.
- **Envelope (`104`-byte header)**:
  - `[0..32)`: Ed25519 public key
  - `[32..96)`: Ed25519 signature over payload
  - `[96..104)`: Little-endian `u64` payload length
  - `[104..)`: Serialized `AotInstance` payload (CPU fingerprint, `ExecutableMemory` code bytes, GOT offset, import count, function offsets)
- **Write atomicity**: writes to a random temporary file (`{key}.tmp.{rand}`) and atomically renames to `{key}.zaot`.
- **Zero-trust verification**: `fetchFromCacheMmap` memory-maps the `.zaot` file, checks `pub_key == trusted_public_key` (`error.UntrustedPublicKey`), verifies the Ed25519 signature (`error.SignatureVerificationFailed`), and validates CPU architecture/feature masks before mapping RX pages.

### Distributed Cache & Signed LLVM Shared Libraries (`src/aot/dist_cache.zig`, `src/aot/llvm_instance.zig`)

- `DistributedCompileCache` fetches and uploads the same 104-byte Ed25519-signed envelope over `http://` or `file://` endpoints.
- `LlvmCodegen.compileModuleWithConfig` compiles Wasm modules to native shared libraries (`.dll` / `.so` / `.dylib`) and wraps them in the 104-byte Ed25519-signed envelope. `loadSignedModule` verifies the signature prior to writing a temporary shared library and loading `fn_{idx}` symbols via `DynLib`.

---

## 3. `VmContext` ABI & Dynamic Import Auto-Relocation

Every Tier 3 LLVM-compiled function and native AOT function receives `*VmContext` (`src/aot.zig`) as hidden argument 0 (`rcx` on Windows x64, `rdi` on SysV x64, `x0` on AArch64):

```zig
pub const VmContext = extern struct {
    memory_base: ?[*]u8,                              // field 0 (offset 0)
    memory_size: usize,                                // field 1 (offset 8)
    globals: ?[*]i64,                                  // field 2 (offset 16)
    epoch_ptr: ?*align(8) const volatile u64,          // field 3 (offset 24)
    epoch_deadline: u64,                               // field 4 (offset 32)
    stack_depth: usize,                                // field 5 (offset 40)
    imported_funcs: ?[*]const *const anyopaque,        // field 6 (offset 48)
    trap_oob_ptr: *const fn (?*anyopaque) callconv(.c) void,
    trap_epoch_ptr: *const fn (?*anyopaque) callconv(.c) void,
    trap_stack_ptr: *const fn (?*anyopaque) callconv(.c) void,
    memory_grow_ptr: ?*const fn (*VmContext, u32) callconv(.c) i32,
    memory_max_pages: u32,
    memory_mutex: u32,
    retired_allocs: ?*anyopaque,
    owns_current_memory: u32,
    tls_base_ptr: [*]u8,
    tls_store: ?*anyopaque,
    tls_instance: ?*anyopaque,
};
```

### Dynamic Import Auto-Relocation (`src/jit/dispatcher/bg_artifacts.zig`, `src/aot/llvm_emit_calls.zig`)

- `llvm_emit_calls.emitCall` lowers imported calls (`target_idx < imported_funcs`) by loading `vmctx.imported_funcs[target_idx]` (field 6) and invoking it with `callconv(.c)` passing `(vmctx, arg0, arg1, ...)`.
- `buildLlvmImportRelocations(allocator, store, mod)` resolves `store.active_instance.func_addrs[0..imported_count]` and emits native x86_64 C-ABI bridge stubs (`appendLlvmImportTrampolineStub`) into an RX `JitMemory` buffer.
- Each bridge stub captures incoming GP (`gp[0..6]`), XMM (`fp[0..8]`), and stack arguments into `LlvmImportFrame` and invokes `llvmImportBridgeCallback`, which dispatches:
  - Raw host `c_func` functions via `AotInstance.invokeNativeAbi` (stripping the hidden `vmctx` argument), or
  - Zig `HostFn` / WASI / cross-module `.wasm` functions via `vm.invokeFunction`.
- `Tier3BridgeEntry` / `Tier3BridgeMeta` own the relocation table across Tier 3 OSR escalation (`dispatchOptimizeLlvm`), and `jitContextToVmContextWithImports` wires `vmctx.imported_funcs` automatically.

---

## 4. LLVM Tier 3 Pipeline (`src/aot/llvm_tier3.zig`, `src/aot/llvm_codegen.zig`, `src/aot/llvm_emit.zig`)

1. **CFG & SSA Fence Elision**: `LlvmCodegen.emitWasmModuleIntoLlvm` builds the CFG via `jit_impl.buildCfg`, converts fence-bearing blocks to SSA, and calls `llvm_emit_calls.elideCfgRedundantFences` to eliminate dominated redundant `atomic.fence` instructions before IR generation.
2. **PGO (`!prof` Metadata)**: `PgoExecutionStats` aggregates runtime branch counts recorded by `PgoProfiler` (keyed by `(func_idx << 32) | wasm_pc` or block ID) and emits LLVM `!prof` `"branch_weights"` metadata on `LLVMBuildCondBr` instructions.
3. **Floating-Point & FMA NaN Canonicalization**:
   - Runtime helper `canonicalizeNanFma(val: f64)` uses `@mulAdd(f64, val, 1.0, 0.0)` (lowering to hardware FMA when `+fma` is enabled) and normalizes any NaN to W3C canonical quiet NaN `0x7FF8000000000000`.
   - LLVM IR emission provides `canonicalizeFloat`, `emitFmaCanonicalized`, and `canonicalizeFloatFma` using `llvm.fma.f32` / `llvm.fma.f64` and `LLVMRealUNE` + `LLVMBuildSelect` to enforce deterministic Wasm NaN semantics when `canonicalize_nan = true`.
4. **Target Tuning & PassBuilder**: `LlvmTier3Engine.configureTargetTriple` detects host triple, CPU (`native` or `x86-64-v3`/`generic`), and SIMD/FMA extensions (`+avx512f`, `+avx2,+fma`, `+neon,+sve2`), driving LLVM's `LLVMRunPasses("default<O3>")` with loop vectorization, SLP vectorization, loop unrolling, and O3 inlining (`inliner_threshold = 275`).
5. **Component Model Inter-Module LTO**:
   - `ComponentRegistry.optimizeNestedModulesLto` / `compileComponentLto` (`src/component/registry.zig`), `ComponentModel.optimizeNestedModulesLto` / `compileComponentLto` (`src/component/model.zig`), and `LlvmTier3Engine.compileComponentLto` collect core `.wasm` modules and link them in a single LLVM context via `LLVMLinkModules2`.
   - When `modules.len > 1`, `lto_cross_module` exports `zygos_wasm_export_<name>` symbols so cross-module calls inline across module boundaries during O3 LTO. When built without `-Dllvm=true`, these entry points return `error.LlvmBackendUnavailable`.

---

## 5. Lazy On-Demand JIT (`src/jit/lazy_jit.zig`)

`compileModuleJitLazy` (accessible via CLI `zygos run --lazy-jit` or `zygos.jit.impl.call_bridge.compileModuleJitLazy`) defers baseline machine code generation until a function's first invocation:

1. **Initialization**: allocates per-function atomic slots (`jit_code_ptrs[func_idx]`) initialized to compact per-function trampoline stubs emitted inside `JitSlabAllocator` (`emitLazyTrampolineStub`).
2. **Fast Path**: loads `jit_code_ptrs[func_idx]`. If it no longer equals `stub_addr`, the stub tail-jumps directly to the compiled function without touching the stack or registers.
3. **Slow Path (`lazyCompileStubTrampoline`)**:
   - **x86_64 Windows x64**: saves `rcx, rdx, r8, r9` and `xmm0..xmm3` (`movdqu`, 128-bit safe for `f32`/`f64`/`v128`), aligns stack to 16 bytes with 32-byte shadow space, calls `lazyCompileStubTrampoline(dispatcher, func_idx)`, moves `rax` to `r10`, restores `xmm0..xmm3` and GP registers, and tail-jumps (`jmp r10`).
   - **x86_64 SysV**: saves `rdi, rsi, rdx, rcx, r8, r9` and `xmm0..xmm7` (`movdqu`), aligns stack to 16 bytes, invokes `lazyCompileStubTrampoline`, restores all registers, and tail-jumps (`jmp r10`).
   - **ARM64 (AArch64 AAPCS64)**: starts with `bti c`; fast path compares `x16` (`*slot_addr`) vs `x17` (`stub_addr`) and `br x16`; slow path allocates a 208-byte 16-byte-aligned frame saving `x29, x30`, `x0..x7`, and `q0..q7` (preserving `d0..d7` and SIMD lanes), invokes `lazyCompileStubTrampoline` via `blr x16`, moves `x0` to `x16`, restores `q0..q7`, `x0..x7`, `x29, x30`, and tail-branches with `br x16`.
4. **Publication**: `LazyJitCompiler.compileForDispatcher` compiles the function into `JitSlabAllocator`, patches call sites, installs deopt/OSR metadata, and atomically publishes the compiled address to `jit_code_ptrs[func_idx]` with `.release` ordering so all subsequent calls hit the fast path.
