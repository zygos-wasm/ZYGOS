.intel_syntax noprefix
.text
.global _zygosSetJmp
.global _zygosLongJmp

_zygosSetJmp:
    mov eax, [esp + 4]
    mov [eax + 0], ebx
    mov [eax + 4], esi
    mov [eax + 8], edi
    mov [eax + 12], ebp
    mov [eax + 16], esp
    mov ecx, [esp]
    mov [eax + 20], ecx
    xor eax, eax
    ret

_zygosLongJmp:
    mov edx, [esp + 4]
    mov eax, [esp + 8]
    test eax, eax
    jnz 1f
    mov eax, 1
1:
    mov ebx, [edx + 0]
    mov esi, [edx + 4]
    mov edi, [edx + 8]
    mov ebp, [edx + 12]
    mov esp, [edx + 16]
    mov ecx, [edx + 20]
    mov [esp], ecx
    ret
