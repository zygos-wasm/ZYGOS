//! ZYGOS Rust SDK - High-Speed WebAssembly Native Runtime Crate
//! (C) 2026 ZYGOS Contributors - MIT License

use std::ffi::CString;
use std::ptr;
use std::slice;
pub use zygos_sys::ZygosValKind as ValKind;
use zygos_sys::*;

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Val {
    I32(i32),
    I64(i64),
    F32(f32),
    F64(f64),
    ExternRef(*mut std::ffi::c_void),
    FuncRef(*mut std::ffi::c_void),
}

impl Val {
    pub fn to_raw(self) -> ZygosValue {
        match self {
            Val::I32(v) => ZygosValue {
                kind: ValKind::I32 as u32,
                val: ZygosValueUnion { i32: v },
            },
            Val::I64(v) => ZygosValue {
                kind: ValKind::I64 as u32,
                val: ZygosValueUnion { i64: v },
            },
            Val::F32(v) => ZygosValue {
                kind: ValKind::F32 as u32,
                val: ZygosValueUnion { f32: v },
            },
            Val::F64(v) => ZygosValue {
                kind: ValKind::F64 as u32,
                val: ZygosValueUnion { f64: v },
            },
            Val::ExternRef(p) => ZygosValue {
                kind: ValKind::ExternRef as u32,
                val: ZygosValueUnion { ref_ptr: p },
            },
            Val::FuncRef(p) => ZygosValue {
                kind: ValKind::FuncRef as u32,
                val: ZygosValueUnion { ref_ptr: p },
            },
        }
    }

    pub fn from_raw(raw: &ZygosValue) -> Result<Self, String> {
        let kind = ValKind::try_from(raw.kind)
            .map_err(|k| format!("Unknown zygos_val_kind discriminant: {}", k))?;
        unsafe {
            Ok(match kind {
                ValKind::I32 => Val::I32(raw.val.i32),
                ValKind::I64 => Val::I64(raw.val.i64),
                ValKind::F32 => Val::F32(raw.val.f32),
                ValKind::F64 => Val::F64(raw.val.f64),
                ValKind::ExternRef => Val::ExternRef(raw.val.ref_ptr),
                ValKind::FuncRef => Val::FuncRef(raw.val.ref_ptr),
            })
        }
    }
}

pub struct Store {
    ptr: *mut std::ffi::c_void,
}

impl Store {
    pub fn new() -> Result<Self, &'static str> {
        let ptr = unsafe { zygos_store_init() };
        if ptr.is_null() {
            Err("Failed to initialize ZYGOS Store")
        } else {
            Ok(Store { ptr })
        }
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
            self.ptr = ptr::null_mut();
        }
    }
}

pub struct Linker<'a> {
    ptr: *mut std::ffi::c_void,
    _store: &'a Store,
}

impl<'a> Linker<'a> {
    pub fn new(store: &'a Store) -> Result<Self, &'static str> {
        let ptr = unsafe { zygos_linker_init() };
        if ptr.is_null() {
            Err("Failed to initialize ZYGOS Linker")
        } else {
            Ok(Linker { ptr, _store: store })
        }
    }
}

impl<'a> Drop for Linker<'a> {
    fn drop(&mut self) {
        if !self.ptr.is_null() {
            unsafe { zygos_linker_deinit(self.ptr) };
            self.ptr = ptr::null_mut();
        }
    }
}

pub struct Module {
    ptr: *mut std::ffi::c_void,
}

impl Module {
    pub fn from_bytes(_store: &Store, bytes: &[u8]) -> Result<Self, i32> {
        let mut out_mod = ptr::null_mut();
        let bytes_ptr = if bytes.is_empty() { ptr::null() } else { bytes.as_ptr() };
        let res = unsafe { zygos_module_decode(bytes_ptr, bytes.len(), &mut out_mod) };
        if res == ZYGOS_SUCCESS && !out_mod.is_null() {
            Ok(Module { ptr: out_mod })
        } else {
            Err(if res != ZYGOS_SUCCESS { res } else { ZYGOS_ERROR_DECODE })
        }
    }
}

impl Drop for Module {
    fn drop(&mut self) {
        if !self.ptr.is_null() {
            unsafe { zygos_module_deinit(self.ptr) };
            self.ptr = ptr::null_mut();
        }
    }
}

pub struct Instance<'a> {
    ptr: *mut std::ffi::c_void,
    store: &'a Store,
}

