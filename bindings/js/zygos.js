/**
 * ZYGOS JS Bindings - Polyglot WebAssembly Integration Interface
 * Runs the ZYGOS engine compiled to WebAssembly (WASM-in-WASM) in browsers and Node.js.
 */

// Error codes mapped from src/zygos.h
export const ZYgosErrorCode = {
    SUCCESS: 0,
    ERROR_DECODE: 1,
    ERROR_VALIDATE: 2,
    ERROR_INSTANTIATE: 3,
    ERROR_INVOKE: 4,
};

// Value kinds mapped from src/zygos.h (zygos_val_kind)
export const ZYgosValKind = {
    I32: 0,
    I64: 1,
    F32: 2,
    F64: 3,
    EXTERNREF: 4,
    FUNCREF: 5,
};

const ZYGOS_VALUE_SIZE = 16;
const WASM_PAGE_SIZE = 65536;

export class ZYgosRuntime {
    /**
     * @param {WebAssembly.Instance} instance Compiled ZYGOS WebAssembly instance
     */
    constructor(instance) {
        this.instance = instance;
        this.exports = instance.exports;
        this.memory = this.exports.memory;
        this._scratchBase = null;
        this._scratchOffset = 0;
        this._scratchLimit = 0;
    }

    /**
     * Creates a new runtime from the zygos.wasm binary.
     * @param {BufferSource} zygosBinary
     * @param {Object} [importObject]
     * @returns {Promise<ZYgosRuntime>}
     */
    static async load(zygosBinary, importObject = {}) {
        const compiled = zygosBinary instanceof WebAssembly.Module
            ? zygosBinary
            : await WebAssembly.compile(zygosBinary);
        const imports = WebAssembly.Module.imports(compiled);
        const needsWasi = imports.some((imp) => imp.module === "wasi_snapshot_preview1");
        const resolvedImports = { ...importObject };

        if (needsWasi && !resolvedImports.wasi_snapshot_preview1) {
            let wasiImport = null;
            try {
                const { WASI } = await import("node:wasi");
                const wasi = new WASI({ version: "preview1" });
                wasiImport = wasi.wasiImport;
            } catch (_) {
                wasiImport = null;
            }
            if (!wasiImport) {
                throw new Error(
                    "ZYgosRuntime.load: target binary imports wasi_snapshot_preview1; provide importObject.wasi_snapshot_preview1 or run in Node.js with node:wasi support."
                );
            }
            resolvedImports.wasi_snapshot_preview1 = wasiImport;
        }

        const instance = await WebAssembly.instantiate(compiled, resolvedImports);
        return new ZYgosRuntime(instance);
    }

    /**
     * Initializes a new Store (global VM execution context).
     * @returns {number} Pointer to the Store
     */
    createStore() {
        const storePtr = this.exports.zygos_store_init();
        if (!storePtr) throw new Error("Failed to allocate ZYGOS Store");
        return storePtr;
    }

    /**
     * Deinitializes and frees a Store.
     * @param {number} storePtr
     */
    destroyStore(storePtr) {
        if (storePtr) {
            this.exports.zygos_store_deinit(storePtr);
        }
    }

    /**
     * Initializes a new Linker.
     * @returns {number} Pointer to the Linker
     */
    createLinker() {
        const linkerPtr = this.exports.zygos_linker_init();
        if (!linkerPtr) throw new Error("Failed to allocate ZYGOS Linker");
        return linkerPtr;
    }

    /**
     * Deinitializes and frees a Linker.
     * @param {number} linkerPtr
     */
    destroyLinker(linkerPtr) {
        if (linkerPtr) {
            this.exports.zygos_linker_deinit(linkerPtr);
        }
    }

    /**
     * Decodes and validates an input WebAssembly module.
     * @param {Uint8Array} wasmBytecode
     * @returns {number} Pointer to the decoded module
     */
    decodeModule(wasmBytecode) {
        if (!(wasmBytecode instanceof Uint8Array) || wasmBytecode.length === 0) {
            throw new TypeError("wasmBytecode must be a non-empty Uint8Array");
        }
        const size = wasmBytecode.length;
        return this._withScratch(() => {
            const bytesPtr = this._allocScratch(size, 1);
            const outModulePtr = this._allocScratch(4, 4);

            new Uint8Array(this.memory.buffer, bytesPtr, size).set(wasmBytecode);
            new DataView(this.memory.buffer, outModulePtr, 4).setUint32(0, 0, true);

            const err = this.exports.zygos_module_decode(bytesPtr, size, outModulePtr);
            if (err !== ZYgosErrorCode.SUCCESS) {
                throw new Error(`Module decode/validation failed with code ${err}`);
            }

            const modPtr = new DataView(this.memory.buffer, outModulePtr, 4).getUint32(0, true);
            if (!modPtr) {
                throw new Error("zygos_module_decode succeeded but returned a null module pointer");
            }
            return modPtr;
        });
    }

