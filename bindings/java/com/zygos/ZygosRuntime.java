package com.zygos;

import java.util.Objects;

/**
 * ZYGOS WebAssembly Virtual Machine Java SDK.
 * High-performance enterprise runtime bindings with AutoCloseable support.
 * (C) 2026 ZYGOS Contributors - MIT License
 */
public class ZygosRuntime implements AutoCloseable {
    private static volatile boolean nativeLibraryLoaded = false;
    private static volatile Throwable loadError = null;

    static {
        String customPath = System.getProperty("zygos.library.path");
        if (customPath != null && !customPath.isEmpty()) {
            try {
                System.load(customPath);
                nativeLibraryLoaded = true;
            } catch (UnsatisfiedLinkError customErr) {
                loadError = customErr;
                nativeLibraryLoaded = false;
            }
        } else {
            try {
                System.loadLibrary("zygos_jni");
                nativeLibraryLoaded = true;
            } catch (UnsatisfiedLinkError jniErr) {
                try {
                    System.loadLibrary("zygos");
                    nativeLibraryLoaded = true;
                } catch (UnsatisfiedLinkError baseErr) {
                    loadError = jniErr;
                    nativeLibraryLoaded = false;
                }
            }
        }
    }

    private long enginePtr;
    private long storePtr;
    private boolean closed = false;

    public ZygosRuntime() {
        if (!nativeLibraryLoaded) {
            UnsatisfiedLinkError err = new UnsatisfiedLinkError(
                "Failed to load native library 'zygos' (set java.library.path or -Dzygos.library.path)."
            );
            if (loadError != null) {
                err.initCause(loadError);
            }
            throw err;
        }
        this.enginePtr = nativeEngineNew();
        if (this.enginePtr == 0) {
            throw new IllegalStateException("Failed to initialize ZYGOS Native Engine.");
        }
        try {
            this.storePtr = nativeStoreNew(this.enginePtr);
            if (this.storePtr == 0) {
                throw new IllegalStateException("Failed to initialize ZYGOS Native Store.");
            }
        } catch (Throwable t) {
            nativeEngineFree(this.enginePtr);
            this.enginePtr = 0;
            throw t;
        }
    }

    public long getEnginePtr() {
        checkNotClosed();
        return enginePtr;
    }

    public boolean isClosed() {
        return closed;
    }

    /**
     * Instantiates a WebAssembly module from byte array.
     * @param wasmBytes WebAssembly binary bytecode.
     * @return Managed Instance.
     */
    public Instance instantiate(byte[] wasmBytes) {
        checkNotClosed();
        Objects.requireNonNull(wasmBytes, "wasmBytes must not be null");
        if (wasmBytes.length == 0) {
            throw new IllegalArgumentException("wasmBytes must not be empty");
        }

        long instancePtr = nativeInstanceInstantiate(this.storePtr, wasmBytes);
        if (instancePtr == 0) {
            throw new RuntimeException("Failed to decode or instantiate WebAssembly module.");
        }
        return new Instance(this, instancePtr);
    }

    @Override
    public synchronized void close() {
        if (!closed) {
            if (storePtr != 0) {
                nativeStoreFree(storePtr);
                storePtr = 0;
            }
            if (enginePtr != 0) {
                nativeEngineFree(enginePtr);
                enginePtr = 0;
            }
            closed = true;
        }
    }

    private void checkNotClosed() {
        if (closed) {
            throw new IllegalStateException("ZygosRuntime is already closed.");
        }
    }

    /**
     * Managed WebAssembly Instance.
     */
    public static class Instance implements AutoCloseable {
        private final ZygosRuntime runtime;
        private long instancePtr;
        private boolean closed = false;

        private Instance(ZygosRuntime runtime, long instancePtr) {
            this.runtime = runtime;
            this.instancePtr = instancePtr;
        }

        /**
         * Invokes an exported WebAssembly function accepting any number of i32 arguments.
         * @param funcName Name of exported function.
         * @param args Variable i32 arguments.
         * @return Return value as i32.
         */
        public int invokeI32(String funcName, int... args) {
            checkNotClosed();
            Objects.requireNonNull(funcName, "funcName must not be null");
            Objects.requireNonNull(args, "args must not be null");
            return nativeInstanceInvokeI32(this.instancePtr, funcName, args);
        }

        @Override
        public synchronized void close() {
            if (!closed) {
                if (instancePtr != 0) {
                    nativeInstanceFree(instancePtr);
                    instancePtr = 0;
                }
                closed = true;
            }
        }

        private void checkNotClosed() {
            if (closed) {
                throw new IllegalStateException("Instance is already closed.");
            }
            if (runtime.isClosed()) {
                throw new IllegalStateException("Parent ZygosRuntime is already closed.");
            }
        }
    }

    // Native FFI declarations
    private static native long nativeEngineNew();
    private static native void nativeEngineFree(long ptr);
    private static native long nativeStoreNew(long enginePtr);
    private static native void nativeStoreFree(long storePtr);
    private static native long nativeInstanceInstantiate(long storePtr, byte[] wasmBytes);
    private static native int nativeInstanceInvokeI32(long instancePtr, String funcName, int[] args);
    private static native void nativeInstanceFree(long instancePtr);
}
