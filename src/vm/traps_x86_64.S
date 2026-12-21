.global zygosSetJmp
.global zygosLongJmp
.global zygosWritePkru
.global zygosReadPkru
.global zygosAmxLoadTileConfig
.global zygosAmxReleaseTiles
.global zygosAmxTileZero
.global zygosAmxBf16GemmTile
.global zygosSgxEnterAndScrub
.global zygosSaveXmmRegs
.global zygosRestoreXmmRegs
.global zygosAotInvokeNativeAbi

#if defined(__linux__) || defined(__APPLE__)
.type zygosSetJmp, @function
zygosSetJmp:
    .intel_syntax noprefix
    mov [rdi + 0], rbx
    mov [rdi + 8], rsp
    mov [rdi + 16], rbp
    mov [rdi + 24], r12
    mov [rdi + 32], r13
    mov [rdi + 40], r14
    mov [rdi + 48], r15
    mov r8, [rsp]
    mov [rdi + 56], r8
    xor eax, eax
    ret
    .att_syntax
.size zygosSetJmp, .-zygosSetJmp

.type zygosLongJmp, @function
zygosLongJmp:
    .intel_syntax noprefix
    mov rbx, [rdi + 0]
    mov rsp, [rdi + 8]
    mov rbp, [rdi + 16]
    mov r12, [rdi + 24]
    mov r13, [rdi + 32]
    mov r14, [rdi + 40]
    mov r15, [rdi + 48]
    mov r8, [rdi + 56]
    mov [rsp], r8
    mov eax, esi
    ret
    .att_syntax
.size zygosLongJmp, .-zygosLongJmp

.type zygosWritePkru, @function
zygosWritePkru:
    .intel_syntax noprefix
    mov eax, edi
    xor ecx, ecx
    xor edx, edx
    .byte 0x0f, 0x01, 0xef
    ret
    .att_syntax
.size zygosWritePkru, .-zygosWritePkru

.type zygosReadPkru, @function
zygosReadPkru:
    .intel_syntax noprefix
    xor ecx, ecx
    .byte 0x0f, 0x01, 0xee
    ret
    .att_syntax
.size zygosReadPkru, .-zygosReadPkru

.type zygosAmxLoadTileConfig, @function
zygosAmxLoadTileConfig:
    .intel_syntax noprefix
    .byte 0xc4, 0xe2, 0x78, 0x49, 0x07
    ret
    .att_syntax
.size zygosAmxLoadTileConfig, .-zygosAmxLoadTileConfig

.type zygosAmxReleaseTiles, @function
zygosAmxReleaseTiles:
    .intel_syntax noprefix
    .byte 0xc4, 0xe2, 0x78, 0x49, 0xc0
    ret
    .att_syntax
.size zygosAmxReleaseTiles, .-zygosAmxReleaseTiles

.type zygosAmxTileZero, @function
zygosAmxTileZero:
    .intel_syntax noprefix
    .byte 0xc4, 0xe2, 0x7b, 0x49, 0xc0
    ret
    .att_syntax
.size zygosAmxTileZero, .-zygosAmxTileZero

.type zygosAmxBf16GemmTile, @function
zygosAmxBf16GemmTile:
    .intel_syntax noprefix
    .byte 0xc4, 0x82, 0x7b, 0x4b, 0x04, 0x08
    .byte 0xc4, 0xe2, 0x7b, 0x4b, 0x0c, 0x37
    .byte 0xc4, 0xe2, 0x7b, 0x4b, 0x14, 0x0a
    .byte 0xc4, 0xe2, 0x6a, 0x5c, 0xc1
    .byte 0xc4, 0x82, 0x7a, 0x4b, 0x04, 0x08
    ret
    .att_syntax
.size zygosAmxBf16GemmTile, .-zygosAmxBf16GemmTile

