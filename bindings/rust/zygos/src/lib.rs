//! Safe High-Level Rust Bindings for ZYGOS Enterprise WebAssembly Runtime.
//! (C) 2026 ZYGOS Contributors - MIT License

use std::ffi::CString;
use std::os::raw::{c_char, c_void};
use std::slice;

pub const ZYGOS_SUCCESS: i32 = 0;

#[repr(u32)]
#[derive(Debug, Copy, Clone, PartialEq, Eq)]
pub enum ValKind {
    I32 = 0,
    I64 = 1,
    F32 = 2,
    F64 = 3,
    ExternRef = 4,
    FuncRef = 5,
}

#[repr(C)]
#[derive(Copy, Clone)]
pub union ZygosValueUnion {
    pub i32: i32,
    pub i64: i64,
    pub f32: f32,
    pub f64: f64,
    pub ref_ptr: *mut c_void,
}

#[repr(C)]
#[derive(Copy, Clone)]
pub struct ZygosValue {
    pub kind: u32,
    pub val: ZygosValueUnion,
}

impl ZygosValue {
    pub fn i32(val: i32) -> Self {
        ZygosValue {
            kind: ValKind::I32 as u32,
            val: ZygosValueUnion { i32: val },
        }
    }

    pub fn i64(val: i64) -> Self {
        ZygosValue {
            kind: ValKind::I64 as u32,
            val: ZygosValueUnion { i64: val },
        }
    }

    pub fn f32(val: f32) -> Self {
        ZygosValue {
            kind: ValKind::F32 as u32,
            val: ZygosValueUnion { f32: val },
        }
    }

    pub fn f64(val: f64) -> Self {
        ZygosValue {
            kind: ValKind::F64 as u32,
            val: ZygosValueUnion { f64: val },
        }
    }
}

#[link(name = "zygos")]
extern "C" {
    fn zygos_version() -> u32;
    fn zygos_store_init() -> *mut c_void;
    fn zygos_store_deinit(store: *mut c_void);
    fn zygos_linker_init() -> *mut c_void;
    fn zygos_linker_deinit(linker: *mut c_void);
    fn zygos_module_decode(bytes: *const u8, size: usize, out_module: *mut *mut c_void) -> i32;
    fn zygos_module_deinit(module: *mut c_void);
    fn zygos_instantiate(
        store: *mut c_void,
        module: *mut c_void,
        linker: *mut c_void,
        out_instance: *mut *mut c_void,
    ) -> i32;
    fn zygos_instance_deinit(instance: *mut c_void);
    fn zygos_invoke_by_name(
        store: *mut c_void,
        instance: *mut c_void,
        name: *const c_char,
        args: *const ZygosValue,
        args_len: u32,
        results: *mut ZygosValue,
        results_len: u32,
        out_len: *mut usize,
    ) -> i32;
    fn zygos_instance_get_memory(
        store: *mut c_void,
        instance: *mut c_void,
        out_size: *mut usize,
    ) -> *mut u8;
    fn zygos_get_host_exception(store: *mut c_void, out_len: *mut usize) -> *const u8;
    fn zygos_clear_host_exception(store: *mut c_void);
}

pub struct Store {
    ptr: *mut c_void,
}

impl Store {
    pub fn new() -> Result<Self, &'static str> {
        let ptr = unsafe { zygos_store_init() };
        if ptr.is_null() {
            Err("Failed to create native ZYGOS store")
        } else {
            Ok(Store { ptr })
        }
    }

    pub fn version() -> u32 {
        unsafe { zygos_version() }
    }

    pub fn get_host_exception(&self) -> Option<String> {
        unsafe {
            let mut len: usize = 0;
            let ptr = zygos_get_host_exception(self.ptr, &mut len);
            if ptr.is_null() || len == 0 {
                None
            } else {
                let s = slice::from_raw_parts(ptr, len);
                Some(String::from_utf8_lossy(s).into_owned())
            }
        }
    }

    pub fn clear_host_exception(&self) {
        unsafe { zygos_clear_host_exception(self.ptr) };
    }
}

impl Drop for Store {
    fn drop(&mut self) {
        if !self.ptr.is_null() {
            unsafe { zygos_store_deinit(self.ptr) };
            self.ptr = std::ptr::null_mut();
        }
    }
}

pub struct Instance<'store> {
    store: &'store Store,
    module_ptr: *mut c_void,
    inst_ptr: *mut c_void,
}

