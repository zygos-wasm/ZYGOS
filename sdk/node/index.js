/**
 * ZYGOS Node.js / Bun SDK - WebAssembly Runtime Bindings
 * Runs via WebAssembly JS engine (wasm-js) in Node.js 18+ and Bun.
 * (C) 2026 ZYGOS Contributors - MIT License
 */

const fs = require('fs');
const path = require('path');
const os = require('os');

const ValKind = Object.freeze({
  I32: 0,
  I64: 1,
  F32: 2,
  F64: 3,
  EXTERNREF: 4,
  FUNCREF: 5,
});

const VALID_VAL_KINDS = new Set(Object.values(ValKind));

function findNativeLibraryPath() {
  if (process.env.ZYGOS_NATIVE_LIB && fs.existsSync(process.env.ZYGOS_NATIVE_LIB)) {
    return process.env.ZYGOS_NATIVE_LIB;
  }
  const libNames = os.platform() === 'win32'
    ? ['zygos.dll', 'libzygos.dll']
    : os.platform() === 'darwin'
    ? ['libzygos.dylib', 'zygos.dylib']
    : ['libzygos.so', 'zygos.so'];

  const candidateDirs = [
    path.join(__dirname, '..', '..', 'zig-out', 'lib'),
    path.join(__dirname, '..', '..', 'zig-out', 'bin'),
    path.join(__dirname, '..', '..', 'c_api'),
    path.join(__dirname, '..', '..'),
    path.join(__dirname, 'build', 'Release'),
  ];

  for (const dir of candidateDirs) {
    for (const name of libNames) {
      const fullPath = path.join(dir, name);
      if (fs.existsSync(fullPath)) {
        return fullPath;
      }
    }
  }
  return null;
}

const NATIVE_LIB_PATH = findNativeLibraryPath();
const IS_NATIVE_AVAILABLE = false;

function coerceValueForKind(val, kind, role) {
  switch (kind) {
    case ValKind.I32:
      if (typeof val !== 'number' && typeof val !== 'boolean') {
        throw new TypeError(`${role}: expected number for i32, got ${typeof val}`);
      }
      return Number(val) | 0;
    case ValKind.I64:
      if (typeof val === 'bigint') return val;
      if (typeof val === 'number' && Number.isInteger(val)) return BigInt(val);
      throw new TypeError(`${role}: expected bigint or integer for i64, got ${typeof val}`);
    case ValKind.F32:
      if (typeof val !== 'number') {
        throw new TypeError(`${role}: expected number for f32, got ${typeof val}`);
      }
      return Math.fround(val);
    case ValKind.F64:
      if (typeof val !== 'number') {
        throw new TypeError(`${role}: expected number for f64, got ${typeof val}`);
      }
      return val;
    case ValKind.EXTERNREF:
    case ValKind.FUNCREF:
      return val;
    default:
      throw new RangeError(`${role}: invalid ValKind ${kind}`);
  }
}

class ZygosStore {
  constructor(options = {}) {
    this.active = true;
    this.createdAt = Date.now();
    this.requireNative = Boolean(options.requireNative);
    this.backend = 'wasm-js';

    if (this.requireNative) {
      throw new Error(
        "ZYGOS Error: requireNative was set to true, but no native N-API addon is available in sdk/node (only wasm-js backend is implemented)."
      );
    }
  }

  close() {
    this.active = false;
  }
}

class ZygosLinker {
  constructor(store) {
    this.store = store;
    this.imports = {};
  }

