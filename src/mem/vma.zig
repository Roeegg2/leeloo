// NOTE technically this is code duplication in `bump.zig` but it's a small amount of code and I plan
// on switching both anyway at some point, so whatever
const std = @import("std");
const mem = @import("kernel").mem;

const frame_size: usize = 0x1000;

pub const Error = error{ OutOfMemory, EmptyAlloc };

pub const Vma = struct {
    curr: mem.VirtAddr,
    end: mem.VirtAddr,

    const Self = @This();

    pub fn init() Self {
        // NOTE start at 0x1000 to skip null page
        return .{
            .curr = 0x1000,
            .end = mem.hhdm_offset,
        };
    }

    // TODO add alignment req?
    pub fn alloc(self: *Self, count: usize) !mem.VirtAddr {
        if (count == 0)
            return Error.EmptyAlloc;

        // NOTE using the std.math for these so we don't get UB on overflow
        const total_size = std.math.mul(usize, count, frame_size) catch return Error.OutOfMemory;
        const next_curr = std.math.add(usize, self.curr, total_size) catch return Error.OutOfMemory;

        if (next_curr >= self.end)
            return Error.OutOfMemory;

        const ret = self.curr;
        self.curr = next_curr;

        return ret;
    }

    // technically free does "nothing" on bump, but I figured it's good practice to call `free()` anyway
    pub fn free(self: *Self, addr: mem.VirtAddr, count: usize) !void {
        _ = self;
        _ = addr;
        _ = count;
    }
};

pub var allocator: Vma = undefined;

test "Vma initialization" {
    const vma = Vma.init();
    try std.testing.expectEqual(@as(mem.VirtAddr, 0x1000), vma.curr);
    try std.testing.expectEqual(mem.hhdm_offset, vma.end);
}

test "Vma sequential allocation" {
    var vma = Vma{
        .curr = 0x1000,
        .end = 0x10000,
    };

    const addr1 = try vma.alloc(1);
    try std.testing.expectEqual(@as(mem.VirtAddr, 0x1000), addr1);
    try std.testing.expectEqual(@as(mem.VirtAddr, 0x2000), vma.curr);

    const addr2 = try vma.alloc(3);
    try std.testing.expectEqual(@as(mem.VirtAddr, 0x2000), addr2);
    try std.testing.expectEqual(@as(mem.VirtAddr, 0x5000), vma.curr);
}

test "Vma empty allocation returns EmptyAlloc" {
    var vma = Vma{
        .curr = 0x1000,
        .end = 0x10000,
    };

    try std.testing.expectError(Error.EmptyAlloc, vma.alloc(0));
    try std.testing.expectEqual(@as(mem.VirtAddr, 0x1000), vma.curr);
}

test "Vma boundary and out-of-memory handling" {
    var vma = Vma{
        .curr = 0x1000,
        .end = 0x3000, // Space for 2 pages before hitting end (since check is >=)
    };

    // Exact boundary hit (0x1000 + 0x2000 == 0x3000) fails due to `>= self.end`
    try std.testing.expectError(Error.OutOfMemory, vma.alloc(2));
    try std.testing.expectEqual(@as(mem.VirtAddr, 0x1000), vma.curr);

    // 1 page succeeds
    const addr = try vma.alloc(1);
    try std.testing.expectEqual(@as(mem.VirtAddr, 0x1000), addr);

    // Subsequent page hits boundary and fails
    try std.testing.expectError(Error.OutOfMemory, vma.alloc(1));
}

test "Vma integer overflow handling" {
    var vma = Vma{
        .curr = 0x1000,
        .end = std.math.maxInt(usize),
    };

    // Multiplication overflow (count * frame_size)
    try std.testing.expectError(Error.OutOfMemory, vma.alloc(std.math.maxInt(usize)));

    // Addition overflow (curr + total_size)
    const max_pages = std.math.maxInt(usize) / frame_size;
    try std.testing.expectError(Error.OutOfMemory, vma.alloc(max_pages));
}

test "Vma free is a no-op" {
    var vma = Vma{
        .curr = 0x1000,
        .end = 0x10000,
    };

    const addr = try vma.alloc(2);
    try vma.free(addr, 2);
    try std.testing.expectEqual(@as(mem.VirtAddr, 0x3000), vma.curr);
}
