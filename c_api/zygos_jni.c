/**
 * ZYGOS Java Native Interface (JNI) Bridge
 * Provides high-performance C bridge for com.zygos.ZygosRuntime
 * (C) 2026 ZYGOS Contributors - MIT License
 */

#include <limits.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if defined(__has_include)
#  if __has_include(<jni.h>)
#    include <jni.h>
#  else
#    error "jni.h is required to compile zygos_jni.c; provide JDK include paths (-I$JAVA_HOME/include)"
#  endif
#else
#  include <jni.h>
#endif

#include "../src/zygos.h"

typedef struct {
    uint32_t abi_version;
} zygos_jni_engine_t;

typedef struct {
    zygos_store_t* store;
    zygos_instance_t* instance;
    zygos_linker_t* linker;
    zygos_module_t* module;
    bool owns_store;
} zygos_jni_instance_holder_t;

static void throw_java_exception(JNIEnv* env, const char* class_name, const char* message) {
    if (!env || (*env)->ExceptionCheck(env)) return;
    jclass cls = (*env)->FindClass(env, class_name);
    if (cls) {
        (*env)->ThrowNew(env, cls, message ? message : "Unknown ZYGOS JNI error");
    }
}

static void throw_store_or_runtime_exception(JNIEnv* env, zygos_store_t* store, const char* fallback_msg) {
    char buf[512];
    const char* msg_to_throw = fallback_msg;

    if (store) {
        size_t exc_len = 0;
        const uint8_t* exc = zygos_get_host_exception(store, &exc_len);
        if (exc && exc_len > 0) {
            size_t copy_len = exc_len < sizeof(buf) - 1 ? exc_len : sizeof(buf) - 1;
            memcpy(buf, exc, copy_len);
            buf[copy_len] = '\0';
            msg_to_throw = buf;
            zygos_clear_host_exception(store);
        }
    }

    throw_java_exception(env, "java/lang/RuntimeException", msg_to_throw);
}

JNIEXPORT jlong JNICALL Java_com_zygos_ZygosRuntime_nativeEngineNew(JNIEnv* env, jclass clazz) {
    (void)clazz;
    uint32_t ver = zygos_version();
    if (ver / 1000000u != ZYGOS_VERSION_MAJOR) {
        throw_java_exception(env, "java/lang/UnsatisfiedLinkError", "Incompatible libzygos ABI major version");
        return 0;
    }

    zygos_jni_engine_t* engine = (zygos_jni_engine_t*)malloc(sizeof(zygos_jni_engine_t));
    if (!engine) {
        throw_java_exception(env, "java/lang/OutOfMemoryError", "Failed to allocate ZYGOS JNI engine");
        return 0;
    }
    engine->abi_version = ver;
    return (jlong)(uintptr_t)engine;
}

JNIEXPORT void JNICALL Java_com_zygos_ZygosRuntime_nativeEngineFree(JNIEnv* env, jclass clazz, jlong ptr) {
    (void)env;
    (void)clazz;
    if (ptr != 0) {
        free((zygos_jni_engine_t*)(uintptr_t)ptr);
    }
}

JNIEXPORT jlong JNICALL Java_com_zygos_ZygosRuntime_nativeStoreNew(JNIEnv* env, jclass clazz, jlong enginePtr) {
    (void)clazz;
    if (enginePtr == 0) {
        throw_java_exception(env, "java/lang/IllegalStateException", "Invalid ZYGOS engine handle");
        return 0;
    }
    zygos_store_t* store = zygos_store_init();
    if (!store) {
        throw_java_exception(env, "java/lang/OutOfMemoryError", "Failed to initialize ZYGOS store");
        return 0;
    }
    return (jlong)(uintptr_t)store;
}

JNIEXPORT void JNICALL Java_com_zygos_ZygosRuntime_nativeStoreFree(JNIEnv* env, jclass clazz, jlong storePtr) {
    (void)env;
    (void)clazz;
    if (storePtr != 0) {
        zygos_store_deinit((zygos_store_t*)(uintptr_t)storePtr);
    }
}

JNIEXPORT jlong JNICALL Java_com_zygos_ZygosRuntime_nativeInstanceInstantiate(
    JNIEnv* env,
    jclass clazz,
    jlong storePtr,
    jbyteArray wasmBytes
) {
    (void)clazz;
    if (!env || !wasmBytes) {
        throw_java_exception(env, "java/lang/IllegalArgumentException", "wasmBytes must not be null");
        return 0;
    }

    jsize len = (*env)->GetArrayLength(env, wasmBytes);
    if (len <= 0) {
        throw_java_exception(env, "java/lang/IllegalArgumentException", "wasmBytes must not be empty");
        return 0;
    }

    zygos_store_t* store = (zygos_store_t*)(uintptr_t)storePtr;
    bool owns_store = false;
    if (!store) {
        store = zygos_store_init();
        if (!store) {
            throw_java_exception(env, "java/lang/OutOfMemoryError", "Failed to initialize ZYGOS store");
            return 0;
        }
        owns_store = true;
    }

    jbyte* bytes = (*env)->GetByteArrayElements(env, wasmBytes, NULL);
    if (!bytes) {
        if (owns_store) zygos_store_deinit(store);
        return 0;
    }

    zygos_module_t* module = NULL;
    int32_t rc = zygos_module_decode((const uint8_t*)bytes, (size_t)len, &module);
    (*env)->ReleaseByteArrayElements(env, wasmBytes, bytes, JNI_ABORT);

    if (rc != ZYGOS_SUCCESS || !module) {
        if (owns_store) zygos_store_deinit(store);
        throw_java_exception(env, "java/lang/IllegalArgumentException", "Failed to decode or validate WebAssembly module");
        return 0;
    }

    zygos_linker_t* linker = zygos_linker_init();
    if (!linker) {
        zygos_module_deinit(module);
        if (owns_store) zygos_store_deinit(store);
        throw_java_exception(env, "java/lang/OutOfMemoryError", "Failed to initialize ZYGOS linker");
        return 0;
    }

    zygos_clear_host_exception(store);
    zygos_instance_t* instance = NULL;
    rc = zygos_instantiate(store, module, linker, &instance);

    if (rc != ZYGOS_SUCCESS || !instance) {
        zygos_module_deinit(module);
        zygos_linker_deinit(linker);
        throw_store_or_runtime_exception(env, store, "Failed to instantiate WebAssembly module");
        if (owns_store) zygos_store_deinit(store);
        return 0;
    }

    zygos_jni_instance_holder_t* holder = (zygos_jni_instance_holder_t*)malloc(sizeof(zygos_jni_instance_holder_t));
    if (!holder) {
        zygos_instance_deinit(instance);
        zygos_module_deinit(module);
        zygos_linker_deinit(linker);
        if (owns_store) zygos_store_deinit(store);
        throw_java_exception(env, "java/lang/OutOfMemoryError", "Failed to allocate JNI instance holder");
        return 0;
    }

    holder->store = store;
    holder->instance = instance;
    holder->linker = linker;
    holder->module = module;
    holder->owns_store = owns_store;

    return (jlong)(uintptr_t)holder;
}

