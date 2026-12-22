/**
 * ZYGOS: WebAssembly Native Runtime Official C API
 * (C) 2026 ZYGOS Contributors - MIT License
 *
 * ABI Stability Policy:
 *   - PATCH increments are fully backwards and forwards compatible.
 *   - MINOR increments add new symbols; existing symbols remain stable.
 *   - MAJOR increments may break binary compatibility. Consumers MUST
 *     check ZYGOS_VERSION_MAJOR before linking.
 *
 * To verify at compile time:
 *   #if ZYGOS_VERSION_MAJOR != 0
 *   #  error "Incompatible zygos major version"
 *   #endif
 */

#ifndef ZYGOS_H
#define ZYGOS_H

#include <stdint.h>
#include <stddef.h>

/* Semantic version triplet (0.1.0-dev: initial pre-release / development stage) */
#define ZYGOS_VERSION_MAJOR 0
#define ZYGOS_VERSION_MINOR 1
#define ZYGOS_VERSION_PATCH 0

/* Single integer for numeric comparisons: major*1000000 + minor*1000 + patch */
#define ZYGOS_MAKE_VERSION(maj, min, pat) ((maj)*1000000 + (min)*1000 + (pat))
#define ZYGOS_VERSION ZYGOS_MAKE_VERSION(ZYGOS_VERSION_MAJOR, ZYGOS_VERSION_MINOR, ZYGOS_VERSION_PATCH)

#ifdef __cplusplus
extern "C" {
#endif

#define ZYGOS_SUCCESS 0
#define ZYGOS_ERROR_DECODE 1
#define ZYGOS_ERROR_VALIDATE 2
#define ZYGOS_ERROR_INSTANTIATE 3
#define ZYGOS_ERROR_INVOKE 4

typedef enum {
    ZYGOS_VAL_I32 = 0,
    ZYGOS_VAL_I64 = 1,
    ZYGOS_VAL_F32 = 2,
    ZYGOS_VAL_F64 = 3,
    ZYGOS_VAL_EXTERNREF = 4,
    ZYGOS_VAL_FUNCREF = 5
} zygos_val_kind;

typedef struct {
    zygos_val_kind kind;
    union {
        int32_t i32;
        int64_t i64;
        float f32;
        double f64;
        void* ref;
    } val;
} zygos_value;

// Opaque handles
typedef struct zygos_store_t zygos_store_t;
typedef struct zygos_linker_t zygos_linker_t;
typedef struct zygos_module_t zygos_module_t;
typedef struct zygos_instance_t zygos_instance_t;

/**
 * Lifecycle Management
 */
/**
 * Returns the runtime version as a packed integer (ZYGOS_MAKE_VERSION).
 * Callers should verify zygos_version() / 1000000 == ZYGOS_VERSION_MAJOR
 * before calling any other symbol to ensure binary compatibility.
 */
uint32_t zygos_version(void);

zygos_store_t* zygos_store_init(void);
zygos_store_t* zygos_store_init_limited(size_t max_mem);
void zygos_store_deinit(zygos_store_t* store);

zygos_linker_t* zygos_linker_init(void);
void zygos_linker_deinit(zygos_linker_t* linker);

/**
 * Module Compilation
 */
int32_t zygos_module_decode(const uint8_t* bytes, size_t size, zygos_module_t** out_module);
void zygos_module_deinit(zygos_module_t* module);

/**
 * Instance Management
 */
int32_t zygos_instantiate(zygos_store_t* store, zygos_module_t* module, zygos_linker_t* linker, zygos_instance_t** out_instance);
void zygos_instance_deinit(zygos_instance_t* instance);

/**
 * Execution
 */
int32_t zygos_invoke(zygos_store_t* store, zygos_instance_t* instance, uint32_t func_idx, const zygos_value* args, uint32_t args_len, zygos_value* results, uint32_t results_len, size_t* out_len);
int32_t zygos_invoke_by_name(zygos_store_t* store, zygos_instance_t* instance, const char* name, const zygos_value* args, uint32_t args_len, zygos_value* results, uint32_t results_len, size_t* out_len);

/**
 * Host Integration
 */
typedef void (*zygos_host_fn)(zygos_store_t* store, const zygos_value* args, zygos_value* results);

int32_t zygos_linker_define_func(
    zygos_store_t* store,
    zygos_linker_t* linker,
    const char* module_name,
    const char* name,
    const uint8_t* params, uint32_t params_len,
    const uint8_t* results, uint32_t results_len,
    zygos_host_fn func
);

uint8_t* zygos_instance_get_memory(zygos_store_t* store, zygos_instance_t* instance, size_t* out_size);

/**
 * FFI Guest Allocator helpers
 */
int32_t zygos_guest_alloc(zygos_store_t* store, zygos_instance_t* instance, size_t size, int32_t* out_offset);
int32_t zygos_guest_free(zygos_store_t* store, zygos_instance_t* instance, int32_t offset, size_t size);
int32_t zygos_guest_copy_string(zygos_store_t* store, zygos_instance_t* instance, const char* str, int32_t* out_offset);
int32_t zygos_guest_copy_buffer(zygos_store_t* store, zygos_instance_t* instance, const uint8_t* data, size_t size, int32_t* out_offset);

/**
 * FFI Exception translation helpers
 */
void zygos_set_host_exception(zygos_store_t* store, const char* message);
const uint8_t* zygos_get_host_exception(zygos_store_t* store, size_t* out_len);
void zygos_clear_host_exception(zygos_store_t* store);

/**
 * C++ helper macros for safe exception wrapping
 */
#ifdef __cplusplus
#include <exception>
#define ZYGOS_HOST_TRY try {
#define ZYGOS_HOST_CATCH(store_ptr) \
    } catch (const std::exception& e) { \
        zygos_set_host_exception(store_ptr, e.what()); \
    } catch (...) { \
        zygos_set_host_exception(store_ptr, "Unknown native C++ exception occurred"); \
    }
#endif

#ifdef __cplusplus
}
#endif

#endif // ZYGOS_H
