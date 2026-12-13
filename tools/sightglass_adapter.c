// ZYGOS Sightglass Engine Adapter for Bytecode Alliance Benchmarks
// Implements the Sightglass C Engine API contract for benchmarking ZYGOS.

#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include "zygos.h"

typedef struct {
    zygos_store_t* store;
    zygos_linker_t* linker;
    zygos_module_t* module;
    zygos_instance_t* instance;
} sightglass_engine_t;

sightglass_engine_t* sightglass_engine_new(const uint8_t* wasm_bytes, size_t wasm_len) {
    if (!wasm_bytes || wasm_len == 0) return NULL;
    if (zygos_version() / 1000000 != ZYGOS_VERSION_MAJOR) return NULL;

    sightglass_engine_t* engine = (sightglass_engine_t*)malloc(sizeof(sightglass_engine_t));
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

    int32_t rc = zygos_module_decode(wasm_bytes, wasm_len, &engine->module);
    if (rc != ZYGOS_SUCCESS || !engine->module) {
        zygos_linker_deinit(engine->linker);
        zygos_store_deinit(engine->store);
        free(engine);
        return NULL;
    }

    rc = zygos_instantiate(engine->store, engine->module, engine->linker, &engine->instance);
    if (rc != ZYGOS_SUCCESS || !engine->instance) {
        zygos_module_deinit(engine->module);
        zygos_linker_deinit(engine->linker);
        zygos_store_deinit(engine->store);
        free(engine);
        return NULL;
    }

    return engine;
}

int sightglass_engine_execute(sightglass_engine_t* engine, const char* func_name) {
    if (!engine || !engine->instance || !engine->store) return -1;

    zygos_value results[4];
    memset(results, 0, sizeof(results));
    size_t results_len = 0;

    int32_t rc = zygos_invoke_by_name(
        engine->store,
        engine->instance,
        func_name ? func_name : "_start",
        NULL,
        0,
        results,
        4,
        &results_len
    );
    return (rc == ZYGOS_SUCCESS) ? 0 : (int)rc;
}

void sightglass_engine_free(sightglass_engine_t* engine) {
    if (!engine) return;
    if (engine->instance) zygos_instance_deinit(engine->instance);
    if (engine->module) zygos_module_deinit(engine->module);
    if (engine->linker) zygos_linker_deinit(engine->linker);
    if (engine->store) zygos_store_deinit(engine->store);
    free(engine);
}
