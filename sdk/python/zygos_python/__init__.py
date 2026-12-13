"""
ZYGOS Python SDK - High-Performance WebAssembly Native Runtime Bindings
PyO3/CFFI compatible with zero-copy NumPy and PyTorch DLPack integration.
(C) 2026 ZYGOS Contributors - MIT License
"""

import ctypes
import os
import sys
import weakref
from enum import IntEnum

ZYGOS_SUCCESS = 0
ZYGOS_ERROR_DECODE = 1
ZYGOS_ERROR_VALIDATE = 2
ZYGOS_ERROR_INSTANTIATE = 3
ZYGOS_ERROR_INVOKE = 4


class ValKind(IntEnum):
    I32 = 0
    I64 = 1
    F32 = 2
    F64 = 3
    EXTERNREF = 4
    FUNCREF = 5


class _ValUnion(ctypes.Union):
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
        ("val", _ValUnion),
    ]

    @staticmethod
    def i32(val: int) -> "ZygosValue":
        v = ZygosValue()
        v.kind = ValKind.I32
        v.val.i32 = val
        return v

    @staticmethod
    def i64(val: int) -> "ZygosValue":
        v = ZygosValue()
        v.kind = ValKind.I64
        v.val.i64 = val
        return v

    @staticmethod
    def f32(val: float) -> "ZygosValue":
        v = ZygosValue()
        v.kind = ValKind.F32
        v.val.f32 = val
        return v

    @staticmethod
    def f64(val: float) -> "ZygosValue":
        v = ZygosValue()
        v.kind = ValKind.F64
        v.val.f64 = val
        return v

    @staticmethod
    def ref(ptr, kind: ValKind = ValKind.EXTERNREF) -> "ZygosValue":
        v = ZygosValue()
        v.kind = int(kind)
        v.val.ref = ctypes.c_void_p(ptr) if ptr else None
        return v

    def to_python(self):
        if self.kind == ValKind.I32:
            return self.val.i32
        if self.kind == ValKind.I64:
            return self.val.i64
        if self.kind == ValKind.F32:
            return self.val.f32
        if self.kind == ValKind.F64:
            return self.val.f64
        if self.kind in (ValKind.EXTERNREF, ValKind.FUNCREF):
            return self.val.ref
        return None


HOST_FN_TYPE = ctypes.CFUNCTYPE(
    None,
    ctypes.c_void_p,
    ctypes.POINTER(ZygosValue),
    ctypes.POINTER(ZygosValue),
)


# DLPack Specification 2026 structs for zero-copy PyTorch/NumPy interop
class DLDevice(ctypes.Structure):
    _fields_ = [("device_type", ctypes.c_int32), ("device_id", ctypes.c_int32)]


class DLDataType(ctypes.Structure):
    _fields_ = [("code", ctypes.c_uint8), ("bits", ctypes.c_uint8), ("lanes", ctypes.c_uint16)]


class DLTensor(ctypes.Structure):
    _fields_ = [
        ("data", ctypes.c_void_p),
        ("device", DLDevice),
        ("ndim", ctypes.c_int32),
        ("dtype", DLDataType),
        ("shape", ctypes.POINTER(ctypes.c_int64)),
        ("strides", ctypes.POINTER(ctypes.c_int64)),
        ("byte_offset", ctypes.c_uint64),
    ]


class DLManagedTensor(ctypes.Structure):
    pass


DLManagedTensor_deleter = ctypes.CFUNCTYPE(None, ctypes.POINTER(DLManagedTensor))

DLManagedTensor._fields_ = [
    ("dl_tensor", DLTensor),
    ("manager_ctx", ctypes.c_void_p),
    ("deleter", DLManagedTensor_deleter),
]


class PyCapsuleStruct(ctypes.Structure):
    _fields_ = [
        ("ob_refcnt", ctypes.c_ssize_t),
        ("ob_type", ctypes.c_void_p),
        ("pointer", ctypes.c_void_p),
        ("name", ctypes.c_char_p),
        ("context", ctypes.c_void_p),
        ("destructor", ctypes.c_void_p),
    ]


# PyCapsule C-API function prototypes
ctypes.pythonapi.PyCapsule_New.restype = ctypes.py_object
ctypes.pythonapi.PyCapsule_New.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_void_p]

