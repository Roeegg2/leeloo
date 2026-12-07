pub const pmm = @import("mem/pmm.zig");
const paging = @import("arch/x86_64/paging.zig");
pub const vma = @import("mem/vma.zig");
const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

pub const VirtAddr = usize;
pub const PhysAddr = u64;
pub const frame_size: usize = 0x1000;
const page_size: usize = @backingInt(paging.PageSize.base);
const heap_flags: paging.Flags = .{ .writable = true, .no_execute = true };

// WARN make sure you use only after it's initialized!!! (limine)
pub var hhdm_offset: u64 = undefined;

/// allocates `count` new frames with the given alignment and contiguous virtual addresses and maps
/// them all with writable and no execute premissions
fn mapAndAllocPages(count: usize, alignment: Alignment) !VirtAddr {
    if (count == 0)
        return error.EmptyAlloc;

    // TODO handle alignment properly
    if (alignment.toByteUnits() > page_size)
        return error.InvalidAlignment;

    const base_virt_addr = try vma.allocator.alloc(count);
    errdefer vma.allocator.free(base_virt_addr, count) catch @panic("rollback: vma free");

    var mapped_count: usize = 0;
    errdefer {
        for (0..mapped_count) |i| {
            const virt_addr = base_virt_addr + (i * page_size);
            const phys_addr = paging.unmap(virt_addr, .base) catch @panic("Severe internal error 0 in mapAndAllocPages");
            pmm.allocator.free(phys_addr, 1) catch @panic("Severe internal error 1 in mapAndAllocPages");
        }
    }

    for (0..count) |i| {
        const phys_addr = try pmm.allocator.alloc(1);
        // covers the case where we fail now, and then the err loop before doesn't reach this frame
        errdefer pmm.allocator.free(phys_addr, 1) catch {};

        const virt_addr = base_virt_addr + (i * page_size);
        try paging.map(virt_addr, phys_addr, paging.PageSize.base, heap_flags);

        mapped_count += 1;
    }

    return base_virt_addr;
}

/// unmaps `count` pages starting at `base_virt_addr`, frees the underlying physical frames, and
/// finally frees the virtual addresses
fn unmapAndFreePages(base_virt_addr: VirtAddr, count: usize) !void {
    if (count == 0)
        return error.EmptyFree;

    for (0..count) |i| {
        const virt_addr = base_virt_addr + (i * page_size);
        const phys_addr = try paging.unmap(virt_addr, paging.PageSize.base);
        try pmm.allocator.free(phys_addr, 1);
    }
    // free the addresses to the VMA
    try vma.allocator.free(base_virt_addr, count);
}

/// remaps the `old_count` pages starting `old_base_addr` into a newly allocated set of contiguous
/// `new_count` virtual addresses, and maps the new virtual addresses to newly allocated physical
/// frames (as writable and no execute)
fn remapPages(old_base_addr: VirtAddr, old_count: usize, new_count: usize) !VirtAddr {
    if (old_count > new_count)
        return error.BadRemap;

    // get the new virtual addresses
    const new_base_addr = try vma.allocator.alloc(new_count);
    errdefer vma.allocator.free(new_base_addr, new_count) catch {};

    // PART 1: handle the extra pages if there are any:
    // rollback to the previous alloc if the *extra pages* failed
    var mapped: usize = 0;
    errdefer {
        for (old_count..old_count + mapped) |i| {
            const phys_addr = paging.unmap(new_base_addr + i * page_size, .base) catch @panic("remap rollback: unmap");
            pmm.allocator.free(phys_addr, 1) catch @panic("remap rollback: free");
        }
    }

    // allocate the new pages
    for (old_count..new_count) |i| {
        const phys_addr = try pmm.allocator.alloc(1);
        // NOTE this is needed, since we haven't incremented `mapped` yet
        errdefer pmm.allocator.free(phys_addr, 1) catch {};
        try paging.map(new_base_addr + i * page_size, phys_addr, .base, heap_flags);
        mapped += 1;
    }

    // PART 2: handle the remapping of the OG pages:
    // rollback to the previous allocation if we can't map into the newly allocated virtual
    // addresses (rare, but could happen if say we crossed a 2mb boundary AND we don't have enough
    // mem for a new table)
    var aliased: usize = 0;
    errdefer {
        for (0..aliased) |i| {
            _ = paging.unmap(new_base_addr + i * page_size, .base) catch @panic("remap rollback: alias");
        }
    }

    for (0..old_count) |i| {
        const phys_addr = paging.translate(old_base_addr + i * page_size, .base) catch @panic("remap: translate old");
        try paging.map(new_base_addr + i * page_size, phys_addr, .base, heap_flags);
        aliased += 1;
    }

    // now, "the point of no return": there is no reasonable reason for this to fail...
    for (0..old_count) |i| {
        _ = paging.unmap(old_base_addr + i * page_size, .base) catch @panic("remap: unmap old");
    }
    vma.allocator.free(old_base_addr, old_count) catch @panic("remap: free old range");

    return new_base_addr;
}

pub inline fn byteToPageCount(len: usize) usize {
    // page count using div + a page padding if needed
    return len / page_size + @intFromBool(len % page_size != 0);
}

/// allocator wrapper to interface with Zig's built in allocators
///
/// check out Allocaotr.VTable docs fopr more info
pub const page_allocator = struct {
    const vtable: Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    pub fn allocator() Allocator {
        return .{ .ptr = undefined, .vtable = &vtable };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
        _ = ctx;
        _ = ret_addr;

        const virt_addr = mapAndAllocPages(byteToPageCount(len), alignment) catch return null;

        return @ptrFromInt(virt_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool {
        const old_count = byteToPageCount(memory.len);
        const new_count = byteToPageCount(new_len);

        if (new_count == old_count)
            return true;

        // shrink in place, so no problem
        if (new_count < old_count) {
            const offset = new_count * page_size;
            const len = (old_count - new_count) * page_size;

            free(ctx, memory.ptr[offset..][0..len], alignment, ret_addr);
            return true;
        }

        // TODO add growing in place support (need to redo the VMA for that)
        return false;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        // first just try to resize, if possible
        if (resize(ctx, memory, alignment, new_len, ret_addr)) {
            return memory.ptr;
        }

        const new_addr = remapPages(@intFromPtr(memory.ptr), byteToPageCount(memory.len), byteToPageCount(new_len)) catch return null;
        const new_ptr: [*]u8 = @ptrFromInt(new_addr);
        return new_ptr;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
        _ = ctx;
        _ = alignment;
        _ = ret_addr;

        const addr: VirtAddr = @intFromPtr(memory.ptr);
        unmapAndFreePages(addr, byteToPageCount(memory.len)) catch |err|
            std.debug.panic("page free failed at 0x{x}: {s}", .{ addr, @errorName(err) });
    }
};

// TODO make this generic when needed?
pub const Mmio = struct {
    base: VirtAddr,

    const flags: paging.Flags = .{ .writable = true, .user = false, .write_through = true, .cache_disable = true, .no_execute = true };

    const Self = @This();

    pub fn init(phys_addr: PhysAddr) !Self {
        const virt_addr = phys_addr + hhdm_offset;
        try paging.map(virt_addr, phys_addr, paging.PageSize.base, flags);

        return Self{
            .base = virt_addr,
        };
    }

    pub inline fn read(self: Self, offset: usize) u32 {
        const ptr: *volatile u32 = @ptrFromInt(self.base + offset);
        return ptr.*;
    }

    pub inline fn write(self: Self, offset: usize, value: u32) void {
        const ptr: *volatile u32 = @ptrFromInt(self.base + offset);
        ptr.* = value;
    }
};
