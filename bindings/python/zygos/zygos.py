# ZYGOS Python High-Performance CFFI/ctypes SDK Bindings
# (C) 2026 ZYGOS Contributors - MIT License

import ctypes
import os
import sys
import weakref
from typing import Any, List, Optional, Union

ZYGOS_SUCCESS = 0
ZYGOS_ERROR_DECODE = 1
ZYGOS_ERROR_VALIDATE = 2
ZYGOS_ERROR_INSTANTIATE = 3
ZYGOS_ERROR_INVOKE = 4


class ZygosValKind:
    I32 = 0
    I64 = 1
    F32 = 2
    F64 = 3
    EXTERN_REF = 4
    FUNC_REF = 5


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

    @classmethod
    def from_i32(cls, v: int) -> "ZygosValue":
        res = cls()
        res.kind = ZygosValKind.I32
        res.val.i32 = v
        return res

    @classmethod
    def from_i64(cls, v: int) -> "ZygosValue":
        res = cls()
        res.kind = ZygosValKind.I64
        res.val.i64 = v
        return res

    @classmethod
    def from_f32(cls, v: float) -> "ZygosValue":
        res = cls()
        res.kind = ZygosValKind.F32
        res.val.f32 = v
        return res

    @classmethod
    def from_f64(cls, v: float) -> "ZygosValue":
        res = cls()
        res.kind = ZygosValKind.F64
        res.val.f64 = v
        return res

    @classmethod
    def from_ref(cls, ptr: Optional[int], kind: int = ZygosValKind.EXTERN_REF) -> "ZygosValue":
        res = cls()
        res.kind = kind
        res.val.ref = ctypes.c_void_p(ptr) if ptr else None
        return res

    def unwrap(self) -> Any:
        if self.kind == ZygosValKind.I32:
            return self.val.i32
        if self.kind == ZygosValKind.I64:
            return self.val.i64
        if self.kind == ZygosValKind.F32:
            return self.val.f32
        if self.kind == ZygosValKind.F64:
            return self.val.f64
        if self.kind in (ZygosValKind.EXTERN_REF, ZygosValKind.FUNC_REF):
            return self.val.ref
        return None


def _load_zygos_lib(custom_path: Optional[str] = None) -> ctypes.CDLL:
    if custom_path and os.path.exists(custom_path):
        return ctypes.CDLL(custom_path)

    lib_name = (
        "zygos.dll"
        if sys.platform == "win32"
        else ("libzygos.dylib" if sys.platform == "darwin" else "libzygos.so")
    )
    here = os.path.dirname(os.path.abspath(__file__))
    search_paths = [
        os.path.join(here, lib_name),
        os.path.join(here, "..", "..", "..", "zig-out", "lib", lib_name),
        os.path.join(here, "..", "..", "..", "zig-out", "bin", lib_name),
        os.path.join(os.getcwd(), "zig-out", "lib", lib_name),
        os.path.join(os.getcwd(), "zig-out", "bin", lib_name),
        lib_name,
    ]

    for path in search_paths:
        if os.path.exists(path):
            try:
                return ctypes.CDLL(path)
            except OSError:
                pass

    try:
        return ctypes.CDLL(lib_name)
    except OSError as e:
        raise RuntimeError(f"Could not load ZYGOS shared library ({lib_name}): {e}")


_LIB = None


def get_lib() -> ctypes.CDLL:
    global _LIB
    if _LIB is None:
        _LIB = _load_zygos_lib()
        _setup_prototypes(_LIB)
    return _LIB


HOST_FN_TYPE = ctypes.CFUNCTYPE(
    None, ctypes.c_void_p, ctypes.POINTER(ZygosValue), ctypes.POINTER(ZygosValue)
)


