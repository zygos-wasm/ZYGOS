"""
Regression test for DLPack Use-After-Free and Lifecycle Management in ZYGOS Python SDK.
Verifies zero-copy memory export and pointer stability across aggressive Python GC cycles.
"""

import sys
import os
import gc
import ctypes

# Add sdk/python to sys.path
repo_root = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
sdk_python_path = os.path.join(repo_root, "sdk", "python")
if sdk_python_path not in sys.path:
    sys.path.insert(0, sdk_python_path)

import zygos_python as zygos

def test_dlpack_lifecycle_and_uaf_prevention():
    # Minimal valid WASM module exporting 1 page of memory
    # (module (memory (export "memory") 1))
    wasm_bytes = bytes([
        0x00, 0x61, 0x73, 0x6D, # \0asm
        0x01, 0x00, 0x00, 0x00, # version 1
        0x05, 0x03, 0x01, 0x00, 0x01, # Memory section: 1 memory, min=1 page
        0x07, 0x0A, 0x01, 0x06, 0x6D, 0x65, 0x6D, 0x6F, 0x72, 0x79, 0x02, 0x00 # Export section: "memory"
    ])

    print("Initializing ZYGOS Store, Linker, and Instance...")
    store = zygos.ZygosStore()
    linker = zygos.ZygosLinker(store)
    mod = zygos.ZygosModule(store, wasm_bytes)
    instance = zygos.ZygosInstance(store, mod, linker)

    print("Exporting DLPack capsule...")
    capsule = instance.to_dlpack()
    assert capsule is not None, "to_dlpack() returned None"

    # Verify pointer extraction from capsule
    managed_ptr_val = ctypes.pythonapi.PyCapsule_GetPointer(capsule, b"dltensor")
    assert managed_ptr_val is not None, "Failed to retrieve dltensor pointer from capsule"

    managed_tensor = ctypes.cast(managed_ptr_val, ctypes.POINTER(zygos.DLManagedTensor)).contents
    assert managed_tensor.dl_tensor.ndim == 1
    assert managed_tensor.dl_tensor.data is not None

    shape_ptr = managed_tensor.dl_tensor.shape
    strides_ptr = managed_tensor.dl_tensor.strides
    assert shape_ptr[0] == 65536, f"Expected 64KB shape, got {shape_ptr[0]}"
    assert strides_ptr[0] == 1, f"Expected stride 1, got {strides_ptr[0]}"

    print("Forcing aggressive GC cycles to detect Use-After-Free...")
    for _ in range(5):
        _ = [bytes(1024) for _ in range(100)] # Pressure memory allocator
        gc.collect()

    # Verify shape and strides pointers remain completely valid and intact
    assert shape_ptr[0] == 65536, "Memory corruption detected in shape_arr after GC!"
    assert strides_ptr[0] == 1, "Memory corruption detected in strides_arr after GC!"
    assert managed_tensor.dl_tensor.shape[0] == 65536
    assert managed_tensor.dl_tensor.strides[0] == 1

    # Verify active holder exists in tracker
    assert managed_ptr_val in zygos._active_dlpack_holders

    print("Simulating downstream consumer handoff (PyTorch/NumPy semantics)...")
    # Consumer renames capsule to prevent double-consumption
    res = ctypes.pythonapi.PyCapsule_SetName(capsule, b"used_dltensor")
    assert res == 0, "PyCapsule_SetName failed"

    # Consumer destroys the capsule object
    del capsule
    gc.collect()

    # The holder MUST still be active because consumer owns DLManagedTensor!
    assert managed_ptr_val in zygos._active_dlpack_holders
    assert shape_ptr[0] == 65536

    print("Invoking DLManagedTensor deleter on consumer cleanup...")
    managed_tensor.deleter(ctypes.byref(managed_tensor))

    # After deleter invocation, holder must be safely cleaned up
    assert managed_ptr_val not in zygos._active_dlpack_holders

    instance.close()
    mod.close()
    store.close()

    print("Testing unconsumed capsule garbage-collection cleanup...")
    store2 = zygos.ZygosStore()
    linker2 = zygos.ZygosLinker(store2)
    mod2 = zygos.ZygosModule(store2, wasm_bytes)
    instance2 = zygos.ZygosInstance(store2, mod2, linker2)

    capsule2 = instance2.to_dlpack()
    ptr2 = ctypes.pythonapi.PyCapsule_GetPointer(capsule2, b"dltensor")
    assert ptr2 in zygos._active_dlpack_holders

    del capsule2
    gc.collect()

    assert ptr2 not in zygos._active_dlpack_holders

    instance2.close()
    mod2.close()
    store2.close()
    print("DLPack UAF regression test PASSED cleanly!")

if __name__ == "__main__":
    test_dlpack_lifecycle_and_uaf_prevention()
