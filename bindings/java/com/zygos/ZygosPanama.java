package com.zygos;

import java.lang.foreign.*;
import java.lang.invoke.MethodHandle;
import java.nio.charset.StandardCharsets;
import java.nio.file.Path;
import java.util.Objects;

/**
 * ZYGOS Java 22+ Foreign Function & Memory (FFM) API Bindings (Project Panama).
 * Pure Java, zero-JNI direct native invocations over src/zygos.h.
 * (C) 2026 ZYGOS Contributors - MIT License
 */
public final class ZygosPanama implements AutoCloseable {
    public static final int ZYGOS_SUCCESS = 0;
    public static final int ZYGOS_VAL_I32 = 0;
    public static final int ZYGOS_VAL_I64 = 1;
    public static final int ZYGOS_VAL_F32 = 2;
    public static final int ZYGOS_VAL_F64 = 3;

    public static final StructLayout ZYGOS_VALUE_LAYOUT = MemoryLayout.structLayout(
        ValueLayout.JAVA_INT.withName("kind"),
        MemoryLayout.paddingLayout(4),
        ValueLayout.JAVA_LONG.withName("val")
    );

    private static final long VAL_KIND_OFFSET = 0;
    private static final long VAL_PAYLOAD_OFFSET = 8;

    private static final Linker LINKER = Linker.nativeLinker();
    private final Arena arena;
    private final SymbolLookup lookup;

    private final MethodHandle zygosVersionHandle;
    private final MethodHandle zygosStoreInitHandle;
    private final MethodHandle zygosStoreDeinitHandle;
    private final MethodHandle zygosLinkerInitHandle;
    private final MethodHandle zygosLinkerDeinitHandle;
    private final MethodHandle zygosModuleDecodeHandle;
    private final MethodHandle zygosModuleDeinitHandle;
    private final MethodHandle zygosInstantiateHandle;
    private final MethodHandle zygosInstanceDeinitHandle;
    private final MethodHandle zygosInvokeByNameHandle;
    private final MethodHandle zygosInstanceGetMemoryHandle;
    private final MethodHandle zygosGetHostExceptionHandle;
    private final MethodHandle zygosClearHostExceptionHandle;

    private MemorySegment storeSegment;
    private boolean closed = false;

    public ZygosPanama() {
        this(null);
    }

