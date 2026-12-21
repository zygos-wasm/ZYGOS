// Mach-O prefixes C symbols with a leading underscore; ELF does not.
#if defined(__APPLE__)
#define ZYGOS_AOT_INVOKE_SYM _zygosAotInvokeNativeAbi
#else
#define ZYGOS_AOT_INVOKE_SYM zygosAotInvokeNativeAbi
#endif

.global ZYGOS_AOT_INVOKE_SYM

#if defined(__linux__) || defined(__APPLE__)
#ifdef __ELF__
.type ZYGOS_AOT_INVOKE_SYM, @function
#endif
ZYGOS_AOT_INVOKE_SYM:
    // AAPCS64 trampoline for the NativeCallArgs descriptor (the
    // layout-identical structs in src/aot/instance.zig and
    // src/vm/store/host_c_call.zig):
    //   +0 func_ptr, +8 gp[8], +72 fp[8], +136 stack_ptr,
    //   +144 stack_count, +152 out_rax, +160 out_xmm0.
    // Loads the argument registers from the descriptor, copies the
    // stack arguments onto the stack, calls func_ptr, and stores
    // the integer result to out_rax and the floating-point result
    // bits to out_xmm0, mirroring the SysV trampoline in
    // traps_x86_64.S.
    stp x29, x30, [sp, #-16]!
    mov x29, sp
    stp x19, x20, [sp, #-16]!
    mov x19, x0
    ldr x9, [x19, #144]
    cbz x9, .L_aot_a64_call
    lsl x10, x9, #3
    add x10, x10, #15
    and x10, x10, #-16
    sub sp, sp, x10
    ldr x11, [x19, #136]
    mov x12, sp
.L_aot_a64_loop:
    ldr x13, [x11], #8
    str x13, [x12], #8
    subs x9, x9, #1
    b.ne .L_aot_a64_loop
.L_aot_a64_call:
    ldp d0, d1, [x19, #72]
    ldp d2, d3, [x19, #88]
    ldp d4, d5, [x19, #104]
    ldp d6, d7, [x19, #120]
    ldp x0, x1, [x19, #8]
    ldp x2, x3, [x19, #24]
    ldp x4, x5, [x19, #40]
    ldp x6, x7, [x19, #56]
    ldr x16, [x19]
    blr x16
    str x0, [x19, #152]
    str d0, [x19, #160]
    ldp x19, x20, [x29, #-16]
    mov sp, x29
    ldp x29, x30, [sp], #16
    ret
#ifdef __ELF__
.size ZYGOS_AOT_INVOKE_SYM, .-ZYGOS_AOT_INVOKE_SYM
#endif
#endif

/* Declare a non-executable stack on ELF targets: without this note, GNU ld
 * assumes an executable stack for any binary that links this object. */
#ifdef __ELF__
.section .note.GNU-stack,"",@progbits
#endif
