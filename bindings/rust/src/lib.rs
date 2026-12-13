//! Safe, high-performance, idiomatic Rust abstractions for ZYGOS WebAssembly Runtime
//! (C) 2026 ZYGOS Contributors - MIT License

use std::ffi::{CString, c_char, c_void};
use std::slice;

pub const ZYGOS_SUCCESS: i32 = 0;

#[repr(u32)]
#[derive(Debug, Copy, Clone, PartialEq, Eq)]
pub enum ZygosValKind {
    I32 = 0,
    I64 = 1,
    F32 = 2,
    F64 = 3,
    ExternRef = 4,
    FuncRef = 5,
}

impl TryFrom<u32> for ZygosValKind {
    type Error = u32;

    fn try_from(value: u32) -> Result<Self, Self::Error> {
        match value {
            0 => Ok(ZygosValKind::I32),
            1 => Ok(ZygosValKind::I64),
            2 => Ok(ZygosValKind::F32),
            3 => Ok(ZygosValKind::F64),
            4 => Ok(ZygosValKind::ExternRef),
            5 => Ok(ZygosValKind::FuncRef),
            other => Err(other),
        }
    }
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

pub type ZygosHostFn = unsafe extern "C" fn(
    store: *mut c_void,
    args: *const ZygosValue,
    results: *mut ZygosValue,
);

#[link(name = "zygos")]
extern "C" {
    pub fn zygos_version() -> u32;

    pub fn zygos_store_init() -> *mut c_void;
    pub fn zygos_store_deinit(store: *mut c_void);

    pub fn zygos_linker_init() -> *mut c_void;
    pub fn zygos_linker_deinit(linker: *mut c_void);

    pub fn zygos_module_decode(
        bytes: *const u8,
        size: usize,
        out_module: *mut *mut c_void,
    ) -> i32;
    pub fn zygos_module_deinit(module: *mut c_void);

    pub fn zygos_instantiate(
        store: *mut c_void,
        module: *mut c_void,
        linker: *mut c_void,
        out_instance: *mut *mut c_void,
    ) -> i32;
    pub fn zygos_instance_deinit(instance: *mut c_void);

    pub fn zygos_invoke(
        store: *mut c_void,
        instance: *mut c_void,
        func_idx: u32,
        args: *const ZygosValue,
        args_len: u32,
        results: *mut ZygosValue,
        results_len: u32,
        out_len: *mut usize,
    ) -> i32;

    pub fn zygos_invoke_by_name(
        store: *mut c_void,
        instance: *mut c_void,
        name: *const c_char,
        args: *const ZygosValue,
        args_len: u32,
        results: *mut ZygosValue,
        results_len: u32,
        out_len: *mut usize,
    ) -> i32;

    pub fn zygos_linker_define_func(
        store: *mut c_void,
        linker: *mut c_void,
        module_name: *const c_char,
        name: *const c_char,
        params: *const u8,
        params_len: u32,
        results: *const u8,
        results_len: u32,
        func: ZygosHostFn,
    ) -> i32;

    pub fn zygos_instance_get_memory(
        store: *mut c_void,
        instance: *mut c_void,
        out_size: *mut usize,
    ) -> *mut u8;

    pub fn zygos_guest_alloc(
        store: *mut c_void,
        instance: *mut c_void,
        size: usize,
        out_offset: *mut i32,
    ) -> i32;

    pub fn zygos_guest_free(
        store: *mut c_void,
        instance: *mut c_void,
        offset: i32,
        size: usize,
    ) -> i32;

    pub fn zygos_guest_copy_string(
        store: *mut c_void,
        instance: *mut c_void,
        str_val: *const c_char,
        out_offset: *mut i32,
    ) -> i32;

    pub fn zygos_guest_copy_buffer(
        store: *mut c_void,
        instance: *mut c_void,
        data: *const u8,
        size: usize,
        out_offset: *mut i32,
    ) -> i32;

    pub fn zygos_set_host_exception(store: *mut c_void, message: *const c_char);
    pub fn zygos_get_host_exception(store: *mut c_void, out_len: *mut usize) -> *const u8;
    pub fn zygos_clear_host_exception(store: *mut c_void);
}

#[derive(Debug, Clone, PartialEq)]
pub enum Val {
    I32(i32),
    I64(i64),
    F32(f32),
    F64(f64),
    ExternRef(*mut c_void),
    FuncRef(*mut c_void),
}

impl From<i32> for Val {
    fn from(v: i32) -> Self {
        Val::I32(v)
    }
}

impl From<i64> for Val {
    fn from(v: i64) -> Self {
        Val::I64(v)
    }
}

impl Val {
    pub fn to_raw(&self) -> ZygosValue {
        match *self {
            Val::I32(i) => ZygosValue {
                kind: ZygosValKind::I32 as u32,
                val: ZygosValueUnion { i32: i },
            },
            Val::I64(i) => ZygosValue {
                kind: ZygosValKind::I64 as u32,
                val: ZygosValueUnion { i64: i },
            },
            Val::F32(f) => ZygosValue {
                kind: ZygosValKind::F32 as u32,
                val: ZygosValueUnion { f32: f },
            },
            Val::F64(f) => ZygosValue {
                kind: ZygosValKind::F64 as u32,
                val: ZygosValueUnion { f64: f },
            },
            Val::ExternRef(p) => ZygosValue {
                kind: ZygosValKind::ExternRef as u32,
                val: ZygosValueUnion { ref_ptr: p },
            },
            Val::FuncRef(p) => ZygosValue {
                kind: ZygosValKind::FuncRef as u32,
                val: ZygosValueUnion { ref_ptr: p },
            },
        }
    }

