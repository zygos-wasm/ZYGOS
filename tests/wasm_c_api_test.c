#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <assert.h>
#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>

// Official W3C wasm-c-api type mapping
typedef uint8_t wasm_valkind_t;
enum wasm_valkind_enum {
    WASM_I32 = 0,
    WASM_I64 = 1,
    WASM_F32 = 2,
    WASM_F64 = 3,
    WASM_ANYREF = 128,
    WASM_FUNCREF = 129,
};

typedef uint8_t wasm_externkind_t;
enum wasm_externkind_enum {
    WASM_EXTERN_FUNC = 0,
    WASM_EXTERN_GLOBAL = 1,
    WASM_EXTERN_TABLE = 2,
    WASM_EXTERN_MEMORY = 3,
};

typedef struct {
    size_t size;
    uint8_t* data;
} wasm_byte_vec_t;

typedef wasm_byte_vec_t wasm_name_t;

typedef struct wasm_engine_t wasm_engine_t;
typedef struct wasm_store_t wasm_store_t;
typedef struct wasm_valtype_t wasm_valtype_t;
typedef struct wasm_functype_t wasm_functype_t;
typedef struct wasm_module_t wasm_module_t;
typedef struct wasm_instance_t wasm_instance_t;
typedef struct wasm_func_t wasm_func_t;
typedef struct wasm_global_t wasm_global_t;
typedef struct wasm_table_t wasm_table_t;
typedef struct wasm_memory_t wasm_memory_t;
typedef struct wasm_extern_t wasm_extern_t;

typedef struct {
    size_t size;
    wasm_valtype_t** data;
} wasm_valtype_vec_t;

typedef struct {
    size_t size;
    wasm_extern_t** data;
} wasm_extern_vec_t;

typedef struct {
    wasm_valkind_t kind;
    union {
        int32_t i32;
        int64_t i64;
        float f32;
        double f64;
        void* ref;
    } of;
} wasm_val_t;

typedef struct {
    size_t size;
    wasm_val_t* data;
} wasm_val_vec_t;

// External declarations of functions exported by ZYGOS
extern wasm_engine_t* wasm_engine_new(void);
extern void wasm_engine_delete(wasm_engine_t*);
extern wasm_store_t* wasm_store_new(wasm_engine_t*);
extern void wasm_store_delete(wasm_store_t*);

extern wasm_valtype_t* wasm_valtype_new(uint8_t kind);
extern void wasm_valtype_delete(wasm_valtype_t*);
extern uint8_t wasm_valtype_kind(const wasm_valtype_t*);

extern void wasm_valtype_vec_new_empty(wasm_valtype_vec_t* out);
extern void wasm_valtype_vec_new(wasm_valtype_vec_t* out, size_t size, const wasm_valtype_t** data);
extern void wasm_valtype_vec_delete(wasm_valtype_vec_t*);

extern wasm_functype_t* wasm_functype_new(wasm_valtype_vec_t* params, wasm_valtype_vec_t* results);
extern void wasm_functype_delete(wasm_functype_t*);
extern const wasm_valtype_vec_t* wasm_functype_params(const wasm_functype_t*);
extern const wasm_valtype_vec_t* wasm_functype_results(const wasm_functype_t*);

extern wasm_module_t* wasm_module_new(wasm_store_t*, const wasm_byte_vec_t* binary);
extern void wasm_module_delete(wasm_module_t*);

extern wasm_instance_t* wasm_instance_new(wasm_store_t*, const wasm_module_t*, const wasm_extern_t** imports, void** trap);
extern void wasm_instance_delete(wasm_instance_t*);
extern void wasm_instance_exports(const wasm_instance_t*, wasm_extern_vec_t* out);

extern wasm_func_t* wasm_func_new(wasm_store_t*, const wasm_functype_t*, void* callback);
extern void wasm_func_delete(wasm_func_t*);
extern void* wasm_func_call(const wasm_func_t*, const wasm_val_vec_t* args, wasm_val_vec_t* results);
extern wasm_func_t* wasm_extern_as_func(wasm_extern_t*);

extern wasm_global_t* wasm_global_new(wasm_store_t*, const wasm_valtype_t*, const wasm_val_t*);
extern void wasm_global_delete(wasm_global_t*);
extern void wasm_global_get(const wasm_global_t*, wasm_val_t* out);
extern void wasm_global_set(wasm_global_t*, const wasm_val_t*);

extern wasm_memory_t* wasm_memory_new(wasm_store_t*, void* memtype);
extern void wasm_memory_delete(wasm_memory_t*);
extern uint8_t* wasm_memory_data(wasm_memory_t*);
extern size_t wasm_memory_data_size(const wasm_memory_t*);
extern size_t wasm_memory_size(const wasm_memory_t*);
extern bool wasm_memory_grow(wasm_memory_t*, uint32_t delta);

