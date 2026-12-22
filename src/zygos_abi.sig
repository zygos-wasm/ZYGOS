# Historical ABI signature layout definitions for ZYGOS
# Format: <struct_name> <size> <align> <field_1_offset> <field_2_offset> ...
zygos_value_ffi 16 8 0 8

# Format: fn <func_name> <param_count> <return_type_name> <param_1_type> <param_2_type> ...
fn zygos_version 0 u32
fn zygos_store_init 0 ?*Store
fn zygos_store_init_limited 1 ?*Store usize
fn zygos_store_deinit 1 void ?*Store
fn zygos_linker_init 0 ?*Linker
fn zygos_linker_deinit 1 void ?*Linker
fn zygos_module_decode 3 i32 ?[*]constu8 usize ?*?*Module
fn zygos_module_deinit 1 void ?*Module
fn zygos_instantiate 4 i32 ?*Store ?*Module ?*Linker ?*?*Instance
fn zygos_instance_deinit 1 void ?*Instance
fn zygos_invoke 8 i32 ?*Store ?*Instance u32 ?[*]constzygos_value_ffi u32 ?[*]zygos_value_ffi u32 ?*usize
fn zygos_invoke_by_name 8 i32 ?*Store ?*Instance ?[*:0]constu8 ?[*]constzygos_value_ffi u32 ?[*]zygos_value_ffi u32 ?*usize
fn zygos_instance_get_memory 3 ?[*]u8 ?*Store ?*Instance ?*usize
fn zygos_linker_define_func 9 i32 ?*Store ?*Linker ?[*:0]constu8 ?[*:0]constu8 ?[*]constu8 u32 ?[*]constu8 u32 ?*constfn(*Store,[*]constzygos_value_ffi,[*]zygos_value_ffi)callconv(.c)void
fn zygos_guest_alloc 4 i32 ?*Store ?*Instance usize ?*i32
fn zygos_guest_free 4 i32 ?*Store ?*Instance i32 usize
fn zygos_guest_copy_string 4 i32 ?*Store ?*Instance ?[*:0]constu8 ?*i32
fn zygos_guest_copy_buffer 5 i32 ?*Store ?*Instance ?[*]constu8 usize ?*i32
fn zygos_set_host_exception 2 void ?*Store ?[*:0]constu8
fn zygos_get_host_exception 2 ?[*]constu8 ?*Store ?*usize
fn zygos_clear_host_exception 1 void ?*Store
