/**
 * ZYGOS - WebAssembly Virtual Machine High-Level C Wrapper API
 * (C) 2026 ZYGOS Contributors - MIT License
 */

#ifndef ZYGOS_WRAPPER_H
#define ZYGOS_WRAPPER_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Opaque wrapper handles
typedef struct zygos_engine zygos_engine_t;
typedef struct zygos_module zygos_module_t;
typedef struct zygos_instance zygos_instance_t;

typedef enum {
    ZYGOS_WRAPPER_VAL_I32 = 0,
    ZYGOS_WRAPPER_VAL_I64 = 1,
    ZYGOS_WRAPPER_VAL_F32 = 2,
    ZYGOS_WRAPPER_VAL_F64 = 3,
    ZYGOS_WRAPPER_VAL_EXTERNREF = 4,
    ZYGOS_WRAPPER_VAL_FUNCREF = 5
} zygos_val_kind_t;

typedef struct {
    zygos_val_kind_t kind;
    union {
        int32_t i32;
        int64_t i64;
        float f32;
        double f64;
        void* ref;
    } val;
} zygos_val_t;

// Engine configuration options validated against the linked runtime ABI
typedef struct {
    uint32_t expected_major_version;
} zygos_config_t;

// Engine lifecycle
zygos_engine_t* zygos_engine_new(const zygos_config_t* config);
void zygos_engine_delete(zygos_engine_t* engine);
const char* zygos_engine_last_error(const zygos_engine_t* engine);

// Module lifecycle
zygos_module_t* zygos_module_compile(zygos_engine_t* engine, const uint8_t* wasm_bytes, size_t wasm_len);
void zygos_module_delete(zygos_module_t* module);

// Instance lifecycle
zygos_instance_t* zygos_instance_new(zygos_engine_t* engine, zygos_module_t* module);
void zygos_instance_delete(zygos_instance_t* instance);

// Execution: returns 0 on success, non-zero on error; result written to out_result
int32_t zygos_instance_invoke(
    zygos_instance_t* instance,
    const char* func_name,
    const int64_t* args,
    size_t num_args,
    int64_t* out_result
);

// Typed execution: returns 0 on success, non-zero on error
int32_t zygos_instance_invoke_typed(
    zygos_instance_t* instance,
    const char* func_name,
    const zygos_val_t* args,
    size_t num_args,
    zygos_val_t* results,
    size_t results_cap,
    size_t* out_results_len
);

// Zero-copy linear memory access
uint8_t* zygos_instance_memory(zygos_instance_t* instance, size_t* out_size);

#ifdef __cplusplus
}
#endif

#endif // ZYGOS_WRAPPER_H
