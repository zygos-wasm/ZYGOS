#include "../src/zygos.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <assert.h>

// WASM module exporting add(i32, i32) -> i32
static const uint8_t wasm_add_bytes[] = {
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, // Header
    0x01, 0x07, 0x01, 0x60, 0x02, 0x7f, 0x7f, 0x01, 0x7f, // Type section
    0x03, 0x02, 0x01, 0x00, // Function section
    0x07, 0x07, 0x01, 0x03, 0x61, 0x64, 0x64, 0x00, 0x00, // Export section
    0x0a, 0x09, 0x01, 0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x6a, 0x0b // Code section
};

// WASM module importing host.tick(i32) -> i32 and exporting run(i32) -> i32
static const uint8_t wasm_import_bytes[] = {
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, // Header
    0x01, 0x06, 0x01, 0x60, 0x01, 0x7f, 0x01, 0x7f, // Type section
    0x02, 0x0d, 0x01, 0x04, 0x68, 0x6f, 0x73, 0x74, 0x04, 0x74, 0x69, 0x63, 0x6b, 0x00, 0x00, // Import section (tamanho 13)
    0x03, 0x02, 0x01, 0x00, // Function section
    0x07, 0x07, 0x01, 0x03, 0x72, 0x75, 0x6e, 0x00, 0x01, // Export section
    0x0a, 0x08, 0x01, 0x06, 0x00, 0x20, 0x00, 0x10, 0x00, 0x0b // Code section
};

// Host function: tick(i32) -> i32. Adds 42 to the input value.
static void host_tick(zygos_store_t* store, const zygos_value* args, zygos_value* results) {
    (void)store;
    int32_t val = args[0].val.i32;
    results[0].kind = ZYGOS_VAL_I32;
    results[0].val.i32 = val + 42;
}

void test_add_module(void) {
    printf("=== Testing Add Module (no imports) ===\n");
    zygos_store_t* store = zygos_store_init();
    assert(store != NULL);

    zygos_linker_t* linker = zygos_linker_init();
    assert(linker != NULL);

    zygos_module_t* module = NULL;
    int32_t rc = zygos_module_decode(wasm_add_bytes, sizeof(wasm_add_bytes), &module);
    assert(rc == ZYGOS_SUCCESS);
    assert(module != NULL);

    zygos_instance_t* instance = NULL;
    rc = zygos_instantiate(store, module, linker, &instance);
    assert(rc == ZYGOS_SUCCESS);
    assert(instance != NULL);

    // Invoke "add" with index 0 and func_idx=0
    zygos_value args[2];
    args[0].kind = ZYGOS_VAL_I32;
    args[0].val.i32 = 15;
    args[1].kind = ZYGOS_VAL_I32;
    args[1].val.i32 = 27;

    zygos_value results[1];
    size_t out_len = 0;
    rc = zygos_invoke(store, instance, 0, args, 2, results, 1, &out_len);
    assert(rc == ZYGOS_SUCCESS);
    assert(out_len == 1);
    assert(results[0].kind == ZYGOS_VAL_I32);
    assert(results[0].val.i32 == 42);
    printf("zygos_invoke(add, 15, 27) = %d [OK]\n", results[0].val.i32);

    // Invoke by name
    out_len = 0;
    rc = zygos_invoke_by_name(store, instance, "add", args, 2, results, 1, &out_len);
    assert(rc == ZYGOS_SUCCESS);
    assert(out_len == 1);
    assert(results[0].kind == ZYGOS_VAL_I32);
    assert(results[0].val.i32 == 42);
    printf("zygos_invoke_by_name(add, 15, 27) = %d [OK]\n", results[0].val.i32);

    // Cleanup
    zygos_instance_deinit(instance);
    zygos_module_deinit(module);
    zygos_linker_deinit(linker);
    zygos_store_deinit(store);
    printf("Add module cleanup completed successfully!\n\n");
}

