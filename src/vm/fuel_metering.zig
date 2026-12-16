const std = @import("std");
const AtomicU64 = @import("../sync/atomic64.zig").AtomicU64;

/// Fuel Metering Engine:
/// Tracks instruction execution gas consumption to prevent infinite loops and enforce strict resource bounds in guest WASM modules.
pub const FuelMeteringEngine = struct {
    remaining_fuel: AtomicU64,
    initial_fuel: u64,
    enable_strict_abort: bool = true,

    pub fn init(initial_fuel: u64) FuelMeteringEngine {
        return .{
            .remaining_fuel = AtomicU64.init(initial_fuel),
            .initial_fuel = initial_fuel,
        };
    }

    /// Consumes specified fuel amount for an executed bytecode sequence
    pub fn consumeFuel(self: *FuelMeteringEngine, amount: u64) !void {
        if (amount == 0) return;
        var current = self.remaining_fuel.load(.acquire);
        while (true) {
            if (amount > current) {
                current = self.remaining_fuel.cmpxchgWeak(current, 0, .acq_rel, .acquire) orelse return error.OutOfFuel;
                continue;
            }
            const next = current - amount;
            current = self.remaining_fuel.cmpxchgWeak(current, next, .acq_rel, .acquire) orelse return;
        }
    }

    /// Adds additional fuel to running instance
    pub fn addFuel(self: *FuelMeteringEngine, amount: u64) void {
        _ = self.remaining_fuel.fetchAdd(amount, .release);
    }

    /// Resets fuel back to initial limit
    pub fn resetFuel(self: *FuelMeteringEngine) void {
        self.remaining_fuel.store(self.initial_fuel, .release);
    }
};
