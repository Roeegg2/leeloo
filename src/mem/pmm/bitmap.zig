const std = @import("std");
const mem = @import("kernel").mem;

pub const Error = error{
    OutOfMemory,
    OutOfBounds,
    EmptyAlloc,
    EmptyFree,
    InvalidBitmapSize,
    UnalignedAddress,
    AlreadyAllocated,
    AlreadyFree,
};

// NOTE alloc/free of frame 0x0 isn't handled here. as part of `init` logic, it's marked as
// allocated by default - it's up to us to not free and use it if we shouldn't. enforcing this
// universally at the PMM level feels wrong.
pub const BitmapAllocator = struct {
    // NOTE technically could be a usize, but it's simpler using u64 because of the known alignment
    // (and we're targeting x64 only for now anyway)
    bitmap: []u64,
    // always points to last allocated address + 1
    hint: usize,
    total_frames: usize,

    const Self = @This();

    pub fn init(bitmap: []u64, total_frames: usize) Error!Self {
        if (total_frames == 0 or bitmap.len == 0 or bitmap.len < @divCeil(total_frames, 64))
            return Error.InvalidBitmapSize;
        @memset(bitmap, std.math.maxInt(u64));

        return Self{
            .bitmap = bitmap,
            .hint = 0,
            .total_frames = total_frames,
        };
    }

    // NOTE the returned address is only guaranteed to be aligned to a single frame, no matter the
    // frame_count that is passed
    pub fn alloc(self: *Self, frame_count: usize) Error!mem.PhysAddr {
        if (frame_count == 0)
            return Error.EmptyAlloc;
        if (frame_count > self.total_frames)
            return Error.OutOfBounds;

        // break the scan into 2 to support a wrap around
        const passes = [2][2]usize{
            .{ self.hint, self.total_frames },
            .{ 0, @min(self.total_frames, self.hint + frame_count) },
        };

        for (passes) |pass| {
            var curr = pass[0];
            const end = pass[1];

            var count: usize = 0;
            while (curr < end) {
                const word = self.bitmap[curr / 64];
                const index: u6 = @intCast(curr % 64);
                // ignore the previous bits (those before `hint`) for our checks (and also negate
                // before just for ease of computation)
                const real_word_inverted = (~word) >> index;
                // if also the remainder of this 64bit chunck is used:
                if (real_word_inverted == 0) {
                    count = 0;
                    // jump over to the next bit
                    curr = std.mem.alignForward(usize, curr + 1, 64);
                    continue;
                }

                // Count Of Free Bits In This Word
                const cofbitw = @ctz(~real_word_inverted);
                // if we found enough free frames to satisfy the request
                if (count + cofbitw >= frame_count) {
                    const ret_bit = curr - count;
                    self.updateRange(ret_bit, frame_count, true);
                    // set the hint to the first bit after the newly allocated lot (and then mod the
                    // total_frame count, so we wrap around if needed)
                    self.hint = (ret_bit + frame_count) % self.total_frames;
                    return ret_bit * mem.frame_size;
                }

                // if we haven't found enough bits in this word, but they're at the end write it
                // down (since if we find enough in the next word we're gucci) and keep looking.
                // Otherwise, continue looking right after the hit bit
                if (cofbitw + index == 64) {
                    count += cofbitw;
                    curr += cofbitw;
                } else {
                    count = 0;
                    curr += cofbitw + 1;
                }
            }
        }

        // if we couldn't find a free chunck to allocate in either pass, we can't satisfy the
        // allocation :(
        return Error.OutOfMemory;
    }

    pub fn allocAt(self: *Self, addr: mem.PhysAddr, frame_count: usize) Error!void {
        if (frame_count == 0)
            return Error.EmptyAlloc;
        if (!std.mem.isAligned(addr, mem.frame_size))
            return Error.UnalignedAddress;
        if (frame_count > self.total_frames)
            return Error.OutOfBounds;

        const start_frame = addr / mem.frame_size;
        if (start_frame >= self.total_frames or frame_count > self.total_frames - start_frame)
            return Error.OutOfBounds;

        if (!self.checkRange(start_frame, frame_count, false))
            return Error.AlreadyAllocated;

        self.updateRange(start_frame, frame_count, true);
    }

    pub fn free(self: *Self, addr: mem.PhysAddr, frame_count: usize) Error!void {
        if (frame_count == 0)
            return Error.EmptyFree;
        if (!std.mem.isAligned(addr, mem.frame_size))
            return Error.UnalignedAddress;
        if (frame_count > self.total_frames)
            return Error.OutOfBounds;

        const start_frame = addr / mem.frame_size;
        if (start_frame >= self.total_frames or frame_count > self.total_frames - start_frame)
            return Error.OutOfBounds;

        if (!self.checkRange(start_frame, frame_count, true))
            return Error.AlreadyFree;

        self.updateRange(start_frame, frame_count, false);
    }

    fn updateRange(self: *Self, start_bit: usize, count: usize, comptime set: bool) void {
        const start_index = start_bit / 64;
        const end_index = (start_bit + count - 1) / 64;
        const start_offset: u6 = @intCast(start_bit % 64);
        const end_offset: u6 = @intCast((start_bit + count - 1) % 64);

        const start_mask: u64 = std.math.boolMask(u64, true) << start_offset;
        const end_mask: u64 = std.math.boolMask(u64, true) >> (63 - end_offset);

        // handle the case where the bits are all contained to a single word
        if (start_index == end_index) {
            const mask = start_mask & end_mask;
            if (set)
                self.bitmap[start_index] |= mask
            else
                self.bitmap[start_index] &= ~mask;
            return;
        }

        if (set) {
            self.bitmap[start_index] |= start_mask;
            self.bitmap[end_index] |= end_mask;
        } else {
            self.bitmap[start_index] &= ~start_mask;
            self.bitmap[end_index] &= ~end_mask;
        }

        // fill in all the bits in between
        const fill: u64 = if (set) std.math.maxInt(u64) else 0;
        @memset(self.bitmap[start_index + 1 .. end_index], fill);
    }

    fn checkRange(self: *const Self, start_bit: usize, count: usize, comptime set: bool) bool {
        const start_index = start_bit / 64;
        const end_index = (start_bit + count - 1) / 64;
        const start_offset: u6 = @intCast(start_bit % 64);
        const end_offset: u6 = @intCast((start_bit + count - 1) % 64);

        const start_mask: u64 = std.math.boolMask(u64, true) << start_offset;
        const end_mask: u64 = std.math.boolMask(u64, true) >> (63 - end_offset);

        if (start_index == end_index) {
            const word = if (set) ~self.bitmap[start_index] else self.bitmap[start_index];
            return (word & (start_mask & end_mask)) == 0;
        }

        const first = if (set) ~self.bitmap[start_index] else self.bitmap[start_index];
        if ((first & start_mask) != 0) return false;

        const last = if (set) ~self.bitmap[end_index] else self.bitmap[end_index];
        if ((last & end_mask) != 0) return false;

        const target: u64 = if (set) std.math.boolMask(u64, true) else std.math.boolMask(u64, false);
        // all that is left to check are the words in the middle
        return std.mem.allEqual(u64, self.bitmap[start_index + 1 .. end_index], target);
    }
};

