//! uefi_entry.zig — Top-level UEFI bootloader entry for ZYGOS Bare-Metal Unikernel
pub const uefi = @import("bootloader/uefi.zig");

// Re-export declarations from uefi.zig
pub const efi_main = uefi.efi_main;
pub const main = uefi.main;