.type zygosSgxEnterAndScrub, @function
zygosSgxEnterAndScrub:
    .intel_syntax noprefix
    push rbx
    mov rbx, rdi
    mov rcx, rsi
    mov rdi, rdx
    mov eax, 2
    .byte 0x0f, 0x01, 0xd7
    xor rcx, rcx
    xor rdx, rdx
    xor rsi, rsi
    xor rdi, rdi
    xor r8, r8
    xor r9, r9
    xor r10, r10
    xor r11, r11
    vzeroupper
    pxor xmm0, xmm0
    pxor xmm1, xmm1
    pxor xmm2, xmm2
    pxor xmm3, xmm3
    pxor xmm4, xmm4
    pxor xmm5, xmm5
    pxor xmm6, xmm6
    pxor xmm7, xmm7
    pxor xmm8, xmm8
    pxor xmm9, xmm9
    pxor xmm10, xmm10
    pxor xmm11, xmm11
    pxor xmm12, xmm12
    pxor xmm13, xmm13
    pxor xmm14, xmm14
    pxor xmm15, xmm15
    pop rbx
    ret
    .att_syntax
.size zygosSgxEnterAndScrub, .-zygosSgxEnterAndScrub

.type zygosSaveXmmRegs, @function
zygosSaveXmmRegs:
    .intel_syntax noprefix
    movdqu [rdi + 136], xmm6
    movdqu [rdi + 152], xmm7
    movdqu [rdi + 168], xmm8
    movdqu [rdi + 184], xmm9
    movdqu [rdi + 200], xmm10
    movdqu [rdi + 216], xmm11
    movdqu [rdi + 232], xmm12
    movdqu [rdi + 248], xmm13
    movdqu [rdi + 264], xmm14
    movdqu [rdi + 280], xmm15
    ret
    .att_syntax
.size zygosSaveXmmRegs, .-zygosSaveXmmRegs

.type zygosRestoreXmmRegs, @function
zygosRestoreXmmRegs:
    .intel_syntax noprefix
    movdqu xmm6, [rdi + 136]
    movdqu xmm7, [rdi + 152]
    movdqu xmm8, [rdi + 168]
    movdqu xmm9, [rdi + 184]
    movdqu xmm10, [rdi + 200]
    movdqu xmm11, [rdi + 216]
    movdqu xmm12, [rdi + 232]
    movdqu xmm13, [rdi + 248]
    movdqu xmm14, [rdi + 264]
    movdqu xmm15, [rdi + 280]
    ret
    .att_syntax
.size zygosRestoreXmmRegs, .-zygosRestoreXmmRegs

.type zygosAotInvokeNativeAbi, @function
zygosAotInvokeNativeAbi:
    .intel_syntax noprefix
    push rbp
    mov rbp, rsp
    push rbx
    sub rsp, 8
    mov rbx, rdi
    mov rcx, [rbx + 144]
    test rcx, rcx
    jz .L_aot_sysv_call
    mov rax, rcx
    and rax, 1
    shl rax, 3
    sub rsp, rax
    mov rsi, [rbx + 136]
    shl rcx, 3
    add rsi, rcx
.L_aot_sysv_loop:
    sub rsi, 8
    mov rax, [rsi]
    push rax
    sub rcx, 8
    jnz .L_aot_sysv_loop
.L_aot_sysv_call:
    movq xmm0, qword ptr [rbx + 72]
    movq xmm1, qword ptr [rbx + 80]
    movq xmm2, qword ptr [rbx + 88]
    movq xmm3, qword ptr [rbx + 96]
    movq xmm4, qword ptr [rbx + 104]
    movq xmm5, qword ptr [rbx + 112]
    movq xmm6, qword ptr [rbx + 120]
    movq xmm7, qword ptr [rbx + 128]
    mov rdi, [rbx + 8]
    mov rsi, [rbx + 16]
    mov rdx, [rbx + 24]
    mov rcx, [rbx + 32]
    mov r8, [rbx + 40]
    mov r9, [rbx + 48]
    mov rax, [rbx]
    call rax
    mov [rbx + 152], rax
    movq qword ptr [rbx + 160], xmm0
    mov rbx, [rbp - 8]
    mov rsp, rbp
    pop rbp
    ret
    .att_syntax
