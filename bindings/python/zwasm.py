import ctypes
import os
import sys
import weakref

# ZYGOS FFI C-types definition (matches src/zygos.h)
ZYGOS_SUCCESS = 0
ZYGOS_ERROR_DECODE = 1
ZYGOS_ERROR_VALIDATE = 2
ZYGOS_ERROR_INSTANTIATE = 3
ZYGOS_ERROR_INVOKE = 4

ZYGOS_VAL_I32 = 0
ZYGOS_VAL_I64 = 1
ZYGOS_VAL_F32 = 2
ZYGOS_VAL_F64 = 3
ZYGOS_VAL_EXTERNREF = 4
ZYGOS_VAL_FUNCREF = 5


class ZygosValueUnion(ctypes.Union):
    _fields_ = [
        ("i32", ctypes.c_int32),
        ("i64", ctypes.c_int64),
        ("f32", ctypes.c_float),
        ("f64", ctypes.c_double),
        ("ref", ctypes.c_void_p),
    ]


class ZygosValue(ctypes.Structure):
    _fields_ = [
        ("kind", ctypes.c_uint32),
        ("val", ZygosValueUnion),
    ]

    def to_py(self):
        kind = self.kind
        if kind == ZYGOS_VAL_I32:
            return self.val.i32
        if kind == ZYGOS_VAL_I64:
            return self.val.i64
        if kind == ZYGOS_VAL_F32:
            return self.val.f32
        if kind == ZYGOS_VAL_F64:
            return self.val.f64
        if kind in (ZYGOS_VAL_EXTERNREF, ZYGOS_VAL_FUNCREF):
            return self.val.ref
        return None

    @staticmethod
    def from_py(val, kind):
        zval = ZygosValue()
        zval.kind = int(kind)
        if kind == ZYGOS_VAL_I32:
            zval.val.i32 = int(val)
        elif kind == ZYGOS_VAL_I64:
            zval.val.i64 = int(val)
        elif kind == ZYGOS_VAL_F32:
            zval.val.f32 = float(val)
        elif kind == ZYGOS_VAL_F64:
            zval.val.f64 = float(val)
        elif kind in (ZYGOS_VAL_EXTERNREF, ZYGOS_VAL_FUNCREF):
            zval.val.ref = ctypes.c_void_p(val) if val else None
        else:
            raise ValueError(f"Unsupported zygos_val_kind: {kind}")
        return zval


# C callback signature for host functions (matches src/zygos.h):
# void (*zygos_host_fn)(zygos_store_t* store, const zygos_value* args, zygos_value* results)
ZYGOS_HOST_FN_TYPE = ctypes.CFUNCTYPE(
    None,
    ctypes.c_void_p,
    ctypes.POINTER(ZygosValue),
    ctypes.POINTER(ZygosValue),
)

_dll = None