impl<'a> Instance<'a> {
    pub fn new(store: &'a Store, module: &Module, linker: Option<&Linker<'a>>) -> Result<Self, String> {
        let mut out_inst = ptr::null_mut();
        let l_ptr = linker.map_or(ptr::null_mut(), |l| l.ptr);
        store.clear_host_exception();
        let res = unsafe { zygos_instantiate(store.ptr, module.ptr, l_ptr, &mut out_inst) };
        if res == ZYGOS_SUCCESS && !out_inst.is_null() {
            Ok(Instance { ptr: out_inst, store })
        } else {
            if let Some(err) = store.get_host_exception() {
                store.clear_host_exception();
                return Err(format!("Host exception during instantiation: {}", err));
            }
            Err(format!("Failed to instantiate WASM module (code {})", res))
        }
    }

    pub fn invoke_by_name(&mut self, name: &str, args: &[Val]) -> Result<Vec<Val>, String> {
        let args_len = u32::try_from(args.len()).map_err(|_| "Argument count exceeds u32".to_string())?;
        let c_name = CString::new(name).map_err(|e| format!("Invalid function name: {}", e))?;
        let raw_args: Vec<ZygosValue> = args.iter().map(|v| v.to_raw()).collect();
        let mut raw_results: [ZygosValue; 16] = unsafe { std::mem::zeroed() };
        let mut out_len: usize = 0;

        self.store.clear_host_exception();
        let res = unsafe {
            zygos_invoke_by_name(
                self.store.ptr,
                self.ptr,
                c_name.as_ptr(),
                if raw_args.is_empty() { ptr::null() } else { raw_args.as_ptr() },
                args_len,
                raw_results.as_mut_ptr(),
                raw_results.len() as u32,
                &mut out_len,
            )
        };

        if res != ZYGOS_SUCCESS {
            if let Some(err) = self.store.get_host_exception() {
                self.store.clear_host_exception();
                return Err(format!("Host exception: {}", err));
            }
            return Err(format!("Guest invocation failed with error code {}", res));
        }

        let count = out_len.min(raw_results.len());
        let mut results = Vec::with_capacity(count);
        for item in &raw_results[..count] {
            results.push(Val::from_raw(item)?);
        }
        Ok(results)
    }

    pub fn get_memory(&mut self) -> Option<&mut [u8]> {
        let mut size: usize = 0;
        let ptr = unsafe { zygos_instance_get_memory(self.store.ptr, self.ptr, &mut size) };
        if ptr.is_null() || size == 0 {
            None
        } else {
            Some(unsafe { slice::from_raw_parts_mut(ptr, size) })
        }
    }

    pub fn get_memory_ref(&self) -> Option<&[u8]> {
        let mut size: usize = 0;
        let ptr = unsafe { zygos_instance_get_memory(self.store.ptr, self.ptr, &mut size) };
        if ptr.is_null() || size == 0 {
            None
        } else {
            Some(unsafe { slice::from_raw_parts(ptr, size) })
        }
    }
}

impl<'a> Drop for Instance<'a> {
    fn drop(&mut self) {
        if !self.ptr.is_null() {
            unsafe { zygos_instance_deinit(self.ptr) };
            self.ptr = ptr::null_mut();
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
        let module = Module::from_bytes(&store, ADD_MEM_WASM).expect("module decode");
        let mut instance = Instance::new(&store, &module, None).expect("instantiate");
        let res = instance.invoke_by_name("add", &[Val::I32(17), Val::I32(25)]).expect("invoke add");
        assert_eq!(res, vec![Val::I32(42)]);
        assert_eq!(instance.get_memory_ref().expect("linear memory").len(), 65536);
    }
}