extern wasm_extern_t* wasm_func_as_extern(wasm_func_t*);
extern wasm_extern_t* wasm_global_as_extern(wasm_global_t*);
extern wasm_extern_t* wasm_table_as_extern(wasm_table_t*);
extern wasm_extern_t* wasm_memory_as_extern(wasm_memory_t*);
extern uint8_t wasm_extern_kind(const wasm_extern_t*);

extern void wasm_extern_vec_delete(wasm_extern_vec_t*);

extern wasm_valtype_t* wasm_valtype_new_i32(void);
extern wasm_valtype_t* wasm_valtype_new_i64(void);
extern wasm_valtype_t* wasm_valtype_new_f32(void);
extern wasm_valtype_t* wasm_valtype_new_f64(void);
extern wasm_valtype_t* wasm_valtype_new_anyref(void);
extern wasm_valtype_t* wasm_valtype_new_funcref(void);

extern void wasm_valtype_vec_new_uninitialized(wasm_valtype_vec_t* out, size_t size);
extern void wasm_valtype_vec_copy(wasm_valtype_vec_t* out, const wasm_valtype_vec_t* src);

extern void wasm_val_vec_new_empty(wasm_val_vec_t* out);
extern void wasm_val_vec_new_uninitialized(wasm_val_vec_t* out, size_t size);
extern void wasm_val_vec_copy(wasm_val_vec_t* out, const wasm_val_vec_t* src);
extern void wasm_val_vec_delete(wasm_val_vec_t*);

extern void wasm_extern_vec_new_empty(wasm_extern_vec_t* out);
extern void wasm_extern_vec_new_uninitialized(wasm_extern_vec_t* out, size_t size);
extern void wasm_extern_vec_copy(wasm_extern_vec_t* out, const wasm_extern_vec_t* src);