    /**
     * Deinitializes and frees a Module.
     * @param {number} modulePtr
     */
    destroyModule(modulePtr) {
        if (modulePtr) {
            this.exports.zygos_module_deinit(modulePtr);
        }
    }

    /**
     * Instantiates a Module inside a Store.
     * @param {number} storePtr
     * @param {number} modulePtr
     * @param {number} linkerPtr
     * @returns {number} Pointer to the created Instance
     */
    instantiate(storePtr, modulePtr, linkerPtr) {
        return this._withScratch(() => {
            const outInstPtr = this._allocScratch(4, 4);
            new DataView(this.memory.buffer, outInstPtr, 4).setUint32(0, 0, true);

            const err = this.exports.zygos_instantiate(storePtr, modulePtr, linkerPtr, outInstPtr);
            if (err !== ZYgosErrorCode.SUCCESS) {
                const hostErr = this.getHostException(storePtr);
                if (hostErr) {
                    this.clearHostException(storePtr);
                    throw new Error(`Instantiation failed with host exception: ${hostErr} (code ${err})`);
                }
                throw new Error(`Module instantiation failed with code ${err}`);
            }

            const instPtr = new DataView(this.memory.buffer, outInstPtr, 4).getUint32(0, true);
            if (!instPtr) {
                throw new Error("zygos_instantiate succeeded but returned a null instance pointer");
            }
            return instPtr;
        });
    }

    /**
     * Deinitializes and frees an Instance.
     * @param {number} instancePtr
     */
    destroyInstance(instancePtr) {
        if (instancePtr) {
            this.exports.zygos_instance_deinit(instancePtr);
        }
    }

    /**
     * Invokes an exported function on an instance by function index.
     * @param {number} storePtr
     * @param {number} instancePtr
     * @param {number} funcIdx
     * @param {Array<{kind: number, value: number|bigint}>} [jsArgs]
     * @returns {Array<{kind: number, value: number|bigint|null}>}
     */
    invoke(storePtr, instancePtr, funcIdx, jsArgs = []) {
        if (jsArgs.length > 0xFFFFFFFF) {
            throw new RangeError("Argument count exceeds uint32 maximum");
        }
        return this._withScratch(() => {
            const argsLen = jsArgs.length;
            let argsPtr = 0;
            if (argsLen > 0) {
                argsPtr = this._allocScratch(argsLen * ZYGOS_VALUE_SIZE, 8);
                for (let i = 0; i < argsLen; i++) {
                    this._writeVal(argsPtr + i * ZYGOS_VALUE_SIZE, jsArgs[i]);
                }
            }

            const resultsCap = 16;
            const resultsPtr = this._allocScratch(resultsCap * ZYGOS_VALUE_SIZE, 8);
            const outResultsLenPtr = this._allocScratch(4, 4);
            new DataView(this.memory.buffer, outResultsLenPtr, 4).setUint32(0, 0, true);

            this.clearHostException(storePtr);
            const err = this.exports.zygos_invoke(
                storePtr,
                instancePtr,
                funcIdx >>> 0,
                argsPtr,
                argsLen >>> 0,
                resultsPtr,
                resultsCap,
                outResultsLenPtr
            );

            if (err !== ZYgosErrorCode.SUCCESS) {
                const hostErr = this.getHostException(storePtr);
                if (hostErr) {
                    this.clearHostException(storePtr);
                    throw new Error(`Execution failed with host exception: ${hostErr} (code ${err})`);
                }
                throw new Error(`Execution failed with code ${err}`);
            }

            const resLen = Math.min(
                new DataView(this.memory.buffer, outResultsLenPtr, 4).getUint32(0, true),
                resultsCap
            );
            const results = [];
            for (let i = 0; i < resLen; i++) {
                results.push(this._readVal(resultsPtr + i * ZYGOS_VALUE_SIZE));
            }
            return results;
        });
    }