  defineFunc(moduleName, name, paramKinds, resultKinds, hostFn) {
    if (typeof moduleName !== 'string' || typeof name !== 'string') {
      throw new TypeError("moduleName and name must be strings");
    }
    if (!Array.isArray(paramKinds) || !Array.isArray(resultKinds)) {
      throw new TypeError("paramKinds and resultKinds must be arrays of ValKind");
    }
    for (const k of paramKinds) {
      if (!VALID_VAL_KINDS.has(k)) {
        throw new RangeError(`Invalid param ValKind: ${k}`);
      }
    }
    for (const k of resultKinds) {
      if (!VALID_VAL_KINDS.has(k)) {
        throw new RangeError(`Invalid result ValKind: ${k}`);
      }
    }
    if (typeof hostFn !== 'function') {
      throw new TypeError("hostFn must be a function");
    }

    const expectedParams = paramKinds.slice();
    const expectedResults = resultKinds.slice();

    const wrappedFn = (...rawArgs) => {
      if (rawArgs.length !== expectedParams.length) {
        throw new TypeError(
          `Host function '${moduleName}.${name}' expected ${expectedParams.length} argument(s), got ${rawArgs.length}`
        );
      }
      const typedArgs = expectedParams.map((k, idx) =>
        coerceValueForKind(rawArgs[idx], k, `${moduleName}.${name} arg[${idx}]`)
      );
      const out = hostFn(...typedArgs);
      if (expectedResults.length === 0) {
        return undefined;
      }
      if (expectedResults.length === 1) {
        return coerceValueForKind(out, expectedResults[0], `${moduleName}.${name} result[0]`);
      }
      if (!Array.isArray(out) || out.length !== expectedResults.length) {
        throw new TypeError(
          `Host function '${moduleName}.${name}' must return an array of ${expectedResults.length} values`
        );
      }
      return expectedResults.map((k, idx) =>
        coerceValueForKind(out[idx], k, `${moduleName}.${name} result[${idx}]`)
      );
    };

    if (!this.imports[moduleName]) {
      this.imports[moduleName] = {};
    }
    this.imports[moduleName][name] = wrappedFn;
  }

  getImports() {
    return this.imports;
  }

  close() {
    this.imports = {};
  }
}

class ZygosModule {
  constructor(store, wasmBytes) {
    if (store && !store.active) {
      throw new Error("ZygosStore is closed.");
    }
    if (!wasmBytes || !(wasmBytes instanceof Uint8Array || Buffer.isBuffer(wasmBytes))) {
      throw new TypeError("wasmBytes must be a Buffer or Uint8Array");
    }
    this.store = store;
    this.bytes = wasmBytes;
    this.backend = store ? store.backend : 'wasm-js';
    this.wasmModule = new WebAssembly.Module(wasmBytes);
  }

  static async compile(store, wasmBytes) {
    return new ZygosModule(store, wasmBytes);
  }

  close() {
    this.wasmModule = null;
    this.bytes = null;
  }
}

class ZygosInstance {
  constructor(store, module, linker = null) {
    if (store && !store.active) {
      throw new Error("ZygosStore is closed.");
    }
    if (!module || !(module.wasmModule instanceof WebAssembly.Module)) {
      throw new TypeError("A valid compiled ZygosModule must be provided.");
    }
    this.store = store;
    this.module = module;
    this.linker = linker;
    this.backend = module.backend;

    const importObject = linker ? linker.getImports() : {};
    this.rawInstance = new WebAssembly.Instance(module.wasmModule, importObject);
    this.exports = this.rawInstance.exports;
  }

  static async instantiate(store, module, linker = null) {
    return new ZygosInstance(store, module, linker);
  }

  invokeByName(functionName, args = []) {
    if (typeof functionName !== 'string') {
      throw new TypeError("functionName must be a string");
    }
    if (this.store && !this.store.active) {
      throw new Error("ZygosStore is closed.");
    }
    if (!this.exports) {
      throw new Error("Instance is closed.");
    }
    const fn = this.exports[functionName];
    if (typeof fn !== 'function') {
      throw new Error(`Exported function '${functionName}' not found in instance.`);
    }
    const result = fn(...args);
    return result !== undefined ? [result] : [];
  }

  getMemoryBuffer() {
    if (this.exports && this.exports.memory && this.exports.memory.buffer) {
      return this.exports.memory.buffer;
    }
    return null;
  }

  close() {
    this.rawInstance = null;
    this.exports = null;
  }
}

module.exports = {
  ValKind,
  ZygosStore,
  ZygosLinker,
  ZygosModule,
  ZygosInstance,
  NATIVE_LIB_PATH,
  IS_NATIVE_AVAILABLE,
};