ctypes.pythonapi.PyCapsule_GetPointer.restype = ctypes.c_void_p
ctypes.pythonapi.PyCapsule_GetPointer.argtypes = [ctypes.py_object, ctypes.c_char_p]

ctypes.pythonapi.PyCapsule_GetName.restype = ctypes.c_char_p
ctypes.pythonapi.PyCapsule_GetName.argtypes = [ctypes.py_object]

ctypes.pythonapi.PyCapsule_SetName.restype = ctypes.c_int
ctypes.pythonapi.PyCapsule_SetName.argtypes = [ctypes.py_object, ctypes.c_char_p]

PyCapsule_Destructor = ctypes.CFUNCTYPE(None, ctypes.c_void_p)


class _DLPackHolder:
    def __init__(self, instance, shape_arr, strides_arr, dl_managed):
        self.instance = instance
        self.shape_arr = shape_arr
        self.strides_arr = strides_arr
        self.dl_managed = dl_managed


_active_dlpack_holders = {}


@DLManagedTensor_deleter
def _dlpack_managed_deleter(managed_ptr):
    if not managed_ptr:
        return
    ptr_val = ctypes.cast(managed_ptr, ctypes.c_void_p).value
    if ptr_val in _active_dlpack_holders:
        del _active_dlpack_holders[ptr_val]


@PyCapsule_Destructor
def _dlpack_capsule_destructor(capsule_ptr):
    if not capsule_ptr:
        return
    try:
        cap_struct = PyCapsuleStruct.from_address(capsule_ptr)
        if cap_struct.name == b"dltensor" and cap_struct.pointer:
            ptr_val = cap_struct.pointer
            if ptr_val in _active_dlpack_holders:
                del _active_dlpack_holders[ptr_val]
    except Exception:
        pass


# Load shared library
_pkg_dir = os.path.dirname(os.path.abspath(__file__))
_repo_root = os.path.abspath(os.path.join(_pkg_dir, "..", "..", ".."))
_platform_lib = (
    "zygos.dll"
    if sys.platform == "win32"
    else ("libzygos.dylib" if sys.platform == "darwin" else "libzygos.so")
)

_lib_names = [
    os.path.join(_pkg_dir, _platform_lib),
    os.path.join(_repo_root, "zig-out", "bin", _platform_lib),
    os.path.join(_repo_root, "zig-out", "lib", _platform_lib),
    _platform_lib,
]
_lib = None

for name in _lib_names:
    try:
        _lib = ctypes.CDLL(name)
        break
    except OSError:
        pass

if _lib is None:
    raise RuntimeError(
        f"Could not load native zygos library ({_platform_lib}). "
        "Ensure zig build has run and the shared library is available in PATH or zig-out."
    )

_lib.zygos_version.restype = ctypes.c_uint32
_lib.zygos_version.argtypes = []

_lib.zygos_store_init.restype = ctypes.c_void_p
_lib.zygos_store_init.argtypes = []
_lib.zygos_store_deinit.restype = None
_lib.zygos_store_deinit.argtypes = [ctypes.c_void_p]

_lib.zygos_linker_init.restype = ctypes.c_void_p
_lib.zygos_linker_init.argtypes = []
_lib.zygos_linker_deinit.restype = None
_lib.zygos_linker_deinit.argtypes = [ctypes.c_void_p]

_lib.zygos_module_decode.restype = ctypes.c_int32
_lib.zygos_module_decode.argtypes = [
    ctypes.POINTER(ctypes.c_uint8),
    ctypes.c_size_t,
    ctypes.POINTER(ctypes.c_void_p),
]
_lib.zygos_module_deinit.restype = None
_lib.zygos_module_deinit.argtypes = [ctypes.c_void_p]

_lib.zygos_instantiate.restype = ctypes.c_int32
_lib.zygos_instantiate.argtypes = [
    ctypes.c_void_p,
    ctypes.c_void_p,
    ctypes.c_void_p,
    ctypes.POINTER(ctypes.c_void_p),
]
_lib.zygos_instance_deinit.restype = None
_lib.zygos_instance_deinit.argtypes = [ctypes.c_void_p]

