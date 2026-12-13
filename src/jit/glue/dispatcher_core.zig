const profiler = @import("../profiler.zig");
const trampoline = @import("../dispatcher/trampoline.zig");
const disp_osr = @import("../dispatcher/osr.zig");

pub const JitCompiledFunc = trampoline.JitCompiledFunc;
pub const JitDispatcher = trampoline.JitDispatcher;
pub const HotnessProfiler = profiler.HotnessProfiler;
pub const StackMap = disp_osr.StackMap;
pub const DeoptKey = disp_osr.DeoptKey;
pub const DeoptMetadata = disp_osr.DeoptMetadata;
pub const freeDeoptMetadata = disp_osr.freeDeoptMetadata;
pub const InlineCache = disp_osr.InlineCache;
pub const i64ToValue = @import("../dispatcher/safepoints.zig").i64ToValue;
pub const valueToI64 = @import("../dispatcher/safepoints.zig").valueToI64;