    public ZygosPanama(Path libraryPath) {
        this.arena = Arena.ofShared();
        try {
            if (libraryPath != null) {
                this.lookup = SymbolLookup.libraryLookup(libraryPath, this.arena);
            } else {
                this.lookup = SymbolLookup.loaderLookup().or(LINKER.defaultLookup());
            }

            this.zygosVersionHandle = findHandle("zygos_version", FunctionDescriptor.of(ValueLayout.JAVA_INT));
            this.zygosStoreInitHandle = findHandle("zygos_store_init", FunctionDescriptor.of(ValueLayout.ADDRESS));
            this.zygosStoreDeinitHandle = findHandle("zygos_store_deinit", FunctionDescriptor.ofVoid(ValueLayout.ADDRESS));
            this.zygosLinkerInitHandle = findHandle("zygos_linker_init", FunctionDescriptor.of(ValueLayout.ADDRESS));
            this.zygosLinkerDeinitHandle = findHandle("zygos_linker_deinit", FunctionDescriptor.ofVoid(ValueLayout.ADDRESS));
            this.zygosModuleDecodeHandle = findHandle("zygos_module_decode", FunctionDescriptor.of(
                ValueLayout.JAVA_INT, ValueLayout.ADDRESS, ValueLayout.JAVA_LONG, ValueLayout.ADDRESS
            ));
            this.zygosModuleDeinitHandle = findHandle("zygos_module_deinit", FunctionDescriptor.ofVoid(ValueLayout.ADDRESS));
            this.zygosInstantiateHandle = findHandle("zygos_instantiate", FunctionDescriptor.of(
                ValueLayout.JAVA_INT, ValueLayout.ADDRESS, ValueLayout.ADDRESS, ValueLayout.ADDRESS, ValueLayout.ADDRESS
            ));
            this.zygosInstanceDeinitHandle = findHandle("zygos_instance_deinit", FunctionDescriptor.ofVoid(ValueLayout.ADDRESS));
            this.zygosInvokeByNameHandle = findHandle("zygos_invoke_by_name", FunctionDescriptor.of(
                ValueLayout.JAVA_INT,
                ValueLayout.ADDRESS, ValueLayout.ADDRESS, ValueLayout.ADDRESS,
                ValueLayout.ADDRESS, ValueLayout.JAVA_INT,
                ValueLayout.ADDRESS, ValueLayout.JAVA_INT,
                ValueLayout.ADDRESS
            ));
            this.zygosInstanceGetMemoryHandle = findHandle("zygos_instance_get_memory", FunctionDescriptor.of(
                ValueLayout.ADDRESS, ValueLayout.ADDRESS, ValueLayout.ADDRESS, ValueLayout.ADDRESS
            ));
            this.zygosGetHostExceptionHandle = findHandle("zygos_get_host_exception", FunctionDescriptor.of(
                ValueLayout.ADDRESS, ValueLayout.ADDRESS, ValueLayout.ADDRESS
            ));
            this.zygosClearHostExceptionHandle = findHandle("zygos_clear_host_exception", FunctionDescriptor.ofVoid(ValueLayout.ADDRESS));

            this.storeSegment = (MemorySegment) this.zygosStoreInitHandle.invokeExact();
            if (this.storeSegment == null || this.storeSegment.equals(MemorySegment.NULL)) {
                throw new IllegalStateException("zygos_store_init returned NULL");
            }
        } catch (Throwable t) {
            this.arena.close();
            if (t instanceof RuntimeException re) {
                throw re;
            }
            if (t instanceof Error err) {
                throw err;
            }
            throw new RuntimeException("Failed to initialize ZygosPanama via Panama FFM", t);
        }
    }

    private MethodHandle findHandle(String name, FunctionDescriptor descriptor) {
        return lookup.find(name)
            .map(addr -> LINKER.downcallHandle(addr, descriptor))
            .orElseThrow(() -> new UnsatisfiedLinkError("Symbol not found: " + name));
    }

    public int getVersion() {
        checkNotClosed();
        try {
            return (int) zygosVersionHandle.invokeExact();
        } catch (Throwable t) {
            throw new RuntimeException(t);
        }
    }

    public MemorySegment getStoreSegment() {
        checkNotClosed();
        return storeSegment;
    }

    public MemorySegment createLinker() {
        checkNotClosed();
        try {
            MemorySegment linker = (MemorySegment) zygosLinkerInitHandle.invokeExact();
            if (linker == null || linker.equals(MemorySegment.NULL)) {
                throw new IllegalStateException("zygos_linker_init returned NULL");
            }
            return linker;
        } catch (Throwable t) {
            if (t instanceof RuntimeException re) throw re;
            throw new RuntimeException("Failed to initialize linker", t);
        }
    }

    public void destroyLinker(MemorySegment linkerSegment) {
        Objects.requireNonNull(linkerSegment, "linkerSegment must not be null");
        if (linkerSegment.equals(MemorySegment.NULL)) return;
        try {
            zygosLinkerDeinitHandle.invokeExact(linkerSegment);
        } catch (Throwable t) {
            throw new RuntimeException("Failed to destroy linker", t);
        }
    }

