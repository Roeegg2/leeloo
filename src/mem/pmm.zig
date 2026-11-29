const std = @import("std");
const limine = @import("limine");
const mem = @import("kernel").mem;

const frame_size: usize = 0x1000;

pub const Error = error{
    OutOfMemory,
};

pub const BumpAllocator = struct {
    curr: mem.PhysAddr,
    end: mem.PhysAddr,

    const Self = @This();

    pub fn initFromLimine(memmap_entries: []*limine.MemoryMapEntry) Self {
        var max: ?*limine.MemoryMapEntry = null;

        for (memmap_entries) |entry| {
            if (entry.type != .usable)
                continue;

            if (max == null or entry.length > max.?.length)
                max = entry;
        }

        const best = max orelse @panic("No usable memory found");
        const curr = std.mem.alignForward(u64, best.base, frame_size);
        const end = std.mem.alignBackward(u64, best.base + best.length, frame_size);

        std.log.info("Bump PMM with start=0x{x} and frame count={}", .{ curr, (end -| curr) / frame_size });

        return .{
            .curr = curr,
            .end = end,
        };
    }

    pub fn alloc(self: *Self) !mem.PhysAddr {
        if (self.curr >= self.end)
            return Error.OutOfMemory;

        const ret = self.curr;
        self.curr += frame_size;

        return ret;
    }

    // technically free does "nothing" on bump, but I figured it's good practice to call `free()` anyway
    pub fn free(self: *Self, addr: mem.PhysAddr) !void {
        _ = self;
        _ = addr;
    }
};

pub var allocator: BumpAllocator = undefined;