void test_import_module(void) {
    printf("=== Testing Module with Host C Function ===\n");
    zygos_store_t* store = zygos_store_init();
    assert(store != NULL);

    zygos_linker_t* linker = zygos_linker_init();
    assert(linker != NULL);

    // Define host function in linker: host.tick (i32) -> i32
    uint8_t param_types[] = { ZYGOS_VAL_I32 };
    uint8_t result_types[] = { ZYGOS_VAL_I32 };
    int32_t rc = zygos_linker_define_func(
        store,
        linker,
        "host",
        "tick",
        param_types, 1,
        result_types, 1,
        host_tick
    );
    assert(rc == ZYGOS_SUCCESS);

    zygos_module_t* module = NULL;
    rc = zygos_module_decode(wasm_import_bytes, sizeof(wasm_import_bytes), &module);
    assert(rc == ZYGOS_SUCCESS);
    assert(module != NULL);

    zygos_instance_t* instance = NULL;
    rc = zygos_instantiate(store, module, linker, &instance);
    assert(rc == ZYGOS_SUCCESS);
    assert(instance != NULL);

    // Invoke "run" (which calls "host.tick") with argument 8
    zygos_value args[1];
    args[0].kind = ZYGOS_VAL_I32;
    args[0].val.i32 = 8;

    zygos_value results[1];
    size_t out_len = 0;
    rc = zygos_invoke_by_name(store, instance, "run", args, 1, results, 1, &out_len);
    assert(rc == ZYGOS_SUCCESS);
    assert(out_len == 1);
    assert(results[0].kind == ZYGOS_VAL_I32);
    // Returns 8 + 42 = 50
    assert(results[0].val.i32 == 50);
    printf("zygos_invoke(run, 8) called host C -> %d [OK]\n", results[0].val.i32);

    // Cleanup
    zygos_instance_deinit(instance);
    zygos_module_deinit(module);
    zygos_linker_deinit(linker);
    zygos_store_deinit(store);
    printf("Import module cleanup completed successfully!\n\n");
}

void test_memory_zero_copy(void) {
    printf("=== Testing Zero-Copy Memory FFI ===\n");
    zygos_store_t* store = zygos_store_init();
    assert(store != NULL);

    zygos_linker_t* linker = zygos_linker_init();
    assert(linker != NULL);

    static const uint8_t wasm_mem_bytes[] = {
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, // Header
        0x01, 0x06, 0x01, 0x60, 0x02, 0x7f, 0x7f, 0x00, // Type section: (i32,i32)->()
        0x03, 0x02, 0x01, 0x00, // Function section: 1 func, type 0
        0x05, 0x03, 0x01, 0x00, 0x01, // Memory section: 1 page min
        0x07, 0x12, 0x02,
            0x06, 0x6d, 0x65, 0x6d, 0x6f, 0x72, 0x79, 0x02, 0x00, // "memory" -> memory 0
            0x05, 0x73, 0x74, 0x6f, 0x72, 0x65, 0x00, 0x00,        // "store"  -> func 0
        0x0a, 0x0b, 0x01, 0x09, 0x00,
            0x20, 0x00, // local.get 0 (addr)
            0x20, 0x01, // local.get 1 (value)
            0x36, 0x02, 0x00, // i32.store align=2 offset=0
            0x0b  // end
    };

    zygos_module_t* module = NULL;
    int32_t rc = zygos_module_decode(wasm_mem_bytes, sizeof(wasm_mem_bytes), &module);
    assert(rc == ZYGOS_SUCCESS);
    assert(module != NULL);

    zygos_instance_t* instance = NULL;
    rc = zygos_instantiate(store, module, linker, &instance);
    assert(rc == ZYGOS_SUCCESS);
    assert(instance != NULL);

    // Obtain zero-copy pointer to guest linear memory
    size_t mem_size = 0;
    uint8_t* mem_ptr = zygos_instance_get_memory(store, instance, &mem_size);
    assert(mem_ptr != NULL);
    assert(mem_size == 65536);

    // Write via host through the guest store function
    zygos_value store_args[2];
    store_args[0].kind = ZYGOS_VAL_I32;
    store_args[0].val.i32 = 0; // address
    store_args[1].kind = ZYGOS_VAL_I32;
    store_args[1].val.i32 = 0xDEADBEEF; // value

    size_t out_len = 0;
    rc = zygos_invoke_by_name(store, instance, "store", store_args, 2, NULL, 0, &out_len);
    assert(rc == ZYGOS_SUCCESS);

    // Verify directly via pointer (zero-copy)
    int32_t read_val;
    memcpy(&read_val, mem_ptr, sizeof(int32_t));
    assert(read_val == (int32_t)0xDEADBEEF);
    printf("Zero-copy memory access verified! Pointer: %p [OK]\n", (void*)mem_ptr);

    // Cleanup
    zygos_instance_deinit(instance);
    zygos_module_deinit(module);
    zygos_linker_deinit(linker);
    zygos_store_deinit(store);
    printf("Zero-Copy Memory FFI completed successfully!\n\n");
}