def _load_dll():
    global _dll
    if _dll is not None:
        return _dll

    lib_name = (
        "zygos.dll"
        if sys.platform == "win32"
        else ("libzygos.dylib" if sys.platform == "darwin" else "libzygos.so")
    )
    here = os.path.dirname(os.path.abspath(__file__))
    possible_paths = [
        os.path.join(here, lib_name),
        os.path.join(here, "..", "..", "zig-out", "lib", lib_name),
        os.path.join(here, "..", "..", "zig-out", "bin", lib_name),
        os.path.join(here, "..", "..", "..", "zig-out", "lib", lib_name),
        os.path.join(here, "..", "..", "..", "zig-out", "bin", lib_name),
        lib_name,
    ]
    for p in possible_paths:
        try:
            _dll = ctypes.CDLL(p)
            break
        except OSError:
            continue

    if _dll is None:
        raise RuntimeError(f"Failed to load zygos dynamic library ({lib_name})")

    _dll.zygos_version.restype = ctypes.c_uint32
    _dll.zygos_version.argtypes = []

    _dll.zygos_store_init.restype = ctypes.c_void_p
    _dll.zygos_store_init.argtypes = []

    _dll.zygos_store_deinit.restype = None
    _dll.zygos_store_deinit.argtypes = [ctypes.c_void_p]

    _dll.zygos_linker_init.restype = ctypes.c_void_p
    _dll.zygos_linker_init.argtypes = []

    _dll.zygos_linker_deinit.restype = None
    _dll.zygos_linker_deinit.argtypes = [ctypes.c_void_p]

    _dll.zygos_module_decode.restype = ctypes.c_int32
    _dll.zygos_module_decode.argtypes = [
        ctypes.POINTER(ctypes.c_uint8),
        ctypes.c_size_t,
        ctypes.POINTER(ctypes.c_void_p),
    ]

    _dll.zygos_module_deinit.restype = None
    _dll.zygos_module_deinit.argtypes = [ctypes.c_void_p]

    _dll.zygos_instantiate.restype = ctypes.c_int32
    _dll.zygos_instantiate.argtypes = [
        ctypes.c_void_p,
        ctypes.c_void_p,
        ctypes.c_void_p,
        ctypes.POINTER(ctypes.c_void_p),
    ]

    _dll.zygos_instance_deinit.restype = None
    _dll.zygos_instance_deinit.argtypes = [ctypes.c_void_p]

    _dll.zygos_invoke.restype = ctypes.c_int32
    _dll.zygos_invoke.argtypes = [
        ctypes.c_void_p,
        ctypes.c_void_p,
        ctypes.c_uint32,
        ctypes.POINTER(ZygosValue),
        ctypes.c_uint32,
        ctypes.POINTER(ZygosValue),
        ctypes.c_uint32,
        ctypes.POINTER(ctypes.c_size_t),
    ]

    _dll.zygos_invoke_by_name.restype = ctypes.c_int32
    _dll.zygos_invoke_by_name.argtypes = [
        ctypes.c_void_p,
        ctypes.c_void_p,
        ctypes.c_char_p,
        ctypes.POINTER(ZygosValue),
        ctypes.c_uint32,
        ctypes.POINTER(ZygosValue),
        ctypes.c_uint32,
        ctypes.POINTER(ctypes.c_size_t),
    ]

    _dll.zygos_linker_define_func.restype = ctypes.c_int32
    _dll.zygos_linker_define_func.argtypes = [
        ctypes.c_void_p,
        ctypes.c_void_p,
        ctypes.c_char_p,
        ctypes.c_char_p,
        ctypes.POINTER(ctypes.c_uint8),
        ctypes.c_uint32,
        ctypes.POINTER(ctypes.c_uint8),
        ctypes.c_uint32,
        ZYGOS_HOST_FN_TYPE,
    ]

    _dll.zygos_instance_get_memory.restype = ctypes.POINTER(ctypes.c_uint8)
    _dll.zygos_instance_get_memory.argtypes = [
        ctypes.c_void_p,
        ctypes.c_void_p,
        ctypes.POINTER(ctypes.c_size_t),
    ]

    _dll.zygos_set_host_exception.restype = None
    _dll.zygos_set_host_exception.argtypes = [ctypes.c_void_p, ctypes.c_char_p]

    _dll.zygos_get_host_exception.restype = ctypes.POINTER(ctypes.c_uint8)
    _dll.zygos_get_host_exception.argtypes = [
        ctypes.c_void_p,
        ctypes.POINTER(ctypes.c_size_t),
    ]

    _dll.zygos_clear_host_exception.restype = None
    _dll.zygos_clear_host_exception.argtypes = [ctypes.c_void_p]

    return _dll


class ZygosError(Exception):
    def __init__(self, code, context=""):
        super().__init__(f"ZYGOS Error {code} in context: {context}")
        self.code = code


def _check(rc, context="", store=None):
    if rc != ZYGOS_SUCCESS:
        if store is not None and getattr(store, "ptr", None):
            host_err = store.get_host_exception()
            if host_err:
                store.clear_host_exception()
                raise ZygosError(rc, f"{context}: {host_err}")
        raise ZygosError(rc, context)