def _setup_prototypes(lib: ctypes.CDLL):
    lib.zygos_version.restype = ctypes.c_uint32
    lib.zygos_version.argtypes = []

    lib.zygos_store_init.restype = ctypes.c_void_p
    lib.zygos_store_init.argtypes = []

    lib.zygos_store_deinit.restype = None
    lib.zygos_store_deinit.argtypes = [ctypes.c_void_p]

    lib.zygos_linker_init.restype = ctypes.c_void_p
    lib.zygos_linker_init.argtypes = []

    lib.zygos_linker_deinit.restype = None
    lib.zygos_linker_deinit.argtypes = [ctypes.c_void_p]

    lib.zygos_module_decode.restype = ctypes.c_int32
    lib.zygos_module_decode.argtypes = [
        ctypes.POINTER(ctypes.c_uint8),
        ctypes.c_size_t,
        ctypes.POINTER(ctypes.c_void_p),
    ]

    lib.zygos_module_deinit.restype = None
    lib.zygos_module_deinit.argtypes = [ctypes.c_void_p]

    lib.zygos_instantiate.restype = ctypes.c_int32
    lib.zygos_instantiate.argtypes = [
        ctypes.c_void_p,
        ctypes.c_void_p,
        ctypes.c_void_p,
        ctypes.POINTER(ctypes.c_void_p),
    ]

    lib.zygos_instance_deinit.restype = None
    lib.zygos_instance_deinit.argtypes = [ctypes.c_void_p]

    lib.zygos_invoke.restype = ctypes.c_int32
    lib.zygos_invoke.argtypes = [
        ctypes.c_void_p,
        ctypes.c_void_p,
        ctypes.c_uint32,
        ctypes.POINTER(ZygosValue),
        ctypes.c_uint32,
        ctypes.POINTER(ZygosValue),
        ctypes.c_uint32,
        ctypes.POINTER(ctypes.c_size_t),
    ]

    lib.zygos_invoke_by_name.restype = ctypes.c_int32
    lib.zygos_invoke_by_name.argtypes = [
        ctypes.c_void_p,
        ctypes.c_void_p,
        ctypes.c_char_p,
        ctypes.POINTER(ZygosValue),
        ctypes.c_uint32,
        ctypes.POINTER(ZygosValue),
        ctypes.c_uint32,
        ctypes.POINTER(ctypes.c_size_t),
    ]

    lib.zygos_linker_define_func.restype = ctypes.c_int32
    lib.zygos_linker_define_func.argtypes = [
        ctypes.c_void_p,
        ctypes.c_void_p,
        ctypes.c_char_p,
        ctypes.c_char_p,
        ctypes.POINTER(ctypes.c_uint8),
        ctypes.c_uint32,
        ctypes.POINTER(ctypes.c_uint8),
        ctypes.c_uint32,
        HOST_FN_TYPE,
    ]

    lib.zygos_instance_get_memory.restype = ctypes.POINTER(ctypes.c_uint8)
    lib.zygos_instance_get_memory.argtypes = [
        ctypes.c_void_p,
        ctypes.c_void_p,
        ctypes.POINTER(ctypes.c_size_t),
    ]

    lib.zygos_guest_alloc.restype = ctypes.c_int32
    lib.zygos_guest_alloc.argtypes = [
        ctypes.c_void_p,
        ctypes.c_void_p,
        ctypes.c_size_t,
        ctypes.POINTER(ctypes.c_int32),
    ]

    lib.zygos_guest_free.restype = ctypes.c_int32
    lib.zygos_guest_free.argtypes = [
        ctypes.c_void_p,
        ctypes.c_void_p,
        ctypes.c_int32,
        ctypes.c_size_t,
    ]

    lib.zygos_guest_copy_string.restype = ctypes.c_int32
    lib.zygos_guest_copy_string.argtypes = [
        ctypes.c_void_p,
        ctypes.c_void_p,
        ctypes.c_char_p,
        ctypes.POINTER(ctypes.c_int32),
    ]

    lib.zygos_guest_copy_buffer.restype = ctypes.c_int32
    lib.zygos_guest_copy_buffer.argtypes = [
        ctypes.c_void_p,
        ctypes.c_void_p,
        ctypes.POINTER(ctypes.c_uint8),
        ctypes.c_size_t,
        ctypes.POINTER(ctypes.c_int32),
    ]

    lib.zygos_set_host_exception.restype = None
    lib.zygos_set_host_exception.argtypes = [ctypes.c_void_p, ctypes.c_char_p]

    lib.zygos_get_host_exception.restype = ctypes.POINTER(ctypes.c_uint8)
    lib.zygos_get_host_exception.argtypes = [
        ctypes.c_void_p,
        ctypes.POINTER(ctypes.c_size_t),
    ]

    lib.zygos_clear_host_exception.restype = None
    lib.zygos_clear_host_exception.argtypes = [ctypes.c_void_p]


