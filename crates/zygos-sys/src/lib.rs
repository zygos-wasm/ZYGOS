//! `zygos-sys` - Raw FFI bindings to ZYGOS WebAssembly Native Runtime C ABI
//! (C) 2026 ZYGOS Contributors - MIT License

use std::os::raw::{c_char, c_void};

pub const ZYGOS_SUCCESS: i32 = 0;
pub const ZYGOS_ERROR_DECODE: i32 = 1;
pub const ZYGOS_ERROR_VALIDATE: i32 = 2;
pub const ZYGOS_ERROR_INSTANTIATE: i32 = 3;
pub const ZYGOS_ERROR_INVOKE: i32 = 4;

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
