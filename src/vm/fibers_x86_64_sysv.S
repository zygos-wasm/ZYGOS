/*
 * Native Assembly Context Switching for Wasm FX Continuations (System V AMD64 ABI)
 * Matches CpuFiberRegisters layout in src/jit/stack_switching_fx.zig:
 *   0: rsp, 8: rip, 16: rbx, 24: rbp, 32: r12, 40: r13, 48: r14, 56: r15,
 *   64: rdi, 72: rsi, 272: mxcsr
 */

.text
.global zygos_switch_context
.global _zygos_switch_context
.global zygos_make_context
.global _zygos_make_context

zygos_switch_context:
_zygos_switch_context:
    # RDI = from context pointer, RSI = to context pointer
    leaq 8(%rsp), %rax
    movq %rax, 0(%rdi)
    movq (%rsp), %rax
    movq %rax, 8(%rdi)
    movq %rbx, 16(%rdi)
    movq %rbp, 24(%rdi)
    movq %r12, 32(%rdi)
    movq %r13, 40(%rdi)
    movq %r14, 48(%rdi)
    movq %r15, 56(%rdi)
    stmxcsr 272(%rdi)

    # Restore callee-saved registers and MXCSR from destination context (RSI)
    movq 16(%rsi), %rbx
    movq 24(%rsi), %rbp
    movq 32(%rsi), %r12
    movq 40(%rsi), %r13
    movq 48(%rsi), %r14
    movq 56(%rsi), %r15
    ldmxcsr 272(%rsi)
    movq 64(%rsi), %rdi
    movq 0(%rsi), %rsp
    movq 8(%rsi), %rax
    movq 72(%rsi), %rsi
    jmpq *%rax

zygos_make_context:
_zygos_make_context:
    # RDI = *CpuFiberRegisters, RSI = stack_top, RDX = entry_fn, RCX = arg
    andq $-16, %rsi
    subq $8, %rsi
    movq %rsi, 0(%rdi)
    movq %rdx, 8(%rdi)
    movq %rcx, 64(%rdi)
    movl $0x1F80, 272(%rdi)
    ret
/* Declare a non-executable stack on ELF targets: without this note, GNU ld
 * assumes an executable stack for any binary that links this object. */
#ifdef __ELF__
.section .note.GNU-stack,"",@progbits
#endif
