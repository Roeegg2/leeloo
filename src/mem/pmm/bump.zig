const std = @import("std");
const mem = @import("kernel").mem;

pub const Error = error{
    OutOfMemory,
    EmptyAlloc,
};

pub const BumpAllocator = struct {
    curr: mem.PhysAddr,
    end: mem.PhysAddr,

    const Self = @This();

    pub fn alloc(self: *Self, frame_count: usize) Error!mem.PhysAddr {
        if (frame_count == 0)
            return Error.EmptyAlloc;
        const total_size = std.math.mul(usize, frame_count, mem.frame_size) catch return Error.OutOfMemory;
        const next_curr = std.math.add(usize, self.curr, total_size) catch return Error.OutOfMemory;

        if (next_curr >= self.end)
            return Error.OutOfMemory;

        const ret = self.curr;
        self.curr = next_curr;

        return ret;
    }

    // technically free does "nothing" on bump, but I figured it's good practice to call `free()` anyway
    pub fn free(self: *Self, addr: mem.PhysAddr) Error!void {
        _ = self;
        _ = addr;
    }
};