void test_wasm_c_api(void) {
    printf("=== W3C wasm-c-api Compliance Tests ===\n\n");

    wasm_engine_t* engine = wasm_engine_new();
    assert(engine != NULL);

    wasm_store_t* store = wasm_store_new(engine);
    assert(store != NULL);

    // Test i32 valtype
    wasm_valtype_t* i32_type = wasm_valtype_new(WASM_I32);
    assert(i32_type != NULL);
    assert(wasm_valtype_kind(i32_type) == WASM_I32);
    printf("wasm_valtype_new(WASM_I32) = %d [OK]\n", wasm_valtype_kind(i32_type));

    // Test functype
    wasm_valtype_t* param1 = wasm_valtype_new(WASM_I32);
    wasm_valtype_t* param2 = wasm_valtype_new(WASM_I32);
    wasm_valtype_t* result1 = wasm_valtype_new(WASM_I32);

    wasm_valtype_vec_t params, results_type;
    wasm_valtype_vec_new_empty(&params);
    wasm_valtype_vec_new_empty(&results_type);
    params.size = 2;
    params.data = (wasm_valtype_t*[]){ param1, param2 };
    results_type.size = 1;
    results_type.data = (wasm_valtype_t*[]){ result1 };

    wasm_functype_t* func_type = wasm_functype_new(&params, &results_type);
    assert(func_type != NULL);
    printf("wasm_functype_new(i32,i32->i32) [OK]\n");

    // WASM module: add(i32, i32) -> i32
    static const uint8_t add_wasm[] = {
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7f, 0x7f, 0x01, 0x7f,
        0x03, 0x02, 0x01, 0x00,
        0x07, 0x07, 0x01, 0x03, 0x61, 0x64, 0x64, 0x00, 0x00,
        0x0a, 0x09, 0x01, 0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x6a, 0x0b
    };

    wasm_byte_vec_t binary;
    binary.size = sizeof(add_wasm);
    binary.data = (uint8_t*)add_wasm;

    wasm_module_t* module = wasm_module_new(store, &binary);
    assert(module != NULL);
    printf("wasm_module_new [OK]\n");

    wasm_instance_t* instance = wasm_instance_new(store, module, NULL, NULL);
    assert(instance != NULL);
    printf("wasm_instance_new [OK]\n");

    wasm_extern_vec_t exports;
    wasm_instance_exports(instance, &exports);
    assert(exports.size >= 1);
    printf("wasm_instance_exports: %zu exports [OK]\n", exports.size);

    wasm_func_t* func = wasm_extern_as_func(exports.data[0]);
    assert(func != NULL);

    wasm_val_t args_val[2];
    args_val[0].kind = WASM_I32; args_val[0].of.i32 = 40;
    args_val[1].kind = WASM_I32; args_val[1].of.i32 = 2;

    wasm_val_vec_t args;
    args.size = 2;
    args.data = args_val;

    wasm_val_t results_val[1];
    wasm_val_vec_t results;
    results.size = 1;
    results.data = results_val;

    void* trap = wasm_func_call(func, &args, &results);
    assert(trap == NULL);
    assert(results.data[0].kind == WASM_I32);
    assert(results.data[0].of.i32 == 42);
    printf("wasm_func_call(add, 40, 2) = %d [OK]\n", results.data[0].of.i32);

    // Global tests
    wasm_valtype_t* g_valtype = wasm_valtype_new(WASM_I32);
    wasm_val_t g_init;
    g_init.kind = WASM_I32;
    g_init.of.i32 = 100;
    wasm_global_t* global = wasm_global_new(store, g_valtype, &g_init);
    assert(global != NULL);

    wasm_val_t g_val;
    wasm_global_get(global, &g_val);
    assert(g_val.kind == WASM_I32);
    assert(g_val.of.i32 == 100);

    g_val.of.i32 = 200;
    wasm_global_set(global, &g_val);
    wasm_global_get(global, &g_val);
    assert(g_val.of.i32 == 200);
    printf("Global tests: [OK]\n");

    // Memory tests
    wasm_memory_t* memory = wasm_memory_new(store, NULL);
    assert(memory != NULL);
    uint8_t* mem_ptr = wasm_memory_data(memory);
    assert(mem_ptr != NULL);
    assert(wasm_memory_data_size(memory) == 65536);
    printf("Memory tests: [OK]\n");

    // Additional valtype constructors
    wasm_valtype_t* vt_i32 = wasm_valtype_new_i32();
    wasm_valtype_t* vt_i64 = wasm_valtype_new_i64();
    wasm_valtype_t* vt_f32 = wasm_valtype_new_f32();
    wasm_valtype_t* vt_f64 = wasm_valtype_new_f64();
    wasm_valtype_t* vt_any = wasm_valtype_new_anyref();
    wasm_valtype_t* vt_func = wasm_valtype_new_funcref();
    assert(vt_i32 != NULL && wasm_valtype_kind(vt_i32) == WASM_I32);
    assert(vt_i64 != NULL && wasm_valtype_kind(vt_i64) == WASM_I64);
    assert(vt_f32 != NULL && wasm_valtype_kind(vt_f32) == WASM_F32);
    assert(vt_f64 != NULL && wasm_valtype_kind(vt_f64) == WASM_F64);
    assert(vt_any != NULL && wasm_valtype_kind(vt_any) == WASM_ANYREF);
    assert(vt_func != NULL && wasm_valtype_kind(vt_func) == WASM_FUNCREF);
    printf("Additional valtype constructors: [OK]\n");

    wasm_valtype_delete(vt_i32);
    wasm_valtype_delete(vt_i64);
    wasm_valtype_delete(vt_f32);
    wasm_valtype_delete(vt_f64);
    wasm_valtype_delete(vt_any);
    wasm_valtype_delete(vt_func);

    // Testar wasm_extern_kind
    wasm_extern_t* mem_ext = wasm_memory_as_extern(memory);
    assert(mem_ext != NULL);
    assert(wasm_extern_kind(mem_ext) == WASM_EXTERN_MEMORY);
    printf("wasm_extern_kind(memory) = WASM_EXTERN_MEMORY [OK]\n");

    // Testar extern vec copy
    wasm_extern_vec_t ext_vec2;
    wasm_extern_vec_copy(&ext_vec2, &exports);
    assert(ext_vec2.size == exports.size);
    assert(wasm_extern_kind(ext_vec2.data[0]) == WASM_EXTERN_FUNC);
    printf("wasm_extern_vec_copy [OK]\n");
    wasm_extern_vec_delete(&ext_vec2);

    // Cleanup
    wasm_functype_delete(func_type);
    wasm_valtype_delete(param1);
    wasm_valtype_delete(param2);
    wasm_valtype_delete(result1);
    wasm_valtype_delete(i32_type);
    wasm_valtype_delete(g_valtype);
    wasm_global_delete(global);
    wasm_memory_delete(memory);
    wasm_extern_vec_delete(&exports);
    wasm_instance_delete(instance);
    wasm_module_delete(module);
    wasm_store_delete(store);
    wasm_engine_delete(engine);

    printf("All W3C wasm-c-api compliance tests passed successfully!\n\n");
}

int main(void) {
    test_wasm_c_api();
    return 0;
}