.size zygosAotInvokeNativeAbi, .-zygosAotInvokeNativeAbi

#elif defined(_WIN32) || defined(_WIN64)
#ifdef __x86_64__
zygosSetJmp:
    .intel_syntax noprefix
    mov [rcx + 0], rbx
    mov [rcx + 8], rsp
    mov [rcx + 16], rbp
    mov [rcx + 24], r12
    mov [rcx + 32], r13
    mov [rcx + 40], r14
    mov [rcx + 48], r15
    mov [rcx + 56], rdi
    mov [rcx + 64], rsi
    mov r8, [rsp]
    mov [rcx + 72], r8
    
    /* Windows x64 ABI non-volatile XMM registers (XMM6-XMM15) */
    movdqu [rcx + 80], xmm6
    movdqu [rcx + 96], xmm7
    movdqu [rcx + 112], xmm8
    movdqu [rcx + 128], xmm9
    movdqu [rcx + 144], xmm10
    movdqu [rcx + 160], xmm11
    movdqu [rcx + 176], xmm12
    movdqu [rcx + 192], xmm13
    movdqu [rcx + 208], xmm14
    movdqu [rcx + 224], xmm15

    xor eax, eax
    ret
    .att_syntax

zygosLongJmp:
    .intel_syntax noprefix
    mov rbx, [rcx + 0]
    mov rsp, [rcx + 8]
    mov rbp, [rcx + 16]
    mov r12, [rcx + 24]
    mov r13, [rcx + 32]
    mov r14, [rcx + 40]
    mov r15, [rcx + 48]
    mov rdi, [rcx + 56]
    mov rsi, [rcx + 64]
    mov r8, [rcx + 72]
    
    /* Windows x64 ABI non-volatile XMM registers (XMM6-XMM15) */
    movdqu xmm6, [rcx + 80]
    movdqu xmm7, [rcx + 96]
    movdqu xmm8, [rcx + 112]
    movdqu xmm9, [rcx + 128]
    movdqu xmm10, [rcx + 144]
    movdqu xmm11, [rcx + 160]
    movdqu xmm12, [rcx + 176]
    movdqu xmm13, [rcx + 192]
    movdqu xmm14, [rcx + 208]
    movdqu xmm15, [rcx + 224]

    mov [rsp], r8
    mov eax, edx
    ret

zygosWritePkru:
    .intel_syntax noprefix
    mov eax, ecx
    xor ecx, ecx
    xor edx, edx
    .byte 0x0f, 0x01, 0xef
    ret

zygosReadPkru:
    .intel_syntax noprefix
    xor ecx, ecx
    .byte 0x0f, 0x01, 0xee
    ret

zygosAmxLoadTileConfig:
    .intel_syntax noprefix
    push rdi
    mov rdi, rcx
    .byte 0xc4, 0xe2, 0x78, 0x49, 0x07
    pop rdi
    ret

zygosAmxReleaseTiles:
    .intel_syntax noprefix
    .byte 0xc4, 0xe2, 0x78, 0x49, 0xc0
    ret

zygosAmxTileZero:
    .intel_syntax noprefix
    .byte 0xc4, 0xe2, 0x7b, 0x49, 0xc0
    ret

zygosAmxBf16GemmTile:
    .intel_syntax noprefix
    push rdi
    push rsi
    mov rdi, rcx
    mov rsi, rdx
    mov rax, r8
    mov r10, r9
    mov r8, [rsp + 56]
    mov r9, [rsp + 64]
    mov rdx, rax
    mov rcx, r10
    .byte 0xc4, 0x82, 0x7b, 0x4b, 0x04, 0x08
    .byte 0xc4, 0xe2, 0x7b, 0x4b, 0x0c, 0x37
    .byte 0xc4, 0xe2, 0x7b, 0x4b, 0x14, 0x0a
    .byte 0xc4, 0xe2, 0x6a, 0x5c, 0xc1
    .byte 0xc4, 0x82, 0x7a, 0x4b, 0x04, 0x08
    pop rsi
    pop rdi
    ret