    public MemorySegment decodeModule(byte[] wasmBytes) {
        checkNotClosed();
        Objects.requireNonNull(wasmBytes, "wasmBytes must not be null");
        if (wasmBytes.length == 0) {
            throw new IllegalArgumentException("wasmBytes must not be empty");
        }
        try (Arena callArena = Arena.ofConfined()) {
            MemorySegment bytesSeg = callArena.allocateFrom(ValueLayout.JAVA_BYTE, wasmBytes);
            MemorySegment outMod = callArena.allocate(ValueLayout.ADDRESS);
            int rc = (int) zygosModuleDecodeHandle.invokeExact(bytesSeg, (long) wasmBytes.length, outMod);
            MemorySegment moduleSeg = outMod.get(ValueLayout.ADDRESS, 0);
            if (rc != ZYGOS_SUCCESS || moduleSeg.equals(MemorySegment.NULL)) {
                throw new IllegalStateException("Failed to decode WASM module, error code: " + rc);
            }
            return moduleSeg;
        } catch (Throwable t) {
            if (t instanceof RuntimeException re) throw re;
            throw new RuntimeException("Failed to decode module", t);
        }
    }

    public void destroyModule(MemorySegment moduleSegment) {
        Objects.requireNonNull(moduleSegment, "moduleSegment must not be null");
        if (moduleSegment.equals(MemorySegment.NULL)) return;
        try {
            zygosModuleDeinitHandle.invokeExact(moduleSegment);
        } catch (Throwable t) {
            throw new RuntimeException("Failed to destroy module", t);
        }
    }

    public MemorySegment instantiate(MemorySegment moduleSegment, MemorySegment linkerSegment) {
        checkNotClosed();
        Objects.requireNonNull(moduleSegment, "moduleSegment must not be null");
        Objects.requireNonNull(linkerSegment, "linkerSegment must not be null");
        try (Arena callArena = Arena.ofConfined()) {
            MemorySegment outInst = callArena.allocate(ValueLayout.ADDRESS);
            clearHostException();
            int rc = (int) zygosInstantiateHandle.invokeExact(storeSegment, moduleSegment, linkerSegment, outInst);
            MemorySegment instSeg = outInst.get(ValueLayout.ADDRESS, 0);
            if (rc != ZYGOS_SUCCESS || instSeg.equals(MemorySegment.NULL)) {
                String hostErr = getHostException();
                clearHostException();
                if (hostErr != null) {
                    throw new IllegalStateException("Instantiation failed with host exception: " + hostErr);
                }
                throw new IllegalStateException("Failed to instantiate WASM module, error code: " + rc);
            }
            return instSeg;
        } catch (Throwable t) {
            if (t instanceof RuntimeException re) throw re;
            throw new RuntimeException("Failed to instantiate module", t);
        }
    }

    public void destroyInstance(MemorySegment instanceSegment) {
        Objects.requireNonNull(instanceSegment, "instanceSegment must not be null");
        if (instanceSegment.equals(MemorySegment.NULL)) return;
        try {
            zygosInstanceDeinitHandle.invokeExact(instanceSegment);
        } catch (Throwable t) {
            throw new RuntimeException("Failed to destroy instance", t);
        }
    }