    pub fn from_raw(raw: &ZygosValue) -> Result<Self, String> {
        let kind = ZygosValKind::try_from(raw.kind)
            .map_err(|k| format!("Unknown zygos_val_kind discriminant: {}", k))?;
        unsafe {
            Ok(match kind {
                ZygosValKind::I32 => Val::I32(raw.val.i32),
                ZygosValKind::I64 => Val::I64(raw.val.i64),
                ZygosValKind::F32 => Val::F32(raw.val.f32),
                ZygosValKind::F64 => Val::F64(raw.val.f64),
                ZygosValKind::ExternRef => Val::ExternRef(raw.val.ref_ptr),
                ZygosValKind::FuncRef => Val::FuncRef(raw.val.ref_ptr),
            })
        }
    }

    pub fn unwrap_i32(&self) -> i32 {
        match self {
            Val::I32(v) => *v,
            _ => panic!("Val is not an i32"),
        }
    }
}

pub struct Store {
    raw: *mut c_void,
}

impl Store {
    pub fn new() -> Result<Self, &'static str> {
        let raw = unsafe { zygos_store_init() };
        if raw.is_null() {
            Err("Failed to initialize ZYGOS Store")
        } else {
            Ok(Store { raw })
        }
    }

    pub fn version() -> u32 {
        unsafe { zygos_version() }
    }

    pub fn as_raw(&self) -> *mut c_void {
        self.raw
    }

    pub fn get_host_exception(&self) -> Option<String> {
        unsafe {
            let mut len: usize = 0;
            let ptr = zygos_get_host_exception(self.raw, &mut len);
            if ptr.is_null() || len == 0 {
                None
            } else {
                let slice = slice::from_raw_parts(ptr, len);
                Some(String::from_utf8_lossy(slice).into_owned())
            }
        }
    }

    pub fn clear_host_exception(&self) {
        unsafe { zygos_clear_host_exception(self.raw) };
    }
}

impl Drop for Store {
    fn drop(&mut self) {
        if !self.raw.is_null() {
            unsafe { zygos_store_deinit(self.raw) };
            self.raw = std::ptr::null_mut();
        }
    }
}

pub struct Linker {
    raw: *mut c_void,
}