JNIEXPORT jint JNICALL Java_com_zygos_ZygosRuntime_nativeInstanceInvokeI32(
    JNIEnv* env,
    jclass clazz,
    jlong instancePtr,
    jstring funcName,
    jintArray args
) {
    (void)clazz;
    if (!env || instancePtr == 0 || !funcName) {
        throw_java_exception(env, "java/lang/IllegalArgumentException", "Invalid instance or function name");
        return 0;
    }

    zygos_jni_instance_holder_t* holder = (zygos_jni_instance_holder_t*)(uintptr_t)instancePtr;
    if (!holder->store || !holder->instance) {
        throw_java_exception(env, "java/lang/IllegalStateException", "ZYGOS instance is closed or uninitialized");
        return 0;
    }

    jsize args_len = 0;
    if (args != NULL) {
        args_len = (*env)->GetArrayLength(env, args);
        if (args_len < 0) {
            throw_java_exception(env, "java/lang/IllegalArgumentException", "Negative argument array length");
            return 0;
        }
    }

    zygos_value stack_args[16];
    zygos_value* ffi_args = NULL;
    bool heap_allocated = false;

    if (args_len > 0) {
        if ((size_t)args_len <= sizeof(stack_args) / sizeof(stack_args[0])) {
            ffi_args = stack_args;
        } else {
            ffi_args = (zygos_value*)malloc(sizeof(zygos_value) * (size_t)args_len);
            if (!ffi_args) {
                throw_java_exception(env, "java/lang/OutOfMemoryError", "Failed to allocate argument buffer");
                return 0;
            }
            heap_allocated = true;
        }

        jint* raw_args = (*env)->GetIntArrayElements(env, args, NULL);
        if (!raw_args) {
            if (heap_allocated) free(ffi_args);
            return 0;
        }
        for (jsize i = 0; i < args_len; i++) {
            ffi_args[i].kind = ZYGOS_VAL_I32;
            ffi_args[i].val.i32 = raw_args[i];
        }
        (*env)->ReleaseIntArrayElements(env, args, raw_args, JNI_ABORT);
    }

    const char* c_func_name = (*env)->GetStringUTFChars(env, funcName, NULL);
    if (!c_func_name) {
        if (heap_allocated) free(ffi_args);
        return 0;
    }

    zygos_value result;
    memset(&result, 0, sizeof(result));
    size_t out_len = 0;

    zygos_clear_host_exception(holder->store);
    int32_t rc = zygos_invoke_by_name(
        holder->store,
        holder->instance,
        c_func_name,
        ffi_args,
        (uint32_t)args_len,
        &result,
        1,
        &out_len
    );

    (*env)->ReleaseStringUTFChars(env, funcName, c_func_name);
    if (heap_allocated) free(ffi_args);

    if (rc != ZYGOS_SUCCESS) {
        char err_buf[96];
        snprintf(err_buf, sizeof(err_buf), "WebAssembly invocation failed (code %d)", rc);
        throw_store_or_runtime_exception(env, holder->store, err_buf);
        return 0;
    }

    if (out_len == 0) {
        throw_java_exception(env, "java/lang/IllegalStateException", "WebAssembly function returned void; expected i32");
        return 0;
    }

    if (result.kind != ZYGOS_VAL_I32) {
        throw_java_exception(env, "java/lang/IllegalStateException", "WebAssembly return type mismatch; expected i32");
        return 0;
    }

    return (jint)result.val.i32;
}

JNIEXPORT void JNICALL Java_com_zygos_ZygosRuntime_nativeInstanceFree(JNIEnv* env, jclass clazz, jlong instancePtr) {
    (void)env;
    (void)clazz;
    if (instancePtr != 0) {
        zygos_jni_instance_holder_t* holder = (zygos_jni_instance_holder_t*)(uintptr_t)instancePtr;
        if (holder->instance) {
            zygos_instance_deinit(holder->instance);
            holder->instance = NULL;
        }
        if (holder->module) {
            zygos_module_deinit(holder->module);
            holder->module = NULL;
        }
        if (holder->linker) {
            zygos_linker_deinit(holder->linker);
            holder->linker = NULL;
        }
        if (holder->owns_store && holder->store) {
            zygos_store_deinit(holder->store);
            holder->store = NULL;
        }
        free(holder);
    }
}