    public int invokeByNameI32(MemorySegment instanceSegment, String funcName, int... args) {
        checkNotClosed();
        Objects.requireNonNull(instanceSegment, "instanceSegment must not be null");
        Objects.requireNonNull(funcName, "funcName must not be null");
        try (Arena callArena = Arena.ofConfined()) {
            MemorySegment nameSeg = callArena.allocateFrom(funcName, StandardCharsets.UTF_8);
            MemorySegment argsSeg = args.length > 0
                ? callArena.allocate(ZYGOS_VALUE_LAYOUT, args.length)
                : MemorySegment.NULL;

            long stride = ZYGOS_VALUE_LAYOUT.byteSize();
            for (int i = 0; i < args.length; i++) {
                long base = i * stride;
                argsSeg.set(ValueLayout.JAVA_INT, base + VAL_KIND_OFFSET, ZYGOS_VAL_I32);
                argsSeg.set(ValueLayout.JAVA_INT, base + VAL_PAYLOAD_OFFSET, args[i]);
            }

            MemorySegment resSeg = callArena.allocate(ZYGOS_VALUE_LAYOUT);
            MemorySegment outLenSeg = callArena.allocate(ValueLayout.JAVA_LONG);

            clearHostException();
            int rc = (int) zygosInvokeByNameHandle.invokeExact(
                storeSegment, instanceSegment, nameSeg,
                argsSeg, args.length,
                resSeg, 1,
                outLenSeg
            );

            if (rc != ZYGOS_SUCCESS) {
                String hostErr = getHostException();
                clearHostException();
                if (hostErr != null) {
                    throw new RuntimeException("Invocation failed with host exception: " + hostErr);
                }
                throw new RuntimeException("Invocation of '" + funcName + "' failed with error code: " + rc);
            }

            long outLen = outLenSeg.get(ValueLayout.JAVA_LONG, 0);
            if (outLen == 0) {
                throw new IllegalStateException("WASM function '" + funcName + "' returned void, expected i32");
            }
            int kind = resSeg.get(ValueLayout.JAVA_INT, VAL_KIND_OFFSET);
            if (kind != ZYGOS_VAL_I32) {
                throw new IllegalStateException("WASM function '" + funcName + "' return kind mismatch: " + kind);
            }
            return resSeg.get(ValueLayout.JAVA_INT, VAL_PAYLOAD_OFFSET);
        } catch (Throwable t) {
            if (t instanceof RuntimeException re) throw re;
            throw new RuntimeException("Failed to invoke '" + funcName + "'", t);
        }
    }

    public MemorySegment getMemory(MemorySegment instanceSegment) {
        checkNotClosed();
        Objects.requireNonNull(instanceSegment, "instanceSegment must not be null");
        try (Arena callArena = Arena.ofConfined()) {
            MemorySegment outSizeSeg = callArena.allocate(ValueLayout.JAVA_LONG);
            MemorySegment ptr = (MemorySegment) zygosInstanceGetMemoryHandle.invokeExact(storeSegment, instanceSegment, outSizeSeg);
            long byteSize = outSizeSeg.get(ValueLayout.JAVA_LONG, 0);
            if (ptr == null || ptr.equals(MemorySegment.NULL) || byteSize <= 0) {
                return MemorySegment.NULL;
            }
            return ptr.reinterpret(byteSize, this.arena, null);
        } catch (Throwable t) {
            if (t instanceof RuntimeException re) throw re;
            throw new RuntimeException("Failed to access instance linear memory", t);
        }
    }

    public String getHostException() {
        checkNotClosed();
        try (Arena callArena = Arena.ofConfined()) {
            MemorySegment outLenSeg = callArena.allocate(ValueLayout.JAVA_LONG);
            MemorySegment ptr = (MemorySegment) zygosGetHostExceptionHandle.invokeExact(storeSegment, outLenSeg);
            long len = outLenSeg.get(ValueLayout.JAVA_LONG, 0);
            if (ptr == null || ptr.equals(MemorySegment.NULL) || len <= 0) {
                return null;
            }
            byte[] bytes = ptr.reinterpret(len, callArena, null).toArray(ValueLayout.JAVA_BYTE);
            return new String(bytes, StandardCharsets.UTF_8);
        } catch (Throwable t) {
            throw new RuntimeException("Failed to read host exception", t);
        }
    }

    public void clearHostException() {
        checkNotClosed();
        try {
            zygosClearHostExceptionHandle.invokeExact(storeSegment);
        } catch (Throwable t) {
            throw new RuntimeException("Failed to clear host exception", t);
        }
    }

    @Override
    public synchronized void close() {
        if (!closed) {
            if (storeSegment != null && !storeSegment.equals(MemorySegment.NULL)) {
                try {
                    zygosStoreDeinitHandle.invokeExact(storeSegment);
                } catch (Throwable ignored) {
                }
                storeSegment = MemorySegment.NULL;
            }
            arena.close();
            closed = true;
        }
    }

    private void checkNotClosed() {
        if (closed) {
            throw new IllegalStateException("ZygosPanama instance is closed.");
        }
    }
}