_lib.zygos_invoke.restype = ctypes.c_int32
_lib.zygos_invoke.argtypes = [
    ctypes.c_void_p,
    ctypes.c_void_p,
    ctypes.c_uint32,
    ctypes.POINTER(ZygosValue),
    ctypes.c_uint32,
    ctypes.POINTER(ZygosValue),
    ctypes.c_uint32,
    ctypes.POINTER(ctypes.c_size_t),
]

_lib.zygos_invoke_by_name.restype = ctypes.c_int32
_lib.zygos_invoke_by_name.argtypes = [
    ctypes.c_void_p,
    ctypes.c_void_p,
    ctypes.c_char_p,
    ctypes.POINTER(ZygosValue),
    ctypes.c_uint32,
    ctypes.POINTER(ZygosValue),
    ctypes.c_uint32,
    ctypes.POINTER(ctypes.c_size_t),
]

_lib.zygos_linker_define_func.restype = ctypes.c_int32
_lib.zygos_linker_define_func.argtypes = [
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

_lib.zygos_instance_get_memory.restype = ctypes.c_void_p
_lib.zygos_instance_get_memory.argtypes = [
    ctypes.c_void_p,
    ctypes.c_void_p,
    ctypes.POINTER(ctypes.c_size_t),
]

_lib.zygos_guest_alloc.restype = ctypes.c_int32
_lib.zygos_guest_alloc.argtypes = [
    ctypes.c_void_p,
    ctypes.c_void_p,
    ctypes.c_size_t,
    ctypes.POINTER(ctypes.c_int32),
]

_lib.zygos_guest_free.restype = ctypes.c_int32
_lib.zygos_guest_free.argtypes = [
    ctypes.c_void_p,
    ctypes.c_void_p,
    ctypes.c_int32,
    ctypes.c_size_t,
]

_lib.zygos_guest_copy_string.restype = ctypes.c_int32
_lib.zygos_guest_copy_string.argtypes = [
    ctypes.c_void_p,
    ctypes.c_void_p,
    ctypes.c_char_p,
    ctypes.POINTER(ctypes.c_int32),
]

_lib.zygos_guest_copy_buffer.restype = ctypes.c_int32
_lib.zygos_guest_copy_buffer.argtypes = [
    ctypes.c_void_p,
    ctypes.c_void_p,
    ctypes.POINTER(ctypes.c_uint8),
    ctypes.c_size_t,
    ctypes.POINTER(ctypes.c_int32),
]

_lib.zygos_set_host_exception.restype = None
_lib.zygos_set_host_exception.argtypes = [ctypes.c_void_p, ctypes.c_char_p]

_lib.zygos_get_host_exception.restype = ctypes.POINTER(ctypes.c_uint8)
_lib.zygos_get_host_exception.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_size_t)]

_lib.zygos_clear_host_exception.restype = None
_lib.zygos_clear_host_exception.argtypes = [ctypes.c_void_p]


class ZygosStore:
    def __init__(self):
        self.handle = _lib.zygos_store_init()
        self._callbacks = []
        self._instances = weakref.WeakSet()
        if not self.handle:
            raise RuntimeError("Failed to initialize ZYGOS Store")

    @staticmethod
    def version() -> int:
        return _lib.zygos_version()

    def get_host_exception(self):
        if not self.handle:
            return None
        out_len = ctypes.c_size_t(0)
        ptr = _lib.zygos_get_host_exception(self.handle, ctypes.byref(out_len))
        if not ptr or out_len.value == 0:
            return None
        return ctypes.string_at(ptr, out_len.value).decode("utf-8", errors="replace")

    def clear_host_exception(self):
        if self.handle:
            _lib.zygos_clear_host_exception(self.handle)

    def close(self):
        if hasattr(self, "_instances"):
            for inst in list(self._instances):
                inst.close()
            self._instances.clear()
        if getattr(self, "handle", None):
            _lib.zygos_store_deinit(self.handle)
            self.handle = None
        if hasattr(self, "_callbacks"):
            self._callbacks.clear()

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc_val, exc_tb):
        self.close()

    def __del__(self):
        self.close()


