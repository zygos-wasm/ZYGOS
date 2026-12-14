/*
 * Native Assembly Context Switching for Wasm FX Continuations (ARM64 AAPCS64)
 * Matches CpuFiberRegisters layout in src/jit/stack_switching_fx.zig:
 *   0: sp, 8: pc/lr, 16..104: x19..x30,
 *   112..168: d8..d15, 280: fpcr, 288: fpsr
 */

.text
.global zygos_switch_context_arm64
.global _zygos_switch_context_arm64
.global zygos_make_context_arm64
.global _zygos_make_context_arm64

zygos_switch_context_arm64:
_zygos_switch_context_arm64:
    # X0 = from context, X1 = to context
    mov x2, sp
    str x2, [x0, #0]
    str x30, [x0, #8]

    stp x19, x20, [x0, #16]
    stp x21, x22, [x0, #32]
    stp x23, x24, [x0, #48]
    stp x25, x26, [x0, #64]
    stp x27, x28, [x0, #80]
    stp x29, x30, [x0, #96]

    # Save callee-saved SIMD/FP registers d8-d15 and FPCR/FPSR per AAPCS64
    stp d8, d9,   [x0, #112]
    stp d10, d11, [x0, #128]
    stp d12, d13, [x0, #144]
    stp d14, d15, [x0, #160]
    mrs x2, fpcr
    mrs x3, fpsr
    stp x2, x3,   [x0, #280]

    # Restore FPCR/FPSR and callee-saved SIMD/FP registers d8-d15
    ldp x2, x3,   [x1, #280]
    msr fpcr, x2
    msr fpsr, x3
    ldp d8, d9,   [x1, #112]
    ldp d10, d11, [x1, #128]
    ldp d12, d13, [x1, #144]
    ldp d14, d15, [x1, #160]

    ldp x19, x20, [x1, #16]
    ldp x21, x22, [x1, #32]
    ldp x23, x24, [x1, #48]
    ldp x25, x26, [x1, #64]
    ldp x27, x28, [x1, #80]
    ldp x29, x30, [x1, #96]
    ldr x2, [x1, #0]
    mov sp, x2
    ldr x16, [x1, #8]
    br x16

zygos_make_context_arm64:
_zygos_make_context_arm64:
    # X0 = *CpuFiberRegisters, X1 = stack_top, X2 = entry_fn, X3 = arg
    and x1, x1, #-16
    str x1, [x0, #0]
    str x2, [x0, #8]
    str x3, [x0, #64]
    str xzr, [x0, #280]
    str xzr, [x0, #288]
    ret
/* Declare a non-executable stack on ELF targets: without this note, GNU ld
 * assumes an executable stack for any binary that links this object. */
#ifdef __ELF__
.section .note.GNU-stack,"",@progbits
#endif