class Store:
    def __init__(self):
        self.lib = get_lib()
        self.ptr = self.lib.zygos_store_init()
        self._callbacks = []
        self._instances = weakref.WeakSet()
        if not self.ptr:
            raise RuntimeError("Failed to initialize ZYGOS Store")

    @classmethod
    def version(cls) -> int:
        return get_lib().zygos_version()

    def get_host_exception(self) -> Optional[str]:
        if not self.ptr:
            return None
        out_len = ctypes.c_size_t(0)
        ptr = self.lib.zygos_get_host_exception(self.ptr, ctypes.byref(out_len))
        if not ptr or out_len.value == 0:
            return None
        return ctypes.string_at(ptr, out_len.value).decode("utf-8", errors="replace")

    def clear_host_exception(self):
        if self.ptr:
            self.lib.zygos_clear_host_exception(self.ptr)

    def close(self):
        if hasattr(self, "_instances"):
            for inst in list(self._instances):
                inst.close()
            self._instances.clear()
        if getattr(self, "ptr", None):
            self.lib.zygos_store_deinit(self.ptr)
            self.ptr = None
        if hasattr(self, "_callbacks"):
            self._callbacks.clear()

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc_val, exc_tb):
        self.close()

    def __del__(self):
        self.close()


class Linker:
    def __init__(self):
        self.lib = get_lib()
        self.ptr = self.lib.zygos_linker_init()
        self._callbacks = []
        if not self.ptr:
            raise RuntimeError("Failed to initialize ZYGOS Linker")

    def define_func(
        self,
        store: Store,
        module_name: str,
        name: str,
        param_types: List[int],
        result_types: List[int],
        fn,
    ):
        if not self.ptr or not getattr(store, "ptr", None):
            raise RuntimeError("Linker or Store is closed")
        if len(param_types) > 0xFFFFFFFF or len(result_types) > 0xFFFFFFFF:
            raise OverflowError("Parameter or result count exceeds uint32 maximum")

        c_params = (ctypes.c_uint8 * len(param_types))(*param_types) if param_types else None
        c_results = (ctypes.c_uint8 * len(result_types))(*result_types) if result_types else None
        num_params = len(param_types)
        num_results = len(result_types)
        lib = self.lib

        def wrapper(s_ptr, args_ptr, res_ptr):
            try:
                args = [args_ptr[i].unwrap() for i in range(num_params)]
                out = fn(*args)
                if num_results == 0 or out is None:
                    res_val = []
                elif num_results == 1 and not isinstance(out, (list, tuple)):
                    res_val = [out]
                else:
                    res_val = list(out)

                for idx, v in enumerate(res_val[:num_results]):
                    t = result_types[idx]
                    if t == ZygosValKind.I32:
                        res_ptr[idx] = ZygosValue.from_i32(int(v))
                    elif t == ZygosValKind.I64:
                        res_ptr[idx] = ZygosValue.from_i64(int(v))
                    elif t == ZygosValKind.F32:
                        res_ptr[idx] = ZygosValue.from_f32(float(v))
                    elif t == ZygosValKind.F64:
                        res_ptr[idx] = ZygosValue.from_f64(float(v))
                    elif t in (ZygosValKind.EXTERN_REF, ZygosValKind.FUNC_REF):
                        res_ptr[idx] = ZygosValue.from_ref(v, t)
            except Exception as e:
                lib.zygos_set_host_exception(s_ptr, str(e).encode("utf-8"))

        cb = HOST_FN_TYPE(wrapper)
        self._callbacks.append(cb)
        store._callbacks.append(cb)

        rc = self.lib.zygos_linker_define_func(
            store.ptr,
            self.ptr,
            module_name.encode("utf-8"),
            name.encode("utf-8"),
            c_params,
            num_params,
            c_results,
            num_results,
            cb,
        )
        if rc != ZYGOS_SUCCESS:
            raise RuntimeError(f"Failed to define host function '{module_name}.{name}' (code {rc})")

    def close(self):
        if getattr(self, "ptr", None):
            self.lib.zygos_linker_deinit(self.ptr)
            self.ptr = None

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc_val, exc_tb):
        self.close()

    def __del__(self):
        self.close()