static const uint8_t wasm_malloc_bytes[] = {
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, // Header
    0x01, 0x0a, 0x02, 0x60, 0x01, 0x7f, 0x01, 0x7f, 0x60, 0x01, 0x7f, 0x00, // Type section (size 10)
    0x03, 0x03, 0x02, 0x00, 0x01, // Function section
    0x05, 0x03, 0x01, 0x00, 0x01, // Memory section
    0x06, 0x07, 0x01, 0x7f, 0x01, 0x41, 0x80, 0x08, 0x0b, // Global section (size 7, global 0 mut i32 = 1024)
    0x07, 0x1a, 0x03, 0x06, 0x6d, 0x65, 0x6d, 0x6f, 0x72, 0x79, 0x02, 0x00, 0x06, 0x6d, 0x61, 0x6c, 0x6c, 0x6f, 0x63, 0x00, 0x00, 0x04, 0x66, 0x72, 0x65, 0x65, 0x00, 0x01, // Export section (size 26)
    0x0a, 0x16, 0x02, 0x11, 0x01, 0x01, 0x7f, 0x23, 0x00, 0x21, 0x01, 0x23, 0x00, 0x20, 0x00, 0x6a, 0x24, 0x00, 0x20, 0x01, 0x0b, 0x02, 0x00, 0x0b // Code section
};

void test_guest_allocator(void) {
    printf("=== Testing FFI Guest Allocator Helpers ===\n");
    zygos_store_t* store = zygos_store_init();
    assert(store != NULL);

    zygos_linker_t* linker = zygos_linker_init();
    assert(linker != NULL);

    zygos_module_t* module = NULL;
    int32_t rc = zygos_module_decode(wasm_malloc_bytes, sizeof(wasm_malloc_bytes), &module);
    assert(rc == ZYGOS_SUCCESS);
    assert(module != NULL);

    zygos_instance_t* instance = NULL;
    rc = zygos_instantiate(store, module, linker, &instance);
    assert(rc == ZYGOS_SUCCESS);
    assert(instance != NULL);

    // 1. Direct guest alloc
    int32_t offset1 = 0;
    rc = zygos_guest_alloc(store, instance, 64, &offset1);
    assert(rc == ZYGOS_SUCCESS);
    assert(offset1 == 1024);

    // 2. Guest copy string
    int32_t offset2 = 0;
    const char* test_str = "Hello ZYGOS FFI Guest!";
    rc = zygos_guest_copy_string(store, instance, test_str, &offset2);
    assert(rc == ZYGOS_SUCCESS);
    assert(offset2 == 1088);

    // 3. Guest copy buffer
    int32_t offset3 = 0;
    const uint8_t test_buf[] = {0x11, 0x22, 0x33, 0x44, 0x55};
    rc = zygos_guest_copy_buffer(store, instance, test_buf, sizeof(test_buf), &offset3);
    assert(rc == ZYGOS_SUCCESS);
    assert(offset3 == 1088 + strlen(test_str) + 1);

    // Verify copies in linear memory via zero-copy pointer
    size_t mem_size = 0;
    uint8_t* mem_ptr = zygos_instance_get_memory(store, instance, &mem_size);
    assert(mem_ptr != NULL);

    // Verify string
    assert(strcmp((const char*)&mem_ptr[offset2], test_str) == 0);
    printf("zygos_guest_copy_string: %s [OK]\n", (const char*)&mem_ptr[offset2]);

    // Verify buffer
    assert(mem_ptr[offset3] == 0x11);
    assert(mem_ptr[offset3 + 4] == 0x55);
    printf("zygos_guest_copy_buffer: {%02X...%02X} [OK]\n", mem_ptr[offset3], mem_ptr[offset3 + 4]);

    // Free guest offsets
    rc = zygos_guest_free(store, instance, offset1, 64);
    assert(rc == ZYGOS_SUCCESS);

    rc = zygos_guest_free(store, instance, offset2, strlen(test_str) + 1);
    assert(rc == ZYGOS_SUCCESS);

    rc = zygos_guest_free(store, instance, offset3, sizeof(test_buf));
    assert(rc == ZYGOS_SUCCESS);

    printf("zygos_guest_free: offsets freed [OK]\n");

    // Cleanup
    zygos_instance_deinit(instance);
    zygos_module_deinit(module);
    zygos_linker_deinit(linker);
    zygos_store_deinit(store);
    printf("FFI Guest Allocator Helpers completed successfully!\n\n");
}