impl Linker {
    pub fn new() -> Result<Self, &'static str> {
        let raw = unsafe { zygos_linker_init() };
        if raw.is_null() {
            Err("Failed to initialize ZYGOS Linker")
        } else {
            Ok(Linker { raw })
        }
    }

    pub fn as_raw(&self) -> *mut c_void {
        self.raw
    }

    pub fn define_func(
        &mut self,
        store: &Store,
        module_name: &str,
        name: &str,
        param_types: &[ZygosValKind],
        result_types: &[ZygosValKind],
        host_fn: ZygosHostFn,
    ) -> Result<(), &'static str> {
        let params_len = u32::try_from(param_types.len()).map_err(|_| "Parameter count exceeds u32")?;
        let results_len = u32::try_from(result_types.len()).map_err(|_| "Result count exceeds u32")?;

        let c_module = CString::new(module_name).map_err(|_| "Invalid module name")?;
        let c_name = CString::new(name).map_err(|_| "Invalid function name")?;

        let params: Vec<u8> = param_types.iter().map(|k| *k as u8).collect();
        let results: Vec<u8> = result_types.iter().map(|k| *k as u8).collect();

        let rc = unsafe {
            zygos_linker_define_func(
                store.as_raw(),
                self.raw,
                c_module.as_ptr(),
                c_name.as_ptr(),
                if params.is_empty() { std::ptr::null() } else { params.as_ptr() },
                params_len,
                if results.is_empty() { std::ptr::null() } else { results.as_ptr() },
                results_len,
                host_fn,
            )
        };

        if rc == ZYGOS_SUCCESS {
            Ok(())
        } else {
            Err("Failed to define host function in linker")
        }
    }
}

impl Drop for Linker {
    fn drop(&mut self) {
        if !self.raw.is_null() {
            unsafe { zygos_linker_deinit(self.raw) };
            self.raw = std::ptr::null_mut();
        }
    }
}

pub struct Module {
    raw: *mut c_void,
}

impl Module {
    pub fn from_bytes(bytes: &[u8]) -> Result<Self, &'static str> {
        let mut raw = std::ptr::null_mut();
        let bytes_ptr = if bytes.is_empty() { std::ptr::null() } else { bytes.as_ptr() };
        let rc = unsafe { zygos_module_decode(bytes_ptr, bytes.len(), &mut raw) };
        if rc != ZYGOS_SUCCESS || raw.is_null() {
            Err("Failed to decode and validate WASM module")
        } else {
            Ok(Module { raw })
        }
    }

    pub fn as_raw(&self) -> *mut c_void {
        self.raw
    }
}

impl Drop for Module {
    fn drop(&mut self) {
        if !self.raw.is_null() {
            unsafe { zygos_module_deinit(self.raw) };
            self.raw = std::ptr::null_mut();
        }
    }
}

pub struct Instance<'store> {
    raw: *mut c_void,
    store: &'store Store,
}

impl<'store> Instance<'store> {
    pub fn new(store: &'store Store, module: &Module, linker: Option<&Linker>) -> Result<Self, String> {
        let mut raw = std::ptr::null_mut();
        let linker_ptr = linker.map_or(std::ptr::null_mut(), |l| l.as_raw());
        store.clear_host_exception();
        let rc = unsafe {
            zygos_instantiate(store.as_raw(), module.as_raw(), linker_ptr, &mut raw)
        };

        if rc != ZYGOS_SUCCESS || raw.is_null() {
            if let Some(err) = store.get_host_exception() {
                store.clear_host_exception();
                return Err(format!("Host exception during instantiation: {}", err));
            }
            Err(format!("Failed to instantiate WASM module (code {})", rc))
        } else {
            Ok(Instance { raw, store })
        }
    }

