const mem = @import("kernel").mem;
const std = @import("std");
const limine = @import("limine");
const pmm = @import("pmm/bitmap.zig");

// NOTE must make sure `hhdm_offset.mem` is initialized before calling this
pub fn initFromLimine(memmap_entries: []const *limine.MemoryMapEntry) pmm.Error!void {
    var highest_addr: usize = 0;
    var max: ?*limine.MemoryMapEntry = null;

    // get biggest memory area + total sized of physical memory
    for (memmap_entries) |entry| {
        if (entry.type == .usable) {
            if (max == null or entry.length > max.?.length)
                max = entry;
        }
        highest_addr = @max(highest_addr, entry.base + entry.length);
    }

    const best = max orelse @panic("No usable memory found");
    // Limine guarantees "usable" entries are aligned, but being safe wouldn't hurt
    const curr = std.mem.alignForward(u64, best.base, mem.frame_size);
    const end = std.mem.alignBackward(u64, best.base + best.length, mem.frame_size);

    // init a makeshift bump PMM to bootstrap the main bitmap PMM
    var bump = @import("pmm/bump.zig").BumpAllocator{
        .curr = curr,
        .end = end,
    };

    // NOTE we don't care if `highest_addr` is aligned or not, since we mark everything as taken by
    // default in `BitmapAllocator.init()`
    const total_frames = @divCeil(highest_addr - 0, mem.frame_size);
    // size of mem in frames -> size of mem in bits
    const frames_to_alloc = @divCeil(total_frames, mem.frame_size * 8);
    const bitmap_phys_addr = try bump.alloc(frames_to_alloc);

    const bitmap_ptr: [*]u64 = @ptrFromInt(bitmap_phys_addr + mem.hhdm_offset);
    const bitmap: []u64 = bitmap_ptr[0..@divCeil(total_frames, 64)];

    allocator = try pmm.BitmapAllocator.init(bitmap, total_frames);

    // free all of the "useable" entries
    for (memmap_entries) |entry| {
        if (entry.type != .usable)
            continue;
        // one again, alignment not necessary but doesn't hurt either
        const start = std.mem.alignForward(u64, entry.base, mem.frame_size);
        const stop = std.mem.alignBackward(u64, entry.base + entry.length, mem.frame_size);
        if (stop <= start) continue;
        try allocator.free(start, (stop - start) / mem.frame_size);
    }

    // NOTE IMPORTANT! allocate back the bitmap's data structures
    try allocator.allocAt(bitmap_phys_addr, frames_to_alloc);
}

// NOTE make sure not to use before `initFromLimine()` is called
pub var allocator: pmm.BitmapAllocator = undefined;