static void host_panic_fn(zygos_store_t* store, const zygos_value* args, zygos_value* results) {
    (void)args; (void)results;
    zygos_set_host_exception(store, "Mock host error occurred!");
}

void test_ffi_exception_translation(void) {
    printf("=== Testing FFI Exception Translation ===\n");
    zygos_store_t* store = zygos_store_init();
    assert(store != NULL);

    zygos_linker_t* linker = zygos_linker_init();
    assert(linker != NULL);

    uint8_t param_types[] = { ZYGOS_VAL_I32 };
    uint8_t result_types[] = { ZYGOS_VAL_I32 };
    int32_t rc = zygos_linker_define_func(
        store,
        linker,
        "host",
        "tick",
        param_types, 1,
        result_types, 1,
        host_panic_fn
    );
    assert(rc == ZYGOS_SUCCESS);

    zygos_module_t* module = NULL;
    rc = zygos_module_decode(wasm_import_bytes, sizeof(wasm_import_bytes), &module);
    assert(rc == ZYGOS_SUCCESS);

    zygos_instance_t* instance = NULL;
    rc = zygos_instantiate(store, module, linker, &instance);
    assert(rc == ZYGOS_SUCCESS);

    zygos_value args[1];
    args[0].kind = ZYGOS_VAL_I32;
    args[0].val.i32 = 10;

    zygos_value results[1];
    size_t out_len = 0;
    rc = zygos_invoke_by_name(store, instance, "run", args, 1, results, 1, &out_len);
    assert(rc != ZYGOS_SUCCESS);

    size_t err_len = 0;
    const uint8_t* err_msg = zygos_get_host_exception(store, &err_len);
    assert(err_msg != NULL);
    assert(strcmp((const char*)err_msg, "Mock host error occurred!") == 0);
    printf("zygos_get_host_exception: '%s' (len=%zu) [OK]\r\n", (const char*)err_msg, err_len);

    zygos_clear_host_exception(store);
    assert(zygos_get_host_exception(store, &err_len) == NULL);
    printf("zygos_clear_host_exception: exception cleared [OK]\n");

    zygos_instance_deinit(instance);
    zygos_module_deinit(module);
    zygos_linker_deinit(linker);
    zygos_store_deinit(store);
    printf("FFI Exception Translation completed successfully!\n\n");
}

void test_abi_version(void) {
    printf("=== Testing ABI Version Query ===\n");

    // Compile-time guard: ensures headers and library agree on major version.
#if ZYGOS_VERSION_MAJOR != 0
#  error "Incompatible zygos major version"
#endif

    uint32_t ver = zygos_version();
    assert(ver == 1000 && "zygos_version() must return 1000 for v0.1.0");
    assert(ver / 1000000 == ZYGOS_VERSION_MAJOR);
    printf("zygos_version(): %u (major=%u, minor=%u, patch=%u) [OK]\n",
           ver, ver / 1000000, (ver % 1000000) / 1000, ver % 1000);
    printf("ABI version test passed!\n\n");
}

int main(void) {
    printf("Starting ZYGOS C FFI tests...\n\n");
    test_abi_version();
    test_add_module();
    test_import_module();
    test_memory_zero_copy();
    test_guest_allocator();
    test_ffi_exception_translation();
    printf("----------------------------------\n");
    printf("All FFI tests passed!\n");
    return 0;
}