    /**
     * Invokes an exported function on an instance by export name.
     * @param {number} storePtr
     * @param {number} instancePtr
     * @param {string} name
     * @param {Array<{kind: number, value: number|bigint}>} [jsArgs]
     * @returns {Array<{kind: number, value: number|bigint|null}>}
     */
    invokeByName(storePtr, instancePtr, name, jsArgs = []) {
        if (typeof name !== "string") {
            throw new TypeError("Function name must be a string");
        }
        if (jsArgs.length > 0xFFFFFFFF) {
            throw new RangeError("Argument count exceeds uint32 maximum");
        }
        return this._withScratch(() => {
            const nameBytes = new TextEncoder().encode(name + "\0");
            const namePtr = this._allocScratch(nameBytes.length, 1);
            new Uint8Array(this.memory.buffer, namePtr, nameBytes.length).set(nameBytes);

            const argsLen = jsArgs.length;
            let argsPtr = 0;
            if (argsLen > 0) {
                argsPtr = this._allocScratch(argsLen * ZYGOS_VALUE_SIZE, 8);
                for (let i = 0; i < argsLen; i++) {
                    this._writeVal(argsPtr + i * ZYGOS_VALUE_SIZE, jsArgs[i]);
                }
            }

            const resultsCap = 16;
            const resultsPtr = this._allocScratch(resultsCap * ZYGOS_VALUE_SIZE, 8);
            const outResultsLenPtr = this._allocScratch(4, 4);
            new DataView(this.memory.buffer, outResultsLenPtr, 4).setUint32(0, 0, true);

            this.clearHostException(storePtr);
            const err = this.exports.zygos_invoke_by_name(
                storePtr,
                instancePtr,
                namePtr,
                argsPtr,
                argsLen >>> 0,
                resultsPtr,
                resultsCap,
                outResultsLenPtr
            );

            if (err !== ZYgosErrorCode.SUCCESS) {
                const hostErr = this.getHostException(storePtr);
                if (hostErr) {
                    this.clearHostException(storePtr);
                    throw new Error(`Execution failed with host exception: ${hostErr} (code ${err})`);
                }
                throw new Error(`Execution of '${name}' failed with code ${err}`);
            }

            const resLen = Math.min(
                new DataView(this.memory.buffer, outResultsLenPtr, 4).getUint32(0, true),
                resultsCap
            );
            const results = [];
            for (let i = 0; i < resLen; i++) {
                results.push(this._readVal(resultsPtr + i * ZYGOS_VALUE_SIZE));
            }
            return results;
        });
    }

    /**
     * Allocates memory inside a guest instance via zygos_guest_alloc.
     * @param {number} storePtr
     * @param {number} instancePtr
     * @param {number} size
     * @returns {number} Guest linear memory offset
     */
    guestAlloc(storePtr, instancePtr, size) {
        if (typeof this.exports.zygos_guest_alloc !== "function") {
            throw new Error("zygos_guest_alloc export is not available");
        }
        return this._withScratch(() => {
            const outOffsetPtr = this._allocScratch(4, 4);
            const rc = this.exports.zygos_guest_alloc(storePtr, instancePtr, size >>> 0, outOffsetPtr);
            if (rc !== ZYgosErrorCode.SUCCESS) {
                throw new Error(`zygos_guest_alloc failed with code ${rc}`);
            }
            return new DataView(this.memory.buffer, outOffsetPtr, 4).getInt32(0, true);
        });
    }

    /**
     * Frees memory inside a guest instance via zygos_guest_free.
     * @param {number} storePtr
     * @param {number} instancePtr
     * @param {number} offset
     * @param {number} size
     */
    guestFree(storePtr, instancePtr, offset, size) {
        if (typeof this.exports.zygos_guest_free !== "function") {
            throw new Error("zygos_guest_free export is not available");
        }
        const rc = this.exports.zygos_guest_free(storePtr, instancePtr, offset | 0, size >>> 0);
        if (rc !== ZYgosErrorCode.SUCCESS) {
            throw new Error(`zygos_guest_free failed with code ${rc}`);
        }
    }

    /**
     * Returns a Uint8Array view of the guest instance's linear memory.
     * @param {number} storePtr
     * @param {number} instancePtr
     * @returns {Uint8Array|null}
     */
    getMemory(storePtr, instancePtr) {
        if (typeof this.exports.zygos_instance_get_memory !== "function") {
            return null;
        }
        return this._withScratch(() => {
            const outSizePtr = this._allocScratch(4, 4);
            const ptr = this.exports.zygos_instance_get_memory(storePtr, instancePtr, outSizePtr);
            const size = new DataView(this.memory.buffer, outSizePtr, 4).getUint32(0, true);
            if (!ptr || size === 0) {
                return null;
            }
            return new Uint8Array(this.memory.buffer, ptr, size);
        });
    }