    pub fn invoke_by_name(&mut self, name: &str, args: &[Val]) -> Result<Vec<Val>, String> {
        let args_len = u32::try_from(args.len()).map_err(|_| "Argument count exceeds u32".to_string())?;
        let c_name = CString::new(name).map_err(|e| format!("Invalid name: {}", e))?;
        let raw_args: Vec<ZygosValue> = args.iter().map(|v| v.to_raw()).collect();
        let mut raw_results: [ZygosValue; 16] = unsafe { std::mem::zeroed() };
        let mut out_len: usize = 0;

        self.store.clear_host_exception();
        let rc = unsafe {
            zygos_invoke_by_name(
                self.store.as_raw(),
                self.raw,
                c_name.as_ptr(),
                if raw_args.is_empty() { std::ptr::null() } else { raw_args.as_ptr() },
                args_len,
                raw_results.as_mut_ptr(),
                raw_results.len() as u32,
                &mut out_len,
            )
        };

        if rc != ZYGOS_SUCCESS {
            if let Some(err) = self.store.get_host_exception() {
                self.store.clear_host_exception();
                return Err(format!("Host exception: {}", err));
            }
            return Err(format!("Guest invocation failed with error code: {}", rc));
        }

        let count = out_len.min(raw_results.len());
        let mut results = Vec::with_capacity(count);
        for item in &raw_results[..count] {
            results.push(Val::from_raw(item)?);
        }
        Ok(results)
    }

    pub fn invoke_by_idx(&mut self, func_idx: u32, args: &[Val]) -> Result<Vec<Val>, String> {
        let args_len = u32::try_from(args.len()).map_err(|_| "Argument count exceeds u32".to_string())?;
        let raw_args: Vec<ZygosValue> = args.iter().map(|v| v.to_raw()).collect();
        let mut raw_results: [ZygosValue; 16] = unsafe { std::mem::zeroed() };
        let mut out_len: usize = 0;

        self.store.clear_host_exception();
        let rc = unsafe {
            zygos_invoke(
                self.store.as_raw(),
                self.raw,
                func_idx,
                if raw_args.is_empty() { std::ptr::null() } else { raw_args.as_ptr() },
                args_len,
                raw_results.as_mut_ptr(),
                raw_results.len() as u32,
                &mut out_len,
            )
        };

        if rc != ZYGOS_SUCCESS {
            if let Some(err) = self.store.get_host_exception() {
                self.store.clear_host_exception();
                return Err(format!("Host exception: {}", err));
            }
            return Err(format!("Guest invocation failed with error code: {}", rc));
        }

        let count = out_len.min(raw_results.len());
        let mut results = Vec::with_capacity(count);
        for item in &raw_results[..count] {
            results.push(Val::from_raw(item)?);
        }
        Ok(results)
    }

    pub fn get_memory(&self) -> Option<&[u8]> {
        unsafe {
            let mut size: usize = 0;
            let ptr = zygos_instance_get_memory(self.store.as_raw(), self.raw, &mut size);
            if ptr.is_null() || size == 0 {
                None
            } else {
                Some(slice::from_raw_parts(ptr, size))
            }
        }
    }

    pub fn get_memory_mut(&mut self) -> Option<&mut [u8]> {
        unsafe {
            let mut size: usize = 0;
            let ptr = zygos_instance_get_memory(self.store.as_raw(), self.raw, &mut size);
            if ptr.is_null() || size == 0 {
                None
            } else {
                Some(slice::from_raw_parts_mut(ptr, size))
            }
        }
    }

    pub fn with_memory<R>(&self, f: impl FnOnce(&[u8]) -> R) -> Option<R> {
        self.get_memory().map(f)
    }

    pub fn with_memory_mut<R>(&mut self, f: impl FnOnce(&mut [u8]) -> R) -> Option<R> {
        self.get_memory_mut().map(f)
    }
}

impl<'store> Drop for Instance<'store> {
    fn drop(&mut self) {
        if !self.raw.is_null() {
            unsafe { zygos_instance_deinit(self.raw) };
            self.raw = std::ptr::null_mut();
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
    fn roundtrip_add_and_memory() {
        let store = Store::new().expect("store init");
        let module = Module::from_bytes(ADD_MEM_WASM).expect("module decode");
        let mut instance = Instance::new(&store, &module, None).expect("instantiate");
        let res = instance.invoke_by_name("add", &[Val::I32(14), Val::I32(28)]).expect("invoke add");
        assert_eq!(res, vec![Val::I32(42)]);
        assert_eq!(instance.get_memory().expect("linear memory").len(), 65536);
    }
}