class ZygosLinker:
    def __init__(self, store: ZygosStore):
        if not getattr(store, "handle", None):
            raise RuntimeError("ZygosStore is closed")
        self.store = store
        self.handle = _lib.zygos_linker_init()
        self._callbacks = []
        if not self.handle:
            raise RuntimeError("Failed to initialize ZYGOS Linker")

    def define_func(self, module_name: str, name: str, param_kinds: list, result_kinds: list, host_fn):
        if not self.handle or not getattr(self.store, "handle", None):
            raise RuntimeError("ZygosLinker or ZygosStore is closed")
        if len(param_kinds) > 0xFFFFFFFF or len(result_kinds) > 0xFFFFFFFF:
            raise OverflowError("Parameter or result count exceeds uint32 maximum")

        num_params = len(param_kinds)
        num_results = len(result_kinds)
        c_params = (ctypes.c_uint8 * num_params)(*param_kinds) if num_params else None
        c_results = (ctypes.c_uint8 * num_results)(*result_kinds) if num_results else None

        def ffi_wrapper(s_ptr, args_ptr, res_ptr):
            try:
                py_args = [args_ptr[i].to_python() for i in range(num_params)]
                out = host_fn(*py_args)
                if num_results == 0 or out is None:
                    res_list = []
                elif num_results == 1 and not isinstance(out, (list, tuple)):
                    res_list = [out]
                else:
                    res_list = list(out)

                for idx, val in enumerate(res_list[:num_results]):
                    kind = result_kinds[idx]
                    if kind == ValKind.I32:
                        res_ptr[idx] = ZygosValue.i32(int(val))
                    elif kind == ValKind.I64:
                        res_ptr[idx] = ZygosValue.i64(int(val))
                    elif kind == ValKind.F32:
                        res_ptr[idx] = ZygosValue.f32(float(val))
                    elif kind == ValKind.F64:
                        res_ptr[idx] = ZygosValue.f64(float(val))
                    elif kind in (ValKind.EXTERNREF, ValKind.FUNCREF):
                        res_ptr[idx] = ZygosValue.ref(val, kind)
            except Exception as e:
                _lib.zygos_set_host_exception(s_ptr, str(e).encode("utf-8"))

        cb = HOST_FN_TYPE(ffi_wrapper)
        self._callbacks.append(cb)
        self.store._callbacks.append(cb)

        rc = _lib.zygos_linker_define_func(
            self.store.handle,
            self.handle,
            module_name.encode("utf-8"),
            name.encode("utf-8"),
            c_params,
            num_params,
            c_results,
            num_results,
            cb,
        )
        if rc != ZYGOS_SUCCESS:
            raise RuntimeError(
                f"Failed to define host function '{module_name}.{name}' (error code {rc})"
            )

    def close(self):
        if getattr(self, "handle", None):
            _lib.zygos_linker_deinit(self.handle)
            self.handle = None

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc_val, exc_tb):
        self.close()

    def __del__(self):
        self.close()


class ZygosModule:
    def __init__(self, store: ZygosStore, wasm_bytes: bytes):
        if not getattr(store, "handle", None):
            raise RuntimeError("ZygosStore is closed")
        if not wasm_bytes:
            raise ValueError("wasm_bytes must not be empty")
        self.store = store
        self.handle = ctypes.c_void_p()
        c_bytes = (ctypes.c_uint8 * len(wasm_bytes)).from_buffer_copy(wasm_bytes)
        res = _lib.zygos_module_decode(c_bytes, len(wasm_bytes), ctypes.byref(self.handle))
        if res != ZYGOS_SUCCESS or not self.handle:
            raise RuntimeError(f"Failed to decode WebAssembly module (error code {res})")

    def close(self):
        if getattr(self, "handle", None):
            _lib.zygos_module_deinit(self.handle)
            self.handle = None

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc_val, exc_tb):
        self.close()

    def __del__(self):
        self.close()