    /**
     * Reads the current host exception string for a Store, if any.
     * @param {number} storePtr
     * @returns {string|null}
     */
    getHostException(storePtr) {
        if (!storePtr || typeof this.exports.zygos_get_host_exception !== "function") {
            return null;
        }
        return this._withScratch(() => {
            const outLenPtr = this._allocScratch(4, 4);
            const msgPtr = this.exports.zygos_get_host_exception(storePtr, outLenPtr);
            const len = new DataView(this.memory.buffer, outLenPtr, 4).getUint32(0, true);
            if (!msgPtr || len === 0) {
                return null;
            }
            const bytes = new Uint8Array(this.memory.buffer, msgPtr, len);
            return new TextDecoder().decode(bytes);
        });
    }

    /**
     * Clears any pending host exception on a Store.
     * @param {number} storePtr
     */
    clearHostException(storePtr) {
        if (storePtr && typeof this.exports.zygos_clear_host_exception === "function") {
            this.exports.zygos_clear_host_exception(storePtr);
        }
    }

    // Internal scratch allocator using dedicated pages grown beyond runtime memory, or exported malloc/free
    _withScratch(fn) {
        const useExports = typeof this.exports.malloc === "function" && typeof this.exports.free === "function";
        if (useExports) {
            const allocations = [];
            const prevAlloc = this._currentAlloc;
            this._currentAlloc = (size, align) => {
                const ptr = this.exports.malloc(size);
                if (!ptr) throw new Error("Out of memory in ZYGOS WASM malloc");
                allocations.push(ptr);
                return ptr;
            };
            try {
                return fn();
            } finally {
                for (let i = allocations.length - 1; i >= 0; i--) {
                    this.exports.free(allocations[i]);
                }
                this._currentAlloc = prevAlloc;
            }
        }

        const savedOffset = this._scratchOffset;
        const prevAlloc = this._currentAlloc;
        this._currentAlloc = (size, align) => this._bumpScratch(size, align);
        try {
            return fn();
        } finally {
            this._scratchOffset = savedOffset;
            this._currentAlloc = prevAlloc;
        }
    }

    _allocScratch(size, align = 8) {
        return this._currentAlloc(size, align);
    }

    _bumpScratch(size, align = 8) {
        if (this._scratchBase === null) {
            const base = this.memory.buffer.byteLength;
            this.memory.grow(1);
            this._scratchBase = base;
            this._scratchOffset = base;
            this._scratchLimit = base + WASM_PAGE_SIZE;
        }

        const aligned = (this._scratchOffset + (align - 1)) & ~(align - 1);
        const end = aligned + size;
        if (end > this._scratchLimit) {
            const needed = end - this._scratchLimit;
            const pages = Math.ceil(needed / WASM_PAGE_SIZE);
            this.memory.grow(pages);
            this._scratchLimit += pages * WASM_PAGE_SIZE;
        }
        this._scratchOffset = end;
        return aligned;
    }

    _writeVal(ptr, valObj) {
        const view = new DataView(this.memory.buffer, ptr, ZYGOS_VALUE_SIZE);
        view.setUint32(0, valObj.kind >>> 0, true);
        view.setUint32(4, 0, true);
        switch (valObj.kind) {
            case ZYgosValKind.I32:
                view.setBigInt64(8, 0n, true);
                view.setInt32(8, valObj.value | 0, true);
                break;
            case ZYgosValKind.I64:
                view.setBigInt64(8, BigInt(valObj.value), true);
                break;
            case ZYgosValKind.F32:
                view.setBigInt64(8, 0n, true);
                view.setFloat32(8, Number(valObj.value), true);
                break;
            case ZYgosValKind.F64:
                view.setFloat64(8, Number(valObj.value), true);
                break;
            case ZYgosValKind.EXTERNREF:
            case ZYgosValKind.FUNCREF:
                view.setBigUint64(8, 0n, true);
                view.setUint32(8, Number(valObj.value ?? 0) >>> 0, true);
                break;
            default:
                throw new Error(`Unsupported value kind ${valObj.kind} in JS wrapper`);
        }
    }

    _readVal(ptr) {
        const view = new DataView(this.memory.buffer, ptr, ZYGOS_VALUE_SIZE);
        const kind = view.getUint32(0, true);
        let value = null;
        switch (kind) {
            case ZYgosValKind.I32:
                value = view.getInt32(8, true);
                break;
            case ZYgosValKind.I64:
                value = view.getBigInt64(8, true);
                break;
            case ZYgosValKind.F32:
                value = view.getFloat32(8, true);
                break;
            case ZYgosValKind.F64:
                value = view.getFloat64(8, true);
                break;
            case ZYgosValKind.EXTERNREF:
            case ZYgosValKind.FUNCREF:
                value = view.getUint32(8, true);
                break;
            default:
                value = null;
        }
        return { kind, value };
    }
}
