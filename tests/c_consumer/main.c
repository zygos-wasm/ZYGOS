// Downstream C consumer proof for the shipped wasm.h.
//
// This program is staged outside the repository tree by
// tools/c_consumer_test.sh and compiled against the installed
// prefix only (include/wasm.h + lib/libzygos), exactly as a C
// consumer of the library receives them.

#include <wasm.h>

#include <stdio.h>
#include <stdlib.h>

static void check(int condition, const char* what) {
    if (!condition) {
        fprintf(stderr, "c-consumer: FAILED: %s\n", what);
        exit(1);
    }
}

int main(void) {
    wasm_engine_t* engine = wasm_engine_new();
    check(engine != NULL, "wasm_engine_new");

    wasm_store_t* store = wasm_store_new(engine);
    check(store != NULL, "wasm_store_new");

    // (module (func (export "add") (param i32 i32) (result i32)
    //   local.get 0 local.get 1 i32.add))
    static const unsigned char add_wasm[] = {
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7f, 0x7f, 0x01, 0x7f,
        0x03, 0x02, 0x01, 0x00,
        0x07, 0x07, 0x01, 0x03, 0x61, 0x64, 0x64, 0x00, 0x00,
        0x0a, 0x09, 0x01, 0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x6a, 0x0b
    };

    wasm_byte_vec_t binary;
    binary.size = sizeof(add_wasm);
    binary.data = (char*)add_wasm;

    check(wasm_module_validate(store, &binary), "wasm_module_validate");

    wasm_module_t* module = wasm_module_new(store, &binary);
    check(module != NULL, "wasm_module_new");

    wasm_trap_t* trap = NULL;
    wasm_instance_t* instance = wasm_instance_new(store, module, NULL, &trap);
    check(instance != NULL && trap == NULL, "wasm_instance_new");

    wasm_extern_vec_t exports;
    wasm_instance_exports(instance, &exports);
    check(exports.size == 1, "wasm_instance_exports size");

    wasm_func_t* func = wasm_extern_as_func(exports.data[0]);
    check(func != NULL, "wasm_extern_as_func");

    wasm_val_t args_data[2];
    args_data[0].kind = WASM_I32;
    args_data[0].of.i32 = 40;
    args_data[1].kind = WASM_I32;
    args_data[1].of.i32 = 2;
    wasm_val_vec_t args;
    args.size = 2;
    args.data = args_data;

    wasm_val_t results_data[1];
    wasm_val_vec_t results;
    results.size = 1;
    results.data = results_data;

    trap = wasm_func_call(func, &args, &results);
    check(trap == NULL, "wasm_func_call trap");
    check(results_data[0].kind == WASM_I32, "result kind");
    check(results_data[0].of.i32 == 42, "result value");

    printf("c-consumer add(40, 2) = %d\n", results_data[0].of.i32);

    wasm_extern_vec_delete(&exports);
    wasm_instance_delete(instance);
    wasm_module_delete(module);
    wasm_store_delete(store);
    wasm_engine_delete(engine);
    return 0;
}