class ZygosInstance:
    def __init__(self, store: ZygosStore, module: ZygosModule, linker: ZygosLinker = None):
        if not getattr(store, "handle", None):
            raise RuntimeError("ZygosStore is closed")
        if not getattr(module, "handle", None):
            raise RuntimeError("ZygosModule is closed")
        linker_ptr = linker.handle if linker is not None else None
        if linker is not None and not linker_ptr:
            raise RuntimeError("ZygosLinker is closed")

        self.store = store
        self.module = module
        self.handle = ctypes.c_void_p()
        store.clear_host_exception()
        res = _lib.zygos_instantiate(
            store.handle, module.handle, linker_ptr, ctypes.byref(self.handle)
        )
        if res != ZYGOS_SUCCESS or not self.handle:
            host_err = store.get_host_exception()
            if host_err:
                store.clear_host_exception()
                raise RuntimeError(
                    f"Failed to instantiate WebAssembly module: {host_err} (error code {res})"
                )
            raise RuntimeError(f"Failed to instantiate WebAssembly module (error code {res})")
        if hasattr(store, "_instances"):
            store._instances.add(self)

    def _check_open(self):
        if not getattr(self, "handle", None):
            raise RuntimeError("ZygosInstance is closed")
        if not getattr(self.store, "handle", None):
            raise RuntimeError("Parent ZygosStore is closed")

    def invoke_by_name(self, name: str, args: list = None) -> list:
        self._check_open()
        if args is None:
            args = []
        if len(args) > 0xFFFFFFFF:
            raise OverflowError("Argument count exceeds uint32 maximum")

        out_len = ctypes.c_size_t(0)
        c_args = (ZygosValue * len(args))(*args) if args else None
        c_results = (ZygosValue * 16)()

        self.store.clear_host_exception()
        res = _lib.zygos_invoke_by_name(
            self.store.handle,
            self.handle,
            name.encode("utf-8"),
            c_args,
            len(args),
            c_results,
            16,
            ctypes.byref(out_len),
        )
        if res != ZYGOS_SUCCESS:
            host_err = self.store.get_host_exception()
            if host_err:
                self.store.clear_host_exception()
                raise RuntimeError(f"Function invocation '{name}' failed: {host_err}")
            raise RuntimeError(f"Function invocation '{name}' failed with error code {res}")

        count = min(out_len.value, 16)
        return [c_results[i].to_python() for i in range(count)]

    def get_memory_zero_copy(self) -> memoryview:
        self._check_open()
        out_size = ctypes.c_size_t(0)
        ptr = _lib.zygos_instance_get_memory(self.store.handle, self.handle, ctypes.byref(out_size))
        if not ptr or out_size.value == 0:
            return memoryview(b"")
        buf = (ctypes.c_uint8 * out_size.value).from_address(ptr)
        buf._zygos_owner = (self, self.store)
        return memoryview(buf).cast("B")

    def to_dlpack(self) -> ctypes.c_void_p:
        """Export WASM memory buffer as an official DLPack capsule for zero-copy PyTorch/NumPy tensor sharing."""
        self._check_open()
        out_size = ctypes.c_size_t(0)
        ptr = _lib.zygos_instance_get_memory(self.store.handle, self.handle, ctypes.byref(out_size))
        if not ptr or out_size.value == 0:
            return None

        dl_managed = DLManagedTensor()
        dl_managed.dl_tensor.data = ptr
        dl_managed.dl_tensor.device.device_type = 1  # kDLCPU
        dl_managed.dl_tensor.device.device_id = 0
        dl_managed.dl_tensor.ndim = 1
        dl_managed.dl_tensor.dtype.code = 1  # kDLUInt
        dl_managed.dl_tensor.dtype.bits = 8
        dl_managed.dl_tensor.dtype.lanes = 1

        shape_arr = (ctypes.c_int64 * 1)(out_size.value)
        strides_arr = (ctypes.c_int64 * 1)(1)
        dl_managed.dl_tensor.shape = shape_arr
        dl_managed.dl_tensor.strides = strides_arr
        dl_managed.dl_tensor.byte_offset = 0
        dl_managed.deleter = _dlpack_managed_deleter

        ptr_val = ctypes.cast(ctypes.byref(dl_managed), ctypes.c_void_p).value
        holder = _DLPackHolder(self, shape_arr, strides_arr, dl_managed)
        _active_dlpack_holders[ptr_val] = holder
        dl_managed.manager_ctx = ctypes.c_void_p(ptr_val)

        py_capsule = ctypes.pythonapi.PyCapsule_New(
            ctypes.byref(dl_managed),
            b"dltensor",
            _dlpack_capsule_destructor,
        )
        return py_capsule

    def close(self):
        if getattr(self, "handle", None):
            if getattr(getattr(self, "store", None), "handle", None):
                _lib.zygos_instance_deinit(self.handle)
            self.handle = None

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc_val, exc_tb):
        self.close()

    def __del__(self):
        self.close()
