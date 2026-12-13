#define zygos_store_t zygos_abi_store_t
#define zygos_linker_t zygos_abi_linker_t
#define zygos_module_t zygos_abi_module_t
#define zygos_instance_t zygos_abi_instance_t
#include "../src/zygos.h"
#undef zygos_store_t
#undef zygos_linker_t
#undef zygos_module_t
#undef zygos_instance_t

#include "zygos.h"

#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define ZYGOS_WRAPPER_ERR_INVALID_ARG (-1)
#define ZYGOS_WRAPPER_ERR_OOM (-2)

struct zygos_engine {
    zygos_abi_store_t* store;
    zygos_abi_linker_t* linker;
    char last_error[512];
};

struct zygos_module {
    zygos_abi_module_t* raw_module;
};

struct zygos_instance {
    zygos_engine_t* engine;
    zygos_abi_instance_t* raw_instance;
};

static void set_engine_error(zygos_engine_t* engine, const char* msg) {
    if (!engine) return;
    if (!msg) {
        engine->last_error[0] = '\0';
        return;
    }
    snprintf(engine->last_error, sizeof(engine->last_error), "%s", msg);
}

static void capture_and_clear_host_exception(zygos_engine_t* engine, const char* fallback_msg) {
    if (!engine || !engine->store) return;
    size_t exc_len = 0;
    const uint8_t* exc = zygos_get_host_exception(engine->store, &exc_len);
    if (exc && exc_len > 0) {
        size_t copy_len = exc_len < sizeof(engine->last_error) - 1 ? exc_len : sizeof(engine->last_error) - 1;
        memcpy(engine->last_error, exc, copy_len);
        engine->last_error[copy_len] = '\0';
        zygos_clear_host_exception(engine->store);
    } else {
        set_engine_error(engine, fallback_msg);
    }
}

zygos_engine_t* zygos_engine_new(const zygos_config_t* config) {
    uint32_t runtime_major = zygos_version() / 1000000u;
    uint32_t expected_major = config ? config->expected_major_version : ZYGOS_VERSION_MAJOR;
    if (runtime_major != expected_major) {
        return NULL;
    }

    zygos_engine_t* engine = (zygos_engine_t*)calloc(1, sizeof(zygos_engine_t));
    if (!engine) return NULL;

    engine->store = zygos_store_init();
    if (!engine->store) {
        free(engine);
        return NULL;
    }

    engine->linker = zygos_linker_init();
    if (!engine->linker) {
        zygos_store_deinit(engine->store);
        free(engine);
        return NULL;
    }

    return engine;
}

void zygos_engine_delete(zygos_engine_t* engine) {
    if (!engine) return;
    if (engine->linker) {
        zygos_linker_deinit(engine->linker);
        engine->linker = NULL;
    }
    if (engine->store) {
        zygos_store_deinit(engine->store);
        engine->store = NULL;
    }
    free(engine);
}

const char* zygos_engine_last_error(const zygos_engine_t* engine) {
    if (!engine || engine->last_error[0] == '\0') return NULL;
    return engine->last_error;
}

zygos_module_t* zygos_module_compile(zygos_engine_t* engine, const uint8_t* wasm_bytes, size_t wasm_len) {
    if (!engine || !wasm_bytes || wasm_len == 0) {
        set_engine_error(engine, "Invalid arguments to zygos_module_compile");
        return NULL;
    }

    zygos_abi_module_t* raw_mod = NULL;
    int32_t rc = zygos_module_decode(wasm_bytes, wasm_len, &raw_mod);
    if (rc != ZYGOS_SUCCESS || !raw_mod) {
        set_engine_error(engine, "Failed to decode or validate WebAssembly module");
        return NULL;
    }

    zygos_module_t* module = (zygos_module_t*)malloc(sizeof(zygos_module_t));
    if (!module) {
        zygos_module_deinit(raw_mod);
        set_engine_error(engine, "Out of memory allocating module wrapper");
        return NULL;
    }

    module->raw_module = raw_mod;
    set_engine_error(engine, NULL);
    return module;
}

void zygos_module_delete(zygos_module_t* module) {
    if (!module) return;
    if (module->raw_module) {
        zygos_module_deinit(module->raw_module);
        module->raw_module = NULL;
    }
    free(module);
}

zygos_instance_t* zygos_instance_new(zygos_engine_t* engine, zygos_module_t* module) {
    if (!engine || !engine->store || !engine->linker || !module || !module->raw_module) {
        set_engine_error(engine, "Invalid arguments to zygos_instance_new");
        return NULL;
    }

    zygos_clear_host_exception(engine->store);

    zygos_abi_instance_t* raw_inst = NULL;
    int32_t rc = zygos_instantiate(engine->store, module->raw_module, engine->linker, &raw_inst);
    if (rc != ZYGOS_SUCCESS || !raw_inst) {
        capture_and_clear_host_exception(engine, "Failed to instantiate WebAssembly module");
        return NULL;
    }

    zygos_instance_t* inst = (zygos_instance_t*)malloc(sizeof(zygos_instance_t));
    if (!inst) {
        zygos_instance_deinit(raw_inst);
        set_engine_error(engine, "Out of memory allocating instance wrapper");
        return NULL;
    }

    inst->engine = engine;
    inst->raw_instance = raw_inst;
    set_engine_error(engine, NULL);
    return inst;
}

void zygos_instance_delete(zygos_instance_t* instance) {
    if (!instance) return;
    if (instance->raw_instance) {
        zygos_instance_deinit(instance->raw_instance);
        instance->raw_instance = NULL;
    }
    free(instance);
}

