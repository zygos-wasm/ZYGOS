const mem_manager = @import("../mem_manager.zig");

pub const JitMemory = mem_manager.JitMemory;
pub const flushInstructionCache = mem_manager.flushInstructionCache;
pub const JitSlabAllocator = mem_manager.JitSlabAllocator;
