const assert = require('assert');
const { ZygosStore, ZygosLinker, ZygosModule, ZygosInstance, ValKind } = require('../sdk/node/index.js');

function runTest() {
  console.log("Starting ZYGOS Node.js SDK Validation Suite...");

  // 1. Store creation
  const store = new ZygosStore();
  assert.strictEqual(store.active, true);
  console.log(`  Store created successfully. Backend: ${store.backend}`);

  // 2. Compile valid WASM: (module (func (export "add") (param i32 i32) (result i32) local.get 0 local.get 1 i32.add))
  const wasmBytes = new Uint8Array([
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x07, 0x01, 0x60, 0x02, 0x7f, 0x7f, 0x01, 0x7f,
    0x03, 0x02, 0x01, 0x00,
    0x07, 0x07, 0x01, 0x03, 0x61, 0x64, 0x64, 0x00, 0x00,
    0x0a, 0x09, 0x01, 0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x6a, 0x0b
  ]);

  const module = new ZygosModule(store, wasmBytes);
  assert.strictEqual(module.backend, store.backend);
  console.log("  Module compiled successfully.");

  // 3. Linker test
  const linker = new ZygosLinker(store);
  linker.defineFunc("env", "log", [ValKind.I32], [], (val) => {
    console.log("Host callback invoked with:", val);
  });
  console.log("  Linker host function defined.");

  // 4. Instantiate & Invoke
  const instance = new ZygosInstance(store, module, linker);
  assert.strictEqual(instance.backend, module.backend);

  const res = instance.invokeByName("add", [15, 27]);
  assert.deepStrictEqual(res, [42]);
  console.log("  add(15, 27) = 42 [OK]");

  // 5. Test requireNative flag error handling
  try {
    const strictStore = new ZygosStore({ requireNative: true });
    console.log("  Strict native store created with path:", strictStore.backend);
  } catch (err) {
    assert.strictEqual(err.message.includes("native library"), true);
    console.log("  requireNative threw expected error when native library is absent [OK]");
  }

  instance.close();
  module.close();
  store.close();
  console.log("All Node.js SDK tests passed successfully!");
}

runTest();