test "BitmapAllocator: initialization and validation" {
    var buf: [4]u64 = undefined;

    try std.testing.expectError(Error.InvalidBitmapSize, BitmapAllocator.init(&.{}, 64));
    try std.testing.expectError(Error.InvalidBitmapSize, BitmapAllocator.init(&buf, 0));
    try std.testing.expectError(Error.InvalidBitmapSize, BitmapAllocator.init(buf[0..1], 65));

    const alloc = try BitmapAllocator.init(buf[0..2], 100);
    try std.testing.expectEqual(@as(usize, 0), alloc.hint);
    try std.testing.expectEqual(@as(usize, 100), alloc.total_frames);
    // All bits should start as allocated (all 1s)
    try std.testing.expectEqual(std.math.maxInt(u64), buf[0]);
    try std.testing.expectEqual(std.math.maxInt(u64), buf[1]);
}

test "BitmapAllocator: basic alloc and free" {
    var buf: [2]u64 = undefined;
    var alloc = try BitmapAllocator.init(&buf, 128);

    // Initially completely full
    try std.testing.expectError(Error.OutOfMemory, alloc.alloc(1));

    // Free first 10 frames
    try alloc.free(0, 10);

    const alloc1 = try alloc.alloc(4);
    try std.testing.expectEqual(@as(mem.PhysAddr, 0), alloc1);
    try std.testing.expectEqual(@as(usize, 4), alloc.hint);

    const alloc2 = try alloc.alloc(6);
    try std.testing.expectEqual(@as(mem.PhysAddr, 4 * mem.frame_size), alloc2);
    try std.testing.expectEqual(@as(usize, 10), alloc.hint);

    // Exhausted again
    try std.testing.expectError(Error.OutOfMemory, alloc.alloc(1));
}