impl<'store> Instance<'store> {
    pub fn instantiate(store: &'store Store, wasm_bytes: &[u8]) -> Result<Self, String> {
        let mut module_ptr = std::ptr::null_mut();
        let bytes_ptr = if wasm_bytes.is_empty() {
            std::ptr::null()
        } else {
            wasm_bytes.as_ptr()
        };
        let rc = unsafe { zygos_module_decode(bytes_ptr, wasm_bytes.len(), &mut module_ptr) };
        if rc != ZYGOS_SUCCESS || module_ptr.is_null() {
            return Err(format!("Failed to decode WASM module (code {})", rc));
        }

        let linker_ptr = unsafe { zygos_linker_init() };
        if linker_ptr.is_null() {
            unsafe { zygos_module_deinit(module_ptr) };
            return Err("Failed to initialize ZYGOS linker".to_string());
        }

        let mut inst_ptr = std::ptr::null_mut();
        store.clear_host_exception();
        let inst_rc = unsafe { zygos_instantiate(store.ptr, module_ptr, linker_ptr, &mut inst_ptr) };
        unsafe {
            zygos_linker_deinit(linker_ptr);
        }

        if inst_rc != ZYGOS_SUCCESS || inst_ptr.is_null() {
            unsafe { zygos_module_deinit(module_ptr) };
            if let Some(err) = store.get_host_exception() {
                store.clear_host_exception();
                return Err(format!("Host exception during instantiation: {}", err));
            }
            Err(format!("Failed to instantiate WASM module (code {})", inst_rc))
        } else {
            Ok(Instance {
                store,
                module_ptr,
                inst_ptr,
            })
        }
    }

    pub fn invoke_i32(&mut self, func_name: &str, args: &[i32]) -> Result<i32, String> {
        let args_len = u32::try_from(args.len()).map_err(|_| "Argument count exceeds u32".to_string())?;
        let c_name = CString::new(func_name).map_err(|_| "Invalid function name".to_string())?;
        let ffi_args: Vec<ZygosValue> = args.iter().map(|&a| ZygosValue::i32(a)).collect();
        let mut result = ZygosValue::i32(0);
        let mut out_len: usize = 0;

        self.store.clear_host_exception();
        let rc = unsafe {
            zygos_invoke_by_name(
                self.store.ptr,
                self.inst_ptr,
                c_name.as_ptr(),
                if ffi_args.is_empty() {
                    std::ptr::null()
                } else {
                    ffi_args.as_ptr()
                },
                args_len,
                &mut result,
                1,
                &mut out_len,
            )
        };

        if rc != ZYGOS_SUCCESS {
            if let Some(err) = self.store.get_host_exception() {
                self.store.clear_host_exception();
                return Err(format!("Host exception: {}", err));
            }
            return Err(format!("Invocation failed with error code {}", rc));
        }

        if out_len == 0 {
            return Err("Invocation returned void, expected i32".to_string());
        }
        if result.kind != ValKind::I32 as u32 {
            return Err(format!("Return kind mismatch: expected i32 (0), got {}", result.kind));
        }

        unsafe { Ok(result.val.i32) }
    }

    pub fn get_memory(&self) -> Option<&[u8]> {
        let mut size: usize = 0;
        let ptr = unsafe { zygos_instance_get_memory(self.store.ptr, self.inst_ptr, &mut size) };
        if ptr.is_null() || size == 0 {
            None
        } else {
            Some(unsafe { slice::from_raw_parts(ptr, size) })
        }
    }

    pub fn get_memory_mut(&mut self) -> Option<&mut [u8]> {
        let mut size: usize = 0;
        let ptr = unsafe { zygos_instance_get_memory(self.store.ptr, self.inst_ptr, &mut size) };
        if ptr.is_null() || size == 0 {
            None
        } else {
            Some(unsafe { slice::from_raw_parts_mut(ptr, size) })
        }
    }
}

impl<'store> Drop for Instance<'store> {
    fn drop(&mut self) {
        if !self.inst_ptr.is_null() {
            unsafe { zygos_instance_deinit(self.inst_ptr) };
            self.inst_ptr = std::ptr::null_mut();
        }
        if !self.module_ptr.is_null() {
            unsafe { zygos_module_deinit(self.module_ptr) };
            self.module_ptr = std::ptr::null_mut();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const ADD_MEM_WASM: &[u8] = &[
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7F, 0x7F, 0x01, 0x7F,
        0x03, 0x02, 0x01, 0x00,
        0x05, 0x03, 0x01, 0x00, 0x01,
        0x07, 0x10, 0x02, 0x03, 0x61, 0x64, 0x64, 0x00, 0x00, 0x06, 0x6D, 0x65, 0x6D, 0x6F, 0x72, 0x79, 0x02, 0x00,
        0x0A, 0x09, 0x01, 0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x6A, 0x0B,
    ];

    #[test]
    fn roundtrip_add_i32_and_memory() {
        let store = Store::new().expect("store init");
        let mut instance = Instance::instantiate(&store, ADD_MEM_WASM).expect("instantiate");
        let sum = instance.invoke_i32("add", &[20, 22]).expect("invoke add");
        assert_eq!(sum, 42);
        assert_eq!(instance.get_memory().expect("linear memory").len(), 65536);
    }
}
