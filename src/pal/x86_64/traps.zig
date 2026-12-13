const cpu = @import("cpu.zig");

const is_bare_metal = cpu.is_bare_metal;
const CpuControl = cpu.CpuControl;
const Serial = cpu.Serial;

pub fn defaultExceptionHandler() callconv(.naked) void {
    if (is_bare_metal) {
        asm volatile (
            \\cli
            \\2: hlt
            \\jmp 2b
        );
    } else {
        asm volatile ("ret");
    }
}

pub export fn onPageFault(cr2: u64) callconv(.c) noreturn {
    Serial.writeString("\r\n[ZYGOS-TRAP] Page Fault (#PF) CR2=");
    Serial.writeHex(cr2);
    Serial.writeString("\r\n");
    CpuControl.hlt();
}

pub export fn onDoubleFault() callconv(.c) noreturn {
    Serial.writeString("\r\n[ZYGOS-TRAP] Double Fault (#DF) triggered!\r\n");
    CpuControl.hlt();
}

pub fn doubleFaultHandler() callconv(.naked) void {
    if (is_bare_metal) {
        asm volatile (
            \\cli
            \\cld
            \\andq $-16, %%rsp
            \\subq $32, %%rsp
            \\call onDoubleFault
            \\2: hlt
            \\jmp 2b
        );
    } else {
        asm volatile ("ret");
    }
}

pub fn pageFaultHandler() callconv(.naked) void {
    if (is_bare_metal) {
        asm volatile (
            \\cli
            \\cld
            \\mov %%cr2, %%rcx
            \\mov %%cr2, %%rdi
            \\andq $-16, %%rsp
            \\subq $32, %%rsp
            \\call onPageFault
            \\2: hlt
            \\jmp 2b
        );
    } else {
        asm volatile ("ret");
    }
}