int32_t zygos_instance_invoke(
    zygos_instance_t* instance,
    const char* func_name,
    const int64_t* args,
    size_t num_args,
    int64_t* out_result
) {
    if (!instance || !instance->engine || !instance->engine->store || !instance->raw_instance || !func_name) {
        return ZYGOS_WRAPPER_ERR_INVALID_ARG;
    }
    if (num_args > 0 && !args) {
        set_engine_error(instance->engine, "Null args pointer with non-zero num_args");
        return ZYGOS_WRAPPER_ERR_INVALID_ARG;
    }
    if (num_args > (size_t)UINT32_MAX) {
        set_engine_error(instance->engine, "Argument count exceeds UINT32_MAX");
        return ZYGOS_WRAPPER_ERR_INVALID_ARG;
    }

    zygos_value* ffi_args = NULL;
    if (num_args > 0) {
        ffi_args = (zygos_value*)malloc(sizeof(zygos_value) * num_args);
        if (!ffi_args) {
            set_engine_error(instance->engine, "Out of memory allocating argument buffer");
            return ZYGOS_WRAPPER_ERR_OOM;
        }
        for (size_t i = 0; i < num_args; i++) {
            if (args[i] >= INT32_MIN && args[i] <= INT32_MAX) {
                ffi_args[i].kind = ZYGOS_VAL_I32;
                ffi_args[i].val.i32 = (int32_t)args[i];
            } else {
                ffi_args[i].kind = ZYGOS_VAL_I64;
                ffi_args[i].val.i64 = args[i];
            }
        }
    }

    zygos_value result;
    memset(&result, 0, sizeof(result));
    size_t out_len = 0;

    zygos_clear_host_exception(instance->engine->store);
    int32_t rc = zygos_invoke_by_name(
        instance->engine->store,
        instance->raw_instance,
        func_name,
        ffi_args,
        (uint32_t)num_args,
        &result,
        1,
        &out_len
    );

    free(ffi_args);

    if (rc != ZYGOS_SUCCESS) {
        capture_and_clear_host_exception(instance->engine, "WebAssembly function invocation failed");
        return rc;
    }

    set_engine_error(instance->engine, NULL);

    if (out_result) {
        if (out_len == 0) {
            *out_result = 0;
        } else {
            switch (result.kind) {
                case ZYGOS_VAL_I32:
                    *out_result = (int64_t)result.val.i32;
                    break;
                case ZYGOS_VAL_I64:
                    *out_result = result.val.i64;
                    break;
                default:
                    set_engine_error(instance->engine, "Return value kind is not integer (i32/i64)");
                    return ZYGOS_ERROR_INVOKE;
            }
        }
    }

    return ZYGOS_SUCCESS;
}

int32_t zygos_instance_invoke_typed(
    zygos_instance_t* instance,
    const char* func_name,
    const zygos_val_t* args,
    size_t num_args,
    zygos_val_t* results,
    size_t results_cap,
    size_t* out_results_len
) {
    if (out_results_len) *out_results_len = 0;
    if (!instance || !instance->engine || !instance->engine->store || !instance->raw_instance || !func_name) {
        return ZYGOS_WRAPPER_ERR_INVALID_ARG;
    }
    if ((num_args > 0 && !args) || (results_cap > 0 && !results)) {
        set_engine_error(instance->engine, "Null buffer pointer with non-zero length");
        return ZYGOS_WRAPPER_ERR_INVALID_ARG;
    }
    if (num_args > (size_t)UINT32_MAX || results_cap > (size_t)UINT32_MAX) {
        set_engine_error(instance->engine, "Count exceeds UINT32_MAX");
        return ZYGOS_WRAPPER_ERR_INVALID_ARG;
    }

    zygos_value* ffi_args = NULL;
    if (num_args > 0) {
        ffi_args = (zygos_value*)malloc(sizeof(zygos_value) * num_args);
        if (!ffi_args) {
            set_engine_error(instance->engine, "Out of memory allocating argument buffer");
            return ZYGOS_WRAPPER_ERR_OOM;
        }
        for (size_t i = 0; i < num_args; i++) {
            ffi_args[i].kind = (zygos_val_kind)args[i].kind;
            ffi_args[i].val.i64 = args[i].val.i64;
        }
    }

    zygos_value* ffi_results = NULL;
    if (results_cap > 0) {
        ffi_results = (zygos_value*)calloc(results_cap, sizeof(zygos_value));
        if (!ffi_results) {
            free(ffi_args);
            set_engine_error(instance->engine, "Out of memory allocating result buffer");
            return ZYGOS_WRAPPER_ERR_OOM;
        }
    }

    size_t out_len = 0;
    zygos_clear_host_exception(instance->engine->store);
    int32_t rc = zygos_invoke_by_name(
        instance->engine->store,
        instance->raw_instance,
        func_name,
        ffi_args,
        (uint32_t)num_args,
        ffi_results,
        (uint32_t)results_cap,
        &out_len
    );

    free(ffi_args);

    if (rc != ZYGOS_SUCCESS) {
        free(ffi_results);
        capture_and_clear_host_exception(instance->engine, "WebAssembly typed invocation failed");
        return rc;
    }

    size_t copy_count = out_len < results_cap ? out_len : results_cap;
    for (size_t i = 0; i < copy_count; i++) {
        results[i].kind = (zygos_val_kind_t)ffi_results[i].kind;
        results[i].val.i64 = ffi_results[i].val.i64;
    }
    free(ffi_results);

    if (out_results_len) *out_results_len = copy_count;
    set_engine_error(instance->engine, NULL);
    return ZYGOS_SUCCESS;
}

uint8_t* zygos_instance_memory(zygos_instance_t* instance, size_t* out_size) {
    if (out_size) *out_size = 0;
    if (!instance || !instance->engine || !instance->engine->store || !instance->raw_instance) {
        return NULL;
    }
    return zygos_instance_get_memory(instance->engine->store, instance->raw_instance, out_size);
}
