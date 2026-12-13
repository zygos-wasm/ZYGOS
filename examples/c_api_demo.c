#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include "../src/zygos.h"

// A simple WebAssembly module that squares a number (x * x):
// (module
//   (func (export "square") (param i32) (result i32)
//     local.get 0
//     local.get 0
//     i32.mul)
// )
const uint8_t WASM_BYTES[] = {
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x06, 0x01, 0x60, 0x01, 0x7f, 0x01, 0x7f,
    0x03, 0x02, 0x01, 0x00,
    0x07, 0x0a, 0x01, 0x06, 0x73, 0x71, 0x75, 0x61, 0x72, 0x65, 0x00, 0x00,
    0x0a, 0x09, 0x01, 0x07, 0x00, 0x20, 0x00, 0x20, 0x00, 0x6c, 0x0b
};

int main(void) {
    int exit_code = 1;
    zygos_store_t* store = NULL;
    zygos_linker_t* linker = NULL;
    zygos_module_t* module = NULL;
    zygos_instance_t* instance = NULL;

    printf("[INFO] Starting Zygos C-API Demo...\n");

    store = zygos_store_init();
    if (!store) {
        printf("[ERROR] Failed to initialize Store.\n");
        goto cleanup;
    }

    linker = zygos_linker_init();
    if (!linker) {
        printf("[ERROR] Failed to initialize Linker.\n");
        goto cleanup;
    }

    int32_t err = zygos_module_decode(WASM_BYTES, sizeof(WASM_BYTES), &module);
    if (err != ZYGOS_SUCCESS || !module) {
        printf("[ERROR] Decode failed with error code: %d\n", err);
        goto cleanup;
    }

    err = zygos_instantiate(store, module, linker, &instance);
    if (err != ZYGOS_SUCCESS || !instance) {
        printf("[ERROR] Instantiation failed with error code: %d\n", err);
        goto cleanup;
    }

    zygos_value args[1];
    args[0].kind = ZYGOS_VAL_I32;
    args[0].val.i32 = 12;

    zygos_value results[1];
    size_t results_len = 0;

    printf("[INFO] Invoking 'square(12)'...\n");
    err = zygos_invoke_by_name(store, instance, "square", args, 1, results, 1, &results_len);

    if (err != ZYGOS_SUCCESS) {
        size_t exc_len = 0;
        const uint8_t* exc = zygos_get_host_exception(store, &exc_len);
        if (exc && exc_len > 0) {
            printf("[ERROR] Host exception: %.*s\n", (int)exc_len, (const char*)exc);
            zygos_clear_host_exception(store);
        } else {
            printf("[ERROR] Invocation failed with error code: %d\n", err);
        }
        goto cleanup;
    }

    if (results_len == 0 || results[0].kind != ZYGOS_VAL_I32) {
        printf("[ERROR] Unexpected return count (%zu) or kind (%d).\n", results_len, (int)results[0].kind);
        goto cleanup;
    }

    printf("[SUCCESS] Result: 12 squared is %d\n", results[0].val.i32);
    exit_code = 0;

cleanup:
    if (instance) zygos_instance_deinit(instance);
    if (module) zygos_module_deinit(module);
    if (linker) zygos_linker_deinit(linker);
    if (store) zygos_store_deinit(store);

    if (exit_code == 0) {
        printf("[INFO] Cleanup complete. Exiting gracefully.\n");
    }
    return exit_code;
}