class Store:
    def __init__(self):
        self._dll = _load_dll()
        self.ptr = self._dll.zygos_store_init()
        self._callbacks = []
        self._instances = weakref.WeakSet()
        if not self.ptr:
            raise RuntimeError("Failed to create ZYGOS Store")

    def get_host_exception(self):
        if not self.ptr:
            return None
        out_len = ctypes.c_size_t(0)
        ptr = self._dll.zygos_get_host_exception(self.ptr, ctypes.byref(out_len))
        if not ptr or out_len.value == 0:
            return None
        return ctypes.string_at(ptr, out_len.value).decode("utf-8", errors="replace")

    def clear_host_exception(self):
        if self.ptr:
            self._dll.zygos_clear_host_exception(self.ptr)

    def close(self):
        if hasattr(self, "_instances"):
            for inst in list(self._instances):
                inst.close()
            self._instances.clear()
        if getattr(self, "ptr", None):
            self._dll.zygos_store_deinit(self.ptr)
            self.ptr = None
        if hasattr(self, "_callbacks"):
            self._callbacks.clear()

    def __del__(self):
        self.close()


class Linker:
    def __init__(self):
        self._dll = _load_dll()
        self.ptr = self._dll.zygos_linker_init()
        self._callbacks = []  # Retain references to Python callbacks
        if not self.ptr:
            raise RuntimeError("Failed to create ZYGOS Linker")

    def close(self):
        if getattr(self, "ptr", None):
            self._dll.zygos_linker_deinit(self.ptr)
            self.ptr = None

    def __del__(self):
        self.close()

    def define_func(self, store, module_name, name, param_types, result_types, py_callback):
        if not self.ptr or not getattr(store, "ptr", None):
            raise RuntimeError("Linker or Store is closed")
        if len(param_types) > 0xFFFFFFFF or len(result_types) > 0xFFFFFFFF:
            raise OverflowError("Parameter or result count exceeds uint32 maximum")

        dll = self._dll
        c_params = (ctypes.c_uint8 * len(param_types))(*param_types) if param_types else None
        c_results = (ctypes.c_uint8 * len(result_types))(*result_types) if result_types else None
        num_params = len(param_types)
        num_results = len(result_types)

        def ffi_callback(store_ptr, args_ptr, res_ptr):
            try:
                args = [args_ptr[i].to_py() for i in range(num_params)]
                results = py_callback(*args)
                if num_results == 0 or results is None:
                    res_list = []
                elif num_results == 1 and not isinstance(results, (list, tuple)):
                    res_list = [results]
                else:
                    res_list = list(results)

                for i in range(min(num_results, len(res_list))):
                    res_ptr[i] = ZygosValue.from_py(res_list[i], result_types[i])
            except Exception as e:
                dll.zygos_set_host_exception(store_ptr, str(e).encode("utf-8"))

        c_callback = ZYGOS_HOST_FN_TYPE(ffi_callback)
        self._callbacks.append(c_callback)
        store._callbacks.append(c_callback)

        rc = dll.zygos_linker_define_func(
            store.ptr,
            self.ptr,
            module_name.encode("utf-8"),
            name.encode("utf-8"),
            c_params,
            num_params,
            c_results,
            num_results,
            c_callback,
        )
        _check(rc, "define_func", store)


class Module:
    def __init__(self, bytecode):
        self._dll = _load_dll()
        if not bytecode:
            raise ValueError("WebAssembly bytecode must not be empty")
        c_bytecode = (ctypes.c_uint8 * len(bytecode)).from_buffer_copy(bytecode)
        self.ptr = ctypes.c_void_p()
        rc = self._dll.zygos_module_decode(c_bytecode, len(bytecode), ctypes.byref(self.ptr))
        _check(rc, "module_decode")
        if not self.ptr:
            raise RuntimeError("zygos_module_decode returned null handle")

    def close(self):
        if getattr(self, "ptr", None):
            self._dll.zygos_module_deinit(self.ptr)
            self.ptr = None

    def __del__(self):
        self.close()