test "BitmapAllocator: multi-word boundary spanning" {
    var buf: [4]u64 = undefined;
    var alloc = try BitmapAllocator.init(&buf, 256);

    // Free a 150-frame region spanning words 0, 1, and 2 (frames 10..160)
    try alloc.free(10 * mem.frame_size, 150);

    const addr = try alloc.alloc(150);
    try std.testing.expectEqual(@as(mem.PhysAddr, 10 * mem.frame_size), addr);
    try std.testing.expectEqual(@as(usize, 160), alloc.hint);
    try std.testing.expectError(Error.OutOfMemory, alloc.alloc(1));

    // Free it back and verify partial re-allocation across boundary (frames 60..70)
    try alloc.free(10 * mem.frame_size, 150);
    try alloc.allocAt(10 * mem.frame_size, 50); // occupy 10..60

    const cross_word = try alloc.alloc(10); // should grab 60..70 (crosses 64-bit boundary)
    try std.testing.expectEqual(@as(mem.PhysAddr, 60 * mem.frame_size), cross_word);
}

test "BitmapAllocator: wrap-around search and hint behavior" {
    var buf: [2]u64 = undefined;
    var alloc = try BitmapAllocator.init(&buf, 100);

    // Free frames 0..5 and 90..95
    try alloc.free(0, 5);
    try alloc.free(90 * mem.frame_size, 5);

    // Force hint to 90 by allocating at 90..92
    try alloc.allocAt(90 * mem.frame_size, 2);
    alloc.hint = 92;

    // 3 frames left at 92..95 -> fits before end
    const alloc1 = try alloc.alloc(3);
    try std.testing.expectEqual(@as(mem.PhysAddr, 92 * mem.frame_size), alloc1);
    try std.testing.expectEqual(@as(usize, 95), alloc.hint);

    // Next alloc must wrap around to frame 0
    const alloc2 = try alloc.alloc(4);
    try std.testing.expectEqual(@as(mem.PhysAddr, 0), alloc2);
    try std.testing.expectEqual(@as(usize, 4), alloc.hint);
}

test "BitmapAllocator: non-multiple-of-64 total_frames boundary" {
    var buf: [2]u64 = undefined;
    // Only 70 valid frames, even though buf holds 128 bits
    var alloc = try BitmapAllocator.init(&buf, 70);

    // Free up to the exact limit
    try alloc.free(0, 70);

    // Out of bounds checks against total_frames (70), not buffer capacity (128)
    try std.testing.expectError(Error.OutOfBounds, alloc.alloc(71));
    try std.testing.expectError(Error.OutOfBounds, alloc.free(65 * mem.frame_size, 6));
    try std.testing.expectError(Error.OutOfBounds, alloc.allocAt(70 * mem.frame_size, 1));

    // Exact fit should succeed and wrap hint to 0
    const addr = try alloc.alloc(70);
    try std.testing.expectEqual(@as(mem.PhysAddr, 0), addr);
    try std.testing.expectEqual(@as(usize, 0), alloc.hint);
}

test "BitmapAllocator: allocAt and error edge cases" {
    var buf: [2]u64 = undefined;
    var alloc = try BitmapAllocator.init(&buf, 128);

    // Empty operations
    try std.testing.expectError(Error.EmptyAlloc, alloc.alloc(0));
    try std.testing.expectError(Error.EmptyAlloc, alloc.allocAt(0, 0));
    try std.testing.expectError(Error.EmptyFree, alloc.free(0, 0));

    // Unaligned addresses
    try std.testing.expectError(Error.UnalignedAddress, alloc.allocAt(1, 1));
    try std.testing.expectError(Error.UnalignedAddress, alloc.free(mem.frame_size + 1, 1));

    // Double free / partially free range
    try alloc.free(0, 5);
    try std.testing.expectError(Error.AlreadyFree, alloc.free(0, 5));
    try std.testing.expectError(Error.AlreadyFree, alloc.free(4 * mem.frame_size, 2)); // frame 4 is free, 5 is alloc'd

    // Double alloc / partially allocated range
    try alloc.allocAt(2 * mem.frame_size, 2); // frames 2, 3 allocated; 0, 1, 4 still free
    try std.testing.expectError(Error.AlreadyAllocated, alloc.allocAt(2 * mem.frame_size, 1));
    try std.testing.expectError(Error.AlreadyAllocated, alloc.allocAt(1 * mem.frame_size, 2)); // frame 1 free, 2 alloc'd
}
