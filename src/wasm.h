/**
 * ZYGOS - W3C wasm-c-api surface
 * (C) 2026 ZYGOS Contributors - MIT License
 *
 * Declarations for the wasm-c-api functions the ZYGOS shared library
 * exports. Every declaration below is backed by an exported symbol of
 * the library; tools/wasm_header_census.sh verifies the two sets
 * against the built artifact, in both directions.
 *
 * Ownership follows the wasm-c-api conventions: an object returned by
 * a creation function is owned by the caller and released with the
 * matching delete function. Vec structs are caller-allocated, filled
 * by the vec creation functions, by the copy function or by
 * wasm_instance_exports, and released with the matching vec delete
 * function.
 */

#ifndef WASM_H
#define WASM_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// Kinds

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

typedef uint8_t wasm_mutability_t;
enum wasm_mutability_enum {
    WASM_CONST = 0,
    WASM_VAR = 1,
};

// Opaque object types

typedef struct wasm_engine_t wasm_engine_t;
typedef struct wasm_store_t wasm_store_t;
typedef struct wasm_valtype_t wasm_valtype_t;
typedef struct wasm_functype_t wasm_functype_t;
typedef struct wasm_globaltype_t wasm_globaltype_t;
typedef struct wasm_tabletype_t wasm_tabletype_t;
typedef struct wasm_memorytype_t wasm_memorytype_t;
typedef struct wasm_module_t wasm_module_t;
typedef struct wasm_instance_t wasm_instance_t;
typedef struct wasm_func_t wasm_func_t;
typedef struct wasm_global_t wasm_global_t;
typedef struct wasm_table_t wasm_table_t;
typedef struct wasm_memory_t wasm_memory_t;
typedef struct wasm_extern_t wasm_extern_t;
typedef struct wasm_trap_t wasm_trap_t;

// Value and vector types

typedef struct {
    uint32_t min;
    uint32_t max;
} wasm_limits_t;

typedef struct {
    size_t size;
    char* data;
} wasm_byte_vec_t;

typedef wasm_byte_vec_t wasm_name_t;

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

// Engine and store

wasm_engine_t* wasm_engine_new(void);
void wasm_engine_delete(wasm_engine_t* engine);

wasm_store_t* wasm_store_new(wasm_engine_t* engine);
void wasm_store_delete(wasm_store_t* store);

// Value types

wasm_valtype_t* wasm_valtype_new(wasm_valkind_t kind);
void wasm_valtype_delete(wasm_valtype_t* valtype);
wasm_valkind_t wasm_valtype_kind(wasm_valtype_t* valtype);

wasm_valtype_t* wasm_valtype_new_i32(void);
wasm_valtype_t* wasm_valtype_new_i64(void);
wasm_valtype_t* wasm_valtype_new_f32(void);
wasm_valtype_t* wasm_valtype_new_f64(void);
wasm_valtype_t* wasm_valtype_new_anyref(void);
wasm_valtype_t* wasm_valtype_new_funcref(void);

void wasm_valtype_vec_new_empty(wasm_valtype_vec_t* out);
void wasm_valtype_vec_new_uninitialized(wasm_valtype_vec_t* out, size_t size);
void wasm_valtype_vec_delete(wasm_valtype_vec_t* vec);

void wasm_val_vec_new_empty(wasm_val_vec_t* out);
void wasm_val_vec_new_uninitialized(wasm_val_vec_t* out, size_t size);
void wasm_val_vec_delete(wasm_val_vec_t* vec);

// Function types

wasm_functype_t* wasm_functype_new(const wasm_valtype_vec_t* params, const wasm_valtype_vec_t* results);
void wasm_functype_delete(wasm_functype_t* functype);

// Global, table and memory types

wasm_globaltype_t* wasm_globaltype_new(wasm_valtype_t* content, wasm_mutability_t mutability);
void wasm_globaltype_delete(wasm_globaltype_t* globaltype);
wasm_valkind_t wasm_globaltype_content(const wasm_globaltype_t* globaltype);

wasm_memorytype_t* wasm_memorytype_new(const wasm_limits_t* limits);
void wasm_memorytype_delete(wasm_memorytype_t* memorytype);
const wasm_limits_t* wasm_memorytype_limits(const wasm_memorytype_t* memorytype);

wasm_tabletype_t* wasm_tabletype_new(wasm_valtype_t* element, const wasm_limits_t* limits);
void wasm_tabletype_delete(wasm_tabletype_t* tabletype);
const wasm_limits_t* wasm_tabletype_limits(const wasm_tabletype_t* tabletype);

// Modules

wasm_module_t* wasm_module_new(wasm_store_t* store, const wasm_byte_vec_t* binary);
bool wasm_module_validate(wasm_store_t* store, const wasm_byte_vec_t* binary);
void wasm_module_delete(wasm_module_t* module);

// Instances

wasm_instance_t* wasm_instance_new(wasm_store_t* store, wasm_module_t* module, const wasm_extern_t* const* imports, wasm_trap_t** trap);
void wasm_instance_delete(wasm_instance_t* instance);
void wasm_instance_exports(wasm_instance_t* instance, wasm_extern_vec_t* out);

// Traps

void wasm_trap_delete(wasm_trap_t* trap);

// Functions

// Returns NULL on success, or the trap that stopped the call.
wasm_trap_t* wasm_func_call(wasm_func_t* func, const wasm_val_vec_t* args, wasm_val_vec_t* results);

// Globals

wasm_global_t* wasm_global_new(wasm_store_t* store, const wasm_globaltype_t* globaltype, const wasm_val_t* value);
void wasm_global_delete(wasm_global_t* global);
void wasm_global_get(wasm_global_t* global, wasm_val_t* out);
void wasm_global_set(wasm_global_t* global, const wasm_val_t* value);

// Memories

// This entry point takes raw limits directly: a NULL limits pointer
// creates a memory of one page with no maximum.
wasm_memory_t* wasm_memory_new(wasm_store_t* store, const wasm_limits_t* limits);
void wasm_memory_delete(wasm_memory_t* memory);
uint8_t* wasm_memory_data(wasm_memory_t* memory);
size_t wasm_memory_data_size(wasm_memory_t* memory);

// Extern conversions

wasm_externkind_t wasm_extern_kind(wasm_extern_t* ext);
wasm_func_t* wasm_extern_as_func(wasm_extern_t* ext);
wasm_global_t* wasm_extern_as_global(wasm_extern_t* ext);
wasm_memory_t* wasm_extern_as_memory(wasm_extern_t* ext);

// The as_extern conversions return a borrowed view of the object;
// the view is released with the object it views, never on its own.
wasm_extern_t* wasm_func_as_extern(wasm_func_t* func);
wasm_extern_t* wasm_global_as_extern(wasm_global_t* global);
wasm_extern_t* wasm_memory_as_extern(wasm_memory_t* memory);

void wasm_extern_vec_new_empty(wasm_extern_vec_t* out);
void wasm_extern_vec_copy(wasm_extern_vec_t* out, const wasm_extern_vec_t* src);
void wasm_extern_vec_delete(wasm_extern_vec_t* vec);

#ifdef __cplusplus
}
#endif

#endif // WASM_H