class Instance:
    def __init__(self, store, module, linker=None):
        if not getattr(store, "ptr", None):
            raise RuntimeError("Store is closed")
        if not getattr(module, "ptr", None):
            raise RuntimeError("Module is closed")
        linker_ptr = linker.ptr if linker is not None else None
        if linker is not None and not linker_ptr:
            raise RuntimeError("Linker is closed")

        self._dll = _load_dll()
        self.store = store
        self.module = module
        self.ptr = ctypes.c_void_p()
        store.clear_host_exception()
        rc = self._dll.zygos_instantiate(store.ptr, module.ptr, linker_ptr, ctypes.byref(self.ptr))
        _check(rc, "instantiate", store)
        if not self.ptr:
            raise RuntimeError("zygos_instantiate returned null handle")
        if hasattr(store, "_instances"):
            store._instances.add(self)

    def close(self):
        if getattr(self, "ptr", None):
            if getattr(getattr(self, "store", None), "ptr", None):
                self._dll.zygos_instance_deinit(self.ptr)
            self.ptr = None

    def __del__(self):
        self.close()

    def invoke(self, store, func_idx, args, arg_kinds, result_kinds=None, results_cap=16):
        if not self.ptr or not getattr(store, "ptr", None):
            raise RuntimeError("Instance or Store is closed")
        if len(args) > 0xFFFFFFFF or results_cap > 0xFFFFFFFF:
            raise OverflowError("Argument or result count exceeds uint32 maximum")

        c_args = (ZygosValue * len(args))() if args else None
        for i, (arg, kind) in enumerate(zip(args, arg_kinds)):
            c_args[i] = ZygosValue.from_py(arg, kind)

        c_results = (ZygosValue * results_cap)()
        out_len = ctypes.c_size_t(0)

        store.clear_host_exception()
        rc = self._dll.zygos_invoke(
            store.ptr,
            self.ptr,
            int(func_idx),
            c_args,
            len(args),
            c_results,
            results_cap,
            ctypes.byref(out_len),
        )
        _check(rc, "invoke", store)
        count = min(out_len.value, results_cap)
        return [c_results[i].to_py() for i in range(count)]

    def invoke_by_name(self, store, name, args, arg_kinds, result_kinds=None, results_cap=16):
        if not self.ptr or not getattr(store, "ptr", None):
            raise RuntimeError("Instance or Store is closed")
        if len(args) > 0xFFFFFFFF or results_cap > 0xFFFFFFFF:
            raise OverflowError("Argument or result count exceeds uint32 maximum")

        c_args = (ZygosValue * len(args))() if args else None
        for i, (arg, kind) in enumerate(zip(args, arg_kinds)):
            c_args[i] = ZygosValue.from_py(arg, kind)

        c_results = (ZygosValue * results_cap)()
        out_len = ctypes.c_size_t(0)

        store.clear_host_exception()
        rc = self._dll.zygos_invoke_by_name(
            store.ptr,
            self.ptr,
            name.encode("utf-8"),
            c_args,
            len(args),
            c_results,
            results_cap,
            ctypes.byref(out_len),
        )
        _check(rc, "invoke_by_name", store)
        count = min(out_len.value, results_cap)
        return [c_results[i].to_py() for i in range(count)]

    def get_memory(self, store):
        if not self.ptr or not getattr(store, "ptr", None):
            raise RuntimeError("Instance or Store is closed")
        out_size = ctypes.c_size_t(0)
        ptr = self._dll.zygos_instance_get_memory(store.ptr, self.ptr, ctypes.byref(out_size))
        if not ptr or out_size.value == 0:
            return None
        addr = ctypes.cast(ptr, ctypes.c_void_p).value
        buf = (ctypes.c_uint8 * out_size.value).from_address(addr)
        buf._zygos_owner = (self, store)
        return memoryview(buf).cast("B")
