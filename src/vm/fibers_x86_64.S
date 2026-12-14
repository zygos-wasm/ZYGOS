/*
 * Native Assembly Context Switching for Wasm FX Continuations (x86_64)
 * Matches CpuFiberRegisters layout in src/jit/stack_switching_fx.zig:
 *   0: rsp, 8: rip, 16: rbx, 24: rbp, 32: r12, 40: r13, 48: r14, 56: r15,
 *   64: rdi, 72: rsi, 80: r8, 88: r9, 96: r10, 104: r11,
 *   112..256: xmm6..xmm15, 272: mxcsr,
 *   296: teb_stack_base, 304: teb_stack_limit, 312: teb_dealloc_stack
 */

.text
.global zygos_switch_context
.global _zygos_switch_context
.global zygos_make_context
.global _zygos_make_context

#if defined(_WIN32) || defined(__CYGWIN__)
/* Windows x64 ABI: RCX = src_context, RDX = dst_context */
zygos_switch_context:
_zygos_switch_context:
    leaq 8(%rsp), %rax
    movq %rax, 0(%rcx)
    movq (%rsp), %rax
    movq %rax, 8(%rcx)
    movq %rbx, 16(%rcx)
    movq %rbp, 24(%rcx)
    movq %r12, 32(%rcx)
    movq %r13, 40(%rcx)
    movq %r14, 48(%rcx)
    movq %r15, 56(%rcx)
    movq %rdi, 64(%rcx)
    movq %rsi, 72(%rcx)
    movq %r8, 80(%rcx)
    movq %r9, 88(%rcx)
    movq %r10, 96(%rcx)
    movq %r11, 104(%rcx)

    movups %xmm6, 112(%rcx)
    movups %xmm7, 128(%rcx)
    movups %xmm8, 144(%rcx)
    movups %xmm9, 160(%rcx)
    movups %xmm10, 176(%rcx)
    movups %xmm11, 192(%rcx)
    movups %xmm12, 208(%rcx)
    movups %xmm13, 224(%rcx)
    movups %xmm14, 240(%rcx)
    movups %xmm15, 256(%rcx)
    stmxcsr 272(%rcx)

    movq %gs:0x08, %rax
    movq %rax, 296(%rcx)
    movq %gs:0x10, %rax
    movq %rax, 304(%rcx)
    movq %gs:0x1478, %rax
    movq %rax, 312(%rcx)

    movq 296(%rdx), %rax
    testq %rax, %rax
    jz 1f
    movq %rax, %gs:0x08
    movq 304(%rdx), %rax
    movq %rax, %gs:0x10
    movq 312(%rdx), %rax
    movq %rax, %gs:0x1478
1:
    movups 112(%rdx), %xmm6
    movups 128(%rdx), %xmm7
    movups 144(%rdx), %xmm8
    movups 160(%rdx), %xmm9
    movups 176(%rdx), %xmm10
    movups 192(%rdx), %xmm11
    movups 208(%rdx), %xmm12
    movups 224(%rdx), %xmm13
    movups 240(%rdx), %xmm14
    movups 256(%rdx), %xmm15
    ldmxcsr 272(%rdx)

    movq 16(%rdx), %rbx
    movq 24(%rdx), %rbp
    movq 32(%rdx), %r12
    movq 40(%rdx), %r13
    movq 48(%rdx), %r14
    movq 56(%rdx), %r15
    movq 64(%rdx), %rdi
    movq 72(%rdx), %rsi
    movq 80(%rdx), %r8
    movq 88(%rdx), %r9
    movq 96(%rdx), %r10
    movq 104(%rdx), %r11
    movq 0(%rdx), %rsp
    jmpq *8(%rdx)

/* Windows x64 ABI: RCX = *CpuFiberRegisters, RDX = stack_top, R8 = entry_fn, R9 = arg */
zygos_make_context:
_zygos_make_context:
    andq $-16, %rdx
    subq $8, %rdx
    movq %rdx, 0(%rcx)
    movq %r8, 8(%rcx)
    movq %r9, 64(%rcx)
    movl $0x1F80, 272(%rcx)
    ret

#else
/* System V AMD64 ABI: RDI = src_context, RSI = dst_context */
zygos_switch_context:
_zygos_switch_context:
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

    movq 16(%rsi), %rbx
    movq 24(%rsi), %rbp
    movq 32(%rsi), %r12
    movq 40(%rsi), %r13
    movq 48(%rsi), %r14
    movq 56(%rsi), %r15
    ldmxcsr 272(%rsi)
    movq 64(%rsi), %rdi
    movq 0(%rsi), %rax
    movq %rax, %rsp
    movq 8(%rsi), %rax
    movq 72(%rsi), %rsi
    jmpq *%rax

/* System V AMD64 ABI: RDI = *CpuFiberRegisters, RSI = stack_top, RDX = entry_fn, RCX = arg */
zygos_make_context:
_zygos_make_context:
    andq $-16, %rsi
    subq $8, %rsi
    movq %rsi, 0(%rdi)
    movq %rdx, 8(%rdi)
    movq %rcx, 64(%rdi)
    movl $0x1F80, 272(%rdi)
    ret
#endif
/* Declare a non-executable stack on ELF targets: without this note, GNU ld
 * assumes an executable stack for any binary that links this object. */
#ifdef __ELF__
.section .note.GNU-stack,"",@progbits
#endif