class Module:
    def __init__(self, wasm_bytes: bytes):
        if not wasm_bytes:
            raise ValueError("wasm_bytes must not be empty")
        self.lib = get_lib()
        self.ptr = ctypes.c_void_p()
        c_bytes = (ctypes.c_uint8 * len(wasm_bytes)).from_buffer_copy(wasm_bytes)
        rc = self.lib.zygos_module_decode(c_bytes, len(wasm_bytes), ctypes.byref(self.ptr))
        if rc != ZYGOS_SUCCESS or not self.ptr:
            raise RuntimeError(f"Failed to decode WASM module (code {rc})")

    @classmethod
    def from_file(cls, path: str) -> "Module":
        with open(path, "rb") as f:
            return cls(f.read())

    def close(self):
        if getattr(self, "ptr", None):
            self.lib.zygos_module_deinit(self.ptr)
            self.ptr = None

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc_val, exc_tb):
        self.close()

    def __del__(self):
        self.close()


class Instance:
    def __init__(self, store: Store, module: Module, linker: Optional[Linker] = None):
        if not getattr(store, "ptr", None):
            raise RuntimeError("Store is closed")
        if not getattr(module, "ptr", None):
            raise RuntimeError("Module is closed")
        linker_ptr = linker.ptr if linker is not None else None
        if linker is not None and not linker_ptr:
            raise RuntimeError("Linker is closed")

        self.lib = get_lib()
        self.store = store
        self.module = module
        self.ptr = ctypes.c_void_p()

        store.clear_host_exception()
        rc = self.lib.zygos_instantiate(store.ptr, module.ptr, linker_ptr, ctypes.byref(self.ptr))
        if rc != ZYGOS_SUCCESS or not self.ptr:
            err = store.get_host_exception()
            if err:
                store.clear_host_exception()
                raise RuntimeError(f"Failed to instantiate WASM module: {err} (code {rc})")
            raise RuntimeError(f"Failed to instantiate WASM module (code {rc})")
        if hasattr(store, "_instances"):
            store._instances.add(self)

    def _check_open(self):
        if not getattr(self, "ptr", None):
            raise RuntimeError("Instance is closed")
        if not getattr(self.store, "ptr", None):
            raise RuntimeError("Parent Store is closed")

    def invoke(self, name_or_idx: Union[str, int], *args: Any) -> Any:
        self._check_open()
        if len(args) > 0xFFFFFFFF:
            raise OverflowError("Argument count exceeds uint32 maximum")

        raw_args = []
        for a in args:
            if isinstance(a, ZygosValue):
                raw_args.append(a)
            elif isinstance(a, bool):
                raw_args.append(ZygosValue.from_i32(1 if a else 0))
            elif isinstance(a, int):
                if -2147483648 <= a <= 2147483647:
                    raw_args.append(ZygosValue.from_i32(a))
                else:
                    raw_args.append(ZygosValue.from_i64(a))
            elif isinstance(a, float):
                raw_args.append(ZygosValue.from_f64(a))
            else:
                raw_args.append(ZygosValue.from_i32(int(a)))

        c_args = (ZygosValue * len(raw_args))(*raw_args) if raw_args else None
        c_results = (ZygosValue * 16)()
        out_len = ctypes.c_size_t(0)

        self.store.clear_host_exception()
        if isinstance(name_or_idx, str):
            rc = self.lib.zygos_invoke_by_name(
                self.store.ptr,
                self.ptr,
                name_or_idx.encode("utf-8"),
                c_args,
                len(raw_args),
                c_results,
                16,
                ctypes.byref(out_len),
            )
        else:
            rc = self.lib.zygos_invoke(
                self.store.ptr,
                self.ptr,
                int(name_or_idx),
                c_args,
                len(raw_args),
                c_results,
                16,
                ctypes.byref(out_len),
            )

        if rc != ZYGOS_SUCCESS:
            err = self.store.get_host_exception()
            if err:
                self.store.clear_host_exception()
                raise RuntimeError(f"Guest invocation failed with host exception: {err}")
            raise RuntimeError(f"Guest invocation failed with trap code: {rc}")

        count = min(out_len.value, 16)
        results = [c_results[i].unwrap() for i in range(count)]
        if len(results) == 0:
            return None
        if len(results) == 1:
            return results[0]
        return results

    def get_memory_view(self) -> Optional[memoryview]:
        self._check_open()
        out_size = ctypes.c_size_t(0)
        ptr = self.lib.zygos_instance_get_memory(self.store.ptr, self.ptr, ctypes.byref(out_size))
        if not ptr or out_size.value == 0:
            return None
        addr = ctypes.cast(ptr, ctypes.c_void_p).value
        buf = (ctypes.c_uint8 * out_size.value).from_address(addr)
        # Keep instance and store alive while the memoryview exists to guard against UAF
        buf._zygos_owner = (self, self.store)
        return memoryview(buf).cast("B")

    def guest_alloc(self, size: int) -> int:
        self._check_open()
        if size < 0:
            raise ValueError("size must be non-negative")
        out_offset = ctypes.c_int32(0)
        rc = self.lib.zygos_guest_alloc(self.store.ptr, self.ptr, size, ctypes.byref(out_offset))
        if rc != ZYGOS_SUCCESS:
            raise RuntimeError(f"Guest allocation failed with code {rc}")
        return out_offset.value

    def guest_free(self, offset: int, size: int):
        self._check_open()
        if size < 0:
            raise ValueError("size must be non-negative")
        rc = self.lib.zygos_guest_free(self.store.ptr, self.ptr, offset, size)
        if rc != ZYGOS_SUCCESS:
            raise RuntimeError(f"Guest free failed with code {rc}")

    def guest_copy_string(self, s: str) -> int:
        self._check_open()
        out_offset = ctypes.c_int32(0)
        rc = self.lib.zygos_guest_copy_string(
            self.store.ptr, self.ptr, s.encode("utf-8"), ctypes.byref(out_offset)
        )
        if rc != ZYGOS_SUCCESS:
            raise RuntimeError(f"Guest copy string failed with code {rc}")
        return out_offset.value

    def guest_copy_buffer(self, buf: bytes) -> int:
        self._check_open()
        out_offset = ctypes.c_int32(0)
        c_buf = (ctypes.c_uint8 * len(buf)).from_buffer_copy(buf) if buf else None
        rc = self.lib.zygos_guest_copy_buffer(
            self.store.ptr, self.ptr, c_buf, len(buf), ctypes.byref(out_offset)
        )
        if rc != ZYGOS_SUCCESS:
            raise RuntimeError(f"Guest copy buffer failed with code {rc}")
        return out_offset.value

    def close(self):
        if getattr(self, "ptr", None):
            if getattr(getattr(self, "store", None), "ptr", None):
                self.lib.zygos_instance_deinit(self.ptr)
            self.ptr = None

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc_val, exc_tb):
        self.close()

    def __del__(self):
        self.close()
