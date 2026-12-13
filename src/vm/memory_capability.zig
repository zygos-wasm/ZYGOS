const std = @import("std");

pub const CapabilityFlags = packed struct {
    read: bool = false,
    write: bool = false,
    execute: bool = false,
    grant: bool = false,
    revoke: bool = false,
};

/// Object-Capability Memory Security Token:
/// Enforces capability-based security boundaries for WASM memory segments,
/// ensuring fine-grained access control across guest module boundaries.
pub const MemoryCapabilityToken = struct {
    base_address: usize,
    region_size: usize,
    flags: CapabilityFlags,
    token_id: u64,

    pub fn init(base_address: usize, region_size: usize, flags: CapabilityFlags, token_id: u64) MemoryCapabilityToken {
        return .{
            .base_address = base_address,
            .region_size = region_size,
            .flags = flags,
            .token_id = token_id,
        };
    }

    /// Validates if an access request satisfies the token capability permissions
    pub fn validateAccess(self: MemoryCapabilityToken, target_addr: usize, requested_size: usize, access_type: enum { read, write, execute }) bool {
        if (target_addr < self.base_address) return false;
        const offset = target_addr - self.base_address;
        if (offset > self.region_size or requested_size > self.region_size - offset) {
            return false;
        }
        return switch (access_type) {
            .read => self.flags.read,
            .write => self.flags.write,
            .execute => self.flags.execute,
        };
    }
};
