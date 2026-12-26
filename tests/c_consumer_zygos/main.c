// Downstream C consumer proof for the shipped zygos.h.
//
// Exercises the installed header the way a consumer of the library
// receives it: version handshake against the header macros, a plain
// store running the README square module end to end, and a
// memory-limited store running the same module, which gives
// zygos_store_init_limited an executed C call site. Compiled only
// against an installed prefix (include/zygos.h, lib/libzygos.so);
// never against the source tree.
#include "zygos.h"

#include <stdio.h>
#include <stdint.h>

// (module (func (export "square") (param i32) (result i32)
//   local.get 0 local.get 0 i32.mul))
static const uint8_t square_module[] = {
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x06, 0x01, 0x60, 0x01, 0x7f, 0x01, 0x7f,
    0x03, 0x02, 0x01, 0x00,
    0x07, 0x0a, 0x01, 0x06, 0x73, 0x71, 0x75, 0x61, 0x72, 0x65, 0x00, 0x00,
    0x0a, 0x09, 0x01, 0x07, 0x00, 0x20, 0x00, 0x20, 0x00, 0x6c, 0x0b
};

static int run_square(zygos_store_t* store, zygos_linker_t* linker,
                      zygos_module_t* module, int32_t input, int32_t* out) {
    zygos_instance_t* instance = NULL;
    if (zygos_instantiate(store, module, linker, &instance) != ZYGOS_SUCCESS) return 1;
    zygos_value args[1] = { { .kind = ZYGOS_VAL_I32, .val.i32 = input } };
    zygos_value results[1];
    size_t results_len = 0;
    int32_t rc = zygos_invoke_by_name(store, instance, "square",
                                      args, 1, results, 1, &results_len);
    if (rc == ZYGOS_SUCCESS) *out = results[0].val.i32;
    zygos_instance_deinit(instance);
    return rc == ZYGOS_SUCCESS ? 0 : 1;
}

int main(void) {
    // The handshake the header documents: the packed runtime version
    // must equal the version macros of the header itself.
    if (zygos_version() != ZYGOS_VERSION) {
        printf("zygos-consumer version mismatch: %u != %u\n",
               zygos_version(), (unsigned)ZYGOS_VERSION);
        return 1;
    }

    zygos_module_t* module = NULL;
    if (zygos_module_decode(square_module, sizeof(square_module), &module) != ZYGOS_SUCCESS) {
        printf("zygos-consumer decode failed\n");
        return 1;
    }
    zygos_linker_t* linker = zygos_linker_init();
    if (linker == NULL) return 1;

    int32_t out = 0;
    zygos_store_t* store = zygos_store_init();
    if (store == NULL) return 1;
    if (run_square(store, linker, module, 5, &out) != 0 || out != 25) {
        printf("zygos-consumer plain store failed\n");
        return 1;
    }
    printf("zygos-consumer square(5) = %d\n", out);
    zygos_store_deinit(store);

    // A memory-limited store with a generous ceiling runs the same
    // module; the ceiling binds only past the limit.
    zygos_store_t* limited = zygos_store_init_limited(256u * 1024u * 1024u);
    if (limited == NULL) return 1;
    if (run_square(limited, linker, module, 7, &out) != 0 || out != 49) {
        printf("zygos-consumer limited store failed\n");
        return 1;
    }
    printf("zygos-consumer limited square(7) = %d\n", out);
    zygos_store_deinit(limited);

    zygos_linker_deinit(linker);
    zygos_module_deinit(module);
    return 0;
}