zygosSgxEnterAndScrub:
    .intel_syntax noprefix
    push rbx
    push rdi
    push rsi
    mov rbx, rcx
    mov rcx, rdx
    mov rdi, r8
    mov eax, 2
    .byte 0x0f, 0x01, 0xd7
    xor rcx, rcx
    xor rdx, rdx
    xor rsi, rsi
    xor rdi, rdi
    xor r8, r8
    xor r9, r9
    xor r10, r10
    xor r11, r11
    vzeroupper
    pxor xmm0, xmm0
    pxor xmm1, xmm1
    pxor xmm2, xmm2
    pxor xmm3, xmm3
    pxor xmm4, xmm4
    pxor xmm5, xmm5
    pop rsi
    pop rdi
    pop rbx
    ret

zygosSaveXmmRegs:
    .intel_syntax noprefix
    movdqu [rcx + 136], xmm6
    movdqu [rcx + 152], xmm7
    movdqu [rcx + 168], xmm8
    movdqu [rcx + 184], xmm9
    movdqu [rcx + 200], xmm10
    movdqu [rcx + 216], xmm11
    movdqu [rcx + 232], xmm12
    movdqu [rcx + 248], xmm13
    movdqu [rcx + 264], xmm14
    movdqu [rcx + 280], xmm15
    ret

zygosRestoreXmmRegs:
    .intel_syntax noprefix
    movdqu xmm6, [rcx + 136]
    movdqu xmm7, [rcx + 152]
    movdqu xmm8, [rcx + 168]
    movdqu xmm9, [rcx + 184]
    movdqu xmm10, [rcx + 200]
    movdqu xmm11, [rcx + 216]
    movdqu xmm12, [rcx + 232]
    movdqu xmm13, [rcx + 248]
    movdqu xmm14, [rcx + 264]
    movdqu xmm15, [rcx + 280]
    ret
    .att_syntax

zygosAotInvokeNativeAbi:
    .intel_syntax noprefix
    push rbp
    mov rbp, rsp
    push rbx
    push rsi
    push rdi
    sub rsp, 8
    mov rbx, rcx
    mov rcx, [rbx + 144]
    test rcx, rcx
    jz .L_aot_win_call
    mov rax, rcx
    and rax, 1
    shl rax, 3
    sub rsp, rax
    mov rsi, [rbx + 136]
    shl rcx, 3
    add rsi, rcx
.L_aot_win_loop:
    sub rsi, 8
    mov rax, [rsi]
    push rax
    sub rcx, 8
    jnz .L_aot_win_loop
.L_aot_win_call:
    sub rsp, 32
    movq xmm0, qword ptr [rbx + 72]
    movq xmm1, qword ptr [rbx + 80]
    movq xmm2, qword ptr [rbx + 88]
    movq xmm3, qword ptr [rbx + 96]
    mov rcx, [rbx + 8]
    mov rdx, [rbx + 16]
    mov r8, [rbx + 24]
    mov r9, [rbx + 32]
    mov rax, [rbx]
    call rax
    mov [rbx + 152], rax
    movq qword ptr [rbx + 160], xmm0
    lea rsp, [rbp - 24]
    pop rdi
    pop rsi
    pop rbx
    pop rbp
    ret
    .att_syntax
#endif
#endif
/* Declare a non-executable stack on ELF targets: without this note, GNU ld
 * assumes an executable stack for any binary that links this object. */
#ifdef __ELF__
.section .note.GNU-stack,"",@progbits
#endif
