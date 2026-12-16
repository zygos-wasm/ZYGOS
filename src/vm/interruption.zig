const std = @import("std");
const AtomicU64 = @import("../sync/atomic64.zig").AtomicU64;

/// VM Execution Interruption Manager:
/// Handles asynchronous execution aborts, timeouts, and fuel/gas exhaustion interrupt handles.
pub const InterruptionManager = struct {
    abort_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    remaining_fuel: AtomicU64 = AtomicU64.init(0),
    enable_metering: bool = false,

    pub fn init(fuel_limit: u64, enable_metering: bool) InterruptionManager {
        return .{
            .remaining_fuel = AtomicU64.init(fuel_limit),
            .enable_metering = enable_metering,
        };
    }

    /// Requests an immediate execution abort
    pub fn requestAbort(self: *InterruptionManager) void {
        self.abort_requested.store(true, .release);
    }

    /// Checks if execution should be interrupted at instruction boundaries
    pub fn checkInterruption(self: *InterruptionManager, instructions_executed: u64) !void {
        if (self.abort_requested.load(.acquire)) {
            return error.ExecutionAborted;
        }
        if (self.enable_metering) {
            var current = self.remaining_fuel.load(.acquire);
            while (true) {
                if (instructions_executed >= current) {
                    return error.FuelExhausted;
                }
                if (self.remaining_fuel.cmpxchgWeak(
                    current,
                    current - instructions_executed,
                    .acq_rel,
                    .acquire,
                )) |updated| {
                    current = updated;
                } else {
                    break;
                }
            }
        }
    }
};
