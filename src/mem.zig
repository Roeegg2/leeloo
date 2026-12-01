pub const pmm = @import("mem/pmm.zig");

pub const VirtAddr = usize;
pub const PhysAddr = u64;
pub const frame_size: usize = 0x1000;

// WARN make sure you use only after it's initialized!!!
pub var hhdm_offset: u64 = undefined;
